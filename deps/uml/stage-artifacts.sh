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
#   worker/libuml_shell_worker.so             uml-ohos shell worker, GPL, loaded at runtime
#   assets/hish-alpine-initramfs.cpio.gz      boot ramdisk
#   disk/hish-alpine.img.gz                   Alpine seed disk
#
# Staged locations:
#   feature/hish_main/libs/arm64-v8a/libuml_kernel_image.so   must sit next to the
#   feature/hish_main/libs/arm64-v8a/libuml_shell_worker.so   worker: it finds the
#     kernel through its own path
#   feature/hish_main/src/main/resources/rawfile/vm/uml/hish-alpine-initramfs.cpio.gz
#   feature/hish_main/src/main/resources/rawfile/vm/uml/hish-alpine.img.gz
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
initramfs_src="$build/assets/hish-alpine-initramfs.cpio.gz"
seed_src="$build/disk/hish-alpine.img.gz"
manifest="$uml_dir/artifacts.sha256"

libs_dir="$repo/feature/hish_main/libs/arm64-v8a"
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
for input in "$kernel_src" "$contract_src" "$worker_src" "$initramfs_src" "$seed_src"; do
    if [[ ! -f $input ]]; then
        printf 'missing build output: %s (run deps/uml/build.sh)\n' "$input" >&2
        exit 1
    fi
done
grep -Eq '^hostfs=1$' "$contract_src" ||
    { printf 'the kernel was built without HostFS: %s\n' "$contract_src" >&2; exit 1; }

echo "== stage-artifacts: ELF and gzip assertions =="
for image in "$kernel_src" "$worker_src"; do
    headers=$("$readelf_bin" -Whld "$image")
    grep -q 'Machine:.*AArch64' <<<"$headers" ||
        { printf 'not an AArch64 ELF: %s\n' "$image" >&2; exit 1; }
    if grep -Eq '\(TEXTREL\)|^[[:space:]]+LOAD.*RWE' <<<"$headers"; then
        printf 'unsupported executable mapping or relocation in %s\n' "$image" >&2
        exit 1
    fi
done
gzip -t "$initramfs_src" "$seed_src"
"$readelf_bin" -W --dyn-syms "$worker_src" | grep -Eq ' UmlWorkerRun$' ||
    { printf 'UmlWorkerRun is not exported by %s\n' "$worker_src" >&2; exit 1; }

echo "== stage-artifacts: worker contract =="
# The worker embeds three identities. The launch digest covers the uml-ohos
# headers it was built against, the imports digest the kernel it was
# configured with, and the renderer marks the display backend it carries.
# All three must match what HiSH consumes: the ABI mirror in deps/uml/abi is
# layout-checked against these same launch headers.
worker_strings=$("$readelf_bin" -Wp .rodata "$worker_src")
identity() {
    sed -n -E "s/^ *\[[[:space:]]*[0-9a-fA-F]+\] +$1=([a-z0-9]+)\$/\1/p" <<<"$worker_strings"
}
launch_in_worker=$(identity UML_LAUNCH_SHA256)
imports_in_worker=$(identity UML_KERNEL_IMPORTS_SHA256)
renderer_in_worker=$(identity UML_WORKER_RENDERER)
if [[ -z $launch_in_worker || -z $imports_in_worker || -z $renderer_in_worker ]]; then
    printf 'the worker does not export its launch, imports and renderer identities: %s\n' "$worker_src" >&2
    exit 1
fi
contract_build=$(mktemp -d "${TMPDIR:-/tmp}/hish-launch-contract.XXXXXX")
trap 'rm -rf -- "$contract_build"' EXIT
launch_from_headers=$(cmake -S "$uml_dir/launch-contract" -B "$contract_build" \
    -DLAUNCH_SESSION="$uml_ws/runtime/session" 2>&1 | sed -n 's/^-- UML_LAUNCH_SHA256=//p')
if [[ $launch_in_worker != "$launch_from_headers" ]]; then
    printf 'worker launch contract %s does not match the uml-ohos headers (%s)\n' \
        "$launch_in_worker" "$launch_from_headers" >&2
    exit 1
fi
if [[ $imports_in_worker != "$(sed -n 's/^imports_sha256=//p' "$contract_src")" ]]; then
    printf 'worker imports %s do not match %s\n' "$imports_in_worker" "$contract_src" >&2
    exit 1
fi
if [[ $renderer_in_worker != none ]]; then
    printf 'HiSH consumes a worker without a display backend, found renderer %s\n' "$renderer_in_worker" >&2
    exit 1
fi

if [[ ${1:-} == --update-manifest ]]; then
    echo "== stage-artifacts: updating manifest =="
    uml_commit=$(git -C "$uml_ws" rev-parse HEAD)
    if [[ -n $(git -C "$uml_ws" status --porcelain) ]]; then
        uml_commit+=" (dirty)"
    fi
    {
        printf '# uml-ohos commit: %s\n' "$uml_commit"
        sha256sum "$kernel_src" "$worker_src" "$initramfs_src" "$seed_src" |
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
install_if_changed "$kernel_src" "$libs_dir/libuml_kernel_image.so"
install_if_changed "$worker_src" "$libs_dir/libuml_shell_worker.so"
install_if_changed "$initramfs_src" "$raw_dir/hish-alpine-initramfs.cpio.gz"
install_if_changed "$seed_src" "$raw_dir/hish-alpine.img.gz"

contract_text=$(printf '/* SPDX-License-Identifier: MIT\n * Generated by deps/uml/stage-artifacts.sh from libuml_shell_worker.so; do not edit.\n *\n * Contract identities of the staged uml-ohos shell worker. napi_uml.cpp compares\n * them with the strings the worker exports and refuses a worker built against\n * other launch headers or kernel imports.\n */\n#define HISH_UML_LAUNCH_SHA256 "%s"\n#define HISH_UML_IMPORTS_SHA256 "%s"\n' \
    "$launch_in_worker" "$imports_in_worker")
if [[ $(cat "$contract_header" 2>/dev/null || true) != "$contract_text" ]]; then
    printf '%s\n' "$contract_text" > "$contract_header"
    echo "contract header written: $uml_dir/abi/uml_worker_contract.h"
fi

# The worker resolves the kernel ELF next to itself (dladdr); enforce layout.
[[ -f $libs_dir/libuml_kernel_image.so && -f $libs_dir/libuml_shell_worker.so ]] ||
    { printf 'kernel and worker must be staged into the same directory\n' >&2; exit 1; }
echo "stage-artifacts OK"
