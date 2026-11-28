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

# GPT data starts at LBA 2048. sfdisk aligns the partition end to a 1 MiB
# boundary, so the ext4 image takes the partition size from the table instead
# of assuming that it fills the disk.
disk="$work/$profile.img"
filesystem="$work/root.ext4"
container="$output/$profile.extents.gz"
truncate -s "${size_mib}M" "$disk"
printf 'label: gpt\nlabel-id: %s\nunit: sectors\n\nstart=2048, type=linux, uuid=%s\n' \
    "$disk_id" "$part_id" | sfdisk --quiet --no-reread --no-tell-kernel "$disk"
sfdisk --json "$disk" > "$work/partition-table.json"
partition_sectors=$(python3 - "$work/partition-table.json" <<'PY'
import json
import sys

with open(sys.argv[1]) as handle:
    table = json.load(handle)['partitiontable']
partition, = table['partitions']
assert table['label'] == 'gpt' and table['sectorsize'] == 512 and partition['start'] == 2048
print(partition['size'])
PY
)
sfdisk --verify "$disk"
# Lazy initialization keeps the untouched block groups as holes. The guest
# initializes an inode table when it first writes to that group.
truncate -s "$((partition_sectors * 512))" "$filesystem"
"${root_cmd[@]}" mkfs.ext4 -q -F -b 4096 -m 0 -U "$fs_id" -L "$profile" \
    -E "nodiscard,lazy_itable_init=1,lazy_journal_init=1,hash_seed=$fs_id" -d "$rootfs" "$filesystem"
e2fsck -fn "$filesystem"
# Copy only the filesystem's data extents into the disk; reading the empty
# 128 GiB part would dominate the build.
python3 "$hish/seed-container.py" place "$filesystem" "$disk" $((2048 * 512))
rm -f "$filesystem"
sfdisk --verify "$disk"

rm -f "$output/$profile.img.gz"
python3 "$hish/seed-container.py" pack "$disk" "$container"
python3 "$hish/seed-container.py" verify "$container" "$disk"
gzip -t "$container"
mv -- "$disk" "$output/$profile.img"
allocated_mib=$(du -m "$output/$profile.img" | cut -f1)
(( allocated_mib < 64 )) ||
    { printf 'the seed disk occupies %s MiB; the build did not stay sparse\n' "$allocated_mib" >&2; exit 1; }
sfdisk --json "$output/$profile.img" > "$output/partition-table.json"
(cd "$output" && sha256sum "$profile.extents.gz" > SHA256SUMS)
echo "== seed disk: $output/$profile.extents.gz =="
