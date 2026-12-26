use mpx_client::playlist::{Error, LIST, Plan, Prepared, Row, Source};
use std::num::NonZeroU64;

const DEMO: Source<'static> = Source {
    server: NonZeroU64::MIN,
    library: "demo",
};
const OTHER: Source<'static> = Source {
    server: NonZeroU64::MIN,
    library: "alternate",
};

// These helpers only see the exact sorted, pinned test transcript. The Python
// fixture check independently validates the JSON and the meaning of each row.
fn exchange(n: usize) -> &'static str {
    include_str!("../fixtures/playlist-v1.jsonl")
        .lines()
        .nth(n - 1)
        .unwrap()
}

fn field(n: usize, label: &str) -> &'static str {
    exchange(n)
        .split_once(&format!(r#""{label}":""#))
        .unwrap()
        .1
        .split('"')
        .next()
        .unwrap()
}

fn detail(n: usize) -> Prepared<'static> {
    Prepared {
        source: Source {
            library: field(n, "library"),
            ..DEMO
        },
        track: field(n, "id"),
        sha256: field(n, "sha256"),
        bytes: 705644,
    }
}

fn row<'a>(tracks: &'a [&'a str]) -> Row<'a> {
    Row {
        source: DEMO,
        id: "mix",
        name: "Test",
        revision: 0,
        tracks,
    }
}

fn request(n: usize) -> &'static str {
    exchange(n)
        .split_once(r#""request":"#)
        .unwrap()
        .1
        .strip_suffix('}')
        .unwrap()
}

#[test]
fn same_revision_after_recreation_does_not_identify_a_playlist() {
    let item = detail(19);
    let pair = [item.track; 2];
    let triple = [item.track; 3];
    let first = Plan::new(row(&pair), &[item]).unwrap();
    let updated = Plan::new(
        Row {
            revision: 1,
            ..row(&triple)
        },
        &[item],
    )
    .unwrap();
    let recreated = Plan::new(row(&pair[..1]), &[item]).unwrap();
    assert_eq!(LIST, request(5));
    assert_eq!(first.check_request(), request(8));
    assert_eq!(updated.check_request(), request(13));
    assert_eq!(recreated.check_request(), request(16));
    assert_eq!(first.check_request(), recreated.check_request());
    assert_eq!(first.compare(&updated), Err(Error::ChangedPlaylist));
    assert_eq!(first.compare(&recreated), Err(Error::ChangedPlaylist));
    assert_eq!(first.total_bytes(), item.bytes);
    assert_eq!(first.unique_copies().len(), 1);
    assert_eq!(first.occurrences().collect::<Vec<_>>(), [item, item]);
}

#[test]
fn unchanged_order_and_size_do_not_mask_new_bytes() {
    let (item, changed, other) = (detail(19), detail(22), detail(23));
    assert_eq!(item.track, changed.track);
    assert_ne!(item.sha256, changed.sha256);
    assert_ne!(item.track, other.track);
    assert_eq!(item.sha256, other.sha256);
    let ids = [item.track; 2];
    let before = Plan::new(row(&ids), &[item]).unwrap();
    let after = Plan::new(row(&ids), &[changed]).unwrap();
    assert_eq!(before.compare(&after), Err(Error::ChangedMedia));
    let longer = Prepared {
        bytes: item.bytes + 1,
        ..item
    };
    assert_eq!(
        before.compare(&Plan::new(row(&ids), &[longer]).unwrap()),
        Err(Error::ChangedMedia)
    );
    for source in [
        OTHER,
        Source {
            server: NonZeroU64::new(2).unwrap(),
            ..DEMO
        },
    ] {
        let foreign = Prepared { source, ..item };
        assert_eq!(Plan::new(row(&ids), &[foreign]), Err(Error::WrongSource));
        let outside = Plan::new(
            Row {
                source,
                ..row(&ids)
            },
            &[foreign],
        )
        .unwrap();
        assert_eq!(before.compare(&outside), Err(Error::WrongSource));
    }
    assert_eq!(before.occurrences().next(), Some(item));
}

#[test]
fn exact_order_and_complete_unique_details_are_required() {
    let a = detail(19);
    let b = Prepared {
        track: "second",
        ..a
    };
    let tracks = [a.track, b.track, a.track];
    let second_order = [a.track, a.track, b.track];
    let plan = Plan::new(row(&tracks), &[b, a]).unwrap();
    assert_eq!(plan.occurrences().collect::<Vec<_>>(), [a, b, a]);
    assert_eq!(plan.unique_copies().len(), 2);
    assert_eq!(plan.total_bytes(), 2 * a.bytes);
    assert_eq!(
        plan.compare(&Plan::new(row(&tracks), &[a, b]).unwrap()),
        Ok(())
    );
    for other in [
        row(&second_order),
        Row {
            name: "Renamed",
            ..row(&tracks)
        },
        Row {
            id: "another",
            ..row(&tracks)
        },
    ] {
        assert_eq!(
            plan.compare(&Plan::new(other, &[a, b]).unwrap()),
            Err(Error::ChangedPlaylist)
        );
    }
    assert_eq!(Plan::new(row(&tracks), &[a]), Err(Error::MissingCopy));
    assert_eq!(
        Plan::new(row(&tracks[..1]), &[a, b]),
        Err(Error::UnlistedCopy)
    );
    assert_eq!(
        Plan::new(row(&tracks), &[a, b, a]),
        Err(Error::DuplicateDetail)
    );
    assert_eq!(
        Plan::new(row(&tracks), &[a, b, detail(22)]),
        Err(Error::DuplicateDetail)
    );
    assert_eq!(
        Plan::new(
            row(&tracks),
            &[
                a,
                Prepared {
                    bytes: u64::MAX,
                    ..b
                }
            ]
        ),
        Err(Error::SizeOverflow)
    );
}

#[test]
fn server_limits_and_empty_playlist_are_explicit() {
    let a = detail(19);
    let tracks = [a.track; 501];
    let max_name = "🎵".repeat(40);
    let full = Row {
        revision: (1 << 53) - 1,
        name: &max_name,
        ..row(&tracks[..500])
    };
    assert_eq!(Plan::new(full, &[a]).unwrap().occurrences().len(), 500);
    assert_eq!(Plan::new(row(&[]), &[]).unwrap().total_bytes(), 0);
    for invalid in [
        Row {
            revision: 1 << 53,
            ..full
        },
        Row {
            name: &format!("{max_name}x"),
            ..full
        },
        Row {
            name: " padded",
            ..full
        },
        Row {
            name: "bad\nname",
            ..full
        },
        Row {
            id: "broken\"",
            ..full
        },
        Row {
            source: Source {
                library: "",
                ..DEMO
            },
            ..full
        },
        row(&tracks),
        row(&[""]),
    ] {
        assert_eq!(Plan::new(invalid, &[a]), Err(Error::InvalidRow));
    }
    for invalid in [
        Prepared { sha256: "abc", ..a },
        Prepared {
            sha256: &a.sha256.to_ascii_uppercase(),
            ..a
        },
        Prepared { bytes: 0, ..a },
    ] {
        assert_eq!(Plan::new(full, &[invalid]), Err(Error::InvalidDetail));
    }
}
