//! A local queue for one player. Track IDs belong to that player's local catalog.
//! The session service remains authoritative for any connected queue.
use std::num::NonZeroU64;

pub const CAPACITY: usize = 500;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Entry {
    pub occurrence: NonZeroU64,
    pub track: NonZeroU64,
}

#[derive(Default)]
pub struct Queue {
    entries: Vec<Entry>,
    selected: Option<NonZeroU64>,
    last: u64,
}

impl Queue {
    pub fn entries(&self) -> &[Entry] {
        &self.entries
    }
    pub fn current(&self) -> Option<NonZeroU64> {
        self.selected
    }
    pub fn enqueue(&mut self, track: NonZeroU64) -> Option<NonZeroU64> {
        if self.entries.len() >= CAPACITY {
            return None;
        }
        let occurrence = NonZeroU64::new(self.last.checked_add(1)?)?;
        self.entries.push(Entry { occurrence, track });
        self.last = occurrence.get();
        Some(occurrence)
    }
    fn index(&self, id: NonZeroU64) -> Option<usize> {
        self.entries.iter().position(|e| e.occurrence == id)
    }
    pub fn select(&mut self, id: NonZeroU64) -> bool {
        if self.index(id).is_none() {
            return false;
        }
        self.selected = Some(id);
        true
    }
    /// Advance only an existing selection. Reaching the end clears selection.
    pub fn advance(&mut self) -> bool {
        self.selected = self
            .selected
            .and_then(|id| self.entries.get(self.index(id)? + 1).map(|e| e.occurrence));
        self.selected.is_some()
    }
    pub fn move_to(&mut self, id: NonZeroU64, to: usize) -> bool {
        let Some(from) = self.index(id) else {
            return false;
        };
        if to >= self.entries.len() {
            return false;
        }
        let entry = self.entries.remove(from);
        self.entries.insert(to, entry);
        true
    }
    pub fn remove(&mut self, id: NonZeroU64) -> bool {
        let Some(index) = self.index(id) else {
            return false;
        };
        if Some(id) == self.selected {
            return false;
        }
        self.entries.remove(index);
        true
    }

    /// Snapshot a one-based local catalog queue after removing one saved copy.
    /// Keep every retained occurrence ID and never reuse an ID from this queue.
    pub fn without_copy(&self, track: NonZeroU64, track_count: u64) -> Option<Self> {
        if !(1..=500).contains(&track_count) || track.get() > track_count {
            return None;
        }
        let mut entries = Vec::with_capacity(self.entries.len());
        let mut selected = self.selected;
        for &entry in &self.entries {
            if entry.track.get() > track_count {
                return None;
            }
            if entry.track == track {
                if selected == Some(entry.occurrence) {
                    selected = None;
                }
                continue;
            }
            let number = entry.track.get() - u64::from(entry.track > track);
            entries.push(Entry {
                track: NonZeroU64::new(number)?,
                ..entry
            });
        }
        Some(Self {
            entries,
            selected,
            last: self.last,
        })
    }
}
