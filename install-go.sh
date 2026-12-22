#!/usr/bin/env bash
#
# install-go.sh - install the latest stable Go from go.dev, or update to it.
#
# Usage: ./install-go.sh
#
# Installs to /usr/local/go on Linux or macOS. Set GO_INSTALL_PARENT to use a
# different parent directory. Uses sudo only for steps that need it.

set -euo pipefail
umask 022

INSTALL_PARENT="${GO_INSTALL_PARENT:-/usr/local}"
GO_ROOT="${INSTALL_PARENT}/go"
BASE_URL="https://go.dev/dl"

log()  { printf '==> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

SUDO=""
TMP_DIR=""
STAGE_DIR=""

cleanup() {
    # If we were interrupted mid-swap, put the previous install back.
    if [[ -n "$STAGE_DIR" ]]; then
        if [[ ! -e "$GO_ROOT" ]] && $SUDO test -d "$STAGE_DIR/old"; then
            if ! $SUDO mv "$STAGE_DIR/old" "$GO_ROOT"; then
                warn "could not restore the previous Go; it is in $STAGE_DIR/old"
                STAGE_DIR=""
            fi
        fi
        [[ -z "$STAGE_DIR" ]] || $SUDO rm -rf "$STAGE_DIR"
    fi
    [[ -z "$TMP_DIR" ]] || rm -rf "$TMP_DIR"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

fetch() { curl --proto '=https' --tlsv1.2 -fsSL --retry 3 --connect-timeout 15 "$@"; }

sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}

# --- Preflight ---------------------------------------------------------------

for cmd in curl tar awk; do
    command -v "$cmd" >/dev/null 2>&1 || die "'$cmd' is required but not installed"
done
command -v sha256sum >/dev/null 2>&1 || command -v shasum >/dev/null 2>&1 \
    || die "sha256sum or shasum is required but not installed"
[[ -d "$INSTALL_PARENT" ]] || die "$INSTALL_PARENT does not exist"

case "$(uname -s)" in
    Linux)  os=linux ;;
    Darwin) os=darwin ;;
    *)      die "unsupported OS: $(uname -s)" ;;
esac

case "$(uname -m)" in
    x86_64|amd64)   arch=amd64 ;;
    aarch64|arm64)  arch=arm64 ;;
    armv6l|armv7l)  arch=armv6l ;;
    i386|i686)      arch=386 ;;
    ppc64le|s390x|riscv64) arch="$(uname -m)" ;;
    loongarch64)    arch=loong64 ;;
    *)              die "unsupported architecture: $(uname -m)" ;;
esac

# Only replace something that is recognisably a Go install.
installed=""
if [[ -L "$GO_ROOT" ]]; then
    die "$GO_ROOT is a symlink; refusing to replace it"
elif [[ -e "$GO_ROOT" ]]; then
    [[ -f "$GO_ROOT/VERSION" && -x "$GO_ROOT/bin/go" ]] \
        || die "$GO_ROOT exists but is not a complete Go install; move it aside and re-run"
    installed="$(awk 'NR==1 {print $1}' "$GO_ROOT/VERSION")"
fi

# --- Find the latest release -------------------------------------------------

log "Checking go.dev for the latest version"
release_json="$(fetch "$BASE_URL/?mode=json")" || die "could not reach go.dev"

# The feed lists stable releases, newest first. Put each object on its own line
# so it can be parsed without needing jq.
latest_info="$(printf '%s' "$release_json" | tr -d ' \t\r\n' | tr '{}' '\n\n' \
    | awk -v suffix=".${os}-${arch}.tar.gz\"" '
        !done && index($0, "\"filename\":\"go") && index($0, suffix) {
            n = split($0, kv, ",")
            for (i = 1; i <= n; i++) {
                split(kv[i], p, "\"")
                if (p[2] == "filename") f = p[4]
                if (p[2] == "version")  v = p[4]
                if (p[2] == "sha256")   s = p[4]
            }
            print v, f, s
            done = 1
        }')"
read -r latest filename expected_sha <<< "$latest_info" || true

[[ "$latest" =~ ^go[0-9]+(\.[0-9]+)+$ ]] \
    || die "could not find a Go release for ${os}/${arch}"
[[ "$filename" == "${latest}.${os}-${arch}.tar.gz" ]] || die "unexpected filename: $filename"
[[ "$expected_sha" =~ ^[0-9a-f]{64}$ ]] || die "missing or invalid checksum for $filename"

# --- Install or update -------------------------------------------------------

if [[ "$installed" == "$latest" ]]; then
    log "Already up to date: $latest"
else
    if [[ -n "$installed" ]]; then
        log "Updating $installed -> $latest"
    else
        log "Installing $latest"
    fi

    TMP_DIR="$(mktemp -d)"
    log "Downloading $filename"
    fetch -o "$TMP_DIR/$filename" "$BASE_URL/$filename" || die "download failed"

    actual_sha="$(sha256_of "$TMP_DIR/$filename")"
    [[ "$actual_sha" == "$expected_sha" ]] \
        || die "checksum mismatch (expected $expected_sha, got $actual_sha)"
    log "Checksum verified"
fi

# Work out whether root is needed, now that everything unprivileged is done.
need_sudo() {
    [[ $EUID -eq 0 ]] && return 0
    command -v sudo >/dev/null 2>&1 || die "root access is needed; re-run as root"
    SUDO="sudo"
}

if [[ "$installed" != "$latest" ]]; then
    if [[ ! -w "$INSTALL_PARENT" || ( -n "$installed" && ! -w "$GO_ROOT" ) ]]; then
        need_sudo
    fi

    # Unpack beside the target, so the swap is a rename and a failed extract
    # never touches the working install. Extracting over an existing Go tree
    # is unsupported and leaves stale files behind.
    STAGE_DIR="$($SUDO mktemp -d "$INSTALL_PARENT/.go-install.XXXXXX")"
    $SUDO tar --no-same-owner -C "$STAGE_DIR" -xzf "$TMP_DIR/$filename"
    $SUDO env GOTOOLCHAIN=local GOROOT="$STAGE_DIR/go" "$STAGE_DIR/go/bin/go" version >/dev/null \
        || die "the downloaded Go does not run on this machine; nothing was changed"

    [[ -z "$installed" ]] || $SUDO mv "$GO_ROOT" "$STAGE_DIR/old"
    $SUDO mv "$STAGE_DIR/go" "$GO_ROOT"
    log "Installed $latest to $GO_ROOT"
fi

# --- PATH --------------------------------------------------------------------

current="$(command -v go || true)"

if [[ "$INSTALL_PARENT" == "/usr/local" && ! "$current" -ef "$GO_ROOT/bin/go" ]]; then
    if [[ "$os" == darwin ]]; then
        path_file=/etc/paths.d/go
        path_line="$GO_ROOT/bin"
    else
        path_file=/etc/profile.d/go.sh
        path_line="export PATH=\"$GO_ROOT/bin:\$PATH:\$HOME/go/bin\""
    fi
    if [[ ! -e "$path_file" ]]; then
        need_sudo
        $SUDO mkdir -p "$(dirname "$path_file")"
        printf '%s\n' "$path_line" | $SUDO tee "$path_file" >/dev/null
        $SUDO chmod 644 "$path_file"
        log "Added Go to PATH in $path_file"
    fi
fi

if [[ -z "$current" ]]; then
    log "Open a new login shell, or run: export PATH=\"$GO_ROOT/bin:\$PATH\""
elif [[ ! "$current" -ef "$GO_ROOT/bin/go" ]]; then
    warn "another Go comes first on your PATH: $current"
    warn "remove it, or put $GO_ROOT/bin earlier in PATH"
fi

log "Done: $(GOTOOLCHAIN=local GOROOT="$GO_ROOT" "$GO_ROOT/bin/go" version)"
