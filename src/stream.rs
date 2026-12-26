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
            stop: stop.clone(),
            frame: vec![0; LIMIT + OVERHEAD],
        };
        Ok((reader, stop))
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
        let frame = &mut self.frame[..count + OVERHEAD];
        frame.fill(0);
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
        let count = (output.len().min(LIMIT) as u64).min(self.detail.bytes - self.offset) as usize;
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
