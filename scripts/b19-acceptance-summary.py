#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Format Beta 19 acceptance results with sw_vers and upsert a sticky PR comment."""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.request
from pathlib import Path

COMMENT_MARKER = '<!-- b19-acceptance-new-os-summary -->'
API_BASE = 'https://api.github.com'
PASSING_RESULTS = frozenset({'Passed', 'Expected Failure', 'Skipped'})


def extract_tests(payload: dict) -> list[tuple[str, str, str, float]]:
    tests: list[tuple[str, str, str, float]] = []

    def walk(node: dict, suite: str = '') -> None:
        kind = node.get('nodeType')
        if kind == 'Test Suite':
            suite = node.get('name', suite)
        elif kind == 'Test Case':
            tests.append((
                suite,
                node.get('name', '?'),
                node.get('result', '?'),
                float(node.get('durationInSeconds') or 0.0),
            ))
        for child in node.get('children', []):
            walk(child, suite)

    for node in payload.get('testNodes', []):
        walk(node)
    return tests


def load_results_from_xcresult(xcresult_path: Path) -> dict:
    proc = subprocess.run(
        ['xcrun', 'xcresulttool', 'get', 'test-results', 'tests', '--path', str(xcresult_path)],
        capture_output=True,
        text=True,
        timeout=120,
        check=True,
    )
    return json.loads(proc.stdout)


def format_summary(
    tests: list[tuple[str, str, str, float]],
    *,
    os_version: str,
    os_build: str,
    xcode_version: str,
    runner_name: str,
    artifact_name: str,
    commit_sha: str,
    run_url: str,
    collapsible_table: bool,
) -> tuple[str, list[tuple[str, str, str, float]]]:
    failed = [t for t in tests if t[2] not in PASSING_RESULTS]
    os_label = f'macOS {os_version}' if os_version else 'macOS'
    if os_build:
        os_label = f'{os_label} ({os_build})'
    env_parts = [os_label]
    if xcode_version:
        env_parts.append(xcode_version)
    heading = f'### Beta 19 acceptance ({", ".join(env_parts)})'

    short_sha = commit_sha[:8] if commit_sha else ''
    meta_bits = []
    if runner_name:
        meta_bits.append(f'runner `{runner_name}`')
    if short_sha:
        meta_bits.append(f'commit `{short_sha}`')
    if run_url:
        meta_bits.append(f'[workflow run]({run_url})')
    if artifact_name:
        meta_bits.append(f'artifact `{artifact_name}`')
    meta_text = ', '.join(meta_bits)

    if failed:
        status = (
            f'⚠️ **{len(failed)} of {len(tests)} tests failed**'
            ' (non-blocking until D-1198 and D-1199 new-OS failures are fixed).'
        )
    else:
        status = f'✅ **All {len(tests)} tests passed**.'

    lines = [COMMENT_MARKER, heading, '']
    lines.append(f'{status} ({meta_text})' if meta_text else status)

    if failed:
        lines.append('')
        lines.append('**Failing tests:**')
        for suite, name, result, _ in failed:
            full_name = f'{suite}.{name}' if suite else name
            lines.append(f'- `{full_name}` ({result})')

    table_lines = [
        '| Suite | Test | Result | s |',
        '|---|---|---|---:|',
        *(f'| {suite} | {name} | {result} | {duration:.1f} |' for suite, name, result, duration in tests),
    ]

    lines.append('')
    if collapsible_table:
        lines.append(f'<details><summary>All {len(tests)} tests</summary>')
        lines.append('')
        lines.extend(table_lines)
        lines.append('')
        lines.append('</details>')
    else:
        lines.extend(table_lines)

    return '\n'.join(lines) + '\n', failed


def _github_request(
    url: str,
    *,
    token: str,
    method: str = 'GET',
    body: dict | None = None,
) -> tuple[object, str]:
    headers = {
        'Accept': 'application/vnd.github+json',
        'Authorization': f'Bearer {token}',
        'X-GitHub-Api-Version': '2022-11-28',
        'User-Agent': 'zirmeto-mac-ci',
    }
    data = None
    if body is not None:
        data = json.dumps(body).encode('utf-8')
        headers['Content-Type'] = 'application/json'
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=30) as resp:
        link = resp.headers.get('Link', '') if resp.headers else ''
        raw = resp.read().decode('utf-8')
        return (json.loads(raw) if raw else {}), link


def _next_link(link_header: str) -> str | None:
    match = re.search(r'<([^>]+)>;\s*rel="next"', link_header or '')
    return match.group(1) if match else None


def upsert_pr_comment(
    *,
    repo: str,
    pr_number: str,
    token: str,
    body: str,
    api_base: str = API_BASE,
    max_pages: int = 10,
) -> str:
    url: str | None = f'{api_base}/repos/{repo}/issues/{pr_number}/comments?per_page=100'
    existing_id: int | None = None
    pages = 0
    while url and pages < max_pages:
        pages += 1
        comments, link = _github_request(url, token=token, method='GET')
        if isinstance(comments, list):
            for comment in comments:
                if isinstance(comment, dict) and COMMENT_MARKER in (comment.get('body') or ''):
                    cid = comment.get('id')
                    if isinstance(cid, int):
                        existing_id = cid
        url = _next_link(link)

    if existing_id is not None:
        patch_url = f'{api_base}/repos/{repo}/issues/comments/{existing_id}'
        _github_request(patch_url, token=token, method='PATCH', body={'body': body})
        return f'updated:{existing_id}'

    post_url = f'{api_base}/repos/{repo}/issues/{pr_number}/comments'
    created, _ = _github_request(post_url, token=token, method='POST', body={'body': body})
    cid = created.get('id') if isinstance(created, dict) else None
    return f'created:{cid}'


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--xcresult', type=Path, help='Path to .xcresult bundle')
    parser.add_argument('--results-json', type=Path, help='Pre-extracted xcresulttool JSON (for testing)')
    parser.add_argument('--os-version', default='')
    parser.add_argument('--os-build', default='')
    parser.add_argument('--xcode-version', default='')
    parser.add_argument('--artifact-name', default='')
    parser.add_argument('--pr-number', default='')
    args = parser.parse_args(argv)

    try:
        if args.results_json:
            payload = json.loads(args.results_json.read_text(encoding='utf-8'))
        elif args.xcresult and args.xcresult.exists():
            payload = load_results_from_xcresult(args.xcresult)
        else:
            print(f'no Beta 19 acceptance results found at {args.xcresult}')
            return 0
    except Exception as error:
        print(f'no Beta 19 acceptance summary: {error}')
        return 0

    tests = extract_tests(payload)
    runner_name = os.environ.get('RUNNER_NAME', '')
    commit_sha = os.environ.get('GITHUB_SHA', '')
    server_url = os.environ.get('GITHUB_SERVER_URL', 'https://github.com')
    repo = os.environ.get('GITHUB_REPOSITORY', '')
    run_id = os.environ.get('GITHUB_RUN_ID', '')
    run_url = f'{server_url}/{repo}/actions/runs/{run_id}' if (repo and run_id) else ''

    step_md, failed = format_summary(
        tests,
        os_version=args.os_version,
        os_build=args.os_build,
        xcode_version=args.xcode_version,
        runner_name=runner_name,
        artifact_name=args.artifact_name,
        commit_sha=commit_sha,
        run_url=run_url,
        collapsible_table=False,
    )

    summary_path = os.environ.get('GITHUB_STEP_SUMMARY')
    if summary_path:
        with open(summary_path, 'a', encoding='utf-8') as handle:
            handle.write(step_md)

    if failed:
        names = ', '.join(f'{s}.{n}' if s else n for s, n, _, _ in failed)
        os_tag = f'macOS {args.os_version}' if args.os_version else 'macOS'
        print(f'::warning::Beta 19 acceptance ({os_tag}) failed ({len(failed)}): {names}')

    token = os.environ.get('GITHUB_TOKEN', '')
    pr_number = (args.pr_number or '').strip()
    if pr_number and repo and token:
        pr_md, _ = format_summary(
            tests,
            os_version=args.os_version,
            os_build=args.os_build,
            xcode_version=args.xcode_version,
            runner_name=runner_name,
            artifact_name=args.artifact_name,
            commit_sha=commit_sha,
            run_url=run_url,
            collapsible_table=True,
        )
        try:
            action = upsert_pr_comment(repo=repo, pr_number=pr_number, token=token, body=pr_md)
            print(f'PR #{pr_number} acceptance summary comment {action}')
        except (urllib.error.URLError, OSError, ValueError) as error:
            print(f'::warning::Could not post Beta 19 acceptance summary to PR #{pr_number}: {error}')

    return 0


if __name__ == '__main__':
    raise SystemExit(main())
