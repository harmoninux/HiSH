#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Build the HiSH Alpine seed and pack its non-zero extents.
#
# The guest disk is 128 GiB like the QEMU root filesystem. It is built as a
# sparse raw disk; only its data extents are packed into a gzip container
# (seed-container.py). The app materializes the container into a 128 GiB
# sparse file on first launch, so the HAP and the phone never store the empty
# part of the disk.
#
# Usage: bash deps/uml/guest/build-seed-disk.sh UML_OHOS_WS ALPINE_MINIROOTFS_TARBALL NEW_OUTPUT_DIR OPENRC_PACKAGES_DIR
#
# Correct invocation (build machine, any directory):
#   bash deps/uml/guest/build-seed-disk.sh .temp/uml-ohos \
#       .temp/uml-ohos/.build/hish/inputs/alpine-minirootfs-3.24.4-aarch64.tar.gz \
#       .temp/uml-ohos/.build/hish/disk .temp/uml-ohos/.build/hish/inputs
# Output: NEW_OUTPUT_DIR/hish-alpine.extents.gz
#         (staged as feature/hish_main/src/main/resources/rawfile/vm/uml/hish-alpine.extents.gz)
#         NEW_OUTPUT_DIR/hish-alpine.img is the sparse source, kept for
#         acceptance checks.
#
# The disk holds the Alpine base system and this directory's alpine-init as
# /init, the PID 1 the kernel starts on a direct root boot.
# The tarball is checked against alpine-arm64.sha256; the OpenRC packages are
# installed offline with the guest's own apk under qemu-aarch64. Needs root or
# passwordless sudo (rootfs ownership), tar, sfdisk, mkfs.ext4, e2fsck, gzip,
# python3 and qemu-aarch64.
set -euo pipefail

if (( $# != 4 )); then
    printf 'usage: %s UML_OHOS_WS ALPINE_MINIROOTFS_TARBALL NEW_OUTPUT_DIR OPENRC_PACKAGES_DIR\n' "$0" >&2
    exit 2
fi

hish=$(cd -- "$(dirname -- "$0")" && pwd -P)
uml_ws=$(realpath -- "$1")
source "$uml_ws/tools/rootfs/guest-disk.sh"

# HiSH identifiers: a persistent 128 GiB disk. The app materializes the seed
# into a sparse file once; the same file is reused by every later boot.
profile=hish-alpine
size_mib=131072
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
# The guest clock already matches the host wall time; only the displayed
# offset needs a zone. Default to UTC+8 (Asia/Shanghai) so a session without
# a device timezone still shows +8, the timezone the launcher falls back to;
# the launcher overrides this per boot with TZ=<device zone> on the kernel
# command line, which the kernel hands to init's environment. musl reads
# /etc/TZ when TZ is unset and resolves the name through the tzdata package;
# /etc/localtime covers libc variants that look there instead.
"${root_cmd[@]}" ln -sfn /usr/share/zoneinfo/Asia/Shanghai "$rootfs/etc/localtime"
printf 'Asia/Shanghai\n' | "${root_cmd[@]}" tee "$rootfs/etc/TZ" > /dev/null
# OpenRC is installed but left disabled at boot like the QEMU image: our init
# starts the shell directly, and rc-start runs the runlevels on demand.
"${root_cmd[@]}" qemu-aarch64 -L "$rootfs" "$rootfs/sbin/apk" \
    --root "$rootfs" --arch aarch64 --allow-untrusted --no-scripts --no-network \
    add "$packages"/openrc-*.apk "$packages"/openrc-user-*.apk "$packages"/libcap2-*.apk \
    "$packages"/ifupdown-ng-*.apk "$packages"/bridge-*.apk "$packages"/tzdata-*.apk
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
# Timezone acceptance, run with the guest's own busybox. The shipped default
# must resolve to UTC+8 without any environment, and a device zone passed as
# TZ= must resolve through the same zoneinfo (Etc/GMT-3 is a fixed +3, no DST).
# env -u TZ keeps the build host's zone out; qemu -L falls back to host paths
# only when the guest path is absent, and /etc/localtime, /etc/TZ and the
# zoneinfo files all exist in the rootfs by the time this runs.
default_offset=$(env -u TZ qemu-aarch64 -L "$rootfs" "$rootfs/bin/busybox" date '+%z')
[[ $default_offset == +0800 ]] ||
    { printf 'Alpine seed default offset is %s, expected +0800\n' "$default_offset" >&2; exit 1; }
follow_offset=$(env TZ=Etc/GMT-3 qemu-aarch64 -L "$rootfs" "$rootfs/bin/busybox" date '+%z')
[[ $follow_offset == +0300 ]] ||
    { printf 'Alpine seed TZ=Etc/GMT-3 offset is %s, expected +0300\n' "$follow_offset" >&2; exit 1; }
# install(1) stamps the files it writes with the current time. Normalize every
# inode mtime to the build epoch so two builds of the same inputs produce the
# same ext4 image; mke2fs itself takes its own timestamps from
# SOURCE_DATE_EPOCH.
epoch=${SOURCE_DATE_EPOCH:-$(git -C "$uml_ws" log -1 --format=%ct)}
"${root_cmd[@]}" find "$rootfs" -exec touch -h -d "@$epoch" {} +
record_alpine_disk_inputs "$base"

source "$hish/build-disk.sh"
build_hish_disk "$profile" "$size_mib" "$disk_id" "$part_id" "$fs_id" "$rootfs" "$output" "$work" \
    "$hish/seed-container.py"
allocated_mib=$(du -m "$output/$profile.img" | cut -f1)
(( allocated_mib < 64 )) ||
    { printf 'the seed disk occupies %s MiB; the build did not stay sparse\n' "$allocated_mib" >&2; exit 1; }
