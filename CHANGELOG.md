# Changelog

## Unreleased · 0.1.0-alpha.6

- Type in Apple search to find later recordings without scrolling past
  early matches. MPX checks the original recording again before playing
  an older match. **Search on server** stays available as pages arrive.
  Only that button submits the words you type.
- Clearing a submitted search restores a long shelf within the current
  visit’s limits. Tracks returns to the first fully visible recording.
  A partial shelf keeps the prompt to refine the search.
- Keep the results in place while MPX confirms an older match. Keep
  the search text visible after minimizing the player. Short lists skip
  duplicate title suggestions. At larger text sizes, short suggestions
  can share a line to leave more room for songs. The square
  **Stop and browse** button stays distinct from **Clear search**.

- Allow an independently authorized Apple host to present a complete
  display visit. Withdrawing the visit also removes its previews. A
  recording picture needs a separate approval to cover an album.
  Large views keep small previews inset. The illustration credit on
  generated covers follows accessibility text sizes.

- Read original recording details and ordered credits on Apple platforms
  during a separately authorized display visit. Larger illustrations now
  identify MPX as their source.

- Accept fragmented WAVE and FLAC replies in the optional Rust playback
  adapter. A partial reply cannot advance the confirmed playback position.

- Let a trusted Rust host verify an entire approved artwork page before
  showing any row. A withdrawn or mismatched page is discarded.

- Add an optional Rust session adapter for a trusted playback host. On
  connection loss it requires the last rendered source frame before
  reconnecting. If that position is uncertain, playback stops. A cancellation
  during a refused scheduling callback now reports revocation.

- Keep audio queued between high-rate FLAC fragments in optional Rust
  recovery without increasing the limit on unconfirmed samples.

- Hold the final PCM fragment in optional Rust FLAC recovery until the
  decoder finishes and both the frame count and input length match.

## Earlier development · 0.1.0-alpha.5

- Turn on Apple playback diagnostics during a recording to capture later
  failures and interruptions on the same attempt. Starting capture does
  not replay earlier events. On a Mac, a live reader you approve receives
  future events for all attempts, including one already underway.

- See how long a connected Apple selection waits for a page to load
  or an earlier page to be checked before playback. A new choice during
  loading marks the earlier wait as cancelled in Developer mode.
- Connect separately approved pages to the Apple library. Show a complete
  page together and remove it when the visit ends. A picture-only approval
  adds no metadata labels. The listening profile remains unchanged.
  Keep the Artists button’s spoken description in sync with the visible
  cover when a later song plays.
- Let a Rust playback host confirm source frames from a clock that restarts
  at zero on each new visit. Late reports and cancellation from an earlier
  visit cannot change the replacement. Existing players are unchanged.
- See separate covers on one Apple album tile when the artist and album
  names match and every displayed edition has an approved cover. Opening
  the album keeps the original song order.

- Read tracked files in one Git batch during `make verify`. Check each
  file's mode, length and object ID before running the local checks.
- Keep the iPhone player protected from extra taps when a drag reverses
  past its starting point.
- Let an Apple host present separately approved library images, recording
  credits, original titles, albums, disc and track numbers and release labels.
  Include catalog numbers and media labels only with separate approval.
  Confirm a complete album across pages before showing its shared cover.
  The listening connection alone cannot supply these previews.
- Speed up Apple pattern searches with a fixed ending on large loaded
  shelves. Keep the same matches, ordering and suggestions.
- Keep search suggestions readable at large text sizes, match repeated
  labels once per edit and reuse illustrated sleeves in dense Apple grids.
  Wrap long queries and keep the mini player legible as the keyboard closes.
  Keep edits local, including pasted line breaks, until you submit a search.

## Earlier development · 0.1.0-alpha.4

- Mark a cancelled preparation or format check as cancelled through
  the end of that playback attempt, including late callbacks.
- Keep playback attempts, server timing permission and report previews
  separate across diagnostic sessions. In the Apple report, see how
  long the first callback took to hand off data and how much longer
  the first range took to assemble.

- Let an opt-in Rust host resume WAV or FLAC after transport loss
  with a fresh approved visit and confirmed output. Existing players
  and listening permissions are unchanged.
- Return from an album or playlist with the iPhone edge gesture. Use
  Forward in the same visit, or drag the player heading to minimize.
- On Android, expand the mini player and return with system Back.
  Previous and Next follow queue order, including repeated recordings.

## Earlier development · 0.1.0-alpha.3

- On a Mac, grant one trusted local reader up to two minutes of new
  playback events. Revoke sharing without stopping local capture.
- With a compatible MPX listener, ask once for the first audio range's
  server handling time. The Apple report separates it from the remaining
  wait and from the delay between receipt and the protocol reader.

- Check free host memory for the simulator catalog trial when the
  process memory limit is unavailable. Keep the phone reserve intact.
- Add opt-in Rust recovery for a selected FLAC after transport loss.
  The local decoder uses a fresh authorized reader and resumes at the
  last confirmed sample. Player and network behavior are unchanged.
- Measure manual Next separately from automatic advance in the Apple
  test player and the offline browser trial.
## Earlier development · 0.1.0-alpha.2

- Inspect playback events on Mac and iPhone in **Settings → Developer
  mode**. Preview and copy one attempt or save a JSON Lines report.
  Events stay in memory until cleared or expired. Capture starts off.
- Review and copy the most recent Android playback attempt in Settings.
- Inspect the latest playback attempt in the browser player under
  **Help → Settings**, with opt-in copying and export.
- Diagnose one explicit WAV selection in the Mac and Windows command-line
  players or the Windows desktop player. Separate file, validation,
  buffer and drain failures without including paths or audio.

## Earlier development · 0.1.0-alpha.1

- Search a connected Apple library as you type, including during
  playback. Tap a suggestion to finish a name or use `.*` for a regular
  expression. Patterns stay on the device.
- See a supported FLAC’s embedded front cover while it plays in a
  connected Apple library. The player and current album use the image
  from the selected recording without fetching additional audio.
- Add an offline Rust worker for separately approved cover previews.
  It checks ordered credits and discards late replies. A separate locator
  finds a front cover in verified bytes of a selected FLAC. The player and
  listening permissions remain unchanged.
- Moving a track up or down in the browser queue now updates just the
  two rows that change places.
- Add a Windows development player for one local PCM WAV. Open it to
  choose a recording or drop the file onto the executable. The Windows
  CLI also gains local output. Device verification remains open.
- Open an album or artist and return to the same spot in your library.
  The back button stays in reach as you scroll through songs. On iPhone
  and iPad, the launch screen uses the same dark appearance as the player.
- Add an isolated Rust worker for resuming a selected WAV at the last
  confirmed frame with a fresh authorized channel. It leaves player
  behavior and network access unchanged.
- Reconnect to a supported Apple library with one wide Connect button.
  Albums and Matrix keep their grid spacing while the library opens.
- Browse A–Z results more smoothly on Apple devices. As you scroll,
  MPX sorts just the incoming tracks and keeps equal titles in order.
  Library options and player credits adapt to larger text.
- Make temporary playlists in an approved Apple library. Add a title
  from a row or the player, change the order and play repeated tracks.
  Hosts that allow track changes can play through the list.
- Read the next WAV range while the Apple player has a full audio queue
  to reduce stalls on slower connections.
- Prevent a crash when pausing the Apple player before the first audio
  frame. Keep the last known position until the clock is ready.
- Keep loaded results when playing an earlier title in an approved Apple
  library. Hosts that support changing tracks can offer Previous and Next
  in the player. The mini player shows the artist alongside the title.
- Request the first four playback buffers together for common streamed
  WAV formats on Apple devices. The audio queue and grant checks stay
  the same.
- Browse approved Apple results in a continuous feed or by album, artist,
  title or compact grid. Tap a track to play. The wizard opens library
  options and connection controls. MPX draws the record sleeves locally.
- Show signed listening approvals automatically on Apple devices. You can
  request access directly from a matching saved server. Check the library
  and expiry before connecting.
- Give MPX its own icon: a pixel art wizard whose pipe smoke is a stream
  of quavers. The iPhone app follows light, dark, clear and tinted Home
  Screens. The local browser player shows it in its tab.
- Choose between six icons in Settings on iPhone and Mac: Cobalt, Night,
  Silver, Graphite, Amethyst and Ultraviolet. It is the same wizard in other
  colors, on the Home Screen or in the Dock.
- Show the icon beside the name of the app on iPhone, Mac and Android and in
  the local browser player. The Android app has the wizard as its icon.
- Allow an approved Apple listening session to open when the system repeats
  a matching certificate request. Send the client identity only once.
- Check newly saved Android recordings for changes when reopening the
  library. Older recordings remain available and show “Unverified copy”.
- Preview a selected local stereo FLAC up to 32 MiB in Apple builds with
  the optional decoder. Return to the paused queue without saving a copy.
- Reduce round trips when seeking at least one second into a FLAC recording
  in Apple builds with the optional decoder. Normal playback keeps its
  existing read size after the skipped audio.
- Show embedded PNG front covers on new Apple WAVE imports when the system
  only exposes the picture inside an ID3 tag.
- Keep local bytecode creation times out of the unsigned Android package.
- Keep accessible recording names distinct when a title already contains
  the library number used to identify another copy.
- Distinguish same-title recordings in accessible Play and Queue labels
  on Apple, Android and the local browser. Filtering keeps library numbers stable.
- The Apple player now warns when removing a copy could prevent you
  from restoring your saved queue.
- Add native Apple storage for one independently verified source playlist.
  Local queue saves remain separate. Download and sync are still pending.
- Explain how to save a new queue on Apple devices when there is no
  saved queue or a referenced copy is missing from the library.
- Recognize a remembered server on iPhone when its configuration still
  matches. Forget it offline. Every visit still requires approval.
- Open **Connect** from the Apple player without disturbing a paused
  local queue. A private, single-use approval can authorize an explicitly
  selected read-only library. Standard builds have no server configured.
- Decode 16/24-bit stereo FLAC progressively in an opt-in Apple listener
  build with the MPX decoder. Standard builds report FLAC as unsupported.
- Save and restore one queue in the Apple player. Verify the local audio,
  keep the selected repeat and frame, and reopen paused.
- Rebuild a paused queue from a bounded Rust playlist record.
- Remove one saved Apple recording and its queue entries after confirmation.
  Resume interrupted cleanup without starting playback or changing other copies.
- Rename one saved recording in Apple recording details. The queue and search
  update without changing other copies, original files or embedded tags.
- Cancel a pending native observer selection during the detail or first
  audio read without interrupting a newly selected source.
- Keep a sequential decoder's source and grant attached to PCM delivery
  and the final drain. Reject incomplete reads and inconsistent frame counts.
- Browse native observer results beyond the first 32 matches and return to
  earlier pages. Restart once when the library changes during a search.
- Reuse one verified range for small sequential Rust reads until seek,
  retirement or expiry. Keep ordinary WAV requests exact.
- Assemble fragmented observer replies in bounded Rust buffers and reject
  incomplete or surplus bytes before media validation.
- Add a bounded Rust output adapter for signed integer PCM. The
  output host remains responsible for the final device drain.
- Feed an explicitly selected observer WAV to native Apple output in an
  isolated host. Keep stream state separate from the local shelf, and retire
  pending reads on stop or source change. Mobile enrollment remains open.
- Convert PCM16 and PCM24 to planar Float32 in Rust for both Apple inputs.
- Preserve browser rows when a search keeps the same ordered copies and view.
- Feed verified, bounded MPX1 ranges into the Rust WAV decoder in offline
  tests. Retire stale reads independently on each source.
- Let independent Apple WAV readers progress during a slow read or seek.
- Keep scrolling text clear of the iPhone status bar at accessibility sizes.
- Add a foreground Android player with private PCM16 WAV copies, search,
  separate queue entries and paused session recovery.
- Add local WAV selection, album and artist browsing, search and a queue
  with separate repeated entries to a standalone browser player.
- Add offline copy and playback help to Library and Queue on Apple devices.
- Link draft changes to a scoped issue, product outcome and verification plan.
- Document public issue reporting and owner-only upstream writes. Development
  builds and signing settings remain private.
- Add an offline Rust library, controller-only profile and JSON CLI.
- Read and seek PCM WAVE locally with an Apple Silicon host output adapter.
- Check collision, reconnect, conflict, queue and range behavior against
  synthetic examples and the MPX Alpha 6 reference.
- Add a SwiftUI local player and iPhone target with Rust PCM and queue adapters,
  device-local copies, searchable tags, duplicate playback and paused recovery.
- Validate listener v1 capabilities, explicit takeover and conflict recovery
  against 50 additional development exchanges. Remote pairing remains unavailable.
- Filter English local shelf searches with an in-memory candidate index and
  retain localized matching for all results.
- Pause the selected occurrence on iPhone interruptions, disconnected
  output and media-services loss. Require explicit playback after recovery.
- Recover a missing album name on local WAVE import from an unambiguous
  LIST/INFO product tag, preserving native album metadata when available.
- Build separate iOS test apps for synthetic playback, import, search and
  background measurements without adding a test mode to the player.
- Check native observer replies and bounded framing against the listener v1
  transcript in an offline Apple test target.
- Add ten-second accessibility adjustments to the playback slider, ignore
  stale seeks after track changes and identify repeated queue items by position.
- Exercise a synthetic interrupted transfer across restarts, quota rejection,
  copy isolation and restoration of repeated entries in the offline test app.
- Plan read-only playlist snapshots by server, library, ordered occurrences and
  prepared copy versions. Reject stale and incomplete observations.
- Increase the contrast of the library search hint on the dark shelf.
