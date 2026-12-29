//! Ordered source-clock confirmations for a host that starts a new graph
//! on every visit. The playback gate already owns the cursor and the current
//! reader identity. A ticket retains that identity until its callback ends.
use super::{Error, Format, Stop, Ticket};
use std::ops::Range;

#[derive(Clone, Copy)]
struct Graph {
    origin: u64,
    format: Format,
    window: u64,
}

/// Constant space per play. Each interval's owner holds its own opaque
/// ticket. Short buffers can increase the count without enlarging the window.
pub(super) struct Ledger {
    graph: Graph,
    pub(super) admitted: u64,
}

impl Ledger {
    pub(super) fn new(origin: u64, format: Format, window: usize) -> Self {
        Self {
            graph: Graph {
                origin,
                format,
                window: window as u64,
            },
            admitted: origin,
        }
    }

    // Once a host chooses graph-relative reports it cannot confirm a raw
    // ticket beyond the last interval it admitted for this graph.
    pub(super) fn covers(&self, end: u64) -> bool {
        self.admitted == self.graph.origin || end <= self.admitted
    }
}

/// A single admitted interval. Keep this value with the matching output
/// buffer until its final report. It carries no channel or audio samples.
pub struct RenderTicket {
    ticket: Ticket,
    graph: Graph,
}

impl RenderTicket {
    /// Absolute source interval, with an exclusive end.
    pub fn frames(&self) -> Range<u64> {
        self.ticket.frames()
    }

    /// Absolute source frame corresponding to zero on this output graph.
    pub fn origin(&self) -> u64 {
        self.graph.origin
    }

    pub fn format(&self) -> Format {
        self.graph.format
    }

    /// Maximum unconfirmed source frames, independent of buffer count.
    pub fn window_frames(&self) -> u64 {
        self.graph.window
    }
}

impl Stop {
    /// In host::play, call in order from Host::schedule before enqueueing
    /// each buffer, starting with the first. Serialize with withdrawal.
    /// Admission does not reserve time or confirm playback. A scheduling
    /// failure must still return false from Host::schedule.
    pub fn admit(&self, ticket: Ticket) -> Result<RenderTicket, Error> {
        let mut gate = self.check()?;
        gate.reader_for(&ticket)?
            .check()
            .map_err(|_| Error::Expired)?;
        let confirmed = gate.confirmed;
        let ledger = gate.ledger.as_mut().ok_or(Error::Invalid)?;
        if ticket.start != ledger.admitted || ticket.start < confirmed {
            return Err(Error::Invalid);
        }
        if ticket.end - confirmed > ledger.graph.window {
            return Err(Error::QueueFull);
        }
        ledger.admitted = ticket.end;
        Ok(RenderTicket {
            ticket,
            graph: ledger.graph,
        })
    }

    /// On the control queue, report the exclusive rendered prefix relative
    /// to this graph's origin. The clock must count actual source frames.
    pub fn report(&self, span: &RenderTicket, graph_frames: u64, rate: u32) -> Result<(), Error> {
        if rate != span.graph.format.sample_rate {
            return Err(Error::Invalid);
        }
        let through = span
            .graph
            .origin
            .checked_add(graph_frames)
            .ok_or(Error::Invalid)?;
        self.confirm(&span.ticket, through)
    }

    /// Revoke from a pending buffer's callback only if it still belongs
    /// to the active graph. Unconditional owner withdrawal uses revoke().
    pub fn cancel_render(&self, span: &RenderTicket) -> Result<(), Error> {
        let mut gate = self.check()?;
        gate.reader_for(&span.ticket)?
            .check()
            .map_err(|_| Error::Expired)?;
        if span.ticket.end <= gate.confirmed {
            return Err(Error::Invalid);
        }
        self.revoke_locked(&mut gate);
        Ok(())
    }
}
