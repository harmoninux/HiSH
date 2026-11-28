import { util } from '@kit.ArkTS';
import { AlertDialog, SelectDialog } from "@kit.ArkUI";
import { PortMapping } from '../model/Emulator';

interface PortMappingItem {
  id: string
  model: PortMapping
}

interface MappingCandidate {
  name: ResourceStr
  host: number
  guest: number
}

const CANDIDATES: MappingCandidate[] = [{
  name: 'SSH',
  guest: 22,
  host: 2222
}, {
  name: 'HTTP',
  guest: 80,
  host: 8000
}, {
  name: 'HTTPS',
  guest: 443,
  host: 1443
}, {
  name: 'MySQL',
  guest: 3306,
  host: 3306
}, {
  name: 'RDP',
  guest: 3389,
  host: 3389
}, {
  name: 'VNC',
  guest: 5900,
  host: 5900
}, {
  name: 'SMB',
  guest: 445,
  host: 1445
}, {
  name: 'SMTP',
  guest: 25,
  host: 1025
}, {
  name: 'Telnet',
  guest: 23,
  host: 1023
}]

@Component
export struct PortMappingEdit {
  @Watch('onItemsChanged') @State items: PortMappingItem[] = []
  @Require onChanged: (value: PortMappingItem[]) => void
  @Prop maxItems: number = 0
  @State indexToRemove: number = -1
  @Watch('onCandidateToAdd') @State candidateToAdd: number | undefined = undefined
  confirmController: CustomDialogController = new CustomDialogController({
    builder: AlertDialog({
      primaryTitle: $r('app.string.confirm_remove'),
      content: $r('app.string.confirm_remove_port_mapping'),
      primaryButton: {
        value: $r('app.string.setting_generic_cancel'),
        action: () => {
        }
      },
      secondaryButton: {
        value: $r('app.string.setting_generic_confirm'),
        role: ButtonRole.ERROR,
        action: () => {
          if (this.indexToRemove >= 0) {
            this.removePortMappingItem(this.indexToRemove)
            this.indexToRemove = -1
          }
        }
      }
    })
  })
  portCandidatesController: CustomDialogController = new CustomDialogController({
    builder: SelectDialog({
      title: $r('app.string.select_freq_used_port'),
      selectedIndex: this.candidateToAdd,
      confirm: {
        value: $r('app.string.setting_generic_cancel'),
        action: () => {
        },
      },
      radioContent: CANDIDATES.map((c, i) => ({
        title: util.format('%s(%d:%d)', c.name, c.guest, c.host),
        action: () => {
          this.candidateToAdd = i
        }
      } as SheetInfo))
    })
  })

  private addPortMapping() {
    if (this.atLimit()) {
      return
    }
    const id = util.generateRandomUUID()
    this.items.push({ id, model: {} });
  }

  private atLimit(): boolean {
    return this.maxItems > 0 && this.items.length >= this.maxItems
  }

  build() {
    Column() {

      Row() {
        Row() {
          Text($r('app.string.guest_port'))
            .fontSize($r('sys.float.Body_M'))
            .textAlign(TextAlign.Center)
            .width(100)
          Divider().vertical(true)
          Text($r('app.string.host_port'))
            .fontSize($r('sys.float.Body_M'))
            .textAlign(TextAlign.Center)
            .width(100)
        }
        .height(36)
        .padding({
          left: $r('sys.float.padding_level6'),
          right: $r('sys.float.padding_level6')
        })

        Blank().layoutWeight(1)

        if (this.atLimit()) {
          Text($r('app.string.msg_port_mapping_limit'))
            .fontSize($r('sys.float.Body_S'))
            .fontColor($r('sys.color.font_tertiary'))
            .margin({ right: 8 })
        } else {
          SymbolGlyph($r('sys.symbol.plus'))
            .fontSize(18)
            .fontColor([$r('sys.color.icon_secondary')])
            .margin({ right: 8 })
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.8 })
            .bindMenu([{
              value: $r('app.string.add_freq_used_port'),
              action: () => {
                this.candidateToAdd = undefined
                this.portCandidatesController.open()
              }
            }, {
              value: $r('app.string.menu_custom_port'),
              action: () => {
                this.addPortMapping();
              }
            }])
        }
      }
      .height(48)

      List() {
        ForEach(this.items, (item: PortMappingItem, index) => {
          this.buildPortMappingItem(item.model, (host) => {
            const it = this.items[index]
            this.replacePortMapping(index, { id: it.id, model: { host, guest: it.model.guest } })
          }, (guest) => {
            const it = this.items[index]
            this.replacePortMapping(index, { id: it.id, model: { guest, host: it.model.host } });
          }, () => {
            this.indexToRemove = index
            this.confirmController.open()
          })
        }, (item: PortMappingItem, index) => 'pm-' + item.id)
      }
      .divider({
        strokeWidth: 0.1,
        color: $r('sys.color.icon_secondary'),
        startMargin: 5,
        endMargin: 5
      })
    }
  }

  private removePortMappingItem(index: number) {
    const copy = [...this.items];
    copy.splice(index, 1);
    this.items = copy;
  }

  @Builder
  buildPortMappingItem(
    item: PortMapping,
    updateHost: (port: number | undefined) => void,
    updateGuest: (port: number | undefined) => void,
    remove: () => void
  ) {
    ListItem() {
      Row() {
        Row() {
          TextInput({ text: item.guest?.toString(), placeholder: $r('app.string.placeholder_guest_port') })
            .fontSize($r('sys.float.Body_M'))
            .type(InputType.Number)
            .width(90)
            .margin({ left: 5, right: 5 })
            .onChange((value) => {
              const guest = value ? parseInt(value) : undefined;
              updateGuest(guest)
            })
          Divider().vertical(true)
          TextInput({ text: item.host?.toString(), placeholder: $r('app.string.placeholder_host_port') })
            .fontSize($r('sys.float.Body_M'))
            .type(InputType.Number)
            .width(90)
            .margin({ left: 5, right: 5 })
            .onChange((value) => {
              const host = value ? parseInt(value) : undefined;
              updateHost(host)
            })
        }
        .justifyContent(FlexAlign.SpaceBetween)
        .alignItems(VerticalAlign.Center)

        SymbolGlyph($r('sys.symbol.xmark'))
          .fontColor([$r('sys.color.alert')])
          .fontSize(18)
          .onClick(() => remove())
      }
      .justifyContent(FlexAlign.SpaceBetween)
      .alignItems(VerticalAlign.Center)
      .padding({
        left: $r('sys.float.padding_level6'),
        right: $r('sys.float.padding_level6'),
        top: $r('sys.float.padding_level2'),
        bottom: $r('sys.float.padding_level2')
      })
      .height(42)
      .width('100%')
    }
  }

  private replacePortMapping(index: number, up: PortMappingItem) {
    const copy = this.items.map((el, i) => i === index ? up : el);
    this.items = copy;
  }

  onCandidateToAdd() {
    if (this.candidateToAdd !== undefined && !this.atLimit()) {
      const c: MappingCandidate = CANDIDATES[this.candidateToAdd!!]
      const id: string = util.generateRandomUUID();
      this.items.push({
        id: id,
        model: { host: c.host, guest: c.guest }
      })
    }
  }

  onItemsChanged() {
    this.onChanged(this.items)
  }
}

export { PortMappingItem }
