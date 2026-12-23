#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Run both CI product steps with a single admission decision per batch."""
import json
import os
from pathlib import Path
import stat
import sys

PRODUCTS = ('swiftpm', 'assets', 'parakeet', 'runtime', 'debug', 'release')


def small_downloads(requested):
    """Only these job-local engines have a measured, small restore and no compile path."""
    if not requested or not set(requested) <= {'assets', 'runtime'}:
        return False
    directory = Path('build/ci-products')
    try:
        for kind in requested:
            for suffix, limit in [('.tar.gz', 64 * 1024**2), ('.json', 64 * 1024)]:
                info = (directory/(kind+suffix)).lstat()
                if not stat.S_ISREG(info.st_mode) or info.st_size > limit:
                    return False
        return True
    except OSError:
        return False  # Let the normal locked verifier classify incomplete transfers.


def main(stage, script):
    flags = json.loads(os.environ['RESTORE_INPUTS'])
    if set(flags) != set(PRODUCTS) or any(value not in ('true', 'false') for value in flags.values()):
        raise ValueError('Unexpected CI product inputs')
    requested = [kind for kind in PRODUCTS if flags[kind] == 'true']
    batch = os.environ['RETRY'].split() if stage == 'retry' else requested
    if stage not in ('verify', 'retry') or not set(batch) <= set(requested) or len(set(batch)) != len(batch):
        raise ValueError('Unexpected CI product batch')
    shell = ['/bin/bash', '--noprofile', '--norc', '-eo', 'pipefail', script]
    # The kit job checks for incomplete downloads here so the action can
    # retry them. It restores both products inside the locked test step.
    if os.environ.get('ZIRMETO_DEFER_KIT_RESTORE') == '1':
        if requested != ['swiftpm', 'assets']:
            raise ValueError('Deferred restore requires the kit products')
        os.execv(shell[0], shell + ['verify-download', *batch])
    # A retry of just one file in a mixed batch still uses the original heavy admission.
    if small_downloads(requested):
        os.execv(shell[0], shell + ['unpack-small', *batch])
    wrapper = str(Path(__file__).with_name('ci-heavy.py'))
    os.execv(sys.executable, [sys.executable, wrapper, *shell, 'restore', *batch])


if __name__ == '__main__':
    main(*sys.argv[1:])
