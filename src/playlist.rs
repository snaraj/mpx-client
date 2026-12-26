//! Read-only, in-memory planning for a single listener v1 playlist.
//! The adapter supplies typed observations from an authorized library. This
//! module does not grant access, verify downloaded files, or publish a cache.

use crate::contract::{digest, identifier};
use std::collections::{BTreeMap, BTreeSet};
use std::num::NonZeroU64;

/// A stable local server key and a library within that server. Neither a
/// display name nor the current network address is a durable server key.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Source<'a> {
    pub server: NonZeroU64,
    pub library: &'a str,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Row<'a> {
    pub source: Source<'a>,
    pub id: &'a str,
    pub name: &'a str,
    pub revision: u64,
    pub tracks: &'a [&'a str],
}

/// The current version from a successful detail response with prepare=true.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Prepared<'a> {
    pub source: Source<'a>,
    pub track: &'a str,
    pub sha256: &'a str,
    pub bytes: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Error {
    InvalidRow,
    InvalidDetail,
    WrongSource,
    MissingCopy,
    DuplicateDetail,
    UnlistedCopy,
    SizeOverflow,
    ChangedPlaylist,
    ChangedMedia,
}

impl Row<'_> {
    pub(crate) fn validate_metadata(&self) -> Result<(), Error> {
        if !identifier(self.source.library)
            || !identifier(self.id)
            || self.revision >= 1 << 53
            || self.name.is_empty()
            || self.name.len() > 320
            || self.name.trim() != self.name
            || self.name.chars().any(char::is_control)
            || self.name.encode_utf16().count() > 80
        {
            return Err(Error::InvalidRow);
        }
        Ok(())
    }
}

impl Prepared<'_> {
    pub(crate) fn validate(&self) -> Result<(), Error> {
        if !identifier(self.track) || self.bytes == 0 || !digest(self.sha256) {
            return Err(Error::InvalidDetail);
        }
        Ok(())
    }
}

/// Keep occurrences in the original order. Only the media and byte budget
/// are deduplicated, and only by copy ID within this one source.
#[derive(Debug, PartialEq, Eq)]
pub struct Plan<'a> {
    row: Row<'a>,
    copies: BTreeMap<&'a str, Prepared<'a>>,
    bytes: u64,
}

pub const LIST: &str = r#"{"action":"list","op":"playlists","protocol":1}"#;

impl<'a> Plan<'a> {
    /// Supply one prepared detail per distinct ID, even when the list repeats
    /// it. A missing item is an explicit error. Never silently shorten a list.
    pub fn new(row: Row<'a>, details: &[Prepared<'a>]) -> Result<Self, Error> {
        row.validate_metadata()?;
        if row.tracks.len() > crate::queue::CAPACITY || !row.tracks.iter().all(|id| identifier(id))
        {
            return Err(Error::InvalidRow);
        }
        if details.len() > crate::queue::CAPACITY {
            return Err(Error::InvalidDetail);
        }

        let mut copies = BTreeMap::new();
        let mut bytes = 0_u64;
        for &item in details {
            if item.source != row.source {
                return Err(Error::WrongSource);
            }
            item.validate()?;
            if copies.insert(item.track, item).is_some() {
                return Err(Error::DuplicateDetail);
            }
            bytes = bytes.checked_add(item.bytes).ok_or(Error::SizeOverflow)?;
        }
        let mut seen = BTreeSet::new();
        for &id in row.tracks {
            if !copies.contains_key(id) {
                return Err(Error::MissingCopy);
            }
            seen.insert(id);
        }
        if seen.len() != copies.len() {
            return Err(Error::UnlistedCopy);
        }
        Ok(Self { row, copies, bytes })
    }

    /// Protocol object only. The channel already binds the source.
    pub fn check_request(&self) -> String {
        format!(
            r#"{{"action":"check","expected":{},"id":"{}","op":"playlists","protocol":1}}"#,
            self.row.revision, self.row.id
        )
    }

    pub fn row(&self) -> Row<'a> {
        self.row
    }

    pub fn occurrences(&self) -> impl ExactSizeIterator<Item = Prepared<'a>> + '_ {
        self.row.tracks.iter().map(|id| self.copies[*id])
    }

    pub fn unique_copies(&self) -> impl ExactSizeIterator<Item = Prepared<'a>> + '_ {
        self.copies.values().copied()
    }

    pub fn total_bytes(&self) -> u64 {
        self.bytes
    }

    /// After a successful check, re-list and prepare every distinct copy
    /// again. A deleted playlist can be recreated at revision zero. Its
    /// ordered row and every media version must still match the saved intent.
    pub fn compare(&self, fresh: &Plan<'_>) -> Result<(), Error> {
        if self.row.source != fresh.row.source {
            return Err(Error::WrongSource);
        }
        if self.row != fresh.row {
            return Err(Error::ChangedPlaylist);
        }
        if self.copies != fresh.copies {
            return Err(Error::ChangedMedia);
        }
        Ok(())
    }
}
