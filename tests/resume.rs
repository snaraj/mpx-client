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
    ResetAfterBatch,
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
                Fault::ResetAfterBatch if offset > 44 => {
                    return Err(ErrorKind::ConnectionReset.into());
                }
                Fault::ResetAfterBatch => {}
                Fault::Abort(kind) => {
                    frame[len / 2..].fill(0);
                    return Err((*kind).into());
                }
                Fault::Short => return Ok((request, len - 1)),
                Fault::Change => self.grant.selection.version = OTHER,
                Fault::Revoke(stop) => stop.revoke(),
                Fault::ConfirmDuringRead(stop, slot) => {
                    if let Some(ticket) = slot.lock().unwrap().take() {
                        stop.confirm(&ticket, ticket.frames().start + 1_337)
                            .unwrap();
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

mod host_playback {
    use super::*;
    use mpx_client::renderer::Format;
    use mpx_client::stream::resume::host::{Codec, Host, OpenError, play};
    use std::cell::Cell;

    const FORMAT: Format = Format {
        sample_rate: 44_100,
        channels: 2,
        bits: 16,
    };

    type Open<'a> = dyn FnMut(&Stop, Instant) -> Result<Peer<'a>, OpenError> + 'a;
    type Render<'a> = dyn FnMut(&Stop, Ticket, &[u8]) -> bool + 'a;

    struct Route<'a> {
        next: &'a mut Open<'a>,
        sink: &'a mut Render<'a>,
        flush: &'a mut dyn FnMut() -> bool,
    }

    impl<'a> Host<'static> for Route<'a> {
        type Reader = Peer<'a>;
        fn open(&mut self, stop: &Stop, until: Instant) -> Result<(Peer<'a>, Duration), OpenError> {
            (self.next)(stop, until).map(|peer| (peer, Duration::ZERO))
        }
        fn schedule(&mut self, stop: &Stop, ticket: Ticket, pcm: &[u8]) -> bool {
            (self.sink)(stop, ticket, pcm)
        }
        fn flush(&mut self) -> bool {
            (self.flush)()
        }
    }

    #[test]
    fn fresh_visit_follows_flush_and_starts_at_partial_confirmation() {
        let fixture = Fixture::new(44_100, 16, 80_001);
        let slot = Arc::default();
        let mut old = None;
        let mut rendered = Vec::new();
        let opens = Cell::new(0);
        let flushed = Cell::new(false);
        let mut cutoff = None;
        let mut route =
            Route {
                next: &mut |stop, until| {
                    opens.set(opens.get() + 1);
                    match opens.get() {
                        1 => Ok(fixture
                            .peer(1, Fault::ConfirmDuringRead(stop.clone(), Arc::clone(&slot)))),
                        2 => {
                            assert!(flushed.get());
                            cutoff = Some(until);
                            stop.path_changed();
                            Err(OpenError::Disconnected)
                        }
                        3 => {
                            assert_eq!(Some(until), cutoff);
                            Ok(fixture.peer(2, Fault::None))
                        }
                        _ => panic!(),
                    }
                },
                sink: &mut |stop, ticket, pcm| {
                    let range = ticket.frames();
                    assert_eq!(pcm.len() as u64, 4 * (range.end - range.start));
                    assert!(pcm.len() <= 4 * 4410);
                    if opens.get() == 1 {
                        match range.start {
                            0 => {
                                rendered.extend_from_slice(&pcm[..4 * 1337]);
                                *slot.lock().unwrap() = Some(ticket);
                            }
                            4410 => old = Some(ticket),
                            _ => {}
                        }
                    } else {
                        assert_eq!(range.start, rendered.len() as u64 / 4);
                        stop.confirm(&ticket, range.end).unwrap();
                        if let Some(stale) = old.take() {
                            assert_eq!(stop.confirm(&stale, 5800), Err(Error::Invalid));
                        }
                        rendered.extend_from_slice(pcm);
                    }
                    true
                },
                flush: &mut || {
                    assert!(!flushed.replace(true));
                    true
                },
            };
        play(fixture.selection(), FORMAT, 80_001, Codec::Wave, &mut route).unwrap();
        assert_eq!(rendered, fixture.media[44..]);
        assert_eq!(opens.get(), 3);
        assert!(old.is_none());
        let reads = fixture.calls.lock().unwrap();
        assert_eq!(reads[3], (0, 64));
        assert_eq!(reads[4].0, 44 + 4 * 1337);
    }

    #[test]
    fn progress_does_not_allow_unbounded_reauthorization() {
        let fixture = Fixture::new(44_100, 16, 80_001);
        let slot = Arc::default();
        let mut opens = 0;
        let mut flushes = 0;
        let mut route = Route {
            next: &mut |stop, _| {
                opens += 1;
                assert!(opens <= 7);
                Ok(fixture.peer(
                    opens,
                    Fault::ConfirmDuringRead(stop.clone(), Arc::clone(&slot)),
                ))
            },
            sink: &mut |_, ticket, _| {
                slot.lock().unwrap().get_or_insert(ticket);
                true
            },
            flush: &mut || {
                flushes += 1;
                true
            },
        };
        assert_eq!(
            play(fixture.selection(), FORMAT, 80_001, Codec::Wave, &mut route),
            Err(Error::Exhausted)
        );
        assert_eq!((opens, flushes), (7, 7));
    }

    #[test]
    fn no_retry_of_ambiguous_replies_or_unconfirmed_flush() {
        let fixture = Fixture::new(44_100, 16, 44_100);
        for fault in [
            Fault::Short,
            Fault::Change,
            Fault::Abort(ErrorKind::PermissionDenied),
            Fault::Abort(ErrorKind::InvalidData),
            Fault::Abort(ErrorKind::TimedOut),
        ] {
            let flush_ok = !matches!(fault, Fault::Abort(ErrorKind::TimedOut));
            let mut first = Some(fault);
            let mut flushed = 0;
            let mut route = Route {
                next: &mut |_, _| Ok(fixture.peer(1, first.take().unwrap())),
                sink: &mut |_, _, _| panic!(),
                flush: &mut || {
                    flushed += 1;
                    flush_ok
                },
            };
            assert_eq!(
                play(fixture.selection(), FORMAT, 44_100, Codec::Wave, &mut route),
                Err(Error::Rejected)
            );
            assert_eq!(flushed, 1);
        }
    }

    #[test]
    fn stale_or_changed_grants_and_repeated_loss_cannot_reach_output() {
        let fixture = Fixture::new(44_100, 16, 8192);
        for (case, expected) in [
            Error::Rejected,
            Error::Rejected,
            Error::Rejected,
            Error::Expired,
            Error::Exhausted,
            Error::Revoked,
            Error::Rejected,
        ]
        .into_iter()
        .enumerate()
        {
            let mut opens = 0;
            let mut route = Route {
                next: &mut |stop, _| {
                    opens += 1;
                    if opens == 1 {
                        return Ok(fixture.peer(1, Fault::Abort(ErrorKind::UnexpectedEof)));
                    }
                    assert_eq!(opens, 2);
                    let mut fresh = fixture.peer(2, Fault::None);
                    match case {
                        0 => fresh.grant.selection.publication = OTHER,
                        1 => fresh.grant.selection.version = OTHER,
                        2 => fresh.grant.serial = NonZeroU64::MIN,
                        3 => fresh.grant.deadline = Instant::now(),
                        4 => fresh.fault = Fault::Abort(ErrorKind::NetworkDown),
                        5 => stop.revoke(),
                        6 => return Err(OpenError::Denied),
                        _ => unreachable!(),
                    }
                    Ok(fresh)
                },
                sink: &mut |_, _, _| panic!(),
                flush: &mut || true,
            };
            let reads = fixture.calls.lock().unwrap().len();
            assert_eq!(
                play(fixture.selection(), FORMAT, 8192, Codec::Wave, &mut route),
                Err(expected)
            );
            assert_eq!(opens, 2);
            assert_eq!(
                fixture.calls.lock().unwrap().len() - reads,
                if case == 4 { 4 } else { 2 }
            );
        }
    }

    #[test]
    fn declared_layout_and_sink_refusal_are_terminal() {
        let fixture = Fixture::new(44_100, 16, 8192);
        for (format, frames, outputs) in [
            (Format { bits: 24, ..FORMAT }, 8192, 0),
            (FORMAT, 8193, 0),
            (FORMAT, 8192, 1),
        ] {
            let mut scheduled = 0;
            let mut flushed = false;
            let mut route = Route {
                next: &mut |_, _| Ok(fixture.peer(1, Fault::None)),
                sink: &mut |_, _, _| {
                    scheduled += 1;
                    false
                },
                flush: &mut || {
                    flushed = true;
                    true
                },
            };
            assert_eq!(
                play(fixture.selection(), format, frames, Codec::Wave, &mut route),
                Err(Error::Rejected)
            );
            assert_eq!(scheduled, outputs);
            assert!(flushed);
        }
    }

    #[test]
    fn wakeups_cannot_extend_retry_count_or_hide_revocation() {
        let fixture = Fixture::new(44_100, 16, 8192);
        for withdraw in [false, true] {
            let mut opens = 0;
            let mut route = Route {
                next: &mut |stop, _| {
                    opens += 1;
                    stop.path_changed();
                    if withdraw {
                        stop.revoke();
                    }
                    Err(OpenError::Disconnected)
                },
                sink: &mut |_, _, _| panic!(),
                flush: &mut || panic!(),
            };
            let error =
                play(fixture.selection(), FORMAT, 8192, Codec::Wave, &mut route).unwrap_err();
            assert_eq!(
                (error, opens),
                if withdraw {
                    (Error::Revoked, 1)
                } else {
                    (Error::Exhausted, 6)
                }
            );
        }
    }

    #[test]
    fn asynchronous_partial_output_wakes_refill_and_drain() {
        use std::sync::mpsc::channel;
        let fixture = Fixture::new(44_100, 16, 80_001);
        let (send, receive) = channel::<(Stop, Ticket)>();
        let sink = std::thread::spawn(move || {
            // Leave a full window outstanding. The decoder must wait for
            // the first callback before handing out another ticket.
            let mut rendered = 0;
            let queued = receive.iter().take(4).collect::<Vec<_>>();
            assert_eq!(queued.len(), 4);
            for (stop, ticket) in queued.into_iter().chain(receive) {
                let interval = ticket.frames();
                assert_eq!(interval.start, rendered);
                stop.confirm(&ticket, rendered + 1).unwrap();
                if interval.end > rendered + 1 {
                    stop.confirm(&ticket, interval.end).unwrap();
                }
                rendered = interval.end;
            }
            rendered
        });
        let mut route = Route {
            next: &mut |_, _| Ok(fixture.peer(1, Fault::None)),
            sink: &mut |stop, ticket, _| send.send((stop.clone(), ticket)).is_ok(),
            flush: &mut || panic!(),
        };
        play(fixture.selection(), FORMAT, 80_001, Codec::Wave, &mut route).unwrap();
        drop(send);
        assert_eq!(sink.join().unwrap(), 80_001);
    }

    #[test]
    fn graph_window_allows_a_short_tail_beside_a_partly_rendered_head() {
        use mpx_client::stream::resume::RenderTicket;
        struct Window<'a> {
            fixture: &'a Fixture,
            hint: u64,
            format: Format,
            blocks: usize,
            pending: Vec<RenderTicket>,
        }
        impl<'a> Host<'static> for Window<'a> {
            type Reader = Peer<'a>;

            fn open(&mut self, _: &Stop, _: Instant) -> Result<(Peer<'a>, Duration), OpenError> {
                Ok((
                    self.fixture.peer(1, Fault::None),
                    Duration::from_millis(self.hint),
                ))
            }

            fn schedule(&mut self, stop: &Stop, ticket: Ticket, pcm: &[u8]) -> bool {
                let span = stop.admit(ticket).unwrap();
                let rate = self.format.sample_rate;
                let block = u64::from(rate / 10);
                let start = self.pending.len() as u64 * block;
                let frames = if self.pending.len() == self.blocks {
                    1
                } else {
                    block
                };
                assert_eq!(span.format(), self.format);
                assert_eq!(span.origin(), 0);
                assert_eq!(span.window_frames(), self.blocks as u64 * block);
                assert_eq!(span.frames(), start..start + frames);
                let offset = 44 + start as usize * self.format.frame_bytes();
                assert_eq!(pcm, &self.fixture.media[offset..offset + pcm.len()]);
                if start == 0 {
                    assert_eq!(stop.report(&span, 1, rate + 1), Err(Error::Invalid));
                    assert_eq!(stop.report(&span, block + 1, rate), Err(Error::Invalid));
                    stop.report(&span, 1, rate).unwrap();
                    stop.report(&span, 1337, rate).unwrap();
                    assert_eq!(stop.report(&span, 1337, rate), Err(Error::Invalid));
                    assert_eq!(stop.report(&span, 1, rate), Err(Error::Invalid));
                } else {
                    assert_eq!(stop.report(&span, start + 1, rate), Err(Error::Invalid));
                }
                self.pending.push(span);
                // The worker may schedule a one-frame tail after a partial
                // confirmation. Rejecting ticket number blocks+1 loses it.
                if frames == 1 {
                    for span in &self.pending {
                        stop.report(span, span.frames().end, rate).unwrap();
                        assert_eq!(stop.cancel_render(span), Err(Error::Invalid));
                    }
                }
                true
            }

            fn flush(&mut self) -> bool {
                panic!("unexpected flush")
            }
        }

        for rate in [44_100, 48_000] {
            for (bits, hint, blocks) in [(16, 99, 4), (16, 100, 6), (24, 99, 4), (24, 100, 4)] {
                let frames = blocks as u32 * (rate / 10) + 1;
                let fixture = Fixture::new(rate, bits, frames);
                let format = Format {
                    sample_rate: rate,
                    bits,
                    ..FORMAT
                };
                let mut host = Window {
                    fixture: &fixture,
                    hint,
                    format,
                    blocks,
                    pending: Vec::new(),
                };
                play(
                    fixture.selection(),
                    format,
                    frames.into(),
                    Codec::Wave,
                    &mut host,
                )
                .unwrap();
                assert_eq!(host.pending.len(), blocks + 1);
            }
        }
    }

    #[test]
    fn graph_callbacks_are_bound_to_one_play_and_one_reader() {
        let fixture = Fixture::new(44_100, 16, 44_100);
        let rate = FORMAT.sample_rate;
        let mut stale = None;
        for _ in 0..2 {
            let opens = Cell::new(0);
            let flushes = Cell::new(0);
            let mut rendered = Vec::new();
            let old = std::cell::RefCell::new(None);
            let mut route = Route {
                next: &mut |_, _| {
                    opens.set(opens.get() + 1);
                    assert_eq!(opens.get(), flushes.get() + 1);
                    let fault = if opens.get() == 1 {
                        Fault::ResetAfterBatch
                    } else {
                        Fault::None
                    };
                    Ok(fixture.peer(opens.get(), fault))
                },
                sink: &mut |stop, ticket, pcm| {
                    let span = stop.admit(ticket).unwrap();
                    if opens.get() == 1 {
                        if span.frames().start == 0 {
                            if let Some(previous) = stale.take() {
                                assert_eq!(stop.report(&previous, 1, rate), Err(Error::Invalid));
                                assert_eq!(stop.cancel_render(&previous), Err(Error::Invalid));
                            }
                            stop.report(&span, 1337, rate).unwrap();
                            rendered.extend_from_slice(&pcm[..4 * 1337]);
                            old.replace(Some((stop.clone(), span)));
                        }
                    } else {
                        let retired = old.borrow();
                        let (_, prior) = retired.as_ref().unwrap();
                        assert_eq!(stop.report(prior, 1338, rate), Err(Error::Invalid));
                        assert_eq!(stop.cancel_render(prior), Err(Error::Invalid));
                        assert_eq!(span.origin(), 1337);
                        assert_eq!(span.frames().start, rendered.len() as u64 / 4);
                        assert_eq!(stop.report(&span, u64::MAX, rate), Err(Error::Invalid));
                        let relative = span.frames().end - span.origin();
                        stop.report(&span, relative, rate).unwrap();
                        rendered.extend_from_slice(pcm);
                    }
                    true
                },
                flush: &mut || {
                    flushes.set(flushes.get() + 1);
                    let retired = old.borrow();
                    let (stop, prior) = retired.as_ref().unwrap();
                    assert_eq!(stop.report(prior, 1338, rate), Err(Error::Disconnected));
                    assert_eq!(stop.cancel_render(prior), Err(Error::Disconnected));
                    true
                },
            };
            play(fixture.selection(), FORMAT, 44100, Codec::Wave, &mut route).unwrap();
            let (stop, prior) = old.into_inner().unwrap();
            assert_eq!(stop.report(&prior, 1338, rate), Err(Error::Revoked));
            stale = Some(prior);
            assert_eq!((opens.get(), flushes.get()), (2, 1));
            assert_eq!(rendered, fixture.media[44..]);
        }
    }

    #[test]
    fn graph_callbacks_cannot_change_modes_mid_visit() {
        let fixture = Fixture::new(44_100, 16, 44_100);
        for tracked in [true, false] {
            let mut late = None;
            let mut flushed = 0;
            let mut callbacks = 0;
            let mut route = Route {
                next: &mut |_, _| Ok(fixture.peer(1, Fault::None)),
                sink: &mut |stop, ticket, _| {
                    callbacks += 1;
                    match (tracked, callbacks) {
                        (true, 1) => {
                            let span = stop.admit(ticket).unwrap();
                            stop.report(&span, 4410, FORMAT.sample_rate).unwrap();
                        }
                        (true, 2) => {
                            assert_eq!(stop.confirm(&ticket, 4411), Err(Error::Invalid));
                            // Returning true without admission must stop the worker.
                        }
                        (false, 1) => late = Some(ticket),
                        (false, 2) => {
                            assert_eq!(
                                stop.admit(late.take().unwrap()).err(),
                                Some(Error::Invalid)
                            );
                            assert_eq!(stop.admit(ticket).err(), Some(Error::Invalid));
                            return false;
                        }
                        _ => panic!("missed admission"),
                    }
                    true
                },
                flush: &mut || {
                    flushed += 1;
                    true
                },
            };
            let result = play(fixture.selection(), FORMAT, 44100, Codec::Wave, &mut route);
            assert_eq!(
                result,
                Err(if tracked {
                    Error::Invalid
                } else {
                    Error::Rejected
                })
            );
            assert_eq!((callbacks, flushed), (2, 1));
        }
    }

    #[test]
    fn graph_cancel_wakes_drain_and_prevents_a_late_report() {
        let fixture = Fixture::new(44_100, 16, 4410);
        let (send, receive) =
            std::sync::mpsc::channel::<(Stop, mpx_client::stream::resume::RenderTicket)>();
        let callback = std::thread::spawn(move || {
            let (stop, span) = receive.recv().unwrap();
            stop.report(&span, 1, FORMAT.sample_rate).unwrap();
            stop.cancel_render(&span).unwrap();
            assert_eq!(
                stop.report(&span, 2, FORMAT.sample_rate),
                Err(Error::Revoked)
            );
            assert_eq!(stop.cancel_render(&span), Err(Error::Revoked));
        });
        let mut flushed = false;
        let mut route = Route {
            next: &mut |_, _| Ok(fixture.peer(1, Fault::None)),
            sink: &mut |stop, ticket, _| {
                send.send((stop.clone(), stop.admit(ticket).unwrap()))
                    .is_ok()
            },
            flush: &mut || {
                flushed = true;
                true
            },
        };
        assert_eq!(
            play(fixture.selection(), FORMAT, 4410, Codec::Wave, &mut route),
            Err(Error::Revoked)
        );
        drop(send);
        callback.join().unwrap();
        assert!(flushed);
    }

    #[test]
    fn end_of_input_needs_final_output_confirmation() {
        let fixture = Fixture::new(44_100, 16, 10);
        let mut flushed = false;
        let mut partial = false;
        let mut route = Route {
            next: &mut |_, _| {
                let mut channel = fixture.peer(1, Fault::None);
                channel.grant.deadline = Instant::now() + Duration::from_millis(250);
                Ok(channel)
            },
            sink: &mut |stop, ticket, _| {
                stop.confirm(&ticket, 9).unwrap();
                partial = true;
                true
            },
            flush: &mut || {
                flushed = true;
                true
            },
        };
        assert_eq!(
            play(fixture.selection(), FORMAT, 10, Codec::Wave, &mut route),
            Err(Error::Expired)
        );
        assert!(partial && flushed);
    }
}

mod sessions {
    use super::*;
    use mpx_client::renderer::Format;
    use mpx_client::stream::resume::host::Codec;
    use mpx_client::stream::resume::session::{self, End, Endpoint, Failure, Input, Receipt};
    use std::cell::Cell;
    use std::rc::Rc;

    #[derive(Debug, Copy, Clone, PartialEq, Eq)]
    enum Case {
        Recover,
        Uncertain,
        Denied,
        RefuseFlush,
        RefuseClose,
        RevokeOpening,
        WrongSelection,
        ReplacedInFlight,
        RevokeOutput,
        RevokeAndRefuse,
        Truncated,
        DenyOpening,
        LoseOpening,
        ShortGrant,
        BadIntegrity,
        ChangedAtVerify,
    }

    #[derive(Default)]
    struct Playback {
        scheduled: Cell<bool>,
        frozen: Cell<bool>,
        cursor: Cell<u64>,
        pending: Cell<Option<Receipt>>,
    }

    struct Observer<'f> {
        peer: Peer<'f>,
        startup: Instant,
        state: Rc<Playback>,
        changed: Cell<bool>,
        case: Case,
    }

    impl Input<'static> for Observer<'_> {
        fn grant(&self) -> Grant<'static> {
            let mut grant = self.peer.grant;
            if self.changed.get() {
                grant.serial = NonZeroU64::new(9).unwrap();
            }
            grant
        }

        fn source(&self) -> Source<'static> {
            self.peer.grant.selection.detail.source
        }

        fn exchange(
            &mut self,
            request: Arc<Request<'static>>,
            frame: &mut [u8],
            until: Instant,
        ) -> Result<(Arc<Request<'static>>, usize), Failure> {
            let playing = self.state.scheduled.get();
            let deadline = self.peer.grant.deadline;
            assert_eq!(
                until,
                if playing {
                    deadline
                } else {
                    self.startup.min(deadline)
                },
                "read cutoff {:?}",
                self.case
            );
            assert!(until > Instant::now());
            if playing && self.peer.grant.serial.get() == 1 {
                match self.case {
                    Case::Denied => return Err(Failure::Denied),
                    Case::Recover | Case::RefuseFlush | Case::Uncertain => {
                        return Err(Failure::Lost);
                    }
                    _ => {}
                }
            }
            let (id, n) = self.peer.exchange(request, frame).unwrap();
            if self.case == Case::ReplacedInFlight {
                self.changed.set(true);
            }
            Ok((id, n - usize::from(self.case == Case::Truncated)))
        }

        fn freeze(&mut self, until: Instant) -> bool {
            assert_eq!(until, self.peer.grant.deadline);
            assert!(!self.state.frozen.replace(true));
            if self.case == Case::Uncertain {
                return false;
            }
            assert!(
                matches!(self.case, Case::Recover | Case::RefuseFlush),
                "unexpected freeze {:?}",
                self.case
            );
            let first = self.state.pending.take().unwrap();
            // The sink played 63 more frames before the transport loss was seen.
            first.report(1400, 44100).unwrap();
            self.state.cursor.set(1400);
            self.state.pending.set(Some(first));
            true
        }

        fn verify(&self, request: &Request<'static>, data: &[u8]) -> bool {
            assert_ne!(
                self.case,
                Case::ReplacedInFlight,
                "verifying a replaced grant"
            );
            if self.case == Case::ChangedAtVerify {
                self.changed.set(true)
            }
            self.case != Case::BadIntegrity && self.peer.verify(request, data)
        }
    }

    const FORMAT: Format = Format {
        sample_rate: 44100,
        bits: 16,
        channels: 2,
    };

    struct Sink<'f> {
        fixture: &'f Fixture,
        case: Case,
        opens: u64,
        state: Rc<Playback>,
        visits: Vec<(u64, End)>,
    }

    impl<'f> Endpoint<'static> for Sink<'f> {
        type Reader = Observer<'f>;

        fn open(
            &mut self,
            selection: Selection<'static>,
            stop: &Stop,
            until: Instant,
        ) -> Result<(Observer<'f>, Duration), Failure> {
            assert!(selection == self.fixture.selection());
            self.opens += 1;
            if self.case == Case::LoseOpening && self.opens == 1 {
                stop.path_changed();
                return Err(Failure::Lost);
            }
            if self.opens > 1 {
                assert_eq!(self.opens, 2);
                if self.case == Case::LoseOpening {
                    assert!(self.visits.is_empty());
                } else {
                    assert_eq!(self.case, Case::Recover, "invalid renewal {:?}", self.case);
                    assert_eq!(self.visits, [(1, End::Discard)]);
                    assert!(self.state.frozen.get(), "replacement before freeze");
                }
            }
            self.state.scheduled.set(false);
            let mut peer = self.fixture.peer(self.opens, Fault::None);
            match self.case {
                Case::RevokeOpening => stop.revoke(),
                Case::DenyOpening => return Err(Failure::Denied),
                Case::WrongSelection => peer.grant.selection.version = OTHER,
                Case::ShortGrant => peer.grant.deadline = Instant::now() + Duration::from_secs(4),
                _ => {}
            }
            Ok((
                Observer {
                    peer,
                    startup: until,
                    state: self.state.clone(),
                    changed: Cell::new(false),
                    case: self.case,
                },
                Duration::ZERO,
            ))
        }

        fn schedule(&mut self, receipt: Receipt, pcm: &[u8], until: Instant) -> bool {
            let range = receipt.frames();
            assert!(until > Instant::now());
            assert_eq!(receipt.serial().get(), self.opens);
            assert_eq!(receipt.format(), FORMAT);
            assert_eq!(
                receipt.origin(),
                if self.case == Case::Recover && self.opens == 2 {
                    1400
                } else {
                    0
                }
            );
            assert_eq!(receipt.window_frames(), 17640);
            assert_eq!(
                pcm,
                &self.fixture.media[(44 + 4 * range.start) as usize..(44 + 4 * range.end) as usize]
            );
            let started = self.state.scheduled.replace(true);
            if started || self.case == Case::ShortGrant {
                assert_eq!(until, receipt.deadline())
            } else {
                assert!(until < receipt.deadline(), "schedule cutoff")
            }
            if matches!(self.case, Case::RevokeOutput | Case::RevokeAndRefuse) {
                receipt.cancel().unwrap();
                return self.case == Case::RevokeOutput;
            }
            if self.opens == 1
                && matches!(
                    self.case,
                    Case::Recover | Case::Uncertain | Case::Denied | Case::RefuseFlush
                )
            {
                if !started {
                    assert_eq!(range.start, 0);
                    receipt.report(1337, 44100).unwrap();
                    self.state.cursor.set(1337);
                    self.state.pending.set(Some(receipt));
                }
                return true;
            }
            if let Some(old) = self.state.pending.take() {
                assert_eq!(old.report(2000, 44100), Err(Error::Invalid));
                assert_eq!(old.cancel(), Err(Error::Invalid));
            }
            assert_eq!(range.start, self.state.cursor.get());
            let end = range.end - receipt.origin();
            assert_eq!(receipt.report(end, 48000), Err(Error::Invalid));
            receipt.report(end, 44100).unwrap();
            self.state.cursor.set(range.end);
            true
        }

        fn retire(&mut self, serial: NonZeroU64, end: End) -> bool {
            assert_eq!(serial.get(), self.opens);
            self.visits.push((self.opens, end));
            if let Some(old) = self.state.pending.take() {
                assert!(old.report(2000, 44100).is_err());
                assert!(old.cancel().is_err());
                self.state.pending.set(Some(old));
            }
            !matches!(self.case, Case::RefuseClose | Case::RefuseFlush)
        }
    }

    fn execute(case: Case) {
        let fixture = Fixture::new(44100, 16, 80_001);
        let mut sink = Sink {
            fixture: &fixture,
            case,
            opens: 0,
            state: Rc::default(),
            visits: Vec::new(),
        };
        let result = session::play(fixture.selection(), FORMAT, 80_001, Codec::Wave, &mut sink);
        match case {
            Case::Recover | Case::LoseOpening | Case::ShortGrant | Case::RefuseClose => {
                if case == Case::RefuseClose {
                    assert_eq!(result, Err(Error::Rejected), "ignored retirement");
                } else {
                    assert_eq!(result, Ok(()), "complete {case:?}");
                }
                assert_eq!(sink.visits.last(), Some(&(sink.opens, End::Drained)));
                assert_eq!(sink.visits.len(), if case == Case::Recover { 2 } else { 1 });
                assert_eq!(sink.state.cursor.get(), 80_001);
                assert!(sink.state.pending.take().is_none());
            }
            Case::DenyOpening => {
                assert_eq!(result, Err(Error::Rejected));
                assert!(sink.visits.is_empty());
            }
            _ => {
                assert!(result.is_err(), "unexpected success {case:?}");
                if matches!(
                    case,
                    Case::RevokeOutput | Case::RevokeAndRefuse | Case::RevokeOpening
                ) {
                    assert_eq!(result, Err(Error::Revoked), "cancellation {case:?}");
                }
                assert_eq!(sink.visits, [(1, End::Discard)], "discard {case:?}");
                assert_eq!(
                    sink.state.cursor.get(),
                    match case {
                        Case::Denied | Case::Uncertain => 1337,
                        Case::RefuseFlush => 1400,
                        _ => 0,
                    },
                    "cursor {case:?}"
                );
            }
        }
        assert_eq!(
            sink.state.frozen.get(),
            matches!(case, Case::Recover | Case::RefuseFlush | Case::Uncertain),
            "freeze {case:?}"
        );
    }

    #[test]
    fn fence_the_last_render_before_retiring_the_reader() {
        for case in [
            Case::Recover,
            Case::Uncertain,
            Case::Denied,
            Case::RefuseFlush,
            Case::RefuseClose,
        ] {
            execute(case)
        }
    }
    #[test]
    fn grants_and_integrity_are_rechecked() {
        for case in [
            Case::WrongSelection,
            Case::ReplacedInFlight,
            Case::BadIntegrity,
            Case::ChangedAtVerify,
            Case::Truncated,
        ] {
            execute(case)
        }
    }
    #[test]
    fn opening_and_rendering_observe_cancellation() {
        for case in [
            Case::RevokeOpening,
            Case::RevokeOutput,
            Case::RevokeAndRefuse,
        ] {
            execute(case)
        }
    }
    #[test]
    fn only_real_loss_retries_an_open_within_the_shorter_cutoff() {
        for case in [Case::DenyOpening, Case::LoseOpening, Case::ShortGrant] {
            execute(case)
        }
    }
}
