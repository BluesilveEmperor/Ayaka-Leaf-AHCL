/**
 * AyakaleafService.ets — 应用侧的服务栈门面（引导件部署 / 探活 / 启停编排入口）。
 *
 * 职责边界：本类只做「应用能独立完成的事」——
 *   1. 把 rawfile 里的引导件（install.sh / agent.js / nginx 配置 / 设置模板）复制进共享文件夹；
 *   2. 生成并保管 Agent 鉴权令牌（唯一可信来源在 Asset Store，见 SecretBox）；
 *   3. 探测共享文件夹可写性与「引导件是否已完整落盘」。
 * 引擎内部的实际安装由用户在引擎终端执行一条命令完成，应用不参与也不假装参与。
 *
 * 为什么部署要逐字节校验：共享文件夹跨的是两个不同的文件系统（宿主 exFAT/NTFS ↔
 * openEuler 侧挂载）。写「成功」只代表宿主侧写完，截断、编码转换、同步延迟都可能
 * 让引擎读到半截脚本。install.sh 是要被 `bash` 直接解释执行的，半截脚本会被当成
 * 别的东西跑——所以这里对每个文件做「源字节 SHA256 == 落盘文件 SHA256」比对，
 * 不一致就整体判定失败，让用户重试，而不是留一套看起来正常、实则残缺的引导件。
 *
 * 令牌稳定性：agent-token 一旦变化，已部署的 Agent 会立刻鉴权失败（用户必须重装）。
 * 因此部署只调 SecretBox.ensureAgentToken()——已有则复用，绝不每次重新生成。
 */
import { common } from '@kit.AbilityKit';
import { fileIo as fs, statfs } from '@kit.CoreFileKit';
import { http } from '@kit.NetworkKit';
import {
  AppLogger, LOG_DOMAIN_AYAKALEAF,
  AYAKALEAF_VM_SHARE_MOUNT, AYAKALEAF_SHARE_DIR_NAME, AYAKALEAF_BOOTSTRAP_MANIFEST,
  AYAKALEAF_SITE_PORT, AYAKALEAF_PROBE_INTERVAL_MS, AYAKALEAF_PROBE_TIMEOUT_MS
} from 'commons';
import {
  AgentApiError, AgentEnvPair, AgentStatus, BootstrapManifest, BootstrapManifestEntry, EndpointDescription,
  ShareProbeResult
} from '../agent/AgentModels';
import { ShareChannel } from '../engine/ShareChannel';
import { EndpointDiscovery } from '../engine/EndpointDiscovery';
import { AgentClient } from '../agent/AgentClient';
import { SecretBox } from '../crypto/SecretBox';
import { AyakaleafSettingsData, AyakaleafSettingsStore, RegistrationMode } from './AyakaleafSettings';
import { StackManifest, StackManifestData, StackManifestResult } from './StackManifest';
import { StackDownload, StackPrepareResult, StackProgressListener } from './StackDownload';
import {
  EnvPair, FeatureConfig, FeatureEnvironment, FeatureSecrets, emptyFeatureConfig
} from './FeatureEnvironment';
import { AyakaleafLanguages } from './AyakaleafLanguages';

const TAG: string = 'AyakaleafService';

/** 引导件在 rawfile 内的目录前缀（与 T012 的落盘位置一致）。 */
const RAWFILE_VM_DIR: string = 'ayakaleaf/vm';

/**
 * 必须随引导件下发的文件，按写入顺序。
 * install.sh 在前：它是用户唯一要执行的入口，先落盘可让「部署完成」的判定更贴近可用状态。
 */
/**
 * 随引导件下发到 `bootstrap/` 的 rawfile 清单。
 *
 * 每一项都会被逐字节校验（写入前后各算一次 SHA256），少写一个就会在 VM 侧
 * 表现为「文件不存在，跳过某步配置」——那种失败是静默的，所以清单只增不减，
 * 且必须与 rawfile/ayakaleaf/vm/ 下的实际文件对应。
 *
 * `ayakaleaf-nginx.sh` 与 `overleaf-locations.conf` 是 US9 多语言端口的下发件：
 * 前者生成每个语言端口的 server 块，后者是它们共用的路由片段。
 */
const BOOTSTRAP_FILES: string[] = [
  'install.sh',
  'agent.js',
  'nginx-overleaf.conf',
  'overleaf-locations.conf',
  'ayakaleaf-nginx.sh',
  'settings.template.mjs',
];

/**
 * 符号面板拓展补丁（US14 / T067）。rawfile 按 plan 资源树放在 ayakaleaf/ 根，
 * 但它**不是浏览器注入脚本**（PCL 源件是 VM 内 Node 补丁：require fs/path/vm、
 * 改写 web 前端 bundle 文件），因此不进 InjectionBundle——随引导件下发到
 * `bootstrap/`，由 Agent 起栈时执行（agent.js 的 runSymbolPatch）。
 */
const RAWFILE_SYMBOL_PATCH: string = 'ayakaleaf/symbol-patch.js';

/** symbol-patch.js 在 bootstrap/ 下的落盘名（Agent 按此名查找）。 */
const SYMBOL_PATCH_FILE: string = 'symbol-patch.js';

/** bootstrap/ 下由本类生成的令牌文件名（install.sh 按此名读取）。 */
export const BOOTSTRAP_TOKEN_FILE: string = 'agent-token';

/** bootstrap/ 下可选的下发文件：在线安装用的 stack 清单地址。 */
export const BOOTSTRAP_MANIFEST_URL_FILE: string = 'manifest-url';

/**
 * bootstrap/ 下由 pushSettings() 生成的非机密设置文件名。
 *
 * 线格式契约名（agent.js 的 `readBootstrapSettings()` 按此名读取），
 * 与应用内部设置的 `AYAKALEAF_SETTINGS_FILE` 同名但不同物——后者带 schemaVersion
 * 与缓存字段，前者只有 Agent 跑起来需要的那几项（见下方 BootstrapSettings 注释）。
 */
const BOOTSTRAP_SETTINGS_FILE: string = 'settings.json';

/** 引导件部署结果。失败时 files 为已成功写入的部分（供排障展示，不用于继续安装）。 */
export interface BootstrapDeployResult {
  ok: boolean;
  files: BootstrapManifestEntry[];
  /** 用户需要在引擎终端执行的命令（成功时可直接复制）。 */
  command: string;
  /** 失败原因，可直接展示。成功时为空串。 */
  reason: string;
}

/** 启停动作的结果。reason 是可直接展示的原因，不含堆栈。 */
export interface StackActionResult {
  ok: boolean;
  reason: string;
}

/** 升级检查结果（US11 / T058）：字段即升级页所需的全部展示信息。 */
export interface StackUpgradeView {
  /** 是否有新版本（当前版本低于清单版本）。 */
  hasUpdate: boolean;
  /** 当前安装的 stack 版本；Agent 离线时取设置快照，可能为空串。 */
  currentVersion: string;
  /** 清单里的目标版本。 */
  newVersion: string;
  /** 变更说明（清单 changelog，逐条展示）。 */
  changelog: string[];
  /** 解包后预计字节数（清单 installedBytes）；未知为 -1。 */
  installedBytes: number;
  /** AHCL 版本不满足清单 minAmclVersion 时的提示；满足为空串。 */
  amclRequirementText: string;
  /** 清单变体与所选不符时的提示（US-J 错配拦截）；一致为空串。 */
  variantMismatchText: string;
  /** 拉取失败的可展示原因；成功为空串。 */
  reason: string;
}

/** 磁盘预检结果。freeBytes/requiredBytes 一并返回，便于 UI 直接算百分比告诉用户还差多少。 */
/**
 * `bootstrap/settings.json` 的线格式（agent.js 的 `readBootstrapSettings()` 读它）。
 *
 * 与 AMCL 内部的 `AyakaleafSettingsData` **不是**同一份结构：内部结构带 schemaVersion、
 * 缓存字段与升级记录，Agent 只关心「跑起来需要的那几项」。混用会让内部字段一改
 * 就让 Agent 读不到东西，所以显式分开、显式映射。
 */
interface BootstrapBaseSettings {
  sitePort: number;
  agentPort: number;
}

interface BootstrapLanguageSettings {
  enabledLanguages: string[];
}

interface BootstrapFeatureSettings {
  brandName: string;
}

interface BootstrapNetworkSettings {
  lanOpen: boolean;
}

interface BootstrapRegistrationSettings {
  mode: RegistrationMode;
  domains: string[];
}

/** stack 组（US-J）：安装期变体。Agent 安装时拿它与 manifest `variant` 双向校验。 */
interface BootstrapStackSettings {
  variant: string;
}

interface BootstrapSettingsPayload {
  base: BootstrapBaseSettings;
  language: BootstrapLanguageSettings;
  features: BootstrapFeatureSettings;
  network: BootstrapNetworkSettings;
  registration: BootstrapRegistrationSettings;
  stack: BootstrapStackSettings;
}

export interface DiskPrecheckResult {
  ok: boolean;
  freeBytes: number;
  requiredBytes: number;
  reason: string;
}

/**
 * 安装所需的最小可用空间。
 *
 * 3 GiB 的依据：服务栈解包后约 1.2～1.5 GiB（node 运行时 + 12 个服务及其依赖 +
 * mongod/redis 二进制），mongod 首次初始化与编译缓存还要再吃几百 MiB，
 * 另外还要同时容纳共享文件夹里的压缩包本身。留到 3 GiB 才不会出现「装到 90% 没空间」
 * ——那种失败最难收拾：进程表看起来装好了，实则缺文件。
 */
const MIN_FREE_BYTES: number = 3 * 1024 * 1024 * 1024;

export class AyakaleafService {
  private readonly context_: common.Context;
  private readonly share_: ShareChannel;
  private readonly discovery_: EndpointDiscovery;
  private readonly agent_: AgentClient;
  /** 读写探测有副作用（真写文件），同一会话内缓存，避免每帧都写盘。 */
  private probeCache_: ShareProbeResult | null = null;

  private constructor(context: common.Context, share: ShareChannel, discovery: EndpointDiscovery,
    agent: AgentClient) {
    this.context_ = context;
    this.share_ = share;
    this.discovery_ = discovery;
    this.agent_ = agent;
  }

  /**
   * 创建门面。返回 null 表示本设备拿不到公共下载目录——共享通道从根上不可用，
   * 此时引导页应显示「不支持」而不是继续走部署流程。
   *
   * 这里把端点发现与 Agent 客户端一并装配好：它们是「共享文件夹 → 心跳 → HTTP」这条链
   * 上的三段，任何一段单独存在都没意义。集中在一个地方构造，页面就不必自己拼装依赖，
   * 也不会出现两个页面各建一个心跳轮询的浪费。
   */
  static create(context: common.Context): AyakaleafService | null {
    const share: ShareChannel | null = ShareChannel.resolve();
    if (share === null) return null;

    // 指纹来自设置；令牌本身只存在 Asset Store，指纹用于识别「这是不是同一个部署实例」。
    const settings: AyakaleafSettingsStore = new AyakaleafSettingsStore(context);
    const fingerprint: string = settings.load().base.agentTokenFingerprint;

    const discovery: EndpointDiscovery = new EndpointDiscovery(share, (): string => fingerprint);
    let service: AyakaleafService | null = null;
    const agent: AgentClient = new AgentClient({
      endpointProvider: (): EndpointDescription | null => {
        return service !== null ? service.onlineEndpoint() : null;
      },
      tokenProvider: (): Promise<string> => SecretBox.getAgentToken(),
    });
    service = new AyakaleafService(context, share, discovery, agent);
    return service;
  }

  share(): ShareChannel {
    return this.share_;
  }

  /** 端点发现器。页面订阅它的状态变化来驱动七态状态机。 */
  discovery(): EndpointDiscovery {
    return this.discovery_;
  }

  /** 当前在线端点；离线返回 null。AgentClient 每次请求都会回调它。 */
  onlineEndpoint(): EndpointDescription | null {
    return this.discovery_.onlineEndpoint();
  }

  /**
   * Agent 客户端。
   *
   * 页面用它是为了读**实时**的进程表与日志（`GET /status`、`GET /logs`）：
   * 心跳里的 processes 只反映「上一次心跳时」的快照，而排查「某个进程反复重启」
   * 需要按需查询当下状态。不去掉这层访问，只因为客户端必须有端点与令牌才能构造，
   * 而这两样只有门面持有。
   */
  agent(): AgentClient {
    return this.agent_;
  }

  /** 工作台访问地址（`http://<vm-ip>:8080`）；离线时为空串。 */
  siteUrl(): string {
    return this.agent_.siteUrl();
  }

  /**
   * 指定界面语言的工作台地址（`http://<vm-ip>:<sitePort+n>`）。
   *
   * 语言是靠**端口**区分的（Overleaf 按 host:port 匹配语言），所以换语言就是
   * 换端口，不是换路径。离线或语言未启用时回落主端口地址。
   */
  siteUrlForLanguage(code: string, enabled: string[]): string {
    const base: string = this.agent_.siteUrl();
    if (base.length === 0) return base;
    const languages: string[] = AyakaleafLanguages.enabled(enabled);
    const port: number = AyakaleafLanguages.portOf(code, languages, this.sitePortOrDefault());
    // 主端口时保持原地址不动，避免多绕一次字符串拼接出错（含 IPv6 字面量时会出错）。
    if (port === this.sitePortOrDefault()) return base;
    const schemeEnd: number = base.indexOf('://');
    const slash: number = base.indexOf('/', schemeEnd + 3);
    const origin: string = slash < 0 ? base : base.substring(0, slash);
    const tail: string = slash < 0 ? '' : base.substring(slash);
    const colon: number = origin.lastIndexOf(':');
    const host: string = colon > schemeEnd + 2 ? origin.substring(0, colon) : origin;
    return `${host}:${port}${tail}`;
  }

  private sitePortOrDefault(): number {
    return new AyakaleafSettingsStore(this.context_).load().base.sitePort;
  }

  // ---- 设置下发与漂移重建（US8 / T046 + T048） ----

  /**
   * 把**非机密**设置写到共享文件夹 `bootstrap/settings.json`。
   *
   * 这是 Agent 唯一的非机密配置入口（`readBootstrapSettings()` 读它）。之所以
   * 走文件而不是 HTTP：settings.json 里的东西本来就该是用户可见可改的（端口、
   * 语言、注册策略、局域网开关），放在共享文件夹里出问题能直接打开看。
   *
   * 机密（API key / OAuth secret）走 `applyFeatureSettings()` 的 HTTP 通道，
   * 两者界限是「泄漏了会不会有人受损」。
   */
  pushSettings(data: AyakaleafSettingsData): void {
    const payload: BootstrapSettingsPayload = {
      base: { sitePort: data.base.sitePort, agentPort: data.base.agentPort },
      language: { enabledLanguages: data.language.enabledLanguages },
      features: { brandName: data.features.brandName },
      network: { lanOpen: data.network.lanOpen },
      registration: { mode: data.registration.mode, domains: data.registration.domains },
      stack: { variant: data.stack.variant },
    };
    this.share_.writeBootstrapFile(BOOTSTRAP_SETTINGS_FILE, `${JSON.stringify(payload, null, 2)}\n`);
    AppLogger.info(TAG, `已下发 settings.json（端口 ${data.base.sitePort}，`
      + `语言 ${data.language.enabledLanguages.join(',')}，变体 ${data.stack.variant}，`
      + `局域网 ${data.network.lanOpen ? '开' : '关'}）`, LOG_DOMAIN_AYAKALEAF);
  }

  /**
   * 应用 Pro 功能设置：构建环境变量 → 算指纹 → 下发 → 指纹变了就重建 web。
   *
   * 为什么只重启 `web`：这些变量全部由 web 服务读取（功能开关、OAuth 客户端、
   * 品牌名），其它 11 个服务一个都不看。全栈重启会让用户正在编译的文档丢失，
   * 而收益为零。
   *
   * @returns 是否发生了重建（用来决定要不要提示「已重启」）。
   */
  async applyFeatureSettings(data: AyakaleafSettingsData, secrets: FeatureSecrets,
    stackRunning: boolean): Promise<boolean> {
    const config: FeatureConfig = AyakaleafService.toFeatureConfig(data);
    const env: EnvPair[] = FeatureEnvironment.build(config, secrets);
    const languages: string[] = AyakaleafLanguages.enabled(data.language.enabledLanguages);
    const fingerprint: string =
      FeatureEnvironment.profileFingerprint(env, languages, data.base.sitePort, data.network.lanOpen);

    // 非机密设置先落地：即使 Agent 离线，用户下次启动服务也能拿到新配置。
    this.pushSettings(data);

    const pairs: AgentEnvPair[] = [];
    for (const pair of env) pairs.push({ key: pair.key, value: pair.value });
    const changed: boolean = await this.agent_.pushFeatureEnv(pairs, fingerprint);
    if (changed && stackRunning) {
      await this.agent_.restartChanged(['web', 'nginx']);
      AppLogger.info(TAG, `功能设置变化，已重建 web 与 nginx（指纹 ${fingerprint}）`, LOG_DOMAIN_AYAKALEAF);
      return true;
    }
    return false;
  }

  /**
   * 设置模型 → 功能配置。
   *
   * 目前设置页只暴露了开关、品牌名与高级透传，其余端点/客户端 ID 还没进模型，
   * 所以这里留空——**不是漏了**，而是「没有 UI 就不该有值」。等设置页补齐字段后，
   * 这里逐个映射即可，构建逻辑（`FeatureEnvironment.build`）不需要改。
   */
  static toFeatureConfig(data: AyakaleafSettingsData): FeatureConfig {
    const config: FeatureConfig = emptyFeatureConfig();
    config.gitBridge = data.features.gitBridge;
    config.ai = data.features.ai;
    config.templateGallery = data.features.templateGallery;
    config.githubSync = data.features.integrationsSync;
    config.gitlabSync = data.features.integrationsSync;
    config.giteaSync = data.features.integrationsSync;
    config.zotero = data.features.zotero;
    config.mendeley = data.features.mendeley;
    config.recaptcha = data.features.recaptcha;
    config.hibp = data.features.hibp;
    config.brandName = data.features.brandName;
    config.advancedEnv = data.features.advancedEnv;
    config.registrationMode = data.registration.mode;
    config.registrationDomains = data.registration.domains;
    return config;
  }

  // ---- 安装预检 ----

  /**
   * 共享文件夹所在卷的可用空间。
   *
   * 用 statfs 而不是自己累加文件大小：共享文件夹可能挂在另一块盘上，
   * 只有问文件系统才知道真实余量。拿不到时返回 -1，由调用方决定是否放行——
   * 「测不出来」不应该直接变成「不许装」，否则权限受限的设备会永远装不了。
   */
  freeSpaceBytes(): number {
    try {
      // 鸿蒙把 statvfs 单独放在 @ohos.file.statvfs（fileIo 没有 statfs）；
      // getFreeSizeSync 返回的是「普通用户可用的字节数」，正是我们要的口径。
      const free: number = statfs.getFreeSizeSync(this.share_.root());
      return free > 0 ? free : -1;
    } catch (e) {
      AppLogger.warn(TAG, '读取可用空间失败', e as Object, LOG_DOMAIN_AYAKALEAF);
      return -1;
    }
  }

  /**
   * 安装前预检：空间够不够。
   *
   * 必须在**开始任何下载/部署之前**调用。半部署（下了一半、装了一半）比干脆失败糟糕得多：
   * 用户看到的是一套「看起来装好了」的服务，排查成本极高。
   *
   * @param requiredBytes 预计需要多少；不传则用 MIN_FREE_BYTES
   */
  precheckDisk(requiredBytes: number = MIN_FREE_BYTES): DiskPrecheckResult {
    const free: number = this.freeSpaceBytes();
    if (free < 0) {
      // 测不出来：放行但留下明确提示，避免把「无法测量」误判成「空间不足」。
      return {
        ok: true, freeBytes: -1, requiredBytes,
        reason: '无法读取共享文件夹所在磁盘的可用空间，请自行确认至少有 3 GB 余量'
      };
    }
    if (free >= requiredBytes) {
      return { ok: true, freeBytes: free, requiredBytes, reason: '' };
    }
    const needGb: string = (requiredBytes / (1024 * 1024 * 1024)).toFixed(1);
    const freeGb: string = (free / (1024 * 1024 * 1024)).toFixed(1);
    return {
      ok: false, freeBytes: free, requiredBytes,
      reason: `磁盘空间不足：需要约 ${needGb} GB，当前只剩 ${freeGb} GB。`
        + `请清理共享文件夹所在磁盘，或在融合开发引擎里扩容虚拟磁盘后重试。`
    };
  }

  // ---- 启停编排 ----

  /**
   * 启动服务栈，并做**本地探活复验**。
   *
   * 为什么不信任 `/start` 的成功响应：Agent 返回 200 只代表它把进程拉起来了，
   * 不代表 nginx 已经在 8080 上接受连接、更不代表 web 与 real-time 已经完成
   * 依赖注入。用户点「启动」之后马上打开工作台得到空白页，是这类系统最典型的挫败感来源。
   * 所以这里必须真去 GET 一次站点，确认「能打开」才算启动成功。
   */
  async startStack(): Promise<StackActionResult> {
    try {
      await this.agent_.start();
    } catch (e) {
      return { ok: false, reason: AyakaleafService.describeAgentError(e, '启动') };
    }
    const reachable: boolean = await this.waitSite();
    if (!reachable) {
      return {
        ok: false,
        reason: '服务进程已拉起，但站点在 180 秒内仍不可访问。请查看日志（ayakaleaf logs web）。'
      };
    }
    return { ok: true, reason: '' };
  }

  async stopStack(): Promise<StackActionResult> {
    try {
      await this.agent_.stop();
      return { ok: true, reason: '' };
    } catch (e) {
      return { ok: false, reason: AyakaleafService.describeAgentError(e, '停止') };
    }
  }

  /**
   * 等站点可达：每 2 秒 GET 一次 /login，最多 180 秒。
   *
   * 判据是「拿到任意 HTTP 响应」而不是 200：OpenLeaf 的 /login 在未登录时也可能 302，
   * 只要 TCP+TLS/HTTP 握手成功就说明 nginx 与 web 都在工作。反而如果只认 200，
   * 一旦上游改了默认跳转，探活就会永远失败。
   */
  async waitSite(): Promise<boolean> {
    const base: string = this.siteUrl();
    if (base.length === 0) return false;
    const deadline: number = Date.now() + AYAKALEAF_PROBE_TIMEOUT_MS;
    let attempt: number = 0;
    while (Date.now() < deadline) {
      attempt += 1;
      if (await this.probeSite(base)) return true;
      if (Date.now() >= deadline) break;
      await AyakaleafService.sleep(AYAKALEAF_PROBE_INTERVAL_MS);
    }
    AppLogger.warn(TAG, `站点探活超时（尝试 ${attempt} 次，${base}）`, null, LOG_DOMAIN_AYAKALEAF);
    return false;
  }

  /** 单次探活。任何 HTTP 响应都算通；连接失败/超时算不通。 */
  private async probeSite(base: string): Promise<boolean> {
    const request = http.createHttp();
    try {
      const response: http.HttpResponse = await request.request(`${base}/login`, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: AYAKALEAF_PROBE_INTERVAL_MS * 2,
        readTimeout: AYAKALEAF_PROBE_INTERVAL_MS * 2,
      });
      return response.responseCode > 0;
    } catch (_) {
      return false;
    } finally {
      request.destroy();
    }
  }

  private static sleep(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void): void => {
      setTimeout(resolve, ms);
    });
  }

  /** Agent 侧错误 → 可展示文案。凭据不一致与网络不可达必须分开说，处置完全不同。 */
  private static describeAgentError(e: Object | null, action: string): string {
    if (e instanceof AgentApiError) {
      if (e.unreachable) {
        return `${action}失败：连不上服务端点（引擎可能已关闭或 IP 变化），请稍后重试。`;
      }
      return `${action}失败：${e.message}`;
    }
    const err = e as Error;
    const message: string = err !== null && err !== undefined && err.message !== undefined ? err.message : '';
    return message.length > 0 ? `${action}失败：${message}` : `${action}失败`;
  }

  /** 共享文件夹读写探测。force=true 强制重新写一次（用户点「重试」时用）。 */
  probe(force: boolean): ShareProbeResult {
    if (!force && this.probeCache_ !== null) return this.probeCache_;
    const result: ShareProbeResult = this.share_.probe();
    this.probeCache_ = result;
    return result;
  }

  /** 让缓存失效（权限变更、返回前台等场景后需要重新判定）。 */
  invalidateProbe(): void {
    this.probeCache_ = null;
  }

  /**
   * 引导件是否已完整落盘。
   *
   * 判定依据是**清单 + 逐文件存在性 + 大小一致**，而不是只看 install.sh 在不在一张。
   * 只查存在会把「上次部署中途失败」误判成已完成，用户执行命令后才发现缺 agent.js。
   */
  isBootstrapWritten(): boolean {
    const dir: string = this.share_.bootstrapDir();
    const manifestPath: string = `${dir}/${AYAKALEAF_BOOTSTRAP_MANIFEST}`;
    try {
      if (!fs.accessSync(manifestPath)) return false;
      const manifest: BootstrapManifest = JSON.parse(fs.readTextSync(manifestPath)) as BootstrapManifest;
      if (manifest === null || manifest.files === undefined || manifest.files.length === 0) return false;
      for (const entry of manifest.files) {
        const path: string = `${dir}/${entry.name}`;
        if (!fs.accessSync(path)) return false;
        const stat: fs.Stat = fs.statSync(path);
        if (stat.size !== entry.size) return false;
      }
      // 令牌不进清单（避免把凭据相关信息落到明文文件里），单独查存在性。
      if (!fs.accessSync(`${dir}/${BOOTSTRAP_TOKEN_FILE}`)) return false;
      return true;
    } catch (e) {
      AppLogger.warn(TAG, '引导件完整性检查失败', e as Object, LOG_DOMAIN_AYAKALEAF);
      return false;
    }
  }

  /**
   * 部署引导件到共享文件夹。
   *
   * @param manifestUrl 在线安装的清单地址；传空串表示离线安装（不写 manifest-url，
   *                    并清掉旧文件，避免上一次的在线地址让本次 install 走错渠道）
   */
  async deployBootstrap(manifestUrl: string): Promise<BootstrapDeployResult> {
    const written: BootstrapManifestEntry[] = [];
    try {
      const probe: ShareProbeResult = this.probe(true);
      if (!probe.ok) {
        return AyakaleafService.failure(probe.reason, written);
      }

      // 1) 令牌先落盘：install.sh 的第一件事就是读它，缺了会立即 die。
      const token: string = await SecretBox.ensureAgentToken();
      if (token.length === 0) {
        return AyakaleafService.failure('无法生成 Agent 鉴权令牌（安全存储不可用）', written);
      }
      const tokenEntry: BootstrapManifestEntry = this.share_.writeBootstrapFile(BOOTSTRAP_TOKEN_FILE, `${token}\n`);
      if (tokenEntry.size !== token.length + 1) {
        return AyakaleafService.failure('写入 Agent 鉴权令牌失败（长度不一致）', written);
      }

      // 2) 脚本与配置：逐字节校验，任何一件不完整就整体失败。
      for (const name of BOOTSTRAP_FILES) {
        const source: Uint8Array = this.context_.resourceManager.getRawFileContentSync(`${RAWFILE_VM_DIR}/${name}`);
        const expected: string = ShareChannel.sha256Bytes(source);
        const entry: BootstrapManifestEntry = this.share_.writeBootstrapFile(name, source);
        if (entry.sha256 !== expected) {
          return AyakaleafService.failure(
            `引导件 ${name} 写入不完整（校验不一致），请重试`, written);
        }
        written.push(entry);
      }

      // 3) 符号面板补丁（US14）：与引导件同标准逐字节校验。虽然它是增强件
      //    （缺失只是符号面板退化原生），但落盘截断会让 VM 侧补丁中途失败、
      //    更难排障，所以写入不完整同样整体失败，让用户重试。
      const patchSource: Uint8Array = this.context_.resourceManager.getRawFileContentSync(RAWFILE_SYMBOL_PATCH);
      const patchExpected: string = ShareChannel.sha256Bytes(patchSource);
      const patchEntry: BootstrapManifestEntry = this.share_.writeBootstrapFile(SYMBOL_PATCH_FILE, patchSource);
      if (patchEntry.sha256 !== patchExpected) {
        return AyakaleafService.failure(
          `引导件 ${SYMBOL_PATCH_FILE} 写入不完整（校验不一致），请重试`, written);
      }
      written.push(patchEntry);

      // 4) 可选清单地址。空的就删掉旧的，避免渠道串味。
      const manifestUrlFile: string = `${this.share_.bootstrapDir()}/${BOOTSTRAP_MANIFEST_URL_FILE}`;
      const trimmed: string = manifestUrl.trim();
      if (trimmed.length > 0) {
        this.share_.writeBootstrapFile(BOOTSTRAP_MANIFEST_URL_FILE, `${trimmed}\n`);
      } else {
        try {
          if (fs.accessSync(manifestUrlFile)) fs.unlinkSync(manifestUrlFile);
        } catch (_) {
          // 删不掉旧地址不影响本次离线部署：install.sh 只在 --offline 未指定时才读它。
        }
      }

      // 5) 清单最后写：它一旦存在就代表「部署已完成」，必须放在所有文件之后。
      this.share_.writeBootstrapManifest(written);
      if (!this.isBootstrapWritten()) {
        return AyakaleafService.failure('引导件已写入但完整性复检未通过，请重试', written);
      }
      AppLogger.info(TAG, `引导件部署完成，共 ${written.length} 个文件 → ${this.share_.root()}`, LOG_DOMAIN_AYAKALEAF);
      return { ok: true, files: written, command: this.installCommand(), reason: '' };
    } catch (e) {
      AppLogger.error(TAG, '引导件部署失败', e as Object, LOG_DOMAIN_AYAKALEAF);
      return AyakaleafService.failure(AyakaleafService.describeError(e), written);
    }
  }

  /** 主安装命令（共享的是 ayakaleaf-share 本身）。 */
  installCommand(): string {
    return `sudo bash ${AYAKALEAF_VM_SHARE_MOUNT}/bootstrap/install.sh`;
  }

  /** 备选安装命令（共享的是 com.overleaf.ahcl.huawei.com 父目录时）。 */
  alternateCommand(): string {
    return `sudo bash ${AYAKALEAF_VM_SHARE_MOUNT}/${AYAKALEAF_SHARE_DIR_NAME}/bootstrap/install.sh`;
  }

  /** 离线安装命令（stack 包已放进 incoming/）。 */
  offlineInstallCommand(): string {
    return `${this.installCommand()} --offline`;
  }

  // ---- 升级（US11 / T058–T059） ----

  /** 当前安装的 stack 版本：Agent 在线取实时值，离线回落设置快照（可能为空串）。 */
  async installedStackVersion(): Promise<string> {
    try {
      const status: AgentStatus = await this.agent_.status();
      if (status.stackVersion.length > 0) return status.stackVersion;
    } catch (e) {
      AppLogger.warn(TAG, '读取已安装版本失败，回落设置快照', e as Object, LOG_DOMAIN_AYAKALEAF);
    }
    return new AyakaleafSettingsStore(this.context_).load().base.stackVersion;
  }

  /**
   * 检查升级（US11 / T058）：拉清单 → 比版本 → 出展示视图。
   *
   * 只读不下载：下载在用户确认后由 prepareUpgrade() 走 StackDownload，
   * 替换安装由 Agent 的 POST /upgrade 长任务完成（T059）。这里任何失败都以
   * reason 返回而不是抛出——「检查更新失败」是页面的一种正常状态，不是异常流程。
   */
  async checkUpgrade(manifestUrl: string): Promise<StackUpgradeView> {
    const view: StackUpgradeView = {
      hasUpdate: false,
      currentVersion: '',
      newVersion: '',
      changelog: [],
      installedBytes: -1,
      amclRequirementText: '',
      variantMismatchText: '',
      reason: '',
    };
    const url: string = manifestUrl.trim();
    if (url.length === 0) {
      view.reason = '未配置升级清单地址：请在下方填写 manifest.json 的网盘直链。';
      return view;
    }
    const fetched: StackManifestResult = await StackDownload.fetchManifest(url);
    if (!fetched.ok || fetched.manifest === null) {
      view.reason = fetched.reason;
      return view;
    }
    const manifest: StackManifestData = fetched.manifest;
    view.currentVersion = await this.installedStackVersion();
    view.newVersion = manifest.stackVersion;
    // 视图的 changelog 默认已是空数组，这里只在清单给了的时候覆盖，
    // 避免三元里的空数组字面量被推断成 undefined[]。
    if (manifest.changelog !== undefined) view.changelog = manifest.changelog;
    view.installedBytes = manifest.installedBytes !== undefined ? manifest.installedBytes : -1;
    // 当前版本未知（还没装过）不算「有更新」——那叫「未安装」，
    // 升级页该引导去装，而不是引导去升。
    view.hasUpdate = view.currentVersion.length > 0
      && StackManifest.compareVersion(view.newVersion, view.currentVersion) > 0;
    if (!StackManifest.amclSatisfied(manifest)) {
      view.amclRequirementText = StackManifest.amclRequirementText(manifest);
    }
    const variant: string = new AyakaleafSettingsStore(this.context_).load().stack.variant;
    if (!StackManifest.variantMatches(manifest, variant)) {
      view.variantMismatchText = StackManifest.variantMismatchText(manifest, variant);
    }
    AppLogger.info(TAG, `升级检查：当前 ${view.currentVersion}，清单 ${view.newVersion}`
      + `（${view.hasUpdate ? '有更新' : '无更新'}）`, LOG_DOMAIN_AYAKALEAF);
    return view;
  }

  /**
   * 下载升级包到 incoming/（不安装）。复用 StackDownload.prepare：断点复用、
   * 摘要复核与变体错配拦截（US-J）全部沿用，只是入口从安装换到升级。
   */
  async prepareUpgrade(manifestUrl: string, listener: StackProgressListener | null): Promise<StackPrepareResult> {
    const variant: string = new AyakaleafSettingsStore(this.context_).load().stack.variant;
    return await StackDownload.prepare(this.share_, manifestUrl, variant, listener);
  }

  private static failure(reason: string, files: BootstrapManifestEntry[]): BootstrapDeployResult {
    return { ok: false, files, command: '', reason };
  }

  /** 把 rawfile 读取 / 文件系统异常转成可展示的中文原因（绝不外泄堆栈）。 */
  private static describeError(e: Object | null): string {
    if (e === null || e === undefined) return '部署失败';
    const err = e as Error;
    const message: string = err.message !== undefined && err.message !== null ? err.message : '';
    if (message.indexOf('9001005') >= 0 || message.indexOf('not found') >= 0 || message.indexOf('No such file') >= 0) {
      return '引导件资源缺失（应用安装不完整），请重新安装应用';
    }
    if (message.indexOf('Permission') >= 0 || message.indexOf('EACCES') >= 0) {
      return '写入共享文件夹被拒绝，请检查是否授予了文件访问权限';
    }
    if (message.indexOf('No space') >= 0 || message.indexOf('ENOSPC') >= 0) {
      return '存储空间不足，请清理后重试';
    }
    return message.length > 0 ? `部署失败：${message}` : '部署失败';
  }
}
