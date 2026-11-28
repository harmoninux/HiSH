import { util } from '@kit.ArkTS';
import { Emulator } from '../model/Emulator';
import EditEmulatorContent from './EditEmulatorContent';
import EmulatorListGrid from './EmulatorListGrid';
import { CustomContentDialog, SelectDialog } from '@kit.ArkUI';
import { BackButton } from './BackButton';
import { ImmersiveButtonModifier } from '../lib/immersiveButton';
import napi from 'libhish_main.so';

class MenuOption {
  value: string | Resource = '';
  action: () => void = () => {};
}

@Component
export default struct EmulatorManagementContent {
  immersiveButton: ImmersiveButtonModifier = new ImmersiveButtonModifier()
  private engineChoices: SheetInfo[] = this.buildEngineChoices()
  private engineDialogController: CustomDialogController = new CustomDialogController({
    builder: SelectDialog({
      title: $r('app.string.engine_select_title'),
      content: napi.isUmlAvailable()
        ? $r('app.string.engine_select_content')
        : $r('app.string.engine_select_content_qemu_only'),
      selectedIndex: 0,
      confirm: {
        value: $r('app.string.setting_generic_cancel'),
        action: () => {
        }
      },
      radioContent: this.engineChoices
    })
  })

  private buildEngineChoices(): SheetInfo[] {
    const choices: SheetInfo[] = []
    if (napi.isUmlAvailable()) {
      choices.push({
        title: $r('app.string.engine_native_label'),
        action: () => this.createEmulator('uml')
      })
    }
    choices.push({
      title: $r('app.string.engine_qemu_label'),
      action: () => this.createEmulator('qemu')
    })
    return choices
  }

  private createEmulator(engine: string): void {
    this.engineDialogController.close()
    const id = util.generateRandomUUID()
    this.getUIContext().getRouter().pushUrl({
      url: 'pages/EditEmulator',
      params: { id, engine }
    })
  }

  build() {
    Column() {
      Row() {
        BackButton()
          .padding({ left: 15 })

        Text($r('app.string.emulator_management_title'))
          .fontSize(18)

        Blank().layoutWeight(1)

        Button($r('app.string.btn_add'), { buttonStyle: ButtonStyleMode.TEXTUAL })
          .attributeModifier(this.immersiveButton)
          .onClick(() => {
            this.engineDialogController.open()
          })

        SymbolGlyph($r('sys.symbol.dot_grid_2x2'))
          .fontSize(24)
          .fontColor([$r('sys.color.icon_secondary')])
          .padding(4)
          .borderRadius(4)
          .hoverEffect(HoverEffect.Highlight)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.8 })
          .margin({ right: 5 })
          .bindMenu(this.getMenuOptions())
      }
      .height(56)

      EmulatorListGrid({
        onEditEmulator: (item, edit) => {
          if (edit) {
            this.getUIContext().getRouter().pushUrl({
              url: 'pages/EditEmulator',
              params: { id: item.id }
            })
          } else {
            this.openEditEmulatorDialog(item)
          }
        }
      })
    }
  }

  private openEditEmulatorDialog(item: Emulator) {
    const emulatorToEdit: Emulator = {
      id: item.id,
      name: item.name,
      init: item.init,
      cpu: item.cpu,
      memory: item.memory,
      portMapping: item.portMapping,
      rootVda: item.rootVda,
      rootFilesystem: item.rootFilesystem,
      sharedFolderReadonly: item.sharedFolderReadonly,
      engine: item.engine
    };
    const controller = new CustomDialogController({
      builder: CustomContentDialog({
        primaryTitle: item.name,
        contentBuilder: () => {
          this.buildEditEmulator(emulatorToEdit, (): void => controller.close());
        }
      })
    });
    controller.open();
  }

  @Builder
  buildEditEmulator(emulator: Emulator, onFinished: (item: Emulator) => void) {
    EditEmulatorContent({
      emulator: emulator,
      onFinished: onFinished,
      specifiedBreak: 'xs',
      titleBar: false,
      editing: false
    })
  }

  getMenuOptions(): Array<MenuOption> {
    const options: Array<MenuOption> = [
      {
        value: $r('app.string.image_management_title'),
        action: () => {
          this.getUIContext().getRouter().pushUrl({
            url: 'pages/RootfsManagement'
          })
        }
      }
    ];
    return options;
  }
}
