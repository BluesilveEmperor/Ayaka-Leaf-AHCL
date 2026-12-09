/**
 * SettingsTab.ets — 底部 dock「设置」页签（T078 重建）。
 *
 * 旧 SettingsTab（1648 行）的游戏语义（JDK/渲染/触摸/分辨率/隔离）已随
 * US0 删除；本文件按 D30 重建为 AHCL 应用设置：
 *   - 外观与光感：ThemeSettings（显示模式 + 强调色）与 ImmersiveLightSettings
 *     （HDS 导航材质）——两者都是纯展示组件，保存/预览事务由宿主 Index 持有，
 *     本页只透传回调（与 v1 相同的所有权划分）。
 *   - 通用：软件更新、更新日志、消息中心、帮助与反馈、赞助、隐私政策
 *     ——通用页面按审计白名单挂入设置分组，router 导航。
 *   - 关于：版本信息入口。
 *   - 开发者：仅 developerDiagnostics 产品暴露 DevTools 入口。
 *
 * Ayakaleaf 服务自身的设置（Pro/注册策略/宏包）在服务台页签的
 * AyakaleafSettingsPage 二级页内，不在应用设置里重复。
 */
import { ThemeColors, ThemeSelection, ImmersiveLightPreferences, AppIconName, DeviceProfile, Breakpoint } from 'commons';
import { ImmersiveLightSettings } from '../../components/ImmersiveLightSettings';
import { immersiveLightCapabilities, immersiveLightStatus } from '../../components/ImmersiveLightRuntime';
import { ThemeSettings } from '../../components/ThemeSettings';
import {
  SettingsGroup, SettingsDivider, SettingsValueRow, SettingsHint,
} from '../../components/SettingsPrimitives';
import { ProductBuildProfile } from 'entry/ProductBuildProfile';

@Component
export struct SettingsTab {
  @Prop theme: ThemeColors = {} as ThemeColors;
  @Prop topSafeHeight: number = 0;
  @Prop bottomSafeHeight: number = 0;
  /** 主题确认态与保存中标志由 Index 持有；本页只透传给纯展示组件。 */
  @Prop themeSelection: ThemeSelection = new ThemeSelection();
  @Prop themeSaving: boolean = false;
  onThemePreview: (selection: ThemeSelection | undefined) => void = (): void => {};
  onThemeSave: (selection: ThemeSelection) => Promise<void> = async (): Promise<void> => {};
  /** 沉浸光感整组偏好同样由 Index 持有并发送给 dock 消费。 */
  @Prop immersiveLight: ImmersiveLightPreferences = new ImmersiveLightPreferences();
  @Prop immersiveLightSaving: boolean = false;
  @Prop immersiveLightSaveError: string = '';
  onImmersiveLightChange: (preferences: ImmersiveLightPreferences) => void = (): void => {};
  /** 启动更新检查发现新版本时给「软件更新」行一个可见标记。 */
  @Prop updateDot: boolean = false;
  /** 宽窗口（LG+）标志（T114）：设置分组改双栏，避免全宽分组被拉成超长条。 */
  @StorageProp('screenWidthVp') @Watch('onWidthVpChange_') private widthVp: number = 360;
  @State private isWide_: boolean = false;
  /** 精美/轻柔手动档位需要设备确认 IMMERSIVE 材质；能力进程内缓存，实例化时取一次。 */
  private readonly hasManualPresets_: boolean =
    immersiveLightCapabilities().floatingSupported && immersiveLightCapabilities().immersiveSupported;

  aboutToAppear(): void {
    this.onWidthVpChange_();
  }

  /** 窗口宽度 → 是否宽窗口（LG+）。@StorageProp 初值不触发 @Watch，aboutToAppear 补一次。 */
  private onWidthVpChange_(): void {
    this.isWide_ = DeviceProfile.breakpointOf(this.widthVp) === Breakpoint.LG;
  }

  build() {
    Scroll() {
      Column({ space: 16 }) {
        Text('设置')
          .fontSize(22)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.theme.textPrimary)
          .width('100%')
          .padding({ top: this.topSafeHeight + 12, bottom: 4 })

        if (this.isWide_) {
          // 宽窗口（LG+，T114）：双栏分组——左栏外观与关于，右栏通用与开发者，
          // 列宽各半、顶端对齐，桌面窗口不再出现一整条超宽分组。
          Row({ space: 16 }) {
            Column({ space: 16 }) {
              this.AppearanceGroup_()
              this.AboutGroup_()
            }
            .layoutWeight(1)

            Column({ space: 16 }) {
              this.GeneralGroup_()
              if (ProductBuildProfile.developerDiagnostics) {
                this.DeveloperGroup_()
              }
              SettingsHint({
                text: 'Ayakaleaf 服务端设置（Pro、注册策略、宏包）位于「服务台」页签内。',
                theme: this.theme,
              })
            }
            .layoutWeight(1)
          }
          .width('100%')
          .alignItems(VerticalAlign.Top)
        } else {
          // 窄窗口：与原版一致的单列堆叠，零回归。
          this.AppearanceGroup_()
          this.GeneralGroup_()
          this.AboutGroup_()
          if (ProductBuildProfile.developerDiagnostics) {
            this.DeveloperGroup_()
          }
          SettingsHint({
            text: 'Ayakaleaf 服务端设置（Pro、注册策略、宏包）位于「服务台」页签内。',
            theme: this.theme,
          })
        }
      }
      .width('100%')
      // 底部 112vp：给悬浮 dock 留出净空（24vp 悬浮边距 + ~50vp 栏体），
      // 滚到底时「关于」分组不再被 dock 盖住。
      .padding({ left: 16, right: 16, bottom: this.bottomSafeHeight + 112 })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.theme.bgPrimary)
    .scrollBar(BarState.Auto)
    .align(Alignment.Top)
  }

  /** ---- 分组包装（T114）：宽/窄两分支共用同一份 SettingsGroup 配置 ---- */

  @Builder
  private AppearanceGroup_() {
    SettingsGroup({
      title: '外观与光感', theme: this.theme,
      content: (): void => { this.AppearanceContent_(); },
    })
  }

  @Builder
  private GeneralGroup_() {
    SettingsGroup({
      title: '通用', theme: this.theme,
      content: (): void => { this.GeneralContent_(); },
    })
  }

  @Builder
  private AboutGroup_() {
    SettingsGroup({
      title: '关于', theme: this.theme,
      content: (): void => { this.AboutContent_(); },
    })
  }

  @Builder
  private DeveloperGroup_() {
    SettingsGroup({
      title: '开发者', theme: this.theme,
      content: (): void => { this.DeveloperContent_(); },
    })
  }

  /** 主题与沉浸光感：保存/预览事务全部回调给宿主 Index。 */
  @Builder
  private AppearanceContent_() {
    ThemeSettings({
      theme: this.theme,
      selection: this.themeSelection,
      saving: this.themeSaving,
      active: true,
      onPreview: (selection: ThemeSelection | undefined): void => { this.onThemePreview(selection); },
      onSave: async (selection: ThemeSelection): Promise<void> => { await this.onThemeSave(selection); },
    })
    SettingsDivider({ theme: this.theme })
    ImmersiveLightSettings({
      theme: this.theme,
      preferences: this.immersiveLight,
      saving: this.immersiveLightSaving,
      saveError: this.immersiveLightSaveError,
      status: immersiveLightStatus(this.immersiveLight),
      hasPresets: this.hasManualPresets_,
      onChange: (preferences: ImmersiveLightPreferences): void => { this.onImmersiveLightChange(preferences); },
    })
  }

  /** 通用入口：更新、日志、消息、反馈、赞助与政策。 */
  @Builder
  private GeneralContent_() {
    SettingsValueRow({
      title: '软件更新', description: '检查新版本并下载安装',
      value: this.updateDot ? '有新版本' : '',
      showIcon: true, icon: AppIconName.CloudDownload, theme: this.theme,
      controlId: 'ahcl-settings-software-update',
      onAction: (): void => { this.openPage_('pages/SoftwareUpdatePage'); },
    })
    SettingsDivider({ theme: this.theme })
    SettingsValueRow({
      title: '更新日志', description: '查看各版本变更明细',
      showIcon: true, icon: AppIconName.History, theme: this.theme,
      controlId: 'ahcl-settings-changelog',
      onAction: (): void => { this.openPage_('pages/ChangelogPage'); },
    })
    SettingsDivider({ theme: this.theme })
    SettingsValueRow({
      title: '消息中心', description: '通知与历史消息',
      showIcon: true, icon: AppIconName.Notification, theme: this.theme,
      controlId: 'ahcl-settings-message-center',
      onAction: (): void => { this.openPage_('pages/MessageCenterPage'); },
    })
    SettingsDivider({ theme: this.theme })
    SettingsValueRow({
      title: '帮助与反馈', description: '问题反馈与使用帮助',
      showIcon: true, icon: AppIconName.Help, theme: this.theme,
      controlId: 'ahcl-settings-feedback',
      onAction: (): void => { this.openPage_('pages/FeedbackPage'); },
    })
    SettingsDivider({ theme: this.theme })
    SettingsValueRow({
      title: '赞助支持', description: '支持项目的持续开发',
      showIcon: true, icon: AppIconName.Celebrate, theme: this.theme,
      controlId: 'ahcl-settings-sponsor',
      onAction: (): void => { this.openPage_('pages/SponsorPage'); },
    })
    SettingsDivider({ theme: this.theme })
    SettingsValueRow({
      title: '隐私政策', description: '随包隐私说明与许可致谢',
      showIcon: true, icon: AppIconName.Info, theme: this.theme,
      controlId: 'ahcl-settings-policy',
      onAction: (): void => { this.openPage_('pages/LocalPolicyPage'); },
    })
  }

  @Builder
  private AboutContent_() {
    SettingsValueRow({
      title: '关于 Ayakaleaf', description: '版本信息与联系方式',
      showIcon: true, icon: AppIconName.AppLogo, theme: this.theme,
      controlId: 'ahcl-settings-about',
      onAction: (): void => { this.openPage_('pages/AboutPage'); },
    })
  }

  @Builder
  private DeveloperContent_() {
    SettingsValueRow({
      title: '开发者工具', description: '诊断与调试入口',
      showIcon: true, icon: AppIconName.Construction, theme: this.theme,
      controlId: 'ahcl-settings-devtools',
      onAction: (): void => { this.openPage_('pages/DevToolsPage'); },
    })
  }

  /** 既有独立页面继续由原 router 所有；失败给出可见反馈，不静默吞掉导航错误。 */
  private openPage_(url: string): void {
    this.getUIContext().getRouter().pushUrl({ url }).catch((): void => {
      this.getUIContext().getPromptAction().showToast({ message: '页面打开失败，请重试' });
    });
  }
}
