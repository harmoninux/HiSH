// SPDX-License-Identifier: MIT
#include "include/uml_disk.hpp"

#include <algorithm>
#include <array>
#include <cerrno>
#include <cstring>
#include <fcntl.h>
#include <limits>
#include <sys/stat.h>
#include <unistd.h>
#include <vector>
#include <zlib.h>

namespace hish {
namespace {

constexpr char kMagic[] = "HISHDISK";
constexpr uint32_t kVersion = 1;
// The payload is the non-zero part of the disk. A malformed or hostile seed
// must not make the launcher allocate without bound.
constexpr uint64_t kMaxPayloadBytes = 256ULL << 20;
constexpr uint32_t kMaxExtents = 1U << 20;
constexpr size_t kHeaderBytes = 8 + 4 + 8 + 4;
constexpr size_t kExtentHeaderBytes = 8 + 8;

uint32_t ReadLe32(const uint8_t *bytes)
{
    return static_cast<uint32_t>(bytes[0]) | static_cast<uint32_t>(bytes[1]) << 8 |
        static_cast<uint32_t>(bytes[2]) << 16 | static_cast<uint32_t>(bytes[3]) << 24;
}

uint64_t ReadLe64(const uint8_t *bytes)
{
    return static_cast<uint64_t>(ReadLe32(bytes)) | static_cast<uint64_t>(ReadLe32(bytes + 4)) << 32;
}

int WriteAll(int fd, const void *buffer, size_t length, uint64_t offset)
{
    const auto *bytes = static_cast<const uint8_t *>(buffer);
    while (length != 0) {
        const ssize_t wrote = pwrite(fd, bytes, length, static_cast<off_t>(offset));
        if (wrote < 0) {
            if (errno == EINTR)
                continue;
            return errno;
        }
        if (wrote == 0)
            return EIO;
        bytes += wrote;
        length -= static_cast<size_t>(wrote);
        offset += static_cast<uint64_t>(wrote);
    }
    return 0;
}

// Inflates the gzip stream that starts at offset 0 of seed_fd. The stream
// length must be exactly seed_length; trailing bytes are a bad seed.
int InflateContainer(int seed_fd, uint64_t seed_length, std::vector<uint8_t> &payload)
{
    struct stat source {};
    if (fstat(seed_fd, &source) != 0)
        return errno;
    if (!S_ISREG(source.st_mode) || source.st_size < 0 || seed_length == 0 ||
        seed_length > static_cast<uint64_t>(source.st_size))
        return EINVAL;

    z_stream stream {};
    int status = inflateInit2(&stream, MAX_WBITS + 16);
    if (status != Z_OK)
        return status == Z_MEM_ERROR ? ENOMEM : EIO;

    std::array<uint8_t, 65536> input {};
    std::array<uint8_t, 65536> output {};
    uint64_t consumed = 0;
    int error = 0;
    while (true) {
        if (stream.avail_in == 0 && consumed < seed_length) {
            const auto chunk = static_cast<size_t>(std::min<uint64_t>(input.size(), seed_length - consumed));
            const ssize_t got = pread(seed_fd, input.data(), chunk, static_cast<off_t>(consumed));
            if (got < 0) {
                if (errno == EINTR)
                    continue;
                error = errno;
                break;
            }
            if (got == 0) {
                error = EIO;
                break;
            }
            consumed += static_cast<uint64_t>(got);
            stream.next_in = input.data();
            stream.avail_in = static_cast<uInt>(got);
        }
        stream.next_out = output.data();
        stream.avail_out = static_cast<uInt>(output.size());
        status = inflate(&stream, Z_NO_FLUSH);
        const size_t produced = output.size() - stream.avail_out;
        if (produced != 0) {
            if (produced > kMaxPayloadBytes - payload.size()) {
                error = E2BIG;
                break;
            }
            payload.insert(payload.end(), output.begin(), output.begin() + produced);
        }
        if (status == Z_STREAM_END) {
            if (consumed != seed_length || stream.avail_in != 0)
                error = EBADMSG;
            break;
        }
        if (status != Z_OK) {
            error = EBADMSG;
            break;
        }
    }
    inflateEnd(&stream);
    if (error == 0 && payload.size() < kHeaderBytes)
        error = EBADMSG;
    return error;
}

struct Extent {
    uint64_t offset;
    uint64_t length;
    size_t payload_offset;
};

int ParseContainer(const std::vector<uint8_t> &payload, uint64_t disk_bytes, std::vector<Extent> &extents)
{
    if (payload.size() < kHeaderBytes || std::memcmp(payload.data(), kMagic, 8) != 0 ||
        ReadLe32(payload.data() + 8) != kVersion)
        return EBADMSG;
    if (ReadLe64(payload.data() + 12) != disk_bytes)
        return EINVAL;
    const uint32_t count = ReadLe32(payload.data() + 20);
    if (count == 0 || count > kMaxExtents)
        return EBADMSG;

    size_t cursor = kHeaderBytes;
    uint64_t previous_end = 0;
    extents.reserve(count);
    for (uint32_t index = 0; index < count; ++index) {
        if (payload.size() - cursor < kExtentHeaderBytes)
            return EBADMSG;
        const uint64_t offset = ReadLe64(payload.data() + cursor);
        const uint64_t length = ReadLe64(payload.data() + cursor + 8);
        cursor += kExtentHeaderBytes;
        if (length == 0 || offset < previous_end || offset > disk_bytes || length > disk_bytes - offset)
            return EBADMSG;
        if (length > payload.size() - cursor)
            return EBADMSG;
        extents.push_back(Extent {offset, length, cursor});
        cursor += static_cast<size_t>(length);
        previous_end = offset + length;
    }
    return cursor == payload.size() ? 0 : EBADMSG;
}

} // namespace

int PrepareUmlDisk(const std::string &directory, const std::string &name, uint64_t target_bytes,
    int seed_fd, uint64_t seed_length)
{
    if (target_bytes == 0 || target_bytes % 512 != 0 ||
        target_bytes > static_cast<uint64_t>(std::numeric_limits<off_t>::max()))
        return EINVAL;
    if (name.empty() || name.find('/') != std::string::npos || name == "." || name == "..")
        return EINVAL;

    const std::string path = directory + "/" + name;
    struct stat existing {};
    if (lstat(path.c_str(), &existing) == 0) {
        if (!S_ISREG(existing.st_mode))
            return EINVAL;
        if (static_cast<uint64_t>(existing.st_size) == target_bytes)
            return 0;
        // An unreleased UML layout. The seed below replaces it only after the
        // new file is complete, so a bad container leaves the old disk intact.
    } else if (errno != ENOENT) {
        return errno;
    }
    if (seed_fd < 0 || seed_length == 0)
        return ENOENT;

    const int parent = open(directory.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (parent < 0)
        return errno;

    std::vector<uint8_t> payload;
    std::vector<Extent> extents;
    int error = InflateContainer(seed_fd, seed_length, payload);
    if (error == 0)
        error = ParseContainer(payload, target_bytes, extents);
    if (error != 0) {
        close(parent);
        return error;
    }

    const std::string temporary = path + ".new";
    if (unlink(temporary.c_str()) != 0 && errno != ENOENT) {
        error = errno;
        close(parent);
        return error;
    }
    const int file = open(temporary.c_str(), O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (file < 0) {
        error = errno;
        close(parent);
        return error;
    }
    if (ftruncate(file, static_cast<off_t>(target_bytes)) != 0)
        error = errno;
    for (const Extent &extent : extents) {
        if (error != 0)
            break;
        error = WriteAll(file, payload.data() + extent.payload_offset, static_cast<size_t>(extent.length),
            extent.offset);
    }
    if (error == 0 && fsync(file) != 0)
        error = errno;
    if (close(file) != 0 && error == 0)
        error = errno;
    if (error == 0 && rename(temporary.c_str(), path.c_str()) != 0)
        error = errno;
    if (error != 0) {
        unlink(temporary.c_str());
        close(parent);
        return error;
    }
    if (fsync(parent) != 0)
        error = errno;
    close(parent);
    return error;
}

} // namespace hish
