//! Incremental framing of one listener v1 response. The channel owns the
//! deadline, authenticated request binding, and retirement on any failure.
//! Only the completed slice may proceed to schema and integrity checks.

use crate::contract::{AudioRange, MPX1_HEADER_LEN, ReadError};

pub(crate) const PROBE_BYTES: usize = 65_536;
pub(crate) const CATALOG_BYTES: usize = 1_048_576;
const TRAILER_BYTES: usize = 512;

/// Chosen by the requester before receiving any bytes.
#[derive(Clone, Copy)]
pub enum Reply<'a> {
    Probe,
    Catalog,
    Audio(AudioRange<'a>),
}

pub struct Framer<'a> {
    dst: &'a mut [u8],
    header: [u8; MPX1_HEADER_LEN],
    text_start: usize,
    // Take the cursor on entry and only restore it for a valid partial reply.
    cursor: Option<usize>,
    nonblank: bool,
}

impl<'a> Framer<'a> {
    /// Borrow the caller's scratch for a single request, even on short reads.
    /// The line bounds include LF. Audio needs 8 + expected bytes + 512.
    pub fn new(kind: Reply<'_>, dst: &'a mut [u8]) -> Result<Self, ReadError> {
        let (header, text_start, bound) = match kind {
            Reply::Probe => ([0; MPX1_HEADER_LEN], 0, PROBE_BYTES),
            Reply::Catalog => ([0; MPX1_HEADER_LEN], 0, CATALOG_BYTES),
            Reply::Audio(range) => {
                let (header, start) = range.layout()?;
                (header, start, start + TRAILER_BYTES)
            }
        };
        Self::bounded(dst, header, text_start, bound)
    }

    /// Native callers already know the exact requested payload length. The
    /// subsequent range reader still validates the full binding and trailer.
    #[cfg(all(feature = "apple", target_vendor = "apple"))]
    pub(crate) fn native_audio(expected: u32, dst: &'a mut [u8]) -> Result<Self, ReadError> {
        if !(1..=131_072).contains(&expected) {
            return Err(ReadError::InvalidRequest);
        }
        let mut header = *b"\0MPX\0\0\0\0";
        header[4..].copy_from_slice(&expected.to_be_bytes());
        let start = MPX1_HEADER_LEN + expected as usize;
        Self::bounded(dst, header, start, start + TRAILER_BYTES)
    }

    fn bounded(
        dst: &'a mut [u8],
        header: [u8; MPX1_HEADER_LEN],
        text_start: usize,
        bound: usize,
    ) -> Result<Self, ReadError> {
        Ok(Self {
            dst: dst.get_mut(..bound).ok_or(ReadError::InvalidRequest)?,
            header,
            text_start,
            cursor: Some(0),
            nonblank: false,
        })
    }

    pub fn remaining(&self) -> usize {
        self.cursor.map_or(0, |pos| self.dst.len() - pos)
    }

    pub fn cancel(&mut self) {
        self.cursor = None;
    }

    /// Supply one nonempty read. EOF retires the channel even when paired with
    /// a final chunk. A denial instead of a binary header also retires it.
    /// After completion, cancellation or error, never reuse this framer.
    pub fn push(&mut self, chunk: &[u8], eof: bool) -> Result<Option<&[u8]>, ReadError> {
        let pos = self.cursor.take().ok_or(ReadError::Retired)?;
        if eof || chunk.is_empty() {
            return Err(ReadError::Truncated);
        }
        if chunk.len() > self.dst.len() - pos {
            return Err(ReadError::Mismatch);
        }
        let end = pos + chunk.len();
        if self.text_start != 0 && pos < self.header.len() {
            let part = &self.header[pos..end.min(self.header.len())];
            if !chunk.starts_with(part) {
                return Err(ReadError::Mismatch);
            }
        }

        // Skip the entire opaque PCM or compressed payload, including LF.
        let mut complete = false;
        if end > self.text_start {
            let text = &chunk[self.text_start.saturating_sub(pos)..];
            complete = text.last() == Some(&b'\n');
            let line = &text[..text.len() - usize::from(complete)];
            if line.iter().any(|b| matches!(b, 0 | b'\r' | b'\n')) {
                return Err(ReadError::Mismatch);
            }
            self.nonblank |= line.iter().any(|b| !matches!(b, b' ' | b'\t'));
            if complete && !self.nonblank {
                return Err(ReadError::Mismatch);
            }
        }
        if !complete && end == self.dst.len() {
            return Err(ReadError::Truncated);
        }
        self.dst[pos..end].copy_from_slice(chunk);
        if complete {
            Ok(Some(&self.dst[..end]))
        } else {
            self.cursor = Some(end);
            Ok(None)
        }
    }
}
