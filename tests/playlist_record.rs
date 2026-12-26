use mpx_client::playlist::{Plan, Prepared, Row, Source};
use mpx_client::playlist_record::{Error, LocalCopy, MAX_BYTES, Position, Record, encode};
use mpx_client::queue::CAPACITY;
use std::num::NonZeroU64 as Id;

const SOURCE: Source<'static> = Source {
    server: Id::MIN,
    library: "demo",
};
const A: Prepared<'static> = Prepared {
    source: SOURCE,
    track: "a",
    sha256: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    bytes: 705_644,
};
const B: Prepared<'static> = Prepared { track: "b", ..A };
const MIX: Row<'static> = Row {
    source: SOURCE,
    id: "mix",
    name: "Two copies",
    revision: 0,
    tracks: &["b", "a", "b", "a"],
};
const PAUSED: Position = Position { index: 2, frame: 9 };

fn saved() -> Vec<u8> {
    encode(&Plan::new(MIX, &[A, B]).unwrap(), Some(PAUSED)).unwrap()
}

fn open(bytes: &[u8]) -> Result<Record<'_>, Error> {
    Record::open(bytes, SOURCE, MIX.id, |_| true)
}

fn local(track: u64, frames: u64) -> LocalCopy {
    LocalCopy {
        track: Id::new(track).unwrap(),
        frames: Id::new(frames).unwrap(),
    }
}

#[test]
fn restart_selects_the_second_duplicate_and_verifies_each_distinct_copy_once() {
    let original = saved();
    let fresh = original.clone();
    for accept in [false, true] {
        let mut checked = false;
        let result = Record::open(&fresh, SOURCE, MIX.id, |bytes| {
            assert_eq!(bytes, original);
            checked = true;
            accept
        });
        assert!(checked);
        assert_eq!(result.is_ok(), accept);
    }
    let record = open(&fresh).unwrap();
    assert_eq!(record.position(), Some(PAUSED));
    let mut calls = [0, 0];
    let restored = record
        .restore(|item| {
            let i = [A, B].iter().position(|&copy| copy == item).unwrap();
            calls[i] += 1;
            Some(local([17, 42][i], 10))
        })
        .unwrap();
    assert_eq!(calls, [1, 1]);
    assert_eq!(restored.paused, Some(PAUSED));
    let entries = restored.queue.entries();
    let tracks: Vec<_> = entries.iter().map(|e| e.track.get()).collect();
    assert_eq!(tracks, [42, 17, 42, 17]);
    assert_ne!(entries[0].occurrence, entries[2].occurrence);
    assert_eq!(restored.queue.current(), Some(entries[2].occurrence));
}

#[test]
fn same_revision_cannot_hide_reordering_or_replaced_bytes() {
    let bytes = saved();
    let record = open(&bytes).unwrap();
    let plan = record.plan().unwrap();
    assert_eq!(plan, Plan::new(MIX, &[B, A]).unwrap());
    let reordered = Row {
        tracks: &["a", "b", "b", "a"],
        ..MIX
    };
    let changed = Prepared {
        sha256: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
        ..B
    };
    for fresh in [
        Plan::new(reordered, &[A, B]).unwrap(),
        Plan::new(MIX, &[A, changed]).unwrap(),
    ] {
        assert!(plan.compare(&fresh).is_err());
        let other = encode(&fresh, Some(PAUSED)).unwrap();
        assert_eq!(open(&other).unwrap().plan().unwrap(), fresh);
        let stale = Record::open(&other, SOURCE, MIX.id, |candidate| candidate == bytes);
        assert!(stale.is_err());
    }
}

#[test]
fn wrong_binding_incomplete_record_and_surplus_bytes_are_refused() {
    let mut bytes = saved();
    for source in [
        Source {
            library: "other",
            ..SOURCE
        },
        Source {
            server: Id::MAX,
            ..SOURCE
        },
    ] {
        assert!(Record::open(&bytes, source, MIX.id, |_| true).is_err());
    }
    assert!(Record::open(&bytes, SOURCE, "another", |_| true).is_err());
    for len in 0..bytes.len() {
        assert!(open(&bytes[..len]).is_err());
    }
    bytes.push(0);
    assert!(open(&bytes).is_err());
    bytes.resize(MAX_BYTES + 1, 0);
    assert!(matches!(
        Record::open(&bytes, SOURCE, MIX.id, |_| panic!("over budget")),
        Err(Error::InvalidRecord)
    ));
}

#[test]
fn missing_copy_collision_or_bad_cursor_never_yields_a_partial_queue() {
    let bytes = saved();
    let record = open(&bytes).unwrap();
    for missing in [A, B] {
        let result = record.restore(|p| (p != missing).then(|| local(1, 10)));
        assert!(result.is_err());
    }
    assert!(record.restore(|_| Some(local(1, 10))).is_err());
    for frames in [1, PAUSED.frame, PAUSED.frame + 1] {
        let result = record.restore(|p| {
            Some(if p == B {
                local(2, frames)
            } else {
                local(1, 10)
            })
        });
        assert_eq!(result.is_ok(), frames > PAUSED.frame);
    }
    let plan = record.plan().unwrap();
    for index in [MIX.tracks.len(), usize::MAX] {
        let bad = Position { index, frame: 0 };
        assert!(encode(&plan, Some(bad)).is_err());
    }
    let unselected = encode(&plan, None).unwrap();
    let restored = open(&unselected)
        .unwrap()
        .restore(|p| Some(local(if p == A { 1 } else { 2 }, 1)))
        .unwrap();
    assert_eq!(restored.queue.entries().len(), MIX.tracks.len());
    assert_eq!(restored.queue.current(), None);
    assert_eq!(restored.paused, None);
}

#[test]
fn empty_playlist_restores_without_media_or_selection() {
    let plan = Plan::new(Row { tracks: &[], ..MIX }, &[]).unwrap();
    assert!(encode(&plan, Some(Position { index: 0, frame: 0 })).is_err());
    let bytes = encode(&plan, None).unwrap();
    let record = open(&bytes).unwrap();
    assert_eq!(record.plan().unwrap(), plan);
    assert_eq!(record.position(), None);
    let result = record.restore(|_| panic!("unexpected lookup")).unwrap();
    assert!(result.queue.entries().is_empty());
    assert_eq!(result.queue.current(), None);
    assert_eq!(result.paused, None);
}

#[test]
fn maximum_distinct_playlist_round_trips_and_selects_the_final_entry() {
    let ids: Vec<_> = (1..=CAPACITY).map(|i| format!("{i:064}")).collect();
    let tracks: Vec<_> = ids.iter().map(String::as_str).collect();
    let source = Source {
        server: Id::MAX,
        library: &"x".repeat(64),
    };
    let row = Row {
        source,
        id: &"y".repeat(64),
        name: &"界".repeat(80),
        revision: (1 << 53) - 1,
        tracks: &tracks,
    };
    let copies: Vec<_> = tracks
        .iter()
        .map(|&track| Prepared { source, track, ..A })
        .collect();
    let plan = Plan::new(row, &copies).unwrap();
    let last = Position {
        index: CAPACITY - 1,
        frame: 0,
    };
    let bytes = encode(&plan, Some(last)).unwrap();
    let record = Record::open(&bytes, source, row.id, |_| true).unwrap();
    assert_eq!(record.plan().unwrap(), plan);
    let mut calls = 0;
    let restored = record
        .restore(|p| {
            calls += 1;
            Some(local(p.track.parse().unwrap(), 1))
        })
        .unwrap();
    assert_eq!(calls, CAPACITY);
    assert_eq!(restored.paused, Some(last));
    let entries = restored.queue.entries();
    assert_eq!(entries.len(), CAPACITY);
    for (i, entry) in entries.iter().enumerate() {
        assert_eq!(entry.track.get(), i as u64 + 1);
    }
    assert_eq!(
        restored.queue.current(),
        Some(entries[last.index].occurrence)
    );
}

#[test]
fn version_one_layout_is_stable_and_bad_fields_are_rejected_before_restore() {
    // A separate construction pins byte ordering, including the sorted copy
    // table rather than first appearance in the queue.
    let mut wire = b"MPXP\x01\x01\0\0\0\0\0\0\0\x04demo\x03mix\x0a\0Two copies".to_vec();
    let rev = wire.len();
    wire.extend_from_slice(&[0; 8]);
    let cursor = wire.len();
    wire.extend_from_slice(&[1, 2, 0, 9, 0, 0, 0, 0, 0, 0, 0]);
    let count = wire.len();
    wire.extend_from_slice(&[2, 0]);
    let first = wire.len();
    for key in b"ab" {
        wire.extend_from_slice(&[1, *key]);
        wire.extend_from_slice(&[b'a'; 64]);
        wire.extend_from_slice(&[0x6c, 0xc4, 0x0a, 0, 0, 0, 0, 0]);
    }
    let order = wire.len();
    wire.extend_from_slice(&[4, 0, 1, 0, 0, 0, 1, 0, 0, 0]);
    assert_eq!(saved(), wire);
    for (at, value) in [
        (0, 0),
        (4, 2),
        (5, 0),
        (rev - 1, 0xff),
        (rev - 1, b' '),
        (rev + 7, 1),
        (cursor, 2),
        (cursor + 1, 4),
        (count + 1, 2),
        (first + 1, b'!'),
        (first + 2, b'G'),
        (first + 75, b'a'),
        (first + 1, b'c'),
        (order + 1, 2),
        (order + 2, 2),
    ] {
        let mut damaged = wire.clone();
        damaged[at] = value;
        assert!(open(&damaged).is_err(), "accepted change at {at}");
    }
    for value in [0, u64::MAX] {
        let mut bad = wire.clone();
        bad[first + 66..first + 74].copy_from_slice(&value.to_le_bytes());
        assert!(open(&bad).is_err());
    }
    let mut over = wire[..order].to_vec();
    over.extend_from_slice(&501_u16.to_le_bytes());
    for i in 0..501_u16 {
        over.extend_from_slice(&(i % 2).to_le_bytes());
    }
    assert!(open(&over).is_err());
    let mut reversed = wire.clone();
    reversed.swap(first + 1, first + 75);
    for i in (order + 2..wire.len()).step_by(2) {
        reversed[i] ^= 1;
    }
    assert!(open(&reversed).is_err());
    for (at, library, id) in [(14, "!emo", "mix"), (19, "demo", "!ix")] {
        let mut bad = wire.clone();
        bad[at] = b'!';
        let source = Source { library, ..SOURCE };
        assert!(matches!(
            Record::open(&bad, source, id, |_| true),
            Err(Error::InvalidRecord)
        ));
    }
    wire[order + 2..].fill(0);
    assert!(open(&wire).is_err()); // second detail never referenced
}

#[test]
fn any_accepted_single_bit_change_has_a_complete_canonical_plan() {
    let original = saved();
    for index in 0..original.len() {
        for bit in 0..8 {
            let mut bytes = original.clone();
            bytes[index] ^= 1 << bit;
            // A structural parser may accept a different, well-formed value.
            // Independently held evidence must still refuse every change.
            if let Ok(parsed) = open(&bytes) {
                let plan = parsed.plan().unwrap();
                assert_eq!(encode(&plan, parsed.position()).unwrap(), bytes);
            }
            assert!(matches!(
                Record::open(&bytes, SOURCE, MIX.id, |input| input == original),
                Err(Error::Integrity)
            ));
        }
    }
}
