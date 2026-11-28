#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Host checks for the pure logic of the HiSH UML launcher (engine=uml).
# Build-machine only; nothing here is packed into the HAP.
#
# Usage: bash feature/hish_main/src/main/cpp/tests/check.sh [UML_OHOS_WS | none]
#   UML_OHOS_WS  uml-ohos workspace whose launch headers the ABI mirror in
#                deps/uml/abi must match (default: <repo>/.temp/uml-ohos).
#                Pass "none" to skip the layout check.
#
# Stages: console input filter -> mconsole client -> shutdown ladder ->
# launch request and worker contract (stub workers) -> ABI layout mirror.
# Any failure exits non-zero.
set -euo pipefail

here=$(cd -- "$(dirname -- "$0")" && pwd -P)
cpp=$here/..
repo=$(cd -- "$cpp/../../../../.." && pwd -P)
uml_ws=${1:-${UML_OHOS_WS:-$repo/.temp/uml-ohos}}
cxx=${CXX:-c++}
cc=${CC:-cc}

out=$(mktemp -d "${TMPDIR:-/tmp}/hish-uml-check.XXXXXX")
trap 'rm -rf -- "$out"' EXIT

# Host build flags differ from the NDK ones (no hilog, glibc); -Werror keeps
# the production headers warning-free on both.
common=(-std=c++17 -O2 -Wall -Wextra -Werror -pthread -I"$cpp")

echo "== uml checks: console filter, mconsole client, shutdown ladder =="
for check in check_uml_console_filter check_uml_mconsole check_uml_shutdown; do
    "$cxx" "${common[@]}" -o "$out/$check" "$here/$check.cpp"
    "$out/$check"
done

echo "== uml checks: launch request and worker contract =="
# Stub workers: matching contract, foreign launch digest, entry symbol absent.
"$cc" -std=c11 -shared -fPIC -DSTUB_ENTRY=1 -DSTUB_LAUNCH=\"$(printf 'a%.0s' {1..64})\" \
    -DSTUB_IMPORTS=\"$(printf 'b%.0s' {1..64})\" -o "$out/libgood.so" "$here/stub_worker.c"
"$cc" -std=c11 -shared -fPIC -DSTUB_ENTRY=1 -DSTUB_LAUNCH=\"$(printf 'c%.0s' {1..64})\" \
    -DSTUB_IMPORTS=\"$(printf 'b%.0s' {1..64})\" -o "$out/libother.so" "$here/stub_worker.c"
"$cc" -std=c11 -shared -fPIC -DSTUB_ENTRY=0 -DSTUB_LAUNCH=\"$(printf 'a%.0s' {1..64})\" \
    -DSTUB_IMPORTS=\"$(printf 'b%.0s' {1..64})\" -o "$out/libmissing.so" "$here/stub_worker.c"
"$cxx" "${common[@]}" -I"$repo/deps/uml/abi" -o "$out/check_uml_launch" "$here/check_uml_launch.cpp"
"$out/check_uml_launch" "$out"

echo "== uml checks: built-in disk materialization =="
seed_dir="$out/seed"
mkdir -p "$seed_dir"
truncate -s 64M "$seed_dir/seed.img"
printf 'hish-disk-check-one' | dd of="$seed_dir/seed.img" bs=1 seek=1048576 conv=notrunc status=none
printf 'hish-disk-check-two' | dd of="$seed_dir/seed.img" bs=1 seek=33554432 conv=notrunc status=none
python3 "$repo/deps/uml/guest/seed-container.py" pack "$seed_dir/seed.img" "$seed_dir/seed.extents.gz" > /dev/null
"$cxx" "${common[@]}" -I"$cpp/include" -o "$out/check_uml_disk" \
    "$here/check_uml_disk.cpp" "$cpp/uml_disk.cpp" -lz
"$out/check_uml_disk" "$seed_dir/seed.extents.gz" "$seed_dir/seed.img" 67108864 "$seed_dir/work"

if [[ $uml_ws != none ]]; then
    echo "== uml checks: ABI mirror against $uml_ws =="
    "$cxx" "${common[@]}" -I"$repo/deps/uml/abi" -I"$uml_ws/runtime/session" \
        -o "$out/check_uml_abi_layout" "$here/check_uml_abi_layout.cpp"
    "$out/check_uml_abi_layout"
fi

echo "uml launcher host checks OK"
