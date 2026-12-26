use mpx_client::listener::{Action::*, Error::*, *};

const A: &str = "00000000000000000000000000000001";
const B: &str = "00000000000000000000000000000002";
const TRACK: &str = "00000000000000000000000000000004";
const SCOPES: &[&str] = &[
    "catalog.read",
    "art.read",
    "audio.read",
    "session.observe",
    "playlist.read",
    "session.control",
];

// Fixture-only comparison with the canonical, sorted request objects.
fn request(client: &mut Listener, action: Action<'_>, line: usize) -> Request {
    let row = include_str!("../fixtures/listener-v1.jsonl")
        .lines()
        .nth(line - 1)
        .unwrap();
    let (_, wire) = row.split_once(r#","request":"#).unwrap();
    let request = client.begin(action).unwrap();
    assert_eq!(request.json(), wire.strip_suffix('}').unwrap());
    request
}

fn capabilities(controller: Option<&'static str>) -> Capabilities<'static> {
    Capabilities {
        protocol: 1,
        audio: "MPX1",
        library: "demo",
        session: 2,
        controller,
        scopes: if controller.is_some() {
            SCOPES
        } else {
            &SCOPES[..5]
        },
    }
}

fn paused(rev: u64) -> State {
    State {
        session: 2,
        session_rev: format!("00000000000000000000000000000003.{rev}"),
        rev,
        occurrence: 2,
        track: Some(TRACK.into()),
        owner: Some(if rev == 6 { B } else { A }.into()),
        playing: false,
        position_ms: if rev == 4 { 200 } else { 500 },
        position_seq: if rev == 4 { 1 } else { 2 },
    }
}

fn bound(id: Option<&'static str>) -> Listener {
    let role = if id.is_some() {
        Role::Controller
    } else {
        Role::Observer
    };
    let mut client = Listener::new("demo", 2, role).unwrap();
    assert_eq!(client.begin(Probe).err(), Some(NegotiationRequired));
    let req = request(&mut client, Negotiate, 3);
    client
        .finish(req, Reply::Capabilities(capabilities(id)))
        .unwrap();
    assert_eq!(client.snapshot().err(), Some(ProbeRequired));
    client
}

fn observe(client: &mut Listener, rev: u64) -> Snapshot {
    let req = request(client, Probe, 13);
    client.finish(req, Reply::State(paused(rev))).unwrap();
    client.snapshot().unwrap()
}

#[test]
fn competing_paused_seeks_require_a_new_probe_then_explicit_takeover() {
    let mut a = bound(Some(A));
    let mut b = bound(Some(B));
    let first = observe(&mut a, 4);
    let second = observe(&mut b, 4);
    assert_eq!(a.begin(Seek(&second, 500)).err(), Some(Retired));
    let winner = request(&mut a, Seek(&first, 500), 14);
    let loser = request(&mut b, Seek(&second, 800), 15);
    assert_eq!(a.begin(Probe).err(), Some(Pending));
    a.finish(winner, Reply::State(paused(5))).unwrap();
    assert_eq!(b.finish(loser, Reply::Denied(Changed)), Err(Changed));
    assert_eq!(b.begin(Seek(&second, 800)).err(), Some(ProbeRequired));
    let fresh = observe(&mut b, 5);
    assert_eq!(fresh.state(), a.snapshot().unwrap().state());
    assert_eq!(b.begin(Take(&second)).err(), Some(Retired));

    let revoked = request(&mut a, Probe, 21);
    assert_eq!(a.finish(revoked, Reply::Denied(Revoked)), Err(Revoked));
    a.disconnect();
    assert_eq!(a.begin(Negotiate).err(), Some(Revoked));
    let takeover = request(&mut b, Take(&fresh), 29);
    b.finish(takeover, Reply::State(paused(6))).unwrap();
    assert_eq!(b.snapshot().unwrap().state(), &paused(6));
}

#[test]
fn observation_is_silent_and_expiry_is_terminal() {
    let mut reader = bound(None);
    let seen = observe(&mut reader, 6);
    assert_eq!(reader.begin(Take(&seen)).err(), Some(Forbidden));
    assert_eq!(reader.begin(Seek(&seen, 20)).err(), Some(Forbidden));
    let req = request(&mut reader, Probe, 50);
    assert_eq!(reader.finish(req, Reply::Denied(Expired)), Err(Expired));
    reader.disconnect();
    assert_eq!(reader.begin(Negotiate).err(), Some(Expired));
}

#[test]
fn mismatched_grants_and_unsupported_capabilities_never_enable_controls() {
    let mut client = Listener::new("demo", 2, Role::Controller).unwrap();
    for (caps, error) in [
        (
            Capabilities {
                protocol: 99,
                ..capabilities(Some(A))
            },
            UnsupportedVersion,
        ),
        (
            Capabilities {
                audio: "",
                ..capabilities(Some(A))
            },
            UnsupportedVersion,
        ),
        (
            Capabilities {
                library: "other",
                ..capabilities(Some(A))
            },
            Forbidden,
        ),
        (
            Capabilities {
                session: 1,
                ..capabilities(Some(A))
            },
            Forbidden,
        ),
        (
            Capabilities {
                controller: None,
                ..capabilities(Some(A))
            },
            Forbidden,
        ),
        (capabilities(None), Forbidden),
        (
            Capabilities {
                scopes: &["session.control"],
                ..capabilities(Some(A))
            },
            Forbidden,
        ),
    ] {
        let req = client.begin(Negotiate).unwrap();
        assert_eq!(client.finish(req, Reply::Capabilities(caps)), Err(error));
        assert_eq!(client.begin(Probe).err(), Some(NegotiationRequired));
    }
    let mut reader = bound(None);
    let req = reader.begin(Negotiate).unwrap();
    assert_eq!(
        reader.finish(req, Reply::Capabilities(capabilities(Some(B)))),
        Err(Forbidden)
    );
}

#[test]
fn retired_transactions_cannot_replace_a_newer_grant_or_bypass_a_probe() {
    let mut client = bound(Some(A));
    let old = observe(&mut client, 4);
    let stale = client.begin(Seek(&old, 500)).unwrap();
    client.disconnect();
    let req = client.begin(Negotiate).unwrap();
    assert_eq!(client.finish(stale, Reply::State(paused(5))), Err(Retired));
    client
        .finish(req, Reply::Capabilities(capabilities(Some(B))))
        .unwrap();
    assert_eq!(client.begin(Take(&old)).err(), Some(ProbeRequired));
    observe(&mut client, 4);
    assert_eq!(client.begin(Take(&old)).err(), Some(Retired));
    for error in [
        ProbeRequired,
        NegotiationRequired,
        Forbidden,
        UnsupportedVersion,
    ] {
        let mut client = bound(Some(B));
        let seen = observe(&mut client, 4);
        let req = client.begin(Take(&seen)).unwrap();
        assert_eq!(client.finish(req, Reply::Denied(error)), Err(error));
        let expected = if error == ProbeRequired {
            ProbeRequired
        } else {
            NegotiationRequired
        };
        assert_eq!(client.begin(Take(&seen)).err(), Some(expected));
    }
}

#[test]
fn invalid_state_or_mismatched_acknowledgement_retires_the_binding() {
    for state in [
        State {
            session: 1,
            ..paused(5)
        },
        State {
            session_rev: "".into(),
            ..paused(5)
        },
        State {
            session_rev: "\"".into(),
            ..paused(5)
        },
        State {
            track: Some("\n".into()),
            ..paused(5)
        },
        State {
            position_ms: 0,
            ..paused(5)
        },
        paused(4),
    ] {
        let mut client = bound(Some(A));
        let prior = observe(&mut client, 5);
        let req = client.begin(Probe).unwrap();
        assert_eq!(client.finish(req, Reply::State(state)), Err(InvalidReply));
        assert_eq!(client.begin(Take(&prior)).err(), Some(NegotiationRequired));
    }
    let mut b = bound(Some(B));
    let seen = observe(&mut b, 5);
    let req = b.begin(Take(&seen)).unwrap();
    let wrong = State {
        owner: Some(A.into()),
        ..paused(6)
    };
    assert_eq!(b.finish(req, Reply::State(wrong)), Err(InvalidReply));
}

#[test]
fn a_conflict_does_not_erase_the_last_known_revision() {
    let mut client = bound(Some(B));
    let prior = observe(&mut client, 5);
    let req = client.begin(Seek(&prior, 900)).unwrap();
    assert_eq!(client.finish(req, Reply::Denied(Changed)), Err(Changed));
    let req = client.begin(Probe).unwrap();
    assert_eq!(
        client.finish(req, Reply::State(paused(4))),
        Err(InvalidReply)
    );
}

#[test]
fn only_fresh_progress_advances_an_unchanged_revision() {
    let mut client = bound(None);
    let probe = client.begin(Probe).unwrap();
    client
        .finish(
            probe,
            Reply::State(State {
                playing: true,
                ..paused(4)
            }),
        )
        .unwrap();
    let probe = client.begin(Probe).unwrap();
    let progress = State {
        playing: true,
        position_seq: 2,
        position_ms: 900,
        ..paused(4)
    };
    client.finish(probe, Reply::State(progress)).unwrap();
    assert_eq!(client.snapshot().unwrap().state().position_ms, 900);
    let probe = client.begin(Probe).unwrap();
    assert_eq!(
        client.finish(
            probe,
            Reply::State(State {
                playing: true,
                ..paused(4)
            })
        ),
        Err(InvalidReply)
    );
    assert_eq!(client.snapshot().err(), Some(NegotiationRequired));
}

#[test]
fn reject_unbound_playback_and_impossible_cursor_fields() {
    for invalid in [
        State {
            playing: true,
            owner: None,
            ..paused(5)
        },
        State {
            track: None,
            owner: None,
            occurrence: 0,
            ..paused(5)
        },
        State {
            position_seq: 1 << 53,
            ..paused(5)
        },
    ] {
        let mut client = bound(None);
        let probe = client.begin(Probe).unwrap();
        assert_eq!(
            client.finish(probe, Reply::State(invalid)),
            Err(InvalidReply)
        );
    }
}
