//! A single decoder worker owns both sides of the exchange. The input and
//! output borrows cannot escape the run or acquire independent lifetimes.

use super::{AudioFormat, Channel, Instant, Prepared, RangeReader, Retire};
use crate::frame_sink::{Cancel, FrameSink};
use std::cell::{Cell, RefCell};
use std::io::{self, ErrorKind, Read, Write};

/// Bind a sequential source and PCM sink to the same grant. Dropping an
/// unused session or failing a run retires it, even during unwinding.
pub struct DecodeSession<'a, C> {
    reader: RefCell<RangeReader<'a, C>>,
    skip_frames: u64,
}

/// Keeps the channel alive while the host drains its queue. Dropping this
/// handle retires the generation. It never waits for audio or flushes a device.
#[must_use = "keep the channel alive and check it through the final output drain"]
pub struct PendingDrain<'a, C> {
    session: DecodeSession<'a, C>,
    frames: u64,
}

impl<'a, C: Channel<'a>> PendingDrain<'a, C> {
    /// Check source and grant on the worker, returning frames delivered
    /// to the consumer. The host measures actual playback separately.
    pub fn check(&self) -> io::Result<u64> {
        self.session.check()?;
        Ok(self.frames)
    }
}

// Only expose Read. The position must count delivered bytes from offset
// zero, with no way to skip an unread suffix by seeking to the end.
struct Input<'s, 'a, C> {
    reader: &'s RefCell<RangeReader<'a, C>>,
    skip_pcm_bytes: &'s Cell<u64>,
}

impl<'a, C: Channel<'a>> Read for Input<'_, 'a, C> {
    fn read(&mut self, bytes: &mut [u8]) -> io::Result<usize> {
        let floor = if self.skip_pcm_bytes.get() > 0 {
            super::LIMIT
        } else {
            super::REFILL
        };
        self.reader.borrow_mut().read_with_floor(bytes, floor)
    }
}

impl<C> Drop for DecodeSession<'_, C> {
    fn drop(&mut self) {
        self.reader.get_mut().stop.retire();
    }
}

impl<'a, C: Channel<'a>> DecodeSession<'a, C> {
    /// Create a fresh reader. Retire it on any source or grant change.
    pub fn new(
        detail: Prepared<'a>,
        channel: C,
        format: AudioFormat,
        deadline: Instant,
    ) -> io::Result<(Self, Retire)> {
        let (reader, stop) = RangeReader::sequential(detail, channel, format, deadline)?;
        let session = Self {
            reader: RefCell::new(reader),
            skip_frames: 0,
        };
        Ok((session, stop))
    }

    // Only the native FLAC worker decodes and discards a known prefix.
    // Keep probes, short starts and files that fit one large read unchanged.
    #[cfg(any(test, all(feature = "apple", target_vendor = "apple", mpx_local_flac)))]
    pub(crate) fn native_flac(mut self, start: u64, rate: u32) -> Self {
        let reader = self.reader.get_mut();
        if rate != 0
            && start >= u64::from(rate)
            && reader.detail.bytes > super::LIMIT as u64
            && matches!(reader.mode, super::Mode::Sequential(AudioFormat::Flac))
        {
            self.skip_frames = start;
        }
        self
    }

    fn check(&self) -> io::Result<()> {
        let reader = self.reader.borrow();
        if reader.channel.source() != reader.detail.source {
            reader.stop.retire();
            return Err(ErrorKind::InvalidData.into());
        }
        reader.stop.check()
    }

    /// The decoder must validate the actual format before its first write,
    /// parse through EOF, propagate errors and return frames per channel.
    /// Delivery into its input buffer alone cannot prove complete parsing.
    ///
    /// Each consumer call may accept one whole block. No lifetime lock is
    /// held across a callback. Retire can race an admitted callback, so the
    /// host must also check before scheduling and discard pending output on
    /// error or retirement. Success leaves the grant live for that drain.
    pub fn run(
        mut self,
        channels: u8,
        bits: u8,
        expected: Option<u64>,
        decode: impl FnOnce(&mut dyn Read, &mut dyn Write) -> io::Result<u64>,
        mut consume: impl FnMut(&[u8]) -> io::Result<()>,
    ) -> io::Result<PendingDrain<'a, C>> {
        self.check()?;
        // Count accepted, frame-aligned PCM rather than estimating a compressed
        // byte offset. Keep the verified tail if a block crosses the cursor.
        let stride = u64::from(channels) * u64::from(bits.div_ceil(8));
        let skip_pcm_bytes = Cell::new(
            self.skip_frames
                .checked_mul(stride)
                .ok_or(ErrorKind::InvalidInput)?,
        );
        let mut sink = FrameSink::new(channels, bits, expected, Cancel::default(), |block| {
            if self.reader.borrow().offset == 0 {
                return Err(ErrorKind::InvalidData.into());
            }
            self.check()?;
            consume(block)?;
            skip_pcm_bytes.set(skip_pcm_bytes.get().saturating_sub(block.len() as u64));
            Ok(())
        })?;
        let mut input = Input {
            reader: &self.reader,
            skip_pcm_bytes: &skip_pcm_bytes,
        };
        let frames = decode(&mut input, &mut sink)?;
        let delivered = sink.finish(Ok(()))?;
        if frames != delivered {
            return Err(ErrorKind::InvalidData.into());
        }
        let reader = self.reader.get_mut();
        if reader.offset != reader.detail.bytes {
            return Err(ErrorKind::UnexpectedEof.into());
        }
        // Release the range buffer while retaining the channel through drain.
        reader.frame = Vec::new();
        self.check()?;
        Ok(PendingDrain {
            session: self,
            frames: delivered,
        })
    }
}
