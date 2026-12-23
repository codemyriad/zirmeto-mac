#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Offline unit tests for scripts/benchmark-cohere-device.py."""
import copy
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import struct
import tarfile
import tempfile
import unittest
from unittest import mock
import wave

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location(
    "benchmark_cohere_device", ROOT / "scripts/benchmark-cohere-device.py"
)
BENCH = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(BENCH)


def sample_report() -> dict:
    return {
        "schemaVersion": 1,
        "protocolName": "zirmeto-cohere-device-benchmark-v1",
        "recordedAtUtc": "2026-12-21T20:00:00Z",
        "hardware": {
            "platform": "macos",
            "chip": "Apple M4",
            "machine": "arm64",
            "modelIdentifier": "Mac16,10",
            "osName": "macOS",
            "osVersion": "27.0.1",
            "osBuild": "26A434",
            "physicalCores": 10,
            "logicalCores": 10,
            "physicalMemoryBytes": 17179869184,
            "rosettaTranslated": False,
        },
        "runtime": {
            "engine": "transcribe.cpp",
            "engineVersion": "0.6.0",
            "engineRevision": "fcdf11ce393741db1bf7a84c9d3b6d74c6684866",
            "patches": [],
            "librarySha256": "a" * 64,
            "runtimeIdentity": "0.6.0@" + "a" * 64,
            "modelId": "cohere-transcribe-2-nano-q4km-v1",
            "modelFilename": "cohere-transcribe-2.0-nano-Q4_K_M.gguf",
            "modelSha256": "b" * 64,
            "language": "auto",
            "transcriptStyle": "verbatim",
            "timestamps": "word",
        },
        "backends": [
            {
                "requestedBackend": "metal",
                "actualBackend": "metal",
                "backendMatchedRequest": True,
                "loadedSlice": "arm64",
                "requestedThreads": 4,
                "actualThreads": 4,
                "loadMs": 120.0,
                "clips": [
                    {
                        "name": "fleurs-en.wav",
                        "fixtureSha256": BENCH.PINNED_FIXTURES["fleurs-en.wav"],
                        "sampleRateHz": 16000,
                        "sampleCount": 168960,
                        "audioDurationMs": 10560.0,
                        "warmupPasses": 1,
                        "measuredPasses": 3,
                        "passDurationsMs": [45.0, 50.0, 55.0],
                        "medianMs": 50.0,
                        "wordCount": 19,
                        "outputSha256": "d" * 64,
                        "status": 0,
                        "stableAcrossPasses": True,
                    },
                    {
                        "name": "jfk.wav",
                        "fixtureSha256": BENCH.PINNED_FIXTURES["jfk.wav"],
                        "sampleRateHz": 16000,
                        "sampleCount": 176000,
                        "audioDurationMs": 11000.0,
                        "warmupPasses": 1,
                        "measuredPasses": 3,
                        "passDurationsMs": [58.0, 60.0, 62.0],
                        "medianMs": 60.0,
                        "wordCount": 22,
                        "outputSha256": "f" * 64,
                        "status": 0,
                        "stableAcrossPasses": True,
                    },
                ],
                "totalAudioDurationMs": 21560.0,
                "sumClipMedianMs": 110.0,
                "throughputX": 21560.0 / 110.0,
            }
        ],
    }


class BenchmarkCohereDeviceTests(unittest.TestCase):
    def test_default_and_parse_backends(self):
        self.assertEqual(BENCH.default_backends("arm64"), "metal,cpu")
        self.assertEqual(BENCH.default_backends("x86_64"), "cpu")
        self.assertEqual(BENCH.parse_backends("metal, cpu, metal"), ["metal", "cpu"])
        with self.assertRaises(ValueError):
            BENCH.parse_backends("cuda")
        with self.assertRaises(ValueError):
            BENCH.parse_backends("")

    def test_validate_and_format_report(self):
        report = sample_report()
        BENCH.validate_report(report, ["metal"])
        summary = BENCH.format_summary(report)
        self.assertIn("Apple M4", summary)
        self.assertIn("metal->metal", summary)
        self.assertIn("196.00x", summary)

    def test_validate_rejects_transcript_leak_and_bad_math(self):
        leaked = sample_report()
        leaked["backends"][0]["clips"][0]["text"] = "should never appear"
        with self.assertRaises(ValueError):
            BENCH.validate_report(leaked, ["metal"])

        bad_math = sample_report()
        bad_math["backends"][0]["throughputX"] = 999.0
        with self.assertRaises(ValueError):
            BENCH.validate_report(bad_math, ["metal"])

        unstable = sample_report()
        unstable["backends"][0]["clips"][0]["stableAcrossPasses"] = False
        with self.assertRaises(ValueError):
            BENCH.validate_report(unstable, ["metal"])

        bad_fixture = sample_report()
        bad_fixture["backends"][0]["clips"][0]["fixtureSha256"] = "0" * 64
        with self.assertRaises(ValueError):
            BENCH.validate_report(bad_fixture, ["metal"])

    def test_extract_report_from_markers(self):
        report = sample_report()
        stdout = (
            "Test Suite started\n"
            "COHERE_DEVICE_BENCH_BEGIN\n"
            + json.dumps(report)
            + "\nCOHERE_DEVICE_BENCH_END\n"
            "Test Suite passed\n"
        )
        extracted = BENCH.extract_report_from_output(stdout)
        self.assertEqual(extracted, report)

    def test_extract_public_fixtures_from_archive(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            archive = root / "transcribe.tar.gz"
            expected = {
                "fleurs-en.wav": hashlib.sha256(b"FLEURS").hexdigest(),
                "jfk.wav": hashlib.sha256(b"JFK").hexdigest(),
            }
            with tarfile.open(archive, "w:gz") as tar:
                for rel, payload in [
                    ("transcribe.cpp-fcdf11ce/samples/fleurs-en.wav", b"FLEURS"),
                    ("transcribe.cpp-fcdf11ce/samples/jfk.wav", b"JFK"),
                    ("transcribe.cpp-fcdf11ce/README.md", b"ignored"),
                ]:
                    info = tarfile.TarInfo(rel)
                    info.size = len(payload)
                    tar.addfile(info, io.BytesIO(payload))
            dest = BENCH.extract_public_fixtures(archive, root / "fixtures", expected_digests=expected)
            self.assertEqual((dest / "fleurs-en.wav").read_bytes(), b"FLEURS")
            self.assertEqual((dest / "jfk.wav").read_bytes(), b"JFK")
            self.assertFalse((dest / "README.md").exists())
            # Against real pinned digests, synthetic archive payloads must be rejected.
            with self.assertRaises(ValueError):
                BENCH.extract_public_fixtures(archive, root / "pinned-fixtures")

    @staticmethod
    def _write_runtime(directory: Path, pins: dict, dylib_bytes: bytes = b"fake-dylib") -> None:
        directory.mkdir(parents=True, exist_ok=True)
        (directory / "libtranscribe.dylib").write_bytes(dylib_bytes)
        (directory / "pins.json").write_text(json.dumps(pins, indent=2) + "\n", encoding="utf-8")
        digest = hashlib.sha256(dylib_bytes).hexdigest()
        (directory / "unsigned-sha256.json").write_text(
            json.dumps({"libtranscribe.dylib": digest}, indent=2) + "\n",
            encoding="utf-8",
        )

    @staticmethod
    def _make_valid_wav(samples: list[int]) -> bytes:
        buf = io.BytesIO()
        with wave.open(buf, "wb") as wav:
            wav.setnchannels(1)
            wav.setsampwidth(2)
            wav.setframerate(16000)
            wav.writeframes(struct.pack(f"<{len(samples)}h", *samples))
        return buf.getvalue()

    def test_verify_and_ensure_runtime_rejects_previous_patch_set_and_rebuilds_stale_cache(self):
        current_pins = BENCH.load_pins()
        self.assertEqual(current_pins["version"], "0.6.0")
        self.assertGreater(len(current_pins["patches"]), 1)

        # The earlier 0.6.0 runtime had just the first patch.
        previous_pins = copy.deepcopy(current_pins)
        previous_pins["patches"] = [current_pins["patches"][0]]

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cache = root / "cache"
            explicit = root / "explicit-runtime"

            # Valid current runtime is accepted.
            self._write_runtime(explicit, current_pins, b"current-dylib")
            self.assertEqual(
                BENCH.ensure_runtime(explicit, cache, allow_fetch=False, pins=current_pins),
                explicit.resolve(),
            )

            # Tampered dylib against unsigned-sha256.json is rejected.
            (explicit / "libtranscribe.dylib").write_bytes(b"tampered-dylib")
            with self.assertRaises(SystemExit):
                BENCH.ensure_runtime(explicit, cache, allow_fetch=False, pins=current_pins)

            # Even a runtime missing only the last patch is stale.
            missing_last = copy.deepcopy(current_pins)
            missing_last["patches"].pop()
            self._write_runtime(explicit, missing_last, b"current-dylib")
            with self.assertRaises(ValueError):
                BENCH.verify_runtime(explicit, current_pins)

            # Previous 1-patch 0.6.0 runtime is rejected as explicit --runtime even with --fetch.
            self._write_runtime(explicit, previous_pins, b"old-dylib")
            with self.assertRaises(ValueError):
                BENCH.verify_runtime(explicit, current_pins)
            with self.assertRaises(SystemExit):
                BENCH.ensure_runtime(explicit, cache, allow_fetch=True, pins=current_pins)

            # Missing metadata (bare libtranscribe.dylib) is rejected.
            bare = root / "bare-runtime"
            bare.mkdir()
            (bare / "libtranscribe.dylib").write_bytes(b"bare-dylib")
            with self.assertRaises(SystemExit):
                BENCH.ensure_runtime(bare, cache, allow_fetch=False, pins=current_pins)

            # Stale cached runtime with previous 1-patch set is rejected without --fetch...
            cached = cache / "runtime"
            self._write_runtime(cached, previous_pins, b"stale-cached-dylib")
            with self.assertRaises(SystemExit):
                BENCH.ensure_runtime(None, cache, allow_fetch=False, pins=current_pins)

            # ...and rebuilt when --fetch is supplied.
            rebuilt_calls = []

            def fake_run(cmd, cwd=None, check=False):
                rebuilt_calls.append(cmd)
                self._write_runtime(cached, current_pins, b"rebuilt-dylib")
                return mock.Mock(returncode=0)

            with mock.patch.object(BENCH.subprocess, "run", side_effect=fake_run):
                result = BENCH.ensure_runtime(None, cache, allow_fetch=True, pins=current_pins)
            self.assertEqual(result, cached.resolve())
            self.assertEqual(len(rebuilt_calls), 1)
            self.assertIn("fetch-cohere-runtime.py", rebuilt_calls[0][1])

    def test_ensure_fixtures_rejects_substituted_wavs(self):
        pins = BENCH.load_pins()
        substituted_fleurs = self._make_valid_wav([0, 1000, -1000, 0])
        substituted_jfk = self._make_valid_wav([500, -500, 250, -250])

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cache = root / "cache"
            explicit = root / "explicit-fixtures"
            explicit.mkdir()
            (explicit / "fleurs-en.wav").write_bytes(substituted_fleurs)
            (explicit / "jfk.wav").write_bytes(substituted_jfk)

            # Explicitly supplied substituted WAVs are rejected with or without --fetch.
            with self.assertRaises(ValueError):
                BENCH.verify_fixtures(explicit)
            with self.assertRaises(SystemExit):
                BENCH.ensure_fixtures(explicit, cache, allow_fetch=False, pins=pins)
            with self.assertRaises(SystemExit):
                BENCH.ensure_fixtures(explicit, cache, allow_fetch=True, pins=pins)

            # Cached substituted WAVs are rejected without --fetch.
            cached = cache / "fixtures"
            cached.mkdir(parents=True)
            (cached / "fleurs-en.wav").write_bytes(substituted_fleurs)
            (cached / "jfk.wav").write_bytes(substituted_jfk)
            with self.assertRaises(SystemExit):
                BENCH.ensure_fixtures(None, cache, allow_fetch=False, pins=pins)

            # With --fetch, substituted cached WAVs are not trusted; fetch/extract is attempted.
            with mock.patch.object(
                BENCH,
                "extract_public_fixtures",
                side_effect=ValueError("re-extract triggered"),
            ) as mocked_extract, mock.patch.object(
                BENCH.importlib.util, "spec_from_file_location"
            ) as mocked_spec:
                fake_mod = mock.Mock()
                fake_mod.fetch.return_value = root / "fake.tar.gz"
                spec_obj = mock.Mock()
                spec_obj.loader = mock.Mock()
                mocked_spec.return_value = spec_obj
                with mock.patch.object(
                    BENCH.importlib.util, "module_from_spec", return_value=fake_mod
                ):
                    with self.assertRaisesRegex(ValueError, "re-extract triggered"):
                        BENCH.ensure_fixtures(None, cache, allow_fetch=True, pins=pins)
                mocked_extract.assert_called_once()


if __name__ == "__main__":
    unittest.main()
