#!/usr/bin/env python3
"""Behavioral checks for cross-repo exclusion and cancellation, using process events."""
import fcntl
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent


class HostLock(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(); self.addCleanup(self.temp.cleanup)
        self.lock = Path(self.temp.name)/'host.lock'
        self.env = dict(os.environ, RUNNER_ENVIRONMENT='self-hosted',
                        ZIRMETO_HEAVY_LOCK=str(self.lock), ZIRMETO_HEAVY_LOCK_HELD='',
                        ZIRMETO_HEAVY_LOCK_ROOT=self.temp.name, ZIRMETO_CI_GUI_SLOT='')

    def start(self, code, cwd=None, **overrides):
        process = subprocess.Popen([sys.executable, str(ROOT/'scripts/ci-heavy.py'), sys.executable, '-u', '-c', code],
                                   env=dict(self.env, **overrides), cwd=cwd, stdin=subprocess.PIPE,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.addCleanup(self.stop, process)
        return process

    def stop(self, process):
        if process.poll() is None: process.terminate()
        process.communicate(timeout=10)
        for stream in [process.stdin, process.stdout, process.stderr]:
            if stream is not None: stream.close()

    def gui_slots(self):
        root = Path(self.temp.name)
        self.env.update(ZIRMETO_CI_GUI_SLOT='1', ZIRMETO_CI_LOCK_SECONDS='10')
        paths = [root/f'.big-heavy.slot.{n}' for n in (1, 2, 3)]
        for path in paths:
            path.touch(mode=0o400)
        return paths

    def occupy(self, path):
        handle = path.open('rb')
        self.addCleanup(handle.close)
        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return handle

    def test_gui_waits_for_a_fleet_slot_before_taking_the_shared_lock(self):
        slots = self.gui_slots()
        holders = [self.occupy(path) for path in slots]
        process = self.start("""
import os
assert os.environ['ZIRMETO_HEAVY_LOCK_HELD'] == '1'
assert os.environ['CASSINI_HEAVY_LOCK_HELD'] == '1'
assert os.environ['CASSINI_HEAVY_LOCK_ROOT'] == os.environ['ZIRMETO_HEAVY_LOCK_ROOT']
assert 'ZIRMETO_CI_GUI_SLOT' not in os.environ
print(os.environ['CASSINI_HEAVY_SLOT'])
raise SystemExit(37)
""")
        self.assertIn('Waiting for GUI fleet slot', process.stdout.readline())
        # A slot owner (e.g. the iOS simulator gate) must be able to take the shared lock.
        with self.lock.open('a+') as ios:
            fcntl.flock(ios, fcntl.LOCK_EX | fcntl.LOCK_NB)
            holders[2].close()
            self.assertIn('Waiting for shared', process.stdout.readline())
            with self.assertRaises(BlockingIOError):
                self.occupy(slots[2])
        self.assertEqual(process.stdout.readline().strip(), '3')
        self.assertEqual(process.wait(timeout=10), 37)
        self.occupy(self.lock)
        self.occupy(slots[2])

    def test_gui_cancellation_releases_both_locks_after_stopping_the_child(self):
        slot = self.gui_slots()[0]
        for sig in (signal.SIGINT, signal.SIGTERM):
            process = self.start('import os,sys; print(os.getpid()); sys.stdin.readline()')
            self.assertIn('Waiting for shared', process.stdout.readline())
            child = int(process.stdout.readline())
            for path in (self.lock, slot):
                with self.assertRaises(BlockingIOError):
                    self.occupy(path)
            process.send_signal(sig)
            self.assertEqual(process.wait(timeout=15), 128 + sig)
            with self.assertRaises(ProcessLookupError):
                os.kill(child, 0)
            for path in (self.lock, slot):
                self.occupy(path).close()

    def test_gui_slot_wait_obeys_deadline_without_starting_or_changing_a_holder(self):
        slots = self.gui_slots()
        for path in slots:
            self.occupy(path)
        self.lock.write_text('other owner\n')
        process = self.start('print("must not start")', ZIRMETO_CI_LOCK_SECONDS='1')
        out, err = process.communicate(timeout=10)
        self.assertNotEqual(process.returncode, 0)
        self.assertIn('Timed out waiting for GUI fleet slot', err)
        self.assertNotIn('must not start', out)
        self.assertEqual(self.lock.read_text(), 'other owner\n')

    def test_gui_cancellation_while_waiting_for_compiler_frees_only_its_slot(self):
        first = self.gui_slots()[0]
        self.lock.write_text('iOS owner\n')
        self.occupy(self.lock)
        process = self.start('raise AssertionError("must not start")')
        self.assertIn('Waiting for shared', process.stdout.readline())
        with self.assertRaises(BlockingIOError):
            self.occupy(first)
        process.terminate()
        self.assertEqual(process.wait(timeout=10), 128 + signal.SIGTERM)
        self.occupy(first)
        self.assertEqual(self.lock.read_text(), 'iOS owner\n')
        with self.assertRaises(BlockingIOError):
            self.occupy(self.lock)

    def test_gui_reuses_an_inherited_slot_but_still_locks_the_compiler(self):
        for path in self.gui_slots():
            self.occupy(path)
        for prefix in ('CASSINI', 'ZIRMETO'):
            with self.subTest(prefix=prefix):
                inherited = {f'{prefix}_HEAVY_LOCK_HELD':'1', f'{prefix}_HEAVY_SLOT':'2',
                             f'{prefix}_HEAVY_LOCK_ROOT':self.temp.name}
                process = self.start('import os,sys; print(os.environ["CASSINI_HEAVY_SLOT"]); sys.stdin.readline()',
                                     **inherited)
                self.assertIn('Waiting for shared', process.stdout.readline())
                self.assertEqual(process.stdout.readline().strip(), '2')
                with self.assertRaises(BlockingIOError):
                    self.occupy(self.lock)
                process.communicate(timeout=10)
                self.assertEqual(process.returncode, 0)

    def test_hosted_gui_bypasses_both_locks_and_unprovisioned_self_hosted_gui_fails(self):
        overrides = dict(ZIRMETO_CI_GUI_SLOT='1', ZIRMETO_HEAVY_LOCK_ROOT=self.temp.name)
        hosted = self.start('print("hosted")', RUNNER_ENVIRONMENT='github-hosted', **overrides)
        self.assertEqual(hosted.communicate(timeout=10)[0], 'hosted\n')
        self.assertFalse(self.lock.exists())
        unprovisioned = self.start('print("must not start")', **overrides)
        out, err = unprovisioned.communicate(timeout=10)
        self.assertNotEqual(unprovisioned.returncode, 0)
        self.assertIn('No readable GUI fleet slots', err)
        self.assertNotIn('must not start', out)
        self.assertFalse(list(Path(self.temp.name).glob('.big-heavy.slot.*')))

    def test_completed_command_exit_status_is_not_overridden_by_group_teardown(self):
        # Package managers can leave a protected OS helper in their former
        # group. Normal command completion must not signal that group again.
        code = """
import os, runpy, sys
def unexpected_signal(*args):
    raise PermissionError('protected helper in completed command group')
os.killpg = unexpected_signal
sys.argv = [sys.argv[1], sys.executable, '-c', 'raise SystemExit(17)']
runpy.run_path(sys.argv[0], run_name='__main__')
"""
        result = subprocess.run([sys.executable, '-c', code, str(ROOT/'scripts/ci-heavy.py')],
                                env=self.env, capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode, 17, result.stderr)
        with self.lock.open('a+') as probe:
            fcntl.flock(probe, fcntl.LOCK_EX | fcntl.LOCK_NB)

    def test_absolute_wrapper_preserves_nested_working_directory(self):
        nested = Path(self.temp.name)/'nested conformance'; nested.mkdir()
        process = self.start('import os; print(os.getcwd())', cwd=nested)
        self.assertIn('Waiting for shared', process.stdout.readline())
        self.assertEqual(Path(process.stdout.readline().strip()).resolve(), nested.resolve())
        self.assertEqual(process.wait(timeout=10), 0)

    def test_shell_holds_ios_flock_until_exit_and_keeps_inode(self):
        process = self.start('import os,sys; print(os.environ["ZIRMETO_HEAVY_LOCK_HELD"]); sys.stdin.readline(); sys.exit(37)')
        self.assertIn('Waiting for shared', process.stdout.readline())
        self.assertEqual(process.stdout.readline().strip(), '1')
        with self.lock.open('a+') as probe:
            inode = os.fstat(probe.fileno()).st_ino
            with self.assertRaises(BlockingIOError): fcntl.flock(probe, fcntl.LOCK_EX | fcntl.LOCK_NB)
            process.stdin.write('finish\n'); process.stdin.flush()
            self.assertEqual(process.wait(timeout=10), 37)
            fcntl.flock(probe, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.assertEqual(self.lock.stat().st_ino, inode)
            self.assertEqual(self.lock.read_text(), '')

    def test_waiting_cancellation_does_not_change_another_holders_note(self):
        with self.lock.open('w+') as owner:
            fcntl.flock(owner, fcntl.LOCK_EX)
            owner.write('iOS owner\n'); owner.flush()
            process = self.start('raise AssertionError("must not run while iOS owns lock")')
            self.assertIn('Waiting for shared', process.stdout.readline())
            process.terminate()
            self.assertEqual(process.wait(timeout=10), 128 + signal.SIGTERM)
            self.assertEqual(self.lock.read_text(), 'iOS owner\n')

    def test_lock_deadline_reports_queue_timeout_without_starting_command(self):
        with self.lock.open('w+') as owner:
            fcntl.flock(owner, fcntl.LOCK_EX)
            owner.write('iOS owner\n'); owner.flush()
            process = self.start('print("must not start")', ZIRMETO_CI_LOCK_SECONDS='1')
            out, error = process.communicate(timeout=10)
            self.assertNotEqual(process.returncode, 0)
            self.assertNotIn('must not start', out)
            self.assertIn('(held by: iOS owner)', out)
            self.assertIn('Timed out waiting for host heavy lock', error)
            self.assertIn('after 1s (held by: iOS owner)', error)
            self.assertEqual(self.lock.read_text(), 'iOS owner\n')

    def test_default_lock_wait_and_holder_note_identify_job_run_and_pid(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location('ci_heavy', ROOT/'scripts/ci-heavy.py')
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        self.assertEqual(mod.DEFAULT_LOCK_SECONDS, 2700)
        process = self.start(
            'import sys; print("HELD"); sys.stdin.readline()',
            GITHUB_JOB='build', GITHUB_RUN_ID='12345',
        )
        self.assertIn('Waiting for shared', process.stdout.readline())
        self.assertEqual(process.stdout.readline().strip(), 'HELD')
        note = self.lock.read_text().strip()
        self.assertIn('zirmeto-mac CI build run 12345 (pid ', note)
        process.stdin.write('done\n'); process.stdin.flush()
        self.assertEqual(process.wait(timeout=10), 0)
        self.assertEqual(self.lock.read_text(), '')

    def test_run_deadline_stops_owned_command_and_releases_lock(self):
        process = self.start('import os,signal; print(os.getpid()); signal.pause()',
                             ZIRMETO_CI_RUN_SECONDS='1')
        process.stdout.readline()
        child = int(process.stdout.readline())
        self.assertEqual(process.wait(timeout=10), 124)
        self.assertIn('timed out after 1s holding the host lock', process.stderr.read())
        with self.assertRaises(ProcessLookupError): os.kill(child, 0)
        with self.lock.open('a+') as probe:
            fcntl.flock(probe, fcntl.LOCK_EX | fcntl.LOCK_NB)

    def test_cancellation_stops_owned_shell_before_unlock(self):
        process = self.start('import os,sys; print(os.getpid()); sys.stdin.readline()')
        process.stdout.readline()
        child = int(process.stdout.readline())
        process.terminate(); process.wait(timeout=10)
        with self.assertRaises(ProcessLookupError): os.kill(child, 0)
        with self.lock.open('a+') as probe:
            fcntl.flock(probe, fcntl.LOCK_EX | fcntl.LOCK_NB)

    def test_cancellation_reaps_detached_test_before_next_holder(self):
        for sig in (signal.SIGINT, signal.SIGTERM):
            with self.subTest(signal=sig):
                output = Path(self.temp.name)/str(sig)
                # Keep bash alive, matching the kit's multi-command Test step.
                command = [sys.executable, str(ROOT/'scripts/ci-heavy.py'),
                           'bash', '-c', '"$@"; status=$?; exit "$status"', 'fixture',
                           sys.executable, str(ROOT/'scripts/run-swift-tests.py'),
                           '--output', str(output), '--', sys.executable, '-u', '-c',
                           'import os,signal; print(os.getpid(),flush=True); signal.pause()']
                process = subprocess.Popen(command, env=self.env, stdout=subprocess.PIPE,
                                           stderr=subprocess.PIPE, text=True)
                self.addCleanup(self.stop, process)
                self.assertIn('Waiting for shared', process.stdout.readline())
                child = int(process.stdout.readline())
                # An external lock waiter checks the invariant at acquisition,
                # before the cancelled ci-heavy process has necessarily exited.
                probe = self.start('import os; os.kill('+str(child)+', 0)')
                self.assertIn('Waiting for shared', probe.stdout.readline())
                process.send_signal(sig)
                self.assertEqual(process.wait(timeout=20), 128 + sig)
                self.assertNotEqual(probe.wait(timeout=20), 0)
                self.assertIn('ProcessLookupError', probe.stderr.read())
                with self.assertRaises(ProcessLookupError): os.kill(child, 0)

    def test_hosted_and_nested_shells_pass_through_without_second_lock(self):
        for overrides in [dict(RUNNER_ENVIRONMENT='github-hosted'), dict(ZIRMETO_HEAVY_LOCK_HELD='1')]:
            process = self.start('print("passed"); raise SystemExit(23)', **overrides)
            self.assertEqual(process.stdout.readline().strip(), 'passed')
            self.assertEqual(process.wait(timeout=10), 23)
            self.assertFalse(self.lock.exists())

    def test_gui_read_only_descriptor_uses_same_inode_without_changing_note(self):
        self.lock.write_text('headless owner\n')
        # Simulate the standard GUI user's EACCES on write without changing
        # accounts or file ownership on the developer machine.
        code = """
import pathlib, runpy, sys
original = pathlib.Path.open
lock_path = sys.argv[1]
def open_read_only(self, mode='r', *args, **kwargs):
    if str(self) == lock_path and mode == 'a+':
        raise PermissionError('standard GUI account')
    return original(self, mode, *args, **kwargs)
pathlib.Path.open = open_read_only
sys.argv = [sys.argv[2], sys.executable, '-u', '-c', 'import sys; print("ready"); sys.stdin.readline()']
runpy.run_path(sys.argv[0], run_name='__main__')
"""
        process = subprocess.Popen([sys.executable, '-c', code, str(self.lock), str(ROOT/'scripts/ci-heavy.py')],
                                   env=self.env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                   stderr=subprocess.PIPE, text=True)
        self.addCleanup(self.stop, process)
        self.assertIn('Waiting for shared', process.stdout.readline())
        self.assertEqual(process.stdout.readline().strip(), 'ready')
        with self.lock.open('r') as probe:
            with self.assertRaises(BlockingIOError): fcntl.flock(probe, fcntl.LOCK_EX | fcntl.LOCK_NB)
        process.stdin.write('finish\n'); process.stdin.flush()
        self.assertEqual(process.wait(timeout=10), 0)
        self.assertEqual(self.lock.read_text(), 'headless owner\n')

    def test_cleanup_removes_only_self_hosted_job_products(self):
        workspace = Path(self.temp.name)/'workspace'; workspace.mkdir()
        for name in ['build', '.build', 'Library', 'Sources']:
            (workspace/name).mkdir(); (workspace/name/'keep').write_text('sentinel')
        cleanup = ROOT/'.github/actions/ci-workspace/cleanup.cjs'
        for environment in ['github-hosted', 'self-hosted']:
            subprocess.run(['node', str(cleanup)], check=True, capture_output=True,
                           env=dict(os.environ, RUNNER_ENVIRONMENT=environment, GITHUB_WORKSPACE=str(workspace)))
            for name in ['build', '.build']:
                self.assertEqual((workspace/name).exists(), environment == 'github-hosted')
            for name in ['Library', 'Sources']:
                self.assertEqual((workspace/name/'keep').read_text(), 'sentinel')



class GUIWrapper(unittest.TestCase):
    """Run the deployed Bash interface with a private HOME, slots and fake Xcode."""
    def setUp(self):
        private = tempfile.TemporaryDirectory()
        self.addCleanup(private.cleanup)
        self.root = root = Path(private.name)
        self.env = dict(PATH='/usr/bin:/bin', HOME=str(root/'gui'))
        self.trace = root/'trace'
        (root/'bin').mkdir()
        (root/'gui').mkdir()
        self.slots = [root/f'.big-heavy.slot.{n}' for n in (1, 2, 3)]
        for path in self.slots:
            path.touch(mode=0o400)
        self.wrapper = (ROOT/'scripts/gui-runner/xcodebuild').read_text().replace('/Users/m1', str(root))
        self.wrapper = self.wrapper.replace('/usr/bin/xcodebuild', str(root/'tool'))
        self.command('tool', 'echo "xcodebuild $*" >> trace\nexit "${EXIT_STATUS:-0}"')
        self.command('bin/heavy-run',
                     'echo "allocator $CASSINI_HEAVY_LOCK_ROOT $ZIRMETO_HEAVY_LOCK_ROOT $*" >> trace\nexit 38')
        if sys.platform != 'darwin':
            # macOS runs real lockf on the temporary files. Linux uses the same flock API.
            self.command('lockf', 'test "$1" = -k || exit 98\nshift\n'
                         'if [ "$1" = -s ]; then shift; fi\n'
                         'test "$1 $2" = "-t 0" || exit 98\nshift 2\nexec flock -n -E 75 "$@"')
            self.wrapper = self.wrapper.replace('/usr/bin/lockf', str(root/'lockf'))

    def command(self, name, body):
        path = self.root/name
        path.write_text('#!/bin/bash\nset -eu\n' + body + '\n')
        path.chmod(0o700)

    def invoke(self, expected, *args, **env):
        self.trace.write_text('')
        result = subprocess.run(['/bin/bash','-c',self.wrapper,'wrapper',*args], cwd=self.root,
                                env={**self.env,**env},capture_output=True,text=True,timeout=10)
        self.assertEqual(result.returncode, expected, result.stderr)
        return self.trace.read_text().splitlines()

    def test_direct_probes_and_standalone_allocator_with_both_root_names(self):
        for probe in ('-version','-showsdks'):
            self.assertEqual(self.invoke(0, probe), ['xcodebuild '+probe])
        self.assertEqual(self.invoke(38, 'build'), [f'allocator {self.root} {self.root} {self.root}/tool build'])

    def test_shared_lock_alone_never_allows_a_fourth_job_or_waits_for_a_slot(self):
        for path in self.slots:
            handle = path.open('rb')
            self.addCleanup(handle.close)
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        self.assertEqual(self.invoke(75, 'build', ZIRMETO_HEAVY_LOCK_HELD='1'), [])
        self.assertEqual(self.invoke(75, 'build', ZIRMETO_HEAVY_LOCK_HELD='1',
                                     ZIRMETO_HEAVY_LOCK_ROOT=str(self.root), ZIRMETO_HEAVY_SLOT='4'), [])
        self.assertEqual(self.invoke(75, 'build', ZIRMETO_HEAVY_LOCK_HELD='1',
                                     ZIRMETO_HEAVY_LOCK_ROOT=str(self.root/'gui'), ZIRMETO_HEAVY_SLOT='3'), [])
        for prefix in ('CASSINI','ZIRMETO'):
            inherited = {f'{prefix}_HEAVY_LOCK_HELD':'1', f'{prefix}_HEAVY_SLOT':'3',
                         f'{prefix}_HEAVY_LOCK_ROOT':str(self.root)}
            self.assertEqual(self.invoke(44, 'build', EXIT_STATUS='44', **inherited), ['xcodebuild build'])

    def test_previous_workflow_can_use_a_free_slot_without_retrying_a_failed_build(self):
        self.command('tool', 'test "$CASSINI_HEAVY_SLOT" = 1\ntest "$2" = "Some App"\n'
                     'echo "started" >> trace\nexit 75')
        self.assertEqual(self.invoke(75, '-scheme', 'Some App', ZIRMETO_HEAVY_LOCK_HELD='1'), ['started'])


if __name__ == '__main__': unittest.main()
