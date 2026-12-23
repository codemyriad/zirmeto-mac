# How much sooner could a Mac show stable words?

Two text-only drafts brought median stable-word delay down from 3.39 to 1.56 seconds on seven single-track clips. The 95th percentile went from 11.44 to 5.56 seconds. The median time to the first useful word moved much less, from 2.77 to 2.44 seconds. The extra calls help most during longer turns.

**Keep this an experiment.** On Metal the two-draft run used 242 ms of process CPU against 171 ms for closed speech alone. It revised one visible reading. One draft gets much of the median benefit at lower cost, but does little for the tail. A busy recognizer cannot accept a newly closed span until the current call returns. A quiet or long second track is a good reason to skip a draft. Stop is still unpredictable.

## Reproduce locally

Use an existing macOS development environment with resolved Swift packages, the verified Cohere Transcribe 2 Nano Q4_K_M model, the pinned transcribe.cpp 0.6.0 library and the Silero VAD assets. Each argument names a directory. The script checks fixture digests before running, creates temporary PCM files and removes them on exit. It prints aggregate counters without transcripts. No model downloads are performed.

```sh
swift test --disable-automatic-resolution --filter CohereDraftTests
python3 scripts/benchmark-cohere-drafts.py --runtime "$RUNTIME" --model "$MODEL" --vad "$VAD"
python3 scripts/benchmark-cohere-drafts.py --runtime "$RUNTIME" --model "$MODEL" --vad "$VAD" --fixtures-root "$REPOS"
```

The first Python command uses the checked-in pipeline golden once alone and once offset against itself. The second uses the seven public WAVs listed with paths and SHA-256 digests in [the script](../scripts/benchmark-cohere-drafts.py). Point `REPOS` to the parent of the three local checkouts. Add `--cpu` for the CPU backend or `--slowdown 16` to stretch each measured call by 16 on the simulated clock. Normal CI uses injected durations and requires no engine assets.

## Checking CPU and cache changes

The CPU patches pinned in [Cohere/pins.json](../Cohere/pins.json) come from Zirmeto Inference.
The CPU decoder reuses ggml workers across tokens in a single decode. It releases them before returning,
including on cancellation. The arm64 CPU path shares the first convolution and Q4_K/Q5_K kernels with
Android. It checks for Arm dot-product support before entering the specialized object. Intel retains its
original CPU kernels. Native Apple Silicon builds still prefer Metal. Compare the CPU runs separately
from Metal and check transcript hashes before comparing times.

The embedded Metal runtime initially compiles 14 libraries with the matrix variants used by Nano.
The first request for a missing function loads the remaining libraries and matrix variants under
the pipeline lock. All shaders remain embedded. Measure model opening separately from warm inference.
Metal caches compiled shaders across processes, so restarting a worker alone does not force a new compile.

To refresh the CPU and Metal patches and their pins from a sibling checkout run
`python3 ../zirmeto-inference/tools/export_apple.py .` here. Add `--check` to compare without writing.

## Comparable device timings through the app bridge

To record comparable warm device timings on the pinned `transcribe.cpp` `fcdf11ce` public fixtures
(`samples/fleurs-en.wav` and `samples/jfk.wav`) using Nano Q4_K_M, auto language, Verbatim,
word timestamps, 4 threads, 1 warm-up and at least 3 measured passes per clip, run the opt-in
wrapper around `ZirmetoCohereTests/nativeCohereDeviceBenchmark`:

```sh
python3 scripts/benchmark-cohere-device.py --fetch --require-backend
```

Pass `--runtime`, `--model`, and `--fixtures` to reuse existing local directories without fetching.
Defaults cover `metal,cpu` on Apple Silicon (`arm64`) and `cpu` on Intel (`x86_64`). The command
records separate model-load time, per-clip median milliseconds, audio duration, loaded Mach-O slice
(`arm64`, `arm64e`, `x86_64`, `x86_64h`), backend, thread count, and throughput
(`totalAudioDurationMs / sumClipMedianMs`), verifying output stability across passes without logging
transcripts. Offline reporting tests run in routine CI via `swift test --filter CohereDeviceBenchmarkTests`
and `python3 scripts/test-benchmark-cohere-device.py` without downloading models.

The draft benchmark bypasses the app's segment cache. To isolate the cost of deriving a key twice on
a cache miss, run the following from the repository root.

```sh
ZIRMETO_BENCHMARK_SEGMENT_CACHE=1 swift test -c release -Xswiftc -DDEBUG --filter testSegmentCacheMissCPU
```

The release build enables optimizations. The `DEBUG` flag exposes helpers needed to compile other test targets.
The output reports median thread CPU nanoseconds per miss for 1 and 15 seconds of synthetic audio.
Both paths hash the same bytes. This check covers key reuse in the worker, independently of model loading,
native inference and saving the cache to disk.

The installer verifies every model before publication. Inventory checks the receipt and exact
sizes. For installed speech weights in a live job lease, the signed worker checks its parent's
private directory, lease lock, hard link to the installed revision and regular-file sizes.
This can miss a same-size edit after installation. Unleased and standalone files still
require the pinned digest, as does a surviving job file after Remove. The cache identity
uses the runtime digest already checked against the signed manifest.

On an M4, checking the lease, hard link and size of the 334,728,224-byte GGUF took 0.157 ms
versus 112.47 ms for the full standalone check. An optimized Swift test used a temporary
installation, an active lease and two hard links to the same file. These are medians of ten
pairs with a warm filesystem cache and alternating order after one warm-up. They exclude
worker launch and model loading.

For installation and standalone validation, the model digest now feeds CryptoKit from one reusable
1 MiB buffer per file. It checks the size, cancellation and the complete SHA-256 through EOF.

On an M4, checking the same 334,728,224-byte Nano GGUF with a warm filesystem cache took
134.82 ms with `FileHandle.read(upToCount:)` and 113.19 ms with `ModelDigest.sha256`.
These are medians of 20 paired passes after one warm-up, alternating order for every pair.
Timing included opening the file, checking its size and hashing all bytes. Every digest matched
the pin. These numbers cover file verification only.

## What was measured

One Apple M4, four threads, one resident recognizer, a single warm-up and Verbatim as used by the baseline Mac worker. Transcribe.cpp build `fcdf11ce`, arm64 library SHA-256 `8e59bb9aeedd2c8f61440f6c93aacecce0ed9c7e9d36c9f4e3d504961cd2595b`. Native inference calls are real. Visibility, input arrival and scheduling use a replay clock. Already readable, permission-masked mono tracks enter the real Silero detector and SpeechGate at 16 kHz in 512-sample frames. Each track ends with 1.2 seconds of padding. There is no capture, clock correction, UI rendering or disk queue in these times.

- `closed` uses normal word alignment only. `one` allows a text-only read at 2.4 s. `two` adds a target at 6.4 s. The open gate and its cursor are unchanged. A hidden transcript, pressure, lag, mute, a quiet frame, a busy recognizer or ready closed work drops the target permanently.
- `guarded` also skips when the other track has started a quiet run or reached 13 s. `budgeted` also requires the maximum of the last eight draft durations plus 96 ms to fit before the earliest possible gate close on either track. The initial estimate is 300 ms plus the same margin. Each fixture starts fresh.
- First is the median delay from span start to the first stable word. The p50 and p95 columns measure from each aligned word's end. A prefix earns credit only if it matches all subsequent displayed readings through the final result. Matching ignores case and punctuation. Edits count readings that replace previous text, including corrections at closure. This measures stability. No independent reference transcript was scored for accuracy.
- Wait is the largest additional delay before a closed call can **start**, relative to a second clock with the very same closed-call costs and no drafts. Calls and CPU total measured wall and process CPU during all decoder calls. Times are milliseconds. Peak resident memory is the process high-water mark including the test runner and previous policies. Metal CPU time excludes GPU work. These are individual runs on a small corpus. Small differences between runs are noise.

## Single tracks and ordinary overlap on Metal

Single covers 15 spans and 167 aligned words. Overlap covers four two-track placements, 16 spans and 194 words. All policies produced identical final text, timed words, speaker tracks and sample ranges in each replay. Speaker identity here means the known track. The benchmark never runs speaker matching or stores draft text.

| Replay | Policy | First | p50 | p95 | Edits | Wait | Drafts / skipped | Calls | CPU | MiB |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Single | closed | 2765 | 3387 | 11443 | 0 | 0 | 0 / 0 | 1013 | 171 | 662 |
| Single | one | 2439 | 2064 | 10768 | 0 | 0 | 5 / 6 | 1193 | 189 | 662 |
| Single | two | 2440 | 1557 | 5556 | 1 | 0 | 9 / 6 | 1532 | 242 | 662 |
| Single | guarded | 2440 | 1556 | 5557 | 1 | 0 | 9 / 6 | 1539 | 237 | 662 |
| Single | budgeted | 2440 | 1555 | 5554 | 1 | 0 | 9 / 6 | 1533 | 238 | 662 |
| Overlap | closed | 2767 | 3812 | 11042 | 0 | 0 | 0 / 0 | 1148 | 178 | 668 |
| Overlap | one | 2439 | 2122 | 10188 | 0 | 0 | 6 / 6 | 1383 | 216 | 668 |
| Overlap | two | 2440 | 1556 | 5358 | 1 | 0 | 11 / 6 | 1787 | 278 | 668 |
| Overlap | guarded | 2439 | 1600 | 7033 | 0 | 0 | 10 / 7 | 1716 | 264 | 668 |
| Overlap | budgeted | 2439 | 1601 | 7033 | 0 | 0 | 10 / 7 | 1706 | 264 | 668 |

## When the other speaker finishes

These two deliberately difficult placements contain nine spans and 105 words. One puts the next close just 32 ms after a draft target. The other reaches the long-turn limit. The final rows stretch measured Metal calls on the replay clock. Their CPU and call totals remain unscaled.

| Replay | Policy | First | p50 | p95 | Edits | Wait | Drafts / skipped | Calls | CPU | MiB |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Metal | closed | 2960 | 3807 | 11004 | 0 | 0 | 0 / 0 | 645 | 100 | 669 |
| Metal | two | 2439 | 1528 | 4442 | 2 | 8 | 7 / 3 | 1058 | 161 | 669 |
| Metal | guarded | 2731 | 1793 | 5783 | 2 | 0 | 5 / 5 | 976 | 150 | 669 |
| Metal | budgeted | 2731 | 1793 | 5787 | 2 | 0 | 5 / 5 | 989 | 150 | 669 |
| CPU | closed | 3161 | 4052 | 11412 | 0 | 0 | 0 / 0 | 1977 | 7750 | 1054 |
| CPU | two | 2493 | 1672 | 4837 | 2 | 62 | 7 / 3 | 3100 | 12145 | 1054 |
| CPU | guarded | 2803 | 1970 | 5982 | 2 | 0 | 5 / 5 | 2889 | 11324 | 1054 |
| CPU | budgeted | 2795 | 1977 | 5973 | 2 | 0 | 5 / 5 | 2924 | 11460 | 1054 |
| Metal ×16 | closed | 3772 | 5721 | 13658 | 0 | 0 | 0 / 0 | 665 | 102 | 669 |
| Metal ×16 | two | 3021 | 2811 | 6988 | 2 | 580 | 6 / 4 | 1018 | 161 | 669 |
| Metal ×16 | guarded | 3431 | 3460 | 7417 | 2 | 0 | 4 / 6 | 942 | 144 | 669 |
| Metal ×16 | budgeted | 3419 | 4410 | 11688 | 0 | 0 | 2 / 8 | 788 | 122 | 669 |

No in-flight calls were discarded in these tables. The [injected tests](../Tests/ZirmetoCohereTests/CohereDraftTests.swift) cover a 480 ms speculative call with Stop 96 ms later. The result is discarded, all CPU is charged and closed speech waits 384 ms. A second test shows a 288 ms delay from an overlapping close that the quiet guard avoids. Mute, generation and source changes invalidate drafts. There is no path from a draft to recognition caches, speaker or language evidence, files or exports.

Any future product trial should start with the transcript visible, a healthy resource gate and closed speech fully caught up. Measure the selected style and cancellation on the target hardware before enabling speculative calls. Keep the ability to skip all of them.
