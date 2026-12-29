#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRATCH_DIR="/Users/mariosalvucci/DevLocal/SafeSyncMac-build"
OUT_DIR="/Users/mariosalvucci/DevLocal/SafeSyncMac-dist"
APP_BUNDLE="$OUT_DIR/SafeSyncMac.app"
APP_BIN="$APP_BUNDLE/Contents/MacOS/SafeSyncMac"
CI_SANDBOX="/Users/mariosalvucci/DevLocal/SafeSyncMac-ci-sandbox"

PASS_COUNT=0
FAIL_COUNT=0
SUMMARY_LINES=()

record_pass() {
    PASS_COUNT=$((PASS_COUNT + 1))
    SUMMARY_LINES+=("PASS | $1 | $2")
}

record_fail() {
    FAIL_COUNT=$((FAIL_COUNT + 1))
    SUMMARY_LINES+=("FAIL | $1 | $2")
}

print_summary() {
    echo ""
    echo "================ SafeSyncMac Verification Summary ================"
    printf "%-4s | %-30s | %s\n" "RES" "CHECK" "DETAILS"
    echo "-----+--------------------------------+---------------------------"
    for line in "${SUMMARY_LINES[@]}"; do
        echo "$line"
    done
    echo "=================================================================="
    echo "Total: $PASS_COUNT passed, $FAIL_COUNT failed"
}

run_ci() {
    mkdir -p "$SCRATCH_DIR/module-cache" "$SCRATCH_DIR/tmp"
    export CLANG_MODULE_CACHE_PATH="$SCRATCH_DIR/module-cache"
    export TMPDIR="$SCRATCH_DIR/tmp"

    cd "$REPO_DIR"

    echo "==> [1/6] Running swift test (out-of-tree scratch)..."
    if swift test --scratch-path "$SCRATCH_DIR"; then
        record_pass "swift test" "All unit & safety tests passed"
    else
        record_fail "swift test" "Unit tests failed"
    fi

    echo "==> [2/6] Building Universal Binary via scripts/build_app.sh..."
    if "$REPO_DIR/scripts/build_app.sh"; then
        record_pass "build_app.sh" "Built $APP_BUNDLE and cleaned scratch"
    else
        record_fail "build_app.sh" "App build failed"
    fi

    echo "==> [3/6] Verifying Universal Binary architectures..."
    if [[ -x "$APP_BIN" ]]; then
        LIPO_INFO="$(lipo -info "$APP_BIN")"
        if [[ "$LIPO_INFO" == *"arm64"* && "$LIPO_INFO" == *"x86_64"* ]]; then
            record_pass "lipo -info" "$LIPO_INFO"
        else
            record_fail "lipo -info" "Missing arch: $LIPO_INFO"
        fi
    else
        record_fail "lipo -info" "Missing executable at $APP_BIN"
    fi

    echo "==> [4/6] Verifying Info.plist UTI & NSServices..."
    PLIST="$APP_BUNDLE/Contents/Info.plist"
    if grep -q "com.safesyncmac.cloudstub" "$PLIST" && \
       grep -q "<string>copyCloudLink</string>" "$PLIST" && \
       grep -q "<string>openOnWeb</string>" "$PLIST" && \
       grep -q "<string>dehydrateToCloudOnly</string>" "$PLIST" && \
       grep -q "<string>hydrateNow</string>" "$PLIST"; then
        record_pass "Info.plist" "UTI com.safesyncmac.cloudstub + 4 NSServices declared"
    else
        record_fail "Info.plist" "Missing UTI or NSServices entries"
    fi

    echo "==> [5/6] Running 8s idle resource & orphan-process gate..."
    rm -rf "$CI_SANDBOX"
    mkdir -p "$CI_SANDBOX"
    "$APP_BIN" --test-sandbox "$CI_SANDBOX" >/dev/null 2>&1 &
    APP_PID=$!
    sleep 8

    if kill -0 "$APP_PID" 2>/dev/null; then
        RSS_KB="$(ps -o rss= -p "$APP_PID" | tr -d ' ')"
        CPU_PCT="$(ps -o %cpu= -p "$APP_PID" | tr -d ' ')"
        CHILD_PROCS="$(pgrep -P "$APP_PID" -f "(rclone|mega-cmd)" || true)"
        RSS_MB="$(awk "BEGIN { printf \"%.1f\", ${RSS_KB:-0} / 1024 }")"

        RSS_OK="$(awk "BEGIN { print (${RSS_KB:-999999} < 46080) ? 1 : 0 }")"
        CPU_OK="$(awk "BEGIN { print (${CPU_PCT:-99} < 2.0) ? 1 : 0 }")"
        TMP_LEFT="$(find "$CI_SANDBOX" -name ".cloudsync_tmp" -type d -not -empty 2>/dev/null || true)"

        if [[ "$RSS_OK" -eq 1 && "$CPU_OK" -eq 1 && -z "$CHILD_PROCS" && -z "$TMP_LEFT" ]]; then
            record_pass "Idle Resource Gate (8s)" "Alive, RSS=${RSS_MB}MB (<45MB), CPU=${CPU_PCT}% (<2%), 0 child procs"
        else
            record_fail "Idle Resource Gate (8s)" "RSS=${RSS_MB}MB, CPU=${CPU_PCT}%, children='${CHILD_PROCS}', tmp='${TMP_LEFT}'"
        fi
        kill -TERM "$APP_PID" 2>/dev/null || true
        wait "$APP_PID" 2>/dev/null || true
    else
        record_fail "Idle Resource Gate (8s)" "Process exited prematurely"
    fi
    rm -rf "$CI_SANDBOX"

    echo "==> [6/6] Auditing repo hygiene & scratch cleanup..."
    HYGIENE_ERR=""
    for forbidden in ".build" "dist" ".swiftpm"; do
        if [[ -e "$REPO_DIR/$forbidden" ]]; then
            HYGIENE_ERR+="found $forbidden in repo; "
        fi
    done
    if [[ -e "$SCRATCH_DIR" ]]; then
        HYGIENE_ERR+="scratch dir $SCRATCH_DIR still exists; "
    fi

    if [[ -z "$HYGIENE_ERR" ]]; then
        record_pass "Repo & Scratch Hygiene" "Clean repo; $SCRATCH_DIR deleted"
    else
        record_fail "Repo & Scratch Hygiene" "$HYGIENE_ERR"
    fi

    print_summary
    if [[ "$FAIL_COUNT" -ne 0 ]]; then
        exit 1
    fi
}

create_live_sandbox() {
    local target="${1:-/Users/mariosalvucci/DevLocal/SafeSync_Sandbox}"
    echo "==> Creating live sandbox at $target..."
    mkdir -p "$target/venv/lib" "$target/deletable"

    for i in 1 2 3 4 5; do
        printf "SafeSyncMac live sandbox text file %d\nTimestamp: %s\n" "$i" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$target/doc_${i}.txt"
    done

    for i in $(seq 1 50); do
        printf "fake venv file %d\n" "$i" > "$target/venv/lib/mod_${i}.py"
    done

    echo "==> Generating 80 MB heavy_test.bin..."
    dd if=/dev/urandom of="$target/heavy_test.bin" bs=1048576 count=80 status=none

    for i in $(seq 1 12); do
        printf "deletable test file %d\n" "$i" > "$target/deletable/del_${i}.txt"
    done

    (
        cd "$target"
        shasum -a 256 doc_*.txt heavy_test.bin deletable/del_*.txt > sha256_manifest.txt
    )
    echo "==> Live sandbox ready at $target (manifest: $target/sha256_manifest.txt)"
}

verify_manifest() {
    local target="${1:-/Users/mariosalvucci/DevLocal/SafeSync_Sandbox}"
    if [[ ! -f "$target/sha256_manifest.txt" ]]; then
        echo "ERROR: Manifest not found at $target/sha256_manifest.txt" >&2
        exit 1
    fi
    (
        cd "$target"
        shasum -a 256 -c sha256_manifest.txt
    )
    echo "==> All SHA-256 checksums verified in $target"
}

case "${1:-}" in
    --ci)
        run_ci
        ;;
    --live-sandbox)
        create_live_sandbox "${2:-/Users/mariosalvucci/DevLocal/SafeSync_Sandbox}"
        ;;
    --verify-manifest)
        verify_manifest "${2:-/Users/mariosalvucci/DevLocal/SafeSync_Sandbox}"
        ;;
    *)
        echo "Usage: $0 [--ci | --live-sandbox [dir] | --verify-manifest [dir]]" >&2
        exit 1
        ;;
esac
