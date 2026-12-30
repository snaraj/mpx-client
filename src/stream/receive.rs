//! Optional, in-process receipt of one independently approved display page.
//! The host owns authentication, single-use admission, transport and clocks.
//! No input here creates a permission. All objects arrive already delimited.
#![forbid(unsafe_code)]

use super::{Cache, Display, MAX_BYTES, SLOTS, Visit};
use crate::contract::digest;
use std::time::Instant;

#[cfg(test)]
#[path = "receive_tests.rs"]
mod tests;

pub type Digest = [u8; 32];

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Profile {
    Schema1,
    Pictures,
}

/// The host checks the signatures over the exact visit, endpoints, channel
/// epoch, validity interval and table digest. Pin the earlier local cutoff.
#[derive(Clone, Copy, PartialEq, Eq)]
pub struct Binding<'a> {
    pub visit: Visit<'a>,
    pub generation: &'a str,
    pub epoch: Digest,
    pub table: Digest,
    pub policy: Digest,
    pub profile: Profile,
    pub deadline: Instant,
}

/// One row from the independently admitted policy, never from the wire.
#[derive(Clone, Copy)]
pub struct Expected<'a> {
    pub display: Display<'a>,
    /// Nonzero only on the approved representative of a complete group.
    pub members: u16,
    pub document: Digest,
}

/// Borrowed only for the synchronous whole-page callback.
pub struct Row<'a> {
    pub display: Display<'a>,
    pub members: u16,
    pub document: &'a [u8],
    pub pixels: Option<&'a [u8]>,
}

/// Serialize all calls with replacement and withdrawal. No I/O or reentry.
pub trait Host {
    /// Return None on any loss, including expiry, rollback or disconnection.
    fn current(&self) -> Option<Binding<'_>>;
    /// Use the trusted local SHA-256 implementation, including for empty RGB.
    fn sha256(&self, bytes: &[u8]) -> Digest;
    /// Recheck the binding at the actual assignment. Commit the entire page
    /// or refuse it. Never enqueue an unchecked deferred assignment.
    fn present(&mut self, binding: Binding<'_>, rows: &[Row<'_>]) -> bool;
    /// Discard all pending and visible copies for this binding alone.
    fn clear(&mut self, binding: Binding<'_>);
}

#[derive(Debug, PartialEq, Eq)]
pub enum Status {
    Staged,
    Presented,
    Retired,
    Refused,
}

const HEADER: usize = 48;
const TABLE: usize = 136;
const ENTRY: usize = 164;

fn word(bytes: &[u8], offset: usize) -> u16 {
    u16::from_be_bytes([bytes[offset], bytes[offset + 1]])
}

fn revision(hex: &str, hash: Digest) -> bool {
    const LOWER: &[u8; 16] = b"0123456789abcdef";
    hex.len() == 64
        && hex
            .as_bytes()
            .as_chunks::<2>()
            .0
            .iter()
            .zip(hash)
            .all(|(pair, b)| *pair == [LOWER[usize::from(b >> 4)], LOWER[usize::from(b & 15)]])
}

impl Binding<'_> {
    fn live(&self, host: &impl Host) -> bool {
        Instant::now() < self.deadline
            && host.current().as_ref() == Some(self)
            && Instant::now() < self.deadline
    }

    fn matches(&self, host: &impl Host, rows: &[Expected<'_>], table: &[u8]) -> bool {
        let visit = self.visit;
        let n = rows.len();
        if !(1..=SLOTS).contains(&n)
            || !digest(self.generation)
            || visit.visit.len() != 32
            || !visit
                .visit
                .bytes()
                .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
            || [self.epoch, self.table, self.policy].contains(&[0; 32])
            || table.len() != TABLE + n * ENTRY
            || &table[..5] != b"MPXT\x01"
            || table[5..8] != [n as u8, 0, 0]
            || host.sha256(table) != self.table
            || table[8..40] != host.sha256(visit.publication.as_bytes())
            || table[40..72] != host.sha256(self.generation.as_bytes())
            || table[72..104] != host.sha256(visit.library.as_bytes())
            || table[104..136] != self.policy
        {
            return false;
        }
        let empty = host.sha256(&[]);
        let mut used = 0u16;
        for (i, entry) in table[TABLE..].as_chunks::<ENTRY>().0.iter().enumerate() {
            let Expected {
                display: d,
                members,
                document,
            } = rows[i];
            if d.visit != visit
                || usize::from(d.slot) != i
                || !d.valid()
                || rows[..i].iter().any(|r| r.display.track == d.track)
                || entry[0] != d.slot
                || word(entry, 2) != members
                || &entry[4..36] != d.track.as_bytes()
                || &entry[36..100] != d.version.as_bytes()
                || entry[100..132] != document
            {
                return false;
            }
            let Ok(pixels) = Digest::try_from(&entry[132..]) else {
                return false;
            };
            match d.art {
                Some(p) if pixels != empty && revision(p.pixels_sha256, pixels) => {}
                None if pixels == empty => {}
                _ => return false,
            }
            match self.profile {
                Profile::Schema1 if entry[1] == 1 => {}
                Profile::Pictures if entry[1] == 2 && members == 0 && picture_only(d) => {}
                _ => return false,
            }
            if members != 0 {
                // Missing covers stay missing. A different declared front
                // must never be promoted as a common album image.
                if d.art.is_none()
                    || members & (1 << i) == 0
                    || u32::from(members) >> n != 0
                    || members & used != 0
                    || rows.iter().enumerate().any(|(j, row)| {
                        members & (1 << j) != 0
                            && row.display.art.is_some()
                            && row.display.art != d.art
                    })
                {
                    return false;
                }
                used |= members;
            }
        }
        true
    }
}

// Display::valid has already checked all five ordered absent-role markers.
fn picture_only(d: Display<'_>) -> bool {
    d.art.is_some()
        && d.credits.is_empty()
        && d.title.is_none()
        && d.album.is_none()
        && d.edition.is_none()
        && d.release_version.is_none()
        && d.date.is_none()
        && d.original_date.is_none()
        && d.year.is_none()
        && d.disc_number.is_none()
        && d.track_number.is_none()
}

/// One receiver per fresh attachment. Keep the bounded input frames
/// immutable through retirement. No image or document bytes are copied.
pub struct Receiver<'a, H: Host> {
    host: &'a mut H,
    binding: Binding<'a>,
    expected: &'a [Expected<'a>],
    cache: Cache<'a>,
    staged: Vec<Row<'a>>,
    retired: bool,
}

impl<'a, H: Host> Receiver<'a, H> {
    /// Compare the complete MPXT object before accepting any recording.
    /// A refusal also clears this attempt, never a replacement visit.
    pub fn open(
        host: &'a mut H,
        binding: Binding<'a>,
        expected: &'a [Expected<'a>],
        table: &[u8],
    ) -> Option<Self> {
        let Some(cache) = Cache::new(binding.visit, binding.deadline) else {
            host.clear(binding);
            return None;
        };
        if !binding.live(host) || !binding.matches(host, expected, table) || !binding.live(host) {
            host.clear(binding);
            return None;
        }
        Some(Self {
            host,
            binding,
            expected,
            cache,
            staged: Vec::with_capacity(expected.len()),
            retired: false,
        })
    }

    /// Synchronously retire on disconnect, replacement, cancellation or
    /// permission loss, including when no further frame is forthcoming.
    pub fn retire(&mut self) {
        if !self.retired {
            self.retired = true;
            self.staged.clear();
            self.cache.retire();
            self.host.clear(self.binding);
        }
    }

    /// Consume a single complete MPXD object. A terminal before the final
    /// row cancels the page. Every refusal is irreversible.
    pub fn take(&mut self, frame: &'a [u8]) -> Status {
        if self.retired {
            return Status::Refused;
        }
        let result = self.accept(frame).unwrap_or(Status::Refused);
        if matches!(result, Status::Retired | Status::Refused) {
            self.retire();
        }
        result
    }

    fn accept(&mut self, frame: &'a [u8]) -> Option<Status> {
        let binding = self.binding;
        if !(HEADER..=HEADER + 32768 + MAX_BYTES).contains(&frame.len())
            || &frame[..5] != b"MPXD\x01"
            || &frame[16..HEADER] != binding.visit.visit.as_bytes()
            || !binding.live(self.host)
        {
            return None;
        }
        let slot = self.staged.len();
        if frame[5] == 2 {
            return (frame.len() == HEADER
                && frame[6..16] == [0; 10]
                && slot == self.expected.len())
            .then_some(Status::Retired);
        }
        let rule = self.expected.get(slot)?;
        let n = usize::from(word(frame, 10));
        let m = usize::from(word(frame, 12));
        if frame[5] != 1
            || usize::from(frame[6]) != slot
            || usize::from(frame[7]) != self.expected.len()
            || word(frame, 8) != rule.members
            || word(frame, 14) != 0
            || !(1..=32768).contains(&n)
            || m != rule.display.art.map_or(0, |p| p.bytes())
            || frame.len() != HEADER + n + m
        {
            return None;
        }
        let (document, rgb) = frame[HEADER..].split_at(n);
        if self.host.sha256(document) != rule.document
            || rule
                .display
                .art
                .is_some_and(|p| !revision(p.pixels_sha256, self.host.sha256(rgb)))
            || !self.cache.present_document(
                document,
                binding.visit,
                slot,
                || binding.live(self.host).then_some(rule.display),
                |_| {},
            )
            || !binding.live(self.host)
        {
            return None;
        }
        self.staged.push(Row {
            display: rule.display,
            members: rule.members,
            document,
            pixels: rule.display.art.map(|_| rgb),
        });
        if self.staged.len() != self.expected.len() {
            return Some(Status::Staged);
        }
        if !binding.live(self.host)
            || !self.host.present(binding, &self.staged)
            || !binding.live(self.host)
        {
            return None;
        }
        Some(Status::Presented)
    }
}

impl<H: Host> Drop for Receiver<'_, H> {
    fn drop(&mut self) {
        self.retire();
    }
}
