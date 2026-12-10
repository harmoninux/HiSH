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
        session.scanout_notify_fd == -1 && session.keyboard_fd == -1 && session.mouse_fd == -1 &&
        session.touch_fd == -1, "absent descriptors are -1");
    expect(session.share_fds[0] == -1 && session.share_fds[1] == -1, "absent shares are -1");
    expect(session.diagnostics == nullptr && session.disk_path == nullptr &&
        session.readonly_disk_path == nullptr, "no disk path or diagnostics are forced");
    expect(session.enable_vsock == 0 && session.enable_network == 0, "devices stay off unless requested");
    expect(session.initramfs_fd == -1 && session.initramfs_offset == 0 && session.initramfs_length == 0,
        "no initramfs selects a direct root boot");
    expect(session.guest_arg_count == 5, "the direct root boot passes five guest arguments");
    expect(std::strcmp(session.guest_args[0], "root=/dev/ubda1") == 0, "root device");
    expect(std::strcmp(session.guest_args[1], "rw") == 0, "writable root");
    expect(std::strcmp(session.guest_args[2], "rootfstype=ext4") == 0, "root filesystem type");
    expect(std::strcmp(session.guest_args[3], "init=/init") == 0, "default guest init");
    expect(std::strcmp(session.guest_args[4], "rootflags=noinit_itable") == 0,
        "the root mount defers inode table initialization");
    expect(session.host_forward_count == 0 && session.host_forwards[0][0] == '\0',
        "no host forwards by default");
    expect(session.guest_memory_bytes == 512ULL * kMib, "memory defaults to the 512 MiB window");
    expect(session.cpu_count == 1, "cpu count defaults to one");
    expect(built->disk_name == nullptr && built->disk_directory == nullptr && built->disk_size == 0,
        "no persistent disk unless described");
}

void accepts_memory_within_the_native_window()
{
    const std::vector<int> valid = {512, 1024, 2048, 4096, 6144, 8192, 9215};
    for (const int memory_mib : valid) {
        auto inputs = minimal_inputs();
        inputs.memory_mib = memory_mib;
        UmlLaunchRequest request;
        expect(request.Build(inputs) == 0, "request builds for memory " + std::to_string(memory_mib));
        expect(request.get()->session.guest_memory_bytes == static_cast<uint64_t>(memory_mib) * kMib,
            "memory " + std::to_string(memory_mib) + " MiB reaches the session unchanged");
    }
    for (const int memory_mib : {0, -1, 9216, 16384}) {
        auto inputs = minimal_inputs();
        inputs.memory_mib = memory_mib;
        UmlLaunchRequest request;
        expect(request.Build(inputs) == -EINVAL,
            "memory " + std::to_string(memory_mib) + " MiB is refused");
    }
}

void carries_the_session_cpu_count()
{
    {
        auto inputs = minimal_inputs();
        inputs.cpu_count = 4;
        UmlLaunchRequest request;
        expect(request.Build(inputs) == 0, "request builds with four vCPUs");
        expect(request.get()->session.cpu_count == 4, "the session receives its vCPU count");
    }
    for (const int cpu : {0, static_cast<int>(HISH_UML_MAX_CPUS) + 1}) {
        auto inputs = minimal_inputs();
        inputs.cpu_count = cpu;
        UmlLaunchRequest request;
        expect(request.Build(inputs) == -EINVAL, "cpu count " + std::to_string(cpu) + " is refused");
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
        expect(request.get()->session.guest_arg_count == 5,
            "a writable shared folder adds no guest argument");
    }
    {
        auto inputs = minimal_inputs();
        inputs.shared_folder_readonly = true;
        UmlLaunchRequest request;
        expect(request.Build(inputs) == 0, "request builds with the hint");
        const auto &session = request.get()->session;
        expect(session.guest_arg_count == 6, "the read-only hint is one more guest argument");
        expect(std::strcmp(session.guest_args[5], "hish_shared_ro=1") == 0,
            "guest argument is hish_shared_ro=1");
    }
}

void passes_the_console_tab_count()
{
    // The guest init starts one supervisor per extra console when it sees
    // hish_tabs=N; the host later registers /dev/tty1../dev/ttyN through
    // mconsole, so no worker ABI change is involved.
    {
        auto inputs = minimal_inputs();
        inputs.tab_slots = 7;
        UmlLaunchRequest request;
        expect(request.Build(inputs) == 0, "request builds with console tabs");
        const auto &session = request.get()->session;
        expect(session.guest_arg_count == 6, "the tab hint is one more guest argument");
        expect(std::strcmp(session.guest_args[5], "hish_tabs=7") == 0, "guest argument is hish_tabs=7");
    }
    {
        auto inputs = minimal_inputs();
        UmlLaunchRequest request;
        expect(request.Build(inputs) == 0 && request.get()->session.guest_arg_count == 5,
            "no tabs by default add no guest argument");
    }
    for (const int tabs : {-1, hish::UmlMaxConsoleTabs + 1}) {
        auto inputs = minimal_inputs();
        inputs.tab_slots = tabs;
        UmlLaunchRequest request;
        expect(request.Build(inputs) == -EINVAL,
            "tab count " + std::to_string(tabs) + " is refused");
    }
}

void carries_the_device_timezone()
{
    // TZ=<POSIX offset> and hish_tz=<IANA> ride the kernel command line; the
    // kernel hands the unknown key=value parameters to init's environment, so
    // the login shell shows the device's local time even on images that ship
    // no zoneinfo (the POSIX form needs none).
    {
        auto inputs = minimal_inputs();
        inputs.timezone = "Asia/Shanghai";
        inputs.timezone_posix = "UTC-8";
        UmlLaunchRequest request;
        expect(request.Build(inputs) == 0, "request builds with a timezone");
        const auto &session = request.get()->session;
        expect(session.guest_arg_count == 7, "both timezone forms are guest arguments");
        expect(std::strcmp(session.guest_args[5], "TZ=UTC-8") == 0,
            "the POSIX offset comes first");
        expect(std::strcmp(session.guest_args[6], "hish_tz=Asia/Shanghai") == 0,
            "the IANA hint follows");
    }
    {
        // The extras keep a fixed order: both timezone forms, then the
        // read-only hint last.
        auto inputs = minimal_inputs();
        inputs.timezone = "Asia/Shanghai";
        inputs.timezone_posix = "UTC-8";
        inputs.shared_folder_readonly = true;
        UmlLaunchRequest request;
        expect(request.Build(inputs) == 0, "request builds with timezone and hint");
        const auto &session = request.get()->session;
        expect(session.guest_arg_count == 8, "every extra reaches the command line");
        expect(std::strcmp(session.guest_args[7], "hish_shared_ro=1") == 0, "hint stays last");
    }
    {
        // An offset zone, a deep IANA path and a 64-character name are valid;
        // each timezone form also works alone.
        auto inputs = minimal_inputs();
        inputs.timezone = "America/Argentina/Buenos_Aires";
        UmlLaunchRequest request;
        expect(request.Build(inputs) == 0, "request builds with a deep zone path");
        expect(std::strcmp(request.get()->session.guest_args[5], "hish_tz=America/Argentina/Buenos_Aires") == 0,
            "the IANA hint works alone");
        UmlLaunchRequest long_request;
        auto long_inputs = minimal_inputs();
        long_inputs.timezone = std::string(62, 'a') + "/x";
        expect(long_request.Build(long_inputs) == 0, "request builds with a 64-character zone name");
        UmlLaunchRequest posix_request;
        auto posix_inputs = minimal_inputs();
        posix_inputs.timezone_posix = "UTC+5:30";
        expect(posix_request.Build(posix_inputs) == 0, "request builds with the POSIX form alone");
        expect(std::strcmp(posix_request.get()->session.guest_args[5], "TZ=UTC+5:30") == 0,
            "the POSIX form works alone");
    }
    for (const std::string &zone : {std::string(""), std::string(" "), std::string("/etc/passwd"),
             std::string("Asia/Shanghai;reboot"), std::string("UTC x"), std::string(65, 'a'),
             std::string("-Etc/GMT-8"), std::string("Asia/Shanghai\n")}) {
        auto inputs = minimal_inputs();
        inputs.timezone = zone;
        UmlLaunchRequest request;
        expect(request.Build(inputs) == (zone.empty() ? 0 : -EINVAL),
            "timezone '" + zone + "' is " + (zone.empty() ? "accepted as empty" : "refused"));
    }
    {
        // Empty is the image default and adds no argument.
        auto inputs = minimal_inputs();
        UmlLaunchRequest request;
        expect(request.Build(inputs) == 0 && request.get()->session.guest_arg_count == 5,
            "empty timezone fields add no guest argument");
    }
}

void validates_timezones_through_the_shared_predicates()
{
    expect(hish::ValidUmlTimezone("UTC"), "UTC is a valid zone");
    expect(hish::ValidUmlTimezone("Etc/GMT-8"), "offset zones are valid");
    expect(hish::ValidUmlTimezone("Asia/Shanghai"), "region zones are valid");
    expect(!hish::ValidUmlTimezone("Asia Shanghai"), "spaces are refused");
    expect(!hish::ValidUmlTimezone("+8"), "a leading sign is refused");
    expect(!hish::ValidUmlTimezone(""), "an empty zone is not a launch value");

    expect(hish::ValidUmlPosixTimezone("UTC"), "UTC alone is valid");
    expect(hish::ValidUmlPosixTimezone("UTC-8"), "whole-hour west offsets are valid");
    expect(hish::ValidUmlPosixTimezone("UTC+5:30"), "half-hour east offsets are valid");
    expect(hish::ValidUmlPosixTimezone("UTC-12:45"), "the generated shape covers quarter zones");
    expect(!hish::ValidUmlPosixTimezone("UTC--8"), "double signs are refused");
    expect(!hish::ValidUmlPosixTimezone("UTC-8:"), "a bare colon is refused");
    expect(!hish::ValidUmlPosixTimezone("UTC-8:5"), "single-digit minutes are refused");
    expect(!hish::ValidUmlPosixTimezone("UTC-8:75"), "minutes over 59 are refused");
    expect(!hish::ValidUmlPosixTimezone("EST5"), "the std name is fixed to UTC");
    expect(!hish::ValidUmlPosixTimezone("utc-8"), "the name is case-sensitive");
    expect(!hish::ValidUmlPosixTimezone(""), "an empty offset is not a launch value");
}

void carries_the_guest_init()
{
    {
        auto inputs = minimal_inputs();
        inputs.init = "/sbin/init";
        UmlLaunchRequest request;
        expect(request.Build(inputs) == 0, "request builds with a distro init");
        const auto &session = request.get()->session;
        expect(std::strcmp(session.guest_args[3], "init=/sbin/init") == 0,
            "the configured init reaches the kernel command line");
    }
    for (const char *init : {"", "init", "/init with space", "/init\"quoted"}) {
        auto inputs = minimal_inputs();
        inputs.init = init;
        UmlLaunchRequest request;
        expect(request.Build(inputs) == -EINVAL,
            std::string("init '") + init + "' is refused");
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
    inputs.disk_name = "hish-alpine-test.img";
    inputs.disk_seed_fd = 21;
    inputs.disk_seed_length = 5086122;
    inputs.disk_size = 1024 * kMib;
    UmlLaunchRequest request;
    expect(request.Build(inputs) == 0, "request builds with a disk");
    const auto *built = request.get();
    expect(std::strcmp(built->disk_directory, "/data/storage/el2/base/files/vm/uml") == 0, "disk directory");
    expect(std::strcmp(built->disk_name, "hish-alpine-test.img") == 0, "disk name");
    expect(built->disk_seed.fd == 21 && built->disk_seed.offset == 0 && built->disk_seed.length == 5086122,
        "seed media descriptor");
    expect(built->disk_size == 1024 * kMib, "expanded disk size");
}

void describes_a_direct_disk_image()
{
    auto inputs = minimal_inputs();
    inputs.disk_path = "/data/storage/el2/base/files/vm/ubuntu.img";
    UmlLaunchRequest request;
    expect(request.Build(inputs) == 0, "request builds with a direct disk image");
    const auto *built = request.get();
    expect(built->session.disk_path != nullptr &&
        std::strcmp(built->session.disk_path, "/data/storage/el2/base/files/vm/ubuntu.img") == 0,
        "the direct disk path reaches the session");
    expect(built->disk_directory == nullptr && built->disk_name == nullptr && built->disk_size == 0,
        "a direct image carries no seed description");
    expect(built->disk_seed.fd == -1 && built->disk_seed.length == 0, "a direct image has no seed media");
    {
        auto conflicting = inputs;
        conflicting.disk_name = "hish-alpine-test.img";
        UmlLaunchRequest conflicting_request;
        expect(conflicting_request.Build(conflicting) == -EINVAL,
            "a direct image and a seed disk name are mutually exclusive");
    }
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

void carries_the_console_and_report_descriptors()
{
    auto inputs = minimal_inputs();
    inputs.console_fd = 5;
    inputs.report_fd = 7;
    inputs.enable_network = true;
    UmlLaunchRequest request;
    expect(request.Build(inputs) == 0, "request builds with descriptors");
    const auto &session = request.get()->session;
    expect(session.console_fd == 5, "console descriptor");
    expect(session.initramfs_fd == -1 && session.initramfs_offset == 0 && session.initramfs_length == 0,
        "the initramfs descriptor is absent");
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
    accepts_memory_within_the_native_window();
    carries_the_session_cpu_count();
    places_the_shared_folders_in_slot_order();
    passes_the_read_only_hint_only_when_requested();
    passes_the_console_tab_count();
    carries_the_device_timezone();
    validates_timezones_through_the_shared_predicates();
    carries_the_guest_init();
    owns_the_strings_the_request_borrows();
    describes_the_persistent_disk();
    describes_a_direct_disk_image();
    places_host_forwards_in_the_session();
    carries_the_console_and_report_descriptors();
    rejects_paths_the_worker_would_reject();
    loads_a_worker_with_the_expected_contract(stubs);
    rejects_a_worker_built_against_other_headers(stubs);
    rejects_a_worker_without_the_entry(stubs);
    rejects_a_missing_library(stubs);
    return testsupport::report("uml_launch");
}
