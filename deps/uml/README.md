# HiSH UML 引擎产物

HiSH 的 `engine=uml` 使用 [uml-ohos](https://atomgit.com/realhackeris/uml-ohos) 的 User Mode Linux。内核 ELF 和 uml-ohos 的通用 shell worker（GPL）随 HAP 发布；HiSH（MIT）在运行时通过版本化的启动接口加载 worker，不链接、不拷贝 uml-ohos 的代码。本目录是 HiSH 一侧的全部内容：构建链、内核清单、guest 资产、启动接口声明和验收。

## 目录

| 路径 | 内容 |
|---|---|
| `build.sh` | 一键构建：内核、worker、种子盘、initramfs、装配、验收 |
| `stage-artifacts.sh` | 校验产物、更新清单、生成合同头、装配进 HiSH |
| `check-artifacts.sh` | 验收：清单、主机检查、落位文件、HAP 构建与包内抽查 |
| `kernel/shell.tsv`、`kernel/shell.config` | HiSH 内核清单：arm64、system、network、hostfs，另开 Magic SysRq |
| `guest/alpine-init` | Alpine guest 的 PID 1 |
| `guest/build-seed-disk.sh`、`guest/alpine-arm64.sha256` | Alpine 种子盘 |
| `abi/uml_worker_abi.h` | HiSH 自有的启动接口声明（与 uml-ohos 头文件逐字段比对） |
| `abi/uml_worker_contract.h` | 生成：所装配 worker 的两个合同摘要 |
| `launch-contract/` | 用 uml-ohos 自己的函数计算启动合同摘要的微型 CMake 工程 |
| `tests/` | guest init 的主机检查 |
| `artifacts.sha256` | 产物清单，记录 uml-ohos 提交 |

装配落位：

| 产物 | 位置 |
|---|---|
| 内核 `vmlinux` | `feature/hish_main/libs/arm64-v8a/libuml_kernel_image.so`，必须与 worker 同目录，worker 按自身路径找内核 |
| `libuml_shell_worker.so` | `feature/hish_main/libs/arm64-v8a/` |
| initramfs、种子盘 | `feature/hish_main/src/main/resources/rawfile/vm/uml/`，首启由 EntryAbility 抽取到应用数据目录 |

## 前置

- Linux 构建机，以 root 运行（种子盘需要设置属主；init 检查需要降权到普通用户）。
- HarmonyOS Command Line Tools：`export TOOL_HOME=…`，与 `deps/Makefile` 的约定相同，脚本不内置任何本机路径。
- 工具：`git python3 cmake curl sha256sum ar tar gzip sfdisk mkfs.ext4 e2fsck cc c++ flex bison make qemu-aarch64`（最后一项来自 `qemu-user` 包，供 init 检查使用）。
- uml-ohos checkout，默认 `<仓库>/.temp/uml-ohos`，可用 `UML_OHOS_WS` 指定。需要提供通用 worker 入口 `UmlWorkerRun` 和共享 overlay 中 HostFS 目录槽位的版本。
- 首次运行需要联网：克隆 Kernarium、重放 Linux 源码、下载 Alpine minirootfs 与 Debian 的 busybox-static。默认使用上游地址；受限网络下用环境变量指向镜像：

```sh
export KERNARIUM_URL=https://gh-proxy.com/https://github.com/imxieyi/Kernarium
export ALPINE_URL=https://mirrors.tuna.tsinghua.edu.cn/alpine/v3.24/releases/aarch64/alpine-minirootfs-3.24.4-aarch64.tar.gz
export BUSYBOX_URL=https://mirrors.tuna.tsinghua.edu.cn/debian/pool/main/b/busybox/busybox-static_1.37.0-6+b9_arm64.deb
```

Linux 源码重放由 uml-ohos 的 `prepare-source.sh` 完成，首次会拉取内核历史。可以从 linux-stable 镜像预置 `<UML_OHOS_WS>/.build/kernel/mainline-6.18/cache`，之后重放走 `--no-fetch`。

## 构建

```sh
export TOOL_HOME=/path/to/commandline/tools
bash deps/uml/build.sh                  # 构建并验收，含 HAP 构建
bash deps/uml/build.sh --clean          # 删除产物后从零重建（毁灭性重建演练）
bash deps/uml/build.sh --no-hap         # 跳过 HAP 构建
bash deps/uml/check-artifacts.sh        # 只验收
```

`build.sh` 每个阶段打印名称，任一阶段失败即停止。前置项（Kernarium、运行时快照、网络依赖、下载输入）只生成一次并复用，`--clean` 只删除产物：`<UML_OHOS_WS>/.build/hish/` 下的 `kernel/`、`worker/`、`disk/`、`assets/`。

验收通过的判据：

1. `artifacts.sha256` 与 uml-ohos 构建输出一致。
2. worker 导出 `UmlWorkerRun`，内嵌的启动合同摘要等于用 uml-ohos 头文件计算的值，内核导入摘要等于 `vmlinux.contract` 的值，渲染器标记为 `none`。
3. `feature/hish_main/src/main/cpp/tests/check.sh`：控制台输入过滤、mconsole 客户端、关机阶梯、启动请求、启动接口布局。
4. `tests/check-alpine-init.sh`：用 Alpine 自带的 arm64 busybox 在 qemu 下运行 init，覆盖 poweroff/halt/reboot 请求、`exit`、共享文件夹的读写与只读挂载。
5. HAP 构建成功，包内的两个原生库等于装配文件经 `llvm-strip --strip-all` 的结果（hvigor 打包时会 strip），两个 rawfile 与装配文件逐字节一致。

`build.sh` 每次构建后重写 `artifacts.sha256`。同一 uml-ohos 提交下两次从零构建，worker、种子盘、initramfs 逐字节一致，内核 `vmlinux` 的哈希不同，所以重新构建后要重新装配清单，不能只跑校验。

## 对接方式

- **启动**：`napi_uml.cpp` 用 `dlopen` 打开 `libuml_shell_worker.so`，核对两个合同摘要后调用 `UmlWorkerRun(UmlLaunchRequest*)`。`deps/uml/abi/uml_worker_abi.h` 是 HiSH 自己的声明，`tests/check_uml_abi_layout.cpp` 在构建机上把它与 uml-ohos 的头文件逐字段比对。
- **控制台**：终端连 serial unix socket，中继线程接到内核控制台的 socketpair，`hvc0` 为 guest 控制台。行首的 `\x1a` 是 HiSH 的关机命令，在中继侧拦截，不进入 guest。
- **停止**：关机阶梯依次经内核管理控制台发 `sync`、`poweroff`、`sysrq i`，每级等待 guest 结束；都不生效时断开控制台描述符结束内核。
- **共享文件夹**：HostFS 槽位 0 挂到 `/mnt/shared`，槽位 1（2in1 的用户共享目录）挂到 `/mnt/usershare`。只读通过内核启动参数 `hish_shared_ro=1` 告诉 guest，由 guest 以 `ro` 挂载。
- **内存**：{512, 1024, 2048} MiB 三档。
- **磁盘**：种子盘首次展开为 1 GiB 稀疏镜像，之后复用。

## 待真机验证

构建机无法覆盖的部分：

- 关机阶梯两级 guest 侧路径：`poweroff` 触发的 `/sbin/poweroff` usermodehelper 在嵌入式执行器上能否执行；`sysrq i` 是否生效。
- HostFS 槽位在 OHOS 应用沙箱内的目录 fd 行为，以及只读挂载。
- gadget 执行器、控制台、网络与终端 resize 的实际表现。

## 已知限制

- portMapping 仅 QEMU 引擎支持；UML 引擎单 vCPU、无 GUI。
- x86_64 abi 不含 worker，`isUmlAvailable()` 在模拟器上返回 false。
