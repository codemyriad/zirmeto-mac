#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Run the offline Cohere draft experiment on local, checksum-pinned public inputs."""
import argparse
from array import array
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import wave

ROOT = Path(__file__).resolve().parents[1]
GOLDEN = ROOT / "Tests/ZirmetoTranscriptionTests/Goldens/pipeline-resampled-16k.f32"
GOLDEN_SHA = "1fb2707f7556fd1d2431b29cfe15e2118cea334fe55278be8c47298833ff5263"
WAV = {
    "JFK": ("yogurt/app/resources/speed/clip.wav",
             "6d52be747c602a2161a275d0a22d17de361b0531a830526ebebe0ccd8495cd4b"),
    "Me": ("yogurt/app/e2e/fixtures/meeting-me.wav",
             "7403c33387b89971700f682745f130b97a10078e37b8d8296f77334b9f4499bd"),
    "Them": ("yogurt/app/e2e/fixtures/meeting-them.wav",
             "7ebfac1369856a44ca285a1e84bfa571684cc083294aa9ebd047bdad9dd1a2f6"),
    "A": ("cassini-browser-protocol/conformance/multistream/speech/a.wav",
             "0b1785dba56f22af426ccb25d318f7e103558fd40e1c3ab064b455dba2afae12"),
    "B": ("cassini-browser-protocol/conformance/multistream/speech/b.wav",
             "b705182467706b101089465062b82f3086ba99dc77d52ae7aabd6c58b8ba6bcb"),
    "C": ("cassini-browser-protocol/conformance/multistream/speech/c.wav",
             "08c932d132f7a1293cb8675f2589c01f1738fde12e2ece03850cbace19a92008"),
    "Italian": ("cassini-android/fixtures/audio/fleurs-it-short.wav",
             "645193ec85e7945fe992ca287bac0f2d233ea2f7a552f3b3344596adefe8fe40"),
}


def checked(path, expected):
    with path.open("rb") as source:
        data = source.read(4_000_001)
    if len(data) > 4_000_000 or hashlib.sha256(data).hexdigest() != expected:
        raise SystemExit(f"Unexpected public fixture: {path}")
    return data


def prepare(folder, extra):
    challenge = []
    if extra is None:
        (folder / "golden.f32").write_bytes(checked(GOLDEN, GOLDEN_SHA))
        names, pairs = ["golden"], [("golden", "golden", 3_584)]
    else:
        names = list(WAV)
        pairs = [("Me", "Them", 0), ("A", "B", 3_584), ("C", "Italian", 12_288),
                 ("JFK", "A", 48_128)]
        # Deliberately put a target one frame before a close on the other track,
        # then during another track's long turn. Keep these out of the ordinary mix.
        challenge = [("JFK", "A", 1_024), ("Italian", "C", 188_416)]
        for name, (path, expected) in WAV.items():
            raw = checked(extra / path, expected)
            with wave.open(io.BytesIO(raw)) as audio:
                if audio.getparams()[:3] != (1, 2, 16_000):
                    raise SystemExit(f"Expected 16 kHz, mono, signed PCM16: {path}")
                samples = array("h", audio.readframes(audio.getnframes()))
            data = array("f", (sample / 32768 for sample in samples))
            (folder / (name + ".f32")).write_bytes(data.tobytes())
    cases = {"single": [{"names": [name], "offsets": [0]} for name in names]}
    for group, examples in (("overlap", pairs), ("challenge", challenge)):
        cases[group] = [{"names": [a, b], "offsets": [0, offset]} for a, b, offset in examples]
    (folder / "cases.json").write_text(json.dumps(cases), encoding="utf-8")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runtime", type=Path, required=True, help="directory with libtranscribe.dylib")
    parser.add_argument("--model", type=Path, required=True, help="directory with the pinned Nano Q4_K_M GGUF")
    parser.add_argument("--vad", type=Path, required=True, help="directory with Silero and ONNX Runtime")
    parser.add_argument("--fixtures-root", type=Path, help="parent of yogurt, cassini-android and cassini-browser-protocol")
    parser.add_argument("--cpu", action="store_true", help="request CPU instead of Metal")
    parser.add_argument("--slowdown", type=float, default=1, help="multiply measured call times on the replay clock")
    args = parser.parse_args()
    if sys.platform != "darwin" or sys.byteorder != "little":
        parser.error("this native run requires macOS")
    if not 1 <= args.slowdown <= 100:
        parser.error("--slowdown must be in [1, 100]")
    with tempfile.TemporaryDirectory(prefix="cohere-drafts-") as work:
        prepare(Path(work), args.fixtures_root)
        chip = subprocess.check_output(["sysctl", "-n", "machdep.cpu.brand_string"], text=True).strip()
        print(f"DRAFT chip={chip} slowdown={args.slowdown} source={'seven' if args.fixtures_root else 'golden'}", flush=True)
        env = dict(os.environ, DO_NOT_TRACK="1", ORT_DISABLE_TELEMETRY="1", NEEDLE_TELEMETRY="0",
                   ZIRMETO_DRAFT_RUNTIME=str(args.runtime.resolve()), ZIRMETO_DRAFT_MODEL=str(args.model.resolve()),
                   ZIRMETO_DRAFT_VAD=str(args.vad.resolve()), ZIRMETO_DRAFT_FIXTURES=work,
                   ZIRMETO_DRAFT_SLOWDOWN=str(args.slowdown), ZIRMETO_DRAFT_CPU="1" if args.cpu else "0")
        process = subprocess.run(["swift", "test", "--disable-automatic-resolution", "-j", "4", "--filter",
                                  "nativeCohereDraftBenchmark"], cwd=ROOT, env=env, stdout=subprocess.PIPE,
                                 stderr=subprocess.STDOUT, text=True)
        print(process.stdout, end="")
        process.check_returncode()
        for group in (("single", "overlap", "challenge") if args.fixtures_root else ("single", "overlap")):
            if process.stdout.count(f"DRAFT {group} ") != 5:
                raise SystemExit(f"Missing measurements for {group}")


if __name__ == "__main__":
    main()
