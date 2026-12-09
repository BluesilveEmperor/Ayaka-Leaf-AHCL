import { LauncherSkillBus } from '../launcherskill/LauncherSkillBus';
import { SettingsSkillData, settingFailure, settingKeys } from '../launcherskill/SettingsSkillValues';
import { applyNativeTheme } from '../components/AppTheme';
import { common, ConfigurationConstant } from '@kit.AbilityKit';
import { ImmersiveTitleScaffold } from '../components/ImmersiveTitleScaffold'
import { DownloadManager, DownloadTaskView, formatBytes, formatSpeed } from 'commons';
import { runFsRenameProbe, formatReport, FsProbeReport } from 'commons';
import { formatError } from 'commons';
import { AppLogger, LOG_DOMAIN } from 'commons';
import { DeviceProfile, Breakpoint } from 'commons';
import { ThemeColors, ThemeMode, ThemeSelection, resolveTheme, resolveIsDark } from 'commons';
import { runStorageProbe, StorageProbeResult } from 'feature_system';
import { runPhoneStorageProbe, PhoneStorageProbeResult } from 'feature_system';
import { currentThemeSelection } from 'feature_ayakaleaf';

/**
 * DevToolsPage.ets — 开发者工具页面（AHCL 手术版）
 *
 * 主从布局 / 一多适配 / 明暗主题沿用原设计稿 docs/design/devtab.pen：
 *   - 2in1（Breakpoint.LG）：左侧分类工具栏 + 右侧详情/控制台（master-detail 同屏）。
 *   - 窄窗：工具列表 → 点击进入详情（list-detail 两段式，返回先回列表）。
 *
 * AHCL 范围（T078）：native 探针链（ProbeRegistryModel/NativeProbeRegistry）、图形后端
 * 覆盖开关（launch 模块 GraphicsProfile）、GLES/Vulkan/键鼠诊断独立页已随 T077 移除。
 * 本页只保留纯 ArkTS 可跑的诊断：下载引擎 smoke、沙箱 FS 探针、平板/手机存储探针。
 */

// 分类品牌色（明暗皆可读；与 Theme.task* 同调）
const CAT_GRAPHICS = '#14B8A6'; // MetaChips 强调色沿用
const CAT_DIAG = '#F97316';

// 控制台固定深色（终端语义，明暗主题下都用深底）
const CONSOLE_BG = '#0E1117';
const CONSOLE_PANEL = '#161B22';
const CONSOLE_FG = '#C9D3DE';
const CONSOLE_DIM = '#6E7B8A';
const CONSOLE_GREEN = '#3FB950';
const CONSOLE_RED = '#F85149';
const OK_BG = '#102A17';
const ERR_BG = '#2A1213';
const RUN_AMBER = '#D29922';
const MONO = 'monospace';

// 圆角
const R_CARD = 14;
const R_CHIP = 8;

const SIDEBAR_W = 330;

/** 单个工具定义。action: 'run'(executeTest) | 'download' */
interface ToolDef {
  id: string;
  name: string;
  desc: string;
  cat: string;
  color: string;
  action: string;
  runLabel: string;
  route: string;
}

interface ToolGroup {
  name: string;
  color: string;
  tools: ToolDef[];
}

@Entry
@Component
struct DevToolsPage {
  @State testResult: string = '';
  @State isRunning: boolean = false;
  @State statusMsg: string = '就绪';
  @State currentTool: string = 'phoneStorage';
  @State showDetailOnPhone: boolean = false;
  @State breakpoint: Breakpoint = Breakpoint.SM;
  @State groups: ToolGroup[] = [];

  @State theme: ThemeColors = resolveTheme(ThemeMode.SYSTEM, false);
  @StorageProp('topRectHeight') topSafeHeight: number = 0;
  @StorageProp('bottomRectHeight') bottomSafeHeight: number = 0;
  @StorageProp('currentColorMode') @Watch('onColorModeChange') currentColorMode: number = 0;
  /** 同进程主题确认后重建本页快照；不触发业务重载、偏好写入或新的窗口订阅。 */
  @StorageProp('appThemeRevision') @Watch('onColorModeChange') private appThemeRevision: number = 0;

  private context: common.UIAbilityContext = AppStorage.get<common.UIAbilityContext>('uiAbilityContext')!;

  aboutToAppear() {
    this.applyTheme();
    this.breakpoint = DeviceProfile.currentBreakpoint();
    this.groups = this.buildGroups();
  }

  onColorModeChange(): void {
    this.applyTheme();
  }

  private applyTheme() {
    let systemIsDark = (this.currentColorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK);
    const selection: ThemeSelection = currentThemeSelection(this.context);
    let mode = selection.mode;
    this.theme = resolveTheme(mode, resolveIsDark(mode, systemIsDark), selection.accent);
    applyNativeTheme(this.theme);
  }

  private buildGroups(): ToolGroup[] {
    const diag: ToolDef[] = [
      { id: 'download', name: '下载引擎', desc: '下载引擎端到端 smoke test：createTask/start/onProgress/onComplete · 多线程分段 + sha1', cat: '诊断 · 存储', color: CAT_DIAG, action: 'download', runLabel: '', route: '' },
      { id: 'fs', name: '沙箱 FS 探针', desc: 'rename 跨子目录是否 O(1) vs copy+unlink（评估 libraries 迁移方案）', cat: '诊断 · 存储', color: CAT_DIAG, action: 'run', runLabel: '运行 FS 探针（8 项）', route: '' },
      { id: 'storage', name: '存储探针 · 平板', desc: '平板沙箱外存储：Environment.getUserDownloadDir() + 原始路径直写 + native POSIX', cat: '诊断 · 存储', color: CAT_DIAG, action: 'run', runLabel: '运行存储探针', route: '' },
      { id: 'phoneStorage', name: '手机存储探针', desc: '手机沙箱外存储：DocumentViewPicker DOWNLOAD（无弹窗）→ native 裸 POSIX 读写 → 跨重启复用。末行 NATIVE_RW_OK 即可行。', cat: '诊断 · 存储', color: CAT_DIAG, action: 'run', runLabel: '运行手机存储探针', route: '' },
    ];
    return [
      { name: '诊断 · 存储', color: CAT_DIAG, tools: diag },
    ];
  }

  private allTools(): ToolDef[] {
    let out: ToolDef[] = [];
    for (const g of this.groups) {
      for (const t of g.tools) out.push(t);
    }
    return out;
  }

  private toolCount(): number {
    return this.allTools().length;
  }

  private currentToolDef(): ToolDef {
    for (const t of this.allTools()) {
      if (t.id === this.currentTool) return t;
    }
    return this.allTools()[0];
  }

  private isTablet(): boolean {
    return this.breakpoint === Breakpoint.LG;
  }

  private selectTool(t: ToolDef) {
    this.currentTool = t.id;
    this.testResult = '';
    this.statusMsg = '就绪';
    if (!this.isTablet()) this.showDetailOnPhone = true;
  }

  private onBack() {
    if (!this.isTablet() && this.showDetailOnPhone) {
      this.showDetailOnPhone = false;
    } else {
      this.getUIContext().getRouter().back();
    }
  }

  // ==================== 布局 ====================

  /** 保留设备探针的人机交互面，仅为当前前台页提供有界摘要，绝不回报完整控制台。 */
  onPageShow(): void {
    this.applyTheme();
    LauncherSkillBus.bind('diagnosticObservation',this,async (method: string,args: SettingsSkillData): Promise<SettingsSkillData> => {
      if (method !== 'readDiagnosticObservation' || !settingKeys(args,['tool']) || args['tool'] !== 'tools') return settingFailure('toolChanged');
      return {'state':'ready','page':'tools','tool':this.currentTool,'running':this.isRunning,'hasOutput':this.testResult.length>0};
    },(): boolean => AppStorage.get<boolean>('appInForeground') === true);
  }
  onPageHide(): void { LauncherSkillBus.unbind('diagnosticObservation',this); }

  build() {
    Column() {
      // 手机详情返回先退回工具列表；共享按钮只调用原 onBack，不绕过这层状态机。
      ImmersiveTitleScaffold({ title: (!this.isTablet() && this.showDetailOnPhone) ? this.currentToolDef().name : '开发者工具',
        theme: this.theme, topSafeHeight: this.topSafeHeight, surfaceColor: this.theme.bgPrimary,
        onBack: (): void => { this.onBack(); },
        content: (): void => { this.ImmersiveTitleContent1_(); }
      })
    }
    .width('100%').height('100%').backgroundColor(this.theme.bgPrimary)
    .onAreaChange((_o: Area, n: Area) => {
      let w = n.width as number
      if (w > 0) this.breakpoint = DeviceProfile.breakpointOf(w)
    })
  }

  @Builder
  Sidebar() {
    Column() {
      Row({ space: 8 }) {
        Text('⌕').fontSize(15).fontColor(this.theme.textHint)
        Text('筛选工具…').fontSize(13).fontColor(this.theme.textHint)
        Blank()
        Text(this.toolCount().toString()).fontSize(11).fontColor(this.theme.textHint).fontFamily(MONO)
      }
      .width('100%').height(48).padding({ left: 16, right: 16 })
      .border({ width: { bottom: 0.5 }, color: this.theme.divider }).alignItems(VerticalAlign.Center)

      Scroll() {
        Column() {
          ForEach(this.groups, (g: ToolGroup) => {
            this.CatHeader(g)
            ForEach(g.tools, (t: ToolDef) => { this.SidebarRow(t) }, (t: ToolDef) => t.id)
          }, (g: ToolGroup) => g.name)
        }.width('100%').padding({ left: 8, right: 8, bottom: this.bottomSafeHeight + 8 })
      }.layoutWeight(1).width('100%').align(Alignment.Top)
    }
    .width(SIDEBAR_W).height('100%').backgroundColor(this.theme.bgSecondary)
    .border({ width: { right: 0.5 }, color: this.theme.divider })
  }

  @Builder
  CatHeader(g: ToolGroup) {
    Row({ space: 8 }) {
      Circle({ width: 8, height: 8 }).fill(g.color)
      Text(g.name).fontSize(11).fontColor(this.theme.textHint).fontFamily(MONO).fontWeight(FontWeight.Medium).letterSpacing(0.6)
    }
    .width('100%').padding({ left: 12, right: 12, top: 18, bottom: 8 }).alignItems(VerticalAlign.Center)
  }

  @Builder
  SidebarRow(t: ToolDef) {
    Row({ space: 12 }) {
      Circle({ width: 8, height: 8 }).fill(this.currentTool === t.id ? this.theme.primary : t.color)
      Text(t.name).layoutWeight(1).fontSize(15)
        .fontColor(this.currentTool === t.id ? this.theme.actionText : this.theme.textPrimary)
        .fontWeight(this.currentTool === t.id ? FontWeight.Bold : FontWeight.Medium)
      Text('›').fontSize(16).fontColor(this.currentTool === t.id ? this.theme.actionText : this.theme.textHint)
    }
    .width('100%').padding({ left: 12, right: 12, top: 11, bottom: 11 }).borderRadius(R_CHIP)
    .backgroundColor(this.currentTool === t.id ? this.theme.primaryLight : Color.Transparent)
    .alignItems(VerticalAlign.Center)
    .onClick(() => { this.selectTool(t) })
  }

  @Builder
  ToolListView() {
    Scroll() {
      Column() {
        ForEach(this.groups, (g: ToolGroup) => {
          this.CatHeader(g)
          Column() {
            ForEach(g.tools, (t: ToolDef) => { this.ListRow(t) }, (t: ToolDef) => t.id)
          }
          .width('100%').backgroundColor(this.theme.bgCard).borderRadius(R_CARD)
          .margin({ left: 12, right: 12 })
          .clip(true)
        }, (g: ToolGroup) => g.name)
      }.width('100%').padding({ bottom: this.bottomSafeHeight + 16 })
    }.layoutWeight(1).width('100%').align(Alignment.Top)
  }

  @Builder
  ListRow(t: ToolDef) {
    Column() {
      Row({ space: 12 }) {
        Circle({ width: 8, height: 8 }).fill(t.color)
        Column({ space: 3 }) {
          Text(t.name).width('100%').fontSize(15).fontColor(this.theme.textPrimary).fontWeight(FontWeight.Medium)
          Text(t.desc).width('100%').fontSize(12).fontColor(this.theme.textSecondary).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
        Text('›').fontSize(16).fontColor(this.theme.textHint)
      }
      .width('100%').padding({ left: 16, right: 16, top: 14, bottom: 14 }).alignItems(VerticalAlign.Center)
      .onClick(() => { this.selectTool(t) })
    }.width('100%')
  }

  /** 工具长说明按需阅读；只展示当前工具定义，不触发运行或改变控制台状态。 */
  private showToolHelp_(): void {
    this.getUIContext().getPromptAction().showDialog({
      title: this.currentToolDef().name,
      message: this.currentToolDef().desc,
      buttons: [{ text: '关闭', color: this.theme.actionText as string }],
    }).catch((): void => { /* 点击框外或返回仅关闭说明。 */ });
  }

  @Builder
  DetailContent() {
    Column({ space: 18 }) {
      Column({ space: 8 }) {
        Row({ space: 8 }) {
          Circle({ width: 8, height: 8 }).fill(this.currentToolDef().color)
          Text(this.currentToolDef().cat).fontSize(11).fontColor(this.currentToolDef().color)
            .fontFamily(MONO).fontWeight(FontWeight.Medium).letterSpacing(0.6)
          Blank()
          Button('工具说明').height(44).fontSize(13).fontColor(this.theme.actionText)
            .backgroundColor(Color.Transparent).onClick((): void => { this.showToolHelp_(); })
        }.width('100%').alignItems(VerticalAlign.Center)
        // 手机标题已经是工具名；平板保留详情名称以区分同屏的工具目录。
        if (this.isTablet()) {
          Text(this.currentToolDef().name).fontSize(24).fontWeight(FontWeight.Bold).fontColor(this.theme.textPrimary)
        }
      }.width('100%').alignItems(HorizontalAlign.Start)

      if (this.currentTool === 'phoneStorage') {
        this.MetaChips()
      }
      this.ActionArea()
      this.ConsoleView()
    }
    .width('100%').height('100%')
    .padding({ left: 20, right: 20, top: 18, bottom: this.bottomSafeHeight + 18 })
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  MetaChips() {
    Flex({ wrap: FlexWrap.Wrap }) {
      ForEach(['FolderObtain = false', 'FolderAuth = true', '无需 persist / activate', 'FILE_ACCESS_PERSIST'],
        (c: string) => {
          Row() {
            Text(c).fontSize(11).fontColor(c.indexOf('persist / activate') >= 0 ? CAT_GRAPHICS : this.theme.textHint).fontFamily(MONO)
          }
          .padding({ left: 10, right: 10, top: 5, bottom: 5 }).margin({ right: 8, bottom: 8 })
          .backgroundColor(this.theme.bgInput).borderRadius(R_CHIP)
        }, (c: string) => c)
    }.width('100%')
  }

  @Builder
  ActionArea() {
    Row({ space: 10 }) {
      if (this.currentTool === 'download') {
        Button('1. 小文件 ~50KB').type(ButtonType.Capsule).fontSize(13).height(42)
          .fontColor(this.theme.textOnPrimary).backgroundColor(this.theme.primary)
          .enabled(!this.isRunning).onClick(() => { this.runDownloadSmokeTest('small') })
        Button('2. 中文件 ~25MB').type(ButtonType.Capsule).fontSize(13).height(42)
          .fontColor(this.theme.textOnPrimary).backgroundColor(this.theme.primary)
          .enabled(!this.isRunning).onClick(() => { this.runDownloadSmokeTest('medium') })
      } else {
        Button(this.currentToolDef().runLabel).type(ButtonType.Capsule).fontSize(14).height(42)
          .fontColor(this.theme.textOnPrimary).backgroundColor(this.theme.primary)
          .enabled(!this.isRunning).onClick(() => { this.runTool(this.currentToolDef()) })
      }
      Button('清空').type(ButtonType.Capsule).fontSize(14).height(42)
        .fontColor(this.theme.textSecondary).backgroundColor(this.theme.bgInput)
        .enabled(!this.isRunning && this.testResult.length > 0)
        .onClick(() => { this.testResult = ''; this.statusMsg = '就绪' })
      Blank()
      Text(this.statusMsg).fontSize(12).fontColor(this.theme.textHint).fontFamily(MONO).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
    }.width('100%').alignItems(VerticalAlign.Center)
  }

  @Builder
  ConsoleView() {
    Column() {
      Row({ space: 8 }) {
        Text('>_').fontSize(12).fontColor(CONSOLE_DIM).fontFamily(MONO)
        Text('控制台输出 · ' + this.currentToolDef().id).fontSize(11).fontColor(CONSOLE_DIM).fontFamily(MONO)
        Blank()
        Row({ space: 6 }) {
          Circle({ width: 7, height: 7 }).fill(this.statusColor())
          Text(this.statusLabel()).fontSize(11).fontColor(this.statusColor()).fontFamily(MONO).fontWeight(FontWeight.Bold)
        }.padding({ left: 9, right: 9, top: 4, bottom: 4 }).backgroundColor(this.statusBg()).borderRadius(20).alignItems(VerticalAlign.Center)
      }
      .width('100%').height(40).padding({ left: 14, right: 12 })
      .backgroundColor(CONSOLE_PANEL).alignItems(VerticalAlign.Center)

      Scroll() {
        Column({ space: 3 }) {
          if (this.testResult.length === 0) {
            Text('点击「' + this.currentToolDef().runLabel + '」开始（结果同时写入 hilog + 应用日志）')
              .width('100%').fontSize(12).fontColor(CONSOLE_DIM).fontFamily(MONO)
          } else {
            // 结果正文会整份替换；仅用行号会复用捕获旧ln的Text，让新NOT_RUN仍显示旧PASS。
            // 内容变化必须产生新key；行位置只用于区分重复文本/空行，纯展示行重建不持有业务状态。
            ForEach(this.consoleLines(), (ln: string) => {
              Text(ln.length === 0 ? ' ' : ln).width('100%')
                .fontSize(12).lineHeight(18).fontFamily(MONO).fontColor(this.lineColor(ln))
            }, (ln: string, i: number) => i.toString() + ':' + ln)
          }
        }.width('100%').alignItems(HorizontalAlign.Start)
      }.layoutWeight(1).width('100%').align(Alignment.TopStart).padding({ left: 14, right: 14, top: 12, bottom: 12 })
    }
    .layoutWeight(1).width('100%').backgroundColor(CONSOLE_BG).borderRadius(R_CARD).clip(true)
  }

  // ==================== 状态派生（控制台状态胶囊 / 行着色）====================

  private isOk(): boolean {
    if (this.isRunning) return false
    return this.testResult.indexOf('NATIVE_RW_OK') >= 0 || this.testResult.indexOf('✅') >= 0
      || this.testResult.indexOf('成功') >= 0 || this.testResult.indexOf('完成') >= 0
  }

  private isFail(): boolean {
    if (this.isRunning || this.isOk()) return false
    return this.testResult.indexOf('❌') >= 0 || this.testResult.indexOf('失败') >= 0
      || this.testResult.indexOf('FAIL') >= 0 || this.testResult.indexOf('not permitted') >= 0
  }

  private statusLabel(): string {
    if (this.isRunning) return 'RUNNING'
    if (this.isOk()) return 'DONE'
    if (this.isFail()) return 'FAILED'
    return 'IDLE'
  }

  private statusColor(): string {
    if (this.isRunning) return RUN_AMBER
    if (this.isOk()) return CONSOLE_GREEN
    if (this.isFail()) return CONSOLE_RED
    return CONSOLE_DIM
  }

  private statusBg(): string {
    if (this.isOk()) return OK_BG
    if (this.isFail()) return ERR_BG
    return '#1C2230'
  }

  private consoleLines(): string[] {
    return this.testResult.length === 0 ? [] : this.testResult.split('\n')
  }

  private lineColor(ln: string): string {
    if (ln.indexOf('NATIVE_RW_OK') >= 0 || ln.indexOf('✅') >= 0 || ln.indexOf(' OK') >= 0 || ln.indexOf('成功') >= 0) return CONSOLE_GREEN
    if (ln.indexOf('❌') >= 0 || ln.indexOf('FAIL') >= 0 || ln.indexOf('失败') >= 0 || ln.indexOf('异常') >= 0 || ln.indexOf('not permitted') >= 0) return CONSOLE_RED
    if (ln.startsWith('===') || ln.startsWith('0)') || ln.startsWith('1)') || ln.indexOf('设备能力') >= 0) return CONSOLE_DIM
    return CONSOLE_FG
  }

  // ==================== 运行逻辑 ====================

  /**
   * 工具分派（AHCL 版）：native 探针注册表已随 T077 移除，剩三类页面流程
   * （带 picker 与多步流程），download 走 ActionArea 的专用按钮不经此分派。
   */
  private runTool(t: ToolDef) {
    switch (t.id) {
      case 'fs':
        this.runFsProbe(); break
      case 'storage':
        this.runStorageProbeAction(); break
      case 'phoneStorage':
        this.runPhoneStorageProbeAction(); break
      default:
        break
    }
  }

  /** 下载引擎 smoke test：'small'=50KB JSON，'medium'=25MB JAR。 */
  private runDownloadSmokeTest(mode: string) {
    this.isRunning = true
    this.statusMsg = `正在下载测试（${mode}）...`
    let lines: string[] = []
    let appendLine = (s: string) => {
      lines.push(s)
      if (lines.length > 200) lines.shift()
      this.testResult = lines.join('\n')
    }
    appendLine(`[${new Date().toLocaleTimeString()}] 开始 ${mode} 测试`)
    appendLine(`filesDir = ${this.context.filesDir}`)
    let mgr = DownloadManager.instance()
    if (!mgr.isCaBundleInitialized()) {
      appendLine('初始化 CA bundle (抽 rawfile/cacert.pem)...')
      mgr.initializeCaBundle(this.context)
      appendLine(mgr.isCaBundleInitialized() ? '  ✓ CA bundle 就绪' : '  ✗ CA bundle 初始化失败（见 hilog）')
    }
    let targetTaskId = -1
    let listener = (v: DownloadTaskView) => {
      if (v.taskId !== targetTaskId) return
      if (!v.finished) {
        let pct = Math.floor(v.progress * 100)
        let lastLine = lines[lines.length - 1] || ''
        let line = `  ${v.state} ${pct}% ${formatBytes(v.bytesDone)}`
          + (v.bytesTotal > 0 ? `/${formatBytes(v.bytesTotal)}` : '')
          + ` @${formatSpeed(v.speedBps)} threads=${v.activeThreads}`
          + ` file=${v.filesDone}/${v.filesTotal}`
        if (!lastLine.startsWith('  ')) {
          lines.push(line)
        } else {
          lines[lines.length - 1] = line
        }
        this.testResult = lines.join('\n')
      } else {
        if (v.success) {
          appendLine(`[${new Date().toLocaleTimeString()}] ✅ 成功`)
          appendLine(`  已完成文件: ${v.filesDone}/${v.filesTotal}`)
          appendLine(`  总下载: ${formatBytes(v.bytesDone)}`)
          appendLine(`  用时: ${((v.finishedAt - v.createdAt) / 1000).toFixed(1)}s`)
          appendLine(`  保存位置: ${v.currentFile || '(见 filesDir)'}`)
        } else {
          appendLine(`[${new Date().toLocaleTimeString()}] ❌ 失败`)
          appendLine(`  错误类型: ${v.errorKind}`)
          appendLine(`  错误详情: ${v.errorMessage}`)
        }
        this.statusMsg = v.success ? '下载测试完成!' : '下载测试失败'
        this.isRunning = false
        mgr.removeListener(listener)
      }
    }
    mgr.addListener(listener)
    try {
      targetTaskId = mode === 'small' ? mgr.runSmokeTestSmall(this.context.filesDir) : mgr.runSmokeTestMedium(this.context.filesDir)
      appendLine(`taskId = ${targetTaskId}`)
    } catch (error) {
      appendLine(`❌ 启动异常: ${formatError(error)}`)
      this.statusMsg = '测试启动失败'
      this.isRunning = false
      mgr.removeListener(listener)
      AppLogger.error('DL_SMOKE', 'download smoke test error', error, LOG_DOMAIN)
    }
  }

  /** 沙箱 FS 探针。 */
  private runFsProbe() {
    this.isRunning = true
    this.statusMsg = '正在运行 FS 探针（可能需 5~20 秒）...'
    this.testResult = '⏳ 探针启动中...\n  - 在 filesDir/sandbox-probe-<sid>/ 下创建临时目录\n  - 顺序执行 8 项测试（含 50MB 文件 rename 与 copy 对比）\n  - 完成后自动清理\n'
    runFsRenameProbe(this.context.filesDir)
      .then((report: FsProbeReport) => {
        this.testResult = formatReport(report)
        this.statusMsg = 'FS 探针完成!'
        this.isRunning = false
        AppLogger.info('FS_PROBE', `Probe completed, ${report.tests.length} tests`, LOG_DOMAIN)
      })
      .catch((e: Error) => {
        this.testResult = '❌ 探针异常: ' + (e && e.message ? e.message : formatError(e))
        this.statusMsg = 'FS 探针失败!'
        this.isRunning = false
        AppLogger.error('FS_PROBE', 'Probe failed', e, LOG_DOMAIN)
      })
  }

  /** 平板沙箱外存储探针。 */
  private runStorageProbeAction() {
    this.isRunning = true
    this.statusMsg = '正在运行存储探针...'
    this.testResult = '⏳ 探针启动中（请在弹窗里允许权限）...\n'
    runStorageProbe(this.context)
      .then((res: StorageProbeResult) => {
        this.testResult = res.report
        this.statusMsg = '存储探针完成: ' + res.verdict
        this.isRunning = false
        AppLogger.info('STORAGE_PROBE', `verdict=${res.verdict}`, LOG_DOMAIN)
      })
      .catch((e: Error) => {
        this.testResult = '❌ 探针异常: ' + formatError(e)
        this.statusMsg = '存储探针失败'
        this.isRunning = false
        AppLogger.error('STORAGE_PROBE', 'storage probe error', e, LOG_DOMAIN)
      })
  }

  /** 手机沙箱外存储探针（picker DOWNLOAD + native POSIX + 跨重启）。 */
  private runPhoneStorageProbeAction() {
    this.isRunning = true
    this.statusMsg = '正在运行手机存储探针...'
    this.testResult = '⏳ 探针启动中（picker DOWNLOAD 模式应无弹窗直接返回）...\n'
    runPhoneStorageProbe(this.context)
      .then((res: PhoneStorageProbeResult) => {
        this.testResult = res.report
        this.statusMsg = '手机存储探针完成: ' + res.verdict
        this.isRunning = false
        AppLogger.info('PHONE_STORAGE_PROBE', `verdict=${res.verdict}`, LOG_DOMAIN)
      })
      .catch((e: Error) => {
        this.testResult = '❌ 探针异常: ' + formatError(e)
        this.statusMsg = '手机存储探针失败'
        this.isRunning = false
        AppLogger.error('PHONE_STORAGE_PROBE', 'phone storage probe error', e, LOG_DOMAIN)
      })
  }

  /** 保留原正文的父组件状态与业务回调；具名content只转调此真正@Builder，避免this漂移。 */
  @Builder
  private ImmersiveTitleContent1_() {
      if (this.isTablet()) {
        Row() {
          this.Sidebar()
          Column() { this.DetailContent() }.layoutWeight(1).height('100%')
        }.width('100%').layoutWeight(1).alignItems(VerticalAlign.Top)
      } else {
        if (this.showDetailOnPhone) {
          Column() { this.DetailContent() }.layoutWeight(1).width('100%')
        } else {
          this.ToolListView()
        }
      }
      }
}
