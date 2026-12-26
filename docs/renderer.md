# Local audio

With the default `renderer` feature, `Wave::open` accepts a seekable RIFF/WAVE
source. It recognizes signed integer PCM with a 16-byte format chunk, one or
two channels, 16 or 24 bits per sample and 8,000–192,000 Hz. It requires exact
container length, alignment and padding, a single nonempty data chunk and at
most 256 chunks. Other formats, including WAVE extensible, remain unsupported.
The reader checks byte rates and frame boundaries before exposing samples.
It skips metadata via seeks. It does not load the entire track.

`Wave::read_frames` writes complete interleaved little-endian frames to
caller-owned storage. A successful zero count means end of track. Discard
output on error and use `seek_frame` to recover. A frame index identifies all
channels at one point in time. This API performs no conversion or gain change.

On macOS, `play` reads a regular file on the calling thread. The producer
prefills up to three 4,096-frame AudioToolbox buffers. A fourth buffer holds
the next read. This bounds sample storage to 96 KiB at stereo 24-bit, excluding
OS allocations. The callback only releases an atomic flag. The producer waits
up to five seconds per buffer return and for the final drain. It reports the
source frame count after all buffers return and the host queue stops.

The system can mix or resample output. The count verifies host queue
completion. It cannot establish audible onset, absence of underruns, physical
DAC format, bit-exact hardware output or behavior through a route change.
This blocking CLI adapter has no transport controls. Build with
`--no-default-features` to omit the renderer.

## Reproduction

Run the silent checks on any supported Rust host with
`cargo test --locked --offline --test renderer`. They exercise malformed
headers, partial I/O, padding and 4,000 seeks across four formats.

On macOS with a working default output, the following explicit smoke test
plays two short bursts of synthetic noise below −60 dBFS. The first tests
a partial final buffer and the second exercises buffer reuse. No system
volume or routing changes are requested.

```sh
cargo test --locked --offline --test renderer -- --ignored --exact host_drain
```

Require one passing test. A filtered or missing host test supplies no evidence.
