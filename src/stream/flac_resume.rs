//! Opt-in FLAC recovery for the local MPX decoder. The adapter stops and
//! flushes output before replacing a lost transport. No compressed seek,
//! PCM saved across visits or implicit grant renewal.
use super::super::{DecodeSession, PendingDrain};
use super::{
    AudioFormat, Authorized, Bound, Channel, Error, Format, MAX_BYTES, Request, Selection, Stop,
    Ticket, quantum, validate,
};
use std::io::{self, ErrorKind, Read, Write};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering::Relaxed};
use std::time::{Duration, Instant};

// The sequential decoder can collapse both I/O and validation failures to
// the same error. Only the authenticated exchange can report a transport loss.
struct Attempt {
    replay: AtomicBool,
    remaining: AtomicU64,
    lost: AtomicBool,
    exhausted: AtomicBool,
}

struct Input<'a, C> {
    bound: Bound<'a, C>,
    attempt: Arc<Attempt>,
}

impl<'a, C: Authorized<'a>> Channel<'a> for Input<'a, C> {
    fn source(&self) -> super::super::Source<'a> {
        self.bound.source()
    }

    fn exchange(
        &mut self,
        request: Arc<Request<'a>>,
        frame: &mut [u8],
    ) -> io::Result<(Arc<Request<'a>>, usize)> {
        if self.attempt.replay.load(Relaxed) {
            let left = self.attempt.remaining.load(Relaxed);
            let Some(next) = left.checked_sub(u64::from(request.count)) else {
                self.attempt.exhausted.store(true, Relaxed);
                return Err(ErrorKind::InvalidData.into());
            };
            self.attempt.remaining.store(next, Relaxed);
        }
        let reply = self.bound.exchange(request, frame);
        if let Err(e) = &reply {
            self.attempt.lost.store(
                matches!(
                    e.kind(),
                    ErrorKind::ConnectionReset
                        | ErrorKind::ConnectionAborted
                        | ErrorKind::NetworkDown
                        | ErrorKind::NetworkUnreachable
                        | ErrorKind::TimedOut
                ),
                Relaxed,
            );
        }
        reply
    }

    fn verify(&self, request: &Request<'a>, payload: &[u8]) -> bool {
        self.bound.verify(request, payload)
    }
}

fn capacity_at(format: Format, queued: u64, remaining: Duration) -> Result<(), Error> {
    if queued > (4 * quantum(format)).min(MAX_BYTES / format.frame_bytes()) as u64 {
        return Err(Error::QueueFull);
    }
    let span =
        Duration::from_nanos((queued * 1_000_000_000).div_ceil(u64::from(format.sample_rate)));
    if remaining <= span {
        return Err(Error::InsufficientTime);
    }
    Ok(())
}

/// One immutable recording. Keep the worker alive through output drain.
/// On withdrawal call Stop::revoke, cancel I/O and discard pending audio.
pub struct Worker<'a, C> {
    selection: Selection<'a>,
    format: Format,
    frames: u64,
    remaining: u64,
    serial: u64,
    last_loss: Option<u64>,
    ready: bool,
    stop: Stop,
    drain: Option<PendingDrain<'a, Input<'a, C>>>,
}

impl<C> Drop for Worker<'_, C> {
    fn drop(&mut self) {
        self.stop.revoke();
    }
}

impl<'a, C: Authorized<'a>> Worker<'a, C> {
    /// Supply the approved format, exact frame count and cumulative budget
    /// for prefix requests through the first new PCM of each replacement.
    pub fn new(
        selection: Selection<'a>,
        format: Format,
        frames: u64,
        max_replay_bytes: u64,
    ) -> Result<(Self, Stop), Error> {
        if !(1..1 << 36).contains(&frames)
            || format.channels != 2
            || !matches!(format.bits, 16 | 24)
            || !(8000..=192000).contains(&format.sample_rate)
        {
            return Err(Error::Invalid);
        }
        let stop = Stop(Arc::default());
        Ok((
            Self {
                selection,
                format,
                frames,
                remaining: max_replay_bytes,
                serial: 0,
                last_loss: None,
                ready: true,
                stop: stop.clone(),
                drain: None,
            },
            stop,
        ))
    }

    pub fn confirmed(&self) -> u64 {
        self.stop
            .0
            .gate
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .confirmed
    }

    /// Start or resume after a transport loss only. The callback paces
    /// delivery and serializes scheduling with withdrawal. Report rendered
    /// frames with Stop::confirm. A rejected callback ends this worker.
    /// Only the final interval waits for decoder, frame and input completion.
    #[cfg(mpx_local_flac)]
    pub fn play(
        &mut self,
        channel: C,
        consume: impl FnMut(Ticket, &[u8]) -> bool,
    ) -> Result<(), Error> {
        const _: () = assert!(mpx_flac::API_VERSION == 1);
        let format = self.format;
        let frames = self.frames;
        self.run(
            channel,
            |input, output| {
                let decoder = mpx_flac::Decoder::new(input).map_err(|_| ErrorKind::InvalidData)?;
                if decoder.format() != (format.sample_rate, u32::from(format.bits), 2)
                    || decoder.total_frames() != Some(frames)
                {
                    return Err(ErrorKind::InvalidData.into());
                }
                mpx_flac::decode_frames(decoder, output).map_err(|_| ErrorKind::InvalidData.into())
            },
            consume,
        )
    }

    fn run(
        &mut self,
        channel: C,
        decode: impl FnOnce(&mut dyn Read, &mut dyn Write) -> io::Result<u64>,
        mut consume: impl FnMut(Ticket, &[u8]) -> bool,
    ) -> Result<(), Error> {
        let cursor = self.stop.check()?.confirmed;
        if !self.ready || cursor == self.frames {
            return Err(Error::Invalid);
        }
        self.ready = false;
        let grant = channel.grant();
        drop(self.stop.check()?);
        validate(grant, self.selection, self.serial)?;
        let attempt = Arc::new(Attempt {
            replay: AtomicBool::new(self.serial != 0),
            remaining: AtomicU64::new(self.remaining),
            lost: AtomicBool::new(false),
            exhausted: AtomicBool::new(false),
        });
        self.serial = grant.serial.get();
        let input = Input {
            bound: Bound(channel, grant),
            attempt: attempt.clone(),
        };
        let (session, retire) = DecodeSession::new(
            self.selection.detail,
            input,
            AudioFormat::Flac,
            grant.deadline,
        )
        .map_err(|_| {
            if self.stop.check().is_err() {
                Error::Revoked
            } else if Instant::now() >= grant.deadline {
                Error::Expired
            } else {
                Error::Rejected
            }
        })?;
        self.stop.check()?.reader = Some(retire.clone());
        let format = self.format;
        let stride = format.frame_bytes();
        let mut position = 0;
        let mut failure = Error::Rejected;
        let mut terminal = None;
        let admit = |end: u64| {
            let gate = self.stop.check()?;
            retire.check().map_err(|_| Error::Expired)?;
            capacity_at(
                format,
                end - gate.confirmed,
                grant.deadline.saturating_duration_since(Instant::now()),
            )
        };
        let result = session.native_flac(cursor, format.sample_rate).run(
            2,
            format.bits as u8,
            Some(self.frames),
            decode,
            |block| {
                let next = position + (block.len() / stride) as u64;
                let mut start = position.max(cursor);
                if next > start {
                    let skip = (start - position) as usize * stride;
                    for bytes in block[skip..].chunks(quantum(format) * stride) {
                        let end = start + (bytes.len() / stride) as u64;
                        if let Err(reason) = admit(end) {
                            failure = reason;
                            return Err(ErrorKind::BrokenPipe.into());
                        }
                        let ticket = Ticket {
                            reader: retire.clone(),
                            start,
                            end,
                        };
                        if end == self.frames {
                            // The decoder can still fail after its last write.
                            // Own one FrameSink fragment (at most 16 KiB).
                            terminal = Some((ticket, Box::<[u8]>::from(bytes)));
                        } else {
                            attempt.replay.store(false, Relaxed);
                            if !consume(ticket, bytes) {
                                return Err(ErrorKind::BrokenPipe.into());
                            }
                            retire.check()?;
                        }
                        start = end;
                    }
                }
                position = next;
                Ok(())
            },
        );
        self.remaining = attempt.remaining.load(Relaxed);
        // Checking a drain calls the channel. Never hold the gate across
        // adapter code, including a source check or dropping the connection.
        let drain = result
            .ok()
            .filter(|d| d.check().ok() == Some(self.frames) && position == self.frames)
            .filter(|d| {
                let Some((ticket, bytes)) = terminal else {
                    return false;
                };
                // Validation consumed time. Recheck the full unconfirmed
                // window and release the gate before calling the host.
                if let Err(reason) = admit(ticket.end) {
                    failure = reason;
                    return false;
                }
                consume(ticket, &bytes) && d.check().ok() == Some(self.frames)
            });
        let mut gate = self.stop.check()?;
        if Instant::now() >= grant.deadline {
            failure = Error::Expired;
        } else if let Some(drain) = drain {
            self.drain = Some(drain);
            return Ok(());
        } else if attempt.exhausted.load(Relaxed) {
            failure = Error::Exhausted;
        } else if attempt.lost.load(Relaxed) {
            if self.last_loss == Some(gate.confirmed) || self.remaining == 0 {
                failure = Error::Exhausted;
            } else {
                self.last_loss = Some(gate.confirmed);
                self.ready = true;
                failure = Error::Disconnected;
            }
        }
        gate.reader = None;
        Err(failure)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::playlist::{Prepared, Source};
    use crate::stream::resume::Grant;
    use std::num::NonZeroU64;
    const HASH: &str = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const FRAMES: u64 = 16384;
    const FORMAT: Format = Format {
        sample_rate: 44100,
        channels: 2,
        bits: 16,
    };
    enum Fault {
        None,
        Lost,
        Deny,
        Short,
        Change,
        Withdraw(Stop),
    }
    struct Peer {
        grant: Grant<'static>,
        fault: Fault,
    }
    fn peer(serial: u64, fault: Fault) -> Peer {
        let selection = Selection {
            device: NonZeroU64::MIN,
            session: 1,
            publication: HASH,
            version: HASH,
            detail: Prepared {
                source: Source {
                    server: NonZeroU64::MIN,
                    library: "test",
                },
                track: "selected",
                sha256: HASH,
                bytes: 4 * FRAMES,
            },
        };
        Peer {
            grant: Grant {
                selection,
                serial: NonZeroU64::new(serial).unwrap(),
                deadline: Instant::now() + Duration::from_secs(60),
            },
            fault,
        }
    }
    impl Authorized<'static> for Peer {
        fn grant(&self) -> Grant<'static> {
            self.grant
        }
    }
    impl Channel<'static> for Peer {
        fn source(&self) -> Source<'static> {
            self.grant.selection.detail.source
        }
        fn exchange(
            &mut self,
            req: Arc<Request<'static>>,
            frame: &mut [u8],
        ) -> io::Result<(Arc<Request<'static>>, usize)> {
            let offset = req.offset;
            let count = req.count;
            assert_eq!(count, 32768);
            let mut out = &mut frame[..];
            out.write_all(b"\0MPX")?;
            out.write_all(&count.to_be_bytes())?;
            for i in offset..offset + u64::from(count) {
                out.write_all(&[(i % 251) as u8])?;
            }
            writeln!(
                out,
                r#"{{"ok":true,"result":{{"mime":"audio/flac","offset":{offset},"sha256":"{HASH}","size":65536,"track":"selected"}}}}"#
            )?;
            let left = out.len();
            let n = frame.len() - left;
            if offset != 0 {
                match &self.fault {
                    Fault::None => (),
                    Fault::Lost => return Err(ErrorKind::UnexpectedEof.into()),
                    Fault::Short => return Ok((req, n - 1)),
                    Fault::Deny => return Err(ErrorKind::PermissionDenied.into()),
                    Fault::Change => {
                        self.grant.serial = NonZeroU64::new(90).unwrap();
                        return Err(ErrorKind::ConnectionReset.into());
                    }
                    Fault::Withdraw(stop) => {
                        stop.revoke();
                        return Err(ErrorKind::ConnectionReset.into());
                    }
                }
            }
            Ok((req, n))
        }
        fn verify(&self, request: &Request<'static>, bytes: &[u8]) -> bool {
            bytes.iter().copied().eq((request.offset..)
                .take(request.count as usize)
                .map(|x| (x % 251) as u8))
        }
    }

    // The portable tests exercise input framing and the output cursor without
    // linking a decoder. The optional MPX decoder is qualified separately.
    fn copy_frames(input: &mut dyn Read, output: &mut dyn Write) -> io::Result<u64> {
        let mut b = [0; 16384];
        for _ in 0..4 {
            input.read_exact(&mut b)?;
            output.write_all(&b)?;
        }
        Ok(FRAMES)
    }
    fn worker(limit: u64) -> (Worker<'static, Peer>, Stop) {
        Worker::new(peer(1, Fault::None).grant.selection, FORMAT, FRAMES, limit).unwrap()
    }

    fn terminal_failure(fault: &str) {
        let (mut w, stop) = worker(0);
        let result = w.run(
            peer(1, Fault::None),
            |input, output| {
                let mut block = [0; 16384];
                for i in 0..4 {
                    if fault != "unread" || i < 3 {
                        input.read_exact(&mut block)?;
                    }
                    output.write_all(&block)?;
                }
                match fault {
                    "decoder" => Err(ErrorKind::InvalidData.into()),
                    "count" => Ok(FRAMES - 1),
                    "withdraw" => {
                        stop.revoke();
                        Ok(FRAMES)
                    }
                    _ => Ok(FRAMES),
                }
            },
            |ticket, _| {
                stop.confirm(&ticket, ticket.frames().end).unwrap();
                true
            },
        );
        let expected = if fault == "withdraw" {
            Error::Revoked
        } else {
            Error::Rejected
        };
        assert_eq!(result, Err(expected));
        assert_eq!(
            w.confirmed(),
            FRAMES - 4096,
            "{fault} released terminal PCM"
        );
    }

    #[test]
    fn terminal_decoder_failure() {
        terminal_failure("decoder");
    }

    #[test]
    fn terminal_wrong_count() {
        terminal_failure("count");
    }

    #[test]
    fn terminal_unread_source() {
        terminal_failure("unread");
    }

    #[test]
    fn terminal_withdrawal() {
        terminal_failure("withdraw");
    }

    #[test]
    fn terminal_only_replay_stays_charged_through_validation() {
        fn late_read(input: &mut dyn Read, output: &mut dyn Write) -> io::Result<u64> {
            let mut block = [0; 16384];
            input.read_exact(&mut block)?;
            for _ in 0..3 {
                output.write_all(&block)?;
            }
            output.write_all(&block[..16380])?;
            output.write_all(&[1, 2, 3, 4])?;
            for _ in 0..3 {
                input.read_exact(&mut block)?;
            }
            Ok(FRAMES)
        }
        for limit in [65535, 65536] {
            let (mut w, stop) = worker(limit);
            let lost = w.run(peer(1, Fault::Lost), late_read, |ticket, _| {
                let end = ticket.frames().end;
                if end < FRAMES {
                    stop.confirm(&ticket, end).unwrap();
                }
                true
            });
            assert_eq!(lost, Err(Error::Disconnected));
            assert_eq!(w.confirmed(), FRAMES - 1);
            let replacement = w.run(peer(2, Fault::None), late_read, |ticket, pcm| {
                assert_eq!(ticket.frames(), FRAMES - 1..FRAMES);
                assert_eq!(pcm, [1, 2, 3, 4]);
                stop.confirm(&ticket, FRAMES).unwrap();
                true
            });
            if limit == 65535 {
                assert_eq!(replacement, Err(Error::Exhausted), "terminal replay budget");
                assert_eq!(w.confirmed(), FRAMES - 1);
            } else {
                assert_eq!(replacement, Ok(()));
                assert_eq!(w.confirmed(), FRAMES);
            }
        }
    }

    #[test]
    fn host_replays_only_the_unconfirmed_suffix_within_budget() {
        use super::super::host::{Host, OpenError, play_flac};

        #[derive(Default)]
        struct Sink {
            opens: u64,
            flushes: u64,
            samples: Vec<u8>,
        }
        impl Host<'static> for Sink {
            type Reader = Peer;
            fn open(&mut self, _: &Stop, _: Instant) -> Result<(Peer, Duration), OpenError> {
                assert_eq!(self.flushes, self.opens);
                self.opens += 1;
                let fault = if self.opens == 1 {
                    Fault::Lost
                } else {
                    Fault::None
                };
                Ok((peer(self.opens, fault), Duration::ZERO))
            }
            fn schedule(&mut self, stop: &Stop, ticket: Ticket, pcm: &[u8]) -> bool {
                let range = ticket.frames();
                if self.opens == 1 && range.start > 0 {
                    return true;
                }
                assert_eq!(range.start as usize * 4, self.samples.len());
                let end = if self.opens == 1 { 4095 } else { range.end };
                stop.confirm(&ticket, end).unwrap();
                self.samples
                    .extend_from_slice(&pcm[..(end - range.start) as usize * 4]);
                true
            }
            fn flush(&mut self) -> bool {
                self.flushes += 1;
                true
            }
        }

        for (budget, expected, frames) in [
            (32767, Err(Error::Exhausted), 4095),
            (32768, Ok(()), FRAMES),
        ] {
            let mut host = Sink::default();
            let selection = peer(1, Fault::None).grant.selection;
            let result = play_flac(
                selection,
                FORMAT,
                FRAMES,
                budget,
                &mut host,
                |worker, channel, consume| worker.run(channel, copy_frames, consume),
            );
            assert_eq!(result, expected);
            assert_eq!(host.opens, 2);
            assert_eq!(host.flushes, 1 + u64::from(expected.is_err()));
            assert!(
                host.samples
                    .into_iter()
                    .eq((0..frames * 4).map(|x| (x % 251) as u8))
            );
        }
    }

    #[test]
    fn host_reports_short_decoder_intervals_across_a_reset() {
        use super::super::host::{Host, OpenError, play_flac};

        #[derive(Default)]
        struct Sink {
            visits: u64,
            cursor: u64,
            pending: Vec<super::super::RenderTicket>,
        }
        impl Host<'static> for Sink {
            type Reader = Peer;
            fn open(&mut self, _: &Stop, _: Instant) -> Result<(Peer, Duration), OpenError> {
                self.visits += 1;
                let fault = if self.visits == 1 {
                    Fault::Lost
                } else {
                    Fault::None
                };
                Ok((peer(self.visits, fault), Duration::ZERO))
            }
            fn schedule(&mut self, stop: &Stop, ticket: Ticket, pcm: &[u8]) -> bool {
                let span = stop.admit(ticket).unwrap();
                assert_eq!(span.window_frames(), 17_640);
                let r = span.frames();
                assert!(
                    pcm.iter()
                        .copied()
                        .eq((r.start * 4..r.end * 4).map(|i| (i % 251) as u8))
                );
                if self.visits == 1 {
                    // Retain many short intervals. The frame bound still holds.
                    if r.start == 0 {
                        stop.report(&span, 255, FORMAT.sample_rate).unwrap();
                        self.cursor = 255;
                    }
                    self.pending.push(span);
                } else {
                    assert_eq!(r.start, self.cursor);
                    assert_eq!(span.origin(), 255);
                    stop.report(&span, r.end - 255, FORMAT.sample_rate).unwrap();
                    self.cursor = r.end;
                }
                true
            }
            fn flush(&mut self) -> bool {
                assert_eq!(self.pending.len(), 32);
                self.pending.clear();
                true
            }
        }

        let mut host = Sink::default();
        play_flac(
            peer(1, Fault::None).grant.selection,
            FORMAT,
            FRAMES,
            32768,
            &mut host,
            |worker, channel, consume| {
                worker.run(
                    channel,
                    |input, output| {
                        let mut block = [0; 1024];
                        for _ in 0..64 {
                            input.read_exact(&mut block)?;
                            output.write_all(&block)?;
                        }
                        Ok(FRAMES)
                    },
                    consume,
                )
            },
        )
        .unwrap();
        assert_eq!((host.visits, host.cursor), (2, FRAMES));
    }

    #[test]
    fn replace_after_loss_at_exact_confirmation() {
        let (mut w, stop) = worker(65536);
        let mut joined = vec![];
        let mut stale = None;
        assert_eq!(
            w.run(peer(1, Fault::Lost), copy_frames, |ticket, b| {
                if ticket.frames().start == 0 {
                    stop.confirm(&ticket, 4095).unwrap();
                    joined.extend_from_slice(&b[..4095 * 4]);
                    stale = Some(ticket);
                }
                true
            }),
            Err(Error::Disconnected)
        );
        assert_eq!(w.confirmed(), 4095);
        w.run(peer(2, Fault::None), copy_frames, |t, b| {
            assert_eq!(t.frames().start as usize * 4, joined.len());
            assert_eq!(
                stop.confirm(stale.as_ref().unwrap(), 4096),
                Err(Error::Invalid)
            );
            joined.extend_from_slice(b);
            stop.confirm(&t, t.frames().end).unwrap();
            true
        })
        .unwrap();
        assert_eq!(w.confirmed(), FRAMES);
        assert!(
            joined
                .into_iter()
                .eq((0..FRAMES * 4).map(|x| (x % 251) as u8))
        );
        assert_eq!(
            w.run(peer(3, Fault::None), copy_frames, |_, _| panic!()),
            Err(Error::Invalid)
        );
    }

    #[test]
    fn only_transport_loss_allows_replacement() {
        for fault in [Fault::Deny, Fault::Short, Fault::Change] {
            let (mut w, _) = worker(65536);
            assert_eq!(
                w.run(peer(1, fault), copy_frames, |_, _| true),
                Err(Error::Rejected)
            );
            assert_eq!(
                w.run(peer(2, Fault::None), copy_frames, |_, _| panic!()),
                Err(Error::Invalid)
            );
        }
        let (mut w, stop) = worker(65536);
        assert_eq!(
            w.run(peer(1, Fault::Withdraw(stop)), copy_frames, |_, _| true),
            Err(Error::Revoked)
        );
        let (mut w, _) = worker(65536);
        let error = w.run(
            peer(1, Fault::None),
            |_, _| Err(ErrorKind::ConnectionReset.into()),
            |_, _| panic!(),
        );
        assert_eq!(error, Err(Error::Rejected));
        let (mut w, _) = worker(65536);
        assert_eq!(
            w.run(peer(1, Fault::None), copy_frames, |_, _| false),
            Err(Error::Rejected)
        );
    }

    #[test]
    fn replacement_limits_and_binding() {
        for case in 0..6 {
            let (mut w, _) = worker(if case == 0 { 32767 } else { 65536 });
            assert_eq!(
                w.run(peer(1, Fault::Lost), copy_frames, |_, _| true),
                Err(Error::Disconnected)
            );
            let mut next = peer(2, Fault::Lost);
            let expected = match case {
                0 | 1 => Error::Exhausted,
                2 => {
                    next.grant.serial = NonZeroU64::MIN;
                    Error::Rejected
                }
                3 => {
                    next.grant.selection.device = NonZeroU64::new(2).unwrap();
                    Error::Rejected
                }
                4 => {
                    next.grant.deadline = Instant::now();
                    Error::Expired
                }
                _ => {
                    next.grant.selection.version =
                        "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
                    Error::Rejected
                }
            };
            let result = w.run(next, copy_frames, |_, _| {
                assert_eq!(case, 1, "unadmitted replacement reached output");
                true
            });
            assert_eq!(result, Err(expected));
        }
    }

    #[test]
    fn confirmed_progress_does_not_refund_replay_bytes() {
        let (mut w, stop) = worker(65_535);
        for frame in [1, 2] {
            let lost = w.run(peer(frame, Fault::Lost), copy_frames, |ticket, _| {
                if ticket.frames().start == frame - 1 {
                    stop.confirm(&ticket, frame).unwrap();
                }
                true
            });
            assert_eq!(lost, Err(Error::Disconnected));
            assert_eq!(w.confirmed(), frame);
        }
        // The first replacement already spent 32 KiB. The next header
        // request would exceed the total by one byte, despite progress.
        assert_eq!(
            w.run(peer(3, Fault::None), copy_frames, |_, _| panic!(
                "refunded replay bytes"
            )),
            Err(Error::Exhausted)
        );
        assert_eq!(w.confirmed(), 2);
    }

    #[test]
    fn scheduled_frames_need_time_to_finish_before_expiry() {
        let interval = Duration::from_millis(100);
        assert_eq!(
            capacity_at(FORMAT, 4410, interval),
            Err(Error::InsufficientTime)
        );
        assert_eq!(
            capacity_at(FORMAT, 4410, interval + Duration::from_nanos(1)),
            Ok(())
        );
        assert_eq!(
            capacity_at(FORMAT, 1, Duration::from_nanos(22676)),
            Err(Error::InsufficientTime)
        );
        assert_eq!(capacity_at(FORMAT, 1, Duration::from_nanos(22677)), Ok(()));
        let high = Format {
            sample_rate: 192000,
            bits: 24,
            ..FORMAT
        };
        assert_eq!(
            capacity_at(high, 19201, Duration::from_secs(1)),
            Err(Error::QueueFull)
        );
    }

    #[test]
    fn bounded_pending_output_and_drain() {
        let (mut w, stop) = worker(65536);
        let mut last = None;
        w.run(peer(1, Fault::None), copy_frames, |t, _| {
            if t.frames().end == FRAMES {
                last = Some(t);
            } else {
                stop.confirm(&t, t.frames().end).unwrap();
            }
            true
        })
        .unwrap();
        let last = last.unwrap();
        stop.confirm(&last, FRAMES - 1).unwrap();
        drop(w);
        assert_eq!(stop.confirm(&last, FRAMES), Err(Error::Revoked));
        let (mut w, _) = worker(65536);
        w.format.sample_rate = 8000;
        assert_eq!(
            w.run(peer(1, Fault::None), copy_frames, |_, _| true),
            Err(Error::QueueFull)
        );
    }
}
