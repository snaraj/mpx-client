use mpx_client::contract::{Attempt, AudioFormat, AudioRange, ReadError};

const RANGE: AudioRange<'static> = AudioRange {
    format: AudioFormat::Flac,
    track: "track-a",
    sha256: "2727c442fb7417aee389dbcc7b0e917d535b541d79e5874aaf14d906d524ad2b",
    size: 66,
    offset: 64,
    count: 8,
};
const PAYLOAD: &[u8] = b"XA";

// Only the checked-in canonical, sorted JSONL fixture uses this layout.
// Production inputs never pass through this fixture helper.
fn reply(name: &str) -> Vec<u8> {
    let prefix = format!(r#"{{"case":"{name}","#);
    let row = include_str!("../fixtures/alpha6.jsonl")
        .lines()
        .find(|line| line.starts_with(&prefix))
        .unwrap();
    let (_, body) = row.split_once(r#""reply":"#).unwrap();
    let (json, _) = body.split_once(r#","request":"#).unwrap();
    format!("{json}\n").into_bytes()
}

fn frame() -> Vec<u8> {
    [b"\0MPX\0\0\0\x02", PAYLOAD, &reply("short_eof")].concat()
}

#[test]
fn binary_bytes_do_not_delimit_frames() {
    let mut body = frame();
    body[8..10].copy_from_slice(b"\n\0");
    // Header and metadata still match. Only a whole-copy digest could
    // reject altered content, which is outside this framing check.
    assert_eq!(
        RANGE.read(&reply("audio"), |_, id| Attempt::Frame(id, &body)),
        Ok(b"\n\0".as_slice())
    );
    let wave = AudioRange {
        format: AudioFormat::Wave,
        ..RANGE
    };
    assert_eq!(
        wave.read(&reply("audio"), |_, id| Attempt::Frame(id, &body)),
        Err(ReadError::Mismatch)
    );
}

#[test]
fn short_last_block_retries_every_cut() {
    let good = frame();
    for cut in 0..good.len() {
        let mut frames = [&good[..cut], &good].into_iter();
        let result = RANGE.read(&reply("audio"), |request, id| {
            assert_eq!(request, RANGE);
            Attempt::Frame(id, frames.next().unwrap())
        });
        assert_eq!(result, Ok(PAYLOAD));
        assert_eq!(frames.len(), 0);
    }
    let mut attempts = 0;
    let result = RANGE.read(&reply("audio"), |_, id| {
        attempts += 1;
        Attempt::Frame(id, &good[..9])
    });
    assert_eq!(result, Err(ReadError::Truncated));
    assert_eq!(attempts, 2);
}

#[test]
fn bad_bindings_extra_data_or_changed_version_never_retry() {
    let good = frame();
    for i in (0..8).chain(8 + PAYLOAD.len()..good.len()) {
        let mut bad = good.clone();
        bad[i] ^= 1;
        let mut first = true;
        let result = RANGE.read(&reply("audio"), |_, id| {
            assert!(first);
            first = false;
            Attempt::Frame(id, &bad)
        });
        assert_eq!(result, Err(ReadError::Mismatch), "byte {i}");
    }
    let extra = [good.as_slice(), &reply("audio")].concat();
    assert_eq!(
        RANGE.read(&reply("audio"), |_, id| Attempt::Frame(id, &extra)),
        Err(ReadError::Mismatch)
    );
    let changed = reply("bad_hash");
    let mut frames = [changed.as_slice()].into_iter();
    assert_eq!(
        RANGE.read(&reply("audio"), |_, id| Attempt::Frame(
            id,
            frames.next().unwrap()
        )),
        Err(ReadError::Changed)
    );
}

#[test]
fn cancellation_and_invalid_requests_do_not_leak_bytes() {
    let mut first = true;
    assert_eq!(
        RANGE.read(&reply("audio"), |_, id| {
            if first {
                first = false;
                Attempt::Frame(id, b"\0MP")
            } else {
                Attempt::Cancelled
            }
        }),
        Err(ReadError::Cancelled)
    );
    assert_eq!(
        RANGE.read(
            b"{\"ok\":true,\"result\":\"MPX2\"}\n",
            |_, _| unreachable!()
        ),
        Err(ReadError::UnsupportedVersion)
    );
    for invalid in [
        AudioRange { count: 0, ..RANGE },
        AudioRange {
            count: 1_048_577,
            ..RANGE
        },
        AudioRange {
            offset: u64::MAX,
            ..RANGE
        },
        AudioRange { track: "", ..RANGE },
        AudioRange {
            sha256: "",
            ..RANGE
        },
    ] {
        assert_eq!(
            invalid.read(&reply("audio"), |_, _| unreachable!()),
            Err(ReadError::InvalidRequest)
        );
    }
}

#[test]
fn a_retired_attempt_cannot_satisfy_an_identical_read() {
    let good = frame();
    let mut late = None;
    let first = RANGE.read(&reply("audio"), |_, id| {
        late = Some(Attempt::Frame(id, &good));
        Attempt::Cancelled
    });
    assert_eq!(first, Err(ReadError::Cancelled));
    let second = RANGE.read(&reply("audio"), |_, _| late.take().unwrap());
    assert_eq!(second, Err(ReadError::Retired));

    let retry = RANGE.read(&reply("audio"), |_, id| {
        if let Some(stale) = late.take() {
            return stale;
        }
        late = Some(Attempt::Frame(id.clone(), &good));
        Attempt::Frame(id, &good[..9])
    });
    assert_eq!(retry, Err(ReadError::Retired));
}
