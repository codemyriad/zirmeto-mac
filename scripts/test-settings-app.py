#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Exercise Settings and relocation through the real app with private RAM fixtures."""
import argparse,json,os,plistlib,shutil,subprocess,uuid
from pathlib import Path
parser=argparse.ArgumentParser(description=__doc__)
parser.add_argument('app',type=Path);parser.add_argument('--output',type=Path,required=True)
args=parser.parse_args()
hosted=os.environ.get('GITHUB_ACTIONS')=='true' and os.environ.get('RUNNER_ENVIRONMENT')=='github-hosted'
assert hosted or os.environ.get('ZIRMETO_LOCAL_WORKFLOW_TESTS')=='1','Explicit workflow opt-in required'
# Direct probes must not inherit XCTest's extra filesystem grants.
signed=subprocess.run(['codesign','-d','--entitlements',':-',str(args.app.resolve())],capture_output=True,check=True)
expected=plistlib.loads((Path(__file__).resolve().parent.parent/'Zirmeto/Zirmeto.entitlements').read_bytes())
assert plistlib.loads(signed.stdout)==expected,'Re-sign with Zirmeto/Zirmeto.entitlements before running this sandbox proof'
key=str(uuid.uuid4())
command=[str(args.app.resolve()/'Contents/MacOS/Zirmeto'),'--settings-self-test','--fixture-library-recording',
         '-ZirmetoCaptureID',key,'-ZirmetoSettingsID',key,'-ZirmetoTranscriptionFixture','YES','-ZirmetoSlowTranscription','YES',
         '-ZirmetoDiskFree',str(20<<30),'-ZirmetoDiskTotal',str(100<<30),'-ApplePersistenceIgnoreState','YES']
r=subprocess.run(command,env=dict(os.environ,ZIRMETO_HOSTED_SCREENSHOTS='1'),capture_output=True,text=True,timeout=60)
args.output.parent.mkdir(parents=True,exist_ok=True);args.output.with_suffix('.stderr.txt').write_text(r.stderr)
assert r.returncode==0,(r.returncode,r.stdout,r.stderr)
report=json.loads(r.stdout)
for name in ['updateDefersRecordingSavingScanningTranscription','updateDismissesInstallUIAndShowsFooter','updateContinuationRunsOnce','quitNeverRelaunchesPendingUpdate','conditionalDownloadedNotices','aboutNoticesReachable','firstCaptureCreatesLibrary','settingsPreferences','realShortcutReplacement','shortcutConflictRetainsOld','closedMeetingMovedAtomically',
             'partialFailureRetainsOriginal','liveFolderDeferred','pendingMovesPersisted','activeInferencePathPreserved','queuedMetadataMovedAfterPreparation','importIntentResumesAfterMove','retainedSelectionUsesFolder','searchReindexed','hostReadsLocation','producerBytesPreserved']:
    assert report[name] is True,(name,report)
test_capture = [x for x in command]
test_capture[test_capture.index('--settings-self-test')] = '--test-recording-self-test'
capture = subprocess.run(test_capture,env=dict(os.environ,ZIRMETO_HOSTED_SCREENSHOTS='1'),capture_output=True,text=True,timeout=60)
assert capture.returncode == 0,(capture.returncode,capture.stdout,capture.stderr)
capture_report = json.loads(capture.stdout)
assert all(capture_report.get(key) is True for key in ('nativeTestStreams','temporaryCleanup','latePermissionCancelled','queuedInputLateOpen','queuedInputOpenRefusal','captureAdmissionAfterCleanup','updatesLast')),capture_report
args.output.with_name('test-recording.json').write_text(json.dumps(capture_report,indent=2)+'\n')
preferences = [x for x in command]
preferences[preferences.index('--settings-self-test')] = '--voice-preferences-self-test'
proof = subprocess.run(preferences,env=dict(os.environ,ZIRMETO_HOSTED_SCREENSHOTS='1'),capture_output=True,text=True,timeout=60)
assert proof.returncode == 0,(proof.returncode,proof.stdout,proof.stderr)
preference_report = json.loads(proof.stdout)
assert all(preference_report.get(key) is True for key in ('noSecondOptIn','defaultEnabled','optOutPersists','enablePersists','existingVoicesPreserved','missingPreparationPreserved')),preference_report
args.output.with_name('voice-preferences.json').write_text(json.dumps(preference_report,indent=2)+'\n')
resume=[x for x in command]
resume[resume.index('--settings-self-test')]='--settings-resume-moves-self-test'
resume[resume.index('-ZirmetoTranscriptionFixture')+1]='NO'
continued=subprocess.run(resume,env=dict(os.environ,ZIRMETO_HOSTED_SCREENSHOTS='1'),capture_output=True,text=True,timeout=60)
args.output.with_suffix('.resume-stderr.txt').write_text(continued.stderr)
def diagnose():
    """D66 mac-P0-3: the resume cleanup fails now and then with EPERM on the destination. On a
    failure, record what holds it: its remaining entries with flags, ACLs and attributes, any
    sandbox denial around it, and the processes with files open under it. Only their pid, ppid
    and executable name are recorded, never their arguments (the artifact is not masked)."""
    tmp=Path.home()/'Library/Containers/io.codemyriad.zirmeto/Data/tmp'
    targets=sorted(str(p) for p in tmp.glob('ZirmetoSettingsDestination-'+key.upper())) or sorted(str(p) for p in tmp.glob('ZirmetoSettingsDestination-*'))
    def run(command):
        try: r=subprocess.run(command,capture_output=True,text=True,timeout=60); return f'$ {" ".join(command)}\n{r.stdout}{r.stderr}'
        except Exception as error: return f'$ {" ".join(command)}\n{error}'
    parts=[run(['ls','-laeO@R',*targets]) if targets else 'no destination left',
           run(['log','show','--last','5m','--style','compact','--predicate','eventMessage CONTAINS[c] "deny" AND (eventMessage CONTAINS "ZirmetoSettings" OR eventMessage CONTAINS "Zirmeto")'])]
    for target in targets:
        # Processes with files open under the destination (lsof names the command, never its
        # arguments), then only their pid, ppid and executable name.
        try: pids=sorted(set(subprocess.run(['lsof','-t','+D',target],capture_output=True,text=True,timeout=60).stdout.split()))
        except Exception as error: pids=[]; parts.append(f'lsof failed: {error}')
        parts.append(run(['lsof','+D',target]))
        parts.append(run(['ps','-o','pid=,ppid=,ucomm=','-p',','.join(pids)]) if pids else f'no process has files open under {target}')
    text='\n\n'.join(parts); args.output.with_suffix('.resume-diagnostics.txt').write_text(text); return text
if continued.returncode!=0 and 'Move resume proof failed' in continued.stderr:
    print(diagnose())
assert continued.returncode==0,(continued.returncode,continued.stdout,continued.stderr)
resumed=json.loads(continued.stdout)
assert resumed['liveFolderMovedAfterStop'] is True and resumed['pendingMovesResumedAfterRelaunch'] is True and resumed['audioDevicesOpened'] is False
cleanup = [Path(value) for value in resumed.pop('cleanupPaths')]
expected_names = {'ZirmetoLibrary-'+key, 'ZirmetoSettingsDestination-'+str(uuid.UUID(key)).upper(), 'ZirmetoSettingsFixture-'+str(uuid.UUID(key)).upper()}
assert len(cleanup) == 3 and {path.name for path in cleanup} == expected_names
container_tmp = (Path.home()/'Library/Containers/io.codemyriad.zirmeto/Data/tmp').resolve()
for path in cleanup:
    assert path.is_absolute() and path.parent.resolve() == container_tmp and not path.is_symlink(), path
    assert path.stat().st_uid == os.getuid(), path
for path in cleanup:
    try: shutil.rmtree(path)
    except OSError:
        print(diagnose()); raise
report.update(resumed)
assert report['audioDevicesOpened'] is False
args.output.write_text(json.dumps(report,indent=2)+'\n')
print('PASS real Settings/shortcut, private per-meeting move, live/job deferral, persisted move resume and Search rebasing and app/host location')
