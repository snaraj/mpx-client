use mpx_client::queue::{CAPACITY, Queue};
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
