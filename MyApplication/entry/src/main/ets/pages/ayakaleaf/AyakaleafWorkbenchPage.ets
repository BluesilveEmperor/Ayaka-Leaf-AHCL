/**
 * AyakaleafWorkbenchPage.ets — 工作台页装配（US5/T034）。
 *
 * 这一层只做三件事，且每件都必须做对：
 *   1. 判断「现在能不能打开工作台」——服务没跑就绝不给一个空白 WebView；
 *   2. 把站点地址与会话凭据交给 AyakaleafWeb；
 *   3. 提供「回服务台」的出口。
 *
 * 关于免登录：会话 Cookie 来自本地账号体系（US6）。`sessionProvider` 由服务台注入，
 * 内部走 OverleafAccountService.ensureSession()——首次会自动开户，凭据失效会自愈。
 * 本页仍然容忍 provider 失败（返回空串）：那样工作台会停在登录页，用户可手工登录，
 * 不会因为「免登录没拿到」把整个工作台挡在外面。
 */
import {
  ThemeColors, COLOR_TEXT_SECONDARY, COLOR_ERROR
} from 'commons';
import { AyakaleafWeb } from '../../components/AyakaleafWeb';

@Component
export struct AyakaleafWorkbenchPage {
  @Prop theme: ThemeColors = {} as ThemeColors;
  @Prop topSafeHeight: number = 0;
  /** 站点根地址；空串表示服务不可用。 */
  @Prop siteUrl: string = '';
  /** 服务当前是否处于 Running。未运行时不允许打开。 */
  @Prop serviceRunning: boolean = false;

  /** 取会话 sid。账号层就绪后由父级传入真实实现。 */
  sessionProvider: () => Promise<string> = async (): Promise<string> => '';
  /** 会话彻底失效。 */
  onSessionLost: () => void = (): void => {};
  /** 返回服务台。 */
  onExit: () => void = (): void => {};

  @State private sessionId: string = '';
  @State private sessionLoaded: boolean = false;

  aboutToAppear(): void {
    void this.loadSession_();
  }

  private async loadSession_(): Promise<void> {
    try {
      this.sessionId = await this.sessionProvider();
    } catch (_) {
      // 取不到就按「无凭据」处理：工作台仍可打开，只是需要手动登录。
      this.sessionId = '';
    } finally {
      this.sessionLoaded = true;
    }
  }

  /** 只有「服务在跑 + 地址可用」才渲染工作台；否则给可执行的下一步。 */
  private canOpen_(): boolean {
    return this.serviceRunning && this.siteUrl.length > 0;
  }

  build() {
    Column() {
      if (this.canOpen_()) {
        // 会话还没取回来时先不挂 Web：否则会先用空 Cookie 打开一次登录页、再刷新一次，
        // 用户会看到闪一下的跳转，体验上像「登录状态丢了」。
        if (!this.sessionLoaded) {
          Column({ space: 12 }) {
            LoadingProgress().width(40).height(40).color(this.theme.primary ?? '#007DFF')
            Text('正在准备工作台…').fontSize(13).fontColor(COLOR_TEXT_SECONDARY)
          }
          .width('100%')
          .height('100%')
          .justifyContent(FlexAlign.Center)
        } else {
          AyakaleafWeb({
            theme: this.theme,
            topSafeHeight: this.topSafeHeight,
            siteUrl: this.siteUrl,
            sessionId: this.sessionId,
            onRelogin: (): Promise<string> => this.sessionProvider(),
            onSessionLost: (): void => { this.onSessionLost(); },
            onExit: (): void => { this.onExit(); },
          })
        }
      } else {
        Column({ space: 16 }) {
          Text(this.siteUrl.length === 0 ? '服务还没有就绪' : '服务当前未运行')
            .fontSize(17)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.theme.textPrimary ?? '#000000')
          Text(this.siteUrl.length === 0
            ? '还没有发现服务端点。请先在引导页完成部署，并在融合开发引擎里保持 Linux 环境运行。'
            : '工作台需要服务栈处于运行状态。请回到服务台点击「启动服务」，启动完成后再打开。')
            .fontSize(13)
            .lineHeight(20)
            .fontColor(COLOR_TEXT_SECONDARY)
            .textAlign(TextAlign.Center)
            .width('82%')
          Text('回到服务台')
            .fontSize(14)
            .fontColor(this.theme.textOnPrimary ?? '#FFFFFF')
            .padding({ left: 24, right: 24, top: 10, bottom: 10 })
            .backgroundColor(this.theme.primary ?? '#007DFF')
            .borderRadius(20)
            .onClick((): void => { this.onExit(); })
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .padding({ top: this.topSafeHeight })
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.theme.bgPrimary ?? '#F1F3F5')
  }
}
