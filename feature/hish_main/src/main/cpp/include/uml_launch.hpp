// SPDX-License-Identifier: MIT
// Launch request for the uml-ohos shell worker and the contract check made
// when the worker library is loaded.
#ifndef HISH_CPP_INCLUDE_UML_LAUNCH_HPP
#define HISH_CPP_INCLUDE_UML_LAUNCH_HPP

#include "uml_worker_abi.h"

#include <cerrno>
#include <cstdint>
#include <cstring>
#include <dlfcn.h>
#include <string>
#include <vector>

namespace hish {

// The uml-ohos device window starts at 48 GiB and ends at 62 GiB. The
// auxiliary allowance caps at 4 GiB and the fixed vhost/stub reservation is
// 1 GiB + 44 KiB, so the largest 1 MiB-aligned guest RAM is 9 GiB - 1 MiB.
// 16 GiB cannot fit. Keep this policy in one place; the worker derives the
// actual layout and rejects a size that no longer fits an upstream window.
inline constexpr int UmlMaxMemoryMiB = 9215;

// Guest RAM is 1 MiB-aligned. 0 means the value is outside the runtime window.
inline uint64_t UmlMemoryBytes(int memory_mib)
{
    if (memory_mib < 1 || memory_mib > UmlMaxMemoryMiB)
        return 0;
    return static_cast<uint64_t>(memory_mib) << 20;
}

// The kernel registers 16 stdio consoles; hvc0 is the boot console and the
// launcher adds /dev/tty1../dev/tty15 at runtime through mconsole. The guest
// init reads the count from hish_tabs= and clamps it to the same bound.
inline constexpr int UmlMaxConsoleTabs = 15;

// The device timezone rides the kernel command line: the kernel hands an
// unrecognized key=value parameter to init's environment, and the login shell
// inherits it, so the guest shows the device's local time on
// already-materialized disks too. Two forms travel together:
//   TZ=<POSIX offset>   "UTC-8" for UTC+8. libc parses it without looking at
//                       zoneinfo, so it holds on every disk, including the
//                       bare Alpine disks shipped before tzdata; a libc that
//                       cannot resolve a zone falls back to UTC, which is why
//                       the IANA name alone is not enough.
//   hish_tz=<IANA>      e.g. Asia/Shanghai. A hint for guests whose init can
//                       check zoneinfo: when the zone resolves there, the
//                       guest prefers it (real zone abbreviation, DST rules).
// Only IANA-style zone identifiers and the generated POSIX shape are
// accepted, so nothing else can reach the command line through this channel.
inline bool ValidUmlTimezone(const std::string &timezone)
{
    if (timezone.empty() || timezone.size() > 64)
        return false;
    const auto word = [](char c) {
        return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9');
    };
    if (!word(timezone.front()))
        return false;
    for (const char c : timezone) {
        if (!word(c) && c != '/' && c != '-' && c != '_' && c != '+')
            return false;
    }
    return true;
}

// The POSIX offset form the launcher generates: "UTC", "UTC-8", "UTC+12:45".
inline bool ValidUmlPosixTimezone(const std::string &timezone)
{
    if (timezone == "UTC")
        return true;
    if (timezone.size() < 5 || timezone.size() > 9)
        return false;
    if (timezone.compare(0, 3, "UTC") != 0 || (timezone[3] != '-' && timezone[3] != '+'))
        return false;
    const char *rest = timezone.c_str() + 4;
    std::size_t digits = 0;
    while (rest[digits] >= '0' && rest[digits] <= '9')
        digits++;
    if (digits < 1 || digits > 2)
        return false;
    rest += digits;
    if (*rest == '\0')
        return true;
    if (rest[0] != ':' || (rest[1] < '0' || rest[1] > '5') || (rest[2] < '0' || rest[2] > '9') ||
        rest[3] != '\0')
        return false;
    return true;
}

struct UmlLaunchInputs {
    int console_fd = -1;
    // Guest PID 1. The worker boots the root disk directly and passes this as
    // init= on the kernel command line.
    std::string init = "/init";
    // Extra console shells the guest init should supervise. The launcher
    // configures /dev/tty1../dev/ttyN through mconsole after boot.
    int tab_slots = 0;
    int report_fd = -1;
    std::string cache_dir;
    std::string management_dir;
    // An existing writable disk image. Empty means the persistent seed disk
    // below is used instead.
    std::string disk_path;
    // Persistent disk: expanded once from the seed, then reused.
    std::string disk_directory;
    std::string disk_name; // empty boots without a disk
    int disk_seed_fd = -1;
    uint64_t disk_seed_length = 0;
    uint64_t disk_size = 0;
    // HostFS slots: 0 is the HiSH shared folder, 1 the 2in1 usershare.
    int share_fds[HISH_UML_SHARE_SLOTS] = {-1, -1};
    // Mounts the shared folder read-only. The kernel does not know the flag:
    // it reaches the guest init as a kernel parameter it reads back from
    // /proc/cmdline, the same way uml-ohos products pass their own settings.
    bool shared_folder_readonly = false;
    bool enable_network = false;
    int memory_mib = 512;
    int cpu_count = 1;
    // Device timezone, in the two forms of ValidUmlTimezone and
    // ValidUmlPosixTimezone. Empty leaves the image default.
    std::string timezone;       // IANA name, sent as hish_tz=<zone>
    std::string timezone_posix; // POSIX offset, sent as TZ=<offset>
    // Host listeners forwarded into the guest, formatted for SLiRP:
    // "[tcp:|udp:][HOSTADDR:]HOSTPORT-[GUESTADDR:]GUESTPORT".
    std::vector<std::string> host_forwards;
};

/* The request handed to the worker, together with the storage its borrowed
 * strings and argument arrays point into. Keep the object alive for the whole
 * kernel run. */
class UmlLaunchRequest {
public:
    // 0, or -EINVAL when a directory the worker requires is missing.
    int Build(const UmlLaunchInputs &inputs)
    {
        const auto absolute = [](const std::string &path) { return !path.empty() && path.front() == '/'; };
        if (!absolute(inputs.cache_dir) || !absolute(inputs.management_dir))
            return -EINVAL;
        if (!absolute(inputs.init) || inputs.init.find_first_of(" \t\n\r\"") != std::string::npos)
            return -EINVAL;
        cache_dir_ = inputs.cache_dir;
        management_dir_ = inputs.management_dir;
        disk_path_ = inputs.disk_path;
        disk_directory_ = inputs.disk_directory;
        disk_name_ = inputs.disk_name;
        guest_args_.clear();
        guest_arg_ptrs_.clear();

        HishUmlLaunchRequest request{};
        request.disk_seed.fd = -1;
        request.version = HISH_UML_LAUNCH_VERSION;
        request.size = sizeof(request);
        auto &session = request.session;
        session.abi_version = HISH_UML_SHELL_ABI_VERSION;
        session.kernel_fd = -1;
        session.console_fd = inputs.console_fd;
        // The absent sentinel selects a direct root boot: uml-ohos omits
        // initrd= and lets the kernel mount the root disk.
        session.initramfs_fd = -1;
        session.initramfs_offset = 0;
        session.initramfs_length = 0;
        session.cache_dir = cache_dir_.c_str();
        session.hvc_console = 1;
        session.management_dir = management_dir_.c_str();
        session.enable_network = inputs.enable_network ? 1 : 0;
        // The worker enables the Virtio Sound device by default when its
        // build has the backend; HiSH has no audio switch and keeps it.
        session.enable_audio = 1;
        session.scanout_fd = session.scanout_notify_fd = -1;
        session.keyboard_fd = session.mouse_fd = session.touch_fd = -1;
        for (int i = 0; i < HISH_UML_SHARE_SLOTS; ++i) {
            session.share_fds[i] = inputs.share_fds[i];
        }
        session.control_fd = -1;
        if (inputs.host_forwards.size() > HISH_UML_MAX_HOST_FORWARDS ||
            (!inputs.host_forwards.empty() && !inputs.enable_network))
            return -EINVAL;
        for (std::size_t index = 0; index < inputs.host_forwards.size(); ++index) {
            const auto &forward = inputs.host_forwards[index];
            if (forward.empty() || forward.size() >= HISH_UML_MAX_HOST_FORWARD_BYTES)
                return -EINVAL;
            std::memcpy(session.host_forwards[index], forward.c_str(), forward.size() + 1);
        }
        session.host_forward_count = static_cast<uint32_t>(inputs.host_forwards.size());
        const uint64_t memory_bytes = UmlMemoryBytes(inputs.memory_mib);
        if (memory_bytes == 0)
            return -EINVAL;
        session.guest_memory_bytes = memory_bytes;
        if (inputs.cpu_count < 1 || inputs.cpu_count > static_cast<int>(HISH_UML_MAX_CPUS))
            return -EINVAL;
        session.cpu_count = static_cast<uint32_t>(inputs.cpu_count);
        // The worker attaches the disk as ubd0d= and boots it directly. The
        // partition layout is part of the HiSH image contract: GPT, one Linux
        // partition at LBA 2048, ext4.
        guest_args_.push_back("root=/dev/ubda1");
        guest_args_.push_back("rw");
        guest_args_.push_back("rootfstype=ext4");
        guest_args_.push_back("init=" + inputs.init);
        // The pre-grown seed leaves inode tables uninitialized. Without this
        // the ext4lazyinit thread zeroes about 2 GiB across the sparse disk on
        // the first mount; the kernel still initializes a table when it
        // allocates from that block group.
        guest_args_.push_back("rootflags=noinit_itable");
        // The device timezone reaches the guest environment through the
        // kernel's unknown key=value hand-down; fixed order, POSIX offset
        // first, IANA hint second.
        if (!inputs.timezone_posix.empty()) {
            if (!ValidUmlPosixTimezone(inputs.timezone_posix))
                return -EINVAL;
            guest_args_.push_back("TZ=" + inputs.timezone_posix);
        }
        if (!inputs.timezone.empty()) {
            if (!ValidUmlTimezone(inputs.timezone))
                return -EINVAL;
            guest_args_.push_back("hish_tz=" + inputs.timezone);
        }
        if (inputs.shared_folder_readonly)
            guest_args_.push_back("hish_shared_ro=1");
        if (inputs.tab_slots < 0 || inputs.tab_slots > UmlMaxConsoleTabs)
            return -EINVAL;
        if (inputs.tab_slots > 0)
            guest_args_.push_back("hish_tabs=" + std::to_string(inputs.tab_slots));
        guest_arg_ptrs_.reserve(guest_args_.size());
        for (const auto &argument : guest_args_)
            guest_arg_ptrs_.push_back(argument.c_str());
        session.guest_args = guest_arg_ptrs_.data();
        session.guest_arg_count = static_cast<uint32_t>(guest_arg_ptrs_.size());
        request.report_fd = inputs.report_fd;
        if (!disk_path_.empty()) {
            // A caller-supplied image is already a complete disk. The worker
            // refuses session.disk_path together with its seed fields.
            if (!disk_name_.empty() || inputs.disk_seed_fd >= 0)
                return -EINVAL;
            session.disk_path = disk_path_.c_str();
        } else if (!disk_name_.empty()) {
            request.disk_directory = disk_directory_.c_str();
            request.disk_name = disk_name_.c_str();
            request.disk_seed.fd = inputs.disk_seed_fd;
            request.disk_seed.offset = 0;
            request.disk_seed.length = inputs.disk_seed_length;
            request.disk_size = inputs.disk_size;
        }
        request_ = request;
        return 0;
    }

    const HishUmlLaunchRequest *get() const
    {
        return &request_;
    }

private:
    HishUmlLaunchRequest request_{};
    std::string cache_dir_, management_dir_, disk_path_, disk_directory_, disk_name_;
    std::vector<std::string> guest_args_;
    std::vector<const char *> guest_arg_ptrs_;
};

struct UmlShellWorker {
    void *handle = nullptr;
    HishUmlWorkerEntry entry = nullptr;
};

// The two contract identities a worker exports, as recorded with the staged
// artifacts (deps/uml/abi/uml_worker_contract.h).
struct UmlWorkerContract {
    const char *launch_sha256;
    const char *imports_sha256;
};

/* Loads the uml-ohos shell worker and refuses one built against other launch
 * headers or kernel imports: the worker embeds both digests as strings, and
 * a mismatch means the mirrored struct layout in uml_worker_abi.h cannot be
 * trusted. Returns 0, -ENOENT when the library cannot be loaded, or -ENOEXEC
 * when its exports do not match the expected contract. The library stays
 * resident: the kernel's code pages outlive the session thread.
 */
inline int LoadShellWorker(const char *library, const UmlWorkerContract &expected, UmlShellWorker &worker)
{
    void *const handle = dlopen(library, RTLD_NOW | RTLD_LOCAL | RTLD_NODELETE);
    if (!handle)
        return -ENOENT;
    const auto entry = reinterpret_cast<HishUmlWorkerEntry>(dlsym(handle, HISH_UML_WORKER_ENTRY));
    const auto *launch = static_cast<const char *>(dlsym(handle, "UmlWorkerLaunchContract"));
    const auto *imports = static_cast<const char *>(dlsym(handle, "UmlWorkerImports"));
    const std::string launch_expected = std::string("UML_LAUNCH_SHA256=") + expected.launch_sha256;
    const std::string imports_expected = std::string("UML_KERNEL_IMPORTS_SHA256=") + expected.imports_sha256;
    if (!entry || !launch || !imports || launch != launch_expected || imports != imports_expected) {
        dlclose(handle);
        return -ENOEXEC;
    }
    worker.handle = handle;
    worker.entry = entry;
    return 0;
}

} // namespace hish

#endif
