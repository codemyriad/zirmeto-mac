#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
staging="$DERIVED_FILE_DIR/Cohere"
if [ -n "${ZIRMETO_CI_ASSETS:-}" ]; then
    "${ZIRMETO_PYTHON:-python3}" "$SRCROOT/scripts/ci-products.py" stage-assets Cohere "$staging"
else
    "${ZIRMETO_PYTHON:-python3}" "$SRCROOT/scripts/fetch-cohere-runtime.py" --output "$staging"
fi
resources="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/Cohere"
frameworks="$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH"
worker="$TARGET_BUILD_DIR/$EXECUTABLE_FOLDER_PATH/zirmeto-cohere-worker"
mkdir -p "$resources" "$frameworks"
for name in pins.json model-manifest.json Transcribe-LICENSE; do cp "$staging/$name" "$resources/$name"; done
if [ -f "$staging/Transcribe-ThirdPartyNotices.md" ]; then cp "$staging/Transcribe-ThirdPartyNotices.md" "$resources/Transcribe-ThirdPartyNotices.md"; fi
cp "$staging/libtranscribe.dylib" "$frameworks/libtranscribe.dylib"
cp "$BUILT_PRODUCTS_DIR/zirmeto-cohere-worker" "$worker"
if [ "${CODE_SIGNING_ALLOWED:-NO}" = YES ]; then
    identity="${EXPANDED_CODE_SIGN_IDENTITY:--}"; if [ -z "$identity" ]; then identity=-; fi
    options=(--options runtime --timestamp)
    if [ "$identity" = - ]; then options=(--options 0 --timestamp=none); fi
    codesign --force --sign "$identity" "${options[@]}" "$frameworks/libtranscribe.dylib"
    codesign --force --sign "$identity" "${options[@]}" -i "$PRODUCT_BUNDLE_IDENTIFIER.cohere-worker" --entitlements "$SRCROOT/Whistle/worker.entitlements" "$worker"
fi
"${ZIRMETO_PYTHON:-python3}" - "$resources" "$worker" "$frameworks" <<'PY'
import hashlib, json, sys
from pathlib import Path
resources, worker, frameworks = map(Path, sys.argv[1:])
files = [worker, frameworks / 'libtranscribe.dylib']
(resources / 'bundle-sha256.json').write_text(json.dumps({p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in files}, indent=2) + '\n')
PY
