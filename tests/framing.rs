use mpx_client::contract::{AudioFormat, AudioRange};
use mpx_client::framing::{Framer, Reply};

const PROBE: usize = 65_536;
const MIB: usize = 1_048_576;
const END: AudioRange<'static> = AudioRange {
    format: AudioFormat::Flac,
    track: "track-a",
    sha256: "2727c442fb7417aee389dbcc7b0e917d535b541d79e5874aaf14d906d524ad2b",
    size: 66,
    offset: 64,
    count: 8,
};

// Extract the reply only from our pinned, compact JSONL test layout.
fn reply(row: &str) -> Vec<u8> {
    let (_, rest) = row.split_once(r#""reply":"#).unwrap();
    let (line, _) = rest.split_once(r#","request":"#).unwrap();
    format!("{line}\n").into_bytes()
}

fn splits(kind: fn() -> Reply<'static>, limit: usize, wire: &[u8]) {
    let mut dst = vec![0xaa; limit];
    let ptr = dst.as_ptr();
    for cut in 0..wire.len() {
        let (prefix, suffix) = wire.split_at(cut);
        for outcome in 0..4 {
            let mut f = Framer::new(kind(), &mut dst).unwrap();
            if !prefix.is_empty() {
                assert_eq!(f.push(prefix, false), Ok(None));
            }
            assert_eq!(f.remaining(), limit - cut);
            match outcome {
                0 => {
                    let frame = f.push(suffix, false).unwrap().unwrap();
                    assert_eq!(frame.as_ptr(), ptr);
                    assert_eq!(frame, wire);
                }
                1 => f.cancel(),
                2 => assert!(f.push(&[], true).is_err()),
                _ => assert!(f.push(suffix, true).is_err()),
            }
            assert_eq!(f.remaining(), 0);
            assert!(f.push(suffix, false).is_err());
        }
    }
    let mut f = Framer::new(kind(), &mut dst).unwrap();
    for byte in wire[..wire.len() - 1].chunks(1) {
        assert_eq!(f.push(byte, false), Ok(None));
    }
    assert_eq!(f.push(b"\n", false), Ok(Some(wire)));
}

#[test]
fn fixture_replies_at_every_split_with_eof_and_cancellation() {
    let lines = include_str!("../fixtures/listener-v1.jsonl");
    for row in [5, 30] {
        splits(
            || Reply::Probe,
            PROBE,
            &reply(lines.lines().nth(row - 1).unwrap()),
        );
    }
    splits(|| Reply::Catalog, MIB, "{\"title\":\"Été\"}\n".as_bytes());
    let row = include_str!("../fixtures/alpha6.jsonl")
        .lines()
        .find(|s| s.starts_with(r#"{"case":"short_eof","#))
        .unwrap();
    // Request eight bytes, receive just the final two.
    let mut wire = b"\0MPX\0\0\0\x02XA".to_vec();
    wire.extend(reply(row));
    splits(|| Reply::Audio(END), 8 + 2 + 512, &wire);
}

#[test]
fn binary_body_can_contain_control_bytes_and_apparent_replies() {
    const RANGE: AudioRange<'static> = AudioRange {
        offset: 1,
        count: 8,
        ..END
    };
    let wire = b"\0MPX\0\0\0\x08\n\r\0{}\n\0\n{}\n";
    splits(|| Reply::Audio(RANGE), 8 + 8 + 512, wire);
    let mut dst = [0; 8 + 8 + 512];
    for index in 0..8 {
        let mut bad = *wire;
        bad[index] ^= 1;
        let mut f = Framer::new(Reply::Audio(RANGE), &mut dst).unwrap();
        assert!(f.push(&bad[..8], false).is_err());
        assert_eq!(f.remaining(), 0);
        assert!(f.push(wire, false).is_err());
    }
    let mut f = Framer::new(Reply::Audio(RANGE), &mut dst).unwrap();
    assert!(
        f.push(b"{\"error\":\"changed\",\"ok\":false}\n", false)
            .is_err()
    );
}

#[test]
fn empty_or_invalid_text_and_suffixes_retire_the_exchange() {
    for audio in [false, true] {
        let mut dst = vec![0; PROBE];
        for bad in [
            b"".as_slice(),
            b"\n",
            b" \t\n",
            b"{}\r\n",
            b"{}\0\n",
            b"{}\n{}",
            b"{}\n\n",
        ] {
            let kind = if audio {
                Reply::Audio(END)
            } else {
                Reply::Probe
            };
            let mut f = Framer::new(kind, &mut dst).unwrap();
            if audio {
                assert_eq!(f.push(b"\0MPX\0\0\0\x02XA", false), Ok(None));
            }
            assert!(f.push(bad, false).is_err());
            assert_eq!(f.remaining(), 0);
            assert!(f.push(b"{}\n", false).is_err());
        }
    }
}

#[test]
fn aggregate_limits_include_the_final_lf_even_with_extra_storage() {
    let range = AudioRange {
        size: MIB as u64,
        offset: 0,
        count: MIB as u32,
        ..END
    };
    for (header, limit) in [(0, PROBE), (0, MIB), (8 + MIB, 8 + MIB + 512)] {
        let kind = || match limit {
            PROBE => Reply::Probe,
            MIB => Reply::Catalog,
            _ => Reply::Audio(range),
        };
        let mut wire = vec![b'x'; limit];
        if header != 0 {
            wire[..8].copy_from_slice(b"\0MPX\0\x10\0\0");
            wire[8..header].fill(b'\n');
        }
        wire[limit - 1] = b'\n';
        let mut dst = vec![0; limit + 1];
        assert!(Framer::new(kind(), &mut dst[..limit - 1]).is_err());
        for tail in [b"\n".as_slice(), b"x", b"x\n"] {
            let mut f = Framer::new(kind(), &mut dst).unwrap();
            assert_eq!(f.remaining(), limit);
            assert_eq!(f.push(&wire[..limit - 1], false), Ok(None));
            assert_eq!(f.remaining(), 1);
            if tail == b"\n" {
                assert_eq!(f.push(tail, false), Ok(Some(wire.as_slice())));
            } else {
                assert!(f.push(tail, false).is_err());
            }
            assert_eq!(f.remaining(), 0);
        }
    }
}

#[test]
fn synthetic_observer_ranges_obey_their_individual_bounds() {
    // Three offline trial shapes. The ordinary player uses smaller blocks.
    for (offset, count, expected) in [
        (123, 237, 237_u32),
        (705_607, 64, 37),
        (0, 705_644, 705_644),
    ] {
        let range = AudioRange {
            format: AudioFormat::Wave,
            size: 705_644,
            offset,
            count,
            ..END
        };
        let mut dst = vec![0; 8 + expected as usize + 512];
        let mut f = Framer::new(Reply::Audio(range), &mut dst).unwrap();
        assert_eq!(f.push(b"\0MPX", false), Ok(None));
        assert_eq!(f.push(&expected.to_be_bytes(), false), Ok(None));
        let data = vec![b'\n'; expected as usize];
        for part in data.chunks(16_384) {
            assert_eq!(f.push(part, false), Ok(None));
        }
        assert_eq!(f.remaining(), 512);
        let frame = f.push(b"{}\n", false).unwrap().unwrap();
        assert_eq!(&frame[8..frame.len() - 3], data);
    }
}

#[test]
fn invalid_range_is_rejected_before_receiving() {
    let mut dst = vec![0; MIB + 520];
    for range in [
        AudioRange { count: 0, ..END },
        AudioRange {
            count: 1_048_577,
            ..END
        },
        AudioRange {
            offset: END.size,
            ..END
        },
        AudioRange {
            offset: u64::MAX,
            ..END
        },
        AudioRange { track: "", ..END },
        AudioRange { sha256: "", ..END },
    ] {
        assert!(Framer::new(Reply::Audio(range), &mut dst).is_err());
    }
}
