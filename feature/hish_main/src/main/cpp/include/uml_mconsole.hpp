// SPDX-License-Identifier: MIT
// Client for the Linux UML management console (mconsole) of a running guest.
#ifndef HISH_CPP_INCLUDE_UML_MCONSOLE_HPP
#define HISH_CPP_INCLUDE_UML_MCONSOLE_HPP

#include <cerrno>
#include <chrono>
#include <cstddef>
#include <cstring>
#include <string>
#include <string_view>

#include <poll.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

namespace hish {

constexpr int kUmlMconsoleDefaultTimeoutMs = 4000;
// The kernel accepts commands up to this length and sends replies of this
// capacity, each carried in a single datagram behind a 12-byte header.
constexpr size_t kUmlMconsoleDataBytes = 512;

/* One exchange with the kernel management socket at <management_dir>/mconsole.
 * The protocol is Linux UML mconsole version 2: request = magic, version,
 * text length, text; reply = error flag, continuation flag, text length
 * (terminator included), text. Each call uses its own address, so a late
 * reply to an earlier command is never mistaken for this one.
 *
 * action is the command text, for example "sync", "winsize <rows> <cols>",
 * "poweroff" or "sysrq i". Returns 0 or a negative host errno: -EINVAL for a
 * command that cannot be sent, -ENOENT while the console socket does not
 * exist, -ETIMEDOUT when the kernel does not answer in time, -EIO when the
 * kernel rejects the command, -EPROTO for a malformed reply. reply receives
 * the reply text without its terminator.
 */
inline int UmlMconsoleRequest(const std::string &management_dir, std::string_view action,
    std::string *reply = nullptr, int timeout_ms = kUmlMconsoleDefaultTimeoutMs)
{
    if (action.empty() || action.size() >= kUmlMconsoleDataBytes || timeout_ms <= 0)
        return -EINVAL;
    const std::string path = management_dir + "/mconsole";
    if (path.size() >= sizeof(sockaddr_un::sun_path))
        return -ENAMETOOLONG;
    const int fd = socket(AF_UNIX, SOCK_DGRAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
    if (fd < 0)
        return -errno;
    // A nameless bind gives the socket the kernel answers to.
    const sockaddr_un local{AF_UNIX, {}};
    if (bind(fd, reinterpret_cast<const sockaddr *>(&local), sizeof(sa_family_t)) < 0) {
        const int error = errno;
        close(fd);
        return -error;
    }
    sockaddr_un address{};
    address.sun_family = AF_UNIX;
    std::memcpy(address.sun_path, path.c_str(), path.size() + 1);
    if (connect(fd, reinterpret_cast<const sockaddr *>(&address), sizeof(address)) < 0) {
        const int error = errno;
        close(fd);
        return -error;
    }
    uint32_t header[3] = {0xcafebabeu, 2, static_cast<uint32_t>(action.size())};
    iovec segments[2] = {{header, sizeof(header)}, {const_cast<char *>(action.data()), action.size()}};
    msghdr message{};
    message.msg_iov = segments;
    message.msg_iovlen = 2;
    while (sendmsg(fd, &message, 0) < 0) {
        if (errno == EINTR)
            continue;
        const int error = errno;
        close(fd);
        return -error;
    }

    using Clock = std::chrono::steady_clock;
    const auto deadline = Clock::now() + std::chrono::milliseconds(timeout_ms);
    for (;;) {
        const auto remaining = deadline - Clock::now();
        if (remaining <= Clock::duration::zero()) {
            close(fd);
            return -ETIMEDOUT;
        }
        // Round up so sub-millisecond leftovers still get their full wait.
        const int wait_ms = static_cast<int>(std::chrono::ceil<std::chrono::milliseconds>(remaining).count());
        pollfd readable{fd, POLLIN, 0};
        const int ready = poll(&readable, 1, wait_ms);
        if (ready < 0) {
            if (errno == EINTR)
                continue;
            const int error = errno;
            close(fd);
            return -error;
        }
        if (ready > 0)
            break;
    }

    unsigned char buffer[12 + kUmlMconsoleDataBytes];
    // MSG_TRUNC reports the datagram's real size even when it did not fit.
    const auto received = recv(fd, buffer, sizeof(buffer), MSG_TRUNC | MSG_DONTWAIT);
    const int received_errno = errno;
    close(fd);
    if (received < 0)
        return -received_errno;
    if (received > static_cast<ssize_t>(sizeof(buffer)))
        return -EPROTO;
    uint32_t error = 0, more = 0, length = 0;
    std::memcpy(&error, buffer, 4);
    std::memcpy(&more, buffer + 4, 4);
    std::memcpy(&length, buffer + 8, 4);
    if (error)
        return -EIO;
    if (more || length == 0 || length > kUmlMconsoleDataBytes ||
        received != static_cast<ssize_t>(12 + length) || buffer[12 + length - 1] != '\0')
        return -EPROTO;
    if (reply)
        reply->assign(reinterpret_cast<const char *>(buffer + 12), length - 1);
    return 0;
}

} // namespace hish

#endif
