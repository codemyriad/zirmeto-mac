# D-1064 CI audit (2026-11-15)

CI builds SwiftPM test bundles once per architecture and universal Debug once.
Consumers verify source/pin/Xcode/workspace identities and use `--skip-build`;
a different checkout path deliberately rebuilds SwiftPM (absolute PCH paths).
Release stays off normal PRs. Do not share DerivedData between workspaces or
restore compiled Swift objects from a different source fingerprint.

## Changes and audit results

- Self-hosted jobs, including GUI and Intel rows, use `scripts/ci-heavy.py`
  by default. Both restore attempts take one lock per batch if the original
  request includes SwiftPM, Debug, Release or the Parakeet model. SwiftPM can
  rebuild on a different checkout path. Selecting a job-local Xcode and probing
  an architecture do not need a compiler slot. Installing Rosetta still does.
  The producer groups SwiftPM compilation, path verification and packaging
  into one step. The ARM app build reacquires the lock after cache restores.
  The worker, macOS 27 acceptance, spectrogram and standalone Whistle jobs each
  restore products and then run their selected checks or build in a single
  grouped locked step. The universal Release job also restores products first,
  then holds one lock for tool setup, Sparkle verification, generation,
  compilation, bundle checks, packing and ZIP creation. If ZIP creation fails,
  CI still uploads the verified product and fails the job. Cancellation or an
  earlier failure prevents both product and ZIP uploads. On provisioned runners
  these jobs allow two one-hour waits for serial iPhone and iPad test phases
  (`ZIRMETO_CI_LOCK_SECONDS=3600`). The dedicated GUI runner serializes display
  setup, tests of the prebuilt app (including `ux-shot.yml` window captures)
  and screenshot export without reacquiring the compiler lock; `ux-shot.yml`
  budgets one one-hour wait for `ci-products` restore. The Mac nightly `ci.yml`
  schedule runs at `13 0 * * *` UTC so it finishes before `screenshot-refresh.yml`
  (02:17 UTC) and the iOS nightly gates (02:53 / 03:23 UTC).
- Release builds and macOS 27 acceptance restore only `assets` and `runtime`.
  Their verified extraction writes to the job's own `build/Whistle`, `build/Opus`,
  `build/Parakeet` and `build/Cohere`. It cannot compile. For each attempt,
  `scripts/ci-product-shell.py` keeps these downloads outside the compiler lock
  if each archive is at most 64 MiB and its metadata at most 64 KiB. Larger or
  missing downloads use the locked verifier. The small path also rejects links,
  paths outside the product, more than 64 members or over 128 MiB of expanded
  files per archive before writing anything from it. Both paths verify source,
  Xcode, pins, digest and archive safety. Only incomplete transfers get one
  new download. The subsequent builds still acquire the shared lock.
- The wrapper uses the **same blocking flock** as iOS `scripts/test-events.py`.
  It prints the current holder and time spent waiting. The default acquisition
  deadline is 45 minutes. The jobs above set `ZIRMETO_CI_LOCK_SECONDS` to 3600. The fleet shares `/Users/m1` across accounts, including the GUI
  account. Other hosts use the current home directory.
  `ZIRMETO_HEAVY_LOCK` or `ZIRMETO_HEAVY_LOCK_ROOT` can override this. The GUI
  account may lock the owner's existing 0644 file read-only. Provision that file
  before starting a multi-account host. Failure to access it fails the job.
  The wrapper preserves architecture selection, child exit status and the lock
  inode, and stops its process group plus snapshotted descendants across sessions
  before releasing on cancellation. The test runner handles SIGINT/SIGTERM
  and reaps its own detached group; the outer wrapper waits for descendants
  even if the shell exits first, escalating to SIGKILL for survivors.
  Hosted runners pass through. Locking is per shell step, so artifact transfers
  and cache actions do not hold the lock. Explicit step deadlines include the
  acquisition allowance and a one-minute cancellation margin. The overall
  job deadline still bounds extra waits during an artifact retry or missing
  tool installation. Local heavy commands retain `scripts/heavy.sh`.
- Register a post action **before cache actions**. After uploads and cache saves,
  self-hosted jobs remove job-owned `build` (including DerivedData) and `.build`.
  Default clean checkout also removes interrupted prior job output at startup.
  Screenshot/profiler temp DerivedData already has startup and `always()` cleanup;
  job-private Python environments live in runner-managed `RUNNER_TEMP`. Hosted
  login-session tests keep disposable Library/user state off persistent runners.
  No cleanup touches another workspace, the user's Library, or shared caches.
- Give `changes` its missing ten-minute timeout; all executable jobs now have
  explicit bounds. Reusable-workflow call jobs inherit the callee's bounds.
  All workflows now use `contents: read` (including standalone boards/screenshots,
  which previously inherited defaults); screenshot diff alone also needs
  `actions: read`. No new permission is requested.
- Remove the obsolete `ux/1a-library-model` push trigger (avoids push plus PR work).
  PR code pushes cancel older runs of the same PR. Keep the existing isolated
  labeled-run groups: cancelling a same-head run can leave cancelled required
  checks in the rollup. Unrelated labels skip the DAG. `full-ci` adds Intel,
  Release and GUI coverage; normal PRs retain four Mac jobs. Main push additionally
  builds Release and publishes board baselines, so a prior normal PR is not
  sufficient evidence to skip it. Nightly/manual runs intentionally cover more
  than normal PRs. No unsafe tree-only success reuse across different test tiers.
- Remove Library/Search and SharedPlacement from the generic unit partition.
  Keep their existing UTC/C-locale and asset-backed runs, respectively. Keep the
  downloader partition isolated and the real bookmark test in a hosted session.
  Partition checks cover all five routes and guard against omissions/overlap.
  Locale strings, tokens/badges, import/FLAC/export and pixel oracles are retained.
  Worker jobs still run their asset-dependent integration suites separately;
  their environment is stronger than the generic unit suite's.
- Remove the two-second crash-report sleep from the standalone Whistle workflow.
  Crash collection remains best effort and cannot prove the OS has finished
  writing a report. No test assertion depends on crash-report arrival.
- Use an absolute workspace path for the CI shell wrapper so nested
  `working-directory` conformance steps resolve it correctly (caught and fixed
  during draft CI; a nested-directory regression now covers this). Normal
  completed commands are not signalled again: Homebrew can leave a protected
  helper in their former process group. Cancellation still tears down the owned
  running group; a regression preserves successful/nonzero normal exit status.
- Settle the native sheet (foreground plus both actions hittable) **before** its
  screenshot, using the existing predicate previously checked only afterward.
  UI relaunches that verify preference persistence/cold routing remain necessary.
  No blanket process reuse across fixtures, languages or themes.
- Audited Swift/UI fixed sleeps: the five-second FSEvents and ten-second banner
  tasks are cancellable *failure deadlines*, not settling sleeps. Background setup
  uses an injected manual clock; timeline fixtures use fixed dates. Keep those
  guards. UI menus/sheets use bounded predicates. No wall-time assertions added.
- Fix measurement accounting: Actions reports requested `cm-mac-m4`/`cm-mac-gui`
  labels, not `macos-*`, for rented jobs; include them in Mac execution totals.
  These totals represent resource use, not a hosted billing statement.

## Local tiers and measurements

Fast infrastructure tier (no native build):

```sh
python3 scripts/test-ci-contract.py
python3 scripts/test-ci-heavy.py
python3 scripts/ci-test-xcode.py
python3 scripts/test-swift-test-runner.py
actionlint .github/workflows/*.yml
```

Behavioral Library tier, after `scripts/heavy.sh swift build --build-tests`:

```sh
TZ=UTC LANG=C scripts/heavy.sh swift test --skip-build \
  --filter 'Library|SearchTests' \
  --skip recordingAccessFollowsRenamedBookmarkAndFailsDuringMovePublication
```

Use CI for asset-backed export/worker goldens, the OS-bookmark test, rendered row
and badge pixels, app sandbox and GUI tests. Use `full-ci` for Intel/Release and
all GUI routes. App behavior/contracts and vendored shared files are unchanged.

Measurements on this Mac (Xcode 27, warm prebuilt test bundles):

| Local work | Before | After |
| --- | --- | --- |
| CI contract checks | 68 tests, 3.83 s | 71 tests, 2.42 s |
| Library/Search coverage | 730 executions across two passes, 16.91 s | 365 executions in one pass, 8.19 s |
| Host lock regressions | absent | 8 event-driven process/cleanup tests |

Library figures reproduce the duplicated partition using two consecutive runs
(8.72 + 8.19 s), not a whole-suite benchmark. Unique coverage stays 365 tests:
16 XCTest + 349 Swift Testing. No throughput/latency assertions use these times.
Actual whole-CI timings and test counts are recorded in the ticket/PR after
Actions completes; runner queuing, cold caches and test tiers affect comparison.
