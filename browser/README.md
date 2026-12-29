# MPX Client for a local browser

Open **index.html** directly in a desktop browser with local JavaScript
enabled. Keep `player.css`, `local.js` and `view.js` in the same directory.
There is no build step or server. This view uses the browser's audio decoder.
The MPX server collection and its portable player remain separate.

1. Select **Choose WAV files** or drop files onto the page. Use WAV files
   already on this device. A cloud file provider may otherwise download them.
   After the first selection, use **Open WAV** to add more.
   Selecting files never starts playback.
2. Search titles, albums or artists. Open a track for details, then choose
   an album or artist to find related tracks. The Albums and Artists views
   group matching display names in selection order.
3. **Play** beside a track appends a new entry and starts it. **+** queues
   another entry without interrupting playback. Choose **Queue** to move an
   entry or restart it. Advance before removing the current entry.
4. Pause or resume in the bottom player. **Next** preserves a pause.
   Tab between controls, use arrow keys on the seek bar and press Escape
   to close details or Help.

## Diagnostics

Open **Help → Settings** and select **Developer mode · Off** to start.
Close the panel, press Play and return to the same page in Settings.
Review the most recent attempt or choose **Include earlier attempts**.
Use **Refresh report** to include new events. **Copy events** copies
the visible JSON Lines report. If clipboard access is unavailable, copy
the selected text. **Export JSON Lines** saves it as a local file.

The five-minute window starts when you turn on Developer mode.
The tab holds up to 128 events from new play attempts. Capture is off on a fresh page. Choose **Clear** to discard
the report while recording. Turning Developer mode off, leaving the page
or reaching the time limit clears the events. Copies you already made
may persist. Relative times can reveal activity. Reports omit filenames,
labels, audio, URLs and raw browser errors. A resolved Play request
cannot prove that sound reached a speaker.

## Boundaries

- This tab uses only the selected file references. Refreshing clears the
  selection and queue. The page has no persistence, server controls, grants
  or history. No changes are written to the selected files.
- Select at most 32 files per batch, 512 MiB per file and 2 GiB in one tab.
  Library and queue each hold at most 500 items. The reader accepts
  `.wav` or `.wave` with a RIFF/WAVE header and matching file length.
  Playback support depends on the browser. Start with uncompressed PCM.
  A browser may require another Play gesture after an automatic advance.
- Display labels use readable UTF-8 INAM, IART and IPRD fields in an INFO
  list within the first 64 KiB, up to 512 bytes per field. Fallback uses
  the filename, optionally `Artist - Album - Title.wav`. Covers are original
  geometric prints. This is a local view with browser queue entries. It
  makes no claim about the Rust decoder, continuous joins or output format.

## Reproducible checks

From the repository root, use Node.js 22 or newer for the optional tests.

```sh
node --check browser/local.js
node --check browser/view.js
node --test browser/test.cjs
```

Tests use generated silent WAVs and a media double. They cover bounded
tag reads, filtering, queue identity, delayed events, stale seeks and
10,000 seeded edits. They do not open a browser or an output device.

For a separate browser check, select two synthetic WAVs with shared album
and artist labels. Confirm that filtering and both related views find them.
Append the same track twice, play the second entry, pause, seek and move it
up. Verify the paused position follows the selection. Advance to the
second copy, check that it remains paused at zero, then explicitly resume.
Check a keyboard-only pass, an unsupported file, Help and dismissal, and a
refresh. Confirm the refreshed library is empty and the originals unchanged.

## Refresh the player image

On every interface change, run `node docs/local-player.cjs` from the
repository root with local Playwright and Chromium. It opens six silent
WAVs, plays **Folded Map**, queues **Cut Glass** and **Ebb Tide**, pauses
at one second and captures the player. It then queues a second copy,
moves the paused entry in both directions and removes the extra copy.
It checks focus, playback position and that unrelated rows stay in place.
Reloading must clear the queue.

Compare [the image](../docs/local-player.png) with the controls and
[playback steps](../README.md#play-a-local-file). Update both in the same
PR. Record the revision you checked. Keep older views with their original
versions. Run `node docs/local-player.cjs --check` with the same browser,
OS and fonts to compare without writing.
