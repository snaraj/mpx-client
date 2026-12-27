# MPX Client

<a href="https://github.com/snaraj/mpx/blob/main/docs/icon.md"><picture>
  <source media="(prefers-color-scheme: dark)" srcset="https://github.com/snaraj/mpx/raw/main/docs/icon/wizard-night.gif">
  <img src="https://github.com/snaraj/mpx/raw/main/docs/icon/wizard-day.gif" width="256" height="256" alt="A pixel art wizard in a tall hat. Quavers rise from his pipe, grow and drift apart like smoke.">
</picture></a>

A local player and controller for MPX. Start with a PCM WAV on an
Apple Silicon Mac. No account, server, package registry, media import,
network connection or configuration is needed.

## Try it

For the [local browser player](browser/README.md), open
`browser/index.html` directly from your checkout. Choose local WAV files
and press Play. The library and queue last until you reload or close the tab.

### Command line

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
| macOS ARM64 | [Native player](docs/apple.md), CLI discovery, controller simulation and local PCM playback |
| Desktop browser | [Offline WAV player](browser/README.md) with browser decoding and a tab-local queue |
| Other Rust hosts | Headless source profile, no system output adapter qualified |
| iPhone and iPad | iPhone SwiftUI target in development. See [device checks](docs/apple.md). iPad remains planned |
| Android | [Native local player](android/README.md) in development. Foreground PCM16 WAV playback and private copies |
| Linux, Windows, appliances and small controllers | Planned platform work. No package or device qualification |
| MPX v0.3.0-alpha.6 | [Offline reference](docs/contract.md) with 55 observed server exchanges |
| Listener v1 development build | 50 recorded local exchanges. Typed capabilities, state, seek and ownership transfer tested in memory |
| MPX v0.4.0-alpha.7 | [Offline playlist plans](docs/contract.md#offline-playlist-planning) checked against 25 local listener exchanges |
| Earlier servers | No live client compatibility established |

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

## Reporting problems

[Open an issue](https://github.com/snaraj/mpx-client/issues/new) with
reproduction steps, expected behavior and the tested version. Use synthetic
examples. Leave out personal music, logs containing identifiers, credentials,
private paths and account or device details. The owner and designated agents
manage branches and merges. Automated execution of contributions is disabled.
See [the contribution contract](AGENTS.md) for review and testing requirements.

For a sensitive security report, use
[private reporting](https://github.com/snaraj/mpx-client/security/advisories/new).
Keep sensitive details out of public issues.

## Verify

See [shelf search measurements](docs/search.md) for filter timing at up to one
million synthetic album rows. The test isolates filtering from rendering.
The first native store is capped at 500 imported recordings.

Use a trusted checkout with Rustfmt, Clippy, Make, Git and Python 3.11+.
`make check` runs silent checks. `make verify` requires a clean committed
checkout on Apple Silicon, native developer tools, and a working default
audio output. Install the Swift 6 toolchain and Rust standard libraries
for `aarch64-apple-ios` and `aarch64-apple-ios-sim`. Full Xcode with the iOS SDK is required. The
gate compiles both unsigned iOS apps and exercises the native shell on Mac.
Three [synthetic test apps](docs/device-testing.md) also compile separately.
Signing, simulator execution and hardware checks are separate. Use a consistent
toolchain for the whole run. If standalone tools are selected on a Mac with
a standard Xcode installation, run
`DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer make verify`.
The gate reconstructs the local commit in a fresh temporary directory
and plays two quiet, synthetic test signals. It does not publish anything.

| Required status | Evidence |
| --- | --- |
| mpx/source | Locked offline builds, dependency check, formatting, lint, tests with and without renderer |
| mpx/arm64 | Native release binaries, unsigned iPhone and simulator apps, linked audio boundary and CLI behavior |
| mpx/playback | PCM, C bridge, AudioQueue drains and two native silent occurrences across controls |
| mpx/manifests | CLI archive inventory, bytes and modes, Apple project and audio background declaration |
| mpx/contract | Pinned observed and proposed examples, topology tests and binary range conformance |

Before publishing, run both Gitleaks scans with full redaction on the
committed range and a clean source export. Follow [AGENTS.md](AGENTS.md)
for exact-head independent review, guarded merging and release policy.
[0.1.0-alpha.1](CHANGELOG.md) is an unreleased development version.
