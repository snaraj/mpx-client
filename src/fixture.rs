//! Deterministic in-process listener simulation. No credentials or transport.
//! The fixture owns state. Controllers receive observations, never ownership.
use std::cell::Cell;
use std::rc::Rc;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Access {
    Observe,
    Control,
}

#[derive(Debug, PartialEq, Eq, Clone, Copy)]
pub enum Failure {
    Offline,
    Incompatible,
    Expired,
    Revoked,
    Forbidden,
    Changed,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Scope {
    pub server: u64,
    pub library: u64,
    pub session: u8,
}

// A paused copy with two more copies of the same track queued, per #37.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct State {
    pub rev: u64,
    pub occurrence: u64,
    pub position_seq: u64,
    pub position_ms: u32,
    pub playing: bool,
}

pub struct Session {
    scope: Scope,
    state: Rc<Cell<State>>,
}

impl Session {
    pub fn paused(scope: Scope) -> Self {
        Self {
            scope,
            state: Rc::new(Cell::new(State {
                rev: 4,
                occurrence: 2,
                position_seq: 1,
                position_ms: 200,
                playing: false,
            })),
        }
    }

    pub fn pair(&self, access: Access) -> Controller {
        Controller {
            scope: self.scope,
            state: self.state.clone(),
            access,
            connection: Err(Failure::Offline),
        }
    }
}

pub struct Controller {
    scope: Scope,
    state: Rc<Cell<State>>,
    access: Access,
    // Only a successful handshake creates a fresh identity. Old requests keep
    // their own allocation alive, so even address reuse cannot revive a command.
    connection: Result<Rc<()>, Failure>,
}

pub struct Observation {
    connection: Rc<()>,
    state: State,
}

impl Observation {
    pub fn state(&self) -> State {
        self.state
    }
}

impl Controller {
    pub fn scope(&self) -> Scope {
        self.scope
    }

    pub fn connect(&mut self, protocol: u16) -> Result<Observation, Failure> {
        if let Err(reason @ (Failure::Revoked | Failure::Expired)) = self.connection {
            return Err(reason);
        }
        self.connection = if protocol == 1 {
            Ok(Rc::new(()))
        } else {
            Err(Failure::Incompatible)
        };
        self.observe()
    }

    pub fn disconnect(&mut self) {
        if self.connection.is_ok() {
            self.connection = Err(Failure::Offline);
        }
    }
    pub fn revoke(&mut self) {
        self.connection = Err(Failure::Revoked);
    }
    pub fn expire(&mut self) {
        if !matches!(self.connection, Err(Failure::Revoked)) {
            self.connection = Err(Failure::Expired);
        }
    }

    pub fn observe(&self) -> Result<Observation, Failure> {
        Ok(Observation {
            connection: self.connection.clone()?,
            state: self.state.get(),
        })
    }

    pub fn seek(&self, seen: &Observation, position_ms: u32) -> Result<Observation, Failure> {
        let connection = self.connection.as_ref().map_err(|e| *e)?;
        if self.access != Access::Control {
            return Err(Failure::Forbidden);
        }
        let current = self.state.get();
        if !Rc::ptr_eq(connection, &seen.connection) || seen.state.rev != current.rev {
            return Err(Failure::Changed);
        }
        self.state.set(State {
            rev: current.rev.checked_add(1).ok_or(Failure::Changed)?,
            position_seq: current
                .position_seq
                .checked_add(1)
                .ok_or(Failure::Changed)?,
            position_ms,
            ..current
        });
        self.observe()
    }
}
