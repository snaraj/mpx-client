#![cfg(feature = "renderer")]

use mpx_client::contract::AudioFormat;
use mpx_client::playlist::{Prepared, Source};
use mpx_client::stream::{Channel, RangeReader, Request};
use std::io::{self, ErrorKind, Read, Seek, SeekFrom};
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};

const DETAIL: Prepared<'static> = Prepared {
    source: Source {
        server: std::num::NonZeroU64::MIN,
        library: "demo",
    },
    track: "test",
    sha256: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    bytes: 100_000,
};

#[derive(Clone, Copy, Debug)]
enum Mode {
    Normal,
    DenySecond,
    Denied,
    Changed,
    Interrupted,
    WrongRequest,
    WrongLibrary,
    Truncated,
    Oversize,
    Extra,
    WrongOffset,
    WrongDigest,
    Corrupted,
}

struct Peer<'a> {
    calls: &'a AtomicUsize,
    mode: Mode,
}

impl Channel<'static> for Peer<'_> {
    fn source(&self) -> Source<'static> {
        if matches!(self.mode, Mode::WrongLibrary) && self.calls.load(Ordering::Relaxed) > 0 {
            return Source {
                library: "other",
                ..DETAIL.source
            };
        }
        DETAIL.source
    }

    fn exchange(
        &mut self,
        mut req: Arc<Request<'static>>,
        frame: &mut [u8],
    ) -> io::Result<(Arc<Request<'static>>, usize)> {
        self.calls.fetch_add(1, Ordering::Relaxed);
        assert_eq!(req.detail, DETAIL);
        let count = req.count as usize;
        assert!((1..=65536).contains(&count));
        assert_eq!(frame.len(), count + 520);
        let mut offset = req.offset;
        let mut digest = req.detail.sha256;
        match self.mode {
            Mode::DenySecond if offset != 0 => return Err(ErrorKind::PermissionDenied.into()),
            Mode::Denied => return Err(ErrorKind::PermissionDenied.into()),
            Mode::Interrupted => return Err(ErrorKind::Interrupted.into()),
            Mode::Oversize => return Ok((req, usize::MAX)),
            Mode::Changed => {
                let changed = b"{\"error\":\"changed\",\"ok\":false}\n";
                frame[..changed.len()].copy_from_slice(changed);
                return Ok((req, changed.len()));
            }
            Mode::WrongRequest => req = Arc::new(Request { ..*req }),
            Mode::WrongOffset => offset += 1,
            Mode::WrongDigest => {
                digest = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
            }
            _ => {}
        }
        let mut out = &mut frame[..];
        use io::Write;
        out.write_all(b"\0MPX")?;
        out.write_all(&req.count.to_be_bytes())?;
        let (data, rest) = out.split_at_mut(count);
        data.fill(7);
        if matches!(self.mode, Mode::Corrupted) {
            data[count - 1] ^= 1;
        }
        out = rest;
        writeln!(
            out,
            r#"{{"ok":true,"result":{{"mime":"audio/wav","offset":{offset},"sha256":"{digest}","size":100000,"track":"test"}}}}"#
        )?;
        let remaining = out.len();
        let n = frame.len() - remaining;
        let written = match self.mode {
            Mode::Truncated => n - 1,
            Mode::Extra => n + 1,
            _ => n,
        };
        Ok((req, written))
    }

    fn verify(&self, req: &Request<'static>, data: &[u8]) -> bool {
        data.len() == req.count as usize && data.iter().all(|&byte| byte == 7)
    }
}

#[test]
fn a_bad_reply_is_terminal_and_leaves_the_destination_untouched() {
    for mode in [
        Mode::Denied,
        Mode::Changed,
        Mode::Interrupted,
        Mode::WrongRequest,
        Mode::WrongLibrary,
        Mode::Truncated,
        Mode::Oversize,
        Mode::Extra,
        Mode::WrongOffset,
        Mode::WrongDigest,
        Mode::Corrupted,
    ] {
        for sequential in [false, true] {
            let calls = AtomicUsize::new(0);
            let peer = Peer {
                calls: &calls,
                mode,
            };
            let (mut reader, _) = if sequential {
                let end = Instant::now() + Duration::from_secs(60);
                RangeReader::sequential(DETAIL, peer, AudioFormat::Wave, end)
            } else {
                RangeReader::new(DETAIL, peer)
            }
            .unwrap();
            let mut bytes = [42; 16];
            assert!(reader.read_exact(&mut bytes).is_err(), "{mode:?}");
            assert!(reader.read(&mut bytes).is_err());
            assert!(reader.rewind().is_err());
            assert_eq!(calls.load(Ordering::Relaxed), 1, "{mode:?}");
            assert_eq!(bytes, [42; 16], "{mode:?}");
        }
    }
}

#[test]
fn seek_and_eof_do_not_dispatch_reads() {
    let calls = AtomicUsize::new(0);
    let peer = || Peer {
        calls: &calls,
        mode: Mode::Normal,
    };
    for detail in [
        Prepared { bytes: 0, ..DETAIL },
        Prepared {
            bytes: u64::MAX,
            ..DETAIL
        },
        Prepared {
            sha256: "bad",
            ..DETAIL
        },
        Prepared {
            track: "",
            ..DETAIL
        },
        Prepared {
            source: Source {
                library: "other",
                ..DETAIL.source
            },
            ..DETAIL
        },
    ] {
        assert!(RangeReader::new(detail, peer()).is_err());
        let end = Instant::now() + Duration::from_secs(60);
        assert!(RangeReader::sequential(detail, peer(), AudioFormat::Wave, end).is_err());
    }
    let (mut reader, stop) = RangeReader::new(DETAIL, peer()).unwrap();
    assert_eq!(reader.read(&mut []).unwrap(), 0);
    assert!(reader.seek(SeekFrom::Start(u64::MAX)).is_err());
    assert!(reader.seek(SeekFrom::End(i64::MIN)).is_err());
    assert_eq!(reader.stream_position().unwrap(), 0);
    let mut bytes = vec![42; 100_000];
    assert_eq!(reader.read(&mut bytes).unwrap(), 65_536);
    assert!(bytes[65_536..].iter().all(|&b| b == 42));
    assert_eq!(reader.seek(SeekFrom::End(-1)).unwrap(), 99_999);
    assert_eq!(reader.read(&mut bytes).unwrap(), 1);
    assert_eq!(reader.read(&mut bytes).unwrap(), 0);
    reader.rewind().unwrap();
    stop.retire();
    stop.retire();
    assert!(reader.read(&mut bytes).is_err());
    assert_eq!(calls.load(Ordering::Relaxed), 2);
}

#[test]
fn a_later_denial_requires_discarding_the_partial_buffer() {
    let calls = AtomicUsize::new(0);
    let channel = Peer {
        calls: &calls,
        mode: Mode::DenySecond,
    };
    let (mut reader, _) = RangeReader::new(DETAIL, channel).unwrap();
    let mut bytes = vec![42; 80_000];
    assert_eq!(
        reader.read_exact(&mut bytes).unwrap_err().kind(),
        ErrorKind::PermissionDenied
    );
    assert!(bytes[..65_536].iter().all(|&b| b == 7));
    assert!(bytes[65_536..].iter().all(|&b| b == 42));
    assert!(reader.read(&mut bytes).is_err());
    assert_eq!(calls.load(Ordering::Relaxed), 2);
}
