// SPDX-License-Identifier: MIT
// Host check: materializing the built-in UML disk from an extent container.
// The runner creates a small sparse raw disk, packs it with
// deps/uml/guest/seed-container.py, and passes both files here.
#include "include/uml_disk.hpp"

#include "test_support.hpp"

#include <algorithm>
#include <cerrno>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <string>
#include <sys/stat.h>
#include <unistd.h>
#include <vector>

namespace {

using namespace testsupport;

std::string join(const std::string &directory, const std::string &name)
{
    return directory + "/" + name;
}

bool regular_file(const std::string &path)
{
    struct stat info {};
    return stat(path.c_str(), &info) == 0 && S_ISREG(info.st_mode);
}

uint64_t file_size(const std::string &path)
{
    struct stat info {};
    return stat(path.c_str(), &info) == 0 ? static_cast<uint64_t>(info.st_size) : 0;
}

bool same_content(const std::string &left, const std::string &right)
{
    const int left_fd = open(left.c_str(), O_RDONLY | O_CLOEXEC);
    const int right_fd = open(right.c_str(), O_RDONLY | O_CLOEXEC);
    if (left_fd < 0 || right_fd < 0) {
        if (left_fd >= 0)
            close(left_fd);
        if (right_fd >= 0)
            close(right_fd);
        return false;
    }
    const uint64_t size = file_size(left);
    bool equal = size == file_size(right);
    std::vector<char> left_buffer(1 << 20);
    std::vector<char> right_buffer(1 << 20);
    for (uint64_t offset = 0; equal && offset < size; offset += left_buffer.size()) {
        const auto chunk = static_cast<size_t>(std::min<uint64_t>(left_buffer.size(), size - offset));
        const ssize_t got_left = pread(left_fd, left_buffer.data(), chunk, static_cast<off_t>(offset));
        const ssize_t got_right = pread(right_fd, right_buffer.data(), chunk, static_cast<off_t>(offset));
        equal = got_left == static_cast<ssize_t>(chunk) && got_right == got_left &&
            std::memcmp(left_buffer.data(), right_buffer.data(), chunk) == 0;
    }
    close(left_fd);
    close(right_fd);
    return equal;
}

void write_file(const std::string &path, const char *text)
{
    const int fd = open(path.c_str(), O_CREAT | O_TRUNC | O_WRONLY | O_CLOEXEC, 0600);
    if (fd >= 0) {
        const size_t length = std::strlen(text);
        if (write(fd, text, length) != static_cast<ssize_t>(length))
            std::printf("FAIL: cannot write %s\n", path.c_str());
        close(fd);
    }
}

} // namespace

int main(int argc, char **argv)
{
    if (argc != 5) {
        std::printf("usage: %s CONTAINER RAW TARGET_BYTES WORK_DIR\n", argv[0]);
        return 2;
    }
    const std::string container = argv[1];
    const std::string raw = argv[2];
    const uint64_t target = std::strtoull(argv[3], nullptr, 10);
    const std::string work = argv[4];
    const std::string disk_dir = join(work, "disk");
    const std::string bad_dir = join(work, "bad");
    const std::string empty_dir = join(work, "empty");
    mkdir(work.c_str(), 0755);
    mkdir(disk_dir.c_str(), 0755);
    mkdir(bad_dir.c_str(), 0755);
    mkdir(empty_dir.c_str(), 0755);

    const int seed_fd = open(container.c_str(), O_RDONLY | O_CLOEXEC);
    expect(seed_fd >= 0, "open the extent container");
    const uint64_t seed_length = file_size(container);
    expect(seed_length != 0, "the extent container is not empty");

    expect(hish::PrepareUmlDisk(disk_dir, "disk.img", target, seed_fd, seed_length) == 0,
        "materialize the disk");
    const std::string disk = join(disk_dir, "disk.img");
    expect(regular_file(disk), "the materialized disk is a regular file");
    expect(file_size(disk) == target, "the materialized disk has the requested size");
    expect(same_content(disk, raw), "the materialized disk equals the raw seed");
    expect(hish::PrepareUmlDisk(disk_dir, "disk.img", target, seed_fd, seed_length) == 0,
        "an existing disk of the same size is reused");
    expect(hish::PrepareUmlDisk(disk_dir, "disk.img", target + 512, seed_fd, seed_length) != 0,
        "a requested size that does not match the container is refused");
    expect(file_size(disk) == target && same_content(disk, raw),
        "the old disk survives a failed replacement");

    const std::string bad_seed = join(work, "bad.gz");
    write_file(bad_seed, "not a gzip stream");
    const int bad_fd = open(bad_seed.c_str(), O_RDONLY | O_CLOEXEC);
    expect(bad_fd >= 0, "open the malformed container");
    expect(hish::PrepareUmlDisk(bad_dir, "disk.img", target, bad_fd, file_size(bad_seed)) != 0,
        "a malformed container is refused");
    if (bad_fd >= 0)
        close(bad_fd);
    expect(hish::PrepareUmlDisk(empty_dir, "disk.img", target, -1, 0) == ENOENT,
        "an absent seed cannot create a disk");
    close(seed_fd);
    return report("check_uml_disk");
}
