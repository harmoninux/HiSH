import EditEmulatorContent from '../components/EditEmulatorContent'
import appOption from '../model/appOption'
import { Emulator } from '../model/Emulator'
import { util } from '@kit.ArkTS'

@Entry
@Component
export struct EditEmulator {
  @State emulator?: Emulator = undefined
  private params = this.getUIContext().getRouter().getParams() as Record<string, string>
  private emId = this.params['id'] as string
  private engineParam = this.params['engine'] as string

  aboutToAppear(): void {
    const emulators = AppStorage.get(appOption.emulators) as Emulator[]
    const found = emulators.find(it => it.id === this.emId)

    if (!found) {
      this.emId = util.generateRandomUUID()
      const engine = this.engineParam === 'uml' ? 'uml' : 'qemu'
      const emulator: Emulator = {
        id: this.emId,
        name: '',
        init: '/init',
        cpu: 1,
        memory: 512,
        portMapping: [],
        rootVda: engine === 'uml' ? '' : '/dev/sda',
        rootFilesystem: '',
        sharedFolderReadonly: false,
        engine
      }
      if (engine === 'uml') {
        emulator.builtinImage = 'alpine'
      }
      this.emulator = emulator
    } else {
      const emulator: Emulator = {
        id: found.id,
        name: found.name,
        init: found.init,
        cpu: found.cpu,
        memory: found.memory,
        portMapping: found.portMapping,
        rootVda: found.rootVda,
        rootFilesystem: found.rootFilesystem,
        sharedFolderReadonly: found.sharedFolderReadonly,
        engine: found.engine
      }
      if (found.builtinImage) {
        emulator.builtinImage = found.builtinImage
      }
      this.emulator = emulator
    }
  }

  build() {
    Column() {
      if (this.emulator) {
        EditEmulatorContent({
          emulator: this.emulator,
          onFinished: (item: Emulator) => {
            this.getUIContext().getRouter().back()
          },
          titleBar: true,
          editing: true
        })
      }
    }
  }
}
