/**
 * SoftwareUpdatePage.ets — 软件更新页（T078 重写）。
 *
 * 旧版承载华为开发者账号面板、本地 HAP 选择与官方签名核对、SideloadUpdateService
 * 自更新事务恢复等侧载自更新链，已随 US0 native/sideload 域删除。AHCL 的应用本体
 * 更新沿用现有 update.json 体系（spec US0）：本页只保留
 *   - 更新通道选择（稳定 / 预览，含开发者版显式退出）；
 *   - 检查更新（UpdateChecker，24h 节流与红点事实由 Index 启动检查维护）；
 *   - 候选卡（版本、日期、体积、结构化更新说明）；
 *   - 「前往 GitHub」引导下载——应用内不再签名/安装 HAP。
 * store 轨整页只显示应用市场说明。
 */
import { applyNativeTheme } from '../components/AppTheme';
import { common, ConfigurationConstant, Want } from '@kit.AbilityKit';
import { ImmersiveTitleScaffold } from '../components/ImmersiveTitleScaffold';
import {
  APP_VERSION, AppIconName, DistributionPolicy, ThemeColors, ThemeMode, ThemeSelection,
  resolveTheme, resolveIsDark, formatBytes,
} from 'commons';
import {
  SettingsGroup, SettingsValueRow, SettingsDivider, SettingsHint,
} from '../components/SettingsPrimitives';
import { currentThemeSelection } from 'feature_ayakaleaf';
import { PreferenceManager } from 'feature_system';
import { UpdateChecker, UpdateManifest, UpdateNoteEntry } from 'update';
import { ProductBuildProfile } from 'entry/ProductBuildProfile';

@Entry
@Component
struct SoftwareUpdatePage {
  @State private theme: ThemeColors = resolveTheme(ThemeMode.SYSTEM, false);
  @StorageProp('topRectHeight') private topSafe: number = 0;
  @StorageProp('bottomRectHeight') private bottomSafe: number = 0;
  @StorageProp('currentColorMode') @Watch('applyTheme') private colorMode: number = 0;
  /** 同进程主题确认后重建本页快照；不触发业务重载、偏好写入或新的窗口订阅。 */
  @StorageProp('appThemeRevision') @Watch('applyTheme') private appThemeRevision: number = 0;
  @State private channel: string = 'stable';
  @State private checking: boolean = false;
  @State private status: string = '';
  @State private candidate: UpdateManifest | undefined = undefined;
  /** 由系统实际版本名计算，安装开发者版不会把订阅偏好改成第三种通道。 */
  @State private developerInstalled: boolean = !UpdateChecker.automaticAllowed();
  private developerExitRequested: boolean = false;
  @State private visible: boolean = true;
  private context: common.UIAbilityContext = AppStorage.get<common.UIAbilityContext>('uiAbilityContext')!;
  private preferences: PreferenceManager = new PreferenceManager(this.context);
  /** 网络与通道选择各自的代次；页面隐藏只取消网络投影，不撤销已提交的通道选择。 */
  private generation: number = 0;
  private channelSelectionGeneration: number = 0;

  aboutToAppear(): void {
    this.channel = this.preferences.appUpdateChannel;
    this.applyTheme();
  }

  onPageShow(): void {
    this.applyTheme();
    this.visible = true;
    this.developerInstalled = !UpdateChecker.automaticAllowed();
    this.syncConfirmedChannel();
  }

  onPageHide(): void {
    this.visible = false;
    this.generation++;
    this.checking = false;
  }

  aboutToDisappear(): void {
    this.visible = false;
    this.generation++;
  }

  private applyTheme(): void {
    const selection: ThemeSelection = currentThemeSelection(this.context);
    const mode = selection.mode;
    this.theme = resolveTheme(mode,
      resolveIsDark(mode, this.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK),
      selection.accent);
    applyNativeTheme(this.theme);
  }

  /** 路由返回投影已确认偏好；开发版明确退出的临时目标仍由本页持有，直到检查完成。 */
  private syncConfirmedChannel(): void {
    if (this.developerInstalled && this.developerExitRequested) return;
    const confirmed = this.preferences.appUpdateChannel;
    if (this.channel !== confirmed) {
      this.channel = confirmed;
      this.candidate = undefined;
    }
  }

  /** 点击切换只改变后续订阅，不触发降级；重复点当前通道也推进代次防旧完成改写。 */
  private async chooseChannel(value: string): Promise<void> {
    if (DistributionPolicy.isStore()) return;
    const generation = ++this.generation;
    const selection = ++this.channelSelectionGeneration;
    this.candidate = undefined;
    this.checking = true;
    try {
      await this.preferences.selectAppUpdateChannel(value);
      if (selection !== this.channelSelectionGeneration) return;
      this.channel = this.preferences.appUpdateChannel;
      if (generation !== this.generation) return;
    } catch (error) {
      if (generation === this.generation) this.status = (error as Error).message;
      return;
    } finally {
      if (generation === this.generation) this.checking = false;
    }
    this.preferences.resetAppUpdateCheck(ProductBuildProfile.product, value);
    if (!this.developerInstalled) this.check();
  }

  /** 明确离开开发者版才请求公开头；该动作同时选定退出后的 stable/preview 订阅。 */
  private exitDeveloper(channel: string): void {
    if (this.checking || !this.developerInstalled) return;
    this.channelSelectionGeneration++;
    this.developerExitRequested = true;
    this.channel = channel;
    this.preferences.resetAppUpdateCheck(ProductBuildProfile.product, channel);
    this.check();
  }

  private async check(): Promise<void> {
    if (DistributionPolicy.isStore()) return;
    if (this.developerInstalled && !this.developerExitRequested) return;
    const generation = ++this.generation;
    const channel = this.channel;
    this.checking = true;
    this.candidate = undefined;
    this.status = '检查中…';
    try {
      const result = await UpdateChecker.checkForUpdate(undefined, ProductBuildProfile.product,
        channel, this.developerExitRequested);
      if (!this.visible || generation !== this.generation || channel !== this.channel) return;
      if (!result.ok || result.manifest === null) {
        this.status = result.error || '暂时无法取得更新信息，请稍后重试。';
        return;
      }
      this.candidate = result.manifest;
      if (!this.developerInstalled) {
        this.preferences.rememberAppUpdate(ProductBuildProfile.product, channel,
          result.manifest.versionCode, UpdateChecker.targetKey(result.manifest, ProductBuildProfile.product));
      }
      this.status = result.hasUpdate
        ? (UpdateChecker.isStableReturn(result.manifest) ? '可返回正式版' : '有新版本')
        : result.current > result.manifest.versionCode
          ? '当前版本高于通道推荐，后续将接收此通道的新版本。'
          : '已是最新';
    } catch (error) {
      if (this.visible && generation === this.generation) this.status = '检查失败：' + (error as Error).message;
    } finally {
      if (generation === this.generation) this.checking = false;
    }
  }

  /** 应用内不再签名/安装 HAP；下载统一引导到 GitHub 发布页。 */
  private async openGithub(): Promise<void> {
    if (DistributionPolicy.isStore()) return;
    const url = this.candidate?.url
      || ('https://github.com/BluesilveEmperor/Ayaka-Leaf-AHCL/releases' + (this.channel === 'stable' ? '/latest' : ''));
    const want: Want = {
      action: 'ohos.want.action.viewData',
      entities: ['entity.system.browsable'],
      uri: url,
    };
    try {
      await this.context.startAbility(want);
    } catch (_) {
      this.status = '暂时无法打开浏览器，请稍后重试。';
    }
  }

  /** 窄窗口可能省略长预览版号；点击版本可核对完整包身份，不发起检查或更新。 */
  private showCurrentVersion_(): void {
    this.getUIContext().getPromptAction().showDialog({
      title: '当前应用版本',
      message: 'Ayakaleaf v' + (UpdateChecker.currentVersionName() || APP_VERSION),
      buttons: [{ text: '关闭', color: this.theme.actionText as string }],
    }).catch((): void => { /* 点击框外或返回仅关闭版本信息。 */ });
  }

  build() {
    Column() {
      ImmersiveTitleScaffold({
        title: '软件更新', theme: this.theme, topSafeHeight: this.topSafe,
        surfaceColor: this.theme.bgPrimary, backLabel: '返回设置',
        onBack: (): void => { this.getUIContext().getRouter().back(); },
        content: (): void => { this.ImmersiveTitleContent_(); },
      })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.theme.bgPrimary)
  }

  @Builder
  private ImmersiveTitleContent_() {
    Scroll() {
      Column({ space: 24 }) {
        this.versionOverview_()
        if (!DistributionPolicy.isStore()) {
          if (this.developerInstalled) {
            Column({ space: 12 }) {
              Text('当前为开发者版，应用自动检查已暂停。原订阅保持不变。')
                .fontSize(14).fontColor(this.theme.textSecondary).width('100%')
              Button('返回正式版').height(44).width('100%')
                .enabled(!this.checking)
                .onClick((): void => { this.exitDeveloper('stable'); })
              Button('转入预览版').height(44).width('100%')
                .enabled(!this.checking)
                .onClick((): void => { this.exitDeveloper('preview'); })
            }
            .width('100%').padding(20)
            .backgroundColor(this.theme.bgCard).borderRadius(20)
          }
          SettingsGroup({
            title: '更新通道', theme: this.theme,
            content: (): void => { this.channelRows_(); },
          })
          Text('切换通道不会立即安装更新。')
            .fontSize(13).fontColor(this.theme.textSecondary)
            .width('100%').padding({ left: 16, right: 16 })
          if (this.candidate !== undefined && UpdateChecker.canInstall(this.candidate, this.channel)) {
            this.candidateCard_()
          }
          SettingsGroup({
            title: '其他更新方式', theme: this.theme,
            content: (): void => { this.manualRows_(); },
          })
        }
      }
      .width('100%')
      .constraintSize({ maxWidth: 680 })
      .padding({ left: 20, right: 20, top: 8, bottom: this.bottomSafe + 24 })
    }
    .width('100%')
    .layoutWeight(1)
    .scrollBar(BarState.Auto)
  }

  /** 品牌与版本收紧为信息行，主要操作直接可见。 */
  @Builder
  private versionOverview_() {
    Column({ space: 16 }) {
      Row({ space: 16 }) {
        Image($r('app.media.ayakaleaf_leaf')).width(52).height(52).objectFit(ImageFit.Contain).draggable(false)
        Column({ space: 4 }) {
          Text('Ayakaleaf').fontSize(20).fontWeight(FontWeight.Medium).fontColor(this.theme.textPrimary)
          Button({ type: ButtonType.Normal }) {
            Text('当前版本 ' + (UpdateChecker.currentVersionName() || APP_VERSION)).fontSize(14)
              .fontColor(this.theme.textSecondary).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .height(44).padding(0).backgroundColor(Color.Transparent).id('software-current-version')
          .accessibilityText('查看当前应用的完整版本号')
          .onClick((): void => { this.showCurrentVersion_(); })
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
      }
      .width('100%').alignItems(VerticalAlign.Center)

      if (DistributionPolicy.isStore()) {
        SettingsHint({ text: '此版本通过应用市场更新。', theme: this.theme })
      } else {
        Button(this.checking ? '正在检查…' : '检查更新')
          .height(48).width('100%').borderRadius(16)
          .backgroundColor(this.theme.primary).fontColor(this.theme.textOnPrimary)
          .id('software-check-update')
          .enabled(!this.checking && !this.developerInstalled)
          .onClick((): void => { this.check(); })
      }
      if (this.status.length > 0) {
        SettingsHint({ text: this.status, theme: this.theme })
      }
    }
    .width('100%').alignItems(HorizontalAlign.Start)
    .padding({ top: 4, bottom: 4 })
  }

  /** 两个真实订阅选项复用设置行，不把签名实现细节写进日常选择文案。 */
  @Builder
  private channelRows_() {
    SettingsValueRow({
      title: '稳定版', description: '接收正式版本',
      value: this.channel === 'stable' ? '当前通道' : '',
      theme: this.theme, actionValue: true, showTrailing: this.channel === 'stable',
      trailingIcon: AppIconName.Check,
      controlId: 'software-channel-stable',
      onAction: (): void => { this.chooseChannel('stable'); },
    })
    SettingsDivider({ theme: this.theme })
    SettingsValueRow({
      title: '预览版', description: '提前体验新功能，可能存在尚未解决的问题',
      value: this.channel === 'preview' ? '当前通道' : '',
      theme: this.theme, actionValue: true, showTrailing: this.channel === 'preview',
      trailingIcon: AppIconName.Check,
      controlId: 'software-channel-preview',
      onAction: (): void => { this.chooseChannel('preview'); },
    })
  }

  /** 候选卡标题/日期/体积：候选始终经由父层 if 判定后才进入本组方法。 */
  private candidateTitle_(): string {
    const m = this.candidate;
    if (m === undefined) return '';
    return (UpdateChecker.isStableReturn(m) ? '返回正式版 v' : '新版本 v') + m.versionName;
  }

  private candidateDate_(): string {
    const m = this.candidate;
    return m !== undefined && m.date.length > 0 ? '发布于 ' + m.date : '';
  }

  private candidateSize_(): string {
    const m = this.candidate;
    return m !== undefined && m.sizeBytes > 0 ? formatBytes(m.sizeBytes) : '';
  }

  private candidateEntries_(): UpdateNoteEntry[] {
    const m = this.candidate;
    return m !== undefined ? UpdateChecker.displayEntries(m) : [];
  }

  /** 候选卡：结构化更新说明优先，缺失时回退 notes 纯文本；动作只有发布页引导。 */
  @Builder
  private candidateCard_() {
    Column({ space: 12 }) {
      Text(this.candidateTitle_())
        .fontSize(18).fontWeight(600).fontColor(this.theme.textPrimary).width('100%')
      if (this.candidateDate_().length > 0) {
        Text(this.candidateDate_()).fontSize(12).fontColor(this.theme.textHint).width('100%')
      }
      if (this.candidateSize_().length > 0) {
        Text(this.candidateSize_()).fontSize(12).fontColor(this.theme.textHint).width('100%')
      }
      ForEach(this.candidateEntries_(), (entry: UpdateNoteEntry) => {
        Text(entry.text).fontSize(14).fontColor(this.theme.textSecondary).width('100%')
      }, (entry: UpdateNoteEntry): string => entry.type + ':' + entry.text)
      Button('前往 GitHub 下载')
        .height(48).width('100%')
        .backgroundColor(this.theme.primary).fontColor(this.theme.textOnPrimary)
        .enabled(!this.checking)
        .onClick((): void => { this.openGithub(); })
    }
    .width('100%').padding(20)
    .backgroundColor(this.theme.bgCard).borderRadius(20)
  }

  @Builder
  private manualRows_() {
    SettingsValueRow({
      title: '前往 GitHub', theme: this.theme,
      trailingIcon: AppIconName.ArrowUpRight,
      controlId: 'software-open-github',
      onAction: (): void => { this.openGithub(); },
    })
  }
}
