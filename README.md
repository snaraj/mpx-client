# MPX Client

A private local player and controller for MPX. Start with a PCM WAV on an
Apple Silicon Mac. No account, server, package registry, media import,
network connection or configuration is needed.

## Try it

Use stable Rust 1.90+ with Cargo. Install the native development tools for
the host. The macOS build links Apple's AudioToolbox for output.

```sh
cargo build --offline --locked --release
target/release/mpx discover
target/release/mpx snapshot --fixture
target/release/mpx play --local "Selected.wav"
```

Play sends a selected regular file to the current output. Use signed integer
PCM, mono or stereo, 16 or 24 bits. See [audio limits](docs/renderer.md).
The CLI exits after the host queue drains. No device format or physical
playback claim follows from that event.

For a controller without the decoder and audio output, build with
`cargo build --offline --locked --release --no-default-features`.
Run without arguments for JSON discovery. Schema 1 lists exact argument
forms and side effects. Snapshot returns two synthetic libraries with the
same name, library number, session and copy IDs on different servers.
It cannot control a real session. Unknown arguments fail closed. One JSON
object goes to standard output on success or standard error on failure.

| Exit | Meaning |
| --- | --- |
| 0 | The requested operation completed |
| 2 | Wrong command or argument count |
| 3 | No output adapter in this build |
| 4 | Missing, invalid, unsupported or unreadable file, or output failure |

## Compatibility and ownership

| Target | Current boundary |
| --- | --- |
| macOS ARM64 | Command-line discovery, controller simulation, local PCM playback |
| Other Rust hosts | Headless source profile, no system output adapter qualified |
| iPhone and iPad | Native shell and device qualification tracked under C1 |
| Android, Linux, Windows, appliances and small controllers | Planned platform work. No package or device qualification |
| MPX v0.3.0-alpha.6 | [Offline reference](docs/contract.md) with 55 observed server exchanges |
| Earlier servers and proposed listener v1 | No live client compatibility established |

The client owns the local queue, renderer, native integration, offline store
and command surface. MPX owns connected sessions, grant enforcement and
source preservation. Current controllers run entirely in memory. See
[issue #1](https://github.com/snaraj/mpx-client/issues/1) for acceptance
and [MPX #37](https://github.com/snaraj/mpx/issues/37) for the listener.

The reference inventory at MPX commit
`eef0bc8bff5aabc81e15a1760b2306517b48109a` includes the Rust FLAC decoder
and PCM comparisons in `src/flac.rs` and `src/audio_tests.rs`, WAVE probing
in `src/probe/wave.rs`, session logic in `src/room.rs`, and range framing
in `src/transport.rs`. The synchronized component today is the versioned
synthetic fixture set. No server source is vendored. No independent license
grant was found for reuse. Keep future shared decoder work with its owner
until a versioned interface, provenance, terms and parity vectors are agreed.
Rust standard libraries and host OS frameworks retain their platform terms.
No third-party runtime crates, bundled fonts or external artwork.

## Verify

Use a trusted checkout with Rustfmt, Clippy, Make, Git and Python 3.11+.
`make check` runs silent checks. `make verify` requires a clean committed
checkout on Apple Silicon, native developer tools, and a working default
audio output. It reconstructs the local commit in a fresh temporary directory
and plays two quiet, synthetic test signals. It does not publish anything.

| Required status | Evidence |
| --- | --- |
| mpx/source | Locked offline builds, dependency check, formatting, lint, tests with and without renderer |
| mpx/arm64 | Native release binaries, architecture, linked audio boundary, CLI success and error paths |
| mpx/playback | Reader, queue and seek tests plus completed macOS AudioQueue drains |
| mpx/manifests | Reopen both local CLI packages and match file list, bytes and modes to source and binaries |
| mpx/contract | Pinned observed and proposed examples, topology tests and binary range conformance |

Before publishing, run both Gitleaks scans with full redaction on the
committed range and a clean source export. Follow [AGENTS.md](AGENTS.md)
for exact-head independent review, guarded merging and release policy.
[0.1.0-alpha.1](CHANGELOG.md) is an unreleased development version.
