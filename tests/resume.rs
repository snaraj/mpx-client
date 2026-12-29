#![cfg(feature = "renderer")]

use mpx_client::playlist::{Prepared, Source};
use mpx_client::stream::resume::{
    Authorized, Error, Grant, MAX_BYTES, Selection, Stop, Ticket, Worker,
};
use mpx_client::stream::{Channel, Request};
use std::io::{self, ErrorKind, Write};
use std::num::NonZeroU64;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

const HASH: &str = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const OTHER: &str = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";

struct Fixture {
    media: Vec<u8>,
    calls: Mutex<Vec<(u64, u32)>>,
}

impl Fixture {
    fn new(rate: u32, bits: u16, frames: u32) -> Self {
        let stride = bits / 4;
        let size = frames * u32::from(stride);
        let mut media = b"RIFF".to_vec();
        media.extend((36 + size).to_le_bytes());
        media.extend(b"WAVEfmt \x10\0\0\0\x01\0\x02\0");
        media.extend(rate.to_le_bytes());
        media.extend((rate * u32::from(stride)).to_le_bytes());
        media.extend(stride.to_le_bytes());
        media.extend(bits.to_le_bytes());
        media.extend(b"data");
        media.extend(size.to_le_bytes());
        media.extend((0..size).map(|n| (n.wrapping_mul(29) % 251) as u8));
        Self {
            media,
            calls: Mutex::default(),
        }
    }

    fn selection(&self) -> Selection<'static> {
        Selection {
            device: NonZeroU64::MIN,
            session: 2,
            publication: HASH,
            version: HASH,
            detail: Prepared {
                source: Source {
                    server: NonZeroU64::MIN,
                    library: "demo",
                },
                track: "copy",
                sha256: HASH,
                bytes: self.media.len() as u64,
            },
        }
    }

    fn peer(&self, serial: u64, fault: Fault) -> Peer<'_> {
        Peer {
            fixture: self,
            grant: Grant {
                selection: self.selection(),
                serial: NonZeroU64::new(serial).unwrap(),
                deadline: Instant::now() + Duration::from_secs(60),
            },
            fault,
        }
    }
}

enum Fault {
    None,
    Abort(ErrorKind),
    Short,
    Change,
    Revoke(Stop),
    ConfirmDuringRead(Stop, Arc<Mutex<Option<Ticket>>>),
}

struct Peer<'a> {
    fixture: &'a Fixture,
    grant: Grant<'static>,
    fault: Fault,
}

impl Authorized<'static> for Peer<'_> {
    fn grant(&self) -> Grant<'static> {
        self.grant
    }
}

impl Channel<'static> for Peer<'_> {
    fn source(&self) -> Source<'static> {
        self.grant.selection.detail.source
    }

    fn exchange(
        &mut self,
        request: Arc<Request<'static>>,
        frame: &mut [u8],
    ) -> io::Result<(Arc<Request<'static>>, usize)> {
        assert_eq!(request.detail, self.grant.selection.detail);
        let offset = request.offset;
        let count = request.count;
        assert!((1..=MAX_BYTES as u32).contains(&count));
        self.fixture.calls.lock().unwrap().push((offset, count));
        let start = offset as usize;
        let mut out = &mut frame[..];
        out.write_all(b"\0MPX")?;
        out.write_all(&count.to_be_bytes())?;
        out.write_all(&self.fixture.media[start..start + count as usize])?;
        let size = request.detail.bytes;
        writeln!(
            out,
            r#"{{"ok":true,"result":{{"mime":"audio/wav","offset":{offset},"sha256":"{HASH}","size":{size},"track":"copy"}}}}"#
        )?;
        let left = out.len();
        let len = frame.len() - left;
        if offset >= 44 {
            match &self.fault {
                Fault::None => {}
                Fault::Abort(kind) => {
                    frame[len / 2..].fill(0);
                    return Err((*kind).into());
                }
                Fault::Short => return Ok((request, len - 1)),
                Fault::Change => self.grant.selection.version = OTHER,
                Fault::Revoke(stop) => stop.revoke(),
                Fault::ConfirmDuringRead(stop, slot) => {
                    if let Some(ticket) = slot.lock().unwrap().take() {
                        stop.confirm(&ticket, 1_337).unwrap();
                        return Err(ErrorKind::ConnectionReset.into());
                    }
                }
            }
        }
        Ok((request, len))
    }

    fn verify(&self, request: &Request<'static>, payload: &[u8]) -> bool {
        let start = request.offset as usize;
        payload == &self.fixture.media[start..start + request.count as usize]
    }
}

#[test]
fn restart_discards_pending_and_unplayed_frames_and_preserves_samples() {
    let fixture = Fixture::new(44_100, 16, 100_003);
    let (mut worker, _) = Worker::new(fixture.selection());
    worker.connect(fixture.peer(1, Fault::None)).unwrap();
    let initial = worker.stage().unwrap().unwrap();
    assert_eq!(initial.bytes(), 70_560);
    let mut first = vec![0; initial.bytes()];
    let stale = worker.commit(&initial, &mut first).unwrap();
    let staged = worker.stage().unwrap().unwrap();
    let mut untouched = vec![77; staged.bytes()];
    assert_eq!(
        worker.commit(&staged, &mut untouched).err(),
        Some(Error::QueueFull)
    );
    assert!(untouched.iter().all(|&x| x == 77));
    worker.confirm(&stale, 1_003).unwrap();
    worker.disconnect().unwrap();
    assert_eq!(worker.confirmed(), 1_003);
    let mut output = first[..1_003 * 4].to_vec();
    for (serial, kind) in [
        (2, ErrorKind::UnexpectedEof),
        (3, ErrorKind::ConnectionReset),
        (4, ErrorKind::TimedOut),
    ] {
        worker
            .connect(fixture.peer(serial, Fault::Abort(kind)))
            .unwrap();
        assert_eq!(worker.stage().err(), Some(Error::Disconnected));
        assert_eq!(worker.confirmed(), 1_003);
        assert_eq!(worker.stage().err(), Some(Error::Disconnected));
    }
    worker.connect(fixture.peer(5, Fault::None)).unwrap();
    let resumed = worker.stage().unwrap().unwrap();
    assert_eq!(
        worker.commit(&initial, &mut first).err(),
        Some(Error::Invalid)
    );
    let fresh = worker.commit(&resumed, &mut first).unwrap();
    assert_eq!(worker.confirm(&stale, 1_004), Err(Error::Invalid));
    worker.confirm(&fresh, fresh.frames().end).unwrap();
    output.extend(first);
    while let Some(batch) = worker.stage().unwrap() {
        let mut data = vec![0; batch.bytes()];
        let ticket = worker.commit(&batch, &mut data).unwrap();
        worker.confirm(&ticket, ticket.frames().end).unwrap();
        output.extend(data);
    }
    assert_eq!(worker.confirmed(), 100_003);
    assert_eq!(output, fixture.media[44..]);
    let calls = fixture.calls.lock().unwrap();
    assert_eq!(calls[0..2], [(0, 64), (44, 70_560)]);
    assert_eq!(
        calls
            .iter()
            .filter(|&&(offset, _)| offset == 44 + 1_003 * 4)
            .count(),
        4
    );
}

#[test]
fn withdrawal_before_during_and_after_a_read_is_terminal() {
    let fixture = Fixture::new(44_100, 16, 88_200);
    for step in 0..4 {
        let (mut worker, stop) = Worker::new(fixture.selection());
        worker
            .connect(fixture.peer(1, Fault::Revoke(stop.clone())))
            .unwrap();
        if step != 1 {
            worker.disconnect().unwrap();
            if step != 0 {
                worker.connect(fixture.peer(2, Fault::None)).unwrap();
            }
        }
        match step {
            0 => stop.revoke(),
            1 => assert_eq!(worker.stage().err(), Some(Error::Revoked)),
            _ => {
                let pending = worker.stage().unwrap().unwrap();
                let mut output = vec![88; pending.bytes()];
                if step == 2 {
                    stop.revoke();
                    assert_eq!(
                        worker.commit(&pending, &mut output).err(),
                        Some(Error::Revoked)
                    );
                    assert!(output.iter().all(|&x| x == 88));
                } else {
                    let ticket = worker.commit(&pending, &mut output).unwrap();
                    stop.revoke();
                    assert_eq!(worker.confirm(&ticket, 1), Err(Error::Revoked));
                }
                assert_eq!(worker.disconnect(), Err(Error::Revoked));
            }
        }
        assert_eq!(worker.confirmed(), 0);
        assert_eq!(
            worker.connect(fixture.peer(3, Fault::None)),
            Err(Error::Revoked)
        );
    }
}

#[test]
fn invalid_or_replayed_successors_never_read() {
    let fixture = Fixture::new(8_000, 16, 64);
    for case in 0..12 {
        let (mut worker, _) = Worker::new(fixture.selection());
        worker.connect(fixture.peer(2, Fault::None)).unwrap();
        worker.disconnect().unwrap();
        let mut next = fixture.peer(3, Fault::None);
        let s = &mut next.grant.selection;
        let other = NonZeroU64::new(2).unwrap();
        match case {
            0 => s.detail.source.server = other,
            1 => s.detail.source.library = "other",
            2 => s.device = other,
            3 => s.publication = OTHER,
            4 => s.version = OTHER,
            5 => s.detail.sha256 = OTHER,
            6 => s.detail.track = "other",
            7 => s.detail.bytes += 1,
            8 => s.session += 1,
            9 => next.grant.serial = other,
            10 => next.grant.serial = NonZeroU64::MIN,
            _ => next.grant.deadline = Instant::now() + Duration::from_secs(301),
        }
        let count = fixture.calls.lock().unwrap().len();
        assert_eq!(worker.connect(next), Err(Error::Rejected), "case {case}");
        assert_eq!(
            worker.connect(fixture.peer(4, Fault::None)),
            Err(Error::Revoked)
        );
        assert_eq!(fixture.calls.lock().unwrap().len(), count);
    }
}

#[test]
fn denial_short_success_or_binding_change_cannot_trigger_recovery() {
    let fixture = Fixture::new(8_000, 16, 64);
    for fault in [
        Fault::Short,
        Fault::Change,
        Fault::Abort(ErrorKind::PermissionDenied),
    ] {
        let (mut worker, _) = Worker::new(fixture.selection());
        worker.connect(fixture.peer(1, fault)).unwrap();
        assert_eq!(worker.stage().err(), Some(Error::Rejected));
        assert_eq!(
            worker.connect(fixture.peer(2, Fault::None)),
            Err(Error::Revoked)
        );
    }
    let (mut worker, _) = Worker::new(fixture.selection());
    let mut expired = fixture.peer(1, Fault::None);
    expired.grant.deadline = Instant::now();
    assert_eq!(worker.connect(expired), Err(Error::Expired));
    assert_eq!(
        worker.connect(fixture.peer(2, Fault::None)),
        Err(Error::Revoked)
    );
}

#[test]
fn thousand_replacements_keep_an_exact_render_cursor() {
    let fixture = Fixture::new(8_000, 16, 1_000);
    let (mut worker, _) = Worker::new(fixture.selection());
    for frame in 0..1_000 {
        worker
            .connect(fixture.peer(frame + 1, Fault::None))
            .unwrap();
        let pending = worker.stage().unwrap().unwrap();
        let mut buffer = vec![0; pending.bytes()];
        let ticket = worker.commit(&pending, &mut buffer).unwrap();
        let start = 44 + 4 * frame as usize;
        assert_eq!(&buffer[..4], &fixture.media[start..start + 4]);
        worker.confirm(&ticket, frame + 1).unwrap();
        worker.disconnect().unwrap();
    }
    assert_eq!(worker.confirmed(), 1_000);
}

#[test]
fn high_resolution_batches_and_confirmations_are_bounded() {
    let fixture = Fixture::new(192_000, 24, 38_400);
    let (mut worker, _) = Worker::new(fixture.selection());
    worker.connect(fixture.peer(1, Fault::None)).unwrap();
    let mut output = vec![0; MAX_BYTES];
    let first = worker.stage().unwrap().unwrap();
    assert_eq!(first.bytes(), MAX_BYTES);
    assert_eq!(worker.stage().err(), Some(Error::Invalid));
    let a = worker.commit(&first, &mut output).unwrap();
    let second = worker.stage().unwrap().unwrap();
    assert_eq!(
        worker.commit(&first, &mut output).err(),
        Some(Error::Invalid)
    );
    let b = worker.commit(&second, &mut output).unwrap();
    assert_eq!(worker.confirm(&b, 19_201), Err(Error::Invalid));
    assert_eq!(worker.confirm(&a, 19_201), Err(Error::Invalid));
    worker.confirm(&a, 19_200).unwrap();
    assert_eq!(worker.confirm(&a, 19_200), Err(Error::Invalid));
    worker.confirm(&b, 38_400).unwrap();
    assert!(worker.stage().unwrap().is_none());
}

#[test]
fn staged_audio_refills_a_single_open_slot_before_the_queue_drains() {
    let fixture = Fixture::new(44_100, 16, 35_280);
    let (mut worker, _) = Worker::new(fixture.selection());
    worker.connect(fixture.peer(1, Fault::None)).unwrap();
    let first = worker.stage().unwrap().unwrap();
    let mut output = vec![0; first.bytes()];
    let ticket = worker.commit(&first, &mut output).unwrap();
    let ahead = worker.stage().unwrap().unwrap();
    assert_eq!(
        worker.commit(&ahead, &mut output[..3]).err(),
        Some(Error::Invalid)
    );
    assert_eq!(
        worker.commit(&first, &mut output[..4]).err(),
        Some(Error::Invalid)
    );
    for slot in 1..=ahead.bytes() / 17_640 {
        worker.confirm(&ticket, slot as u64 * 4_410).unwrap();
        let next = worker.commit(&ahead, &mut output[..17_640]).unwrap();
        let start = 44 + next.frames().start as usize * 4;
        assert_eq!(&output[..17_640], &fixture.media[start..start + 17_640]);
    }
}

#[test]
fn confirmed_output_during_an_interrupted_exchange_is_not_replayed() {
    let fixture = Fixture::new(44_100, 16, 35_280);
    let (mut worker, stop) = Worker::new(fixture.selection());
    let slot = Arc::default();
    worker
        .connect(fixture.peer(1, Fault::ConfirmDuringRead(stop, Arc::clone(&slot))))
        .unwrap();
    let first = worker.stage().unwrap().unwrap();
    let mut output = vec![0; first.bytes()];
    *slot.lock().unwrap() = Some(worker.commit(&first, &mut output).unwrap());
    assert_eq!(worker.stage().err(), Some(Error::Disconnected));
    worker.connect(fixture.peer(2, Fault::None)).unwrap();
    let next = worker.stage().unwrap().unwrap();
    let ticket = worker.commit(&next, &mut output).unwrap();
    assert_eq!(ticket.frames().start, 1_337);
    let start = 44 + 4 * 1_337;
    assert_eq!(output, fixture.media[start..start + output.len()]);
}

#[test]
fn identical_pending_offsets_from_different_visits_do_not_match() {
    let fixture = Fixture::new(8_000, 16, 64);
    let (mut worker, _) = Worker::new(fixture.selection());
    worker.connect(fixture.peer(1, Fault::None)).unwrap();
    let old = worker.stage().unwrap().unwrap();
    worker.disconnect().unwrap();
    worker.connect(fixture.peer(2, Fault::None)).unwrap();
    let fresh = worker.stage().unwrap().unwrap();
    let mut data = vec![99; fresh.bytes()];
    assert_eq!(worker.commit(&old, &mut data).err(), Some(Error::Invalid));
    assert!(data.iter().all(|&x| x == 99));
    worker.commit(&fresh, &mut data).unwrap();
    assert_eq!(data, fixture.media[44..]);
}

#[test]
fn setup_latency_budget_is_bounded_and_recomputed_on_every_visit() {
    let fixture = Fixture::new(44_100, 16, 88_200);
    let (mut worker, _) = Worker::new(fixture.selection());
    for (serial, ms, blocks) in [(1, 99, 4), (2, 100, 6), (3, 400, 6), (4, 0, 4)] {
        worker
            .connect_measured(fixture.peer(serial, Fault::None), Duration::from_millis(ms))
            .unwrap();
        let first = worker.stage().unwrap().unwrap();
        assert_eq!(first.bytes(), blocks * 17_640);
        let mut out = vec![0; first.bytes()];
        let ticket = worker.commit(&first, &mut out).unwrap();
        let start = 44 + worker.confirmed() as usize * 4;
        assert_eq!(&out[..], &fixture.media[start..start + out.len()]);
        let second = worker.stage().unwrap().unwrap();
        if blocks == 6 {
            assert_eq!(second.bytes(), first.bytes());
        }
        assert_eq!(
            worker.commit(&second, &mut out[..4]).err(),
            Some(Error::QueueFull)
        );
        let through = worker.confirmed() + 1;
        worker.confirm(&ticket, through).unwrap();
        worker.commit(&second, &mut out[..4]).unwrap();
        worker.disconnect().unwrap();
    }
    for (rate, bits, expected) in [(48_000, 16, 115_200), (192_000, 24, 115_200)] {
        let fixture = Fixture::new(rate, bits, rate);
        let (mut worker, _) = Worker::new(fixture.selection());
        worker
            .connect_measured(fixture.peer(1, Fault::None), Duration::MAX)
            .unwrap();
        assert_eq!(worker.stage().unwrap().unwrap().bytes(), expected);
    }
}

#[test]
fn bounded_retry_resumes_the_same_selection_after_a_path_signal() {
    let fixture = Fixture::new(44_100, 16, 88_200);
    let (mut worker, stop) = Worker::new(fixture.selection());
    assert_eq!(worker.recover(|_| panic!()).err(), Some(Error::Invalid));
    worker.connect(fixture.peer(1, Fault::None)).unwrap();
    assert_eq!(worker.recover(|_| panic!()).err(), Some(Error::Invalid));
    let batch = worker.stage().unwrap().unwrap();
    let mut output = vec![0; MAX_BYTES];
    let ticket = worker.commit(&batch, &mut output[..batch.bytes()]).unwrap();
    worker.confirm(&ticket, 1_337).unwrap();
    worker.disconnect().unwrap();
    let mut attempts = 0;
    let (_, next) = worker
        .recover(|budget| {
            assert!(budget > Duration::ZERO && budget <= Duration::from_secs(5));
            attempts += 1;
            match attempts {
                1 => {
                    stop.path_changed();
                    Err(Error::Disconnected)
                }
                2 => {
                    stop.path_changed();
                    Ok((
                        fixture.peer(2, Fault::Abort(ErrorKind::TimedOut)),
                        Duration::ZERO,
                    ))
                }
                3 => Ok((fixture.peer(3, Fault::None), Duration::from_millis(125))),
                _ => panic!(),
            }
        })
        .unwrap();
    assert_eq!(attempts, 3);
    let next = next.unwrap();
    assert_eq!(next.bytes(), 6 * 17_640);
    let current = worker.commit(&next, &mut output[..next.bytes()]).unwrap();
    assert_eq!(current.frames().start, 1_337);
    let begin = 44 + 1_337 * 4;
    assert_eq!(
        &output[..next.bytes()],
        &fixture.media[begin..begin + next.bytes()]
    );
    assert_eq!(worker.confirm(&ticket, 1_338), Err(Error::Invalid));
    worker.disconnect().unwrap();
    assert_eq!(worker.recover(|_| panic!()).err(), Some(Error::Exhausted));
    assert_eq!(worker.stage().err(), Some(Error::Revoked));
}

#[test]
fn withdrawal_denial_and_budget_exhaustion_end_automatic_recovery() {
    let fixture = Fixture::new(44_100, 16, 44_100);
    for reason in [
        Error::Expired,
        Error::Rejected,
        Error::Revoked,
        Error::Exhausted,
    ] {
        let (mut worker, stop) = Worker::new(fixture.selection());
        worker.connect(fixture.peer(1, Fault::None)).unwrap();
        worker.disconnect().unwrap();
        let mut attempts = 0;
        let error = worker
            .recover(|_| {
                attempts += 1;
                match reason {
                    Error::Expired => Err(reason),
                    Error::Rejected => Ok((fixture.peer(1, Fault::None), Duration::ZERO)),
                    Error::Revoked => {
                        stop.revoke();
                        Ok((fixture.peer(2, Fault::None), Duration::ZERO))
                    }
                    _ => {
                        stop.path_changed();
                        Err(Error::Disconnected)
                    }
                }
            })
            .err();
        assert_eq!(error, Some(reason));
        assert_eq!(attempts, if reason == Error::Exhausted { 6 } else { 1 });
        assert_eq!(worker.recover(|_| panic!()).err(), Some(Error::Revoked));
    }
}

mod recovery_regression {
    use super::*;

    // The original fixture keeps reporting a stable grant. Change only the
    // separately observed source, coincident with a failed exchange.
    enum Behavior {
        Ordinary,
        ChangedSourceAndLoss,
    }

    struct Controlled<'a> {
        inner: Peer<'a>,
        observed: Source<'static>,
        behavior: Behavior,
    }

    impl<'a> Controlled<'a> {
        fn new(fixture: &'a Fixture, serial: u64, behavior: Behavior) -> Self {
            Self {
                inner: fixture.peer(serial, Fault::None),
                observed: fixture.selection().detail.source,
                behavior,
            }
        }
    }

    impl Authorized<'static> for Controlled<'_> {
        fn grant(&self) -> Grant<'static> {
            self.inner.grant()
        }
    }

    impl Channel<'static> for Controlled<'_> {
        fn source(&self) -> Source<'static> {
            self.observed
        }

        fn exchange(
            &mut self,
            request: Arc<Request<'static>>,
            frame: &mut [u8],
        ) -> io::Result<(Arc<Request<'static>>, usize)> {
            let audio = request.offset >= 44;
            let response = self.inner.exchange(request, frame)?;
            if audio {
                match self.behavior {
                    Behavior::Ordinary => {}
                    Behavior::ChangedSourceAndLoss => {
                        self.observed.library = "other";
                        return Err(ErrorKind::ConnectionReset.into());
                    }
                }
            }
            Ok(response)
        }

        fn verify(&self, request: &Request<'static>, payload: &[u8]) -> bool {
            self.inner.verify(request, payload)
        }
    }

    #[test]
    fn changed_source_takes_precedence_over_transport_loss() {
        let fixture = Fixture::new(8_000, 16, 64);
        let (mut worker, _) = Worker::new(fixture.selection());
        worker
            .connect(Controlled::new(&fixture, 1, Behavior::ChangedSourceAndLoss))
            .unwrap();
        assert_eq!(worker.stage().err(), Some(Error::Rejected));
        assert_eq!(worker.confirmed(), 0);
        assert_eq!(
            worker.recover(|_| panic!("unexpected open")).err(),
            Some(Error::Revoked)
        );
        assert_eq!(
            worker.connect(Controlled::new(&fixture, 2, Behavior::Ordinary)),
            Err(Error::Revoked)
        );
        assert_eq!(&*fixture.calls.lock().unwrap(), &[(0, 64), (44, 256)]);
    }

    #[test]
    fn confirmed_progress_allows_a_new_recovery_at_the_exact_cursor() {
        let fixture = Fixture::new(8_000, 16, 640);
        let (mut worker, _) = Worker::new(fixture.selection());
        worker.connect(fixture.peer(1, Fault::None)).unwrap();
        worker.disconnect().unwrap();
        let (_, batch) = worker
            .recover(|_| Ok((fixture.peer(2, Fault::None), Duration::ZERO)))
            .unwrap();
        let batch = batch.unwrap();
        let mut output = vec![0; batch.bytes()];
        let old = worker.commit(&batch, &mut output).unwrap();
        worker.confirm(&old, 73).unwrap();
        worker.disconnect().unwrap();
        let (_, resumed) = worker
            .recover(|_| Ok((fixture.peer(3, Fault::None), Duration::ZERO)))
            .unwrap();
        let resumed = resumed.unwrap();
        assert_eq!(worker.confirm(&old, 74), Err(Error::Invalid));
        let mut tail = vec![0; resumed.bytes()];
        let ticket = worker.commit(&resumed, &mut tail).unwrap();
        assert_eq!(ticket.frames(), 73..640);
        assert_eq!(&tail, &fixture.media[44 + 73 * 4..]);
        worker.confirm(&ticket, 640).unwrap();
        assert_eq!(worker.confirmed(), 640);
        assert!(worker.stage().unwrap().is_none());
    }

    #[test]
    fn insufficient_time_preserves_the_output_and_pending_cursor() {
        let fixture = Fixture::new(8_000, 16, 4_800);
        let (mut worker, _) = Worker::new(fixture.selection());
        let mut peer = fixture.peer(1, Fault::None);
        // Six blocks cover 600 ms. A single frame still fits the deadline.
        peer.grant.deadline = Instant::now() + Duration::from_millis(500);
        worker
            .connect_measured(peer, Duration::from_millis(100))
            .unwrap();
        let batch = worker.stage().unwrap().unwrap();
        assert_eq!(batch.bytes(), 4_800 * 4);
        let mut output = vec![0x5a; batch.bytes()];
        assert_eq!(
            worker.commit(&batch, &mut output).err(),
            Some(Error::InsufficientTime)
        );
        assert!(output.iter().all(|&byte| byte == 0x5a));
        assert_eq!(worker.confirmed(), 0);
        let first = worker.commit(&batch, &mut output[..4]).unwrap();
        assert_eq!(first.frames(), 0..1);
        assert_eq!(&output[..4], &fixture.media[44..48]);
        assert!(output[4..].iter().all(|&byte| byte == 0x5a));
    }
}
