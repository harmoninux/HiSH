// SPDX-License-Identifier: MIT
// Host check: the shutdown ladder of the HiSH UML launcher. The ladder drives
// the guest through the management console; every dependency is injected.
#include "include/uml_shutdown.hpp"

#include "test_support.hpp"

#include <set>
#include <string>
#include <string_view>
#include <vector>

namespace {

using namespace testsupport;
using hish::UmlRunShutdownLadder;
using hish::UmlShutdownHooks;

constexpr int kPollMs = 100;

struct FakeSession {
    std::vector<std::string> actions;
    // Commands the fake management console rejects.
    std::set<std::string> rejected;
    // Number of "still running" answers before the session ends; -1 never ends.
    int running_polls = -1;
    int polls = 0;
    std::vector<int> sleeps;
};

UmlShutdownHooks hooks(FakeSession &session)
{
    return UmlShutdownHooks{
        [&session](std::string_view action) -> int {
            session.actions.push_back(std::string(action));
            return session.rejected.count(std::string(action)) ? -EIO : 0;
        },
        [&session] {
            ++session.polls;
            return session.running_polls < 0 || session.polls <= session.running_polls;
        },
        [&session](int milliseconds) { session.sleeps.push_back(milliseconds); }};
}

void does_nothing_when_the_session_already_ended()
{
    FakeSession session;
    session.running_polls = 0;
    auto ladder = hooks(session);
    expect(UmlRunShutdownLadder(ladder, 400) == 0, "an ended session needs no rung");
    expect(session.actions.empty(), "no request is sent");
}

void syncs_then_requests_poweroff()
{
    FakeSession session;
    session.running_polls = 2;
    auto ladder = hooks(session);
    expect(UmlRunShutdownLadder(ladder, 400) == 0, "poweroff ends the session");
    expect(session.actions == std::vector<std::string>{"sync", "poweroff"}, "sync precedes poweroff");
    expect(!session.sleeps.empty() && session.sleeps.front() == kPollMs, "the ladder polls while waiting");
}

void falls_back_to_the_kill_when_poweroff_is_ignored()
{
    FakeSession session;
    // Poll 1: ladder entry. Polls 2-5: poweroff waits. Poll 6: poweroff gives
    // up. Polls 7-8: the kill waits. Poll 9: the session has ended.
    session.running_polls = 8;
    auto ladder = hooks(session);
    expect(UmlRunShutdownLadder(ladder, 400) == 1, "the sysrq kill ends the session");
    expect((session.actions == std::vector<std::string>{"sync", "poweroff", "sysrq i"}),
        "poweroff is given its full wait before the kill");
    expect(session.sleeps.size() == 6, "four polls for poweroff, then two for the kill");
}

void gives_up_when_the_guest_outlives_every_rung()
{
    FakeSession session;
    auto ladder = hooks(session);
    expect(UmlRunShutdownLadder(ladder, 400) == -1, "a surviving guest reports -1");
    expect((session.actions == std::vector<std::string>{"sync", "poweroff", "sysrq i"}), "every rung ran once");
    expect(session.sleeps.size() == 8, "the ladder waits once per rung");
}

void skips_the_wait_when_poweroff_is_rejected()
{
    FakeSession session;
    session.rejected = {"poweroff"};
    session.running_polls = 2;
    auto ladder = hooks(session);
    expect(UmlRunShutdownLadder(ladder, 400) == 1, "the kill ends the session");
    expect((session.actions == std::vector<std::string>{"sync", "poweroff", "sysrq i"}),
        "a rejected poweroff moves straight on");
    expect(session.sleeps.size() == 1, "only the kill is waited on");
}

void continues_after_a_failed_sync()
{
    FakeSession session;
    session.rejected = {"sync"};
    session.running_polls = 1;
    auto ladder = hooks(session);
    expect(UmlRunShutdownLadder(ladder, 400) == 0, "a failed sync does not stop the ladder");
    expect((session.actions == std::vector<std::string>{"sync", "poweroff"}), "poweroff follows a failed sync");
}

void stops_when_the_kill_is_refused()
{
    FakeSession session;
    session.rejected = {"sysrq i"};
    auto ladder = hooks(session);
    expect(UmlRunShutdownLadder(ladder, 400) == -1, "a refused kill leaves the guest running");
    expect((session.actions == std::vector<std::string>{"sync", "poweroff", "sysrq i"}), "the kill was requested");
    expect(session.sleeps.size() == 4, "nothing is waited once the kill is refused");
}

} // namespace

int main()
{
    does_nothing_when_the_session_already_ended();
    syncs_then_requests_poweroff();
    falls_back_to_the_kill_when_poweroff_is_ignored();
    gives_up_when_the_guest_outlives_every_rung();
    skips_the_wait_when_poweroff_is_rejected();
    continues_after_a_failed_sync();
    stops_when_the_kill_is_refused();
    return testsupport::report("uml_shutdown");
}
