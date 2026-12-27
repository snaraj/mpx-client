//! Drive the actual repository queue through several thousand UI mutations.
//! The JVM test compares every observed row and selected occurrence.
#[path = "../../src/queue.rs"]
mod queue;
use queue::{CAPACITY, Queue};
use std::io::{self, BufWriter, Write};
use std::num::NonZeroU64 as Id;

fn main() -> io::Result<()> {
    let mut out = BufWriter::new(io::stdout().lock());
    let mut q = Queue::default();
    let mut seed = 42_u64;
    let count = 6_000;
    let mut word = |n: usize| out.write_all(&u16::try_from(n).unwrap().to_be_bytes());
    word(CAPACITY)?;
    word(count)?;
    for i in 0..count {
        seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1);
        let size = q.entries().len();
        let mut op = ((seed >> 32) % 6).min(4) as usize;
        let mut from = seed as usize % (size + 1);
        let mut to = (seed >> 16) as usize % (size + 1);
        match i {
            0 | 1 => (op, from) = (0, 0),
            2 => (op, from) = (1, 1),
            3 => (op, from) = (3, 1),
            4 => (op, from, to) = (2, 1, 0),
            5 | 6 => op = 4,
            _ if i > count - CAPACITY - 4 => op = 0,
            _ => {}
        }
        let entry = q.entries().get(from).map_or(Id::MAX, |e| e.occurrence);
        let result = match op {
            0 => {
                from %= 3;
                q.enqueue(Id::new(from as u64 + 1).unwrap()).is_some()
            }
            1 => q.select(entry),
            2 => q.move_to(entry, to),
            3 => q.remove(entry),
            _ => q.advance(),
        };
        if i == 2 {
            // Two occurrences of copy one, second selected. Removing that
            // copy from a snapshot must not change the live selection.
            let snapshot = q.without_copy(Id::MIN, 3).unwrap();
            assert!(snapshot.entries().is_empty() && snapshot.current().is_none());
            assert_eq!(q.current(), Some(entry));
            assert_eq!(q.entries().len(), 2);
        }
        word(op)?;
        word(from)?;
        word(to)?;
        word(result as usize)?;
        word(q.current().map_or(0, |id| id.get() as usize))?;
        word(q.entries().len())?;
        for entry in q.entries() {
            word(entry.occurrence.get() as usize)?;
            word(entry.track.get() as usize)?;
        }
    }
    out.flush()
}
