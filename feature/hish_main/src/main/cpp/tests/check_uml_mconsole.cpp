// SPDX-License-Identifier: MIT
// Host check: the management console (mconsole) client against a fake kernel
// socket that speaks the Linux UML mconsole version 2 datagram protocol.
#include "include/uml_mconsole.hpp"

#include "test_support.hpp"

#include <atomic>
#include <cerrno>
#include <chrono>
#include <cstring>
#include <functional>
#include <optional>
#include <string>
#include <thread>
#include <vector>

#include <stdlib.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

namespace {

using namespace testsupport;
using hish::UmlMconsoleRequest;

constexpr uint32_t kMagic = 0xcafebabeu;
constexpr size_t kPacketBytes = 524;

struct RequestHeader {
    uint32_t magic;
    uint32_t version;
    uint32_t length;
};

struct Reply {
    uint32_t error = 0;
    uint32_t more = 0;
    std::string data;
    // Header length when it must disagree with the data actually sent.
    std::optional<uint32_t> declared_length;
};

Reply text(const std::string &body)
{
    return Reply{0, 0, body + '\0', {}};
}

// A reply with caller-chosen header flags, exactly as the kernel broke it.
Reply raw(uint32_t error, uint32_t more, const std::string &data)
{
    return Reply{error, more, data, {}};
}

// A fake kernel management socket at <directory>/mconsole. Each test decides
// how the server answers; the recorded request is available for assertions.
class FakeKernel {
public:
    explicit FakeKernel(const std::string &directory)
    {
        const int fd = socket(AF_UNIX, SOCK_DGRAM | SOCK_CLOEXEC, 0);
        expect(fd >= 0, "fake kernel socket");
        sockaddr_un address{};
        address.sun_family = AF_UNIX;
        const std::string path = directory + "/mconsole";
        std::memcpy(address.sun_path, path.c_str(), path.size() + 1);
        expect(bind(fd, reinterpret_cast<sockaddr *>(&address), sizeof(address)) == 0, "fake kernel bind");
        fd_ = fd;
        server_ = std::thread([this] { serve(); });
    }

    ~FakeKernel()
    {
        stop_ = true;
        shutdown(fd_, SHUT_RDWR);
        if (server_.joinable())
            server_.join();
        close(fd_);
    }

    // Returns the reply for a request, nullopt to stay silent.
    std::function<std::optional<Reply>(const std::string &)> respond;
    std::vector<std::string> requests;
    std::vector<RequestHeader> headers;

private:
    void serve()
    {
        while (!stop_) {
            unsigned char buffer[kPacketBytes];
            sockaddr_un origin{};
            socklen_t origin_length = sizeof(origin);
            const auto got = recvfrom(fd_, buffer, sizeof(buffer), 0, reinterpret_cast<sockaddr *>(&origin),
                &origin_length);
            if (got < 0)
                return;
            RequestHeader header{};
            std::memcpy(&header, buffer, sizeof(header));
            const size_t text_length = header.length < sizeof(buffer) - sizeof(header) ?
                header.length : sizeof(buffer) - sizeof(header);
            headers.push_back(header);
            requests.push_back(std::string(reinterpret_cast<char *>(buffer + sizeof(header)), text_length));
            if (!respond)
                continue;
            const auto reply = respond(requests.back());
            if (!reply)
                continue;
            const uint32_t length = reply->declared_length ? *reply->declared_length :
                static_cast<uint32_t>(reply->data.size());
            std::vector<unsigned char> packet(12 + reply->data.size(), 0);
            std::memcpy(packet.data(), &reply->error, 4);
            std::memcpy(packet.data() + 4, &reply->more, 4);
            std::memcpy(packet.data() + 8, &length, 4);
            std::memcpy(packet.data() + 12, reply->data.data(), reply->data.size());
            sendto(fd_, packet.data(), packet.size(), 0, reinterpret_cast<sockaddr *>(&origin), origin_length);
        }
    }

    int fd_ = -1;
    std::atomic_bool stop_{false};
    std::thread server_;
};

struct Scratch {
    Scratch()
    {
        std::string pattern = "/tmp/hish-mconsole-XXXXXX";
        std::vector<char> buffer(pattern.begin(), pattern.end());
        buffer.push_back('\0');
        const char *made = mkdtemp(buffer.data());
        expect(made != nullptr, "temporary management directory");
        path = made;
    }
    ~Scratch()
    {
        unlink((path + "/mconsole").c_str());
        rmdir(path.c_str());
    }
    std::string path;
};

void sends_a_version_2_request()
{
    Scratch scratch;
    FakeKernel kernel(scratch.path);
    kernel.respond = [](const std::string &) { return text(""); };
    const int error = UmlMconsoleRequest(scratch.path, "winsize 24 80");
    expect(error == 0, "request succeeds");
    expect(kernel.requests.size() == 1, "one request reaches the kernel");
    expect(kernel.headers.size() == 1 && kernel.headers[0].magic == kMagic, "request carries the magic");
    expect(kernel.headers.size() == 1 && kernel.headers[0].version == 2, "request is protocol version 2");
    expect(kernel.headers.size() == 1 && kernel.headers[0].length == 13, "request length counts the command");
    expect(kernel.requests == std::vector<std::string>{"winsize 24 80"}, "command text is unchanged");
}

void returns_the_reply_text()
{
    Scratch scratch;
    FakeKernel kernel(scratch.path);
    kernel.respond = [](const std::string &) { return text("synced in 12 ms"); };
    std::string reply = "untouched";
    expect(UmlMconsoleRequest(scratch.path, "sync", &reply) == 0, "sync succeeds");
    expect(reply == "synced in 12 ms", "reply text reaches the caller");
}

void rejects_a_rejected_command()
{
    Scratch scratch;
    FakeKernel kernel(scratch.path);
    kernel.respond = [](const std::string &) { return raw(1, 0, std::string("Unknown command\0", 17)); };
    expect(UmlMconsoleRequest(scratch.path, "bogus") == -EIO, "header error flag reports EIO");
}

void rejects_a_multi_packet_reply()
{
    Scratch scratch;
    FakeKernel kernel(scratch.path);
    kernel.respond = [](const std::string &) { return raw(0, 1, std::string("part\0", 5)); };
    expect(UmlMconsoleRequest(scratch.path, "version") == -EPROTO, "continuation flag reports EPROTO");
}

void rejects_a_length_that_disagrees_with_the_datagram()
{
    Scratch scratch;
    FakeKernel kernel(scratch.path);
    kernel.respond = [](const std::string &) {
        Reply reply = text("resized");
        reply.declared_length = 3;
        return reply;
    };
    expect(UmlMconsoleRequest(scratch.path, "winsize 24 80") == -EPROTO, "inconsistent length reports EPROTO");
}

void rejects_an_unterminated_reply()
{
    Scratch scratch;
    FakeKernel kernel(scratch.path);
    kernel.respond = [](const std::string &) { return raw(0, 0, "resized"); };
    expect(UmlMconsoleRequest(scratch.path, "winsize 24 80") == -EPROTO, "missing terminator reports EPROTO");
}

void rejects_an_empty_reply()
{
    Scratch scratch;
    FakeKernel kernel(scratch.path);
    kernel.respond = [](const std::string &) { return Reply{}; };
    expect(UmlMconsoleRequest(scratch.path, "version") == -EPROTO, "zero length reports EPROTO");
}

void rejects_an_oversized_reply()
{
    Scratch scratch;
    FakeKernel kernel(scratch.path);
    kernel.respond = [](const std::string &) { return raw(0, 0, std::string(600, 'x')); };
    expect(UmlMconsoleRequest(scratch.path, "version") == -EPROTO, "reply beyond the data area reports EPROTO");
}

void times_out_when_the_kernel_stays_silent()
{
    Scratch scratch;
    FakeKernel kernel(scratch.path);
    const auto start = std::chrono::steady_clock::now();
    const int error = UmlMconsoleRequest(scratch.path, "sync", nullptr, 150);
    const auto elapsed = std::chrono::steady_clock::now() - start;
    expect(error == -ETIMEDOUT, "silent kernel reports ETIMEDOUT");
    expect(elapsed >= std::chrono::milliseconds(150), "client waits for the whole timeout");
    expect(elapsed < std::chrono::milliseconds(2000), "client gives up near the timeout");
}

void fails_before_the_console_socket_exists()
{
    Scratch scratch;
    expect(UmlMconsoleRequest(scratch.path, "sync") == -ENOENT, "missing socket reports ENOENT");
}

void rejects_commands_that_cannot_be_sent()
{
    expect(UmlMconsoleRequest("/tmp", std::string(512, 'x')) == -EINVAL, "oversized command reports EINVAL");
    expect(UmlMconsoleRequest("/tmp", "") == -EINVAL, "empty command reports EINVAL");
}

} // namespace

int main()
{
    sends_a_version_2_request();
    returns_the_reply_text();
    rejects_a_rejected_command();
    rejects_a_multi_packet_reply();
    rejects_a_length_that_disagrees_with_the_datagram();
    rejects_an_unterminated_reply();
    rejects_an_empty_reply();
    rejects_an_oversized_reply();
    times_out_when_the_kernel_stays_silent();
    fails_before_the_console_socket_exists();
    rejects_commands_that_cannot_be_sent();
    return testsupport::report("uml_mconsole");
}
