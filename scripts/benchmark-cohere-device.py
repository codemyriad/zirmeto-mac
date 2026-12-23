#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Record comparable Cohere Transcribe 2 Nano device timings through Zirmeto's Mac bridge.

Opt-in only: never runs or downloads models during routine CI. Reuses the existing
`ZirmetoCohereTests/nativeCohereDeviceBenchmark` Swift test harness, the unmodified
`ZirmetoCohereBridge` C bridge, and the shared `tools/benchmark_mac.py` measurement protocol
(pinned transcribe.cpp fcdf11ce public `samples/fleurs-en.wav` and `samples/jfk.wav`,
Nano Q4_K_M, auto language, Verbatim, word timestamps, 1 warm-up + >= 3 measured passes,
separate load timing, loaded Mach-O slice inspection, stability verification without
logging transcripts).
"""
from __future__ import annotations

import argparse
from datetime import datetime, timezone
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tarfile

ROOT = Path(__file__).resolve().parents[1]
PINNED_FIXTURES: dict[str, str] = {
    "fleurs-en.wav": "7835bd6ffb54ce38a2a9bcde3905ba424faed94d50a474f21a9cbe9209b869df",
    "jfk.wav": "59dfb9a4acb36fe2a2affc14bacbee2920ff435cb13cc314a08c13f66ba7860e",
}
REQUIRED_CLIPS = tuple(PINNED_FIXTURES.keys())
FORBIDDEN_REPORT_KEYS = frozenset({"text", "transcript", "words"})


def load_pins() -> dict:
    return json.loads((ROOT / "Cohere/pins.json").read_text(encoding="utf-8"))


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def default_backends(machine: str) -> str:
    return "metal,cpu" if machine == "arm64" else "cpu"


def parse_backends(raw: str) -> list[str]:
    tokens = [item.strip().lower() for item in raw.split(",") if item.strip()]
    if not tokens:
        raise ValueError("At least one backend must be specified")
    valid = {"metal", "cpu"}
    seen = []
    for token in tokens:
        if token not in valid:
            raise ValueError(f"Unsupported backend {token!r}; expected metal or cpu")
        if token not in seen:
            seen.append(token)
    return seen


def verify_fixtures(fixtures_dir: Path, expected_digests: dict[str, str] = PINNED_FIXTURES) -> None:
    for name, expected_sha in expected_digests.items():
        path = fixtures_dir / name
        if not path.is_file():
            raise ValueError(f"Missing public fixture {name} in {fixtures_dir}")
        actual_sha = sha256_file(path)
        if actual_sha != expected_sha:
            raise ValueError(
                f"Public fixture digest mismatch for {name} in {fixtures_dir}: "
                f"expected {expected_sha}, got {actual_sha}"
            )


def extract_public_fixtures(
    archive: Path,
    dest: Path,
    expected_digests: dict[str, str] = PINNED_FIXTURES,
) -> Path:
    dest.mkdir(parents=True, exist_ok=True)
    found: set[str] = set()
    with tarfile.open(archive) as tar:
        for member in tar.getmembers():
            if not member.isfile() or member.issym() or member.islnk():
                continue
            parts = Path(member.name).parts
            if len(parts) >= 3 and parts[-2] == "samples" and parts[-1] in expected_digests:
                clip_name = parts[-1]
                extracted = tar.extractfile(member)
                if extracted is None:
                    raise RuntimeError(f"Unable to read {member.name} from {archive}")
                payload = extracted.read()
                actual_sha = hashlib.sha256(payload).hexdigest()
                expected_sha = expected_digests[clip_name]
                if actual_sha != expected_sha:
                    raise ValueError(
                        f"Public fixture digest mismatch for {clip_name} in {archive}: "
                        f"expected {expected_sha}, got {actual_sha}"
                    )
                target = dest / clip_name
                tmp = dest / f".{clip_name}.tmp"
                tmp.write_bytes(payload)
                tmp.replace(target)
                found.add(clip_name)
    missing = [name for name in expected_digests if name not in found]
    if missing:
        raise RuntimeError(f"Pinned source archive missing public fixtures: {', '.join(missing)}")
    return dest


def verify_runtime(runtime_dir: Path, expected_pins: dict) -> None:
    dylib = runtime_dir / "libtranscribe.dylib"
    if not dylib.is_file():
        raise ValueError(f"Missing libtranscribe.dylib in {runtime_dir}")
    pins_path = runtime_dir / "pins.json"
    if not pins_path.is_file():
        raise ValueError(f"Missing pins.json in {runtime_dir}")
    try:
        runtime_pins = json.loads(pins_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise ValueError(f"Unreadable pins.json in {runtime_dir}: {exc}") from exc
    if runtime_pins != expected_pins:
        raise ValueError(
            f"Runtime pins.json in {runtime_dir} does not match checkout Cohere/pins.json"
        )
    hashes_path = runtime_dir / "unsigned-sha256.json"
    if not hashes_path.is_file():
        raise ValueError(f"Missing unsigned-sha256.json in {runtime_dir}")
    try:
        hashes = json.loads(hashes_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise ValueError(f"Unreadable unsigned-sha256.json in {runtime_dir}: {exc}") from exc
    if not isinstance(hashes, dict) or not isinstance(hashes.get("libtranscribe.dylib"), str):
        raise ValueError(f"Missing libtranscribe.dylib entry in {hashes_path}")
    for name, expected_sha in hashes.items():
        if Path(name).name != name or not isinstance(expected_sha, str):
            raise ValueError(f"Invalid entry {name!r} in {hashes_path}")
        target = runtime_dir / name
        if not target.is_file():
            raise ValueError(f"Missing runtime file {name} referenced by {hashes_path}")
        actual_sha = sha256_file(target)
        if actual_sha != expected_sha:
            raise ValueError(
                f"Runtime digest mismatch for {name} in {runtime_dir}: "
                f"expected {expected_sha}, got {actual_sha}"
            )


def ensure_runtime(runtime_arg: Path | None, cache: Path, allow_fetch: bool, pins: dict) -> Path:
    if runtime_arg is not None:
        resolved = runtime_arg.resolve()
        try:
            verify_runtime(resolved, pins)
        except ValueError as exc:
            raise SystemExit(str(exc)) from exc
        return resolved
    cached = (cache / "runtime").resolve()
    try:
        verify_runtime(cached, pins)
        return cached
    except ValueError as exc:
        if not allow_fetch:
            raise SystemExit(
                f"{exc}; pass --runtime <DIR> or --fetch to build it into {cached}"
            ) from exc
    subprocess.run(
        [
            sys.executable,
            str(ROOT / "scripts/fetch-cohere-runtime.py"),
            "--output",
            str(cached),
            "--cache",
            str((cache / "downloads").resolve()),
        ],
        cwd=ROOT,
        check=True,
    )
    try:
        verify_runtime(cached, pins)
    except ValueError as exc:
        raise SystemExit(str(exc)) from exc
    return cached


def ensure_fixtures(fixtures_arg: Path | None, cache: Path, allow_fetch: bool, pins: dict) -> Path:
    if fixtures_arg is not None:
        resolved = fixtures_arg.resolve()
        try:
            verify_fixtures(resolved)
        except ValueError as exc:
            raise SystemExit(str(exc)) from exc
        return resolved
    cached = (cache / "fixtures").resolve()
    try:
        verify_fixtures(cached)
        return cached
    except ValueError as exc:
        cached_error = exc
    downloads = (cache / "downloads").resolve()
    source_spec = pins["source"]
    archive = downloads / source_spec["name"]
    if archive.is_file() and sha256_file(archive) == source_spec["sha256"]:
        return extract_public_fixtures(archive, cached)
    if not allow_fetch:
        raise SystemExit(f"{cached_error}; pass --fixtures <DIR> or --fetch")
    downloads.mkdir(parents=True, exist_ok=True)
    spec = importlib.util.spec_from_file_location("fetch_whistle", ROOT / "scripts/fetch-whistle.py")
    fetch = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(fetch)
    archive = fetch.fetch(source_spec, downloads)
    return extract_public_fixtures(archive, cached)


def ensure_model(model_arg: Path | None, cache: Path, allow_fetch: bool, pins: dict) -> Path:
    filename = pins["model"]["filename"]
    if model_arg is not None:
        resolved = model_arg.resolve()
        if not (resolved / filename).is_file():
            raise SystemExit(f"Missing {filename} in {resolved}")
        return resolved
    model_root = (cache / "model-data").resolve()
    installed = model_root / "models" / pins["model"]["id"] / "current"
    if (installed / filename).is_file():
        return installed
    if not allow_fetch:
        raise SystemExit(
            f"Missing pinned Nano Q4_K_M model ({filename}); pass --model <DIR> or --fetch"
        )
    output = subprocess.check_output(
        [
            "swift",
            "run",
            "--disable-automatic-resolution",
            "zirmeto-model-fetch",
            "--output",
            str(model_root),
            "--cohere-nano",
        ],
        cwd=ROOT,
        text=True,
    ).strip().splitlines()
    if not output:
        raise RuntimeError("zirmeto-model-fetch did not print an installed model path")
    installed_path = Path(output[-1]).resolve()
    if not (installed_path / filename).is_file():
        raise RuntimeError(f"Expected {filename} in {installed_path}")
    return installed_path


def extract_report_from_output(stdout: str) -> dict:
    begin = "COHERE_DEVICE_BENCH_BEGIN"
    end = "COHERE_DEVICE_BENCH_END"
    start = stdout.find(begin)
    finish = stdout.find(end)
    if start == -1 or finish == -1 or finish <= start:
        raise ValueError("Benchmark JSON markers not found in test output")
    payload = stdout[start + len(begin):finish].strip()
    return json.loads(payload)


def _assert_no_forbidden_keys(node) -> None:
    if isinstance(node, dict):
        for key, value in node.items():
            if key in FORBIDDEN_REPORT_KEYS:
                raise ValueError(f"Forbidden transcript key {key!r} found in benchmark report")
            _assert_no_forbidden_keys(value)
    elif isinstance(node, list):
        for item in node:
            _assert_no_forbidden_keys(item)


def validate_report(report: dict, expected_backends: list[str], expected_clips: tuple[str, ...] = REQUIRED_CLIPS) -> None:
    if report.get("schemaVersion") != 1:
        raise ValueError(f"Unexpected schemaVersion: {report.get('schemaVersion')}")
    _assert_no_forbidden_keys(report)
    backends = report.get("backends")
    if not isinstance(backends, list) or len(backends) != len(expected_backends):
        raise ValueError("Backend result count does not match requested backends")
    for entry, expected in zip(backends, expected_backends):
        if entry.get("requestedBackend") != expected:
            raise ValueError(f"Expected requestedBackend={expected}, got {entry.get('requestedBackend')}")
        if not entry.get("loadedSlice"):
            raise ValueError("Missing loadedSlice in backend result")
        clips = entry.get("clips")
        if not isinstance(clips, list) or [c.get("name") for c in clips] != list(expected_clips):
            raise ValueError("Clip list does not match expected public fixtures")
        total_audio = sum(float(c["audioDurationMs"]) for c in clips)
        sum_median = sum(float(c["medianMs"]) for c in clips)
        if sum_median <= 0:
            raise ValueError("Non-positive sum of clip medians")
        expected_throughput = total_audio / sum_median
        if abs(float(entry["totalAudioDurationMs"]) - total_audio) > 1e-3:
            raise ValueError("totalAudioDurationMs mismatch")
        if abs(float(entry["sumClipMedianMs"]) - sum_median) > 1e-3:
            raise ValueError("sumClipMedianMs mismatch")
        if abs(float(entry["throughputX"]) - expected_throughput) > 1e-3:
            raise ValueError("throughputX arithmetic mismatch")
        for clip in clips:
            if not clip.get("stableAcrossPasses"):
                raise ValueError(f"Clip {clip.get('name')} was not stable across passes")
            if int(clip.get("measuredPasses", 0)) < 3:
                raise ValueError(f"Clip {clip.get('name')} has fewer than 3 measured passes")
            if not clip.get("outputSha256"):
                raise ValueError(f"Clip {clip.get('name')} missing outputSha256")
            if expected_clips == REQUIRED_CLIPS:
                expected_fixture_sha = PINNED_FIXTURES[clip["name"]]
                if clip.get("fixtureSha256") != expected_fixture_sha:
                    raise ValueError(
                        f"Clip {clip.get('name')} fixtureSha256 mismatch: "
                        f"expected {expected_fixture_sha}, got {clip.get('fixtureSha256')}"
                    )


def format_summary(report: dict) -> str:
    hw = report["hardware"]
    rt = report["runtime"]
    lines = [
        f"Hardware: {hw['chip']} ({hw['machine']}, {hw['modelIdentifier']}), "
        f"{hw['osName']} {hw['osVersion']} ({hw['osBuild']}), "
        f"{hw['physicalCores']}P/{hw['logicalCores']}L cores"
        + (" [Rosetta]" if hw.get("rosettaTranslated") else ""),
        f"Runtime: {rt['engine']} {rt['engineVersion']} ({rt['engineRevision'][:8]}), "
        f"model={rt['modelId']}, language={rt['language']}, style={rt['transcriptStyle']}, timestamps={rt['timestamps']}",
        "| Backend (req->actual) | Slice | Threads | Load ms | fleurs-en ms | jfk ms | Warm throughput |",
        "| --- | --- | ---: | ---: | ---: | ---: | ---: |",
    ]
    for entry in report["backends"]:
        clips = {c["name"]: c for c in entry["clips"]}
        fleurs = clips["fleurs-en.wav"]["medianMs"]
        jfk = clips["jfk.wav"]["medianMs"]
        lines.append(
            f"| {entry['requestedBackend']}->{entry['actualBackend']} "
            f"| {entry['loadedSlice']} "
            f"| {entry['actualThreads']}/{entry['requestedThreads']} "
            f"| {entry['loadMs']:.2f} "
            f"| {fleurs:.2f} "
            f"| {jfk:.2f} "
            f"| {entry['throughputX']:.2f}x |"
        )
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runtime", type=Path, help="directory containing libtranscribe.dylib")
    parser.add_argument("--model", type=Path, help="directory containing pinned cohere-transcribe-2.0-nano-Q4_K_M.gguf")
    parser.add_argument("--fixtures", type=Path, help="directory containing fleurs-en.wav and jfk.wav")
    parser.add_argument("--backends", help="comma-separated backends (default: metal,cpu on arm64; cpu on x86_64)")
    parser.add_argument("--passes", type=int, default=3, help="measured passes after 1 warm-up (minimum: 3)")
    parser.add_argument("--threads", type=int, default=4, help="requested CPU threads (default: 4)")
    parser.add_argument("--require-backend", action="store_true", help="fail if Metal falls back to CPU")
    parser.add_argument("--out", type=Path, help="output JSON path (default: build/cohere-bench/cohere-mac-<arch>-<ts>.json)")
    parser.add_argument("--cache", type=Path, default=ROOT / "build/cohere-bench", help="opt-in cache directory")
    parser.add_argument("--fetch", action="store_true", help="opt-in: build/fetch missing pinned runtime, fixtures, and model")
    args = parser.parse_args(argv)

    if sys.platform != "darwin":
        parser.error("this benchmark requires macOS")
    if args.passes < 3:
        parser.error("--passes must be at least 3")
    if not 1 <= args.threads <= 64:
        parser.error("--threads must be in [1, 64]")

    machine = platform.machine()
    backends_raw = args.backends or default_backends(machine)
    try:
        backends = parse_backends(backends_raw)
    except ValueError as exc:
        parser.error(str(exc))

    pins = load_pins()
    cache = args.cache.resolve()
    runtime_dir = ensure_runtime(args.runtime, cache, args.fetch, pins)
    fixtures_dir = ensure_fixtures(args.fixtures, cache, args.fetch, pins)
    model_dir = ensure_model(args.model, cache, args.fetch, pins)

    if args.out is not None:
        out_path = args.out.resolve()
    else:
        ts = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        out_path = (ROOT / "build/cohere-bench" / f"cohere-mac-{machine}-{ts}.json").resolve()
    out_path.parent.mkdir(parents=True, exist_ok=True)

    env = dict(
        os.environ,
        DO_NOT_TRACK="1",
        ORT_DISABLE_TELEMETRY="1",
        NEEDLE_TELEMETRY="0",
        ZIRMETO_COHERE_DEVICE_BENCH_RUNTIME=str(runtime_dir),
        ZIRMETO_COHERE_DEVICE_BENCH_MODEL=str(model_dir),
        ZIRMETO_COHERE_DEVICE_BENCH_FIXTURES=str(fixtures_dir),
        ZIRMETO_COHERE_DEVICE_BENCH_BACKENDS=",".join(backends),
        ZIRMETO_COHERE_DEVICE_BENCH_PASSES=str(args.passes),
        ZIRMETO_COHERE_DEVICE_BENCH_THREADS=str(args.threads),
        ZIRMETO_COHERE_DEVICE_BENCH_REQUIRE_BACKEND="1" if args.require_backend else "0",
        ZIRMETO_COHERE_DEVICE_BENCH_OUT=str(out_path),
    )

    process = subprocess.run(
        [
            "swift",
            "test",
            "--disable-automatic-resolution",
            "-j",
            "4",
            "--filter",
            "nativeCohereDeviceBenchmark",
        ],
        cwd=ROOT,
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    if process.returncode != 0:
        sys.stderr.write(process.stdout)
        return process.returncode

    if out_path.is_file():
        report = json.loads(out_path.read_text(encoding="utf-8"))
    else:
        report = extract_report_from_output(process.stdout)
        out_path.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n", encoding="utf-8")

    validate_report(report, backends)
    print(format_summary(report))
    print(f"JSON report written to {out_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
