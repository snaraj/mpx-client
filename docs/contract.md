# MPX reference compatibility

The [server team's C0 examples](https://github.com/snaraj/mpx/issues/37#issuecomment-8080024270)
cover the Alpha 6 reference and the original listener proposal. The
[listener v1 development examples](https://github.com/snaraj/mpx/issues/37#issuecomment-8080179284)
record separate, local observations from a later Rust build.

| Evidence | Version | What the client checks |
| --- | --- | --- |
| [55 observed synthetic exchanges](../fixtures/alpha6.jsonl) | `mpx-c0-examples/1`, [MPX v0.3.0-alpha.6](https://github.com/snaraj/mpx/tree/eef0bc8bff5aabc81e15a1760b2306517b48109a) | Pinned responses, catalog and session invariants, binary framing |
| [25 read-only playlist observations](../fixtures/playlist-v1.jsonl) | MPX v0.4.0-alpha.7 local listener | Isolated libraries, stale revisions, recreation and same-size content changes |
| [Seven proposed listener scenarios](../fixtures/listener-v1-proposal.jsonl) | Proposed listener protocol 1 | Scope and denial expectations, with selected behaviors simulated locally |
| [50 local listener v1 exchanges](../fixtures/listener-v1.jsonl) | [Development source](https://github.com/snaraj/mpx/commit/1fed9e6ee8f1b8703b13fadfae2c39dd03eaf256) | Pinned transcript, typed controller transitions and request matching |

The MPX team also matched the same 50 listener rows on Alpha 7.
The client checks that transcript offline. No released listener
connection is qualified. The operator channel stays outside the client.
`MPX1` identifies binary audio framing only. Earlier server compatibility,
authenticated access and a live pair of devices require separate evidence.

## Run offline

```sh
python3 -IB fixtures/verify.py
cargo test --offline --locked --test contract --test topology --test listener --test playlist
```

The server team recorded Alpha 6 responses from the Rust server over local standard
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
  size and digest field. Counts must be 1 through 1,048,576. Only the
  isolated Alpha 6 simulation retries a truncated frame. The streaming
  reader retires on truncation. Cancellation, retired requests, changed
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

## Optional cover previews in isolation

The [Rust preview worker](../src/stream/preview.rs) exercises the
[MPX artwork proposal](https://github.com/snaraj/mpx/issues/118) with synthetic
data. It has no network, audio reader, file access or display of its own.
The restricted listener still denies artwork operations. No player uses
this worker. Run the offline checks with
`cargo test --locked --offline --lib stream::preview`.

1. Construct one cache per approved device, library, publication and visit.
   Use the trusted host's absolute monotonic deadline, at most 300 seconds away.
   The device, library
   and visit each use 1 to 64 ASCII letters, digits or hyphens. Pin the
   publication by its SHA-256. The host must authenticate the source and
   independently authorize each exact row before calling `admit`, including
   external covers and repeated images. Never take approval from a reply.
2. Each row binds a 32-digit lowercase hexadecimal track ID, recording
   version, embedded or external origin, source image digest, pixel digest,
   width and height. Use 64 lowercase hexadecimal digits for the version and
   all SHA-256 values. Missing approval, art or provenance leaves a placeholder.
   Reuse requires the same origin, source and pixel digests and dimensions
   within a visit.
3. Keep the returned tile for that admission. Cancel it on reuse or removal.
   The worker accepts 16 live tiles. A visible tile can displace the oldest
   nearby tile. Dispatch visible misses first and stop dispatching if audio
   needs the bandwidth. Two transfers may be outstanding, including cancelled
   work until acknowledged. Check `active` before sending. Interrupt cancelled
   transfers and return each completion once via `finish`.
4. Bound the response before buffering it. Accept exactly one tightly packed
   top-down sRGB RGB8 raster with both dimensions in 1–128 pixels. Pass
   independently parsed reply fields, the pixels and a trusted SHA-256
   function to `Fetch::check` outside the cache owner. Use `Fetch::failed`
   on transport failure or cancellation. A malformed response needs fresh
   admission. No fallback fetch of the original recording is permitted.
5. Serialize admission, cancellation, completion, presentation and retirement.
   Use `present` for synchronous assignment only. On a miss clear the tile.
   At expiry, withdrawal, a source or publication change, suspension or restart,
   retire the cache, clear visible pixels, cancel and drain outstanding work.
   The worker checks expiry on use. The host schedules the actual cutoff.
   Obtain fresh approval and a new cache even when the identifiers repeat.

The 16 resident images hold at most 786,432 pixel bytes. Two checked
completions can add 98,304 bytes. These bounds exclude caller buffers,
handles, allocator overhead and display memory. The synthetic tests use
independent digest constants for known byte arrays. They establish neither
physical rendering nor live authorization.

### Embedded front cover after selection

For a **selected** FLAC, the host can retain up to `MAX_FLAC_PREFIX`
(2 MiB) of contiguous, verified recording bytes starting at byte zero,
already obtained during the authorized read. Discard that prefix on a
gap, replacement, invalidation or expiry. Do not issue extra reads, scan
audio or use another file. Once the complete metadata chain is present,
`flac_front_cover` can identify the encoded byte range of a single type 3
picture. Bytes following the last metadata block do not count as a second
picture. The locator recognizes JPEG and PNG signatures. It does not decode
or guarantee a valid image. Ambiguous fronts, unsupported MIME types,
links and malformed lengths return no cover.

Independently bound the actual decoded image before allocation. Ignore
declared picture dimensions. Apply the platform image policy, then recheck
the current authorized selection, version and attempt before assigning.
Clear stale work and use the local fallback on failure. This never makes
a cover available for a different recording or grants shelf access.

### Ordered display fields

The optional `Cache::present_display` check takes a typed schema 1 reply.
The host supplies the authenticated visit and zero-based page slot outside
the document. In this synthetic slot 0 example the same artist has two
positions, one performer is named and three roles are unavailable. The
recording has no title tag. The version hash identifies the recording.
The release version is a label.

```json
{
  "schema": 1,
  "track": "123456789abcdef0123456789abcdef0",
  "version": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
  "source": "embedded",
  "title": null,
  "album": "Volume I",
  "edition": null,
  "releaseVersion": "First",
  "date": null,
  "originalDate": null,
  "year": null,
  "discNumber": null,
  "trackNumber": "2/9",
  "credits": [
    {"role":"artist","position":1,"label":"A & B, Jr.","source":"embedded"},
    {"role":"artist","position":2,"label":"A & B, Jr.","source":"embedded"},
    {"role":"performer","position":1,"label":"Délta","source":"embedded"}
  ],
  "unavailable": ["albumArtist", "composer", "arranger"],
  "art": null
}
```

Bound the UTF-8 document to 32 KiB before decoding. The host must reject
missing, unexpected, duplicate or mistyped fields and unknown roles.
Convert integers without truncation. Map art to `Some(Picture)` only after
checking `format` equals `rgb8-srgb` and `bytes` equals three times the
bounded width and height. Only explicit null means no artwork. Keep role
groups in artist, albumArtist, performer, composer and arranger order.
Positions start at one per group. Preserve repetitions, punctuation and
nulls. Keep personal display choices separate from source fields.

Pass the measured document length, typed reply and a callback returning
the independently approved **complete** display for the current selection.
Return `None` on cancellation or loss of approval. Serialize both callbacks
with changes of selection and withdrawal. Clear stale text and pixels on
refusal. Only assign synchronously. Image delivery still requires separate
tile admission. This helper supplies no parser, grant or transport.

### Compare an exact MPX document

Use `Cache::present_document` when a trusted host already has the complete
approved `Display` for the current selection. Pass the independently
authenticated visit and zero-based page slot for this response separately.
Read one complete document of 1 to 32,768 bytes. Enforce that limit before
buffering and exclude transport framing.

The worker compares the received bytes with the MPX schema 1 encoding
of the approved fields. It walks the bounded typed values and compares
each part in place. No JSON tree or second document is needed. The
formatted example above illustrates field meanings. On the wire, MPX
sends one compact UTF-8 object with keys sorted lexically at every level.
It escapes quotes, backslashes and Unicode line and paragraph separators.
Alternate spellings, extra whitespace, trailing bytes, missing or
duplicate fields and reordered keys all fail the comparison. Keep the
original publisher bytes intact.

The host supplies a callback that returns the current independently
approved display. The worker calls it before comparison and again before
a successful assignment. Return `None` on cancellation or withdrawal.
Keep selection changes, retirement, the last check and the synchronous
assignment serialized. On failure clear stale text and images. Artwork
still requires separate approval and verified pixels. This helper
cannot establish authenticity or retrieve an unknown display by itself.

Use `cargo test --locked --offline --lib stream::preview::canonical`
for the synthetic comparison cases.

### Receive a separately approved artwork page

An optional local host can pass a version 1 artwork table and its ordered
frames to `stream::preview::receive`. The receiver opens no connection and
requests no audio. Leave the adapter disabled unless the host can enforce
all steps below. Listening, pairing and an earlier display visit confer no
display permission.

1. Authenticate the publisher, device and operator independently. Verify the
   signatures and the single-use challenge against the exact 180-byte MPXB
   binding, both endpoint fingerprints, channel epoch, approved table digest
   and time interval. Spend the challenge once. Keep a monotonic cutoff no
   later than the remaining authorization, at most 300 seconds. Reject wall
   clock rollback. Discard the previous page before replacement.
2. Supply a `Binding` and an ordered slice of 1–16 `Expected` rows from
   independently verified policy. Never populate either from incoming
   objects. Include the policy digest, exact canonical document hashes,
   recording identities, versions, normalized RGB revisions and any
   complete album nominations. A nonzero mask belongs only on its named
   representative. Bit zero identifies the first row. A representative's
   image is for that exact album group. Missing individual covers stay absent.
3. Call `Receiver::open` with the complete MPXT table. The table is 136
   bytes plus 164 bytes per row. Publication and generation are hashed as
   lowercase hexadecimal text, and the library as its ASCII token. Use a
   trusted local SHA-256 implementation. The schema 1 profile supports
   ordinary recording metadata, optional images and disjoint nominations.
   The pictures profile requires each row's own image, all nine text fields
   null, no credits, all five roles unavailable and no nomination. Never
   retry under a different profile after refusal.
4. Call `take` once per complete MPXD frame, in order. Limit each input
   before buffering to 48 header bytes, 1–32,768 document bytes and at
   most 49,152 RGB bytes. Keep input slices immutable through retirement.
   Sixteen maximum-size row frames total 1,311,488 bytes. The receiver
   borrows these bytes and stages only descriptors. `Staged` exposes no
   row. The final row invokes `Host::present` once with the whole checked
   page. Recheck the same live binding inside the serialized assignment.
   Do not defer assignment or copy a row to a different visit.
5. A 48-byte retirement after a complete page returns `Retired`. Early
   retirement, malformed input, lost authority or a rejected assignment
   returns `Refused`. Both outcomes clear the attempted visit and are
   terminal. On expiry, withdrawal, disconnection, cancellation or
   replacement, interrupt outstanding work and call `retire` immediately,
   even while idle. Dropping the receiver also retires it. The host must
   clear all staged and visible copies of that exact visit without
   disturbing a successor. Release the input buffers as well.

Serialize these actions with eligibility changes. Keep callbacks local,
synchronous and nonblocking. The receiver neither runs a timer nor handles
credentials. To roll back, disable the adapter and retire the active visit.
Extended fields and cross-page groups require separate contracts.

### Original recording fields on Apple platforms

An independently authorized Apple host can provide original field values
for [specific recordings](apple.md#separately-approved-previews). Call
`ListenerPlayer.prepareDisplay(page:rows:)` to reserve 1–16 visible rows
on one page. Bind the decision to this exact request, recipient, publication,
generation, ordered recording IDs and versions, one-time challenge and
expiry. Authenticate each ordered set of allowed field names and each
SHA-256 digest of the canonical document, RGB bytes and label section
independently of the reply. Verify the source and pixel association before
handoff. Keep transport, document checks and image preparation off the
main actor.

Use `ShelfAttachment.commitLabels` on the main actor for the complete
decision and its ordered packets. Each recording needs an approved front.
A recording may have 23 distinct tag keys and up to 32 credits across
all roles. Preserve the original UTF-8 and order within a field. Represent
a missing key by an empty list of values. Titles and album names allow
512 Unicode scalars each, other fields 120. All values together on one
row may occupy up to 32,768 bytes. Distinct source spellings stay separate.

That call grants no album cover. Use `commitLabelAlbum` only with a
separate complete decision for a single release. Authenticate its release
identity, ordered membership, recording versions and the nominated
visible slot. Verify the same image source and origin across all members.
The entire group of 2–4,096 recordings must resolve on loaded pages of
the same publication. Members presented only to verify the release
receive no thumbnails or labels.

The host must recheck its decision in the callback and retire the request
and cancel its transport on withdrawal, replacement, expiry or loss. A
partial, expired or mismatched response invalidates the pending visit.
A late result from an old request cannot replace a newer one. Do not
retry using a smaller grant. These calls cannot obtain a decision, open
a connection or add permissions to an existing listening request.

### Apple display visit

An optional Apple host can use `DisplayAgreement` for a separately
authorized visit. The supplied player does not enroll a display operator
or connect to a display service. Its listening permission does not grant
a display visit.

1. Before reading a reply, obtain the approved plan independently. It
   must identify the exact library, publication, generation, display
   mode, device, server, operator, policy and ordered table. Authenticate
   both endpoints, verify the channel binding, enforce challenge
   freshness and start the lifetime clock at attachment. Keep the
   listening connection separate.
2. Create one agreement per attachment. Pass the binding, device and
   operator proofs and received table to `consume` once. A missing
   decision or mismatch ends the attempt. Never create a replacement
   plan from the reply or retry with another mode.
3. For an edition, call `resolve` with the independently approved roster
   and matching page witnesses before opening. Bind `open` to the current
   source, page and ordered selection. Supply synchronous cancellation.
4. Present a complete set through `presentOrdinary` or `presentEdition`.
   Check that the authenticated attachment remains current through the
   final callback. Call `retire` immediately on withdrawal, channel loss
   or replacement. Discard delayed replies. A superseded visit cannot
   remove a later visit's previews.

The host remains responsible for trusted enrollment, live eligibility,
independent approvals, clock checks and transport cancellation.
The generated tests do not establish any of those permissions.

#### Separate picture visits

A trusted host can instead use a single approved picture per attachment.
Keep each visit independent. The player supports up to 16 live picture
slots. A single recording grant never supplies a shared album front.

1. Verify enrollment, the device's explicit consent, the complete signed
   disclosure policy and the current listening publication independently.
   Supply the approved static table to `projectedSelection`. Use its one
   current row only while it remains eligible.
2. Initialize `DisplayAgreement(projected:authenticated:anchor:started:)`
   with the separate display identity, an approved single-picture table
   and its 32-byte policy commitment. Call `deviceRequest` once. Verify
   freshness before signing only the exact returned bytes. Reject a
   challenge reused on any attachment.
3. Check the separate signed scope and call `scopeProof` with the exact
   enrollment digest, edition bytes, listening publication and generation.
   Require both roles and the exact final table through `consume`.
4. Call `resolveProjected` with those same edition bytes. An empty roster
   permits only the recording. A shared cover requires an independently
   approved front and complete ordered roster of 1–4,096 distinct tracks
   with exact versions. The approved row must be visible. Every recording
   in the tile must belong to the roster. A roster confers no individual
   rights on other recordings.
5. Call `open` with a synchronous, side-effect-free `live` check that
   immediately reports any loss of eligibility. Feed the exact reply to
   `presentOrdinary`. Cancel the transport and retire on any failure,
   withdrawal, suspension or loss. The host must enforce the enrollment
   expiry even when it precedes the end of the visit.

## Listener v1 development contract

The [session controller](../src/listener.rs) works on typed replies. The
client emits only capabilities, state, seek and explicit take requests.
Each carries protocol 1. Test actor names, controller IDs, library selection
and grant credentials stay outside those request objects.

Create one instance per authenticated pairing. Confirm the library, numbered
session and expected role at creation. Negotiate the observed v1 capability
set and MPX1 framing, then probe that session before controlling playback.
An observer must receive a null controller ID. A controlling grant requires
a server-issued ID and the control scope. A successful take must return
that owner and preserve the occurrence and play state.

Only one exchange may be pending. Return the matching request to `finish`
or disconnect to abandon it. A disconnected request cannot complete a later
exchange. Seek and take require a snapshot from this pairing. On `changed`
or `probe_required`, discard the input and re-read state. Other denials
require fresh negotiation. Revoked and expired grants stop permanently.

The fixture records A and B competing for the same paused session, C
observing and D using a fresh engine. Python verifies the pinned transcript
including zero bytes on denials. Rust compares emitted requests to its
canonical JSON and exercises the corresponding decoded state transitions.
These tests have no wire parser, remote authentication or active connection.

## Fragmented observer replies

Use a fresh [Rust framer](../src/framing.rs) for a single outstanding
request. Supply caller-owned scratch and an expected reply kind before
the first read. Probe lines are bounded at 65,536 bytes and catalog or
detail lines at 1 MiB including LF. For audio, derive the eight header
bytes from the submitted range. Reserve room for that header, the exact
expected payload and a trailer up to 512 bytes including LF. The framer
checks only newly received header and line bytes for framing. Binary
audio can contain any byte.

Feed one nonempty chunk at a time, at most `remaining()` bytes. Only
the slice returned on completion can proceed to validation. Never
publish the scratch, which can contain incomplete or older data. Check
the reply schema and binding. For audio, validate the full trailer and
independently verify the range before decoding. A line terminator alone
proves neither valid JSON nor authorized content.

An error, cancellation or EOF retires the attempt, even if the last
bytes arrive with EOF. A denial in place of an MPX1 response fails the
header check. Reject extra bytes in the same chunk. The channel must
still enforce the deadline and generation, retire on closure or error,
and reject unsolicited bytes between requests. This offline helper
opens no connection and supplies no automatic retry.

Run `cargo test --locked --offline --test framing --test stream` for
split, limit and reader isolation checks. Compare the framing cost to
plain copies with `cargo run --release --locked --offline --example framing`.

### Optional timing on a selected range

Only the built-in Apple listener can ask an explicitly confirmed,
compatible server to [time one range](apple.md#time-one-connected-read).
The listener validates the usual six fields and grant before adding
`"diagnostics_v1":true` to the first `read_binary` request for that
selection. An ordinary caller cannot inject this field. Keep a single
request outstanding. Never reuse permission on another connection.

The MPX1 header, payload and 512-byte trailer limit stay unchanged.
A successful timing reply begins its trailer with the following
canonical bytes, where 45210 is an example.

```text
{"diagnostics_v1":{"server_us":45210},"ok":true,"result":{
```

Only the requested exchange can consume that exact extra member.
Accept unsigned decimal integers from zero to 30,000,000 with no
leading zeroes. The interval covers handling inside the selected
listener before it writes the response. Ignore no other fields.
Pass every remaining byte to the existing Rust range check, including
the header and complete canonical trailer. A malformed extension,
unexpected extension or mismatched binding fails that check. An
ordinary response remains valid and gives no server time.

Pair only after successful probe validation. No tracking token,
additional request, clock synchronization or retry is involved.
A server interval longer than the observed wait to first callback
is inconsistent. See [the operator contract](https://github.com/snaraj/mpx/issues/201)
for the separate server switch.

## Listener work still open

[MPX #37](https://github.com/snaraj/mpx/issues/37) owns the authenticated
listener interface. The in-process controller models version checks, scoped
observation and control, expiry and revocation. The proposal's actor names
are test labels only. The service must bind each operation to authenticated
authority, including retried media reads. A revoked or expired grant must
return no new bytes and leave other grants usable. Bind pending reads to the
active connection, server and library before accepting any frame. Live
authorization, playlist permissions and remote streaming remain unverified.

## Native observer fixture

Run `sh scripts/apple-observer.sh` with Xcode. The separate
[observer tests](../apple/Tests/Observer) compile for the iOS SDK and
run on the Mac. The app and CLI do not include these test sources.
The fixture exercises exactly two listener v1 requests in order. It
requires observer capabilities for the synthetic demo library with
no controller, then a snapshot of numbered session 2. Only the
[agreed observer scopes](https://github.com/snaraj/mpx/issues/37#issuecomment-8081443765)
are accepted. The test checks the same observations as the Rust
session controller, without acquiring a grant or issuing controls.

Use one collector per exchange. Its 64 KiB limit includes the final LF.
Each input must belong to that request. Abandon partial bytes on
cancellation or early EOF. Reject a second frame in a chunk, malformed
JSON, unrecognized fields, duplicate fields, incomplete cursor groups,
or denials. A valid line with EOF does not authorize another request
on the closed connection. The two-step probe has no retries, persistence
or networking. The check cannot prove authentication, physical playback,
a complete media transfer or handoff.

## Bounded WAV input

The [range reader](../src/stream.rs) implements Rust `Read` and `Seek` for
the [existing WAV decoder](../src/renderer.rs). It has no channel in the
shipped player. The tests use generated silence, local source identities
and an independent comparison against known bytes.

A channel represents one negotiated grant on one server and library.
After capabilities, a fresh probe and prepared detail, construct a reader
with that channel and its exact copy ID, SHA-256 and size. Keep the
retirement handle. Run the decoder on a worker away from the interface
and output callback. A seek only moves the local offset. Each read asks
for up to 65,536 bytes by default. The Apple bridge permits 131,072
bytes so even a 100 ms block at 192 kHz stereo PCM24 (115,200 bytes)
fits a single exchange. Both readers clip at EOF. An empty buffer or EOF
dispatches nothing.

### Recover a selected WAV in an isolated worker

The optional [Rust recovery worker](../src/stream/resume.rs) takes an
already authorized channel for one selected WAV. It has no network or
device adapter. The existing Apple player and single-channel failure rules
are unchanged. The host owns pairing, the current publication, authentication,
revocation and an independent integrity check for every range.

1. Create a `Worker` for the approved device, server, library, session,
   publication digest, recording version and prepared copy. Keep its
   `Stop` handle on the control side. Use local opaque identifiers.
2. Negotiate a new selected channel, including the capabilities, state,
   eligible search page and prepared detail. Supply the checked identity,
   a strictly increasing local grant serial and a conservative monotonic
   deadline at most 300 seconds away through `Authorized`. Never relabel
   an old channel. The serial only detects reuse within this worker. The
   host must reject old approvals even after a restart.
3. Call `connect` to probe the WAV and seek to the confirmed frame.
   Call `stage` on a serial worker outside the output callback. It can
   hold one verified batch while up to four blocks are scheduled by default.
   A block has the sample rate divided by ten, rounded down, in frames.
   A batch starts at four blocks or as many as fit in 115,200 bytes.
   If the host measured setup round trips locally, it may instead call
   `connect_measured` with their mean for this negotiation. At 100 ms
   or longer, use up to six blocks, still within 115,200 bytes per read.
   Only if five or six blocks fit, allow that many scheduled blocks
   and hold this larger batch size until disconnect. At 44.1 kHz stereo
   PCM16 this reserves up to 105,840 bytes each for scheduling and
   staging, excluding transport and decoder buffers. Extra coverage
   costs startup time and can waste bytes on a skip. For smaller batches,
   when a read takes at most a quarter of its nominal duration, the next
   batch shrinks by one block down to one. At three quarters or more,
   it returns to the largest allowed batch. Smaller reads limit waste
   on interruption and can increase request counts. This policy needs
   qualification on real links.
4. Use the returned `Pending` to `commit` whole frames into caller
   storage, one open slot at a time or as a group. Retry a full queue
   after earlier frames play. Track the successful byte counts through
   `Pending::bytes()`. Each commit returns a ticket for its interval.
   The worker checks the scheduled duration against the deadline. The
   host must also budget for dispatch and device latency, serialize
   scheduling with withdrawal and enforce the deadline during drain.
   End of input still requires a complete drain.
5. Report only contiguous rendered frames through `confirm`. Use
   `Stop::confirm` from the host control queue during a pending read.
   Pass the first frame after the rendered prefix. A confirmed position
   can lag actual playback if a callback is delayed, so exact continuity
   depends on the host supplying an accurate cursor before retirement.

After a transport loss, flush the old output and close its transport.
A planned route change calls `disconnect` after stopping output.
On `Disconnected`, negotiate a fresh channel for the same selection
and repeat from step 2. The worker discards unconfirmed data and probes
again. It never joins partial replies. A transport EOF reported as
`UnexpectedEof` can lead to a fresh negotiation. A short frame reported
as a successful exchange, an authorization denial or a changed binding
ends recovery. Do not classify withdrawal or malformed input as transport
loss. On expiry or cancellation, stop. On withdrawal call `Stop::revoke`
even between visits, interrupt blocked I/O and discard all queued audio.
A new grant cannot override this cancellation.

After flushing a disconnected visit the host may instead call `recover`
on a serial background worker. The first attempt is immediate. Subsequent
delays are 125, 250, 375, 750 and 1,500 ms. Call `Stop::path_changed`
on a host-observed route change to interrupt a delay. Only transport
loss allows another attempt. Every attempt must independently authorize a
fresh channel for the paired identity. Return the channel with the measured
mean setup time, or zero if unknown. No credentials enter this worker.
On success the worker returns the format and first pending batch. Confirm
rendered frames normally. A second automatic recovery without confirmed
progress ends playback. Never retry after denial or expiry.

The five-second budget spans the entire sequence, including the first read.
The host must enforce the remaining time in negotiation and all I/O and
interrupt outstanding work on cancellation. This worker can reject a late
result but cannot preempt a blocked host callback. Retry limits bound
request bursts and time without progress. They do not imply measured
recovery on a mobile path.

Run `cargo test --offline --locked --test resume` for generated samples,
interrupted exchanges, a thousand replacements and late callbacks.
Run `cargo test --offline --locked --lib stream::resume` for the grouping
thresholds. These tests simulate render confirmations and transport
events. They establish no audible output, mobile reachability or grant
authority.

### Recover a selected FLAC on a fresh channel

The optional `stream::resume::flac::Worker` is available only with the
separately built MPX API v1 decoder (`mpx_local_flac`). It uses the same
selection and grant checks as the WAV worker. It makes no connection and
does not change the player, the Apple bridge or the listening protocol.

1. Supply a trusted prepared selection, stereo format, known frame count
   and a cumulative byte budget for replay. Keep the worker and its
   `Stop` handle until output drains. Each call to `play` requires a new
   independently approved channel with an increasing serial. Always use
   an earlier local cutoff that leaves time for device latency.
2. The adapter checks the FLAC header against the expected layout and
   retains that decoder for playback. It reads from byte zero. On a
   replacement it discards only whole PCM frames through the confirmed
   cursor. A block spanning the cursor supplies its exact suffix. No
   compressed byte position is inferred. Every requested payload byte
   through the first new output callback on replacement counts against
   the budget, including read-ahead and failed attempts. If only the
   final fragment remains, reads to validate it still count. A budget
   of zero disables recovery. Long prefixes can exhaust it.
3. On the serial worker accept an entire ticket or fail the call. Pace
   delivery before returning. A callback holds at most 100 ms and 16 KiB.
   Keep the scheduled, unconfirmed window within both four such time
   intervals and 115,200 bytes. The host must serialize final scheduling
   with withdrawal, reject late work and confirm contiguous rendered
   frames through `Stop::confirm`. The worker holds one final fragment
   (at most 16 KiB) until the decoder succeeds, the frame count matches
   and every input byte is consumed. Earlier callbacks remain incremental.
   Keep the worker alive through final confirmation.
4. Only `Disconnected` permits a replacement. Stop and flush the old
   output, cancel its I/O and independently authorize the next channel.
   A second loss at the same confirmed frame stops recovery. A failed
   decoder, short reply reported as success, changed grant or format,
   queue overflow, expired deadline or withdrawal is terminal. On loss
   of authority revoke the stop handle even during negotiation. Dropping
   the worker retires its generation.

Run `cargo test --locked --offline --lib stream::resume::flac` for the
portable framing and cursor cases. These copy synthetic sample bytes
through a test decoder. Qualify the actual FLAC decoder and device output
separately. Disable this optional worker independently of ordinary playback.

### Opt-in playback across fresh visits

A trusted host can call [`stream::resume::host::play`](../src/stream/host.rs)
once on a serial worker with one immutable selection, its approved format,
exact frame count and `Codec::Wave` or, with the local decoder,
`Codec::Flac { max_replay_bytes }`. The host owns authentication, I/O,
revocation and rendering. The entry point installs no route and changes
no player or protocol. Use ordinary single-visit playback to opt out.

- Implement `Host::open` for that exact selection. Register the supplied
  `Stop` with the control side before doing any work. Obtain independent
  approval for every attempt and follow the binding, integrity and serial
  rules above. Return the local mean setup round trip, or zero. Only a
  proven connection loss is `OpenError::Disconnected`. Map a denial,
  bad reply or ambiguous failure to `Denied`. Use the transport error
  distinctions above for reads. An adapter that collapses all failures
  into a connection abort is unsuitable.
- The first open and each replacement have a five-second budget through
  first dispatch. The replacement budget includes flushing. At most six
  opens per budget wait 0, 125, 250, 375, 750 and 1,500 ms respectively.
  A route change can shorten a wait. It cannot extend the deadline.
  Enforce the supplied cutoff in setup and initial reads, then enforce the
  grant deadline and bounded I/O timeouts. The worker cannot interrupt
  a blocked host call. On cancellation, withdrawal or suspension, revoke
  the stop handle, cancel blocked work and silence queued audio immediately.
- Serialize `schedule` with cancellation and enforce the grant deadline
  through actual rendering. Copy or play the whole supplied interval before
  returning true. Keep the ticket for output confirmation. The PCM slice
  lasts only for this call. Report an actual contiguous rendered prefix
  with `stop.confirm(&ticket, through)`, using an absolute exclusive frame
  index. Partial confirmations may follow each other during later reads.
  Never count decoded, submitted or merely buffered frames as played.
- WAVE uses the adaptive window above and reuses one extra output block
  of at most 100 ms. FLAC reserves another 100 ms block or half
  its window, whichever is smaller, before decoding more. Either fits
  the next callback, which carries at most 16 KiB and 100 ms. At 192 kHz
  with 24-bit stereo samples the same 115,200 bytes hold 19,200 frames.
  Reserving 9,600 lets decoding continue with up to 50 ms still queued.
  Start the independent consumer
  before this reserve or the host's ticket limit would block progress,
  even with a partial buffer. At 44.1 kHz, four 4,096-frame fragments
  can require progress before four 4,410-frame buffers are available.
  Never wait for another callback on the same worker to start rendering.
  The worker waits for confirmation
  when space runs low and through the last frame at end of input. Each
  wait ends on withdrawal, grant expiry or five seconds without reaching
  its target. No polling or render-thread wait is needed.
- On a lost reader, `flush` must synchronously stop and discard all old
  output before any fresh visit. The old tickets have already expired.
  A refused flush or schedule ends playback. A replacement starts at
  the first unconfirmed frame. A second loss without confirmed progress
  or more than six replacements per play ends recovery. Terminal visit
  errors also flush output. A failed open has no output to flush.

Run `cargo test --locked --offline --test resume host_playback` for
generated WAV cases and `cargo test --locked --offline --lib
stream::resume::flac::tests::host_replays` for the portable FLAC input
and drain case. These exercise a synthetic host. A real transport,
decoder and device output still need separate qualification.

#### Output clocks that restart on each visit

If the output graph counts source frames from zero, choose the
[graph clock](../src/stream/ledger.rs) in the first `Host::schedule`
callback of each visit. This is an alternative to tracking absolute
positions in the host. The same approval, timing, withdrawal and flush
rules apply.

1. Call `stop.admit(ticket)` once per interval before enqueueing the
   matching PCM. Keep the returned `RenderTicket` with that buffer.
   Serialize this step with withdrawal. On an admission or scheduling
   failure return false. A visit that starts with absolute confirmations
   cannot switch modes later.
2. Use `format()` and the absolute interval `frames()` to check the buffer.
   `window_frames()` bounds the unconfirmed source frames. A partly
   rendered head and a short final buffer can coexist with full buffers.
   Decoder fragments can be shorter still. Budget by frames and bound the
   host's own queue. The ledger stores one cursor per play and leaves
   buffer and ticket ownership with the host.
3. On a control queue, call `stop.report(&span, graph_frames, rate)` in
   order, including partial progress. These methods take a lock. Keep them
   off the realtime thread. Pass the exclusive count of actual source frames
   rendered since this graph began and the source clock rate. At an
   `origin()` of 1,337, reporting 10 confirms through frame index 1,346.
   Never substitute elapsed seconds, scheduled duration or a hardware
   sample count at another rate. Stop if source progress is uncertain.
4. A pending buffer's failure can call `stop.cancel_render(&span)` to revoke
   its own active visit. Stop output and interrupt I/O on success. A stale
   callback cannot cancel another visit. Owner withdrawal still requires
   `stop.revoke()` even between visits. Drop old handles on flush.

The Rust tests above include one-frame tails and interrupted playback
with short decoder writes. They use generated input and a synthetic
output clock. No platform player, route or approval policy changes.

#### Transport loss while audio is still rendering

Use the optional [session adapter](../src/stream/session.rs) when a local
output clock restarts on each authorized visit. It calls the same serial
worker and applies the same retry, replay and memory limits. It opens no
connection and stores no credentials or samples. Ordinary single-visit
players and the native observer keep their existing behavior.

1. Implement `session::Endpoint` for the trusted host. Call
   `session::play` with one immutable selection, known format, exact
   frame count and codec. At each `open`, register the play-wide stop
   handle before doing any work. Verify a new grant for that selection
   independently. Clean up a failed open before returning. A successful
   open always receives a matching `retire`, even if it finishes too
   late for admission.
2. Keep the channel and grant fixed for the visit. `Input::exchange`
   returns the original local request and one complete reply. Check the
   actual payload against independent evidence in a bounded local
   `verify` call. Only a confirmed transport interruption is
   `Failure::Lost`. Use `Denied` for refusal, incomplete framing,
   parser errors or uncertainty. Never infer a loss from a generic
   error code. Enforce the supplied cutoff during setup, every read
   and scheduling. The initial cutoff covers all reads through the
   first dispatch, even when the fragmented input needs several reads.
3. In `schedule`, copy the entire borrowed slice or fail. Retain the
   corresponding `Receipt` with its buffer. Serialize scheduling with
   cancellation. From the control thread call `receipt.report` in order
   with the exclusive source frame count since the graph started and
   the exact source rate. Do not use elapsed seconds, scheduled duration,
   device-rate frames or queue length. Respect the grant deadline during
   rendering. Drop completed receipts. Call `cancel` only for a pending
   interval. An owner withdrawal must revoke the whole play, interrupt
   any pending I/O and silence the graph immediately.
4. When an exchange reports a loss, `freeze` must stop further rendering
   and report the exact final position before the reader retires. If
   1,337 frames were confirmed and 63 more actually played, confirm 1,400
   while the receipt is valid. If the output clock is uncertain, return
   false. Playback must stop. No position can be added in `retire`.
5. On `End::Discard`, synchronously close the old channel and flush
   unconfirmed output. Return false if cleanup fails. Only a confirmed
   loss and successful cleanup can lead to a new visit. On
   `End::Drained`, release the completed graph and channel after the last
   source frame is confirmed. A successful return requires that cleanup.

Run `cargo test --offline --features renderer --test resume sessions::`.
The generated peer checks a late render, replacement, stale reporting,
short deadlines, incomplete input and cancellation. These are software
checks. A platform needs separate tests of real clock accuracy, immediate
cancellation, authentication, reachability and uninterrupted playback
before enabling this path.

#### Fragmented range replies

An endpoint that receives short MPX1 reads can implement
`stream::resume::session::fragments::Transport` for **one independently
authorized visit**. Keep the ordinary complete-reply path for hosts which
already assemble replies. Neither adapter opens a route or issues a grant.

1. In `Endpoint::open`, after the existing checks, return
   `fragments::Reader::new(transport, format, stop)` with the negotiated
   `contract::AudioFormat` and this play's stop handle. Keep the grant
   and source fixed. Build a new transport and reader on every fresh visit.
2. In `begin`, send one request for the exact recording and range. Keep
   the local `Arc<Request>` with its receive operation. Never send this
   local identity or assign a pending request's identity to a late reply.
3. In `next`, return `Part::Data(&request, bytes, false)` for each
   nonempty, ordered piece. Respect the remaining byte limit. The existing
   framer assembles the header, opaque payload and final LF directly in
   the worker's scratch. The WAVE ceiling is 115,200 payload bytes and
   the FLAC ceiling is 65,536, each plus 8 header and 512 trailer bytes.
   The adapter retains one request during verification and no reply buffer.
4. The worker checks the exact canonical trailer. In `verify`, compare
   the payload against independent local evidence for this request.
   Matching a trailer digest alone is insufficient. Any refusal retires
   the reader. Do not retry a parser error or combine partial replies.
5. Report only a proved loss of the matching transport with
   `Part::Lost(&request)`. EOF, even with a final chunk, empty reads,
   conflicting callbacks and ambiguous failures are terminal. The session
   calls `freeze` before discarding the visit. Stop rendering and confirm
   final source progress or refuse. Preserve cancellation and deadline
   enforcement during all blocked operations, rendering and retirement.

Run `cargo test --offline --locked --features renderer --lib session::fragments::`
for generated split frames, identity checks and WAVE restart from the
final confirmed sample. A frame assembly test does not exercise a native
transport or output device. To disable this path, retire the visit first.
Use the previous reader only after new authorization.

### Sequential decoder input

For decoders that consume tiny fragments, `RangeReader::sequential` takes
the prepared detail, channel, expected Wave or Flac format and an absolute
monotonic grant deadline. It keeps the existing size bound of 1 through
2³² + 7 bytes for either format. The format selects the exact MPX1 MIME
check. It does not enable a FLAC decoder. The default WAV and native Apple
paths still request only the bytes they need.

A refill takes the larger of 32 KiB and the requested length, capped at
64 KiB and clipped at the prepared end. It uses the existing response
buffer (up to 65,536 payload bytes plus 520 framing bytes). No background
fetch or second payload allocation is needed. A short read can end at the
current range boundary. The position counts bytes delivered. Every
successful seek discards the remainder, even within that range.
Normally a completed read leaves at most 32,767 unused bytes.

When the optional native FLAC decoder starts at least one second into a
source larger than 65,536 bytes, it requests 64 KiB while decoding from
byte zero through the skipped prefix. This includes the repeated header
read during that decode. The separate metadata probe stays unchanged.
Once the decoder accepts enough whole PCM frames to reach the requested
frame, the next refill uses the ordinary floor. The verified tail remains
usable under the same checks, without fetching that range twice. A
one-byte read can now leave up to 65,535 unused bytes on this path.
Repeated seeks can waste that amount repeatedly. Cancellation during
an exchange can discard the entire payload. The absolute deadline and
single outstanding request are unchanged.

An outer `BufReader` could serve old bytes without visiting the grant
check. Keep buffering inside the reader instead. A buffered hit checks
local source identity and the same retirement and deadline gate as a
fresh reply, immediately before copying. Bind the deadline conservatively
to the negotiated lifetime. The host must retire on suspension, replacement,
expiry or revocation and flush pending decoder and output buffers. Create
a fresh reader even if the new generation uses identical IDs. The deadline
alone cannot detect remote revocation or time spent asleep on all platforms.

Run `cargo test --locked --offline --test decoder_reads` and
`cargo run --release --locked --offline --example decoder_reads`.
The example compares 40 alternating pairs per read size after a warm-up.
It reports first delivery, drain through EOF, calls and payload bytes for
an in-memory fixture. It also counts the requests for WAV open and the first
100 ms of PCM separately. These are local measurements without a network,
device output or FLAC decoding.

### Channel responsibilities

The adapter must authenticate the peer, maintain the channel binding,
bound I/O time and return exactly one isolated MPX1 response on the
original request. The reader checks request identity, source, framing
and the canonical trailer for the selected format. A separate channel check must verify
the payload for that range before the reader copies anything. A digest
field alone cannot do this. There is no production verifier here.

Retire the reader on a switch, disconnect, expiry or revocation. Each
reader has its own retirement flag and one outstanding exchange at most.
Retiring prevents later copies. It cannot recall bytes already copied
or interrupt blocked transport I/O. A failed block retires the reader
without retry. Discard the entire decoder buffer when a later block
fails, including earlier successful blocks in that buffer. Reauthorize
and negotiate again on a fresh channel before reading a replacement.
Never persist a partial result as a verified offline copy.

Run `cargo test --locked --offline --test stream --test range_errors --test contract`
for the two-source scenario, failure cases and shared frame checks.
These checks exercise the decoder and its input. They establish no live
grant, network, hardware output or phone playback.

### Native observer

The [Apple catalog](../apple/Sources/ListenerCatalog.swift) takes one
already authenticated read-only grant. Negotiate protocol 1 and check
the bound library, session and observer scopes before searching. Return
at most 32 results per page. Follow the [listener cursor contract](https://github.com/snaraj/mpx/issues/37#issuecomment-8091405868).
Only a non-null `next` enables another page. Its value must equal the last
sequence of a full page. Pass that value as the exclusive `after` with the
same query. Store the last 64 starting cursors for back navigation, up to
512 bytes of integer values. Fetch previous pages again and verify their
end cursor. First returns to the beginning even after older cursors expire.

The Apple shelf checks live edits locally. It may follow the current
unfiltered cursor without scrolling, or request a new unfiltered first
page after a submitted filter. Start after the edit has settled for
160 ms. Check each completed batch before requesting the next one.
Finish a pending exchange on the same visit so that typing does not
cancel the grant. Only matching visit, display, edit and mode can
advance the search. A pending tap takes priority over another page.

When the catalog reconfirms a batch, keep an unchanged result list in
place using the new row identities. Match the prior ordered selection
and check the full batch before reuse. A rejected comparison withdraws
the results. An old row cannot supply permission, original labels or
pixels to its successor. A new row needs independent display approval.

Preserve the original maximum batch allowance of 66 MiB of responses.
Charge at least 64 KiB per batch and leave room for a full 1 MiB reply
before each continuation. This bounds input size. Measure peak memory
separately. Hosts without a request counter stay at 66 batches.
Before advancing on a metered grant, reserve a complete walk back to
an earlier selection and 10,551 exchanges for the selected recording.
This covers 300 seconds of 192 kHz stereo PCM24 in 32 KiB ranges plus
detail, header, overlap and return. Deadlines and actual transport
limits still apply. Incomplete results stay labeled as loaded music.

Once the shelf exceeds the recent cursor window, revisit an earlier
selection by walking from the first batch through the selected batch
and checking every ordered reply. Repeat the complete chain on a
replacement peer. Never send an expired offset directly or select by
the text, index or cached item alone.

Pin the catalog generation, optional display generation and source-only
marker across pages. An empty continuation or changed revision discards
the view and restarts once. A second change ends the session. The server
does not lease a snapshot. A fresh page invalidates all earlier selections,
including a return to the same page. Invalid cursors, malformed data and
retired grants never trigger a restart. Neither test-only profile in
[MPX #79](https://github.com/snaraj/mpx/issues/79) grants browsing.

Selection compares the prepared detail with the original copy, version,
format, length and any digest present in the search. Rendering requires
a full digest and a matching, independently parsed layout. The default
build plays WAV. An optional [Apple FLAC adapter](apple.md#listener-audio-formats)
also checks the format and known frame count on every decode.

The [stream bridge](../src/apple/stream.rs) borrows a synchronous callback
for the duration of each decoder operation. It holds no Swift pointer
between calls. For WAV, a 64-byte probe covers ordinary 44-byte headers
and a small padded chunk. Larger layouts use further bounded reads.
Recheck the complete binding and data bounds before absolute frame reads.
The first buffer is never saved as a complete recording. The native host
owns the channel generation, checks it on both sides of a request and
stops scheduled output on retirement. A seek invalidates the previous
attempt and any pending replacement. Allow at most one request in flight
and one pending read. Drop an obsolete reply even on a successful exchange.
For FLAC, reject a failed exchange or malformed response even after a
seek. Validate a successful obsolete reply before discarding the result.
Check the live attempt even while skipping decoded frames on a seek.
The synchronous PCM callback borrows at most 16 KiB through return.
Success requires exact frame counts and full input consumption. The
host checks the grant again when queuing output and during final drain.

For Mac qualification only, a manually injected child adapter checks
each range against known synthetic bytes. Its test host must verify the
signed binary and synthetic catalog before launch. It uses private
standard streams and has no operator commands, control scope or network
listener. No production transport or automatic server selection is included.
A live mobile service still requires independent grant and transport review.

### Private single-session listening

The [Connect screen](apple.md#connect-to-a-library) has no destination
in standard builds. The separate listening profile uses the restricted
[selection contract](https://github.com/snaraj/mpx/issues/92).
A private build must pin the expected name and an independent approval
verification key. A pending request binds a fresh device public key and
challenge to this visit. Check the signature over the exact canonical
receipt, including its profile, challenge, key, issuer, peer pin, server,
library, session, generation and expiry. Consume it before a connection
attempt. Never learn a destination or approval key from an incoming file.
A relaunch invalidates the pending visit.

Require mutual TLS 1.3, a direct issuer, hostname and leaf checks and
`mpx-listen/1`. Disable resumption. Require a null controller, exactly
`session.observe`, `catalog.read` and `audio.read`, and an empty initial
session. Pin the first nonempty catalog generation across queries.
A changed continuation ends the grant without a restart. Only the latest
page can select one recording. After its projected detail, allow only
bounded reads of that version. Reject unexpected tags or extra fields.

During Apple connection setup, verify the pinned server before answering
a client certificate challenge. Supply the identity once. One repeat may
receive an empty answer before the connection becomes ready, provided
the same connection still has its original path and Security confirms
both the peer and the challenge parameters match. Check the negotiated
peer again at readiness. Cancel on a missing match, a concurrent or late
challenge, or another verification. No callback extends the opening deadline.

Allow one outstanding exchange and at most 16,384 per grant. Bound probes to 64 KiB, catalog responses
to 1 MiB and each audio request to 128 KiB. Use a ten-second deadline for
opening and each probe, 125 seconds for preparation, 30 seconds for other
requests and 60 seconds idle. Each stage is capped by grant expiry on
both clocks. The grant lasts at most 300 seconds from issuance. Discard
a partial response, EOF or late delivery and retire queued playback.
Offline checks do not establish mutual authentication on a real device,
service availability or permission to enroll.

## Offline playlist planning

The [Rust planner](../src/playlist.rs) consumes a typed playlist row from
one authorized library and one prepared detail per distinct copy. Give it
a stable local server key. Never derive that key from the server display
name or network address. The adapter validates the complete list response
before selecting the row. The server limits a library to 4,096 lists and
a list to 500 ordered occurrences.

1. With an authorized playlist reader, use `playlist::LIST` and retain
   the full selected row. Prepare the current detail for each distinct
   copy. Bind its ID, SHA-256 and size to that server and library.
2. Build `playlist::Plan`. Use `occurrences()` for playback order, including
   repeats. Use `unique_copies()` and `total_bytes()` for media accounting.
   Two different IDs with equal bytes remain separate. Missing, duplicate,
   unlisted or out-of-scope details prevent a complete plan.
3. Verify downloaded files independently. Before replacing a saved version,
   send `check_request()` on the same authorized library. Stop on denial,
   missing state or change. After a positive reply, re-list and prepare
   fresh details. Call `compare` on the two plans. Re-creating a playlist
   can reuse revision zero. Rechecking just the revision can miss changes
   to its contents. A rescan can also change bytes at the same copy ID
   without changing the size. Keep the old local copy until replacement is
   independently verified and approved.

The [25 synthetic exchanges](../fixtures/playlist-v1.jsonl) came from the
MPX team's local Alpha 7 listener exercise for [#38](https://github.com/snaraj/mpx/issues/38).
They include two denied playlist mutations. The client emits only list and
revision checks here. In-range reads with a stale digest return `changed`.
An offset at EOF returns `range` first. Neither response supplies data.

The planner compares observations. It cannot detect an identical
delete-and-recreate, prevent changes after the final observation, recover
an unavailable historical version, or guarantee atomic server publication.
Live authorization, byte verification, storage and UI integration are
separate responsibilities.

### Reopening a paused playlist

The [Rust record](../src/playlist_record.rs) lets a host reopen an ordered
playlist without contacting its server. The Apple player uses this format for
one local WAV queue. A separate Apple storage API can hold one prepared
source playlist. Both paths leave session and listener formats unchanged.

1. Call `playlist_record::encode` on a complete plan. Pass the zero-based
   occurrence index and the next source PCM frame, or no selection. Clear
   or advance a finished selection before saving. A frame at EOF cannot
   be resumed. Encoding checks the index. The decoder supplies the frame
   bound on restore.
2. Keep the record private. Limit reads to `MAX_BYTES` (70,000) and reject
   surplus bytes. Call `Record::open` with the independently selected server,
   library and playlist ID. The verifier must check the complete record
   against trusted evidence for the intended save. Never derive that
   evidence from the candidate itself. Keep the last good save intact
   until the replacement and its evidence have been committed together.
3. `restore` calls the resolver once per distinct copy on success. Match the
   full source and copy ID, check actual length and full SHA-256 of stable
   local bytes and determine the frame count. Return a distinct local key
   for each copy, even if two files have identical bytes. Return `None` on
   any failure. Keep the verified media stable throughout use.
4. Only a complete candidate can replace the active queue. Cancel the
   prior generation and its callbacks first. Occurrence numbers are local
   to each queue and can repeat across restores. Keep the selected entry
   paused until an explicit playback request. On reconnect use `plan()`
   for the full check above. A saved record conveys no server access.

Private format version 1 starts with ASCII `MPXP` and a version byte.
Integers are unsigned little endian. IDs have a one-byte length. The
header holds the 64-bit server key, library and playlist IDs, UTF-8 name
with 16-bit byte length, 64-bit revision and a selection flag. Flag zero
has no payload. Flag one adds a 16-bit index and 64-bit frame. A 16-bit
count precedes the table of distinct copies in ascending ID order. Each
row contains the copy ID, 64 lowercase hex digest bytes and 64-bit file
size. A second 16-bit count precedes the ordered 16-bit table indices.
Both counts are at most 500. Every copy must be referenced. Unknown
versions and incomplete or extra data fail closed.

Run `cargo test --locked --offline --test playlist_record` for the fixed
layout, bad records and queue recovery. Use
`cargo run --locked --offline --release --no-default-features --example playlist_restore -- --raw`
for paired batch timings. The control expands a preverified plan in
memory and looks up every occurrence. The record path compares bytes
against a detached synthetic reference, validates the copy table and
resolves each unique copy. Both build and drop a queue. Repeated entries
cost two bytes each after the first table entry. A list of all distinct
copies pays for the index in addition to the table. Measurements exclude
storage, media verification, audio and UI.

### Apple storage for a prepared source playlist

The host must already have permission to retain the recording and a trusted
selection for this save. Keep the server key, library, playlist ID, revision,
full record SHA-256 and the complete ordered mapping from source copy ID to
local UUID independently of the stored file. Sort the mapping by ASCII copy
ID, with each ID and UUID used once. Repeat entries in the playlist order
only. Identical WAV bytes do not establish copy identity.

Call `saveSourcePlaylist` with the current queue request, that selection, the
portable record and the expected previous selection (nil for an empty slot).
The writer verifies the media, resolves the playlist through Rust, discards
the candidate handle and replaces a single private JSON file atomically.
Its 224 KiB limit covers the mapping for 500 copies and a base64 record of
up to 70,000 bytes. The ordinary saved queue has separate storage.

On `restoreSourcePlaylist`, supply the independent selection again. The
writer compares the entire binding, hashes each distinct WAV in 64 KiB
blocks and checks the format. Rust validates the source and revision,
reconstructs the order, and resolves the exact paused frame against the
current library numbers. The working snapshot commits before playback
state changes. Missing evidence, malformed storage or an unavailable
copy prevents restoration. A corrupt slot also blocks replacement. Keep
it for recovery instead of overwriting it as an empty slot.

The native host tests use generated inputs. No download or authorization
provider is wired into the player for this slot. The current listening
profile has no playlist permission. A reconnect still requires a fresh
comparison of the authorized row and prepared media.
