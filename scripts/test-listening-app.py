#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Run the real app's listening announcements and keyboard recovery proof (D70) over its bundled fixture."""
import argparse
import json
import os
from pathlib import Path
import subprocess

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('app',type=Path)
parser.add_argument('--output',type=Path,required=True)
args = parser.parse_args()
hosted = os.environ.get('GITHUB_ACTIONS') == 'true' and os.environ.get('RUNNER_ENVIRONMENT') == 'github-hosted'
assert hosted or os.environ.get('ZIRMETO_LOCAL_WORKFLOW_TESTS') == '1', 'Explicit workflow opt-in required'
app = args.app.resolve()
result = subprocess.run([str(app/'Contents/MacOS/Zirmeto'),'--listening-self-test','-ZirmetoScreenshot','library',
                         '-ZirmetoFixture',str(app/'Contents/Resources/Fixtures/Library/main'),
                         '-AppleLanguages','(en-GB)','-AppleLocale','en_GB','-ZirmetoNow','2026-10-27T13:18:00Z','-ApplePersistenceIgnoreState','YES'],
                        env=dict(os.environ,ZIRMETO_HOSTED_SCREENSHOTS='1'),capture_output=True,text=True,timeout=45)
args.output.parent.mkdir(parents=True,exist_ok=True)
args.output.with_suffix('.stderr.txt').write_text(result.stderr)
assert result.returncode == 0,(result.returncode,result.stdout,result.stderr)
report = json.loads(result.stdout)
assert report and all(value is True for value in report.values()),report
args.output.write_text(json.dumps(report,indent=2)+'\n')
print('PASS listening speaker/turn announcements with editor focus and keyboard recovery after sheet/editing')
