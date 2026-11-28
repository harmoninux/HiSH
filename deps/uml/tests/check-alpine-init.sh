#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Host check for deps/uml/guest/alpine-init: PID 1 mounts the API filesystems,
# answers a shutdown request while its login shell is busy, and mounts the
# HostFS slots as configured.
# See check_alpine_init.py for the method.
#
# Usage: bash deps/uml/tests/check-alpine-init.sh [ALPINE_MINIROOTFS_TARBALL]
#   The tarball defaults to <UML_OHOS_WS>/.build/hish/inputs/<pinned name>
#   (UML_OHOS_WS defaults to <repo>/.temp/uml-ohos). It is checked against
#   guest/alpine-arm64.sha256: the check runs Alpine's own busybox.
#
# Needs root to run the guest as an unprivileged user (otherwise it runs as
# the current unprivileged user) and qemu-aarch64 (package qemu-user). The
# guest's mounts and poweroff fail with EPERM and leave the host alone.
# Any failure exits non-zero.
set -euo pipefail

here=$(cd -- "$(dirname -- "$0")" && pwd -P)
repo=$(cd -- "$here/../../.." && pwd -P)
uml_ws=${UML_OHOS_WS:-$repo/.temp/uml-ohos}
init_script="$repo/deps/uml/guest/alpine-init"
checksum="$repo/deps/uml/guest/alpine-arm64.sha256"
alpine=$(awk '{ print $2 }' "$checksum")
tarball=${1:-$uml_ws/.build/hish/inputs/$alpine}

[[ -f $tarball ]] || { printf 'missing Alpine minirootfs: %s\n' "$tarball" >&2; exit 1; }
printf '%s  %s\n' "$(awk '{ print $1 }' "$checksum")" "$tarball" | sha256sum --status -c -
command -v qemu-aarch64 > /dev/null ||
    { printf 'qemu-aarch64 is required (Debian/Ubuntu: apt install qemu-user)\n' >&2; exit 1; }

work=$(mktemp -d "${TMPDIR:-/tmp}/hish-init-check.XXXXXX")
trap 'chmod -R u+rwX -- "$work"; rm -rf -- "$work"' EXIT
# The unprivileged guest must be able to read the extracted tree.
chmod 755 "$work"
mkdir -- "$work/root"
# --no-same-owner keeps the tree readable for the unprivileged guest.
tar --no-same-owner -xzf "$tarball" -C "$work/root"

python3 "$here/check_alpine_init.py" "$init_script" "$work/root" "$(command -v qemu-aarch64)"
