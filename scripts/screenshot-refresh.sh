#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Regenerate all committed docs/screenshots/*.png in place (D-1138 / D-1241).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

PYTHON="${ZIRMETO_PYTHON:-python3}"
SHOTS_DIR="${ZIRMETO_SCREENSHOT_OUT_DIR:-$ROOT/docs/screenshots}"
RENDERER="${ZIRMETO_SCREENSHOT_RENDERER:-$ROOT/scripts/render-local-ux.py}"
APP_PATH="${ZIRMETO_SCREENSHOT_APP:-}"
DERIVED_DATA="${ZIRMETO_SCREENSHOT_DERIVED_DATA:-$ROOT/build/screenshot-refresh}"

# Keep this list in sync with the committed screenshots under docs/screenshots/.
BOARDS=(
  export
  first-run
  library
  meeting
  received
  recording
  search
)

if [[ -z "$APP_PATH" ]]; then
  "$PYTHON" "$ROOT/Tests/ZirmetoLibraryTests/LibraryVectors/make.py" "$ROOT/UITests/Fixtures/Library"
  "$PYTHON" - "$ROOT/UITests/Fixtures/Library" <<'PY'
from pathlib import Path
import shutil
import sys

fixtures = Path(sys.argv[1])
for case in fixtures.iterdir():
    if case.name not in ("main", "empty", "first-record", "received-only"):
        shutil.rmtree(case)
PY
  xcodegen generate
  xcodebuild build \
    -project "$ROOT/Zirmeto.xcodeproj" \
    -scheme Zirmeto \
    -configuration Debug \
    -destination 'platform=macOS' \
    -derivedDataPath "$DERIVED_DATA" \
    ARCHS="$(uname -m)" ONLY_ACTIVE_ARCH=YES \
    CODE_SIGN_IDENTITY=- CODE_SIGNING_ALLOWED=YES \
    ZIRMETO_APP_HARDENED_RUNTIME=NO
  APP_PATH="$DERIVED_DATA/Build/Products/Debug/Zirmeto.app"
fi

if [[ ! -d "$APP_PATH" ]]; then
  echo "Zirmeto.app not found at: $APP_PATH" >&2
  exit 1
fi

STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/zirmeto-screenshot-refresh.XXXXXX")"
trap 'rm -rf "$STAGE_DIR"' EXIT

for board in "${BOARDS[@]}"; do
  render_args=("$RENDERER" "$APP_PATH" "$board" --output "$STAGE_DIR/$board.png")
  if [[ "${ZIRMETO_SCREENSHOT_DIRECT:-0}" == "1" ]]; then
    render_args+=(--direct)
  fi
  ZIRMETO_LOCAL_WORKFLOW_TESTS=1 "$PYTHON" "${render_args[@]}"
  if [[ ! -s "$STAGE_DIR/$board.png" ]]; then
    echo "Rendered screenshot missing or empty for board: $board" >&2
    exit 1
  fi
done

"$PYTHON" - "$STAGE_DIR" "$SHOTS_DIR" <<'PY'
from pathlib import Path
import shutil
import sys

stage = Path(sys.argv[1])
target = Path(sys.argv[2])
target.mkdir(parents=True, exist_ok=True)
expected = {entry.name for entry in stage.iterdir() if entry.is_file()}
if not expected:
    raise SystemExit("No staged screenshots to install")
for entry in list(target.iterdir()):
    if entry.name not in expected:
        if entry.is_dir() and not entry.is_symlink():
            shutil.rmtree(entry)
        else:
            entry.unlink()
for src in sorted(stage.iterdir()):
    if src.is_file():
        shutil.copyfile(src, target / src.name)
PY
