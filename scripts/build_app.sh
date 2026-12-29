#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRATCH_DIR="/Users/mariosalvucci/DevLocal/SafeSyncMac-build"
OUT_DIR="/Users/mariosalvucci/DevLocal/SafeSyncMac-dist"
APP_BUNDLE="$OUT_DIR/SafeSyncMac.app"
SETUP_APP="$OUT_DIR/SafeSyncMac-Setup.app"
AUTOTEST_APP="$OUT_DIR/SafeSyncMac-AutoTest.app"
KEEP_SCRATCH=0

for arg in "$@"; do
    case "$arg" in
        --keep-scratch) KEEP_SCRATCH=1 ;;
        *) echo "Unknown argument: $arg" >&2; exit 1 ;;
    esac
done

cleanup() {
    if [[ "$KEEP_SCRATCH" -eq 0 && -d "$SCRATCH_DIR" ]]; then
        rm -rf "$SCRATCH_DIR"
    fi
}
trap cleanup EXIT

mkdir -p "$SCRATCH_DIR/module-cache" "$SCRATCH_DIR/tmp" "$SCRATCH_DIR/rclone-dl" "$OUT_DIR"
export CLANG_MODULE_CACHE_PATH="$SCRATCH_DIR/module-cache"
export TMPDIR="$SCRATCH_DIR/tmp"

cd "$REPO_DIR"

echo "==> [1/4] Building SafeSyncMac Universal Binary (arm64 + x86_64) in $SCRATCH_DIR..."
UNIVERSAL_BIN=""
if swift build -c release --scratch-path "$SCRATCH_DIR" --arch arm64 --arch x86_64; then
    BIN_DIR="$(swift build -c release --scratch-path "$SCRATCH_DIR" --arch arm64 --arch x86_64 --show-bin-path)"
    if [[ -f "$BIN_DIR/SafeSyncMac" ]]; then
        UNIVERSAL_BIN="$BIN_DIR/SafeSyncMac"
    elif [[ -f "$SCRATCH_DIR/apple/Products/Release/SafeSyncMac" ]]; then
        UNIVERSAL_BIN="$SCRATCH_DIR/apple/Products/Release/SafeSyncMac"
    fi
fi

if [[ -z "$UNIVERSAL_BIN" || ! -f "$UNIVERSAL_BIN" ]]; then
    echo "==> Falling back to separate arm64 + x86_64 builds + lipo..."
    swift build -c release --scratch-path "$SCRATCH_DIR" --arch arm64
    ARM_DIR="$(swift build -c release --scratch-path "$SCRATCH_DIR" --arch arm64 --show-bin-path)"
    swift build -c release --scratch-path "$SCRATCH_DIR" --arch x86_64
    X86_DIR="$(swift build -c release --scratch-path "$SCRATCH_DIR" --arch x86_64 --show-bin-path)"
    ARM_BIN="$ARM_DIR/SafeSyncMac"
    X86_BIN="$X86_DIR/SafeSyncMac"
    UNIVERSAL_BIN="$SCRATCH_DIR/SafeSyncMac-universal"
    lipo -create "$ARM_BIN" "$X86_BIN" -output "$UNIVERSAL_BIN"
fi

LIPO_OUT="$(lipo -info "$UNIVERSAL_BIN")"
echo "==> SafeSyncMac lipo -info: $LIPO_OUT"
if [[ "$LIPO_OUT" != *"arm64"* || "$LIPO_OUT" != *"x86_64"* ]]; then
    echo "ERROR: SafeSyncMac binary is not universal: $LIPO_OUT" >&2
    exit 1
fi

echo "==> [2/4] Preparing self-contained Universal rclone binary (arm64 + x86_64)..."
RCLONE_UNIVERSAL="$SCRATCH_DIR/rclone-dl/rclone-universal"
EXISTING_BUNDLED_RCLONE="$APP_BUNDLE/Contents/Resources/bin/rclone"
if [[ -x "$EXISTING_BUNDLED_RCLONE" ]] && lipo -info "$EXISTING_BUNDLED_RCLONE" 2>/dev/null | grep -q "arm64" && lipo -info "$EXISTING_BUNDLED_RCLONE" 2>/dev/null | grep -q "x86_64"; then
    echo "==> Reusing existing Universal rclone from previous bundle..."
    cp "$EXISTING_BUNDLED_RCLONE" "$RCLONE_UNIVERSAL"
else
    curl -fsSL "https://downloads.rclone.org/rclone-current-osx-arm64.zip" -o "$SCRATCH_DIR/rclone-dl/rclone-arm64.zip"
    curl -fsSL "https://downloads.rclone.org/rclone-current-osx-amd64.zip" -o "$SCRATCH_DIR/rclone-dl/rclone-amd64.zip"
    unzip -qo "$SCRATCH_DIR/rclone-dl/rclone-arm64.zip" -d "$SCRATCH_DIR/rclone-dl/arm64"
    unzip -qo "$SCRATCH_DIR/rclone-dl/rclone-amd64.zip" -d "$SCRATCH_DIR/rclone-dl/amd64"
    RCLONE_ARM="$(find "$SCRATCH_DIR/rclone-dl/arm64" -type f -name rclone | head -n 1)"
    RCLONE_X86="$(find "$SCRATCH_DIR/rclone-dl/amd64" -type f -name rclone | head -n 1)"
    lipo -create "$RCLONE_ARM" "$RCLONE_X86" -output "$RCLONE_UNIVERSAL"
    chmod 755 "$RCLONE_UNIVERSAL"
fi
echo "==> rclone lipo -info: $(lipo -info "$RCLONE_UNIVERSAL")"

echo "==> [3/4] Assembling self-contained SafeSyncMac.app..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources/bin"
cp "$UNIVERSAL_BIN" "$APP_BUNDLE/Contents/MacOS/SafeSyncMac"
chmod 755 "$APP_BUNDLE/Contents/MacOS/SafeSyncMac"
cp "$RCLONE_UNIVERSAL" "$APP_BUNDLE/Contents/Resources/bin/rclone"
chmod 755 "$APP_BUNDLE/Contents/Resources/bin/rclone"
cp "$REPO_DIR/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
cp "$REPO_DIR/Assets/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
cp "$REPO_DIR/scripts/setup_engines.sh" "$APP_BUNDLE/Contents/Resources/setup_engines.sh"
cp "$REPO_DIR/scripts/verify_safesync.sh" "$APP_BUNDLE/Contents/Resources/verify_safesync.sh"
chmod 755 "$APP_BUNDLE/Contents/Resources/setup_engines.sh" "$APP_BUNDLE/Contents/Resources/verify_safesync.sh"

echo "==> [4/4] Assembling self-contained companion apps (SafeSyncMac-Setup.app & SafeSyncMac-AutoTest.app)..."

# --- SafeSyncMac-Setup.app ---
rm -rf "$SETUP_APP"
mkdir -p "$SETUP_APP/Contents/MacOS" "$SETUP_APP/Contents/Resources/bin"
cp "$RCLONE_UNIVERSAL" "$SETUP_APP/Contents/Resources/bin/rclone"
cp "$REPO_DIR/Assets/AppIcon.icns" "$SETUP_APP/Contents/Resources/AppIcon.icns"
cp "$REPO_DIR/scripts/setup_engines.sh" "$SETUP_APP/Contents/Resources/setup_engines.sh"
chmod 755 "$SETUP_APP/Contents/Resources/bin/rclone" "$SETUP_APP/Contents/Resources/setup_engines.sh"

cat > "$SETUP_APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>SafeSyncMac-Setup</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.safesyncmac.setup</string>
    <key>CFBundleName</key>
    <string>SafeSyncMac-Setup</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.1.0</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
</dict>
</plist>
PLIST

cat > "$SETUP_APP/Contents/MacOS/SafeSyncMac-Setup" <<'LAUNCHER'
#!/usr/bin/env bash
set -euo pipefail
CONTENTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SETUP_SCRIPT="$CONTENTS_DIR/Resources/setup_engines.sh"
DIST_DIR="$(cd "$CONTENTS_DIR/../.." && pwd)"
MAIN_APP="$DIST_DIR/SafeSyncMac.app"

CHOICE="$(osascript -e 'choose from list {"Configura Google Drive (OAuth)", "Installa e Accedi a MEGA", "Inizializza Keychain rclone", "Apri SafeSyncMac"} with title "SafeSyncMac — Configurazione Guidata" with prompt "Seleziona l'\''operazione da eseguire:" default items {"Configura Google Drive (OAuth)"}' 2>/dev/null || echo "false")"
if [[ "$CHOICE" == "false" || -z "$CHOICE" ]]; then
    exit 0
fi

case "$CHOICE" in
    "Configura Google Drive (OAuth)")
        REMOTE="$(osascript -e 'text returned of (display dialog "Nome del remote Google Drive (es. gdrive_personal o gdrive_work):" default answer "gdrive_personal" with title "SafeSyncMac — Google Drive")' 2>/dev/null || echo "")"
        [[ -z "$REMOTE" ]] && exit 0
        osascript -e "tell application \"Terminal\" to do script \"'$SETUP_SCRIPT' --init-keychain --add-gdrive '$REMOTE'\"" -e 'tell application "Terminal" to activate'
        ;;
    "Installa e Accedi a MEGA")
        osascript -e "tell application \"Terminal\" to do script \"'$SETUP_SCRIPT' --install --login-mega\"" -e 'tell application "Terminal" to activate'
        ;;
    "Inizializza Keychain rclone")
        "$SETUP_SCRIPT" --init-keychain
        osascript -e 'display dialog "Keychain SafeSyncMac-rclone inizializzato correttamente." buttons {"OK"} default button "OK" with title "SafeSyncMac"'
        ;;
    "Apri SafeSyncMac")
        if [[ -d "$MAIN_APP" ]]; then
            open "$MAIN_APP"
        else
            open -a SafeSyncMac
        fi
        ;;
esac
LAUNCHER
chmod 755 "$SETUP_APP/Contents/MacOS/SafeSyncMac-Setup"

# --- SafeSyncMac-AutoTest.app ---
rm -rf "$AUTOTEST_APP"
mkdir -p "$AUTOTEST_APP/Contents/MacOS" "$AUTOTEST_APP/Contents/Resources/bin"
cp "$RCLONE_UNIVERSAL" "$AUTOTEST_APP/Contents/Resources/bin/rclone"
cp "$REPO_DIR/Assets/AppIcon.icns" "$AUTOTEST_APP/Contents/Resources/AppIcon.icns"
cp "$REPO_DIR/scripts/verify_safesync.sh" "$AUTOTEST_APP/Contents/Resources/verify_safesync.sh"
chmod 755 "$AUTOTEST_APP/Contents/Resources/bin/rclone" "$AUTOTEST_APP/Contents/Resources/verify_safesync.sh"

cat > "$AUTOTEST_APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>SafeSyncMac-AutoTest</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.safesyncmac.autotest</string>
    <key>CFBundleName</key>
    <string>SafeSyncMac-AutoTest</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.1.0</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
</dict>
</plist>
PLIST

cat > "$AUTOTEST_APP/Contents/MacOS/SafeSyncMac-AutoTest" <<'TESTER'
#!/usr/bin/env bash
set -euo pipefail
CONTENTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST_DIR="$(cd "$CONTENTS_DIR/../.." && pwd)"
APP_BUNDLE="$DIST_DIR/SafeSyncMac.app"
APP_BIN="$APP_BUNDLE/Contents/MacOS/SafeSyncMac"
RCLONE_BIN="$APP_BUNDLE/Contents/Resources/bin/rclone"
[[ ! -x "$RCLONE_BIN" ]] && RCLONE_BIN="$CONTENTS_DIR/Resources/bin/rclone"

HEADLESS=0
if [[ "${1:-}" == "--headless" ]]; then
    HEADLESS=1
fi

TMP_ROOT="$(mktemp -d /tmp/safesync_autotest_XXXXXX)"
REPORT_FILE="$DIST_DIR/SafeSyncMac-TestReport.txt"
trap 'rm -rf "$TMP_ROOT"' EXIT

PASS=0
FAIL=0
REPORT_LINES=()

ok()   { PASS=$((PASS + 1)); REPORT_LINES+=("PASS | $1 | $2"); }
fail() { FAIL=$((FAIL + 1)); REPORT_LINES+=("FAIL | $1 | $2"); }

# 1. Universal Binary check: SafeSyncMac + bundled rclone
LIPO_APP="$(lipo -info "$APP_BIN" 2>&1 || true)"
if [[ "$LIPO_APP" == *"arm64"* && "$LIPO_APP" == *"x86_64"* ]]; then
    ok "Universal SafeSyncMac" "$LIPO_APP"
else
    fail "Universal SafeSyncMac" "$LIPO_APP"
fi

LIPO_RCLONE="$(lipo -info "$RCLONE_BIN" 2>&1 || true)"
if [[ "$LIPO_RCLONE" == *"arm64"* && "$LIPO_RCLONE" == *"x86_64"* ]]; then
    ok "Bundled Universal rclone" "$LIPO_RCLONE"
else
    fail "Bundled Universal rclone" "$LIPO_RCLONE"
fi

# 2. Info.plist UTI & NSServices check
PLIST="$APP_BUNDLE/Contents/Info.plist"
if grep -q "com.safesyncmac.cloudstub" "$PLIST" && \
   grep -q "<string>copyCloudLink</string>" "$PLIST" && \
   grep -q "<string>openOnWeb</string>" "$PLIST" && \
   grep -q "<string>dehydrateToCloudOnly</string>" "$PLIST" && \
   grep -q "<string>hydrateNow</string>" "$PLIST"; then
    ok "Info.plist UTI & NSServices" "com.safesyncmac.cloudstub + 4 NSServices"
else
    fail "Info.plist UTI & NSServices" "Missing entries in $PLIST"
fi

# 3. Live Self-Contained rclone Sandbox E2E (5 docs, 50-file venv/, 80MB heavy file, dry-run, sync, backup-dir, max-delete, SHA-256)
SRC="$TMP_ROOT/local_src"
DST="$TMP_ROOT/remote_dst"
BKP="$TMP_ROOT/remote_backup"
EXC="$TMP_ROOT/excludes.txt"
mkdir -p "$SRC/venv/lib" "$DST" "$BKP"

for i in 1 2 3 4 5; do
    printf "SafeSyncMac self-contained doc %d\n" "$i" > "$SRC/doc_${i}.txt"
done
for i in $(seq 1 50); do
    printf "venv_%d\n" "$i" > "$SRC/venv/lib/mod_${i}.py"
done
dd if=/dev/urandom of="$SRC/heavy_test.bin" bs=1048576 count=80 status=none
(cd "$SRC" && shasum -a 256 doc_*.txt heavy_test.bin > "$TMP_ROOT/manifest.sha256")

cat > "$EXC" <<'EOF'
*.cloudstub
.safesync_sentinel
.cloudsync_tmp/**
venv/**
.DS_Store
EOF

# Dry-run must copy 0 files
"$RCLONE_BIN" sync "$SRC" "$DST" --use-mmap --buffer-size 4M --checkers 2 --tpslimit 4 --fast-list --low-level-retries 2 --retries 1 --transfers 2 --exclude-from "$EXC" --max-delete 10 --backup-dir "$BKP" --dry-run >/dev/null 2>&1
if [[ -z "$(ls -A "$DST")" ]]; then
    ok "Real rclone Dry-Run" "0 files written to remote"
else
    fail "Real rclone Dry-Run" "Unexpected files written in dry-run"
fi

# Live sync + exclude verification + SHA-256 verification
"$RCLONE_BIN" sync "$SRC" "$DST" --use-mmap --buffer-size 4M --checkers 2 --tpslimit 4 --fast-list --low-level-retries 2 --retries 1 --transfers 1 --exclude-from "$EXC" --max-delete 10 --backup-dir "$BKP" >/dev/null 2>&1
if [[ ! -d "$DST/venv" ]] && (cd "$DST" && shasum -a 256 -c "$TMP_ROOT/manifest.sha256" >/dev/null 2>&1); then
    ok "Real rclone Sync + SHA-256 (80MB)" "5 docs + 80MB verified; 50 venv/ files excluded"
else
    fail "Real rclone Sync + SHA-256 (80MB)" "Hash mismatch or venv/ leaked"
fi

# Backup-dir conflict preservation test
printf "modified locally on mac 2\n" > "$SRC/doc_1.txt"
"$RCLONE_BIN" sync "$SRC" "$DST" --use-mmap --buffer-size 4M --checkers 2 --tpslimit 4 --fast-list --low-level-retries 2 --retries 1 --transfers 2 --exclude-from "$EXC" --max-delete 10 --backup-dir "$BKP" >/dev/null 2>&1
if [[ -f "$BKP/doc_1.txt" ]] && grep -q "SafeSyncMac self-contained doc 1" "$BKP/doc_1.txt"; then
    ok "Real rclone --backup-dir" "Previous remote version preserved in backup dir"
else
    fail "Real rclone --backup-dir" "Previous version not found in $BKP"
fi

# 4. 8s Idle Resource Gate on SafeSyncMac.app
SANDBOX="$TMP_ROOT/app_sandbox"
mkdir -p "$SANDBOX"
"$APP_BIN" --test-sandbox "$SANDBOX" >/dev/null 2>&1 &
PID=$!
sleep 8
if kill -0 "$PID" 2>/dev/null; then
    RSS_KB="$(ps -o rss= -p "$PID" | tr -d ' ')"
    CPU_PCT="$(ps -o %cpu= -p "$PID" | tr -d ' ')"
    CHILDREN="$(pgrep -P "$PID" -f "(rclone|mega-cmd)" || true)"
    RSS_MB="$(awk "BEGIN { printf \"%.1f\", ${RSS_KB:-0} / 1024 }")"
    RSS_OK="$(awk "BEGIN { print (${RSS_KB:-999999} < 46080) ? 1 : 0 }")"
    CPU_OK="$(awk "BEGIN { print (${CPU_PCT:-99} < 2.0) ? 1 : 0 }")"
    if [[ "$RSS_OK" -eq 1 && "$CPU_OK" -eq 1 && -z "$CHILDREN" ]]; then
        ok "Idle Resource Gate (8s)" "RSS=${RSS_MB}MB (<45MB), CPU=${CPU_PCT}% (<2%), 0 child engines"
    else
        fail "Idle Resource Gate (8s)" "RSS=${RSS_MB}MB, CPU=${CPU_PCT}%, children=${CHILDREN}"
    fi
    kill -TERM "$PID" 2>/dev/null || true
    wait "$PID" 2>/dev/null || true
else
    fail "Idle Resource Gate (8s)" "Process exited prematurely"
fi

{
    echo "SafeSyncMac Self-Contained AutoTest Report ($(date '+%Y-%m-%d %H:%M:%S'))"
    echo "Arch: $(uname -m) | Bundle: $APP_BUNDLE"
    echo "--------------------------------------------------------------------"
    for line in "${REPORT_LINES[@]}"; do
        echo "$line"
    done
    echo "--------------------------------------------------------------------"
    echo "Total: $PASS passed, $FAIL failed"
} | tee "$REPORT_FILE"

if [[ "$HEADLESS" -eq 0 ]]; then
    open -a TextEdit "$REPORT_FILE" || true
fi

[[ "$FAIL" -eq 0 ]]
TESTER
chmod 755 "$AUTOTEST_APP/Contents/MacOS/SafeSyncMac-AutoTest"

echo "==> Ad-hoc signing all 3 self-contained apps..."
codesign --force --deep --sign - "$APP_BUNDLE"
codesign --force --deep --sign - "$SETUP_APP"
codesign --force --deep --sign - "$AUTOTEST_APP"

LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [[ -x "$LSREGISTER" ]]; then
    "$LSREGISTER" -f "$APP_BUNDLE" || true
    "$LSREGISTER" -f "$SETUP_APP" || true
    "$LSREGISTER" -f "$AUTOTEST_APP" || true
fi

echo "==> Self-contained apps built in $OUT_DIR:"
echo "    - $APP_BUNDLE"
echo "    - $SETUP_APP"
echo "    - $AUTOTEST_APP"
