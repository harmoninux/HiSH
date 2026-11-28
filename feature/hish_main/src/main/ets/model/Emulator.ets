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

// User mode 内置 Alpine 镜像由应用资源里的种子盘展开，不是普通镜像文件，
// 因此用固定 id 在镜像管理里只读展示，不写入 rootFilesystems。
const UML_BUILTIN_IMAGE_ID = 'uml-alpine-builtin'
const UML_BUILTIN_DISK_SIZE = 128 * 1024 * 1024 * 1024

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

// 全新安装的初始模拟器：使用内置 Alpine 的 User mode 引擎。rootFilesystem
// 为空表示使用每模拟器独立的种子盘。
const defaultUmlEmulator: Emulator = {
  id: 'uml_alpine',
  name: '默认模拟器',
  cpu: 1,
  memory: 512,
  init: '/init',
  portMapping: [],
  rootVda: '',
  rootFilesystem: '',
  sharedFolderReadonly: false,
  engine: 'uml'
}

export {
  Emulator, PortMapping, RootFilesystem, ImageFormat, defaultEmulator, defaultUmlEmulator, defaultRootfs,
  UML_BUILTIN_IMAGE_ID, UML_BUILTIN_DISK_SIZE
}
