use mpx_client::fixture::{Access::*, Failure::*, *};

#[test]
fn two_controllers_one_owner_and_a_stale_seek() {
    let session = Session::paused(Scope {
        server: 1,
        library: 1,
        session: 2,
    });
    let mut first = session.pair(Control);
    let mut second = session.pair(Control);
    let mut viewer = session.pair(Observe);
    assert_eq!(first.observe().err(), Some(Offline));
    let a = first.connect(1).unwrap();
    let b = second.connect(1).unwrap();
    let v = viewer.connect(1).unwrap();
    assert_eq!(viewer.seek(&v, 900).err(), Some(Forbidden));
    assert_eq!(first.seek(&b, 700).err(), Some(Changed));
    let winner = first.seek(&a, 500).unwrap();
    assert_eq!(
        winner.state(),
        State {
            rev: 5,
            occurrence: 2,
            position_ms: 500,
            position_seq: 2,
            playing: false
        }
    );
    assert_eq!(second.seek(&b, 800).err(), Some(Changed));
    assert_eq!(viewer.observe().unwrap().state(), winner.state());
    first.revoke();
    first.disconnect();
    assert_eq!(first.connect(1).err(), Some(Revoked));
    assert_eq!(first.seek(&winner, 0).err(), Some(Revoked));
    assert_eq!(second.observe().unwrap().state(), winner.state());
    viewer.expire();
    assert_eq!(viewer.connect(1).err(), Some(Expired));
}

#[test]
fn names_and_ids_collide_but_sessions_never_share_a_connection() {
    let scope = Scope {
        server: 1,
        library: 1,
        session: 2,
    };
    let mut a = Session::paused(scope).pair(Control);
    let old = a.connect(1).unwrap();
    for other in [
        Scope { server: 2, ..scope },
        Scope {
            library: 2,
            ..scope
        },
        Scope {
            session: 1,
            ..scope
        },
        scope,
    ] {
        let mut b = Session::paused(other).pair(Control);
        let observed = b.connect(1).unwrap();
        assert_eq!(b.seek(&old, 300).err(), Some(Changed));
        assert_eq!(a.seek(&observed, 500).err(), Some(Changed));
        b.seek(&observed, 600).unwrap();
        assert_eq!(a.observe().unwrap().state(), old.state());
        b.disconnect();
        assert_eq!(b.seek(&observed, 200).err(), Some(Offline));
    }
    a.disconnect();
    assert_eq!(a.connect(99).err(), Some(Incompatible));
    assert_eq!(a.observe().err(), Some(Incompatible));
    let fresh = a.connect(1).unwrap();
    assert_eq!(a.seek(&old, 50).err(), Some(Changed));
    assert_eq!(a.seek(&fresh, 50).unwrap().state().position_ms, 50);
}
