interface PortMapping {
  guest?: number
  host?: number
}

type ImageFormat = 'qcow2' | 'raw'

interface RootFilesystem {
  id: string
  name: string
  path: string
  // 旧版本持久化数据没有该字段，启动时按扩展名补齐
  format?: ImageFormat
}

interface Emulator {
  id: string
  name: string,
  cpu: number,
  memory: number,
  init: string
  portMapping: PortMapping[]
  rootVda: string,
  rootFilesystem: string
  sharedFolderReadonly: boolean
  engine: string // 'qemu' | 'uml'
}

const defaultRootfs: RootFilesystem = {
  id: 'rootfs_aarch64',
  name: 'Alpine Linux',
  path: 'roots/rootfs_aarch64.qcow2',
  format: 'qcow2'
}

const defaultEmulator: Emulator = {
  id: 'rootfs_aarch64',
  name: '默认模拟器',
  cpu: 1,
  memory: 512,
  init: '/init',
  portMapping: [],
  rootVda: '/dev/sda',
  rootFilesystem: 'vm/rootfs_aarch64.qcow2',
  sharedFolderReadonly: false,
  engine: 'qemu'
}

export { Emulator, PortMapping, RootFilesystem, ImageFormat, defaultEmulator, defaultRootfs }
