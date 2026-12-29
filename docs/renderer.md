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

## Windows player

Double-click `mpx-player.exe` and choose one local PCM WAV. Or drag a WAV
onto the executable in Explorer. Playback starts on selection. Choose
**Stop playback**, close the window or press Escape to stop. Cancelling
the picker exits without opening the output. The player exits at the
end of the recording. It never imports the file or changes system volume.

This development build accepts one file at a time. Folder drops, a
persistent queue and connected libraries are outside this entry point.
Use a regular file on a local drive. The reader rejects network shares,
alternate streams, reparse points, offline placeholders and paths with
more than 128 parent folders. The system picker can still display cloud
or network locations. Keep normal Windows protections enabled.

For development on Windows, build the GUI and CLI from trusted local
source with Rust 1.90+ and a native linker.

```powershell
cargo build --release --offline --locked --bins --features windows-player
```

Only `target\release\mpx-player.exe` is needed for the GUI. The companion
`mpx.exe play --local "Selected.wav"` uses the same reader and output.
The separate CLI retains discovery with no arguments and has no audio
adapter when built with `--no-default-features`.

WinMM chooses the output. The producer submits up to three 4,096-frame
blocks (72 KiB of sample storage at stereo 24-bit) and waits up to five
seconds per block return. A rejected format or failed drain returns an
error. The CLI reports frames only after every block has returned and
the device closes. Stopping resets queued buffers. A file or driver
operation already in progress can delay shutdown.

## One playback report

With the renderer enabled, request diagnostics for one local WAV on Mac
or Windows. The command plays audio. Use a quiet test window and a
synthetic file. On Windows supply the full local drive path.

```sh
target/release/mpx play --local "Selected.wav" --diagnostics
```

```powershell
.\target\release\mpx.exe play --local "C:\Samples\Selected.wav" --diagnostics
```

The command prints a [JSON Lines snapshot](apple.md#playback-diagnostics)
after playback or a failure. It exits with code 4 on playback failure
and 5 if it cannot write the report. Without the flag the original
single-object output is unchanged. Review the report before sending it
to another person or an AI. It contains relative times and fixed stages.

To view the same evidence in a dialog after the Windows GUI player
stops, pass the flag **before** the path.

```powershell
.\target\release\mpx-player.exe --diagnostics "C:\Samples\Selected.wav"
```

“input.open” checks file access. “wave.validate” checks the PCM container.
“output.open” is device acceptance. “output.first_buffer” means the host
accepted a block. “output.drain” requires successful queue completion,
including a successful close on Windows. Cancellation is a separate
result. None of these stages measures a signal at the speaker.

## Reproduction

Run the silent checks on any supported Rust host with
`cargo test --locked --offline --test renderer`. They exercise malformed
headers, partial I/O, padding and 4,000 seeks across four formats.

Run `cargo test --locked --offline --lib wave_out` for silent path and
simulated queue checks. With the `x86_64-pc-windows-gnu` Rust target and
MinGW-w64 tools installed, `python3 -IB windows/check.py` cross-builds
the player twice, compares digests and checks GUI, CLI and controller
imports without launching them. These checks provide no device evidence.

On macOS or Windows with working output, the following explicit smoke test
plays two short bursts of synthetic noise below −60 dBFS. The first tests
a partial final buffer and the second exercises buffer reuse. No system
volume or routing changes are requested.

```sh
cargo test --locked --offline --test renderer -- --ignored --exact host_drain
```

Require one passing test. A filtered or missing host test supplies no evidence.
On Windows also exercise Explorer drop, the picker, Cancel, Stop and a
missing or unsupported file. Compare the source hash before and after.
Record the output endpoint and match the synthetic signal in local loopback.
Keep physical audibility, setup time and a signed distribution separate.

## Receiving PCM from a decoder

`frame_sink::FrameSink` is a synchronous Rust `Write` adapter for a decoder
worker. It is available with the renderer feature. It does not change which
files the player can open. The proposed [shared decoder](https://github.com/snaraj/mpx/issues/77)
still needs reviewed terms, a pinned source and independent replay of the
same sample vectors before integration.

1. Validate the discovered sample rate, channel layout and output support
   before decoding. This adapter preserves channel order and signed,
   interleaved little-endian words. It accepts one to eight channels of
   16, 20, 24 or 32 bits. For 20 bits, sign extend into three bytes with
   the sample right aligned. Reject unsupported formats before playback.
2. Supply a fresh `Cancel` and a whole-frame consumer for each stream.
   Use `None` for unknown length. A known total must be positive. The client
   caps either case at 2³⁶ − 1 frames. Supply the decoder with `&mut sink`
   and use `write_all` for every fragment. A flush inside a frame fails.
3. Consume each borrowed block synchronously, up to 16 KiB. Return success
   only after accepting the entire block. `Interrupted` permits retry only
   when nothing was consumed. A stall backpressures the worker. There is
   no producer task, queue or allocation per write in the adapter. Partial
   frames share a single 32-byte array. This excludes the caller's storage,
   the cancellation flag's shared allocation and device buffers.
4. Cancellation stops further writes. An in-flight callback can still
   accept its block. Wake blocked I/O separately, check the generation at
   output and discard queued samples on cancellation or failure. For
   asynchronous output, copy into a bounded pool before returning. Never
   keep a borrowed pointer or block the audio callback.
5. Call `sink.finish(decoder_result)` at EOF. A decoder error can follow an
   accepted prefix. Only complete, nonempty output with a matching known
   total (when supplied) produces a final frame count. This count measures
   delivery to the consumer. Device drain requires a separate observation.

Run `cargo test --locked --offline --test frame_sink` for fragmentation,
count, cancellation and error tests. Compare direct handoff with an extra
reused 16 KiB staging buffer using
`cargo run --release --offline --locked --example frame_sink`. Append
`-- --raw` for per-batch nanoseconds. The first measurement averages 128
fresh sinks per batch. The steady measurement averages 1,024 writes on a
primed sink. Each path uses the same hot input and minimal consumer. Report
these as call overhead and logical throughput. They exclude decoding,
device output, allocation at construction and time to audible playback.

### Decoding a prepared stream

For a connected decoder worker, `stream::DecodeSession` ties the
[sequential input](contract.md#sequential-decoder-input) and the PCM
consumer to a single grant. The host supplies the channel and decoder.
This interface adds no codec, endpoint or change to the WAV player.

1. Call `DecodeSession::new` with one prepared copy, its authorized channel,
   expected media format and a conservative absolute deadline. Keep the
   returned retirement handle. Wire disconnect, suspension, source changes,
   cancellation and revocation to `retire()`. Wake blocked I/O separately.
2. Call `run` once with the expected channels, sample depth and optional
   frame total. The decoder receives a nonseekable input and a PCM writer.
   Verify actual format and rate before writing, propagate errors, parse
   through EOF and return the number of frames per channel. The adapter
   checks that the decoder read the prepared length. Bytes still held in
   the range reader do not count. The decoder itself must validate any
   bytes it read ahead.
3. A block can reach the consumer only after input starts and the source,
   deadline and retirement checks pass. The consumer runs without a grant
   lock. A block already admitted can finish during cancellation. Check
   the active generation again before scheduling audio. The retirement
   handle's `check()` reads the local flag and deadline only.
4. Successful completion requires complete input delivery, whole PCM frames,
   matching counts and a final source and grant check. Keep the returned
   `PendingDrain` until hardware finishes. Its `check()` rechecks the source
   and local grant and returns the number of frames delivered to the
   consumer. Call it on the worker, outside the audio callback. Drop it
   after the final drain to retire the generation. Discard queued audio
   on any error or retirement. A fresh attempt needs a fresh channel.

Run `cargo test --locked --offline --lib --test decoder_reads` and
`cargo run --release --locked --offline --example decoder_reads -- --delivery`.
The second command compares direct range reads and a standalone sink with
the guarded session over the same 256 KiB synthetic WAV. It copies PCM in
32 KiB batches after a fixed 44-byte header. For each input fragment and
output block size there is one warm-up pair and 40 alternating pairs.
Each row gives times in nanoseconds from setup through the first consumer
copy and through completion. Two ranges arrive before that first copy.
The comparison retains test output for a subsequent byte check. These
times exclude networking, codec work, rendering and physical playback.
