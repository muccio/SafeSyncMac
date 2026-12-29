#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRATCH_DIR="/Users/mariosalvucci/DevLocal/SafeSyncMac-build"
OUT_DIR="/Users/mariosalvucci/DevLocal/SafeSyncMac-dist"
APP_BUNDLE="$OUT_DIR/SafeSyncMac.app"
AUTOTEST_BIN="$OUT_DIR/SafeSyncMac-AutoTest.app/Contents/MacOS/SafeSyncMac-AutoTest"

cd "$REPO_DIR"

echo "=================================================================="
echo "  SafeSyncMac — Full Automated Build & E2E Verification Pipeline"
echo "=================================================================="

# 1. Build all 3 self-contained Universal apps (including bundled Universal rclone)
echo "==> Step 1/3: Building self-contained apps..."
"$REPO_DIR/scripts/build_app.sh" --keep-scratch

# 2. Run ALL 12 Swift tests (including Test 12: real rclone local-backend integration using bundled Universal rclone!)
echo "==> Step 2/3: Running swift test (12 tests including live bundled rclone E2E)..."
export CLANG_MODULE_CACHE_PATH="$SCRATCH_DIR/module-cache"
export TMPDIR="$SCRATCH_DIR/tmp"
export SAFESYNC_RCLONE_BIN="$APP_BUNDLE/Contents/Resources/bin/rclone"
swift test --scratch-path "$SCRATCH_DIR"

# Delete scratch directory immediately after tests pass
rm -rf "$SCRATCH_DIR"

# 3. Run SafeSyncMac-AutoTest.app in headless mode + repo hygiene audit
echo "==> Step 3/3: Running SafeSyncMac-AutoTest.app --headless & hygiene audit..."
"$AUTOTEST_BIN" --headless

for forbidden in ".build" "dist" ".swiftpm"; do
    if [[ -e "$REPO_DIR/$forbidden" ]]; then
        echo "ERROR: Forbidden build artifact found in repo: $REPO_DIR/$forbidden" >&2
        exit 1
    fi
done
if [[ -e "$SCRATCH_DIR" ]]; then
    echo "ERROR: Scratch directory still exists: $SCRATCH_DIR" >&2
    exit 1
fi

echo "==> ALL AUTOMATED TESTS PASSED & REPO/SCRATCH CLEAN!"
