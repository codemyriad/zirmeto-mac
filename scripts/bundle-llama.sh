#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
staging="$DERIVED_FILE_DIR/Llama"
if [ -n "${ZIRMETO_CI_ASSETS:-}" ]; then
    "${ZIRMETO_PYTHON:-python3}" "$SRCROOT/scripts/ci-products.py" stage-assets Llama "$staging"
else
    "${ZIRMETO_PYTHON:-python3}" "$SRCROOT/scripts/fetch-llama-runtime.py" --output "$staging"
fi
resources="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/Llama"
binary="$TARGET_BUILD_DIR/$EXECUTABLE_FOLDER_PATH/llama-server"
mkdir -p "$resources" "$TARGET_BUILD_DIR/$EXECUTABLE_FOLDER_PATH"
for name in pins.json Llama-LICENSE; do cp "$staging/$name" "$resources/$name"; done
cp "$staging/llama-server" "$binary"
chmod 755 "$binary"
if [ "${CODE_SIGNING_ALLOWED:-NO}" = YES ]; then
    identity="${EXPANDED_CODE_SIGN_IDENTITY:--}"; if [ -z "$identity" ]; then identity=-; fi
    options=(--options runtime --timestamp)
    if [ "$identity" = - ]; then options=(--options 0 --timestamp=none); fi
    codesign --force --sign "$identity" "${options[@]}" -i "$PRODUCT_BUNDLE_IDENTIFIER.llama-server" --entitlements "$SRCROOT/Whistle/worker.entitlements" "$binary"
fi
"${ZIRMETO_PYTHON:-python3}" - "$resources" "$binary" <<'PY'
import hashlib, json, sys
from pathlib import Path
resources, binary = map(Path, sys.argv[1:])
(resources / 'bundle-sha256.json').write_text(json.dumps({binary.name: hashlib.sha256(binary.read_bytes()).hexdigest()}, indent=2) + '\n')
PY
