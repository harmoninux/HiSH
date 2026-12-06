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
phone_worker="$repo/product/phone/libs/arm64-v8a/libuml_shell_worker.so"
tablet_worker="$repo/product/tablet/libs/arm64-v8a/libuml_shell_worker.so"
[[ ! -e $libs_dir/libuml_shell_worker.so ]] ||
    { printf 'a worker in the shared HAR would be packed into both products\n' >&2; exit 1; }
for image in "$libs_dir/libuml_kernel_image.so" "$phone_worker" "$tablet_worker"; do
    headers=$("$readelf_bin" -Whld "$image")
    grep -q 'Machine:.*AArch64' <<<"$headers" ||
        { printf 'not an AArch64 ELF: %s\n' "$image" >&2; exit 1; }
    if grep -Eq '\(TEXTREL\)|^[[:space:]]+LOAD.*RWE' <<<"$headers"; then
        printf 'unsupported executable mapping or relocation in %s\n' "$image" >&2
        exit 1
    fi
done
# Phone runs the gadget worker, tablet and 2in1 the AArch64 JIT worker.
grep -aq 'UML_A64_ENGINE=jit' "$phone_worker" &&
    { printf 'the phone worker carries the AArch64 JIT engine\n' >&2; exit 1; }
grep -aq 'UML_A64_ENGINE=jit' "$tablet_worker" ||
    { printf 'the tablet worker carries no AArch64 JIT engine\n' >&2; exit 1; }
# The tablet entry module must request writable code memory for the JIT; the
# phone module never does. This is the manifest side of the package split.
python3 - "$repo/product/tablet/src/main/module.json5" "$repo/product/phone/src/main/module.json5" <<'PY'
import json5
import sys

permission = "ohos.permission.kernel.ALLOW_WRITABLE_CODE_MEMORY"


def declared(path):
    module = json5.load(open(path))["module"]
    return any(entry.get("name") == permission for entry in module.get("requestPermissions", []))


if not declared(sys.argv[1]):
    raise SystemExit("the tablet module does not request " + permission)
if declared(sys.argv[2]):
    raise SystemExit("the phone module must not request " + permission)
PY
# The contract header is what the launcher compiles in: it must describe both
# staged workers, or every launch is refused at load time.
staged_launch=
staged_imports=
for worker in "$phone_worker" "$tablet_worker"; do
    "$readelf_bin" -W --dyn-syms "$worker" | grep -Eq ' UmlWorkerRun$' ||
        { printf 'UmlWorkerRun is not exported by %s\n' "$worker" >&2; exit 1; }
    staged_strings=$("$readelf_bin" -Wp .rodata "$worker")
    launch=$(sed -n -E 's/^ *\[[[:space:]]*[0-9a-fA-F]+\] +UML_LAUNCH_SHA256=([a-f0-9]{64})$/\1/p' <<<"$staged_strings")
    imports=$(sed -n -E 's/^ *\[[[:space:]]*[0-9a-fA-F]+\] +UML_KERNEL_IMPORTS_SHA256=([a-f0-9]{64})$/\1/p' <<<"$staged_strings")
    grep -Fq "#define HISH_UML_LAUNCH_SHA256 \"$launch\"" "$contract_header" ||
        { printf 'contract header does not match %s (launch)\n' "$worker" >&2; exit 1; }
    grep -Fq "#define HISH_UML_IMPORTS_SHA256 \"$imports\"" "$contract_header" ||
        { printf 'contract header does not match %s (imports)\n' "$worker" >&2; exit 1; }
    if [[ -n $staged_launch && ($launch != "$staged_launch" || $imports != "$staged_imports") ]]; then
        printf 'the staged workers carry different contracts\n' >&2
        exit 1
    fi
    staged_launch=$launch
    staged_imports=$imports
done
gzip -t "$raw_dir/hish-alpine.extents.gz"
gzip -t "$raw_dir/hish-debian.extents.gz"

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
    # Each product HAP must carry its own worker and the shared kernel from the
    # HAR in one libs/arm64-v8a, where the worker finds the kernel next to it.
    work=$(mktemp -d "${TMPDIR:-/tmp}/hish-check-hap.XXXXXX.d")
    trap 'rm -rf -- "$work"' EXIT
    # hvigor strips every native library under libs/ when packaging, and the
    # packaged bytes equal `llvm-strip --strip-all` of the staged file.
    # Rawfiles are not touched. After an SDK upgrade a failure here means the
    # strip behaviour changed; re-measure before changing the assertion.
    strip_bin=${STRIP:-$(dirname -- "$readelf_bin")/llvm-strip}
    for product in phone tablet; do
        hap_file="$repo/product/$product/build/default/outputs/default/$product-default-unsigned.hap"
        [[ -f $hap_file ]] || { printf 'missing HAP: %s\n' "$hap_file" >&2; exit 1; }
        mkdir -p "$work/$product"
        unzip -q "$hap_file" 'libs/arm64-v8a/*' 'resources/rawfile/vm/uml/*' -d "$work/$product"
        # A stale seed from an earlier layout must not ride along in the HAP.
        seed_entries=$(unzip -Z1 "$hap_file" 'resources/rawfile/vm/uml/*' | sort || true)
        expected_seeds=$'resources/rawfile/vm/uml/hish-alpine.extents.gz\nresources/rawfile/vm/uml/hish-debian.extents.gz'
        [[ $seed_entries == "$expected_seeds" ]] ||
            { printf 'unexpected UML rawfiles in the %s HAP:\n%s\n' "$product" "$seed_entries" >&2; exit 1; }
        if [[ $product == phone ]]; then
            staged_worker=$phone_worker
        else
            staged_worker=$tablet_worker
        fi
        for name in libuml_kernel_image.so libuml_shell_worker.so; do
            image="$work/$product/libs/arm64-v8a/$name"
            [[ -f $image ]] || { printf 'missing in %s HAP: %s\n' "$product" "$image" >&2; exit 1; }
            source_image="$libs_dir/$name"
            [[ $name == libuml_shell_worker.so ]] && source_image=$staged_worker
            "$strip_bin" --strip-all -o "$work/expected-$product-$name" "$source_image"
            cmp -s "$image" "$work/expected-$product-$name" ||
                { printf 'packaged %s differs from the staged file: %s\n' "$name" "$image" >&2; exit 1; }
        done
        if [[ $product == phone ]]; then
            grep -aq 'UML_A64_ENGINE=jit' "$work/$product/libs/arm64-v8a/libuml_shell_worker.so" &&
                { printf 'the phone HAP carries the AArch64 JIT worker\n' >&2; exit 1; }
        else
            grep -aq 'UML_A64_ENGINE=jit' "$work/$product/libs/arm64-v8a/libuml_shell_worker.so" ||
                { printf 'the tablet HAP carries no AArch64 JIT worker\n' >&2; exit 1; }
        fi
        for raw in hish-alpine.extents.gz hish-debian.extents.gz; do
            [[ -f $work/$product/resources/rawfile/vm/uml/$raw ]] ||
                { printf 'missing in %s HAP: resources/rawfile/vm/uml/%s\n' "$product" "$raw" >&2; exit 1; }
            cmp -s "$work/$product/resources/rawfile/vm/uml/$raw" "$raw_dir/$raw" ||
                { printf 'packaged file differs from the staged one: %s\n' "$raw" >&2; exit 1; }
        done
    done

    # The tablet HAP requests ALLOW_WRITABLE_CODE_MEMORY, but a release profile
    # only grants it when the ACL carries the permission. This can only be
    # checked when local signing material produced a signed HAP.
    signed_tablet="$repo/product/tablet/build/default/outputs/default/tablet-default-signed.hap"
    sign_tool="$tool_home/sdk/default/openharmony/toolchains/lib/hap-sign-tool.jar"
    if [[ -f $signed_tablet && -f $sign_tool ]] && command -v java > /dev/null; then
        java -jar "$sign_tool" verify-app -inFile "$signed_tablet" \
            -outCertChain "$work/tablet-cert.cer" -outProfile "$work/tablet-profile.p7b" > /dev/null 2>&1 ||
            { printf 'cannot verify the signed tablet HAP\n' >&2; exit 1; }
        python3 - "$work/tablet-profile.p7b" <<'PY'
import json
import sys

permission = "ohos.permission.kernel.ALLOW_WRITABLE_CODE_MEMORY"
data = open(sys.argv[1], "rb").read()
start = data.find(b'{"version-name"')
if start < 0:
    raise SystemExit("no provisioning profile in the signed tablet HAP")
depth = 0
in_string = False
escaped = False
end = None
for index in range(start, len(data)):
    byte = data[index]
    if in_string:
        if escaped:
            escaped = False
        elif byte == ord("\\"):
            escaped = True
        elif byte == ord('"'):
            in_string = False
    elif byte == ord('"'):
        in_string = True
    elif byte == ord("{"):
        depth += 1
    elif byte == ord("}"):
        depth -= 1
        if depth == 0:
            end = index + 1
            break
if end is None:
    raise SystemExit("truncated provisioning profile in the signed tablet HAP")
profile = json.loads(data[start:end].decode("utf-8"))
acls = profile.get("acls", {}).get("allowed-acls", [])
if permission not in acls:
    raise SystemExit("the tablet signing profile does not grant " + permission)
PY
    else
        printf 'skipping signed tablet ACL check: signing material or hap-sign-tool unavailable\n'
    fi
fi

echo "check-artifacts OK"
