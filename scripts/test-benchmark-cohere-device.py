#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Offline unit tests for scripts/benchmark-cohere-device.py."""
import importlib.util
import io
import json
from pathlib import Path
import tarfile
import tempfile
import unittest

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
                        "fixtureSha256": "c" * 64,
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
                        "fixtureSha256": "e" * 64,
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
            with tarfile.open(archive, "w:gz") as tar:
                for rel, payload in [
                    ("transcribe.cpp-fcdf11ce/samples/fleurs-en.wav", b"FLEURS"),
                    ("transcribe.cpp-fcdf11ce/samples/jfk.wav", b"JFK"),
                    ("transcribe.cpp-fcdf11ce/README.md", b"ignored"),
                ]:
                    info = tarfile.TarInfo(rel)
                    info.size = len(payload)
                    tar.addfile(info, io.BytesIO(payload))
            dest = BENCH.extract_public_fixtures(archive, root / "fixtures")
            self.assertEqual((dest / "fleurs-en.wav").read_bytes(), b"FLEURS")
            self.assertEqual((dest / "jfk.wav").read_bytes(), b"JFK")
            self.assertFalse((dest / "README.md").exists())


if __name__ == "__main__":
    unittest.main()
