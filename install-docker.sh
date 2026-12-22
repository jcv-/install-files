#!/usr/bin/env bash
#
# install-docker.sh - install or update Docker Engine from Docker's stable repo.
#
# Usage: bash install-docker.sh
#
# Supports Ubuntu, Debian and RHEL on x86_64 and ARM64 with systemd.
# Review any package removals before confirming them. Removing an existing
# container runtime can interrupt workloads that depend on it.

set -euo pipefail
umask 022

log() { printf '==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
fetch() { curl --proto '=https' --tlsv1.2 -fsSL --retry 3 --connect-timeout 15 "$@"; }

packages=(docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin)
conflicts=()
SUDO=""

# --- Preflight ---------------------------------------------------------------

[[ "$(uname -s)" == Linux && -r /etc/os-release ]] || die "expected a Linux host with /etc/os-release"
. /etc/os-release
case "${ID:-}" in
    ubuntu|debian|rhel) ;;
    *) die "unsupported distribution: ${ID:-unknown}" ;;
esac
case "$(uname -m)" in
    x86_64|amd64) arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    *) die "unsupported architecture: $(uname -m)" ;;
esac
[[ -d /run/systemd/system ]] || die "systemd must be running to manage Docker"
if (( EUID != 0 )); then
    command -v sudo >/dev/null || die "install sudo or run this script as root"
    SUDO=sudo
fi

repo="https://download.docker.com/linux/$ID"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Let the package manager show dependencies and ask before removing anything.
remove_conflicts() {
    if (( ${#conflicts[@]} )); then
        log "Review proposed removals for conflicting packages: ${conflicts[*]}"
        $SUDO "$1" remove "${conflicts[@]}"
    fi
}

# --- Ubuntu and Debian -------------------------------------------------------

install_apt() {
    local suite="${VERSION_CODENAME:-}" pkg
    local candidates=(docker.io docker-compose docker-doc docker-buildx podman-docker containerd runc)
    if [[ "$ID" == ubuntu ]]; then
        suite="${UBUNTU_CODENAME:-$suite}"
        candidates+=(docker-compose-v2)
    fi
    [[ -n "$suite" ]] || die "could not determine the distribution codename"
    [[ "$(dpkg --print-architecture)" == "$arch" ]] || die "expected $arch userspace"

    for pkg in "${candidates[@]}"; do
        if [[ "$(dpkg-query -W -f='${db:Status-Status}' "$pkg" 2>/dev/null)" == installed ]]; then
            conflicts+=("$pkg")
        fi
    done

    $SUDO apt-get update
    $SUDO apt-get install -y ca-certificates curl
    fetch "$repo/gpg" -o "$tmp/docker.asc"
    cat > "$tmp/docker.sources" <<EOF
Types: deb
URIs: $repo
Suites: $suite
Components: stable
Architectures: $arch
Signed-By: /etc/apt/keyrings/docker.asc
EOF
    $SUDO install -d -m 0755 /etc/apt/keyrings
    $SUDO install -m 0644 "$tmp/docker.asc" /etc/apt/keyrings/docker.asc
    $SUDO install -m 0644 "$tmp/docker.sources" /etc/apt/sources.list.d/docker.sources
    $SUDO apt-get -o APT::Update::Error-Mode=any update
    remove_conflicts apt-get
    $SUDO apt-get install -y --no-remove "${packages[@]}"
}

# --- Red Hat Enterprise Linux ------------------------------------------------

install_rhel() {
    local pkg fingerprint
    for pkg in docker docker-client docker-client-latest docker-common docker-latest \
               docker-latest-logrotate docker-logrotate docker-engine podman runc; do
        if rpm -q "$pkg" >/dev/null; then
            conflicts+=("$pkg")
        fi
    done

    $SUDO dnf -y install dnf-plugins-core ca-certificates
    command -v curl >/dev/null || $SUDO dnf -y install curl
    command -v gpg >/dev/null || $SUDO dnf -y install gnupg2
    fetch "$repo/gpg" -o "$tmp/docker.gpg"
    # Verify Docker's documented RPM signing key before unattended installation.
    fingerprint="$(gpg --homedir "$tmp" --batch --with-colons --show-keys "$tmp/docker.gpg" \
        | awk -F: '$1 == "pub" {primary=1} $1 == "fpr" && primary {print $10; primary=0}')"
    [[ "$fingerprint" == 060A61C51B558A7F742B77AAC52FEB6B621E9F35 ]] \
        || die "unexpected Docker RPM signing key"
    $SUDO rpm --import "$tmp/docker.gpg"
    $SUDO dnf config-manager --add-repo "$repo/docker-ce.repo"
    remove_conflicts dnf
    $SUDO dnf -y install "${packages[@]}"
}

# --- Start and verify --------------------------------------------------------

log "Installing Docker Engine on ${PRETTY_NAME:-$ID} ($arch)"
case "$ID" in
    ubuntu|debian) install_apt ;;
    rhel) install_rhel ;;
esac

$SUDO systemctl enable --now docker
$SUDO docker --host unix:///var/run/docker.sock version
$SUDO docker buildx version
$SUDO docker compose version
log "Docker Engine is running and enabled at boot"
