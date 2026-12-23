#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Offline unit tests for scripts/b19-acceptance-summary.py."""
from __future__ import annotations

import importlib.util
import io
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
SPEC = importlib.util.spec_from_file_location('b19_acceptance_summary', ROOT / 'scripts/b19-acceptance-summary.py')
assert SPEC and SPEC.loader
MOD = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MOD)


SAMPLE_PAYLOAD = {
    'testNodes': [
        {
            'nodeType': 'Test Suite',
            'name': 'D1198MeetingListTests',
            'children': [
                {'nodeType': 'Test Case', 'name': 'testCardsLineUp', 'result': 'Failed', 'durationInSeconds': 12.4},
                {'nodeType': 'Test Case', 'name': 'testPassCase', 'result': 'Passed', 'durationInSeconds': 3.2},
            ],
        },
        {
            'nodeType': 'Test Suite',
            'name': 'D1200MeetingAndRecordingPageTests',
            'children': [
                {'nodeType': 'Test Case', 'name': 'testNoGreyBlock', 'result': 'Expected Failure', 'durationInSeconds': 5.0},
            ],
        },
    ]
}


class FakeHTTPResponse:
    def __init__(self, payload: object, headers: dict[str, str] | None = None):
        self._raw = json.dumps(payload).encode('utf-8')
        self.headers = headers or {}

    def read(self) -> bytes:
        return self._raw

    def __enter__(self) -> 'FakeHTTPResponse':
        return self

    def __exit__(self, *args: object) -> None:
        return None


class B19AcceptanceSummaryTests(unittest.TestCase):
    def test_extract_and_format_failure_summary_includes_sw_vers_and_todo_note(self) -> None:
        tests = MOD.extract_tests(SAMPLE_PAYLOAD)
        self.assertEqual(len(tests), 3)
        md, failed = MOD.format_summary(
            tests,
            os_version='27.2.1',
            os_build='27C81',
            xcode_version='Xcode 27.0 Build version 27A100',
            runner_name='scw32-mac-gui-1',
            artifact_name='b19-acceptance-screenshots-macos27.2.1',
            commit_sha='abcdef1234567890',
            run_url='https://github.com/codemyriad/zirmeto-mac/actions/runs/12345',
            collapsible_table=True,
        )
        self.assertEqual(len(failed), 1)
        self.assertEqual(failed[0][:2], ('D1198MeetingListTests', 'testCardsLineUp'))
        self.assertIn(MOD.COMMENT_MARKER, md)
        self.assertIn('macOS 27.2.1 (27C81)', md)
        self.assertIn('Xcode 27.0 Build version 27A100', md)
        self.assertIn('b19-acceptance-screenshots-macos27.2.1', md)
        self.assertIn('1 of 3 tests failed', md)
        self.assertIn('D-1198 and D-1199', md)
        self.assertIn('`D1198MeetingListTests.testCardsLineUp` (Failed)', md)
        self.assertIn('<details><summary>All 3 tests</summary>', md)

    def test_format_all_passing_summary(self) -> None:
        passing = [
            ('D1196BluetoothUITests', 'testOne', 'Passed', 1.5),
            ('D1200MeetingAndRecordingPageTests', 'testTwo', 'Expected Failure', 2.0),
        ]
        md, failed = MOD.format_summary(
            passing,
            os_version='27.2.1',
            os_build='',
            xcode_version='Xcode 27.0',
            runner_name='scw32-mac-gui-1',
            artifact_name='b19-acceptance-screenshots-macos27.2.1',
            commit_sha='12345678',
            run_url='',
            collapsible_table=False,
        )
        self.assertEqual(failed, [])
        self.assertIn('All 2 tests passed', md)
        self.assertNotIn('<details>', md)

    def test_upsert_creates_comment_when_none_exists(self) -> None:
        calls: list[tuple[str, str, dict | None]] = []

        def fake_urlopen(req, timeout=30):
            body = json.loads(req.data.decode('utf-8')) if req.data else None
            calls.append((req.get_method(), req.full_url, body))
            if req.get_method() == 'GET':
                return FakeHTTPResponse([{'id': 1, 'body': 'unrelated comment'}])
            return FakeHTTPResponse({'id': 42})

        with mock.patch.object(MOD.urllib.request, 'urlopen', side_effect=fake_urlopen):
            res = MOD.upsert_pr_comment(
                repo='codemyriad/zirmeto-mac',
                pr_number='361',
                token='tok',
                body=f'{MOD.COMMENT_MARKER}\nhello',
            )
        self.assertEqual(res, 'created:42')
        self.assertEqual([c[0] for c in calls], ['GET', 'POST'])
        self.assertTrue(calls[1][1].endswith('/repos/codemyriad/zirmeto-mac/issues/361/comments'))

    def test_upsert_updates_existing_sticky_comment_across_pages(self) -> None:
        calls: list[tuple[str, str, dict | None]] = []

        def fake_urlopen(req, timeout=30):
            body = json.loads(req.data.decode('utf-8')) if req.data else None
            calls.append((req.get_method(), req.full_url, body))
            if req.get_method() == 'GET' and 'page=2' not in req.full_url:
                return FakeHTTPResponse(
                    [{'id': 1, 'body': 'first page'}],
                    headers={'Link': '<https://api.github.com/repos/codemyriad/zirmeto-mac/issues/361/comments?page=2>; rel="next"'},
                )
            if req.get_method() == 'GET':
                return FakeHTTPResponse([{'id': 99, 'body': f'{MOD.COMMENT_MARKER}\nold'}])
            return FakeHTTPResponse({'id': 99})

        with mock.patch.object(MOD.urllib.request, 'urlopen', side_effect=fake_urlopen):
            res = MOD.upsert_pr_comment(
                repo='codemyriad/zirmeto-mac',
                pr_number='361',
                token='tok',
                body=f'{MOD.COMMENT_MARKER}\nnew',
            )
        self.assertEqual(res, 'updated:99')
        self.assertEqual([c[0] for c in calls], ['GET', 'GET', 'PATCH'])
        self.assertTrue(calls[2][1].endswith('/repos/codemyriad/zirmeto-mac/issues/comments/99'))

    def test_main_writes_step_summary_and_skips_pr_comment_without_pr_number(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            results_json = Path(tmp) / 'results.json'
            summary_file = Path(tmp) / 'summary.md'
            results_json.write_text(json.dumps(SAMPLE_PAYLOAD), encoding='utf-8')
            env = {
                'GITHUB_STEP_SUMMARY': str(summary_file),
                'GITHUB_REPOSITORY': 'codemyriad/zirmeto-mac',
                'GITHUB_SHA': 'deadbeef1234',
                'GITHUB_RUN_ID': '9876',
                'RUNNER_NAME': 'scw32-mac-gui-1',
            }
            stdout = io.StringIO()
            with mock.patch.dict(os.environ, env, clear=False), mock.patch('sys.stdout', stdout):
                rc = MOD.main([
                    '--results-json', str(results_json),
                    '--os-version', '27.2.1',
                    '--os-build', '27C81',
                    '--xcode-version', 'Xcode 27.0',
                    '--artifact-name', 'b19-acceptance-screenshots-macos27.2.1',
                ])
            self.assertEqual(rc, 0)
            written = summary_file.read_text(encoding='utf-8')
            self.assertIn('macOS 27.2.1 (27C81)', written)
            self.assertIn('::warning::Beta 19 acceptance (macOS 27.2.1) failed (1):', stdout.getvalue())


if __name__ == '__main__':
    unittest.main()
