/**
 * AyakaleafSettingsPage.ets — 服务设置（US8 / T047 + US9 / T053）。
 *
 * 这一页的所有开关都有一个共同特点：**改完要重建服务**。所以它刻意做成
 * 「编辑 → 保存」而不是「点一下立刻生效」——
 *   - 用户可能在页面上连改五项，逐项生效意味着五次重启，每次都可能打断正在编译的文档；
 *   - 半套配置（比如刚打开 AI 还没填 key）一旦立刻下发，服务端会认为「已配置」，
 *     然后一切相关操作都以第三方报错的形式失败。
 *
 * 机密一律不在这页显示：AI key、OAuth secret 存在系统密钥库，页面只提供开关。
 * 这是「设置文件被拷走也不泄漏凭据」这条约束的延伸，不是偷懒。
 *
 * 默认全部关闭：这些能力要么要外部凭据、要么会把数据发到第三方，静默开启等于
 * 替用户做了外发决定。
 */
import { pasteboard } from '@kit.BasicServicesKit';
import { ThemeColors, AYAKALEAF_SITE_PORT, COLOR_ERROR, COLOR_SUCCESS, COLOR_WARNING, COLOR_TEXT_SECONDARY } from 'commons';
import {
  AgentApiError, AgentClient, AyakaleafLanguage, AYAKALEAF_LANGUAGES, AyakaleafLanguages,
  AyakaleafSettingsData, FeatureSettings, McpConfigView, McpProjectView, RegistrationMode,
  StackVariant
} from 'feature_ayakaleaf';

/** 一个 Pro 开关的展示信息。ArkTS 不允许无类型对象字面量，必须显式接口。 */
interface FeatureToggle {
  /** 对应 `FeatureSettings` 的字段名，保存时按名写回。 */
  field: string;
  label: string;
  /** 开启后会发生什么（含风险），一句话。 */
  note: string;
}

/**
 * 开关清单。顺序即展示顺序，按「对普通用户的重要性」排：Git-Bridge 是多数人
 * 唯一会用到的（git 同步、MCP），AI 与三方同步次之，风控类放最后。
 */
const FEATURE_TOGGLES: FeatureToggle[] = [
  { field: 'gitBridge', label: 'Git 桥接', note: '允许用 git 克隆/推送项目，也是三方同步与 MCP 的前提。' },
  { field: 'ai', label: 'AI 助手', note: '需要在服务端配置模型地址与密钥；不配则会向第三方发起请求。' },
  { field: 'templateGallery', label: '模板画廊', note: '在工作台里展示模板库，可指定模板所属用户。' },
  { field: 'integrationsSync', label: '三方同步', note: 'GitHub / GitLab / Gitea 同步，需先开启 Git 桥接并填写 OAuth 凭据。' },
  { field: 'zotero', label: 'Zotero 文献', note: '从项目里链接 Zotero 文献库，需要 OAuth 凭据。' },
  { field: 'mendeley', label: 'Mendeley 文献', note: '从项目里链接 Mendeley 文献库，需要 OAuth 凭据。' },
  { field: 'recaptcha', label: '注册人机校验', note: '仅开放注册时有意义；需要站点密钥与私钥。' },
  { field: 'hibp', label: '泄露密码检查', note: '注册/改密时向 Have I Been Pwned 查询密码是否已泄露（外发请求）。' },
];

/** 注册策略选项。 */
interface ModeOption {
  mode: RegistrationMode;
  label: string;
  note: string;
}

const MODE_OPTIONS: ModeOption[] = [
  { mode: RegistrationMode.CLOSED, label: '关闭注册', note: '只有已存在的账号能登录（默认）。' },
  { mode: RegistrationMode.DOMAIN_LIST, label: '仅指定域名', note: '只有邮箱域名在列表里的人能自助注册。' },
  { mode: RegistrationMode.OPEN, label: '开放注册', note: '任何能访问这个地址的人都能注册。' },
];

/** 服务栈变体选项（US-J / T106）。 */
interface VariantOption {
  variant: string;
  label: string;
  note: string;
}

const VARIANT_OPTIONS: VariantOption[] = [
  { variant: StackVariant.FULL, label: '完整版', note: '精选完整宏包集，覆盖面最广，占用最大（默认）。' },
  { variant: StackVariant.CN, label: '中文常用版', note: '聚焦中文排版与常用宏包，体积适中。' },
  { variant: StackVariant.HS, label: '高中版', note: '聚焦高中九科与技术选考所需宏包，体积最小。' },
];

@Component
export struct AyakaleafSettingsPage {
  @Prop theme: ThemeColors = {} as ThemeColors;
  @Prop topSafeHeight: number = 0;
  @Prop bottomSafeHeight: number = 0;
  /** 只读展示：端口改了需要重新装栈，本页不支持改。默认值取唯一来源常量（父级会传实际值覆盖）。 */
  @Prop sitePort: number = AYAKALEAF_SITE_PORT;

  /** 进入页面时的设置快照（父级从 store 读出后传入）。 */
  initial: AyakaleafSettingsData | null = null;

  /** Agent 客户端：MCP 卡片读配置/选默认项目/重置令牌用；引擎离线时为 null。 */
  agent: AgentClient | null = null;

  onBack: () => void = (): void => {};
  /** 保存。父级负责落盘 + 下发 + 触发漂移重建。 */
  onSave: (data: AyakaleafSettingsData) => void = (): void => {};

  // ---- 编辑态（与 initial 解耦，取消即丢弃） ----
  @State private enabledCodes: string[] = ['en'];
  @State private preferred: string = 'en';
  @State private mode: RegistrationMode = RegistrationMode.CLOSED;
  @State private domainsText: string = '';
  @State private toggles: boolean[] = [];
  @State private brandName: string = '';
  @State private advancedEnv: string = '';
  @State private variant: string = StackVariant.FULL;
  @State private lanOpen: boolean = false;
  @State private errorText: string = '';

  aboutToAppear(): void {
    const data: AyakaleafSettingsData | null = this.initial;
    if (data === null) return;
    this.enabledCodes = AyakaleafLanguages.enabled(data.language.enabledLanguages);
    this.preferred = data.language.preferredLanguage;
    this.mode = data.registration.mode;
    this.domainsText = data.registration.domains.join('\n');
    this.brandName = data.features.brandName;
    this.advancedEnv = data.features.advancedEnv;
    this.variant = data.stack.variant;
    this.lanOpen = data.network.lanOpen;
    const flags: boolean[] = [];
    for (const item of FEATURE_TOGGLES) flags.push(AyakaleafSettingsPage.readFlag(data.features, item.field));
    this.toggles = flags;
  }

  /** 按字段名读开关。用查表而不是八段 if：开关清单与字段名只在一处维护。 */
  static readFlag(features: FeatureSettings, field: string): boolean {
    switch (field) {
      case 'gitBridge': return features.gitBridge;
      case 'ai': return features.ai;
      case 'templateGallery': return features.templateGallery;
      case 'integrationsSync': return features.integrationsSync;
      case 'zotero': return features.zotero;
      case 'mendeley': return features.mendeley;
      case 'recaptcha': return features.recaptcha;
      case 'hibp': return features.hibp;
      default: return false;
    }
  }

  /** 切换语言。en 不可取消（它占主端口，去掉就没有主入口了）。 */
  private toggleLanguage(code: string): void {
    if (code === 'en') return;
    const next: string[] = [];
    let removed: boolean = false;
    for (const item of this.enabledCodes) {
      if (item === code) {
        removed = true;
        continue;
      }
      next.push(item);
    }
    if (!removed) next.push(code);
    this.enabledCodes = AyakaleafLanguages.enabled(next);
    // 取消掉当前偏好语言时，回落到主端口的语言，避免偏好指向一个不存在的端口。
    if (this.enabledCodes.indexOf(this.preferred) < 0) this.preferred = this.enabledCodes[0];
  }

  private isOn(code: string): boolean {
    return this.enabledCodes.indexOf(code) >= 0;
  }

  /** 解析域名输入：一行一个，也接受逗号/空格分隔（用户常直接粘一串）。 */
  private parseDomains(): string[] {
    const result: string[] = [];
    const normalized: string = this.domainsText.replace(/,/g, '\n').replace(/ /g, '\n');
    for (const raw of normalized.split('\n')) {
      const domain: string = raw.trim();
      if (domain.length > 0 && result.indexOf(domain) < 0) result.push(domain);
    }
    return result;
  }

  /**
   * 局域网开关打开时展示的可分享地址（US13）。
   *
   * 默认给 VM NAT 地址（与 endpoint.json 心跳同源）；引擎离线时退化为占位提示，
   * 不给假地址——用户拿着一个连不上的 IP 去分享比看到占位符更糟。
   */
  private lanShareUrl_(): string {
    if (this.agent !== null) {
      const ip: string = this.agent.endpointIp();
      if (ip.length > 0) return `http://${ip}:${this.sitePort}`;
    }
    return `http://<服务地址>:${this.sitePort}`;
  }

  private save_(): void {
    const data: AyakaleafSettingsData | null = this.initial;
    if (data === null) {
      this.errorText = '设置尚未加载完成，请返回后重试。';
      return;
    }
    if (this.mode === RegistrationMode.DOMAIN_LIST && this.parseDomains().length === 0) {
      this.errorText = '「仅指定域名」至少要填一个域名，否则等于谁都不能注册。';
      return;
    }
    const features: FeatureSettings = {
      gitBridge: this.toggles[0], ai: this.toggles[1], templateGallery: this.toggles[2],
      integrationsSync: this.toggles[3], zotero: this.toggles[4], mendeley: this.toggles[5],
      recaptcha: this.toggles[6], hibp: this.toggles[7],
      brandName: this.brandName.trim(),
      advancedEnv: this.advancedEnv,
    };
    const next: AyakaleafSettingsData = {
      schemaVersion: data.schemaVersion,
      base: data.base,
      language: {
        enabledLanguages: this.enabledCodes,
        preferredLanguage: this.enabledCodes.indexOf(this.preferred) >= 0 ? this.preferred : this.enabledCodes[0],
      },
      registration: { mode: this.mode, domains: this.parseDomains() },
      features: features,
      stack: { variant: this.variant },
      network: { lanOpen: this.lanOpen },
      upgrade: data.upgrade,
      // 主题档案由 ThemeProfileStore 管理，这里原样透传，避免保存服务设置时冲掉用户主题。
      theme: data.theme,
      // 同步绑定由 FolderBindingManager 管理，这里原样透传，避免保存服务设置时冲掉绑定。
      sync: data.sync,
    };
    this.errorText = '';
    this.onSave(next);
  }

  build() {
    Column() {
      Row({ space: 8 }) {
        // 取消固定在标题左侧（T114 统一）：对齐通用子页头与 HDS 返回惯例；语义仍是丢弃编辑并返回。
        Text('取消')
          .fontSize(14)
          .fontColor(COLOR_TEXT_SECONDARY)
          .padding({ left: 10, right: 10, top: 6, bottom: 6 })
          .onClick((): void => { this.onBack(); })
        Text('服务设置')
          .fontSize(22)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.theme.textPrimary ?? '#000000')
        Blank()
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 12, bottom: 8 })

      Scroll() {
        // 内容限宽居中（T114）：宽窗不再横向铺满，与引导页/服务台同款处理。
        Column() {
        Column({ space: 14 }) {
          // ---- 基础 ----
          Column({ space: 6 }) {
            Text('服务端口')
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.theme.textPrimary ?? '#000000')
            Text(`主端口 ${this.sitePort}（英文），其余启用语言依次 +1：`
              + `${this.enabledCodes.map((code: string): string =>
                `${AyakaleafLanguages.nativeName(code)} ${AyakaleafLanguages.portOf(code, this.enabledCodes, this.sitePort)}`)
                .join('、')}`)
              .fontSize(14)
              .fontColor(COLOR_TEXT_SECONDARY)
              .width('100%')
            Text('端口在首次部署时确定，改端口需要重新部署服务栈，因此这里只展示不修改。')
              .fontSize(13)
              .fontColor(COLOR_TEXT_SECONDARY)
              .width('100%')
          }
          .alignItems(HorizontalAlign.Start)
          .width('100%')
          .padding(16)
          .borderRadius(12)
          .backgroundColor(this.theme.bgCard ?? '#F5F5F5')

          // ---- 服务栈变体（US-J / T106）----
          Column({ space: 10 }) {
            Text('服务栈变体')
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.theme.textPrimary ?? '#000000')
            Text('决定安装哪套 TeX Live 宏包集合。三变体的服务与运行时一致，差别只在宏包覆盖面与磁盘占用。')
              .fontSize(14)
              .fontColor(COLOR_TEXT_SECONDARY)
              .width('100%')
            ForEach(VARIANT_OPTIONS, (option: VariantOption): void => {
              Row({ space: 8 }) {
                Text(option.label)
                  .fontSize(15)
                  .fontColor(this.variant === option.variant
                    ? (this.theme.textPrimary ?? '#000000') : COLOR_TEXT_SECONDARY)
                  .width(84)
                Text(option.note)
                  .fontSize(14)
                  .fontColor(COLOR_TEXT_SECONDARY)
                  .layoutWeight(1)
              }
              .width('100%')
              .padding({ top: 8, bottom: 8 })
              .onClick((): void => { this.variant = option.variant; })
            }, (option: VariantOption): string => option.variant)
            Text('保存后随配置下发；下次安装/升级服务栈时按此校验——清单变体与所选不符会被拦截，避免装错宏包集合。切换变体需重新安装服务栈才能生效。')
              .fontSize(13)
              .fontColor(COLOR_TEXT_SECONDARY)
              .width('100%')
          }
          .alignItems(HorizontalAlign.Start)
          .width('100%')
          .padding(16)
          .borderRadius(12)
          .backgroundColor(this.theme.bgCard ?? '#F5F5F5')

          // ---- 语言 ----
          Column({ space: 10 }) {
            Text('界面语言')
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.theme.textPrimary ?? '#000000')
            Text('勾选要启用的语言，每种语言占用一个端口。英文固定启用且占用主端口。')
              .fontSize(14)
              .fontColor(COLOR_TEXT_SECONDARY)
              .width('100%')
            Flex({ wrap: FlexWrap.Wrap }) {
              ForEach(AYAKALEAF_LANGUAGES, (lang: AyakaleafLanguage): void => {
                Text(lang.nativeName)
                  .fontSize(15)
                  .fontColor(this.isOn(lang.code)
                    ? (this.theme.textPrimary ?? '#000000') : COLOR_TEXT_SECONDARY)
                  .padding({ left: 12, right: 12, top: 7, bottom: 7 })
                  .margin({ right: 8, bottom: 8 })
                  .borderRadius(8)
                  .backgroundColor(this.isOn(lang.code)
                    ? (this.theme.bgInput ?? '#EEEEEE') : Color.Transparent)
                  .onClick((): void => { this.toggleLanguage(lang.code); })
              }, (lang: AyakaleafLanguage): string => lang.code)
            }
            .width('100%')

            Text('工作台默认用哪种语言打开')
              .fontSize(14)
              .fontColor(COLOR_TEXT_SECONDARY)
              .width('100%')
            Row({ space: 8 }) {
              ForEach(this.enabledCodes, (code: string): void => {
                Text(AyakaleafLanguages.nativeName(code))
                  .fontSize(15)
                  .fontColor(this.preferred === code
                    ? (this.theme.textPrimary ?? '#000000') : COLOR_TEXT_SECONDARY)
                  .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                  .borderRadius(6)
                  .backgroundColor(this.preferred === code
                    ? (this.theme.bgInput ?? '#EEEEEE') : Color.Transparent)
                  .onClick((): void => { this.preferred = code; })
              }, (code: string): string => code)
            }
            .width('100%')
          }
          .alignItems(HorizontalAlign.Start)
          .width('100%')
          .padding(16)
          .borderRadius(12)
          .backgroundColor(this.theme.bgCard ?? '#F5F5F5')

          // ---- 注册策略 ----
          Column({ space: 10 }) {
            Text('注册策略')
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.theme.textPrimary ?? '#000000')
            ForEach(MODE_OPTIONS, (option: ModeOption): void => {
              Row({ space: 8 }) {
                Text(option.label)
                  .fontSize(15)
                  .fontColor(this.mode === option.mode
                    ? (this.theme.textPrimary ?? '#000000') : COLOR_TEXT_SECONDARY)
                  .width(84)
                Text(option.note)
                  .fontSize(14)
                  .fontColor(COLOR_TEXT_SECONDARY)
                  .layoutWeight(1)
              }
              .width('100%')
              .padding({ top: 8, bottom: 8 })
              .onClick((): void => { this.mode = option.mode; })
            }, (option: ModeOption): string => option.mode)

            if (this.mode === RegistrationMode.DOMAIN_LIST) {
              TextArea({ text: this.domainsText, placeholder: '一行一个域名，例如\nuniversity.edu.cn' })
                .height(90)
                .fontSize(15)
                .onChange((value: string): void => { this.domainsText = value; })
            }
          }
          .alignItems(HorizontalAlign.Start)
          .width('100%')
          .padding(16)
          .borderRadius(12)
          .backgroundColor(this.theme.bgCard ?? '#F5F5F5')

          // ---- 局域网访问（US13 / T066）----
          Column({ space: 8 }) {
            Row({ space: 10 }) {
              Column({ space: 3 }) {
                Text('局域网访问')
                  .fontSize(15)
                  .fontColor(this.theme.textPrimary ?? '#000000')
                Text('允许同一局域网内的设备访问工作台；关闭时仅本机可用（默认）。')
                  .fontSize(13)
                  .fontColor(COLOR_TEXT_SECONDARY)
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)
              Toggle({ type: ToggleType.Switch, isOn: this.lanOpen })
                .onChange((isOn: boolean): void => { this.lanOpen = isOn; })
            }
            .width('100%')

            if (this.lanOpen) {
              Text(`可分享地址：${this.lanShareUrl_()}`)
                .fontSize(14)
                .fontColor(COLOR_TEXT_SECONDARY)
                .width('100%')
              Text('队友在浏览器打开上面的地址即可访问登录页。若该地址不通，可改用本机的局域网 IP 加同一端口'
                + '（部分引擎组网下 NAT 地址对外不可见）。保存后自动重建网关生效。')
                .fontSize(13)
                .fontColor(COLOR_TEXT_SECONDARY)
                .width('100%')
              Text('注意：AI 编码助手（MCP）端点不随此开关对局域网开放（开放问题 8 定案）。')
                .fontSize(13)
                .fontColor(COLOR_TEXT_SECONDARY)
                .width('100%')
            }
          }
          .alignItems(HorizontalAlign.Start)
          .width('100%')
          .padding(16)
          .borderRadius(12)
          .backgroundColor(this.theme.bgCard ?? '#F5F5F5')

          // ---- Pro 功能 ----
          Column({ space: 4 }) {
            Text('扩展功能')
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.theme.textPrimary ?? '#000000')
              .width('100%')
            Text('默认全部关闭。开启后需要重启服务才生效；凭据未填写时服务端不会启用对应能力。')
              .fontSize(14)
              .fontColor(COLOR_TEXT_SECONDARY)
              .width('100%')
            ForEach(FEATURE_TOGGLES, (item: FeatureToggle, index: number): void => {
              Row({ space: 10 }) {
                Column({ space: 3 }) {
                  Text(item.label)
                    .fontSize(15)
                    .fontColor(this.theme.textPrimary ?? '#000000')
                  Text(item.note)
                    .fontSize(13)
                    .fontColor(COLOR_TEXT_SECONDARY)
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)
                Toggle({ type: ToggleType.Switch, isOn: this.toggles[index] })
                  .onChange((isOn: boolean): void => {
                    const next: boolean[] = this.toggles.slice();
                    next[index] = isOn;
                    this.toggles = next;
                  })
              }
              .width('100%')
              .padding({ top: 10, bottom: 10 })
            }, (item: FeatureToggle): string => item.field)

            if (this.toggles[3] && !this.toggles[0]) {
              Text('三方同步依赖 Git 桥接：桥接没开时同步入口进去只会报错。')
                .fontSize(13)
                .fontColor(COLOR_WARNING)
                .width('100%')
            }
          }
          .alignItems(HorizontalAlign.Start)
          .width('100%')
          .padding(16)
          .borderRadius(12)
          .backgroundColor(this.theme.bgCard ?? '#F5F5F5')

          // ---- AI 编码助手（MCP，US-G）----
          // 与本页其余卡片的「编辑 → 保存」不同：MCP 配置全部是即时操作
          // （读配置/选默认项目/重置令牌），没有「保存并应用」语义，所以单独成卡。
          AyakaleafMcpCard({
            theme: this.theme,
            agent: this.agent,
          })

          // ---- 品牌 ----
          Column({ space: 8 }) {
            Text('站点名称')
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.theme.textPrimary ?? '#000000')
            TextInput({ text: this.brandName, placeholder: '留空则显示 Ayakaleaf' })
              .fontSize(15)
              .onChange((value: string): void => { this.brandName = value; })
            Text('会替换页面标题与页脚署名里的 Overleaf 字样。')
              .fontSize(13)
              .fontColor(COLOR_TEXT_SECONDARY)
              .width('100%')
          }
          .alignItems(HorizontalAlign.Start)
          .width('100%')
          .padding(16)
          .borderRadius(12)
          .backgroundColor(this.theme.bgCard ?? '#F5F5F5')

          // ---- 高级 ----
          Column({ space: 8 }) {
            Text('高级环境变量')
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.theme.textPrimary ?? '#000000')
            Text('每行一条 KEY=VALUE，原样传给服务端；用于本页没有专门开关的配置（例如 SSO）。'
              + '写错会导致服务起不来，改动前建议先做一次备份。')
              .fontSize(13)
              .fontColor(COLOR_TEXT_SECONDARY)
              .width('100%')
            TextArea({ text: this.advancedEnv, placeholder: 'OVERLEAF_SSO_ENABLED=true' })
              .height(110)
              .fontSize(15)
              .onChange((value: string): void => { this.advancedEnv = value; })
          }
          .alignItems(HorizontalAlign.Start)
          .width('100%')
          .padding(16)
          .borderRadius(12)
          .backgroundColor(this.theme.bgCard ?? '#F5F5F5')

          if (this.errorText.length > 0) {
            Text(this.errorText)
              .fontSize(15)
              .fontColor(COLOR_ERROR)
              .width('100%')
          }

          Button('保存并应用')
            .width('100%')
            .height(46)
            .onClick((): void => { this.save_(); })

          Text('保存后会重新下发配置；服务正在运行时将重启 Web 与网关使新配置生效。')
            .fontSize(13)
            .fontColor(COLOR_TEXT_SECONDARY)
            .width('100%')
        }
        .constraintSize({ maxWidth: 900 })
        .width('100%')
        // 底部 112vp：给悬浮页签栏留出净空（barBottomMargin 24 + 栏体 ~50 + 留白），
        // 滚到底时「保存并应用」不再被页签栏盖住。
        .padding({ left: 20, right: 20, bottom: 112 })
        }
        .width('100%')
        .alignItems(HorizontalAlign.Center)
      }
      .layoutWeight(1)
      .width('100%')
      .scrollBar(BarState.Off)
    }
    .width('100%')
    .height('100%')
    .padding({ top: this.topSafeHeight, bottom: this.bottomSafeHeight })
    .backgroundColor(this.theme.bgPrimary ?? '#F1F3F5')
  }
}

/**
 * AI 编码助手（MCP）配置卡（US-G / T099）。
 *
 * 与本页其余卡片的「编辑 → 保存」语义刻意分开：MCP 配置全部是即时操作
 * （读配置 / 选默认项目 / 重置令牌），没有「改完一起保存」的概念——默认项目
 * 一选就生效，令牌一重置旧令牌立即失效。混进保存流程会让用户误以为
 * 「不点保存就还能反悔」，而令牌重置恰恰反悔不了。
 *
 * 令牌展示边界：MCP Bearer 令牌经 Agent 管理通道（8317）下发，仅用于拼
 * 「复制给 AI 客户端」的配置文案，不落盘、不进日志。复制文案里的端点地址
 * 用当前 NAT IP 现拼（IP 会变，不能存进配置快照）。
 */
@Component
struct AyakaleafMcpCard {
  @Prop theme: ThemeColors = {} as ThemeColors;
  agent: AgentClient | null = null;

  @State private config: McpConfigView | null = null;
  @State private projects: McpProjectView[] = [];
  @State private loading: boolean = false;
  @State private busy: boolean = false;
  @State private errorText: string = '';
  @State private noticeText: string = '';
  /** 是否展开「重置令牌」的就地确认。 */
  @State private resetPending: boolean = false;

  aboutToAppear(): void {
    void this.refresh_();
  }

  private async refresh_(): Promise<void> {
    if (this.agent === null || this.loading) return;
    this.loading = true;
    this.errorText = '';
    try {
      this.config = await this.agent.getMcpConfig();
      // 项目列表读不到（Mongo 未启动/栈没起）不算错误：默认项目选择显示空态引导。
      try {
        this.projects = await this.agent.listMcpProjects();
      } catch (_) {
        this.projects = [];
      }
    } catch (e) {
      this.config = null;
      this.errorText = AyakaleafMcpCard.describeFailure(e);
    } finally {
      this.loading = false;
    }
  }

  /** MCP 端点地址。NAT IP 动态变化，每次复制时现取现拼。 */
  private endpoint_(): string {
    if (this.agent === null || this.config === null) return '';
    const ip: string = this.agent.endpointIp();
    if (ip.length === 0) return '';
    return `http://${ip}:${this.config.port}/`;
  }

  /**
   * 配置 JSON 文案。手拼而不是对象字面量 + JSON.stringify：header 键名与
   * type 字段要按客户端约定原样保留，且避免无类型对象字面量。token 是
   * base64url 字符集、端点无引号，手拼不会产生非法 JSON。
   */
  private configJson_(forDeveco: boolean): string {
    const endpoint: string = this.endpoint_();
    const token: string = this.config !== null ? this.config.token : '';
    const typeField: string = forDeveco ? '"type":"http",' : '';
    return `{"mcpServers":{"ayakaleaf":{${typeField}"url":"${endpoint}"`
      + `,"headers":{"Authorization":"Bearer ${token}"}}}}`;
  }

  private async copy_(forDeveco: boolean): Promise<void> {
    if (this.agent === null || this.config === null || this.busy) return;
    if (this.endpoint_().length === 0) {
      this.noticeText = '';
      this.errorText = '引擎未连接：请先启动融合引擎，再复制配置。';
      return;
    }
    const text: string = this.configJson_(forDeveco);
    const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
    try {
      await pasteboard.getSystemPasteboard().setData(data);
      this.errorText = '';
      this.noticeText = forDeveco
        ? 'DevEco Code 配置已复制：粘贴到 DevEco Code 的 MCP 服务器配置中即可连接。'
        : '通用 MCP 配置已复制：粘贴到你的 AI 客户端配置中即可连接。';
    } catch (_) {
      this.errorText = '复制失败，请手动抄录配置。';
    }
  }

  private async selectProject_(projectId: string): Promise<void> {
    const current: McpConfigView | null = this.config;
    if (this.agent === null || this.busy || current === null) return;
    if (projectId === current.defaultProjectId) return;
    this.busy = true;
    this.errorText = '';
    this.noticeText = '';
    try {
      await this.agent.setMcpDefaultProject(projectId);
      this.config = {
        port: current.port,
        token: current.token,
        defaultProjectId: projectId,
        enabled: current.enabled,
      };
      const name: string = this.projectName_(projectId);
      this.noticeText = name.length > 0 ? `默认项目已设为「${name}」` : '默认项目已清除：AI 工具将使用最新项目';
    } catch (e) {
      this.errorText = AyakaleafMcpCard.describeFailure(e);
    } finally {
      this.busy = false;
    }
  }

  private projectName_(projectId: string): string {
    for (const project of this.projects) {
      if (project.id === projectId) return project.name;
    }
    return '';
  }

  private async resetToken_(): Promise<void> {
    const current: McpConfigView | null = this.config;
    if (this.agent === null || this.busy || current === null) return;
    this.busy = true;
    this.errorText = '';
    this.noticeText = '';
    try {
      const token: string = await this.agent.resetMcpToken();
      this.config = {
        port: current.port,
        token: token,
        defaultProjectId: current.defaultProjectId,
        enabled: current.enabled,
      };
      this.resetPending = false;
      this.noticeText = '令牌已重置：旧令牌立即失效，请把新配置重新粘贴到 AI 客户端。';
    } catch (e) {
      this.errorText = AyakaleafMcpCard.describeFailure(e);
    } finally {
      this.busy = false;
    }
  }

  build() {
    Column({ space: 10 }) {
      Text('AI 编码助手（MCP）')
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.theme.textPrimary ?? '#000000')
        .width('100%')
      Text('把项目暴露给本机 AI 编码客户端（DevEco Code、Claude Code 等）：'
        + '无需 Git 克隆与个人访问令牌，AI 可直接列出、读写、编译项目文件。')
        .fontSize(13)
        .fontColor(COLOR_TEXT_SECONDARY)
        .width('100%')

      if (this.config !== null) {
        Row({ space: 6 }) {
          Text(`端点 ${this.endpoint_().length > 0 ? this.endpoint_() : '（引擎未连接）'}`)
            .fontSize(14)
            .fontColor(this.theme.textPrimary ?? '#000000')
            .layoutWeight(1)
          Text(this.config.enabled ? '在线' : '栈未运行')
            .fontSize(13)
            .fontColor(this.config.enabled ? COLOR_SUCCESS : COLOR_WARNING)
        }
        .width('100%')
        Text('端点随服务栈启停：栈停止时 AI 客户端会连接失败，属预期行为。')
          .fontSize(13)
          .fontColor(COLOR_TEXT_SECONDARY)
          .width('100%')

        Row({ space: 10 }) {
          Button('复制 DevEco Code 配置')
            .fontSize(14)
            .height(34)
            .layoutWeight(1)
            .onClick((): void => { void this.copy_(true); })
          Button('复制通用 JSON')
            .fontSize(14)
            .height(34)
            .layoutWeight(1)
            .onClick((): void => { void this.copy_(false); })
        }
        .width('100%')

        Text('默认项目（AI 工具未指定项目时使用）')
          .fontSize(14)
          .fontColor(COLOR_TEXT_SECONDARY)
          .width('100%')
        if (this.projects.length === 0) {
          Text('暂无项目：请先启动服务，并在工作台创建项目。')
            .fontSize(13)
            .fontColor(COLOR_TEXT_SECONDARY)
            .width('100%')
        } else {
          Flex({ wrap: FlexWrap.Wrap }) {
            Text('跟随最新')
              .fontSize(14)
              .fontColor(this.config !== null && this.config.defaultProjectId.length === 0
                ? (this.theme.textPrimary ?? '#000000') : COLOR_TEXT_SECONDARY)
              .padding({ left: 10, right: 10, top: 5, bottom: 5 })
              .margin({ right: 8, bottom: 8 })
              .borderRadius(6)
              .backgroundColor(this.config !== null && this.config.defaultProjectId.length === 0
                ? (this.theme.bgInput ?? '#EEEEEE') : Color.Transparent)
              .onClick((): void => { void this.selectProject_(''); })
            ForEach(this.projects, (project: McpProjectView): void => {
              Text(project.name.length > 0 ? project.name : '未命名项目')
                .fontSize(14)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .constraintSize({ maxWidth: '80%' })
                .fontColor(this.config !== null && this.config.defaultProjectId === project.id
                  ? (this.theme.textPrimary ?? '#000000') : COLOR_TEXT_SECONDARY)
                .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                .margin({ right: 8, bottom: 8 })
                .borderRadius(6)
                .backgroundColor(this.config !== null && this.config.defaultProjectId === project.id
                  ? (this.theme.bgInput ?? '#EEEEEE') : Color.Transparent)
                .onClick((): void => { void this.selectProject_(project.id); })
            }, (project: McpProjectView): string => project.id)
          }
          .width('100%')
        }

        if (this.resetPending) {
          Row({ space: 12 }) {
            Text('旧令牌立即失效，AI 客户端需重新粘贴新配置')
              .fontSize(13)
              .fontColor(COLOR_ERROR)
              .layoutWeight(1)
            Text('确认')
              .fontSize(14)
              .fontColor(this.busy ? COLOR_TEXT_SECONDARY : COLOR_ERROR)
              .onClick((): void => { void this.resetToken_(); })
            Text('取消')
              .fontSize(14)
              .fontColor(COLOR_TEXT_SECONDARY)
              .onClick((): void => { this.resetPending = false; })
          }
          .width('100%')
        } else {
          Row({ space: 8 }) {
            Text('重置 MCP 令牌')
              .fontSize(14)
              .fontColor(this.busy ? COLOR_TEXT_SECONDARY : COLOR_WARNING)
            Text('令牌疑似泄露时使用')
              .fontSize(13)
              .fontColor(COLOR_TEXT_SECONDARY)
              .layoutWeight(1)
          }
          .width('100%')
          .onClick((): void => {
            if (!this.busy) this.resetPending = true;
          })
        }

        if (this.errorText.length > 0) {
          Text(this.errorText)
            .fontSize(14)
            .fontColor(COLOR_ERROR)
            .width('100%')
        }
      } else if (this.loading) {
        Text('正在读取 MCP 配置…')
          .fontSize(14)
          .fontColor(COLOR_TEXT_SECONDARY)
          .width('100%')
      } else {
        Text(this.errorText.length > 0 ? this.errorText : 'MCP 配置不可用：请确认融合引擎正在运行。')
          .fontSize(14)
          .fontColor(COLOR_ERROR)
          .width('100%')
        Text('重试')
          .fontSize(14)
          .fontColor(this.theme.textPrimary ?? '#000000')
          .padding({ top: 4, bottom: 4 })
          .onClick((): void => { void this.refresh_(); })
      }

      if (this.noticeText.length > 0) {
        Text(this.noticeText)
          .fontSize(14)
          .fontColor(COLOR_SUCCESS)
          .width('100%')
      }
    }
    .alignItems(HorizontalAlign.Start)
    .width('100%')
    .padding(16)
    .borderRadius(12)
    .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
  }

  /** 失败 → 可展示文案；连接类与业务类分开说（与 ServerUsersPage 同模式）。 */
  static describeFailure(e: Object): string {
    const err = e as AgentApiError;
    if (err !== null && typeof err.code === 'string') {
      if (err.unreachable === true || err.code === 'engine_offline') {
        return '引擎未连接：请确认融合引擎正在运行、Ayakaleaf 已部署。';
      }
      return err.message;
    }
    const plain = e as Error;
    return plain.message !== undefined ? plain.message : String(e);
  }
}
