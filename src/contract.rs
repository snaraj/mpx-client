//! Offline Alpha 6 conformance checks and shared MPX1 frame validation.
//! The reference emits sorted JSON without whitespace. Compare the exact
//! bounded trailer so an unknown field, duplicate key or extra frame fails.

use std::rc::Rc;

pub(crate) const MPX1_HEADER_LEN: usize = 8;

pub(crate) fn identifier(s: &str) -> bool {
    (1..=64).contains(&s.len()) && s.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
}

pub(crate) fn digest(s: &str) -> bool {
    s.len() == 64
        && s.bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AudioFormat {
    Flac,
    Wave,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct AudioRange<'a> {
    pub format: AudioFormat,
    pub track: &'a str,
    pub sha256: &'a str,
    pub size: u64,
    pub offset: u64,
    pub count: u32,
}

/// Identifies one local attempt, including retries with identical parameters.
/// Keep this alongside the pending read. It never travels over the wire.
#[derive(Clone)]
pub struct RequestId(Rc<()>);

pub enum Attempt<'a> {
    Frame(RequestId, &'a [u8]),
    Cancelled,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ReadError {
    UnsupportedVersion,
    InvalidRequest,
    Cancelled,
    Retired,
    Changed,
    Mismatch,
    Truncated,
}

impl AudioRange<'_> {
    /// Expect one isolated frame from each attempt for this exact range.
    /// A short prefix permits one fresh read. Bytes never cross attempts.
    /// Validates framing and metadata only. A whole-file digest field cannot
    /// establish the integrity of an individual range or authorize access.
    pub fn read<'frame>(
        self,
        capability: &[u8],
        mut attempt: impl FnMut(Self, RequestId) -> Attempt<'frame>,
    ) -> Result<&'frame [u8], ReadError> {
        if capability != b"{\"ok\":true,\"result\":\"MPX1\"}\n" {
            return Err(ReadError::UnsupportedVersion);
        }
        self.validate()?;
        for _ in 0..2 {
            let id = RequestId(Rc::new(()));
            let Attempt::Frame(origin, frame) = attempt(self, id.clone()) else {
                return Err(ReadError::Cancelled);
            };
            if !Rc::ptr_eq(&origin.0, &id.0) {
                return Err(ReadError::Retired);
            }
            match self.payload(frame) {
                Err(ReadError::Truncated) => continue,
                result => return result,
            }
        }
        Err(ReadError::Truncated)
    }

    fn validate(self) -> Result<(), ReadError> {
        // The fixture normalizes opaque copy IDs to labels such as track-a.
        // Constrain interpolation to the reference session ID alphabet.
        if !identifier(self.track)
            || !digest(self.sha256)
            || !(1..=1_048_576).contains(&self.count)
            || self.offset >= self.size
        {
            return Err(ReadError::InvalidRequest);
        }
        Ok(())
    }

    /// Derive the wire header and trailer offset from the outstanding request.
    pub(crate) fn layout(self) -> Result<([u8; MPX1_HEADER_LEN], usize), ReadError> {
        self.validate()?;
        let len = u64::from(self.count).min(self.size - self.offset) as u32;
        let mut header = *b"\0MPX\0\0\0\0";
        header[4..].copy_from_slice(&len.to_be_bytes());
        Ok((header, header.len() + len as usize))
    }

    /// Validate one isolated MPX1 frame. Retry policy belongs to the caller.
    pub(crate) fn payload(self, frame: &[u8]) -> Result<&[u8], ReadError> {
        let (header, end) = self.layout()?;
        let mime = match self.format {
            AudioFormat::Flac => "audio/flac",
            AudioFormat::Wave => "audio/wav",
        };
        let trailer = format!(
            "{{\"ok\":true,\"result\":{{\"mime\":\"{mime}\",\"offset\":{},\"sha256\":\"{}\",\"size\":{},\"track\":\"{}\"}}}}\n",
            self.offset, self.sha256, self.size, self.track
        );

        if frame == b"{\"error\":\"changed\",\"ok\":false}\n" {
            return Err(ReadError::Changed);
        }
        let prefix = header.len().min(frame.len());
        if frame[..prefix] != header[..prefix] {
            return Err(ReadError::Mismatch);
        }
        let Some(tail) = frame.get(end..) else {
            return Err(ReadError::Truncated);
        };
        if tail == trailer.as_bytes() {
            return Ok(&frame[header.len()..end]);
        }
        if trailer.as_bytes().starts_with(tail) {
            Err(ReadError::Truncated)
        } else {
            Err(ReadError::Mismatch)
        }
    }
}
