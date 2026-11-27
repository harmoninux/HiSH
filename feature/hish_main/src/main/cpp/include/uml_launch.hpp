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

// Guest RAM windows the uml-ohos runtime carries (see uml_shell.cpp): 512 MiB,
// 1 GiB and 2 GiB. HiSH's memory setting maps to the next larger one.
inline uint64_t UmlMemoryBytes(int memory_mib)
{
    if (memory_mib <= 512)
        return 512ULL << 20;
    if (memory_mib <= 1024)
        return 1024ULL << 20;
    return 2048ULL << 20;
}

struct UmlLaunchInputs {
    int console_fd = -1;
    int initramfs_fd = -1;
    uint64_t initramfs_length = 0;
    int report_fd = -1;
    std::string cache_dir;
    std::string management_dir;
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
    int memory_mib = 0;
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
        cache_dir_ = inputs.cache_dir;
        management_dir_ = inputs.management_dir;
        disk_directory_ = inputs.disk_directory;
        disk_name_ = inputs.disk_name;
        guest_args_.clear();
        guest_arg_ptrs_.clear();

        HishUmlLaunchRequest request{};
        request.version = HISH_UML_LAUNCH_VERSION;
        request.size = sizeof(request);
        auto &session = request.session;
        session.abi_version = HISH_UML_SHELL_ABI_VERSION;
        session.kernel_fd = -1;
        session.console_fd = inputs.console_fd;
        session.initramfs_fd = inputs.initramfs_fd;
        session.initramfs_offset = 0;
        session.initramfs_length = inputs.initramfs_length;
        session.cache_dir = cache_dir_.c_str();
        session.hvc_console = 1;
        session.management_dir = management_dir_.c_str();
        session.enable_network = inputs.enable_network ? 1 : 0;
        session.scanout_fd = session.scanout_notify_fd = -1;
        session.keyboard_fd = session.mouse_fd = -1;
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
        session.guest_memory_bytes = UmlMemoryBytes(inputs.memory_mib);
        if (inputs.shared_folder_readonly) {
            guest_args_.push_back("hish_shared_ro=1");
            guest_arg_ptrs_.push_back(guest_args_.back().c_str());
            session.guest_args = guest_arg_ptrs_.data();
            session.guest_arg_count = static_cast<uint32_t>(guest_arg_ptrs_.size());
        }
        request.report_fd = inputs.report_fd;
        if (!disk_name_.empty()) {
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
    std::string cache_dir_, management_dir_, disk_directory_, disk_name_;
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
