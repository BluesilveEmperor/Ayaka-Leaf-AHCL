/**
 * Index.ets — AHCL 主页（T078 重建）。
 *
 * 旧 Index（约 4900 行）承载 MC 启动器全流程（版本/下载/账户/游戏会话/Sheet 群），
 * 已随 US0 删除。本文件按 D30 重建为纯 Ayakaleaf 客户端的四页签 dock：
 *
 *   服务台（AyakaleafServicePage：门禁/引导/启停/详情/账户/备份/服务设置）
 *   工作台（AyakaleafWorkbenchPage：ArkWeb 文档编辑）
 *   项目与模板（ProjectsTab：US-E 占位，Phase E 填充）
 *   设置（SettingsTab：外观/光感/通用页分组入口）
 *
 * Index 同时是三件事的进程宿主：
 *   1. 主题事务——确认态 + 预览 + ThemeProfileStore（settings.json theme 组）
 *      串行持久化 + AppStorage 广播 + revision 广播；
 *   2. 沉浸光感事务——saveImmersiveLightPreferences + AppStorage 发布（dock 消费）；
 *   3. 启动更新检查——24h 节流，发现新版本弹 UpdateDialog（appUpdateMode），
 *      下载动作统一引流到软件更新页（自更新事务已随 sideload 域删除）。
 *
 * HDS dock 图标/文字色仍由 buildDockTabBar 的 BottomTabBarStyle 官方 API 驱动；
 * 材质与悬浮由 LauncherTabsStyle attributeModifier 提供（API23 系统材质 + 旧档回退）。
 */
import { common, ConfigurationConstant } from '@kit.AbilityKit';
import { HdsTabs, HdsTabsController } from '@kit.UIDesignKit';
import { SymbolGlyphModifier } from '@kit.ArkUI';
import {
  ThemeColors, ThemeMode, ThemeSelection, resolveTheme, resolveIsDark,
  ImmersiveLightPreferences, decodeImmersiveLightPreferences,
  APP_VERSION, formatBytes, AppLogger, DistributionPolicy,
} from 'commons';
import { PreferenceManager } from 'feature_system';
import { ThemeProfileStore, broadcastThemeSelection } from 'feature_ayakaleaf';
import { UpdateChecker, UpdateCheckResult, UpdateManifest } from 'update';
import { applyNativeTheme } from '../components/AppTheme';
import { LauncherTabsStyle } from '../components/LauncherTabsStyle';
import {
  immersiveLightCapabilities, publishImmersiveLightPreferences,
  effectiveBottomLightMode, immersiveLightStatus, initializeImmersiveLightRuntime,
} from '../components/ImmersiveLightRuntime';
import { UpdateDialog } from '../components/UpdateDialog';
import { UpdateReminderLevel, isRequiredUpdate } from '../components/UpdateReminderPolicy';
import { ProductBuildProfile } from 'entry/ProductBuildProfile';
import { ServiceTab } from './tabs/ServiceTab';
import { WorkbenchTab } from './tabs/WorkbenchTab';
import { ProjectsTab } from './tabs/ProjectsTab';
import { SettingsTab } from './tabs/SettingsTab';
import { isAyakaleafSupported } from './ayakaleaf/AyakaleafServicePage';
import { AyakaleafCollabJoinPage } from './ayakaleaf/AyakaleafCollabJoinPage';

const TAG = 'AHCL.Index';

/** dock 页签索引；设置页签索引用于主题组件的可见性发布。 */
const TAB_SERVICE: number = 0;
const TAB_SETTINGS: number = 3;

@Entry
@Component
struct Index {
  @StorageProp('topRectHeight') private topSafeHeight: number = 0;
  @StorageProp('bottomRectHeight') private bottomSafeHeight: number = 0;
  @StorageProp('currentColorMode') @Watch('onColorMode_') private colorMode: number = 0;
  @StorageProp('appThemeRevision') @Watch('onThemeRevision_') private appThemeRevision: number = 0;
  /** 沉浸光感已确认配置的发布通道；dock 与设置页共用同一权威值。 */
  @StorageProp('amclImmersiveLightConfig') @Watch('onLightConfig_') private immersiveLightConfig: string = '';

  @State private theme: ThemeColors = resolveTheme(ThemeMode.SYSTEM, false);
  @State private systemIsDark: boolean = false;
  @State private currentTab: number = TAB_SERVICE;

  // ---- 主题事务（确认态 + 预览 + 串行保存）----
  @State private confirmedThemeSelection: ThemeSelection = new ThemeSelection();
  @State private themeSaving: boolean = false;
  private themeSaveCount_: number = 0;
  private themeSaveSequence_: number = 0;
  private themePreview_: ThemeSelection | undefined = undefined;
  private themeRevisionPending_: boolean = false;
  /** 上次同步到 ApplicationContext 的应用级 colorMode；undefined 表示本进程尚未设置过。 */
  private lastAppColorMode_: number | undefined = undefined;

  // ---- 沉浸光感事务 ----
  @State private immersiveLight: ImmersiveLightPreferences = new ImmersiveLightPreferences();
  @State private immersiveLightSaving: boolean = false;
  @State private immersiveLightSaveError: string = '';

  // ---- 启动更新检查 ----
  @State private updateDot: boolean = false;
  private updateDialogCtrl_: CustomDialogController | null = null;
  private tabsController_: HdsTabsController = new HdsTabsController();

  private preferences: PreferenceManager | null = null;
  /** 主题档案权威通道（US-I）：settings.json theme 组的读写口，替代旧 themeSelectionV1 偏好键。 */
  private themeStore_: ThemeProfileStore | null = null;

  /**
   * 设备门控（FR-003 / US-K）：托管特性仅 2in1（含鸿蒙电脑）可见；
   * 非托管设备（phone/tablet）首页签默认进入「仅加入协作」模式，托管入口不可见。
   * 只判一次设备形态——它是进程生命周期内的常量，不必随帧重算。
   */
  private readonly hostingSupported: boolean = isAyakaleafSupported();

  aboutToAppear(): void {
    const context = AppStorage.get<common.UIAbilityContext>('uiAbilityContext');
    if (context !== undefined) {
      this.preferences = new PreferenceManager(context);
      this.themeStore_ = new ThemeProfileStore(context);
      // 沉浸光感运行时：把已确认偏好发布到 AppStorage（幂等，已有确认值不覆盖）。
      initializeImmersiveLightRuntime(context);
    }
    this.systemIsDark = this.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    this.reloadConfirmedTheme_();
    this.applyTheme();
    if (this.preferences !== null) {
      this.immersiveLight = this.preferences.immersiveLightPreferences;
    }
    if (this.immersiveLightConfig.length > 0) {
      this.immersiveLight = decodeImmersiveLightPreferences(this.immersiveLightConfig);
    }
    this.publishSettingsTabVisible_();
    this.scheduleAutoUpdateCheck_();
  }

  onPageShow(): void {
    this.publishSettingsTabVisible_();
  }

  // ==================== 主题 ====================

  /** 系统深浅色切换：无预览/保存时立即重算主题；有则在事务收尾时补上。 */
  private onColorMode_(): void {
    this.systemIsDark = this.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    this.applyTheme();
  }

  /** 从主题档案（settings.json theme 组）读回确认态并广播；读取失败保持当前显示。 */
  private reloadConfirmedTheme_(): void {
    if (this.themeStore_ === null) return;
    try {
      const selection: ThemeSelection = this.themeStore_.loadSelection();
      this.confirmedThemeSelection = selection;
      broadcastThemeSelection(selection);
    } catch (e) {
      AppLogger.warn(TAG, '主题确认态读取失败，保持当前显示', e as Object);
    }
  }

  private effectiveSelection_(): ThemeSelection {
    return this.themePreview_ ?? this.confirmedThemeSelection;
  }

  private applyTheme(): void {
    const selection: ThemeSelection = this.effectiveSelection_();
    this.theme = resolveTheme(selection.mode, resolveIsDark(selection.mode, this.systemIsDark), selection.accent);
    applyNativeTheme(this.theme);
    this.applyAppColorMode_(selection.mode);
  }

  /**
   * F2 应用级深浅色同步：HDS 系统材质（dock 背板等）只认应用级 colorMode（默认跟随系统），
   * 仅换 ThemeControl 颜色带不动它们。显式浅色/深色时锁定应用级 colorMode，「跟随系统」
   * 时恢复默认；setColorMode 为进程级操作且会触发配置回调，仅在目标变化时调用防循环。
   */
  private applyAppColorMode_(mode: ThemeMode): void {
    const target: number = mode === ThemeMode.LIGHT ? ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT
      : mode === ThemeMode.DARK ? ConfigurationConstant.ColorMode.COLOR_MODE_DARK
        : ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET;
    if (this.lastAppColorMode_ === target) return;
    const context = AppStorage.get<common.UIAbilityContext>('uiAbilityContext');
    if (context === undefined) return;
    try {
      context.getApplicationContext().setColorMode(target);
      this.lastAppColorMode_ = target;
    } catch (e) {
      AppLogger.warn(TAG, '应用级深浅色同步失败', e as Object);
    }
  }

  /** 其它页面/窗口确认了新主题（revision 广播）；预览与保存在途时不打断。 */
  private onThemeRevision_(): void {
    this.themeRevisionPending_ = true;
    if (this.themeSaving || this.themePreview_ !== undefined) return;
    this.themeRevisionPending_ = false;
    this.reloadConfirmedTheme_();
    this.applyTheme();
  }

  /** 即时预览：只改显示快照，不落盘；取消时恢复最新确认值。 */
  private previewTheme_(selection: ThemeSelection | undefined): void {
    this.themePreview_ = selection;
    if (selection === undefined) {
      this.reloadConfirmedTheme_();
      if (!this.themeSaving) this.themeRevisionPending_ = false;
    }
    this.applyTheme();
  }

  /** ThemeSettings 的预览出口。 */
  private onThemePreview(selection: ThemeSelection | undefined): void {
    this.previewTheme_(selection);
  }

  /**
   * ThemeSettings 的保存出口：每次选择立即交给档案所有者排队落盘；
   * 成功后广播 revision（同明暗换色也要通知独立页面）。
   */
  private async onThemeSave(selection: ThemeSelection): Promise<void> {
    if (this.themeStore_ === null) throw new Error('主题档案尚未初始化');
    const sequence: number = ++this.themeSaveSequence_;
    this.themeSaveCount_++;
    this.themeSaving = true;
    try {
      this.themeStore_.saveSelection(selection);
      this.reloadConfirmedTheme_();
      if (sequence === this.themeSaveSequence_) this.previewTheme_(undefined);
      AppStorage.setOrCreate<number>('appThemeRevision', (AppStorage.get<number>('appThemeRevision') || 0) + 1);
    } catch (error) {
      if (sequence === this.themeSaveSequence_) this.previewTheme_(undefined);
      throw error as Error;
    } finally {
      this.themeSaveCount_--;
      this.themeSaving = this.themeSaveCount_ > 0;
      if (!this.themeSaving && this.themeRevisionPending_) this.onThemeRevision_();
    }
  }

  // ==================== 沉浸光感 ====================

  /** 设置页/其它宿主发布了新确认值。 */
  private onLightConfig_(): void {
    if (this.immersiveLightConfig.length === 0) return;
    this.immersiveLight = decodeImmersiveLightPreferences(this.immersiveLightConfig);
  }

  /** 设置页提交的整组光感偏好：串行落盘，成功后发布给 dock 与标题栏消费者。 */
  private onImmersiveLightChange(next: ImmersiveLightPreferences): void {
    if (this.preferences === null || this.immersiveLightSaving) return;
    this.immersiveLightSaving = true;
    this.immersiveLightSaveError = '';
    this.preferences.saveImmersiveLightPreferences(next)
      .then((): void => {
        this.immersiveLight = next;
        publishImmersiveLightPreferences(next);
      })
      .catch((error: Error): void => {
        this.immersiveLightSaveError = '沉浸光感保存失败，请重试：' + (error.message ?? '未知错误');
        AppLogger.warn(TAG, '沉浸光感保存失败', error);
      })
      .finally((): void => {
        this.immersiveLightSaving = false;
      });
  }

  // ==================== 启动更新检查 ====================

  /**
   * 24h 节流的自动检查（store 轨与开发者版除外）。红点先吃持久缓存（无需联网），
   * 联网结果只增强为弹窗提示；「稍后再说」写入延后时间戳，不改检查节流。
   */
  private scheduleAutoUpdateCheck_(): void {
    if (this.preferences === null) return;
    if (DistributionPolicy.isStore() || !UpdateChecker.automaticAllowed()) return;
    const product: string = ProductBuildProfile.product;
    const channel: string = this.preferences.appUpdateChannel;
    const hasCachedUpdate: boolean = UpdateChecker.hasCachedUpdate(
      UpdateChecker.currentVersionCode(),
      this.preferences.appUpdateLatestSeen(product, channel),
      UpdateChecker.currentVersionName(),
      this.preferences.appUpdateLatestName(product, channel),
      channel);
    this.updateDot = hasCachedUpdate;
    const now: number = Date.now();
    if (!UpdateChecker.shouldRunAutoCheck(
      now,
      this.preferences.appUpdateLastCheck(product, channel),
      this.preferences.appUpdateDeferredAt(product, channel),
      hasCachedUpdate)) {
      return;
    }
    UpdateChecker.checkForUpdate(undefined, product, channel)
      .then((res: UpdateCheckResult): void => {
        if (channel !== this.preferences?.appUpdateChannel) return;
        this.applyUpdateResult_(res);
        if (res.ok && res.hasUpdate && res.manifest !== null
          && UpdateChecker.shouldShowAutoPrompt(Date.now(),
            this.preferences?.appUpdateDeferredAt(product, channel) ?? 0)) {
          this.showUpdateDialog_(res.manifest);
        }
      })
      .catch((error: Error): void => {
        AppLogger.warn(TAG, '自动更新检查失败', error);
      });
  }

  /** 把成功的检查结果落到红点 + 持久化（latestSeen/checkedAt）。 */
  private applyUpdateResult_(res: UpdateCheckResult): void {
    if (!res.ok || !res.hasUpdate || res.manifest === null) return;
    if (this.preferences === null) return;
    const channel: string = this.preferences.appUpdateChannel;
    if ((res.manifest.updateChannel ?? 'stable') !== channel) return;
    this.preferences.rememberAppUpdate(ProductBuildProfile.product, channel,
      res.manifest.versionCode, UpdateChecker.targetKey(res.manifest, ProductBuildProfile.product));
    this.updateDot = true;
  }

  /**
   * 应用更新提示（R3 发现面板模式）。自更新事务已随 sideload 域删除，
   * 「立即更新」统一引流到软件更新页执行检查与下载。
   */
  private showUpdateDialog_(m: UpdateManifest): void {
    if (this.preferences === null) return;
    if ((m.updateChannel ?? 'stable') !== this.preferences.appUpdateChannel) return;
    if (this.updateDialogCtrl_ !== null) return;
    const product: string = ProductBuildProfile.product;
    const channel: string = this.preferences.appUpdateChannel;
    this.updateDialogCtrl_ = new CustomDialogController({
      builder: UpdateDialog({
        theme: this.theme,
        appUpdateMode: true,
        newVersion: m.versionName.length > 0 ? m.versionName : m.tag,
        currentVersion: UpdateChecker.currentVersionName() || APP_VERSION,
        title: UpdateChecker.isStableReturn(m) ? '返回正式版' : '',
        releaseDate: m.date,
        sizeLabel: m.sizeBytes > 0 ? formatBytes(m.sizeBytes) : '',
        mandatory: m.mandatory,
        reminderLevel: m.mandatory ? UpdateReminderLevel.REQUIRED : UpdateReminderLevel.NORMAL,
        entries: UpdateChecker.displayEntries(m),
        showChangelogEntry: true,
        actionLabel: UpdateChecker.isStableReturn(m) ? '返回此正式版' : '立即更新',
        sourceLabel: 'GitHub 发布',
        showManualDownload: !ProductBuildProfile.storeChannel,
        onManualDownload: (): void => {
          this.closeUpdateDialog_();
          this.openPage_('pages/SoftwareUpdatePage');
        },
        onDownload: (): void => {
          this.closeUpdateDialog_();
          this.openPage_('pages/SoftwareUpdatePage');
        },
        onLater: (): void => {
          this.preferences?.deferAppUpdate(product, channel,
            UpdateChecker.targetKey(m, product));
          this.closeUpdateDialog_();
        },
        onViewChangelog: (): void => {
          this.openPage_('pages/ChangelogPage');
        },
      }),
      // 强提醒不允许点遮罩/返回键越过；普通提醒可交互式关闭。
      autoCancel: !isRequiredUpdate(UpdateReminderLevel.NORMAL, m.mandatory),
      customStyle: true,
      alignment: DialogAlignment.Center,
    });
    this.updateDialogCtrl_.open();
  }

  private closeUpdateDialog_(): void {
    this.updateDialogCtrl_?.close();
    this.updateDialogCtrl_ = null;
  }

  private openPage_(url: string): void {
    this.getUIContext().getRouter().pushUrl({ url }).catch((): void => {
      this.getUIContext().getPromptAction().showToast({ message: '页面打开失败，请重试' });
    });
  }

  // ==================== dock ====================

  /** 设置页签可见性：ThemeSettings 用它判断本地选择是否仍有显示权。 */
  private publishSettingsTabVisible_(): void {
    AppStorage.setOrCreate<boolean>('amclSettingsTabVisible', this.currentTab === TAB_SETTINGS);
  }

  /**
   * 构造单个 HDS dock tab 的 BottomTabBarStyle（官方推荐做法）。
   * 颜色完全跟主题：未选中 theme.tabInactive，选中 theme.actionText；
   * modifier 每次新建实例，避免共享导致主题切换状态错乱。
   * 注：SymbolGlyphModifier 是 @kit.ArkUI 导出类（非全局）；TabBarSymbol 是
   * 全局声明类型但运行时不注入其构造器（new TabBarSymbol() 会抛
   * ReferenceError: TabBarSymbol is not defined，T111 模拟器验收实测），
   * 须按官方示例用对象字面量构造；fontColor 等链式方法返回基类
   * SymbolGlyphAttribute，故用语句式调用（运行时即原实例变更）。
   */
  private buildDockTabBar(iconRes: Resource, label: string): BottomTabBarStyle {
    const normal: SymbolGlyphModifier = new SymbolGlyphModifier(iconRes);
    normal.renderingStrategy(SymbolRenderingStrategy.SINGLE);
    normal.fontColor([this.theme.tabInactive]);
    const selected: SymbolGlyphModifier = new SymbolGlyphModifier(iconRes);
    selected.renderingStrategy(SymbolRenderingStrategy.SINGLE);
    selected.fontColor([this.theme.actionText]);
    const symbol: TabBarSymbol = {
      normal: normal,
      selected: selected,
    };
    return new BottomTabBarStyle(symbol, label)
      .iconStyle({
        selectedColor: this.theme.actionText,
        unselectedColor: this.theme.tabInactive,
      })
      .labelStyle({
        selectedColor: this.theme.actionText,
        unselectedColor: this.theme.tabInactive,
      });
  }

  build() {
    Column() {
      HdsTabs({
        barPosition: BarPosition.End,
        controller: this.tabsController_,
      }) {
        TabContent() {
          if (this.hostingSupported) {
            ServiceTab({
              theme: this.theme,
              topSafeHeight: this.topSafeHeight,
              bottomSafeHeight: this.bottomSafeHeight,
            })
          } else {
            // 非托管设备（FR-003/US-K）：服务台让位给「仅加入协作」精简模式。
            AyakaleafCollabJoinPage({
              theme: this.theme,
              topSafeHeight: this.topSafeHeight,
              bottomSafeHeight: this.bottomSafeHeight,
            })
          }
        }
        .tabBar(this.buildDockTabBar($r('sys.symbol.house_fill'), '服务台'))

        TabContent() {
          WorkbenchTab({
            theme: this.theme,
            topSafeHeight: this.topSafeHeight,
            bottomSafeHeight: this.bottomSafeHeight,
            onExit: (): void => { this.jumpToServiceTab_(); },
          })
        }
        .tabBar(this.buildDockTabBar($r('sys.symbol.book_pages_fill'), '工作台'))

        TabContent() {
          ProjectsTab({
            theme: this.theme,
            topSafeHeight: this.topSafeHeight,
            bottomSafeHeight: this.bottomSafeHeight,
          })
        }
        .tabBar(this.buildDockTabBar($r('sys.symbol.rectangle_stack'), '项目与模板'))

        TabContent() {
          SettingsTab({
            theme: this.theme,
            topSafeHeight: this.topSafeHeight,
            bottomSafeHeight: this.bottomSafeHeight,
            themeSelection: this.confirmedThemeSelection,
            themeSaving: this.themeSaving,
            onThemePreview: (selection: ThemeSelection | undefined): void => { this.onThemePreview(selection); },
            onThemeSave: async (selection: ThemeSelection): Promise<void> => { await this.onThemeSave(selection); },
            immersiveLight: this.immersiveLight,
            immersiveLightSaving: this.immersiveLightSaving,
            immersiveLightSaveError: this.immersiveLightSaveError,
            onImmersiveLightChange: (preferences: ImmersiveLightPreferences): void => { this.onImmersiveLightChange(preferences); },
            updateDot: this.updateDot,
          })
        }
        .tabBar(this.buildDockTabBar($r('sys.symbol.gearshape_fill'), '设置'))
      }
      .width('100%')
      .layoutWeight(1)
      .barOverlap(true)
      .vertical(false)
      // 档位和主题状态直接作为修饰器输入；不重建 Tabs，保留页签与滚动状态。
      .attributeModifier(new LauncherTabsStyle(this.bottomSafeHeight,
        effectiveBottomLightMode(this.immersiveLight), this.theme.bgCard))
      .animationDuration(300)
      .onAnimationStart((_index: number, targetIndex: number): void => {
        this.currentTab = targetIndex;
        this.publishSettingsTabVisible_();
      })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.theme.bgPrimary)
  }

  /** 工作台「退出」出口：跳回服务台页签（门禁与状态机在那里）。 */
  private jumpToServiceTab_(): void {
    this.tabsController_.changeIndex(TAB_SERVICE);
  }
}
