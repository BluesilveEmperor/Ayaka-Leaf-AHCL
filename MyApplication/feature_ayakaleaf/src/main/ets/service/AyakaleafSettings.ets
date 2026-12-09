/**
 * AyakaleafSettings.ets — AMCL 侧设置模型与持久化（filesDir/ayakaleaf/settings.json）。
 *
 * 设计约束（来自安全边界）：**settings.json 里不出现任何机密**。
 * 机密（agentToken / Overleaf 账号密码 / Pro 功能的 API key / inviteTokenSecret）
 * 一律进 Asset Store（见 SecretBox），这里只存开关与非敏感参数。这样即使用户把
 * settings.json 复制给我们排查问题，也不会泄漏任何凭据。
 *
 * 为什么要有 schemaVersion：设置会随版本增删字段。读取时按版本做默认值填充
 * （缺失字段 = 取默认），而不是让 JSON.parse 出来的对象直接进业务——后者会在
 * 升级后出现「某个字段 undefined」的运行时错误，且难以定位。
 *
 * 写入用 AtomicFileWriter：设置是用户可见操作的即时产物，断电/杀进程写出半截
 * JSON 会让下次启动直接读不回来（所有设置丢失），必须原子替换。
 */
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { AppLogger, AtomicFileWriter, ensureDirSync, LOG_DOMAIN_AYAKALEAF } from 'commons';
import {
  AYAKALEAF_SETTINGS_DIR, AYAKALEAF_SETTINGS_FILE, AYAKALEAF_SETTINGS_SCHEMA_VERSION,
  AYAKALEAF_SITE_PORT, AYAKALEAF_AGENT_PORT, AYAKALEAF_DEFAULT_LANGUAGES
} from 'commons';

const TAG: string = 'AyakaleafSettings';

/** 注册策略：开放注册 / 仅允许域名 / 关闭注册。 */
export enum RegistrationMode {
  OPEN = 'open',
  DOMAIN_LIST = 'domain_list',
  CLOSED = 'closed',
}

/**
 * stack 变体枚举（US-J / FR-052）。
 *
 * full = 精选完整宏包集（默认）；cn = 中文排版 + 常用宏包精简集；
 * hs = 高中九科 + 技术选考覆盖。变体差异只在 TeX Live 集合，三变体的
 * runtime/services 层一致；安装期按所选变体与 manifest `variant` 双向校验。
 */
export enum StackVariant {
  FULL = 'full',
  CN = 'cn',
  HS = 'hs',
}

/** 基础分组：部署事实与端口。这些多由系统写入，设置页只读展示。 */
export interface BaseSettings {
  /** 是否已完成首次 stack 安装（以 Agent 回报为准，这是本地缓存）。 */
  deployed: boolean;
  sitePort: number;
  agentPort: number;
  /** 引导流程是否走完（用于决定进引导页还是服务台）。 */
  engineGuideDone: boolean;
  /** agentToken 指纹；用于与 endpoint.json 对账，绝非 token 本身。 */
  agentTokenFingerprint: string;
  /** 安装时的 stack 版本（展示用）。 */
  stackVersion: string;
}

/** 语言分组：en 固定主端口，其余依次 +1。 */
export interface LanguageSettings {
  /** 启用的界面语言（en 恒在首位，占用主端口）。 */
  enabledLanguages: string[];
  /**
   * 工作台默认用哪种语言打开。
   *
   * 与「启用了哪些」是两件事：用户可能启用 5 种语言做演示，但自己平时只看中文。
   * 单独存一个偏好，才不用「按启用顺序猜」——猜错的表现是每次打开工作台都是英文，
   * 而用户明明已经在设置里选了中文。
   */
  preferredLanguage: string;
}

/** 注册分组。 */
export interface RegistrationSettings {
  mode: RegistrationMode;
  /** 仅 DOMAIN_LIST 模式生效；空列表等价于全部拒绝。 */
  domains: string[];
}

/**
 * Pro 功能开关。默认全关——这些开关会改变服务端环境变量并触发漂移重建，
 * 静默开启会让用户在不知情的情况下重启服务。
 */
export interface FeatureSettings {
  gitBridge: boolean;
  ai: boolean;
  templateGallery: boolean;
  integrationsSync: boolean;
  zotero: boolean;
  mendeley: boolean;
  recaptcha: boolean;
  hibp: boolean;
  /** 品牌化：站点名（空串表示不覆盖）。 */
  brandName: string;
  /** 高级透传：每行 KEY=VALUE，直接并入服务端 env；留空表示不用。 */
  advancedEnv: string;
}

/** stack 分组（US-J）：安装期的变体选择。 */
export interface StackGroupSettings {
  /** full | cn | hs（StackVariant 枚举值）；安装按此变体校验/加载对应包。 */
  variant: string;
}

/**
 * 网络分组（US13 / T066）：对外暴露面。
 *
 * lanOpen 默认关闭——静默把文档服务暴露给局域网是绝对不能接受的行为，
 * 必须由用户显式开启。开关经 settings.json 下发，Agent 据此决定 nginx
 * 监听地址（关闭 = 回环 + NAT 接口；开启 = 0.0.0.0），并纳入漂移指纹：
 * 开关变化 → 指纹变化 → nginx 重建生效。
 */
export interface NetworkGroupSettings {
  /** 是否允许局域网设备访问工作台（nginx 绑定 0.0.0.0）。 */
  lanOpen: boolean;
}

/** 升级分组。 */
export interface UpgradeSettings {
  /** 已安装版本。 */
  stackVersion: string;
  /** stable | beta；决定检查哪条清单。 */
  updateChannel: string;
  /** 升级清单地址（网盘 manifest.json 直链）；空串表示未配置，升级页引导填写。 */
  manifestUrl: string;
}

/**
 * 主题分组（US-I）：AMCL 界面的主题档案。
 *
 * 存的是应用 UI 偏好而非部署事实，与 base/features 等服务栈相关分组无关。
 * 命名用 ThemeProfileSettings，避免与 entry 侧 ThemeSettings 组件撞名。
 * 业务读写口是 feature_ayakaleaf/theme/ThemeProfile.ets（ThemeProfileStore）。
 */
export interface ThemeProfileSettings {
  /** sky | totoro | crash | campfire；与 commons ThemeAccent 线格式一致。 */
  color: string;
  /** auto | light | dark。 */
  mode: string;
}

/**
 * 单条文件夹同步绑定（US-F）。这是 settings.json `sync.bindings[]` 的序列化结构。
 *
 * 完整的绑定业务（选目录 / 权限 / 索引持久化）在 sync/FolderSyncBinding.ets 的
 * FolderBindingManager；这里只负责「结构 + 默认值 + 宽进严出的 normalize」，
 * 保持本文件「设置模型与持久化」的单一职责。
 */
export interface FolderSyncBindingRecord {
  /** 绑定标识（`sync-<projectId>`）；索引文件与日志都基于它对齐。 */
  bindingId: string;
  /** 关联的 Overleaf 项目 id（mongo _id）。同一项目只允许一条绑定。 */
  projectId: string;
  projectName: string;
  /** 用户选定目录的原始 URI（展示与排障用；文件访问一律走 localRootPath）。 */
  folderUri: string;
  /**
   * 解析出的应用沙箱路径（Documents/Download 用户目录映射）。
   *
   * 之所以不直接用 URI：文档类 URI 只能逐文件 open/stat，不能枚举目录内容
   * （fs.listFile 仅接受沙箱路径），而双向同步的第一步就是枚举。沙箱路径
   * 模型（Environment.getUserDocumentDir/DownloadDir + 目录级权限）才有完整
   * 的 fs 能力，因此绑定即解析、引擎只见沙箱路径。
   */
  localRootPath: string;
  /** 展示名（默认取目录名）。 */
  displayName: string;
  /** active | paused | error。 */
  state: string;
  lastLocalSyncTs: number;
  lastRemoteSyncTs: number;
  conflictCount: number;
  /** 排除表（编译产物/锁文件/冲突副本）；绑定时的默认表快照。 */
  excludedPatterns: string[];
  /** error 态的可展示原因；非 error 为空串。 */
  errorMessage: string;
}

/** 同步分组（US-F）：文件夹 ↔ 项目绑定列表。 */
export interface SyncGroupSettings {
  bindings: FolderSyncBindingRecord[];
}

/**
 * 绑定状态机（US-F）。
 *
 * 三态而非「运行/停止」两态的原因：error 与 paused 的处置完全不同——
 * paused 是用户主动挂起（恢复即续传），error 是权限丢失/目录消失等
 * 环境故障（必须先修复再恢复），UI 要分别给出「恢复」与「查看原因/重新绑定」。
 */
export enum FolderSyncBindingState {
  /** 正常参与轮询同步。 */
  ACTIVE = 'active',
  /** 用户主动暂停：不轮询、不推送，保留索引。 */
  PAUSED = 'paused',
  /** 环境故障（权限失效/目录不存在/引擎离线次数超限）：停止同步并提示。 */
  ERROR = 'error',
}

export interface AyakaleafSettingsData {
  schemaVersion: number;
  base: BaseSettings;
  language: LanguageSettings;
  registration: RegistrationSettings;
  features: FeatureSettings;
  stack: StackGroupSettings;
  network: NetworkGroupSettings;
  upgrade: UpgradeSettings;
  theme: ThemeProfileSettings;
  sync: SyncGroupSettings;
}

export class AyakaleafSettingsStore {
  private readonly path_: string;
  private cached_: AyakaleafSettingsData | null = null;

  constructor(context: common.Context) {
    this.path_ = `${context.filesDir}/${AYAKALEAF_SETTINGS_DIR}/${AYAKALEAF_SETTINGS_FILE}`;
  }

  /** 设置文件绝对路径（排障/备份用）。 */
  path(): string {
    return this.path_;
  }

  /**
   * 读取设置。文件不存在或损坏时返回全默认值。
   *
   * 损坏时**不抛错**：设置读不出来不应该导致整个功能不可用——用户可以重新
   * 走一遍引导，但没人能接受「点了图标就闪退」。
   */
  load(): AyakaleafSettingsData {
    if (this.cached_ !== null) return this.cached_;
    let text: string = '';
    try {
      text = fs.readTextSync(this.path_);
    } catch (_) {
      this.cached_ = AyakaleafSettingsStore.defaults();
      return this.cached_;
    }
    if (text.length === 0) {
      this.cached_ = AyakaleafSettingsStore.defaults();
      return this.cached_;
    }
    try {
      const raw: AyakaleafSettingsData = JSON.parse(text) as AyakaleafSettingsData;
      this.cached_ = AyakaleafSettingsStore.normalize(raw);
    } catch (e) {
      AppLogger.warn(TAG, '设置文件解析失败，回退默认值', e as Object, LOG_DOMAIN_AYAKALEAF);
      this.cached_ = AyakaleafSettingsStore.defaults();
    }
    return this.cached_;
  }

  /** 保存（原子写）。成功后更新缓存。 */
  save(data: AyakaleafSettingsData): void {
    const dir: string = this.path_.substring(0, this.path_.lastIndexOf('/'));
    ensureDirSync(dir);
    AtomicFileWriter.write(this.path_, JSON.stringify(data, null, 2));
    this.cached_ = data;
  }

  /** 以「读-改-写」方式更新，避免调用方拼整份对象。 */
  update(mutator: (data: AyakaleafSettingsData) => void): AyakaleafSettingsData {
    const data: AyakaleafSettingsData = this.load();
    mutator(data);
    this.save(data);
    return data;
  }

  /** 丢弃缓存（测试或检测到外部改动时用）。 */
  invalidate(): void {
    this.cached_ = null;
  }

  /** 全部默认值。新增字段时只改这里，normalize 会自动补齐旧文件。 */
  static defaults(): AyakaleafSettingsData {
    return {
      schemaVersion: AYAKALEAF_SETTINGS_SCHEMA_VERSION,
      base: {
        deployed: false,
        sitePort: AYAKALEAF_SITE_PORT,
        agentPort: AYAKALEAF_AGENT_PORT,
        engineGuideDone: false,
        agentTokenFingerprint: '',
        stackVersion: ''
      },
      language: {
        enabledLanguages: AYAKALEAF_DEFAULT_LANGUAGES.slice(),
        preferredLanguage: 'zh-CN'
      },
      registration: {
        mode: RegistrationMode.CLOSED,
        domains: []
      },
      features: {
        gitBridge: false,
        ai: false,
        templateGallery: false,
        integrationsSync: false,
        zotero: false,
        mendeley: false,
        recaptcha: false,
        hibp: false,
        brandName: '',
        advancedEnv: ''
      },
      stack: {
        variant: StackVariant.FULL
      },
      network: {
        lanOpen: false
      },
      upgrade: {
        stackVersion: '',
        updateChannel: 'stable',
        manifestUrl: ''
      },
      theme: {
        color: 'sky',
        mode: 'auto'
      },
      sync: {
        bindings: []
      }
    };
  }

  /**
   * 把任意来源的对象规范化成完整结构：每个字段缺失就取默认值。
   *
   * 这是个「宽进严出」的边界：文件可能是旧版本写的（缺新字段）、也可能被手改
   * 坏（类型不对）。一律按字段逐个兜底，不做整份丢弃。
   */
  private static normalize(raw: AyakaleafSettingsData): AyakaleafSettingsData {
    const d: AyakaleafSettingsData = AyakaleafSettingsStore.defaults();
    if (raw === null || raw === undefined) return d;
    const base: BaseSettings | undefined = raw.base;
    if (base !== undefined && base !== null) {
      d.base.deployed = base.deployed === true;
      d.base.engineGuideDone = base.engineGuideDone === true;
      d.base.sitePort = AyakaleafSettingsStore.port(base.sitePort, AYAKALEAF_SITE_PORT);
      d.base.agentPort = AyakaleafSettingsStore.port(base.agentPort, AYAKALEAF_AGENT_PORT);
      d.base.agentTokenFingerprint = AyakaleafSettingsStore.text(base.agentTokenFingerprint, '');
      d.base.stackVersion = AyakaleafSettingsStore.text(base.stackVersion, '');
    }
    const language: LanguageSettings | undefined = raw.language;
    if (language !== undefined && language !== null && Array.isArray(language.enabledLanguages)) {
      const list: string[] = [];
      for (const item of language.enabledLanguages) {
        if (typeof item === 'string' && item.length > 0 && list.indexOf(item) < 0) list.push(item);
      }
      // en 必须存在且排在首位：它占用主端口，其余语言是 +1 偏移的基准。
      const withoutEn: string[] = list.filter((v: string): boolean => v !== 'en');
      d.language.enabledLanguages = ['en'].concat(withoutEn);
    }
    if (language !== undefined && language !== null) {
      const preferred: string = AyakaleafSettingsStore.text(language.preferredLanguage, 'zh-CN');
      // 只接受「已启用」的语言：偏好指向一个没启用的语言，工作台会打开一个
      // 没有 server 块的端口——白屏，且原因藏得很深。
      d.language.preferredLanguage =
        d.language.enabledLanguages.indexOf(preferred) >= 0 ? preferred : d.language.enabledLanguages[0];
    }
    const registration: RegistrationSettings | undefined = raw.registration;
    if (registration !== undefined && registration !== null) {
      const mode: string = AyakaleafSettingsStore.text(registration.mode as string, RegistrationMode.CLOSED);
      d.registration.mode = mode === RegistrationMode.OPEN ? RegistrationMode.OPEN
        : mode === RegistrationMode.DOMAIN_LIST ? RegistrationMode.DOMAIN_LIST : RegistrationMode.CLOSED;
      if (Array.isArray(registration.domains)) {
        const domains: string[] = [];
        for (const item of registration.domains) {
          if (typeof item === 'string' && item.length > 0) domains.push(item);
        }
        d.registration.domains = domains;
      }
    }
    const features: FeatureSettings | undefined = raw.features;
    if (features !== undefined && features !== null) {
      d.features.gitBridge = features.gitBridge === true;
      d.features.ai = features.ai === true;
      d.features.templateGallery = features.templateGallery === true;
      d.features.integrationsSync = features.integrationsSync === true;
      d.features.zotero = features.zotero === true;
      d.features.mendeley = features.mendeley === true;
      d.features.recaptcha = features.recaptcha === true;
      d.features.hibp = features.hibp === true;
      d.features.brandName = AyakaleafSettingsStore.text(features.brandName, '');
      d.features.advancedEnv = AyakaleafSettingsStore.text(features.advancedEnv, '');
    }
    const stack: StackGroupSettings | undefined = raw.stack;
    if (stack !== undefined && stack !== null) {
      d.stack.variant = AyakaleafSettingsStore.stackVariant(stack.variant);
    }
    const network: NetworkGroupSettings | undefined = raw.network;
    if (network !== undefined && network !== null) {
      d.network.lanOpen = network.lanOpen === true;
    }
    const upgrade: UpgradeSettings | undefined = raw.upgrade;
    if (upgrade !== undefined && upgrade !== null) {
      d.upgrade.stackVersion = AyakaleafSettingsStore.text(upgrade.stackVersion, '');
      const channel: string = AyakaleafSettingsStore.text(upgrade.updateChannel, 'stable');
      d.upgrade.updateChannel = channel === 'beta' ? 'beta' : 'stable';
      // URL 只做去空白，不做格式强校验：清单地址可能是网盘直链、内网地址甚至
      // localhost，任何「看起来像 URL」的白名单都会误伤一种合法分发布局，
      // 格式问题交给 fetchManifest 的网络层报错。
      d.upgrade.manifestUrl = AyakaleafSettingsStore.text(upgrade.manifestUrl, '').trim();
    }
    const theme: ThemeProfileSettings | undefined = raw.theme;
    if (theme !== undefined && theme !== null) {
      d.theme.color = AyakaleafSettingsStore.accentColor(theme.color);
      d.theme.mode = AyakaleafSettingsStore.themeModeLine(theme.mode);
    }
    const sync: SyncGroupSettings | undefined = raw.sync;
    if (sync !== undefined && sync !== null && Array.isArray(sync.bindings)) {
      const bindings: FolderSyncBindingRecord[] = [];
      for (const item of sync.bindings) {
        const record: FolderSyncBindingRecord | null = AyakaleafSettingsStore.normalizeBinding(item);
        if (record !== null) bindings.push(record);
      }
      d.sync.bindings = bindings;
    }
    d.schemaVersion = AYAKALEAF_SETTINGS_SCHEMA_VERSION;
    return d;
  }

  /**
   * 单条绑定记录的规范化：核心键（projectId / localRootPath）缺失直接丢弃
   * （半条绑定既无法同步也无法在 UI 里重建，留着只会让引擎反复报错），
   * 其余字段逐个兜底。同名 projectId 保留首条——后写的重复条目只可能是
   * 手改文件造成的，静默丢弃比覆盖更安全。
   */
  private static normalizeBinding(raw: FolderSyncBindingRecord | undefined): FolderSyncBindingRecord | null {
    if (raw === undefined || raw === null) return null;
    const projectId: string = AyakaleafSettingsStore.text(raw.projectId, '');
    const localRootPath: string = AyakaleafSettingsStore.text(raw.localRootPath, '');
    if (projectId.length === 0 || localRootPath.length === 0) return null;
    const state: string = AyakaleafSettingsStore.text(raw.state, FolderSyncBindingState.ACTIVE);
    const record: FolderSyncBindingRecord = {
      bindingId: AyakaleafSettingsStore.text(raw.bindingId, `sync-${projectId}`),
      projectId: projectId,
      projectName: AyakaleafSettingsStore.text(raw.projectName, projectId),
      folderUri: AyakaleafSettingsStore.text(raw.folderUri, ''),
      localRootPath: localRootPath,
      displayName: AyakaleafSettingsStore.text(raw.displayName, ''),
      state: state === FolderSyncBindingState.PAUSED ? FolderSyncBindingState.PAUSED
        : state === FolderSyncBindingState.ERROR ? FolderSyncBindingState.ERROR : FolderSyncBindingState.ACTIVE,
      lastLocalSyncTs: AyakaleafSettingsStore.positiveInt(raw.lastLocalSyncTs, 0),
      lastRemoteSyncTs: AyakaleafSettingsStore.positiveInt(raw.lastRemoteSyncTs, 0),
      conflictCount: AyakaleafSettingsStore.positiveInt(raw.conflictCount, 0),
      excludedPatterns: AyakaleafSettingsStore.stringList(raw.excludedPatterns),
      errorMessage: AyakaleafSettingsStore.text(raw.errorMessage, '')
    };
    if (record.displayName.length === 0) {
      const slash: number = record.localRootPath.lastIndexOf('/');
      record.displayName = slash >= 0 && slash < record.localRootPath.length - 1
        ? record.localRootPath.substring(slash + 1) : record.localRootPath;
    }
    return record;
  }

  private static positiveInt(value: number | undefined, fallback: number): number {
    return typeof value === 'number' && Number.isFinite(value) && value >= 0 ? Math.floor(value) : fallback;
  }

  private static stringList(value: string[] | undefined): string[] {
    const list: string[] = [];
    if (Array.isArray(value)) {
      for (const item of value) {
        if (typeof item === 'string' && item.length > 0 && list.indexOf(item) < 0) list.push(item);
      }
    }
    return list;
  }

  /** 四色白名单（sky/totoro/crash/campfire）；未知值回退 sky。 */
  private static accentColor(value: string | undefined): string {
    const text: string = AyakaleafSettingsStore.text(value, 'sky');
    return text === 'totoro' || text === 'crash' || text === 'campfire' ? text : 'sky';
  }

  /** 变体白名单（full/cn/hs，US-J）；未知值回退 full——与旧清单缺字段的语义一致。 */
  private static stackVariant(value: string | undefined): string {
    const text: string = AyakaleafSettingsStore.text(value, StackVariant.FULL);
    return text === StackVariant.CN || text === StackVariant.HS ? text : StackVariant.FULL;
  }

  /** 明暗模式白名单（auto/light/dark）；未知值回退 auto。线格式与 ThemeProfile.ets 一致。 */
  private static themeModeLine(value: string | undefined): string {
    const text: string = AyakaleafSettingsStore.text(value, 'auto');
    return text === 'light' || text === 'dark' ? text : 'auto';
  }

  private static port(value: number | undefined, fallback: number): number {
    if (typeof value !== 'number' || !Number.isInteger(value) || value <= 0 || value > 65535) return fallback;
    return value;
  }

  private static text(value: string | undefined, fallback: string): string {
    return typeof value === 'string' ? value : fallback;
  }
}
