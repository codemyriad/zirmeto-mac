# Recording into the Library (W3-2)

Record in the Library, Meeting header or menu uses RecordFirst, with the shared
platform captions and a persisted Don't show again choice. Native input checks
microphone authorization and requests it only when undetermined; the process-tap
API uses macOS's system-audio consent. Opening RecordFirst itself starts no device.

After authorization the controller creates Music/Zirmeto/Recording-<lowercase UUID>
and app-owned meeting.json. There is no folder chooser or separate recording
window. Session/audio are owned by RecordingSession/RecordingSink; the metadata
writer changes only meeting.json, validates the shared schema, locks transactions
across processes, writes privately and atomically, and preserves existing fields.

A four-phase controller exposes starting/recording/saving/idle. The live pill gets
its two levels from the sink and its elapsed time from the real start. Stop shuts
down inputs, finalizes WAVs/manifest off the UI thread, and reports Saving activity
until completion. The Library supplies both recording and saving activity (D2).
Stop-and-keep and Quit wait for finalization; cancelling a pending permission start
cannot create a late recording. The saved hook is ready for W3-3's serial queue.

## Recognition during recording

The Mac follower and the final pass share a private cache in the recording’s work directory. The first closed segment creates a regular v2 `.recognition-cache.json` snapshot. The Library can still recognize paused work from this file. Further segments append to `.recognition-cache.journal`. Each frame contains a four-byte little-endian length, a JSON object with one segment and a SHA-256 checksum over the snapshot digest and the object’s bytes. The two files share the 16 MiB and 100,000-entry limits.

On reopen, read only the complete, valid prefix. The next cache miss after a torn frame compacts that prefix and the new entry into an atomic snapshot. A stale journal cannot be applied to a different snapshot. The journal uses ordinary writes so a system power loss can cost recent cache hits. The original audio stays authoritative. Stop reruns placement, speaker assignment, language and formatting and decodes each miss. Completion removes both work files.

Run `swift test --filter HeadStartVectorTests` and `swift test --filter HeadStartPrecomputeEquivalenceTests` to check recovery and final output. The fixed-size two-word fixture produced these cumulative file payload sizes with Swift 6.0.3 on Linux. The original counting sink encoded the entire v2 map after each insertion. The incremental path wrote one snapshot and one frame per subsequent segment.

| Segments | Previous bytes | Current bytes | Previous snapshot encodes | Current snapshot encodes |
|---:|---:|---:|---:|---:|
| 100 | 1,169,200 | 26,740 | 100 | 1 |
| 500 | 28,846,000 | 133,540 | 500 | 1 |
| 1,000 | 115,192,000 | 267,040 | 1,000 | 1 |

## Verification

Offline production-writer tests verify canonical folder names, schema/permissions,
recording→saving→saved scanner visibility, duration/playability and capture-byte
preservation. Transactions reject unsafe links and keep titles/notes/revisions.
Hosted UI tests render record-first.png (1120×720, first-record shared fixture),
check Not now and preference persistence, then use a DEBUG-only input driver that
feeds the real session/sink/metadata/controller from RAM. It opens no devices and
requests no permissions, verifies live meters and Stop, and makes Saving observable
with a deterministic finalization stall. Test roots/preferences are isolated from
the user's Library. Release builds contain no hosted recording driver.

Local fixture app/UI runs are now explicitly authorized while hosted CI billing
is unavailable. Real microphone/system-audio validation remains outside these
device-free fixtures. No OS consent is granted by development tools.

D7 disk protection uses the larger of 1 GiB or 2% of the volume as a reserve.
Before Record, a conservative three-channel PCM rate gives an immediate warning
below ten minutes. During capture, actual file growth gives the current write rate;
below thirty minutes, a warning appears without an action and one menu-bar notice.
At the reserve, capture stops and finalizes, retaining the audio and showing the
catalog's stopped-to-keep-space line. The hosted fixture can inject free/total bytes
only while the existing hosted-only RAM-input mode is enabled; it never fills a disk.

## Live transcription when the worker falls behind

The worker checks the readable audio on every track before spending time on
speaker matching. It runs one optional speaker operation at a time. When the
queue grows it can show the track label first, then update the same line when
the name becomes available. The final pass checks any interrupted speaker work.

The follower measures pending speech, lag behind the last readable sample and
the last eight recognition calls made within five active seconds. A deliberate
pause stops this clock. The resampler's lookahead stays outside the lag
measurement. A slow short answer only limits speaker work when speech is
waiting. After a pause, the worker applies completed speaker results to the
waiting lines using current saved names. Power, memory and thermal limits
still apply.

A failed live call can retry once after a normal poll. The second failure leaves
that span for Stop. After three consecutive failed spans the follower waits
five seconds before trying another span. Further failures double the wait up to
one minute. A successful call or a real pause and resume resets the wait. Stop
wakes the worker immediately and checks each saved result against the recording.

## Recording comfort (W4-1)

The pushed Recording page uses the sink's real source peaks and a monotonic clock.
The microphone warning starts after 20 seconds below the silence threshold; Check
opens the existing macOS Sound settings pane. Browser fixtures show the approved
voice-count line; native capture shows the existing computer-sound caption. Source
changes remain disabled until UX11. The browser control broker is still UX10.

Title and line notes write only app-owned meeting.json. First non-whitespace input
pins a note's time; later edits, inserted lines and deletions preserve the times of
existing notes. Debounced actor writes use generation tokens, flush on leaving the
page and before Quit, and preserve unrelated metadata. A write exceeding the
reader's 1 MiB metadata limit leaves the previous file intact.

An app-lifetime watcher keeps captures/transcription discoverable with the window
closed. MenuBarExtra exposes the timer, real meters, Stop Recording, Add a Note…
and Open Zirmeto. The no-sleep caption appears only while the actual IOPM idle-sleep
assertion is held. RegisterEventHotKey owns only Option-Command-R, without keyboard
monitoring/Accessibility permission. Shortcut registration is released on shutdown;
the power lease is released when capture stops. A label task updates the menu-bar
clock without TimelineView, which caused a launch-time update loop on macOS27.

The Debug `--recording-comfort-self-test` requires the explicit hosted/local test
opt-in plus the isolated RAM-input flags. It verifies real registration, IOPM
acquire/release, controller/sink/metadata writes, note times, 20 real seconds of
silent-mic detection and Stop/Saving. It does not claim Finder keystroke delivery.
XCTest separately covers the real menu actions and global start/stop from Finder,
and exports recording.png plus recording-menu.json in ux-boards.

With `ZIRMETO_LOCAL_WORKFLOW_TESTS=1` and the existing screenshot fixture flags,
the recording board can render its own NSView to PNG on stdout as JSON. It reads
only the shared fixture and captures no desktop pixels; this is a local layout
render, separate from XCTest's actual-window screenshot.
