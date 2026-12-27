//! Private offline playlist records. No file access, grant, or autoplay.
//! Hosts verify the complete record and resolve independently verified local
//! media. A successful restore is a candidate, never a mutation of live state.
use crate::playlist::{Plan, Prepared, Row, Source};
use crate::queue::{CAPACITY, Queue};
use std::num::NonZeroU64;

const MAGIC: &[u8] = b"MPXP\x01";
/// Includes up to 500 distinct 64-byte IDs, 64-byte digests, sizes, ordered
/// indices, the full playlist row and one optional paused position.
pub const MAX_BYTES: usize = 70_000;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Error {
    Integrity,
    InvalidRecord,
    WrongPlaylist,
    MissingOrChangedCopy,
    AliasedCopy,
    InvalidPosition,
}

/// A zero-based occurrence in this exact ordered row, in source PCM frames.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Position {
    pub index: usize,
    pub frame: u64,
}

/// The host's local queue key and verified decoded length of one copy.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LocalCopy {
    pub track: NonZeroU64,
    pub frames: NonZeroU64,
}

pub struct Restored {
    pub queue: Queue,
    pub paused: Option<Position>,
}

fn put_id(out: &mut Vec<u8>, id: &str) {
    // Plan has already limited identifiers to 64 ASCII bytes.
    out.push(id.len() as u8);
    out.extend_from_slice(id.as_bytes());
}

/// Encode only a validated plan. Protect the complete result separately in
/// private storage. A digest field in this record cannot verify the record.
pub fn encode(plan: &Plan<'_>, paused: Option<Position>) -> Result<Vec<u8>, Error> {
    let row = plan.row();
    if paused.is_some_and(|p| p.index >= row.tracks.len()) {
        return Err(Error::InvalidPosition);
    }
    let copies: Vec<_> = plan.unique_copies().collect();
    let mut out = Vec::with_capacity(
        40 + row.source.library.len()
            + row.id.len()
            + row.name.len()
            + 2 * row.tracks.len()
            + copies.iter().map(|c| 73 + c.track.len()).sum::<usize>(),
    );
    out.extend_from_slice(MAGIC);
    out.extend_from_slice(&row.source.server.get().to_le_bytes());
    put_id(&mut out, row.source.library);
    put_id(&mut out, row.id);
    out.extend_from_slice(&(row.name.len() as u16).to_le_bytes());
    out.extend_from_slice(row.name.as_bytes());
    out.extend_from_slice(&row.revision.to_le_bytes());
    if let Some(p) = paused {
        out.push(1);
        out.extend_from_slice(&(p.index as u16).to_le_bytes());
        out.extend_from_slice(&p.frame.to_le_bytes());
    } else {
        out.push(0);
    }
    // Use the planner's sorted keys once. Repeated copies cost two bytes each.
    out.extend_from_slice(&(copies.len() as u16).to_le_bytes());
    for c in &copies {
        put_id(&mut out, c.track);
        out.extend_from_slice(c.sha256.as_bytes());
        out.extend_from_slice(&c.bytes.to_le_bytes());
    }
    out.extend_from_slice(&(row.tracks.len() as u16).to_le_bytes());
    for id in row.tracks {
        let slot = copies
            .binary_search_by_key(id, |c| c.track)
            .map_err(|_| Error::InvalidRecord)?;
        out.extend_from_slice(&(slot as u16).to_le_bytes());
    }
    if out.len() > MAX_BYTES {
        return Err(Error::InvalidRecord);
    }
    Ok(out)
}

struct Input<'a>(&'a [u8]);

impl<'a> Input<'a> {
    fn take(&mut self, n: usize) -> Result<&'a [u8], Error> {
        let (value, tail) = self.0.split_at_checked(n).ok_or(Error::InvalidRecord)?;
        self.0 = tail;
        Ok(value)
    }
    fn word<const N: usize>(&mut self) -> Result<[u8; N], Error> {
        self.take(N)?.try_into().map_err(|_| Error::InvalidRecord)
    }
    fn short(&mut self) -> Result<usize, Error> {
        Ok(usize::from(u16::from_le_bytes(self.word()?)))
    }
    fn count(&mut self) -> Result<usize, Error> {
        let n = self.short()?;
        if n > CAPACITY {
            return Err(Error::InvalidRecord);
        }
        Ok(n)
    }
    fn number(&mut self) -> Result<u64, Error> {
        Ok(u64::from_le_bytes(self.word()?))
    }
    fn text(&mut self, n: usize) -> Result<&'a str, Error> {
        std::str::from_utf8(self.take(n)?).map_err(|_| Error::InvalidRecord)
    }
    fn id(&mut self) -> Result<&'a str, Error> {
        let [n] = self.word()?;
        self.text(usize::from(n))
    }
}

fn slots(order: &[u8]) -> impl Iterator<Item = usize> + '_ {
    order
        .as_chunks::<2>()
        .0
        .iter()
        .map(|b| usize::from(u16::from_le_bytes(*b)))
}

/// Validated metadata borrowing the original bytes. A record carries no
/// file names, local queue keys, authorization or active playback state.
pub struct Record<'a> {
    source: Source<'a>,
    id: &'a str,
    name: &'a str,
    revision: u64,
    paused: Option<Position>,
    copies: Vec<Prepared<'a>>,
    order: &'a [u8],
    tracks: Vec<&'a str>,
}

impl<'a> Record<'a> {
    /// Supply a trusted selection and verify the exact bytes against
    /// independently retained evidence for that selection and generation.
    pub fn open(
        bytes: &'a [u8],
        expected: Source<'_>,
        playlist: &str,
        verify: impl FnOnce(&[u8]) -> bool,
    ) -> Result<Self, Error> {
        if bytes.len() > MAX_BYTES {
            return Err(Error::InvalidRecord);
        }
        if !verify(bytes) {
            return Err(Error::Integrity);
        }
        let mut input = Input(bytes);
        if input.take(MAGIC.len())? != MAGIC {
            return Err(Error::InvalidRecord);
        }
        let source = Source {
            server: NonZeroU64::new(input.number()?).ok_or(Error::InvalidRecord)?,
            library: input.id()?,
        };
        let id = input.id()?;
        if source != expected || id != playlist {
            return Err(Error::WrongPlaylist);
        }
        let name_len = input.short()?;
        if name_len > 320 {
            return Err(Error::InvalidRecord);
        }
        let name = input.text(name_len)?;
        let revision = input.number()?;
        let paused = match input.word()? {
            [0] => None,
            [1] => Some(Position {
                index: input.short()?,
                frame: input.number()?,
            }),
            _ => return Err(Error::InvalidRecord),
        };
        let count = input.count()?;
        let mut copies = Vec::with_capacity(count);
        let mut total = 0_u64;
        for _ in 0..count {
            let track = input.id()?;
            if copies
                .last()
                .is_some_and(|c: &Prepared<'_>| c.track >= track)
            {
                return Err(Error::InvalidRecord);
            }
            let detail = Prepared {
                source,
                track,
                sha256: input.text(64)?,
                bytes: input.number()?,
            };
            detail.validate().map_err(|_| Error::InvalidRecord)?;
            total = total
                .checked_add(detail.bytes)
                .ok_or(Error::InvalidRecord)?;
            copies.push(detail);
        }
        let len = input.count()?;
        let order = input.take(2 * len)?;
        if !input.0.is_empty() {
            return Err(Error::InvalidRecord);
        }
        if paused.is_some_and(|p| p.index >= len) {
            return Err(Error::InvalidPosition);
        }
        // Each slot refers to a validated copy. Check full coverage in one
        // pass without allocating a search tree for offline playback.
        let mut used = [false; CAPACITY];
        let mut tracks = Vec::with_capacity(len);
        for slot in slots(order) {
            tracks.push(copies.get(slot).ok_or(Error::InvalidRecord)?.track);
            used[slot] = true;
        }
        if used[..count].contains(&false) {
            return Err(Error::InvalidRecord);
        }
        let record = Self {
            source,
            id,
            name,
            revision,
            paused,
            copies,
            order,
            tracks,
        };
        record
            .row()
            .validate_metadata()
            .map_err(|_| Error::InvalidRecord)?;
        Ok(record)
    }

    fn row(&self) -> Row<'_> {
        Row {
            source: self.source,
            id: self.id,
            name: self.name,
            revision: self.revision,
            tracks: &self.tracks,
        }
    }

    /// Rebuild the full plan only on demand. Compare it against the ordered
    /// row and each prepared detail on reconnect even at the same revision.
    pub fn plan(&self) -> Result<Plan<'_>, Error> {
        Plan::new(self.row(), &self.copies).map_err(|_| Error::InvalidRecord)
    }

    /// Revision of the validated snapshot. This alone cannot identify a save.
    pub fn revision(&self) -> u64 {
        self.revision
    }

    /// Number of distinct source copies, independent of repeated occurrences.
    pub fn copy_count(&self) -> usize {
        self.copies.len()
    }

    pub fn position(&self) -> Option<Position> {
        self.paused
    }

    /// Resolve each distinct source copy to its verified, stable local key.
    /// The host must check actual size, full digest and decoder frame count
    /// and keep those files stable until the candidate is installed.
    pub fn restore(
        &self,
        mut resolve: impl FnMut(Prepared<'_>) -> Option<LocalCopy>,
    ) -> Result<Restored, Error> {
        let mut local = Vec::with_capacity(self.copies.len());
        for &detail in &self.copies {
            local.push(resolve(detail).ok_or(Error::MissingOrChangedCopy)?);
        }
        let mut queue = Queue::default();
        for (index, slot) in slots(self.order).enumerate() {
            let copy = local[slot];
            let key = queue.enqueue(copy.track).ok_or(Error::InvalidRecord)?;
            if let Some(p) = self.paused.filter(|p| p.index == index)
                && (p.frame >= copy.frames.get() || !queue.select(key))
            {
                return Err(Error::InvalidPosition);
            }
        }
        local.sort_unstable_by_key(|c| c.track);
        if local.windows(2).any(|w| w[0].track == w[1].track) {
            return Err(Error::AliasedCopy);
        }
        Ok(Restored {
            queue,
            paused: self.paused,
        })
    }
}
