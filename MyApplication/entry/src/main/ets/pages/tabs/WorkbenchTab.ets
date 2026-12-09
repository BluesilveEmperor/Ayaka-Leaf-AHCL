/**
 * WorkbenchTab.ets — 底部 dock「工作台」页签（T078）。
 *
 * 与 v1「服务台内部 PageMode.WORKBENCH」的差别只在宿主：工作台升级为独立页签，
 * 但 ArkWeb、会话注入与「先启动服务」引导仍全部由 AyakaleafWorkbenchPage 承载。
 *
 * 端点心跳轮询仍归服务台页签所有（AyakaleafServicePage 启动 discovery）；
 * 本页签只订阅 AyakaleafStatus 单例，并在需要取址/开户时同步 refreshNow()
 * 读一次 endpoint.json——不建立第二个轮询器，也不重复管理员提权逻辑。
 */
import { common } from '@kit.AbilityKit';
import { ThemeColors, AppLogger, LOG_DOMAIN_AYAKALEAF } from 'commons';
import {
  AyakaleafState, AyakaleafStatus, AyakaleafStatusSnapshot,
  AyakaleafService, AyakaleafSettingsStore, AyakaleafSettingsData,
  LocalUserRecord, LocalUserStore, OverleafAccountService,
} from 'feature_ayakaleaf';
import { AyakaleafWorkbenchPage } from '../ayakaleaf/AyakaleafWorkbenchPage';

const TAG = 'WorkbenchTab';

@Component
export struct WorkbenchTab {
  @Prop theme: ThemeColors = {} as ThemeColors;
  @Prop topSafeHeight: number = 0;
  @Prop bottomSafeHeight: number = 0;
  @State private snapshot: AyakaleafStatusSnapshot = {
    state: AyakaleafState.NOT_DEPLOYED, detail: '', changedAt: 0,
  };
  /** 只在 RUNNING 时非空；其余状态工作台页自会显示「先启动服务」引导。 */
  @State private siteUrl: string = '';
  /** 会话丢失提示（onSessionLost）。横幅自持，不引入全局消息通道。 */
  @State private sessionLostHint: string = '';
  /** 由 Index 注入：退出工作台 = 跳回服务台页签（状态机仍在那里）。 */
  onExit: () => void = (): void => {};
  private context_: common.UIAbilityContext = AppStorage.get<common.UIAbilityContext>('uiAbilityContext')!;
  private service_: AyakaleafService | null = null;
  private account_: OverleafAccountService | null = null;
  private userStore_: LocalUserStore | null = null;
  private settings_: AyakaleafSettingsStore | null = null;
  private settingsData_: AyakaleafSettingsData | null = null;
  private unsubscribe_: (() => void) | null = null;

  aboutToAppear(): void {
    // 门面可为 null（拿不到公共下载目录）：此时工作台页只会显示引导，不影响构建。
    this.service_ = AyakaleafService.create(this.context_);
    this.userStore_ = new LocalUserStore(this.context_);
    this.settings_ = new AyakaleafSettingsStore(this.context_);
    this.settingsData_ = this.settings_.load();
    // 站点地址用提供者形式传入——VM 的 NAT 地址会变，不能缓存字符串（与 v1 一致）。
    this.account_ = new OverleafAccountService(this.context_, (): string => this.siteAddress_());
    this.unsubscribe_ = AyakaleafStatus.instance().subscribe((s: AyakaleafStatusSnapshot): void => {
      this.snapshot = s;
      this.syncSiteUrl_();
    });
    this.snapshot = AyakaleafStatus.instance().snapshot();
    this.syncSiteUrl_();
  }

  aboutToDisappear(): void {
    if (this.unsubscribe_ !== null) this.unsubscribe_();
    this.unsubscribe_ = null;
  }

  /** 工作台地址。按首选语言落到对应端口（语言靠端口区分，不靠路径）。 */
  private syncSiteUrl_(): void {
    if (this.service_ === null || this.snapshot.state !== AyakaleafState.RUNNING) {
      this.siteUrl = '';
      return;
    }
    // 同步读一次心跳再取址：轮询归服务台页签，这里只保证「现在」这一刻的端点正确。
    this.service_.discovery().refreshNow();
    if (this.settingsData_ !== null) {
      this.siteUrl = this.service_.siteUrlForLanguage(
        this.settingsData_.language.preferredLanguage,
        this.settingsData_.language.enabledLanguages);
    } else {
      this.siteUrl = this.service_.siteUrl();
    }
  }

  private siteAddress_(): string {
    if (this.service_ === null) return '';
    this.service_.discovery().refreshNow();
    return this.service_.siteUrl();
  }

  /**
   * 工作台会话提供者：按需开户/登录，返回 `overleaf.sid`。
   * 失败返回空串而不是抛出——工作台仍应能打开到登录页（用户可以手工登录）。
   * 管理员提权不做第二次：那是服务台页签ensureAdminGrant_的职责。
   */
  private async provideSession_(): Promise<string> {
    if (this.account_ === null || this.userStore_ === null) return '';
    const user: LocalUserRecord | null = this.userStore_.current();
    if (user === null) return '';
    try {
      return await this.account_.ensureSession(user.userName);
    } catch (e) {
      const err = e as Error;
      AppLogger.warn(TAG, `免登录失败：${err.message}`, e as Object, LOG_DOMAIN_AYAKALEAF);
      return '';
    }
  }

  build() {
    Column() {
      if (this.sessionLostHint.length > 0) {
        Text(this.sessionLostHint)
          .fontSize(12)
          .fontColor(this.theme.warningText)
          .padding({ left: 16, right: 16, top: 6, bottom: 6 })
          .width('100%')
      }
      AyakaleafWorkbenchPage({
        theme: this.theme,
        topSafeHeight: 0,
        siteUrl: this.siteUrl,
        serviceRunning: this.snapshot.state === AyakaleafState.RUNNING,
        sessionProvider: (): Promise<string> => this.provideSession_(),
        onSessionLost: (): void => {
          this.sessionLostHint = '服务端登录状态已失效，请到服务台-账户中心重置密码。';
        },
        onExit: (): void => { this.onExit(); },
      })
    }
    .width('100%')
    .height('100%')
  }
}
