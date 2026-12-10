/* SPDX-License-Identifier: MIT
 * HiSH-side declaration of the uml-ohos shell worker launch interface.
 *
 * HiSH (MIT) loads the GPL worker libuml_shell_worker.so at runtime and never
 * links or ships its headers. This file is HiSH's own declaration of that
 * binary interface: the worker takes one versioned request and reports the
 * session result over a descriptor. Two checks keep it honest:
 *   - tests/check_uml_abi_layout.cpp compares every field offset with the
 *     uml-ohos headers of the workspace being consumed (build machine);
 *   - uml_worker_contract.h carries the contract digests of the staged
 *     worker, compared with the strings the worker exports at load time.
 *
 * Field order mirrors the worker. Do not reorder, insert or remove fields;
 * change it only together with a uml-ohos ABI change.
 */
#ifndef HISH_UML_WORKER_ABI_H
#define HISH_UML_WORKER_ABI_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* uml-ohos runtime/session/uml_shell.h */
#define HISH_UML_SHELL_ABI_VERSION 19
#define HISH_UML_MAX_GUEST_ARGS 48U
#define HISH_UML_MAX_GUEST_ARG_BYTES 512U
#define HISH_UML_MAX_CPUS 16U
#define HISH_UML_SHARE_SLOTS 2
#define HISH_UML_MAX_HOST_FORWARDS 16U
#define HISH_UML_MAX_HOST_FORWARD_BYTES 128U

/* Developer switches; HiSH leaves every switch off. */
typedef struct hish_uml_diagnostics {
    int verify_image;
    int inject_disk_write_error;
    int virtio_console;
    const char *scratch_disk_path;
} HishUmlDiagnostics;

/* Identity of the verified image attached to the session. An empty id leaves
 * ahead-of-time execution disabled; HiSH keeps it empty. */
typedef struct hish_uml_aot_release {
    char id[96];
    uint8_t manifest_sha256[32];
    uint8_t system_sha256[32];
} HishUmlAotRelease;

/* One kernel session. Descriptors and strings are borrowed for the whole
 * run. Absent descriptors are -1. */
typedef struct hish_uml_session_args {
    uint32_t abi_version;
    int kernel_fd;
    int console_fd;
    /* HiSH boots the root disk directly: fd = -1 with a zero offset and
     * length, so the worker omits initrd= and runs the init= passed through
     * guest_args. */
    int initramfs_fd;
    uint64_t initramfs_offset;
    uint64_t initramfs_length;
    const char *cache_dir;
    const char *disk_path;
    int hvc_console;
    const char *management_dir;
    int enable_network;
    int enable_vsock;
    /* Attach the Virtio Sound device when the worker has the audio backend.
     * HiSH keeps the device, matching the worker's own default. */
    int enable_audio;
    int scanout_fd;
    int scanout_notify_fd;
    uint32_t scanout_width;
    uint32_t scanout_height;
    /* vCPUs for this session, 1..HISH_UML_MAX_CPUS. Zero keeps the worker's
     * build-time default. */
    uint32_t cpu_count;
    int keyboard_fd;
    int mouse_fd;
    /* Absolute pointer; HiSH has no GUI and keeps it absent. */
    int touch_fd;
    const char *readonly_disk_path;
    const HishUmlDiagnostics *diagnostics;
    /* Directory descriptors exposed to the guest as HostFS slots. */
    int share_fds[HISH_UML_SHARE_SLOTS];
    int control_fd;
    uint32_t control_port;
    uint32_t control_timeout_ms;
    /* Guest RAM in bytes, 1 MiB-aligned. uml-ohos derives the native window
     * from this value and rejects a size that no longer fits. */
    uint64_t guest_memory_bytes;
    /* Extra kernel boot arguments; uml-ohos rejects the ones it owns. The
     * others reach the guest: the kernel keeps them in /proc/cmdline. */
    uint32_t guest_arg_count;
    const char *const *guest_args;
    /* Host listeners forwarded into the guest, in
     * "[tcp:|udp:][HOSTADDR:]HOSTPORT-[GUESTADDR:]GUESTPORT" form. An omitted
     * address is written as the port alone. SLiRP defaults: 127.0.0.1 on the
     * host, the DHCP lease 10.0.2.15 in the guest. */
    uint32_t host_forward_count;
    char host_forwards[HISH_UML_MAX_HOST_FORWARDS][HISH_UML_MAX_HOST_FORWARD_BYTES];
    HishUmlAotRelease aot_release;
} HishUmlSessionArgs;

/* uml-ohos runtime/session/worker_report.hpp: written to report_fd when the
 * session ends. version is HISH_UML_REPORT_VERSION. */
#define HISH_UML_REPORT_VERSION 4
typedef struct hish_uml_exit_report {
    int32_t version;
    int32_t error;
    int32_t entry;
    int32_t shutdown;
} HishUmlExitReport;

/* A byte range of a regular file. */
typedef struct hish_uml_media {
    int fd;
    uint64_t offset;
    uint64_t length;
} HishUmlMedia;

/* uml-ohos runtime/session/worker_launch.hpp */
#define HISH_UML_LAUNCH_VERSION 3
#define HISH_UML_WORKER_ENTRY "UmlWorkerRun"
typedef struct hish_uml_launch_request {
    uint32_t version;
    uint32_t size;
    HishUmlSessionArgs session;
    int report_fd;
    /* A persistent disk of disk_size bytes expanded once from the gzip seed
     * into <disk_directory>/<disk_name>; reused on later boots. Leave
     * disk_name NULL to boot without one. */
    const char *disk_directory;
    const char *disk_name;
    HishUmlMedia disk_seed;
    uint64_t disk_size;
    /* Grow the GPT of an existing single-partition ext4 disk of this size;
     * the guest grows the mounted filesystem on its next boot. HiSH expands
     * its seeds before boot, so both stay empty. */
    uint64_t legacy_disk_size;
    const char *grow_filesystem_arg;
} HishUmlLaunchRequest;

/* Blocks on the calling thread until the kernel exits. */
typedef void (*HishUmlWorkerEntry)(const HishUmlLaunchRequest *request);

#ifdef __cplusplus
}
#endif

#endif
