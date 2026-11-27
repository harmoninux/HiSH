import { cpuOptions, getCpuCount, getMemSize, memOptions } from "../lib/systemProfile"
import napi from 'libhish_main.so'
import { defaultEmulator, defaultRootfs, Emulator, RootFilesystem } from "../model/Emulator"
import { PortMappingEdit, PortMappingItem } from "./PortMappingEdit"
import ReactiveGrid from "./ReactiveGrid"
import { BlockTitle, SettingBlockStyle, SettingItem } from "./SettingsBase"
import { util } from "@kit.ArkTS"
import appOption, { savePreference } from "../model/appOption"
import { LoadingDialog, PromptAction } from "@kit.ArkUI"
import copyFile from "../lib/copyFile"
import { BackButton } from "./BackButton"

@Component
export default struct EditEmulatorContent {
  @Require emulator: Emulator
  @Require onFinished: (item: Emulator) => void
  blockStyle: SettingBlockStyle = new SettingBlockStyle()
  @State cpuOptions: SelectOption[] = []
  @State memOptions: SelectOption[] = []
  @State engineOptions: SelectOption[] = []
  @State isCreate: boolean = true
  @State rootFilesystemOptions: SelectOption[] = []
  @State selectedRootfs: string = defaultRootfs.name
  @Watch('onPortMappingChanged') @State portMappingItems: PortMappingItem[] = []
  @StorageLink(appOption.emulators) emulators: Emulator[] = []
  @Prop specifiedBreak?: string = undefined
  @Prop titleBar: boolean = true
  @Prop editing: boolean = true
  filesDir: string = this.getUIContext().getHostContext()!!.getApplicationContext().filesDir
  private promptAction: PromptAction = this.getUIContext().getPromptAction();

  aboutToAppear(): void {

    const cpuCount = getCpuCount()
    this.cpuOptions = cpuOptions.filter(c => c <= cpuCount).map(c => ({ value: c.toString() } as SelectOption))

    this.engineOptions = (napi.isUmlAvailable() ? ['qemu', 'uml'] : ['qemu'])
      .map(value => ({ value } as SelectOption))
    this.refreshMemOptions()

    this.portMappingItems =

    this.portMappingItems =
      this.emulator.portMapping.map(it => ({ id: util.generateRandomUUID(), model: it } as PortMappingItem))

    const rootfs = AppStorage.get(appOption.rootFilesystems) as RootFilesystem[]
    this.rootFilesystemOptions = rootfs.map(it => ({ value: it.name } as SelectOption))

    const emulators = AppStorage.get(appOption.emulators) as Emulator[]
    this.isCreate = emulators.findIndex(it => it.id === this.emulator.id) < 0
  }

  // UML 引擎 B1 只有实测过的 2 GiB 内内存窗口档位（设计文档裁决 3）
  private refreshMemOptions(): void {
    if (this.emulator.engine === 'uml') {
      this.memOptions = [512, 1024, 2048].map(c => ({ value: c.toString() } as SelectOption))
      if (this.emulator.memory > 2048) {
        this.emulator.memory = 2048
      }
      return
    }
    const memSize = getMemSize()
    this.memOptions = memOptions.filter(c => c < memSize).map(c => ({ value: c.toString() } as SelectOption))
  }

  @Builder
  private engineSetting() {
    Select(this.engineOptions)
      .width(100)
      .value(this.emulator.engine === 'uml' ? 'uml' : 'qemu')
      .onSelect((_i, value) => {
        this.emulator.engine = value
        this.refreshMemOptions()
      })
  }

  @Builder
  private cpuSetting() {
    Select(this.cpuOptions)
      .width(100)
      .value(this.emulator.cpu.toString())
      .onSelect((_i, value) => {
        this.emulator.cpu = parseInt(value)
      })
  }

  @Builder
  private rootFilesystemSetting() {
    Select(this.rootFilesystemOptions)
      .width(150)
      .value(this.selectedRootfs)
      .onSelect((_i, value) => {
        this.selectedRootfs = value
      })
  }

  @Builder
  private memorySetting() {
    Select(this.memOptions)
      .width(100)
      .value(this.emulator.memory.toString())
      .onSelect((_i, value) => {
        this.emulator.memory = parseInt(value)
      })
  }

  @Builder
  private initSetting() {
    TextInput({ text: this.emulator.init })
      .width(120)
      .onChange((value) => this.emulator.init = value.trim())
  }

  @Builder
  private vdaSetting() {
    TextInput({ text: this.emulator.rootVda })
      .width(120)
      .onChange((value) => this.emulator.rootVda = value.trim())
  }

  @Builder
  buildEmulatorEdit() {
    Column() {
      Column() {
        Text($r('app.string.emulator_name'))
          .fontSize($r('sys.float.Body_L'))
          .fontColor($r('sys.color.font_primary'))
          .margin({ bottom: 10 })
        TextInput({ placeholder: $r('app.string.emulator_name_placeholder'), text: this.emulator.name })
          .maxLength(64)
          .onChange((value) => {
            this.emulator.name = value.trim()
          })
      }
      .alignItems(HorizontalAlign.Start)
      .padding(10)
      .attributeModifier(this.blockStyle)

      BlockTitle({ content: $r("app.string.setting_block_system") })
      Column() {
        SettingItem({
          title: $r('app.string.setting_engine'),
          subTitle: $r('app.string.setting_engine_desc'),
          content: () => {
            this.engineSetting()
          }
        })

        SettingItem({
          title: $r('app.string.setting_cpu'),
          subTitle: $r('app.string.setting_cpu_desc'),
          content: () => {
            this.cpuSetting()
          }
        })

        SettingItem({
          title: $r('app.string.setting_mem_size'),
          subTitle: $r('app.string.setting_mem_size_desc'),
          content: () => {
            this.memorySetting()
          }
        })
      }
      .attributeModifier(this.blockStyle)

      if (this.isCreate && this.emulator.engine !== 'uml') {
        // UML 引擎使用内置 Alpine 种子盘，不走 qcow2 rootfs 池（设计文档「根文件系统与迁移」）
        BlockTitle({ content: $r('app.string.setting_block_image') })
        Column() {
          SettingItem({
            title: $r('app.string.setting_block_image'),
            subTitle: $r('app.string.setting_image_desc'),
            content: () => {
              this.rootFilesystemSetting()
            }
          })
        }
        .attributeModifier(this.blockStyle)
      }

      BlockTitle({ content: $r("app.string.setting_networking") })
      Column() {
        Column() {
          SettingItem({
            title: $r('app.string.setting_port_mapping'),
            subTitle: this.emulator.engine === 'uml'
              ? $r('app.string.setting_port_mapping_uml_desc')
              : $r('app.string.setting_port_mapping_desc')
          })
          PortMappingEdit({
            items: this.portMappingItems,
            onChanged: (value) => this.portMappingItems = value
          })
            .borderRadius(15)
            .margin({ left: 10, right: 10, bottom: 10 })
            .backgroundColor($r('app.color.setting_block_background_2'))
        }
        .flexGrow(1)
        .alignItems(HorizontalAlign.Start)
      }
      .attributeModifier(this.blockStyle)

      BlockTitle({ content: $r("app.string.setting_shared_folder") })
      Column() {
        SettingItem({
          title: $r('app.string.setting_shared_readonly'),
          subTitle: $r('app.string.setting_shared_readonly_desc'),
          content: () => {
            this.sharedFolderReadonly()
          }
        })
      }
      .attributeModifier(this.blockStyle)

      BlockTitle({ content: $r('app.string.setting_advanced') })
      Column() {
        SettingItem({
          title: $r('app.string.setting_init_script'),
          subTitle: $r('app.string.setting_init_desc'),
          content: () => {
            this.initSetting()
          }
        })
        SettingItem({
          title: $r('app.string.setting_root_device'),
          subTitle: $r('app.string.setting_root_desc'),
          content: () => {
            this.vdaSetting()
          }
        })
      }
      .attributeModifier(this.blockStyle)
    }
    .enabled(this.editing)
    .width('100%')
  }

  @Builder
  private sharedFolderReadonly() {
    Checkbox()
      .select(this.emulator.sharedFolderReadonly)
      .onChange((value: boolean) => {
        this.emulator.sharedFolderReadonly = value
      })
  }

  build() {
    Column() {
      if (this.titleBar) {
        Row() {
          BackButton()
            .padding({ left: 15 })

          Text(this.editing ? $r('app.string.edit_emulator_title') : this.emulator.name)
            .fontSize(18)

          Blank().layoutWeight(1)

          if (this.editing) {
            Button($r('app.string.btn_finish'), { buttonStyle: ButtonStyleMode.TEXTUAL })
              .onClick(() => this.onEditFinished())
          }
        }
        .height(56)
      }

      Scroll() {
        ReactiveGrid({
          contentBuilder: () => {
            this.buildEmulatorEdit()
          },
          specifiedBreak: this.specifiedBreak
        })
      }
      .scrollable(ScrollDirection.Vertical)
      .scrollBar(BarState.Auto)
      .scrollBarWidth(1)
      .layoutWeight(1)
      .align(Alignment.Top)

      if (!this.titleBar && this.editing) {
        Button($r('app.string.btn_finish'))
          .width('100%')
          .onClick(() => this.onEditFinished())
      }
    }
  }

  onPortMappingChanged() {
    this.emulator.portMapping = this.portMappingItems.map(it => it.model)
  }

  private validate(): string | undefined {

    const emulators = AppStorage.get(appOption.emulators) as Emulator[]

    if (this.emulator.name.length === 0) {
      return this.getResourceString('err_input_name')
    }

    const nameUsed = emulators
      .findIndex(it => it.id !== this.emulator.id && it.name === this.emulator.name) >= 0
    if (nameUsed) {
      return this.getResourceString('err_name_duplicate')
    }

    const mappingError = this.portMappingError()
    if (mappingError) {
      return mappingError
    }

    if (this.emulator.init.length === 0) {
      return this.getResourceString('err_need_init')
    }

    return undefined
  }

  private async onEditFinished() {
    const error = this.validate()
    if (!error) {

      const progress = new CustomDialogController({
        builder: LoadingDialog({
          content: $r('app.string.edit_emulator_saving'),
        }),
        autoCancel: false
      })

      try {
        progress.open()
        if (this.isCreate) {
          const roots = AppStorage.get(appOption.rootFilesystems) as RootFilesystem[]
          const vmBaseDir = AppStorage.get(appOption.vmBaseDir) as string
          const selected = roots.find(it => it.name === this.selectedRootfs)!!
          const source = selected.path
          const target = vmBaseDir + '/' + this.emulator.id + selected.path.substring(selected.path.lastIndexOf('.'))
          await copyFile(source, target)
          this.emulator.rootFilesystem = target
        }

        await this.saveEmulators()

        this.onFinished(this.emulator)
      } finally {
        progress.close()
      }
    } else {
      this.promptAction.showToast({
        message: error,
        duration: 3000
      })
    }
  }

  private async saveEmulators() {
    const i = this.emulators.findIndex(it => it.id === this.emulator.id)
    if (i >= 0) {
      //  update
      this.emulators[i] = this.emulator
    } else {
      this.emulators.push(this.emulator)
    }
    await savePreference(appOption.emulators, this.emulators, this.getUIContext())
  }

  private portMappingError(): string | undefined {
    let mappings = this.portMappingItems.map(it => it.model)
    let i = mappings
      .findIndex(it => {
        return !(it.guest && it.host)
      })
    if (i >= 0) {
      const temp = this.getResourceString('setting_incomplete_port_mapping')
      return util.format(temp, (i + 1))
    }

    i = mappings
      .findIndex(it => {
        return (it.host || 0) <= 0
      })
    if (i >= 0) {
      const temp = this.getResourceString('setting_port_should_larger')
      return util.format(temp, (i + 1))
    }

    const guestPorts = new Set(mappings.map(it => it.guest))
    const hostPorts = new Set(mappings.map(it => it.host))
    if (guestPorts.size < mappings.length || hostPorts.size < mappings.length) {
      return this.getResourceString('setting_duplicated_port')
    }

    return undefined
  }

  private getResourceString(name: string): string | undefined {
    return this.getUIContext()
      .getHostContext()?.resourceManager.getStringByNameSync(name);
  }
}
