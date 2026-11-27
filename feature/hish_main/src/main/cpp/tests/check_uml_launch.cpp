// SPDX-License-Identifier: MIT
// Host check: the launch request HiSH hands to the uml-ohos shell worker, and
// the contract check performed when the worker library is loaded. The runner
// builds stub workers into the directory passed as the first argument.
#include "include/uml_launch.hpp"

#include "test_support.hpp"

#include <cstring>
#include <string>
#include <vector>

namespace {

using namespace testsupport;
using hish::LoadShellWorker;
using hish::UmlLaunchInputs;
using hish::UmlLaunchRequest;
using hish::UmlShellWorker;
using hish::UmlWorkerContract;

constexpr uint64_t kMib = 1024ULL * 1024ULL;
// Digest-shaped strings shared with the stub workers built by check.sh.
const std::string kLaunch = std::string(64, 'a');
const std::string kImports = std::string(64, 'b');
const std::string kOtherLaunch = std::string(64, 'c');

UmlLaunchInputs minimal_inputs()
{
    UmlLaunchInputs inputs;
    inputs.cache_dir = "/data/storage/el2/cache";
    inputs.management_dir = "/data/storage/el2/cache/uml-management";
    inputs.disk_directory = "/data/storage/el2/base/files/vm/uml";
    return inputs;
}

void starts_from_the_worker_defaults()
{
    UmlLaunchRequest request;
    const auto *built = request.Build(minimal_inputs()) == 0 ? request.get() : nullptr;
    expect(built != nullptr, "minimal inputs build a request");
    if (!built)
        return;
    expect(built->version == HISH_UML_LAUNCH_VERSION, "launch request carries its version");
    expect(built->size == sizeof(HishUmlLaunchRequest), "launch request records its size");
    const auto &session = built->session;
    expect(session.abi_version == HISH_UML_SHELL_ABI_VERSION, "session carries the ABI version");
    expect(session.kernel_fd == -1 && session.control_fd == -1 && session.scanout_fd == -1 &&
        session.scanout_notify_fd == -1 && session.keyboard_fd == -1 && session.mouse_fd == -1,
        "absent descriptors are -1");
    expect(session.share_fds[0] == -1 && session.share_fds[1] == -1, "absent shares are -1");
    expect(session.diagnostics == nullptr && session.disk_path == nullptr &&
        session.readonly_disk_path == nullptr, "no disk path or diagnostics are forced");
    expect(session.enable_vsock == 0 && session.enable_network == 0, "devices stay off unless requested");
    expect(session.guest_arg_count == 0 && session.guest_args == nullptr, "no guest arguments by default");
    expect(session.host_forward_count == 0 && session.host_forwards[0][0] == '\0',
        "no host forwards by default");
    expect(session.guest_memory_bytes == 512ULL * kMib, "memory defaults to the 512 MiB window");
    expect(built->disk_name == nullptr && built->disk_directory == nullptr && built->disk_size == 0,
        "no persistent disk unless described");
}

void clamps_memory_to_the_valid_windows()
{
    const std::vector<std::pair<int, uint64_t>> cases = {
        {0, 512 * kMib}, {256, 512 * kMib}, {512, 512 * kMib}, {513, 1024 * kMib},
        {1024, 1024 * kMib}, {1025, 2048 * kMib}, {2048, 2048 * kMib}, {8192, 2048 * kMib},
    };
    for (const auto &[memory_mib, expected] : cases) {
        auto inputs = minimal_inputs();
        inputs.memory_mib = memory_mib;
        UmlLaunchRequest request;
        expect(request.Build(inputs) == 0, "request builds for memory " + std::to_string(memory_mib));
        expect(request.get()->session.guest_memory_bytes == expected,
            "memory " + std::to_string(memory_mib) + " MiB maps to " + std::to_string(expected >> 20) + " MiB");
    }
}

void places_the_shared_folders_in_slot_order()
{
    auto inputs = minimal_inputs();
    inputs.share_fds[0] = 17;
    inputs.share_fds[1] = 19;
    UmlLaunchRequest request;
    expect(request.Build(inputs) == 0, "request builds with shares");
    expect(request.get()->session.share_fds[0] == 17 && request.get()->session.share_fds[1] == 19,
        "share descriptors keep their slot order");
}

void passes_the_read_only_hint_only_when_requested()
{
    // The guest init reads the hint from /proc/cmdline and mounts the shared
    // folder read-only; uml-ohos passes unknown parameters through to init.
    {
        auto inputs = minimal_inputs();
        UmlLaunchRequest request;
        expect(request.Build(inputs) == 0, "request builds without the hint");
        expect(request.get()->session.guest_arg_count == 0, "a writable shared folder adds no guest argument");
    }
    {
        auto inputs = minimal_inputs();
        inputs.shared_folder_readonly = true;
        UmlLaunchRequest request;
        expect(request.Build(inputs) == 0, "request builds with the hint");
        const auto &session = request.get()->session;
        expect(session.guest_arg_count == 1, "the read-only hint is one guest argument");
        expect(std::strcmp(session.guest_args[0], "hish_shared_ro=1") == 0, "guest argument is hish_shared_ro=1");
    }
}

void owns_the_strings_the_request_borrows()
{
    auto inputs = minimal_inputs();
    UmlLaunchRequest request;
    expect(request.Build(inputs) == 0, "request builds");
    const auto *built = request.get();
    const auto *cache = built->session.cache_dir;
    inputs.cache_dir = "/changed";
    expect(std::strcmp(cache, "/data/storage/el2/cache") == 0, "request strings survive input changes");
}

void describes_the_persistent_disk()
{
    auto inputs = minimal_inputs();
    inputs.disk_name = "hish-alpine-v1.img";
    inputs.disk_seed_fd = 21;
    inputs.disk_seed_length = 5086122;
    inputs.disk_size = 1024 * kMib;
    UmlLaunchRequest request;
    expect(request.Build(inputs) == 0, "request builds with a disk");
    const auto *built = request.get();
    expect(std::strcmp(built->disk_directory, "/data/storage/el2/base/files/vm/uml") == 0, "disk directory");
    expect(std::strcmp(built->disk_name, "hish-alpine-v1.img") == 0, "disk name");
    expect(built->disk_seed.fd == 21 && built->disk_seed.offset == 0 && built->disk_seed.length == 5086122,
        "seed media descriptor");
    expect(built->disk_size == 1024 * kMib, "expanded disk size");
}

void places_host_forwards_in_the_session()
{
    {
        auto inputs = minimal_inputs();
        inputs.enable_network = true;
        inputs.host_forwards = {"0.0.0.0:18000-8000", "127.0.0.1:2222-10.0.2.15:22"};
        UmlLaunchRequest request;
        expect(request.Build(inputs) == 0, "request builds with host forwards");
        const auto &session = request.get()->session;
        expect(session.host_forward_count == 2, "every mapping reaches the session");
        expect(std::strcmp(session.host_forwards[0], "0.0.0.0:18000-8000") == 0, "first mapping text");
        expect(std::strcmp(session.host_forwards[1], "127.0.0.1:2222-10.0.2.15:22") == 0,
            "second mapping text");
    }
    {
        auto inputs = minimal_inputs();
        inputs.host_forwards = {"18000-8000"};
        UmlLaunchRequest request;
        expect(request.Build(inputs) == -EINVAL, "mappings need the guest network");
    }
    {
        auto inputs = minimal_inputs();
        inputs.enable_network = true;
        inputs.host_forwards.assign(HISH_UML_MAX_HOST_FORWARDS + 1, "18000-8000");
        UmlLaunchRequest request;
        expect(request.Build(inputs) == -EINVAL, "more than the ABI limit is refused");
    }
    {
        auto inputs = minimal_inputs();
        inputs.enable_network = true;
        inputs.host_forwards = {std::string(HISH_UML_MAX_HOST_FORWARD_BYTES, 'x')};
        UmlLaunchRequest request;
        expect(request.Build(inputs) == -EINVAL, "an oversized specification is refused");
    }
    {
        auto inputs = minimal_inputs();
        inputs.enable_network = true;
        inputs.host_forwards = {""};
        UmlLaunchRequest request;
        expect(request.Build(inputs) == -EINVAL, "an empty specification is refused");
    }
}

void carries_the_media_and_report_descriptors()
{
    auto inputs = minimal_inputs();
    inputs.console_fd = 5;
    inputs.initramfs_fd = 6;
    inputs.initramfs_length = 1022141;
    inputs.report_fd = 7;
    inputs.enable_network = true;
    UmlLaunchRequest request;
    expect(request.Build(inputs) == 0, "request builds with media");
    const auto &session = request.get()->session;
    expect(session.console_fd == 5 && session.initramfs_fd == 6, "console and ramdisk descriptors");
    expect(session.initramfs_offset == 0 && session.initramfs_length == 1022141, "ramdisk media range");
    expect(request.get()->report_fd == 7, "exit report descriptor");
    expect(std::strcmp(session.management_dir, "/data/storage/el2/cache/uml-management") == 0,
        "management console directory");
    expect(session.enable_network == 1, "network switch");
    expect(session.hvc_console == 1, "HiSH consoles are hvc0");
}

void rejects_paths_the_worker_would_reject()
{
    {
        auto inputs = minimal_inputs();
        inputs.cache_dir = "relative/cache";
        UmlLaunchRequest request;
        expect(request.Build(inputs) == -EINVAL, "a relative cache directory is refused");
    }
    {
        auto inputs = minimal_inputs();
        inputs.management_dir.clear();
        UmlLaunchRequest request;
        expect(request.Build(inputs) == -EINVAL, "a missing management directory is refused");
    }
}

void loads_a_worker_with_the_expected_contract(const std::string &stubs)
{
    UmlShellWorker worker;
    expect(LoadShellWorker((stubs + "/libgood.so").c_str(), {kLaunch.c_str(), kImports.c_str()}, worker) == 0,
        "matching contract loads");
    expect(worker.entry != nullptr, "the typed entry is resolved");
}

void rejects_a_worker_built_against_other_headers(const std::string &stubs)
{
    UmlShellWorker worker;
    expect(LoadShellWorker((stubs + "/libother.so").c_str(), {kLaunch.c_str(), kImports.c_str()}, worker) ==
        -ENOEXEC, "a foreign launch contract is rejected");
    expect(worker.entry == nullptr && worker.handle == nullptr, "a rejected worker leaves nothing loaded");
}

void rejects_a_worker_without_the_entry(const std::string &stubs)
{
    UmlShellWorker worker;
    expect(LoadShellWorker((stubs + "/libmissing.so").c_str(), {kLaunch.c_str(), kImports.c_str()}, worker) ==
        -ENOEXEC, "a worker without the entry is rejected");
}

void rejects_a_missing_library(const std::string &stubs)
{
    UmlShellWorker worker;
    expect(LoadShellWorker((stubs + "/libabsent.so").c_str(), {kLaunch.c_str(), kImports.c_str()}, worker) ==
        -ENOENT, "a missing library reports ENOENT");
}

} // namespace

int main(int argc, char **argv)
{
    if (argc != 2)
        return 2;
    const std::string stubs = argv[1];
    starts_from_the_worker_defaults();
    clamps_memory_to_the_valid_windows();
    places_the_shared_folders_in_slot_order();
    passes_the_read_only_hint_only_when_requested();
    owns_the_strings_the_request_borrows();
    describes_the_persistent_disk();
    places_host_forwards_in_the_session();
    carries_the_media_and_report_descriptors();
    rejects_paths_the_worker_would_reject();
    loads_a_worker_with_the_expected_contract(stubs);
    rejects_a_worker_built_against_other_headers(stubs);
    rejects_a_worker_without_the_entry(stubs);
    rejects_a_missing_library(stubs);
    return testsupport::report("uml_launch");
}
