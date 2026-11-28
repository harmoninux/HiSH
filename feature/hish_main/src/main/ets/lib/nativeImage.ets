import { fileIo as fs } from '@kit.CoreFileKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { ImageFormat } from '../model/Emulator'

const DOMAIN = 0x0A00
const TAG = 'NativeImage'
const SECTOR_SIZE = 512
const GPT_HEADER_OFFSET = SECTOR_SIZE
const GPT_HEADER_SIZE = 92
const GPT_MIN_ENTRY_SIZE = 128
const EXT4_SUPERBLOCK_OFFSET = 1024
const EXT4_MAGIC = 0xef53

// Linux filesystem data GUID, little-endian on disk.
const LINUX_FILESYSTEM_GUID = 'af3dc60f838472478e793d69d8477de4'
const QCOW2_MAGIC = '514649fb'

interface NativeImageInspection {
  format: ImageFormat | 'unknown'
  valid: boolean
  size: number
  virtualSize: number
  partitionStart: number
  filesystem: string
  error?: string
}

function inferImageFormat(pathOrName: string): ImageFormat | undefined {
  // Picker URIs can carry query parameters; only the path suffix matters.
  const name = pathOrName.split('?')[0].split('#')[0].toLowerCase()
  if (name.endsWith('.qcow2')) {
    return 'qcow2'
  }
  if (name.endsWith('.img') || name.endsWith('.raw')) {
    return 'raw'
  }
  return undefined
}

function hexAt(data: Uint8Array, offset: number, length: number): string {
  let hex = ''
  for (let i = 0; i < length; i++) {
    hex += data[offset + i].toString(16).padStart(2, '0')
  }
  return hex
}

async function readAt(file: fs.File, offset: number, length: number): Promise<Uint8Array> {
  // ReadOptions.offset is relative to the current file pointer, so move the
  // pointer to the absolute position first.
  if (fs.lseek(file.fd, offset, fs.WhenceType.SEEK_SET) < 0) {
    throw new Error('seek-failed')
  }
  const buffer = new ArrayBuffer(length)
  const count = await fs.read(file.fd, buffer, { length })
  if (count < length) {
    throw new Error('short-read')
  }
  return new Uint8Array(buffer)
}

function invalid(format: ImageFormat | 'unknown', size: number, error: string,
  detail?: string): NativeImageInspection {
  hilog.warn(DOMAIN, TAG, 'native image rejected: %{public}s, size=%{public}s%{public}s', error,
    size.toString(), detail === undefined ? '' : ', ' + detail)
  return {
    format,
    valid: false,
    size,
    virtualSize: size,
    partitionStart: 0,
    filesystem: '',
    error
  }
}

/**
 * Inspect a disk image without modifying it.
 *
 * qcow2 images are recognised by their magic and reported as valid; the QEMU
 * engine performs the deeper checks. Native images must follow the HiSH
 * Native Image v1 layout: GPT, one Linux filesystem partition at LBA 2048,
 * ext4 filesystem. The boot entry inside ext4 is checked by the guest boot,
 * not here.
 */
async function inspectImage(path: string): Promise<NativeImageInspection> {
  let file: fs.File | undefined = undefined
  try {
    const stat = await fs.stat(path)
    hilog.info(DOMAIN, TAG, 'inspecting image, %{public}s bytes', stat.size.toString())
    if (stat.size <= 0) {
      return invalid('unknown', stat.size, 'empty-file')
    }
    file = await fs.open(path, fs.OpenMode.READ_ONLY)

    if (stat.size >= 4) {
      const magic = await readAt(file, 0, 4)
      if (hexAt(magic, 0, 4) === QCOW2_MAGIC) {
        let virtualSize = stat.size
        if (stat.size >= 32) {
          const header = await readAt(file, 0, 32)
          const view = new DataView(header.buffer, header.byteOffset, header.byteLength)
          const size = Number(view.getBigInt64(24, false))
          if (size > 0) {
            virtualSize = size
          }
        }
        return {
          format: 'qcow2',
          valid: true,
          size: stat.size,
          virtualSize,
          partitionStart: 0,
          filesystem: 'qcow2'
        }
      }
    }

    const hinted = inferImageFormat(path)
    if (stat.size < GPT_HEADER_OFFSET + GPT_HEADER_SIZE) {
      return invalid(hinted ?? 'unknown', stat.size, 'too-small')
    }

    const head = await readAt(file, 0, GPT_HEADER_OFFSET + GPT_HEADER_SIZE)
    if (hexAt(head, GPT_HEADER_OFFSET, 8) !== '4546492050415254') {
      return invalid(hinted ?? 'unknown', stat.size, 'not-gpt',
        'signature=' + hexAt(head, GPT_HEADER_OFFSET, 8))
    }

    const header = new DataView(head.buffer, head.byteOffset, head.byteLength)
    const headerSize = header.getUint32(GPT_HEADER_OFFSET + 12, true)
    if (headerSize < GPT_HEADER_SIZE || headerSize > SECTOR_SIZE) {
      return invalid('raw', stat.size, 'bad-gpt-header', 'header-size=' + headerSize.toString())
    }
    const backupLba = header.getBigUint64(GPT_HEADER_OFFSET + 32, true)
    const lastUsableLba = header.getBigUint64(GPT_HEADER_OFFSET + 48, true)
    const entriesLba = header.getBigUint64(GPT_HEADER_OFFSET + 72, true)
    const entryCount = header.getUint32(GPT_HEADER_OFFSET + 80, true)
    const entrySize = header.getUint32(GPT_HEADER_OFFSET + 84, true)
    if (entryCount === 0 || entryCount > 128 || entrySize < GPT_MIN_ENTRY_SIZE || entrySize > 4096) {
      return invalid('raw', stat.size, 'bad-gpt-header',
        'entries=' + entryCount.toString() + ', entry-size=' + entrySize.toString())
    }
    const diskBytes = Number(backupLba + BigInt(1)) * SECTOR_SIZE
    if (diskBytes <= 0 || stat.size % SECTOR_SIZE !== 0 || stat.size < diskBytes) {
      return invalid('raw', stat.size, 'bad-disk-size',
        'disk-bytes=' + diskBytes.toString() + ', backup-lba=' + backupLba.toString())
    }

    const entriesOffset = Number(entriesLba) * SECTOR_SIZE
    const entriesLength = entryCount * entrySize
    if (entriesOffset <= 0 || entriesOffset + entriesLength > stat.size) {
      return invalid('raw', stat.size, 'bad-gpt-header',
        'entries-offset=' + entriesOffset.toString() + ', entries-length=' + entriesLength.toString())
    }
    const entries = await readAt(file, entriesOffset, entriesLength)
    let found = 0
    let startLba: bigint = BigInt(0)
    let endLba: bigint = BigInt(0)
    for (let index = 0; index < entryCount; index++) {
      const at = index * entrySize
      const typeGuid = entries.subarray(at, at + 16)
      if (typeGuid.every(value => value === 0)) {
        continue
      }
      found++
      const guid = hexAt(entries, at, 16)
      if (guid !== LINUX_FILESYSTEM_GUID) {
        return invalid('raw', stat.size, 'not-linux-partition', 'type-guid=' + guid)
      }
      const entry = new DataView(entries.buffer, entries.byteOffset + at, entrySize)
      startLba = entry.getBigUint64(32, true)
      endLba = entry.getBigUint64(40, true)
    }
    if (found !== 1) {
      return invalid('raw', stat.size, 'partition-count', 'partitions=' + found.toString())
    }
    if (startLba !== BigInt(2048)) {
      return invalid('raw', stat.size, 'partition-start', 'start-lba=' + startLba.toString())
    }
    if (endLba < startLba || endLba > lastUsableLba || endLba >= backupLba) {
      return invalid('raw', stat.size, 'partition-range',
        'start=' + startLba.toString() + ', end=' + endLba.toString() +
        ', last-usable=' + lastUsableLba.toString() + ', backup=' + backupLba.toString())
    }

    const partitionStart = Number(startLba) * SECTOR_SIZE
    const partitionBytes = Number(endLba - startLba + BigInt(1)) * SECTOR_SIZE
    const superblockOffset = partitionStart + EXT4_SUPERBLOCK_OFFSET
    if (superblockOffset + 1024 > stat.size) {
      return invalid('raw', stat.size, 'not-ext4', 'superblock-offset=' + superblockOffset.toString())
    }
    const superblock = await readAt(file, superblockOffset, 1024)
    const ext4 = new DataView(superblock.buffer, superblock.byteOffset, superblock.byteLength)
    const magic = ext4.getUint16(56, true)
    if (magic !== EXT4_MAGIC) {
      return invalid('raw', stat.size, 'not-ext4', 'magic=' + magic.toString(16))
    }
    // s_log_block_size is log2(block size / 1024), not the block size itself.
    const logBlockSize = ext4.getUint32(24, true)
    if (logBlockSize > 6) {
      return invalid('raw', stat.size, 'not-ext4', 'log-block-size=' + logBlockSize.toString())
    }
    const blockSize = 1024 << logBlockSize
    const blockCount = ext4.getUint32(4, true)
    if (blockCount === 0) {
      return invalid('raw', stat.size, 'not-ext4', 'block-count=0')
    }
    if (blockCount * blockSize > partitionBytes) {
      return invalid('raw', stat.size, 'not-ext4',
        'block-count=' + blockCount.toString() + ', block-size=' + blockSize.toString() +
        ', partition-bytes=' + partitionBytes.toString())
    }

    return {
      format: 'raw',
      valid: true,
      size: stat.size,
      virtualSize: diskBytes,
      partitionStart,
      filesystem: 'ext4'
    }
  } catch (e) {
    return invalid('unknown', 0, 'io', (e as Error).message)
  } finally {
    if (file !== undefined) {
      try {
        await fs.close(file.fd)
      } catch (e) {
        // Ignore close failures; the inspection result is already known.
      }
    }
  }
}

export { ImageFormat, NativeImageInspection, inferImageFormat, inspectImage }
