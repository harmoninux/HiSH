// SPDX-License-Identifier: MIT
// Build-machine check: the HiSH-owned launch ABI mirror must stay
// layout-identical to the uml-ohos headers of the workspace being consumed.
// The uml-ohos headers are included here for verification only; nothing from
// them is linked into the application.
#include "uml_worker_abi.h"

#include "worker_launch.hpp"
#include "worker_report.hpp"

#include "test_support.hpp"

#include <cstddef>
#include <cstdio>

namespace {

using namespace testsupport;

#define SAME_SIZE(mirror, upstream) \
    expect(sizeof(mirror) == sizeof(upstream), #mirror " size matches " #upstream)

#define SAME_OFFSET(type_mirror, type_upstream, field) \
    expect(offsetof(type_mirror, field) == offsetof(type_upstream, field), \
        #type_mirror "::" #field " offset matches " #type_upstream)

void session_layout()
{
    using Mirror = HishUmlSessionArgs;
    using Upstream = uml_ohos_shell_args;
    SAME_SIZE(Mirror, Upstream);
    SAME_OFFSET(Mirror, Upstream, abi_version);
    SAME_OFFSET(Mirror, Upstream, kernel_fd);
    SAME_OFFSET(Mirror, Upstream, console_fd);
    SAME_OFFSET(Mirror, Upstream, initramfs_fd);
    SAME_OFFSET(Mirror, Upstream, initramfs_offset);
    SAME_OFFSET(Mirror, Upstream, initramfs_length);
    SAME_OFFSET(Mirror, Upstream, cache_dir);
    SAME_OFFSET(Mirror, Upstream, disk_path);
    SAME_OFFSET(Mirror, Upstream, hvc_console);
    SAME_OFFSET(Mirror, Upstream, management_dir);
    SAME_OFFSET(Mirror, Upstream, enable_network);
    SAME_OFFSET(Mirror, Upstream, enable_vsock);
    SAME_OFFSET(Mirror, Upstream, enable_audio);
    SAME_OFFSET(Mirror, Upstream, scanout_fd);
    SAME_OFFSET(Mirror, Upstream, scanout_notify_fd);
    SAME_OFFSET(Mirror, Upstream, scanout_width);
    SAME_OFFSET(Mirror, Upstream, scanout_height);
    SAME_OFFSET(Mirror, Upstream, cpu_count);
    SAME_OFFSET(Mirror, Upstream, keyboard_fd);
    SAME_OFFSET(Mirror, Upstream, mouse_fd);
    SAME_OFFSET(Mirror, Upstream, touch_fd);
    SAME_OFFSET(Mirror, Upstream, readonly_disk_path);
    SAME_OFFSET(Mirror, Upstream, diagnostics);
    SAME_OFFSET(Mirror, Upstream, share_fds);
    SAME_OFFSET(Mirror, Upstream, control_fd);
    SAME_OFFSET(Mirror, Upstream, control_port);
    SAME_OFFSET(Mirror, Upstream, control_timeout_ms);
    SAME_OFFSET(Mirror, Upstream, guest_memory_bytes);
    SAME_OFFSET(Mirror, Upstream, guest_arg_count);
    SAME_OFFSET(Mirror, Upstream, guest_args);
    SAME_OFFSET(Mirror, Upstream, host_forward_count);
    SAME_OFFSET(Mirror, Upstream, host_forwards);
    SAME_OFFSET(Mirror, Upstream, aot_release);
    static_assert(sizeof(Mirror::aot_release) == sizeof(Upstream::aot_release), "AOT release identity size");
    static_assert(sizeof(Mirror::share_fds) == sizeof(Upstream::share_fds), "share slot count");
    static_assert(sizeof(Mirror::host_forwards) == sizeof(Upstream::host_forwards), "host forward table size");
}

void diagnostics_layout()
{
    using Mirror = HishUmlDiagnostics;
    using Upstream = uml_ohos_shell_diagnostics;
    SAME_SIZE(Mirror, Upstream);
    SAME_OFFSET(Mirror, Upstream, verify_image);
    SAME_OFFSET(Mirror, Upstream, inject_disk_write_error);
    SAME_OFFSET(Mirror, Upstream, virtio_console);
    SAME_OFFSET(Mirror, Upstream, scratch_disk_path);
}

void launch_layout()
{
    using Mirror = HishUmlLaunchRequest;
    using Upstream = WorkerLaunchRequest;
    SAME_SIZE(Mirror, Upstream);
    SAME_OFFSET(Mirror, Upstream, version);
    SAME_OFFSET(Mirror, Upstream, size);
    SAME_OFFSET(Mirror, Upstream, session);
    SAME_OFFSET(Mirror, Upstream, report_fd);
    SAME_OFFSET(Mirror, Upstream, disk_directory);
    SAME_OFFSET(Mirror, Upstream, disk_name);
    SAME_OFFSET(Mirror, Upstream, disk_seed);
    SAME_OFFSET(Mirror, Upstream, disk_size);
    SAME_OFFSET(Mirror, Upstream, legacy_disk_size);
    SAME_OFFSET(Mirror, Upstream, grow_filesystem_arg);
    Upstream upstream{};
    expect(upstream.version == HISH_UML_LAUNCH_VERSION, "launch version constant");
    expect(upstream.size == sizeof(Upstream), "the upstream request sizes itself");
    expect(upstream.session.abi_version == HISH_UML_SHELL_ABI_VERSION, "session ABI version constant");
    expect(upstream.session.guest_memory_bytes == 512ULL << 20, "upstream default memory window");
}

void media_and_report_layout()
{
    {
        using Mirror = HishUmlMedia;
        using Upstream = ShellMedia;
        SAME_SIZE(Mirror, Upstream);
        SAME_OFFSET(Mirror, Upstream, fd);
        SAME_OFFSET(Mirror, Upstream, offset);
        SAME_OFFSET(Mirror, Upstream, length);
    }
    {
        using Mirror = HishUmlExitReport;
        using Upstream = ShellExitReport;
        SAME_SIZE(Mirror, Upstream);
        SAME_OFFSET(Mirror, Upstream, version);
        SAME_OFFSET(Mirror, Upstream, error);
        SAME_OFFSET(Mirror, Upstream, entry);
        SAME_OFFSET(Mirror, Upstream, shutdown);
        expect(ShellReportVersion == HISH_UML_REPORT_VERSION, "exit report version constant");
    }
    expect(UML_OHOS_MAX_GUEST_ARGS == HISH_UML_MAX_GUEST_ARGS, "guest argument limit");
    expect(UML_OHOS_MAX_GUEST_ARG_BYTES == HISH_UML_MAX_GUEST_ARG_BYTES, "guest argument size");
    expect(UML_OHOS_MAX_CPUS == HISH_UML_MAX_CPUS, "maximum vCPU count");
    expect(UML_OHOS_SHARE_SLOTS == HISH_UML_SHARE_SLOTS, "share slot count constant");
    expect(UML_OHOS_MAX_HOST_FORWARDS == HISH_UML_MAX_HOST_FORWARDS, "host forward limit");
    expect(UML_OHOS_MAX_HOST_FORWARD_BYTES == HISH_UML_MAX_HOST_FORWARD_BYTES,
        "host forward specification size");
    expect(std::string_view(WorkerLaunchEntry) == HISH_UML_WORKER_ENTRY, "worker entry symbol name");
}

} // namespace

int main()
{
    session_layout();
    diagnostics_layout();
    launch_layout();
    media_and_report_layout();
    return testsupport::report("uml_abi_layout");
}
