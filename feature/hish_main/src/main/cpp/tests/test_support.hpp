// SPDX-License-Identifier: MIT
// Minimal assertion helper shared by the HiSH UML launcher host checks.
#ifndef HISH_TESTS_TEST_SUPPORT_HPP
#define HISH_TESTS_TEST_SUPPORT_HPP

#include <cstdio>
#include <string>

namespace testsupport {

inline int failures = 0;

inline void expect(bool condition, const std::string &what)
{
    if (condition)
        return;
    std::printf("FAIL: %s\n", what.c_str());
    ++failures;
}

inline int report(const char *suite)
{
    if (failures == 0) {
        std::printf("%s OK\n", suite);
        return 0;
    }
    std::printf("%s FAILED: %d check(s)\n", suite, failures);
    return 1;
}

inline std::string hex(const void *data, size_t length)
{
    static const char *digits = "0123456789abcdef";
    const auto *bytes = static_cast<const unsigned char *>(data);
    std::string out;
    for (size_t i = 0; i < length; ++i) {
        out.push_back(digits[bytes[i] >> 4]);
        out.push_back(digits[bytes[i] & 15]);
    }
    return out;
}

} // namespace testsupport

#endif
