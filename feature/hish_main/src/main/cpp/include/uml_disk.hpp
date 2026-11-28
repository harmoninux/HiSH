// SPDX-License-Identifier: MIT
// First-boot materialization of the built-in UML disk.
//
// The shipped seed is a gzip extent container, not a full disk image: it
// lists only the non-zero ranges of a 128 GiB sparse ext4 disk. Materializing
// the container gives the guest the same disk size as the QEMU engine while
// the HAP, the build tree and the phone only hold the written blocks.
#ifndef HISH_CPP_INCLUDE_UML_DISK_HPP
#define HISH_CPP_INCLUDE_UML_DISK_HPP

#include <cstdint>
#include <string>

namespace hish {

// Built-in UML disk size, matching the QEMU root filesystem image. The seed
// container's header must carry the same value.
inline constexpr uint64_t UmlDiskBytes = 128ULL << 30;

// Makes directory/name a target_bytes disk from the gzip extent container on
// seed_fd (seed_length bytes from offset 0). An existing file of target_bytes
// is reused; a disk of another size is replaced from the seed after the new
// file is complete. Returns 0 or an errno value; on error the old disk is
// untouched.
int PrepareUmlDisk(const std::string &directory, const std::string &name, uint64_t target_bytes,
    int seed_fd, uint64_t seed_length);

} // namespace hish

#endif
