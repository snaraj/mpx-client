//! cargo run --release --locked --offline --example playlist_restore [-- --raw]
//! Hot synthetic data only. Open compares the full record against a detached
//! clone. Authentication and media verification are excluded. The control
//! starts with preverified expanded occurrences in RAM. Both include local
//! resolution, queue construction, selection and drop. Neither includes setup,
//! encoding, disk, networking or playback. Raw times are whole batches.
//! Inline payload estimate: one length byte, track ID, 64 ASCII digest bytes
//! and eight size bytes per occurrence. It excludes shared metadata, unlike
//! the actual encoded record size. Peak memory is unmeasured.

use mpx_client::playlist::{Plan, Prepared, Row, Source};
use mpx_client::playlist_record::{LocalCopy, Position, Record, Restored, encode};
use mpx_client::queue::Queue;
use std::{hint::black_box, num::NonZeroU64, time::Instant};

fn resolve(local: &[Prepared<'_>], wanted: Prepared<'_>, binary: bool) -> Option<LocalCopy> {
    let index = if binary {
        local
            .binary_search_by(|item| item.track.cmp(wanted.track))
            .ok()?
    } else {
        local.iter().position(|item| item.track == wanted.track)?
    };
    // Both lookups address one source with one current version per copy.
    if local[index] != wanted {
        return None;
    }
    Some(LocalCopy {
        track: NonZeroU64::new(index as u64 + 1)?,
        frames: NonZeroU64::new(176_400)?,
    })
}

fn run(count: usize, distinct: usize, iterations: usize, raw: bool) {
    let source = Source {
        server: NonZeroU64::MIN,
        library: "demo",
    };
    let keys: Vec<_> = (1..=distinct)
        .map(|i| {
            let n = (i as u64).wrapping_mul(0x9e37_79b9_7f4a_7c15);
            (format!("{n:016x}{i:016x}"), format!("{n:064x}"))
        })
        .collect();
    let mut local: Vec<_> = keys
        .iter()
        .map(|(id, digest)| Prepared {
            source,
            track: id,
            sha256: digest,
            bytes: 705_644,
        })
        .collect();
    local.sort_unstable_by_key(|item| item.track);
    // 137 is coprime to 500. Visit each copy once in a non-sorted order.
    let tracks: Vec<_> = (0..count)
        .map(|i| local[(137 * i + 17) % distinct].track)
        .collect();
    let row = Row {
        source,
        id: "bench",
        name: "Synthetic",
        revision: 7,
        tracks: &tracks,
    };
    let plan = Plan::new(row, &local).unwrap();
    let position = || Position {
        index: count - 1,
        frame: 44_100,
    };
    let bytes = encode(&plan, Some(position())).unwrap();
    let detached = bytes.clone();
    let expanded: Vec<_> = plan.occurrences().collect();
    let inline: usize = tracks.iter().map(|id| 1 + id.len() + 64 + 8).sum();
    let size = bytes.len();
    for binary in [false, true] {
        let lookup = if binary { "binary" } else { "linear" };
        let build = |open: bool| {
            let catalog = black_box(local.as_slice());
            let find = |copy: Prepared<'_>| resolve(catalog, copy, binary);
            if open {
                Record::open(black_box(bytes.as_slice()), source, row.id, |input| {
                    input == black_box(detached.as_slice())
                })
                .unwrap()
                .restore(find)
                .unwrap()
            } else {
                let mut queue = Queue::default();
                for &item in black_box(expanded.as_slice()) {
                    queue.enqueue(find(item).unwrap().track).unwrap();
                }
                let cursor = black_box(position());
                assert!(queue.select(queue.entries()[cursor.index].occurrence));
                Restored {
                    queue,
                    paused: Some(cursor),
                }
            }
        };
        let expected = build(false);
        let actual = build(true);
        assert_eq!(actual.queue.entries(), expected.queue.entries());
        assert_eq!(actual.queue.current(), expected.queue.current());
        let cursor = actual.paused.unwrap();
        assert_eq!((cursor.index, cursor.frame), (count - 1, 44_100));

        // Alternate order within each pair. Drop eight warm-up pairs.
        let mut samples = [Vec::new(), Vec::new()];
        for pair in 0..88 {
            for order in 0..2 {
                let path = (pair + order) % 2;
                let start = Instant::now();
                for _ in 0..iterations {
                    black_box(build(path == 1));
                }
                let elapsed = start.elapsed().as_nanos();
                if pair >= 8 {
                    samples[path].push(elapsed);
                }
            }
        }
        for (path, mut times) in samples.into_iter().enumerate() {
            let mode = ["preverified", "open_restore"][path];
            let prefix = format!("{count},{distinct},{size},{inline},{lookup},{mode},{iterations}");
            if raw {
                for (pair, elapsed) in times.into_iter().enumerate() {
                    let order = (pair + path) % 2;
                    println!("{prefix},{pair},{order},{elapsed}");
                }
            } else {
                times.sort_unstable();
                let ns = |rank: usize| times[rank - 1] as f64 / iterations as f64;
                println!("{prefix},80,{:.2},{:.2}", ns(40), ns(76));
            }
        }
    }
}

fn main() {
    let raw = std::env::args().any(|arg| arg == "--raw");
    let metrics = if raw {
        "pair,order,batch_ns"
    } else {
        "batches,p50_ns_per_restore,p95_ns_per_restore"
    };
    println!("rows,distinct,record_bytes,inline_payload_estimate,lookup,path,iterations,{metrics}");
    run(2, 1, 2048, raw);
    run(500, 1, 64, raw);
    run(500, 500, 4, raw);
}
