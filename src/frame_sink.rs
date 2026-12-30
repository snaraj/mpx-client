//! Synchronous output for a decoder producing signed interleaved LE PCM.
//! Decode on a worker. The consumer must accept a whole block or none of it.

use std::io::{self, ErrorKind, Write};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

pub(crate) const BLOCK: usize = 16 * 1024;
const MAX_FRAMES: u64 = (1 << 36) - 1;

fn valid_20(block: &[u8]) -> bool {
    // The only valid high bytes are 248..=255 and 0..=7. Adding 8
    // wraps both ranges into 0..=15. A single OR reduction lets the
    // compiler check several words at once on the normal valid path.
    let (words, tail) = block.as_chunks::<3>();
    tail.is_empty() && words.iter().fold(0_u8, |acc, s| acc | s[2].wrapping_add(8)) < 16
}

/// One stream generation. Cancellation is permanent and applies to all clones.
#[derive(Clone, Default)]
pub struct Cancel(Arc<AtomicBool>);

impl Cancel {
    pub fn cancel(&self) {
        self.0.store(true, Ordering::Release);
    }

    /// A blocking source or consumer must also check this or arrange a wakeup.
    pub fn is_cancelled(&self) -> bool {
        self.0.load(Ordering::Acquire)
    }
}

/// Forwards complete frames by reference, retaining at most one split frame.
/// Each callback receives at most 16 KiB. `Interrupted` means no bytes were
/// consumed and permits retry. Any other callback error retires this sink.
#[must_use = "pass the decoder result to finish before accepting completion"]
pub struct FrameSink<F> {
    consume: F,
    cancel: Cancel,
    expected: Option<u64>,
    frames: u64,
    stride: usize,
    pending: [u8; 8 * 4],
    buffered: usize,
    check_20: bool,
    failed: bool,
}

impl<F: FnMut(&[u8]) -> io::Result<()>> FrameSink<F> {
    /// Use None for unknown length. Each 20-bit word occupies three bytes,
    /// right aligned with the upper four bits repeating the sign bit.
    pub fn new(
        channels: u8,
        bits: u8,
        expected: Option<u64>,
        cancel: Cancel,
        consume: F,
    ) -> io::Result<Self> {
        if !(1..=8).contains(&channels)
            || !matches!(bits, 16 | 20 | 24 | 32)
            || expected.is_some_and(|n| !(1..=MAX_FRAMES).contains(&n))
        {
            return Err(ErrorKind::InvalidInput.into());
        }
        Ok(Self {
            consume,
            cancel,
            expected,
            frames: 0,
            stride: usize::from(channels) * usize::from(bits.div_ceil(8)),
            pending: [0; 32],
            buffered: 0,
            check_20: bits == 20,
            failed: false,
        })
    }

    fn active(&self) -> io::Result<()> {
        if self.failed || self.cancel.is_cancelled() {
            // write_all automatically retries Interrupted, including on shutdown.
            return Err(ErrorKind::BrokenPipe.into());
        }
        Ok(())
    }

    /// A late decoder error invalidates completion even if a prefix was played.
    /// On failure the owner must discard any queued samples for this stream.
    pub fn finish(mut self, decoded: io::Result<()>) -> io::Result<u64> {
        decoded?;
        self.flush()?;
        if self.frames == 0 || self.expected.is_some_and(|n| n != self.frames) {
            return Err(ErrorKind::UnexpectedEof.into());
        }
        Ok(self.frames)
    }
}

impl<F: FnMut(&[u8]) -> io::Result<()>> Write for FrameSink<F> {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        self.active()?;
        if bytes.is_empty() {
            return Ok(0);
        }
        // The format caps keep this product below 2^41 even on 32-bit hosts.
        let remaining = (self.expected.unwrap_or(MAX_FRAMES) - self.frames) * self.stride as u64;
        if bytes.len() as u64 > remaining - self.buffered as u64 {
            self.failed = true;
            return Err(ErrorKind::InvalidData.into());
        }

        let (block, used, frames) = if self.buffered != 0 || bytes.len() < self.stride {
            let n = bytes.len().min(self.stride - self.buffered);
            let end = self.buffered + n;
            self.pending[self.buffered..end].copy_from_slice(&bytes[..n]);
            if end < self.stride {
                self.buffered = end;
                return Ok(n);
            }
            // Keep the previous count until acceptance so retries overwrite
            // only the attempted suffix of the pending frame.
            (&self.pending[..end], n, 1)
        } else {
            let frames = bytes.len().min(BLOCK) / self.stride;
            let n = frames * self.stride;
            (&bytes[..n], n, frames)
        };

        if self.check_20 && !valid_20(block) {
            self.failed = true;
            return Err(ErrorKind::InvalidData.into());
        }
        self.active()?;
        // Mark the call terminal until the consumer explicitly accepts or
        // requests a retry. A callback already in flight may finish on cancel.
        self.failed = true;
        match (self.consume)(block) {
            Ok(()) => {
                self.frames += frames as u64;
                self.buffered = 0;
                self.failed = false;
                Ok(used)
            }
            Err(e) if e.kind() == ErrorKind::Interrupted => {
                self.failed = false;
                self.active()?;
                Err(e)
            }
            Err(e) => Err(e),
        }
    }

    fn flush(&mut self) -> io::Result<()> {
        self.active()?;
        if self.buffered != 0 {
            self.failed = true;
            return Err(ErrorKind::UnexpectedEof.into());
        }
        Ok(())
    }
}
