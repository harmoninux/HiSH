#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Build the HiSH Alpine seed disk with the shared guest-disk helpers of
# uml-ohos (tools/rootfs/guest-disk.sh: GPT + ext4 image, sparse, gzipped).
#
# Usage: bash deps/uml/guest/build-seed-disk.sh UML_OHOS_WS ALPINE_MINIROOTFS_TARBALL NEW_OUTPUT_DIR
#
# Correct invocation (build machine, any directory):
#   bash deps/uml/guest/build-seed-disk.sh .temp/uml-ohos \
#       .temp/uml-ohos/.build/hish/inputs/alpine-minirootfs-3.24.4-aarch64.tar.gz \
#       .temp/uml-ohos/.build/hish/disk
# Output: NEW_OUTPUT_DIR/hish-alpine.img.gz
#         (staged as feature/hish_main/src/main/resources/rawfile/vm/uml/hish-alpine.img.gz)
#
# The disk holds the Alpine base system and this directory's alpine-init as
# /usr/local/sbin/uml-init, the entry the uml-ohos boot ramdisk switches to.
# The tarball is checked against alpine-arm64.sha256. Needs root or
# passwordless sudo (rootfs ownership), tar, sfdisk, mkfs.ext4, e2fsck, gzip.
set -euo pipefail

if (( $# != 3 )); then
    printf 'usage: %s UML_OHOS_WS ALPINE_MINIROOTFS_TARBALL NEW_OUTPUT_DIR\n' "$0" >&2
    exit 2
fi

hish=$(cd -- "$(dirname -- "$0")" && pwd -P)
uml_ws=$(realpath -- "$1")
source "$uml_ws/tools/rootfs/guest-disk.sh"

# HiSH identifiers: a persistent 1 GiB disk. The launcher expands the seed to
# this size once; the same file is reused by every later boot.
profile=hish-alpine
size_mib=1024
disk_id=d5d8822d-08e7-4849-812b-44cb1799991a
part_id=ccf51ed1-b13a-4135-bd60-1f464d8d6548
fs_id=d0f3d4e4-8528-45d6-8319-45e8dfdbdbdb

base=$(realpath -- "$2")
echo "== seed disk: $profile =="
begin_guest_disk "$profile" "$3"
install_alpine_rootfs "$base" "$hish/alpine-arm64.sha256"
"${root_cmd[@]}" install -D -m 0755 "$hish/alpine-init" "$rootfs/usr/local/sbin/uml-init"
record_alpine_disk_inputs "$base"
write_guest_disk "$profile" "$size_mib" "$disk_id" "$part_id" "$fs_id"

test -s "$output/$profile.img.gz"
gzip -t "$output/$profile.img.gz"
echo "== seed disk: $output/$profile.img.gz =="
