//! Assemble a single authorized MPX1 reply directly in the range reader's
//! scratch. No reconnection, device access, or authorization is performed here.
use super::{Failure, Input};
use crate::contract::{AudioFormat, AudioRange};
use crate::framing::{Framer, Reply};
use crate::playlist::Source;
use crate::stream::resume::{Grant, MAX_BYTES, Stop};
use crate::stream::{LIMIT, Request};
use std::cell::Cell;
use std::sync::Arc;
use std::time::Instant;

/// One ordered callback. Keep the original request with each event, even
/// a loss. Never assign the currently pending request to an unsolicited event.
pub enum Part<'b, 'a> {
    /// Original request, nonempty bytes, transport EOF. EOF always refuses.
    Data(&'b Arc<Request<'a>>, &'b [u8], bool),
    /// Positive evidence of transport loss for this exact request.
    Lost(&'b Arc<Request<'a>>),
    /// Includes cancellation, malformed data and ambiguous failures.
    Denied,
}

/// One independently authorized visit. All operations are serial. Interrupt
/// blocked calls on cancellation and enforce the cutoff during each call.
pub trait Transport<'a> {
    fn grant(&self) -> Grant<'a>;
    fn source(&self) -> Source<'a>;
    /// Issue exactly one request. Only a confirmed interruption of this send
    /// can return Lost. Keep the local Arc for the matching reply.
    fn begin(&mut self, request: Arc<Request<'a>>, until: Instant) -> Result<(), Failure>;
    /// Deliver at most limit bytes. Do not consume another reply or hide EOF.
    fn next(&mut self, limit: usize, until: Instant) -> Part<'_, 'a>;
    /// Stop rendering and confirm the last contiguous source position.
    fn freeze(&mut self, until: Instant) -> bool;
    /// Check the exact bytes with independent local evidence.
    fn verify(&self, request: &Request<'a>, data: &[u8]) -> bool;
}

enum State<'a> {
    Ready,
    Verify(Arc<Request<'a>>, Instant),
    Freeze(Instant),
    Retired,
}

/// Use as the session endpoint's Reader. Never share across visits.
pub struct Reader<'a, T> {
    transport: T,
    grant: Grant<'a>,
    format: AudioFormat,
    stop: Stop,
    state: Cell<State<'a>>,
}

impl<'a, T: Transport<'a>> Reader<'a, T> {
    /// Pass the play-wide Stop from Endpoint::open and the negotiated codec.
    pub fn new(transport: T, format: AudioFormat, stop: &Stop) -> Self {
        Self {
            grant: transport.grant(),
            transport,
            format,
            stop: stop.clone(),
            state: Cell::new(State::Ready),
        }
    }

    fn current(&self, until: Instant) -> bool {
        self.transport.grant() == self.grant
            && self.transport.source() == self.grant.selection.detail.source
            && self.stop.check().is_ok()
            && Instant::now() < until
    }

    fn assemble(
        &mut self,
        request: &Arc<Request<'a>>,
        frame: &mut [u8],
        until: Instant,
    ) -> Result<usize, Failure> {
        let detail = self.grant.selection.detail;
        let max = match self.format {
            AudioFormat::Wave => MAX_BYTES,
            AudioFormat::Flac => LIMIT,
        };
        if request.detail != detail
            || request.count as usize > max
            || request
                .offset
                .checked_add(u64::from(request.count))
                .is_none_or(|end| end > detail.bytes)
        {
            return Err(Failure::Denied);
        }
        let range = AudioRange {
            format: self.format,
            track: detail.track,
            sha256: detail.sha256,
            size: detail.bytes,
            offset: request.offset,
            count: request.count,
        };
        let mut framer = Framer::new(Reply::Audio(range), frame).map_err(|_| Failure::Denied)?;
        if !self.current(until) {
            return Err(Failure::Denied);
        }
        self.transport.begin(request.clone(), until)?;
        while self.current(until) {
            match self.transport.next(framer.remaining(), until) {
                Part::Data(id, bytes, eof) if Arc::ptr_eq(id, request) => {
                    if let Some(reply) = framer.push(bytes, eof).map_err(|_| Failure::Denied)? {
                        return Ok(reply.len());
                    }
                }
                Part::Lost(id) if Arc::ptr_eq(id, request) => return Err(Failure::Lost),
                _ => return Err(Failure::Denied),
            }
        }
        Err(Failure::Denied)
    }
}

impl<'a, T: Transport<'a>> Input<'a> for Reader<'a, T> {
    fn grant(&self) -> Grant<'a> {
        self.grant
    }

    fn source(&self) -> Source<'a> {
        self.transport.source()
    }

    fn exchange(
        &mut self,
        request: Arc<Request<'a>>,
        frame: &mut [u8],
        until: Instant,
    ) -> Result<(Arc<Request<'a>>, usize), Failure> {
        if !matches!(self.state.replace(State::Retired), State::Ready) {
            return Err(Failure::Denied);
        }
        let until = until.min(self.grant.deadline);
        let result = self.assemble(&request, frame, until);
        if !self.current(until) {
            return Err(Failure::Denied);
        }
        match result {
            Ok(len) => {
                // Framing alone is not admission. The range reader must
                // validate the exact trailer before calling verify.
                self.state.set(State::Verify(request.clone(), until));
                Ok((request, len))
            }
            Err(Failure::Lost) => {
                self.state.set(State::Freeze(until));
                Err(Failure::Lost)
            }
            Err(Failure::Denied) => Err(Failure::Denied),
        }
    }

    fn verify(&self, request: &Request<'a>, data: &[u8]) -> bool {
        let State::Verify(id, until) = self.state.replace(State::Retired) else {
            return false;
        };
        if !std::ptr::eq(id.as_ref(), request)
            || data.len() != request.count as usize
            || !self.current(until)
            || !self.transport.verify(request, data)
            || !self.current(until)
        {
            return false;
        }
        self.state.set(State::Ready);
        true
    }

    fn freeze(&mut self, until: Instant) -> bool {
        let State::Freeze(cutoff) = self.state.replace(State::Retired) else {
            return false;
        };
        let until = until.min(cutoff);
        self.current(until) && self.transport.freeze(until) && self.current(until)
    }
}

#[cfg(test)]
#[path = "fragments_tests.rs"]
mod tests;
