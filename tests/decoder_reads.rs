#![cfg(feature = "renderer")]

use mpx_client::contract::AudioFormat::{Flac, Wave};
use mpx_client::playlist::{Prepared, Source};
use mpx_client::stream::{Channel, DecodeSession, RangeReader, Request, Retire};
use std::cell::{Cell, OnceCell, RefCell};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::sync::Arc;
use std::time::{Duration, Instant};

fn deadline() -> Instant {
    Instant::now() + Duration::from_secs(60)
}

const DETAIL: Prepared<'static> = Prepared {
    source: Source {
        server: std::num::NonZeroU64::MIN,
        library: "demo",
    },
    track: "copy",
    sha256: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    bytes: 65_543,
};

struct Peer {
    source: Cell<Source<'static>>,
    calls: RefCell<Vec<(u64, u32)>>,
    mime: &'static str,
    corrupt_tail: bool,
    retire_during_verify: OnceCell<Retire>,
    original: Vec<u8>,
}

impl Peer {
    fn new(mime: &'static str) -> Self {
        Self {
            source: Cell::new(DETAIL.source),
            calls: RefCell::new(Vec::new()),
            mime,
            corrupt_tail: false,
            retire_during_verify: OnceCell::new(),
            original: (0..DETAIL.bytes).map(|i| (i % 251) as u8).collect(),
        }
    }

    fn expected(&self, req: &Request<'_>) -> &[u8] {
        let start = req.offset as usize;
        &self.original[start..start + req.count as usize]
    }
}

impl Channel<'static> for &Peer {
    fn source(&self) -> Source<'static> {
        self.source.get()
    }

    fn exchange(
        &mut self,
        req: Arc<Request<'static>>,
        frame: &mut [u8],
    ) -> io::Result<(Arc<Request<'static>>, usize)> {
        assert_eq!(req.detail, DETAIL);
        assert!((1..=65_536).contains(&req.count));
        self.calls.borrow_mut().push((req.offset, req.count));
        let capacity = frame.len();
        let mut out = &mut frame[..];
        out.write_all(b"\0MPX")?;
        out.write_all(&req.count.to_be_bytes())?;
        out.write_all(self.expected(&req))?;
        writeln!(
            out,
            r#"{{"ok":true,"result":{{"mime":"{}","offset":{},"sha256":"{}","size":{},"track":"copy"}}}}"#,
            self.mime, req.offset, DETAIL.sha256, DETAIL.bytes
        )?;
        let n = capacity - out.len();
        if self.corrupt_tail {
            frame[7 + req.count as usize] ^= 1;
        }
        Ok((req, n))
    }

    fn verify(&self, req: &Request<'static>, data: &[u8]) -> bool {
        if let Some(stop) = self.retire_during_verify.get() {
            stop.retire();
        }
        data == self.expected(req)
    }
}

#[test]
fn small_reads_share_whole_verified_ranges_and_clip_the_last() {
    for (format, mime) in [(Flac, "audio/flac"), (Wave, "audio/wav")] {
        let peer = Peer::new(mime);
        let (mut reader, _) = RangeReader::sequential(DETAIL, &peer, format, deadline()).unwrap();
        assert_eq!(reader.read(&mut []).unwrap(), 0);
        assert!(peer.calls.borrow().is_empty());
        let mut bytes = vec![0; peer.original.len()];
        for chunk in bytes.chunks_mut(13) {
            reader.read_exact(chunk).unwrap();
        }
        assert_eq!(bytes, peer.original);
        assert_eq!(reader.read(&mut [0]).unwrap(), 0);
        assert_eq!(
            *peer.calls.borrow(),
            [(0, 32_768), (32_768, 32_768), (65_536, 7)]
        );
    }
}

#[test]
fn relative_seek_uses_consumed_position_and_discards_unread_bytes() {
    let peer = Peer::new("audio/flac");
    let (mut reader, _) = RangeReader::sequential(DETAIL, &peer, Flac, deadline()).unwrap();
    reader.read_exact(&mut [0; 17]).unwrap();
    assert_eq!(reader.stream_position().unwrap(), 17);
    for position in [
        SeekFrom::Start(DETAIL.bytes + 1),
        SeekFrom::Current(-18),
        SeekFrom::End(1),
    ] {
        assert_eq!(
            reader.seek(position).unwrap_err().kind(),
            io::ErrorKind::InvalidInput
        );
        assert_eq!(reader.stream_position().unwrap(), 17);
    }
    reader.read_exact(&mut [0; 1]).unwrap();
    assert_eq!(reader.seek(SeekFrom::Current(-6)).unwrap(), 12);
    let mut next = [0; 4];
    reader.read_exact(&mut next).unwrap();
    assert_eq!(next, peer.original[12..16]);
    assert_eq!(reader.seek(SeekFrom::Start(77)).unwrap(), 77);
    reader.read_exact(&mut next).unwrap();
    assert_eq!(next, peer.original[77..81]);
    assert_eq!(reader.seek(SeekFrom::End(0)).unwrap(), DETAIL.bytes);
    assert_eq!(reader.read(&mut next).unwrap(), 0);
    assert_eq!(
        *peer.calls.borrow(),
        [(0, 32_768), (12, 32_768), (77, 32_768)]
    );
}

#[test]
fn large_reads_are_bounded_and_the_default_reader_still_requests_exact_bytes() {
    let peer = Peer::new("audio/wav");
    let (mut exact, _) = RangeReader::new(DETAIL, &peer).unwrap();
    exact.read_exact(&mut [0; 3]).unwrap();
    let (mut reader, _) = RangeReader::sequential(DETAIL, &peer, Wave, deadline()).unwrap();
    let mut dst = vec![0; peer.original.len()];
    reader.read_exact(&mut dst).unwrap();
    assert_eq!(dst, peer.original);
    assert_eq!(*peer.calls.borrow(), [(0, 3), (0, 65_536), (65_536, 7)]);
}

#[test]
fn wrong_mime_or_corruption_beyond_the_requested_prefix_releases_nothing() {
    for (format, mime, corrupt) in [
        (Wave, "audio/flac", false),
        (Flac, "audio/wav", false),
        (Flac, "audio/flac", true),
    ] {
        let mut peer = Peer::new(mime);
        peer.corrupt_tail = corrupt;
        let (mut reader, _) = RangeReader::sequential(DETAIL, &peer, format, deadline()).unwrap();
        let mut dst = [42];
        assert!(reader.read(&mut dst).is_err());
        assert!(reader.read(&mut dst).is_err());
        assert_eq!(dst, [42]);
        assert_eq!(*peer.calls.borrow(), [(0, 32_768)]);
    }
}

#[test]
fn buffered_bytes_cannot_outlive_their_source_or_grant() {
    for drift in [
        None,
        Some(Source {
            library: "other",
            ..DETAIL.source
        }),
        Some(Source {
            server: std::num::NonZeroU64::MAX,
            ..DETAIL.source
        }),
    ] {
        let peer = Peer::new("audio/flac");
        let (mut reader, stop) = RangeReader::sequential(DETAIL, &peer, Flac, deadline()).unwrap();
        reader.read_exact(&mut [0; 1]).unwrap();
        if let Some(source) = drift {
            peer.source.set(source);
        } else {
            stop.retire();
        }
        let mut dst = [42; 4];
        assert!(reader.read(&mut dst).is_err());
        peer.source.set(DETAIL.source);
        assert!(reader.read(&mut dst).is_err());
        assert!(reader.rewind().is_err());
        assert_eq!(dst, [42; 4]);
        assert_eq!(*peer.calls.borrow(), [(0, 32_768)]);
    }
}

#[test]
fn expired_start_or_retirement_during_verification_cannot_deliver_a_prefix() {
    let peer = Peer::new("audio/flac");
    assert!(RangeReader::sequential(DETAIL, &peer, Flac, Instant::now()).is_err());
    assert!(peer.calls.borrow().is_empty());
    let (mut reader, stop) = RangeReader::sequential(DETAIL, &peer, Flac, deadline()).unwrap();
    assert!(peer.retire_during_verify.set(stop).is_ok());
    let mut dst = [42; 17];
    for _ in 0..2 {
        assert_eq!(
            reader.read(&mut dst).unwrap_err().kind(),
            io::ErrorKind::BrokenPipe
        );
        assert_eq!(dst, [42; 17]);
    }
    assert_eq!(*peer.calls.borrow(), [(0, 32_768)]);
}

// Stand in for a decoder consuming the source and emitting stereo PCM16.
fn read_source(input: &mut dyn Read, expected: &[u8]) -> io::Result<()> {
    let mut bytes = vec![0; expected.len()];
    input.read_exact(&mut bytes)?;
    assert_eq!(bytes, expected);
    Ok(())
}

#[test]
fn complete_decode_keeps_the_grant_active_for_drain() {
    for expected in [Some(2), None] {
        let peer = Peer::new("audio/flac");
        let (session, stop) = DecodeSession::new(DETAIL, &peer, Flac, deadline()).unwrap();
        let mut pcm = Vec::new();
        let result = session.run(
            2,
            16,
            expected,
            |input, output| {
                read_source(input, &peer.original)?;
                output.write_all(&[1])?;
                output.write_all(&[2, 3, 4, 5, 6, 7, 8])?;
                Ok(2)
            },
            |block| {
                assert_eq!(block.len() % 4, 0);
                pcm.write_all(block)
            },
        );
        let drain = result.unwrap();
        assert_eq!(drain.check().unwrap(), 2);
        assert_eq!(pcm, [1, 2, 3, 4, 5, 6, 7, 8]);
        stop.check().unwrap();
        if expected.is_none() {
            peer.source.set(Source {
                library: "replacement",
                ..DETAIL.source
            });
            assert!(drain.check().is_err());
            assert!(stop.check().is_err());
        }
        drop(drain);
        assert!(stop.check().is_err());
    }
}

#[test]
fn verified_prefetch_does_not_count_as_consumed_input() {
    let peer = Peer::new("audio/flac");
    let (session, stop) = DecodeSession::new(DETAIL, &peer, Flac, deadline()).unwrap();
    let result = session.run(
        2,
        16,
        None,
        |input, output| {
            read_source(input, &peer.original[..peer.original.len() - 1])?;
            output.write_all(&[0; 4])?;
            Ok(1)
        },
        |_| Ok(()),
    );
    assert_eq!(*peer.calls.borrow(), [(0, 65_536), (65_536, 7)]);
    assert!(result.is_err() && stop.check().is_err());
}

#[test]
fn abandoned_session_and_output_without_input_retire_without_a_request() {
    let peer = Peer::new("audio/flac");
    let (unused, old) = DecodeSession::new(DETAIL, &peer, Flac, deadline()).unwrap();
    let (session, current) = DecodeSession::new(DETAIL, &peer, Flac, deadline()).unwrap();
    drop(unused);
    assert!(old.check().is_err());
    current.check().unwrap();
    let result = session.run(
        1,
        16,
        None,
        |_, output| {
            output.write_all(&[0, 0])?;
            Ok(1)
        },
        |_| panic!("unexpected output without a single input byte"),
    );
    assert_eq!(result.err().unwrap().kind(), io::ErrorKind::InvalidData);
    assert!(current.check().is_err());
    assert!(peer.calls.borrow().is_empty());
}

#[test]
fn source_change_before_a_buffered_write_prevents_admission() {
    let peer = Peer::new("audio/flac");
    let (session, stop) = DecodeSession::new(DETAIL, &peer, Flac, deadline()).unwrap();
    let result = session.run(
        2,
        16,
        None,
        |input, output| {
            read_source(input, &peer.original)?;
            peer.source.set(Source {
                server: std::num::NonZeroU64::MAX,
                ..DETAIL.source
            });
            output.write_all(&[0; 4])?;
            Ok(1)
        },
        |_| panic!("switched source reached output"),
    );
    assert_eq!(result.err().unwrap().kind(), io::ErrorKind::InvalidData);
    assert!(stop.check().is_err());
}

#[test]
fn retirement_after_input_blocks_new_and_split_frames() {
    for prefix in [0, 3] {
        let peer = Peer::new("audio/flac");
        let (session, stop) = DecodeSession::new(DETAIL, &peer, Flac, deadline()).unwrap();
        let result = session.run(
            2,
            16,
            Some(1),
            |input, output| {
                read_source(input, &peer.original)?;
                let frame = [0; 4];
                output.write_all(&frame[..prefix])?;
                stop.retire();
                output.write_all(&frame[prefix..])?;
                Ok(1)
            },
            |_| panic!("retired frame reached output"),
        );
        assert!(result.is_err() && stop.check().is_err());
    }
}

#[test]
fn consumer_retiring_on_interrupted_is_never_retried() {
    let peer = Peer::new("audio/flac");
    let (session, stop) = DecodeSession::new(DETAIL, &peer, Flac, deadline()).unwrap();
    let mut calls = 0;
    let result = session.run(
        2,
        16,
        Some(1),
        |input, output| {
            read_source(input, &peer.original)?;
            output.write_all(&[0; 4])?;
            Ok(1)
        },
        |_| {
            calls += 1;
            assert_eq!(calls, 1);
            stop.retire();
            Err(io::ErrorKind::Interrupted.into())
        },
    );
    assert_eq!(calls, 1);
    assert_ne!(result.err().unwrap().kind(), io::ErrorKind::Interrupted);
    assert!(stop.check().is_err());
}

#[test]
fn a_delivered_frame_is_not_proof_of_completion() {
    for (expected, decoded, change_source) in [
        (None, Err(io::ErrorKind::InvalidData.into()), false),
        (None, Ok(2), false),
        (Some(2), Ok(1), false),
        (Some(1), Ok(1), true),
    ] {
        let peer = Peer::new("audio/flac");
        let (session, stop) = DecodeSession::new(DETAIL, &peer, Flac, deadline()).unwrap();
        let mut pcm = Vec::new();
        let result = session.run(
            2,
            16,
            expected,
            |input, output| {
                read_source(input, &peer.original)?;
                output.write_all(&[1, 2, 3, 4])?;
                if change_source {
                    peer.source.set(Source {
                        library: "other",
                        ..DETAIL.source
                    });
                }
                decoded
            },
            |block| pcm.write_all(block),
        );
        assert_eq!(pcm, [1, 2, 3, 4]);
        assert!(result.is_err() && stop.check().is_err());
    }
}
