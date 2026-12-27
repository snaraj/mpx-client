//! Offline WAV queues. No listener, grant, path or device state.
use super::{Id, QUEUES};
use crate::contract::identifier;
use crate::playlist::{Plan, Prepared, Row, Source};
use crate::playlist_record::{LocalCopy, MAX_BYTES, Position, Record, Restored, encode};
use crate::queue::CAPACITY;
use std::collections::{BTreeMap, BTreeSet};

const LOCAL: Source<'static> = Source {
    server: Id::MIN,
    library: "local",
};
const SAVED: &str = "saved-queue";
const NAME: &str = "Saved queue";

#[repr(C)]
pub struct Evidence {
    track: u64,
    bytes: u64,
    frames: u64,
    uuid: [u8; 36],
    sha256: [u8; 64],
}

impl Evidence {
    fn parse(&self) -> Option<(Prepared<'_>, LocalCopy)> {
        // Only the host sees the stable, decoded file. Enforce the outer
        // RIFF bounds and at least one 16-bit sample per frame here.
        if !(1..=CAPACITY as u64).contains(&self.track)
            || !(46..=u64::from(u32::MAX) + 8).contains(&self.bytes)
            || !self.bytes.is_multiple_of(2)
            || self.frames > (self.bytes - 44) / 2
        {
            return None;
        }
        for (i, &byte) in self.uuid.iter().enumerate() {
            let valid = match i {
                8 | 13 | 18 | 23 => byte == b'-',
                _ => byte.is_ascii_hexdigit() && !byte.is_ascii_lowercase(),
            };
            if !valid {
                return None;
            }
        }
        let detail = Prepared {
            source: LOCAL,
            track: std::str::from_utf8(&self.uuid).ok()?,
            sha256: std::str::from_utf8(&self.sha256).ok()?,
            bytes: self.bytes,
        };
        let local = LocalCopy {
            track: Id::new(self.track)?,
            frames: Id::new(self.frames)?,
        };
        Some((detail, local))
    }
}

fn snapshot(q: u64, selected: u64, frame: u64, copies: &[Evidence]) -> Option<Vec<u8>> {
    let mut details = Vec::with_capacity(copies.len());
    let mut slots = [usize::MAX; CAPACITY];
    for copy in copies {
        let (detail, local) = copy.parse()?;
        let slot = &mut slots[local.track.get() as usize - 1];
        if *slot != usize::MAX {
            return None;
        }
        *slot = details.len();
        details.push(detail);
    }

    // Release the handle table before planning or encoding the snapshot.
    let entries = QUEUES.with(q, |queue| {
        if queue.current() != Id::new(selected) || queue.entries().is_empty() {
            return None;
        }
        Some(queue.entries().to_vec())
    })??;
    let mut order = Vec::with_capacity(entries.len());
    let mut paused = None;
    for (index, entry) in entries.iter().enumerate() {
        let key = usize::try_from(entry.track.get()).ok()?;
        let slot = *slots.get(key.checked_sub(1)?)?;
        order.push(details.get(slot)?.track);
        if entry.occurrence.get() == selected {
            if frame >= copies[slot].frames {
                return None;
            }
            paused = Some(Position { index, frame });
        }
    }
    if paused.is_none() && (frame != 0 || selected != 0) {
        return None;
    }
    let row = Row {
        source: LOCAL,
        id: SAVED,
        name: NAME,
        revision: 0,
        tracks: &order,
    };
    // Plan rejects duplicate UUIDs, invalid digests and unused evidence.
    encode(&Plan::new(row, &details).ok()?, paused).ok()
}

fn restore(bytes: &[u8], verified: bool, copies: &[Evidence]) -> Option<Restored> {
    let record = Record::open(bytes, LOCAL, SAVED, |_| verified).ok()?;
    let plan = record.plan().ok()?;
    let row = plan.row();
    if row.name != NAME || row.revision != 0 || plan.unique_copies().len() != copies.len() {
        return None;
    }
    let mut known = BTreeMap::new();
    for copy in copies {
        let (detail, local) = copy.parse()?;
        if known.insert(detail.track, (detail, local)).is_some() {
            return None;
        }
    }
    // Record checks distinct local keys and the selected copy's frame bound.
    record
        .restore(|expected| {
            let &(detail, local) = known.get(expected.track)?;
            (detail == expected).then_some(local)
        })
        .ok()
}

#[repr(C)]
pub struct PlaylistSource {
    server: u64,
    revision: u64,
    library_len: u8,
    playlist_len: u8,
    library: [u8; 64],
    playlist: [u8; 64],
}

#[repr(C)]
pub struct SourceCopy {
    local: Evidence,
    id_len: u8,
    id: [u8; 64],
}

fn field(bytes: &[u8; 64], len: u8) -> Option<&str> {
    let text = std::str::from_utf8(bytes.get(..usize::from(len))?).ok()?;
    identifier(text).then_some(text)
}

fn restore_source(
    bytes: &[u8],
    verified: bool,
    selected: &PlaylistSource,
    copies: &[SourceCopy],
) -> Option<Restored> {
    let source = Source {
        server: Id::new(selected.server)?,
        library: field(&selected.library, selected.library_len)?,
    };
    let playlist = field(&selected.playlist, selected.playlist_len)?;
    let record = Record::open(bytes, source, playlist, |_| verified).ok()?;
    if record.revision() != selected.revision || record.copy_count() != copies.len() {
        return None;
    }

    // Source IDs and local UUIDs are separate namespaces. Equal audio hashes
    // do not make two UUIDs interchangeable. Record checks local queue keys.
    let mut uuids = BTreeSet::new();
    let mut known = BTreeMap::new();
    for copy in copies {
        let id = field(&copy.id, copy.id_len)?;
        let (wav, local) = copy.local.parse()?;
        if !uuids.insert(wav.track) || known.insert(id, (wav, local)).is_some() {
            return None;
        }
    }
    record
        .restore(|expected| {
            let &(wav, local) = known.get(expected.track)?;
            (wav.bytes == expected.bytes && wav.sha256 == expected.sha256).then_some(local)
        })
        .ok()
}

// SAFETY: caller guarantees count initialized, immutable elements for the call.
unsafe fn evidence<'a, T>(copies: *const T, count: u32) -> Option<&'a [T]> {
    if copies.is_null() || !copies.is_aligned() || !(1..=CAPACITY).contains(&(count as usize)) {
        return None;
    }
    // SAFETY: checked count and alignment, borrowed only for this operation.
    Some(unsafe { std::slice::from_raw_parts(copies, count as usize) })
}

/// # Safety
/// Supply count valid immutable copies and capacity disjoint writable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mpx_playlist_encode(
    q: u64,
    selected: u64,
    frame: u64,
    copies: *const Evidence,
    count: u32,
    output: *mut u8,
    capacity: u32,
) -> u32 {
    if output.is_null() || !(1..=MAX_BYTES).contains(&(capacity as usize)) {
        return 0;
    }
    // SAFETY: copies are borrowed only during this call per the header.
    let Some(copies) = (unsafe { evidence(copies, count) }) else {
        return 0;
    };
    let Some(bytes) = snapshot(q, selected, frame, copies) else {
        return 0;
    };
    if bytes.len() > capacity as usize {
        return 0;
    }
    // SAFETY: caller provides exclusive output, and the encoded bytes fit.
    unsafe { output.copy_from_nonoverlapping(bytes.as_ptr(), bytes.len()) };
    bytes.len() as u32
}

// SAFETY: the caller provides initialized record and copy buffers, and a
// disjoint, aligned writable frame pointer. No input survives this call.
unsafe fn restore_queue<T>(
    data: *const u8,
    length: u32,
    copies: *const T,
    count: u32,
    frame: *mut u64,
    resolve: impl FnOnce(&[u8], &[T]) -> Option<Restored>,
) -> u64 {
    if data.is_null()
        || !(1..=MAX_BYTES).contains(&(length as usize))
        || frame.is_null()
        || !frame.is_aligned()
    {
        return 0;
    }
    // SAFETY: inputs are valid immutable buffers for this call per the header.
    let Some(copies) = (unsafe { evidence(copies, count) }) else {
        return 0;
    };
    // SAFETY: non-null, bounded, and length readable bytes supplied by caller.
    let bytes = unsafe { std::slice::from_raw_parts(data, length as usize) };
    let Some(restored) = resolve(bytes, copies) else {
        return 0;
    };
    let id = QUEUES.insert(restored.queue);
    if id != 0 {
        // SAFETY: caller supplies an exclusive writable slot. No fallible work remains.
        unsafe { frame.write(restored.paused.map_or(0, |p| p.frame)) };
    }
    id
}

/// # Safety
/// Supply length immutable bytes, count valid immutable copies and a disjoint,
/// aligned writable frame pointer. The host verifies the complete record.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mpx_playlist_restore(
    data: *const u8,
    length: u32,
    verified: bool,
    copies: *const Evidence,
    count: u32,
    frame: *mut u64,
) -> u64 {
    // SAFETY: the caller supplies valid buffers for this call per the header.
    unsafe {
        restore_queue(data, length, copies, count, frame, |bytes, local| {
            restore(bytes, verified, local)
        })
    }
}

/// # Safety
/// As for mpx_playlist_restore, with an immutable, initialized selection
/// and independently verified mapping from source IDs to local UUIDs.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mpx_source_playlist_restore(
    data: *const u8,
    length: u32,
    verified: bool,
    source: *const PlaylistSource,
    copies: *const SourceCopy,
    count: u32,
    frame: *mut u64,
) -> u64 {
    if source.is_null() || !source.is_aligned() {
        return 0;
    }
    // SAFETY: the caller supplies valid buffers for this call per the header.
    unsafe {
        restore_queue(data, length, copies, count, frame, |bytes, mapped| {
            restore_source(bytes, verified, &*source, mapped)
        })
    }
}
