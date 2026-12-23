#!/usr/bin/env python3
"""Inspect a signed build without launching it or loading the engine.

D-1662 / D-1666: Verifies shared Silero VAD + ONNX Runtime are bundled and signed,
while retired Whistle artifacts and Cohere model weights are absent from Zirmeto.app.
"""
import hashlib
import json
from pathlib import Path
import subprocess
import sys

app = Path(sys.argv[1])
resources = app / 'Contents/Resources/Whistle'
for forbidden in [
    resources / 'whistle.cact',
    resources / 'libneedle3.dylib',
    app / 'Contents/Frameworks/libneedle3.dylib',
    app / 'Contents/MacOS/zirmeto-whistle-worker',
    app / 'Contents/Resources/zirmeto-whistle-worker',
    app / 'Contents/Resources/zirmeto-browser-host',
]:
    assert not forbidden.exists(), 'Retired/obsolete artifact present in app bundle: ' + str(forbidden)

bundled_ggufs = list(app.rglob('*.gguf'))
assert not bundled_ggufs, 'Speech model weights must not be bundled in app: ' + str(bundled_ggufs)

shipped = json.loads((resources / 'bundle-sha256.json').read_text())
vadlibrary = app / 'Contents/Frameworks/libonnxruntime.1.23.2.dylib'
for path in [resources / 'silero_vad.onnx', vadlibrary]:
    assert hashlib.sha256(path.read_bytes()).hexdigest() == shipped[path.name], path.name
assert shipped['silero_vad.onnx'] == 'f6f4407b41e05e277e7f5cfd9b9ae957b1dfe763c6076a934734c0b448e09b31'
for name in ['Silero-LICENSE', 'ONNXRuntime-LICENSE', 'ONNXRuntime-ThirdPartyNotices.txt']:
    assert (resources / name).is_file(), name
assert set(subprocess.check_output(['xcrun', 'lipo', '-archs', str(vadlibrary)], text=True).split()) == {'arm64', 'x86_64'}
subprocess.run(['codesign', '--verify', '--deep', '--strict', str(app)], check=True)
print('Shared VAD bundle verified; retired Whistle artifacts and bundled GGUF weights absent')
