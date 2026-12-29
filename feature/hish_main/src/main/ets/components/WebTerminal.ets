import util from '@ohos.util';
import { buffer } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import napi from 'libhish_main.so';
import { webview } from '@kit.ArkWeb';
import { pasteboard, deviceInfo } from '@kit.BasicServicesKit'
import appOption, { CursorShape, savePreference, UserFont, UserFontData } from '../model/appOption';
import { Emulator } from '../model/Emulator';
import { common } from '@kit.AbilityKit';
import { CustomContentDialog, SymbolGlyphModifier } from '@kit.ArkUI';
import stringToArrayBuffer from '../lib/stringToArrayBuffer';
import fileToDataUrl from '../lib/fileToDataUrl';
import { ImmersiveButtonModifier, ImmersiveToggleModifier } from '../lib/immersiveButton';
import {
  applyVirtualKeyModifiers,
  FunctionKeySequences,
  getVirtualKeyMetrics,
  NormalKeySequences
} from '../lib/terminalVirtualKeys';

const DOMAIN = 0x0000;

interface TerminalTab {
  slot: number
  title: string
  // A title entered by the user wins over later OSC title updates from the
  // shell.
  customTitle?: boolean
}

const VKeyMetrics = getVirtualKeyMetrics(deviceInfo.deviceType)
const VKeyMargin = VKeyMetrics.margin;
const VKeyPadding = VKeyMetrics.padding;
const VKeyHeight = VKeyMetrics.height;
const VKeyWidth = VKeyMetrics.width;
const VKeyFontSize = VKeyMetrics.fontSize;
const VKeyRadius = VKeyMetrics.radius;
// Held virtual keys repeat like a physical keyboard.
const VKEY_REPEAT_DELAY_MS = 400
const VKEY_REPEAT_MS = 60

@Builder
function EmptyBuilder() {
}

@Component
export default struct WebTerminal {
  @Require virtKeyEnabled: boolean = true
  @State tabs: TerminalTab[] = [{ slot: 0, title: 'Shell 1' }]
  @State activeSlot: number = 0
  // Extra console slots reported by the guest init; -1 means the image did
  // not announce the console-tab contract (single-tab fallback).
  @State umlTabSlots: number = -1
  private tabCallbacksRegistered: boolean = false
  private vKeyDelayTimer: number = -1
  private vKeyRepeatTimer: number = -1
  // PC and Pad get the sheet-style tab bar; the phone keeps the compact one.
  private readonly wideTabBar: boolean = deviceInfo.deviceType !== 'phone'
  // 2in1: the sheets move into the window title row (titleBarLeading holds
  // the app icon and name for the no-tabs fallback).
  mergeTitleBar: boolean = false
  @BuilderParam titleBarLeading: () => void = EmptyBuilder
  @BuilderParam titleBarTrailing: () => void = EmptyBuilder
  private pendingBySlot: Map<number, Uint8Array[]> = new Map<number, Uint8Array[]>()
  private flushTimeoutID: number | undefined = undefined
  private refitTimer: number | undefined = undefined
  private tabScroller: Scroller = new Scroller()
  @State renameSlot: number = -1
  @State renameDraft: string = ''
  renameDialog: CustomDialogController = new CustomDialogController({
    builder: CustomContentDialog({
      primaryTitle: $r('app.string.btn_rename'),
      contentBuilder: () => {
        this.buildRenameTabContent()
      }
    }),
    autoCancel: true
  })
  private readonly FLUSH_INTERVAL = 16
  @State ctrlPressed: boolean = false
  @State shiftPressed: boolean = false
  @State fnPressed: boolean = false
  @Watch('onFontSizeChanged') @StorageProp(appOption.terminalFontSize) fontSize: number | null = null
  @Watch('onFontFamilyChanged') @StorageProp(appOption.terminalFontFamily) fontFamily: string = 'Default'
  @Watch('onCursorShapeChanged') @StorageProp(appOption.terminalCursorShape) cursorShape: CursorShape | null = null
  @Watch('onCursorBlinkChanged') @StorageProp(appOption.terminalCursorBlink) cursorBlink: boolean | null = null
  @Watch('saveShowVirtKey') @StorageProp(appOption.showVirtKey) showVirtKey: boolean = true
  @Watch('onLigaturesChanged') @StorageProp(appOption.terminalLigatures) termLigatures: boolean = false
  @Watch('onItalicChanged') @StorageProp(appOption.terminalItalic) termItalic: boolean = true
  @Watch('onBgColorChanged') @StorageProp(appOption.terminalBackgroundColor) termBgColor: string = '#000000'
  @Watch('onBgImageChanged') @StorageProp(appOption.terminalBackgroundImage) termBgImage: string = ''
  @Watch('onBgBlurChanged') @StorageProp(appOption.terminalBackgroundBlur) termBgBlur: number = 0
  @Watch('onUserFontsChanged') @StorageProp(appOption.terminalUserFonts) termUserFonts: UserFont[] = []
  webviewController: WebviewController = new webview.WebviewController()
  utf8Decoder = util.TextDecoder.create('utf-8', { ignoreBOM: true })
  applicationMode: boolean = false
  immersiveButton: ImmersiveButtonModifier = new ImmersiveButtonModifier()
  immersiveToggle: ImmersiveToggleModifier = new ImmersiveToggleModifier()

  @Builder
  contextMenu(webController: WebviewController) {
    Flex({
      direction: FlexDirection.Column
    }) {
      MenuItem({ content: $r('app.string.copy_text') })
        .width('100%')
        .onClick(async () => {
          const selection = await webController.runJavaScript('exports.copy()')
          if (selection !== '""') {
            let text: string = JSON.parse(selection);
            const board = pasteboard.getSystemPasteboard()
            const pasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text)
            board.setData(pasteData)
          }
        })
      PasteButton({ text: PasteDescription.PASTE, buttonType: ButtonType.Normal })
        .onClick(async (event: ClickEvent, result: PasteButtonOnClickResult) => {
          if (PasteButtonOnClickResult.SUCCESS === result) {
            let board = pasteboard.getSystemPasteboard();
            const data = await board.getData()
            const text = data.getPrimaryText()
            const array = util.TextEncoder.create().encodeInto(text)
            const base64 = new util.Base64Helper().encodeToStringSync(array)
            webController.runJavaScript(`exports.paste(atob('${base64}'))`)
          }
        })
        .fontColor(Color.White)
        .backgroundColor('#1A292B2E')
        .align(Alignment.Start)
        .padding({ left: 12, right: 12 })
        .width('100%')
      MenuItem({ content: $r('app.string.menu_clear_screen') })
        .width('100%')
        .onClick(() => {
          webController.runJavaScript('exports.clearScreen()')
        })
    }
    .width('160vp')
  }

  /**
   * @param appCode code used in application mode
   */
  @Builder
  buildVKey(name: string, value: string, appCode?: string) {
    Button(name, { buttonStyle: ButtonStyleMode.TEXTUAL })
      .height(VKeyHeight)
      .width(VKeyWidth)
      .borderRadius(VKeyRadius)
      .fontSize(VKeyFontSize)
      .fontColor($r('sys.color.white'))
      .margin(VKeyMargin)
      .padding({ left: VKeyPadding, right: VKeyPadding })
      .attributeModifier(this.immersiveButton)
      .onTouch((event: TouchEvent) => {
        this.handleVKeyTouch(event, (): void => {
          if (this.applicationMode && appCode) {
            this.sendInput(appCode);
          } else {
            this.sendInput(value)
          }
        })
      })
  }

  /* Held virtual keys repeat like a physical keyboard: one send on touch
     down, then the same send at a fixed rate until release or cancel. */
  private handleVKeyTouch(event: TouchEvent, send: () => void): void {
    switch (event.type) {
      case TouchType.Down:
        this.stopVKeyRepeat()
        send()
        this.vKeyDelayTimer = setTimeout(() => {
          this.vKeyRepeatTimer = setInterval(send, VKEY_REPEAT_MS)
        }, VKEY_REPEAT_DELAY_MS)
        break
      case TouchType.Up:
      case TouchType.Cancel:
        this.stopVKeyRepeat()
        break
      default:
        break
    }
  }

  private stopVKeyRepeat(): void {
    if (this.vKeyDelayTimer !== -1) {
      clearTimeout(this.vKeyDelayTimer)
      this.vKeyDelayTimer = -1
    }
    if (this.vKeyRepeatTimer !== -1) {
      clearInterval(this.vKeyRepeatTimer)
      this.vKeyRepeatTimer = -1
    }
  }

  aboutToDisappear(): void {
    this.stopVKeyRepeat()
  }

  @Builder
  toggleCtrlKey(name: string, action: () => void) {
    Toggle({ type: ToggleType.Button, isOn: this.ctrlPressed }) {
      Text(name).fontSize(VKeyFontSize).fontWeight(FontWeight.Medium)
    }
    .height(VKeyHeight)
    .width(VKeyWidth)
    .borderRadius(VKeyRadius)
    .margin(VKeyMargin)
    .backgroundColor($r('sys.color.black'))
    .selectedColor($r('sys.color.interactive_active'))
    .attributeModifier(this.immersiveToggle)
    .onClick(() => action())
  }

  @Builder
  toggleShiftKey(name: string, action: () => void) {
    Toggle({ type: ToggleType.Button, isOn: this.shiftPressed }) {
      Text(name).fontSize(VKeyFontSize).fontWeight(FontWeight.Medium)
    }
    .height(VKeyHeight)
    .width(VKeyWidth)
    .borderRadius(VKeyRadius)
    .margin(VKeyMargin)
    .backgroundColor($r('sys.color.black'))
    .selectedColor($r('sys.color.interactive_active'))
    .attributeModifier(this.immersiveToggle)
    .onClick(() => action())
  }

  @Builder
  toggleFnKey(name: string, action: () => void) {
    Toggle({ type: ToggleType.Button, isOn: this.fnPressed }) {
      Text(name).fontSize(VKeyFontSize).fontWeight(FontWeight.Medium)
    }
    .height(VKeyHeight)
    .width(VKeyWidth)
    .borderRadius(VKeyRadius)
    .margin(VKeyMargin)
    .backgroundColor($r('sys.color.black'))
    .selectedColor($r('sys.color.interactive_active'))
    .attributeModifier(this.immersiveToggle)
    .onClick(() => action())
  }

  @Builder
  settingsButton() {
    Button({ buttonStyle: ButtonStyleMode.TEXTUAL }) {
      Image($r('app.media.gearshape')).width(16).height(16).padding(0)
    }
    .height(VKeyHeight)
    .width(VKeyHeight)
    .borderRadius(VKeyRadius)
    .margin(VKeyMargin)
    .attributeModifier(this.immersiveButton)
    .bindMenu(this.settingsButtonOptions())
  }

  private settingsButtonOptions(): MenuElement[] {
    const regularOptions: MenuElement[] = [{
      value: $r('app.string.menu_emulator_management'),
      symbolIcon: new SymbolGlyphModifier($r('sys.symbol.more')).fontSize($r('sys.float.Title_S')),
      action: () => this.getUIContext().getRouter().pushUrl({ url: 'pages/EmulatorManagementPage' })
    }, {
      value: $r('app.string.menu_shared_folder'),
      symbolIcon: new SymbolGlyphModifier($r('sys.symbol.folder')).fontSize($r('sys.float.Title_S')),
      action: () => this.getUIContext().getRouter().pushUrl({ url: 'pages/SharedFolderPage' })
    }, {
      value: $r('app.string.menu_settings'),
      symbolIcon: new SymbolGlyphModifier($r('sys.symbol.gearshape')).fontSize($r('sys.float.Title_S')),
      action: () => this.getUIContext().getRouter().pushUrl({ url: 'pages/SettingsPage' })
    }]
    return regularOptions;
  }

  @Builder
  hideVKeyButton() {
    Button('▼', { buttonStyle: ButtonStyleMode.TEXTUAL })
      .height(VKeyHeight)
      .width(VKeyHeight)
      .borderRadius(VKeyRadius)
      .margin(VKeyMargin)
      .padding({ left: VKeyPadding, right: VKeyPadding })
      .fontColor($r('sys.color.white'))
      .attributeModifier(this.immersiveButton)
      .onClick(() => {
        this.showVirtKey = false
      })
  }

  @Builder
  buildTabBar() {
    if (this.wideTabBar) {
      this.buildSheetTabBar()
    } else {
      this.buildCompactTabBar()
    }
  }

  private tabsActive(): boolean {
    return this.umlTabSlots > 0 && this.currentEngine() === 'uml'
  }

  /* The sheet strip itself: wide top-rounded tabs plus the add button.
     Shared by the standalone bar (Pad) and the merged title row (2in1).
     The tab area hugs the tabs while they fit, so the add button sits
     right after the last tab; when the tabs overflow the area compresses
     into a scroller and the button stays pinned at its end. The filler
     hands the rest of the row to the title-bar controls. */
  @Builder
  buildTabSheets() {
    Row() {
      Scroll(this.tabScroller) {
        Row({ space: 6 }) {
          ForEach(this.tabs, (tab: TerminalTab) => {
            Row({ space: 6 }) {
              Text(tab.title)
                .fontSize(14)
                .fontColor(Color.White)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Clip })
                .constraintSize({ maxWidth: 150 })
                .flexShrink(1)
              if (tab.slot !== 0) {
                Image($r('app.media.ic_public_cancel_filled'))
                  .width(20)
                  .height(20)
                  .padding(2)
                  .borderRadius(4)
                  .hoverEffect(HoverEffect.Highlight)
                  .onClick(() => this.closeTab(tab.slot))
              }
            }
            .justifyContent(FlexAlign.SpaceBetween)
            .width(180)
            .height('100%')
            .flexShrink(1)
            .padding({ left: 12, right: 8 })
            .borderRadius({
              topLeft: $r('sys.float.ohos_id_corner_radius_default_s'),
              topRight: $r('sys.float.ohos_id_corner_radius_default_s')
            })
            .backgroundColor(tab.slot === this.activeSlot ? this.termBgColor : '#333333')
            .onClick(() => this.selectTab(tab.slot))
            // Keep the duration below 500 ms: on a Text the drag gesture wins
            // once the press reaches 500 ms.
            .gesture(LongPressGesture({ repeat: false, duration: 400 })
              .onAction(() => this.openRenameTab(tab)))
          // The title is part of the key so a rename rebuilds the chip; a
          // slot-only key keeps the old text when the array item is replaced.
          }, (tab: TerminalTab) => `${tab.slot}:${tab.title}`)
        }
        .height('100%')
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .align(Alignment.Start)
      .height('100%')
      .flexShrink(1)

      Row() {
        Image($r('app.media.ic_public_add_filled'))
          .width(20)
          .height(20)
      }
      .justifyContent(FlexAlign.Center)
      .alignItems(VerticalAlign.Center)
      .width(28)
      .height(28)
      .borderRadius(4)
      .hoverEffect(HoverEffect.Highlight)
      .flexShrink(0)
      .margin({ left: 6 })
      .enabled(this.canAddTab())
      .opacity(this.canAddTab() ? 1 : 0.4)
      .onClick(() => this.addTab())

      Blank().layoutWeight(1)
    }
    .height('100%')
    .layoutWeight(1)
  }

  /* PC and Pad: sheet-style tabs after harmonix — a dark bar of wide tabs
     with only the top corners rounded, and the active tab takes the terminal
     background color so it reads as opening into the content below. Slot 0
     has no close glyph: it is the main console and cannot be closed. */
  @Builder
  buildSheetTabBar() {
    Row() {
      this.buildTabSheets()
    }
    .width('100%')
    .height(48)
    .padding({ left: 6, right: 6, top: 6 })
    .backgroundColor('#333333')
  }

  /* 2in1: the sheets live in the window title row. With tabs the app icon
     and name step aside; without them the classic title shows. The trailing
     padding reserves the space of the system window controls. */
  @Builder
  buildMergedTitleBar() {
    Row() {
      if (this.tabsActive()) {
        this.buildTabSheets()
      } else {
        this.titleBarLeading()
        Blank()
      }
      this.titleBarTrailing()
    }
    .width('100%')
    .height(48)
    .padding({ left: 15, right: 150 })
    .backgroundColor('#333333')
  }

  @Builder
  buildCompactTabBar() {
    Row() {
      Scroll(this.tabScroller) {
        Row() {
          ForEach(this.tabs, (tab: TerminalTab) => {
            Row() {
              Text(tab.title)
                .fontSize(12)
                .fontColor(tab.slot === this.activeSlot ? '#ffffff' : '#aaaaaa')
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .constraintSize({ maxWidth: 160 })
                .onClick(() => this.selectTab(tab.slot))
              if (tab.slot !== 0) {
                Button('×', { buttonStyle: ButtonStyleMode.TEXTUAL })
                  .height(20)
                  .width(20)
                  .fontSize(14)
                  .fontColor('#aaaaaa')
                  .padding(0)
                  .onClick(() => this.closeTab(tab.slot))
              }
            }
            .height(28)
            .padding({ left: 8, right: 4 })
            .borderRadius(4)
            .margin({ right: 4 })
            .backgroundColor(tab.slot === this.activeSlot ? '#333333' : '#181818')
            // Keep the duration below 500 ms: on a Text the drag gesture wins
            // once the press reaches 500 ms.
            .gesture(LongPressGesture({ repeat: false, duration: 400 })
              .onAction(() => this.openRenameTab(tab)))
          // The title is part of the key so a rename rebuilds the chip; a
          // slot-only key keeps the old text when the array item is replaced.
          }, (tab: TerminalTab) => `${tab.slot}:${tab.title}`)
        }
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .align(Alignment.Start)
      .layoutWeight(1)

      Button('+', { buttonStyle: ButtonStyleMode.TEXTUAL })
        .height(28)
        .width(28)
        .fontSize(16)
        .fontColor(this.canAddTab() ? '#ffffff' : '#555555')
        .padding(0)
        .enabled(this.canAddTab())
        .onClick(() => this.addTab())
    }
    .width('100%')
    .height(34)
    .padding({ left: 4, right: 4 })
    .backgroundColor('#000000')
  }

  @Builder
  buildRenameTabContent() {
    Column() {
      TextInput({
        text: this.renameDraft,
        placeholder: $r('app.string.tab_name_placeholder')
      })
        .onChange((value: string) => {
          this.renameDraft = value
        })
        .onSubmit(() => {
          this.applyTabRename()
        })
      Button($r('app.string.setting_generic_confirm'))
        .margin({ top: 10 })
        .width('100%')
        .enabled(this.renameDraft.trim().length > 0)
        .onClick(() => this.applyTabRename())
    }
  }

  private openRenameTab(tab: TerminalTab): void {
    this.renameSlot = tab.slot
    this.renameDraft = tab.title
    this.renameDialog.open()
  }

  private applyTabRename(): void {
    const title = this.renameDraft.trim().substring(0, 40)
    if (this.renameSlot < 0 || title.length === 0) {
      return
    }
    const slot = this.renameSlot
    hilog.info(DOMAIN, 'WebTerminal', 'rename tab %{public}d to %{public}s', slot, title)
    this.tabs = this.tabs.map((tab: TerminalTab): TerminalTab => {
      if (tab.slot !== slot) {
        return tab
      }
      const renamed: TerminalTab = { slot: tab.slot, title: title, customTitle: true }
      return renamed
    })
    this.renameSlot = -1
    this.renameDialog.close()
  }

  private canAddTab(): boolean {
    return this.umlTabSlots > 0 && this.tabs.length - 1 < this.umlTabSlots
  }

  build() {
    Column() {
      if (this.mergeTitleBar) {
        // The merged title row always renders (it carries the title bar
        // controls); it branches on tabsActive() itself.
        this.buildMergedTitleBar()
      } else if (this.tabsActive()) {
        // Read umlTabSlots first: the engine check is false while the page is
        // still initializing, and short-circuit evaluation would skip the state
        // read, leaving the If branch unsubscribed from later tab updates.
        this.buildTabBar()
      }
      Web({
        src: $rawfile('term/term.html'),
        controller: this.webviewController
      })
        .javaScriptProxy({
          object: this,
          name: 'native',
          methodList: ['sendInput', 'resize', 'tabInput', 'tabResize', 'onTitle', 'load',
            'getFontSize', 'getFontFamily',
            'getCursorShape', 'getCursorBlink',
            'getLigatures', 'getItalic',
            'getBackgroundColor', 'getBackgroundImage', 'getBackgroundBlur',
            'getUserFonts',
            'setApplicationMode',
            'onAvailableFontsDetected'],
          controller: this.webviewController,
          asyncMethodList: [],
          permission: `{
          "javascriptProxyPermission": {
            "urlPermissionList": [
              {
                "scheme": "resource",
                "host": "rawfile",
                "port": "",
                "path": ""
              }
            ]
          }
        }`
        })
        .backgroundColor('#000')
        .layoutWeight(1)
        .onAreaChange((oldArea: Area, newArea: Area) => {
          if (oldArea.width !== newArea.width || oldArea.height !== newArea.height) {
            this.scheduleRefit()
          }
        })
        .bindContextMenu(this.contextMenu(this.webviewController), ResponseType.RightClick)
      if (this.virtKeyEnabled) {
        if (this.showVirtKey) {
          this.buildVirtualKeys()
        } else {
          this.buildShowVirtualKeysButton()
        }
      }
    }
    .height('100%')
  }

  @Builder
  buildShowVirtualKeysButton() {
    Column() {
      Button('▲', { buttonStyle: ButtonStyleMode.TEXTUAL })
        .width(120)
        .height(16)
        .fontSize(16)
        .borderRadius(VKeyRadius)
        .fontColor('#444')
        .padding({ left: VKeyPadding, right: VKeyPadding })
        .attributeModifier(this.immersiveButton)
        .onClick(() => {
          this.showVirtKey = true
        })
    }
    .width('100%')
  }

  @Builder
  buildVirtualKeys() {
    Column() {
      if (this.fnPressed) {
        Row() {
          this.toggleFnKey('FN', () => this.toggleFn());
          this.buildVKey('F1', FunctionKeySequences.F1);
          this.buildVKey('F2', FunctionKeySequences.F2);
          this.buildVKey('F3', FunctionKeySequences.F3);

          Row().layoutWeight(1);

          this.buildVKey('F4', FunctionKeySequences.F4);
          this.buildVKey('F5', FunctionKeySequences.F5);
          this.buildVKey('F6', FunctionKeySequences.F6);
          this.settingsButton();
        }
        .margin({ left: 5, right: 5 })

        Row() {
          this.buildVKey('F7', FunctionKeySequences.F7);
          this.buildVKey('F8', FunctionKeySequences.F8);
          this.buildVKey('F9', FunctionKeySequences.F9);

          Row().layoutWeight(1);

          this.buildVKey('F10', FunctionKeySequences.F10);
          this.buildVKey('F11', FunctionKeySequences.F11);
          this.buildVKey('F12', FunctionKeySequences.F12);
          this.hideVKeyButton();
        }
        .margin({ left: 5, right: 5 })
      } else {
        Row() {
          this.buildVKey('ESC', NormalKeySequences.ESC);
          this.toggleFnKey('FN', () => this.toggleFn());
          this.buildVKey('/', '/', '/');

          Row().layoutWeight(1);

          this.buildVKey('PGUP', NormalKeySequences.PGUP);
          this.buildVKey('HOME', NormalKeySequences.HOME);
          this.buildVKey('↑', NormalKeySequences.UP, NormalKeySequences.UP_APP);
          this.buildVKey('END', NormalKeySequences.END);

          this.settingsButton();
        }
        .margin({ left: 5, right: 5 })

        Row() {
          this.buildVKey('TAB', NormalKeySequences.TAB);
          this.toggleCtrlKey('CTRL', () => this.toggleCtrl());
          this.buildVKey('-', '-', '-');

          Row().layoutWeight(1);

          this.buildVKey('PGDN', NormalKeySequences.PGDN);
          this.buildVKey('←', NormalKeySequences.LEFT, NormalKeySequences.LEFT_APP);
          this.buildVKey('↓', NormalKeySequences.DOWN, NormalKeySequences.DOWN_APP);
          this.buildVKey('→', NormalKeySequences.RIGHT, NormalKeySequences.RIGHT_APP);
          this.hideVKeyButton();
        }
        .margin({ left: 5, right: 5 })
      }
    }
  }

  async saveShowVirtKey() {
    await savePreference(appOption.showVirtKey, this.showVirtKey, this.getUIContext())
    if (!this.showVirtKey) {
      this.getUIContext().getPromptAction().showToast({
        message: $r('app.string.hide_virtual_key_toast'),
        duration: 5000
      })
    }
  }

  private toggleCtrl(): void {
    this.ctrlPressed = !this.ctrlPressed;
  }

  private toggleShift(): void {
    this.shiftPressed = !this.shiftPressed;
  }

  private toggleFn(): void {
    this.fnPressed = !this.fnPressed;
  }
  //  ============== for javascript in ArkWeb ================

  sendInput(data: string): void {
    hilog.info(DOMAIN, 'WebTerminal', 'sendInput, data: %{public}s', data);

    const modifierResult = applyVirtualKeyModifiers(data, this.ctrlPressed, this.shiftPressed)
    data = modifierResult.data

    if (modifierResult.ctrlConverted) {
      hilog.info(DOMAIN, 'WebTerminal', 'sendInput with Ctrl, converted to control char');
    }
    if (modifierResult.shouldResetCtrl) {
      this.toggleCtrl()
    }
    if (modifierResult.shiftConverted) {
      hilog.info(DOMAIN, 'WebTerminal', 'sendInput with Shift, converted to: %{public}s', data);
    }

    let buffer = stringToArrayBuffer(data, 'utf-8');
    if (this.activeSlot === 0) {
      napi.sendInput(buffer)
    } else {
      napi.umlTabInput(this.activeSlot, buffer)
    }

    // Ctrl: 一次性模式，发送后自动重置 | Shift: 状态保持，需要用户手动点击取消
  }

  // JavaScriptProxy entry for xterm.js input. Slot 0 is the boot console or
  // the QEMU serial console; the extra UML consoles carry their own slot.
  tabInput(slot: number, data: string): void {
    const modifierResult = applyVirtualKeyModifiers(data, this.ctrlPressed, this.shiftPressed)
    if (modifierResult.shouldResetCtrl) {
      this.toggleCtrl()
    }
    const buffer = stringToArrayBuffer(modifierResult.data, 'utf-8')
    if (slot === 0) {
      napi.sendInput(buffer)
    } else {
      napi.umlTabInput(slot, buffer)
    }
  }

  // JavaScriptProxy entry for xterm.js resize. UML consoles use mconsole
  // winsize; the QEMU serial console keeps the ANSI size sequence.
  tabResize(slot: number, cols: number, rows: number): void {
    if (this.currentEngine() === 'uml') {
      if (slot === 0) {
        napi.umlResize(rows, cols)
      } else {
        napi.umlTabResize(slot, rows, cols)
      }
      return
    }
    const buffer = stringToArrayBuffer('\x1b' + `[8;${rows};${cols}t`, 'utf-8')
    napi.sendInput(buffer)
  }

  // JavaScriptProxy entry for xterm.js OSC title changes.
  onTitle(slot: number, title: string): void {
    const text = title.trim().substring(0, 40)
    if (text.length === 0) {
      return
    }
    this.tabs = this.tabs.map((tab: TerminalTab): TerminalTab => {
      if (tab.slot !== slot || tab.customTitle === true) {
        return tab
      }
      const updated: TerminalTab = { slot: tab.slot, title: text }
      return updated
    })
  }

  private selectTab(slot: number): void {
    if (!this.tabs.some((tab: TerminalTab) => tab.slot === slot)) {
      return
    }
    this.activeSlot = slot
    this.webviewController.runJavaScript(`exports.create(${slot}); exports.activate(${slot})`)
      .catch((err: Error) => {
        hilog.error(DOMAIN, 'WebTerminal', 'select tab failed: %{public}s', JSON.stringify(err))
      })
  }

  private addTab(): void {
    if (!this.canAddTab()) {
      return
    }
    const slot = napi.umlOpenTab()
    if (slot <= 0) {
      this.getUIContext().getPromptAction().showToast({ message: $r('app.string.uml_tab_open_failed') })
      return
    }
    const added: TerminalTab = { slot, title: `Shell ${this.tabs.length + 1}` }
    this.tabs = this.tabs.concat([added])
    this.selectTab(slot)
    this.scrollTabsToEnd()
  }

  private scrollTabsToEnd(): void {
    // New chips are appended at the end; wait for the layout pass so the
    // scroll range includes the chip before scrolling to it.
    setTimeout((): void => {
      this.tabScroller.scrollEdge(Edge.End)
    }, 50)
  }

  private onUmlTabExit(slot: number): void {
    if (slot <= 0 || !this.tabs.some((tab: TerminalTab) => tab.slot === slot)) {
      return
    }
    this.closeTab(slot)
  }

  private closeTab(slot: number): void {
    if (slot === 0) {
      return
    }
    napi.umlCloseTab(slot)
    this.pendingBySlot.delete(slot)
    this.webviewController.runJavaScript(`exports.dispose(${slot})`)
      .catch((err: Error) => {
        hilog.error(DOMAIN, 'WebTerminal', 'dispose tab failed: %{public}s', JSON.stringify(err))
      })
    this.tabs = this.tabs.filter((tab: TerminalTab) => tab.slot !== slot)
    if (this.activeSlot === slot) {
      this.selectTab(this.tabs[this.tabs.length - 1].slot)
      this.scrollTabsToEnd()
    }
  }

  private scheduleRefit(): void {
    if (this.refitTimer !== undefined) {
      clearTimeout(this.refitTimer)
    }
    this.refitTimer = setTimeout(() => {
      this.refitTimer = undefined
      this.webviewController.runJavaScript('exports.refit()')
        .catch((err: Error) => {
          hilog.error(DOMAIN, 'WebTerminal', 'refit failed: %{public}s', JSON.stringify(err))
        })
    }, 100)
  }

  async load(): Promise<void> {
    this.webviewController.runJavaScript('exports.setFocused(true)')
    // Slot 0 keeps the existing single-console bridge (hvc0 or QEMU serial).
    napi.onData((d: ArrayBuffer): void => this.onTabData(0, d))
    if (!this.tabCallbacksRegistered) {
      napi.onUmlTabData((slot: number, d: ArrayBuffer): void => this.onTabData(slot, d))
      napi.onUmlTabExit((slot: number): void => this.onUmlTabExit(slot))
      napi.onUmlTabsReady((slots: number): void => {
        this.umlTabSlots = slots
        this.scheduleRefit()
      })
      // The marker may have arrived before this page registered its callback.
      const slots = napi.getUmlTabs()
      if (slots >= 0) {
        this.umlTabSlots = slots
      }
      this.tabCallbacksRegistered = true
    }
    // Tabs opened before the page finished loading have no xterm instance
    // yet; create them now and show the active one.
    let syncScript = ''
    for (const tab of this.tabs) {
      syncScript += `exports.create(${tab.slot});`
    }
    syncScript += `exports.activate(${this.activeSlot})`
    this.webviewController.runJavaScript(syncScript)
      .catch((err: Error) => {
        hilog.error(DOMAIN, 'WebTerminal', 'tab sync failed: %{public}s', JSON.stringify(err))
      })
    napi.onShutdown((): void => {
      void this.onShutdown()
    })
    const vmStatus = AppStorage.get(appOption.currentEmulatorStatus) as string | undefined
    if (vmStatus === 'ABNORMAL') {
      const message = this.getUIContext().getHostContext()?.resourceManager.getStringByNameSync('pm_status_qmp_connect_failed')
        ?? 'Failed to connect to QMP (please restart app)'
      const text = util.TextEncoder.create('utf-8').encodeInto('\r\n' + message + '\r\n')
      const base64 = new util.Base64Helper().encodeToStringSync(text)
      this.webviewController.runJavaScript(`exports.writeBase64(0, "${base64}", ${this.applicationMode})`)
    }
  }

  // Legacy JavaScriptProxy entry; term.js now calls tabResize with its slot.
  async resize(width: number, height: number): Promise<void> {
    this.tabResize(this.activeSlot, width, height)
  }

  private currentEngine(): string {
    const id = AppStorage.get(appOption.currentRunningEmulator) as string | undefined
    const emulators = (AppStorage.get(appOption.emulators) as Emulator[] | undefined) ?? []
    return emulators.find((it: Emulator) => it.id === id)?.engine ?? 'qemu'
  }

  private onTabData(slot: number, ab: ArrayBuffer): void {
    try {
      let chunks = this.pendingBySlot.get(slot)
      if (chunks === undefined) {
        chunks = []
        this.pendingBySlot.set(slot, chunks)
      }
      chunks.push(new Uint8Array(ab))
      if (this.flushTimeoutID === undefined) {
        this.flushTimeoutID = setTimeout(() => {
          this.flushTabData()
        }, this.FLUSH_INTERVAL)
      }
    } catch (e) {
      hilog.error(DOMAIN, 'WebTerminal', 'onTabData failed: %{public}s', JSON.stringify(e))
    }
  }

  private flushTabData(): void {
    this.flushTimeoutID = undefined
    if (this.pendingBySlot.size === 0) {
      return
    }
    const pending = this.pendingBySlot
    this.pendingBySlot = new Map<number, Uint8Array[]>()
    pending.forEach((chunks: Uint8Array[], slot: number) => {
      this.writeChunks(slot, chunks)
    })
  }

  private writeChunks(slot: number, chunks: Uint8Array[]): void {
    try {
      // 1. 计算总长度
      let totalLength = 0
      for (const chunk of chunks) {
        totalLength += chunk.length
      }

      // 2. 合并所有 Chunk
      const merged = new Uint8Array(totalLength)
      let offset = 0
      for (const chunk of chunks) {
        merged.set(chunk, offset)
        offset += chunk.length
      }

      // 3. 检测清屏信号：合并后的数据以 \x1b[H\x1b[J 的字面量开头
      if (merged.length >= 12 &&
        merged[0] === 0x5C && merged[1] === 0x78 && merged[2] === 0x31 && merged[3] === 0x62 && // \x1b
        merged[4] === 0x5B && merged[5] === 0x48 && // [H
        merged[6] === 0x5C && merged[7] === 0x78 && merged[8] === 0x31 && merged[9] === 0x62 && // \x1b
        merged[10] === 0x5B && merged[11] === 0x4A // [J
      ) {
        const clearCmd = '\\x1b[3J'
        const clearBytes = util.TextEncoder.create('utf-8').encodeInto(clearCmd)
        const clearBase64 = new util.Base64Helper().encodeToStringSync(clearBytes)
        this.webviewController.runJavaScript(`exports.writeBase64(${slot}, "${clearBase64}", ${this.applicationMode})`)
      }

      // 4. 发送合并后的数据
      const base64 = new util.Base64Helper().encodeToStringSync(merged)
      this.webviewController.runJavaScript(`exports.writeBase64(${slot}, "${base64}", ${this.applicationMode})`)
    } catch (e) {
      hilog.error(DOMAIN, 'WebTerminal', 'write tab data failed: %{public}s', JSON.stringify(e))
    }
  }

  private async onShutdown() {
    hilog.info(DOMAIN, 'WebTerminal', 'qemu system exited');
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext
    await context?.terminateSelf()
  }

  getFontSize(): number | null {
    return this.fontSize
  }

  getFontFamily(): string {
    return this.fontFamily
  }

  getCursorShape(): string | null {
    return this.cursorShape
  }

  getCursorBlink(): boolean | null {
    return this.cursorBlink
  }

  getDeviceType(): string {
    return deviceInfo.deviceType;
  }

  onFontSizeChanged() {
    this.webviewController.runJavaScript(`exports.setFontSize(${this.fontSize})`)
  }

  onFontFamilyChanged() {
    // Read directly from AppStorage to ensure we get the updated value
    const family = AppStorage.get<string>(appOption.terminalFontFamily) ?? 'Default';
    hilog.info(DOMAIN, 'WebTerminal', 'onFontFamilyChanged: %{public}s', family);
    // Use JSON.stringify to safely escape any special characters in font name
    this.webviewController.runJavaScript(`exports.setFontFamily(${JSON.stringify(family)})`)
      .catch((err: Error) => {
        hilog.error(DOMAIN, 'WebTerminal', 'setFontFamily failed: %{public}s', JSON.stringify(err));
      })
  }

  onCursorShapeChanged() {
    this.webviewController.runJavaScript(`exports.setCursorShape('${this.cursorShape}')`)
  }

  onCursorBlinkChanged() {
    this.webviewController.runJavaScript(`exports.setCursorBlink(${this.cursorBlink})`)
  }

  getLigatures(): boolean {
    return this.termLigatures
  }

  getItalic(): boolean {
    return this.termItalic
  }

  getBackgroundColor(): string {
    return this.termBgColor
  }

  getBackgroundBlur(): number {
    return this.termBgBlur
  }

  getBackgroundImage(): string {
    return this.backgroundImageDataUrl()
  }

  getUserFonts(): string {
    const fonts = AppStorage.get<UserFont[]>(appOption.terminalUserFonts) ?? []
    const list: UserFontData[] = []
    for (const f of fonts) {
      const data: UserFontData = { name: f.name, dataUrl: fileToDataUrl(f.file) }
      if (data.dataUrl.length > 0) {
        list.push(data)
      }
    }
    return JSON.stringify(list)
  }

  private backgroundImageDataUrl(): string {
    const fileName = AppStorage.get<string>(appOption.terminalBackgroundImage) ?? ''
    if (fileName.length === 0) {
      return ''
    }
    const filesDir = AppStorage.get<string>(appOption.appFilesDir) ?? ''
    return fileToDataUrl(`${filesDir}/terminal_bg/${fileName}`)
  }

  onBgColorChanged() {
    this.webviewController.runJavaScript(`exports.setBackgroundColor(${JSON.stringify(this.termBgColor)})`)
  }

  onBgImageChanged() {
    this.webviewController.runJavaScript(`exports.setBackgroundImage(${JSON.stringify(this.backgroundImageDataUrl())})`)
  }

  onBgBlurChanged() {
    this.webviewController.runJavaScript(`exports.setBackgroundBlur(${this.termBgBlur})`)
  }

  onUserFontsChanged() {
    const json = this.getUserFonts()
    this.webviewController.runJavaScript(`exports.registerUserFonts(${JSON.stringify(json)})`)
  }

  onLigaturesChanged() {
    this.webviewController.runJavaScript(`exports.setLigatures(${this.termLigatures})`)
  }

  onItalicChanged() {
    this.webviewController.runJavaScript(`exports.setItalic(${this.termItalic})`)
  }

  setApplicationMode(mode: boolean) {
    this.applicationMode = mode
    hilog.info(DOMAIN, 'WebTerminal', 'set applicationMode to %{public}s', this.applicationMode);
  }

  // Called from WebView when monospace font detection completes.
  // Receives a JSON array of available monospace font names.
  onAvailableFontsDetected(json: string): void {
    try {
      const fonts: string[] = JSON.parse(json);
      hilog.info(DOMAIN, 'WebTerminal', 'Available monospace fonts: %{public}s', fonts.join(', '));
      AppStorage.setOrCreate(appOption.availableFontFamilies, fonts);
    } catch (e) {
      hilog.error(DOMAIN, 'WebTerminal', 'Failed to parse available fonts: %{public}s', JSON.stringify(e));
    }
  }
}
