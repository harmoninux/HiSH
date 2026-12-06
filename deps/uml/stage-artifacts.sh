#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Stage the HiSH UML engine artifacts built by deps/uml/build.sh into this
# repository, with checksum, ELF and contract acceptance assertions.
#
# Usage:
#   bash deps/uml/stage-artifacts.sh                    verify, then install
#   bash deps/uml/stage-artifacts.sh --update-manifest  rebuild artifacts.sha256 first
#
# Environment:
#   UML_OHOS_WS  uml-ohos checkout (default: <repo>/.temp/uml-ohos)
#   TOOL_HOME    HarmonyOS Command Line Tools (required unless READELF is set)
#   OHOS_NDK     NDK override (default: $TOOL_HOME/sdk/default/openharmony/native)
#   READELF      readelf override (default: the NDK's llvm-readelf)
#
# Inputs, under UML_OHOS_WS/.build/hish/:
#   kernel/vmlinux                            kernel ELF (the shell manifest build)
#   kernel/vmlinux.contract                   kernel identity from the same build
#   worker/libuml_shell_worker.so             gadget worker, GPL, loaded at runtime
#   worker-jit/libuml_shell_worker.so         AArch64 JIT worker, GPL, loaded at runtime
#   disk/alpine/hish-alpine.extents.gz         Alpine seed: non-zero extents
#                                             of the 128 GiB sparse disk
#   disk/debian/hish-debian.extents.gz         Debian seed: same layout
#
# Staged locations:
#   feature/hish_main/libs/arm64-v8a/libuml_kernel_image.so   shared HAR, used by both products
#   product/phone/libs/arm64-v8a/libuml_shell_worker.so       gadget worker
#   product/tablet/libs/arm64-v8a/libuml_shell_worker.so      AArch64 JIT worker (tablet and 2in1)
#     The HAP packs the HAR and the product module into one libs/arm64-v8a,
#     where the worker finds the kernel through its own path.
#   feature/hish_main/src/main/resources/rawfile/vm/uml/hish-alpine.extents.gz
#   feature/hish_main/src/main/resources/rawfile/vm/uml/hish-debian.extents.gz
#   deps/uml/abi/uml_worker_contract.h  generated: the worker's two contract
#     digests, compared with the strings the worker exports when it is loaded
set -euo pipefail

uml_dir=$(cd -- "$(dirname -- "$0")" && pwd -P)
repo=$(cd -- "$uml_dir/../.." && pwd -P)
uml_ws=${UML_OHOS_WS:-$repo/.temp/uml-ohos}
build="$uml_ws/.build/hish"
kernel_src="$build/kernel/vmlinux"
contract_src="$build/kernel/vmlinux.contract"
worker_src="$build/worker/libuml_shell_worker.so"
worker_jit_src="$build/worker-jit/libuml_shell_worker.so"
seed_src="$build/disk/alpine/hish-alpine.extents.gz"
debian_seed_src="$build/disk/debian/hish-debian.extents.gz"
manifest="$uml_dir/artifacts.sha256"

libs_dir="$repo/feature/hish_main/libs/arm64-v8a"
# One worker per product, by execution engine. Native libraries of a HAP
# module and of the shared HAR all land in the application's lib directory
# under the same name, so the worker must live in exactly one of them.
phone_libs="$repo/product/phone/libs/arm64-v8a"
tablet_libs="$repo/product/tablet/libs/arm64-v8a"
raw_dir="$repo/feature/hish_main/src/main/resources/rawfile/vm/uml"
contract_header="$uml_dir/abi/uml_worker_contract.h"

if [[ -z ${READELF:-} ]]; then
    : "${TOOL_HOME:?TOOL_HOME is not set. Install the HarmonyOS Command Line Tools and export TOOL_HOME (see deps/Makefile), or set READELF}"
    readelf_bin=${OHOS_NDK:-$(realpath -- "$TOOL_HOME")/sdk/default/openharmony/native}/llvm/bin/llvm-readelf
else
    readelf_bin=$READELF
fi
[[ -x $readelf_bin ]] || { printf 'readelf not found: %s\n' "$readelf_bin" >&2; exit 1; }

echo "== stage-artifacts: checking inputs =="
for input in "$kernel_src" "$contract_src" "$worker_src" "$worker_jit_src" "$seed_src" "$debian_seed_src"; do
    if [[ ! -f $input ]]; then
        printf 'missing build output: %s (run deps/uml/build.sh)\n' "$input" >&2
        exit 1
    fi
done
grep -Eq '^hostfs=1$' "$contract_src" ||
    { printf 'the kernel was built without HostFS: %s\n' "$contract_src" >&2; exit 1; }

echo "== stage-artifacts: ELF and gzip assertions =="
for image in "$kernel_src" "$worker_src" "$worker_jit_src"; do
    headers=$("$readelf_bin" -Whld "$image")
    grep -q 'Machine:.*AArch64' <<<"$headers" ||
        { printf 'not an AArch64 ELF: %s\n' "$image" >&2; exit 1; }
    if grep -Eq '\(TEXTREL\)|^[[:space:]]+LOAD.*RWE' <<<"$headers"; then
        printf 'unsupported executable mapping or relocation in %s\n' "$image" >&2
        exit 1
    fi
done
for seed in "$seed_src" "$debian_seed_src"; do
    gzip -t "$seed"
done
# 137438953472 is hish::UmlDiskBytes in
# feature/hish_main/src/main/cpp/include/uml_disk.hpp; the launcher refuses a
# container built for another size.
python3 "$uml_dir/guest/seed-container.py" check "$seed_src" --expect-size 137438953472
python3 "$uml_dir/guest/seed-container.py" check "$debian_seed_src" --expect-size 137438953472
python3 "$uml_dir/guest/seed-container.py" verify "$seed_src" "$build/disk/alpine/hish-alpine.img"
python3 "$uml_dir/guest/seed-container.py" verify "$debian_seed_src" "$build/disk/debian/hish-debian.img"
for worker in "$worker_src" "$worker_jit_src"; do
    "$readelf_bin" -W --dyn-syms "$worker" | grep -Eq ' UmlWorkerRun$' ||
        { printf 'UmlWorkerRun is not exported by %s\n' "$worker" >&2; exit 1; }
done
# Exactly one worker carries the AArch64 JIT engine, and it is the tablet one.
grep -aq 'UML_A64_ENGINE=jit' "$worker_src" &&
    { printf 'the gadget worker carries the AArch64 JIT engine: %s\n' "$worker_src" >&2; exit 1; }
grep -aq 'UML_A64_ENGINE=jit' "$worker_jit_src" ||
    { printf 'the tablet worker carries no AArch64 JIT engine: %s\n' "$worker_jit_src" >&2; exit 1; }

echo "== stage-artifacts: worker contract =="
# The worker embeds four identities. The launch digest covers the uml-ohos
# headers it was built against, the imports digest the kernel it was configured
# with, the bridge identity pins the kernel/runtime ABI version and
# fingerprint, and the renderer marks the display backend it carries. All four
# must match what HiSH consumes: the ABI mirror in deps/uml/abi is
# layout-checked against these same launch headers. The bridge identity is
# checked here and not at load time because the kernel and both workers are
# packaged together; the imports digest alone cannot tell bridge ABI 28 from
# 29, which share the same import set.
contract_build=$(mktemp -d "${TMPDIR:-/tmp}/hish-launch-contract.XXXXXX")
trap 'rm -rf -- "$contract_build"' EXIT
launch_from_headers=$(cmake -S "$uml_dir/launch-contract" -B "$contract_build" \
    -DLAUNCH_SESSION="$uml_ws/runtime/session" 2>&1 | sed -n 's/^-- UML_LAUNCH_SHA256=//p')
expected_imports=$(sed -n 's/^imports_sha256=//p' "$contract_src")
expected_bridge_version=$(sed -n 's/^bridge_abi_version=//p' "$contract_src")
expected_bridge_fingerprint=$(sed -n 's/^bridge_abi_fingerprint=//p' "$contract_src")
if [[ ! $expected_bridge_version =~ ^[0-9]+$ || ! $expected_bridge_fingerprint =~ ^0x[0-9a-f]+$ ]]; then
    printf 'the kernel contract carries no bridge ABI identity: %s\n' "$contract_src" >&2
    exit 1
fi
expected_bridge="${expected_bridge_version}U:${expected_bridge_fingerprint}ULL"
launch_in_worker=
imports_in_worker=
bridge_in_worker=
for worker in "$worker_src" "$worker_jit_src"; do
    worker_strings=$("$readelf_bin" -Wp .rodata "$worker")
    identity() {
        sed -n -E "s/^ *\[[[:space:]]*[0-9a-fA-F]+\] +$1=([a-z0-9]+)\$/\1/p" <<<"$worker_strings"
    }
    launch=$(identity UML_LAUNCH_SHA256)
    imports=$(identity UML_KERNEL_IMPORTS_SHA256)
    renderer=$(identity UML_WORKER_RENDERER)
    bridge=$(sed -n -E 's/^ *\[[[:space:]]*[0-9a-fA-F]+\] +UML_BRIDGE_ABI=([0-9]+U:0x[0-9a-f]+ULL)$/\1/p' \
        <<<"$worker_strings")
    if [[ -z $launch || -z $imports || -z $renderer || -z $bridge ]]; then
        printf 'the worker does not export its launch, imports, bridge and renderer identities: %s\n' "$worker" >&2
        exit 1
    fi
    if [[ $launch != "$launch_from_headers" ]]; then
        printf 'worker launch contract %s does not match the uml-ohos headers (%s): %s\n' \
            "$launch" "$launch_from_headers" "$worker" >&2
        exit 1
    fi
    if [[ $imports != "$expected_imports" ]]; then
        printf 'worker imports %s do not match %s: %s\n' "$imports" "$contract_src" "$worker" >&2
        exit 1
    fi
    if [[ $bridge != "$expected_bridge" ]]; then
        printf 'worker bridge ABI %s does not match %s (%s): %s\n' \
            "$bridge" "$expected_bridge" "$contract_src" "$worker" >&2
        exit 1
    fi
    if [[ $renderer != none ]]; then
        printf 'HiSH consumes a worker without a display backend, found renderer %s: %s\n' \
            "$renderer" "$worker" >&2
        exit 1
    fi
    # Both workers serve the same session interface; the contract header
    # describes that interface, so the two must agree.
    if [[ -n $launch_in_worker ]]; then
        if [[ $launch != "$launch_in_worker" || $imports != "$imports_in_worker" ||
                $bridge != "$bridge_in_worker" ]]; then
            printf 'the gadget and JIT workers carry different contracts\n' >&2
            exit 1
        fi
    fi
    launch_in_worker=$launch
    imports_in_worker=$imports
    bridge_in_worker=$bridge
done

if [[ ${1:-} == --update-manifest ]]; then
    echo "== stage-artifacts: updating manifest =="
    uml_commit=$(git -C "$uml_ws" rev-parse HEAD)
    if [[ -n $(git -C "$uml_ws" status --porcelain) ]]; then
        uml_commit+=" (dirty)"
    fi
    {
        printf '# uml-ohos commit: %s\n' "$uml_commit"
        sha256sum "$kernel_src" "$worker_src" "$worker_jit_src" "$seed_src" "$debian_seed_src" |
            sed "s|$build/|uml-ohos:.build/hish/|"
    } > "$manifest"
    echo "manifest written: $uml_dir/artifacts.sha256"
fi

echo "== stage-artifacts: verifying manifest =="
(cd "$uml_ws" && sed "s|uml-ohos:|./|" "$manifest" | grep -v '^#' | sha256sum -c -)

echo "== stage-artifacts: installing =="
install_if_changed() {
    if ! cmp -s "$1" "$2"; then
        install -D -m 644 "$1" "$2"
    fi
}
# The kernel stays with the shared HAR: at run time the HAR and the product
# module all unpack into the application's single native library directory,
# where the worker finds the kernel next to itself.
install_if_changed "$kernel_src" "$libs_dir/libuml_kernel_image.so"
# The worker belongs to one product only; a leftover copy in the shared HAR
# would be packed into both HAPs and collide with the product one.
rm -f "$libs_dir/libuml_shell_worker.so"
install_if_changed "$worker_src" "$phone_libs/libuml_shell_worker.so"
install_if_changed "$worker_jit_src" "$tablet_libs/libuml_shell_worker.so"
rm -f "$raw_dir/hish-alpine.img.gz" "$raw_dir/hish-debian.img.gz"
install_if_changed "$seed_src" "$raw_dir/hish-alpine.extents.gz"
install_if_changed "$debian_seed_src" "$raw_dir/hish-debian.extents.gz"

contract_text=$(printf '/* SPDX-License-Identifier: MIT\n * Generated by deps/uml/stage-artifacts.sh from the staged uml-ohos workers; do not edit.\n *\n * Contract identities of the staged uml-ohos shell workers (gadget on phone,\n * AArch64 JIT on tablet and 2in1). napi_uml.cpp compares them with the strings\n * the loaded worker exports and refuses a worker built against other launch\n * headers or kernel imports.\n */\n#define HISH_UML_LAUNCH_SHA256 "%s"\n#define HISH_UML_IMPORTS_SHA256 "%s"\n' \
    "$launch_in_worker" "$imports_in_worker")
if [[ $(cat "$contract_header" 2>/dev/null || true) != "$contract_text" ]]; then
    printf '%s\n' "$contract_text" > "$contract_header"
    echo "contract header written: $uml_dir/abi/uml_worker_contract.h"
fi

# The worker resolves the kernel ELF next to itself (dladdr). They are staged
# into different modules, but the HAP packs both into libs/arm64-v8a, which is
# the directory the worker runs from; check-artifacts verifies that merge.
[[ -f $libs_dir/libuml_kernel_image.so && -f $phone_libs/libuml_shell_worker.so &&
    -f $tablet_libs/libuml_shell_worker.so ]] ||
    { printf 'kernel and both product workers must be staged\n' >&2; exit 1; }
echo "stage-artifacts OK"
