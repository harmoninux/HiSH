// SPDX-License-Identifier: MIT
// Console input filter of the HiSH UML relay.
#ifndef HISH_CPP_INCLUDE_UML_CONSOLE_FILTER_HPP
#define HISH_CPP_INCLUDE_UML_CONSOLE_FILTER_HPP

#include <cstddef>
#include <cstdint>
#include <functional>
#include <string>
#include <string_view>
#include <vector>

namespace hish {

/* The HiSH poweroff contract (EmulatorListGrid.ets): a line that starts with
 * ctrl-z (0x1a) is a launcher command rather than guest input. "poweroff" is
 * the only command; every other body is swallowed and reported. A ctrl-z that
 * is not at the start of a line, or that is followed by Enter directly, is
 * plain input. A line longer than kUmlCommandLimit is input as well, so a
 * stray 0x1a inside a binary stream cannot swallow an unbounded amount of it.
 */
class UmlConsoleFilter {
public:
    static constexpr size_t kUmlCommandLimit = 256;

    // Both receive the command body without ctrl-z and line ending.
    using PoweroffHandler = std::function<void(const std::string &)>;
    using UnknownHandler = std::function<void(const std::string &)>;

    UmlConsoleFilter(PoweroffHandler poweroff, UnknownHandler unknown)
        : poweroff_(std::move(poweroff)), unknown_(std::move(unknown))
    {
    }

    // Scans user input and appends the bytes the guest must receive.
    void Feed(const unsigned char *data, size_t length, std::vector<unsigned char> &passthrough)
    {
        for (size_t i = 0; i < length; i++) {
            const unsigned char byte = data[i];
            if (in_command_) {
                command_.push_back(static_cast<char>(byte));
                if (byte == '\n') {
                    CompleteCommand(passthrough);
                } else if (command_.size() > kUmlCommandLimit) {
                    // Too long for a command: it was input after all.
                    passthrough.insert(passthrough.end(), command_.begin(), command_.end());
                    command_.clear();
                    in_command_ = false;
                    at_line_start_ = false;
                }
                continue;
            }
            if (at_line_start_ && byte == 0x1a) {
                in_command_ = true;
                command_.assign(1, static_cast<char>(byte));
                continue;
            }
            at_line_start_ = byte == '\n';
            passthrough.push_back(byte);
        }
    }

private:
    void CompleteCommand(std::vector<unsigned char> &passthrough)
    {
        in_command_ = false;
        at_line_start_ = true;
        const std::string_view line(command_.data(), command_.size());
        std::string_view body = line.substr(1);
        while (!body.empty() && (body.back() == '\n' || body.back() == '\r'))
            body.remove_suffix(1);
        if (body.empty()) {
            // ctrl-z followed by Enter: the guest sees exactly what was typed.
            passthrough.insert(passthrough.end(), command_.begin(), command_.end());
        } else if (body == "poweroff") {
            poweroff_(std::string(body));
        } else {
            unknown_(std::string(body));
        }
    }

    PoweroffHandler poweroff_;
    UnknownHandler unknown_;
    bool at_line_start_ = true;
    bool in_command_ = false;
    std::vector<char> command_;
};

} // namespace hish

#endif
