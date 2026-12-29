#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ARCH="$(uname -m)"
if [[ "$ARCH" == "arm64" ]]; then
    BREW_BIN="/opt/homebrew/bin"
else
    BREW_BIN="/usr/local/bin"
fi
export PATH="$SCRIPT_DIR/bin:$BREW_BIN:/Applications/MEGAcmd.app/Contents/MacOS:$PATH"

KEYCHAIN_SERVICE="SafeSyncMac-rclone"
KEYCHAIN_ACCOUNT="rclone-config-pass"

usage() {
    cat <<EOF
SafeSyncMac Engine Bootstrap ($ARCH)
Usage: $0 [options]
  --install              Install rclone and MEGAcmd via Homebrew if missing
  --init-keychain        Store rclone config encryption password in macOS Keychain ($KEYCHAIN_SERVICE)
  --login-mega           Interactive 2FA-safe login to MEGA + verify with mega-whoami
  --add-gdrive <remote>  Add a Google Drive remote via browser OAuth (no API keys required)
  -h, --help             Show this help
EOF
}

ensure_brew_tools() {
    if ! command -v brew >/dev/null 2>&1; then
        echo "ERROR: Homebrew not found in $BREW_BIN. Install Homebrew first: https://brew.sh" >&2
        exit 1
    fi
    if ! command -v rclone >/dev/null 2>&1; then
        echo "Installing rclone ($ARCH)..."
        brew install rclone
    else
        echo "rclone already installed: $(command -v rclone)"
    fi
    if ! command -v mega-ls >/dev/null 2>&1 && [[ ! -d "/Applications/MEGAcmd.app" ]]; then
        echo "Installing MEGAcmd ($ARCH)..."
        brew install --cask megacmd
    else
        echo "MEGAcmd already installed."
    fi
}

init_keychain() {
    if security find-generic-password -s "$KEYCHAIN_SERVICE" -w >/dev/null 2>&1; then
        echo "Keychain item '$KEYCHAIN_SERVICE' already exists."
        return
    fi
    local pass
    pass="$(openssl rand -base64 32)"
    security add-generic-password -U -s "$KEYCHAIN_SERVICE" -a "$KEYCHAIN_ACCOUNT" -w "$pass"
    echo "Created Keychain item '$KEYCHAIN_SERVICE' for encrypted rclone config."
}

login_mega() {
    if ! command -v mega-login >/dev/null 2>&1; then
        echo "ERROR: mega-login not found. Run '$0 --install' first." >&2
        exit 1
    fi
    read -r -p "MEGA email: " MEGA_EMAIL
    read -r -s -p "MEGA password: " MEGA_PASS
    echo ""
    read -r -p "2FA TOTP code (leave empty if disabled): " MEGA_2FA
    if [[ -n "$MEGA_2FA" ]]; then
        mega-login "$MEGA_EMAIL" "$MEGA_PASS" "--auth-code=$MEGA_2FA"
    else
        mega-login "$MEGA_EMAIL" "$MEGA_PASS"
    fi
    unset MEGA_PASS
    echo "Verifying MEGA session:"
    mega-whoami
}

add_gdrive() {
    local remote_name="$1"
    if [[ -z "$remote_name" ]]; then
        echo "ERROR: --add-gdrive requires a remote name (e.g. gdrive_personal)" >&2
        exit 1
    fi
    if ! command -v rclone >/dev/null 2>&1; then
        echo "ERROR: rclone not found. Run '$0 --install' first." >&2
        exit 1
    fi
    if security find-generic-password -s "$KEYCHAIN_SERVICE" -w >/dev/null 2>&1; then
        export RCLONE_PASSWORD_COMMAND="security find-generic-password -s $KEYCHAIN_SERVICE -w"
    fi
    echo "Starting browser OAuth flow for Google Drive remote '$remote_name' (no API key needed)..."
    rclone config create "$remote_name" drive scope=drive config_is_local=true
    echo "Remote '$remote_name' configured. Testing read-only listing:"
    rclone lsd "${remote_name}:" --max-depth 1 --fast-list || true
}

if [[ $# -eq 0 ]]; then
    ensure_brew_tools
    exit 0
fi

while [[ $# -gt 0 ]]; do
    case "$1" in
        --install)
            ensure_brew_tools
            shift
            ;;
        --init-keychain)
            init_keychain
            shift
            ;;
        --login-mega)
            login_mega
            shift
            ;;
        --add-gdrive)
            shift
            add_gdrive "${1:-}"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            usage
            exit 1
            ;;
    esac
done
