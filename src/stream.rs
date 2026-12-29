//! Bounded input for a decoder worker. The caller supplies an already
//! authorized channel and an independent integrity check for each range.
//! This module opens no connection and never falls back to local files.
use crate::contract::{AudioFormat, AudioRange, MPX1_HEADER_LEN, digest, identifier};
use crate::playlist::{Prepared, Source};
use std::io::{self, ErrorKind, Read, Seek, SeekFrom};
use std::ops::Range;
use std::sync::{Arc, Mutex};
use std::time::Instant;

mod decode;
pub mod preview;
pub mod resume;
#[cfg(test)]
mod seek_tests;
pub use decode::{DecodeSession, PendingDrain};

const LIMIT: usize = 65_536;
const OVERHEAD: usize = MPX1_HEADER_LEN + 512;
const REFILL: usize = 32 * 1024;

pub struct Request<'a> {
    pub detail: Prepared<'a>,
    pub offset: u64,
    pub count: u32,
}

/// One negotiated observer generation. Never reconnect or change the grant
/// inside an exchange. The caller must retire the reader on disconnect.
pub trait Channel<'a> {
    /// Local identity only. Called on every delivery, including buffered reads.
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
pub struct Retire(Arc<Mutex<Lifetime>>);

struct Lifetime {
    retired: bool,
    deadline: Option<Instant>,
}

impl Retire {
    pub fn retire(&self) {
        self.0
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .retired = true;
    }

    /// Check this local generation and its deadline at an output boundary.
    /// A successful check does not reserve time or confirm remote authority.
    pub fn check(&self) -> io::Result<()> {
        self.active().map(drop)
    }

    fn active(&self) -> io::Result<std::sync::MutexGuard<'_, Lifetime>> {
        let mut life = self.0.lock().map_err(|_| ErrorKind::BrokenPipe)?;
        if life.retired || life.deadline.is_some_and(|end| Instant::now() >= end) {
            life.retired = true;
            return Err(ErrorKind::BrokenPipe.into());
        }
        Ok(life)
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
    mode: Mode,
    unread: Range<usize>,
}

enum Mode {
    DirectWave,
    Sequential(AudioFormat),
}

impl<'a, C: Channel<'a>> RangeReader<'a, C> {
    pub fn new(detail: Prepared<'a>, channel: C) -> io::Result<(Self, Retire)> {
        Self::open(detail, channel, None)
    }

    fn open(
        detail: Prepared<'a>,
        channel: C,
        sequential: Option<(AudioFormat, Instant)>,
    ) -> io::Result<(Self, Retire)> {
        if !identifier(detail.source.library)
            || !identifier(detail.track)
            || !digest(detail.sha256)
            || !(1..=u64::from(u32::MAX) + 8).contains(&detail.bytes)
            || channel.source() != detail.source
        {
            return Err(ErrorKind::InvalidInput.into());
        }
        let stop = Retire(Arc::new(Mutex::new(Lifetime {
            retired: false,
            deadline: sequential.map(|(_, end)| end),
        })));
        drop(stop.active()?);
        let reader = Self {
            detail,
            channel,
            offset: 0,
            limit: LIMIT,
            stop: stop.clone(),
            frame: Vec::new(),
            mode: sequential.map_or(Mode::DirectWave, |(format, _)| Mode::Sequential(format)),
            unread: 0..0,
        };
        Ok((reader, stop))
    }

    /// For a sequential decoder that may request just a few bytes at a time.
    /// Fetch at least 32 KiB when available and retain only the verified
    /// remainder of the current frame. A seek discards the remainder.
    /// Supply a conservative grant deadline. Retire on suspension, revocation
    /// or any change of grant, source or copy, even for the same track ID.
    /// Do not wrap this reader in an outer buffer that can outlive retirement.
    pub fn sequential(
        detail: Prepared<'a>,
        channel: C,
        format: AudioFormat,
        deadline: Instant,
    ) -> io::Result<(Self, Retire)> {
        Self::open(detail, channel, Some((format, deadline)))
    }

    // Allow a complete 100 ms PCM24 stereo block at 192 kHz on the
    // native adapter. Other callers retain the original 64 KiB ceiling.
    #[cfg(all(feature = "apple", target_vendor = "apple"))]
    pub(crate) fn native(mut self) -> Self {
        self.limit = 131_072;
        self
    }

    fn refill(&mut self, requested: usize, floor: usize) -> io::Result<()> {
        if self.channel.source() != self.detail.source {
            return Err(ErrorKind::InvalidData.into());
        }
        let (format, target) = match self.mode {
            Mode::DirectWave => (AudioFormat::Wave, requested),
            Mode::Sequential(format) => (format, requested.max(floor)),
        };
        let count = (target.min(self.limit) as u64).min(self.detail.bytes - self.offset) as usize;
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
            format,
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
        self.unread = MPX1_HEADER_LEN..MPX1_HEADER_LEN + payload.len();
        Ok(())
    }

    fn read_with_floor(&mut self, output: &mut [u8], floor: usize) -> io::Result<usize> {
        if output.is_empty() || self.offset == self.detail.bytes {
            drop(self.stop.active()?);
            return Ok(0);
        }
        if self.unread.is_empty() {
            drop(self.stop.active()?);
            self.refill(output.len(), floor)
                .inspect_err(|_| self.stop.retire())?;
        }
        if self.channel.source() != self.detail.source {
            self.stop.retire();
            return Err(ErrorKind::InvalidData.into());
        }
        // Never call into the channel while holding the retirement lock.
        // A late refill and an ordinary buffer hit use the same final gate.
        let _active = self.stop.active()?;
        let count = output.len().min(self.unread.len());
        let end = self.unread.start + count;
        output[..count].copy_from_slice(&self.frame[self.unread.start..end]);
        self.unread.start = end;
        self.offset += count as u64;
        Ok(count)
    }
}

impl<'a, C: Channel<'a>> Read for RangeReader<'a, C> {
    fn read(&mut self, output: &mut [u8]) -> io::Result<usize> {
        self.read_with_floor(output, REFILL)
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
        self.unread = 0..0;
        Ok(self.offset)
    }

    fn stream_position(&mut self) -> io::Result<u64> {
        let _active = self.stop.active()?;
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
                request.offset, request.detail.sha256, request.detail.bytes, request.detail.track
            )?;
            Ok((request, len - trailer.len()))
        }

        fn verify(&self, _request: &Request<'static>, payload: &[u8]) -> bool {
            payload.iter().all(|&byte| byte == 0x55)
        }
    }

    #[test]
    fn expiry_before_a_buffer_hit_is_terminal() {
        let end = Instant::now() + std::time::Duration::from_secs(60);
        let (mut reader, stop) =
            RangeReader::sequential(DETAIL, CheckScratch, AudioFormat::Wave, end).unwrap();
        let mut byte = [0];
        reader.read_exact(&mut byte).unwrap();
        assert_eq!(byte, [0x55]);
        assert_eq!(reader.unread.len(), REFILL - 1);
        // Move the deadline to the current instant instead of sleeping.
        stop.0.lock().unwrap().deadline = Some(Instant::now());
        byte[0] = 42;
        assert_eq!(
            reader.read(&mut byte).unwrap_err().kind(),
            ErrorKind::BrokenPipe
        );
        assert_eq!(byte, [42]);
        assert!(stop.0.lock().unwrap().retired);
        assert!(reader.stream_position().is_err());
        assert!(reader.rewind().is_err());
    }

    #[test]
    fn expiry_after_input_blocks_new_output_and_completion() {
        for before_output in [true, false] {
            let end = Instant::now() + std::time::Duration::from_secs(60);
            let detail = Prepared { bytes: 4, ..DETAIL };
            let (session, stop) =
                DecodeSession::new(detail, CheckScratch, AudioFormat::Wave, end).unwrap();
            let mut calls = 0;
            let result = session.run(
                1,
                16,
                None,
                |input, output| {
                    let mut pcm = [0; 4];
                    input.read_exact(&mut pcm)?;
                    if !before_output {
                        output.write_all(&pcm)?;
                    }
                    stop.0.lock().unwrap().deadline = Some(Instant::now());
                    if before_output {
                        output.write_all(&pcm)?;
                    }
                    Ok(2)
                },
                |_| {
                    calls += 1;
                    Ok(())
                },
            );
            assert_eq!(result.err().unwrap().kind(), ErrorKind::BrokenPipe);
            assert_eq!(calls, usize::from(!before_output));
            assert!(stop.check().is_err());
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
