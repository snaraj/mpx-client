use super::*;
use crate::stream::preview::{Credit, Origin, Picture, Role};
use std::cell::Cell;
use std::time::Duration;

const VISIT: Visit<'static> = Visit {
    visit: "fedcba9876543210fedcba9876543210",
    library: "library-1",
    device: "unit-test",
    publication: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
};
const GENERATION: &str = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
const VERSION: &str = "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc";
const COVER: Picture<'static> = Picture {
    origin: Origin::Embedded,
    source_sha256: "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd",
    pixels_sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
    width: 1,
    height: 1,
};
const ABSENT: &[Role] = &[
    Role::Artist,
    Role::AlbumArtist,
    Role::Performer,
    Role::Composer,
    Role::Arranger,
];
const RGB: &[u8] = b"abc";
const TRACKS: [&str; 16] = [
    "00000000000000000000000000000000",
    "00000000000000000000000000000001",
    "00000000000000000000000000000002",
    "00000000000000000000000000000003",
    "00000000000000000000000000000004",
    "00000000000000000000000000000005",
    "00000000000000000000000000000006",
    "00000000000000000000000000000007",
    "00000000000000000000000000000008",
    "00000000000000000000000000000009",
    "0000000000000000000000000000000a",
    "0000000000000000000000000000000b",
    "0000000000000000000000000000000c",
    "0000000000000000000000000000000d",
    "0000000000000000000000000000000e",
    "0000000000000000000000000000000f",
];

fn raw(hex: &str) -> Digest {
    std::array::from_fn(|i| u8::from_str_radix(&hex[2 * i..2 * i + 2], 16).unwrap())
}

fn rules(profile: Profile, count: usize) -> Vec<Expected<'static>> {
    TRACKS[..count]
        .iter()
        .enumerate()
        .map(|(i, track)| Expected {
            display: Display {
                visit: VISIT,
                slot: i as u8,
                schema: 1,
                track,
                version: VERSION,
                source: Origin::Embedded,
                title: (profile == Profile::Schema1).then_some("One"),
                album: None,
                edition: None,
                release_version: None,
                date: None,
                original_date: None,
                year: None,
                disc_number: None,
                track_number: None,
                credits: &[],
                unavailable: ABSENT,
                art: Some(COVER),
            },
            members: 0,
            document: [32 + i as u8; 32],
        })
        .collect()
}

struct Page {
    binding: Binding<'static>,
    rows: Vec<Expected<'static>>,
    table: Vec<u8>,
    docs: Vec<Vec<u8>>,
    frames: Vec<Vec<u8>>,
    end: Vec<u8>,
}

fn page(profile: Profile, rows: Vec<Expected<'static>>) -> Page {
    let binding = Binding {
        visit: VISIT,
        generation: GENERATION,
        epoch: [6; 32],
        policy: [4; 32],
        table: [5; 32],
        profile,
        deadline: Instant::now() + Duration::from_secs(60),
    };
    let mut end = vec![0; 48];
    end[..6].copy_from_slice(b"MPXD\x01\x02");
    end[16..].copy_from_slice(VISIT.visit.as_bytes());
    let mut table = b"MPXT\x01".to_vec();
    table.extend([rows.len() as u8, 0, 0]);
    for id in 1..=4 {
        table.extend([id; 32]);
    }
    let mut docs = Vec::new();
    let mut frames = Vec::new();
    for r in &rows {
        let d = r.display;
        table.extend([d.slot, if profile == Profile::Pictures { 2 } else { 1 }]);
        table.extend(r.members.to_be_bytes());
        table.extend(d.track.as_bytes());
        table.extend(d.version.as_bytes());
        table.extend(r.document);
        table.extend(d.art.map_or([7; 32], |p| raw(p.pixels_sha256)));
        let picture = if let Some(p) = d.art {
            let origin = if p.origin == Origin::Embedded {
                "embedded"
            } else {
                "external"
            };
            format!(
                r#"{{"bytes":3,"format":"rgb8-srgb","height":1,"origin":"{origin}","revision":"{}","source":"{}","width":1}}"#,
                p.pixels_sha256, p.source_sha256
            )
        } else {
            "null".to_owned()
        };
        let title = if d.title.is_some() {
            r#""One""#
        } else {
            "null"
        };
        let doc = format!(
            concat!(
                r#"{{"album":null,"art":{},"credits":[],"date":null,"discNumber":null,"edition":null,"#,
                r#""originalDate":null,"releaseVersion":null,"schema":1,"source":"embedded","title":{},"#,
                r#""track":"{}","trackNumber":null,"unavailable":["artist","albumArtist","performer","composer","arranger"],"#,
                r#""version":"{}","year":null}}"#
            ),
            picture, title, d.track, d.version
        ).into_bytes();
        let rgb = if d.art.is_some() { RGB } else { &[] };
        let mut frame = end.clone();
        frame[5..8].copy_from_slice(&[1, d.slot, rows.len() as u8]);
        frame[8..10].copy_from_slice(&r.members.to_be_bytes());
        frame[10..12].copy_from_slice(&(doc.len() as u16).to_be_bytes());
        frame[12..14].copy_from_slice(&(rgb.len() as u16).to_be_bytes());
        frame.extend_from_slice(&doc);
        frame.extend_from_slice(rgb);
        frames.push(frame);
        docs.push(doc);
    }
    Page {
        binding,
        rows,
        table,
        docs,
        frames,
        end,
    }
}

struct HostCheck<'a> {
    page: &'a Page,
    live: Cell<Option<Binding<'static>>>,
    clears: usize,
    shows: usize,
    stop_at_hash: bool,
    stop_at_commit: bool,
    accept: bool,
}

impl Page {
    fn host(&self) -> HostCheck<'_> {
        HostCheck {
            page: self,
            live: Cell::new(Some(self.binding)),
            clears: 0,
            shows: 0,
            stop_at_hash: false,
            stop_at_commit: false,
            accept: true,
        }
    }
}

impl Host for HostCheck<'_> {
    fn current(&self) -> Option<Binding<'_>> {
        self.live.get()
    }

    // Opaque test IDs for exact pre-registered input slices. The production
    // host supplies SHA-256. The one-pixel RGB revision is SHA-256("abc").
    fn sha256(&self, bytes: &[u8]) -> Digest {
        if bytes == VISIT.publication.as_bytes() {
            [1; 32]
        } else if bytes == GENERATION.as_bytes() {
            [2; 32]
        } else if bytes == VISIT.library.as_bytes() {
            [3; 32]
        } else if bytes == self.page.table.as_slice() {
            [5; 32]
        } else if bytes.is_empty() {
            [7; 32]
        } else if bytes == RGB {
            if self.stop_at_hash {
                self.live.set(None);
            }
            raw(COVER.pixels_sha256)
        } else if let Some(i) = self
            .page
            .docs
            .iter()
            .position(|doc| bytes == doc.as_slice())
        {
            [32 + i as u8; 32]
        } else {
            [255; 32]
        }
    }

    fn present(&mut self, binding: Binding<'_>, rows: &[Row<'_>]) -> bool {
        assert!(self.live.get() == Some(binding));
        assert_eq!(rows.len(), self.page.rows.len());
        for (i, r) in rows.iter().enumerate() {
            let expected = self.page.rows[i];
            assert!(r.display == expected.display);
            assert_eq!(r.members, expected.members);
            assert_eq!(r.document, self.page.docs[i].as_slice());
            assert_eq!(r.pixels, expected.display.art.map(|_| RGB));
        }
        self.shows += 1;
        if self.stop_at_commit {
            self.live.set(None);
        }
        self.accept
    }

    fn clear(&mut self, binding: Binding<'_>) {
        assert!(binding == self.page.binding);
        self.clears += 1;
        if self.live.get() == Some(binding) {
            self.live.set(None);
        }
    }
}

fn denied(p: &Page) {
    let mut h = p.host();
    assert!(Receiver::open(&mut h, p.binding, &p.rows, &p.table).is_none());
    assert_eq!((h.clears, h.shows), (1, 0));
}

fn round_trip(p: &Page) {
    let mut h = p.host();
    {
        let mut r = Receiver::open(&mut h, p.binding, &p.rows, &p.table).unwrap();
        for (i, f) in p.frames.iter().enumerate() {
            if i + 1 == p.rows.len() {
                assert_eq!(r.take(f), Status::Presented);
            } else {
                assert_eq!(r.take(f), Status::Staged);
                assert_eq!(r.host.shows, 0);
            }
        }
        assert_eq!(r.take(&p.end), Status::Retired);
        assert_eq!(r.take(&p.end), Status::Refused);
        assert_eq!(r.take(&p.frames[0]), Status::Refused);
        r.retire();
    }
    assert_eq!((h.clears, h.shows), (1, 1));
}

#[test]
fn complete_page_once_then_terminal() {
    for profile in [Profile::Schema1, Profile::Pictures] {
        for n in [1, 2, 16] {
            round_trip(&page(profile, rules(profile, n)));
        }
    }
    let mut v = rules(Profile::Schema1, 16);
    v[0].members = 3;
    v[1].display.art = None;
    v[15].members = 1 << 15;
    v[15].display.art = Some(Picture {
        origin: Origin::External,
        ..COVER
    });
    round_trip(&page(Profile::Schema1, v));
}

#[test]
fn compare_independent_table_before_staging() {
    let p = page(Profile::Schema1, rules(Profile::Schema1, 2));
    for end in 0..p.table.len() {
        let mut h = p.host();
        assert!(Receiver::open(&mut h, p.binding, &p.rows, &p.table[..end]).is_none());
        assert_eq!(h.clears, 1);
    }
    // Even with a matching table digest, reject every inconsistent field.
    for index in 0..p.table.len() {
        let mut changed = page(Profile::Schema1, rules(Profile::Schema1, 2));
        changed.table[index] ^= 1;
        denied(&changed);
    }
    let mut changed = p;
    changed.binding.table = [99; 32];
    denied(&changed);
    denied(&page(Profile::Schema1, Vec::new()));
    let mut over = rules(Profile::Schema1, 16);
    let mut extra = over[0];
    extra.display.slot = 16;
    extra.display.track = VISIT.visit;
    extra.document = [48; 32];
    over.push(extra);
    denied(&page(Profile::Schema1, over));
    let mut repeated = rules(Profile::Schema1, 2);
    repeated[1].display.track = repeated[0].display.track;
    denied(&page(Profile::Schema1, repeated));
}

#[test]
fn reject_group_conflict_and_wrong_nominee() {
    for masks in [[2, 0], [5, 0], [3, 2]] {
        let mut v = rules(Profile::Schema1, 2);
        v[0].members = masks[0];
        v[1].members = masks[1];
        denied(&page(Profile::Schema1, v));
    }
    let mut v = rules(Profile::Schema1, 2);
    v[0].members = 3;
    v[1].display.art = Some(Picture {
        source_sha256: VERSION,
        ..COVER
    });
    denied(&page(Profile::Schema1, v.clone()));
    v[1].display.art = Some(COVER);
    v[0].display.art = None;
    denied(&page(Profile::Schema1, v));
}

#[test]
fn picture_profile_has_no_labels_or_groups() {
    let mut v = rules(Profile::Pictures, 1);
    for row in [
        Display {
            title: Some("One"),
            ..v[0].display
        },
        Display {
            track_number: Some("1"),
            ..v[0].display
        },
        Display {
            art: None,
            ..v[0].display
        },
        Display {
            unavailable: &ABSENT[1..],
            credits: &[Credit {
                role: Role::Artist,
                position: 1,
                source: Origin::Embedded,
                label: "One",
            }],
            ..v[0].display
        },
    ] {
        let mut changed = v.clone();
        changed[0].display = row;
        denied(&page(Profile::Pictures, changed));
    }
    v[0].members = 1;
    denied(&page(Profile::Pictures, v));
    let mut p = page(Profile::Pictures, rules(Profile::Pictures, 1));
    p.binding.profile = Profile::Schema1;
    denied(&p);
}

fn refuses(p: &Page, frame: &[u8]) {
    let mut h = p.host();
    {
        let mut r = Receiver::open(&mut h, p.binding, &p.rows, &p.table).unwrap();
        assert_eq!(r.take(frame), Status::Refused);
        assert_eq!(r.take(&p.frames[0]), Status::Refused);
    }
    assert_eq!((h.clears, h.shows), (1, 0));
}

#[test]
fn exact_frame_and_canonical_witness() {
    let mut p = page(Profile::Schema1, rules(Profile::Schema1, 2));
    let first = &p.frames[0];
    for i in 0..first.len() {
        refuses(&p, &first[..i]);
        let mut changed = first.clone();
        changed[i] ^= 1;
        refuses(&p, &changed);
    }
    let mut extended = first.clone();
    extended.push(0);
    refuses(&p, &extended);
    refuses(&p, &p.frames[1]);
    refuses(&p, &p.end);
    // The host approved the wire hash, but the typed display disagrees.
    p.rows[0].display.title = Some("Different");
    refuses(&p, &p.frames[0]);
    // The wire JSON is canonical, but its digest differs from the policy.
    let mut altered = rules(Profile::Schema1, 1);
    altered[0].document = [8; 32];
    let inconsistent = page(Profile::Schema1, altered);
    refuses(&inconsistent, &inconsistent.frames[0]);
}

#[test]
fn interruption_or_repeated_frame_never_presents_a_prefix() {
    let p = page(Profile::Schema1, rules(Profile::Schema1, 2));
    for interrupted in 0..4 {
        let mut h = p.host();
        {
            let mut r = Receiver::open(&mut h, p.binding, &p.rows, &p.table).unwrap();
            assert_eq!(r.take(&p.frames[0]), Status::Staged);
            match interrupted {
                0 => assert_eq!(r.take(&p.frames[0]), Status::Refused),
                1 => assert_eq!(r.take(&p.end), Status::Refused),
                2 => r.retire(),
                _ => drop(r),
            }
        }
        assert_eq!((h.clears, h.shows), (1, 0));
    }
}

#[test]
fn revoke_at_validation_and_assignment() {
    let p = page(Profile::Schema1, rules(Profile::Schema1, 1));
    for event in 0..3 {
        let mut h = p.host();
        h.stop_at_hash = event == 0;
        h.stop_at_commit = event == 1;
        h.accept = event != 2;
        {
            let mut r = Receiver::open(&mut h, p.binding, &p.rows, &p.table).unwrap();
            assert_eq!(r.take(&p.frames[0]), Status::Refused);
        }
        assert_eq!((h.clears, h.shows), (1, usize::from(event != 0)));
    }
}

#[test]
fn expiry_and_stale_clear_are_scoped() {
    let mut p = page(Profile::Pictures, rules(Profile::Pictures, 1));
    let valid = p.binding;
    p.binding.deadline = Instant::now();
    denied(&p);
    p.binding.deadline = Instant::now() + Duration::from_secs(301);
    denied(&p);
    p.binding = valid;
    for newer in [
        None,
        Some(Binding {
            epoch: [8; 32],
            ..valid
        }),
        Some(Binding {
            generation: VERSION,
            ..valid
        }),
        Some(Binding {
            policy: [9; 32],
            ..valid
        }),
        Some(Binding {
            visit: Visit {
                visit: TRACKS[1],
                ..VISIT
            },
            ..valid
        }),
    ] {
        let mut h = p.host();
        {
            let mut r = Receiver::open(&mut h, p.binding, &p.rows, &p.table).unwrap();
            r.host.live.set(newer);
            assert_eq!(r.take(&p.frames[0]), Status::Refused);
        }
        assert_eq!((h.clears, h.shows), (1, 0));
        assert!(h.live.get() == newer);
    }
}

#[test]
fn replacement_after_presentation_clears_old_page_only() {
    let p = page(Profile::Pictures, rules(Profile::Pictures, 1));
    let successor = Binding {
        epoch: [8; 32],
        ..p.binding
    };
    let mut h = p.host();
    {
        let mut r = Receiver::open(&mut h, p.binding, &p.rows, &p.table).unwrap();
        assert_eq!(r.take(&p.frames[0]), Status::Presented);
        r.host.live.set(Some(successor));
        assert_eq!(r.take(&p.end), Status::Refused);
    }
    assert_eq!((h.clears, h.shows), (1, 1));
    assert!(h.live.get() == Some(successor));

    for i in 0..=16 {
        let mut terminal = p.end.clone();
        terminal[i] ^= 1;
        let mut h = p.host();
        {
            let mut r = Receiver::open(&mut h, p.binding, &p.rows, &p.table).unwrap();
            assert_eq!(r.take(&p.frames[0]), Status::Presented);
            assert_eq!(r.take(&terminal), Status::Refused);
        }
        assert_eq!((h.clears, h.shows), (1, 1));
    }
    let mut h = p.host();
    {
        let mut r = Receiver::open(&mut h, p.binding, &p.rows, &p.table).unwrap();
        assert_eq!(r.take(&p.frames[0]), Status::Presented);
        assert_eq!(r.take(&p.frames[0]), Status::Refused);
    }
    assert_eq!((h.clears, h.shows), (1, 1));
}

#[test]
fn ungrouped_missing_art_stays_absent() {
    for missing in [0, 1] {
        let mut rows = rules(Profile::Schema1, 2);
        rows[missing].display.art = None;
        let mut p = page(Profile::Schema1, rows);
        round_trip(&p);

        // A missing picture must have the empty digest, even if the
        // complete table hash matches the local host's opaque test ID.
        let start = TABLE + missing * ENTRY + 132;
        p.table[start..start + 32].copy_from_slice(&raw(COVER.pixels_sha256));
        denied(&p);
    }

    // The last document is valid and has no picture. Appending another
    // row's RGB and updating the byte count must not promote the page.
    let mut rows = rules(Profile::Schema1, 2);
    rows[1].display.art = None;
    let p = page(Profile::Schema1, rows);
    let mut extended = p.frames[1].clone();
    extended[12..14].copy_from_slice(&(RGB.len() as u16).to_be_bytes());
    extended.extend_from_slice(RGB);
    let mut h = p.host();
    {
        let mut r = Receiver::open(&mut h, p.binding, &p.rows, &p.table).unwrap();
        assert_eq!(r.take(&p.frames[0]), Status::Staged);
        assert_eq!(r.take(&extended), Status::Refused);
        assert_eq!(r.take(&p.frames[1]), Status::Refused);
    }
    assert_eq!((h.clears, h.shows), (1, 0));
}
