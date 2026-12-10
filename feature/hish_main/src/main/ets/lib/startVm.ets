import { fileIo as fs } from '@kit.CoreFileKit'
import { bundleManager } from '@kit.AbilityKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import napi from 'libhish_main.so'
import {
  defaultEmulator,
  PortMapping,
  normalizeBuiltinImage,
  builtinImageSeedName,
  builtinImageDiskName
} from '../model/Emulator'
import { getMemSize, memOptions } from './systemProfile'
import { systemDateTime } from '@kit.BasicServicesKit'
import deviceInfo from '@ohos.deviceInfo'

const DOMAIN = 0x0000

interface VmOptions {
  baseDir: string
  cpu: number
  memory: number
  portMapping: PortMapping[]
  kernel: string
  rootVda: string
  rootFilesystem: string
  sharedFolder: string
  serialUnixSocket: string
  qmpUnixSocket: string
  qgaUnixSocket: string
  sharedFolderReadonly: boolean
  init: string,
  vncEnabled: boolean
  vncPortMode: string  // 'local' | 'lan'
  vncPort: number      // VNC port number (e.g. 5900)
  engine: string       // 'qemu' | 'uml'
  builtinImage?: string // UML 内置镜像：'alpine' | 'debian'
  emulatorId: string   // UML 内置种子盘的每模拟器磁盘名
  filesDir: string     // 应用数据目录（UML 引擎磁盘/资产位置）
  cacheDir: string     // 应用缓存目录（UML mconsole 管理目录位置）
}

// 设备时区的两种形式。内核把不认识的 key=value 启动参数交给 init 的环境
// 变量，登录 shell 继承，guest 因此显示设备本地时间：
// - POSIX 偏移（如 UTC-8 表示东八区）：libc 直接解析，不查 zoneinfo，
//   旧镜像（未装 tzdata）同样生效；
// - IANA 名（如 Asia/Shanghai）：镜像里的 init 在 zoneinfo 能解析时优先
//   采用，显示正确的时区缩写并处理夏令时。
// 读取 IANA 名失败时返回空，POSIX 偏移由设备时钟直接推导，不受影响。
interface DeviceTimezone {
  iana: string
  posix: string
}

function deviceTimezone(): DeviceTimezone {
  // getTimezoneOffset 返回分钟，西半球为正。POSIX TZ 的偏移符号相反：
  // UTC-8 是东八区。
  const offset = new Date().getTimezoneOffset()
  let posix: string
  if (offset === 0) {
    posix = 'UTC'
  } else {
    const sign = offset < 0 ? '-' : '+'
    const abs = Math.abs(offset)
    const hours = Math.floor(abs / 60)
    const minutes = abs % 60
    posix = `UTC${sign}${hours}${minutes > 0 ? ':' + String(minutes).padStart(2, '0') : ''}`
  }
  try {
    return { iana: systemDateTime.getTimezoneSync(), posix }
  } catch (err) {
    hilog.warn(DOMAIN, 'testTag', 'read device timezone failed: %{public}s', JSON.stringify(err))
    return { iana: '', posix }
  }
}

function startUmlVm(options: VmOptions): boolean {
  if (fs.accessSync(options.serialUnixSocket, fs.AccessModeType.EXIST)) {
    fs.unlinkSync(options.serialUnixSocket)
  }
  // Native 与 QEMU 共用宿主内存档位；旧配置超出 Native 地址窗口时回落到
  // 最接近的较小标准档位。
  const capabilities = napi.getUmlCapabilities()
  const maxMemory = capabilities.maxMemoryMiB > 0 ? capabilities.maxMemoryMiB : Number.MAX_SAFE_INTEGER
  const sizes = memOptions.filter(c => c <= maxMemory && c < getMemSize())
  const memory = sizes.length === 0 || sizes.includes(options.memory)
    ? options.memory
    : sizes[sizes.length - 1]
  if (memory !== options.memory) {
    hilog.info(DOMAIN, 'testTag', 'UML engine maps memory %{public}d to %{public}d MiB',
      options.memory, memory)
  }
  const cpu = Math.min(Math.max(1, options.cpu), Math.max(1, capabilities.maxCpu))
  if (cpu !== options.cpu) {
    hilog.info(DOMAIN, 'testTag', 'UML engine maps cpu %{public}d to %{public}d', options.cpu, cpu)
  }
  const usershare: boolean = deviceInfo.deviceType === '2in1'
  // User mode 引擎的额外控制台数量（不含 hvc0）。手机内存和屏幕都更紧张，
  // 平板/2in1 给 7 个额外槽位，对应最多 8 个标签。
  const umlTabs: number = deviceInfo.deviceType === 'phone' ? 3 : 7
  // QEMU 的 hostfwd 省略宿主地址时监听 0.0.0.0；UML 的 SLiRP 省略时只监听
  // 127.0.0.1，这里显式写地址以保持两个引擎行为一致。
  const hostForwards = options.portMapping.map(it => `0.0.0.0:${it.host}-${it.guest}`)
  const timezone = deviceTimezone()
  const imagePath = options.rootFilesystem ?? ''
  // 内置镜像用种子盘，首次启动展开到每模拟器独立的磁盘；自定义 Native
  // 镜像直接作为 ubd0d 使用，不再经过种子盘。
  const builtinImage = normalizeBuiltinImage(options.builtinImage)
  const diskName = imagePath ? '' : builtinImageDiskName(builtinImage, options.emulatorId)
  const seedName = imagePath ? '' : builtinImageSeedName(builtinImage)
  return napi.startUmlVm({
    serialUnixSocket: options.serialUnixSocket,
    memory,
    cpu,
    init: options.init.length > 0 ? options.init : '/init',
    imagePath,
    diskName,
    seedName,
    sharedFolderDir: options.sharedFolder ?? '',
    sharedFolderReadonly: options.sharedFolderReadonly,
    usershareEnabled: usershare,
    hostForwards: hostForwards,
    filesDir: options.filesDir,
    cacheDir: options.cacheDir,
    timezone: timezone.iana,
    timezonePosix: timezone.posix,
    umlTabs
  }) === true
}

function startVm(options: VmOptions): boolean {
  if (options.engine === 'uml') {
    return startUmlVm(options)
  }
  const root = options.rootVda ? options.rootVda : defaultEmulator.rootVda;
  const sharedFolderOption = options.sharedFolderReadonly ? ",readonly" : ""

  const basic = ['-machine', 'virt,acpi=on,gic-version=max,' +
    'iommu=none,its=off,usb=off,virtualization=off,memory-backend=mem0,compact-highmem=on,' +
    'dump-guest-core=off,mem-merge=off,hmat=off',
    '-overcommit', 'cpu-pm=off',
    '-cpu', 'max,pauth-impdef=on,sve=off,pmu=off', '-accel', 'tcg,thread=multi,tb-size=2048',
    "-object", "rng-random,filename=/dev/urandom,id=rng0",
    "-device", "virtio-rng-pci-non-transitional,rng=rng0",
    '-rtc', 'base=utc,clock=host', '-L', options.baseDir]
  const serial = ['-serial', "unix:" + options.serialUnixSocket + ",server,nowait"]
  const cpuMem = ['-smp', `cpus=${options.cpu},sockets=1,cores=${options.cpu},threads=1`,
    "-object", `memory-backend-ram,id=mem0,size=${options.memory}M,merge=off,prealloc=off`, '-m', options.memory + 'M']
  const kernel = ['-kernel', options.kernel]
  const network = ["-global", "virtio-net-pci.ctrl_guest_offloads=off", "-global", "virtio-net-pci.packed=on",
    "-device", "virtio-net-pci-non-transitional," +
    "netdev=eth0,csum=on,gso=on,guest_tso4=on,guest_tso6=on,guest_ecn=off,mrg_rxbuf=on,tx=bh",
    '-netdev', "user,id=eth0" + options.portMapping.map(it => `,hostfwd=tcp::${it.host}-:${it.guest}`).join('')]
  const shared =
    ["-fsdev", "local,security_model=mapped-file,id=fsdev0,path=" + options.sharedFolder + sharedFolderOption,
    "-device", "virtio-9p-pci,id=fs0,fsdev=fsdev0,mount_tag=hostshare"]
  const drive = ["-global", "virtio-blk-pci.scsi=off", "-global", "virtio-scsi-pci.cmd_per_lun=128",
    "-global", "virtio-scsi-pci.packed=on", "-drive", "if=none,format=qcow2,file=" + options.rootFilesystem
    + ",id=hd0,cache=writeback,aio=threads,discard=unmap", "-object", "iothread,id=iothread0,poll-max-ns=2000000",
    "-device", "virtio-scsi-pci-non-transitional,id=scsi0,num_queues=" + options.cpu.toString() +
    ",virtqueue_size=256,iothread=iothread0",
    "-device", "scsi-hd,drive=hd0,bus=scsi0.0,logical_block_size=4096,physical_block_size=4096,rotation_rate=1,bootindex=1"]
  // 与 UML 引擎相同：TZ=/hish_tz= 走内核命令行进 init 环境，guest 显示
  // 设备本地时间
  const timezone = deviceTimezone()
  const timezoneParam = " TZ=" + timezone.posix + (timezone.iana.length > 0 ? " hish_tz=" + timezone.iana : "")
  const kernelParam = ["-append",
    "root=" + root + " rw rootfstype=ext4 rootwait console=tty0 console=ttyAMA0 consoleblank=0 " +
    "elevator=noop skew_tick=1 acpi=on " +
    "mitigations=off audit=0 nmi_watchdog=0 hardened_usercopy=off random.trust_cpu=on virtio_balloon.config_impl=0 " +
    "security=none selinux=0 apparmor=0 psi=0 page_alloc.shuffle=0 swiotlb=noforce idle=halt " +
    "cpuidle.off=1 transparent_hugepage=always pci=noaer scsi_mod.use_blk_mq=1 rng_core.default_quality=1000 " +
    "systemd.mask=run-lock.mount systemd.mask=sys-kernel-debug.mount systemd.mask=dev-hugepages.mount " +
    "cryptomgr.notests rodata=off rcupdate.rcu_cpu_stall_timeout=60 " +
    "rcu_expedited=1 init_on_free=0 init_on_alloc=1 page_poison=0 slub_debug=- " +
    "TERM=xterm init=" + options.init + timezoneParam]
  const monitor = ['-qmp', 'unix:' + options.qmpUnixSocket + ',server,nowait']
  const qga = [
    '-device', 'virtio-serial-pci-non-transitional,id=virtio-serial0',
    '-chardev', 'socket,path=' + options.qgaUnixSocket + ',server=on,wait=off,id=qga0',
    '-device', 'virtserialport,chardev=qga0,bus=virtio-serial0.0,name=org.qemu.guest_agent.0'
  ]

  const sharedUserFolder = deviceInfo.deviceType !== '2in1' ? [] :
    ["-fsdev", "local,security_model=mapped-file,id=fsdev1,path=/storage/Users/currentUser", "-device",
      "virtio-9p-pci,id=fs1,fsdev=fsdev1,mount_tag=usershare"]

  const vnc: string[] = options.vncEnabled ? [
    '-vnc', `${options.vncPortMode === 'lan' ? '0.0.0.0' : '127.0.0.1'}:${options.vncPort - 5900}`,
    '-device', 'virtio-gpu-pci',
    '-device', 'virtio-keyboard-pci',
    '-device', 'virtio-tablet-pci'
  ] : []

  const args = [
    'qemu-system-aarch64',
    ...basic,
    ...serial,
    ...cpuMem,
    ...kernel,
    ...network,
    ...shared,
    ...drive,
    ...kernelParam,
    ...monitor,
    ...qga,
    ...vnc,
    ...sharedUserFolder
  ]

  if (fs.accessSync(options.serialUnixSocket, fs.AccessModeType.EXIST)) {
    fs.unlinkSync(options.serialUnixSocket)
  }
  if (fs.accessSync(options.qmpUnixSocket, fs.AccessModeType.EXIST)) {
    fs.unlinkSync(options.qmpUnixSocket)
  }
  if (fs.accessSync(options.qgaUnixSocket, fs.AccessModeType.EXIST)) {
    fs.unlinkSync(options.qgaUnixSocket)
  }
  if (!fs.accessSync(options.sharedFolder, fs.AccessModeType.EXIST)) {
    fs.mkdirSync(options.sharedFolder)
  }

  // 上架应用市场的包（app.hackeris.hish）因商店政策限制不支持 JIT，只能走 TCI；
  // 其余包名（源码构建/开发版 dev.hackeris.hish 等）启用 JIT
  const appBundleName: string = bundleManager.getBundleInfoForSelfSync(
    bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT).name;
  const supportJit: boolean = appBundleName !== 'app.hackeris.hish';

  const started: boolean = napi.startVM({
    argsLines: args.join('\n'),
    unixSocket: options.serialUnixSocket,
    qmpSocket: options.qmpUnixSocket,
    supportJit
  });
  return started === true
}

export { startVm, VmOptions }
