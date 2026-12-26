use mpx_client::queue::{CAPACITY, Entry, Queue};
use std::num::NonZeroU64 as Id;

#[test]
fn duplicate_tracks_are_distinct_and_edits_preserve_selection() {
    let mut q = Queue::default();
    let track = Id::new(4).unwrap();
    let first = q.enqueue(track).unwrap();
    let second = q.enqueue(track).unwrap();
    assert_ne!(first, second);
    assert!(!q.advance());
    assert!(q.select(second));
    assert!(!q.remove(second));
    assert!(q.move_to(second, 0));
    assert!(!q.move_to(first, 2));
    assert!(!q.select(track));
    assert_eq!(q.current(), Some(second));
    assert!(q.advance());
    assert_eq!(q.current(), Some(first));
    assert!(q.remove(second));
    assert!(!q.advance());
    assert_eq!(q.current(), None);
    assert_ne!(q.enqueue(track).unwrap(), second);
}

#[test]
fn copy_removal_matches_a_reindexed_catalog_with_every_selection() {
    // All orders through four occurrences of three copies. Rotate the last
    // occurrence to the front so queue position cannot stand in for its ID.
    let catalog = [Id::MIN, Id::new(2).unwrap(), Id::new(3).unwrap()];
    for len in 0..=4 {
        for code in 0..3_usize.pow(len as u32) {
            for selection in 0..=len {
                let mut q = Queue::default();
                let mut original = Vec::new();
                let mut digits = code;
                for _ in 0..len {
                    let track = catalog[digits % catalog.len()];
                    digits /= catalog.len();
                    let occurrence = q.enqueue(track).unwrap();
                    original.push(Entry { occurrence, track });
                }
                if let Some(last) = original.last() {
                    assert!(q.move_to(last.occurrence, 0));
                    original.rotate_right(1);
                }
                let selected = original.get(selection).map(|e| e.occurrence);
                if let Some(id) = selected {
                    assert!(q.select(id));
                }
                let spent = q.enqueue(Id::MIN).unwrap();
                assert!(q.remove(spent));
                for removed in catalog {
                    let remaining: Vec<_> = catalog.iter().filter(|&&id| id != removed).collect();
                    let mut expected = Vec::new();
                    for entry in &original {
                        if let Some(i) = remaining.iter().position(|&&id| id == entry.track) {
                            expected.push(Entry {
                                occurrence: entry.occurrence,
                                track: Id::new(i as u64 + 1).unwrap(),
                            });
                        }
                    }
                    let mut edited = q.without_copy(removed, 3).unwrap();
                    assert_eq!(edited.entries(), expected);
                    let keep = selected.filter(|id| expected.iter().any(|e| e.occurrence == *id));
                    assert_eq!(edited.current(), keep);
                    assert_eq!(edited.enqueue(Id::MIN).unwrap().get(), spent.get() + 1);
                    assert_eq!(q.entries(), original);
                    assert_eq!(q.current(), selected);
                }
            }
        }
    }
}

#[test]
fn copy_removal_validates_every_source_row_and_both_bounds() {
    let mut q = Queue::default();
    let last = Id::new(500).unwrap();
    for n in [0, 501, u64::MAX] {
        assert!(q.without_copy(Id::MIN, n).is_none());
    }
    assert!(q.without_copy(last, 499).is_none());
    assert!(q.without_copy(Id::MAX, 500).is_none());
    for _ in 0..CAPACITY {
        q.enqueue(last).unwrap();
    }
    let mut full = q.without_copy(Id::MIN, 500).unwrap();
    assert_eq!(full.entries().len(), CAPACITY);
    assert!(full.entries().iter().all(|e| e.track.get() == 499));
    assert!(full.enqueue(Id::MIN).is_none());
    let mut empty = q.without_copy(last, 500).unwrap();
    assert!(empty.entries().is_empty());
    assert_eq!(empty.enqueue(Id::MIN).unwrap().get(), CAPACITY as u64 + 1);
    let tail = q.entries().last().unwrap().occurrence;
    assert!(q.remove(tail));
    let invalid = q.enqueue(Id::MAX).unwrap();
    assert!(q.select(invalid));
    assert!(q.without_copy(last, 500).is_none());
    assert_eq!(q.current(), Some(invalid));
    assert_eq!(q.entries().len(), CAPACITY);
}

#[test]
fn rapid_edits_match_an_independent_order_model() {
    let mut q = Queue::default();
    let mut order = Vec::new();
    let mut current = None;
    let mut seed = 42u64;
    for i in 0..100_000 {
        seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1);
        let from = seed as usize % (order.len() + 1);
        let to = (seed >> 32) as usize % (order.len() + 1);
        let id = order.get(from).copied().unwrap_or(Id::MAX);
        match (seed >> 24) % 6 {
            0 | 1 => {
                let new = q.enqueue(Id::new(i % 5 + 1).unwrap());
                assert_eq!(new.is_some(), order.len() < CAPACITY);
                if let Some(entry) = new {
                    order.push(entry)
                }
            }
            2 => {
                assert_eq!(q.move_to(id, to), from < order.len() && to < order.len());
                if from < order.len() && to < order.len() {
                    let item = order.remove(from);
                    order.insert(to, item);
                }
            }
            3 => {
                assert_eq!(q.select(id), from < order.len());
                if from < order.len() {
                    current = Some(id);
                }
            }
            4 => {
                let valid = from < order.len() && current != Some(id);
                assert_eq!(q.remove(id), valid);
                if valid {
                    order.remove(from);
                }
            }
            _ => {
                current = order
                    .windows(2)
                    .find(|pair| Some(pair[0]) == current)
                    .map(|pair| pair[1]);
                assert_eq!(q.advance(), current.is_some());
            }
        }
        assert_eq!(q.current(), current);
        assert!(
            q.entries()
                .iter()
                .map(|e| e.occurrence)
                .eq(order.iter().copied())
        );
    }
}
