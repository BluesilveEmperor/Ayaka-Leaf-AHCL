/**
 * FeatureEnvironment.ets — Pro 功能环境变量集合与漂移指纹（US8 / T046）。
 *
 * 这一层的唯一产出是一组 `KEY=VALUE`，但它决定了两个后果，所以值得单独一个文件：
 *   1. **服务端行为**：注入哪些变量，Overleaf 就启用哪些能力；
 *   2. **漂移判定**：这组变量的指纹一变，Agent 就要按新环境重启受影响的服务。
 *
 * 三条硬规则（都是踩过的坑，不是风格偏好）：
 *
 * - **开关开着但凭据不全，一个变量都不注入**。半套变量比不注入更糟：比如只给了
 *   `GITHUB_SYNC_CLIENT_ID` 没给 secret，服务端会认为同步已配置，用户在界面上
 *   点同步必然失败，而且错误信息指向第三方服务器，根本查不到是本机少填了一项。
 * - **默认全关**。这些能力要么需要外部凭据、要么会把数据发到第三方；静默开启
 *   等于替用户做了外发决定。
 * - **指纹必须与变量顺序无关**。所以先按 key 排序再拼接——否则同一份配置因为
 *   JS 对象遍历顺序不同就会算出不同指纹，导致「什么都没改，每次启动都重建」。
 *
 * 机密（API key / OAuth secret）不在 settings.json 里，由调用方从 Asset Store
 * 取出来通过 `FeatureSecrets` 传入；本文件不接触存储。
 */
import { stringToUtf8 } from 'commons';
import { ShareChannel } from '../engine/ShareChannel';
import { RegistrationMode } from './AyakaleafSettings';

/** 一条环境变量。用接口而不是元组，ArkTS 不允许无类型的元组字面量。 */
export interface EnvPair {
  key: string;
  value: string;
}

/**
 * Pro 功能的非机密配置。
 *
 * 与 `AyakaleafSettingsData.features` 的差别：这里没有开关以外的默认值填充逻辑，
 * 只做「给定就是给定」。设置层的默认值由 `AyakaleafSettingsStore.defaults()` 负责。
 */
export interface FeatureConfig {
  // Git-Bridge：VM 内跑官方 git-bridge，sync 系列都依赖它
  gitBridge: boolean;
  // AI 助手
  ai: boolean;
  aiBaseUrl: string;
  aiModel: string;
  aiImageModel: string;
  aiPdfModel: string;
  /** 月度 token 配额；<= 0 表示不限。 */
  aiTokenQuota: number;
  // 模板画廊
  templateGallery: boolean;
  templatesUserId: string;
  templateCategories: string;
  // 三方同步
  githubSync: boolean;
  githubSyncUrl: string;
  githubClientId: string;
  gitlabSync: boolean;
  gitlabSyncUrl: string;
  gitlabClientId: string;
  giteaSync: boolean;
  giteaSyncUrl: string;
  giteaClientId: string;
  // 参考文献
  zotero: boolean;
  zoteroClientId: string;
  mendeley: boolean;
  mendeleyClientId: string;
  // 人机校验 / 泄露密码检查
  recaptcha: boolean;
  recaptchaSiteKey: string;
  hibp: boolean;
  // 品牌化
  brandName: string;
  navTitle: string;
  headerImageUrl: string;
  headerImageUrlLight: string;
  headerImageUrlDark: string;
  // 高级透传（每行 KEY=VALUE）
  advancedEnv: string;
  // 注册策略
  registrationMode: RegistrationMode;
  registrationDomains: string[];
}

/**
 * Pro 功能的机密部分。全部来自 Asset Store，绝不写进 settings.json，
 * 也绝不写进共享文件夹（那里是明文的用户目录）。
 */
export interface FeatureSecrets {
  aiApiKey: string;
  githubClientSecret: string;
  gitlabClientSecret: string;
  giteaClientSecret: string;
  /** 给用户 OAuth token 加密用的口令；为空时由 `ensureCipherPassword()` 生成。 */
  githubTokenCipherPassword: string;
  gitlabTokenCipherPassword: string;
  giteaTokenCipherPassword: string;
  zoteroClientSecret: string;
  mendeleyClientSecret: string;
  recaptchaSecretKey: string;
}

/** 空配置：全部关闭、全部留空。UI 从默认值起步，不猜用户想要什么。 */
export function emptyFeatureConfig(): FeatureConfig {
  return {
    gitBridge: false, ai: false, aiBaseUrl: '', aiModel: '', aiImageModel: '', aiPdfModel: '',
    aiTokenQuota: 0, templateGallery: false, templatesUserId: '', templateCategories: '',
    githubSync: false, githubSyncUrl: '', githubClientId: '',
    gitlabSync: false, gitlabSyncUrl: '', gitlabClientId: '',
    giteaSync: false, giteaSyncUrl: '', giteaClientId: '',
    zotero: false, zoteroClientId: '', mendeley: false, mendeleyClientId: '',
    recaptcha: false, recaptchaSiteKey: '', hibp: false,
    brandName: '', navTitle: '', headerImageUrl: '', headerImageUrlLight: '', headerImageUrlDark: '',
    advancedEnv: '',
    registrationMode: RegistrationMode.CLOSED, registrationDomains: [],
  };
}

/** 空机密：全部空串，等同于「什么都没配」。 */
export function emptyFeatureSecrets(): FeatureSecrets {
  return {
    aiApiKey: '', githubClientSecret: '', gitlabClientSecret: '', giteaClientSecret: '',
    githubTokenCipherPassword: '', gitlabTokenCipherPassword: '', giteaTokenCipherPassword: '',
    zoteroClientSecret: '', mendeleyClientSecret: '', recaptchaSecretKey: '',
  };
}

/** 是否是非空字符串（去掉首尾空白后）。所有「要不要注入」的判定都走它。 */
function has(value: string): boolean {
  return value !== undefined && value !== null && value.trim().length > 0;
}

export class FeatureEnvironment {
  /**
   * 构建服务端需要的全部 Pro 功能环境变量（含注册策略）。
   *
   * 顺序是固定的书写顺序，不依赖 Map/对象的遍历顺序——虽然指纹会再排一次序，
   * 但把顺序写死能让生成的 env 文件在 diff 时可读。
   */
  static build(config: FeatureConfig, secrets: FeatureSecrets): EnvPair[] {
    const env: EnvPair[] = [];

    // ---- Git-Bridge ----
    // 12 个 Overleaf 服务里只有 web 需要知道 bridge 的地址；bridge 自己由
    // agent.js 作为独立进程编排（US8/T049），端口固定 8000。
    if (config.gitBridge) {
      env.push({ key: 'GIT_BRIDGE_ENABLED', value: 'true' });
      env.push({ key: 'GIT_BRIDGE_HOST', value: '127.0.0.1' });
      env.push({ key: 'GIT_BRIDGE_PORT', value: '8000' });
    }

    // ---- AI 助手 ----
    if (config.ai && has(config.aiBaseUrl) && has(secrets.aiApiKey) && has(config.aiModel)) {
      env.push({ key: 'AI_ENABLED', value: 'true' });
      env.push({ key: 'AI_BASE_URL', value: config.aiBaseUrl.trim() });
      env.push({ key: 'AI_API_KEY', value: secrets.aiApiKey.trim() });
      env.push({ key: 'AI_MODEL', value: config.aiModel.trim() });
      if (has(config.aiImageModel)) env.push({ key: 'AI_IMAGE_MODEL', value: config.aiImageModel.trim() });
      if (has(config.aiPdfModel)) env.push({ key: 'AI_PDF_MODEL', value: config.aiPdfModel.trim() });
      if (config.aiTokenQuota > 0) {
        env.push({ key: 'AI_TOKEN_QUOTA', value: String(config.aiTokenQuota) });
        env.push({ key: 'AI_TOKEN_QUOTA_PERIOD', value: 'month' });
      }
    }

    // ---- 模板画廊 ----
    if (config.templateGallery) {
      env.push({ key: 'OVERLEAF_TEMPLATE_GALLERY', value: 'true' });
      if (has(config.templatesUserId)) {
        env.push({ key: 'OVERLEAF_TEMPLATES_USER_ID', value: config.templatesUserId.trim() });
      }
      if (has(config.templateCategories)) {
        env.push({ key: 'OVERLEAF_TEMPLATE_CATEGORIES', value: config.templateCategories.trim() });
      }
    }

    // ---- 三方同步 ----
    // 三个平台都是「OAuth 客户端 + token 加密口令」四件套齐全才注入。
    // 另外它们都硬依赖 Git-Bridge：没有 bridge 时同步按钮点下去只会报 502。
    if (config.githubSync && config.gitBridge && has(config.githubClientId) && has(secrets.githubClientSecret)) {
      env.push({ key: 'GITHUB_SYNC_ENABLED', value: 'true' });
      if (has(config.githubSyncUrl)) env.push({ key: 'GITHUB_SYNC_URL', value: config.githubSyncUrl.trim() });
      env.push({ key: 'GITHUB_SYNC_CLIENT_ID', value: config.githubClientId.trim() });
      env.push({ key: 'GITHUB_SYNC_CLIENT_SECRET', value: secrets.githubClientSecret.trim() });
      if (has(secrets.githubTokenCipherPassword)) {
        env.push({ key: 'GITHUB_TOKEN_CIPHER_PASSWORD', value: secrets.githubTokenCipherPassword });
      }
    }
    if (config.gitlabSync && config.gitBridge && has(config.gitlabClientId) && has(secrets.gitlabClientSecret)) {
      env.push({ key: 'GITLAB_SYNC_ENABLED', value: 'true' });
      if (has(config.gitlabSyncUrl)) env.push({ key: 'GITLAB_SYNC_URL', value: config.gitlabSyncUrl.trim() });
      env.push({ key: 'GITLAB_SYNC_CLIENT_ID', value: config.gitlabClientId.trim() });
      env.push({ key: 'GITLAB_SYNC_CLIENT_SECRET', value: secrets.gitlabClientSecret.trim() });
      if (has(secrets.gitlabTokenCipherPassword)) {
        env.push({ key: 'GITLAB_TOKEN_CIPHER_PASSWORD', value: secrets.gitlabTokenCipherPassword });
      }
    }
    if (config.giteaSync && config.gitBridge && has(config.giteaClientId) && has(secrets.giteaClientSecret)) {
      env.push({ key: 'GITEA_SYNC_ENABLED', value: 'true' });
      if (has(config.giteaSyncUrl)) env.push({ key: 'GITEA_SYNC_URL', value: config.giteaSyncUrl.trim() });
      env.push({ key: 'GITEA_SYNC_CLIENT_ID', value: config.giteaClientId.trim() });
      env.push({ key: 'GITEA_SYNC_CLIENT_SECRET', value: secrets.giteaClientSecret.trim() });
      if (has(secrets.giteaTokenCipherPassword)) {
        env.push({ key: 'GITEA_TOKEN_CIPHER_PASSWORD', value: secrets.giteaTokenCipherPassword });
      }
    }

    // ---- 参考文献 ----
    // ENABLED_LINKED_FILE_TYPES 是「合并开关」：必须一次算出完整列表，
    // 分两次 push 会让后一次覆盖前一次，导致同时开 Zotero 和 Mendeley 时只剩一个。
    const linkedTypes: string[] = [];
    if (config.zotero && has(config.zoteroClientId) && has(secrets.zoteroClientSecret)) {
      linkedTypes.push('zotero');
      env.push({ key: 'ZOTERO_CLIENT_ID', value: config.zoteroClientId.trim() });
      env.push({ key: 'ZOTERO_CLIENT_SECRET', value: secrets.zoteroClientSecret.trim() });
    }
    if (config.mendeley && has(config.mendeleyClientId) && has(secrets.mendeleyClientSecret)) {
      linkedTypes.push('mendeley');
      env.push({ key: 'MENDELEY_CLIENT_ID', value: config.mendeleyClientId.trim() });
      env.push({ key: 'MENDELEY_CLIENT_SECRET', value: secrets.mendeleyClientSecret.trim() });
    }
    if (linkedTypes.length > 0) {
      env.push({
        key: 'ENABLED_LINKED_FILE_TYPES',
        value: `project_file,project_output_file,${linkedTypes.join(',')}`,
      });
    }

    // ---- 人机校验 ----
    if (config.recaptcha && has(config.recaptchaSiteKey) && has(secrets.recaptchaSecretKey)) {
      env.push({ key: 'RECAPTCHA_SITE_KEY', value: config.recaptchaSiteKey.trim() });
      env.push({ key: 'RECAPTCHA_SECRET_KEY', value: secrets.recaptchaSecretKey.trim() });
    }

    // ---- 泄露密码检查 ----
    if (config.hibp) env.push({ key: 'HAVE_I_BEEN_PWNED_ENABLED', value: 'true' });

    // ---- 品牌化 ----
    if (has(config.brandName)) env.push({ key: 'OVERLEAF_APP_NAME', value: config.brandName.trim() });
    if (has(config.navTitle)) env.push({ key: 'OVERLEAF_NAV_TITLE', value: config.navTitle.trim() });
    if (has(config.headerImageUrl)) {
      env.push({ key: 'OVERLEAF_HEADER_IMAGE_URL', value: config.headerImageUrl.trim() });
    }
    if (has(config.headerImageUrlLight)) {
      env.push({ key: 'OVERLEAF_HEADER_IMAGE_URL_LIGHT', value: config.headerImageUrlLight.trim() });
    }
    if (has(config.headerImageUrlDark)) {
      env.push({ key: 'OVERLEAF_HEADER_IMAGE_URL_DARK', value: config.headerImageUrlDark.trim() });
    }

    // ---- 注册策略 ----
    for (const pair of FeatureEnvironment.buildRegistration(config)) env.push(pair);

    // ---- 高级透传 ----
    // 放最后：允许用它覆盖上面任何一项（SSO 之类的配置没有专用 UI）。
    for (const pair of FeatureEnvironment.parseAdvancedEnv(config.advancedEnv)) env.push(pair);

    return env;
  }

  /**
   * 注册策略 → 环境变量。
   *
   * 三种模式下「不注入」才是正确语义：服务端默认不开放公开注册，
   * 所以 Closed 不该写 `OVERLEAF_ALLOW_PUBLIC_REGISTRATION=false`——
   * 那个变量在服务端是当作「允许列表」解析的，写 false 会被当成一个域名。
   */
  static buildRegistration(config: FeatureConfig): EnvPair[] {
    if (config.registrationMode === RegistrationMode.OPEN) {
      return [{ key: 'OVERLEAF_ALLOW_PUBLIC_REGISTRATION', value: 'true' }];
    }
    if (config.registrationMode === RegistrationMode.DOMAIN_LIST) {
      const domains: string[] = [];
      for (const item of config.registrationDomains) {
        const domain: string = item.trim();
        if (domain.length > 0) domains.push(domain);
      }
      // 域列表为空等于「谁都不许注册」，这时不注入即可达到同样效果，
      // 不要写一个空值上去——服务端会把空串当成「允许所有」。
      if (domains.length === 0) return [];
      return [{ key: 'OVERLEAF_ALLOW_PUBLIC_REGISTRATION', value: domains.join(',') }];
    }
    return [];
  }

  /**
   * 解析高级透传文本：每行 `KEY=VALUE`，`#` 开头与空行跳过。
   *
   * 用第一个 `=` 分割而不是 split('=')：值里常带 `=`（base64、查询串），
   * 用 split 会把值截断。
   */
  static parseAdvancedEnv(text: string): EnvPair[] {
    const result: EnvPair[] = [];
    if (!has(text)) return result;
    for (const raw of text.split('\n')) {
      const line: string = raw.trim();
      if (line.length === 0 || line.startsWith('#')) continue;
      const eq: number = line.indexOf('=');
      if (eq <= 0) continue;
      const key: string = line.substring(0, eq).trim();
      const value: string = line.substring(eq + 1).trim();
      if (key.length === 0) continue;
      result.push({ key: key, value: value });
    }
    return result;
  }

  /**
   * 稳定指纹：按 key 排序后拼接 `key=value`，UTF-8 SHA-256 前 16 位小写 hex。
   *
   * 为什么不用「整段 env 文本的哈希」：文本顺序会随构建顺序变化，
   * 而配置没变时不该触发重建。排序是为了让指纹只反映内容。
   */
  static fingerprint(env: EnvPair[]): string {
    const sorted: EnvPair[] = env.slice();
    sorted.sort((a: EnvPair, b: EnvPair): number => {
      if (a.key < b.key) return -1;
      if (a.key > b.key) return 1;
      return 0;
    });
    const lines: string[] = [];
    for (const pair of sorted) lines.push(`${pair.key}=${pair.value}`);
    const digest: string = ShareChannel.sha256Bytes(stringToUtf8(lines.join('\n')));
    return digest.substring(0, 16);
  }

  /**
   * 指纹覆盖的**完整**输入（功能变量 + 注册策略 + 语言 + 端口 + 局域网开关）。
   *
   * 语言、端口与局域网开关也算进去，因为它们决定 nginx conf.d 的内容：改了不
   * 算指纹的话，「下次启动自动重建」就不会发生——用户会看到「设置里勾了日语但
   * 页脚没有」或「关了局域网访问但局域网还能连」（US13 / spec 边缘场景：配置
   * 漂移）。开关变化 → 指纹变化 → restart-changed(web, nginx) → Agent 重渲染
   * nginx 配置并重启，监听地址即时切换。
   */
  static profileFingerprint(env: EnvPair[], enabledLanguages: string[], sitePort: number,
    lanOpen: boolean): string {
    const withRouting: EnvPair[] = env.slice();
    withRouting.push({ key: 'AYAKALEAF_ENABLED_LANGUAGES', value: enabledLanguages.join(',') });
    withRouting.push({ key: 'AYAKALEAF_SITE_PORT', value: String(sitePort) });
    withRouting.push({ key: 'AYAKALEAF_LAN_OPEN', value: lanOpen ? '1' : '0' });
    return FeatureEnvironment.fingerprint(withRouting);
  }

  /** `KEY=VALUE` 每行一条，供写文件用（末尾带换行）。 */
  static toEnvFile(env: EnvPair[]): string {
    const lines: string[] = [];
    for (const pair of env) lines.push(`${pair.key}=${pair.value}`);
    return lines.length > 0 ? `${lines.join('\n')}\n` : '';
  }
}
