//! Offline, opt-in PCM WAVE and FLAC recovery for a serial decoder worker.
//! The host authenticates each fresh channel and drives output and cancellation.
//! No transport, persistence or device playback lives here.

use super::{AudioFormat, Channel, Prepared, RangeReader, Request, Retire, digest};
use crate::renderer::{Format, Wave};
use std::io::{self, ErrorKind, Read, Seek, SeekFrom};
use std::num::NonZeroU64;
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

#[cfg(any(test, mpx_local_flac))]
#[path = "flac_resume.rs"]
pub mod flac;

#[path = "host.rs"]
pub mod host;

#[path = "session.rs"]
pub mod session;

#[path = "ledger.rs"]
mod ledger;
pub use ledger::RenderTicket;

const RETRY_WINDOW: Duration = Duration::from_secs(5);
const RETRY_MS: [u64; 6] = [0, 125, 250, 375, 750, 1500];

/// At most six 100 ms blocks per read. Only one 192 kHz stereo PCM24 block fits.
pub const MAX_BYTES: usize = 115_200;

#[derive(Clone, Copy, PartialEq, Eq)]
pub struct Selection<'a> {
    pub device: NonZeroU64,
    pub session: u8,
    pub publication: &'a str,
    pub version: &'a str,
    pub detail: Prepared<'a>,
}

/// Local evidence from a trusted adapter. The serial increases across restarts
/// of the peer. Only a newly negotiated, independently approved visit qualifies.
#[derive(Clone, Copy, PartialEq, Eq)]
pub struct Grant<'a> {
    pub selection: Selection<'a>,
    pub serial: NonZeroU64,
    pub deadline: Instant,
}

fn validate(grant: Grant<'_>, s: Selection<'_>, previous: u64) -> Result<(), Error> {
    if grant.selection != s
        || grant.serial.get() <= previous
        || !(1..=8).contains(&s.session)
        || !digest(s.publication)
        || !digest(s.version)
    {
        return Err(Error::Rejected);
    }
    let now = Instant::now();
    if grant.deadline <= now {
        return Err(Error::Expired);
    }
    if grant.deadline.duration_since(now) > Duration::from_secs(300) {
        return Err(Error::Rejected);
    }
    Ok(())
}

pub trait Authorized<'a>: Channel<'a> {
    /// Immutable for this channel. Report lost authority via Stop immediately.
    fn grant(&self) -> Grant<'a>;
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Error {
    /// The host may negotiate a fresh channel after flushing its output.
    Disconnected,
    Expired,
    Revoked,
    Rejected,
    /// A stale callback, bad output size or invalid call order.
    Invalid,
    /// Keep the staged batch until earlier frames have played.
    QueueFull,
    /// This grant would end before all scheduled audio could finish.
    InsufficientTime,
    /// Automatic recovery ended without confirmed progress. Stop playback.
    Exhausted,
}

#[derive(Default)]
struct Gate {
    confirmed: u64,
    revoked: bool,
    path_changed: bool,
    reader: Option<Retire>,
    ledger: Option<ledger::Ledger>,
}

impl Gate {
    fn reader_for(&self, ticket: &Ticket) -> Result<&Retire, Error> {
        let reader = self.reader.as_ref().ok_or(Error::Disconnected)?;
        if !Arc::ptr_eq(&reader.0, &ticket.reader.0) {
            return Err(Error::Invalid);
        }
        Ok(reader)
    }
}

#[derive(Default)]
struct Signals {
    gate: Mutex<Gate>,
    changed: Condvar,
}

/// Out-of-band output confirmations and permanent cancellation across visits.
/// The host must interrupt any blocked exchange and discard queued output.
#[derive(Clone)]
pub struct Stop(Arc<Signals>);

impl Stop {
    pub fn revoke(&self) {
        let mut gate = self.0.gate.lock().unwrap_or_else(|e| e.into_inner());
        self.revoke_locked(&mut gate);
    }

    fn revoke_locked(&self, gate: &mut Gate) {
        gate.revoked = true;
        self.0.changed.notify_all();
        if let Some(reader) = gate.reader.take() {
            reader.retire();
        }
    }

    /// Wake a pending retry on a host-observed route change. No existing
    /// channel is upgraded and this signal conveys no authority.
    pub fn path_changed(&self) {
        if let Ok(mut gate) = self.check() {
            gate.path_changed = true;
            self.0.changed.notify_all();
        }
    }

    /// Report actual output in order, including while the worker is fetching
    /// the next range. The cursor is the first frame not yet played.
    pub fn confirm(&self, ticket: &Ticket, through: u64) -> Result<(), Error> {
        let mut gate = self.check()?;
        let reader = gate.reader_for(ticket)?;
        if gate.ledger.as_ref().is_some_and(|l| !l.covers(ticket.end))
            || ticket.start > gate.confirmed
            || through <= gate.confirmed
            || through > ticket.end
        {
            return Err(Error::Invalid);
        }
        reader.check().map_err(|_| Error::Expired)?;
        gate.confirmed = through;
        self.0.changed.notify_all();
        Ok(())
    }

    fn wait_retry(&self, delay: u64, until: Instant) -> Result<Option<Duration>, Error> {
        let budget = until.saturating_duration_since(Instant::now());
        let (mut gate, _) = self
            .0
            .changed
            .wait_timeout_while(
                self.check()?,
                Duration::from_millis(delay).min(budget),
                |g| !g.revoked && !g.path_changed,
            )
            .map_err(|_| Error::Revoked)?;
        if gate.revoked {
            return Err(Error::Revoked);
        }
        gate.path_changed = false;
        let budget = until.saturating_duration_since(Instant::now());
        Ok((!budget.is_zero()).then_some(budget))
    }

    fn check(&self) -> Result<std::sync::MutexGuard<'_, Gate>, Error> {
        let gate = self.0.gate.lock().map_err(|_| Error::Revoked)?;
        if gate.revoked {
            return Err(Error::Revoked);
        }
        Ok(gate)
    }
}

// Check the adapter's full local binding on both sides of the exchange.
// Reader also validates origin, source, MPX1 framing and payload integrity.
struct Bound<'a, C>(C, Grant<'a>);

impl<'a, C: Authorized<'a>> Bound<'a, C> {
    fn bound(&self) -> bool {
        self.0.grant() == self.1 && self.0.source() == self.1.selection.detail.source
    }
}

impl<'a, C: Authorized<'a>> Channel<'a> for Bound<'a, C> {
    fn source(&self) -> super::Source<'a> {
        self.0.source()
    }

    fn exchange(
        &mut self,
        request: Arc<Request<'a>>,
        frame: &mut [u8],
    ) -> io::Result<(Arc<Request<'a>>, usize)> {
        if !self.bound() {
            return Err(ErrorKind::PermissionDenied.into());
        }
        let result = self.0.exchange(request, frame);
        if !self.bound() {
            return Err(ErrorKind::PermissionDenied.into());
        }
        // Only a transport EOF, never a parser EOF, can trigger a restart.
        result.map_err(|e| match e.kind() {
            ErrorKind::UnexpectedEof => ErrorKind::ConnectionAborted.into(),
            _ => e,
        })
    }

    fn verify(&self, request: &Request<'a>, payload: &[u8]) -> bool {
        self.0.verify(request, payload) && self.bound()
    }
}

// Coalesce the usual WAV header into one request without placing a cache
// outside the reader's retirement check. Seeks discard unread bytes.
struct Input<'a, C>(RangeReader<'a, Bound<'a, C>>);

impl<'a, C: Authorized<'a>> Read for Input<'a, C> {
    fn read(&mut self, bytes: &mut [u8]) -> io::Result<usize> {
        self.0.read_with_floor(bytes, 64)
    }
}

impl<C> Seek for Input<'_, C> {
    fn seek(&mut self, from: SeekFrom) -> io::Result<u64> {
        self.0.seek(from)
    }
}

struct Visit<'a, C> {
    id: Arc<()>,
    wave: Wave<Input<'a, C>>,
    blocks: usize,
    queue_blocks: usize,
}

/// Identifies a verified read. Commit one or more frame-aligned slices
/// in order until their lengths sum to bytes().
pub struct Pending {
    id: Arc<()>,
    start: u64,
    bytes: usize,
}

impl Pending {
    pub fn bytes(&self) -> usize {
        self.bytes
    }
}

/// A contiguous scheduled interval. Only a matching generation can confirm it.
pub struct Ticket {
    reader: Retire,
    start: u64,
    end: u64,
}

impl Ticket {
    pub fn frames(&self) -> std::ops::Range<u64> {
        self.start..self.end
    }
}

pub struct Worker<'a, C> {
    selection: Selection<'a>,
    stop: Stop,
    serial: u64,
    visit: Option<Visit<'a, C>>,
    scheduled: u64,
    staged: Vec<u8>,
    layout: Option<(Format, u64)>,
    last_retry: Option<u64>,
}

impl<C> Drop for Worker<'_, C> {
    fn drop(&mut self) {
        self.stop.revoke();
    }
}

impl<'a, C: Authorized<'a>> Worker<'a, C> {
    pub fn new(selection: Selection<'a>) -> (Self, Stop) {
        let stop = Stop(Arc::default());
        let worker = Self {
            selection,
            stop: stop.clone(),
            serial: 0,
            visit: None,
            scheduled: 0,
            staged: Vec::new(),
            layout: None,
            last_retry: None,
        };
        (worker, stop)
    }

    pub fn confirmed(&self) -> u64 {
        self.stop
            .0
            .gate
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .confirmed
    }

    /// Retire before dropping a failed peer. Never use a transport error to
    /// recover from a simultaneous expiry, withdrawal or malformed response.
    fn discard(&mut self, mut reason: Error) -> Error {
        match self.stop.check() {
            Err(_) => reason = Error::Revoked,
            Ok(mut gate) => {
                if let Some(reader) = gate.reader.take() {
                    let mut life = reader.0.lock().unwrap_or_else(|e| e.into_inner());
                    life.retired = true;
                    if life.deadline.is_some_and(|end| Instant::now() >= end) {
                        reason = Error::Expired;
                    }
                }
                gate.revoked = reason != Error::Disconnected;
            }
        }
        self.visit = None;
        self.staged.clear();
        self.scheduled = self.confirmed();
        reason
    }

    fn failed(&mut self, error: io::Error) -> Error {
        self.discard(match error.kind() {
            ErrorKind::ConnectionReset
            | ErrorKind::ConnectionAborted
            | ErrorKind::NetworkDown
            | ErrorKind::NetworkUnreachable
            | ErrorKind::TimedOut => Error::Disconnected,
            _ => Error::Rejected,
        })
    }

    /// Call only after the old output has stopped. An unconfirmed prefix
    /// will be read again. This never extends an expired or withdrawn grant.
    pub fn disconnect(&mut self) -> Result<(), Error> {
        if self.visit.is_none() {
            return Err(Error::Invalid);
        }
        match self.discard(Error::Disconnected) {
            Error::Disconnected => Ok(()),
            failure => Err(failure),
        }
    }

    /// The host has already stopped and flushed output after disconnection.
    /// Negotiate a fresh eligible channel and stage its first batch, retrying
    /// transport loss only. The adapter must enforce the supplied timeout,
    /// interrupt blocked I/O on withdrawal and independently authorize each
    /// attempt. One sequence per confirmed cursor prevents restart loops.
    pub fn recover(
        &mut self,
        mut open: impl FnMut(Duration) -> Result<(C, Duration), Error>,
    ) -> Result<(Format, Option<Pending>), Error> {
        let cursor = self.stop.check()?.confirmed;
        if self.serial == 0 || self.visit.is_some() {
            return Err(Error::Invalid);
        }
        if self.last_retry == Some(cursor) {
            return Err(self.discard(Error::Exhausted));
        }
        self.last_retry = Some(cursor);
        let until = Instant::now() + RETRY_WINDOW;
        for delay in RETRY_MS {
            let Some(budget) = self.stop.wait_retry(delay, until)? else {
                break;
            };
            let attempt = open(budget);
            drop(self.stop.check()?);
            if Instant::now() >= until {
                break;
            }
            let (channel, mean_setup) = match attempt {
                Ok(fresh) => fresh,
                Err(Error::Disconnected) => continue,
                Err(reason) => return Err(self.discard(reason)),
            };
            let result = self
                .connect_measured(channel, mean_setup)
                .and_then(|format| {
                    if Instant::now() >= until {
                        return Err(Error::Exhausted);
                    }
                    self.stage().map(|batch| (format, batch))
                });
            match result {
                Err(Error::Disconnected) => continue,
                Err(reason) if self.visit.is_none() => return Err(reason),
                Err(reason) => return Err(self.discard(reason)),
                Ok(ready) if Instant::now() < until => return Ok(ready),
                _ => break,
            }
        }
        Err(self.discard(Error::Exhausted))
    }

    /// Probe each new peer independently before seeking to the last confirmed
    /// frame. A rejected grant or malformed recording ends this worker.
    pub fn connect(&mut self, channel: C) -> Result<Format, Error> {
        self.connect_measured(channel, Duration::ZERO)
    }

    /// Optional latency hint measured locally during the new negotiation.
    /// Pass the mean duration of setup round trips, or zero if unknown.
    /// This only selects a bounded read and queue budget for this visit.
    pub fn connect_measured(&mut self, channel: C, mean_setup: Duration) -> Result<Format, Error> {
        if self.visit.is_some() {
            return Err(Error::Invalid);
        }
        drop(self.stop.check()?);
        let grant = channel.grant();
        let s = self.selection;
        if let Err(reason) = validate(grant, s, self.serial) {
            return Err(self.discard(reason));
        }
        self.serial = grant.serial.get();
        let (mut reader, retire) = RangeReader::sequential(
            s.detail,
            Bound(channel, grant),
            AudioFormat::Wave,
            grant.deadline,
        )
        .map_err(|e| self.failed(e))?;
        reader.limit = MAX_BYTES;
        self.stop.check()?.reader = Some(retire);
        let mut wave = Wave::open(Input(reader)).map_err(|e| self.failed(e))?;
        wave.seek_frame(self.confirmed())
            .map_err(|e| self.failed(e))?;
        let format = wave.format();
        let layout = (format, wave.frames());
        if self.layout.is_some_and(|old| old != layout) {
            return Err(self.discard(Error::Rejected));
        }
        self.layout = Some(layout);
        let blocks = if mean_setup >= Duration::from_millis(100) {
            capacity(format).min(6)
        } else {
            max_blocks(format)
        };
        self.visit = Some(Visit {
            id: Arc::new(()),
            wave,
            blocks,
            queue_blocks: blocks.max(4),
        });
        drop(self.admit()?);
        Ok(format)
    }

    fn admit(&self) -> Result<std::sync::MutexGuard<'_, Gate>, Error> {
        let gate = self.stop.check()?;
        let reader = gate.reader.as_ref().ok_or(Error::Disconnected)?;
        reader.check().map_err(|_| Error::Expired)?;
        Ok(gate)
    }

    /// Read ahead one bounded batch. None means end of input.
    /// Output may still be draining at EOF.
    pub fn stage(&mut self) -> Result<Option<Pending>, Error> {
        drop(self.admit()?);
        if !self.staged.is_empty() {
            return Err(Error::Invalid);
        }
        let visit = self.visit.as_mut().ok_or(Error::Disconnected)?;
        let format = visit.wave.format();
        let batch = quantum(format) * visit.blocks;
        prepare_staging(&mut self.staged, batch * format.frame_bytes());
        let start = Instant::now();
        let frames = match visit.wave.read_frames(&mut self.staged) {
            Ok(n) => n,
            Err(e) => return Err(self.failed(e)),
        };
        self.staged.truncate(frames * format.frame_bytes());
        // Keep the larger reserve for this visit. A single unusually fast
        // response gives little evidence that later jitter has subsided.
        if visit.queue_blocks == 4 {
            visit.blocks = adapt(format, visit.blocks, start.elapsed());
        }
        let pending = (frames > 0).then(|| Pending {
            id: visit.id.clone(),
            start: self.scheduled,
            bytes: self.staged.len(),
        });
        drop(self.admit()?);
        Ok(pending)
    }

    /// Publish whole frames from a verified batch. Hold the cancellation gate through
    /// the bounded copy. The host must serialize scheduling with withdrawal.
    pub fn commit(&mut self, pending: &Pending, output: &mut [u8]) -> Result<Ticket, Error> {
        let gate = self.stop.check()?;
        let visit = self.visit.as_ref().ok_or(Error::Disconnected)?;
        let format = visit.wave.format();
        let reader = gate.reader.as_ref().ok_or(Error::Disconnected)?;
        let life = reader.active().map_err(|_| Error::Expired)?;
        let stride = format.frame_bytes();
        if !Arc::ptr_eq(&visit.id, &pending.id)
            || pending.bytes != self.staged.len()
            || output.is_empty()
            || !output.len().is_multiple_of(stride)
        {
            return Err(Error::Invalid);
        }
        // Cursor only advances within a visit. Old batches cannot contribute
        // more once all their frames have been scheduled.
        let offset = (self.scheduled - pending.start) as usize * stride;
        let bytes = self
            .staged
            .get(offset..)
            .and_then(|tail| tail.get(..output.len()))
            .ok_or(Error::Invalid)?;
        let end = self.scheduled + (output.len() / stride) as u64;
        let queued = end - gate.confirmed;
        if queued > (visit.queue_blocks * quantum(format)) as u64 {
            return Err(Error::QueueFull);
        }
        let duration =
            Duration::from_nanos((queued * 1_000_000_000).div_ceil(u64::from(format.sample_rate)));
        if life
            .deadline
            .is_none_or(|end| end.saturating_duration_since(Instant::now()) <= duration)
        {
            return Err(Error::InsufficientTime);
        }
        let ticket = Ticket {
            reader: reader.clone(),
            start: self.scheduled,
            end,
        };
        output.copy_from_slice(bytes);
        if offset + output.len() == self.staged.len() {
            self.staged.clear();
        }
        self.scheduled = end;
        Ok(ticket)
    }

    /// Advance only through contiguous frames actually rendered. A late
    /// callback from an old visit cannot confirm a replacement's samples.
    pub fn confirm(&mut self, ticket: &Ticket, through: u64) -> Result<(), Error> {
        self.stop.confirm(ticket, through)
    }
}

// A fast to slow handoff can change four blocks into six. Ordinary
// geometric growth would then reserve eight blocks in this buffer.
fn prepare_staging(staged: &mut Vec<u8>, bytes: usize) {
    debug_assert!(staged.is_empty() && bytes <= MAX_BYTES);
    staged.reserve_exact(bytes);
    staged.resize(bytes, 0);
}

fn quantum(format: Format) -> usize {
    format.sample_rate as usize / 10
}

fn capacity(format: Format) -> usize {
    MAX_BYTES / (quantum(format) * format.frame_bytes())
}

fn max_blocks(format: Format) -> usize {
    capacity(format).min(4)
}

// Start grouped. Reduce speculative transfer gradually on a fast path,
// restoring the largest safe batch as exchange time approaches its coverage.
fn adapt(format: Format, blocks: usize, elapsed: Duration) -> usize {
    let coverage = Duration::from_millis(100 * blocks as u64);
    if elapsed >= coverage * 3 / 4 {
        max_blocks(format)
    } else if elapsed <= coverage / 4 {
        blocks.saturating_sub(1).max(1)
    } else {
        blocks
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn larger_refill_does_not_double_staging_on_reconnect() {
        let mut bytes = Vec::new();
        for size in [70_560, 105_840, 17_640, MAX_BYTES] {
            bytes.clear();
            prepare_staging(&mut bytes, size);
            assert!(bytes.capacity() <= MAX_BYTES);
            assert_eq!(bytes.len(), size);
            assert!(bytes.iter().all(|b| *b == 0));
        }
    }

    #[test]
    fn adjust_after_slow_and_fast_reads_without_exceeding_limits() {
        let pcm = Format {
            channels: 2,
            sample_rate: 44100,
            bits: 16,
        };
        assert_eq!(max_blocks(pcm), 4);
        assert_eq!(adapt(pcm, 4, Duration::from_millis(100)), 3);
        assert_eq!(adapt(pcm, 1, Duration::ZERO), 1);
        assert_eq!(adapt(pcm, 2, Duration::from_millis(149)), 2);
        assert_eq!(adapt(pcm, 2, Duration::from_millis(150)), 4);
        let hires = Format {
            channels: 2,
            sample_rate: 192000,
            bits: 24,
        };
        assert_eq!(max_blocks(hires), 1);
        assert_eq!(adapt(hires, 1, Duration::from_secs(1)), 1);
    }
}
