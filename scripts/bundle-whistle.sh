#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
# Xcode build step. Bundles the shared Silero VAD model and ONNX Runtime CPU
# library used by Cohere and Parakeet workers. Whistle itself is retired
# (D-1662 / D-1666) and no speech weights are bundled in the app.
staging="$DERIVED_FILE_DIR/Whistle"
if [ -n "${ZIRMETO_CI_ASSETS:-}" ]; then
    "${ZIRMETO_PYTHON:-python3}" "$SRCROOT/scripts/ci-products.py" stage-assets Whistle "$staging"
else
    "${ZIRMETO_PYTHON:-python3}" "$SRCROOT/scripts/fetch-vad.py" --output "$staging"
fi
destination="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/Whistle"
frameworks="$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH"
mkdir -p "$destination" "$frameworks"
for resource in silero_vad.onnx Silero-LICENSE ONNXRuntime-LICENSE ONNXRuntime-ThirdPartyNotices.txt; do
    cp "$staging/$resource" "$destination/$resource"
done
vadlibrary="$frameworks/libonnxruntime.1.23.2.dylib"
cp "$staging/libonnxruntime.1.23.2.dylib" "$vadlibrary"
# Remove obsolete Whistle-only files from incremental builds.
rm -f "$destination/whistle.cact" "$destination/LICENSE" "$destination/NOTICE" "$destination/pins.json"
rm -f "$destination/libneedle3.dylib" "$destination/unsigned-sha256.json"
rm -f "$frameworks/libneedle3.dylib"
rm -f "$TARGET_BUILD_DIR/$EXECUTABLE_FOLDER_PATH/zirmeto-whistle-worker"
rm -f "${destination%/Whistle}/zirmeto-whistle-worker" "${destination%/Whistle}/zirmeto-browser-host"
if [ "${CONFIGURATION:-}" = Debug ]; then
    cp "$SRCROOT/Tests/ZirmetoWhistleTests/Fixtures/jfk.wav" "$destination/jfk.wav"
    cp "$SRCROOT/Tests/ZirmetoWhistleTests/Fixtures/jfk.txt" "$destination/jfk.txt"
fi
if [ "${CODE_SIGNING_ALLOWED:-NO}" = YES ]; then
    identity="${EXPANDED_CODE_SIGN_IDENTITY:--}"
    if [ -z "$identity" ]; then identity=-; fi
    timestamp=(--timestamp)
    options=(--options runtime)
    # Ad-hoc signatures have no Team ID. Runtime library validation rejects
    # loading the bundled ad-hoc engine on current macOS; match Xcode's own
    # ad-hoc behavior. Real identities retain runtime and same-team validation.
    if [ "$identity" = - ]; then timestamp=(--timestamp=none); options=(--options 0); fi
    codesign --force --sign "$identity" "${options[@]}" "${timestamp[@]}" "$vadlibrary"
fi
# Record what is actually shipped, including signatures, separately from source pins.
"${ZIRMETO_PYTHON:-python3}" - "$destination" "$vadlibrary" <<'PY'
import hashlib, json, sys
from pathlib import Path
folder, vadlibrary = map(Path, sys.argv[1:])
def sha(path):
    value = hashlib.sha256()
    with path.open('rb') as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            value.update(block)
    return value.hexdigest()
(folder / 'bundle-sha256.json').write_text(json.dumps({p.name: sha(p) for p in [vadlibrary, folder / 'silero_vad.onnx']}, indent=2) + '\n')
PY
