//! Incremental framing of one listener v1 response. The channel owns the
//! deadline, authenticated request binding, and retirement on any failure.
//! Only the completed slice may proceed to schema and integrity checks.

use crate::contract::{AudioRange, ReadError};

/// Chosen by the requester before receiving any bytes.
#[derive(Clone, Copy)]
pub enum Reply<'a> {
    Probe,
    Catalog,
    Audio(AudioRange<'a>),
}

pub struct Framer<'a> {
    dst: &'a mut [u8],
    header: [u8; 8],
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
            Reply::Probe => ([0; 8], 0, 65_536),
            Reply::Catalog => ([0; 8], 0, 1_048_576),
            Reply::Audio(range) => {
                let (header, start) = range.layout()?;
                (header, start, start + 512)
            }
        };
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
