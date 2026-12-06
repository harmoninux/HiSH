#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Shared assembly of a HiSH guest seed disk: a 128 GiB sparse raw disk with one
# GPT partition holding an ext4 filesystem, packed into the extent container
# that the app materializes on first launch.
#
# Sourced by build-seed-disk.sh and build-debian-seed.sh after
# begin_guest_disk, which defines root_cmd[] and the rootfs/work/output
# directories. The caller passes all identifiers explicitly.
#
# Output, under OUTPUT_DIR:
#   PROFILE.extents.gz    non-zero extents of the disk (the shipped seed)
#   PROFILE.img           the sparse source, kept for acceptance checks
#   partition-table.json  the GPT layout
#   SHA256SUMS            checksum of the extent container

build_hish_disk() {
    local profile=$1 size_mib=$2 disk_id=$3 part_id=$4 fs_id=$5
    local rootfs=$6 output=$7 work=$8 container_script=$9
    local disk="$work/$profile.img"
    local filesystem="$work/root.ext4"
    local container="$output/$profile.extents.gz"
    local partition_sectors

    # GPT data starts at LBA 2048. sfdisk aligns the partition end to a 1 MiB
    # boundary, so the ext4 image takes the partition size from the table
    # instead of assuming that it fills the disk.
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
    python3 "$container_script" place "$filesystem" "$disk" $((2048 * 512))
    rm -f "$filesystem"
    sfdisk --verify "$disk"

    rm -f "$output/$profile.img.gz"
    python3 "$container_script" pack "$disk" "$container"
    python3 "$container_script" verify "$container" "$disk"
    gzip -t "$container"
    mv -- "$disk" "$output/$profile.img"
    sfdisk --json "$output/$profile.img" > "$output/partition-table.json"
    (cd "$output" && sha256sum "$profile.extents.gz" > SHA256SUMS)
    echo "== seed disk: $container =="
}
