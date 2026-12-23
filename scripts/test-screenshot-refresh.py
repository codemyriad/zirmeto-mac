#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Offline deterministic checks for nightly screenshot refresh wiring (D-1138 / D-1241)."""
from __future__ import annotations

import hashlib
import importlib.util
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent
REFRESH_DIR = ROOT / ".github/screenshot-refresh"
WORKFLOW_PATH = ROOT / ".github/workflows/screenshot-refresh.yml"
SETUP_ACTION_PATH = ROOT / ".github/actions/screenshot-refresh-setup/action.yml"
SCRIPT_PATH = ROOT / "scripts/screenshot-refresh.sh"
SHOTS_DIR = ROOT / "docs/screenshots"

STUB_RENDERER = r"""
import os
import sys
from pathlib import Path

assert os.environ.get("ZIRMETO_LOCAL_WORKFLOW_TESTS") == "1", "Missing opt-in env"
app = Path(sys.argv[1])
board = sys.argv[2]
assert app.is_dir(), app
out = Path(sys.argv[sys.argv.index("--output") + 1])
fail_board = os.environ.get("STUB_FAIL_BOARD", "")
if board == fail_board:
    print(f"simulated failure on {board}", file=sys.stderr)
    sys.exit(2)
out.parent.mkdir(parents=True, exist_ok=True)
out.write_bytes(b"\x89PNG\r\n\x1a\n" + f"rendered:{board}".encode("utf-8"))
"""


def _load_refresh_gate():
    spec = importlib.util.spec_from_file_location("refresh_gate", REFRESH_DIR / "refresh_gate.py")
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _script_boards() -> list[str]:
    text = SCRIPT_PATH.read_text(encoding="utf-8")
    match = re.search(r"(?ms)^BOARDS=\(\n(.*?)\n\)", text)
    assert match, "BOARDS array not found in scripts/screenshot-refresh.sh"
    return [line.strip() for line in match.group(1).splitlines() if line.strip() and not line.strip().startswith("#")]


class ScreenshotRefreshPinsAndWiring(unittest.TestCase):
    def test_vendored_files_match_sha256sums_verbatim(self):
        sums_path = REFRESH_DIR / "SHA256SUMS"
        self.assertTrue(sums_path.is_file(), "Missing .github/screenshot-refresh/SHA256SUMS")
        entries: dict[str, str] = {}
        for line in sums_path.read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if not line:
                continue
            digest, name = line.split()
            entries[name] = digest

        expected_targets = {
            "apps.json": REFRESH_DIR / "apps.json",
            "refresh_gate.py": REFRESH_DIR / "refresh_gate.py",
            "screenshot-refresh.yml": WORKFLOW_PATH,
        }
        self.assertEqual(set(entries), set(expected_targets))
        for name, path in expected_targets.items():
            with self.subTest(file=name):
                self.assertTrue(path.is_file(), f"Missing vendored file: {path}")
                actual = hashlib.sha256(path.read_bytes()).hexdigest()
                self.assertEqual(actual, entries[name], f"SHA-256 mismatch for {name}")

    def test_apps_json_and_workflow_wiring_for_mac(self):
        gate = _load_refresh_gate()
        config = gate.load_config(str(REFRESH_DIR / "apps.json"))
        app_id, app = gate.app_for(config, "codemyriad/zirmeto-mac")
        self.assertEqual(app_id, "mac")
        self.assertEqual(app["shots"], ["docs/screenshots"])
        self.assertEqual(app["command"], "scripts/screenshot-refresh.sh")
        self.assertEqual(app["runs_on"], ["macos-15"])
        self.assertGreaterEqual(app["timeout_minutes"], 1)
        self.assertLessEqual(app["timeout_minutes"], 360)

        self.assertTrue(SCRIPT_PATH.is_file())
        self.assertTrue(os.access(SCRIPT_PATH, os.X_OK), "scripts/screenshot-refresh.sh must be executable")
        syntax = subprocess.run(["bash", "-n", str(SCRIPT_PATH)], capture_output=True, text=True)
        self.assertEqual(syntax.returncode, 0, syntax.stderr)

        self.assertTrue(SETUP_ACTION_PATH.is_file())
        action_text = SETUP_ACTION_PATH.read_text(encoding="utf-8")
        for needle in (
            "using: composite",
            "scripts/ci-select-xcode.sh",
            "brew install cmake xcodegen displayplacer",
            "scripts/fetch-sparkle.py",
            "scripts/hosted-display.py",
        ):
            self.assertIn(needle, action_text)

    def test_script_boards_cover_all_committed_screenshots(self):
        committed = sorted(p.stem for p in SHOTS_DIR.glob("*.png"))
        boards = sorted(_script_boards())
        self.assertTrue(committed, "Expected committed PNGs under docs/screenshots/")
        self.assertEqual(boards, committed)

    def test_refresh_script_regenerates_in_place_and_removes_obsolete(self):
        boards = _script_boards()
        with tempfile.TemporaryDirectory(prefix="zirmeto-shot-refresh-test-") as tmp:
            root = Path(tmp)
            fake_app = root / "Zirmeto.app"
            fake_app.mkdir()
            renderer = root / "stub_renderer.py"
            renderer.write_text(STUB_RENDERER, encoding="utf-8")
            shots = root / "shots"
            shots.mkdir()
            (shots / "library.png").write_bytes(b"stale")
            (shots / "obsolete.png").write_bytes(b"old")
            (shots / "obsolete-dir").mkdir()
            (shots / "obsolete-dir" / "nested.png").write_bytes(b"nested")

            env = dict(
                os.environ,
                ZIRMETO_PYTHON=sys.executable,
                ZIRMETO_SCREENSHOT_APP=str(fake_app),
                ZIRMETO_SCREENSHOT_RENDERER=str(renderer),
                ZIRMETO_SCREENSHOT_OUT_DIR=str(shots),
            )
            done = subprocess.run([str(SCRIPT_PATH)], env=env, capture_output=True, text=True)
            self.assertEqual(done.returncode, 0, done.stderr)

            actual_names = sorted(p.name for p in shots.iterdir())
            self.assertEqual(actual_names, sorted(f"{b}.png" for b in boards))
            for board in boards:
                self.assertEqual((shots / f"{board}.png").read_bytes(), b"\x89PNG\r\n\x1a\n" + f"rendered:{board}".encode("utf-8"))

    def test_refresh_script_exits_nonzero_and_preserves_existing_on_failure(self):
        with tempfile.TemporaryDirectory(prefix="zirmeto-shot-refresh-fail-") as tmp:
            root = Path(tmp)
            fake_app = root / "Zirmeto.app"
            fake_app.mkdir()
            renderer = root / "stub_renderer.py"
            renderer.write_text(STUB_RENDERER, encoding="utf-8")
            shots = root / "shots"
            shots.mkdir()
            (shots / "library.png").write_bytes(b"original-library")
            (shots / "obsolete.png").write_bytes(b"keep-on-failure")

            env = dict(
                os.environ,
                ZIRMETO_PYTHON=sys.executable,
                ZIRMETO_SCREENSHOT_APP=str(fake_app),
                ZIRMETO_SCREENSHOT_RENDERER=str(renderer),
                ZIRMETO_SCREENSHOT_OUT_DIR=str(shots),
                STUB_FAIL_BOARD="meeting",
            )
            done = subprocess.run([str(SCRIPT_PATH)], env=env, capture_output=True, text=True)
            self.assertNotEqual(done.returncode, 0)
            self.assertIn("simulated failure on meeting", done.stderr)
            self.assertEqual((shots / "library.png").read_bytes(), b"original-library")
            self.assertEqual((shots / "obsolete.png").read_bytes(), b"keep-on-failure")

    def test_refresh_script_rejects_missing_app_bundle(self):
        with tempfile.TemporaryDirectory(prefix="zirmeto-shot-refresh-missing-") as tmp:
            env = dict(
                os.environ,
                ZIRMETO_PYTHON=sys.executable,
                ZIRMETO_SCREENSHOT_APP=str(Path(tmp) / "Missing.app"),
                ZIRMETO_SCREENSHOT_OUT_DIR=str(Path(tmp) / "shots"),
            )
            done = subprocess.run([str(SCRIPT_PATH)], env=env, capture_output=True, text=True)
            self.assertNotEqual(done.returncode, 0)
            self.assertIn("Zirmeto.app not found", done.stderr)

    def test_vendored_refresh_gate_cli_runs_isolated(self):
        with tempfile.TemporaryDirectory(prefix="zirmeto-shot-gate-cli-") as tmp:
            repo = Path(tmp) / "repo"
            repo.mkdir()
            def git(*args: str):
                subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True, text=True)
            git("init", "-b", "main")
            git("config", "user.name", "Test")
            git("config", "user.email", "test@example.invalid")
            (repo / "docs/screenshots").mkdir(parents=True)
            (repo / "docs/screenshots/library.png").write_bytes(b"v1")
            (repo / "scripts").mkdir(parents=True)
            (repo / "scripts/screenshot-refresh.sh").write_text("#!/bin/sh\n", encoding="utf-8")
            git("add", ".")
            git("commit", "-m", "initial screenshots")

            done = subprocess.run(
                [
                    sys.executable, "-I", str(REFRESH_DIR / "refresh_gate.py"),
                    "--repo", str(repo),
                    "--repository", "codemyriad/zirmeto-mac",
                    "check",
                ],
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertIn('"run": false', done.stdout)

            (repo / "Zirmeto").mkdir()
            (repo / "Zirmeto/View.swift").write_text("// ui change\n", encoding="utf-8")
            git("add", "Zirmeto/View.swift")
            git("commit", "-m", "ui change")
            done2 = subprocess.run(
                [
                    sys.executable, "-I", str(REFRESH_DIR / "refresh_gate.py"),
                    "--repo", str(repo),
                    "--repository", "codemyriad/zirmeto-mac",
                    "check",
                ],
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertIn('"run": true', done2.stdout)


if __name__ == "__main__":
    unittest.main()
