#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Build the HiSH Debian seed and pack its non-zero extents.
#
# The guest disk is 128 GiB like the Alpine seed. It is built as a sparse raw
# disk; only its data extents are packed into a gzip container
# (seed-container.py). The app materializes the container into a 128 GiB
# sparse file on first launch, so the HAP and the phone never store the empty
# part of the disk.
#
# Usage: bash deps/uml/guest/build-debian-seed.sh \
#     UML_OHOS_WS DEBIAN_ROOTFS_TARBALL NEW_OUTPUT_DIR BUSYBOX_STATIC_DEB
#
# The rootfs is the Debian 13 (trixie) slim arm64 tarball published by the
# debuerreotype artifacts; debian-arm64.sha256 pins it. busybox-static provides
# ip, udhcpc, hostname and the shutdown applets that the Debian base image
# lacks; the same package and checksum are used by the uml-ohos guest tools.
# Output: NEW_OUTPUT_DIR/hish-debian.extents.gz
#         (staged as feature/hish_main/src/main/resources/rawfile/vm/uml/hish-debian.extents.gz)
#         NEW_OUTPUT_DIR/hish-debian.img is the sparse source, kept for
#         acceptance checks.
#
# Needs root or passwordless sudo (rootfs ownership), tar, ar, sfdisk,
# mkfs.ext4, e2fsck, gzip and python3.
set -euo pipefail

if (( $# != 4 )); then
    printf 'usage: %s UML_OHOS_WS DEBIAN_ROOTFS_TARBALL NEW_OUTPUT_DIR BUSYBOX_STATIC_DEB\n' "$0" >&2
    exit 2
fi

hish=$(cd -- "$(dirname -- "$0")" && pwd -P)
uml_ws=$(realpath -- "$1")
source "$uml_ws/tools/rootfs/guest-disk.sh"

# HiSH identifiers: a persistent 128 GiB disk. The app materializes the seed
# into a sparse file once; the same file is reused by every later boot.
profile=hish-debian
size_mib=131072
disk_id=9f6d8e21-3a4c-4b5d-8e17-c2a9d40b6172
part_id=4b7c6d90-2e1f-4a3b-9c05-8d1e2f3a4b5c
fs_id=5c8d7e01-3f20-4b4c-9d16-9e2f304b5c6d

base=$(realpath -- "$2")
busybox=$(realpath -- "$4")
echo "== seed disk: $profile =="
begin_guest_disk "$profile" "$3"
verify_rootfs_archive "$base" "$hish/debian-arm64.sha256"
"${root_cmd[@]}" tar --numeric-owner -xzpf "$base" -C "$rootfs"

# The debuerreotype slim tarball ships /var/lib/apt/lists leftovers from its
# own build mirror: a stale trixie InRelease and 0-byte Packages.lz4
# placeholders. On first apt update apt Hits the stale InRelease, skips
# refetching those indexes, and fails LZ4-decompressing the empty files
# (observed as LZ4F "Unexpected end of file"). Start clean; apt recreates
# what it needs under lists/partial.
"${root_cmd[@]}" rm -rf "$rootfs/var/lib/apt/lists"
"${root_cmd[@]}" install -d -m 0755 "$rootfs/var/lib/apt/lists/partial"
leftovers=$(ls -A "$rootfs/var/lib/apt/lists" | grep -v '^partial$' || true)
[[ -z $leftovers ]] ||
    { printf 'apt list leftovers survived the purge: %s\n' "$leftovers" >&2; exit 1; }

# busybox-static is the standalone applet set. Debian slim ships no iproute2,
# DHCP client, hostname or poweroff; the init uses busybox for all of them.
printf '%s  %s\n' c833be48abfa16bc19c4966ec93e289ff1ce5d2f1476cad3a57bd105378cd15c "$busybox" |
    sha256sum -c -
ar p "$busybox" data.tar.xz | tar -xJOf - ./usr/bin/busybox > "$work/busybox"
"${root_cmd[@]}" install -D -m 0755 "$work/busybox" "$rootfs/usr/bin/busybox"
# mconsole poweroff executes /sbin/poweroff; busybox dispatches by argv[0] and
# signals PID 1, which debian-init turns into the shutdown sequence.
for applet in poweroff reboot halt; do
    "${root_cmd[@]}" ln -sfn /usr/bin/busybox "$rootfs/usr/sbin/$applet"
done

"${root_cmd[@]}" install -D -m 0755 "$hish/debian-init" "$rootfs/init"
"${root_cmd[@]}" install -D -m 0755 "$hish/udhcpc.script" "$rootfs/usr/share/hish/udhcpc.script"
"${root_cmd[@]}" install -D -m 0644 "$hish/motd-debian" "$rootfs/etc/motd"
# The slim image names the machine debuerreotype; the guest shows hish like the
# QEMU and Alpine images.
printf 'hish\n' | "${root_cmd[@]}" tee "$rootfs/etc/hostname" > /dev/null
printf '127.0.0.1 localhost\n127.0.1.1 hish\n::1 localhost ip6-localhost ip6-loopback\n' |
    "${root_cmd[@]}" tee "$rootfs/etc/hosts" > /dev/null
# The image points apt at deb.debian.org. Packages are installed from the
# Aliyun mirror; the archive keyring and its signature stay unchanged.
"${root_cmd[@]}" tee "$rootfs/etc/apt/sources.list.d/debian.sources" > /dev/null <<'SOURCES'
Types: deb
URIs: http://mirrors.aliyun.com/debian
Suites: trixie trixie-updates
Components: main
Signed-By: /usr/share/keyrings/debian-archive-keyring.pgp

Types: deb
URIs: http://mirrors.aliyun.com/debian-security
Suites: trixie-security
Components: main
Signed-By: /usr/share/keyrings/debian-archive-keyring.pgp
SOURCES

# The guest clock already matches the host wall time; only the displayed
# offset needs a zone. Default to UTC+8 (Asia/Shanghai) so a session without
# a device timezone still shows +8, the timezone the launcher falls back to;
# the launcher overrides this per boot with TZ=<device zone> on the kernel
# command line, which the kernel hands to init's environment. tzdata ships in
# the slim base: glibc resolves /etc/localtime, and /etc/timezone keeps the
# Debian convention.
test -e "$rootfs/usr/share/zoneinfo/Asia/Shanghai" ||
    { printf 'the Debian rootfs carries no zoneinfo for Asia/Shanghai\n' >&2; exit 1; }
"${root_cmd[@]}" ln -sfn /usr/share/zoneinfo/Asia/Shanghai "$rootfs/etc/localtime"
printf 'Asia/Shanghai\n' | "${root_cmd[@]}" tee "$rootfs/etc/timezone" > /dev/null

# Direct root boot executes /init; the kernel panics without it.
test -x "$rootfs/init"
# The login shell and apt must exist; a partial rootfs extraction would leave
# a seed that boots to a broken prompt.
test -x "$rootfs/bin/bash"
test -x "$rootfs/usr/bin/apt"
test -x "$rootfs/usr/bin/busybox"
test -L "$rootfs/usr/sbin/poweroff"
# Timezone acceptance, run with the guest's own coreutils date. The shipped
# default must resolve to UTC+8 without any environment, and a device zone
# passed as TZ= must resolve through the same zoneinfo (Etc/GMT-3 is a fixed
# +3, no DST). env -u TZ keeps the build host's zone out; qemu -L falls back
# to host paths only when the guest path is absent, and /etc/localtime and the
# zoneinfo files exist in the rootfs by the time this runs.
default_offset=$(env -u TZ qemu-aarch64 -L "$rootfs" "$rootfs/usr/bin/date" '+%z')
[[ $default_offset == +0800 ]] ||
    { printf 'Debian seed default offset is %s, expected +0800\n' "$default_offset" >&2; exit 1; }
follow_offset=$(env TZ=Etc/GMT-3 qemu-aarch64 -L "$rootfs" "$rootfs/usr/bin/date" '+%z')
[[ $follow_offset == +0300 ]] ||
    { printf 'Debian seed TZ=Etc/GMT-3 offset is %s, expected +0300\n' "$follow_offset" >&2; exit 1; }

# install(1) stamps the files it writes with the current time. Normalize every
# inode mtime to the build epoch so two builds of the same inputs produce the
# same ext4 image; mke2fs itself takes its own timestamps from
# SOURCE_DATE_EPOCH.
epoch=${SOURCE_DATE_EPOCH:-$(git -C "$uml_ws" log -1 --format=%ct)}
"${root_cmd[@]}" find "$rootfs" -exec touch -h -d "@$epoch" {} +
awk -F ': ' '/^Package: / { name = $2 } /^Version: / { print name "\t" $2 }' \
    "$rootfs/var/lib/dpkg/status" | LC_ALL=C sort > "$output/debian-packages.tsv"
sha256sum "$base" "$busybox" > "$output/source.sha256"

source "$hish/build-disk.sh"
build_hish_disk "$profile" "$size_mib" "$disk_id" "$part_id" "$fs_id" "$rootfs" "$output" "$work" \
    "$hish/seed-container.py"
allocated_mib=$(du -m "$output/$profile.img" | cut -f1)
(( allocated_mib < 200 )) ||
    { printf 'the seed disk occupies %s MiB; the build did not stay sparse\n' "$allocated_mib" >&2; exit 1; }
