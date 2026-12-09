import { applyNativeTheme } from '../components/AppTheme';
/**
 * FeedbackPage.ets — 帮助与反馈页（暂留空）
 *
 * 旧版内嵌 AMCL-web 反馈表单（图片上传 + 蜜罐 + 防机器人）随品牌切换一并下线；
 * 本页暂时保留路由与占位视图，后续接入新的反馈渠道时再恢复内容。
 *
 * 入口：SettingsTab「帮助与反馈」行 → router.pushUrl('pages/FeedbackPage')。
 */

import { common, ConfigurationConstant } from '@kit.AbilityKit';
import { ThemeColors, ThemeMode, ThemeSelection, resolveTheme, resolveIsDark, AppIconName } from 'commons';
import { currentThemeSelection } from 'feature_ayakaleaf';
import { ImmersiveTitleScaffold } from '../components/ImmersiveTitleScaffold';
import { AppIcon } from '../components/AppIcon';

@Entry
@Component
struct FeedbackPage {
  @State theme: ThemeColors = resolveTheme(ThemeMode.SYSTEM, false)
  @StorageProp('topRectHeight') topSafeHeight: number = 0
  @StorageProp('currentColorMode') @Watch('onColorModeChange') currentColorMode: number = 0
  /** 同进程主题确认后重建本页快照；不触发业务重载、偏好写入或新的窗口订阅。 */
  @StorageProp('appThemeRevision') @Watch('onColorModeChange') private appThemeRevision: number = 0;

  private context: common.UIAbilityContext = AppStorage.get<common.UIAbilityContext>('uiAbilityContext')!

  aboutToAppear() {
    this.applyTheme_()
  }

  private applyTheme_() {
    let systemIsDark = (this.currentColorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK)
    const selection: ThemeSelection = currentThemeSelection(this.context)
    let mode = selection.mode
    this.theme = resolveTheme(mode, resolveIsDark(mode, systemIsDark), selection.accent)
    applyNativeTheme(this.theme);
  }

  onColorModeChange() {
    this.applyTheme_()
  }

  /** 缓存路由再次显示时补取确认主题，只更新显示快照。 */
  onPageShow(): void { this.applyTheme_(); }

  /** 占位正文：图标加一句说明，保持主题色与空态视觉一致。 */
  @Builder
  private PlaceholderContent_() {
    Column({ space: 12 }) {
      AppIcon({ name: AppIconName.Construction, iconSize: 44, color: this.theme.textHint })
      Text('页面建设中，敬请期待').fontSize(15).fontColor(this.theme.textHint)
    }.width('100%').layoutWeight(1).justifyContent(FlexAlign.Center).alignItems(HorizontalAlign.Center)
  }

  build() {
    Column() {
      ImmersiveTitleScaffold({
        title: '帮助与反馈', emphasizedTitle: true, theme: this.theme, topSafeHeight: this.topSafeHeight,
        surfaceColor: this.theme.bgPrimary,
        onBack: (): void => { this.getUIContext().getRouter().back(); },
        content: (): void => { this.PlaceholderContent_(); }
      })
    }.width('100%').height('100%').backgroundColor(this.theme.bgPrimary)
  }
}
