//! Bounded input for the WAV decoder. The caller supplies an already
//! authorized channel and an independent integrity check for each range.
//! This module opens no connection and never falls back to local files.
use crate::contract::{AudioFormat, AudioRange, digest, identifier};
use crate::playlist::{Prepared, Source};
use std::io::{self, ErrorKind, Read, Seek, SeekFrom};
use std::sync::{Arc, Mutex};

const LIMIT: usize = 65_536;
const OVERHEAD: usize = 8 + 512;

pub struct Request<'a> {
    pub detail: Prepared<'a>,
    pub offset: u64,
    pub count: u32,
}

/// One negotiated observer generation. Never reconnect or change the grant
/// inside an exchange. The caller must retire the reader on disconnect.
pub trait Channel<'a> {
    fn source(&self) -> Source<'a>;

    /// Write exactly one complete response, returning its original local
    /// request and byte count. Reject overlong input, transport errors and
    /// denials. Do not replay or relabel a reply with a later request.
    fn exchange(
        &mut self,
        request: Arc<Request<'a>>,
        frame: &mut [u8],
    ) -> io::Result<(Arc<Request<'a>>, usize)>;

    /// Check the payload against independent evidence for this exact range.
    /// A matching digest field in the trailer alone is insufficient.
    fn verify(&self, request: &Request<'a>, payload: &[u8]) -> bool;
}

/// A new generation always gets a fresh flag. Retirement and copying a
/// verified block are serialized. No lock is held during channel operations.
#[derive(Clone)]
pub struct Retire(Arc<Mutex<bool>>);

impl Retire {
    pub fn retire(&self) {
        *self.0.lock().unwrap_or_else(|error| error.into_inner()) = true;
    }

    fn active(&self) -> io::Result<std::sync::MutexGuard<'_, bool>> {
        let retired = self.0.lock().map_err(|_| ErrorKind::BrokenPipe)?;
        if *retired {
            return Err(ErrorKind::BrokenPipe.into());
        }
        Ok(retired)
    }
}

/// Single-flight, synchronous input for a decoder worker, never the audio
/// callback. A failed exchange retires this reader, including on truncation.
pub struct RangeReader<'a, C> {
    detail: Prepared<'a>,
    channel: C,
    offset: u64,
    limit: usize,
    stop: Retire,
    frame: Vec<u8>,
}

impl<'a, C: Channel<'a>> RangeReader<'a, C> {
    pub fn new(detail: Prepared<'a>, channel: C) -> io::Result<(Self, Retire)> {
        if !identifier(detail.source.library)
            || !identifier(detail.track)
            || !digest(detail.sha256)
            || !(1..=u64::from(u32::MAX) + 8).contains(&detail.bytes)
            || channel.source() != detail.source
        {
            return Err(ErrorKind::InvalidInput.into());
        }
        let stop = Retire(Arc::new(Mutex::new(false)));
        let reader = Self {
            detail,
            channel,
            offset: 0,
            limit: LIMIT,
            stop: stop.clone(),
            frame: Vec::new(),
        };
        Ok((reader, stop))
    }

    // Allow a complete 100 ms PCM24 stereo block at 192 kHz on the
    // native adapter. Other callers retain the original 64 KiB ceiling.
    #[cfg(all(feature = "apple", target_vendor = "apple"))]
    pub(crate) fn native(mut self) -> Self {
        self.limit = 131_072;
        self
    }

    fn block(&mut self, output: &mut [u8], count: usize) -> io::Result<usize> {
        if self.channel.source() != self.detail.source {
            return Err(ErrorKind::InvalidData.into());
        }
        let request = Arc::new(Request {
            detail: self.detail,
            offset: self.offset,
            count: count as u32,
        });
        // Allocate only on a real read, even for a short-lived header probe.
        // Reuse capacity, but initialize every byte once on each exchange.
        // Exact growth avoids doubling past the maximum frame size.
        let needed = count + OVERHEAD;
        self.frame.clear();
        self.frame.reserve_exact(needed);
        self.frame.resize(needed, 0);
        let frame = self.frame.as_mut_slice();
        // Check again after preparation. Retirement never waits for I/O.
        drop(self.stop.active()?);
        let (origin, written) = self.channel.exchange(request.clone(), frame)?;
        drop(self.stop.active()?);
        if !Arc::ptr_eq(&request, &origin) || self.channel.source() != self.detail.source {
            return Err(ErrorKind::InvalidData.into());
        }
        let range = AudioRange {
            format: AudioFormat::Wave,
            track: self.detail.track,
            sha256: self.detail.sha256,
            size: self.detail.bytes,
            offset: self.offset,
            count: request.count,
        };
        let payload = range
            .payload(frame.get(..written).ok_or(ErrorKind::InvalidData)?)
            .map_err(|_| ErrorKind::InvalidData)?;
        if !self.channel.verify(&request, payload) {
            return Err(ErrorKind::InvalidData.into());
        }
        let _active = self.stop.active()?;
        output[..count].copy_from_slice(payload);
        self.offset += count as u64;
        Ok(count)
    }
}

impl<'a, C: Channel<'a>> Read for RangeReader<'a, C> {
    fn read(&mut self, output: &mut [u8]) -> io::Result<usize> {
        drop(self.stop.active()?);
        let count =
            (output.len().min(self.limit) as u64).min(self.detail.bytes - self.offset) as usize;
        if count == 0 {
            return Ok(0);
        }
        self.block(output, count)
            .inspect_err(|_| self.stop.retire())
    }
}

impl<C> Seek for RangeReader<'_, C> {
    fn seek(&mut self, from: SeekFrom) -> io::Result<u64> {
        let _active = self.stop.active()?;
        let offset = match from {
            SeekFrom::Start(n) => Some(n),
            SeekFrom::Current(delta) => self.offset.checked_add_signed(delta),
            SeekFrom::End(delta) => self.detail.bytes.checked_add_signed(delta),
        };
        self.offset = offset
            .filter(|&n| n <= self.detail.bytes)
            .ok_or(ErrorKind::InvalidInput)?;
        Ok(self.offset)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use std::num::NonZeroU64;

    const DETAIL: Prepared<'static> = Prepared {
        source: Source {
            server: NonZeroU64::MIN,
            library: "test",
        },
        track: "copy",
        sha256: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        bytes: 705_644,
    };

    struct CheckScratch;

    impl Channel<'static> for CheckScratch {
        fn source(&self) -> Source<'static> {
            DETAIL.source
        }

        fn exchange(
            &mut self,
            request: Arc<Request<'static>>,
            frame: &mut [u8],
        ) -> io::Result<(Arc<Request<'static>>, usize)> {
            let len = frame.len();
            assert_eq!(len, request.count as usize + OVERHEAD);
            assert!(frame.iter().all(|&byte| byte == 0));
            // Poison even the unused tail. A shorter or larger successor
            // must never see those bytes, even when storage is recycled.
            frame.fill(0x55);
            frame[..4].copy_from_slice(b"\0MPX");
            frame[4..8].copy_from_slice(&request.count.to_be_bytes());
            let mut trailer = &mut frame[8 + request.count as usize..];
            writeln!(
                trailer,
                r#"{{"ok":true,"result":{{"mime":"audio/wav","offset":{},"sha256":"{}","size":{},"track":"{}"}}}}"#,
                request.offset, DETAIL.sha256, DETAIL.bytes, DETAIL.track
            )?;
            Ok((request, len - trailer.len()))
        }

        fn verify(&self, _request: &Request<'static>, payload: &[u8]) -> bool {
            payload.iter().all(|&byte| byte == 0x55)
        }
    }

    #[test]
    fn scratch_is_lazy_bounded_and_clean_on_reuse() {
        let (mut reader, _) = RangeReader::new(DETAIL, CheckScratch).unwrap();
        reader.seek(SeekFrom::End(0)).unwrap();
        assert_eq!(reader.read(&mut [0]).unwrap(), 0);
        reader.rewind().unwrap();
        assert_eq!(reader.frame.capacity(), 0);
        let mut block = vec![0; LIMIT];
        for count in [12, 8, 16, 8, 17_640, 17_640, LIMIT, 49_664] {
            let previous = reader.frame.as_ptr();
            let capacity = reader.frame.capacity();
            assert_eq!(reader.read(&mut block[..count]).unwrap(), count);
            assert_eq!(reader.frame.len(), count + OVERHEAD);
            if count + OVERHEAD <= capacity {
                assert_eq!(reader.frame.as_ptr(), previous);
            }
        }
    }
}
