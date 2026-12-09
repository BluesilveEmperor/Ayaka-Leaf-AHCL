/**
 * EntryAbility.ets — AHCL 主 Ability（US0/T078 重写）
 *
 * 旧 AMCL 的 EntryAbility 承载了 native 下载引擎、Java 游戏会话、输入桥、
 * 侧载签名恢复等十余条 MC 生命周期链，全部随 native/JVM 域删除。
 * AHCL 是纯 ArkTS 应用：本类只保留三类职责——
 *
 *   1. 进程级 AppStorage 事实（UIAbilityContext / 深浅色 / 前后台标记）；
 *   2. 窗口装配（沉浸式全屏、安全区高度、窗口尺寸缓存、主题跟随）；
 *   3. 下载活动账本的进程归属配置（TaskActivityOwner，已迁 commons）。
 *
 * 产品轨（store/sideload/desktop）仍由各源集的 ProductBuildProfile 声明，
 * DistributionPolicy 据此配置分发语义；不再有任何 native/Java 桥接。
 */

import { AbilityConstant, ConfigurationConstant, Configuration, UIAbility, Want, common } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import {
  AppLogger, LogTags, LOG_DOMAIN_LAUNCH,
  DistributionPolicy, DistributionChannel,
  getTaskActivityOwner,
} from 'commons';
import { ProductBuildProfile } from 'entry/ProductBuildProfile';

const TAG = LogTags.ENTRY_ABILITY;

export default class EntryAbility extends UIAbility {
  private windowClass: window.Window | null = null;

  onCreate(want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    // 分发轨：store 轨走商店语义，其余（含 desktop 侧载）一律 Sideload。
    DistributionPolicy.configure(ProductBuildProfile.storeChannel ? DistributionChannel.Store : DistributionChannel.Sideload);
    // API NEXT 迁移：UIAbilityContext 缓存到 AppStorage，页面经 AppStorage.get('uiAbilityContext') 取用。
    AppStorage.setOrCreate<common.UIAbilityContext>('uiAbilityContext', this.context);
    // 深浅色状态（供 UI 层 @StorageProp 读取）。
    AppStorage.setOrCreate<ConfigurationConstant.ColorMode>('currentColorMode', this.context.config.colorMode);
    // 下载活动账本的进程归属：filesDir 双根（模块/应用）与旧版一致，Ability 重建不重复初始化。
    try {
      getTaskActivityOwner().configure(this.context.filesDir, this.context.getApplicationContext().filesDir);
    } catch (e) {
      AppLogger.warn(TAG, 'TaskActivityOwner configure failed', e as Object, LOG_DOMAIN_LAUNCH);
    }
    AppLogger.info(TAG, `AHCL EntryAbility onCreate (product=${ProductBuildProfile.product})`, LOG_DOMAIN_LAUNCH);
  }

  onDestroy(): void {
    getTaskActivityOwner().setForeground(false);
    AppLogger.info(TAG, 'Ability onDestroy', LOG_DOMAIN_LAUNCH);
    AppLogger.flush();
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    AppLogger.info(TAG, 'Ability onWindowStageCreate', LOG_DOMAIN_LAUNCH);
    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        AppLogger.error(TAG, 'Failed to load the content', err as Object, LOG_DOMAIN_LAUNCH);
        return;
      }
      this.windowClass = windowStage.getMainWindowSync();
      // 沉浸式全屏：安全区高度交由各页面按 AppStorage 事实自行让位。
      this.windowClass.setWindowLayoutFullScreen(true);
      const topArea = this.windowClass.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
      const bottomArea = this.windowClass.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
      const uiContext = this.windowClass.getUIContext();
      this.windowClass.on('windowSizeChange', this.updateWindowSize);
      AppStorage.setOrCreate<number>('topRectHeight', uiContext.px2vp(topArea.topRect.height));
      AppStorage.setOrCreate<number>('bottomRectHeight', uiContext.px2vp(bottomArea.bottomRect.height));
      try {
        const winRect = this.windowClass.getWindowProperties().windowRect;
        AppStorage.setOrCreate<number>('screenWidthVp', uiContext.px2vp(winRect.width));
        AppStorage.setOrCreate<number>('screenHeightVp', uiContext.px2vp(winRect.height));
      } catch (e) {
        AppLogger.warn(TAG, 'Failed to cache window size', e as Object, LOG_DOMAIN_LAUNCH);
      }
    });
  }

  onWindowStageDestroy(): void {
    this.windowClass?.off('windowSizeChange', this.updateWindowSize);
    AppLogger.info(TAG, 'Ability onWindowStageDestroy', LOG_DOMAIN_LAUNCH);
  }

  private updateWindowSize = (size: window.Size): void => {
    if (this.windowClass === null) return;
    const ui = this.windowClass.getUIContext();
    AppStorage.setOrCreate<number>('screenHeightVp', ui.px2vp(size.height));
    AppStorage.setOrCreate<number>('screenWidthVp', ui.px2vp(size.width));
    const top = this.windowClass.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
    const bottom = this.windowClass.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
    AppStorage.setOrCreate<number>('topRectHeight', ui.px2vp(top.topRect.height));
    AppStorage.setOrCreate<number>('bottomRectHeight', ui.px2vp(bottom.bottomRect.height));
  };

  onForeground(): void {
    // 消息投递按前后台分流（前台=灵动弹窗，后台=系统通知），见 AppNotifier。
    AppStorage.setOrCreate<boolean>('appInForeground', true);
    getTaskActivityOwner().setForeground(true);
    AppLogger.info(TAG, 'Ability onForeground', LOG_DOMAIN_LAUNCH);
  }

  onBackground(): void {
    AppStorage.setOrCreate<boolean>('appInForeground', false);
    getTaskActivityOwner().setForeground(false);
    AppLogger.info(TAG, 'Ability onBackground', LOG_DOMAIN_LAUNCH);
  }

  onConfigurationUpdate(newConfig: Configuration): void {
    const currentColorMode: ConfigurationConstant.ColorMode | undefined = AppStorage.get('currentColorMode');
    if (currentColorMode !== newConfig.colorMode) {
      AppStorage.setOrCreate<ConfigurationConstant.ColorMode>('currentColorMode', newConfig.colorMode);
    }
  }
}
