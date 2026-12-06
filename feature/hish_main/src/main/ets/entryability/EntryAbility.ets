import { AbilityConstant, ConfigurationConstant, UIAbility, Want, bundleManager } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window, KeyboardAvoidMode, PromptAction, UIContext } from '@kit.ArkUI';
import common from '@ohos.app.ability.common';
import preference from '@ohos.data.preferences';
import fs from '@ohos.file.fs';
import { deviceInfo } from '@kit.BasicServicesKit';
import napi from 'libhish_main.so';
import appOption, { CursorShape, UserFont, savePreference } from '../model/appOption'
import { startVm } from '../lib/startVm';
import { defaultEmulator, defaultUmlEmulator, defaultRootfs, Emulator, RootFilesystem } from '../model/Emulator';
import { util } from '@kit.ArkTS';
import { fileUri, picker } from '@kit.CoreFileKit';
import { backgroundRunningManager } from '../lib/backgroundRunningManager';
import { inferImageFormat } from '../lib/nativeImage';

const DOMAIN = 0x0000;

interface StartResult {
  portsSkipped: number[]
  vmStarted: boolean
}

/**
 * 获取一个未被占用的随机端口 (用于 VNC WebSocket)
 * @param min 最小端口号 (包含)
 * @param max 最大端口号 (包含)
 * @returns 可用端口号，如果找不到则返回 undefined
 */
function getFreeVncPort(min: number, max: number): number | undefined {
  const range = max - min + 1;
  const maxAttempts = 100; // 最大尝试次数

  for (let i = 0; i < maxAttempts; i++) {
    const port = min + Math.floor(Math.random() * range);
    if (!napi.checkPortUsed(port)) {
      return port;
    }
  }

  hilog.warn(DOMAIN, 'testTag', 'Could not find a free VNC port after %{public}d attempts', maxAttempts);
  return undefined;
}

export default class EntryAbility extends UIAbility {
  private showUmlEngineNotice = false

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_DARK);
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onCreate');
  }

  onDestroy(): void {
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onDestroy');
  }

  async onWindowStageCreate(windowStage: window.WindowStage): Promise<void> {
    // Main window is created, set main page for this ability
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onWindowStageCreate');

    const bundleInfo =
      await bundleManager.getBundleInfoForSelf(bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION)
    AppStorage.setOrCreate('bundleInfo', bundleInfo)

    const appContext = this.context.getApplicationContext();

    await this.loadPreferences(appContext);

    await this.extractKernelAndRootFilesystem(appContext);

    windowStage.loadContent('pages/Index', async (err) => {
      if (err.code) {
        hilog.error(DOMAIN, 'testTag', 'Failed to load the content. Cause: %{public}s', JSON.stringify(err));
        return;
      }
      hilog.info(DOMAIN, 'testTag', 'Succeeded in loading the content.');

      const mainWindow = windowStage.getMainWindowSync();
      const uiContext = mainWindow.getUIContext();
      uiContext.setKeyboardAvoidMode(KeyboardAvoidMode.RESIZE);
      mainWindow.setWindowKeepScreenOn(AppStorage.get(appOption.keepScreenOn) as boolean);

      AppStorage.setOrCreate('mainWindow', mainWindow)

      if (canIUse('SystemCapability.Window.SessionManager')
        && deviceInfo.deviceType === '2in1') {
        mainWindow.setWindowDecorVisible(false);
        mainWindow.setWindowDecorHeight(48);
      }

      await this.prepareForSharedFolder(appContext)
      const result = this.startDefaultEmulator()

      this.promptRootVdaMessage(uiContext)
      this.promptPortUsedMessage(uiContext, result.portsSkipped)
      this.promptVmStartFailedMessage(uiContext, result.vmStarted)
      this.promptUmlEngineNotice(uiContext)
      this.startRunInBackground(uiContext)
    });
  }

  async prepareForSharedFolder(appContext: common.ApplicationContext) {

    const sharedGuest = '/mnt/share'

    const documentViewPicker = new picker.DocumentViewPicker()
    let documentSaveResult = await documentViewPicker.save({ pickerMode: picker.DocumentPickerMode.DOWNLOAD })
    const sharedHost = new fileUri.FileUri(documentSaveResult[0]).path + '/'

    //  曾经使用 oldSharedHost 作为共享文件夹，现将内容迁移到新的 sharedHost
    const oldSharedHost = appContext.filesDir + '/' + 'share'
    await this.moveToNewSharedFolder(oldSharedHost, sharedHost);

    AppStorage.setOrCreate(appOption.sharedHost, sharedHost)
    AppStorage.setOrCreate(appOption.sharedGuest, sharedGuest)
  }

  private startDefaultEmulator(): StartResult {

    const appTempDir = AppStorage.get(appOption.appTempDir)!!

    const emulatorToStart = this.getEmulatorToStart();

    const cpuCount = emulatorToStart.cpu;
    const memSize = emulatorToStart.memory;
    const rootVda = emulatorToStart.rootVda;
    const rootFilesystem = emulatorToStart.rootFilesystem
    const sharedFolderReadonly = emulatorToStart.sharedFolderReadonly
    const portMappingRaw = emulatorToStart.portMapping
    const init = emulatorToStart.init

    const sharedFolder = AppStorage.get(appOption.sharedHost) as string

    const vmBaseDir = AppStorage.get(appOption.vmBaseDir) as string
    const kernelFile = AppStorage.get(appOption.kernel) as string
    const appFilesDir = AppStorage.get(appOption.appFilesDir) as string

    const portUsed = portMappingRaw.map((it): number => it.host!!).filter((p): boolean => napi.checkPortUsed(p))
    const portMapping = portMappingRaw.filter((it): boolean => portUsed.indexOf(it.host!!) < 0)

    hilog.info(DOMAIN, 'testTag', 'host port %{public}s of PortMapping is used by others', portUsed)
    AppStorage.setOrCreate(appOption.portUsedByOthers, portUsed)

    hilog.info(DOMAIN, 'testTag', 'startVM with cpu: %{public}d, mem: %{public}dMB, portMapping: %{public}s',
      cpuCount, memSize, portMapping)

    const serialUnixSocket = appTempDir + '/serial_socket'
    const qmpUnixSocket = appTempDir + '/qmp_socket'
    const qgaUnixSocket = appTempDir + '/qga_socket'

    AppStorage.setOrCreate(appOption.currentRunningEmulator, emulatorToStart.id)

    // 读取 VNC 启用配置
    const vncEnabled = AppStorage.get<boolean>(appOption.vncEnabled)!!
    const vncPortMode = AppStorage.get<string>(appOption.vncPortMode) ?? 'local'
    const vncPort = AppStorage.get<number>(appOption.vncPort) ?? 5900

    const vmStarted = startVm({
      baseDir: vmBaseDir,
      cpu: cpuCount,
      memory: memSize,
      portMapping: portMapping,
      kernel: kernelFile,
      rootVda,
      rootFilesystem,
      sharedFolder,
      serialUnixSocket,
      sharedFolderReadonly,
      init,
      qmpUnixSocket,
      qgaUnixSocket,
      vncEnabled,
      vncPortMode,
      vncPort,
      engine: emulatorToStart.engine ?? 'qemu',
      builtinImage: emulatorToStart.builtinImage,
      emulatorId: emulatorToStart.id,
      filesDir: appFilesDir,
      cacheDir: appTempDir as string
    })

    if (vmStarted) {
      AppStorage.setOrCreate(appOption.currentEmulatorStatus, 'RUNNING')
    } else {
      AppStorage.set(appOption.currentRunningEmulator, undefined)
      AppStorage.setOrCreate(appOption.currentEmulatorStatus, 'ABNORMAL')
      hilog.error(DOMAIN, 'testTag', 'VM failed to start: qemu runtime is unavailable')
    }

    return { portsSkipped: portUsed, vmStarted }
  }

  private getEmulatorToStart() {
    const temporaryStart: string | undefined = AppStorage.get(appOption.temporaryStartEmulator) as string;
    const defaultStart: string | undefined = temporaryStart || AppStorage.get(appOption.defaultStartEmulator) as string;
    const emulators = AppStorage.get(appOption.emulators) as Emulator[];
    const emulatorToStart = emulators.find(it => it.id === defaultStart)!!;
    return emulatorToStart;
  }

  private async loadPreferences(appContext: common.ApplicationContext) {

    const appTempDir: string = appContext.tempDir;
    const appFilesDir: string = appContext.filesDir;
    AppStorage.setOrCreate(appOption.appTempDir, appTempDir)
    AppStorage.setOrCreate(appOption.appFilesDir, appFilesDir)

    // 上次安装留下的资源文件用于区分全新安装与升级安装；此时本次的资源
    // 尚未解压（extractKernelAndRootFilesystem 在 loadPreferences 之后）。
    const previousInstall =
      fs.accessSync(appFilesDir + '/vm/kernel_aarch64', fs.AccessModeType.EXIST) ||
      fs.accessSync(appFilesDir + '/roots/rootfs_aarch64.qcow2', fs.AccessModeType.EXIST)

    defaultRootfs.path = defaultRootfs.path.startsWith('/')
      ? defaultRootfs.path
      : appFilesDir + '/' + defaultRootfs.path
    defaultEmulator.rootFilesystem = defaultEmulator.rootFilesystem.startsWith('/')
      ? defaultEmulator.rootFilesystem
      : appFilesDir + '/' + defaultEmulator.rootFilesystem

    const appPref: preference.Preferences = await preference.getPreferences(appContext, appOption.preferenceName);

    const umlEngineNoticeShown = await appPref.get(appOption.umlEngineNoticeShown, false) as boolean
    // 加载 worker 只用于为全新安装选择初始引擎或判断是否提示升级用户；
    // 已提示过的升级安装不需要加载。
    const umlAvailable = !previousInstall || !umlEngineNoticeShown ? napi.isUmlAvailable() : false
    // 全新安装的初始模拟器使用 User mode 引擎；升级安装保留原有默认模拟器。
    const initialEmulator = previousInstall || !umlAvailable ? defaultEmulator : defaultUmlEmulator

    const temporaryStart = await this.getAndClearTemporaryStartEmulator(appPref)
    if (temporaryStart) {
      AppStorage.setOrCreate(appOption.temporaryStartEmulator, temporaryStart)
    }

    const keepScreenOn = await appPref.get(appOption.keepScreenOn, false) as boolean;
    AppStorage.setOrCreate(appOption.keepScreenOn, keepScreenOn);
    const showVirtKey = await appPref.get(appOption.showVirtKey, true) as boolean;
    AppStorage.setOrCreate(appOption.showVirtKey, showVirtKey);
    const runningInBackground = await appPref.get(appOption.runningInBackground, false) as boolean;
    AppStorage.setOrCreate(appOption.runningInBackground, runningInBackground);
    const displayStatusBar = await appPref.get(appOption.displayStatusBar, false) as boolean;
    AppStorage.setOrCreate(appOption.displayStatusBar, displayStatusBar);
    const terminalFontSize = await appPref.get(appOption.terminalFontSize, this.getDefaultTerminalFontSize()) as number;
    AppStorage.setOrCreate(appOption.terminalFontSize, terminalFontSize);
    const terminalFontFamily = await appPref.get(appOption.terminalFontFamily, 'Default') as string;
    AppStorage.setOrCreate(appOption.terminalFontFamily, terminalFontFamily);
    const terminalCursorShape = await appPref.get(appOption.terminalCursorShape, 'BLOCK') as CursorShape;
    AppStorage.setOrCreate(appOption.terminalCursorShape, terminalCursorShape);
    const terminalCursorBlink = await appPref.get(appOption.terminalCursorBlink, false) as boolean;
    AppStorage.setOrCreate(appOption.terminalCursorBlink, terminalCursorBlink);
    const terminalLigatures = await appPref.get(appOption.terminalLigatures, false) as boolean;
    AppStorage.setOrCreate(appOption.terminalLigatures, terminalLigatures);
    const terminalItalic = await appPref.get(appOption.terminalItalic, true) as boolean;
    AppStorage.setOrCreate(appOption.terminalItalic, terminalItalic);
    const terminalBackgroundColor = await appPref.get(appOption.terminalBackgroundColor, '#000000') as string;
    AppStorage.setOrCreate(appOption.terminalBackgroundColor, terminalBackgroundColor);
    const terminalBackgroundImage = await appPref.get(appOption.terminalBackgroundImage, '') as string;
    AppStorage.setOrCreate(appOption.terminalBackgroundImage, terminalBackgroundImage);
    const terminalBackgroundBlur = await appPref.get(appOption.terminalBackgroundBlur, 0) as number;
    AppStorage.setOrCreate(appOption.terminalBackgroundBlur, terminalBackgroundBlur);
    const terminalUserFonts =
      JSON.parse(await appPref.get(appOption.terminalUserFonts, '[]') as string) as UserFont[];
    AppStorage.setOrCreate(appOption.terminalUserFonts, terminalUserFonts);
    const vncEnabled = await appPref.get(appOption.vncEnabled, false) as boolean;
    AppStorage.setOrCreate(appOption.vncEnabled, vncEnabled);
    const vncPortMode = await appPref.get(appOption.vncPortMode, 'local') as string;
    AppStorage.setOrCreate(appOption.vncPortMode, vncPortMode);
    const vncPort = await appPref.get(appOption.vncPort, 5900) as number;
    AppStorage.setOrCreate(appOption.vncPort, vncPort);

    const defaultStart = await appPref.get(appOption.defaultStartEmulator, undefined) as (string | undefined)
    AppStorage.setOrCreate(appOption.defaultStartEmulator, defaultStart || initialEmulator.id)

    const emulators =
      JSON.parse(await appPref.get(appOption.emulators, JSON.stringify([initialEmulator])) as string) as Emulator[]
    // 旧版本持久化数据没有 engine 字段，缺省补 'qemu'
    emulators.forEach((it: Emulator) => {
      if (it.engine === undefined || it.engine === '') {
        it.engine = 'qemu'
      }
    })
    AppStorage.setOrCreate(appOption.emulators, emulators)
    // 存量用户升级后首次启动提示一次；全新安装已默认使用 User mode 引擎，
    // 同样标记为已提示，避免第二次启动被当成升级安装。全新安装的初始
    // 模拟器写入持久化，否则第二次启动会按升级安装切回 QEMU。升级用户
    // 的标记在对话框确认后写入，避免提示未显示就被消耗。
    this.showUmlEngineNotice = previousInstall && umlAvailable && !umlEngineNoticeShown
    if (!previousInstall) {
      await appPref.put(appOption.emulators, JSON.stringify(emulators))
      await appPref.put(appOption.defaultStartEmulator, initialEmulator.id)
      await appPref.put(appOption.umlEngineNoticeShown, true)
      await appPref.flush()
    }
    const rootFilesystems =
      JSON.parse(await appPref.get(appOption.rootFilesystems,
        JSON.stringify([defaultRootfs])) as string) as RootFilesystem[]
    let formatAdded = false
    rootFilesystems.forEach((it: RootFilesystem) => {
      if (!it.format) {
        it.format = inferImageFormat(it.path) ?? 'qcow2'
        formatAdded = true
      }
    })
    if (formatAdded) {
      await appPref.put(appOption.rootFilesystems, JSON.stringify(rootFilesystems))
      await appPref.flush()
    }
    AppStorage.setOrCreate(appOption.rootFilesystems, rootFilesystems)
  }

  private async extractKernelAndRootFilesystem(appContext: common.ApplicationContext): Promise<void> {

    const filesDir = AppStorage.get(appOption.appFilesDir)!!

    hilog.info(DOMAIN, 'testTag',
      'extractResourcesForVM, filesDir: %{public}s, tempDir: %{public}s',
      appContext.filesDir, appContext.tempDir);

    const vmBaseDir = filesDir + "/vm";
    const rootfsBaseDir = filesDir + "/roots";

    AppStorage.setOrCreate(appOption.vmBaseDir, vmBaseDir)
    AppStorage.setOrCreate(appOption.rootfsBaseDir, rootfsBaseDir)
    AppStorage.setOrCreate(appOption.kernel, vmBaseDir + '/kernel_aarch64')

    if (!fs.accessSync(vmBaseDir, fs.AccessModeType.EXIST)) {
      fs.mkdirSync(vmBaseDir);
    }
    if (!fs.accessSync(rootfsBaseDir, fs.AccessModeType.EXIST)) {
      fs.mkdirSync(rootfsBaseDir);
    }

    const appPref: preference.Preferences = await preference.getPreferences(appContext, appOption.preferenceName);
    const lastResourceVersion = await appPref.get(appOption.lastResourceVersion, undefined) as number | undefined
    const bundleInfo = AppStorage.get('bundleInfo') as bundleManager.BundleInfo
    const forceOverride = lastResourceVersion === undefined
      || lastResourceVersion !== bundleInfo.versionCode
      || bundleInfo.name.startsWith('dev.hackeris')
    this.extractVmResourceFile(appContext, 'vm/rootfs_aarch64.qcow2', 'roots/rootfs_aarch64.qcow2', forceOverride);
    this.extractVmResourceFile(appContext, 'vm/kernel_aarch64', 'vm/kernel_aarch64', forceOverride);
    this.extractVmResourceFile(appContext, 'vm/efi-virtio.rom', 'vm/efi-virtio.rom', forceOverride);
    // UML 引擎资产（rawfile 缺失时跳过；extent 容器由应用首启物化成 128 GiB 稀疏盘）
    this.extractVmResourceFile(appContext, 'vm/uml/hish-alpine.extents.gz',
      'vm/uml/hish-alpine.extents.gz', forceOverride);
    this.extractVmResourceFile(appContext, 'vm/uml/hish-debian.extents.gz',
      'vm/uml/hish-debian.extents.gz', forceOverride);

    // 确保 keymaps 目录存在
    const keymapsDir = vmBaseDir + '/keymaps';
    if (!fs.accessSync(keymapsDir, fs.AccessModeType.EXIST)) {
      fs.mkdirSync(keymapsDir);
    }
    // 尝试提取到 vm/keymaps/en-us (标准路径)
    this.extractVmResourceFile(appContext, 'vm/keymaps/en-us', 'vm/keymaps/en-us', forceOverride);
    // 同时提取到 vm/en-us (备用路径)
    this.extractVmResourceFile(appContext, 'vm/keymaps/en-us', 'vm/en-us', forceOverride);

    // 验证文件是否存在及大小
    const keymapPath = vmBaseDir + '/keymaps/en-us';
    const keymapPath2 = vmBaseDir + '/en-us';
    try {
      const stat1 = fs.statSync(keymapPath);
      hilog.info(DOMAIN, 'testTag', 'Keymap check - %{public}s: EXISTS, size=%{public}d', keymapPath, stat1.size);
    } catch (e) {
      hilog.error(DOMAIN, 'testTag', 'Keymap check - %{public}s: MISSING or ERROR: %{public}s', keymapPath, JSON.stringify(e));
    }
    try {
      const stat2 = fs.statSync(keymapPath2);
      hilog.info(DOMAIN, 'testTag', 'Keymap check - %{public}s: EXISTS, size=%{public}d', keymapPath2, stat2.size);
    } catch (e) {
      hilog.error(DOMAIN, 'testTag', 'Keymap check - %{public}s: MISSING or ERROR: %{public}s', keymapPath2, JSON.stringify(e));
    }
    await appPref.put(appOption.lastResourceVersion, bundleInfo.versionCode)
    await appPref.flush()

    const defaultStartEmulator = AppStorage.get(appOption.defaultStartEmulator)!! as string
    if (defaultStartEmulator === defaultEmulator.id) {
      this.extractVmResourceFile(appContext, 'vm/rootfs_aarch64.qcow2', defaultEmulator.rootFilesystem);
    }
  }

  private extractVmResourceFile(appContext: common.ApplicationContext, filename: string, toFileName: string,
    forceOverride?: boolean) {
    const filesDir = AppStorage.get(appOption.appFilesDir)!!
    const filePath = toFileName.startsWith('/') ? toFileName : (filesDir + "/" + toFileName);
    if (!fs.accessSync(filePath, fs.AccessModeType.EXIST) || forceOverride) {
      try {
        let value: Uint8Array = appContext.resourceManager.getRawFileContentSync(filename);
        // 资源位于 vm/uml 这类子目录时，父目录尚未创建，openSync 会以 ENOENT 失败
        const parentDir = filePath.substring(0, filePath.lastIndexOf('/'));
        if (!fs.accessSync(parentDir, fs.AccessModeType.EXIST)) {
          fs.mkdirSync(parentDir);
        }
        // TRUNC drops the bytes of a larger previous copy; without it a
        // smaller update would leave the old tail behind.
        let file = fs.openSync(filePath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
        fs.writeSync(file.fd, value.buffer);
        fs.closeSync(file);
        hilog.info(DOMAIN, 'testTag', 'Extract resource file: %{public}s', filePath);
      } catch (e) {
        hilog.warn(DOMAIN, 'testTag',
          'Failed to extract resource %{public}s to %{public}s: %{public}s',
          filename, filePath, JSON.stringify(e))
      }
    }
  }

  onWindowStageDestroy(): void {
    // Main window is destroyed, release UI related resources
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onWindowStageDestroy');
  }

  async onForeground() {
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onForeground');

    const runningInBackground = AppStorage.get(appOption.runningInBackground) as boolean || false
    if (runningInBackground) {
      await backgroundRunningManager.stopBackground(this.context)
    }
  }

  async onBackground() {
    // Ability has back to background
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onBackground');
    const runningInBackground = AppStorage.get(appOption.runningInBackground) as boolean || false
    if (runningInBackground) {
      const success = await backgroundRunningManager.startBackground(this.context)
      if (!success) {
        const window = AppStorage.get('mainWindow')!! as window.Window
        window.getUIContext().getPromptAction().showToast({
          message: $r('app.string.failed_to_force_background'),
          duration: 3000
        })
      }
    }
  }

  private async getAndClearTemporaryStartEmulator(appPref: preference.Preferences) {
    const temporaryStart = await appPref.get(appOption.temporaryStartEmulator, undefined) as string | undefined;
    appPref.deleteSync(appOption.temporaryStartEmulator);
    appPref.flush();
    return temporaryStart;
  }

  private getDefaultTerminalFontSize(): number {
    if (deviceInfo.deviceType === 'phone'
      || deviceInfo.deviceType === 'default') {
      return 11;
    } else if (deviceInfo.deviceType === 'tablet') {
      return 13;
    }
    return 15;
  }

  private promptPortUsedMessage(uiContext: UIContext, portSkipped: number[]) {
    const promptFormat = uiContext.getHostContext()?.resourceManager.getStringByNameSync('port_used_prompt');
    if (portSkipped.length > 0) {
      try {
        const ports = portSkipped.map(i => i.toString()).join(',');
        const prompt = util.format(promptFormat, ports);
        const promptAction: PromptAction = uiContext.getPromptAction();
        promptAction.showToast({
          message: prompt,
          duration: 5000
        });
      } catch (e) {
        hilog.error(DOMAIN, 'testTag', 'showToast error: %{public}s', JSON.stringify(e));
      }
    }
  }

  private promptVmStartFailedMessage(uiContext: UIContext, vmStarted: boolean) {
    if (vmStarted) {
      return
    }
    try {
      const promptAction: PromptAction = uiContext.getPromptAction();
      const message = uiContext.getHostContext()?.resourceManager.getStringByNameSync('pm_status_qmp_connect_failed');
      promptAction.showToast({
        message,
        duration: 8000
      });
    } catch (e) {
      hilog.error(DOMAIN, 'testTag', 'showToast error: %{public}s', JSON.stringify(e));
    }
  }

  private promptRootVdaMessage(uiContext: UIContext) {
    const emulatorToStart = this.getEmulatorToStart();
    if (emulatorToStart.rootVda
      && emulatorToStart.rootVda.startsWith('/dev/vda')) {
      try {
        const promptFormat = uiContext.getHostContext()?.resourceManager.getStringByNameSync('root_outdated_prompt');
        const prompt = util.format(promptFormat, emulatorToStart.rootVda)
        const promptAction: PromptAction = uiContext.getPromptAction();
        promptAction.showToast({
          message: prompt,
          duration: 10000
        });
      } catch (e) {
        hilog.error(DOMAIN, 'testTag', 'showToast error: %{public}s', JSON.stringify(e));
      }
    }
  }

  private promptUmlEngineNotice(uiContext: UIContext) {
    if (!this.showUmlEngineNotice) {
      return
    }
    this.showUmlEngineNotice = false
    try {
      const promptAction: PromptAction = uiContext.getPromptAction();
      promptAction.showDialog({
        title: $r('app.string.uml_engine_notice_title'),
        message: $r('app.string.uml_engine_notice_message'),
        buttons: [
          { text: $r('app.string.btn_got_it'), color: '#007DFF' }
        ]
      }).then(() => {
        savePreference(appOption.umlEngineNoticeShown, true, uiContext)
      })
        .catch((err: Error) => {
          hilog.error(DOMAIN, 'testTag', 'showDialog error: %{public}s', JSON.stringify(err));
        })
    } catch (e) {
      hilog.error(DOMAIN, 'testTag', 'showDialog error: %{public}s', JSON.stringify(e));
    }
  }

  private async moveToNewSharedFolder(oldSharedHost: string, sharedHost: string) {
    try {
      if (await fs.access(oldSharedHost, fs.AccessModeType.EXIST)) {
        const dirEntries = await fs.listFile(oldSharedHost, { recursion: false });
        if (dirEntries.length > 0) {
          for (let i = 0; i < dirEntries.length; i++) {
            const entry = dirEntries[i];
            const src: string = [oldSharedHost, entry].join('/')
            const dst: string = [sharedHost, entry].join('/')
            const s = await fs.stat(src)
            if (s.isFile()) {
              await fs.moveFile(src, dst)
            } else if (s.isDirectory()) {
              await fs.moveDir(src, sharedHost, 2)
            }
          }
        }
      }
    } catch (e) {
      hilog.warn(DOMAIN, 'testTag', '迁移共享文件夹失败: %{public}s', JSON.stringify(e))
    }
  }

  private async startRunInBackground(uiContext: UIContext) {
    try {
      const runInBackground = AppStorage.get(appOption.runningInBackground) as boolean
      if (runInBackground) {
        await backgroundRunningManager.grantLocationPermission(uiContext.getHostContext() as common.UIAbilityContext)
      }
    } catch (e) {
      uiContext.getPromptAction().showToast({
        message: $r('app.string.failed_to_force_background'),
        duration: 3000
      })
    }
  }
}
