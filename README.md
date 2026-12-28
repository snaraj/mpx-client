# MPX Client

Play a WAV file on this device without an account or server. The browser
player keeps a temporary queue. The native apps can save their own copies.
This is [development software](CHANGELOG.md). For an indexed library, see
[MPX](https://github.com/snaraj/mpx).

<a href="https://github.com/snaraj/mpx/blob/main/docs/icon.md"><picture><source media="(prefers-color-scheme: dark)" srcset="https://github.com/snaraj/mpx/raw/main/docs/icon/wizard-night.gif"><img src="https://github.com/snaraj/mpx/raw/main/docs/icon/wizard-day.gif" width="128" height="128" alt="The MPX wizard with musical notes drifting from his pipe."></picture></a>

## Try it

1. Open `browser/index.html` from the checkout in a desktop browser with
   JavaScript enabled. Keep the other files in that directory.
2. Select **Choose WAV files** and pick an uncompressed PCM WAV stored
   locally. A cloud file provider may download a file on selection.
3. Press **Play** beside a track. Use **+** to queue another, then open
   **Queue** to change the order.

Reloading clears the selection and queue. The files stay untouched.
If playback fails, check the [browser limits](browser/README.md#boundaries)
and try a short, uncompressed file.

### Command line

On an Apple Silicon Mac with stable Rust 1.90+, Cargo and native
development tools, replace `Selected.wav` with your file's path.
The last command plays through the current output.

```sh
cargo build --offline --locked --release
target/release/mpx discover
target/release/mpx snapshot --fixture
target/release/mpx play --local "Selected.wav"
```

Use mono or stereo signed PCM, 16 or 24 bits, at 8–192 kHz.
The [reader](docs/renderer.md) rejects WAVE extensible. A successful
drain means the host queue finished. The OS may mix or resample audio.

`discover` lists commands and side effects. The fixture simulates two
libraries with matching names on different servers. Add
`--no-default-features` to the build for a controller without audio output.
Exit codes are 0 for success, 2 for invalid arguments, 3 for a missing
output adapter and 4 for a file, format or playback failure.

## Compatibility and ownership

- **Mac and iPhone** — [Save WAV offline](docs/apple.md#run-on-a-mac)
  imports a private copy. Standard builds accept WAV. FLAC requires an
  optional private decoder. The first native store holds 500 recordings.
- **Android** — [Save WAV](android/README.md) imports one local PCM16
  file at a time. Playback is foreground only. Keep the originals.
  The development build has no library deletion control.
- **Other Rust hosts** — use the headless profile. System output is
  unqualified. iPad support remains planned.

The client manages local playback and storage. MPX controls connected
sessions and access. Standard Apple builds show **No server configured**.
[Private test sessions](docs/apple.md#connect-to-a-library) allow
foreground browsing and streaming with approval. They cannot save
a permanent copy or edit the server queue.

[Protocol evidence](docs/contract.md) covers 55 alpha.6 exchanges,
50 development listener exchanges and 25 alpha.7 playlist observations.
These are offline fixtures. [Device acceptance](https://github.com/snaraj/mpx-client/issues/1)
is separate. Server code remains with its owner. The projects share
versioned fixtures without a general source reuse grant.

## Reporting problems

[File an issue](https://github.com/snaraj/mpx-client/issues/new) with the
version, steps and expected result. Use synthetic files. Omit personal
media, credentials, paths, logs with identifiers and device details.
[Report security concerns privately](https://github.com/snaraj/mpx-client/security/advisories/new).

## Verify

[Shelf measurements](docs/search.md#host-measurements) isolate filtering
from rendering and playback. The million-row synthetic workload measures
search performance independently of the import limit.

Use Python 3.11+, Make, Git, Rustfmt and Clippy. Run `make check` for silent checks. Full verification requires a clean
commit on Apple Silicon, Swift 6, Xcode with the iOS SDK, both Apple
mobile Rust targets and working audio output. **`make verify` plays two
quiet synthetic signals.** It builds unsigned apps. Signing, simulator
runs and physical playback need [separate checks](docs/device-testing.md).
App builds, Swift checks and sound tests run side by side while processors
are idle, and one at a time on a busy Mac or with `MPX_CHECK_JOBS=1`.

After a merge on the fetched `origin/main`, the gate skips a tree that already
passed as the merged branch commit with the same tools and settings. Branch
commits and test merges of open pull requests always run in full. Use
`MPX_FRESH=1 make verify` to repeat it. The local receipt is not proof for
anyone else, so report the original run and its commit.

The [verification script](scripts/check.py) checks source, arm64 builds,
playback, package manifests and protocol fixtures. See the
[contribution requirements](AGENTS.md) for scanning and review.
