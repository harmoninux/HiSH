#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# One-click build of the HiSH UML engine artifacts and their staging into
# this repository. Runs on the Linux build machine; every stage prints its
# name and a failure stops the chain.
#
# Usage: bash deps/uml/build.sh [--clean] [--no-hap]
#   --clean    delete the outputs first (the destructive rebuild drill)
#   --no-hap   skip the HAP build of the acceptance step
#
# Environment:
#   TOOL_HOME      HarmonyOS Command Line Tools, as for deps/Makefile. Required
#                  unless OHOS_NDK is set; also provides hvigorw for the HAP step.
#   OHOS_NDK       NDK override (default: $TOOL_HOME/sdk/default/openharmony/native)
#   UML_OHOS_WS    uml-ohos checkout, default <repo>/.temp/uml-ohos. It must
#                  provide the generic shell worker entry UmlWorkerRun.
#   KERNARIUM_URL  default https://github.com/imxieyi/Kernarium
#   ALPINE_URL     default https://dl-cdn.alpinelinux.org/alpine/v3.24/releases/aarch64/<pinned tarball>
#   BUSYBOX_URL    default https://deb.debian.org/debian/pool/main/b/busybox/<pinned package>
#                  The three URL variables take full URLs; use them on build
#                  machines that reach the upstream hosts only through a mirror.
#   READELF        readelf override (default: the NDK's llvm-readelf)
#
# Locations (all derived; the script can run from any directory):
#   <UML_OHOS_WS>/.build/upstream/kernarium           Kernarium at kernel/mainline-6.18/kernarium.rev
#   <UML_OHOS_WS>/.build/kernel/mainline-6.18/linux   Linux 6.18 replay with the OHOS overlay
#   <UML_OHOS_WS>/.build/hish/inputs/                 Alpine minirootfs, busybox-static (arm64)
#   <UML_OHOS_WS>/.build/hish/kernarium/, network/    runtime snapshot and libslirp+glib prefix
#                                                     (prerequisites: built once, reused)
#   <UML_OHOS_WS>/.build/hish/kernel/                 vmlinux, vmlinux.contract      (outputs)
#   <UML_OHOS_WS>/.build/hish/worker/                 gadget worker                  (output)
#   <UML_OHOS_WS>/.build/hish/worker-jit/             AArch64 JIT worker             (output)
#   <UML_OHOS_WS>/.build/hish/disk/, assets/          seed disk, boot ramdisk         (outputs)
#
# The Linux source replay of uml-ohos fetches the kernel history itself. On a
# build machine where that is slow, pre-seed <UML_OHOS_WS>/.build/kernel/mainline-6.18/cache
# from a linux-stable mirror; the replay below then runs with --no-fetch.
set -euo pipefail

uml_dir=$(cd -- "$(dirname -- "$0")" && pwd -P)
repo=$(cd -- "$uml_dir/../.." && pwd -P)
uml_ws=${UML_OHOS_WS:-$repo/.temp/uml-ohos}
if [[ -z ${OHOS_NDK:-} ]]; then
    : "${TOOL_HOME:?TOOL_HOME is not set. Install the HarmonyOS Command Line Tools and export TOOL_HOME (see deps/Makefile), or set OHOS_NDK}"
    OHOS_NDK=$(realpath -- "$TOOL_HOME")/sdk/default/openharmony/native
fi
export OHOS_NDK

clean=0
hap=1
for argument in "$@"; do
    case "$argument" in
        --clean) clean=1 ;;
        --no-hap) hap=0 ;;
        *) printf 'unknown argument: %s\n' "$argument" >&2; exit 2 ;;
    esac
done

# Pinned inputs.
alpine=alpine-minirootfs-3.24.4-aarch64.tar.gz
alpine_url=${ALPINE_URL:-https://dl-cdn.alpinelinux.org/alpine/v3.24/releases/aarch64/$alpine}
alpine_sha=$(awk '{ print $1 }' "$uml_dir/guest/alpine-arm64.sha256")
busybox=busybox-static_1.37.0-6+b9_arm64.deb
busybox_url=${BUSYBOX_URL:-https://deb.debian.org/debian/pool/main/b/busybox/$busybox}
# uml-ohos tools/rootfs/build-shell-initramfs.sh checks the same value.
busybox_sha=c833be48abfa16bc19c4966ec93e289ff1ce5d2f1476cad3a57bd105378cd15c
# OpenRC is installed into the seed disk but not started at boot, matching the
# QEMU image; rc-start starts it on demand. Exact package versions are pinned
# in guest/openrc-packages.sha256.
openrc_packages=(
    openrc-0.63.2-r0.apk
    openrc-user-0.63.2-r0.apk
    libcap2-2.78-r0.apk
    ifupdown-ng-0.13.0-r0.apk
    bridge-1.5-r5.apk
)
openrc_url=${OPENRC_URL:-https://mirrors.aliyun.com/alpine/v3.24/main/aarch64}
kernarium_url=${KERNARIUM_URL:-https://github.com/imxieyi/Kernarium}

kernarium="$uml_ws/.build/upstream/kernarium"
kernarium_rev=$(<"$uml_ws/kernel/mainline-6.18/kernarium.rev")
linux="$uml_ws/.build/kernel/mainline-6.18/linux"
work="$uml_ws/.build/hish"
inputs="$work/inputs"

for tool in git python3 cmake curl sha256sum ar tar gzip sfdisk mkfs.ext4 e2fsck cc c++ flex bison make qemu-aarch64; do
    command -v "$tool" > /dev/null || { printf 'missing tool: %s\n' "$tool" >&2; exit 1; }
done
[[ -d $uml_ws/kernel/mainline-6.18 && -f $uml_ws/runtime/worker/CMakeLists.txt ]] ||
    { printf 'not a uml-ohos checkout: %s (set UML_OHOS_WS)\n' "$uml_ws" >&2; exit 1; }
grep -q 'UmlWorkerRun' "$uml_ws/runtime/session/worker_launch.hpp" ||
    { printf '%s predates the generic shell worker entry UmlWorkerRun; update it\n' "$uml_ws" >&2; exit 1; }
[[ -x $OHOS_NDK/build/cmake/ohos.toolchain.cmake ]] ||
    { printf 'HarmonyOS NDK not found: %s (set OHOS_NDK or TOOL_HOME)\n' "$OHOS_NDK" >&2; exit 1; }
mkdir -p -- "$work" "$inputs"
cd -- "$uml_ws"

if (( clean )); then
    echo "== build: removing outputs under $work =="
    rm -rf -- "$work/kernel" "$work/worker" "$work/worker-jit" "$work/disk" "$work/assets"
fi

echo "== build: inputs =="
if ! printf '%s  %s\n' "$alpine_sha" "$inputs/$alpine" | sha256sum --status -c - 2> /dev/null; then
    curl -fsSL --retry 3 --max-time 600 -o "$inputs/$alpine" "$alpine_url"
fi
printf '%s  %s\n' "$alpine_sha" "$inputs/$alpine" | sha256sum -c -
if ! printf '%s  %s\n' "$busybox_sha" "$inputs/$busybox" | sha256sum --status -c - 2> /dev/null; then
    curl -fsSL --retry 3 --max-time 600 -o "$inputs/$busybox" "$busybox_url"
fi
printf '%s  %s\n' "$busybox_sha" "$inputs/$busybox" | sha256sum -c -
for package in "${openrc_packages[@]}"; do
    if [[ ! -f $inputs/$package ]]; then
        curl -fsSL --retry 3 --max-time 600 -o "$inputs/$package" "$openrc_url/$package"
    fi
done
(cd -- "$inputs" && sha256sum -c "$uml_dir/guest/openrc-packages.sha256")

echo "== build: Kernarium $kernarium_rev =="
if [[ ! -d $kernarium ]]; then
    git clone --depth=1 "$kernarium_url" "$kernarium"
fi
if [[ $(git -C "$kernarium" rev-parse HEAD) != "$kernarium_rev" ]]; then
    git -C "$kernarium" fetch --depth=1 "$kernarium_url" "$kernarium_rev"
    git -C "$kernarium" checkout --detach "$kernarium_rev"
fi
[[ -z $(git -C "$kernarium" status --porcelain) ]] || { printf 'Kernarium checkout is dirty\n' >&2; exit 1; }

echo "== build: Linux 6.18 replay and OHOS overlay =="
# The replay leaves HEAD on the pure Kernarium base; the OHOS overlay is
# applied on top and its tree is compared with the series record.
series="$uml_ws/kernel/mainline-6.18/ohos-patches"
series_tree=$(awk '$1 == "tree" { print $2 }' "$series/series.tsv")
if [[ -d $linux/.git ]]; then
    [[ -z $(git -C "$linux" status --porcelain) ]] || { printf 'Linux replay is dirty: %s\n' "$linux" >&2; exit 1; }
    bash kernel/mainline-6.18/prepare-source.sh "$kernarium" --no-fetch
else
    bash kernel/mainline-6.18/prepare-source.sh "$kernarium"
fi
if [[ $(git -C "$linux" rev-parse 'HEAD^{tree}') != "$series_tree" ]]; then
    git -C "$linux" switch --detach codex/linux-6.18-darwin
    python3 -B "$kernarium/scripts/patch_series.py" apply --repo "$linux" \
        --series-dir "$series" --expect-tree "$series_tree"
fi

echo "== build: runtime snapshot =="
# The snapshot is the pinned Kernarium tree with uml-ohos's port patches
# applied. Re-prepare it whenever that patch set changes, so a cached copy can
# never hide a new port (the AArch64 JIT arrived as one more patch).
ports_stamp=$(cd runtime/kernarium && cat prepare-source.sh *.patch | sha256sum | cut -d' ' -f1)
if [[ ! -d $work/kernarium || $(cat "$work/kernarium/.hish-ports.sha256" 2> /dev/null) != "$ports_stamp" ]]; then
    rm -rf -- "$work/kernarium"
    bash runtime/kernarium/prepare-source.sh "$kernarium" "$work/kernarium"
    printf '%s\n' "$ports_stamp" > "$work/kernarium/.hish-ports.sha256"
fi

echo "== build: network dependencies (libslirp, glib) =="
if [[ ! -d $work/network/prefix ]]; then
    bash runtime/kernarium/build-network-deps.sh "$kernarium" "$OHOS_NDK" "$work/network"
fi

# A fixed epoch keeps the kernel's version string, and with it the ELF hash,
# stable across rebuilds of the same source.
export SOURCE_DATE_EPOCH=$(git log -1 --format=%ct)

echo "== build: kernel ($(basename -- "$uml_dir/kernel/shell.tsv")) =="
bash kernel/mainline-6.18/build-disk-kernel.sh "$linux" "$OHOS_NDK" "$work/kernel" "$uml_dir/kernel/shell.tsv"

echo "== build: workers =="
# One worker per execution engine, both from the same SMP kernel contract:
# phone ships the gadget worker, tablet and 2in1 the AArch64 JIT worker. The
# session passes cpu_count; the build-time 16 is only the worker's fallback.
# The JIT worker also carries the gadget backend and falls back to it when its
# executable-memory probe fails (upstream policy UML_OHOS_A64_ENGINE=auto).
build_worker() {
    local directory=$1 label=$2
    shift 2
    cmake -S runtime/worker -B "$directory" \
        -DCMAKE_TOOLCHAIN_FILE="$OHOS_NDK/build/cmake/ohos.toolchain.cmake" -DOHOS_ARCH=arm64-v8a \
        -DUML_KERNARIUM_SOURCE="$work/kernarium" \
        -DUML_OHOS_SLIRP_PREFIX="$work/network/prefix" \
        -DUML_OHOS_KERNEL_CONTRACT="$work/kernel/vmlinux.contract" \
        -DUML_OHOS_SMP_KERNEL=ON -DUML_OHOS_SMP_CPUS=16 \
        -DUML_OHOS_ARM64_TBI=ON -DCMAKE_BUILD_TYPE=Release "$@"
    cmake --build "$directory" --target uml_shell_worker
    READELF="$OHOS_NDK/llvm/bin/llvm-readelf" bash kernel/mainline-6.18/check-shell-pair.sh \
        "$work/kernel/vmlinux" "$directory/libuml_shell_worker.so" --guest=arm64
    if [[ $label == jit ]]; then
        grep -aq 'UML_A64_ENGINE=jit' "$directory/libuml_shell_worker.so" ||
            { printf 'the JIT worker carries no AArch64 JIT engine marker\n' >&2; exit 1; }
    else
        ! grep -aq 'UML_A64_ENGINE=jit' "$directory/libuml_shell_worker.so" ||
            { printf 'the gadget worker unexpectedly carries the AArch64 JIT engine\n' >&2; exit 1; }
    fi
}
build_worker "$work/worker" gadget
build_worker "$work/worker-jit" jit -DUML_OHOS_A64_JIT=ON

echo "== build: seed disk =="
rm -rf -- "$work/disk"
bash "$uml_dir/guest/build-seed-disk.sh" "$uml_ws" "$inputs/$alpine" "$work/disk" "$inputs"

echo "== build: boot ramdisk =="
mkdir -p -- "$work/assets"
bash tools/rootfs/build-shell-initramfs.sh "$work/kernel/usr/gen_init_cpio" "$inputs/$busybox" \
    "$work/assets/hish-alpine-initramfs.cpio.gz" "$kernarium"

echo "== build: staging and acceptance =="
bash "$uml_dir/stage-artifacts.sh" --update-manifest
arguments=()
if (( ! hap )); then
    arguments+=(--no-hap)
fi
bash "$uml_dir/check-artifacts.sh" "${arguments[@]}"
