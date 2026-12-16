# HiSH UML 引擎产物

HiSH 的 `engine=uml` 使用 [uml-ohos](https://atomgit.com/realhackeris/uml-ohos) 的 User Mode Linux。内核 ELF 和 uml-ohos 的通用 shell worker（GPL）随 HAP 发布；HiSH（MIT）在运行时通过版本化的启动接口加载 worker，不链接、不拷贝 uml-ohos 的代码。本目录是 HiSH 一侧的全部内容：构建链、内核清单、guest 资产、启动接口声明和验收。

## 目录

| 路径 | 内容 |
|---|---|
| `build.sh` | 一键构建：内核、worker、种子盘、extent 容器、装配、验收 |
| `stage-artifacts.sh` | 校验产物、更新清单、生成合同头、装配进 HiSH |
| `check-artifacts.sh` | 验收：清单、主机检查、落位文件、HAP 构建与包内抽查 |
| `kernel/shell.tsv`、`kernel/shell.config` | HiSH 内核清单：arm64、system、network、hostfs，另开 Magic SysRq、Docker 前置与 ISO 挂载驱动 |
| `guest/alpine-init`、`guest/debian-init` | Alpine / Debian guest 的 PID 1 |
| `guest/init-systemd` | systemd 发行版的 User mode Linux 镜像参考 `/init` |
| `guest/motd`、`guest/motd-debian`、`guest/rc-start`、`guest/interfaces` | 登录文案、OpenRC 启动脚本、DHCP 网络配置 |
| `guest/udhcpc.script` | Debian guest 的 busybox DHCP 钩子 |
| `guest/guest-packages.sha256` | 固定版本的 Alpine 附加包清单（OpenRC 与 tzdata） |
| `guest/build-seed-disk.sh`、`guest/alpine-arm64.sha256` | 128 GiB Alpine 稀疏种子盘 |
| `guest/build-debian-seed.sh`、`guest/debian-arm64.sha256` | 128 GiB Debian 稀疏种子盘 |
| `guest/build-disk.sh` | 两种种子盘共用的 GPT/ext4/extent 装配 |
| `guest/seed-container.py` | extent 容器的打包、校验与还原 |
| `abi/uml_worker_abi.h` | HiSH 自有的启动接口声明（与 uml-ohos 头文件逐字段比对） |
| `abi/uml_worker_contract.h` | 生成：所装配 worker 的两个合同摘要 |
| `launch-contract/` | 用 uml-ohos 自己的函数计算启动合同摘要的微型 CMake 工程 |
| `tests/` | guest init 的主机检查 |
| `artifacts.sha256` | 产物清单，记录 uml-ohos 提交 |

装配落位：

| 产物 | 位置 |
|---|---|
| 内核 `vmlinux` | `feature/hish_main/libs/arm64-v8a/libuml_kernel_image.so`（共享 HAR，两个产品都用） |
| gadget worker | `product/phone/libs/arm64-v8a/libuml_shell_worker.so` |
| A64 JIT worker | `product/tablet/libs/arm64-v8a/libuml_shell_worker.so`（tablet 和 2in1） |
| 种子 extent 容器 | `feature/hish_main/src/main/resources/rawfile/vm/uml/hish-{alpine,debian}.extents.gz`，首启由 EntryAbility 抽取到应用数据目录，再由应用物化成 128 GiB 稀疏盘 |

HAP 把共享 HAR 和产品模块的原生库打进同一个 `libs/arm64-v8a/`，worker 在自己的运行目录里按路径找到内核。worker 只放在产品模块里：同一目录出现两份同名库会互相覆盖。

### 执行引擎

| 设备 | 包 | worker | 说明 |
|---|---|---|---|
| phone | `product/phone` | gadget | 无 JIT 代码，从已安装只读文件映射签名代码页 |
| tablet、2in1 | `product/tablet` | A64 JIT | 由 `-DUML_OHOS_A64_JIT=ON` 构建，同时带 gadget 后端 |

JIT worker 的引擎策略是 uml-ohos 的 `UML_OHOS_A64_ENGINE=auto`：可执行内存探测和 arena 映射成功时用 JIT，否则回落到 gadget 并在 hilog 标签 `UMLA64` 记录原因。tablet 模块声明了 `ohos.permission.kernel.ALLOW_WRITABLE_CODE_MEMORY`，发布签名还需要在 Profile 的 ACL 中带同一权限；缺失时仍以 gadget 运行。两个 worker 来自同一个内核和 `vmlinux.contract`，启动合同、内核导入摘要和内核桥接 ABI 身份必须一致。

当前消费的 worker ABI 17 由会话传 `cpu_count`，内核清单启用 `feature smp`，两个 worker 都用 `-DUML_OHOS_SMP_KERNEL=ON` 构建；`getUmlCapabilities` 返回上限 16 核，创建页再按宿主核数过滤。guest 内存按 1 MiB 粒度传入，运行时按请求大小推导地址窗口；HiSH 的 User mode 引擎内存上限是 9215 MiB（9 GiB 减 1 MiB），创建页与 QEMU 共用宿主内存档位，因此 12/16 GiB 不会出现在 User mode 列表里。

## 前置

- Linux 构建机，以 root 运行（种子盘需要设置属主；init 检查需要降权到普通用户）。
- HarmonyOS Command Line Tools：`export TOOL_HOME=…`，与 `deps/Makefile` 的约定相同，脚本不内置任何本机路径。
- 工具：`git python3 cmake curl sha256sum ar tar xz gzip sfdisk mkfs.ext4 e2fsck cc c++ flex bison make qemu-aarch64`（最后一项来自 `qemu-user` 包，供 Alpine seed 和 init 检查使用）。
- uml-ohos checkout，默认 `<仓库>/.temp/uml-ohos`，可用 `UML_OHOS_WS` 指定。需要提供通用 worker 入口 `UmlWorkerRun` 和共享 overlay 中 HostFS 目录槽位的版本。
- 首次运行需要联网：克隆 Kernarium、重放 Linux 源码、下载 Alpine minirootfs、Debian slim rootfs 和 busybox-static。默认使用上游地址；受限网络下用环境变量指向镜像：

```sh
export KERNARIUM_URL=https://gh-proxy.com/https://github.com/imxieyi/Kernarium
export ALPINE_URL=https://mirrors.tuna.tsinghua.edu.cn/alpine/v3.24/releases/aarch64/alpine-minirootfs-3.24.4-aarch64.tar.gz
export ALPINE_PACKAGES_URL=https://mirrors.aliyun.com/alpine/v3.24/main/aarch64
export DEBIAN_ROOTFS_URL=https://api.github.com/repos/debuerreotype/docker-debian-artifacts/git/blobs/fcaaa661718bfb9c0c160957bfc7a5cd7dba5cc2
export BUSYBOX_URL=https://mirrors.aliyun.com/debian/pool/main/b/busybox/busybox-static_1.37.0-6+b9_arm64.deb
```

上面的地址只影响构建机下载。Alpine 种子盘内的 `/etc/apk/repositories` 固定指向阿里云镜像的 main 和 community，分支由固定的 tarball 名推导（`alpine-minirootfs-3.24.4-aarch64.tar.gz` → `v3.24`）。OpenRC 与 tzdata 的 6 个固定版本包从 `ALPINE_PACKAGES_URL` 下载并按 `guest/guest-packages.sha256` 校验。Debian 种子盘的 apt 源固定指向阿里云 `debian` 和 `debian-security`；rootfs 和 busybox 分别按 `guest/debian-arm64.sha256` 与固定 SHA-256 校验。

Linux 源码重放由 uml-ohos 的 `prepare-source.sh` 完成，首次会拉取内核历史。uml-ohos 按 `kernarium.rev` 把重放树和 Git 缓存分目录存放（`.build/kernel/mainline-6.18/<rev>/`），换 pin 不会复用旧重放。可以从 linux-stable 镜像预置 `<UML_OHOS_WS>/.build/kernel/mainline-6.18/<rev>/cache`，之后重放走 `--no-fetch`。

## 构建

```sh
export TOOL_HOME=/path/to/commandline/tools
bash deps/uml/build.sh                  # 构建并验收，含 HAP 构建
bash deps/uml/build.sh --clean          # 删除产物后从零重建（毁灭性重建演练）
bash deps/uml/build.sh --no-hap         # 跳过 HAP 构建
bash deps/uml/check-artifacts.sh        # 只验收
```

`build.sh` 每个阶段打印名称，任一阶段失败即停止。前置项（Kernarium、运行时快照、网络依赖、下载输入）只生成一次并复用，并各自带失效判据：运行时快照按 uml-ohos 的移植补丁集指纹失效；网络依赖前缀按 uml-ohos 写入其中的 `kernarium.rev` 失效；Linux 重放树按 `kernarium.rev` 分目录，同目录下再按 Kernarium 元数据里的管理分支树校验，树不一致时删除重放树重建。`--clean` 只删除产物：`<UML_OHOS_WS>/.build/hish/` 下的 `kernel/`、`worker/`、`worker-jit/`、`disk/`。

验收通过的判据：

1. `artifacts.sha256` 与 uml-ohos 构建输出一致。
2. 两个 worker 都导出 `UmlWorkerRun`，内嵌的启动合同摘要等于用 uml-ohos 头文件计算的值，内核导入摘要和内核桥接 ABI 身份（版本与指纹）等于 `vmlinux.contract` 的值，两个 worker 的摘要与桥接身份一致，渲染器标记为 `none`；gadget worker 不含 `UML_A64_ENGINE=jit` 标记，JIT worker 含该标记。
3. `feature/hish_main/src/main/cpp/tests/check.sh`：控制台输入过滤、mconsole 客户端、关机阶梯、启动请求、启动接口布局。
4. `tests/check-alpine-init.sh`：用 Alpine 自带的 arm64 busybox 在 qemu 下运行 init，覆盖 poweroff/halt/reboot 请求、`exit`、devtmpfs/proc/sys 挂载、共享文件夹的读写与只读挂载。
5. 种子盘构建内嵌时区断言：用 guest 自己的 date 在 qemu 下校验默认偏移为 `+0800`，`TZ=Etc/GMT-3` 解析为 `+0300`（跟随系统的通道）。
6. 两个产品的 HAP 均构建成功：包内内核和各自 worker 等于装配文件经 `llvm-strip --strip-all` 的结果（hvigor 打包时会 strip），两个种子 extent 容器 rawfile 与装配文件逐字节一致；phone 包内的 worker 不带 JIT 标记，tablet 包内的带 JIT 标记。

`build.sh` 每次构建后重写 `artifacts.sha256`。同一 uml-ohos 提交下两次从零构建，worker、两个种子 extent 容器逐字节一致，内核 `vmlinux` 的哈希不同，所以重新构建后要重新装配清单，不能只跑校验。

## 对接方式

- **启动**：`napi_uml.cpp` 用 `dlopen` 打开 `libuml_shell_worker.so`，核对启动合同摘要和内核导入摘要后调用 `UmlWorkerRun(UmlLaunchRequest*)`。内核合同格式 2 另带桥接 ABI 版本与指纹，装配脚本把它们和 worker 导出的 `UML_BRIDGE_ABI` 比对；该身份不在运行期校验，因为内核与两个 worker 同包装配，装配时比对即可发现混用。`deps/uml/abi/uml_worker_abi.h` 是 HiSH 自己的声明，`feature/hish_main/src/main/cpp/tests/check_uml_abi_layout.cpp` 在构建机上把它与 uml-ohos 的头文件逐字段比对。
- **控制台**：终端连 serial unix socket，中继线程接到内核控制台的 socketpair，`hvc0` 为 guest 控制台。行首的 `\x1a` 是 HiSH 的关机命令，在中继侧拦截，不进入 guest。多标签的额外控制台由宿主在运行时经 mconsole `config conN=fd:R,fd:W` 注册，每个标签一对 socketpair；窗口大小走 `winsize TTY ROWS COLS`。
- **停止**：关机阶梯依次经内核管理控制台发 `sync`、`poweroff`、`sysrq i`，每级等待 guest 结束；都不生效时断开控制台描述符结束内核。
- **共享文件夹**：HostFS 槽位 0 挂到 `/mnt/share`，槽位 1（2in1 的用户共享目录）挂到 `/mnt/usershare`。只读通过内核启动参数 `hish_shared_ro=1` 告诉 guest，由 guest 以 `ro` 挂载。
- **端口映射**：每条映射在 guest 网卡打开前注册到 SLiRP，最多 16 条，只支持 IPv4。省略地址时宿主默认 `127.0.0.1`、guest 默认 DHCP 租约 `10.0.2.15`；HiSH 为与 QEMU 对齐显式绑定 `0.0.0.0`。宿主端口被占用或低于 1024 时该条映射不生效，网络本身仍会启动。
- **guest**：主机名 `hish`，登录 shell 从 `/root` 启动；启动前清屏并显示 uptime 与 `/etc/motd`，与 QEMU 引擎一致。Alpine 镜像的 OpenRC 已安装但开机不启动，`rc-start` 启动，和 QEMU 相同；`/etc/apk/repositories` 指向阿里云镜像。Debian 镜像使用 bash 和 apt，源指向阿里云；slim 基底不带 init 系统，busybox 提供 DHCP 客户端、hostname 和关机 applet。
- **时区**：启动参数以两种形式携带设备时区，内核把未识别的 `key=value` 参数交给 init 的环境变量，登录 shell 继承，guest 显示设备本地时间；已物化的旧磁盘同样生效，不依赖镜像更新。`TZ=<POSIX 偏移>`（如 `UTC-8` 表示东八区）由 libc 直接解析、不查 zoneinfo，任何镜像都生效；`hish_tz=<IANA 名>`（如 `Asia/Shanghai`）是提示，guest 的 `/init` 在 `/usr/share/zoneinfo` 能解析该名字时改用它，显示真实时区缩写并处理夏令时，解析不了则保留 `TZ=`。两种种子盘内置 UTC+8 默认（`/etc/localtime`，Alpine 另有 musl 的 `/etc/TZ`，tzdata 已离线安装），启动参数缺席时兜底。启动请求侧只接受 IANA 风格的名字和固定形状的 POSIX 偏移，非法值在 napi 侧丢弃并记日志，不阻塞启动。
- **Docker**：内核默认启用 overlayfs、cgroup2 的 devices/freezer 控制器、bridge/veth、nf_tables 与 legacy iptables NAT（Alpine 的 `iptables` 走 nft 后端）。Docker 本身不在种子盘内：`apk add docker` 后先 `rc-start`，再 `rc-service docker start`；docker 的 OpenRC 服务依赖 `cgroups`，由它挂载 `/sys/fs/cgroup`。内置盘 128 GiB，按实际写入增长，镜像空间不再受 1 GiB 限制。Docker Hub 在受限网络下不可达，需要配置 registry mirror，或 `docker load` / `docker import` 本地镜像。容器与 guest 共用 UML 内核，不能作为不可信负载的隔离边界。
- **内存**：按 1 MiB 粒度传入，uml-ohos 按请求大小推导 `DeviceNativeKernelGeometry`。HiSH 的 User mode 引擎内存上限是 9215 MiB（48–62 GiB 窗口，扣除 4 GiB 辅助上限和 1 GiB+44 KiB 固定保留）；16 GiB 放不下。创建页复用 QEMU 的宿主档位，因此 User mode 列表最多到 8 GiB。
- **磁盘**：首次启动把 extent 容器物化成 128 GiB 稀疏盘，GPT 和 ext4 在构建时已按 128 GiB 建好，Alpine 实际写入约 18 MB、Debian 约 95 MB，之后复用。每台模拟器按所选内置镜像使用 `hish-alpine-<id>.img` 或 `hish-debian-<id>.img`。内核启动参数带 `rootflags=noinit_itable`，ext4 只在实际分配 inode 的 block group 初始化 inode table；否则 `ext4lazyinit` 会在首启后台写约 2 GiB。

## User mode Linux 镜像规范

`engine=uml` 的自定义镜像为 raw 磁盘：GPT、唯一 Linux 分区（起始 LBA 2048）、ext4，aarch64 用户空间。内核以 `/dev/ubda1` 为根直接启动，执行镜像内的 `/init`；不经过 initramfs。

`/init` 负责挂载 devtmpfs、proc、sys、`/dev/pts`、HostFS 槽位 0/1，读取 `hish_shared_ro=1`，在 `/dev/hvc0` 输出 `[HiSH] Guest ready`，然后启动登录 shell 或 `exec /sbin/init`。`/tmp` 位于根文件系统，启动时清空；tmpfs 默认上限是内存的一半，512 MiB 内存的 guest 只有约 245 MiB，解压大包会报 `No space left on device`。使用 systemd 的发行版可参考 `guest/init-systemd`；Alpine 种子盘使用 `guest/alpine-init`，Debian 种子盘使用 `guest/debian-init`。

多控制台是可选契约。启动参数带 `hish_tabs=N` 时，`/init` 为 `/dev/tty1`..`/dev/ttyN` 各起一个 supervisor；设备节点由宿主经 mconsole `config conN=fd:...` 动态注册，supervisor 在节点出现后启动登录 shell，节点消失后等待下一次注册。`/init` 在 `[HiSH] Guest ready` 之后输出 `[HiSH] Tabs N`，宿主只有看到这个标记才启用多标签；没有标记的旧镜像和自定义镜像退回单标签。宿主的这个参数和标记是可选能力，旧 `/init` 忽略它。

时区不需要特殊处理：启动参数携带 `TZ=<POSIX 偏移>`，内核把它交给 init 的环境变量，登录 shell 自动继承，任何镜像都显示设备本地时间；启动参数另带 `hish_tz=<IANA 名>` 提示，`/init` 在 `/usr/share/zoneinfo` 能解析该名字时 `export TZ=<IANA 名>` 覆盖（参考两个内置 init 的实现），获得真实缩写和夏令时规则。镜像再内置一个默认时区（glibc 写 `/etc/localtime`，musl 发行版另写 `/etc/TZ`，需要安装 tzdata），启动参数缺席时兜底。

镜像只接受未压缩的 `.img`。应用内的镜像管理会校验 GPT/ext4 布局；入口是否存在由 guest 启动日志报告。用户指南“镜像制作”页面以 Alpine minirootfs 为例给出完整制作步骤。

## 已知限制

- UML 引擎支持 1–16 个 vCPU，无 GUI；端口映射两个引擎都支持，UML 限 16 条、仅 IPv4。内核和两个 worker 都已启用 SMP，JIT 按会话 CPU 数分配执行器。
- tablet/2in1 的 A64 JIT worker 不执行 AArch32 guest 代码；User mode Linux 镜像要求 aarch64 用户空间。运行 32 位 ARM 程序时 JIT 会话会结束，phone 的 gadget worker 不在此限制内。
- x86_64 abi 不含 worker，`isUmlAvailable()` 在模拟器上返回 false。
