//! Transport-independent MPX listener v1 session controller.
//! One instance per confirmed pairing, with at most one exchange in flight.
//! The adapter must deliver typed replies from that pairing's authenticated channel.

use std::rc::Rc;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Role {
    Observer,
    Controller,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Error {
    NegotiationRequired,
    ProbeRequired,
    Changed,
    Forbidden,
    Revoked,
    Expired,
    UnsupportedVersion,
    InvalidReply,
    Pending,
    Retired,
}

pub struct Capabilities<'a> {
    pub protocol: u16,
    pub library: &'a str,
    pub session: u8,
    pub audio: &'a str,
    pub scopes: &'a [&'a str],
    pub controller: Option<&'a str>,
}

/// Projection of a decoded session reply. Missing position fields start at zero.
#[derive(Debug, PartialEq, Eq)]
pub struct State {
    pub session: u8,
    pub session_rev: String,
    pub rev: u64,
    pub occurrence: u64,
    pub track: Option<String>,
    pub owner: Option<String>,
    pub playing: bool,
    pub position_ms: u32,
    pub position_seq: u64,
}

pub enum Reply<'a> {
    Capabilities(Capabilities<'a>),
    State(State),
    Denied(Error),
}

/// An observation is local to a grant and a connection, even for identical data.
#[derive(Clone, Debug)]
pub struct Snapshot(Rc<State>);

impl Snapshot {
    pub fn state(&self) -> &State {
        &self.0
    }
}

pub enum Action<'a> {
    Negotiate,
    Probe,
    Seek(&'a Snapshot, u32),
    Take(&'a Snapshot),
}

enum Operation {
    Negotiate,
    Probe,
    Seek(u32),
    Take,
}

pub struct Request {
    id: Rc<()>,
    operation: Operation,
    json: String,
}

impl Request {
    /// Only the protocol object belongs on the wire. No local routing labels.
    pub fn json(&self) -> &str {
        &self.json
    }
}

#[derive(Clone)]
enum Grant {
    Observe,
    Control(String),
}

enum Phase {
    Unbound,
    Probe(Grant, Option<Snapshot>),
    Ready(Grant, Snapshot),
    Stopped(Error),
}

pub struct Listener {
    library: String,
    session: u8,
    role: Role,
    phase: Phase,
    pending: Option<Rc<()>>,
}

fn identifier(s: &str) -> bool {
    (1..=64).contains(&s.len()) && s.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
}

impl Listener {
    /// The caller chooses the authenticated server and confirms this exact target.
    pub fn new(library: &str, session: u8, role: Role) -> Result<Self, Error> {
        if !identifier(library) || !(1..=8).contains(&session) {
            return Err(Error::Forbidden);
        }
        Ok(Self {
            library: library.to_owned(),
            session,
            role,
            phase: Phase::Unbound,
            pending: None,
        })
    }

    pub fn disconnect(&mut self) {
        self.pending = None;
        if !matches!(self.phase, Phase::Stopped(_)) {
            self.phase = Phase::Unbound;
        }
    }

    pub fn snapshot(&self) -> Result<Snapshot, Error> {
        match &self.phase {
            Phase::Unbound => Err(Error::NegotiationRequired),
            Phase::Probe(..) => Err(Error::ProbeRequired),
            Phase::Stopped(e) => Err(*e),
            Phase::Ready(_, seen) => Ok(seen.clone()),
        }
    }

    pub fn begin(&mut self, action: Action<'_>) -> Result<Request, Error> {
        if let Phase::Stopped(e) = self.phase {
            return Err(e);
        }
        if self.pending.is_some() {
            return Err(Error::Pending);
        }
        let slot = self.session;
        let (operation, json) = match action {
            Action::Negotiate => {
                self.phase = Phase::Unbound;
                (
                    Operation::Negotiate,
                    r#"{"op":"capabilities","protocol":1}"#.into(),
                )
            }
            Action::Probe => {
                if matches!(self.phase, Phase::Unbound) {
                    return Err(Error::NegotiationRequired);
                }
                (
                    Operation::Probe,
                    format!(r#"{{"op":"state","protocol":1,"session":{slot}}}"#),
                )
            }
            Action::Seek(seen, _) | Action::Take(seen) => {
                if self.role != Role::Controller {
                    return Err(Error::Forbidden);
                }
                let current = self.snapshot()?;
                if !Rc::ptr_eq(&current.0, &seen.0) {
                    return Err(Error::Retired);
                }
                let State {
                    occurrence,
                    track,
                    session_rev,
                    ..
                } = seen.state();
                let track = track.as_deref().ok_or(Error::Changed)?;
                let (operation, name, position) = if let Action::Seek(_, ms) = action {
                    (
                        Operation::Seek(ms),
                        "seek",
                        format!(r#","position_ms":{ms}"#),
                    )
                } else {
                    (Operation::Take, "take", String::new())
                };
                (
                    operation,
                    format!(
                        r#"{{"action":"{name}","occurrence":{occurrence},"op":"control"{position},"protocol":1,"session":{slot},"session_rev":"{session_rev}","track":"{track}"}}"#
                    ),
                )
            }
        };
        let id = Rc::new(());
        self.pending = Some(id.clone());
        Ok(Request {
            id,
            operation,
            json,
        })
    }

    fn bind(&self, caps: Capabilities<'_>) -> Result<Phase, Error> {
        if caps.protocol != 1 || caps.audio != "MPX1" {
            return Err(Error::UnsupportedVersion);
        }
        let required = [
            "catalog.read",
            "art.read",
            "audio.read",
            "session.observe",
            "playlist.read",
        ];
        let control = self.role == Role::Controller;
        if caps.library != self.library
            || caps.session != self.session
            || !required.iter().all(|name| caps.scopes.contains(name))
            || caps.scopes.contains(&"session.control") != control
            || caps.scopes.len() != required.len() + usize::from(control)
        {
            return Err(Error::Forbidden);
        }
        match (control, caps.controller) {
            (true, Some(id)) if identifier(id) => {
                Ok(Phase::Probe(Grant::Control(id.to_owned()), None))
            }
            (false, None) => Ok(Phase::Probe(Grant::Observe, None)),
            _ => Err(Error::Forbidden),
        }
    }

    fn accept(&self, op: Operation, state: State) -> Result<Phase, Error> {
        let bad = Error::InvalidReply;
        if state.session != self.session
            || !(1..=53).contains(&state.session_rev.len())
            || !state
                .session_rev
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"-._".contains(&b))
            || state.track.as_deref().is_some_and(|s| !identifier(s))
            || state.owner.as_deref().is_some_and(|s| !identifier(s))
            || state.playing && state.owner.is_none()
            || state.position_seq >= 1 << 53
            || state.track.is_none()
                && (state.owner.is_some() || state.occurrence != 0 || state.position_seq != 0)
            || state.track.is_some() && state.occurrence == 0
            || state.position_seq == 0 && state.position_ms != 0
        {
            return Err(bad);
        }
        let grant = match &self.phase {
            Phase::Probe(grant, None) if matches!(op, Operation::Probe) => grant,
            Phase::Ready(grant, previous) | Phase::Probe(grant, Some(previous)) => {
                if !state.follows(previous.state(), grant, op) {
                    return Err(bad);
                }
                grant
            }
            _ => return Err(bad),
        };
        Ok(Phase::Ready(grant.clone(), Snapshot(Rc::new(state))))
    }

    /// A denial invalidates gestures. The caller must explicitly negotiate or
    /// probe again. Revoked and expired pairings require a fresh grant.
    pub fn finish(&mut self, request: Request, reply: Reply<'_>) -> Result<(), Error> {
        if !self
            .pending
            .as_ref()
            .is_some_and(|id| Rc::ptr_eq(id, &request.id))
        {
            return Err(Error::Retired);
        }
        self.pending = None;
        let next = match (request.operation, reply) {
            (Operation::Negotiate, Reply::Capabilities(caps)) => self.bind(caps),
            (op, Reply::State(state)) => self.accept(op, state),
            (_, Reply::Denied(e)) => Err(e),
            _ => Err(Error::InvalidReply),
        };
        match next {
            Ok(next) => {
                self.phase = next;
                Ok(())
            }
            Err(e) => {
                self.phase = match (&self.phase, e) {
                    (_, Error::Revoked | Error::Expired) => Phase::Stopped(e),
                    (Phase::Ready(g, seen), Error::Changed | Error::ProbeRequired) => {
                        Phase::Probe(g.clone(), Some(seen.clone()))
                    }
                    (Phase::Probe(g, baseline), Error::Changed | Error::ProbeRequired) => {
                        Phase::Probe(g.clone(), baseline.clone())
                    }
                    _ => Phase::Unbound,
                };
                Err(e)
            }
        }
    }
}

impl State {
    fn follows(&self, prior: &Self, grant: &Grant, op: Operation) -> bool {
        if self.rev < prior.rev
            || self.occurrence < prior.occurrence
            || (self.rev == prior.rev) != (self.session_rev == prior.session_rev)
            || self.occurrence == prior.occurrence && self.track != prior.track
        {
            return false;
        }
        if matches!(op, Operation::Probe) {
            // Only owner progress can change without a revision bump.
            return self.rev > prior.rev
                || self == prior
                || self.occurrence == prior.occurrence
                    && self.owner == prior.owner
                    && self.playing
                    && prior.playing
                    && self.position_seq > prior.position_seq
                    && self.position_ms > prior.position_ms;
        }
        let Grant::Control(controller) = grant else {
            return false;
        };
        if prior.rev.checked_add(1) != Some(self.rev)
            || self.occurrence != prior.occurrence
            || self.playing != prior.playing
        {
            return false;
        }
        match op {
            Operation::Seek(ms) => {
                self.position_ms == ms
                    && self.position_seq > prior.position_seq
                    && self.owner == prior.owner
            }
            Operation::Take => {
                self.owner.as_ref() == Some(controller)
                    && ((self.position_ms, self.position_seq)
                        == (prior.position_ms, prior.position_seq)
                        || self.playing
                            && self.position_seq > prior.position_seq
                            && self.position_ms > prior.position_ms)
            }
            _ => false,
        }
    }
}
