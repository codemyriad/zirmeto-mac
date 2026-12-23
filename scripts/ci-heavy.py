#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Run a CI shell under the iOS host flock; stop interrupted commands before unlocking.

Hosted runners pass through. The lock inode is retained (also used by iOS
scripts/test-events.py), so waiting jobs cannot acquire different inodes.
"""
from contextlib import ExitStack
import fcntl
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

# 45 minutes: covers a single cassini-ios simulator leg (after phase-boundary lock
# yields in cassini-ios/scripts/test.sh) with margin, instead of failing spuriously
# at 10 minutes on shared scw32 hosts.
DEFAULT_LOCK_SECONDS = 2700


def read_holder(lock):
    try:
        return lock.read_text(errors='replace').strip()
    except OSError:
        return ''


def process_table():
    rows = subprocess.check_output(['ps', '-axo', 'pid=,ppid=,stat='], text=True)
    return {int(pid): (int(parent), state) for pid, parent, state in
            (row.split() for row in rows.splitlines())}


def stop_owned(process):
    # Snapshot before signalling: detached sessions otherwise become invisible
    # when their wrapper exits and they are reparented to launchd.
    table = process_table()
    owned = {process.pid}
    while True:
        children = {pid for pid, (parent, _) in table.items() if parent in owned}
        if children <= owned: break
        owned |= children
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGKILL):
        try: os.killpg(process.pid, sig)
        except ProcessLookupError: pass
        # Let wrappers clean up first; forcibly cover detached survivors too.
        if sig == signal.SIGKILL:
            for pid in owned:
                try: os.kill(pid, sig)
                except ProcessLookupError: pass
        deadline = time.monotonic() + 5
        while True:
            process.poll()  # Reap our direct child as soon as possible.
            table = process_table()
            alive = {pid for pid in owned if pid in table and not table[pid][1].startswith('Z')}
            if not alive:
                process.wait()
                return
            if sig != signal.SIGKILL and time.monotonic() >= deadline: break
            # This is a cancellation deadline, never a test settling delay.
            time.sleep(0.05)


def inherited_slot(prefix, root):
    slot = os.environ.get(f'{prefix}_HEAVY_SLOT')
    if (slot in ('1', '2', '3') and os.environ.get(f'{prefix}_HEAVY_LOCK_HELD') == '1'
            and Path(os.environ.get(f'{prefix}_HEAVY_LOCK_ROOT') or Path.home()) == root):
        return slot
    return None


def acquire_gui_slot(stack, root):
    # Like the host's lockf -k allocator, retain the slot inode. GUI has read access only.
    slots = {}
    for number in ('1', '2', '3'):
        path = root/f'.big-heavy.slot.{number}'
        try:
            slots[number] = stack.enter_context(path.open('rb'))
        except (FileNotFoundError, PermissionError) as error:
            print(f'Unavailable GUI fleet slot: {error}', file=sys.stderr, flush=True)
    if not slots:
        raise RuntimeError(f'No readable GUI fleet slots under {root}')
    announced = False
    while True:
        for number, handle in slots.items():
            try:
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                continue
            if not os.path.samestat(os.fstat(handle.fileno()), os.stat(handle.name)):
                raise RuntimeError(f'GUI fleet slot replaced during admission: {handle.name}')
            return number
        if not announced:
            print(f'Waiting for GUI fleet slot under {root}', flush=True)
            announced = True
        time.sleep(1)  # Poll all three under the same SIGALRM deadline as the shared lock.


def run(command):
    if os.environ.get('RUNNER_ENVIRONMENT') != 'self-hosted':
        os.execvp(command[0], command)
    # The GUI account shares the fleet host with /Users/m1's iOS/headless
    # runners. Use their inode too, matching gui-runner/xcodebuild's root.
    root = Path(os.environ.get('ZIRMETO_HEAVY_LOCK_ROOT',
                               '/Users/m1' if Path('/Users/m1').is_dir() else str(Path.home())))
    gui = os.environ.get('ZIRMETO_CI_GUI_SLOT') == '1'
    # A renamed heavy-run can use the same marker for a numbered slot alone.
    slot = inherited_slot('ZIRMETO', root) if gui else None
    if os.environ.get('ZIRMETO_HEAVY_LOCK_HELD') == '1' and not slot:
        os.execvp(command[0], command)
    if gui and not slot:
        slot = inherited_slot('CASSINI', root)
    lock = Path(os.environ.get('ZIRMETO_HEAVY_LOCK', str(root/'.zirmeto-heavy.lock')))
    process = None

    timeout_seconds = int(os.environ.get('ZIRMETO_CI_LOCK_SECONDS', str(DEFAULT_LOCK_SECONDS)))

    run_seconds = int(os.environ.get('ZIRMETO_CI_RUN_SECONDS', '0')) or None

    def interrupted(signum, _frame):
        raise SystemExit(128 + signum)

    def timed_out(_signum, _frame):
        if gui and not slot:
            raise TimeoutError(f'Timed out waiting for GUI fleet slot under {root} after {timeout_seconds}s')
        holder = read_holder(lock)
        detail = f' (held by: {holder})' if holder else ''
        raise TimeoutError(
            f'Timed out waiting for host heavy lock: {lock} after {timeout_seconds}s{detail}'
        )

    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, interrupted)
    try:
        handle = lock.open('a+')
    except PermissionError:
        # flock permits exclusive locks on a read-only descriptor. A standard
        # GUI account can coordinate on the owner's 0644 file without changing it.
        handle = lock.open('r')
    with ExitStack() as stack, handle:
        signal.signal(signal.SIGALRM, timed_out)
        signal.alarm(timeout_seconds)
        try:
            # The iOS simulator gate owns a fleet slot before waiting for this flock.
            if gui and not slot:
                slot = acquire_gui_slot(stack, root)
            holder = read_holder(lock)
            detail = f' (held by: {holder})' if holder else ''
            print(f'Waiting for shared iOS/Mac host lock: {lock}{detail}', flush=True)
            wait_started = time.monotonic()
            fcntl.flock(handle, fcntl.LOCK_EX)
        finally:
            signal.alarm(0)
        waited = int(time.monotonic() - wait_started)
        if waited >= 2:
            print(
                f'Acquired shared iOS/Mac host lock after {waited // 60} min {waited % 60} s: {lock}',
                file=sys.stderr,
                flush=True,
            )
        try:
            if handle.writable():
                handle.seek(0); handle.truncate()
                job = os.environ.get('GITHUB_JOB', 'job')
                run_id = os.environ.get('GITHUB_RUN_ID', 'local')
                handle.write(f'zirmeto-mac CI {job} run {run_id} (pid {os.getpid()})\n')
                handle.flush()
            child_env = dict(os.environ, ZIRMETO_HEAVY_LOCK_HELD='1')
            if gui:
                child_env.pop('ZIRMETO_CI_GUI_SLOT')
                # The installed GUI wrapper expects the legacy allocator's slot marker.
                child_env.update(CASSINI_HEAVY_LOCK_HELD='1', CASSINI_HEAVY_SLOT=slot,
                                 CASSINI_HEAVY_LOCK_ROOT=str(root))
            process = subprocess.Popen(command, start_new_session=True, env=child_env)
            try:
                status = process.wait(timeout=run_seconds)
            except subprocess.TimeoutExpired:
                print(f'Command timed out after {run_seconds}s holding the host lock',
                      file=sys.stderr, flush=True)
                return 124  # The cancellation path below reaps children before unlocking.
            return status if status >= 0 else 128 - status
        finally:
            # Cancellation must not free the lock while an owned compiler/test
            # child is still running, or kill another runner's processes.
            if process is not None and process.returncode is None:
                for sig in (signal.SIGINT, signal.SIGTERM):
                    signal.signal(sig, signal.SIG_IGN)
                stop_owned(process)
            if handle.writable():
                handle.seek(0); handle.truncate()


if __name__ == '__main__':
    if len(sys.argv) < 2:
        sys.exit('usage: ci-heavy.py command [args...]')
    sys.exit(run(sys.argv[1:]))
