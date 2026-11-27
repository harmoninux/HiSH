#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# One-shot build-machine acceptance for the HiSH UML engine.
#
# Usage: bash deps/uml/check-artifacts.sh [--no-hap]
#   --no-hap   skip the HAP build (everything else still runs)
#
# Environment: UML_OHOS_WS, TOOL_HOME, OHOS_NDK and READELF as in
# stage-artifacts.sh. TOOL_HOME also provides hvigorw for the HAP step.
#
# Stages; any failure exits non-zero:
#   1. manifest      deps/uml/stage-artifacts.sh verifies artifacts.sha256
#                    against the uml-ohos build outputs and installs them
#   2. host checks   launcher logic (feature/hish_main/src/main/cpp/tests) and
#                    the guest init script (deps/uml/tests)
#   3. staged files  ELF headers, the worker's exported entry, and the
#                    contract header matching the staged worker
#   4. HAP           hvigorw assembleHap, then the packaged ELFs and rawfiles
set -euo pipefail

uml_dir=$(cd -- "$(dirname -- "$0")" && pwd -P)
repo=$(cd -- "$uml_dir/../.." && pwd -P)
uml_ws=${UML_OHOS_WS:-$repo/.temp/uml-ohos}
# hvigorw reads the project from the working directory; the caller may have
# cd'ed elsewhere (build.sh ends inside the uml-ohos workspace).
cd -- "$repo"
hap=1
for argument in "$@"; do
    case "$argument" in
        --no-hap) hap=0 ;;
        *) printf 'unknown argument: %s\n' "$argument" >&2; exit 2 ;;
    esac
done

libs_dir="$repo/feature/hish_main/libs/arm64-v8a"
raw_dir="$repo/feature/hish_main/src/main/resources/rawfile/vm/uml"
contract_header="$uml_dir/abi/uml_worker_contract.h"

echo "== check-artifacts: manifest and staging =="
bash "$uml_dir/stage-artifacts.sh"
readelf_bin=${READELF:-${OHOS_NDK:-$(realpath -- "$TOOL_HOME")/sdk/default/openharmony/native}/llvm/bin/llvm-readelf}

echo "== check-artifacts: host checks =="
bash "$repo/feature/hish_main/src/main/cpp/tests/check.sh" "$uml_ws"
bash "$uml_dir/tests/check-alpine-init.sh"

echo "== check-artifacts: staged files =="
for image in "$libs_dir/libuml_kernel_image.so" "$libs_dir/libuml_shell_worker.so"; do
    headers=$("$readelf_bin" -Whld "$image")
    grep -q 'Machine:.*AArch64' <<<"$headers" ||
        { printf 'not an AArch64 ELF: %s\n' "$image" >&2; exit 1; }
    if grep -Eq '\(TEXTREL\)|^[[:space:]]+LOAD.*RWE' <<<"$headers"; then
        printf 'unsupported executable mapping or relocation in %s\n' "$image" >&2
        exit 1
    fi
done
"$readelf_bin" -W --dyn-syms "$libs_dir/libuml_shell_worker.so" | grep -Eq ' UmlWorkerRun$' ||
    { printf 'UmlWorkerRun is not exported by the staged worker\n' >&2; exit 1; }
# The contract header is what the launcher compiles in: it must describe the
# staged worker, or every launch is refused at load time.
staged_strings=$("$readelf_bin" -Wp .rodata "$libs_dir/libuml_shell_worker.so")
staged_launch=$(sed -n -E 's/^ *\[[[:space:]]*[0-9a-fA-F]+\] +UML_LAUNCH_SHA256=([a-f0-9]{64})$/\1/p' <<<"$staged_strings")
staged_imports=$(sed -n -E 's/^ *\[[[:space:]]*[0-9a-fA-F]+\] +UML_KERNEL_IMPORTS_SHA256=([a-f0-9]{64})$/\1/p' <<<"$staged_strings")
grep -Fq "#define HISH_UML_LAUNCH_SHA256 \"$staged_launch\"" "$contract_header" ||
    { printf 'contract header does not match the staged worker (launch)\n' >&2; exit 1; }
grep -Fq "#define HISH_UML_IMPORTS_SHA256 \"$staged_imports\"" "$contract_header" ||
    { printf 'contract header does not match the staged worker (imports)\n' >&2; exit 1; }
gzip -t "$raw_dir/hish-alpine-initramfs.cpio.gz" "$raw_dir/hish-alpine.img.gz"

if (( hap )); then
    echo "== check-artifacts: HAP build =="
    tool_home=$(realpath -- "${TOOL_HOME:?TOOL_HOME is not set (see deps/Makefile)}")
    export DEVECO_SDK_HOME=${DEVECO_SDK_HOME:-$tool_home/sdk}
    export PATH="$tool_home/bin:$PATH"
    command -v hvigorw > /dev/null || { printf 'hvigorw not found under %s/bin\n' "$tool_home" >&2; exit 1; }
    build_log=$(mktemp "${TMPDIR:-/tmp}/hish-check-hap.XXXXXX.log")
    hvigorw --mode module -p product=default -p buildMode=debug assembleHap --no-daemon \
        > "$build_log" 2>&1 ||
        { printf 'HAP build failed; log: %s\n' "$build_log" >&2; tail -20 "$build_log" >&2; exit 1; }
    grep -q 'BUILD SUCCESSFUL' "$build_log" || { printf 'HAP build did not succeed; log: %s\n' "$build_log" >&2; exit 1; }
    tail -1 "$build_log"

    echo "== check-artifacts: packaged files =="
    hap_file="$repo/product/phone/build/default/outputs/default/phone-default-unsigned.hap"
    [[ -f $hap_file ]] || { printf 'missing HAP: %s\n' "$hap_file" >&2; exit 1; }
    work=$(mktemp -d "${TMPDIR:-/tmp}/hish-check-hap.XXXXXX.d")
    trap 'rm -rf -- "$work"' EXIT
    unzip -q "$hap_file" 'libs/arm64-v8a/*' 'resources/rawfile/vm/uml/*' -d "$work"
    # Measured 2026-11-27 with the DevEco SDK at TOOL_HOME: hvigor strips every
    # native library under libs/ when packaging, and the packaged bytes equal
    # `llvm-strip --strip-all` of the staged file. Rawfiles are not touched.
    # After an SDK upgrade a failure here means the strip behaviour changed;
    # re-measure before changing the assertion.
    strip_bin=${STRIP:-$(dirname -- "$readelf_bin")/llvm-strip}
    for name in libuml_kernel_image.so libuml_shell_worker.so; do
        image="$work/libs/arm64-v8a/$name"
        [[ -f $image ]] || { printf 'missing in HAP: %s\n' "$image" >&2; exit 1; }
        "$strip_bin" --strip-all -o "$work/expected-$name" "$libs_dir/$name"
        cmp -s "$image" "$work/expected-$name" ||
            { printf 'packaged file differs from the stripped staged one: %s\n' "$image" >&2; exit 1; }
    done
    for raw in hish-alpine-initramfs.cpio.gz hish-alpine.img.gz; do
        [[ -f $work/resources/rawfile/vm/uml/$raw ]] ||
            { printf 'missing in HAP: resources/rawfile/vm/uml/%s\n' "$raw" >&2; exit 1; }
        cmp -s "$work/resources/rawfile/vm/uml/$raw" "$raw_dir/$raw" ||
            { printf 'packaged file differs from the staged one: %s\n' "$raw" >&2; exit 1; }
    done
fi

echo "check-artifacts OK"
