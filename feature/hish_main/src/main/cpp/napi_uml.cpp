// HiSH UML launcher (engine=uml). MIT glue between the terminal and the
// uml-ohos shell worker (libuml_shell_worker.so), which is loaded at runtime
// through the launch ABI declared in deps/uml/abi. The worker owns disk
// expansion, kernel loading and the session; this file owns the console
// relay, the management console and the shutdown ladder.
#include "include/napi_uml.hpp"

#include "include/uml_console_filter.hpp"
#include "include/uml_disk.hpp"
#include "include/uml_launch.hpp"
#include "include/uml_mconsole.hpp"
#include "include/uml_shutdown.hpp"
#include "uml_worker_contract.h"

#include <hilog/log.h>

#undef LOG_DOMAIN
#undef LOG_TAG
#define LOG_DOMAIN 0x3300
#define LOG_TAG "HiSH"

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <cstring>
#include <fcntl.h>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <new>
#include <poll.h>
#include <pthread.h>
#include <string>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <time.h>
#include <thread>
#include <unistd.h>
#include <vector>

// Shared with napi_init.cpp (external linkage there).
extern napi_threadsafe_function on_shutdown_callback;
// napi_init.cpp: connects the terminal to the serial unix socket and bridges
// it to serial_input_fd. QEMU's startVM spawns it; StartUmlVm does the same.
void serial_output_worker(const char *unix_socket_path);

namespace {

// Each rung of the shutdown ladder waits this long for the guest to end.
constexpr int kUmlStopWaitMs = 8000;

std::mutex uml_state_mtx;
hish::UmlShellWorker uml_worker;
std::string uml_management_dir; // guarded by uml_state_mtx
int uml_console_peer = -1;      // relay's end of the kernel console pair, guarded by uml_state_mtx
std::atomic_bool uml_running{false};
std::atomic_bool uml_stopping{false};
std::atomic_bool uml_resize_pending{false};
// Latest size the terminal asked for, kept even before the session can accept
// it; StartUmlVm replays it once the kernel's mconsole socket appears.
std::atomic<int> uml_console_rows{0};
std::atomic<int> uml_console_cols{0};

// Console tabs. hvc0 stays the boot console and tab 0; every other tab is a
// socketpair whose kernel end is registered as /dev/ttyN through mconsole.
constexpr int kUmlMaxTabs = hish::UmlMaxConsoleTabs;
constexpr size_t kUmlTabPendingBytes = 256 * 1024;
// The guest supervisor writes this OSC sequence when the tab's login shell
// exits while the tab is still open. The host closes the tab and consumes the
// sequence instead of forwarding it to the terminal.
constexpr char kUmlTabExitMarker[] = "\x1b]1959;exit\x07";
constexpr size_t kUmlTabExitMarkerSize = sizeof(kUmlTabExitMarker) - 1;

struct UmlTab {
    int slot = 0;
    int host_fd = -1;   // app end of the socketpair
    int kernel_fd = -1; // fd handed to the kernel; the app owns and closes it
    std::atomic_bool stop{false};
    std::mutex input_mtx;
    std::unique_ptr<hish::UmlConsoleFilter> filter;
    std::atomic<int> rows{0};
    std::atomic<int> cols{0};
    std::atomic_bool resizing{false};
    std::thread reader;
};

struct UmlTabData {
    int slot = 0;
    std::vector<unsigned char> bytes;
};

std::mutex uml_tabs_mtx;
std::map<int, std::shared_ptr<UmlTab>> uml_tabs;
std::map<int, std::string> uml_tab_pending;
std::atomic<int> uml_tabs_granted{0};
std::atomic_bool uml_tabs_seen{false};
std::atomic<napi_threadsafe_function> uml_tab_data_cb{nullptr};
std::atomic<napi_threadsafe_function> uml_tabs_ready_cb{nullptr};
std::atomic<napi_threadsafe_function> uml_tab_exit_cb{nullptr};

/* The guest init answers the launcher's hish_tabs= hint with
 * "[HiSH] Tabs N". Only an image that prints the marker can host console
 * tabs, so an old materialized disk keeps the single-tab UI. The marker may
 * arrive split across reads. */
class UmlTabMarkerScanner {
public:
    void Feed(const unsigned char *data, size_t size)
    {
        if (seen_)
            return;
        window_.append(reinterpret_cast<const char *>(data), size);
        static constexpr char prefix[] = "[HiSH] Tabs ";
        constexpr size_t prefix_size = sizeof(prefix) - 1;
        size_t position;
        while ((position = window_.find(prefix, 0, prefix_size)) != std::string::npos) {
            const size_t digits = position + prefix_size;
            size_t end = digits;
            while (end < window_.size() && window_[end] >= '0' && window_[end] <= '9')
                end++;
            if (end == digits) {
                window_.erase(0, digits);
                continue;
            }
            // A single digit at the end of the read may still gain a second
            // one; the init writes at most two.
            if (end == window_.size() && end - digits < 2)
                return;
            int slots = 0;
            for (size_t index = digits; index < end; ++index)
                slots = slots * 10 + (window_[index] - '0');
            if (slots > kUmlMaxTabs)
                slots = kUmlMaxTabs;
            seen_ = true;
            window_.clear();
            uml_tabs_granted = slots;
            uml_tabs_seen = true;
            OH_LOG_INFO(LOG_APP, "console tabs marker: slots=%{public}d", slots);
            if (const auto callback = uml_tabs_ready_cb.load()) {
                auto *value = new (std::nothrow) int(slots);
                if (value != nullptr &&
                    napi_call_threadsafe_function(callback, value, napi_tsfn_nonblocking) != napi_ok)
                    delete value;
            }
            return;
        }
        if (window_.size() > 128)
            window_.erase(0, window_.size() - 128);
    }

private:
    std::string window_;
    bool seen_ = false;
};

/* Consumes the supervisor's exit marker from a tab's output. The marker may
 * arrive split across reads; a suffix that could still grow into it is held
 * back until the next read, everything else is forwarded immediately. */
class UmlTabExitScanner {
public:
    bool Feed(const unsigned char *data, size_t size, std::vector<unsigned char> &out)
    {
        if (seen_) {
            out.insert(out.end(), data, data + size);
            return false;
        }
        window_.append(reinterpret_cast<const char *>(data), size);
        const size_t position = window_.find(kUmlTabExitMarker, 0, kUmlTabExitMarkerSize);
        if (position != std::string::npos) {
            out.insert(out.end(), window_.begin(), window_.begin() + position);
            const size_t after = position + kUmlTabExitMarkerSize;
            out.insert(out.end(), window_.begin() + after, window_.end());
            window_.clear();
            seen_ = true;
            return true;
        }
        size_t keep = 0;
        const size_t longest = std::min(window_.size(), kUmlTabExitMarkerSize - 1);
        for (size_t length = longest; length > 0; --length) {
            if (std::memcmp(window_.data() + window_.size() - length, kUmlTabExitMarker, length) == 0) {
                keep = length;
                break;
            }
        }
        out.insert(out.end(), window_.begin(), window_.end() - keep);
        window_.erase(0, window_.size() - keep);
        return false;
    }

private:
    std::string window_;
    bool seen_ = false;
};

void call_on_tab_data(napi_env env, napi_value js_callback, void *, void *data)
{
    std::unique_ptr<UmlTabData> chunk(static_cast<UmlTabData *>(data));
    if (!chunk)
        return;
    napi_value args[2];
    napi_create_int32(env, chunk->slot, &args[0]);
    void *bytes = nullptr;
    napi_value buffer = nullptr;
    if (napi_create_arraybuffer(env, chunk->bytes.size(), &bytes, &buffer) == napi_ok && bytes != nullptr)
        std::memcpy(bytes, chunk->bytes.data(), chunk->bytes.size());
    else
        napi_get_undefined(env, &buffer);
    args[1] = buffer;
    napi_value global = nullptr;
    napi_get_global(env, &global);
    napi_call_function(env, global, js_callback, 2, args, nullptr);
}

void call_on_tabs_ready(napi_env env, napi_value js_callback, void *, void *data)
{
    std::unique_ptr<int> slots(static_cast<int *>(data));
    napi_value argument = nullptr;
    napi_create_int32(env, slots ? *slots : 0, &argument);
    napi_value global = nullptr;
    napi_get_global(env, &global);
    napi_call_function(env, global, js_callback, 1, &argument, nullptr);
}

void call_on_tab_exit(napi_env env, napi_value js_callback, void *, void *data)
{
    std::unique_ptr<int> slot(static_cast<int *>(data));
    napi_value argument = nullptr;
    napi_create_int32(env, slot ? *slot : 0, &argument);
    napi_value global = nullptr;
    napi_get_global(env, &global);
    napi_call_function(env, global, js_callback, 1, &argument, nullptr);
}

/* ArkTS closes the tab through the usual path. The page registers this
 * callback before it can create a tab, so a missing callback means the
 * session is already going away and the slot can be dropped. */
void NotifyUmlTabExit(int slot)
{
    const auto callback = uml_tab_exit_cb.load();
    if (callback == nullptr)
        return;
    auto *value = new (std::nothrow) int(slot);
    if (value == nullptr)
        return;
    if (napi_call_threadsafe_function(callback, value, napi_tsfn_nonblocking) != napi_ok)
        delete value;
}

/* Called on a tab's reader thread. Before ArkTS registers its callback the
 * bytes wait in a bounded per-slot buffer, so a shell that starts early does
 * not lose its prompt. */
void DispatchTabData(int slot, const unsigned char *data, size_t size)
{
    const auto callback = uml_tab_data_cb.load();
    if (callback == nullptr) {
        std::lock_guard<std::mutex> lock(uml_tabs_mtx);
        std::string &pending = uml_tab_pending[slot];
        pending.append(reinterpret_cast<const char *>(data), size);
        if (pending.size() > kUmlTabPendingBytes)
            pending.erase(0, pending.size() - kUmlTabPendingBytes);
        return;
    }
    auto *chunk = new (std::nothrow) UmlTabData;
    if (chunk == nullptr)
        return;
    chunk->slot = slot;
    try {
        chunk->bytes.assign(data, data + size);
    } catch (...) {
        delete chunk;
        return;
    }
    if (napi_call_threadsafe_function(callback, chunk, napi_tsfn_nonblocking) != napi_ok)
        delete chunk;
}

void PumpUmlTab(const std::shared_ptr<UmlTab> &tab)
{
    unsigned char buffer[2048];
    UmlTabExitScanner exit_scanner;
    for (;;) {
        if (tab->stop.load())
            break;
        struct pollfd source = {tab->host_fd, POLLIN, 0};
        const int ready = poll(&source, 1, 200);
        if (ready < 0) {
            if (errno == EINTR)
                continue;
            break;
        }
        if (ready == 0)
            continue;
        const ssize_t got = read(tab->host_fd, buffer, sizeof(buffer));
        if (got < 0) {
            if (errno == EINTR || errno == EAGAIN)
                continue;
            break;
        }
        if (got == 0)
            break;
        std::vector<unsigned char> passthrough;
        const bool exited = exit_scanner.Feed(buffer, static_cast<size_t>(got), passthrough);
        if (!passthrough.empty())
            DispatchTabData(tab->slot, passthrough.data(), passthrough.size());
        if (exited) {
            OH_LOG_INFO(LOG_APP, "console tab exit: slot=%{public}d", tab->slot);
            NotifyUmlTabExit(tab->slot);
        }
    }
}

/* Session teardown: the kernel is gone, so only the descriptors remain. */
void CloseAllUmlTabs()
{
    std::vector<std::shared_ptr<UmlTab>> tabs;
    {
        std::lock_guard<std::mutex> lock(uml_tabs_mtx);
        for (auto &entry : uml_tabs)
            tabs.push_back(entry.second);
        uml_tabs.clear();
        uml_tab_pending.clear();
    }
    for (const auto &tab : tabs) {
        tab->stop = true;
        if (tab->host_fd >= 0)
            shutdown(tab->host_fd, SHUT_RDWR);
    }
    for (const auto &tab : tabs) {
        if (tab->reader.joinable())
            tab->reader.join();
        std::lock_guard<std::mutex> lock(tab->input_mtx);
        if (tab->host_fd >= 0) {
            close(tab->host_fd);
            tab->host_fd = -1;
        }
        if (tab->kernel_fd >= 0) {
            close(tab->kernel_fd);
            tab->kernel_fd = -1;
        }
    }
    uml_tabs_granted = 0;
    uml_tabs_seen = false;
}

std::shared_ptr<UmlTab> FindUmlTab(int slot)
{
    std::lock_guard<std::mutex> lock(uml_tabs_mtx);
    const auto entry = uml_tabs.find(slot);
    return entry == uml_tabs.end() ? nullptr : entry->second;
}

std::string GetUmlManagementDir()
{
    std::lock_guard<std::mutex> lock(uml_state_mtx);
    return uml_management_dir;
}

bool load_uml_worker()
{
#ifdef __aarch64__
    std::lock_guard<std::mutex> lock(uml_state_mtx);
    if (uml_worker.entry != nullptr)
        return true;
    const int error = hish::LoadShellWorker("libuml_shell_worker.so",
        {HISH_UML_LAUNCH_SHA256, HISH_UML_IMPORTS_SHA256}, uml_worker);
    if (error != 0) {
        OH_LOG_ERROR(LOG_APP, "libuml_shell_worker.so rejected: errno=%{public}d", -error);
        return false;
    }
    return true;
#else
    return false;
#endif
}

int open_directory(const std::string &path)
{
    if (path.empty())
        return -1;
    return open(path.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC);
}

uint64_t fd_size(int fd)
{
    struct stat status{};
    return fstat(fd, &status) == 0 && status.st_size > 0 ? static_cast<uint64_t>(status.st_size) : 0ULL;
}

std::string get_string_opt(napi_env env, napi_value object, const char *key)
{
    napi_value value = nullptr;
    napi_create_string_utf8(env, key, NAPI_AUTO_LENGTH, &value);
    napi_get_property(env, object, value, &value);
    napi_valuetype type = napi_undefined;
    if (napi_typeof(env, value, &type) != napi_ok || type != napi_string)
        return {};
    size_t size = 0;
    napi_get_value_string_utf8(env, value, nullptr, 0, &size);
    std::string result(size, '\0');
    napi_get_value_string_utf8(env, value, result.data(), size + 1, &size);
    result.resize(size);
    return result;
}

int get_int_opt(napi_env env, napi_value object, const char *key, int fallback)
{
    napi_value value = nullptr;
    napi_create_string_utf8(env, key, NAPI_AUTO_LENGTH, &value);
    napi_get_property(env, object, value, &value);
    napi_valuetype type = napi_undefined;
    if (napi_typeof(env, value, &type) != napi_ok || type != napi_number)
        return fallback;
    double number = 0;
    napi_get_value_double(env, value, &number);
    return static_cast<int>(number);
}

bool get_bool_opt(napi_env env, napi_value object, const char *key, bool fallback)
{
    napi_value value = nullptr;
    napi_create_string_utf8(env, key, NAPI_AUTO_LENGTH, &value);
    napi_get_property(env, object, value, &value);
    napi_valuetype type = napi_undefined;
    if (napi_typeof(env, value, &type) != napi_ok || type != napi_boolean)
        return fallback;
    bool result = fallback;
    napi_get_value_bool(env, value, &result);
    return result;
}

// Optional array of strings; absent leaves the list empty. Each entry is one
// SLiRP host-forward specification, bounded by the worker ABI.
bool get_string_array_opt(napi_env env, napi_value object, const char *key, std::vector<std::string> &values)
{
    napi_value name = nullptr;
    napi_value value = nullptr;
    napi_create_string_utf8(env, key, NAPI_AUTO_LENGTH, &name);
    napi_get_property(env, object, name, &value);
    napi_valuetype type = napi_undefined;
    if (napi_typeof(env, value, &type) != napi_ok)
        return false;
    if (type == napi_undefined)
        return true;
    bool array = false;
    uint32_t length = 0;
    if (napi_is_array(env, value, &array) != napi_ok || !array ||
        napi_get_array_length(env, value, &length) != napi_ok ||
        length > HISH_UML_MAX_HOST_FORWARDS)
        return false;
    values.clear();
    values.reserve(length);
    for (uint32_t index = 0; index < length; ++index) {
        napi_value item = nullptr;
        napi_valuetype item_type = napi_undefined;
        size_t size = 0;
        if (napi_get_element(env, value, index, &item) != napi_ok ||
            napi_typeof(env, item, &item_type) != napi_ok || item_type != napi_string ||
            napi_get_value_string_utf8(env, item, nullptr, 0, &size) != napi_ok ||
            size == 0 || size >= HISH_UML_MAX_HOST_FORWARD_BYTES)
            return false;
        std::string spec(size + 1, '\0');
        if (napi_get_value_string_utf8(env, item, spec.data(), spec.size(), &size) != napi_ok)
            return false;
        spec.resize(size);
        values.push_back(std::move(spec));
    }
    return true;
}

bool write_all(int fd, const unsigned char *data, size_t length)
{
    while (length > 0) {
        const ssize_t sent = write(fd, data, length);
        if (sent < 0) {
            if (errno == EINTR)
                continue;
            if (errno != EAGAIN && errno != EWOULDBLOCK)
                return false;
            pollfd writable{fd, POLLOUT, 0};
            if (poll(&writable, 1, -1) < 0 && errno != EINTR)
                return false;
            continue;
        }
        data += sent;
        length -= static_cast<size_t>(sent);
    }
    return true;
}

/* Bridge one terminal client to the kernel console. User input passes the
 * launcher-command filter first. */
void PumpClient(int client, int kernel_fd, UmlTabMarkerScanner &scanner, hish::UmlConsoleFilter &filter)
{
    unsigned char buffer[2048];
    std::vector<unsigned char> passthrough;
    for (;;) {
        struct pollfd fds[2] = {{client, POLLIN, 0}, {kernel_fd, POLLIN, 0}};
        if (poll(fds, 2, -1) < 0) {
            if (errno == EINTR)
                continue;
            return;
        }
        if (fds[0].revents != 0) {
            const ssize_t got = read(client, buffer, sizeof(buffer));
            if (got < 0 && errno == EINTR)
                continue;
            if (got <= 0)
                return;
            passthrough.clear();
            filter.Feed(buffer, static_cast<size_t>(got), passthrough);
            if (!passthrough.empty() && !write_all(kernel_fd, passthrough.data(), passthrough.size()))
                return;
        }
        if (fds[1].revents != 0) {
            const ssize_t got = read(kernel_fd, buffer, sizeof(buffer));
            if (got < 0 && errno == EINTR)
                continue;
            if (got <= 0)
                return;
            scanner.Feed(buffer, static_cast<size_t>(got));
            if (!write_all(client, buffer, static_cast<size_t>(got)))
                return;
        }
    }
}

/* Accept serial-unix-socket clients and bridge them to the kernel console
 * socketpair end. A client disconnect only ends that client; the kernel keeps
 * running and the next connection takes over. */
void RelayConsole(int listen_fd, int kernel_fd, const std::shared_ptr<UmlTabMarkerScanner> &scanner)
{
    {
        std::lock_guard<std::mutex> lock(uml_state_mtx);
        uml_console_peer = kernel_fd;
    }
    hish::UmlConsoleFilter filter(
        [](const std::string &) {
            // The relay thread must keep pumping while the guest shuts down.
            std::thread([] { StopUmlVm(); }).detach();
        },
        [](const std::string &command) {
            OH_LOG_WARN(LOG_APP, "console command not supported: %{public}s", command.c_str());
        });
    for (;;) {
        struct pollfd fds[2] = {{listen_fd, POLLIN, 0}, {kernel_fd, POLLIN, 0}};
        if (poll(fds, 2, -1) < 0) {
            if (errno == EINTR)
                continue;
            break;
        }
        if (fds[1].revents & (POLLHUP | POLLERR))
            break; // kernel side closed: the session is ending
        if (!(fds[0].revents & POLLIN))
            continue;
        int client = accept4(listen_fd, nullptr, nullptr, SOCK_CLOEXEC);
        if (client < 0) {
            if (errno == EINTR)
                continue;
            break;
        }
        OH_LOG_INFO(LOG_APP, "console client connected: fd=%{public}d", client);
        PumpClient(client, kernel_fd, *scanner, filter);
        close(client);
        OH_LOG_INFO(LOG_APP, "console client disconnected: fd=%{public}d", client);
    }
    {
        std::lock_guard<std::mutex> lock(uml_state_mtx);
        uml_console_peer = -1;
    }
    close(listen_fd);
    close(kernel_fd);
    OH_LOG_INFO(LOG_APP, "console relay finished");
}

/* The worker reports the session result on result_fd and closes nothing: the
 * launcher owns that descriptor, so EOF also arrives when no report comes. */
void WatchExitReport(int result_fd)
{
    HishUmlExitReport report{};
    auto *bytes = reinterpret_cast<char *>(&report);
    size_t offset = 0;
    while (offset < sizeof(report)) {
        const ssize_t got = read(result_fd, bytes + offset, sizeof(report) - offset);
        if (got < 0 && errno == EINTR)
            continue;
        if (got <= 0)
            break;
        offset += static_cast<size_t>(got);
    }
    close(result_fd);
    uml_running = false;
    CloseAllUmlTabs();
    if (offset == sizeof(report) && report.version == HISH_UML_REPORT_VERSION) {
        OH_LOG_INFO(LOG_APP, "UML session ended: errno=%{public}d entry=%{public}d shutdown=%{public}d",
            report.error, report.entry, report.shutdown);
    } else {
        OH_LOG_WARN(LOG_APP, "UML session report unusable: %{public}zu/%{public}zu bytes", offset,
            sizeof(report));
    }
    if (on_shutdown_callback != nullptr)
        napi_call_threadsafe_function(on_shutdown_callback, nullptr, napi_tsfn_nonblocking);
}

int mconsole_call(const std::string &directory, std::string_view action)
{
    std::string reply;
    const int error = hish::UmlMconsoleRequest(directory, action, &reply);
    OH_LOG_INFO(LOG_APP, "mconsole %{public}s: errno=%{public}d reply=%{public}s", std::string(action).c_str(),
        error, reply.c_str());
    if (error != 0)
        return error;
    if (action == "sysrq i" && reply != "sysrq i ok")
        return -EPROTO;
    return 0;
}

} // namespace

bool IsUmlAvailable()
{
    return load_uml_worker();
}

bool StartUmlVm(const std::string &serial_unix_socket, int memory, int cpu, const std::string &init,
    const std::string &image_path, const std::string &disk_name, const std::string &seed_name,
    const std::string &shared_folder, bool shared_readonly, bool usershare,
    const std::vector<std::string> &host_forwards, const std::string &files_dir,
    const std::string &cache_dir, const std::string &timezone, const std::string &timezone_posix,
    int tab_slots)
{
#ifdef __aarch64__
    if (cpu < 1 || cpu > static_cast<int>(HISH_UML_MAX_CPUS)) {
        OH_LOG_ERROR(LOG_APP, "invalid UML cpu count: %{public}d", cpu);
        return false;
    }
    if (tab_slots < 0 || tab_slots > hish::UmlMaxConsoleTabs) {
        OH_LOG_ERROR(LOG_APP, "invalid UML console tab count: %{public}d", tab_slots);
        return false;
    }
    if (init.empty() || init.front() != '/' || init.find_first_of(" \t\n\r\"") != std::string::npos) {
        OH_LOG_ERROR(LOG_APP, "invalid UML init path");
        return false;
    }
    if (!image_path.empty() && !disk_name.empty()) {
        OH_LOG_ERROR(LOG_APP, "an UML disk image and a seed disk name are mutually exclusive");
        return false;
    }
    if (image_path.empty() && disk_name.empty()) {
        OH_LOG_ERROR(LOG_APP, "an UML launch needs either a disk image or a seed disk name");
        return false;
    }
    // The built-in seeds are a fixed pair shipped in the rawfile. Reject any
    // other name so a path traversal cannot reach another file.
    const bool known_seed =
        seed_name == "hish-alpine.extents.gz" || seed_name == "hish-debian.extents.gz";
    if (image_path.empty() && !known_seed) {
        OH_LOG_ERROR(LOG_APP, "unknown UML seed disk: %{public}s", seed_name.c_str());
        return false;
    }
    if (!image_path.empty() &&
        (image_path.front() != '/' || image_path.find_first_of(",: \t\n\r") != std::string::npos)) {
        OH_LOG_ERROR(LOG_APP, "invalid UML disk image path");
        return false;
    }
    if (!disk_name.empty() &&
        (disk_name.find('/') != std::string::npos || disk_name == "." || disk_name == "..")) {
        OH_LOG_ERROR(LOG_APP, "invalid UML disk name");
        return false;
    }
    if (!image_path.empty()) {
        struct stat image{};
        if (stat(image_path.c_str(), &image) != 0 || !S_ISREG(image.st_mode) || image.st_size <= 0 ||
            image.st_size % 512 != 0) {
            OH_LOG_ERROR(LOG_APP, "open UML disk image failed: errno=%{public}d", errno);
            return false;
        }
    }
    bool expected = false;
    if (!uml_running.compare_exchange_strong(expected, true)) {
        OH_LOG_ERROR(LOG_APP, "an UML session is already running");
        return false;
    }
    if (!load_uml_worker()) {
        uml_running = false;
        return false;
    }
    {
        std::lock_guard<std::mutex> lock(uml_tabs_mtx);
        uml_tab_pending.clear();
    }
    uml_tabs_granted = 0;
    uml_tabs_seen = false;

    // The kernel creates <management_dir>/mconsole; drop a stale one.
    auto management_dir = cache_dir + "/uml-management";
    if (mkdir(management_dir.c_str(), 0755) != 0 && errno != EEXIST) {
        OH_LOG_ERROR(LOG_APP, "mkdir uml-management failed: errno=%{public}d", errno);
        uml_running = false;
        return false;
    }
    unlink((management_dir + "/mconsole").c_str());

    const std::string disk_dir = files_dir + "/vm/uml";
    const std::string built_in_disk = disk_name;
    std::string resolved_image = image_path;
    int seed_fd = -1;
    if (image_path.empty()) {
        seed_fd = open((disk_dir + "/" + seed_name).c_str(), O_RDONLY | O_CLOEXEC);
        if (seed_fd < 0)
            OH_LOG_WARN(LOG_APP, "open disk seed %{public}s failed (keep existing image): errno=%{public}d",
                seed_name.c_str(), errno);
        const std::string disk_path = disk_dir + "/" + built_in_disk;
        if (seed_fd >= 0) {
            const uint64_t seed_length = fd_size(seed_fd);
            // UML mode is unreleased; a disk of another size comes from an
            // earlier layout and is replaced from the seed. The old file stays
            // in place until the replacement is complete.
            struct stat old_disk {};
            if (stat(disk_path.c_str(), &old_disk) == 0 && S_ISREG(old_disk.st_mode) &&
                static_cast<uint64_t>(old_disk.st_size) != hish::UmlDiskBytes)
                OH_LOG_WARN(LOG_APP, "replacing the UML disk (%{public}d MiB)",
                    static_cast<int>(old_disk.st_size / (1024 * 1024)));
            const int prepared = hish::PrepareUmlDisk(disk_dir, built_in_disk, hish::UmlDiskBytes, seed_fd,
                seed_length);
            if (prepared != 0) {
                OH_LOG_ERROR(LOG_APP, "prepare the UML disk failed: errno=%{public}d", prepared);
                close(seed_fd);
                uml_running = false;
                return false;
            }
            OH_LOG_INFO(LOG_APP, "UML disk ready: %{public}s, %{public}d MiB sparse", disk_path.c_str(),
                static_cast<int>(hish::UmlDiskBytes / (1024 * 1024)));
        } else {
            // The seed is missing (older build or a broken resource). A disk
            // materialized by an earlier run still boots through the direct
            // image path; the worker requires a seed descriptor otherwise.
            struct stat disk {};
            if (stat(disk_path.c_str(), &disk) == 0 && S_ISREG(disk.st_mode) && disk.st_size > 0 &&
                disk.st_size % 512 == 0) {
                resolved_image = disk_path;
                OH_LOG_INFO(LOG_APP, "using the existing UML disk without a seed");
            } else {
                OH_LOG_ERROR(LOG_APP, "no UML seed and no materialized disk");
                uml_running = false;
                return false;
            }
        }
    }

    const int share_fds[HISH_UML_SHARE_SLOTS] = {
        open_directory(shared_folder),
        usershare ? open_directory("/storage/Users/currentUser") : -1,
    };
    if (!shared_folder.empty() && share_fds[0] < 0)
        OH_LOG_WARN(LOG_APP, "open shared folder failed: errno=%{public}d", errno);

    int console_pair[2] = {-1, -1};
    int result_pair[2] = {-1, -1};
    if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, console_pair) != 0 ||
        socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, result_pair) != 0) {
        OH_LOG_ERROR(LOG_APP, "socketpair failed: errno=%{public}d", errno);
        for (const int fd : {seed_fd, share_fds[0], share_fds[1]})
            if (fd >= 0)
                close(fd);
        uml_running = false;
        return false;
    }

    if (access(serial_unix_socket.c_str(), F_OK) == 0)
        unlink(serial_unix_socket.c_str());
    const int listen_fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    struct sockaddr_un address{};
    address.sun_family = AF_UNIX;
    // The terminal connects to this path; without sun_path the listener has no
    // filesystem name and serial_output_worker never finds it.
    const bool serial_path_fits = serial_unix_socket.size() < sizeof(address.sun_path);
    if (serial_path_fits)
        memcpy(address.sun_path, serial_unix_socket.c_str(), serial_unix_socket.size());
    else
        errno = ENAMETOOLONG;
    if (listen_fd < 0 || !serial_path_fits ||
        bind(listen_fd, reinterpret_cast<struct sockaddr *>(&address), sizeof(address)) != 0 ||
        listen(listen_fd, 1) != 0) {
        const int bind_errno = errno;
        OH_LOG_ERROR(LOG_APP, "bind/listen serial socket failed: errno=%{public}d", bind_errno);
        if (listen_fd >= 0)
            close(listen_fd);
        for (const int fd : {console_pair[0], console_pair[1], result_pair[0], result_pair[1],
                 seed_fd, share_fds[0], share_fds[1]})
            if (fd >= 0)
                close(fd);
        uml_running = false;
        return false;
    }

    // The terminal side client: without it the serial socket stays unconnected
    // and the WebView terminal never receives the hvc0 console.
    std::thread serial_client([path = serial_unix_socket]() {
        pthread_setname_np(pthread_self(), "uml-serial");
        serial_output_worker(path.c_str());
    });
    serial_client.detach();

    // The worker borrows the request and its descriptors for the whole run.
    hish::UmlLaunchInputs inputs;
    inputs.console_fd = console_pair[0];
    inputs.init = init;
    inputs.tab_slots = tab_slots;
    inputs.report_fd = result_pair[0];
    inputs.cache_dir = cache_dir;
    inputs.management_dir = management_dir;
    inputs.disk_path = resolved_image;
    inputs.disk_directory = disk_dir;
    inputs.disk_name = resolved_image.empty() ? built_in_disk : "";
    inputs.disk_seed_fd = seed_fd;
    inputs.disk_seed_length = seed_fd >= 0 ? fd_size(seed_fd) : 0ULL;
    inputs.disk_size = hish::UmlDiskBytes;
    inputs.share_fds[0] = share_fds[0];
    inputs.share_fds[1] = share_fds[1];
    inputs.shared_folder_readonly = shared_readonly;
    inputs.enable_network = true;
    inputs.memory_mib = memory;
    inputs.cpu_count = cpu;
    inputs.timezone = timezone;
    inputs.timezone_posix = timezone_posix;
    inputs.host_forwards = host_forwards;
    auto request = std::make_shared<hish::UmlLaunchRequest>();
    const int built = request->Build(inputs);
    if (built != 0) {
        OH_LOG_ERROR(LOG_APP, "launch request refused: errno=%{public}d", -built);
        close(listen_fd);
        for (const int fd : {console_pair[0], console_pair[1], result_pair[0], result_pair[1],
                 seed_fd, share_fds[0], share_fds[1]})
            if (fd >= 0)
                close(fd);
        uml_running = false;
        return false;
    }
    {
        std::lock_guard<std::mutex> lock(uml_state_mtx);
        uml_management_dir = management_dir;
    }

    std::thread launch([request, entry = uml_worker.entry, console = console_pair[0], result = result_pair[0],
                           seed_fd, share_c = share_fds[0], share_z = share_fds[1]]() {
        pthread_setname_np(pthread_self(), "uml-launcher");
        entry(request->get());
        // Descriptors the kernel no longer needs; EOF on the report end tells
        // the watcher when no report was written.
        for (const int fd : {console, result, share_c, share_z})
            if (fd >= 0)
                close(fd);
        if (seed_fd >= 0)
            close(seed_fd);
    });
    launch.detach();

    auto scanner = std::make_shared<UmlTabMarkerScanner>();
    std::thread relay([listen_fd, kernel_fd = console_pair[1], scanner]() {
        pthread_setname_np(pthread_self(), "uml-console");
        RelayConsole(listen_fd, kernel_fd, scanner);
    });
    relay.detach();

    std::thread watch([result_fd = result_pair[1]]() {
        pthread_setname_np(pthread_self(), "uml-watch");
        WatchExitReport(result_fd);
    });
    watch.detach();

    // The terminal's first fit usually runs before the kernel creates its
    // mconsole socket, so the direct resize is refused. Apply the latest
    // recorded size once the socket accepts commands. UML engine only; the
    // QEMU engine keeps its ANSI size sequence.
    std::thread resize_replay([management_dir] {
        pthread_setname_np(pthread_self(), "uml-resize-init");
        const std::string socket = management_dir + "/mconsole";
        for (int attempt = 0; attempt < 200 && uml_running.load(); ++attempt) {
            const int rows = uml_console_rows.load();
            const int cols = uml_console_cols.load();
            // The terminal may report its size after the socket appears, so
            // wait for both instead of giving up when the size is not there
            // yet.
            if (rows > 0 && cols > 0 && access(socket.c_str(), F_OK) == 0) {
                const std::string command =
                    "winsize " + std::to_string(rows) + " " + std::to_string(cols);
                std::string reply;
                if (hish::UmlMconsoleRequest(management_dir, command, &reply) == 0 &&
                    reply == "resized") {
                    OH_LOG_INFO(LOG_APP,
                        "initial console size rows=%{public}d cols=%{public}d applied", rows, cols);
                    return;
                }
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(100));
        }
        if (uml_running.load())
            OH_LOG_WARN(LOG_APP, "initial console size was not applied");
    });
    resize_replay.detach();

    OH_LOG_INFO(LOG_APP,
        "startUmlVm: memory=%{public}dMiB init=%{public}s seed=%{public}s shared=%{public}s ro=%{public}d "
        "usershare=%{public}d forwards=%{public}zu tabs=%{public}d",
        memory, init.c_str(), seed_name.c_str(), shared_folder.c_str(), shared_readonly ? 1 : 0,
        usershare ? 1 : 0, host_forwards.size(), tab_slots);
    return true;
#else
    (void)serial_unix_socket;
    (void)memory;
    (void)init;
    (void)shared_folder;
    (void)shared_readonly;
    (void)usershare;
    (void)files_dir;
    (void)cache_dir;
    OH_LOG_ERROR(LOG_APP, "UML engine requires arm64-v8a");
    return false;
#endif
}

bool StopUmlVm()
{
#ifdef __aarch64__
    if (!uml_running.load())
        return true;
    bool expected = false;
    if (!uml_stopping.compare_exchange_strong(expected, true))
        return true; // a shutdown is already in progress
    std::string directory;
    {
        std::lock_guard<std::mutex> lock(uml_state_mtx);
        directory = uml_management_dir;
    }
    const hish::UmlShutdownHooks hooks{
        [directory](std::string_view action) { return mconsole_call(directory, action); },
        [] { return uml_running.load(); },
        [](int milliseconds) {
            timespec slice{milliseconds / 1000, (milliseconds % 1000) * 1000000L};
            nanosleep(&slice, nullptr);
        }};
    const int rung = hish::UmlRunShutdownLadder(hooks, kUmlStopWaitMs);
    OH_LOG_INFO(LOG_APP, "stopUmlVm: rung=%{public}d", rung);
    if (rung < 0) {
        // The guest ignored both requests: end the kernel run from the host.
        OH_LOG_WARN(LOG_APP, "guest outlived the shutdown ladder; dropping the console");
        std::lock_guard<std::mutex> lock(uml_state_mtx);
        if (uml_console_peer >= 0)
            shutdown(uml_console_peer, SHUT_RDWR);
    }
    uml_stopping = false;
    return true;
#else
    return false;
#endif
}

int UmlResize(int rows, int cols)
{
#ifdef __aarch64__
    if (rows <= 0 || cols <= 0 || rows > 65535 || cols > 65535)
        return -EINVAL;
    // Record the size before the session check: the terminal's first fit runs
    // while the session is still starting, and StartUmlVm replays it later.
    uml_console_rows.store(rows);
    uml_console_cols.store(cols);
    std::string directory;
    {
        std::lock_guard<std::mutex> lock(uml_state_mtx);
        directory = uml_management_dir;
    }
    if (directory.empty() || !uml_running.load())
        return -ENOTCONN;
    bool expected = false;
    if (!uml_resize_pending.compare_exchange_strong(expected, true))
        return -EAGAIN; // the pending resize picks up the latest size
    try {
        std::thread([directory, rows, cols] {
            const std::string command = "winsize " + std::to_string(rows) + " " + std::to_string(cols);
            std::string reply;
            const int error = hish::UmlMconsoleRequest(directory, command, &reply);
            if (error != 0 || reply != "resized")
                OH_LOG_WARN(LOG_APP, "hvc resize failed: errno=%{public}d reply=%{public}s", error,
                    reply.c_str());
            uml_resize_pending = false;
        }).detach();
    } catch (...) {
        uml_resize_pending = false;
        return -EAGAIN;
    }
    return 0;
#else
    (void)rows;
    (void)cols;
    return -ENOTSUP;
#endif
}

int UmlOpenTab()
{
#ifdef __aarch64__
    if (!uml_running.load() || !uml_tabs_seen.load())
        return -1;
    const int granted = uml_tabs_granted.load();
    if (granted <= 0)
        return -1;
    const std::string management_dir = GetUmlManagementDir();
    if (management_dir.empty())
        return -1;

    int slot = 0;
    {
        std::lock_guard<std::mutex> lock(uml_tabs_mtx);
        for (int candidate = 1; candidate <= granted; ++candidate) {
            if (uml_tabs.find(candidate) == uml_tabs.end()) {
                slot = candidate;
                break;
            }
        }
    }
    if (slot == 0)
        return -1;

    int pair[2] = {-1, -1};
    if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0, pair) != 0) {
        OH_LOG_WARN(LOG_APP, "console tab socketpair failed: errno=%{public}d", errno);
        return -1;
    }
    const std::string configured = "config con" + std::to_string(slot) + "=fd:" +
        std::to_string(pair[0]) + ",fd:" + std::to_string(pair[0]);
    std::string reply;
    const int error = hish::UmlMconsoleRequest(management_dir, configured, &reply);
    if (error != 0) {
        OH_LOG_WARN(LOG_APP, "configure console tab %{public}d failed: errno=%{public}d reply=%{public}s",
            slot, error, reply.c_str());
        close(pair[0]);
        close(pair[1]);
        return -1;
    }

    auto tab = std::make_shared<UmlTab>();
    tab->slot = slot;
    tab->host_fd = pair[1];
    tab->kernel_fd = pair[0];
    tab->filter = std::make_unique<hish::UmlConsoleFilter>(
        [](const std::string &) {
            std::thread([] { StopUmlVm(); }).detach();
        },
        [](const std::string &command) {
            OH_LOG_WARN(LOG_APP, "console command not supported: %{public}s", command.c_str());
        });
    {
        std::lock_guard<std::mutex> lock(uml_tabs_mtx);
        uml_tabs[slot] = tab;
    }
    try {
        tab->reader = std::thread([tab] { PumpUmlTab(tab); });
    } catch (...) {
        {
            std::lock_guard<std::mutex> lock(uml_tabs_mtx);
            uml_tabs.erase(slot);
        }
        tab->stop = true;
        close(tab->host_fd);
        close(tab->kernel_fd);
        tab->host_fd = tab->kernel_fd = -1;
        hish::UmlMconsoleRequest(management_dir, "config con" + std::to_string(slot) + "=none", nullptr);
        return -1;
    }
    OH_LOG_INFO(LOG_APP, "console tab opened: slot=%{public}d kernel_fd=%{public}d host_fd=%{public}d",
        slot, pair[0], pair[1]);
    return slot;
#else
    return -1;
#endif
}

bool UmlCloseTab(int slot)
{
#ifdef __aarch64__
    if (slot <= 0 || slot > kUmlMaxTabs)
        return false;
    std::shared_ptr<UmlTab> tab;
    {
        std::lock_guard<std::mutex> lock(uml_tabs_mtx);
        const auto entry = uml_tabs.find(slot);
        if (entry == uml_tabs.end())
            return false;
        tab = entry->second;
        uml_tabs.erase(entry);
        uml_tab_pending.erase(slot);
    }
    const std::string management_dir = GetUmlManagementDir();
    // Closing the host end makes the guest tty read EOF; the kernel hangs the
    // line up and the supervisor waits for the host to remove the device.
    tab->stop = true;
    if (tab->host_fd >= 0)
        shutdown(tab->host_fd, SHUT_RDWR);
    try {
        std::thread([tab, management_dir, slot] {
            if (tab->reader.joinable())
                tab->reader.join();
            if (!management_dir.empty()) {
                const std::string action = "config con" + std::to_string(slot) + "=none";
                // The line refuses configuration while the guest still holds
                // the tty open; retry until the hangup releases it.
                for (int attempt = 0; attempt < 50; ++attempt) {
                    if (hish::UmlMconsoleRequest(management_dir, action, nullptr, 1000) == 0)
                        break;
                    std::this_thread::sleep_for(std::chrono::milliseconds(100));
                }
            }
            std::lock_guard<std::mutex> lock(tab->input_mtx);
            if (tab->host_fd >= 0) {
                close(tab->host_fd);
                tab->host_fd = -1;
            }
            if (tab->kernel_fd >= 0) {
                close(tab->kernel_fd);
                tab->kernel_fd = -1;
            }
        }).detach();
    } catch (...) {
        OH_LOG_WARN(LOG_APP, "console tab %{public}d cleanup thread failed", slot);
    }
    return true;
#else
    (void)slot;
    return false;
#endif
}

int UmlTabInput(int slot, const uint8_t *data, size_t length)
{
#ifdef __aarch64__
    if (slot <= 0 || slot > kUmlMaxTabs || data == nullptr || length == 0)
        return -EINVAL;
    const auto tab = FindUmlTab(slot);
    if (!tab)
        return -ENOENT;
    std::lock_guard<std::mutex> lock(tab->input_mtx);
    if (tab->host_fd < 0)
        return -ENOTCONN;
    std::vector<unsigned char> passthrough;
    try {
        tab->filter->Feed(data, length, passthrough);
    } catch (...) {
        return -ENOMEM;
    }
    if (!passthrough.empty() && !write_all(tab->host_fd, passthrough.data(), passthrough.size()))
        return -EIO;
    return 0;
#else
    (void)slot;
    (void)data;
    (void)length;
    return -ENOTSUP;
#endif
}

int UmlTabResize(int slot, int rows, int cols)
{
#ifdef __aarch64__
    if (slot <= 0 || slot > kUmlMaxTabs || rows <= 0 || cols <= 0 || rows > 65535 || cols > 65535)
        return -EINVAL;
    const auto tab = FindUmlTab(slot);
    if (!tab)
        return -ENOTCONN;
    const std::string management_dir = GetUmlManagementDir();
    if (management_dir.empty())
        return -ENOTCONN;
    tab->rows = rows;
    tab->cols = cols;
    if (tab->resizing.exchange(true))
        return 0;
    try {
        std::thread([tab, management_dir, slot] {
            // The tty does not exist until the guest opens it and the first
            // size command may race that open, so retry until the latest
            // size sticks.
            for (int attempt = 0; attempt < 50; ++attempt) {
                const int latest_rows = tab->rows.load();
                const int latest_cols = tab->cols.load();
                if (latest_rows <= 0 || latest_cols <= 0)
                    break;
                const std::string action = "winsize " + std::to_string(slot) + " " +
                    std::to_string(latest_rows) + " " + std::to_string(latest_cols);
                std::string reply;
                if (hish::UmlMconsoleRequest(management_dir, action, &reply, 1000) == 0 &&
                    reply == "resized") {
                    if (tab->rows.load() == latest_rows && tab->cols.load() == latest_cols)
                        break;
                    continue;
                }
                std::this_thread::sleep_for(std::chrono::milliseconds(100));
            }
            tab->resizing = false;
        }).detach();
    } catch (...) {
        tab->resizing = false;
        return -EAGAIN;
    }
    return 0;
#else
    (void)slot;
    (void)rows;
    (void)cols;
    return -ENOTSUP;
#endif
}

// N-API wrappers -----------------------------------------------------------

napi_value UmlStartVmWrap(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 1) {
        napi_value result = nullptr;
        napi_get_boolean(env, false, &result);
        return result;
    }
    const auto socket_path = get_string_opt(env, args[0], "serialUnixSocket");
    const auto memory = get_int_opt(env, args[0], "memory", 1024);
    const auto cpu = get_int_opt(env, args[0], "cpu", 1);
    auto init = get_string_opt(env, args[0], "init");
    if (init.empty())
        init = "/init";
    const auto image_path = get_string_opt(env, args[0], "imagePath");
    const auto disk_name = get_string_opt(env, args[0], "diskName");
    const auto seed_name = get_string_opt(env, args[0], "seedName");
    const auto shared_folder = get_string_opt(env, args[0], "sharedFolderDir");
    const auto shared_readonly = get_bool_opt(env, args[0], "sharedFolderReadonly", false);
    const auto usershare = get_bool_opt(env, args[0], "usershareEnabled", false);
    const auto files_dir = get_string_opt(env, args[0], "filesDir");
    const auto cache_dir = get_string_opt(env, args[0], "cacheDir");
    const auto tab_slots = get_int_opt(env, args[0], "umlTabs", 0);
    auto timezone = get_string_opt(env, args[0], "timezone");
    auto timezone_posix = get_string_opt(env, args[0], "timezonePosix");
    // An unusable device timezone must not block the launch: drop it and let
    // the guest fall back to its image default.
    if (!timezone.empty() && !hish::ValidUmlTimezone(timezone)) {
        OH_LOG_WARN(LOG_APP, "ignoring invalid device timezone: %{public}s", timezone.c_str());
        timezone.clear();
    }
    if (!timezone_posix.empty() && !hish::ValidUmlPosixTimezone(timezone_posix)) {
        OH_LOG_WARN(LOG_APP, "ignoring invalid POSIX timezone: %{public}s", timezone_posix.c_str());
        timezone_posix.clear();
    }
    std::vector<std::string> host_forwards;
    if (!get_string_array_opt(env, args[0], "hostForwards", host_forwards)) {
        napi_value result = nullptr;
        napi_get_boolean(env, false, &result);
        return result;
    }
    const bool started = StartUmlVm(socket_path, memory, cpu, init, image_path, disk_name, seed_name,
        shared_folder, shared_readonly, usershare, host_forwards, files_dir, cache_dir, timezone,
        timezone_posix, tab_slots);
    napi_value result = nullptr;
    napi_get_boolean(env, started, &result);
    return result;
}

napi_value UmlStopVmWrap(napi_env env, napi_callback_info)
{
    // The ladder waits for the guest; never block the JS thread on it.
    bool queued = true;
#ifdef __aarch64__
    if (uml_running.load()) {
        try {
            std::thread([] { StopUmlVm(); }).detach();
        } catch (...) {
            queued = false;
        }
    }
#endif
    napi_value result = nullptr;
    napi_get_boolean(env, queued, &result);
    return result;
}

napi_value UmlResizeWrap(napi_env env, napi_callback_info info)
{
    size_t argc = 2;
    napi_value argv[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
    napi_valuetype t0 = napi_undefined;
    napi_valuetype t1 = napi_undefined;
    double rows = -1;
    double cols = -1;
    if (argc == 2 && napi_typeof(env, argv[0], &t0) == napi_ok && t0 == napi_number &&
        napi_typeof(env, argv[1], &t1) == napi_ok && t1 == napi_number) {
        napi_get_value_double(env, argv[0], &rows);
        napi_get_value_double(env, argv[1], &cols);
    }
    const int error = UmlResize(static_cast<int>(rows), static_cast<int>(cols));
    napi_value result = nullptr;
    napi_create_double(env, error, &result);
    return result;
}

napi_value UmlAvailableWrap(napi_env env, napi_callback_info)
{
    napi_value result = nullptr;
    napi_get_boolean(env, IsUmlAvailable(), &result);
    return result;
}

napi_value UmlCapabilitiesWrap(napi_env env, napi_callback_info)
{
    napi_value result = nullptr;
    if (napi_create_object(env, &result) != napi_ok)
        return nullptr;

    napi_value available = nullptr;
    napi_get_boolean(env, IsUmlAvailable(), &available);
    napi_set_named_property(env, result, "available", available);

    napi_value max_cpu = nullptr;
    napi_create_uint32(env, HISH_UML_MAX_CPUS, &max_cpu);
    napi_set_named_property(env, result, "maxCpu", max_cpu);

    napi_value max_memory = nullptr;
    napi_create_uint32(env, hish::UmlMaxMemoryMiB, &max_memory);
    napi_set_named_property(env, result, "maxMemoryMiB", max_memory);
    return result;
}

static bool GetIntArg(napi_env env, napi_value value, int &result)
{
    napi_valuetype type = napi_undefined;
    double number = 0;
    if (napi_typeof(env, value, &type) != napi_ok || type != napi_number ||
        napi_get_value_double(env, value, &number) != napi_ok)
        return false;
    result = static_cast<int>(number);
    return true;
}

napi_value UmlOpenTabWrap(napi_env env, napi_callback_info)
{
    napi_value result = nullptr;
    napi_create_int32(env, UmlOpenTab(), &result);
    return result;
}

napi_value UmlCloseTabWrap(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int slot = -1;
    const bool closed = argc >= 1 && GetIntArg(env, args[0], slot) && UmlCloseTab(slot);
    napi_value result = nullptr;
    napi_get_boolean(env, closed, &result);
    return result;
}

napi_value UmlTabInputWrap(napi_env env, napi_callback_info info)
{
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int slot = -1;
    void *data = nullptr;
    size_t length = 0;
    if (argc >= 2 && GetIntArg(env, args[0], slot) &&
        napi_get_arraybuffer_info(env, args[1], &data, &length) == napi_ok)
        UmlTabInput(slot, static_cast<const uint8_t *>(data), length);
    return nullptr;
}

napi_value UmlTabResizeWrap(napi_env env, napi_callback_info info)
{
    size_t argc = 3;
    napi_value args[3] = {nullptr, nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int slot = -1;
    int rows = -1;
    int cols = -1;
    int error = -EINVAL;
    if (argc >= 3 && GetIntArg(env, args[0], slot) && GetIntArg(env, args[1], rows) &&
        GetIntArg(env, args[2], cols))
        error = UmlTabResize(slot, rows, cols);
    napi_value result = nullptr;
    napi_create_int32(env, error, &result);
    return result;
}

napi_value UmlOnTabDataWrap(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 1)
        return nullptr;
    napi_value name = nullptr;
    napi_create_string_utf8(env, "uml_tab_data", NAPI_AUTO_LENGTH, &name);
    napi_threadsafe_function callback = nullptr;
    if (napi_create_threadsafe_function(env, args[0], nullptr, name, 0, 1, nullptr, nullptr, nullptr,
            call_on_tab_data, &callback) != napi_ok)
        return nullptr;
    const auto previous = uml_tab_data_cb.exchange(callback);
    if (previous != nullptr)
        napi_release_threadsafe_function(previous, napi_tsfn_release);
    // Deliver output that arrived before ArkTS registered its callback.
    std::map<int, std::string> pending;
    {
        std::lock_guard<std::mutex> lock(uml_tabs_mtx);
        pending.swap(uml_tab_pending);
    }
    for (const auto &entry : pending) {
        if (!entry.second.empty())
            DispatchTabData(entry.first, reinterpret_cast<const unsigned char *>(entry.second.data()),
                entry.second.size());
    }
    return nullptr;
}

napi_value UmlOnTabsReadyWrap(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 1)
        return nullptr;
    napi_value name = nullptr;
    napi_create_string_utf8(env, "uml_tabs_ready", NAPI_AUTO_LENGTH, &name);
    napi_threadsafe_function callback = nullptr;
    if (napi_create_threadsafe_function(env, args[0], nullptr, name, 0, 1, nullptr, nullptr, nullptr,
            call_on_tabs_ready, &callback) != napi_ok)
        return nullptr;
    const auto previous = uml_tabs_ready_cb.exchange(callback);
    if (previous != nullptr)
        napi_release_threadsafe_function(previous, napi_tsfn_release);
    if (uml_tabs_seen.load()) {
        auto *value = new (std::nothrow) int(uml_tabs_granted.load());
        if (value != nullptr &&
            napi_call_threadsafe_function(callback, value, napi_tsfn_nonblocking) != napi_ok)
            delete value;
    }
    return nullptr;
}

napi_value UmlOnTabExitWrap(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 1)
        return nullptr;
    napi_value name = nullptr;
    napi_create_string_utf8(env, "uml_tab_exit", NAPI_AUTO_LENGTH, &name);
    napi_threadsafe_function callback = nullptr;
    if (napi_create_threadsafe_function(env, args[0], nullptr, name, 0, 1, nullptr, nullptr, nullptr,
            call_on_tab_exit, &callback) != napi_ok)
        return nullptr;
    const auto previous = uml_tab_exit_cb.exchange(callback);
    if (previous != nullptr)
        napi_release_threadsafe_function(previous, napi_tsfn_release);
    return nullptr;
}

napi_value UmlTabsWrap(napi_env env, napi_callback_info)
{
    napi_value result = nullptr;
    napi_create_int32(env, uml_tabs_seen.load() ? uml_tabs_granted.load() : -1, &result);
    return result;
}
