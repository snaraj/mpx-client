# MPX reference compatibility

The [server team's C0 examples](https://github.com/snaraj/mpx/issues/37#issuecomment-8080024270)
separate two contracts. Only the first has an observed server implementation.

| Evidence | Version | What the client checks |
| --- | --- | --- |
| [55 observed synthetic exchanges](../fixtures/alpha6.jsonl) | `mpx-c0-examples/1`, [MPX v0.3.0-alpha.6](https://github.com/snaraj/mpx/tree/eef0bc8bff5aabc81e15a1760b2306517b48109a) | Pinned responses, catalog and session invariants, binary framing |
| [Seven proposed listener scenarios](../fixtures/listener-v1-proposal.jsonl) | Proposed listener protocol 1 | Scope and denial expectations, with selected behaviors simulated locally |

Alpha 6 is the earliest and only reference tested here. No released listener
connection is qualified. The operator channel stays outside the client.
`MPX1` identifies binary audio framing only. Earlier server compatibility,
authenticated access and a live pair of devices require separate evidence.

## Run offline

```sh
python3 -IB fixtures/verify.py
cargo test --offline --locked --test contract --test topology
```

The server team recorded responses from the Rust server over local standard
I/O. Copy IDs and session generations were normalized. Each observed row
contains a request and reply plus test labels for the case and source.
`payload_hex` encodes the binary payload separately. The sample FLAC and
artwork exercise transport only. Neither belongs in a player demo.

The Python check pins each section independently and checks relationships
across rows. To refresh, compare the new server evidence with the previous
version, review the synthetic data and update the tests. Canonical JSONL
uses sorted keys, compact separators and one LF per record. The normal
build never downloads fixtures or opens another working tree.

## Consumer behavior

- **Catalog and artwork.** Continue a page with its returned `next` as
  `after`, stopping at null. Restart when the catalog generation changes.
  Scope every result to its server and library even when two pages match
  byte for byte. Prepare the selected copy before reading. Check the artwork
  digest independently of the copy digest.
- **Ranges.** In `short_eof`, offset 64 and count 8 on a 66-byte copy return
  two bytes. The Rust simulation checks the magic, big-endian length, exact
  payload boundary and canonical trailer, including MIME, track, offset,
  size and digest field. Counts must be 1 through 1,048,576. A truncated
  frame permits one fresh read. Cancellation, retired requests, changed
  versions, extra bytes and unknown capabilities release no payload.
  An altered payload can still have a valid trailer. Verify the full digest
  before publishing any saved copy.
- **Sessions.** Probe the intended slot without a controller ID. Require a
  matching slot and opaque `session_rev`. Send that revision alone on scoped
  controls. On conflict, drop the gesture and fetch fresh state in that
  slot. Never fall back to the shared room. In the two-controller test,
  both observers see revision 4. The seek to 500 ms wins, the seek to 800 ms
  fails, and the session stays paused. A new connection retires prior state.
  An occurrence changes when a queued copy becomes current, even on repeat.
- **Playlists.** Creation uses a null expected revision. A stale write
  returns `changed`. Re-read the list before proposing another edit.
  Repeated IDs retain their order. The observed restart preserves lists
  and replaces the numbered session generation.

## Listener work still open

[MPX #37](https://github.com/snaraj/mpx/issues/37) owns the authenticated
listener interface. The in-process controller models version checks, scoped
observation and control, expiry and revocation. The proposal's actor names
are test labels only. The service must bind each operation to authenticated
authority, including retried media reads. A revoked or expired grant must
return no new bytes and leave other grants usable. Bind pending reads to the
active connection, server and library before accepting any frame. Live
authorization, playlist permissions and remote streaming remain unverified.
