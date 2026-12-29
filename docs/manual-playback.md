# Measure manual playback

A successful **Next** selects the following queue occurrence and outputs
the right recording. Starting the clock when the previous recording began
includes intentional playback. Starting it when the new recording was
selected loses input handling. For a manual trial start at the command.
Retain automatic advance as a separate continuity test.

## Offline browser trial

From this checkout with the [existing development browser](../browser/README.md)
available, run

```sh
node docs/playback-trial.cjs
```

This opens only the local player in offline Chromium. It generates two
six-second mono 48 kHz PCM16 WAVs, queues A, B, A and triggers the real
controls in a fresh page for each of 12 trials. No microphone, server, real
library or user interaction is involved. A single mixed Web Audio tap
receives the signals and writes zeros to its output. Chromium is also
muted. Allow exclusive use of an idle test output during the check.

Keep the JSON lines with the tested commit and command. `trialSHA256`
identifies the measurement script only. Time is in ms
relative to the scripted control action on the page's monotonic clock.
`input` is the page timestamp. `handler` ends on return from dispatch.
`selected` samples the point where the new media object is opened.
`playCall` marks the browser play call. These fields appear only where
applicable. `first` ends at the first matching block delivered to the
script, `confirmed` after a second block and the state check. Do not
compare timestamps from different pages directly.

- Play A, pause to silence, resume A and seek to 3 s. The level of A
  changes after 2 s to distinguish the two regions. A region match alone
  cannot establish sample-accurate seeking.
- Press Next to B and Next to the second A. Check object identity, selected
  occurrence, signal and playing state. Keep only the unmodified cases in
  ordinary playback summaries. Delay one browser play call by 100 ms,
  reversing the order each trial. The median paired difference must be
  70–130 ms. This checks the clock. It sets no product speed target.
- Interrupt the repeated A by pausing the media element outside the
  controls. Check that the player observes the event and falls silent.
  Resume from the controls. This tests a browser interruption only.
- For Next, `firstMatchFrame` and `lastOldFrame` are zero-based offsets
  within the blocks received since dispatch. `leadingSilenceFrames`
  counts silent frames before the new signal, starting after the last
  old frame if present. With no old frame observed this covers only
  the captured interval. Do not add that interval to callback time.
- A block is 1,024 frames (21.33 ms). Require at least 128 correct samples
  or a full silent block for Pause. Transitional old samples are allowed
  before the new signal. Preserve errors, mixed or unexpected samples,
  partial trials and the 2.5 s deadline separately from successful times.

This is a digital browser test. The tap changes the output path. It cannot
time a physical tap, final mix, speaker or the end of sound at a listener.

## Silent Apple adapter trial

On an eligible idle test Mac with the [build tools](../README.md) installed,
run from the repository root

```sh
apple/build test --manual-next
```

The [short device runner](device-testing.md#short-run) also runs this
check in a separate temporary library. Both select the first silent
16-bit entry, send two manual Next commands through the player, and check
the 24-bit entry and the repeated 16-bit entry. A natural end, stale
occurrence, wrong copy, wrong callback sequence or missing advancing output
clock invalidates the trial. Keep the three rows together.

The positive cursor must be observed in less than three seconds.
The command is the time origin. The output request can occur before the
handler returns. `request_us`, `handler_us`, `started_us` and
`cursor_seen_us` are independent elapsed microseconds. The last field
samples the adapter cursor at roughly 2 ms intervals, subject to scheduling.
The source rate differs between the Mac and device fixtures. The signals
are silent. Neither the callback nor the cursor identifies sound at a
physical output. Do not run any output trial during other playback.

## Independent physical check

For a common input pair on a dedicated test system, use Node alone to
write the browser fixtures into a **new** directory. This command plays
nothing.

```sh
node docs/playback-trial.cjs --fixtures manual-wav
```

Use only the generated files on an isolated test player. The low-level
alternating calibration signals are audible. Keep the current output level
and mute state. Stop on an occupied or changing route. Record failures
without retrying over them. Never capture another application's output.

1. Record the exact build, OS, hardware class, output and buffer settings,
   queue size, startup or warm state and local or connected source. Use
   the same files in the same order. The Windows single-file player has
   no queue Next. Mark it unsupported. Preserve browser and native results
   separately. Use a test-only library on Android and Apple. For the
   [Android trial](../android/README.md#check-the-android-navigation-on-a-test-device),
   queue A, B, A, start the first occurrence and use **Next** before natural
   completion. The full player shows the queue position. Android MediaPlayer
   start and displayed position do not establish a decoded frame or output.
2. Capture an input reference and the isolated physical output on the
   same independent clock. Measure reference skew and recorder latency
   with a known transition first. If either channel is missing, report
   the last verified internal boundary only. Do not substitute the first
   byte, play promise, output submission, cursor or a screen refresh.
3. For Play and Resume identify the first correct signal. For Pause find
   the start of sustained silence. For Seek record the first sample of the
   target region and verify the position. For each manual Next identify
   the last old sample and first new one. A, B and the later region of A
   have absolute PCM levels 128, 256 and 384 before mixing. Calibrate the
   route's gain and use the selected occurrence as a second check.
4. Save one private row per attempt with an ordinal, action, expected and
   observed occurrence, cache class, input time, available selection,
   decode, enqueue, callback and external times, uncertainty, gap,
   retries, failure and available CPU, memory and energy observations.
   Record missing values explicitly. Keep raw capture and identifiers
   outside the repository.
5. Repeat with a constrained source and a deliberate interruption on an
   isolated authorized route. Count dropped or stale output and check
   resumption separately. Restore the initial test state between runs.
   Report attempts, failures, median and range per condition. Reserve
   high percentiles for sufficiently large independent samples. Repeat
   on a second run before setting a regression budget. Compare only
   matched endpoints, device classes and workloads.
