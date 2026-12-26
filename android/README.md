# MPX local player for Android

Open **Save WAV** and choose a local PCM16 WAV in the system document picker.
The app imports one regular document per selection into its own storage.
Each import gets a distinct copy. Keep the originals. The local library and
session are excluded from backup. This build has no library deletion UI.

Use the search field to filter by title, artist or album. Tap a row for
details. **Queue** adds an entry. **Play** beside a title adds and starts it.
In Queue, tap the recording to start that entry from the beginning. Use
**Up**, **Down** or **Remove** for individual entries. The selected entry
cannot be removed. These actions leave the saved recording alone.

Use the player's **Play** to resume a selection. Leaving the foreground,
audio focus loss or a noisy-route notification pauses playback. Returning
does not start it. A saved selection reopens paused at the most recent
successful checkpoint. Changes to the queue, pause, seek and periodic
playback updates schedule asynchronous saves. A failed save leaves the
last successfully written state as the recovery point. The interface
does not save the current tab or filter.

## Offline build

Use a local JDK 21, Android SDK Platform 35 and Build Tools 35.0.0. Set
`JAVA_HOME` and `ANDROID_HOME` to the installed tools. Use Python 3.11+
and stable Rust for the portable checks. From the repository root, choose
an existing private build directory outside the checkout and run

```sh
python3 -IB android/check.py
python3 -IB android/build.py "$PRIVATE/MPX-unsigned.apk"
python3 -IB android/tests/fixtures.py "$PRIVATE/silent-input"
```

Both output names must be new. The build invokes javac, D8, aapt2
and zipalign locally. No dependency download, installation, signing or
device operation is part of these commands. Android requires signing
before installation. Keep any development signature, local package,
screenshots, raw logs and test device details private.

The manifest declares a single launcher activity and requests no permissions.
There is no network, playback service, automatic media scan, permanent URI
grant or operator connection. The picker requests local documents. External
providers operate independently. Choose a local file on the test device.

## Supported subset

- Android 8.0 (API 26) minimum, targeting API 35. Use mono or stereo
  uncompressed signed PCM16 at 8–192 kHz in a RIFF/WAVE file with the
  standard 16-byte format chunk first. Android must recognize raw audio
  and supply a valid duration. Actual playback support varies by output.
- At most 500 recordings and 500 queue entries, 512 MiB per file, 2 GiB
  of local WAVs in total. Interrupted, unreferenced copies consume space.
  A missing or modified-length saved file prevents restoration.
- MediaExtractor probes a private file descriptor. MediaPlayer owns
  playback and seeking. Platform display tags take precedence. For
  missing tags MPX accepts a single LIST/INFO between fmt and final data,
  up to 64 KiB, with unambiguous printable ASCII INAM, IART and IPRD
  fields up to 120 characters each. Other layouts can show the provider's
  file name or a generic title. The little prints are drawn per local copy.
- The app uses native Android views and Java collections for the local
  screen state. It does not load the Apple native bridge or Rust audio
  decoder. Android search uses locale-independent lowercase substring
  matching. No equivalent Unicode collation, background playback, streaming,
  remote control, bit-perfect output or device performance is claimed.

## Checks

The portable check compares each local mutation, selected occurrence,
order and track reference with the actual Rust queue over 6,000 steps.
It also checks delayed activation after pause, repeated-entry restoration,
invalid and truncated sessions,
search, bounded file copying, refusal of replacement, PCM16 eligibility
and malformed display tags. It does not invoke Android media or UI APIs.

For a separate manual check, use a fresh disposable app and the three
generated files only. Import all three through **Save WAV**. Their names
deliberately differ from the embedded titles. Check Still Water, Quiet
Roads and Last Light at 11, 12 and 13 seconds. Filter for the Inlet album
and then Quiet Roads. Inspect stereo 44.1 kHz details. Queue the same
recording twice. Play, pause, seek, move the selected entry to second and
relaunch. Check both the selected row and paused time. Start the first row
and observe advancement to the second and the end. Report display progress
separately from audio heard on a physical output.
