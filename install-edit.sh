#!/usr/bin/env bash
#
# install-edit.sh - install or update Microsoft Edit from GitHub.
#
# Usage: bash install-edit.sh
# Set EDIT_INSTALL_DIR to change the destination from /usr/local/bin.

set -euo pipefail
umask 022

INSTALL_DIR="${EDIT_INSTALL_DIR:-/usr/local/bin}"
TARGET="$INSTALL_DIR/edit"
REPO="microsoft/edit"

log()  { printf '==> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
fetch() { curl --proto '=https' --tlsv1.2 -fsSL --retry 3 --connect-timeout 15 "$@"; }

SUDO=""
TMP_DIR=""
STAGE_DIR=""
cleanup() {
    [[ -z "$STAGE_DIR" ]] || $SUDO rm -rf "$STAGE_DIR"
    [[ -z "$TMP_DIR" ]] || rm -rf "$TMP_DIR"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# --- Preflight ---------------------------------------------------------------

case "$(uname -s)" in
    Linux)  os=linux-gnu ;;
    Darwin) os=apple-darwin ;;
    *)      die "unsupported OS: $(uname -s)" ;;
esac
case "$(uname -m)" in
    x86_64|amd64)  arch=x86_64 ;;
    aarch64|arm64) arch=aarch64 ;;
    *)             die "unsupported architecture: $(uname -m)" ;;
esac

for cmd in curl tar python3 install; do
    command -v "$cmd" >/dev/null 2>&1 || die "'$cmd' is required but not installed"
done
[[ "$INSTALL_DIR" == /* ]] || die "EDIT_INSTALL_DIR must be an absolute path"

installed=""
if [[ -L "$TARGET" ]]; then
    die "$TARGET is a symlink; refusing to replace it"
elif [[ -e "$TARGET" ]]; then
    [[ -f "$TARGET" && -x "$TARGET" ]] && installed="$("$TARGET" --version 2>/dev/null)" \
        && [[ "$installed" =~ ^edit\ version\ [0-9]+\.[0-9]+\.[0-9]+$ ]] \
        || die "$TARGET is not a recognized Microsoft Edit installation"
fi

# --- Find the latest release -------------------------------------------------

log "Checking GitHub for the latest Microsoft Edit release"
release="$(fetch "https://api.github.com/repos/$REPO/releases/latest" | python3 -c '
import json, re, sys
data = json.load(sys.stdin)
tag = data["tag_name"]
if not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", tag):
    sys.exit("Unexpected release tag: " + tag)
name = f"edit-{tag[1:]}-{sys.argv[1]}.tar.gz"
for asset in data["assets"]:
    if asset["name"] == name:
        digest = asset.get("digest") or ""
        if not re.fullmatch("sha256:[0-9a-f]{64}", digest):
            sys.exit("Missing or invalid SHA-256 digest for " + name)
        print(tag, name, digest[7:])
        break
else:
    sys.exit("No GitHub release asset named " + name)
' "$arch-$os")" || die "could not resolve the latest release for $arch-$os"
read -r tag filename expected_sha <<< "$release"
latest="edit version ${tag#v}"

# --- Install or update -------------------------------------------------------

if [[ "$installed" == "$latest" ]]; then
    log "Already up to date: $latest"
else
    TMP_DIR="$(mktemp -d)"
    log "Downloading $filename"
    fetch -o "$TMP_DIR/$filename" "https://github.com/$REPO/releases/download/$tag/$filename" \
        || die "download failed"
    actual_sha="$(python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())' < "$TMP_DIR/$filename")"
    [[ "$actual_sha" == "$expected_sha" ]] || die "checksum mismatch for $filename"
    log "Checksum verified"

    tar -xOzf "$TMP_DIR/$filename" edit > "$TMP_DIR/edit"
    chmod 755 "$TMP_DIR/edit"
    version="$("$TMP_DIR/edit" --version)" || die "the downloaded Edit does not run on this machine"
    [[ "$version" == "$latest" ]] || die "unexpected version: $version"

    # Stage beside the target so the final rename atomically replaces the binary.
    if [[ ! -d "$INSTALL_DIR" ]]; then
        mkdir -p "$INSTALL_DIR" 2>/dev/null || {
            command -v sudo >/dev/null 2>&1 || die "cannot create $INSTALL_DIR"
            sudo mkdir -p "$INSTALL_DIR"
        }
    fi
    if [[ ! -w "$INSTALL_DIR" ]]; then
        command -v sudo >/dev/null 2>&1 || die "root access is needed to write to $INSTALL_DIR"
        SUDO=sudo
    fi
    STAGE_DIR="$($SUDO mktemp -d "$INSTALL_DIR/.edit-install.XXXXXX")"
    $SUDO install -m 755 "$TMP_DIR/edit" "$STAGE_DIR/edit"
    $SUDO mv -f "$STAGE_DIR/edit" "$TARGET"
    log "Installed $latest to $TARGET"
fi

current="$(command -v edit || true)"
if [[ ! "$current" -ef "$TARGET" ]]; then
    [[ -z "$current" ]] || warn "another edit comes first on your PATH: $current"
    printf 'Add Edit to PATH with: export PATH=%q:"$PATH"\n' "$INSTALL_DIR"
fi
