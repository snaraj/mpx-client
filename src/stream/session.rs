//! Optional adapter for authorized transports and graph-relative output.
//! Run on a serial worker. The platform authenticates every attempt, enforces
//! deadlines during blocked I/O and rendering, and owns immediate cancellation.
#[path = "fragments.rs"]
pub mod fragments;

use super::{
    Authorized, Channel, Error, Format, Grant, RenderTicket, Request, Selection, Stop, Ticket,
    host::{self, Codec, Host, OpenError},
};
use crate::playlist::Source;
use std::io::{self, ErrorKind};
use std::num::NonZeroU64;
use std::ops::Range;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Failure {
    /// A positively identified transport interruption only.
    Lost,
    /// Includes ambiguous failures, invalid input and missing authority.
    Denied,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum End {
    /// Cancel I/O and stop and flush the graph before returning.
    Discard,
    /// Every source frame is confirmed. Close the visit and release the graph.
    Drained,
}

/// One already authenticated visit. Never reconnect inside a read.
pub trait Input<'a> {
    fn grant(&self) -> Grant<'a>;
    fn source(&self) -> Source<'a>;
    /// Return the matching original request and one complete frame. Enforce
    /// the cutoff even during a read. A parser EOF is never a transport loss.
    fn exchange(
        &mut self,
        request: Arc<Request<'a>>,
        frame: &mut [u8],
        until: Instant,
    ) -> Result<(Arc<Request<'a>>, usize), Failure>;
    /// On a confirmed transport loss only, synchronously prevent further
    /// rendering and submit the final contiguous progress while the receipt
    /// is still valid. Return false if the exact position is uncertain.
    /// A later discard must also cancel the old transport and flush output.
    fn freeze(&mut self, until: Instant) -> bool;
    /// Independently check the payload with a bounded local comparison.
    fn verify(&self, request: &Request<'a>, data: &[u8]) -> bool;
}

pub trait Endpoint<'a> {
    type Reader: Input<'a>;

    /// Register Stop for this play before setup. Fetch a fresh grant and
    /// report the mean setup round trip, or zero. Clean up any failed open.
    fn open(
        &mut self,
        selection: Selection<'a>,
        stop: &Stop,
        until: Instant,
    ) -> Result<(Self::Reader, Duration), Failure>;

    /// Serialize with withdrawal. Accept all bytes by the scheduling cutoff
    /// or return false. Copy before returning. Silence output at the grant
    /// deadline even if setup or the next exchange is still in progress.
    fn schedule(&mut self, receipt: Receipt, pcm: &[u8], until: Instant) -> bool;

    /// Called exactly once per successful open, including a late open.
    /// Synchronously retire the current visit. Never renew here.
    fn retire(&mut self, serial: NonZeroU64, end: End) -> bool;
}

struct Visit {
    stop: Stop,
    serial: NonZeroU64,
    deadline: Instant,
    first_by: Instant,
    started: AtomicBool,
}

impl Visit {
    fn cutoff(&self) -> Instant {
        if self.started.load(Ordering::Relaxed) {
            self.deadline
        } else {
            self.first_by.min(self.deadline)
        }
    }

    fn active(&self, until: Instant) -> bool {
        self.stop.check().is_ok() && Instant::now() < until
    }
}

/// Keep one receipt with its output buffer until the last render report.
/// The receipt retains neither audio nor transport. Deliver reports on a
/// control thread in exact source order, including partial progress.
pub struct Receipt {
    visit: Arc<Visit>,
    span: RenderTicket,
}

impl Receipt {
    pub fn frames(&self) -> Range<u64> {
        self.span.frames()
    }
    pub fn origin(&self) -> u64 {
        self.span.origin()
    }
    pub fn format(&self) -> Format {
        self.span.format()
    }
    pub fn serial(&self) -> NonZeroU64 {
        self.visit.serial
    }
    pub fn deadline(&self) -> Instant {
        self.visit.deadline
    }
    pub fn window_frames(&self) -> u64 {
        self.span.window_frames()
    }
    /// Actual contiguous source frames rendered since this graph started.
    pub fn report(&self, graph_frames: u64, rate: u32) -> Result<(), Error> {
        self.visit.stop.report(&self.span, graph_frames, rate)
    }
    /// Cancel only from a still outstanding buffer on the current graph.
    pub fn cancel(&self) -> Result<(), Error> {
        self.visit.stop.cancel_render(&self.span)
    }
}

struct Reader<'a, R> {
    input: R,
    grant: Grant<'a>,
    visit: Arc<Visit>,
}

impl<'a, R: Input<'a>> Reader<'a, R> {
    fn eligible(&self, until: Instant) -> bool {
        self.input.grant() == self.grant
            && self.input.source() == self.grant.selection.detail.source
            && self.visit.active(until)
    }
}

impl<'a, R: Input<'a>> Authorized<'a> for Reader<'a, R> {
    fn grant(&self) -> Grant<'a> {
        self.grant
    }
}

impl<'a, R: Input<'a>> Channel<'a> for Reader<'a, R> {
    fn source(&self) -> Source<'a> {
        self.input.source()
    }

    fn exchange(
        &mut self,
        request: Arc<Request<'a>>,
        frame: &mut [u8],
    ) -> io::Result<(Arc<Request<'a>>, usize)> {
        let until = self.visit.cutoff();
        if !self.eligible(until) {
            return Err(ErrorKind::PermissionDenied.into());
        }
        let result = self.input.exchange(request, frame, until);
        if !self.eligible(until) {
            return Err(ErrorKind::PermissionDenied.into());
        }
        match result {
            Ok(reply) => Ok(reply),
            Err(Failure::Lost) if self.input.freeze(until) && self.eligible(until) => {
                Err(ErrorKind::ConnectionReset.into())
            }
            Err(_) => Err(ErrorKind::PermissionDenied.into()),
        }
    }

    fn verify(&self, request: &Request<'a>, data: &[u8]) -> bool {
        let until = self.visit.cutoff();
        self.eligible(until) && self.input.verify(request, data) && self.eligible(until)
    }
}

struct Adapter<'e, 'a, E> {
    endpoint: &'e mut E,
    selection: Selection<'a>,
    current: Option<Arc<Visit>>,
}

impl<'a, E: Endpoint<'a>> Host<'a> for Adapter<'_, 'a, E> {
    type Reader = Reader<'a, E::Reader>;

    fn open(&mut self, stop: &Stop, until: Instant) -> Result<(Self::Reader, Duration), OpenError> {
        let (input, setup) =
            self.endpoint
                .open(self.selection, stop, until)
                .map_err(|e| match e {
                    Failure::Lost => OpenError::Disconnected,
                    Failure::Denied => OpenError::Denied,
                })?;
        let grant = input.grant();
        let visit = Arc::new(Visit {
            stop: stop.clone(),
            serial: grant.serial,
            deadline: grant.deadline,
            first_by: until,
            started: AtomicBool::new(false),
        });
        self.current = Some(visit.clone());
        Ok((
            Reader {
                input,
                grant,
                visit,
            },
            setup,
        ))
    }

    fn schedule(&mut self, stop: &Stop, ticket: Ticket, pcm: &[u8]) -> bool {
        let Some(visit) = self.current.as_ref() else {
            return false;
        };
        let until = visit.cutoff();
        let Ok(span) = stop.admit(ticket) else {
            return false;
        };
        let receipt = Receipt {
            visit: visit.clone(),
            span,
        };
        // After successful scheduling the host checks Stop itself. A
        // concurrent cancellation is Revoked, not a refusal to schedule.
        if !visit.active(until) || !self.endpoint.schedule(receipt, pcm, until) {
            return false;
        }
        visit.started.store(true, Ordering::Relaxed);
        true
    }

    fn flush(&mut self) -> bool {
        self.current
            .take()
            .is_some_and(|visit| self.endpoint.retire(visit.serial, End::Discard))
    }
}

/// Play one immutable selection. Never infer a fresh visit from a route change,
/// old grant or prior pairing. On owner withdrawal also interrupt transport
/// and silence the graph immediately. Do not wait for the worker to return.
pub fn play<'a, E: Endpoint<'a>>(
    selection: Selection<'a>,
    format: Format,
    frames: u64,
    codec: Codec,
    endpoint: &mut E,
) -> Result<(), Error> {
    let mut adapter = Adapter {
        endpoint,
        selection,
        current: None,
    };
    let result = host::play(selection, format, frames, codec, &mut adapter);
    // A successful open can race withdrawal or the initial time limit before
    // the worker accepts its reader. Close even if it never scheduled audio.
    if let Some(visit) = adapter.current.take() {
        visit.stop.revoke();
        let end = if result.is_ok() {
            End::Drained
        } else {
            End::Discard
        };
        if !adapter.endpoint.retire(visit.serial, end) {
            return Err(Error::Rejected);
        }
    }
    result
}
