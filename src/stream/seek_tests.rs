use super::*;
use std::cell::{Cell, RefCell};
use std::io::Write;
use std::time::Duration;

#[derive(Default)]
struct Peer {
    stale: Cell<bool>,
    counts: RefCell<Vec<u32>>,
}

impl Peer {
    fn session(&self, bytes: usize, start: u64) -> (DecodeSession<'static, &Self>, Retire) {
        let detail = Prepared {
            source: self.source(),
            track: "copy",
            sha256: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            bytes: bytes as u64,
        };
        let end = Instant::now() + Duration::from_secs(60);
        let (session, stop) = DecodeSession::new(detail, self, AudioFormat::Flac, end).unwrap();
        (session.native_flac(start, 44_100), stop)
    }
}

impl Channel<'static> for &Peer {
    fn source(&self) -> Source<'static> {
        Source {
            server: std::num::NonZeroU64::MIN,
            library: if self.stale.get() { "other" } else { "demo" },
        }
    }

    fn exchange(
        &mut self,
        req: Arc<Request<'static>>,
        frame: &mut [u8],
    ) -> io::Result<(Arc<Request<'static>>, usize)> {
        self.counts.borrow_mut().push(req.count);
        let size = frame.len();
        let mut out = frame;
        out.write_all(b"\0MPX")?;
        out.write_all(&req.count.to_be_bytes())?;
        let (payload, mut out) = out.split_at_mut(req.count as usize);
        for (i, byte) in payload.iter_mut().enumerate() {
            *byte = ((req.offset + i as u64) % 251) as u8;
        }
        writeln!(
            out,
            r#"{{"ok":true,"result":{{"mime":"audio/flac","offset":{},"sha256":"{}","size":{},"track":"copy"}}}}"#,
            req.offset, req.detail.sha256, req.detail.bytes
        )?;
        Ok((req, size - out.len()))
    }

    fn verify(&self, req: &Request<'static>, bytes: &[u8]) -> bool {
        let expected = (req.offset..).map(|i| (i % 251) as u8);
        bytes.len() == req.count as usize && bytes.iter().copied().eq(expected.take(bytes.len()))
    }
}

#[test]
fn seek_floor_tracks_frames_without_losing_buffered_input() {
    let normal = [32_768_u32; 6];
    let seek = [65_536, 65_536, 32_768, 32_768];
    for (start, expected) in [
        (0, &normal[..]),
        (44_099, &normal),
        (44_100, &seek),
        (44_101, &seek),
        (44_100, &[65_536, 1]),
        (44_100, &[32_768, 32_768]),
        (44_100, &[7]),
    ] {
        let peer = Peer::default();
        let bytes = expected.iter().sum::<u32>() as usize;
        let (session, _) = peer.session(bytes, start);
        let mut data = vec![0; bytes];
        let (bits, stride) = if start == 44_101 { (24, 6) } else { (16, 4) };
        let decode = |input: &mut dyn Read, output: &mut dyn Write| {
            // The two-frame callback crosses 44,100 and ends exactly at 44,101.
            let mut offset = 0;
            for (end, frames) in [(1, 44_099), (65_537.min(bytes), 2), (bytes, 1)] {
                for chunk in data[offset..end].chunks_mut(511) {
                    input.read_exact(chunk)?;
                }
                output.write_all(&vec![0; frames * stride])?;
                offset = end;
            }
            Ok(44_102)
        };
        let drain = session
            .run(2, bits, Some(44_102), decode, |_| Ok(()))
            .unwrap();
        assert_eq!(drain.check().unwrap(), 44_102);
        assert_eq!(peer.counts.borrow().as_slice(), expected);
        assert!(data.iter().enumerate().all(|(i, &b)| b == (i % 251) as u8));
    }
}

#[test]
fn stale_or_retired_seek_cannot_release_buffered_bytes() {
    for frames in [44_099, 44_100] {
        for drift in [true, false] {
            let peer = Peer::default();
            let (session, stop) = peer.session(65_537, 44_100);
            let decode = |input: &mut dyn Read, output: &mut dyn Write| {
                input.read_exact(&mut [0])?;
                output.write_all(&vec![0; frames * 4])?;
                if drift {
                    peer.stale.set(true);
                } else {
                    stop.retire();
                }
                let mut next = [42];
                let error = input.read(&mut next).unwrap_err();
                assert_eq!(next, [42]);
                Err(error)
            };
            let result = session.run(2, 16, Some(44_101), decode, |_| Ok(()));
            assert!(result.is_err() && stop.check().is_err());
            assert_eq!(*peer.counts.borrow(), [65_536]);
        }
    }
}
