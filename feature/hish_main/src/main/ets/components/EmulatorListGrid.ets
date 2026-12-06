import { fileIo as fs } from '@kit.CoreFileKit'
import {
  Emulator,
  RootFilesystem,
  normalizeBuiltinImage,
  builtinImageDiskName
} from '../model/Emulator';
import { RepeatGrid } from './RepeatGrid';
import { util } from '@kit.ArkTS';
import appOption, { savePreference } from '../model/appOption';
import { CustomContentDialog, LoadingDialog } from '@kit.ArkUI';
import copyFile from '../lib/copyFile';
import napi from 'libhish_main.so';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Want, bundleManager } from '@kit.AbilityKit';
import EmulatorItem from './EmulatorItem';
import ImageManagementContent from './ImageManagementContent';
import deviceInfo from '@ohos.deviceInfo';
import preference from '@ohos.data.preferences';
import stringToArrayBuffer from '../lib/stringToArrayBuffer';

const DOMAIN = 0x0000;

@Component
export default struct EmulatorListGrid {
  @State selectedId?: string = undefined
  @State tempEmulatorName: string = ''
  @State tempRootfsName: string = ''
  @Watch('onEmulatorsChange') @StorageLink(appOption.emulators) emulators: Emulator[] = []
  @StorageLink(appOption.rootFilesystems) rootFilesystems: RootFilesystem[] = []
  @State displayEmulators: Emulator[] = []
  @StorageLink(appOption.defaultStartEmulator) defaultStart?: string = undefined
  @StorageProp(appOption.currentRunningEmulator) currentRunning?: string = undefined
  @StorageProp(appOption.bundleInfo) bundleInfo?: bundleManager.BundleInfo = undefined
  @Require onEditEmulator: (item: Emulator, edit: boolean) => void
  @Prop specifiedBreak?: string = undefined
  emulatorNameController = new CustomDialogController({
    builder: CustomContentDialog({
      primaryTitle: $r('app.string.dialog_copy'),
      secondaryTitle: $r('app.string.dialog_copy_subtitle'),
      contentBuilder: () => {
        this.buildInputEmulatorName()
      }
    })
  })
  rootfsNameController = new CustomDialogController({
    builder: CustomContentDialog({
      primaryTitle: $r('app.string.dialog_export_rootfs'),
      secondaryTitle: $r('app.string.dialog_export_subtitle'),
      contentBuilder: () => {
        this.buildInputRootfsName()
      }
    })
  })
  copyProgress: CustomDialogController = new CustomDialogController({
    builder: LoadingDialog({
      content: $r('app.string.progress_copying'),
    }),
    autoCancel: false
  })
  exportProgress: CustomDialogController = new CustomDialogController({
    builder: LoadingDialog({
      content: $r('app.string.progress_exporting'),
    }),
    autoCancel: false
  })
  imageManagementController: CustomDialogController | null = null
  @State selectedEmulatorForImage: Emulator | null = null
  filesDir = this.getUIContext().getHostContext()!!.getApplicationContext().filesDir
  promptAction = this.getUIContext().getPromptAction()

  aboutToAppear(): void {
    this.onEmulatorsChange()
  }

  @Builder
  buildInputEmulatorName() {
    Column() {
      TextInput({
        text: this.tempEmulatorName,
        placeholder: $r('app.string.placeholder_emulator_name')
      })
        .onChange((value) => {
          this.tempEmulatorName = value;
        })
      Button($r('app.string.btn_done'))
        .margin({ top: 10 })
        .width('100%')
        .enabled(this.validateEmulatorName())
        .onClick(async () => {
          this.emulatorNameController.close()
          await this.copyEmulatorItem()
        })
    }
  }

  @Builder
  buildInputRootfsName() {
    Column() {
      TextInput({
        text: this.tempRootfsName,
        placeholder: $r('app.string.placeholder_export_name')
      })
        .onChange((value) => {
          this.tempRootfsName = value;
        })
      Button($r('app.string.btn_done'))
        .margin({ top: 10 })
        .width('100%')
        .enabled(this.validateRootfsName())
        .onClick(async () => {
          this.rootfsNameController.close()
          await this.exportToRootfs()
        })
    }
  }

  async exportToRootfs() {
    const src = this.emulators.find(it => it.id === this.selectedId)!!

    const id = util.generateRandomUUID()

    const base = AppStorage.get(appOption.rootfsBaseDir) as string;
    const isUml = src.engine === 'uml'
    let source = src.rootFilesystem
    if (isUml && source.length === 0) {
      source = this.builtinDiskPath(src)
      if (!fs.accessSync(source, fs.AccessModeType.EXIST)) {
        this.promptAction.showToast({
          message: $r('app.string.msg_native_builtin_disk_missing'),
          duration: 3000
        })
        return
      }
    }
    const target = base + '/' + id + (isUml ? '.img' : src.rootFilesystem.substring(src.rootFilesystem.lastIndexOf('.')))

    this.exportProgress.open()
    try {
      await copyFile(source, target)

      const rootfs: RootFilesystem = {
        id,
        name: this.tempRootfsName.trim(),
        path: target,
        format: isUml ? 'raw' : 'qcow2'
      }
      this.rootFilesystems.push(rootfs)

      await savePreference(appOption.rootFilesystems, this.rootFilesystems, this.getUIContext())
    } finally {
      this.exportProgress.close()
    }
    this.promptAction.showToast({
      message: $r('app.string.msg_export_complete'),
      duration: 3000
    })
  }

  private builtinDiskPath(item: Emulator): string {
    return this.filesDir + '/vm/uml/' + builtinImageDiskName(normalizeBuiltinImage(item.builtinImage), item.id)
  }

  validateRootfsName(): boolean {
    const name = this.tempRootfsName.trim();
    if (name.length <= 0) {
      return false
    }
    const used = this.rootFilesystems.findIndex(it => it.name === name) >= 0
    if (used) {
      return false
    }
    return true
  }

  validateEmulatorName(): boolean {
    const name = this.tempEmulatorName.trim();
    if (name.length <= 0) {
      return false
    }
    const used = this.emulators.findIndex(it => it.name === name) >= 0
    if (used) {
      return false
    }
    return true
  }

  @Builder
  buildEmulatorListItem(emulator: Emulator) {
    EmulatorItem({
      emulator: emulator,
      isRunning: emulator.id === this.currentRunning,
      isDefault: emulator.id === this.defaultStart,
      onEdit: (item) => {
        this.onEditEmulator(item, true)
      },
      onDelete: (item) => {
        if (item.id === this.currentRunning) {
          this.promptAction.showToast({ message: $r('app.string.msg_cannot_delete_running') })
        } else if (item.id === this.defaultStart) {
          this.promptAction.showToast({ message: $r('app.string.msg_cannot_delete_default') })
        } else {
          this.askForDeleteEmulator(item);
        }
      },
      onCopy: (item) => {
        this.selectedId = item.id
        this.emulatorNameController.open()
      },
      onSetDefault: (item) => {
        this.onSetDefault(item);
      },
      onStart: (item) => {
        this.askForStartEmulator(item)
      },
      onShutdown: (item) => {
        this.gracefulShutdownAndWait()
      },
      onExport: async (item: Emulator): Promise<void> => {
        // QEMU 的 qcow2 镜像带快照时不允许直接导出；Native raw 镜像没有快照。
        if (item.engine !== 'uml') {
          try {
            const result: string = napi.getSnapshots(item.rootFilesystem)
            const response: Record<string, ESObject> = JSON.parse(result) as Record<string, ESObject>
            const snapshots: Array<ESObject> = response['snapshots'] as Array<ESObject>

            if (snapshots && snapshots.length > 0) {
              this.promptAction.showDialog({
                title: $r('app.string.dialog_cannot_export'),
                message: $r('app.string.msg_export_has_snapshots'),
                buttons: [
                  { text: $r('app.string.btn_got_it'), color: '#007DFF' }
                ]
              })
              return
            }
          } catch (e) {
            hilog.error(0x0000, 'EmulatorListGrid', '检查快照失败: %{public}s', JSON.stringify(e))
            // 检查失败时仍允许导出，但给出警告
          }
        }

        this.selectedId = item.id
        this.rootfsNameController.open()
      },
      onImageManage: (item) => {
        this.openImageManageDialog(item)
      }
    }).onClick(() => {
      this.onEditEmulator(emulator, false)
    })
  }

  askForStartEmulator(item: Emulator) {
    this.getUIContext().showAlertDialog({
      title: item.name,
      message: '将重启HiSH并启动“' + item.name + "”，建议保存好当前模拟器中的数据再操作。是否现在启动？",
      autoCancel: true,
      alignment: DialogAlignment.Center,
      buttons: [
        {
          value: $r('app.string.setting_generic_cancel'),
          action: () => {
          }
        },
        {
          enabled: true,
          style: DialogButtonStyle.HIGHLIGHT,
          backgroundColor: $r('sys.color.warning'),
          value: $r('app.string.btn_run'),
          action: async () => {
            this.startEmulator(item);
          }
        }
      ],
    });
  }

  async startEmulator(item: Emulator) {
    await savePreference(appOption.temporaryStartEmulator, item.id, this.getUIContext())
    await this.restartApp()
  }

  private async restartApp() {
    let applicationContext = this.getUIContext().getHostContext()!!.getApplicationContext();
    let want: Want = {
      bundleName: this.bundleInfo?.name,
      abilityName: 'EntryAbility'
    };
    applicationContext.restartApp(want);
  }

  async gracefulShutdownAndWait() :Promise<void> {
    return new Promise((resolve)=> {
      napi.onShutdown(() => {
        AppStorage.set(appOption.currentRunningEmulator, undefined)
        resolve()
      })
      const cmd = '\x1apoweroff\n'
      napi.sendInput(stringToArrayBuffer(cmd))
    })
  }

  private askForDeleteEmulator(item: Emulator) {
    this.getUIContext().showAlertDialog({
      title: $r('app.string.dialog_confirm_delete'),
      message: $r('app.string.msg_delete_emulator_confirm'),
      autoCancel: true,
      alignment: DialogAlignment.Center,
      buttons: [
        {
          value: $r('app.string.setting_generic_cancel'),
          action: () => {
          }
        },
        {
          enabled: true,
          style: DialogButtonStyle.HIGHLIGHT,
          backgroundColor: $r('sys.color.warning'),
          value: $r('app.string.confirm_remove'),
          action: async () => {
            this.deleteEmulatorItem(item);
          }
        }
      ],
    });
  }

  private async onSetDefault(item: Emulator) {
    this.defaultStart = item.id;
    await savePreference(appOption.defaultStartEmulator, this.defaultStart, this.getUIContext())
  }

  async deleteEmulatorItem(item: Emulator) {

    const i = this.emulators.findIndex(it => it.id === item.id)

    const rootfs = item.rootFilesystem.length > 0
      ? item.rootFilesystem
      : (item.engine === 'uml' ? this.builtinDiskPath(item) : '')
    if (rootfs.length > 0) {
      try {
        fs.unlinkSync(rootfs)
      } catch (e) {
        hilog.info(1, "EmulatorManagement", "failed to delete %{public}s", rootfs)
      }
      try {
        fs.unlinkSync(rootfs + '.lock')
      } catch (e) {
        // 锁文件不存在时忽略
      }
    }

    this.emulators.splice(i, 1)
    await savePreference(appOption.emulators, this.emulators, this.getUIContext())
  }

  async copyEmulatorItem() {

    const src = this.emulators.find(it => it.id === this.selectedId)!!

    const id = util.generateRandomUUID()

    const base = AppStorage.get(appOption.vmBaseDir) as string;
    let source = src.rootFilesystem
    let target = ''
    if (src.engine === 'uml' && source.length === 0) {
      // 内置盘已经展开时复制一份，保持“复制模拟器就是克隆磁盘”的语义；
      // 尚未展开时留空，新模拟器首次启动会生成自己的内置盘。
      const builtin = this.builtinDiskPath(src)
      if (fs.accessSync(builtin, fs.AccessModeType.EXIST)) {
        source = builtin
        target = base + '/' + id + '.img'
      }
    } else if (source.length > 0) {
      target = base + '/' + id + (src.engine === 'uml'
        ? '.img'
        : source.substring(source.lastIndexOf('.')))
    }

    this.copyProgress.open()
    try {
      if (source.length > 0 && target.length > 0) {
        await copyFile(source, target)
      }

      const emulator: Emulator = {
        id,
        name: this.tempEmulatorName.trim(),
        cpu: src.cpu,
        memory: src.memory,
        init: src.init,
        portMapping: src.portMapping,
        rootVda: src.rootVda,
        rootFilesystem: target,
        sharedFolderReadonly: src.sharedFolderReadonly,
        engine: src.engine
      }
      if (src.builtinImage) {
        emulator.builtinImage = src.builtinImage
      }
      this.emulators.push(emulator)

      await savePreference(appOption.emulators, this.emulators, this.getUIContext())
    } finally {
      this.copyProgress.close()
    }
  }

  build() {
    Scroll() {
      RepeatGrid({
        items: this.displayEmulators as object[],
        contentBuilder: (item: object, index: number) => {
          this.buildEmulatorListItem(item as Emulator)
        },
        getKey: (item: object, index: number) => (item as Emulator).id,
        specifiedBreak: this.specifiedBreak
      })
    }
    .scrollable(ScrollDirection.Vertical)
    .scrollBar(BarState.Auto)
    .scrollBarWidth(1)
    .layoutWeight(1)
    .align(Alignment.Top)
  }

  openImageManageDialog(emulator: Emulator) {
    if (emulator.engine === 'uml') {
      this.promptAction.showToast({
        message: $r('app.string.msg_native_snapshot_unsupported'),
        duration: 3000
      })
      return
    }
    this.selectedEmulatorForImage = emulator
    this.imageManagementController = new CustomDialogController({
      builder: CustomContentDialog({
        primaryTitle: $r('app.string.dialog_image_management'),
        contentBuilder: () => {
          this.buildImageManagement()
        }
      })
    })
    this.imageManagementController.open()
  }

  @Builder
  buildImageManagement() {
    if (this.selectedEmulatorForImage) {
      ImageManagementContent({
        emulator: this.selectedEmulatorForImage,
        isVmRunning: this.selectedEmulatorForImage.id === this.currentRunning
      })
    }
  }

  onEmulatorsChange() {
    hilog.info(1, "EmulatorManagement", "onEmulatorsChange: %{public}s", JSON.stringify(this.emulators))
    this.displayEmulators.splice(0, this.displayEmulators.length)
    setTimeout(() => {
      this.emulators.forEach(it => this.displayEmulators.push(it))
    }, 20)
  }
}
