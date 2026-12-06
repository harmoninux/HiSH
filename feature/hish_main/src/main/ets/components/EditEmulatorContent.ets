import { cpuOptions, getCpuCount, getMemSize, memOptions } from "../lib/systemProfile"
import napi from 'libhish_main.so'
import {
  BuiltinImage,
  defaultRootfs,
  Emulator,
  ImageFormat,
  normalizeBuiltinImage,
  RootFilesystem,
  UML_BUILTIN_IMAGE_ID,
  UML_DEBIAN_BUILTIN_IMAGE_ID
} from "../model/Emulator"
import { PortMappingEdit, PortMappingItem } from "./PortMappingEdit"
import ReactiveGrid from "./ReactiveGrid"
import { BlockTitle, SettingBlockStyle, SettingItem } from "./SettingsBase"
import { util } from "@kit.ArkTS"
import appOption, { savePreference } from "../model/appOption"
import { LoadingDialog, PromptAction } from "@kit.ArkUI"
import copyFile from "../lib/copyFile"
import { BackButton } from "./BackButton"

interface ImageChoice {
  id: string
  name: string
  path: string
  format: ImageFormat
  builtin: boolean
  builtinImage?: BuiltinImage
}

interface UmlCapabilitiesInfo {
  available: boolean
  maxCpu: number
  maxMemoryMiB: number
}

function defaultUmlCapabilities(): UmlCapabilitiesInfo {
  return { available: false, maxCpu: 1, maxMemoryMiB: 0 }
}

@Component
export default struct EditEmulatorContent {
  @Require emulator: Emulator
  @Require onFinished: (item: Emulator) => void
  blockStyle: SettingBlockStyle = new SettingBlockStyle()
  @State cpuOptions: SelectOption[] = []
  @State memOptions: SelectOption[] = []
  @State isCreate: boolean = true
  @State imageOptions: SelectOption[] = []
  @State imageChoices: ImageChoice[] = []
  @State selectedImageId: string = ''
  @State selectedImageName: string = ''
  @State umlCapabilities: UmlCapabilitiesInfo = defaultUmlCapabilities()
  @Watch('onPortMappingChanged') @State portMappingItems: PortMappingItem[] = []
  @StorageLink(appOption.emulators) emulators: Emulator[] = []
  @Prop specifiedBreak?: string = undefined
  @Prop titleBar: boolean = true
  @Prop editing: boolean = true
  filesDir: string = this.getUIContext().getHostContext()!!.getApplicationContext().filesDir
  private promptAction: PromptAction = this.getUIContext().getPromptAction();

  aboutToAppear(): void {
    const cpuCount = getCpuCount()
    this.umlCapabilities = this.emulator.engine === 'uml'
      ? napi.getUmlCapabilities() as UmlCapabilitiesInfo
      : defaultUmlCapabilities()
    const maxCpu = this.emulator.engine === 'uml'
      ? Math.min(cpuCount, Math.max(1, this.umlCapabilities.maxCpu))
      : cpuCount
    this.cpuOptions = cpuOptions.filter(c => c <= maxCpu).map(c => ({ value: c.toString() } as SelectOption))
    if (this.cpuOptions.length === 0) {
      this.cpuOptions = [{ value: '1' } as SelectOption]
    }
    if (this.emulator.engine === 'uml') {
      this.emulator.cpu = Math.min(this.emulator.cpu, maxCpu)
      if (this.emulator.cpu < 1) {
        this.emulator.cpu = 1
      }
    }
    this.refreshMemOptions()

    this.portMappingItems =
      this.emulator.portMapping.map(it => ({ id: util.generateRandomUUID(), model: it } as PortMappingItem))

    const rootfs = AppStorage.get(appOption.rootFilesystems) as RootFilesystem[]
    this.imageChoices = this.buildImageChoices(rootfs)
    this.imageOptions = this.imageChoices.map(it => ({ value: it.name } as SelectOption))
    this.selectInitialImage()

    const emulators = AppStorage.get(appOption.emulators) as Emulator[]
    this.isCreate = emulators.findIndex(it => it.id === this.emulator.id) < 0
  }

  private buildImageChoices(rootfs: RootFilesystem[]): ImageChoice[] {
    if (this.emulator.engine === 'uml') {
      const choices: ImageChoice[] = [{
        id: UML_BUILTIN_IMAGE_ID,
        name: this.getResourceString('native_image_builtin') ?? 'Alpine Linux (User mode)',
        path: '',
        format: 'raw',
        builtin: true,
        builtinImage: 'alpine'
      }, {
        id: UML_DEBIAN_BUILTIN_IMAGE_ID,
        name: this.getResourceString('native_image_builtin_debian') ?? 'Debian GNU/Linux (User mode)',
        path: '',
        format: 'raw',
        builtin: true,
        builtinImage: 'debian'
      }]
      rootfs
        .filter(it => (it.format ?? this.inferFormat(it.path)) === 'raw')
        .forEach(it => choices.push({
          id: it.id,
          name: it.name,
          path: it.path,
          format: 'raw',
          builtin: false
        }))
      return choices
    }
    return rootfs
      .filter(it => (it.format ?? this.inferFormat(it.path)) === 'qcow2')
      .map((it): ImageChoice => {
        const choice: ImageChoice = {
          id: it.id,
          name: it.id === defaultRootfs.id
            ? (this.getResourceString('default_rootfs_image_name') ?? it.name)
            : it.name,
          path: it.path,
          format: 'qcow2',
          builtin: false
        }
        return choice
      })
  }

  private inferFormat(path: string): ImageFormat {
    const lower = path.toLowerCase()
    return lower.endsWith('.img') || lower.endsWith('.raw') ? 'raw' : 'qcow2'
  }

  private selectInitialImage(): void {
    if (this.emulator.engine === 'uml' && this.emulator.rootFilesystem.length === 0) {
      const image = normalizeBuiltinImage(this.emulator.builtinImage)
      const index = this.imageChoices.findIndex(it => it.builtin && it.builtinImage === image)
      this.setInitialImage(index >= 0 ? index : 0)
      return
    }
    if (this.emulator.rootFilesystem.length > 0) {
      const index = this.imageChoices.findIndex(it => it.path === this.emulator.rootFilesystem)
      if (index >= 0) {
        this.setInitialImage(index)
      } else {
        const path = this.emulator.rootFilesystem
        this.selectedImageId = ''
        this.selectedImageName = path.substring(path.lastIndexOf('/') + 1)
      }
      return
    }
    this.setInitialImage(0)
  }

  private setInitialImage(index: number): void {
    if (index >= 0 && index < this.imageChoices.length) {
      this.selectedImageId = this.imageChoices[index].id
      this.selectedImageName = this.imageChoices[index].name
    } else {
      this.selectedImageId = ''
      this.selectedImageName = ''
    }
  }

  private selectedImage(): ImageChoice | undefined {
    return this.imageChoices.find(it => it.id === this.selectedImageId)
  }

  // Native 和 QEMU 使用同一组宿主内存档位；Native 再受运行时的地址窗口
  // 上限约束（当前 9215 MiB，因此 12/16 GiB 不会出现在 Native 列表里）。
  private refreshMemOptions(): void {
    const memSize = getMemSize()
    if (this.emulator.engine === 'uml') {
      const maxMemory = this.umlCapabilities.maxMemoryMiB > 0
        ? this.umlCapabilities.maxMemoryMiB
        : memSize - 1
      const sizes = memOptions.filter(c => c <= maxMemory && c < memSize)
      this.memOptions = sizes.map(c => ({ value: c.toString() } as SelectOption))
      if (sizes.length === 0) {
        this.memOptions = [{ value: this.emulator.memory.toString() } as SelectOption]
        return
      }
      if (!sizes.includes(this.emulator.memory)) {
        this.emulator.memory = sizes[sizes.length - 1]
      }
      return
    }
    this.memOptions = memOptions.filter(c => c < memSize).map(c => ({ value: c.toString() } as SelectOption))
  }

  @Builder
  private engineInfo() {
    Text(this.emulator.engine === 'uml' ? $r('app.string.engine_native_label') : $r('app.string.engine_qemu_label'))
      .fontSize($r('sys.float.Body_M'))
      .fontColor($r('sys.color.font_secondary'))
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
  private imageSetting() {
    Select(this.imageOptions)
      .width(150)
      .value(this.selectedImageName)
      .onSelect((index, value) => {
        this.selectedImageName = value
        this.selectedImageId = index >= 0 && index < this.imageChoices.length
          ? this.imageChoices[index].id
          : ''
      })
  }

  @Builder
  private imageNameSetting() {
    Text(this.selectedImageName)
      .fontSize($r('sys.float.Body_M'))
      .fontColor($r('sys.color.font_secondary'))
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
          subTitle: this.isCreate ? $r('app.string.setting_engine_locked') : '',
          content: () => {
            this.engineInfo()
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

      if (this.isCreate) {
        BlockTitle({ content: $r('app.string.setting_block_image') })
        Column() {
          SettingItem({
            title: $r('app.string.setting_block_image'),
            subTitle: this.emulator.engine === 'uml'
              ? $r('app.string.setting_native_image_desc')
              : $r('app.string.setting_image_desc'),
            content: () => {
              this.imageSetting()
            }
          })
        }
        .attributeModifier(this.blockStyle)
      } else if (this.emulator.engine === 'uml') {
        BlockTitle({ content: $r('app.string.setting_block_image') })
        Column() {
          SettingItem({
            title: $r('app.string.setting_block_image'),
            subTitle: $r('app.string.setting_native_image_desc'),
            content: () => {
              this.imageNameSetting()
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
            subTitle: $r('app.string.setting_port_mapping_desc')
          })
          PortMappingEdit({
            items: this.portMappingItems,
            maxItems: this.emulator.engine === 'uml' ? 16 : 0,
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
        if (this.emulator.engine !== 'uml') {
          SettingItem({
            title: $r('app.string.setting_root_device'),
            subTitle: $r('app.string.setting_root_desc'),
            content: () => {
              this.vdaSetting()
            }
          })
        }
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

    if (this.emulator.engine === 'uml' && this.portMappingItems.length > 16) {
      return this.getResourceString('setting_port_mapping_limit')
    }

    if (this.emulator.init.length === 0) {
      return this.getResourceString('err_need_init')
    }

    if (this.isCreate && !this.selectedImage()) {
      return this.getResourceString('err_need_image')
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
          const vmBaseDir = AppStorage.get(appOption.vmBaseDir) as string
          const selected = this.selectedImage()
          if (selected && selected.builtin) {
            // 内置镜像由 worker 从对应种子盘展开，每台模拟器使用独立磁盘名
            this.emulator.rootFilesystem = ''
            this.emulator.builtinImage = selected.builtinImage ?? 'alpine'
          } else if (selected) {
            const target = vmBaseDir + '/' + this.emulator.id +
              (selected.format === 'raw' ? '.img' : '.qcow2')
            await copyFile(selected.path, target)
            this.emulator.rootFilesystem = target
            this.emulator.builtinImage = undefined
          }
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
