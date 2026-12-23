# Dedicated GUI runner

These infrastructure helpers belong to the dedicated standard account (UID503),
not to the app bundle. The operator's replay record and LaunchAgent snapshots are
in `~/coordination/MACHOST-GUI-RUNNER.md` and `~/coordination/gui-runner/` on the host.

The display helper keeps a 1280x960/1920x1200 unscaled virtual display alive in Aqua.
The runner startup script requires the real console account and waits on display
readiness events. The job hook checks the session and mutes output. Only one
runner carries `cm-mac-gui`, preserving the full Actions queue while serializing
all desktop use.

Build the display helper with `xcrun clang -fobjc-arc -Wall -Werror -framework
Cocoa -framework CoreGraphics display.m -o zirmeto-gui-display`. Its private
CoreGraphics API must be qualified after OS upgrades; a missing active display
fails startup instead of accepting a headless session.

The new `CM_MAC_GUI_RUNNER` variable is opt-in. Without it, screenshots use hosted macOS. Fork pull requests always use hosted fallback.
Enable it for qualification only after a coordinator-controlled reboot establishes
the actual Aqua account, both LaunchAgents start and mute is confirmed. Require
the unchanged screenshot checks before marking the routing PR ready. Library
boards stays hosted until its macOS27 compatibility fixes are qualified. Never spoof RUNNER_ENVIRONMENT.

Browser setup retains its disposable-host TCC provisioning and stays hosted.
Native profiling retains its disposable-host global indexing/profiler setup.
Other app/architecture lanes await separate qualification. Production signing
and notarization workflows are not routed here. No Apple ID or app signing keys
are installed. Local auto-login uses only the root-private account password;
`install-autologin.py` is an operator replay tool, never an Actions step.

## GUI compiler admission

The shared host has three fleet slots (`.big-heavy.slot.1` through
`.big-heavy.slot.3`) and a separate exclusive iOS/Mac compiler lock
(`.zirmeto-heavy.lock`). Some fleet clients only take a slot. The iOS simulator
gate takes a slot before the compiler lock. Waiting in reverse order can block
both jobs indefinitely.

Self-hosted GUI steps that invoke the PATH `xcodebuild` wrapper for a build or
test set `ZIRMETO_CI_GUI_SLOT=1`. Their existing `ci-heavy.py` shell takes the
slot first and uses the remaining acquisition budget for the compiler lock.
The same process holds both through command cleanup on cancellation. Putting
`heavy-run` outside that process would leave its slot wait outside this deadline.
Hosted steps, Xcode version and SDK probes, and direct prebuilt tests retain
their existing behavior.

The wrapper recognizes a slot by a matching `CASSINI_` or `ZIRMETO_` prefix for
`HEAVY_LOCK_HELD=1`, `HEAVY_SLOT` (1–3) and `HEAVY_LOCK_ROOT` (defaults to
`HOME`) pointing at `/Users/m1`. Standalone builds pass both root names to the
installed allocator. Older workflows with only the compiler lock may take a
free slot immediately. If all slots are unavailable or another process wins
the probe race, the wrapper fails without waiting. Retry on updated CI. Once
Xcode starts, its exit status propagates without a second attempt.

## Operator rollout

1. Check that the host allocator retains each slot with `lockf -k` for both
   the probe and the command. Confirm the GUI account can read all three
   existing slot files and the compiler lock. Recreating a slot loses its ACL.
2. Run `python3 scripts/test-ci-heavy.py` on macOS. The tests use temporary
   files to check that native `lockf` and Python `flock` exclude one another.
   Roll out the CI changes first. They pass the legacy slot marker understood
   by the existing GUI wrapper.
3. After older jobs drain, compare and back up the installed
   `/Users/cassinigui/bin/xcodebuild` and replay
   `/Users/m1/coordination/gui-runner/xcodebuild` copies. Check the reviewed
   script with `/bin/bash -n`. Stage it next to each target with the original
   ownership and executable permissions. Rename each atomically, replay first,
   then verify both hashes against the reviewed script.
4. On failure restore the two saved copies by the same procedure. Keep the CI
   slot reservation in place while restoring the previous wrapper. Leave lock
   files and running processes alone.
