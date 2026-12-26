#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""CI regression checks: fail-open selection and tamper-resistant product transport."""
import importlib.util
import io
import json
import os
import re
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest
from types import SimpleNamespace
from unittest.mock import patch

ROOT = Path(__file__).resolve().parent.parent

def load(name):
    spec = importlib.util.spec_from_file_location(name.replace('-', '_'), ROOT/'scripts'/f'{name}.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module

changes, products, metrics = load('ci-changes'), load('ci-products'), load('ci-metrics')
PATHS = json.loads((ROOT/'.github/ci/paths.json').read_text())


class Selection(unittest.TestCase):
    def test_every_original_path_still_triggers_its_area(self):
        for area, patterns in PATHS.items():
            for pattern in patterns:
                with self.subTest(area=area, pattern=pattern):
                    example = pattern.replace('**', 'nested/file.swift').replace('*', 'fixture')
                    self.assertTrue(changes.select('pull_request', 'base', PATHS, [example])[area])

    def test_direct_workflow_scripts_and_app_privacy_changes_run_their_consumers(self):
        for area, workflow in [('boards','ux-boards'),('whistle','ux-whistle'),('browser_setup','ux-browser-setup')]:
            body = (ROOT/'.github/workflows'/f'{workflow}.yml').read_text()
            for script in re.findall(r'(?:python3|node(?: --test)?)\s+(scripts/[\w.-]+\.(?:py|mjs))',body):
                with self.subTest(area=area,script=script):
                    self.assertTrue(changes.select('pull_request','base',PATHS,[script])[area])
        # Imported helpers must also select the real browser consumer on their
        # own, without relying on a workflow edit to select every area.
        self.assertTrue(changes.select('pull_request','base',PATHS,['scripts/wait-for-change.mjs'])['browser_setup'])
        for source in ['Zirmeto/Transcription/TranscriptionQueue.swift','Zirmeto/Zirmeto.entitlements','Zirmeto/Info.plist']:
            self.assertTrue(changes.select('pull_request','base',PATHS,[source])['whistle'])

    def test_spectrogram_analysis_admission_and_fixture_changes_run_native_boards(self):
        for path in ['Sources/ZirmetoSpectrogram/Spectrum.swift', 'Sources/ZirmetoRecording/RecordingSink.swift',
                     'Sources/ZirmetoBrowserControl/OwnedBrowserCapture.swift',
                     'Sources/ZirmetoBrowserControl/StagedNativeWriter.swift',
                     'Sources/ZirmetoBrowserControl/CaptureInputLifecycle.swift',
                     'Tests/ZirmetoRecordingTests/SpectrogramFixtureClock.swift',
                     'Tests/ZirmetoRecordingTests/SpectrogramFixtureClockTests.swift']:
            with self.subTest(path=path):
                self.assertTrue(changes.select('pull_request','base',PATHS,[path])['boards'])

    def test_workflow_jobs_have_no_duplicate_top_level_keys(self):
        for workflow in (ROOT/'.github/workflows').glob('*.yml'):
            jobs=workflow.read_text().split('\njobs:\n',1)[-1]
            for match in re.finditer(r'^  ([\w-]+):\n(.*?)(?=^  \S|^\S|\Z)',jobs,re.M|re.S):
                keys=re.findall(r'^    ([\w-]+):',match.group(2),re.M)
                with self.subTest(workflow=workflow.name,job=match.group(1)):
                    self.assertEqual(len(keys),len(set(keys)),f'Duplicate job keys: {keys}')

    def test_unknown_base_and_detection_failure_run_everything(self):
        self.assertTrue(all(changes.select('pull_request', '', PATHS).values()))
        with patch.object(changes.subprocess, 'check_output', side_effect=subprocess.CalledProcessError(128, 'git')):
            self.assertTrue(all(changes.select('pull_request', 'missing', PATHS).values()))

    def test_main_nightly_and_manual_are_full_runs(self):
        for event in ['push', 'schedule', 'workflow_dispatch']:
            self.assertTrue(all(changes.select(event, 'base', PATHS, ['README.md']).values()))

    def test_documentation_only_retains_original_ux_filter_behavior(self):
        self.assertFalse(any(changes.select('pull_request', 'base', PATHS, ['README.md']).values()))

    def test_shared_dependency_or_ci_change_runs_everything(self):
        for name in ['.github/actions/ci-products/action.yml', 'scripts/ci-select-xcode.sh', 'scripts/ci-test-xcode.py', 'Sources/ZirmetoKit/Reader.swift', 'Tests/ZirmetoPlaybackTests/Seek.swift']:
            self.assertTrue(all(changes.select('pull_request', 'base', PATHS, [name]).values()))


class RunnerHygiene(unittest.TestCase):
    def test_workflows_limit_default_token_and_bound_executable_jobs(self):
        for workflow in (ROOT/'.github/workflows').glob('*.yml'):
            body = workflow.read_text()
            self.assertIn('\npermissions:\n  contents: read\n', body, workflow.name)
            for name, job in re.findall(r'^  ([\w-]+):\n(.*?)(?=^  [\w-]+:|^\S|\Z)', body.split('\njobs:\n')[1], re.M|re.S):
                if '    runs-on:' in job:
                    if workflow.name == 'screenshot-refresh.yml' and name == 'refresh':
                        self.assertIn('    timeout-minutes: ${{ fromJSON(needs.gate.outputs.timeout_minutes) }}', job)
                    else:
                        self.assertRegex(job, r'(?m)^    timeout-minutes: \d+$', workflow.name)

    def test_locked_short_steps_allow_queue_and_cleanup_budgets(self):
        # Command budgets plus queue time (105m for kit, 60m for spectrogram, 45m otherwise) and 60s cleanup.
        for name, job_name, budgets in [
            ('ci.yml', 'kit', [136]),
            ('ci.yml', 'package_tests', [54, 58]),
            ('ux-boards.yml', 'spectrogram', [73]),
        ]:
            body = (ROOT/'.github/workflows'/name).read_text()
            jobs = dict(re.findall(r'^  ([\w-]+):\n(.*?)(?=^  [\w-]+:|^\S|\Z)', body, re.M|re.S))
            job = jobs[job_name]
            step_limits = [int(n) for n in re.findall(r'^\s{6,8}timeout-minutes: (\d+)$', job, re.M)]
            self.assertEqual(step_limits, budgets, name)
            job_limit = int(re.search(r'^    timeout-minutes: (\d+)$', job, re.M)[1])
            self.assertGreater(job_limit, max(budgets), name)

    def test_self_hosted_jobs_use_the_ios_lock_and_both_restores_check_admission(self):
        for workflow in (ROOT/'.github/workflows').glob('*.yml'):
            for job in re.findall(r'^  [\w-]+:\n.*?(?=^  [\w-]+:|^\S|\Z)', workflow.read_text(), re.M|re.S):
                if 'vars.CM_MAC' in job:
                    with self.subTest(workflow=workflow.name):
                        self.assertIn('shell: python3 "${{ github.workspace }}/scripts/ci-heavy.py" ', job)
                        self.assertRegex(job, r'(?m)^    timeout-minutes: \d+$')
        action = (ROOT/'.github/actions/ci-products/action.yml').read_text()
        self.assertIn('uses: ./.github/actions/ci-workspace', action)
        probes, restores = [], []
        for step in action.split('\n    - ')[1:]:
            if 'run: ' not in step:
                continue
            shell = re.search(r'(?m)^\s*shell: (.*)$', step)[1]
            if shell == 'bash':
                probes.append(step.split('run: ', 1)[1].splitlines()[0])
            else:
                mode = 'verify' if step.startswith('id: verify') else 'retry'
                self.assertEqual(shell, 'python3 "${{ github.workspace }}/scripts/ci-product-shell.py" ' + mode + ' {0}')
                self.assertIn('RESTORE_INPUTS: ${{ toJSON(inputs) }}', step)
                self.assertIn('python3 scripts/ci-products.py "$operation" "$kind" build/ci-products', step)
                restores.append(step.splitlines()[0])
        self.assertEqual(probes, ['bash scripts/ci-select-xcode.sh', 'bash scripts/ci-product-arch.sh'])
        self.assertEqual(restores, ['id: verify', "if: steps.verify.outputs.retry != ' '"])
        build = (ROOT/'.github/workflows/ci-build.yml').read_text()
        self.assertLess(build.index('uses: ./.github/actions/ci-workspace'), build.index('uses: actions/cache'))
        self.assertIn('timeout-minutes: 10', ci_job('changes'))

    def assert_two_host_waits_budgeted(self, job, work_minutes):
        self.assertIn("ZIRMETO_CI_LOCK_SECONDS: '3600'", job)
        limit = int(re.search(r'(?m)^    timeout-minutes: (\d+)$', job)[1])
        self.assertGreaterEqual(limit, work_minutes + 2 * 60)

    def test_producer_groups_build_verification_and_packaging(self):
        build = (ROOT/'.github/workflows/ci-build.yml').read_text()
        self.assert_two_host_waits_budgeted(build, 31)
        steps = build.split('    steps:\n', 1)[1]
        locked = [step for step in steps.split('\n      - ') if '\n        run:' in step
                  and 'shell:' not in step]
        self.assertEqual(len(locked), 2)
        swiftpm, app = locked
        self.assertIn('if [[ "$ZIRMETO_CI_ARCH" == arm64 ]]; then\n            python3 scripts/test-ci-product-paths.py', swiftpm)
        self.assertIn('fi\n          python3 scripts/ci-products.py pack swiftpm', swiftpm)
        self.assertIn("if: matrix.arch == 'arm64'\n", app)
        self.assertIn('INCLUDE_PARAKEET_MODEL: ${{ inputs.parakeet_models }}', app)
        self.assertIn('if [[ "$INCLUDE_PARAKEET_MODEL" == true ]]; then', app)
        self.assertIn('pack parakeet build/ci-upload/parakeet\n          fi', app)
        self.assertIn('xcodebuild build-for-testing', app)
        self.assertIn('pack debug', app)

    def test_release_groups_build_verification_and_packaging(self):
        release = (ROOT/'.github/workflows/ci-build-release.yml').read_text()
        self.assertIn('uses: ./.github/actions/ci-products', release)
        self.assert_two_host_waits_budgeted(release, 21)
        steps = release.split('    steps:\n', 1)[1]
        locked = [step for step in steps.split('\n      - ') if '\n        run:' in step
                  and 'shell:' not in step]
        self.assertEqual(len(locked), 1)
        for command in (
            'command -v xcodegen >/dev/null 2>&1 || brew install xcodegen',
            'scripts/fetch-sparkle.py',
            'xcodegen generate',
            '-configuration Release',
            'pack release',
            'scripts/package-release.py',
        ):
            self.assertIn(command, locked[0])
        self.assertLess(steps.index('scripts/package-release.py'), steps.index('name: ci-release'))
        self.assertLess(steps.index('scripts/package-release.py'), steps.index('name: Zirmeto-${{ github.sha }}'))

    def test_release_waits_once_after_restore_and_keeps_a_verified_product_on_zip_failure(self):
        job = (ROOT/'.github/workflows/ci-build-release.yml').read_text()
        self.assert_two_host_waits_budgeted(job, 21)
        steps = job.split('    steps:\n', 1)[1]
        self.assertEqual(steps.count('uses: ./.github/actions/ci-products'), 1)
        self.assertLess(steps.index('uses: ./.github/actions/ci-products'), steps.index('id: build_release'))
        runs = [step for step in steps.split('\n      - ') if '\n        run:' in step]
        self.assertEqual(len(runs), 1)
        build, = runs
        self.assertIn('id: build_release', build)
        self.assertNotIn('shell:', build)  # Inherit the locked bash with -eo pipefail.
        commands = ['command -v xcodegen', 'scripts/fetch-sparkle.py', 'xcodegen generate',
                    'test ! -e UITests/Fixtures/Library', 'xcodebuild build', "ARCHS='arm64 x86_64'",
                    'codesign --verify --deep --strict', 'scripts/check-signing-identifiers.py',
                    'scripts/check-parakeet-bundle.py', 'scripts/ci-products.py pack release',
                    'echo "release_ready=true" >> "$GITHUB_OUTPUT"', 'scripts/package-release.py']
        positions = [build.index(command) for command in commands]
        self.assertEqual(positions, sorted(positions))
        product, archive, diagnostics = steps.split('uses: actions/upload-artifact@v7')[1:]
        self.assertIn("!cancelled() && steps.build_release.outputs.release_ready == 'true'", product)
        self.assertIn('name: ci-release\n', product)
        self.assertNotIn('if:', archive)  # Default success condition.
        self.assertIn('build/Zirmeto.zip.sha256', archive)
        self.assertIn('if: failure()', diagnostics)
        self.assertIn('path: build/release-build.log', diagnostics)

    def test_worker_probes_and_diagnostics_do_not_wait_for_compilation(self):
        job = ci_job('ux_workers')
        self.assert_two_host_waits_budgeted(job, 31)
        steps = job.split('    steps:\n', 1)[1]
        probes = [step for step in steps.split('\n    - ') if 'shell: arch -arm64 ' in step]
        self.assertEqual(len(probes), 2)
        self.assertTrue(probes[0].startswith('run: test "$GITHUB_ACTIONS"'))
        self.assertIn('print(platform.machine())', probes[1])
        locked = [step for step in steps.split('\n    - ') if '\n      run:' in step
                  and '\n      shell:' not in step]
        self.assertEqual(len(locked), 1)
        for flag, command in [('BOARDS', 'check-ux-copy'), ('WHISTLE', 'test-whistle-worker'),
                              ('PARAKEET', 'test-parakeet-worker'), ('BROWSER_SETUP', 'check-call-lifecycle')]:
            guarded = locked[0].split(f'if [[ "${flag}" == true ]]; then\n', 1)[1].split('\n        fi', 1)[0]
            self.assertIn(command, guarded)
        self.assertIn('Preserve worker crash diagnostics\n      shell: bash', steps)
        self.assertLess(locked[0].index('whistle_started=true'), locked[0].index('--filter Whistle'))
        self.assertLess(locked[0].index('test-whistle-worker.py'), locked[0].index('whistle_passed=true'))
        self.assertLess(locked[0].index('whistle_passed=true'), locked[0].index('if [[ "$PARAKEET"'))
        self.assertEqual(step_condition(job, '- name: Preserve worker crash diagnostics'),
                         "failure() && steps.worker_checks.outputs.whistle_started == 'true' && "
                         "steps.worker_checks.outputs.whistle_passed != 'true'")

    def test_gui_steps_using_the_xcodebuild_wrapper_reserve_a_slot_before_the_compiler_lock(self):
        for path in (ROOT/'.github/workflows').glob('*.yml'):
            jobs = path.read_text().split('\njobs:\n', 1)[1]
            for name, job in re.findall(r'^  (\w+):\n(.*?)(?=^  \S|^\S|\Z)', jobs, re.M | re.S):
                if 'vars.CM_MAC_GUI_RUNNER' not in job:
                    continue
                for step in job.split('\n    - '):
                    if re.search(r'(?m)^\s*xcodebuild (?:build|test)', step):
                        with self.subTest(workflow=path.name, job=name, step=step.splitlines()[0]):
                            self.assertNotIn('\n      shell:', step)
                            self.assertIn("ZIRMETO_CI_GUI_SLOT: ${{ runner.environment == 'self-hosted' && '1' || '' }}", step)

    def test_acceptance_waits_for_restore_and_build_only_on_a_provisioned_mac(self):
        body = (ROOT/'.github/workflows/ux-boards.yml').read_text()
        job = body.split('\n  acceptance_macos27:\n')[1]
        job = re.split(r'(?m)^  [\w-]+:', job)[0]
        self.assertIn('uses: ./.github/actions/ci-products', job)
        self.assert_two_host_waits_budgeted(job, 36)
        defaults, steps = job.split('    steps:\n', 1)
        self.assertIn('/scripts/ci-heavy.py" ', defaults)
        locked = [step for step in steps.split('    - name: ')[1:]
                  if '\n      run:' in step and '\n      shell:' not in step]
        self.assertEqual(len(locked), 1)
        self.assertIn('timeout-minutes: 76', locked[0])
        for command in ('scripts/fetch-sparkle.py', 'xcodegen generate', 'xcodebuild build-for-testing'):
            self.assertIn(command, locked[0])
        self.assertEqual(steps.count('"$DEVELOPER_DIR/usr/bin/xcodebuild" test-without-building'), 2)
        for tool in ('displayplacer', 'xcodegen'):
            self.assertIn(f'command -v {tool} >/dev/null || python3 scripts/ci-heavy.py brew install {tool}', steps)

    def test_nightly_schedule_and_remaining_gui_and_whistle_jobs_bound_host_waits(self):
        # D-1656: Mac nightly starts well before screenshot-refresh (02:17 UTC) and
        # iOS nightly gates (02:53 / 03:23 UTC), and GUI / Whistle jobs avoid
        # unnecessary lock waits while allowing 60m per remaining wait.
        ci_text = (ROOT / '.github/workflows/ci.yml').read_text()
        cron_match = re.search(r'(?m)^  schedule:\n  - cron: (\S+ \S+ \S+ \S+ \S+)$', ci_text)
        self.assertIsNotNone(cron_match)
        minute, hour = [int(x) for x in cron_match.group(1).split()[:2]]
        self.assertLess(hour * 60 + minute, 2 * 60, 'Mac nightly must start well before 02:17 UTC iOS/screenshot-refresh window')

        shot = (ROOT / '.github/workflows/ux-shot.yml').read_text()
        self.assertIn("ZIRMETO_CI_LOCK_SECONDS: '3600'", shot)
        shot_limit = int(re.search(r'(?m)^    timeout-minutes: (\d+)$', shot)[1])
        self.assertGreaterEqual(shot_limit, 91)
        shot_steps = shot.split('    steps:\n', 1)[1]
        shot_locked = [step for step in shot_steps.split('\n    - ') if '\n      run:' in step and '\n      shell:' not in step]
        self.assertEqual(shot_locked, [])
        self.assertIn('command -v displayplacer >/dev/null || python3 scripts/ci-heavy.py brew install displayplacer', shot_steps)

        boards = (ROOT / '.github/workflows/ux-boards.yml').read_text()
        spectro = boards.split('\n  spectrogram:\n', 1)[1]
        spectro = re.split(r'(?m)^  [\w-]+:', spectro)[0]
        self.assert_two_host_waits_budgeted(spectro, 21)
        spectro_steps = spectro.split('    steps:\n', 1)[1]
        spectro_locked = [step for step in spectro_steps.split('\n    - ') if '\n      run:' in step
                          and '\n      shell:' not in step and "if: runner.environment == 'github-hosted'" not in step]
        self.assertEqual(len(spectro_locked), 1)
        self.assertIn('timeout-minutes: 73', spectro_locked[0])
        self.assertIn('command -v displayplacer >/dev/null || python3 scripts/ci-heavy.py brew install displayplacer', spectro_steps)

        whistle = (ROOT / '.github/workflows/ux-whistle.yml').read_text().split('  worker:', 1)[1].split('  bundle:', 1)[0]
        self.assert_two_host_waits_budgeted(whistle, 21)
        whistle_steps = whistle.split('    steps:\n', 1)[1]
        whistle_locked = [step for step in whistle_steps.split('\n    - ') if '\n      run:' in step and '\n      shell:' not in step]
        self.assertEqual(len(whistle_locked), 1)
        self.assertIn('shell: /bin/bash scripts/ci-arch-shell.sh {0}', whistle_steps)
        # GitHub Actions splits custom `shell:` templates on whitespace without
        # parsing single quotes, so no workflow `shell:` line may contain `'`.
        for workflow in sorted((ROOT / '.github/workflows').glob('*.yml')):
            for shell_line in re.findall(r'(?m)^\s+shell:.*$', workflow.read_text()):
                self.assertNotIn("'", shell_line, f'{workflow.name}: {shell_line}')
        for cmd in (
            'swift test --skip-build --filter Whistle',
            'python3 scripts/test-worker-events.py',
            'python3 scripts/test-whistle-worker-events.py',
            'python3 scripts/test-whistle-fetch.py',
            'ZIRMETO_WHISTLE_TEST_ASSETS="$GITHUB_WORKSPACE/build/Whistle" swift test --skip-build --filter WhistleAssetIntegrationTests',
            "ZIRMETO_PIPELINE_REPORT_DIR=\"$GITHUB_WORKSPACE/build/pipeline\" swift test --skip-build --filter 'PipelineTests|TranscriptionMeetingTests|SampleRateAcceptanceTests'",
            'python3 scripts/test-whistle-worker.py',
        ):
            self.assertIn(cmd, whistle_locked[0])

    def test_workflows_and_actions_avoid_node20_deprecated_github_actions(self):
        # Minimum major versions that target Node 24 (or SHA-pinned references).
        min_major = {
            'actions/cache': 5,
            'actions/checkout': 5,
            'actions/download-artifact': 7,
            'actions/setup-node': 5,
            'actions/setup-python': 6,
            'actions/upload-artifact': 6,
        }
        yaml_files = sorted((ROOT / '.github/workflows').glob('*.yml')) + sorted(
            (ROOT / '.github/actions').rglob('action.yml')
        )
        self.assertTrue(yaml_files)
        for path in yaml_files:
            text = path.read_text()
            for action, ref in re.findall(r'uses:\s*(actions/[\w-]+(?:/[\w-]+)?)@([^\s#]+)', text):
                base_action = '/'.join(action.split('/')[:2])
                if base_action not in min_major:
                    continue
                if re.fullmatch(r'[0-9a-f]{40}', ref):
                    continue
                match = re.fullmatch(r'v(\d+)(?:\.\d+(?:\.\d+)?)?', ref)
                with self.subTest(file=path.relative_to(ROOT).as_posix(), action=action, ref=ref):
                    self.assertIsNotNone(match, f'Unexpected action ref format: {action}@{ref}')
                    self.assertGreaterEqual(
                        int(match.group(1)),
                        min_major[base_action],
                        f'{action}@{ref} uses deprecated Node 20 runtime; require >= v{min_major[base_action]}',
                    )

    @staticmethod
    def _rm_rf_targets(shell_text):
        targets = set()
        joined = re.sub(r'\\\n', '', shell_text)
        for line in joined.splitlines():
            stripped = line.strip()
            if not stripped or stripped.startswith('#'):
                continue
            try:
                lx = shlex.shlex(stripped, posix=True, punctuation_chars=True)
                lx.whitespace_split = True
                tokens = list(lx)
            except ValueError:
                continue
            segments = []
            current = []
            for tok in tokens:
                if tok in (';', '&&', '||', '|', '&'):
                    if current:
                        segments.append(current)
                        current = []
                else:
                    current.append(tok)
            if current:
                segments.append(current)
            for cmd in segments:
                if cmd[0] != 'rm':
                    continue
                has_r = False
                has_f = False
                idx = 1
                while idx < len(cmd):
                    tok = cmd[idx]
                    if tok == '--':
                        idx += 1
                        break
                    if tok == '--recursive':
                        has_r = True
                    elif tok == '--force':
                        has_f = True
                    elif tok.startswith('-') and len(tok) > 1 and not tok.startswith('--'):
                        flags = tok[1:]
                        if 'r' in flags or 'R' in flags:
                            has_r = True
                        if 'f' in flags:
                            has_f = True
                    else:
                        break
                    idx += 1
                if has_r and has_f:
                    targets.update(cmd[idx:])
        return targets

    @staticmethod
    def _xcresult_attachment_exports(body):
        joined = re.sub(r'\\\n', '', body)
        exports = {}
        for export_match in re.finditer(r'\bxcrun\s+xcresulttool\s+export\s+attachments\b([^\n]+)', joined):
            lx = shlex.shlex(export_match.group(1), posix=True, punctuation_chars=True)
            lx.whitespace_split = True
            tokens = list(lx)
            path_arg = output_arg = None
            for i, tok in enumerate(tokens):
                if tok in (';', '&&', '||', '|', '&'):
                    break
                if tok == '--path' and i + 1 < len(tokens):
                    path_arg = tokens[i + 1]
                elif tok == '--output-path' and i + 1 < len(tokens):
                    output_arg = tokens[i + 1]
            if path_arg and output_arg:
                exports[path_arg] = output_arg
        return exports

    def _assert_ux_boards_removes_stale_xcresult_bundles(self, body):
        steps = re.split(r'\n(?=    - )', body)
        result_bundle_steps = [step for step in steps if '-resultBundlePath ' in step]
        self.assertGreaterEqual(len(result_bundle_steps), 7)
        attachment_by_bundle = self._xcresult_attachment_exports(body)
        seen_paths = set()
        for step in result_bundle_steps:
            name_match = re.search(r'^\s*- name:\s*(.+)$', step, re.M)
            step_name = name_match.group(1).strip() if name_match else '<unnamed>'
            for match in re.finditer(r'-resultBundlePath\s+("[^"]+"|\S+)', step):
                bundle_path = match.group(1).strip('"')
                seen_paths.add(bundle_path)
                before_bundle = step[:match.start()]
                xcodebuild_matches = list(re.finditer(r'(?:"\$DEVELOPER_DIR/usr/bin/xcodebuild"|\bxcodebuild)\s+test-without-building\b', before_bundle))
                self.assertTrue(xcodebuild_matches, f'{step_name}: missing xcodebuild invocation before -resultBundlePath')
                before_xcodebuild = before_bundle[:xcodebuild_matches[-1].start()]
                removed_paths = self._rm_rf_targets(before_xcodebuild)
                self.assertIn(
                    bundle_path,
                    removed_paths,
                    f'{step_name}: must remove exact {bundle_path} token with rm -rf before xcodebuild',
                )
                self.assertIn(
                    bundle_path,
                    attachment_by_bundle,
                    f'{step_name}: missing xcresulttool attachment export mapping for {bundle_path}',
                )
                attachment_path = attachment_by_bundle[bundle_path]
                self.assertIn(
                    attachment_path,
                    removed_paths,
                    f'{step_name}: must remove exact {attachment_path} token with rm -rf before xcodebuild',
                )
        self.assertIn('build/B19AcceptanceMacOS27.xcresult', seen_paths)
        return seen_paths, attachment_by_bundle

    def test_ux_boards_removes_stale_xcresult_bundles_before_xcodebuild(self):
        # D-1285: self-hosted GUI runners can retain a prior .xcresult bundle in build/,
        # causing xcodebuild to fail immediately with exit 64 ("Existing file at -resultBundlePath").
        body = (ROOT / '.github/workflows/ux-boards.yml').read_text()
        self._assert_ux_boards_removes_stale_xcresult_bundles(body)

    def test_ux_boards_cleanup_contract_rejects_missing_or_mutated_paths(self):
        body = (ROOT / '.github/workflows/ux-boards.yml').read_text()
        seen_paths, attachment_by_bundle = self._assert_ux_boards_removes_stale_xcresult_bundles(body)
        self.assertGreaterEqual(len(seen_paths), 7)
        for bundle_path in sorted(seen_paths):
            attachment_path = attachment_by_bundle[bundle_path]
            for label, target_path in [('bundle', bundle_path), ('attachment', attachment_path)]:
                # Mutate only the rm -rf line for this pair.
                rm_line_re = re.compile(
                    rf'(?m)^(\s*rm\s+-rf\b[^\n]*?\s)(["\']?){re.escape(target_path)}\2((?=$|\s)[^\n]*)$'
                )
                self.assertIsNotNone(rm_line_re.search(body), f'Missing rm -rf line for {target_path}')
                removed_body, n_removed = rm_line_re.subn(r'\1\3', body, count=1)
                self.assertEqual(n_removed, 1)
                with self.subTest(bundle=bundle_path, kind=label, mutation='remove'):
                    with self.assertRaises(AssertionError):
                        self._assert_ux_boards_removes_stale_xcresult_bundles(removed_body)
                suffixed_body, n_suffixed = rm_line_re.subn(
                    lambda m: f'{m.group(1)}{m.group(2)}{target_path}.old{m.group(2)}{m.group(3)}',
                    body,
                    count=1,
                )
                self.assertEqual(n_suffixed, 1)
                with self.subTest(bundle=bundle_path, kind=label, mutation='suffix'):
                    with self.assertRaises(AssertionError):
                        self._assert_ux_boards_removes_stale_xcresult_bundles(suffixed_body)


class NativeSpectrogramScheduling(unittest.TestCase):
    """Boards and native measurements need independent, bounded jobs."""
    def test_only_the_spectrogram_build_and_measurement_need_the_compiler_slot_after_restore(self):
        body = (ROOT/'.github/workflows/ux-boards.yml').read_text()
        job = body.split('\n  spectrogram:\n', 1)[1].split('\n  spectrogram_diagnostics:', 1)[0]
        defaults, steps = job.split('    steps:\n', 1)
        self.assertIn('/scripts/ci-heavy.py" ', defaults)
        blocks = steps.split('\n    - ')
        for probe in ('gui_session.py', 'command -v displayplacer', 'hosted-display.py'):
            matches = [step for step in blocks if probe in step]
            self.assertEqual(len(matches), 1, probe)
            self.assertIn('shell: bash', matches[0], probe)
        self.assertIn('command -v displayplacer >/dev/null || python3 scripts/ci-heavy.py brew install displayplacer', steps)
        measurements = [step for step in blocks if 'swiftc ' in step]
        self.assertEqual(len(measurements), 1)
        self.assertNotIn('shell:', measurements[0])
        for command in ('CheckBudget.swift', '\n        "$RUNNER_TEMP/spectrogram-budget"\n',
                        'build-spectrogram-probe.py', 'test-spectrogram-app.py', '--phase budgets'):
            self.assertIn(command, measurements[0])

    def test_native_measurements_have_their_own_bounded_gui_job(self):
        body = (ROOT/'.github/workflows/ux-boards.yml').read_text()
        jobs = dict(re.findall(r'^  (\w+):\n(.*?)(?=^  \S|^\S|\Z)',body.split('\njobs:\n',1)[1],re.M|re.S))
        boards, native, diagnostics = jobs['boards'], jobs['spectrogram'], jobs['spectrogram_diagnostics']
        self.assertIn('timeout-minutes: 75',boards)
        self.assertIn('timeout-minutes: 35',boards)
        self.assertIn('timeout-minutes: 20',boards)
        self.assertIn('timeout-minutes: 12',boards)
        dark_step = boards.split('- name: Render dark Library boards\n', 1)[1].split('\n    - name: ', 1)[0]
        self.assertIn('timeout-minutes: 20', dark_step)
        self.assertNotIn('Filter and export control regressions', boards)
        self.assertNotIn('Speaker and meeting regressions', boards)
        self.assertIn('needs: [build]\n',boards)
        self.assertIn('TEST_RUNNER_ZIRMETO_SCREENSHOT_SCHEME: dark',boards)
        self.assertIn('--dark build/ux-attachments-dark',boards)
        self.assertNotIn('test-spectrogram-app.py',boards)
        self.assertNotIn("release: 'true'",boards)
        self.assertNotIn('needs: [boards]',native)
        for requirement in ['vars.CM_MAC_GUI_RUNNER',"|| 'macos-15' }}",'needs: [build, release]',
                            'inputs.products_ready','!cancelled()',
                            "release: 'true'",'github-hosted',
                            'hosted-display.py','timeout-minutes: 141','timeout-minutes: 73',
                            'if: always()','name: ux-spectrogram']:
            self.assertIn(requirement,native)
        self.assertNotIn("debug: 'true'",native)
        self.assertIn('--phase budgets',native)
        self.assertNotIn('--phase diagnostics',native)
        for requirement in ['runs-on: macos-15','needs: [build, release]',"debug: 'true'","release: 'true'",'--phase diagnostics','name: ux-spectrogram-diagnostics','if: always()']:
            self.assertIn(requirement,diagnostics)
        self.assertNotIn('CM_MAC_GUI_RUNNER',diagnostics)
        self.assertNotIn('--phase budgets',diagnostics)
        self.assertNotIn('needs: [spectrogram]',diagnostics)
        # Routing is useless if the entry point or CPU instrumentation still
        # rejects the newly qualified host. Normal app measurement stays unchanged.
        for source in ['Spikes/Spectrogram/main.swift','Spikes/Spectrogram/Probe.swift','Zirmeto/Recording/RecordingSpectrogram.swift']:
            self.assertIn('SpectrogramFixtureHost.current',(ROOT/source).read_text(),source)
        self.assertIn("Spikes/Spectrogram/Host.swift",(ROOT/'scripts/build-spectrogram-probe.py').read_text())
        for source in ['Zirmeto/Theme/ZirmetoTheme.swift','Zirmeto/Theme/ZirmetoTokens.swift']:
            self.assertIn(source,(ROOT/'scripts/build-spectrogram-probe.py').read_text(),source)
        # Keep every production proof exactly once, including the motion XCTest
        # driver supplied by Debug products and the same-build optimized objects.
        for script in ['CheckBudget.swift','test-spectrogram-harness.py',
                       'CheckSampleClock.swift','build-spectrogram-probe.py','test-spectrogram-app.py']:
            self.assertEqual(body.count(script),2 if script in ['build-spectrogram-probe.py','test-spectrogram-app.py'] else 1)
            self.assertIn(script,native)

    @staticmethod
    def _strip_swift_for_probe(src):
        src = re.sub(r'/\*.*?\*/', '', src, flags=re.S)
        src = re.sub(r'//.*', '', src)
        src = re.sub(r'"(?:\\.|[^"\\])*"', '""', src)
        def eval_cond(expr):
            expr = expr.strip()
            if '!SPECTROGRAM_PROBE' in expr:
                return False
            if 'SPECTROGRAM_PROBE' in expr or expr == 'DEBUG':
                return True
            return True
        kept, stack = [], []  # stack of (active_so_far, branch_taken)
        for line in src.splitlines():
            stripped = line.strip()
            if stripped.startswith('#if '):
                parent = all(active for active, _ in stack)
                cond = parent and eval_cond(stripped[4:])
                stack.append((cond, cond))
            elif stripped.startswith('#elseif ') and stack:
                parent = all(active for active, _ in stack[:-1])
                _, taken = stack[-1]
                cond = parent and not taken and eval_cond(stripped[8:])
                stack[-1] = (cond, taken or cond)
            elif stripped == '#else' and stack:
                parent = all(active for active, _ in stack[:-1])
                _, taken = stack[-1]
                stack[-1] = (parent and not taken, True)
            elif stripped == '#endif' and stack:
                stack.pop()
            elif all(active for active, _ in stack):
                kept.append(line)
        return '\n'.join(kept)

    @classmethod
    def _missing_probe_app_types(cls, probe_app_sources, extra_source_overrides=None):
        overrides = extra_source_overrides or {}
        type_defs = {}
        for path in sorted((ROOT/'Zirmeto').rglob('*.swift')):
            rel = path.relative_to(ROOT).as_posix()
            clean = cls._strip_swift_for_probe(overrides.get(rel, path.read_text()))
            for match in re.finditer(
                r'(?m)^(?:\s*@\w+(?:\([^)]*\))?\s*)*(?:public\s+|internal\s+|private\s+|fileprivate\s+|final\s+)*'
                r'(?:enum|struct|class|actor|protocol)\s+([A-Za-z_]\w*)\b',
                clean,
            ):
                line = clean[clean.rfind('\n', 0, match.start()) + 1:match.end()]
                if not line.startswith((' ', '\t')) and 'private ' not in line and 'fileprivate ' not in line:
                    type_defs.setdefault(match.group(1), set()).add(rel)
        included = set(probe_app_sources)
        missing = {}
        for rel in sorted(included):
            clean = cls._strip_swift_for_probe(overrides.get(rel, (ROOT/rel).read_text()))
            for token in sorted(set(re.findall(r'\b[A-Z]\w*\b', clean))):
                if token in type_defs and not type_defs[token].issubset(included):
                    missing.setdefault(rel, {})[token] = sorted(type_defs[token] - included)
        return missing

    def test_spectrogram_probe_includes_all_referenced_app_target_types(self):
        probe_script = (ROOT/'scripts/build-spectrogram-probe.py').read_text()
        probe_app_sources = re.findall(r"ROOT/'(Zirmeto/[^']+\.swift)'", probe_script)
        self.assertIn('Zirmeto/Recording/RecordingSpectrogram.swift', probe_app_sources)
        self.assertEqual(self._missing_probe_app_types(probe_app_sources), {})
        without_theme = [s for s in probe_app_sources if s != 'Zirmeto/Theme/ZirmetoTheme.swift']
        self.assertIn('ZirmetoTheme', self._missing_probe_app_types(without_theme).get('Zirmeto/Recording/RecordingSpectrogram.swift', {}))
        without_tokens = [s for s in probe_app_sources if s != 'Zirmeto/Theme/ZirmetoTokens.swift']
        wired_theme = {'Zirmeto/Theme/ZirmetoTheme.swift': 'enum ZirmetoTheme { static let c = ZirmetoTokens.record }'}
        self.assertIn('ZirmetoTokens', self._missing_probe_app_types(without_tokens, wired_theme).get('Zirmeto/Theme/ZirmetoTheme.swift', {}))

    @staticmethod
    def _unconfigured_native_me_owners(src):
        clean = NativeSpectrogramScheduling._strip_swift_for_probe(src)
        bad = []
        if 'nativeSink(side:.me' in clean.replace(' ', '') or 'nativeWriter(side:.me' in clean.replace(' ', ''):
            for match in re.finditer(r'OwnedBrowserCapture\(([^)]*)\)', clean):
                args = match.group(1).replace(' ', '')
                if 'browser:false' not in args and 'captureLocal:false' not in args:
                    bad.append(match.group(0))
        return bad

    def test_spectrogram_probe_browser_case_enables_native_me_for_native_sink(self):
        probe_src = (ROOT/'Spikes/Spectrogram/Probe.swift').read_text()
        self.assertIn('nativeSink(side:.me', probe_src.replace(' ', ''))
        self.assertEqual(self._unconfigured_native_me_owners(probe_src), [])
        regressed = probe_src.replace(',captureLocal:false)', ')')
        self.assertNotEqual(regressed, probe_src)
        self.assertTrue(self._unconfigured_native_me_owners(regressed))


def ci_job(name):
    """The body of one top-level job in ci.yml (its lines up to the next two-space key)."""
    body = (ROOT/'.github/workflows/ci.yml').read_text()
    found = re.search(rf'^  {name}:\n(.*?)(?=^  \S|^\S|\Z)', body, re.M | re.S)
    assert found, name
    return found.group(1)


def step_condition(job, marker):
    """The `if:` of the step whose text contains marker (searching back to its `- ` line)."""
    at = job.index(marker)
    start = job.rindex('\n    - ', 0, at + len('\n    - ')) + 1  # the last step start at or before marker
    end = job.find('\n    - ', at)
    found = re.search(r'^\s+if: (.+)$', job[start:end if end >= 0 else None], re.M)
    assert found, marker
    return found.group(1)


class FoldedJobs(unittest.TestCase):
    """D66 mac-P2-1: every path area still selects a job, and the merged jobs keep the checks,
    order and conditions of the jobs they replace."""
    CI = (ROOT/'.github/workflows/ci.yml').read_text()

    def test_every_area_is_an_output_that_some_job_reads(self):
        outputs = set(re.findall(r'^      (\w+): \$\{\{ steps\.paths\.outputs\.(\w+) \}\}$', self.CI, re.M))
        expected_outputs = set(PATHS) | {'full_ci', 'ui_shots', 'release_build', 'b19_acceptance'}
        self.assertEqual({key for key, value in outputs if key == value}, expected_outputs)
        for area in PATHS:
            with self.subTest(area=area):
                self.assertTrue(f"needs.changes.outputs.{area} != 'false'" in self.CI, f'no job reads the {area} area')
        self.assertEqual(set(re.findall(r'needs\.changes\.outputs\.(\w+)', self.CI)), expected_outputs)

    def test_scripts_of_the_merged_jobs_trigger_their_area(self):
        for area, body in [('shot', (ROOT/'.github/workflows/ux-shot.yml').read_text()),
                           ('exports', ci_job('package_tests'))]:
            scripts = re.findall(r'python3\s+(scripts/[\w.-]+\.py)', body)
            self.assertTrue(scripts, area)
            for script in scripts:
                with self.subTest(area=area, script=script):
                    self.assertTrue(changes.select('pull_request', 'base', PATHS, [script])[area])

    def test_one_intel_job_runs_each_area_only_when_selected(self):
        job = ci_job('package_tests')
        self.assertRegex(job, r"(?m)^    runs-on: .+ \|\| 'macos-15-intel' \}\}$")
        self.assertIn("needs.changes.outputs.exports != 'false' || needs.changes.outputs.model_download != 'false'", job)
        downloader = job.index('--filter ModelDownloaderTests')
        self.assertIn("if: env.MODEL_DOWNLOAD == 'true'", job[:downloader])
        # D66 mac-P1-3: no setup-python before the downloader's fixture server.
        self.assertLess(downloader, job.index('actions/setup-python'))
        exports = job.index("--filter 'ExportGoldenTests|")
        self.assertLess(exports, job.index('check-export-reference.py'))
        # Each exports step's own condition (not a neighbour's) names the area.
        for marker in ['- uses: actions/setup-python', '      id: exports\n', '- name: Independent pure metadata',
                       'name: exports-macos-15-intel']:
            with self.subTest(step=marker):
                self.assertIn("env.EXPORTS == 'true'", step_condition(job, marker))
        self.assertIn("env.MODEL_DOWNLOAD == 'true'", step_condition(job, 'name: downloader-macos-15-intel'))
        # The ARM kit job deliberately partitions its existing full-suite run;
        # its model filter and exact complement are checked below. No other job
        # may duplicate the downloader, and the Intel export filter stays unique.
        others = self.CI.replace(job, '')
        model_others = others.replace(ci_job('kit'), '')
        for workflow in (ROOT/'.github/workflows').glob('*.yml'):
            text = others if workflow.name == 'ci.yml' else workflow.read_text()
            model_text = model_others if workflow.name == 'ci.yml' else text
            with self.subTest(workflow=workflow.name):
                self.assertNotIn('--filter ModelDownloaderTests', model_text)
                self.assertNotIn("--filter 'ExportGoldenTests|", text)

    def test_kit_runs_one_locked_test_batch_with_bounded_scenarios(self):
        kit = ci_job('kit')
        self.assertIn('shell: python3 "${{ github.workspace }}/scripts/ci-heavy.py"', kit)
        self.assertEqual(len(re.findall(r'^      run: ', kit, re.M)), 1)
        self.assertEqual(kit.count("ZIRMETO_DEFER_KIT_RESTORE: '1'"), 1)
        self.assertIn("ZIRMETO_CI_LOCK_SECONDS: '6300'", kit)
        self.assertIn("ZIRMETO_CI_RUN_SECONDS: '1800'", kit)
        self.assertIn('timeout-minutes: 136', kit)
        self.assertIn('timeout-minutes: 145', kit)
        body = kit.split('    - name: Test\n', 1)[1].split('\n    - ', 1)[0]
        self.assertIn('python3 scripts/ci-products.py restore swiftpm build/ci-products\n'
                      '        python3 scripts/ci-products.py restore assets build/ci-products\n'
                      '        swift --version', body)
        self.assertEqual(re.findall(r'--deadline-seconds (\d+) --output build/unit-tests/([a-z-]+)', kit),
                         [('180', 'native-log'), ('480', 'browser'), ('300', 'library')])
        self.assertEqual(kit.count('swift test --skip-build --filter SharedPlacementTests'), 1)
        self.assertEqual(kit.count('actions/upload-artifact@'), 4)
        self.assertIn('export PATH="$RUNNER_TEMP/conformance-python/bin:$PATH"', kit)
        self.assertEqual(kit.count('python3 run-conformance.py --adapter'), 2)
        self.assertIn('TZ=UTC LANG=C ZIRMETO_LIBRARY_RESULTS=ux-library-vector-results', kit)

    def test_full_suite_partitions_keep_models_native_and_real_bookmark_coverage(self):
        kit = ci_job('kit')
        self.assertIn('vars.CM_MAC_RUNNER', kit)
        start = kit.index('    - name: Test\n')
        end = kit.index('\n    - ', start + 1)
        step = kit[start:end]
        self.assertNotRegex(step, r'(?m)^\s+if:', 'Both partitions must always run')
        commands = re.findall(
            r'^\s+python3 scripts/run-swift-tests.py --output (\S+) -- (.+)$',
            step, re.M)
        self.assertEqual(commands, [
            ('build/unit-tests/models', "swift test --skip-build --filter 'ModelDownloaderTests|ModelSupersessionTests'"),
            ('build/unit-tests/remaining', "swift test --skip-build --skip 'ModelDownloaderTests|ModelSupersessionTests|recordingAccessFollowsRenamedBookmarkAndFailsDuringMovePublication|Library|SearchTests|SharedPlacementTests'"),
        ])
        model_filter = 'ModelDownloaderTests|ModelSupersessionTests'
        self.assertEqual(kit.count("--filter '" + model_filter + "'"), 1)
        bookmark = 'recordingAccessFollowsRenamedBookmarkAndFailsDuringMovePublication'
        native_skip = model_filter + '|' + bookmark + '|Library|SearchTests|SharedPlacementTests'
        self.assertEqual(kit.count("--skip '" + native_skip + "'"), 1)
        sink, smoke = ci_job('native_sink'), ci_job('ux_app')
        for job_body in [sink, smoke]:
            self.assertIn('runs-on: macos-15\n', job_body)
            self.assertIn("swiftpm: 'true'", job_body)
            self.assertIn(' -- swift test --skip-build --filter ' + bookmark + '\n', job_body)
            self.assertIn('name: scoped-bookmark-${{ github.sha }}', job_body)
        self.assertIn("needs.changes.outputs.full_ci == 'true'", sink)
        self.assertIn("needs.changes.outputs.full_ci != 'true'", smoke)
        self.assertEqual(self.CI.count('--filter ' + bookmark + '\n'), 2)
        self.assertIn("--filter 'Library|SearchTests' --skip " + bookmark, kit)
        self.assertIn("ZIRMETO_OPUS_ASSETS: ${{ github.workspace }}/build/Opus", step)
        self.assertIn("ZIRMETO_EXPORT_REPORT_DIR: ${{ github.workspace }}/build/export-cases", step)
        for suite in ['ModelDownloaderTests', 'ModelSupersessionTests', bookmark,
                      'ModelManifestTests', 'D52WorstCaseRecordTests', 'ZirmetoLibraryTests.GoldenTests',
                      'ZirmetoSearchTests.SearchTests', 'SharedPlacementTests.testCleanFolders']:
            # Exactly one full-suite partition admits each example, including the real OS test.
            admitted = [bool(re.search(model_filter, suite)), not bool(re.search(native_skip, suite)),
                        suite == bookmark, bool(re.search('Library|SearchTests', suite)) and suite != bookmark,
                        'SharedPlacementTests' in suite]
            self.assertEqual(sum(admitted), 1, suite)
        for suite in ['ModelDownloaderTests', 'ModelSupersessionTests']:
            self.assertRegex(suite, model_filter)
        for suite in ['ModelManifestTests', 'D52WorstCaseRecordTests', 'ZirmetoLibraryTests.GoldenTests',
                      'ZirmetoSearchTests.SearchTests', 'SharedPlacementTests.testCleanFolders']:
            self.assertNotRegex(suite, model_filter)
        # Separate logs/stacks stay inside the single recursively uploaded artifact.
        self.assertIn('path: build/unit-tests\n', kit)

    def test_kit_runs_the_arm64_export_checks(self):
        kit = ci_job('kit')
        self.assertIn("assets: 'true'", kit)
        test = kit[kit.index('- name: Test\n'):kit.index('python3 scripts/run-swift-tests.py')]
        self.assertIn('-- swift test --skip-build',kit)
        self.assertIn('name: unit-tests-and-stacks',kit)
        self.assertIn('ZIRMETO_OPUS_ASSETS: ${{ github.workspace }}/build/Opus', test)
        self.assertIn('ZIRMETO_EXPORT_REPORT_DIR: ${{ github.workspace }}/build/export-cases', test)
        self.assertIn('python3 scripts/check-export-reference.py build/format-reference build/export-cases', kit)

    def test_window_captures_run_before_the_display_mode_changes(self):
        shot = (ROOT/'.github/workflows/ux-shot.yml').read_text()
        self.assertEqual(shot.count('runs-on:'), 1)
        self.assertLess(shot.index('python3 scripts/check-window-screenshots.py build/window-screenshots\n'),
                        shot.index('python3 scripts/hosted-display.py'))
        self.assertLess(shot.index('python3 scripts/hosted-display.py'),
                        shot.index('python3 scripts/check-window-screenshots.py build/board-screenshots 1120x720'))
        self.assertFalse((ROOT/'.github/workflows/ux-board-shot.yml').exists())

    def test_window_screenshots_scope_to_window_suite_and_bound_png_exports(self):
        shot = (ROOT/'.github/workflows/ux-shot.yml').read_text()
        # Both phases must scope xcodebuild to WindowScreenshots so unrelated suites
        # in ZirmetoWindowScreenshots (such as Beta 19 acceptance tests) do not run here.
        self.assertEqual(shot.count('test-without-building '), 2)
        self.assertEqual(shot.count('-only-testing:ZirmetoWindowScreenshots/WindowScreenshots'), 2)
        # Exporting PNGs, checking them, and cleaning DerivedData must not wait on
        # the shared host compiler lock (ci-heavy.py), and PNG exports are time-bounded
        # so a failed capture cannot starve the board-size phase.
        def step_block(name):
            marker = f'    - name: {name}\n'
            self.assertIn(marker, shot)
            rest = shot[shot.index(marker) + len(marker):]
            return rest.split('\n    - ', 1)[0]
        for capture in ('Capture actual windows with XCUITest', 'Capture 1120 by 720 windows and sheet'):
            block = step_block(capture)
            self.assertIn('shell: bash', block)
            self.assertIn('"$DEVELOPER_DIR/usr/bin/xcodebuild" test-without-building -xctestrun ', block)
            self.assertIn('-parallel-testing-enabled NO', block)
            self.assertNotIn('continue-on-error', block)
        self.assertIn('command -v displayplacer >/dev/null || python3 scripts/ci-heavy.py brew install displayplacer',
                      step_block('Install capture tools'))
        for export_step in ('Export window PNGs', 'Export board-size PNGs'):
            block = step_block(export_step)
            self.assertIn('shell: bash', block, export_step)
            self.assertIn('timeout-minutes: 2', block, export_step)
        for fast_step in ('Require a qualified GUI session',
                          'Install capture tools',
                          'Select and verify a larger display mode',
                          'Require both whole-window PNGs',
                          'Require exact board-size PNGs',
                          'Clean screenshot DerivedData after artifact upload'):
            self.assertIn('shell: bash', step_block(fast_step), fast_step)


class RentedRunnerRouting(unittest.TestCase):
    def evaluate(self, expression, event, head, label, runner, build_pool='', ref='refs/heads/main',
                 repo='codemyriad/zirmeto-mac'):
        expression=expression.strip().removeprefix('${{').removesuffix('}}').strip()
        expression=expression.replace('&&',' and ').replace('||',' or ')
        payload=SimpleNamespace(pull_request=SimpleNamespace(head=SimpleNamespace(repo=SimpleNamespace(full_name=head)))) if event=='pull_request' else SimpleNamespace()
        github=SimpleNamespace(event_name=event,repository=repo,event=payload,ref=ref)
        variables=SimpleNamespace(CM_MAC_RUNNER=label,CM_MAC_GUI_RUNNER=label,CM_MAC_BUILD_RUNNER=build_pool)
        return eval(expression,{'__builtins__':{}},{'github':github,'vars':variables,
                    'matrix':SimpleNamespace(runner=runner),'fromJSON':json.loads})

    def worker(self):
        return (ROOT/'.github/workflows/ux-whistle.yml').read_text().split('  worker:',1)[1].split('  bundle:',1)[0]

    def runner_expressions(self):
        for path in sorted((ROOT/'.github/workflows').glob('*.yml')):
            for name,job in re.findall(r'(?ms)^  ([\w-]+):\n(.*?)(?=^  [\w-]+:|\Z)',path.read_text()):
                match=re.search(r'^    runs-on: (.+(?:\n      .+)*)',job,re.M)
                if not match:
                    continue
                route=match.group(1).removeprefix('>-')
                if 'vars.CM_MAC' in route:
                    yield path.name,name,' '.join(route.split())

    def test_build_pool_is_opt_in_for_trusted_build_release_kit_and_worker_jobs_only(self):
        canonical='codemyriad/zirmeto-mac'
        pool=['self-hosted','macOS','ARM64','cm-mac-m4','macos-26']
        expected_jobs={('ci-build.yml','build'),('ci-build-release.yml','release'),('ci.yml','kit'),('ci.yml','ux_workers')}
        routes=list(self.runner_expressions())
        self.assertEqual({(path,name) for path,name,expr in routes if 'vars.CM_MAC_BUILD_RUNNER' in expr},expected_jobs)
        for path,name,expr in routes:
            for event,repo,head,ref,eligible in [
                ('pull_request',canonical,canonical,'refs/pull/42/merge',True),
                ('pull_request',canonical,'fork/repo','refs/pull/42/merge',False),
                ('pull_request',canonical,'','refs/pull/42/merge',False),
                ('pull_request','another/mac','another/mac','refs/pull/42/merge',False),
                ('push',canonical,'','refs/heads/main',True),
                ('push',canonical,'','refs/heads/dev',False),
                ('push',canonical,'','refs/tags/v1',False),
                ('push','another/mac','','refs/heads/main',False),
                *[(e,canonical,'','refs/heads/main',False) for e in
                  ('schedule','workflow_dispatch','pull_request_target','workflow_run','issue_comment','workflow_call','unknown')],
            ]:
                for hosted in ('macos-15','macos-15-intel'):
                    for label in ('cm-mac-m4','','another-pool'):
                        normal=self.evaluate(expr,event,head,label,hosted,'',ref,repo)
                        for requested in ('macos-26','xcode-27','unexpected',''):
                            allowed=(eligible and (path,name) in expected_jobs and
                                     label=='cm-mac-m4' and requested=='macos-26')
                            with self.subTest(path=path,job=name,event=event,head=head,label=label,requested=requested):
                                self.assertEqual(self.evaluate(expr,event,head,label,hosted,requested,ref,repo),
                                                 pool if allowed else normal)

    def test_actual_expressions_route_only_trusted_jobs_with_a_configured_runner(self):
        producer=(ROOT/'.github/workflows/ci-build.yml').read_text()
        # Evaluate every actual rented-runner expression, including reusable workflows.
        routes=[(path,route) for path,_,route in self.runner_expressions()]
        self.assertEqual(len(routes),11)
        events=['push','schedule','workflow_dispatch','pull_request',
                'pull_request_target','workflow_run','issue_comment','workflow_call',
                'release','repository_dispatch','deployment_status','check_run','unknown']
        for name,route in routes:
            for runner in ['macos-15','macos-15-intel']:
                fallback_match=re.search(r"\|\| (matrix\.runner|'([^']+)') \}\}$",route)
                self.assertIsNotNone(fallback_match,route)
                fallback=runner if fallback_match.group(1)=='matrix.runner' else fallback_match.group(2)
                self.assertIn(fallback,['macos-15','macos-15-intel','macos-26'])
                for event in events:
                    for head in ['codemyriad/zirmeto-mac','fork/repo','']:
                        for label in ['cm-mac-m4','']:
                            trusted=event in ['push','schedule','workflow_dispatch'] or (event=='pull_request' and head=='codemyriad/zirmeto-mac')
                            expected=label if trusted and label else fallback
                            with self.subTest(workflow=name,route=route,runner=runner,event=event,head=head,label=label):
                                self.assertEqual(self.evaluate(route,event,head,label,runner),expected)
        rows=re.findall(r'- runner: (\S+)\n\s+arch: (\S+)',self.worker())
        self.assertEqual(rows,[('macos-15','arm64'),('macos-15-intel','x86_64')])
        matrix_expr=re.search(r'^      matrix: \$\{\{ (.+) \}\}$',producer,re.M).group(1)
        matrix_py=matrix_expr.replace('&&',' and ').replace('||',' or ')
        for include_intel,expected_rows in [
            (True,[{'runner':'macos-15','arch':'arm64'},{'runner':'macos-15-intel','arch':'x86_64'}]),
            (False,[{'runner':'macos-15','arch':'arm64'}]),
        ]:
            evaluated=eval(matrix_py,{'__builtins__':{},'fromJSON':json.loads},{'inputs':SimpleNamespace(include_intel=include_intel)})
            self.assertEqual(evaluated,{'include':expected_rows})

    def test_screenshot_derived_data_is_job_owned_and_cleaned_around_artifacts(self):
        shot=(ROOT/'.github/workflows/ux-shot.yml').read_text()
        self.assertEqual(shot.count('-derivedDataPath "$RUNNER_TEMP/zirmeto-window-screenshots-derived-data"'),2)
        self.assertEqual(shot.count('run: rm -rf -- "$RUNNER_TEMP/zirmeto-window-screenshots-derived-data"'),2)
        self.assertLess(shot.index('- name: Clean interrupted screenshot DerivedData'),shot.index('- uses: actions/checkout'))
        cleanup=shot.index('- name: Clean screenshot DerivedData after artifact upload')
        self.assertGreater(cleanup,shot.rindex('- uses: actions/upload-artifact'))
        self.assertIn('if: always()',shot[cleanup:])

    def test_intel_products_are_named_cross_built_and_run_as_x86_64_wherever_the_job_lands(self):
        producer=(ROOT/'.github/workflows/ci-build.yml').read_text()
        action=(ROOT/'.github/actions/ci-products/action.yml').read_text()
        # The producer names its row's architecture for the compiler and for the packed identity.
        self.assertIn('      ZIRMETO_CI_ARCH: ${{ matrix.arch }}\n',producer)
        self.assertIn('          swift build --build-tests --arch ${{ matrix.arch }}\n',producer)
        self.assertEqual(producer.count('swift build'),1)
        # Restoring picks the same name and proves the machine executes it before any download.
        self.assertIn('run: bash scripts/ci-product-arch.sh\n',action)
        self.assertNotIn('uname',action)
        self.assertLess(action.index('scripts/ci-product-arch.sh'),action.index('actions/download-artifact'))
        # Every routed consumer of x86_64 products runs each of its own steps as x86_64.
        package=ci_job('package_tests')
        self.assertIn('      ZIRMETO_CI_ARCH: x86_64\n',package)
        self.assertIn('    defaults:\n      run:\n        shell: python3 "${{ github.workspace }}/scripts/ci-heavy.py" arch -x86_64 /bin/bash --noprofile --norc -eo pipefail {0}\n',package)
        worker=self.worker()
        self.assertIn('      ZIRMETO_CI_ARCH: ${{ matrix.arch }}\n',worker)
        self.assertIn('    defaults:\n      run:\n        shell: python3 "${{ github.workspace }}/scripts/ci-heavy.py" arch -${{ matrix.arch }} /bin/bash --noprofile --norc -eo pipefail {0}\n',worker)
        for job in [package,worker]:
            self.assertNotRegex(
                job,
                r'(?m)^\s+shell: (?!python3 "\$\{\{ github\.workspace \}\}/scripts/ci-heavy\.py" arch -|/bin/bash scripts/ci-arch-shell\.sh \{0\}$)',
                'no step may leave the product architecture',
            )
            self.assertNotIn('swift build',job)
        # Hosted runners install Python 3.12. A rented Mac cannot (the installer needs /Users/runner):
        # its Intel Whistle row uses the selected Xcode's universal Python, and the worker job checks
        # the interpreter has the products' architecture before it compiles its constructor fixture.
        self.assertRegex(step_condition(package,'- uses: actions/setup-python'),r"&& runner\.environment == 'github-hosted' \}\}$")
        self.assertEqual("runner.environment == 'github-hosted'",step_condition(worker,'- uses: actions/setup-python'))
        marker="- name: Use the selected Xcode's universal Python for the Intel row on a rented Mac"
        self.assertEqual("runner.environment != 'github-hosted' && matrix.arch == 'x86_64'",step_condition(worker,marker))
        rented=worker[worker.index(marker):];rented=rented[:rented.index('\n    - ',1)]
        self.assertIn('ln -sf "$(xcrun -f python3)" "$RUNNER_TEMP/python/python3"\n',rented)
        self.assertIn('echo "$RUNNER_TEMP/python" >> "$GITHUB_PATH"',rented)
        check='''    - run: test "$(python3 -c 'import platform; print(platform.machine())')" = "$ZIRMETO_CI_ARCH"\n'''
        self.assertLess(worker.index(marker),worker.index(check))
        self.assertLess(worker.index(check),worker.index('scripts/test-whistle-worker.py'))
        # The artifact names of the Intel reports are unchanged.
        self.assertIn('name: whistle-${{ matrix.runner }}\n',worker)
        for name in ['name: downloader-macos-15-intel\n','name: exports-macos-15-intel\n']:self.assertIn(name,package)

    def test_unqualified_gui_jobs_and_artifact_names_remain_hosted(self):
        self.assertIn('runs-on: macos-15\n',ci_job('native_sink'))
        # App, XPC and GUI jobs need a login session; both their architectures stay hosted.
        for name in ['ux-parakeet.yml','ux-browser-setup.yml']:
            body=(ROOT/'.github/workflows'/name).read_text().split('\n  parakeet:\n' if name == 'ux-parakeet.yml' else '  setup:',1)[1]
            self.assertIn('runner: [macos-15, macos-15-intel]\n',body)
            self.assertIn('runs-on: ${{ matrix.runner }}\n',body)
            self.assertNotIn('ZIRMETO_CI_ARCH',body)
            # Their hosted Intel row compiles SwiftPM itself after a rented Mac built the products.
            job=body[body.index('runner: [macos-15, macos-15-intel]'):]
            self.assertEqual(re.search(r'(?m)^    timeout-minutes: (\d+)$',job).group(1),'25',name)
        for name in ['ux-shot.yml']:
            gui=(ROOT/'.github/workflows'/name).read_text()
            self.assertIn('vars.CM_MAC_GUI_RUNNER',gui,name) # Event matrix above evaluates the actual selector.
            self.assertIn('python3 scripts/gui_session.py',gui,name)
            self.assertNotIn('cancel-in-progress: true',gui,name)
            self.assertNotIn('concurrency:',gui,name) # One runner queues all GUI jobs without dropping pending work.
            self.assertNotIn('CM_MAC_RUNNER',gui,name)

        boards=(ROOT/'.github/workflows/ux-boards.yml').read_text()
        ux_jobs=dict(re.findall(r'^  (\w+):\n(.*?)(?=^  \S|^\S|\Z)',boards.split('\njobs:\n',1)[1],re.M|re.S))
        board_job,native,diagnostics,macos27=ux_jobs['boards'],ux_jobs['spectrogram'],ux_jobs['spectrogram_diagnostics'],ux_jobs['acceptance_macos27']
        self.assertNotIn('CM_MAC_GUI_RUNNER',board_job)
        self.assertIn('runs-on: macos-15',board_job)
        self.assertIn('name: b19-acceptance-screenshots-macos15',board_job)
        self.assertIn('vars.CM_MAC_GUI_RUNNER',native)
        self.assertIn('python3 scripts/gui_session.py',native)
        self.assertEqual("runner.environment == 'github-hosted'",step_condition(native,'- uses: actions/setup-python'))
        self.assertEqual("runner.environment == 'github-hosted'",step_condition(native,'- name: Disable Spotlight'))
        self.assertIn('command -v displayplacer',native)
        self.assertIn('Clean interrupted profiling DerivedData',diagnostics)
        self.assertIn('Clean profiling DerivedData after artifact upload',diagnostics)
        for req in ['vars.CM_MAC_GUI_RUNNER',"|| 'macos-26' }}",'needs: [build]',
                    'pull-requests: write',
                    "CI_XCODE_PREFER: '27'",'bash scripts/ci-select-xcode.sh',
                    'sw_vers -productVersion',
                    'python3 scripts/gui_session.py','python3 scripts/hosted-display.py',
                    'D1196BluetoothUITests','D1197FocusAndControlsTests','D1198MeetingListTests',
                    'D1199SidebarAndToolbarTests','D1200MeetingAndRecordingPageTests',
                    'scripts/b19-acceptance-summary.py',
                    'scripts/check-acceptance-screenshots.py',
                    "name: b19-acceptance-screenshots-macos${{ steps.host_env.outputs.os_version || '27' }}",
                    'Clean interrupted Beta 19 macOS 27 DerivedData','Clean Beta 19 macOS 27 DerivedData after artifact upload']:
            self.assertIn(req,macos27)
        self.assertNotIn('TODO(D-1203)',macos27)
        acceptance_step=macos27.split('- name: Beta 19 acceptance UI tests (macOS 27)',1)[1].split('\n    - name: ',1)[0]
        self.assertNotIn('continue-on-error',acceptance_step)
        self.assertEqual("runner.environment == 'github-hosted'",step_condition(macos27,'- uses: actions/setup-python'))
        body=(ROOT/'.github/workflows/ux-whistle.yml').read_text().split('  bundle:',1)[1]
        self.assertIn('runs-on: macos-15',body)
        producer=(ROOT/'.github/workflows/ci-build.yml').read_text()
        action=(ROOT/'.github/actions/ci-products/action.yml').read_text()
        self.assertIn('name: ci-swiftpm-${{ matrix.arch }}\n',producer)
        self.assertIn('name: ci-swiftpm-${{ steps.arch.outputs.name }}\n',action)
        for name in ['ci-assets','ci-runtime','ci-parakeet','ci-debug']:
            self.assertIn('name: '+name+'\n',producer)
            self.assertIn('name: '+name+'\n',action)
        self.assertIn('name: ci-release\n',action)
        self.assertNotIn('-headless',producer+action)

    def test_split_jobs_preserve_each_native_and_app_proof_once(self):
        parakeet=(ROOT/'.github/workflows/ux-parakeet.yml').read_text()
        runtime,app=parakeet.split('  runtime:',1)[1].split('\n  parakeet:\n',1)
        self.assertIn('needs: [build]\n',runtime)
        self.assertNotIn("release: 'true'",runtime)
        for marker in ["--filter 'Parakeet|ProgressTests'",'scripts/test-parakeet-worker.py']:
            self.assertEqual(parakeet.count(marker),1)
            self.assertIn(marker,runtime)
        for marker in ['scripts/test-model-network-app.py','scripts/test-parakeet-app.py']:
            self.assertEqual(parakeet.count(marker),1)
            self.assertIn(marker,app)
        self.assertIn('name: parakeet-runtime-${{ matrix.runner }}',runtime)
        self.assertIn('name: parakeet-${{ matrix.runner }}',app)
        self.assertIn("if: runner.environment == 'github-hosted'",runtime)
        self.assertIn('test "$(python3 -c',runtime)
        self.assertIn('ln -sf "$(xcrun -f python3)"',runtime)
        browser=(ROOT/'.github/workflows/ux-browser-setup.yml').read_text()
        control,setup=browser.split('  control:',1)[1].split('  setup:',1)
        for marker in ["--filter 'ZirmetoBrowserControlTests|ZirmetoBrowserSetupTests|ZirmetoSpectrogramTests'",
                       'conformance/check-call-lifecycle.py','conformance/control/run.py']:
            self.assertEqual(browser.count(marker),1)
            self.assertIn(marker,control)
        self.assertIn('scripts/test-browser-connect.py',setup)
        self.assertIn('python3 -m venv "$RUNNER_TEMP/control-python"',control)
        kit,sink=ci_job('kit'),ci_job('native_sink')
        self.assertNotIn('scripts/run-native-ci.py',kit)
        self.assertEqual(sink.count('scripts/run-native-ci.py --mode sink-only'),1)
        self.assertIn('name: native-recording-${{ github.sha }}',sink)
        self.assertIn('python3 -m venv "$RUNNER_TEMP/conformance-python"',kit)
        self.assertEqual("runner.environment == 'github-hosted'",step_condition(kit,'- uses: actions/setup-python'))
        for job in [runtime,control]:
            self.assertIn('ZIRMETO_CI_ARCH: ${{ matrix.arch }}',job)
            self.assertIn('shell: python3 "${{ github.workspace }}/scripts/ci-heavy.py" arch -${{ matrix.arch }} /bin/bash --noprofile --norc -eo pipefail {0}',job)
            self.assertEqual(re.findall(r'- runner: (\S+)\n\s+arch: (\S+)',job),
                             [('macos-15','arm64'),('macos-15-intel','x86_64')])

    def test_producers_and_restorers_select_the_same_xcode_and_fingerprint_caches(self):
        producer=(ROOT/'.github/workflows/ci-build.yml').read_text()
        action=(ROOT/'.github/actions/ci-products/action.yml').read_text()
        for body in [producer,action]:
            self.assertIn('bash scripts/ci-select-xcode.sh',body)
            self.assertNotIn('sudo xcode-select',body)
        keys=[line for line in producer.splitlines() if any(marker in line for marker in
            ['key: swiftpm-','restore-keys: swiftpm-','key: pinned-fetches-','restore-keys: pinned-fetches-'])]
        self.assertEqual(len(keys),3)
        for line in keys:self.assertIn('steps.xcode.outputs.fingerprint',line)
        for line in keys:
            if 'swiftpm-' in line:self.assertIn('steps.xcode.outputs.workspace',line)
            else:self.assertNotIn('steps.xcode.outputs.workspace',line)
        self.assertIn('scripts/ci-test-xcode.py',ci_job('changes'))


class CompiledCacheCoherence(unittest.TestCase):
    def test_changed_inputs_cannot_restore_partial_compiled_objects(self):
        body=(ROOT/'.github/workflows/ci-build.yml').read_text()
        cache=body.split('path: .build\n',1)[1].split('      - name:',1)[0]
        self.assertNotIn('restore-keys:',cache,"Cross-input restoration can retain an incompatible native client")
        key=re.search(r'(?m)^\s+key: (.+)$',cache).group(1)
        self.assertIn('steps.swiftpm_key.outputs.hash',key)
        self.assertIn('matrix.arch',key)
        self.assertIn('steps.xcode.outputs.fingerprint',key)
        self.assertIn('steps.xcode.outputs.workspace',key)
        self.assertNotIn('key: swiftpm-${{ matrix.arch }}',cache,"Invalidate already-saved incoherent objects")
        inputs=body.split('- id: swiftpm_key',1)[1].split('- uses:',1)[0]
        package=(ROOT/'Package.swift').read_text()
        custom_roots={p.split('/',1)[0]+'/**' for p in re.findall(r'path:\s*"([^"]+)"',package)}
        self.assertTrue(custom_roots,"Exercise the package's custom target roots")
        for pattern in ('Package.swift','Package.resolved','Sources/**','Tests/**',*sorted(custom_roots)):
            self.assertIn(pattern,inputs)


class ProductArchitecture(unittest.TestCase):
    """scripts/ci-product-arch.sh with private fake `uname`, `arch` and `sudo` commands."""
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory();self.addCleanup(self.temp.cleanup)
        self.root=Path(self.temp.name);self.bin=self.root/'bin';self.bin.mkdir()
        self.state=self.root/'translation'
        self.tool('uname','printf "%s\\n" "$FAKE_MACHINE"')
        # A machine runs its own architecture; Apple Silicon also runs x86_64 once translation exists.
        self.tool('arch','[[ "$2 $3" = "/usr/bin/uname -m" ]]\nwant="${1#-}"\n'
                  'if [[ "$want" = "$FAKE_MACHINE" || ( "$FAKE_MACHINE" = arm64 && "$want" = x86_64 && -e "$FAKE_STATE" ) ]]; then printf "%s\\n" "$want"\n'
                  'else echo "arch: Bad CPU type in executable" >&2; exit 1; fi')
        self.tool('sudo','[[ "$*" = "-n softwareupdate --install-rosetta --agree-to-license" ]]\necho called >> "$FAKE_SUDO_LOG"\n'
                  '[[ "$FAKE_SUDO" = works ]] || exit 1\n: > "$FAKE_STATE"')

    def tool(self,name,body):
        path=self.bin/name;path.write_text('#!/bin/bash\nset -eu\n'+body+'\n');path.chmod(0o755)

    def run_script(self,machine,requested=None,translation=False,sudo='fails'):
        if translation:self.state.write_text('')
        elif self.state.exists():self.state.unlink()
        output=self.root/'outputs';output.write_text('');log=self.root/'sudo.log';log.write_text('')
        env=self.environment(machine,requested,sudo,output,log)
        result=subprocess.run(['/bin/bash',str(ROOT/'scripts/ci-product-arch.sh')],env=env,capture_output=True,text=True)
        self.assertFalse((self.root/'install.lock').exists(),'the install lock is always released')
        return result,output.read_text(),log.read_text().count('called')

    def environment(self,machine,requested,sudo,output,log):
        env=dict(PATH=str(self.bin)+':/usr/bin:/bin',GITHUB_OUTPUT=str(output),FAKE_MACHINE=machine,FAKE_STATE=str(self.state),
                 FAKE_SUDO=sudo,FAKE_SUDO_LOG=str(log),CI_ROSETTA_LOCK=str(self.root/'install.lock'),FAKE_RELEASE=str(self.root/'release'))
        if requested is not None:env['ZIRMETO_CI_ARCH']=requested
        return env

    def test_self_hosted_arch_probes_only_take_the_host_lock_for_installation(self):
        output = self.root/'out'
        log = self.root/'sudo.log'
        lock = self.root/'heavy.lock'
        env = self.environment('arm64','arm64','works',output,log)
        env.update(RUNNER_ENVIRONMENT='self-hosted', ZIRMETO_HEAVY_LOCK=str(lock))
        script = ['/bin/bash', str(ROOT/'scripts/ci-product-arch.sh')]
        subprocess.run(script, env=env, check=True, capture_output=True)
        self.assertFalse(lock.exists())
        env['ZIRMETO_CI_ARCH'] = 'x86_64'
        subprocess.run(script, env=env, check=True, capture_output=True)
        self.assertTrue(lock.is_file())
        self.assertEqual(log.read_text(), 'called\n')
        lock.unlink()
        subprocess.run(script, env=env, check=True, capture_output=True)
        self.assertFalse(lock.exists())
        self.assertEqual(output.read_text().splitlines(), ['name=arm64', 'name=x86_64', 'name=x86_64'])

    def test_two_runners_of_one_mac_install_once_and_both_continue(self):
        # softwareupdate refuses a second concurrent install. The fake installer does the same and
        # only finishes once the test has seen the second runner waiting for the first.
        self.tool('sudo','[[ "$*" = "-n softwareupdate --install-rosetta --agree-to-license" ]]\necho called >> "$FAKE_SUDO_LOG"\n'
                  'mkdir "$FAKE_STATE.installing" || exit 1\nIFS= read -r release < "$FAKE_RELEASE"\n: > "$FAKE_STATE"\nrmdir "$FAKE_STATE.installing"')
        os.mkfifo(self.root/'release')
        outputs=[self.root/'first.out',self.root/'second.out'];log=self.root/'sudo.log';log.write_text('')
        for output in outputs:output.write_text('')
        start=lambda output:subprocess.Popen(['/bin/bash',str(ROOT/'scripts/ci-product-arch.sh')],text=True,stdout=subprocess.PIPE,stderr=subprocess.PIPE,
                                             env=self.environment('arm64','x86_64','works',output,log))
        first=start(outputs[0])
        self.addCleanup(lambda:[process.kill() for process in (first,) if process.poll() is None])
        self.assertEqual(first.stdout.readline(),'Rosetta 2 is missing on this runner; installing it\n')
        second=start(outputs[1])
        self.addCleanup(lambda:[process.kill() for process in (second,) if process.poll() is None])
        self.assertEqual(second.stderr.readline(),'Another runner is installing Rosetta 2; waiting for it\n')
        self.assertIsNone(second.poll(),'the second runner must not fail while the first installs')
        (self.root/'release').write_text('continue\n')
        for process,output in zip([first,second],outputs):
            self.assertEqual(process.wait(timeout=60),0,process.stderr.read())
            self.assertEqual(output.read_text(),'name=x86_64\n')
            process.stdout.close();process.stderr.close()
        self.assertEqual(log.read_text().count('called'),1)
        self.assertFalse((self.root/'install.lock').exists())

    def test_an_abandoned_install_lock_fails_clearly_without_a_second_installer(self):
        (self.root/'install.lock').mkdir()
        output=self.root/'outputs';output.write_text('');log=self.root/'sudo.log';log.write_text('')
        env=dict(self.environment('arm64','x86_64','works',output,log),CI_ROSETTA_WAIT='0')
        result=subprocess.run(['/bin/bash',str(ROOT/'scripts/ci-product-arch.sh')],env=env,capture_output=True,text=True)
        self.assertEqual((result.returncode,output.read_text(),log.read_text()),(1,'',''))
        self.assertIn('cannot execute x86_64 products',result.stderr)
        self.assertTrue((self.root/'install.lock').is_dir(),'another runner owns it')

    def test_a_job_without_a_named_architecture_uses_the_machines_own(self):
        for machine in ['arm64','x86_64']:
            with self.subTest(machine=machine):
                result,output,installs=self.run_script(machine)
                self.assertEqual((result.returncode,output,installs),(0,'name='+machine+'\n',0),result.stderr)

    def test_hosted_intel_and_translating_apple_silicon_both_name_x86_64(self):
        for machine,translation in [('x86_64',False),('arm64',True)]:
            with self.subTest(machine=machine):
                result,output,installs=self.run_script(machine,'x86_64',translation)
                self.assertEqual((result.returncode,output,installs),(0,'name=x86_64\n',0),result.stderr)
        result,output,installs=self.run_script('arm64','arm64')
        self.assertEqual((result.returncode,output,installs),(0,'name=arm64\n',0),result.stderr)

    def test_missing_translation_is_installed_once_or_fails_before_any_product_is_named(self):
        result,output,installs=self.run_script('arm64','x86_64',sudo='works')
        self.assertEqual((result.returncode,output,installs),(0,'name=x86_64\n',1),result.stderr)
        result,output,installs=self.run_script('arm64','x86_64',sudo='fails')
        self.assertEqual((result.returncode,output,installs),(1,'',1))
        self.assertIn('cannot execute x86_64 products',result.stderr)

    def test_products_this_machine_can_never_run_or_unknown_names_fail(self):
        result,output,installs=self.run_script('x86_64','arm64',sudo='works')
        self.assertEqual((result.returncode,output,installs),(1,'',0))
        self.assertIn('cannot execute arm64 products',result.stderr)
        for name in ['universal','x86_64 ','i386']:
            with self.subTest(name=name):
                result,output,installs=self.run_script('arm64',name,translation=True)
                self.assertEqual((result.returncode,output,installs),(1,'',0))
                self.assertIn('Unsupported ZIRMETO_CI_ARCH',result.stderr)

    def test_ci_arch_shell_dispatches_under_configured_arch(self):
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            log = tmp / 'arch-args.txt'
            fake_arch = tmp / 'arch'
            fake_arch.write_text(
                '#!/bin/bash\n'
                f'printf "%s\\n" "$@" > "{log}"\n'
                'shift\n'
                'exec "$@"\n'
            )
            fake_arch.chmod(0o755)
            step_script = tmp / 'step.sh'
            step_script.write_text('echo "ran-ok"\n')
            env = {**os.environ, 'PATH': f'{tmp}:{os.environ.get("PATH", "")}'}
            for arch_name in ('arm64', 'x86_64'):
                with self.subTest(arch=arch_name):
                    result = subprocess.run(
                        ['/bin/bash', str(ROOT / 'scripts/ci-arch-shell.sh'), str(step_script)],
                        env={**env, 'ZIRMETO_CI_ARCH': arch_name},
                        capture_output=True, text=True,
                    )
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(result.stdout.strip(), 'ran-ok')
                    self.assertEqual(
                        log.read_text().splitlines(),
                        [f'-{arch_name}', '/bin/bash', '--noprofile', '--norc', '-eo', 'pipefail', str(step_script)],
                    )
            bad = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/ci-arch-shell.sh'), str(step_script)],
                env={**env, 'ZIRMETO_CI_ARCH': 'universal'},
                capture_output=True, text=True,
            )
            self.assertEqual(bad.returncode, 1)
            self.assertIn('Unsupported ZIRMETO_CI_ARCH', bad.stderr)
            missing = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/ci-arch-shell.sh'), str(step_script)],
                env={k: v for k, v in env.items() if k != 'ZIRMETO_CI_ARCH'},
                capture_output=True, text=True,
            )
            self.assertNotEqual(missing.returncode, 0)


class Transport(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name).resolve()
        self.patch = patch.object(products, 'ROOT', self.root); self.patch.start()
        self.identity = dict(kind='swiftpm', commit='a'*40, arch='arm64', xcode='Xcode 16.4', pins={},workspace=str(self.root))
        self.identity_patch = patch.object(products, 'identity', return_value=self.identity); self.identity_patch.start()
        arch = patch.dict(os.environ, ZIRMETO_CI_ARCH='arm64'); arch.start(); self.addCleanup(arch.stop)
        folder = self.root/'.build/arm64/debug'; folder.mkdir(parents=True)
        self.macho = self.thin(0x0100000c)
        self.executable = folder/'worker'; self.executable.write_bytes(self.macho); self.executable.chmod(0o755)
        self.tests = folder/'ZirmetoKitPackageTests.xctest/Contents/MacOS/ZirmetoKitPackageTests'
        self.tests.parent.mkdir(parents=True); self.tests.write_bytes(self.macho)
        (self.root/'.build/debug').symlink_to('arm64/debug')
        self.output = self.root/'upload'

    def tearDown(self):
        self.identity_patch.stop(); self.patch.stop(); self.temp.cleanup()

    @staticmethod
    def thin(cpu, magic=b'\xcf\xfa\xed\xfe'):
        """A minimal Mach-O header: enough for the architecture check, never executed."""
        return magic + cpu.to_bytes(4, 'little') + b'\0'*24

    def test_stale_opus_pin_is_rejected_before_staging(self):
        source=self.root/'assets/Opus';source.mkdir(parents=True)
        expected=self.root/'Opus';expected.mkdir()
        (expected/'pins.json').write_text('{"version":"new"}')
        (source/'pins.json').write_text('{"version":"old"}')
        (source/'unsigned-sha256.json').write_text('{}')
        destination=self.root/'staged'
        with patch.dict(os.environ,ZIRMETO_CI_ASSETS=str(self.root/'assets')):
            with self.assertRaisesRegex(ValueError,'Opus pin mismatch'):
                products.stage_assets('Opus',destination)
            self.assertFalse(destination.exists())
            (source/'pins.json').write_text((expected/'pins.json').read_text())
            products.stage_assets('Opus',destination)
            self.assertEqual((destination/'pins.json').read_bytes(),(expected/'pins.json').read_bytes())

    def test_archive_preserves_executable_and_relative_link(self):
        products.pack('swiftpm', self.output)
        self.executable.unlink()
        products.unpack('swiftpm', self.output)
        self.assertTrue(os.access(self.executable, os.X_OK))
        self.assertEqual((self.root/'.build/debug/worker').read_bytes(), self.macho)

    def test_kit_download_check_does_not_restore_and_restore_rechecks_bytes(self):
        products.pack('swiftpm', self.output)
        self.executable.unlink()
        with patch.object(products.subprocess, 'run') as build:
            products.verify_download('swiftpm', self.output)
            self.assertFalse(self.executable.exists())
            (self.output/'swiftpm.tar.gz').write_bytes(b'truncated')
            with self.assertRaises(products.TransferError):
                products.restore('swiftpm', self.output)
            self.assertFalse(self.executable.exists())
            build.assert_not_called()

    def test_relocated_swiftpm_is_not_extracted_and_builds_in_the_consumer(self):
        products.pack('swiftpm', self.output)
        self.executable.unlink()
        consumer = {**self.identity, 'workspace': '/private/other-runner/checkout'}
        with patch.object(products, 'identity', return_value=consumer):
            with self.assertRaises(products.WorkspaceMismatch):
                products.unpack('swiftpm', self.output)
            self.assertFalse(self.executable.exists())
            with patch.object(products.subprocess, 'run') as build:
                products.restore('swiftpm', self.output)
                build.assert_called_once_with(['swift','build','--build-tests','--arch','arm64'],cwd=self.root,check=True)
            # A rented Mac compiles the job's architecture, not its own, and checks the result.
            intel,arm=self.thin(0x01000007),self.macho
            with patch.dict(os.environ,ZIRMETO_CI_ARCH='x86_64'),patch.object(products,'identity',return_value={**consumer,'arch':'x86_64'}):
                (self.output/'swiftpm.json').write_text(json.dumps({**json.loads((self.output/'swiftpm.json').read_text()),'arch':'x86_64'}))
                self.executable.write_bytes(intel);self.tests.write_bytes(intel)
                with patch.object(products.subprocess, 'run') as build:
                    products.restore('swiftpm', self.output)
                    build.assert_called_once_with(['swift','build','--build-tests','--arch','x86_64'],cwd=self.root,check=True)
                for worker,tests,message in [(arm,intel,'worker is arm64, not x86_64'),(intel,arm,'ZirmetoKitPackageTests is arm64, not x86_64')]:
                    self.executable.write_bytes(worker);self.tests.write_bytes(tests)
                    with patch.object(products.subprocess, 'run'):
                        with self.assertRaisesRegex(ValueError,message): products.restore('swiftpm', self.output)
                # A build that leaves no test bundle where consumers load it is not accepted either.
                self.executable.write_bytes(intel);self.tests.unlink()
                with patch.object(products.subprocess, 'run'):
                    with self.assertRaisesRegex(ValueError,'No x86_64 test bundle'): products.restore('swiftpm', self.output)
            self.tests.write_bytes(arm);self.executable.unlink()
            self.assertFalse(self.executable.exists(), 'Foreign objects never reach the consumer')

    def test_compatible_workspace_restores_without_compiling(self):
        products.pack('swiftpm', self.output)
        self.executable.unlink()
        with patch.object(products.subprocess, 'run') as build:
            products.restore('swiftpm', self.output)
            build.assert_not_called()
        self.assertEqual(self.executable.read_bytes(),self.macho)

    def test_relocated_product_does_not_hide_tampering_or_build_failure(self):
        products.pack('swiftpm', self.output)
        consumer = {**self.identity, 'workspace': '/private/other-runner/checkout'}
        with patch.object(products, 'identity', return_value=consumer):
            with patch.object(products.subprocess, 'run', side_effect=subprocess.CalledProcessError(1,'swift')):
                with self.assertRaises(subprocess.CalledProcessError): products.restore('swiftpm', self.output)
            with (self.output/'swiftpm.tar.gz').open('ab') as stream: stream.write(b'tampered')
            with patch.object(products.subprocess, 'run') as build:
                with self.assertRaises(products.TransferError): products.restore('swiftpm', self.output)
                build.assert_not_called()
        products.pack('swiftpm', self.output)
        for key in ['commit','arch','xcode','pins','workspace']:
            metadata=json.loads((self.output/'swiftpm.json').read_text())
            del metadata[key]
            (self.output/'swiftpm.json').write_text(json.dumps(metadata))
            with patch.object(products.subprocess,'run') as build:
                with self.assertRaises(ValueError): products.restore('swiftpm',self.output)
                build.assert_not_called()
            products.pack('swiftpm',self.output)

    def test_swiftpm_identity_uses_the_named_architecture_not_the_interpreters(self):
        with patch.dict(os.environ,ZIRMETO_CI_ARCH='x86_64'):self.assertEqual(products.product_arch(),'x86_64')
        with patch.dict(os.environ,ZIRMETO_CI_ARCH='arm64'):self.assertEqual(products.product_arch(),'arm64')
        with patch.dict(os.environ,ZIRMETO_CI_ARCH=''):self.assertEqual(products.product_arch(),os.uname().machine)
        with patch.dict(os.environ,ZIRMETO_CI_ARCH='universal'):
            with self.assertRaisesRegex(ValueError,'Unsupported product architecture'):products.product_arch()

    def test_packing_rejects_products_of_another_architecture(self):
        intel,arm,fat=self.thin(0x01000007),self.macho,b'\xca\xfe\xba\xbe'+b'\0\0\0\x02'+b'\0'*24
        other=[self.thin(7),self.thin(0x01000007,b'\xce\xfa\xed\xfe'),self.thin(0x01000007,b'\xfe\xed\xfa\xce'),self.thin(0x01000007,b'\xfe\xed\xfa\xcf')]
        cases=[(arm,arm,'arm64',True),(intel,intel,'x86_64',True),(b'#!/bin/sh\n# a script',intel,'x86_64',True),
               (intel,intel,'arm64',False),(arm,arm,'x86_64',False),(intel,arm,'x86_64',False),(arm,intel,'arm64',False),
               (fat,intel,'x86_64',False),(intel,fat,'x86_64',False)]
        cases+=[(unknown,intel,'x86_64',False) for unknown in other]+[(intel,unknown,'x86_64',False) for unknown in other]
        # Nothing inspected is not a pass: a missing or non-Mach-O test bundle is refused.
        cases+=[(intel,None,'x86_64',False),(intel,b'not a Mach-O file','x86_64',False)]
        for worker,test,named,accepted in cases:
            with self.subTest(named=named,worker=worker[:8],test=test and test[:8]):
                self.executable.write_bytes(worker)
                if test is None: self.tests.unlink()
                else: self.tests.write_bytes(test)
                shutil.rmtree(self.output,ignore_errors=True)
                with patch.dict(os.environ,ZIRMETO_CI_ARCH=named),patch.object(products,'identity',side_effect=lambda kind:{**self.identity,'arch':products.product_arch()}):
                    if accepted:
                        products.pack('swiftpm',self.output)
                        self.assertEqual(json.loads((self.output/'swiftpm.json').read_text())['arch'],named)
                    else:
                        with self.assertRaisesRegex(ValueError,'(Product .* is .*, not |No )'+named):products.pack('swiftpm',self.output)
                        self.assertFalse((self.output/'swiftpm.tar.gz').exists())
        shutil.rmtree(self.root/'.build/arm64/debug')
        with self.assertRaisesRegex(ValueError,'No SwiftPM products'):products.pack('swiftpm',self.output)

    def test_restored_products_are_checked_after_extraction(self):
        products.pack('swiftpm', self.output)
        self.executable.unlink();self.tests.unlink()
        with patch.object(products,'check_swiftpm_arch',wraps=products.check_swiftpm_arch) as check:
            products.unpack('swiftpm', self.output)
            check.assert_called_once_with('arm64')
        self.assertEqual(self.tests.read_bytes(),self.macho)

    def test_different_commit_or_arch_is_rejected_before_extract(self):
        products.pack('swiftpm', self.output)
        for key in ['commit', 'arch', 'xcode', 'pins']:
            with self.subTest(key=key), patch.object(products, 'identity', return_value={**self.identity,key:'different'}):
                with self.assertRaisesRegex(ValueError, 'do not match'): products.unpack('swiftpm',self.output)

    def test_modified_archive_is_rejected_before_extract(self):
        products.pack('swiftpm', self.output)
        with (self.output/'swiftpm.tar.gz').open('ab') as stream: stream.write(b'changed')
        with self.assertRaisesRegex(ValueError, 'digest'): products.unpack('swiftpm',self.output)

    def test_an_incomplete_download_is_retryable_and_a_mismatch_is_not(self):
        products.pack('swiftpm', self.output)
        with (self.output/'swiftpm.tar.gz').open('ab') as stream: stream.write(b'truncated')
        with self.assertRaises(products.TransferError): products.unpack('swiftpm',self.output)
        (self.output/'swiftpm.tar.gz').unlink()
        with self.assertRaises(products.TransferError): products.unpack('swiftpm',self.output)
        products.pack('swiftpm', self.output)
        with patch.object(products, 'identity', return_value={**self.identity,'commit':'b'*40}):
            with self.assertRaises(ValueError) as caught: products.unpack('swiftpm',self.output)
        self.assertNotIsInstance(caught.exception, products.TransferError)

    def test_the_cli_exits_75_only_for_an_incomplete_download(self):
        products.pack('swiftpm', self.output)
        with (self.output/'swiftpm.tar.gz').open('ab') as stream: stream.write(b'truncated')
        with patch.object(products.sys,'argv',['ci-products.py','unpack','swiftpm',str(self.output)]), patch('sys.stderr',io.StringIO()):
            with self.assertRaises(SystemExit) as caught: products.main()
        self.assertEqual(caught.exception.code, products.TRANSFER_EXIT)
        products.pack('swiftpm', self.output)
        with patch.object(products.sys,'argv',['ci-products.py','unpack','swiftpm',str(self.output)]), \
             patch.object(products, 'identity', return_value={**self.identity,'arch':'x86_64'}):
            with self.assertRaisesRegex(ValueError,'do not match'): products.main()

    def test_release_tool_state_in_build_never_enters_the_swiftpm_product(self):
        # A restored .build cache held the DMG-tool venv, whose interpreter link is absolute.
        venv = self.root/'.build/dmg-tools-e0741352c4b67aea-3.15/bin'; venv.mkdir(parents=True)
        (venv/'python3.15').symlink_to('/opt/homebrew/opt/python@3.15/bin/python3.15')
        (venv/'python3').symlink_to('python3.15')
        cache = self.root/'.build/dmg-pip-cache/http'; cache.mkdir(parents=True); (cache/'entry').write_bytes(b'x')
        named = self.root/'.build/dmg-tools-notes.txt'; named.write_text('a file, not a tool directory')
        products.pack('swiftpm', self.output)
        with tarfile.open(self.output/'swiftpm.tar.gz') as packed: names = packed.getnames()
        self.assertFalse([n for n in names if n.startswith(('.build/dmg-tools-e', '.build/dmg-pip-cache'))], names)
        self.assertIn('.build/arm64/debug/worker', names); self.assertIn('.build/debug', names)
        self.assertIn('.build/dmg-tools-notes.txt', names, 'only the named directories are left out')
        products.unpack('swiftpm', self.output)
        # Any other external link still fails, packed or not.
        (self.root/'.build/escape').symlink_to('/opt/homebrew/bin/python3')
        products.pack('swiftpm', self.output)
        with self.assertRaisesRegex(ValueError, 'Unsafe product link: .build/escape'): products.unpack('swiftpm', self.output)

    def test_the_dmg_tools_live_outside_swiftpms_tree(self):
        release = (ROOT/'scripts/release.py').read_text(); build = (ROOT/'.github/workflows/ci-build.yml').read_text()
        self.assertIn("ROOT/'build'/('dmg-tools-'", release); self.assertIn("ROOT/'build/dmg-pip-cache'", release)
        self.assertNotIn(".build/dmg-", release); self.assertNotIn('.build/dmg-pip-cache', build)

    def test_traversal_and_external_links_are_rejected(self):
        for name, link in [('../outside', None), ('.build/link','../../outside'),('.build/link','/tmp/outside')]:
            with self.subTest(name=name,link=link):
                self.output.mkdir(exist_ok=True)
                archive=self.output/'swiftpm.tar.gz'
                with tarfile.open(archive,'w:gz') as target:
                    item=tarfile.TarInfo(name)
                    if link:
                        item.type=tarfile.SYMTYPE;item.linkname=link;target.addfile(item)
                    else:
                        item.size=1;target.addfile(item,io.BytesIO(b'x'))
                (self.output/'swiftpm.json').write_text(json.dumps({**self.identity,'sha256':products.digest(archive)}))
                with self.assertRaisesRegex(ValueError,'Unsafe'): products.unpack('swiftpm',self.output)

    def test_small_products_verify_identity_and_digest_before_extracting(self):
        for kind in ['assets', 'runtime']:
            with self.subTest(kind=kind), patch.object(products, 'identity', return_value={**self.identity,'kind':kind}):
                for name in products.PRODUCTS[kind]:
                    folder = self.root/name
                    folder.mkdir(parents=True)
                    (folder/'library').write_bytes(b'pinned')
                products.pack(kind, self.output)
                shutil.rmtree(self.root/'build')
                with patch.object(products, 'identity', return_value={**self.identity,'kind':kind,'pins':{'new':'pin'}}):
                    with self.assertRaisesRegex(ValueError, 'do not match'):
                        products.unpack(kind, self.output, small=True)
                self.assertFalse((self.root/'build').exists())
                products.unpack(kind, self.output, small=True)
                self.assertEqual((folder/'library').read_bytes(), b'pinned')
                shutil.rmtree(self.root/'build')
                with (self.output/(kind+'.tar.gz')).open('ab') as stream:
                    stream.write(b'changed')
                with self.assertRaises(products.TransferError):
                    products.unpack(kind, self.output, small=True)
                self.assertFalse((self.root/'build').exists())

    def test_small_products_bound_total_expansion_before_extraction(self):
        first = tarfile.TarInfo('build/Whistle/a')
        first.size = 128 * 1024**2
        following = tarfile.TarInfo('build/Opus/b')
        following.size = 1
        self.assertEqual(products.small_members('assets', [first]), [first])
        with self.assertRaisesRegex(ValueError, 'Unexpected small product member'):
            products.small_members('assets', [first, following])
        parakeet = tarfile.TarInfo('build/Parakeet/libonnxruntime.dylib')
        parakeet.size = 70 * 1024**2
        cohere = tarfile.TarInfo('build/Cohere/libtranscribe.dylib')
        cohere.size = 20 * 1024**2
        llama = tarfile.TarInfo('build/Llama/llama-server')
        llama.size = 48 * 1024**2
        self.assertEqual(products.small_members('runtime', [parakeet, cohere, llama]), [parakeet, cohere, llama])
        oversized = tarfile.TarInfo('build/Llama/extra')
        oversized.size = 256 * 1024**2 - (parakeet.size + cohere.size + llama.size) + 1
        with self.assertRaisesRegex(ValueError, 'Unexpected small product member'):
            products.small_members('runtime', [parakeet, cohere, llama, oversized])
        with self.assertRaisesRegex(ValueError, 'Not a small CI product'):
            products.small_members('swiftpm', [])

    def test_small_products_cannot_write_links_other_products_or_excessive_members(self):
        self.output.mkdir()
        archive = self.output/'assets.tar.gz'
        for name, link, count in [('build/Whistle/../other', None, 1), ('build/ci-products/runtime.json', None, 1),
                                  ('build/Whistle/link', '/tmp/other', 1), ('build/Opus/link', '../Whistle', 1),
                                  ('build/Opus/many', None, 128)]:
            with self.subTest(name=name,link=link):
                with tarfile.open(archive, 'w:gz') as target:
                    target.addfile(tarfile.TarInfo('build/Whistle/first'))
                    for index in range(count):
                        item = tarfile.TarInfo(name if count == 1 else name+str(index))
                        if link:
                            item.type=tarfile.SYMTYPE; item.linkname=link
                        target.addfile(item)
                identity = {**self.identity, 'kind':'assets', 'sha256':products.digest(archive)}
                (self.output/'assets.json').write_text(json.dumps(identity))
                with patch.object(products, 'identity', return_value=identity), self.assertRaises(ValueError):
                    products.unpack('assets', self.output, small=True)
                self.assertFalse((self.root/'build').exists())


class ReleaseArchitecture(unittest.TestCase):
    """Transport rejects incomplete slices even when metadata and archive digest agree.

    The lipo boundary is stubbed so these fast cases also run on the Linux changes job;
    the real lipo is separately exercised against the actual CI Release artifact.
    """
    BOTH = b'\xca\xfe\xba\xbe' + b'two slices'
    ARM_FAT = b'\xca\xfe\xba\xbe' + b'one arm slice'
    ARM = Transport.thin(0x0100000c)
    INTEL = Transport.thin(0x01000007)

    def setUp(self):
        self.temp=tempfile.TemporaryDirectory();self.addCleanup(self.temp.cleanup)
        self.root=Path(self.temp.name).resolve()
        self.folder=self.root/'build/Build/Products/Release'
        self.output=self.root/'upload'
        self.paths=[self.folder/'Zirmeto.app/Contents/MacOS/Zirmeto',
                    *[self.folder/(name+'.o') for name in products.RELEASE_SDK_OBJECTS],
                    self.folder/'Zirmeto.app/Contents/Frameworks/Engine.framework/Versions/A/Engine',
                    self.folder/'Zirmeto.app/Contents/Resources/libengine.dylib',
                    self.folder/'libstatic.a']
        self.identity={'kind':'release','commit':'a'*40,'arch':'universal','xcode':'Xcode 16.4','pins':{}}
        for target,attribute,value in [(products,'ROOT',self.root),(products,'identity',None)]:
            replacement=patch.object(target,attribute,side_effect=lambda kind: dict(self.identity)) if attribute=='identity' else patch.object(target,attribute,value)
            replacement.start();self.addCleanup(replacement.stop)
        lipo=patch.object(products.subprocess,'check_output',side_effect=self.slices)
        self.lipo=lipo.start();self.addCleanup(lipo.stop)
        self.reset_products()

    def reset_products(self):
        for path in self.paths:
            path.parent.mkdir(parents=True,exist_ok=True);path.write_bytes(self.BOTH)
        script=self.folder/'Zirmeto.app/Contents/Resources/script'
        script.write_text('#!/bin/sh\nexit 0\n');script.chmod(0o755)
        alias=self.folder/'engine-link'
        if not alias.exists():alias.symlink_to('Zirmeto.app/Contents/Resources/libengine.dylib')

    def slices(self,command,text):
        self.assertEqual(command[:3],['xcrun','lipo','-archs']);self.assertTrue(text)
        data=Path(command[3]).read_bytes()
        return {self.BOTH:'x86_64 arm64\n',self.ARM:'arm64\n',self.INTEL:'x86_64\n',self.ARM_FAT:'arm64\n'}[data]

    def test_pack_and_restore_inspect_app_framework_library_and_every_consumed_object(self):
        products.pack('release',self.output)
        self.assertEqual({Path(call.args[0][3]) for call in self.lipo.call_args_list},set(self.paths))
        self.assertEqual(json.loads((self.output/'release.json').read_text())['arch'],'universal')
        self.lipo.reset_mock();shutil.rmtree(self.folder)
        products.unpack('release',self.output)
        self.assertEqual({Path(call.args[0][3]) for call in self.lipo.call_args_list},set(self.paths))
        self.assertTrue((self.folder/'engine-link').is_symlink())

    def test_pack_rejects_each_missing_slice_in_every_binary_role_including_fat_header(self):
        for path in self.paths:
            for data in [self.ARM,self.INTEL,self.ARM_FAT]:
                with self.subTest(path=path.relative_to(self.folder),data=data):
                    path.write_bytes(data)
                    with self.assertRaisesRegex(ValueError,'missing required slices'):
                        products.pack('release',self.output)
                    path.write_bytes(self.BOTH)

    def test_restore_rejects_incomplete_slices_even_with_a_matching_digest(self):
        products.pack('release',self.output)
        archive=self.output/'release.tar.gz';original=archive.read_bytes()
        for path in self.paths:
            for data in [self.ARM,self.INTEL,self.ARM_FAT]:
                with self.subTest(path=path.relative_to(self.folder),data=data):
                    with tarfile.open(fileobj=io.BytesIO(original)) as source,tarfile.open(archive,'w:gz') as target:
                        for item in source.getmembers():
                            if item.isfile():
                                contents=data if item.name==str(path.relative_to(self.root)) else source.extractfile(item).read()
                                item.size=len(contents);target.addfile(item,io.BytesIO(contents))
                            else:target.addfile(item)
                    metadata={**self.identity,'sha256':products.digest(archive)}
                    (self.output/'release.json').write_text(json.dumps(metadata))
                    shutil.rmtree(self.folder,ignore_errors=True)
                    with self.assertRaisesRegex(ValueError,'missing required slices') as caught:
                        products.restore('release',self.output)
                    self.assertNotIsInstance(caught.exception,products.TransferError)

    def test_missing_required_executable_or_sdk_object_does_not_pass_empty_inspection(self):
        for path in self.paths[:6]:
            with self.subTest(path=path.name):
                path.unlink()
                with self.assertRaisesRegex(ValueError,'Missing Release binary'):
                    products.pack('release',self.output)
                path.write_bytes(self.BOTH)
        self.paths[0].write_text('not a native executable')
        with self.assertRaisesRegex(ValueError,'was not inspected'):
            products.pack('release',self.output)

    def test_lipo_failure_is_not_an_incomplete_download_retry(self):
        products.pack('release',self.output)
        self.lipo.side_effect=subprocess.CalledProcessError(1,['xcrun','lipo'])
        with self.assertRaises(subprocess.CalledProcessError):products.pack('release',self.output)
        with self.assertRaises(subprocess.CalledProcessError):products.restore('release',self.output)


class Concurrency(unittest.TestCase):
    """D66 mac-P1-1: only a pull request's own newer code-push run cancels an older push run;
    labeled runs use a separate non-cancelling group so opened/synchronize + labeled on the same
    head never leave CANCELLED jobs (UNSTABLE check rollup); push, nightly and manual runs each
    have a group of their own so GitHub never cancels or replaces them while pending."""
    def test_only_pull_requests_share_a_cancellable_group(self):
        body = (ROOT/'.github/workflows/ci.yml').read_text()
        group = re.search(r'^concurrency:\n  group: (.+)\n  cancel-in-progress: (.+)$', body, re.M)
        self.assertIsNotNone(group)
        self.assertIn("github.event_name == 'pull_request'", group.group(1))
        self.assertIn("format('pr-{0}', github.event.pull_request.number)", group.group(1))
        self.assertIn("github.event.action == 'labeled' && format('pr-{0}-label-{1}', github.event.pull_request.number, github.run_id)", group.group(1))
        self.assertIn("format('run-{0}', github.run_id)", group.group(1), 'non-PR runs need a unique group, not the commit')
        self.assertNotIn('github.sha', group.group(1))
        self.assertEqual(group.group(2).strip(), "${{ github.event_name == 'pull_request' && github.event.action != 'labeled' }}")
class ProductDownloads(unittest.TestCase):
    """D66 mac-P0-4: the products action downloads strictly and retries an incomplete product
    once; its shell steps run here with a stub python3 standing in for ci-products.py."""
    ACTION = (ROOT/'.github/actions/ci-products/action.yml').read_text()
    KINDS = ['swiftpm','assets','parakeet','runtime','debug','release']

    def script(self, marker):
        lines = self.ACTION.split('\n')
        start = next(i for i,line in enumerate(lines) if marker in line)
        run = next(i for i in range(start,len(lines)) if lines[i].strip() == 'run: |')
        body = []
        for line in lines[run+1:]:
            if line.strip() and not line.startswith(' '*8): break
            body.append(line[8:])
        return '\n'.join(body)

    def run_step(self, marker, statuses, env, oversized=None):
        with tempfile.TemporaryDirectory() as folder:
            folder = Path(folder); stub = folder/'python3'
            stub.write_text('#!/bin/sh\necho "called $2 $3 lock=${ZIRMETO_HEAVY_LOCK_HELD:-0}"\n' +
                            ''.join(f'[ "$3" = {kind} ] && exit {code}\n' for kind,code in statuses.items()) + 'exit 0\n')
            stub.chmod(0o755); output = folder/'output'; output.write_text('')
            archive = folder/'build/ci-products'
            archive.mkdir(parents=True)
            for kind in self.KINDS:
                (archive/(kind+'.json')).write_text('{}')
                with (archive/(kind+'.tar.gz')).open('wb') as stream:
                    stream.truncate(128 * 1024 * 1024 if kind == oversized else 1)
            # Run the composite's actual shell, including its admission decision, on a private lock.
            script = folder/'restore step.sh'
            script.write_text(self.script(marker))
            shell = self.ACTION.split(marker,1)[1].split('shell: ',1)[1].splitlines()[0]
            command = shlex.split(shell.replace('${{ github.workspace }}',str(ROOT)))
            self.assertEqual((command[0], command[-1]), ('python3','{0}'))
            requested = env.get('RETRY','').split()
            flags = {kind:env.get(f'RESTORE_{kind.upper()}', 'true' if kind in requested else 'false') for kind in self.KINDS}
            result = subprocess.run([sys.executable,*command[1:-1],str(script)],cwd=folder,capture_output=True,text=True,
                                    env={**os.environ,'PATH':f'{folder}:{os.environ["PATH"]}','GITHUB_OUTPUT':str(output),
                                         'RUNNER_ENVIRONMENT':'self-hosted','ZIRMETO_HEAVY_LOCK':str(folder/'lock'),
                                         'ZIRMETO_HEAVY_LOCK_HELD':'','ZIRMETO_CI_GUI_SLOT':'',
                                         'RESTORE_INPUTS':json.dumps(flags),**env})
            return result, output.read_text()

    def test_only_small_assets_and_runtime_skip_the_compiler_lock(self):
        for kinds, light, oversized in [
            (['assets','runtime'], True, None), (['assets'], True, None), (['runtime'], True, None),
            (['assets','runtime'], False, 'runtime'), (['swiftpm','assets','runtime'], False, None),
            (['assets','parakeet'], False, None), (['debug'], False, None), (['release'], False, None),
        ]:
            for marker, env in [('- id: verify', {f'RESTORE_{kind.upper()}':'true' for kind in kinds}),
                                ("- if: steps.verify.outputs.retry != ' '", {'RETRY':' ' + ' '.join(kinds) + ' '})]:
                with self.subTest(kinds=kinds, marker=marker, oversized=oversized):
                    result, _ = self.run_step(marker, {}, env, oversized)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    calls = [line for line in result.stdout.splitlines() if line.startswith('called ')]
                    self.assertEqual(calls, [('called unpack-small %s lock=0' if light else 'called restore %s lock=1') % kind
                                             for kind in kinds])
                    self.assertEqual(result.stdout.count('Waiting for shared iOS/Mac host lock:'), 0 if light else 1)

    def test_deferred_kit_verifies_each_transfer_and_retries_only_the_incomplete_one(self):
        env = {'ZIRMETO_DEFER_KIT_RESTORE':'1', 'RESTORE_SWIFTPM':'true', 'RESTORE_ASSETS':'true'}
        first, output = self.run_step('- id: verify', {'swiftpm':75}, env)
        self.assertEqual(first.returncode, 0, first.stderr)
        self.assertIn('called verify-download swiftpm lock=0', first.stdout)
        self.assertIn('called verify-download assets lock=0', first.stdout)
        self.assertIn('retry= swiftpm ', output)
        retry, _ = self.run_step("- if: steps.verify.outputs.retry != ' '", {'swiftpm':75},
                                 {**env, 'RETRY':' swiftpm '})
        self.assertEqual(retry.returncode, 75, retry.stderr)
        self.assertIn('called verify-download swiftpm lock=0', retry.stdout)
        self.assertNotIn('called verify-download assets', retry.stdout)
        bad, _ = self.run_step('- id: verify', {'assets':1}, env)
        self.assertNotEqual(bad.returncode, 0)
        wrong, _ = self.run_step('- id: verify', {}, {**env, 'RESTORE_RELEASE':'true'})
        self.assertNotEqual(wrong.returncode, 0)

    def test_light_restore_keeps_strict_download_retry_and_mismatch_handling(self):
        env = {'RESTORE_ASSETS':'true','RESTORE_RUNTIME':'true'}
        result, output = self.run_step('- id: verify', {'runtime':75}, env)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(output, 'retry= runtime \n')
        self.assertIn('::warning::CI product runtime', result.stdout)
        failed, _ = self.run_step("- if: steps.verify.outputs.retry != ' '", {'runtime':75}, {'RETRY':' runtime '})
        self.assertEqual(failed.returncode, 75)
        mismatch, output = self.run_step('- id: verify', {'assets':1}, env)
        self.assertEqual(mismatch.returncode, 1)
        self.assertEqual(output, '')
        self.assertNotIn('called unpack-small runtime', mismatch.stdout)

    def test_retry_cannot_downgrade_a_mixed_batch_or_add_unrequested_products(self):
        retry = "- if: steps.verify.outputs.retry != ' '"
        result, _ = self.run_step(retry, {}, {'RESTORE_SWIFTPM':'true','RETRY':' assets '})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('called restore assets lock=1', result.stdout)
        for invalid in ['unknown', 'assets assets', 'swiftpm']:
            result, _ = self.run_step(retry, {}, {'RESTORE_SWIFTPM':'false','RETRY':invalid})
            self.assertNotEqual(result.returncode, 0)
            self.assertNotIn('called ',result.stdout)

    def test_downloads_are_strict_and_each_retried_at_most_once(self):
        self.assertNotIn('continue-on-error', self.ACTION)
        self.assertEqual(list(products.PRODUCTS), self.KINDS)
        self.assertEqual(list(load('ci-product-shell').PRODUCTS), self.KINDS)
        for kind in self.KINDS:
            with self.subTest(kind=kind):
                self.assertEqual(self.ACTION.count(f"if: inputs.{kind} == 'true'"), 2)
                self.assertEqual(self.ACTION.count(f"contains(steps.verify.outputs.retry, ' {kind} ')"), 1)

    def test_only_an_incomplete_product_is_downloaded_again_with_a_warning(self):
        env = {f'RESTORE_{kind.upper()}':'true' for kind in self.KINDS}
        result, output = self.run_step('- id: verify', {'debug':75}, env)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('retry= debug ', output); self.assertIn('::warning::CI product debug', result.stdout)
        result, _ = self.run_step('- id: verify', {'debug':1}, env)
        self.assertNotEqual(result.returncode, 0, 'any other mismatch fails at once')

    def test_a_second_incomplete_download_fails_the_job(self):
        result, _ = self.run_step("- if: steps.verify.outputs.retry != ' '", {'debug':75}, {'RETRY':' debug '})
        self.assertNotEqual(result.returncode, 0)
        result, _ = self.run_step("- if: steps.verify.outputs.retry != ' '", {}, {'RETRY':' debug '})
        self.assertEqual(result.returncode, 0)


class ParakeetCoverage(unittest.TestCase):
    def test_runtime_and_service_changes_recheck_all_app_consumers(self):
        for name in ['Parakeet/model-manifest.json','ModelDownloads/Service.swift']:
            self.assertTrue(all(changes.select('pull_request','base',PATHS,[name]).values()))

    def test_optional_golden_weights_do_not_enter_legacy_or_shipped_products(self):
        self.assertEqual(products.PRODUCTS['assets'],['build/Whistle','build/Opus'])
        self.assertEqual(products.PRODUCTS['parakeet'],['build/Parakeet','build/ParakeetModel'])
        self.assertEqual(products.PRODUCTS['runtime'],['build/Parakeet','build/Cohere','build/Llama'])
        self.assertNotIn('build/ParakeetModel',products.PRODUCTS['debug'])
        self.assertNotIn('build/ParakeetModel',products.PRODUCTS['release'])


class ReleaseOffTheCriticalPath(unittest.TestCase):
    """D66 mac-P2-2: the Release app builds in its own job after the producer; only packaging and
    the Parakeet checks wait for it, so the Debug and SwiftPM consumers start without it."""
    WORKFLOWS = ROOT/'.github/workflows'

    def test_the_producer_no_longer_builds_release(self):
        producer = (self.WORKFLOWS/'ci-build.yml').read_text()
        self.assertNotIn('-configuration Release', producer)
        self.assertNotIn('ci-release', producer)
        self.assertIn('pack runtime', producer)
        release = (self.WORKFLOWS/'ci-build-release.yml').read_text()
        self.assertIn('-configuration Release', release)
        self.assertIn('pack release', release)
        self.assertIn('command -v xcodegen >/dev/null 2>&1 || brew install xcodegen', release)
        self.assertIn('scripts/package-release.py', release)
        self.assertIn('name: Zirmeto-${{ github.sha }}', release)
        self.assertIn("assets: 'true'", release); self.assertIn("runtime: 'true'", release)

    def test_release_consumers_wait_for_the_release_build(self):
        ci = (self.WORKFLOWS/'ci.yml').read_text()
        jobs = dict(re.findall(r'^  (\w+):\n(.*?)(?=^  \S|^\S|\Z)', ci.split('\njobs:\n',1)[1], re.M | re.S))
        self.assertIn('needs: [changes, build]', jobs['build_release'])
        self.assertIn("needs.changes.outputs.release_build == 'true'", jobs['build_release'])
        self.assertIn('uses: ./.github/workflows/ci-build-release.yml', jobs['build_release'])
        self.assertIn('scripts/check-parakeet-bundle.py build/Build/Products/Release/Zirmeto.app',
                      (self.WORKFLOWS/'ci-build-release.yml').read_text())
        waiting = {name for name, body in jobs.items() if 'build_release' in body and name != 'build_release'}
        self.assertEqual(waiting, {'parakeet', 'spectrogram'})
        self.assertNotIn('build_release', jobs['boards'])
        self.assertIn('mode: boards', jobs['boards'])
        self.assertIn("needs.build_release.result == 'success'", jobs['spectrogram'])
        self.assertIn('mode: spectrogram', jobs['spectrogram'])
        self.assertIn("needs.build_release.result == 'success'", jobs['parakeet'])
        for workflow in self.WORKFLOWS.glob('*.yml'):
            with self.subTest(workflow=workflow.name):
                restores = "release: 'true'" in workflow.read_text()
                self.assertEqual(restores, workflow.name in {'ux-parakeet.yml','ux-boards.yml'})
                self.assertEqual('package-release.py' in workflow.read_text(), workflow.name == 'ci-build-release.yml')
        for name in ['ux-parakeet.yml','ux-boards.yml']:
            standalone = (self.WORKFLOWS/name).read_text()
            self.assertIn('uses: ./.github/workflows/ci-build-release.yml', standalone)
            self.assertIn('needs: [build, release]', standalone)

    def test_no_workflow_publishes_a_github_release(self):
        # D58.4: a GitHub release carries only the exact QA-passed, notarized DMG that
        # publish-release.py put on zirmeto.talk, attached by hand. No workflow starts on a tag
        # or creates, edits or uploads to a release, so a CI build can never land on one.
        for workflow in self.WORKFLOWS.glob('*.yml'):
            with self.subTest(workflow=workflow.name):
                text = workflow.read_text()
                self.assertNotIn('tags:', text)
                self.assertNotRegex(text, r'gh\s+release|repos/[^\s]*/releases|softprops/action-gh-release|actions/create-release')
                if workflow.name == 'screenshot-refresh.yml':
                    jobs = dict(re.findall(r'^  ([\w-]+):\n(.*?)(?=^  [\w-]+:|^\S|\Z)', text.split('\njobs:\n', 1)[1], re.M|re.S))
                    self.assertNotIn('contents: write', jobs['gate'])
                    self.assertNotIn('contents: write', jobs['refresh'])
                    self.assertIn('contents: write', jobs['publish'])
                else:
                    self.assertNotIn('contents: write', text)

class Measurements(unittest.TestCase):
    def test_round_each_assigned_mac_job_and_exclude_queued_cancellations(self):
        run=dict(id=1,status='completed',conclusion='success',created_at='2026-01-01T00:00:00Z',updated_at='2026-01-01T00:03:00Z')
        jobs=[dict(runner_name='host',labels=['macos-15'],created_at='2026-01-01T00:00:00Z',started_at='2026-01-01T00:00:30Z',completed_at='2026-01-01T00:01:31Z',conclusion='success'),
              dict(runner_name='host',labels=['macos-15-intel'],created_at='2026-01-01T00:00:00Z',started_at='2026-01-01T00:01:30Z',completed_at='2026-01-01T00:02:00Z',conclusion='cancelled'),
              dict(runner_name='',labels=['macos-15'],conclusion='cancelled')]
        report=metrics.summarize([run],jobs)
        self.assertEqual(report['executed_macos_jobs'],2)
        self.assertEqual(report['macos_minutes_estimated'],3)
        self.assertEqual(report['median_macos_queue_seconds'],60)
        self.assertEqual(report['wall_minutes'],3)

    def test_requested_self_hosted_mac_labels_count_as_mac_execution(self):
        run = dict(id=1, status='completed', conclusion='success', created_at='2026-01-01T00:00:00Z', updated_at='2026-01-01T00:01:00Z')
        jobs = [dict(runner_name=label, labels=[label], conclusion='success', created_at=run['created_at'], started_at=run['created_at'], completed_at=run['updated_at']) for label in ['cm-mac-m4', 'cm-mac-gui']]
        report = metrics.summarize([run], jobs)
        self.assertEqual(report['executed_macos_jobs'], 2)
        self.assertEqual(report['macos_execution_minutes'], 2)


class PullRequestFourJobBudget(unittest.TestCase):
    """Retrospective 2026-11-11 §1: normal PR pushes execute <= 4 macOS jobs (3 M4-first + 1
    hosted login-session smoke), ui-shots labeled PRs add UX Library boards (Debug-only, without
    build_release or Intel/ux-shot fan-out), main pushes add build_release and UX Library boards
    baseline (6 macOS jobs), and nightly, workflow_dispatch and full-ci labeled PRs execute the
    full Intel/screenshot/boards/spectrogram suite with boards decoupled from Release."""

    @staticmethod
    def parse_needs(body):
        inline = re.search(r'^    needs:\s*\[([^\]]*)\]\s*$', body, re.M)
        if inline:
            return [x.strip() for x in inline.group(1).split(',') if x.strip()]
        single = re.search(r'^    needs:\s*(\w+)\s*$', body, re.M)
        if single:
            return [single.group(1)]
        block = re.search(r'^    needs:\s*\n((?:    -\s*\w+\s*\n)+)', body, re.M)
        if block:
            return re.findall(r'^    -\s*(\w+)\s*$', block.group(1), re.M)
        return []

    @staticmethod
    def eval_job_if(
        expr,
        outputs,
        build_result='success',
        release_result='success',
        changes_result='success',
        boards_result='skipped',
        event='pull_request',
        action='synchronize',
        added_label='',
        ancestors_ok=True,
    ):
        results = {
            'changes': changes_result,
            'build': build_result,
            'build_release': release_result,
            'boards': boards_result,
        }
        if expr is None:
            return ancestors_ok
        has_status_fn = any(fn in expr for fn in ('always()', 'cancelled()', 'failure()', 'success()'))
        if not has_status_fn and not ancestors_ok:
            return False
        py = expr.strip().removeprefix('${{').removesuffix('}}').strip()
        py = py.replace('!cancelled()', 'True').replace('always()', 'True')
        py = py.replace('cancelled()', 'False').replace('failure()', 'False').replace('success()', str(ancestors_ok))
        py = py.replace('&&', ' and ').replace('||', ' or ').replace('!=', ' != ')
        needs = SimpleNamespace(
            changes=SimpleNamespace(
                result=results['changes'],
                outputs=SimpleNamespace(**{k: str(v).lower() if changes_result == 'success' else '' for k, v in outputs.items()}),
            ),
            build=SimpleNamespace(result=results['build']),
            build_release=SimpleNamespace(result=results['build_release']),
            boards=SimpleNamespace(result=results['boards']),
        )
        event_ns = SimpleNamespace(action=action, label=SimpleNamespace(name=added_label)) if event == 'pull_request' else SimpleNamespace(action='', label=SimpleNamespace(name=''))
        github = SimpleNamespace(event_name=event, event=event_ns)
        ctx = {
            'needs': needs,
            'github': github,
            'True': True,
            'False': False,
            'fromJSON': json.loads,
            'contains': lambda values, name: str(name).casefold() in [str(v).casefold() for v in values],
        }
        return bool(eval(py, {'__builtins__': {}}, ctx))

    def active_ci_jobs(
        self,
        event,
        changed,
        labels=(),
        release_failed=False,
        include_ubuntu=False,
        boards_failed=False,
        action='synchronize',
        added_label='',
    ):
        selected = {
            **changes.select(event, 'base', PATHS, changed, labels=labels),
            **changes.execution_tier(event, labels),
            'b19_acceptance': changes.select_b19_acceptance(event, 'base', changed, labels=labels),
        }
        ci = (ROOT/'.github/workflows/ci.yml').read_text()
        jobs = dict(re.findall(r'^  (\w+):\n(.*?)(?=^  \S|^\S|\Z)', ci.split('\njobs:\n', 1)[1], re.M | re.S))
        needs_map = {name: self.parse_needs(body) for name, body in jobs.items()}

        def transitive_ancestors(job):
            seen = set()
            stack = list(needs_map[job])
            while stack:
                dep = stack.pop()
                if dep not in seen:
                    seen.add(dep)
                    stack.extend(needs_map[dep])
            return seen

        job_results = {}
        active = []
        for name, body in jobs.items():
            is_ubuntu = 'runs-on: ubuntu-latest' in body
            cond_match = re.search(r'^    if: (.+)$', body, re.M)
            cond = cond_match.group(1) if cond_match else None
            anc_ok = all(job_results[anc] == 'success' for anc in transitive_ancestors(name))
            ok = self.eval_job_if(
                cond,
                selected,
                build_result=job_results.get('build', 'skipped'),
                release_result=job_results.get('build_release', 'skipped'),
                changes_result=job_results.get('changes', 'skipped'),
                boards_result=job_results.get('boards', 'skipped'),
                event=event,
                action=action if event == 'pull_request' else '',
                added_label=added_label,
                ancestors_ok=anc_ok,
            )
            if not ok:
                job_results[name] = 'skipped'
                continue
            if name == 'changes':
                job_results[name] = 'success'
                if include_ubuntu:
                    active.append('changes')
                continue
            if name == 'build':
                job_results[name] = 'success'
                active.append('build:arm64')
                if selected['full_ci']:
                    active.append('build:x86_64')
                continue
            if name == 'build_release':
                job_results[name] = 'failure' if release_failed else 'success'
                active.append('build_release')
                continue
            if name == 'boards':
                job_results[name] = 'failure' if boards_failed else 'success'
            else:
                job_results[name] = 'success'
            if include_ubuntu or not is_ubuntu:
                active.append(name)
        return active

    def test_caller_dependency_graph_decouples_boards_from_release_and_gates_spectrogram(self):
        ci = (ROOT/'.github/workflows/ci.yml').read_text()
        caller_jobs = dict(re.findall(r'^  (\w+):\n(.*?)(?=^  \S|^\S|\Z)', ci.split('\njobs:\n', 1)[1], re.M | re.S))
        caller_needs = {name: self.parse_needs(body) for name, body in caller_jobs.items()}
        self.assertEqual(caller_needs, {
            'changes': [],
            'build': ['changes'],
            'build_release': ['changes', 'build'],
            'kit': ['build'],
            'ux_workers': ['changes', 'build'],
            'ux_app': ['changes', 'build'],
            'native_sink': ['changes', 'build'],
            'shot': ['changes', 'build'],
            'boards': ['changes', 'build'],
            'acceptance': ['changes', 'build'],
            'shots_diff': ['boards'],
            'spectrogram': ['changes', 'build', 'build_release'],
            'whistle': ['changes', 'build'],
            'package_tests': ['changes', 'build'],
            'parakeet': ['changes', 'build', 'build_release'],
            'browser_setup': ['changes', 'build'],
        })

        def transitive(job):
            seen = set()
            stack = list(caller_needs[job])
            while stack:
                dep = stack.pop()
                if dep not in seen:
                    seen.add(dep)
                    stack.extend(caller_needs[dep])
            return seen

        self.assertEqual(transitive('boards'), {'changes', 'build'})
        self.assertEqual(transitive('acceptance'), {'changes', 'build'})
        self.assertEqual(transitive('shots_diff'), {'changes', 'build', 'boards'})
        self.assertEqual(
            {name for name in caller_jobs if 'build_release' in transitive(name)},
            {'spectrogram', 'parakeet'},
        )
        self.assertRegex(caller_jobs['boards'], r'(?m)^      products_ready: true\n      mode: boards$')
        self.assertRegex(caller_jobs['acceptance'], r'(?m)^      products_ready: true\n      mode: acceptance$')
        self.assertRegex(caller_jobs['spectrogram'], r'(?m)^      products_ready: true\n      mode: spectrogram$')

        callee_text = (ROOT/'.github/workflows/ux-boards.yml').read_text()
        callee_jobs = dict(re.findall(r'^  (\w+):\n(.*?)(?=^  \S|^\S|\Z)', callee_text.split('\njobs:\n', 1)[1], re.M | re.S))
        callee_needs = {name: self.parse_needs(body) for name, body in callee_jobs.items()}
        self.assertEqual(callee_needs, {
            'build': [],
            'release': ['build'],
            'boards': ['build'],
            'spectrogram': ['build', 'release'],
            'spectrogram_diagnostics': ['build', 'release'],
            'acceptance_macos27': ['build'],
        })

        def active_callee_jobs(products_ready, mode, build_ok=True, release_ok=True):
            ran = {}
            out = []
            for jname, jbody in callee_jobs.items():
                cond_match = re.search(r'^    if: (.+)$', jbody, re.M)
                expr = cond_match.group(1) if cond_match else None
                if expr is None:
                    ok = True
                else:
                    py = expr.strip().removeprefix('${{').removesuffix('}}').strip()
                    py = py.replace('!cancelled()', 'True').replace('always()', 'True')
                    py = re.sub(r'!inputs\.(\w+)', r'(not inputs.\1)', py)
                    py = py.replace('&&', ' and ').replace('||', ' or ').replace('!=', ' != ')
                    inputs = SimpleNamespace(products_ready=products_ready, mode=mode)
                    needs_ns = SimpleNamespace(
                        build=SimpleNamespace(result=ran.get('build', 'skipped')),
                        release=SimpleNamespace(result=ran.get('release', 'skipped')),
                    )
                    has_always = 'always()' in expr
                    deps_ok = all(ran.get(d) == 'success' for d in callee_needs[jname])
                    ok = (has_always or deps_ok) and bool(eval(py, {'__builtins__': {}}, {'inputs': inputs, 'needs': needs_ns}))
                if ok:
                    if jname == 'build':
                        ran[jname] = 'success' if build_ok else 'failure'
                    elif jname == 'release':
                        ran[jname] = 'success' if release_ok else 'failure'
                    else:
                        ran[jname] = 'success'
                    out.append(jname)
                else:
                    ran[jname] = 'skipped'
            return out

        self.assertEqual(active_callee_jobs(True, 'boards'), ['boards'])
        self.assertEqual(active_callee_jobs(True, 'acceptance'), ['acceptance_macos27'])
        self.assertEqual(active_callee_jobs(True, 'spectrogram'), ['spectrogram', 'spectrogram_diagnostics'])
        self.assertEqual(active_callee_jobs(True, 'invalid'), [])
        self.assertEqual(active_callee_jobs(False, 'boards'), ['build', 'boards'])
        self.assertEqual(active_callee_jobs(False, 'acceptance'), ['build', 'acceptance_macos27'])
        for default_mode in ['', 'all']:
            self.assertEqual(
                active_callee_jobs(False, default_mode, release_ok=True),
                ['build', 'release', 'boards', 'spectrogram', 'spectrogram_diagnostics', 'acceptance_macos27'],
            )
            self.assertEqual(
                active_callee_jobs(False, default_mode, release_ok=False),
                ['build', 'release', 'boards', 'acceptance_macos27'],
            )

    def test_execution_tier_and_label_parsing_fail_open_on_malformed_input(self):
        self.assertEqual(changes.parse_labels(''), ())
        self.assertEqual(changes.parse_labels('null'), ())
        self.assertEqual(changes.parse_labels('["bug", "ui-shots", "full-ci"]'), ('bug', 'ui-shots', 'full-ci'))
        for bad in ['not-json', '{}', '[123]']:
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                changes.parse_labels(bad)
        self.assertEqual(changes.execution_tier('pull_request'), {'full_ci': False, 'ui_shots': False, 'release_build': False})
        self.assertEqual(changes.execution_tier('pull_request', ('bug',)), {'full_ci': False, 'ui_shots': False, 'release_build': False})
        self.assertEqual(changes.execution_tier('pull_request', ('ui-shots',)), {'full_ci': False, 'ui_shots': True, 'release_build': False})
        self.assertEqual(changes.execution_tier('pull_request', ('full-ci',)), {'full_ci': True, 'ui_shots': False, 'release_build': True})
        self.assertEqual(changes.execution_tier('pull_request', ('ui-shots', 'full-ci')), {'full_ci': True, 'ui_shots': True, 'release_build': True})
        self.assertEqual(changes.execution_tier('push'), {'full_ci': False, 'ui_shots': True, 'release_build': True})
        for full_event in ['schedule', 'workflow_dispatch', None, 'unknown']:
            self.assertEqual(changes.execution_tier(full_event), {'full_ci': True, 'ui_shots': False, 'release_build': True})
        # Adding full-ci to a documentation-only PR still selects every area; ui-shots selects boards only.
        self.assertTrue(all(changes.select('pull_request', 'base', PATHS, ['README.md'], labels=('full-ci',)).values()))
        self.assertEqual(
            changes.select('pull_request', 'base', PATHS, ['README.md'], labels=('ui-shots',)),
            {**dict.fromkeys(PATHS, False), 'boards': True},
        )
        # Adding ui-shots or full-ci to an already-open PR must trigger CI via pull_request.types.
        ci_header = (ROOT/'.github/workflows/ci.yml').read_text().split('\njobs:\n', 1)[0]
        self.assertIn('- labeled\n', ci_header)

        with tempfile.TemporaryDirectory() as folder:
            out = Path(folder)/'github_output'
            for env_vars, expected_full, expected_ui_shots, expected_release, expected_b19 in [
                ({'EVENT_NAME': 'pull_request', 'PR_BASE': '', 'PR_LABELS': '[]'}, 'false', 'false', 'false', 'true'),
                ({'EVENT_NAME': 'pull_request', 'PR_BASE': '', 'PR_LABELS': '["ui-shots"]'}, 'false', 'true', 'false', 'true'),
                ({'EVENT_NAME': 'pull_request', 'PR_BASE': '', 'PR_LABELS': '["full-ci"]'}, 'true', 'false', 'true', 'true'),
                ({'EVENT_NAME': 'pull_request', 'PR_BASE': '', 'PR_LABELS': 'corrupt-json'}, 'true', 'false', 'true', 'true'),
                ({'EVENT_NAME': 'push', 'PR_BASE': '', 'PR_LABELS': 'null'}, 'false', 'true', 'true', 'false'),
                ({'EVENT_NAME': 'schedule', 'PR_BASE': '', 'PR_LABELS': ''}, 'true', 'false', 'true', 'true'),
            ]:
                out.write_text('')
                with patch.dict(os.environ, {**env_vars, 'GITHUB_OUTPUT': str(out)}), patch('sys.stdout', io.StringIO()), patch('sys.stderr', io.StringIO()):
                    changes.main()
                parsed = dict(line.split('=', 1) for line in out.read_text().strip().splitlines())
                self.assertEqual(parsed['full_ci'], expected_full, env_vars)
                self.assertEqual(parsed['ui_shots'], expected_ui_shots, env_vars)
                self.assertEqual(parsed['release_build'], expected_release, env_vars)
                self.assertEqual(parsed['b19_acceptance'], expected_b19, env_vars)

            out.write_text('')
            with patch.dict(os.environ, {'EVENT_NAME': 'pull_request', 'PR_BASE': 'base', 'PR_LABELS': '["ui-shots"]', 'GITHUB_OUTPUT': str(out)}), \
                 patch.object(changes.subprocess, 'check_output', return_value=b'README.md\0'), \
                 patch('sys.stdout', io.StringIO()), patch('sys.stderr', io.StringIO()):
                changes.main()
            parsed_ui = dict(line.split('=', 1) for line in out.read_text().strip().splitlines())
            self.assertEqual(parsed_ui['boards'], 'true')
            self.assertEqual(parsed_ui['shot'], 'false')
            self.assertEqual(parsed_ui['ui_shots'], 'true')
            self.assertEqual(parsed_ui['full_ci'], 'false')
            self.assertEqual(parsed_ui['release_build'], 'false')
            self.assertEqual(parsed_ui['b19_acceptance'], 'false')

            out.write_text('')
            with patch.dict(os.environ, {'EVENT_NAME': 'pull_request', 'PR_BASE': 'base', 'PR_LABELS': '[]', 'GITHUB_OUTPUT': str(out)}), \
                 patch.object(changes.subprocess, 'check_output', return_value=b'UITests/Acceptance/D1199SidebarAndToolbarTests.swift\0'), \
                 patch('sys.stdout', io.StringIO()), patch('sys.stderr', io.StringIO()):
                changes.main()
            parsed_b19 = dict(line.split('=', 1) for line in out.read_text().strip().splitlines())
            self.assertEqual(parsed_b19['b19_acceptance'], 'true')
            self.assertEqual(parsed_b19['full_ci'], 'false')

            # Fail open when git diff fails on a PR.
            out.write_text('')
            with patch.dict(os.environ, {'EVENT_NAME': 'pull_request', 'PR_BASE': 'missing', 'PR_LABELS': '[]', 'GITHUB_OUTPUT': str(out)}), \
                 patch.object(changes.subprocess, 'check_output', side_effect=subprocess.CalledProcessError(128, 'git')), \
                 patch('sys.stdout', io.StringIO()), patch('sys.stderr', io.StringIO()):
                changes.main()
            parsed_err = dict(line.split('=', 1) for line in out.read_text().strip().splitlines())
            self.assertEqual(parsed_err['b19_acceptance'], 'true')
            self.assertEqual(parsed_err['boards'], 'true')

    def test_pr_push_runs_at_most_four_macos_jobs_and_main_push_adds_release_and_boards_baseline(self):
        pr_all = self.active_ci_jobs('pull_request', ['Sources/ZirmetoKit/Reader.swift'])
        self.assertEqual(pr_all, ['build:arm64', 'kit', 'ux_workers', 'ux_app'])
        self.assertLessEqual(len(pr_all), 4)

        pr_docs = self.active_ci_jobs('pull_request', ['README.md'])
        self.assertEqual(pr_docs, ['build:arm64', 'kit', 'ux_app'])
        self.assertLessEqual(len(pr_docs), 4)

        for changed in [['Sources/ZirmetoKit/Reader.swift'], ['README.md']]:
            for release_failed in [False, True]:
                with self.subTest(ui_shots_changed=changed, release_failed=release_failed):
                    pr_ui_shots = self.active_ci_jobs('pull_request', changed, labels=('ui-shots',), release_failed=release_failed)
                    self.assertEqual(pr_ui_shots, ['build:arm64', 'kit', 'ux_workers', 'ux_app', 'boards'])

        for release_failed in [False, True]:
            with self.subTest(main_push_release_failed=release_failed):
                main_push = self.active_ci_jobs('push', ['README.md'], release_failed=release_failed)
                self.assertEqual(main_push, ['build:arm64', 'build_release', 'kit', 'ux_workers', 'ux_app', 'boards'])
                self.assertNotIn('acceptance', main_push)

        # D-1650: PRs touching Beta 19 acceptance paths run `acceptance` (macOS 27 / Xcode 27),
        # while main pushes never run it and unrelated PRs stay within the 4-job budget.
        self.assertFalse(changes.select_b19_acceptance('push', 'base', ['UITests/Acceptance/D1196BluetoothUITests.swift']))
        for pattern in changes.B19_ACCEPTANCE_PATHS:
            example = pattern.replace('**', 'D1199SidebarAndToolbarTests.swift').replace('*', 'fixture')
            with self.subTest(b19_path=example):
                self.assertTrue(changes.select_b19_acceptance('pull_request', 'base', [example]))
                pr_b19 = self.active_ci_jobs('pull_request', [example])
                self.assertIn('acceptance', pr_b19)
        for unrelated in ['README.md', 'Sources/ZirmetoKit/Reader.swift', 'Zirmeto/Library/LibraryView.swift']:
            with self.subTest(unrelated_b19_path=unrelated):
                self.assertFalse(changes.select_b19_acceptance('pull_request', 'base', [unrelated]))
                self.assertNotIn('acceptance', self.active_ci_jobs('pull_request', [unrelated]))

        callee_jobs = dict(
            re.findall(
                r'^  (\w+):\n(.*?)(?=^  \S|^\S|\Z)',
                (ROOT / '.github/workflows/ux-boards.yml').read_text().split('\njobs:\n', 1)[1],
                re.M | re.S,
            )
        )
        callee_boards = callee_jobs['boards']
        self.assertIn('runs-on: macos-15\n', callee_boards)
        self.assertIn('test "$RUNNER_ENVIRONMENT" = github-hosted', callee_boards)
        self.assertIn('- name: Render Library boards\n', callee_boards)
        self.assertIn('- name: Render dark Library boards\n', callee_boards)
        self.assertIn('--dark build/ux-attachments-dark', callee_boards)
        self.assertIn('name: ux-boards\n', callee_boards)

        expected_full = [
            'build:arm64', 'build:x86_64', 'build_release', 'kit',
            'native_sink', 'shot', 'boards', 'acceptance', 'spectrogram', 'whistle', 'package_tests', 'parakeet', 'browser_setup',
        ]
        expected_full_release_failed = [
            'build:arm64', 'build:x86_64', 'build_release', 'kit',
            'native_sink', 'shot', 'boards', 'acceptance', 'whistle', 'package_tests', 'browser_setup',
        ]
        for event, labels in [
            ('schedule', ()),
            ('workflow_dispatch', ()),
            ('pull_request', ('full-ci',)),
            ('pull_request', ('ui-shots', 'full-ci')),
        ]:
            with self.subTest(event=event, labels=labels):
                self.assertEqual(self.active_ci_jobs(event, ['README.md'], labels=labels), expected_full)
                self.assertEqual(
                    self.active_ci_jobs(event, ['README.md'], labels=labels, release_failed=True),
                    expected_full_release_failed,
                )

    def test_shots_diff_runs_on_ubuntu_only_for_pull_requests_after_successful_boards(self):
        diff_job = ci_job('shots_diff')
        changes_job = ci_job('changes')
        self.assertIn('runs-on: ubuntu-latest\n', diff_job)
        self.assertIn('timeout-minutes: 10\n', diff_job)
        self.assertIn('permissions:\n      contents: read\n      actions: read\n', diff_job)
        self.assertNotIn(': write', diff_job)
        self.assertNotIn('continue-on-error', diff_job)
        self.assertNotIn('|| true', diff_job)
        self.assertIn('Pillow==11.3.0', diff_job)
        self.assertIn(' -I scripts/pr-shots.py diff', diff_job)
        self.assertIn('--layout mac', diff_job)
        self.assertIn('--base-workflow ci.yml', diff_job)
        self.assertIn('--base-artifact ux-boards', diff_job)
        self.assertIn('python3 -I scripts/report-pr-shots-baseline.py build/pr-shots/changes.json', diff_job)
        self.assertIn('--allow-escape-sequences', diff_job)
        self.assertIn('name: pr-shots\n', diff_job)
        self.assertIn('env -u GITHUB_STEP_SUMMARY "$RUNNER_TEMP/pr-shots-venv/bin/python3" -I scripts/pr-shots.py --self-test', changes_job)
        self.assertIn('env -u GITHUB_STEP_SUMMARY "$RUNNER_TEMP/pr-shots-venv/bin/python3" -I scripts/test-pr-shots.py', changes_job)

        self.assertNotIn('shots_diff', self.active_ci_jobs('pull_request', ['Zirmeto/Library/LibraryView.swift'], include_ubuntu=True))
        self.assertIn('shots_diff', self.active_ci_jobs('pull_request', ['README.md'], labels=('ui-shots',), include_ubuntu=True))
        self.assertIn('shots_diff', self.active_ci_jobs('pull_request', ['README.md'], labels=('ui-shots',), release_failed=True, include_ubuntu=True))
        self.assertNotIn('shots_diff', self.active_ci_jobs('pull_request', ['README.md'], labels=('ui-shots',), boards_failed=True, include_ubuntu=True))
        self.assertIn('shots_diff', self.active_ci_jobs('pull_request', ['README.md'], labels=('full-ci',), include_ubuntu=True))
        for non_pr_event in ['push', 'schedule', 'workflow_dispatch']:
            with self.subTest(event=non_pr_event):
                self.assertNotIn('shots_diff', self.active_ci_jobs(non_pr_event, ['README.md'], include_ubuntu=True))

    def test_consolidated_pr_jobs_preserve_every_arm64_proof_and_bundle_isolation(self):
        workers = ci_job('ux_workers')
        smoke = ci_job('ux_app')
        self.assertIn('vars.CM_MAC_RUNNER', workers)
        self.assertIn("|| 'macos-15' }}", workers)
        self.assertIn('ZIRMETO_CI_ARCH: arm64', workers)
        self.assertIn('shell: python3 "${{ github.workspace }}/scripts/ci-heavy.py" arch -arm64 /bin/bash --noprofile --norc -eo pipefail {0}', workers)
        for marker in [
            'scripts/check-ux-copy.py',
            'Spikes/Spectrogram/CheckBudget.swift',
            'scripts/test-spectrogram-harness.py',
            'Spikes/Spectrogram/CheckHost.swift',
            'Spikes/Spectrogram/CheckPixelOracle.swift',
            'Spikes/Spectrogram/CheckSampleClock.swift',
            'WhistleAssetIntegrationTests',
            "PipelineTests|TranscriptionMeetingTests",
            'scripts/test-whistle-worker.py',
            "Parakeet|ProgressTests",
            'scripts/test-parakeet-worker.py',
            "ZirmetoBrowserControlTests|ZirmetoBrowserSetupTests|ZirmetoSpectrogramTests",
            'browser-protocol/conformance/check-call-lifecycle.py',
            'browser-protocol/conformance/control/run.py .build/debug/zirmeto-control-host',
        ]:
            with self.subTest(worker_marker=marker):
                self.assertIn(marker, workers)

        self.assertIn('runs-on: macos-15\n', smoke)
        self.assertNotIn('vars.CM_MAC', smoke)
        self.assertIn('ditto build/Build/Products/Debug/Zirmeto.app "$RUNNER_TEMP/clean-Debug-Zirmeto.app"', smoke)
        self.assertEqual(smoke.count('ditto "$RUNNER_TEMP/clean-Debug-Zirmeto.app" build/Build/Products/Debug/Zirmeto.app'), 4)
        for marker in [
            'scripts/run-native-ci.py --mode sink-only',
            'scripts/test-search-app.py',
            'scripts/test-meeting-preparation-app.py',
            'scripts/test-settings-app.py',
            'scripts/test-export-sandbox.py',
            'scripts/check-whistle-bundle.py',
            '--whistle-self-test',
            'scripts/check-parakeet-bundle.py',
            'scripts/test-model-network-app.py',
            'scripts/test-parakeet-app.py',
            'scripts/test-browser-setup-spike.py',
            'scripts/test-browser-connect.py',
            'scripts/test-local-companion.py',
            'scripts/test-browser-background.mjs',
            'scripts/test-browser-capture-app.py',
            'scripts/test-browser-return.mjs',
            'scripts/test-live-folder.mjs',
        ]:
            with self.subTest(smoke_marker=marker):
                self.assertIn(marker, smoke)

    def test_perf_gate_is_wired_only_for_nightly_dispatch_and_full_ci(self):
        ci_text = (ROOT / '.github/workflows/ci.yml').read_text()
        self.assertIn(
            "ZIRMETO_PERF_GATE: ${{ (github.event_name == 'schedule' || github.event_name == 'workflow_dispatch' || contains(github.event.pull_request.labels.*.name, 'full-ci')) && '1' || '' }}",
            ci_text.split('\njobs:\n', 1)[0],
        )
        kit = ci_job('kit')
        self.assertNotIn('--test-skip-pattern', kit)
        self.assertIn(
            'node --test browser-protocol/extension/tests/*.test.cjs BrowserExtension/tests/tone-window.test.cjs',
            kit,
        )
        synthetic = (ROOT / 'BrowserExtension/tests/synthetic-capture.mjs').read_text()
        self.assertNotIn('ZIRMETO_PERF_GATE', synthetic)
        self.assertIn('CASSINI_NATIVE_HOST="$GITHUB_WORKSPACE/.build/debug/zirmeto-browser-host"', kit)
        self.assertIn('assert.ok(clockError < 400,', synthetic)

    def test_labeled_events_isolate_concurrency_and_preserve_complete_job_dag(self):
        ci_header = (ROOT / '.github/workflows/ci.yml').read_text().split('\njobs:\n', 1)[0]
        group_expr = re.search(r'^  group: (.+)$', ci_header, re.M).group(1)
        cancel_expr = re.search(r'^  cancel-in-progress: (.+)$', ci_header, re.M).group(1)
        changes_job = ci_job('changes')
        self.assertIn(
            'if: ${{ github.event_name != \'pull_request\' || github.event.action != \'labeled\' || contains(fromJSON(\'["ui-shots","full-ci"]\'), github.event.label.name) }}',
            changes_job,
        )
        self.assertNotIn('skip_duplicate', (ROOT / '.github/workflows/ci.yml').read_text())

        def eval_header(raw, event='pull_request', action='synchronize', pr_number=268, run_id=100):
            def render_expr(m):
                expr = m.group(1).strip()
                py = expr.replace('&&', ' and ').replace('||', ' or ').replace('!=', ' != ')
                github = SimpleNamespace(
                    event_name=event,
                    run_id=run_id,
                    event=SimpleNamespace(action=action, pull_request=SimpleNamespace(number=pr_number)),
                )
                val = eval(py, {'__builtins__': {}, 'format': lambda t, *a: t.format(*a)}, {'github': github})
                return str(val)

            if raw.startswith('${{') and raw.endswith('}}'):
                expr = raw.removeprefix('${{').removesuffix('}}').strip()
                py = expr.replace('&&', ' and ').replace('||', ' or ').replace('!=', ' != ')
                github = SimpleNamespace(event_name=event, event=SimpleNamespace(action=action))
                return bool(eval(py, {'__builtins__': {}}, {'github': github}))
            return re.sub(r'\$\{\{(.*?)\}\}', render_expr, raw)

        # Concurrency: push/opened/synchronize cancel older PR push runs, while labeled runs use
        # distinct non-cancelling groups so same-head synchronize + labeled never leave CANCELLED checks.
        self.assertEqual(eval_header(group_expr, 'pull_request', 'opened', 268, 10), 'ci-pr-268')
        self.assertEqual(eval_header(group_expr, 'pull_request', 'synchronize', 268, 11), 'ci-pr-268')
        self.assertEqual(eval_header(group_expr, 'pull_request', 'labeled', 268, 12), 'ci-pr-268-label-12')
        self.assertEqual(eval_header(group_expr, 'pull_request', 'labeled', 268, 13), 'ci-pr-268-label-13')
        self.assertEqual(eval_header(group_expr, 'push', '', 0, 99), 'ci-run-99')
        self.assertEqual(eval_header(group_expr, 'schedule', '', 0, 100), 'ci-run-100')
        self.assertTrue(eval_header(cancel_expr, 'pull_request', 'opened'))
        self.assertTrue(eval_header(cancel_expr, 'pull_request', 'synchronize'))
        self.assertFalse(eval_header(cancel_expr, 'pull_request', 'labeled'))
        self.assertFalse(eval_header(cancel_expr, 'push', ''))
        self.assertFalse(eval_header(cancel_expr, 'schedule', ''))
        self.assertFalse(eval_header(cancel_expr, 'workflow_dispatch', ''))

        # Full DAG contract: unlabeled PR, ui-shots labeled PR, full-ci labeled PR, push, schedule, and
        # workflow_dispatch each run every job they ran before this PR, while unrelated labels skip all jobs.
        self.assertEqual(
            self.active_ci_jobs('pull_request', ['Sources/ZirmetoKit/Reader.swift'], action='opened', include_ubuntu=True),
            ['changes', 'build:arm64', 'kit', 'ux_workers', 'ux_app'],
        )
        self.assertEqual(
            self.active_ci_jobs('pull_request', ['Sources/ZirmetoKit/Reader.swift'], action='synchronize', include_ubuntu=True),
            ['changes', 'build:arm64', 'kit', 'ux_workers', 'ux_app'],
        )
        self.assertEqual(
            self.active_ci_jobs(
                'pull_request', ['README.md'], labels=('ui-shots',), action='labeled', added_label='ui-shots', include_ubuntu=True,
            ),
            ['changes', 'build:arm64', 'kit', 'ux_workers', 'ux_app', 'boards', 'shots_diff'],
        )
        self.assertEqual(
            self.active_ci_jobs(
                'pull_request', ['README.md'], labels=('UI-SHOTS',), action='labeled', added_label='UI-SHOTS', include_ubuntu=True,
            ),
            ['changes', 'build:arm64', 'kit', 'ux_workers', 'ux_app', 'boards', 'shots_diff'],
        )
        expected_full_pr = [
            'changes', 'build:arm64', 'build:x86_64', 'build_release', 'kit',
            'native_sink', 'shot', 'boards', 'acceptance', 'shots_diff', 'spectrogram', 'whistle', 'package_tests', 'parakeet', 'browser_setup',
        ]
        self.assertEqual(
            self.active_ci_jobs(
                'pull_request', ['README.md'], labels=('full-ci',), action='labeled', added_label='full-ci', include_ubuntu=True,
            ),
            expected_full_pr,
        )
        for unrelated in ('bug', 'docs', 'dependencies'):
            with self.subTest(unrelated=unrelated):
                self.assertEqual(
                    self.active_ci_jobs(
                        'pull_request',
                        ['Sources/ZirmetoKit/Reader.swift'],
                        labels=(unrelated,),
                        action='labeled',
                        added_label=unrelated,
                        include_ubuntu=True,
                    ),
                    [],
                )
        self.assertEqual(
            self.active_ci_jobs('push', ['README.md'], include_ubuntu=True),
            ['changes', 'build:arm64', 'build_release', 'kit', 'ux_workers', 'ux_app', 'boards'],
        )
        expected_nightly = [
            'changes', 'build:arm64', 'build:x86_64', 'build_release', 'kit',
            'native_sink', 'shot', 'boards', 'acceptance', 'spectrogram', 'whistle', 'package_tests', 'parakeet', 'browser_setup',
        ]
        for event in ('schedule', 'workflow_dispatch'):
            with self.subTest(event=event):
                self.assertEqual(self.active_ci_jobs(event, ['README.md'], include_ubuntu=True), expected_nightly)

        # Prove eval_job_if models transitive skipped-ancestor propagation for implicit-success jobs (`kit`, or any `if:` without a status function).
        self.assertFalse(self.eval_job_if(None, {}, build_result='success', changes_result='skipped', ancestors_ok=False))
        self.assertFalse(
            self.eval_job_if(
                "${{ github.event_name == 'pull_request' && needs.boards.result == 'success' }}",
                {},
                boards_result='success',
                changes_result='skipped',
                ancestors_ok=False,
            )
        )

    def test_brand_token_sync_checks_gate_ci_and_ux_boards(self):
        changes_job = ci_job('changes')
        boards = (ROOT / '.github/workflows/ux-boards.yml').read_text()
        self.assertIn('python3 -I scripts/generate-brand-tokens.py --check', changes_job)
        self.assertIn('python3 -I scripts/check-brand-tokens.py', changes_job)
        self.assertIn('python3 -I scripts/test-brand-tokens.py', changes_job)
        self.assertIn('python3 -I scripts/check-brand-tokens.py', boards)
        self.assertIn('scripts/generate-brand-tokens.py', PATHS['boards'])
        self.assertIn('scripts/check-brand-tokens.py', PATHS['boards'])
        self.assertIn('scripts/test-brand-tokens.py', PATHS['boards'])


if __name__ == '__main__': unittest.main()
