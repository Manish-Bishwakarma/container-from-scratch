#!/usr/bin/env bash
# Build a minimal Fedora root filesystem to use as the container's "/".
# Usage: sudo ./setup-rootfs.sh        (override location: ROOTFS=/path sudo -E ...)
set -euo pipefail

ROOTFS="${ROOTFS:-/container-fs}"
DNF=(dnf5 --installroot="$ROOTFS" --use-host-config --releasever="$(rpm -E %fedora)")

[[ $EUID -eq 0 ]] || { echo "Run as root: sudo $0" >&2; exit 1; }
command -v dnf5 >/dev/null || { echo "dnf5 not found (needs Fedora 41+)" >&2; exit 1; }
[[ -e "$ROOTFS/bin/bash" ]] && { echo "$ROOTFS already populated. Remove it first to rebuild."; exit 0; }

mkdir -p "$ROOTFS"

# Only what the exercises need: a shell, ls/cat/sleep, ps, hostname, mount.
"${DNF[@]}" -y --setopt=install_weak_deps=False --setopt=tsflags=nodocs \
    install bash coreutils procps-ng hostname util-linux-core

"${DNF[@]}" clean all || true   # the package cache lands inside the rootfs; drop it
mkdir -p "$ROOTFS/proc"         # mount point for the container's /proc (Stage 4)

echo "Rootfs ready at $ROOTFS ($(du -sh "$ROOTFS" | cut -f1))"
