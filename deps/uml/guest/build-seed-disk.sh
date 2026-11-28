#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Build the HiSH Alpine seed disk with the shared guest-disk helpers of
# uml-ohos (tools/rootfs/guest-disk.sh: GPT + ext4 image, sparse, gzipped).
#
# Usage: bash deps/uml/guest/build-seed-disk.sh UML_OHOS_WS ALPINE_MINIROOTFS_TARBALL NEW_OUTPUT_DIR OPENRC_PACKAGES_DIR
#
# Correct invocation (build machine, any directory):
#   bash deps/uml/guest/build-seed-disk.sh .temp/uml-ohos \
#       .temp/uml-ohos/.build/hish/inputs/alpine-minirootfs-3.24.4-aarch64.tar.gz \
#       .temp/uml-ohos/.build/hish/disk .temp/uml-ohos/.build/hish/inputs
# Output: NEW_OUTPUT_DIR/hish-alpine.img.gz
#         (staged as feature/hish_main/src/main/resources/rawfile/vm/uml/hish-alpine.img.gz)
#
# The disk holds the Alpine base system and this directory's alpine-init as
# /init, the PID 1 the kernel starts on a direct root boot.
# The tarball is checked against alpine-arm64.sha256; the OpenRC packages are
# installed offline with the guest's own apk under qemu-aarch64. Needs root or
# passwordless sudo (rootfs ownership), tar, sfdisk, mkfs.ext4, e2fsck, gzip
# and qemu-aarch64.
set -euo pipefail

if (( $# != 4 )); then
    printf 'usage: %s UML_OHOS_WS ALPINE_MINIROOTFS_TARBALL NEW_OUTPUT_DIR OPENRC_PACKAGES_DIR\n' "$0" >&2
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
packages=$(realpath -- "$4")
echo "== seed disk: $profile =="
begin_guest_disk "$profile" "$3"
install_alpine_rootfs "$base" "$hish/alpine-arm64.sha256"
# The minirootfs points apk at dl-cdn.alpinelinux.org; the guest installs from
# the Aliyun mirror instead. The branch follows the pinned tarball name
# (alpine-minirootfs-3.24.4-aarch64.tar.gz -> v3.24).
alpine_branch=v$(sed -E 's/^alpine-minirootfs-([0-9]+\.[0-9]+)\..*$/\1/' <<<"$(basename "$base")")
printf '%s\n' \
    "https://mirrors.aliyun.com/alpine/$alpine_branch/main" \
    "https://mirrors.aliyun.com/alpine/$alpine_branch/community" |
    "${root_cmd[@]}" tee "$rootfs/etc/apk/repositories" > /dev/null
# The minirootfs names the machine localhost; the guest shows hish like the
# QEMU engine. alpine-init applies it when it runs as PID 1.
printf 'hish\n' | "${root_cmd[@]}" tee "$rootfs/etc/hostname" > /dev/null
# OpenRC is installed but left disabled at boot like the QEMU image: our init
# starts the shell directly, and rc-start runs the runlevels on demand.
"${root_cmd[@]}" qemu-aarch64 -L "$rootfs" "$rootfs/sbin/apk" \
    --root "$rootfs" --arch aarch64 --allow-untrusted --no-scripts --no-network \
    add "$packages"/openrc-*.apk "$packages"/openrc-user-*.apk "$packages"/libcap2-*.apk \
    "$packages"/ifupdown-ng-*.apk "$packages"/bridge-*.apk
"${root_cmd[@]}" install -D -m 0755 "$hish/rc-start" "$rootfs/sbin/rc-start"
# The QEMU default runlevel starts networking; DHCP matches the slirp lease.
"${root_cmd[@]}" install -D -m 0644 "$hish/interfaces" "$rootfs/etc/network/interfaces"
"${root_cmd[@]}" install -d -m 0755 "$rootfs/etc/runlevels/default"
"${root_cmd[@]}" ln -sfn /etc/init.d/networking "$rootfs/etc/runlevels/default/networking"
"${root_cmd[@]}" install -D -m 0755 "$hish/alpine-init" "$rootfs/init"
# Direct root boot executes /init; the kernel panics without it.
test -x "$rootfs/init"
# Same login message the QEMU image shows; alpine-init clears the kernel log
# and prints this before it starts the shell.
"${root_cmd[@]}" install -D -m 0644 "$hish/motd" "$rootfs/etc/motd"
# apk writes the invocation path (a random mktemp directory) and the wall clock
# into this log. Neither belongs in the shipped image, and both change every
# build.
"${root_cmd[@]}" rm -f "$rootfs/var/log/apk.log"
# install(1) stamps the files it writes with the current time. Normalize every
# inode mtime to the build epoch so two builds of the same inputs produce the
# same ext4 image; mke2fs itself takes its own timestamps from
# SOURCE_DATE_EPOCH.
epoch=${SOURCE_DATE_EPOCH:-$(git -C "$uml_ws" log -1 --format=%ct)}
"${root_cmd[@]}" find "$rootfs" -exec touch -h -d "@$epoch" {} +
record_alpine_disk_inputs "$base"
write_guest_disk "$profile" "$size_mib" "$disk_id" "$part_id" "$fs_id"

test -s "$output/$profile.img.gz"
gzip -t "$output/$profile.img.gz"
echo "== seed disk: $output/$profile.img.gz =="
