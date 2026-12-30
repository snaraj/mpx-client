# MPX for Apple devices · local development

The native shell uses the Rust queue and PCM WAV reader through
[the C header](../include/mpx_client.h). The first target is an iPhone running
iOS 17 or later. A macOS 14+ host build exercises the same SwiftUI views,
storage, queue and output. The host build works entirely offline.

## Playback diagnostics

To diagnose a problem that starts during playback, turn on **Developer
mode** while the recording plays. The report starts at `play.in_progress`.
Look on that same attempt for later events such as an output failure or
interruption. Earlier events cannot be recovered. The marker alone does
not confirm that the engine started or that you could hear the recording.

If pressing Play produces silence, capture startup too.

1. Open **Settings** from Library or Queue. In a connected library,
   tap the wizard and choose **Settings**. Turn on **Developer mode**.
   The Diagnostics sheet opens and starts recording new events.
2. Close both sheets with **Done**. Press Play once. Return to **Settings →
   Diagnostics** and choose **Stop** to freeze the list. You can also read
   the list while recording. Selecting a track or resuming starts an attempt.
3. Choose **Latest**, a numbered attempt or **All**. The newest events
   appear first. Search for a stage such as “output” or choose **Failures
   only**. Read the earlier rows to see what succeeded before the failure.
4. Choose **Preview report**. Search and failure filters affect the view.
   The report includes the selected attempt or window in time order.
   Check it, then choose **Copy events** or **Export JSON Lines** to save
   a file. Share the snapshot with a person or a tool only if you choose.
   A clipboard can sync, and recipients can keep copies.
5. **Clear** discards events. While recording, the window stays empty
   until the next event, even if playback continues. **Stop** freezes the
   report. Switching off **Developer mode** clears and stops capture.
   Delete any saved copies separately.

The last five minutes can hold up to 512 records, including a short
lead-in to the first failure. Older entries expire even after Stop.
Recording stops automatically after 15 minutes. The stopped view clears
within five minutes. Quitting or a crash can erase all evidence. An
unfinished report alone cannot identify a crash. Nothing is uploaded.

An export starts with “capture.begin” and ends with “capture.end”.
Each UTF-8 line contains one version 1 JSON object. Sequence numbers
give the order. “ms” is elapsed time from the first selected event.
“op” identifies an attempt within that file. Zero marks report boundaries.
The footer reports lost events, expired rows and repeated events that
were combined across the session. An incomplete report may omit the cause.
The player includes no track titles, paths, server addresses, credentials,
queries, device names or audio. Even relative times can reveal activity.

| Stage | What the player observed |
| --- | --- |
| output.route | The output disconnected or became unavailable |
| catalog.changed or catalog.stale | The player saw a publication change or could no longer confirm a selection |
| selection.accepted | The connected player accepted a visible row for playback |
| selection.page | The selection waited for a page already loading |
| selection.revisit | The player checked an earlier page before requesting playback |
| stream.session | The listening session was unavailable. The reason may be unknown. |
| stream.prepare or stream.probe | Selection or format checks for the connected recording |
| range.first_fragment | The built-in transport took its first range fragment. “duration_ms” includes scheduling from request dispatch. See [one connected read](#time-one-connected-read) for optional detail. |
| decode.first_pcm | The decoder supplied samples |
| output.start | The engine started. The queue depth, when present, is in blocks. |
| queue.empty before drain | The main actor observed no scheduled blocks left before the end. A pending refill may explain the wait. |
| render.progress | The first block completion observed for this attempt in this recording window |
| output.drain | The final scheduled block completed. Speaker output needs separate confirmation. |

For a connected selection, follow one `op` from `selection.accepted`
to `play.requested` and then `output.start`. Use the difference in
`ms` between `pending` and `ok` for each page wait. These times start
when the player accepts the selection and include local scheduling.
They cannot prove network delay. If you choose again while a page
loads, the previous wait ends as `cancelled`. Only the latest choice
can continue. Starting or clearing capture partway through can leave
the start of a wait unknown.

If the library changes during a check, the session may close before
the catalog reports the change. Look for a later `catalog.changed` on
the same `op`. A lost session alone does not establish the cause.

If you cancel a page load or recheck, the report marks the current
stage as `cancelled`. You may see no `play.requested` for that choice.
Cancelling during preparation or the format probe marks both the stage
and the end of the playback attempt as `cancelled`. The connection
still ends. A damaged reply or unexpected disconnect can cause a failure.

## Share live events on a Mac

The native Mac app can send **new events only** to one local reader.
Capture and sharing start off. An app opened normally has no reader.
A person or AI tool can keep or forward what you give it. Choose a
trusted offline reader and synthetic media for a first trial.

1. Close any other instance of this Mac player. After building it, run
   the following in the checkout. The standard macOS `cat` program
   shows each JSON line in your terminal. Substitute your own trusted
   local reader for `/bin/cat` if it accepts JSON Lines on standard input.

   ```sh
   target/apple/MPX --diagnostics-fd=3 3>&1 >/dev/null | /bin/cat
   ```

2. In the running app, open **Settings → Developer mode**. Choose
   **Share live events…** and confirm **Share for 2 minutes**. You can
   start sharing during playback. The reader receives future events for
   all attempts, including those already underway. Your search and report
   filters do not limit sharing. The reader receives no earlier events.
3. Press **Play** and **Pause**. Look for `live.begin`, the playback
   stages and `play.paused`. **Stop sharing** closes the pipe and keeps
   your local report. **Stop**, **Clear**, switching off Developer mode
   and expiry also end sharing. To share again, start a fresh process.
   Revocation cannot erase data already sent or buffered in the pipe.

The shell gives the player a dedicated write end of an anonymous pipe.
The player accepts one decimal descriptor numbered 3 or higher. It
rejects regular files, terminals, sockets and named FIFOs. The reader
cannot issue commands through this channel. No listener, file, account,
server, network connection or automatic upload is required.

Each live line is at most 512 bytes. `seq` and `op` start fresh for this
reader, and `ms` starts at consent. The stream uses the same fixed event
and result codes as snapshots. Repeated events may be combined. The
writer admits at most 32 event writes per second of the grant. It skips
rows above that limit or when the pipe fills. It ends the grant before
mapping a 513th distinct attempt. Check `writer_dropped` and sequence
gaps. A missing `live.end` means the reader cannot establish the end of
the capture. A blocked or closed reader never holds up audio.

## Time one connected read

The built-in Apple listener can request timing on one authorized range.
First confirm with your operator that the selected or published MPX
listener supports [the timing extension](https://github.com/snaraj/mpx/issues/201)
and uses `--timing`. Older servers can end the session if they receive
this request. Standard offline builds have no listening grant.

1. Open the connected library. Turn on **Developer mode**. Choose
   **Diagnostics → Time next server read…**, then select
   **Confirm support and request once**.
2. Within two minutes, select a recording in that connected library.
   The first range request during the format probe adds only
   `"diagnostics_v1":true`. There is no new connection or retry. To
   change servers, confirm support again. Switching connections cancels
   any unused request. To withdraw permission, choose **Cancel server timing**,
   **Clear** or **Stop**, or switch off Developer mode. A request already
   dispatched may still reach the server.
3. Inspect `range.first_fragment` in the report. For a paired result,
   combine the following intervals from **one row**. All are integer
   microseconds. The interval before range dispatch, later buffering,
   decoding and output lie outside this measurement.

| Field | Meaning |
| --- | --- |
| `wait_us` | From client dispatch until the protocol reader took the first fragment |
| `server_us` | The server's reported handling interval before writing the successful reply |
| `client_us` | From accepting the first receive callback under the channel lock to the reader taking that fragment |
| `residual_us` | The remainder, including transit, server writes, queue scheduling and callback lock acquisition |

In **Preview report**, the JSON Lines for a timed read can include
two more local measurements. Use them on the same row as the wait.

- `handoff_us` measures entry to the first receive callback through
  acceptance under the channel lock. It includes local checking and
  scheduling. It is **part of** `residual_us` on a paired read. Subtract
  it once to narrow the unexplained time. The difference can include
  network transit, server writes and dispatch to the callback.
- `frame_tail_us` measures time **after** first pickup until the
  complete frame is ready for trailer processing. It includes copying,
  later fragments and local assembly. Add it to `wait_us` for elapsed
  time to that point. The row appears when the format probe finishes,
  so its report timestamp can be later still.

A missing measurement is unknown. The two local intervals require
no additional request and may be available without a server duration.

For example, a 48,250 µs wait with 45,210 µs on the server and 232 µs
between acceptance and reader pickup leaves 2,808 µs. If the handoff
took 2,000 µs, only 808 µs remain unexplained. A long remainder alone
cannot prove a network fault. The server's report is advisory. The
client never subtracts wall clocks or joins by personal identifiers.

Only a successfully validated probe can pair a reply with its request.
An ordinary reply yields `timing: absent`. A reported duration longer
than the time to callback entry yields `timing: inconsistent`. Neither provides
a residual. An untimed or failed probe can still show `duration_ms`.
Without a first fragment there is no measurement. These controls grant
no additional access to the server or the local library.

## Listener audio formats

The standard build accepts PCM WAV. An optional private build can also
play FLAC through the reviewed MPX decoder interface. Without that
decoder, the listener labels FLAC unsupported and requests no audio.
There is no automatic codec substitution or download. Both paths require
an independently authorized source. They do not import streamed media
into the local shelf.

The FLAC path accepts stereo at 8–192 kHz, with 16 or 24 valid bits, a
known positive frame count and at most 4,294,967,303 encoded bytes. It
checks each MPX1 reply. A separate metadata probe and ordinary small
sequential reads use a 32 KiB refill. A one-byte request can leave up to
32,767 bytes unused. When seeking at least one second into a file larger
than 64 KiB, the player uses 64 KiB refills while skipping to the requested
frame, including the repeated header. This can leave up to 65,535 bytes
unused. The player keeps that verified remainder and returns to the normal
refill size when it reaches the frame. A refill stops at the end of the
file. Fewer round trips can reduce the initial wait but may transfer more
data before the first sample.

The final PCM block waits for the complete source, valid frame checksums
and exact output count. A later failure can stop playback after an earlier
prefix has played. Transport authentication remains necessary for every
range. No STREAMINFO MD5 comparison is performed.

Seeking reopens the same immutable recording, decodes from the beginning
and discards earlier samples. This avoids using an unverified seek table.
Late seeks and repeated pauses can take longer and read much more data.
The producer waits for demand on a dedicated queue. It stages at most
100 ms in addition to four scheduled output blocks and the decoder's own
buffers. Stop or seek invalidates the previous attempt. End-of-input alone
cannot establish that the output device finished playing.

## Preview a local FLAC

In an Apple build with the optional decoder, pause the queue and let any
save finish. Choose **Preview FLAC** and select one local stereo FLAC file
up to 32 MiB. Wait for the duration to appear, then press **Play**.
Use the ten-second controls to move through the recording. **Close preview**
returns to the same paused queue entry and position. Leaving the app also
closes the preview. After an interruption, choose the file again.

The preview holds one snapshot of the encoded file in memory. Opening
checks its format and duration. Playback checks the audio frames as it
decodes, so a damaged recording can stop after a valid beginning. The
preview creates no saved copy or server approval. It does not update the
shelf. Standard builds keep the WAV picker only.

## Run on a Mac

Use current stable Rust and a Swift 6 Apple toolchain. From the repository root:

```sh
apple/build mac
target/apple/MPX
```

Choose **Save WAV offline** (⌘O). Select local, uncompressed PCM WAV files
with one or two channels, 16 or 24 bits and a sample rate from 8 to 192 kHz.
The app makes private copies and never writes the selected originals. Use
On My iPhone or a local Mac folder to avoid downloads by a cloud file provider.
This increment accepts 32 files per selection, 512 MiB per file, 500 files and
2 GiB of imported audio in total. Keep the originals. The working copies and
session are excluded from app backup.

Open **Help** in Library or Queue (⌘/ on a keyboard) for copy limits,
backup behavior and the difference between resuming and restarting an entry.
The help sheet scrolls independently. Select **Done** to return. With an
iPhone keyboard, press Command–period to dismiss the sheet. Opening help
leaves playback running if it was already active.

Search by title, album or artist. Tap a cover to inspect the source format and
related recordings. AudioToolbox supplies optional tags and ImageIO downsamples
embedded JPEG or PNG covers when available. Untagged copies get a locally drawn
print and the file's base name. An unavailable tag may be absent or unreadable.

For new copies, if the system supplies no cover, MPX checks for a single
`id3 ` or `ID3 ` chunk inside the WAVE file. It accepts a plain ID3v2.3 or
ID3v2.4 tag with up to 256 frames and one embedded front picture (APIC).
This fallback accepts noninterlaced 8-bit RGB or RGBA PNG with a single-byte
description terminator. MPX checks chunk boundaries and checksums, then validates the compressed
rows, filters and exact end before saving the thumbnail. Other encodings, animations and unsupported chunks
use the local illustration. The system artwork path still supports JPEG.
The tag and all non-audio data together must fit within 4 MiB.
MPX accepts images up to 4,096 pixels per side and stores a thumbnail up
to 384 pixels per side. Unsupported or ambiguous artwork keeps the local
illustration. MPX never follows a picture link or rescans existing copies.

In the details, choose **Rename this copy**. Enter a single line up to
512 UTF-8 bytes and choose **Apply title**. **Cancel** discards the draft.
Search and all queue entries for this copy use the new title. Other copies,
original files and embedded tags stay unchanged. The next successful
checkpoint saves the edit. If saving fails, the library reports the change
as in memory only. Free space and allow a new checkpoint before quitting.

To keep a queue while you try a different order, pause and open **Queue**.
Choose **Save Queue** and confirm. One queue fits on this device, with up
to 500 entries including repeats. A later save replaces it. If the cursor
is at the end, seek back before saving. **Restore Saved Queue** replaces
the working order and brings back the selected occurrence and frame.
Playback stays paused until you press **Play**. A queue saved before
selection reopens with no song selected.

Each operation reads every distinct queued WAV in 64 KiB blocks to verify
its length, format and SHA-256. A repeated entry costs one file check.
The saved queue references the private copies. Renaming a copy keeps the
queue usable. Removing or changing a referenced copy prevents restoration,
even if you import the same original again. In that case, the working
queue is preserved. If no queue was saved or the saved list needs a copy
that is no longer in the library, add songs if needed and choose **Save
Queue**. Review the replacement prompt. **Cancel** keeps the previous save.

The app alternates between two bounded records and atomically publishes a
small selector with the chosen record's digest. This checks consistency
within private app storage. A writer able to change both files could
replace the saved queue. Older builds ignore these files and can still
read a completed version 1 working session. Verify restoration after
reopening and keep original media backed up separately.

To remove one saved recording, pause playback and wait for changes to
finish saving. Open its details and choose **Remove this copy…**. Check
the title and the number of entries in the current queue. If your saved
queue includes this copy, you can’t restore that queue after removal,
even if the copy is absent from the current queue. **Cancel** keeps everything.
**Remove saved copy** permanently removes this private WAV, its local
artwork and all its current queue entries. Keep the original if you might want
to import it again. Other copies retain their own titles and positions.
Removing the selected copy clears playback without starting another song.

MPX saves the reduced session before removing the files. While cleanup
is pending, the session uses a temporary version 2 record that earlier
players cannot open. Reopen with this version to finish. If **Cleanup
incomplete** appears, check available storage and choose **Retry cleanup**.
MPX refuses to remove a changed file and holds further changes until
cleanup succeeds. Keep the app and its data intact if the message persists.
Finish cleanup before switching to an older build. Ordinary saved sessions
continue to use version 1. Recovery covers app interruption. It has not
been qualified against sudden power loss.

When AudioToolbox omits the album on import, MPX asks it for one WAVE
`LIST` payload of at most 64 KiB. A single `INFO` product name (`IPRD`)
can supply the album. This fallback accepts up to 120 printable ASCII
characters followed by a NUL. It skips ambiguous encodings, duplicate
lists, duplicate product names and malformed fields. Albums already
supplied by AudioToolbox keep their original handling, including Unicode.
The fallback never scans the audio data or changes existing saved copies.

**Play** adds an occurrence and plays it. Press **+** to append the same song
again without changing playback. Open **Queue** to select, move or remove
occurrences. To remove the current occurrence, advance first. Use the player
below the list to pause, resume (⌘Return), advance or seek. At accessibility
sizes the player scrolls above the list so that all controls stay reachable.

Rust reads bounded interleaved blocks and converts them to planar Float32.
A Swift actor supplies the native AVAudioEngine buffers. The player schedules up to four 100 ms
blocks at a time. It advances after the last playback completion, invalidates
late callbacks on cancellation and reports the system mixer's output rate and
channels separately from the source format. The OS may resample.

When starting a streamed WAV or seeking, the first range can fill up to
four blocks. Once playback starts with a full queue, the decoder can
request one more range while those blocks play. It holds that range in
memory and consumes it one block at a time. If the queue needs audio
before it fills again, an ordinary read requests one block.

For 44.1 kHz stereo PCM16 the extra range can cost 70,560 bytes on a
pause or skip. At 192 kHz stereo PCM24 a single block uses the full
115,200-byte limit. All reads stop at the end of the audio data. A
larger transfer can delay the first decoded block. The queue still
holds at most four scheduled buffers. Each needs a live grant. A seek
or withdrawal invalidates the old attempt and its unplayed bytes.

Gapless transitions, acoustic onset, external DAC output and underrun counts
are unqualified.

On iPhone, interruption, unplug or loss of a suitable output pauses the
selected occurrence even during preparation. An interruption ending, a
replacement route or a media-services reset never starts playback. Press
Play on the player with the paused title or use the system Play command
when the output is available again. A media-services loss or reset
discards the invalid audio graph and uses the last sampled position.

An exclusive file lock covers restoration and all saves in a library. A
second launch using the same folder reports that the library is busy. Exit
the first player before reopening. The lock releases automatically when
the writer exits. Leave the lock file in place.

The latest successful atomic checkpoint contains the selected occurrence's
index, playhead, ordering and local metadata. Reopening selects the same
occurrence paused. The app checkpoints controls, scene changes and roughly
every five seconds during playback. An abrupt kill can lose recent edits.
A damaged session is left untouched. Verified backups and recovery of
copies orphaned by a failed import remain open. Reverting to an older
player cannot recover a recording you removed.
Do not remove the app if it holds the only copy of anything.

## Connect to a library

Pause local playback and finish any pending edits. Choose **Connect**.
Standard builds show **No server configured**. Use **Back to library**
to return to the local player. Opening the screen sends nothing.

In an authorized private iPhone test build, select the displayed server.
**Remember server** is optional. Next time you open **Connect**, the
saved marker appears only if both the server name and its approval key
still match. MPX stores a fingerprint on this device. It cannot use that
marker to connect or approve a visit. If the configuration changes, the
old choice appears as unavailable. Use **Forget server** to remove the
choice offline, even without a configured server. This leaves server
access and your local queue unchanged.

Tap **Request approval**. If your saved choice still matches, you can
do this directly from its card. Keep the app open. It checks for a signed
reply automatically. Review the selected library and expiry before
choosing **Connect and browse**. Select a recording to start listening.
This session can read audio and browse one library. It cannot change the
server queue, edit metadata or download a permanent copy.

Keep MPX in the foreground. **Disconnect** in the wizard menu, leaving the app,
a change to the bound catalog, expiry or a failed connection ends this
visit. Reopen **Connect** for a new approval. The player never retries
the last command or resumes a different source. Your paused local queue
is still available. Persistent pairing and live mobile qualification
remain open.

## Read-only stream qualification

A host with an authorized [observer](contract.md#native-observer) can present
the separate listener shelf. Scroll to browse up to 66 batches of
32 recordings each. [Live search](#search-while-you-browse) can check
later batches when the connection supports it.
The wizard opens sorting, filter and connection controls. Choose a view at the
top of the library. If the names don’t all fit, tap the current view
name to see the other views. Choose
**Sort loaded tracks A–Z** to order the tracks you’ve loaded by title.
Equal titles keep their library order. Albums and artists appear in the
order of their first track in these results. Tap **Loaded tracks A–Z**
to clear sorting and any active filter.

Feed groups neighboring tracks with the same artist and album, keeping
playback in the order you see. Albums and Matrix
group matching tracks across all loaded results. Tap an album or artist
to see its tracks. To return to the same spot, use the back arrow above
the tracks. On iPhone you can also swipe inward from the starting edge
(left in a left-to-right layout, right in a right-to-left layout).
Reverse before releasing to stay in the detail view. This also works
inside a playlist. Tap **Forward** in the library to reopen that
detail in the same visit. Changing views, editing the search or
leaving the library clears the shortcut.

Choose **Library view** in the expanded player’s wizard menu to change
the view you’ll see when you minimize.

Albums and Matrix show empty sleeves while the library opens. Tracks
shows empty rows. An unavailable recording shows the format limitation
below its title. If the
host offers reconnection, tap **Connect** below the message to return
to your library. You can also find **Connect** in the wizard. A single-use
session still requires a new approval.

### Recognize the playing cover

When a supported host plays a FLAC with one usable embedded front cover,
look for it in **Now playing**, the mini player and the playing song’s
row. The cover also appears on the album or artist containing that
recording. Changing songs clears the previous image. Two releases with
the same title never share a cover based on that title alone.

Before playback, the restricted listener shows MPX illustrations.
It makes no extra media request for a picture. Only the selected
recording’s own metadata is eligible. Missing, ambiguous or damaged
images keep the illustration while the music plays. MPX discards the
picture on disconnect and never saves a copy.

The thumbnail uses a single JPEG or non-interlaced PNG in the first
2 MiB of complete FLAC metadata. The original must fit within 4,096
pixels per side and 4,194,304 pixels overall. MPX renders at most 512
pixels per side. Uncommon JPEG sampling layouts and unsupported PNG
variants keep the illustration.

### Separately approved previews

Look for **MPX illustration** on larger pictures drawn by the app.
The credit grows with accessibility text sizes to fit the picture.
The app leaves original cover artwork unmarked. When you open an album,
a small approved preview can sit inside a larger, softly shaded square.
The sharp image in the center shows the entire cover. In Artists the button
identifies the playing song’s embedded front while that cover is visible,
even when another song comes first in the list.

The standard listening connection cannot fetch unselected covers or credits.
An Apple host with a separate, active display visit can show approved previews
in the library, search results, playlists and player. Look below the release
for the original title and album when they differ from the displayed labels.
Disc and track numbers keep their original formatting. When separately
approved, the catalog number and medium appear alongside them. Look for
**Catalog** to distinguish copies with similar names and **Medium** for
the original format, such as vinyl. The year remains
visible if the date contains different information. Expand **Recording credits**
in the player to read the names in each role in source order. The album view
names the recording when several tracks share the screen. Different copies
of the same title can have different credits. Expiry or withdrawal removes that
visit’s previews and credits. An active recording can still supply its own
embedded cover.

When a visit includes original tags, open the album and expand **Original
details** below the recording you want. Tap a row with a play symbol to
play that track. Choose **Original details** to read without playing.

**From embedded tags** introduces values from the file. They may differ
from the names you use while browsing. Your browsing labels stay as you
set them. Read the performers, composer, arranger and version before the
longer original titles. **Catalog number** and **Medium** can help
distinguish similar releases. A repeated credit appears once for each
occurrence. Two spellings of the same field can hold different values.
The labels tell you which spelling supplied each one. Missing or
unapproved fields add no lines.

As you scroll through long credits, the recording name stays above them.
Tap that name to collapse the details and return to the recording.

If the display visit ends, the details disappear with its previews.
The standard listening connection alone has no **Original details** button.

The library keeps illustrations until a trusted host supplies a complete
approved page. If you allow only artwork, the display visit adds no labels
or credits. Pairing or playing a recording never grants a display visit.

A host can also approve one recording picture at a time. A recording
can then show a picture while its album keeps the MPX illustration.
The album needs separate approval of the complete edition and its
front cover. If the songs in the tile do not belong to that edition,
the app keeps the illustration. Each visit can end independently.

For an integration, call `ListenerPlayer.prepareDisplay(page:rows:)` with
1–16 visible recording IDs from one current page. This returns a local
request handle. Independently authenticate the display connection, device,
publication, catalog generation, one-time challenge, ordered scope and
deadline. Keep the complete decision and its row bindings outside the
response. Call `previews.commit` once on the main actor with that handle,
the approved identities and all the matching handoffs from the validating
worker. Recheck the same live decision in the supplied callback. Keep
network and decoder work off this actor. Call `previews.retire` with the
original handle on denial, loss or withdrawal, and cancel the transport.
Changing pages or stopping the player invalidates any affected request.
The standard listening connection supplies none of these permissions.

A grouped album can show another track’s cover only if the publisher verifies
the exact release and separately approves that complete group in one visit.
A title match, a partial group or conflicting images cannot supply it. Track
thumbnails and credits always refer to their own recording.

When the same artist has multiple editions with the same album name,
one tile can show their covers side by side. Each edition needs its own
complete approval in the same page. The first song from each edition
determines picture order. Tap the tile to open the same list of songs.
The heading above the release details names the song they describe.
An incomplete match keeps the illustration. A playing song can still
show its own embedded picture.

For page approvals of albums with more than 16 recordings, identify every
member of the edition in one catalog, even if only one track supplies
the cover. The client checks the complete set across loaded pages, up to
4,096 recordings. Sorting songs differently keeps the album cover. Losing
one of those pages removes it. This approval leaves the limit of 16
individual previews per visit unchanged.

See [original field approval](contract.md#original-recording-fields-on-apple-platforms)
for the separate recording and album handoffs.

### Search while you browse

Tap the magnifying glass and start typing. Results update after each edit.
If a new search needs a moment, dim rows stand in for results. They
cannot start playback. Long searches can wrap onto three lines. Tap
anywhere in the field to edit the same query after you minimize the
player.
When more pages arrive, you can still tap **Search on server** to
submit the same words. MPX waits for the current request to finish.
Tap a suggested title, artist or album to complete the search. Short
lists skip suggestions that repeat the titles below. At larger text
sizes, short suggestions can share a line. Longer suggestions can
wrap or stack. Tap a recording to play it. **×** clears the search
and returns to browsing without stopping playback. Ordinary text ignores
case and accents. Punctuation in names such as **A+B** is literal.

Tap `.*` to use a regular expression. For example, `^blue` matches
labels starting with “blue” and `rain|river` matches either word. The
button lights up in pattern mode. Tap it again for plain text. An
unfinished pattern shows a hint. **Use plain text** keeps the characters
you typed and treats them literally. The app checks each title, artist and
album separately. It supports `.`, `^`, `$`, `|`, groups, ranges such as
`[a-z]`, negated classes, `?`, `*`, `+`, `\d`, `\s`, `\w` and escaped
punctuation. Use up to 256 characters on one line, 128 pattern positions
and 16 levels of grouping.

**Matches so far** counts results in the batches already checked.
Keep the search open. After you pause typing, MPX checks more batches
automatically, even when the first matches fill the screen. You can tap
a recording while it checks. During playback it searches only the music
already loaded. If the visit reaches a limit, the count covers only the
music checked so far.

Your edits and patterns stay on this device. **Done** closes the keyboard.
Before playback, you can tap **Search on server** beside the count in
plain text mode. This sends the words to the connected library. The
server looks for the start of each word across its searchable fields.
For example, “night iris” can match a song called “Nightfall” by Iris.
Start editing again to search across the library on your device. MPX can request the first unfiltered batch again. Editing a
queued request cancels it. Pasting text with line breaks keeps the search
on this device.

Tap a title to listen. If the recording came from an earlier batch, MPX
rechecks that batch with the server first. For older matches it may
have to check every earlier batch again. A general observer can restart a
changed search once. In a listening visit, a changed catalog ends the visit.

### Listen and return

Use the slider to seek. On tracks longer than ten seconds, ten-second
jumps appear when the player has no previous and next track controls.
Use **Minimize player** to see this visit’s results. Your query stays
in the field. Tap it to bring back the keyboard. Tap the mini player’s
title to reopen **Now playing**. On iPhone, drag the **Now playing**
heading down to minimize or the mini player’s title up to expand.
Move back to or past the starting point and lift your finger to cancel.
Finish the drag before tapping another control.
Scroll over the artwork. Dragging the title and using Back or Forward
leave the current song and playback state alone.

During playback, search filters loaded titles, albums and artists on
this device. Selecting an earlier title keeps later results in view.
A single-use approval allows one selection. Use the wizard to disconnect and return to local music.

If the host supports changing tracks during a visit, tap another title
or use **Previous track** and **Next track** in the player. These controls
follow the current group or filtered results and skip unsupported tracks.
In the original order, **Next track** can also fetch more results. While
MPX checks a change, the controls stay in place and show the last track.
Tap the square **Stop and browse** button in the mini player to end
playback in this visit.

### Make a playlist for this visit

1. Open **Playlists**. If you see search results, tap **×** (Clear search)
   to see your lists.
2. Tap **New playlist**, enter a name and tap **Create**. In the picker,
   tap each song in order. Each tap adds one copy. The count shows how
   often the song appears. **Undo** removes the latest addition.
3. Tap **Done** to return to the list. To add more, tap **Add tracks**.
   You can also press and hold a playable track and choose **Add to playlist**,
   or use the add button in the player.

Tap a numbered row to play that occurrence. On hosts that allow track
changes, the player follows the list in order, skips unavailable entries
and stops at the end. Sorting the library leaves the list in place.

To rename the list or change its order, tap **Edit**. Tap **…** beside an
entry for **Move up**, **Move down** or **Remove**. Tap **Done** to save.
To delete the whole list, tap **Edit → Delete playlist**. Confirming
deletes it immediately.

Lists stay in memory for this visit. Leaving the library, losing access
or replacing the catalog clears them. They never sync to the server.
If a track falls outside the loaded results, return to Tracks to find it
or load more results when available.

Closing the shelf or losing access retires this foreground session. The
local library and queue stay separate. The standard launch still opens the
offline shelf. Neither the observer test adapter nor a server address is
bundled into the app.

Run `sh scripts/apple-pcm.sh --raw` on a Mac to compare the original
Swift scalar loop with the Rust conversion through its C interface.
Each format gets four warmup pairs and 60 paired measurements with
alternating order. Every output plane is checked bit for bit. The benchmark
excludes network, UI, buffer allocation and output device latency.

Run `cargo run --offline --locked --example refill` for a deterministic
comparison of earlier range policies. The model predates WAV read-ahead
and assumes a constant 100 Mbit/s
payload link with a delay per request. It reports time from prepared
detail to a full startup queue, gaps and the upper bound on discarded
audio if paused at 550 ms, including an outstanding request. It assumes
instant recovery after a missed deadline. The player stops on starvation.
The prospective paired read policy is a model only.

## Build the iPhone target

Full Xcode, an installed iOS platform and the corresponding Rust standard
libraries are required. Select Xcode for this shell using `DEVELOPER_DIR` if
necessary. On Apple silicon:

```sh
rustup target add aarch64-apple-ios-sim aarch64-apple-ios
apple/build simulator
apple/build device
```

These build Rust first, then compile the selected Xcode target **unsigned**.
The shared project links the matching archive under `target/` and contains
no network fetch phase. Rebuild the relevant archive after Rust changes.

The app icon is `apple/MPX.icon`. Open it in Icon Composer to see all six
Home Screen looks. Its layers are flat shapes. The system adds light,
shadow and glass, so keep painted highlights out of them. His colors,
sources and origin are on [the wizard's page](https://github.com/snaraj/mpx/blob/main/docs/icon.md) in MPX.

**Settings** offers five more icons: Night, Silver, Graphite, Amethyst and
Ultraviolet. Each has its own `.icon` folder with the same shapes in other
colors. `icon.json` names every layer for dark icons too. Without that the
system darkens white by itself, and the moustache turns black. The system
keeps the choice and needs no permission. Each icon adds about 3.3 MB to the
app, because Xcode also stores finished pictures.

The icon in use also stands beside the name at the top of the app. The Mac
build has the same choice and shows it in the Dock while it is open. It is a
bare program without an icon of its own, so it draws one at every start and
keeps the choice in its preferences.

`AppIcon.swift` draws the pictures in the app from the same letters and
colors. `make verify` fails when names or colors differ between that file, the
folders, the project, the browser player and the Android app. Letters, colors
and folders come from MPX's own sources, so ask for new ones there.

For a local device installation, open `apple/MPX.xcodeproj` in Xcode. The
owner controls account sign-in, development team selection, trust and
Developer Mode. Use a free local development team where supported. Set a
unique local bundle identifier and keep it and all team settings out of Git.
Select the authorized phone and run the MPX scheme. Inspect the actual
development profile's expiration in Xcode. Before expiry, rebuild and install
over the app using the same team and bundle identifier. If the profile
expires, renew the local profile and reinstall over the existing app before
considering any removal. No reset or paid membership is part of this test.
A development installation does not qualify a distribution package.

## Verification

```sh
apple/build test
apple/build test --preview
target/apple/native-test --output
```

For a reproducible silent comparison, run the following from the
checkout after `apple/build test --build`. Repeat in reverse order and
keep runs separate from other benchmarks.

```sh
for mode in off local live blocked
do
    target/apple/native-test --diagnostics-workload "$mode"
done
```

Each process connects to 32 synthetic libraries, selects and decodes
the same four-second stereo WAV through the range reader, checks both
channels, and pauses. Half-second starts accelerate the workload.
`sample` prints the cycle, microseconds from selection to first decoded
block and process peak resident bytes. `complete` prints decoded frames,
elapsed and CPU microseconds, lines drained and events dropped by the
live writer. The blocked trial fills a test pipe before the first selection. Compare
per-run medians, tails and counts. These trials use an output double.
They cannot qualify speaker output, a physical route, network quality
or long-term memory growth.

The default test uses isolated synthetic files and exercises 16/24-bit PCM
conversion, seek, copy isolation, rejected inputs, duplicate selection,
reorder, cancellation, paused recovery and 1,000 seeded queue and seek
operations. A deterministic output double exercises both preparation and
playback for interruption, unplug, loss of output, media-services loss and
reset. It sends late start, end and failure callbacks, including after an
explicit restart of the same occurrence. Four further orderings cover
unplug during Next, selection and seek, plus output failure before a
services-lost event. Each checks the saved cursor and selected duplicate.
These checks cover the player
model. System notification delivery and audible routing still require a
phone. Reported model timings include snapshot validation. They exclude
screen rendering and asynchronous disk writes. Use `--preview` on a Mac to
produce offscreen SwiftUI views in `target/apple/` using synthetic display
metadata. Inspect library, queue, details, compact help and accessibility layouts.
These are macOS views. Typography, keyboard and VoiceOver need device checks.

Check the two `listener-reconnect` previews. On a synthetic host, record
Albums opening, the connected grid and the screen after **Disconnect**.
Return from the Home Screen and verify that the library stays disconnected.
Tap near the lower right corner of **Connect**. Confirm a single request
and check that the titles appear only after the host grants access. Repeat
with large text and in Matrix. With no reconnect action supplied, verify
that the message has no Connect button. Refresh captures when this flow
changes and keep them outside the source tree.

For the connected search check, use 2,029 generated recordings in batches
of 32. Give several songs the same title on different albums. Compare a
first edit, a new query and repeated edits separately. Time each edit
through the next result update and display refresh. For a matching-only
comparison, use the same rows and case handling, and verify the ordered
row identities. Screen response also includes layout and drawing.

Put matching titles in all 32 positions on the first page and another in
the last position. Leave the results still. Check that the last match
appears in the count. Repeat with 2,240 recordings, a single match at
position 2,113 and an earlier selection on page two. Refresh the
connection and verify the original recording, order and return to the
library. Change an earlier reply and confirm that the visit ends.

Clear a local search after 70 batches. Sort Tracks by title and scroll
down. Submit a new search on the server, then clear it. Check that the
earlier position returns. Inspect the recording of the entire transition.
Keep the heading and sort control visible. While pages arrive, show a
single return message. Page replies drive the next request even when
the view does not redraw. Check that the first fully visible recording
returns with the same title, artist and album. A search button alone
does not prove the return finished. Keep partially sorted rows out of sight and
out of the accessibility tree. With a smaller request allowance, expect
a partial shelf and a visible prompt to refine the search. No further
batch may be requested once that allowance is exhausted.

Record a partial title, a suggested completion, an unfinished pattern,
a completed pattern and an empty result. Keep typing as the next batch
arrives. Check that only visible matches accept taps. Repeat while playing.
Disconnect and reconnect. Check that the old matches and artwork are gone.

On a host with the local FLAC decoder, use a generated recording with
a distinctive embedded front and one without a picture. Capture the
player, the minimized player, the album and the library before and after
switching. Check the expected pixels on the current release only. Compare
media requests with the same selection without preview extraction. Repeat
on a small screen at large text sizes and in Matrix. Refresh these captures
whenever search or cover presentation changes. Keep them outside Git.

To check separately approved previews, use two synthetic recordings with
different covers. Open the shelf before playing either. Check the images,
recording names and credit order, then withdraw permission while the shelf
is visible. Approve the other recording alone. Confirm the first illustration
remains even if the earlier response arrives again. Capture the replacements
and check at large text sizes. Never use listener approval for this test.

On iPhone, scroll midway through a filtered album shelf. Open a release,
start a track and pause it. Reverse a short pull on the player heading,
then minimize, expand from the title and minimize again. Cancel an edge
swipe, complete one and use **Forward**. Compare the album, track,
position, filter, keyboard and VoiceOver focus and visible scroll anchor
with the starting view. Repeat while playing, with large text, right-to-left
layout and Reduce Motion. Check that seeking, scrolling and a pending
playlist edit stay separate. Leave and rejoin the library to verify
the old detail cannot reopen. Record the build, device, input, first
visual response, frame gaps, completion and output continuity separately.
Keep simulator and physical results distinct.

For a connected playlist check, use a synthetic library and a host that
can change tracks. Capture the empty view, the picker after adding A, B,
A, A, the numbered rows and the fourth occurrence in the player. Step
back through the list. Verify the current marker after minimizing. Move a
repeat, remove one copy and cancel an edit. Check both discard choices.
Repeat at large text sizes. Refresh these captures after a change to the
flow. Keep recordings and test results outside the source tree.

On iPhone, pause the second copy of a song. Pull the player partway down,
then move back past the starting point without lifting your finger.
Try tapping a track with a second finger as you reverse. The selection
and position should stay put. Lift your first finger and check that the
controls respond. Repeat with an upward pull from the mini player.
Try another pull, reverse, then continue in the original direction to
finish opening or closing the player. Check both with Reduce Motion on
and off.

With a paused duplicate selected, search for a title and open Help. Check
the headings, scroll to **Continue listening**, then dismiss. Verify the
query remains. Repeat from Queue and check the selected occurrence, order
and cursor. Check the shortcuts with a keyboard. Open Help during playback
and verify the same entry advances. Repeat at the largest accessibility text
size. Done should stay reachable while reading. Test VoiceOver focus, heading
navigation and the escape gesture separately from automatic accessibility audits.

The separate `--output` run requires an available system output. It queues
two occurrences of silent PCM across pause, seek and resume, then waits for
actual player-node completions. It changes no device or system volume. In
an environment known to lack system audio components, use `--unavailable`
instead to check explicit rejection. Report these tests separately.

### Outstanding iPhone evidence

Record the built commit, iOS version, hardware class, install and profile
expiry, independent of host test results. Use approved nonpersonal files.

- Verify file selection, search, covers, title details, duplicate queue,
  reorder, seeking, termination and paused restoration.
- Listen through two identical occurrences with the screen locked. Test
  system play, pause, seek and next. Measure 30 minutes of background audio.
- Exercise interruption, unplug, Bluetooth changes and loss of output. Check
  for unexpected resume and stale completions. Compare input, Float32 mix
  and negotiated route.
- Choose each icon in Settings. Check the Home Screen, Spotlight and the
  Settings app with light, dark, clear and tinted icons, and after a restart.
- Test low storage, thermal pressure, accessibility sizes and VoiceOver on
  device. Record action latency, dropped frames and battery change.
- Keep simulator checks, physical-device listening and measured audio
  continuity separate. The local WAV test does not qualify connected playback.

## Search scale measurements

Run `sh scripts/apple-filter.sh` to exercise the same title, artist and
album predicate as the native library in an optimized host process. Each
synthetic album has a single unique track. The [parity suite](search.md) checks ordered results before timing. A fixed search has one match in
the last album. For each size report the first filter separately, then 20
warm trials using nearest-rank percentiles and count every mismatch. The
first number per size measures the first pass on a prepared array. It
excludes dataset construction and app launch. No media, artwork, disk
fetch, scrolling or visible rendering is measured. The larger arrays are
deliberate stress inputs outside the current local store's 500-item cap.

For a free local development install, Apple currently specifies seven days
per personal-team profile. See [Apple's device limits and renewal steps](https://developer.apple.com/help/account/basics/about-your-developer-account).
Keep local signing settings and development builds private. Do not sign up
for a paid program or cloud builds.

### Seeking and repeated tracks

Drag the slider to preview a position. Releasing it commits one seek.
Changing the selected occurrence cancels its old drag, including when
two consecutive items point to the same copy. A direct slider update
can also seek without a drag. The adjustable accessibility action steps
ten seconds and stops at the first or last frame of the current item.

The queue names each action with the item position, queue size and title.
At accessibility text sizes the title and move buttons stack. The current
item is selected, and its remove action stays disabled. Use
`apple/build test --preview` for the seek state tests and compact queue
rendering. Verify spoken labels, focus, gesture delivery and scrolling
separately with VoiceOver on the intended device.

On iPhone, queue at least four synthetic recordings and pause the last.
At the largest accessibility text size, scroll through Library and Queue
until the playing title passes the top edge. Inspect the clock and status
icons while scrolling and at rest. Text should disappear at the safe area
edge, leaving those icons clear. Check that the last row, Play and Next
remain reachable by scrolling. Repeat at the standard size and confirm
that the header and player stay in place.

### Checking shelf contrast

With local synthetic copies present, check the empty search field on the
dark shelf. Its prompt uses the light text color at 75% opacity. Confirm
the field retains its accessible name, accepts a title, filters the visible
rows and restores the full list when cleared. Test both standard and large
text. Inspect text separately from the insertion cursor and selection color.

Run the platform accessibility audit on a long shelf before and after a
scroll, then on a short result set, recording details and the queue. Save
the flagged label, frame and screenshot together. A lazy stack can expose
a prefetched row outside the visible scroll area. Bring that row into view
and check it again. Keep outstanding automated findings in the report
even when the visible row passes inspection.
