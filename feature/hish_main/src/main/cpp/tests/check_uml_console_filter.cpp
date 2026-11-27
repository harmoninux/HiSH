// SPDX-License-Identifier: MIT
// Host check: the console input filter of the HiSH UML relay.
#include "include/uml_console_filter.hpp"

#include "test_support.hpp"

#include <string>
#include <vector>

namespace {

using namespace testsupport;
using hish::UmlConsoleFilter;

std::string feed(UmlConsoleFilter &filter, const std::string &input)
{
    std::vector<unsigned char> passthrough;
    filter.Feed(reinterpret_cast<const unsigned char *>(input.data()), input.size(), passthrough);
    return std::string(passthrough.begin(), passthrough.end());
}

struct Observed {
    std::vector<std::string> commands;
    std::vector<std::string> unknown;
};

UmlConsoleFilter make_filter(Observed &seen)
{
    return UmlConsoleFilter([&seen](const std::string &command) { seen.commands.push_back(command); },
        [&seen](const std::string &command) { seen.unknown.push_back(command); });
}

void forwards_plain_input()
{
    Observed seen;
    auto filter = make_filter(seen);
    expect(feed(filter, "ls -la\r\n") == "ls -la\r\n", "plain input reaches the guest unchanged");
    expect(seen.commands.empty() && seen.unknown.empty(), "plain input triggers no command");
}

void intercepts_the_poweroff_line()
{
    Observed seen;
    auto filter = make_filter(seen);
    expect(feed(filter, "\x1apoweroff\n").empty(), "poweroff line never reaches the guest");
    expect(seen.commands == std::vector<std::string>{"poweroff"}, "poweroff handler runs once");
    expect(seen.unknown.empty(), "poweroff is a known command");
}

void strips_line_endings_from_the_command()
{
    Observed seen;
    auto filter = make_filter(seen);
    feed(filter, "\x1apoweroff\r\n");
    expect(seen.commands == std::vector<std::string>{"poweroff"}, "CRLF terminates a command");
}

void swallows_unknown_commands()
{
    Observed seen;
    auto filter = make_filter(seen);
    expect(feed(filter, "\x1areboot\n").empty(), "unknown command never reaches the guest");
    expect(seen.commands.empty(), "unknown command is not a poweroff");
    expect(seen.unknown == std::vector<std::string>{"reboot"}, "unknown command is reported");
}

void passes_a_lone_ctrl_z_through()
{
    Observed seen;
    auto filter = make_filter(seen);
    expect(feed(filter, "\x1a\n") == "\x1a\n", "a lone ctrl-z plus Enter behaves like ctrl-z");
    expect(seen.commands.empty() && seen.unknown.empty(), "a lone ctrl-z is not a command");
}

void buffers_a_partial_command_line()
{
    Observed seen;
    auto filter = make_filter(seen);
    expect(feed(filter, "\x1apow").empty(), "partial command is held back");
    expect(seen.commands.empty(), "partial command does not fire");
    expect(feed(filter, "eroff\n").empty(), "command tail is held back");
    expect(seen.commands == std::vector<std::string>{"poweroff"}, "command fires at the newline");
}

void treats_ctrl_z_inside_a_line_as_input()
{
    Observed seen;
    auto filter = make_filter(seen);
    const std::string line = "echo a\x1a" "b\n";
    expect(feed(filter, line) == line, "mid-line ctrl-z reaches the guest");
    expect(seen.commands.empty() && seen.unknown.empty(), "mid-line ctrl-z starts no command");
}

void resumes_normal_forwarding_after_a_command()
{
    Observed seen;
    auto filter = make_filter(seen);
    expect(feed(filter, "ls\n\x1apoweroff\ncd /\n") == "ls\ncd /\n", "lines around a command pass through");
    expect(seen.commands == std::vector<std::string>{"poweroff"}, "exactly one command fires");
    expect(feed(filter, "\x1apoweroff\n").empty(), "a second command is intercepted too");
    expect(seen.commands.size() == 2, "second command fires");
}

void scans_across_arbitrary_chunks()
{
    Observed seen;
    auto filter = make_filter(seen);
    std::string passthrough;
    const std::string input = std::string("ec\x1a") + "ho\n" + "\x1a" + "power" + "off" + "\n" + "true\n";
    for (char byte : input)
        passthrough += feed(filter, std::string(1, byte));
    expect(passthrough == "ec\x1a" "ho\ntrue\n", "byte-by-byte input forwards the same bytes");
    expect(seen.commands == std::vector<std::string>{"poweroff"}, "byte-by-byte command fires once");
}

void flushes_an_overlong_command_line_as_input()
{
    Observed seen;
    auto filter = make_filter(seen);
    const std::string line = "\x1a" + std::string(300, 'x') + "\n";
    expect(feed(filter, line) == line, "a line too long for a command reaches the guest");
    expect(seen.commands.empty() && seen.unknown.empty(), "an overlong line is no command");
}

} // namespace

int main()
{
    forwards_plain_input();
    intercepts_the_poweroff_line();
    strips_line_endings_from_the_command();
    swallows_unknown_commands();
    passes_a_lone_ctrl_z_through();
    buffers_a_partial_command_line();
    treats_ctrl_z_inside_a_line_as_input();
    resumes_normal_forwarding_after_a_command();
    scans_across_arbitrary_chunks();
    flushes_an_overlong_command_line_as_input();
    return testsupport::report("uml_console_filter");
}
