// SPDX-License-Identifier: MIT
// Shutdown ladder of the HiSH UML launcher: stops the guest through the
// kernel management console, safest rung first.
#ifndef HISH_CPP_INCLUDE_UML_SHUTDOWN_HPP
#define HISH_CPP_INCLUDE_UML_SHUTDOWN_HPP

#include <algorithm>
#include <functional>
#include <string_view>

namespace hish {

constexpr int kUmlShutdownPollMs = 100;

struct UmlShutdownHooks {
    // Sends one management-console command; returns 0 or a negative errno.
    std::function<int(std::string_view)> mconsole;
    // False once the kernel session has ended.
    std::function<bool()> running;
    // Waits the given number of milliseconds.
    std::function<void(int)> sleep;
};

inline bool UmlWaitForSessionEnd(const UmlShutdownHooks &hooks, int wait_ms)
{
    int waited = 0;
    while (hooks.running()) {
        if (waited >= wait_ms)
            return false;
        const int slice = std::min(kUmlShutdownPollMs, wait_ms - waited);
        hooks.sleep(slice);
        waited += slice;
    }
    return true;
}

/* Rungs, in order:
 *   1. "sync" flushes the guest's dirty pages. A failure here (for example a
 *      console socket that is not up yet) does not stop the ladder.
 *   2. "poweroff" asks the kernel to queue /sbin/poweroff. busybox signals
 *      PID 1, and the HiSH init answers by syncing, remounting read-only and
 *      powering off.
 *   3. "sysrq i" kills everything but PID 1 when the helper route does not
 *      work on this build. The init script sees its login shell die and runs
 *      the same shutdown sequence.
 *
 * Returns the rung that ended the session (0 after poweroff, 1 after the
 * kill), or -1 when the guest outlived both and the caller has to drop the
 * console descriptor, which ends the kernel run without the guest's help.
 */
inline int UmlRunShutdownLadder(const UmlShutdownHooks &hooks, int wait_ms)
{
    if (!hooks.running())
        return 0;
    hooks.mconsole("sync");
    if (hooks.mconsole("poweroff") == 0 && UmlWaitForSessionEnd(hooks, wait_ms))
        return 0;
    if (hooks.mconsole("sysrq i") != 0)
        return -1;
    return UmlWaitForSessionEnd(hooks, wait_ms) ? 1 : -1;
}

} // namespace hish

#endif
