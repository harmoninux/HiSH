#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Pack, inspect and unpack the HiSH UML seed container.

The container holds the non-zero ranges of a sparse raw disk. The app
materializes it into a sparse file, so neither the HAP nor the phone stores
the empty tail of the 128 GiB guest disk.

Payload (inside gzip, little-endian):

    magic         8 bytes  "HISHDISK"
    version       u32      1
    disk_size     u64      size of the materialized disk
    extent_count  u32
    repeated:
        offset    u64      byte offset in the disk
        length    u64      bytes that follow
        data      length bytes

Usage:
    seed-container.py pack RAW OUTPUT.gz
    seed-container.py place SOURCE OUTPUT OFFSET
    seed-container.py check CONTAINER.gz [--expect-size BYTES]
    seed-container.py unpack CONTAINER.gz OUTPUT
    seed-container.py verify CONTAINER.gz RAW

`pack` uses SEEK_DATA/SEEK_HOLE and therefore needs a filesystem that
reports holes. `verify` checks both the extent contents and that the raw disk
has no data outside the listed extents. `place` copies only the data extents
of a sparse filesystem image into an existing disk at OFFSET, which keeps the
build from reading the empty part of a 128 GiB image.
"""
import argparse
import errno
import gzip
import os
import struct
import sys

MAGIC = b"HISHDISK"
VERSION = 1
HEADER = struct.Struct("<8sIQI")
EXTENT = struct.Struct("<QQ")


def fail(message):
    print("seed-container: " + message, file=sys.stderr)
    return 1


def read_extents(fd, size):
    """Sorted (offset, length) ranges that hold data, with holes skipped."""
    ranges = []
    position = 0
    while position < size:
        try:
            start = os.lseek(fd, position, os.SEEK_DATA)
        except OSError as error:
            if error.errno == errno.ENXIO:
                break
            raise
        end = os.lseek(fd, start, os.SEEK_HOLE)
        if end <= start or end > size:
            raise ValueError("invalid hole map at offset %d" % start)
        ranges.append((start, end - start))
        position = end
    return ranges


def parse(payload, expect_size=None):
    if len(payload) < HEADER.size:
        raise ValueError("container is shorter than its header")
    magic, version, disk_size, count = HEADER.unpack_from(payload)
    if magic != MAGIC:
        raise ValueError("bad container magic")
    if version != VERSION:
        raise ValueError("unsupported container version %d" % version)
    if expect_size is not None and disk_size != expect_size:
        raise ValueError("container disk size %d, expected %d" % (disk_size, expect_size))
    if count == 0:
        raise ValueError("container has no extents")
    cursor = HEADER.size
    previous_end = 0
    extents = []
    for _ in range(count):
        if len(payload) - cursor < EXTENT.size:
            raise ValueError("truncated extent header")
        offset, length = EXTENT.unpack_from(payload, cursor)
        cursor += EXTENT.size
        if length == 0 or offset < previous_end or offset + length > disk_size:
            raise ValueError("invalid extent at index %d" % len(extents))
        if length > len(payload) - cursor:
            raise ValueError("truncated extent data")
        extents.append((offset, length, cursor))
        cursor += length
        previous_end = offset + length
    if cursor != len(payload):
        raise ValueError("trailing bytes after the last extent")
    return disk_size, extents


def load(path):
    with gzip.open(path, "rb") as handle:
        return handle.read()


def pack(raw_path, output_path):
    size = os.path.getsize(raw_path)
    if size == 0 or size % 512 != 0:
        return fail("raw disk size is not a positive multiple of 512: %s" % raw_path)
    with open(raw_path, "rb") as source:
        extents = read_extents(source.fileno(), size)
        if not extents:
            return fail("raw disk has no data extents: %s" % raw_path)
        with open(output_path, "wb") as target:
            with gzip.GzipFile(filename="", mode="wb", fileobj=target, compresslevel=9, mtime=0) as out:
                out.write(HEADER.pack(MAGIC, VERSION, size, len(extents)))
                for offset, length in extents:
                    out.write(EXTENT.pack(offset, length))
                    source.seek(offset)
                    remaining = length
                    while remaining:
                        chunk = source.read(min(1 << 20, remaining))
                        if not chunk:
                            raise ValueError("raw disk ended inside an extent")
                        out.write(chunk)
                        remaining -= len(chunk)
    print("seed-container: %d extents, %d data bytes, %d compressed bytes" %
          (len(extents), sum(length for _, length in extents), os.path.getsize(output_path)))
    return 0


def place(source_path, output_path, offset):
    if offset < 0 or offset % 512 != 0:
        return fail("output offset is not 512-byte aligned")
    size = os.path.getsize(source_path)
    extents = None
    with open(source_path, "rb") as source:
        extents = read_extents(source.fileno(), size)
    with open(source_path, "rb") as source, open(output_path, "r+b") as target:
        if os.path.getsize(output_path) < offset + size:
            return fail("output disk is too small for the filesystem image")
        for start, length in extents:
            target.seek(offset + start)
            source.seek(start)
            remaining = length
            while remaining:
                chunk = source.read(min(1 << 20, remaining))
                if not chunk:
                    raise ValueError("filesystem image ended inside an extent")
                target.write(chunk)
                remaining -= len(chunk)
    print("seed-container: placed %d extents at disk offset %d" % (len(extents), offset))
    return 0


def check(container_path, expect_size):
    disk_size, extents = parse(load(container_path), expect_size)
    print("seed-container: disk %d bytes, %d extents, %d data bytes" %
          (disk_size, len(extents), sum(length for _, length, _ in extents)))
    return 0


def unpack(container_path, output_path):
    payload = load(container_path)
    disk_size, extents = parse(payload)
    descriptor = os.open(output_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
    try:
        os.ftruncate(descriptor, disk_size)
        for offset, length, cursor in extents:
            written = 0
            while written < length:
                count = os.pwrite(descriptor, payload[cursor + written:cursor + length], offset + written)
                if count <= 0:
                    raise OSError(errno.EIO, "short write")
                written += count
        os.fsync(descriptor)
    finally:
        os.close(descriptor)
    print("seed-container: wrote %d extents into %s" % (len(extents), output_path))
    return 0


def verify(container_path, raw_path):
    payload = load(container_path)
    disk_size, extents = parse(payload)
    if os.path.getsize(raw_path) != disk_size:
        return fail("raw disk size does not match the container")
    with open(raw_path, "rb") as raw:
        expected = read_extents(raw.fileno(), disk_size)
        listed = [(offset, length) for offset, length, _ in extents]
        if expected != listed:
            return fail("container extents do not match the raw disk hole map")
        for offset, length, cursor in extents:
            raw.seek(offset)
            remaining = length
            while remaining:
                chunk = raw.read(min(1 << 20, remaining))
                start = cursor + length - remaining
                if chunk != payload[start:start + len(chunk)]:
                    return fail("extent data differs at offset %d" % (offset + length - remaining))
                remaining -= len(chunk)
    print("seed-container: verified %d extents against %s" % (len(extents), raw_path))
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    pack_command = commands.add_parser("pack")
    pack_command.add_argument("raw")
    pack_command.add_argument("output")
    place_command = commands.add_parser("place")
    place_command.add_argument("source")
    place_command.add_argument("output")
    place_command.add_argument("offset", type=int)
    check_command = commands.add_parser("check")
    check_command.add_argument("container")
    check_command.add_argument("--expect-size", type=int)
    unpack_command = commands.add_parser("unpack")
    unpack_command.add_argument("container")
    unpack_command.add_argument("output")
    verify_command = commands.add_parser("verify")
    verify_command.add_argument("container")
    verify_command.add_argument("raw")
    arguments = parser.parse_args()
    try:
        if arguments.command == "pack":
            return pack(arguments.raw, arguments.output)
        if arguments.command == "place":
            return place(arguments.source, arguments.output, arguments.offset)
        if arguments.command == "check":
            return check(arguments.container, arguments.expect_size)
        if arguments.command == "unpack":
            return unpack(arguments.container, arguments.output)
        return verify(arguments.container, arguments.raw)
    except (OSError, ValueError) as error:
        return fail(str(error))


if __name__ == "__main__":
    sys.exit(main())
