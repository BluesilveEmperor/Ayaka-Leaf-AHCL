/**
 * AyakaleafWeb.ets — Ayakaleaf 工作台的 ArkWeb 宿主（US5）。
 *
 * 职责：把**本地自托管站点**（`http://<VM-IP>:8080`）装进应用里，并解决两件让「一体化」
 * 成立的事：
 *   1. 免登录——把已保存的 `overleaf.sid` 注入该站点的 Cookie，用户点开就是项目列表；
 *   2. 会话自愈——sid 过期时自动用保存的凭据重登并重新注入（最多 2 次），
 *      超过就停在登录页并明确告知，而不是让用户对着一个反复跳转的页面猜。
 *
 * 与既有 Web 策略的关系（**这是一条经过确认的例外，不是疏忽**）：
 * 项目原本在 `WebHostView` 里对 store 渠道一律不渲染 Web（「此版本不提供网页功能」），
 * 那条规则针对的是打开任意外部网页。Ayakaleaf 工作台指向的是宿主机 NAT 网段内的
 * 本地站点，属于用户自己机器上的服务，因此这里开一条受控例外：
 *   - 仅当地址落在**本机/私有网段**（127.x、10.x、172.16-31.x、192.168.x、169.254.x）才放行；
 *   - 公网地址在 store 渠道仍然拒绝，行为与既有策略一致。
 * 放行判据集中在 `isLocalSiteAddress()`，任何新入口都必须走它，不要各处复制判断。
 */
import { common, Want } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { webview } from '@kit.ArkWeb';
import {
  AppLogger, LOG_DOMAIN_AYAKALEAF,
  ThemeColors, COLOR_ERROR, COLOR_TEXT_SECONDARY
} from 'commons';

const TAG: string = 'AyakaleafWeb';

/** 自动重登次数上限。超过就不再尝试——无限重试会掩盖「凭据真的失效了」这件事。 */
const MAX_RELOGIN: number = 2;

/**
 * InjectionBundle 单脚本条目（US7 / US-A / US-B / US-C，D21 合并注入）。
 *
 * 每个脚本自带 IIFE 内幂等守卫（重复注入不叠加监听）；`guardExpr` 用于注入前
 * 预检跳过已生效项、注入后回读校验。
 *
 * 注意：symbol-patch（US14 / T067）**不在**本清单——PCL 源件是 VM 内 Node 补丁
 * （require fs/path/vm，改写 web 前端 bundle 文件），无法在 runJavaScript 里执行；
 * 它由 Agent 起栈时在 VM 侧落盘（agent.js 的 runSymbolPatch），浏览器自动吃到
 * 补丁后的产物，无需浏览器端注入。
 */
interface InjectionEntry {
  /** 日志与排障用名称。 */
  name: string;
  /** rawfile 相对路径（以 ayakaleaf/ 开头）。 */
  rawfilePath: string;
  /** 幂等守卫表达式（形如 `!!window.__ayakaXxx`），求值结果为 true 表示已生效。 */
  guardExpr: string;
}

/** 注入清单：顺序即拼接顺序。 */
const INJECTION_BUNDLE: InjectionEntry[] = [
  { name: 'editor-synctex', rawfilePath: 'ayakaleaf/editor-synctex.js',
    guardExpr: '!!window.__ayakaTexSyncSelection' },
  { name: 'import-errors-zh', rawfilePath: 'ayakaleaf/import-errors-zh.js',
    guardExpr: '!!window.__ayakaImportErrorsZh' },
  { name: 'compile-errors-zh', rawfilePath: 'ayakaleaf/compile-errors-zh.js',
    guardExpr: '!!window.__ayakaCompileErrorsZh' },
  { name: 'pdf-reverse-sync', rawfilePath: 'ayakaleaf/pdf-reverse-sync.js',
    guardExpr: '!!window.__ayakaPdfReverseSync' },
];

/**
 * 合并注入的长度上限（字符）。拼接超过该值时放弃合并、降级为逐脚本分次注入，
 * 避免 runJavaScript 单次载荷过大（真机长度上限未定，见开放问题 6，此处取保守值）。
 */
const INJECTION_MERGE_LIMIT: number = 2 * 1024 * 1024;

/**
 * 地址是否属于本机或私有网段。
 *
 * 只接受 http（本地站点没有证书，https 会直接握手失败），且必须能解析出 IPv4 私网地址。
 * 域名一律不放行：VM 只有 NAT 地址，任何域名都意味着指向了外部服务。
 */
export function isLocalSiteAddress(url: string): boolean {
  const match: RegExpMatchArray | null = url.match(/^http:\/\/([^/:]+)(:\d+)?(\/|$)/);
  if (match === null) return false;
  const host: string = match[1];
  const ipv4: RegExpMatchArray | null = host.match(/^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/);
  if (ipv4 === null) return false;
  const a: number = Number(ipv4[1]);
  const b: number = Number(ipv4[2]);
  if (a === 127) return true;
  if (a === 10) return true;
  if (a === 172 && b >= 16 && b <= 31) return true;
  if (a === 192 && b === 168) return true;
  if (a === 169 && b === 254) return true;
  return false;
}

@Component
export struct AyakaleafWeb {
  @Prop theme: ThemeColors = {} as ThemeColors;
  @Prop topSafeHeight: number = 0;
  /** 站点根地址，形如 `http://192.168.1.5:8080`（由 AyakaleafService.siteUrl() 提供）。 */
  @Prop siteUrl: string = '';
  /** 当前保存的会话 Cookie 值（不含 `overleaf.sid=` 前缀）。 */
  @Prop sessionId: string = '';

  /** 需要用保存的凭据重新登录，返回新的 sid；失败返回空串。由账号层实现（T041）。 */
  onRelogin: () => Promise<string> = async (): Promise<string> => '';
  /** 会话彻底失效（重登次数用尽）。父级应引导用户去账户中心重置密码。 */
  onSessionLost: () => void = (): void => {};
  /** 退出工作台。 */
  onExit: () => void = (): void => {};

  @State private loading: boolean = true;
  @State private loadFailed: boolean = false;
  @State private sessionLost: boolean = false;
  @State private noticeText: string = '';

  private context_: common.UIAbilityContext = AppStorage.get<common.UIAbilityContext>('uiAbilityContext')!;
  private controller_: webview.WebviewController = new webview.WebviewController();
  /** 是否已经注入过 Cookie。用于区分「首次进登录页」与「会话失效被踢回登录页」。 */
  private injected_: boolean = false;
  private reloginCount_: number = 0;
  /** 正在重登：避免 onPageEnd 在一次跳转里重复触发。 */
  private relogging_: boolean = false;
  /** InjectionBundle 各脚本文本缓存（key = rawfilePath；空串表示读取失败，永久降级）。 */
  private bundleTexts_: Map<string, string> = new Map();
  /** 正在执行合并注入：onPageEnd 重入时直接跳过。 */
  private injecting_: boolean = false;

  /**
   * 是否允许渲染 Web。
   *
   * 门控只有一条：**必须是本机/私有网段地址**。它同时满足了两个约束——
   *   - 工作台本来就只服务本地站点，公网地址没有任何正当用途，直接拒绝；
   *   - store 渠道的例外也就被限定在这条判据内，不会变成「任意网页都能打开」。
   * 所以这里不需要再判渠道，也不该判——多一个分支只会让「到底放行了什么」更难说清。
   */
  private allowed_(): boolean {
    if (this.siteUrl.length === 0) return false;
    return isLocalSiteAddress(this.siteUrl);
  }

  aboutToAppear(): void {
    if (!this.allowed_()) {
      this.loading = false;
      this.noticeText = this.siteUrl.length === 0
        ? '服务尚未就绪，无法打开工作台。'
        : '工作台只允许访问本机或局域网地址，当前地址不符合要求。';
      return;
    }
    this.injectSession_();
  }

  /**
   * 注入会话 Cookie。
   *
   * 不写 Domain 属性：用 url 形式注入时宿主会自动绑定到该 IP 的 host，
   * 手写 `Domain=<ip>` 在有端口/网段切换时容易失效（Cookie 是按 host 存取的）。
   */
  private injectSession_(): void {
    if (this.sessionId.length === 0) return;
    // 值里出现分号/换行会截断或伪造 Cookie 属性，直接判为无效值而不是注入一个坏 Cookie。
    if (/[;\r\n]/.test(this.sessionId)) {
      AppLogger.warn(TAG, '会话 Cookie 含非法字符，跳过注入', null, LOG_DOMAIN_AYAKALEAF);
      return;
    }
    try {
      webview.WebCookieManager.configCookieSync(this.siteUrl, `overleaf.sid=${this.sessionId}; Path=/`);
      this.injected_ = true;
    } catch (e) {
      AppLogger.warn(TAG, '注入会话 Cookie 失败', e as Object, LOG_DOMAIN_AYAKALEAF);
    }
  }

  /**
   * 读取注入脚本全文（只读一次，缓存于 bundleTexts_）。
   *
   * 每个脚本只在首次需要时从 rawfile 解一次；读失败则该脚本永久降级
   * （对应功能失效但工作台照常可用），不重试。
   */
  private bundleScript_(entry: InjectionEntry): string {
    const cached: string | undefined = this.bundleTexts_.get(entry.rawfilePath);
    if (cached !== undefined) return cached;
    let text: string = '';
    try {
      const bytes: Uint8Array =
        this.context_.resourceManager.getRawFileContentSync(entry.rawfilePath);
      const decoder: util.TextDecoder = util.TextDecoder.create('utf-8');
      text = decoder.decodeToString(bytes);
      AppLogger.info(TAG, `注入脚本已载入（${entry.name}，${text.length} 字符）`, LOG_DOMAIN_AYAKALEAF);
    } catch (e) {
      text = '';
      AppLogger.warn(TAG, `注入脚本读取失败，${entry.name} 功能降级`, e as Object, LOG_DOMAIN_AYAKALEAF);
    }
    this.bundleTexts_.set(entry.rawfilePath, text);
    return text;
  }

  /** 读回单个脚本的幂等守卫。异常一律按「未生效」处理（让注入流程继续）。 */
  private async readGuard_(entry: InjectionEntry): Promise<boolean> {
    try {
      const result: string = await this.controller_.runJavaScript(entry.guardExpr);
      return result === 'true';
    } catch (e) {
      return false;
    }
  }

  /** 逐脚本分次注入兜底：单脚本失败只记日志，不影响其余脚本。 */
  private async injectOneByOne_(entries: InjectionEntry[]): Promise<void> {
    for (const entry of entries) {
      const script: string = this.bundleScript_(entry);
      if (script.length === 0) continue;
      try {
        await this.controller_.runJavaScript(script);
      } catch (e) {
        AppLogger.warn(TAG, `脚本分次注入失败（${entry.name}）`, e as Object, LOG_DOMAIN_AYAKALEAF);
      }
    }
  }

  /**
   * InjectionBundle 合并注入（D21）。
   *
   * 只在 `onPageEnd` 注入（不在 `onControllerAttached`——那时控制器还没绑定文档，
   * runJavaScript 必然失败）；每次导航（含刷新、往返登录页）后触发，满足「导航/刷新
   * 自动重注入」。流程：
   *   1. 逐脚本守卫预检——已生效的跳过（页面内多次 onPageEnd 时不重复注入）；
   *   2. 待注入脚本拼接为一次 `runJavaScript`（降低调用次数与页面加载开销）；
   *   3. 拼接超限或合并注入异常 → 兜底为逐脚本分次注入；
   *   4. 注入后逐脚本守卫回读校验，未生效仅记日志（真机排障用），绝不阻断工作台。
   */
  private async injectBundle_(): Promise<void> {
    if (this.injecting_) return;
    this.injecting_ = true;
    try {
      const pending: InjectionEntry[] = [];
      for (const entry of INJECTION_BUNDLE) {
        const script: string = this.bundleScript_(entry);
        if (script.length === 0) continue; // rawfile 读取失败，已记日志并降级
        const active: boolean = await this.readGuard_(entry);
        if (active) continue; // 幂等：脚本自身守卫已生效
        pending.push(entry);
      }
      if (pending.length === 0) return;
      const texts: string[] = [];
      for (const entry of pending) {
        texts.push(this.bundleScript_(entry));
      }
      const merged: string = texts.join('\n;\n');
      if (merged.length <= INJECTION_MERGE_LIMIT) {
        try {
          await this.controller_.runJavaScript(merged);
        } catch (e) {
          AppLogger.warn(TAG, '合并注入失败，降级为逐脚本分次注入', e as Object, LOG_DOMAIN_AYAKALEAF);
          await this.injectOneByOne_(pending);
        }
      } else {
        AppLogger.info(TAG,
          `拼接超限（${merged.length} 字符），逐脚本分次注入`, LOG_DOMAIN_AYAKALEAF);
        await this.injectOneByOne_(pending);
      }
      // 守卫回读校验：确认脚本真的执行了（runJavaScript 不报错 ≠ 脚本生效——
      // 脚本可能在被 CSP 拦截前就 return 了）。
      for (const entry of pending) {
        const ok: boolean = await this.readGuard_(entry);
        if (ok) {
          AppLogger.info(TAG, `注入生效：${entry.name}`, LOG_DOMAIN_AYAKALEAF);
        } else {
          AppLogger.warn(TAG, `注入后守卫未生效：${entry.name}`, null, LOG_DOMAIN_AYAKALEAF);
        }
      }
    } finally {
      this.injecting_ = false;
    }
  }

  /**
   * 页面加载完成后的会话检查。
   *
   * 判据：授权状态下仍落在 /login，说明 sid 没被接受。此时才重登——
   * 首次进入本来就可能是 /login（未注入时），那种情况重登只会多打一次接口。
   */
  private onPageEnded_(url: string): void {
    this.loading = false;
    const onLogin: boolean = url.indexOf('/login') >= 0;
    // InjectionBundle（联动/汉化/反向同步）与会话状态无关，先注入再走会话检查：重登会
    // 触发 refresh，刷新后 onPageEnd 会再调一次，所以这里不需要为「重登后要补注入」
    // 做额外补偿逻辑。登录页不注入——那里没有编辑器，注入了也只是白跑一遍脚本。
    if (!onLogin) void this.injectBundle_();
    if (this.sessionLost || this.relogging_) return;
    if (!onLogin || !this.injected_) return;
    if (this.sessionId.length === 0) {
      // 从来没有凭据：这是「未配置账号」，不是「会话失效」，不该触发重登。
      return;
    }
    if (this.reloginCount_ >= MAX_RELOGIN) {
      this.sessionLost = true;
      this.onSessionLost();
      return;
    }
    this.reloginCount_ += 1;
    void this.relogin_(this.reloginCount_);
  }

  private async relogin_(attempt: number): Promise<void> {
    this.relogging_ = true;
    this.noticeText = `登录状态已过期，正在重新登录（第 ${attempt} 次）…`;
    try {
      const sid: string = await this.onRelogin();
      if (sid.length > 0) {
        try {
          webview.WebCookieManager.configCookieSync(this.siteUrl, `overleaf.sid=${sid}; Path=/`);
        } catch (e) {
          AppLogger.warn(TAG, '重登后注入 Cookie 失败', e as Object, LOG_DOMAIN_AYAKALEAF);
        }
        this.noticeText = '';
        try {
          this.controller_.refresh();
        } catch (e) {
          AppLogger.warn(TAG, '刷新页面失败', e as Object, LOG_DOMAIN_AYAKALEAF);
        }
      } else {
        this.noticeText = '自动登录失败，请重新登录或到账户中心重置密码。';
      }
    } catch (e) {
      this.noticeText = '自动登录失败，请检查服务是否在运行。';
      AppLogger.warn(TAG, '自动重登异常', e as Object, LOG_DOMAIN_AYAKALEAF);
    } finally {
      this.relogging_ = false;
    }
  }

  /** 用系统浏览器打开。仅对本地站点放行（与 ArkWeb 例外同一判据）。 */
  private openExternally_(): void {
    if (!isLocalSiteAddress(this.siteUrl)) return;
    const want: Want = {
      action: 'ohos.want.action.viewData',
      entities: ['entity.system.browsable'],
      uri: `${this.siteUrl}/login`,
    };
    try {
      this.context_.startAbility(want);
    } catch (e) {
      AppLogger.warn(TAG, '打开系统浏览器失败', e as Object, LOG_DOMAIN_AYAKALEAF);
      try {
        this.getUIContext().getPromptAction().showToast({ message: '无法打开浏览器', duration: 2000 });
      } catch (_) { /* 提示失败不影响主流程 */ }
    }
  }

  private retry_(): void {
    this.loadFailed = false;
    this.loading = true;
    this.sessionLost = false;
    this.reloginCount_ = 0;
    try {
      this.controller_.refresh();
    } catch (e) {
      AppLogger.warn(TAG, '重试加载失败', e as Object, LOG_DOMAIN_AYAKALEAF);
    }
  }

  build() {
    Column() {
      // ---- 顶部条：返回 + 外部打开。工作台是全屏网页，但用户必须能退出去 ----
      Row({ space: 12 }) {
        Text('返回')
          .fontSize(14)
          .fontColor(this.theme.textPrimary ?? '#000000')
          .padding({ left: 10, right: 10, top: 6, bottom: 6 })
          .onClick((): void => { this.onExit(); })
        Blank()
        if (this.allowed_()) {
          Text('浏览器打开')
            .fontSize(13)
            .fontColor(COLOR_TEXT_SECONDARY)
            .padding({ left: 10, right: 10, top: 6, bottom: 6 })
            .onClick((): void => { this.openExternally_(); })
        }
      }
      .width('100%')
      .padding({ left: 12, right: 12, top: 8, bottom: 8 })

      if (this.noticeText.length > 0) {
        Text(this.noticeText)
          .fontSize(12)
          .fontColor(COLOR_TEXT_SECONDARY)
          .width('100%')
          .padding({ left: 16, right: 16, bottom: 8 })
      }

      // ---- 正文 ----
      Stack() {
        if (this.allowed_() && !this.loadFailed) {
          Web({ src: `${this.siteUrl}/login`, controller: this.controller_ })
            .width('100%')
            .height('100%')
            .darkMode(WebDarkMode.Auto)
            .cacheMode(CacheMode.Default)
            .domStorageAccess(true)
            .javaScriptAccess(true)
            // 本地站点是 http，页面内可能有混合内容（如 PDF 预览走 blob），全部放行。
            .mixedMode(MixedMode.All)
            .onPageEnd((event) => {
              if (event && event.url !== undefined) this.onPageEnded_(event.url);
              else this.loading = false;
            })
            .onErrorReceive((event) => {
              if (event && event.request && event.request.isMainFrame()) {
                this.loadFailed = true;
                this.loading = false;
                AppLogger.warn(TAG, '工作台主框架加载失败', null, LOG_DOMAIN_AYAKALEAF);
              }
            })
        }

        if (this.loading && !this.loadFailed && this.allowed_()) {
          Column({ space: 12 }) {
            LoadingProgress().width(40).height(40).color(this.theme.primary ?? '#007DFF')
            Text('正在加载工作台…').fontSize(13).fontColor(COLOR_TEXT_SECONDARY)
          }
          .width('100%')
          .height('100%')
          .justifyContent(FlexAlign.Center)
          .backgroundColor(this.theme.bgPrimary ?? '#F1F3F5')
        }

        if (this.loadFailed) {
          Column({ space: 16 }) {
            Text('工作台加载失败')
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.theme.textPrimary ?? '#000000')
            Text('服务可能刚启动或已停止。请先在服务台确认状态为「运行中」。')
              .fontSize(12)
              .fontColor(COLOR_TEXT_SECONDARY)
              .textAlign(TextAlign.Center)
              .width('80%')
            Row({ space: 12 }) {
              Text('重试')
                .fontSize(14)
                .fontColor(this.theme.textOnPrimary ?? '#FFFFFF')
                .padding({ left: 24, right: 24, top: 10, bottom: 10 })
                .backgroundColor(this.theme.primary ?? '#007DFF')
                .borderRadius(20)
                .onClick((): void => { this.retry_(); })
              Text('用浏览器打开')
                .fontSize(14)
                .fontColor(this.theme.textPrimary ?? '#000000')
                .padding({ left: 24, right: 24, top: 10, bottom: 10 })
                .borderRadius(20)
                .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
                .onClick((): void => { this.openExternally_(); })
            }
          }
          .width('100%')
          .height('100%')
          .justifyContent(FlexAlign.Center)
          .backgroundColor(this.theme.bgPrimary ?? '#F1F3F5')
        }

        if (!this.allowed_()) {
          Text(this.noticeText.length > 0 ? this.noticeText : '当前环境不允许打开工作台。')
            .fontSize(13)
            .fontColor(COLOR_ERROR)
            .padding(24)
        }
      }
      .layoutWeight(1)
      .width('100%')
    }
    .width('100%')
    .height('100%')
    .padding({ top: this.topSafeHeight })
    .backgroundColor(this.theme.bgPrimary ?? '#F1F3F5')
  }
}
