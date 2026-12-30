//! Opt-in serial playback across independently authorized visits.
//! The host owns authentication, cancellable I/O and the output device.

use super::{
    Authorized, Error, Format, RETRY_MS, RETRY_WINDOW, Selection, Stop, Ticket, Worker, quantum,
};
use std::time::{Duration, Instant};

const MAX_REPLACEMENTS: usize = 6;

#[derive(Clone, Copy)]
pub enum Codec {
    Wave,
    #[cfg(mpx_local_flac)]
    Flac {
        /// Cumulative across all replacements in this play.
        max_replay_bytes: u64,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OpenError {
    /// Proven transport loss only.
    Disconnected,
    /// All other failures, including an ambiguous response.
    Denied,
}

/// Run on a serial worker. Never block the render thread on this worker.
pub trait Host<'a> {
    type Reader: Authorized<'a>;

    /// Register Stop with the control side and independently obtain a new
    /// authorized visit. Interrupt setup and initial reads at until or on
    /// cancellation. Return the local mean setup round trip, or zero.
    fn open(&mut self, stop: &Stop, until: Instant) -> Result<(Self::Reader, Duration), OpenError>;

    /// Copy or render this exact frame interval. Serialize with withdrawal.
    /// Confirm contiguous actual output through Stop, never mere enqueueing.
    /// For graph-relative progress, use Stop::admit on every ticket.
    /// Return false on any doubt. Never retain a borrowed slice.
    fn schedule(&mut self, stop: &Stop, ticket: Ticket, pcm: &[u8]) -> bool;

    /// Stop and discard unconfirmed output synchronously, including on
    /// terminal failure. Return false if the old output cannot be fenced.
    fn flush(&mut self) -> bool;
}

/// Play one immutable selection and wait for confirmation of the last frame.
/// The host must enforce all I/O and render deadlines, including revocation.
/// This never upgrades pairing, opens a route or authorizes a selection.
pub fn play<'a, H: Host<'a>>(
    selection: Selection<'a>,
    format: Format,
    frames: u64,
    codec: Codec,
    host: &mut H,
) -> Result<(), Error> {
    if frames == 0 {
        return Err(Error::Invalid);
    }
    match codec {
        Codec::Wave => {
            let (mut worker, stop) = Worker::new(selection);
            let mut block = Vec::new();
            run(host, &stop, frames, |channel, setup, output| {
                worker.connect_measured(channel, setup)?;
                if worker.layout != Some((format, frames)) {
                    return Err(Error::Rejected);
                }
                let window =
                    worker.visit.as_ref().ok_or(Error::Invalid)?.queue_blocks * quantum(format);
                let stride = format.frame_bytes();
                let bytes = quantum(format) * stride;
                block.resize(bytes, 0);
                while let Some(pending) = worker.stage()? {
                    let mut left = pending.bytes();
                    while left > 0 {
                        let pcm = &mut block[..bytes.min(left)];
                        let end = worker.scheduled + (pcm.len() / stride) as u64;
                        output.wait(end.saturating_sub(window as u64))?;
                        let ticket = worker.commit(&pending, pcm)?;
                        output.send(ticket, pcm, format, window)?;
                        left -= pcm.len();
                    }
                }
                Ok(())
            })
        }
        #[cfg(mpx_local_flac)]
        Codec::Flac { max_replay_bytes } => play_flac(
            selection,
            format,
            frames,
            max_replay_bytes,
            host,
            |worker, channel, consume| worker.play(channel, consume),
        ),
    }
}

// Reserve space for one more callback before returning to the decoder.
// A 100 ms block can fill the entire byte window at high rates. The sink
// splits writes at whole frames within 16 KiB, so half the window always
// fits the next fragment, even if the byte limit determines the window.
#[cfg(any(test, mpx_local_flac))]
fn flac_limits(format: Format) -> (usize, u64) {
    const _: () = assert!(2 * crate::frame_sink::BLOCK <= super::MAX_BYTES);
    let block = quantum(format);
    let window = (4 * block).min(super::MAX_BYTES / format.frame_bytes());
    let reserve = block.min(window / 2);
    (window, (window - reserve) as u64)
}

#[cfg(any(test, mpx_local_flac))]
pub(super) fn play_flac<'a, H: Host<'a>>(
    selection: Selection<'a>,
    format: Format,
    frames: u64,
    max_replay_bytes: u64,
    host: &mut H,
    mut decode: impl FnMut(
        &mut super::flac::Worker<'a, H::Reader>,
        H::Reader,
        &mut dyn FnMut(Ticket, &[u8]) -> bool,
    ) -> Result<(), Error>,
) -> Result<(), Error> {
    let (mut worker, stop) = super::flac::Worker::new(selection, format, frames, max_replay_bytes)?;
    let (window, keep) = flac_limits(format);
    run(host, &stop, frames, |channel, _, output| {
        let mut accepted = Ok(());
        let result = decode(&mut worker, channel, &mut |ticket, pcm| {
            let through = ticket.end.saturating_sub(keep);
            accepted = output
                .send(ticket, pcm, format, window)
                .and_then(|()| output.wait(through));
            accepted.is_ok()
        });
        accepted.and(result)
    })
}

struct Output<'s, H> {
    host: &'s mut H,
    stop: &'s Stop,
    first_by: Option<Instant>,
}

impl<H> Output<'_, H> {
    fn send<'a>(
        &mut self,
        ticket: Ticket,
        pcm: &[u8],
        format: Format,
        window: usize,
    ) -> Result<(), Error>
    where
        H: Host<'a>,
    {
        let tracking = {
            let mut gate = self.stop.check()?;
            gate.reader_for(&ticket)?
                .check()
                .map_err(|_| Error::Expired)?;
            if self.first_by.is_some() {
                gate.ledger = Some(super::ledger::Ledger::new(gate.confirmed, format, window));
            }
            gate.ledger.is_some()
        };
        if self.first_by.is_some_and(|end| Instant::now() >= end) {
            return Err(Error::Exhausted);
        }
        let end = ticket.end;
        if !self.host.schedule(self.stop, ticket, pcm) {
            // Cancellation during a callback takes precedence over refusal.
            drop(self.stop.check()?);
            return Err(Error::Rejected);
        }
        if tracking {
            let mut gate = self.stop.check()?;
            if gate.ledger.as_ref().ok_or(Error::Invalid)?.admitted != end {
                // A raw first callback selects absolute confirmation for
                // this visit. An omitted admission later is a host error.
                if self.first_by.is_none() {
                    return Err(Error::Invalid);
                }
                gate.ledger = None;
            }
        }
        if self
            .first_by
            .take()
            .is_some_and(|end| Instant::now() >= end)
        {
            return Err(Error::Exhausted);
        }
        Ok(())
    }

    // A confirmation may race any read or scheduling call. Check the cursor
    // under the same gate as Stop::confirm and release it while sleeping.
    fn wait(&self, through: u64) -> Result<(), Error> {
        let limit = Instant::now() + RETRY_WINDOW;
        let mut gate = self.stop.check()?;
        loop {
            if gate.revoked {
                return Err(Error::Revoked);
            }
            let reader = gate.reader.as_ref().ok_or(Error::Invalid)?;
            let deadline = reader
                .active()
                .map_err(|_| Error::Expired)?
                .deadline
                .ok_or(Error::Invalid)?;
            if gate.confirmed >= through {
                return Ok(());
            }
            let remaining = deadline
                .min(limit)
                .saturating_duration_since(Instant::now());
            if remaining.is_zero() {
                return Err(if deadline <= limit {
                    Error::Expired
                } else {
                    Error::Exhausted
                });
            }
            (gate, _) = self
                .stop
                .0
                .changed
                .wait_timeout(gate, remaining)
                .map_err(|_| Error::Revoked)?;
        }
    }
}

fn open<'a, H: Host<'a>>(
    host: &mut H,
    stop: &Stop,
    until: Instant,
) -> Result<(H::Reader, Duration), Error> {
    for delay in RETRY_MS {
        if stop.wait_retry(delay, until)?.is_none() {
            break;
        }
        let result = host.open(stop, until);
        drop(stop.check()?);
        match result {
            Err(OpenError::Denied) => return Err(Error::Rejected),
            Err(OpenError::Disconnected) => continue,
            Ok(fresh) if Instant::now() < until => return Ok(fresh),
            Ok(_) => break,
        }
    }
    Err(Error::Exhausted)
}

fn run<'a, H: Host<'a>>(
    host: &mut H,
    stop: &Stop,
    frames: u64,
    mut visit: impl FnMut(H::Reader, Duration, &mut Output<'_, H>) -> Result<(), Error>,
) -> Result<(), Error> {
    let mut last_loss = None;
    let mut until = Instant::now() + RETRY_WINDOW;
    // No more than six replacements even if every visit advances one frame.
    for _ in 0..=MAX_REPLACEMENTS {
        let (channel, setup) = open(host, stop, until)?;
        let mut output = Output {
            host,
            stop,
            first_by: Some(until),
        };
        let failure = match visit(channel, setup, &mut output).and_then(|()| output.wait(frames)) {
            Ok(()) => return Ok(()),
            Err(Error::Disconnected)
                if output.first_by.is_some_and(|end| Instant::now() >= end) =>
            {
                Error::Exhausted
            }
            Err(error) => error,
        };
        // Only a worker-reported loss has already retired the old reader
        // while keeping the control handle usable for a fresh visit.
        if failure != Error::Disconnected {
            stop.revoke();
        }
        until = Instant::now() + RETRY_WINDOW;
        if !host.flush() {
            return Err(Error::Rejected);
        }
        if failure != Error::Disconnected {
            return Err(failure);
        }
        let cursor = stop.check()?.confirmed;
        if last_loss == Some(cursor) {
            break;
        }
        last_loss = Some(cursor);
    }
    Err(Error::Exhausted)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn flac_keeps_room_for_the_next_fragment_without_draining_the_queue() {
        for bits in [16, 24] {
            for sample_rate in 8000..=192000 {
                let format = Format {
                    channels: 2,
                    sample_rate,
                    bits,
                };
                let stride = format.frame_bytes();
                let block = sample_rate as usize / 10;
                let fragment = block.min(crate::frame_sink::BLOCK / stride);
                let (window, keep) = flac_limits(format);
                let keep = keep as usize;
                assert_eq!(window, (4 * block).min(115200 / stride));
                assert!(keep + fragment <= window);
                if window >= 2 * block {
                    assert_eq!(keep, window - block);
                } else {
                    assert_eq!(keep, window.div_ceil(2));
                }
            }
        }
    }
}
