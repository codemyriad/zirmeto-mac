#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Run the real app's meeting-page turn preparation proof (#118) over its bundled fixture."""
import argparse
import base64
import json
import os
from pathlib import Path
import platform
import subprocess

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('app',type=Path)
parser.add_argument('--output',type=Path,required=True)
args = parser.parse_args()
hosted = os.environ.get('GITHUB_ACTIONS') == 'true' and os.environ.get('RUNNER_ENVIRONMENT') == 'github-hosted'
assert hosted or os.environ.get('ZIRMETO_LOCAL_WORKFLOW_TESTS') == '1', 'Explicit workflow opt-in required'
app = args.app.resolve()
result = subprocess.run([str(app/'Contents/MacOS/Zirmeto'),'--meeting-preparation-self-test','-ZirmetoScreenshot','library',
                         '-ZirmetoFixture',str(app/'Contents/Resources/Fixtures/Library/main'),
                         '-ZirmetoNow','2026-10-27T13:18:00Z','-ApplePersistenceIgnoreState','YES'],
                        env=dict(os.environ,ZIRMETO_HOSTED_SCREENSHOTS='1'),capture_output=True,text=True,timeout=45)
args.output.parent.mkdir(parents=True,exist_ok=True)
stderr = result.stderr
if os.environ.get('ZIRMETO_TRANSCRIPT_RENDER'):
    for line in stderr.splitlines():
        if line.startswith('ZIRMETO_TRANSCRIPT_PNG:'):
            Path(os.environ['ZIRMETO_TRANSCRIPT_RENDER']).write_bytes(base64.b64decode(line.split(':',1)[1],validate=True))
    stderr = '\n'.join(line for line in stderr.splitlines() if not line.startswith('ZIRMETO_TRANSCRIPT_PNG:'))
args.output.with_suffix('.stderr.txt').write_text(stderr)
assert result.returncode == 0,(result.returncode,result.stdout,stderr)
report = json.loads(result.stdout)
assert all(report[name] is True for name in ('activeKeepsTranscriptPresentation','queuedPreparesTranscriptPresentation','runningUpdatesTranscriptPresentation','preparedOffMain','mainActorProgressed','outageCancelled','recoveryDelivered','readoutDeliveredWithTurns',
    'nativeTrackMatchesThumbTravel','nativeTrackUsesZirmetoAccent','nativePointerClampsToTrack','nativePointerPreservesThumbGrabOffset','nativePointerSnapAndDragReadout','nativeDragReadoutClears',
    'nativeMouseDownSnapsNearTurn','nativeDisabledPointerIsIgnored',
    'nativeMouseDownPreservesOffCenterGrab','nativeStationaryThumbDoesNotSnap','nativeVerticalThumbMovementDoesNotSeek','nativeZeroWidthThumbDoesNotSeek','nativeThumbGrabPreservesExactValues','nativePointerKeepsTranscriptFocus','nativeMouseUpDoesNotRepeatSeek',
    'nativeMouseDragUsesWindowCoordinates','nativeMouseDownClampsBothEnds','nativeMouseDragStopsWhenDisabled','nativeMouseDragStopsWhenDetached',
    'nativeAccessibilitySeekDoesNotSnap','nativeAccessibilityTenSecondStep','nativeStopClearsSnap',
    'mergeWhilePreparedResolvesReadoutAndHeaders','mergeWhilePreparedResolvesBar','mergedSpeakerRowStopsCachedListening',
    'suspendedMergeResolvesReadoutAndHeaders','unlistedSpeechIsNotSilence','mergedPreparationRecovers',
    'findSelectionInvalidatesNativeCache','findAppearanceInvalidatesNativeCache','asideHasExactListeningTint','asideNativeListenButton','asideButtonAccessibility','asideButtonGeometry','speakerModalBlocksLibraryUndo','speakerMergeHasNativeKeyboardFocus','speakerNativeFocusCycle','speakerNativeFocusSkipsDisabled','speakerEnrollmentNativeFocusCycle','disabledEnvironmentBlocksInlineListen','enabledEnvironmentRestoresInlineListen','unchangedRowDoesNotRestyle',
    'clockKeepsSelectionAndInlineButton','bodyUsesEightPercentAndClearsAside','focusedTranscriptShiftReturnPlays',
    'asideActionSelectsOwnRunAndHost','explicitReplayResumesTranscriptFollow',
    'inlineButtonFocusableWithoutFullKeyboardAccess','tabSkipsSelectableTranscript',
    'pointerFocusedTranscriptTabAdvances','pointerFocusedTranscriptBacktabAdvances',
    'inlineFocusInvalidatesRing','inlineBlurInvalidatesRing','inlineReturnSpaceKeypadActivate',
    'inlineShiftReturnKeypadPlayAndKeepFocus','disabledInlineButtonCannotFocusOrActivate','focusedInlineSpacePrecedesPlayer',

    'inlineButtonSpaceInvokesListen','disabledInlineButtonDoesNotConsumeSpace','inlineButtonShiftReturnPlaysHost',
    'focusedButtonPrecedesBarePlayback','disabledButtonNotPressedByMediaRouter',
    'titleAlignmentMacOS15KeepsInset44','titleAlignmentMacOS27AlignsFrom206To280','titleAlignmentAncestorShiftRealigns',
    'titleAlignmentWideLeadingControlsClampToZero','titleAlignmentPassThroughHitTesting','titleAlignmentRejectsStaleAndInvalidProposals',
    'speakerRowReadOnlyKeepsPrimaryInk','speakerRowCaptionUsesFullRowWidth',
    'brandTokensSynced','brandTokensRejectsDrift',
    'findDoesNotFocusOnInitialMount','findConsumesFocusOnce','findHandlesLaterFocusRequest',
    'findPreviewCompletesMatchingQuery','findPreviewCompletesNonmatchingQuery',
    'meetingCardRestLightIsWhite','meetingCardRestDarkIsGlass','meetingCardHoverDarkLifts','meetingCardSelectedActiveUsesAccentTint','meetingCardSelectedInactiveKeepsRestFill','meetingCardPressedDeepensAccentTint',
    'scrollEdgeWindowSuppressesTitlebarHairline','scrollEdgeLegacyFallbackHasNoHeaderHairline',
    'sessionPreparedOffMain','sessionMainActorProgressed','sessionSwitchCancelled',
    'sessionCachedSwitchSkipsPreparation','sessionSpeakerSlotsMatchFirstSpeech')),report
native_scroll_keys = ('scrollEdgeNativeUnifiedToolbarChrome','scrollEdgeNativeSoftPocketsAndHitTesting')
mac_ver = platform.mac_ver()[0]
mac_major = int(mac_ver.split('.')[0]) if mac_ver and mac_ver.split('.')[0].isdigit() else 0
native_available = report.get('scrollEdgeNativeMacOS26Available')
assert isinstance(native_available, bool), report
if mac_major < 26:
    assert native_available is False, report
if native_available:
    assert all(report.get(name) is True for name in native_scroll_keys), report
else:
    assert all(report.get(name) == 'skipped' for name in native_scroll_keys), report
assert report['audioDevicesOpened'] is False
args.output.write_text(json.dumps(report,indent=2)+'\n')
if report['scrollEdgeNativeUnifiedToolbarChrome'] == 'skipped':
    print('SKIP native macOS 26 unified toolbar and soft scroll-edge coverage (unavailable on this SDK/OS)')
print('PASS production meeting preparation/readout, native scrubber snapping, drag readout and VoiceOver seeks')
