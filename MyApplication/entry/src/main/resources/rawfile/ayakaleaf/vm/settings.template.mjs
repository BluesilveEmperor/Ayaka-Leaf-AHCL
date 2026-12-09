/**
 * settings.template.mjs — 服务栈配置模板（由 agent.js 渲染为 /opt/ayakaleaf/etc/settings.mjs）。
 *
 * 为什么需要这一层：ayakaleaf-pro 的 server-ce 用**环境变量**驱动
 * settings.defaults.cjs，而我们的部署没有 Docker，环境变量由 agent.js 生成的
 * etc/overleaf.env 提供。本模板负责那些「环境变量表达不了」的部分：
 * 数组/嵌套结构、按服务差异化、以及需要按安装路径计算的字段。
 *
 * 渲染方式：agent.js 把本文件原样复制到 etc/settings.mjs，运行期由 Node 直接
 * `import`（服务栈是 ESM，settings 不需要编译）。因此：
 *   - 只能用 ESM 语法（不能用 require）；
 *   - 只能依赖 Node 内置模块（虚机里没有 node_modules 可借）；
 *   - 所有路径必须从 process.env 推导，不能硬编码 /opt/ayakaleaf
 *     （用户可能改 --root，硬编码会让升级后配置指向旧目录）。
 */
import path from 'node:path';

const ROOT = process.env.AYAKALEAF_ROOT || '/opt/ayakaleaf';
const DATA = process.env.OVERLEAF_DATA_DIR || path.join(ROOT, 'data');

/** 布尔环境变量解析：只有明确的 "true"/"1" 才算开，避免 "false" 被当成真值。 */
const flag = (name, fallback = false) => {
  const raw = process.env[name];
  if (raw === undefined) return fallback;
  return raw === 'true' || raw === '1';
};

/** 逗号分隔列表 → 数组；空串返回空数组（不是 ['']）。 */
const list = (name) => {
  const raw = process.env[name];
  if (!raw) return [];
  return raw.split(',').map((item) => item.trim()).filter((item) => item.length > 0);
};

export default {
  // ---- 数据落点：全部在 data/ 下，升级只换 runtime/services ----
  path: {
    // Overleaf 把上传的文档、编译产物放在 filestore/compiles
    uploads: path.join(DATA, 'overleaf'),
    compiles: process.env.COMPILES_DIR || path.join(DATA, 'compiles'),
  },

  // ---- 数据库 ----
  mongo: {
    // 副本集名必须与 agent.js 的 ensureReplicaSet 一致，否则事务不可用
    url: process.env.OVERLEAF_MONGO_URL || 'mongodb://127.0.0.1:27017/sharelatex?replicaSet=overleaf',
    // 事务依赖副本集；这里显式声明，避免被下游误判为单机模式
    options: { replicaSet: 'overleaf' },
  },
  redis: {
    host: process.env.REDIS_HOST || '127.0.0.1',
    port: Number.parseInt(process.env.REDIS_PORT || '6379', 10),
  },

  // ---- 监听：只绑 loopback，对外统一走 nginx:__AYAKALEAF_SITE_PORT__ ----
  internal: {
    web: { listenAddress: process.env.LISTEN_ADDRESS || '127.0.0.1', port: 4000 },
    realTime: { port: 3026 },
    documentUpdater: { port: 3003 },
    filestore: { port: 3009 },
    docstore: { port: 3016 },
    clsi: { port: 3013 },
  },

  // ---- LaTeX 编译：无 docker 环境必须走本地命令 ----
  clsi: {
    // 融合引擎不支持 docker，走 LocalCommandRunner（直接 call latexmk）
    dockerRunner: false,
    sandboxedCompiles: false,
    // 编译并发：虚机 CPU 有限，默认 2 路；过高会让单次编译超时
    compileConcurrency: Number.parseInt(process.env.CLSI_CONCURRENCY || '2', 10),
    // latexmk 由系统 TeX Live 提供（install.sh 通过 dnf 安装）
    latexmkCommandPrefix: '',
  },

  // ---- 邮件：本地部署默认关闭确认邮件 ----
  // 不关的话，注册后必须点邮件里的链接才能登录，而虚机没有 SMTP，
  // 用户会卡在「注册成功但登不进去」——这是自托管最常见的第一个坑。
  email: {
    confirmationDisabled: flag('EMAIL_CONFIRMATION_DISABLED', true),
    fromAddress: process.env.OVERLEAF_EMAIL_FROM || 'noreply@ayaka.local',
  },

  // ---- 注册策略 ----
  // open / domain_list / closed，由 AMCL 设置页写入 pro-features.env
  security: {
    registrationMode: process.env.OVERLEAF_REGISTRATION_MODE || 'closed',
    allowedDomains: list('OVERLEAF_REGISTRATION_DOMAINS'),
    // 本地部署默认关闭第三方登录（没有配置 IdP 时开着只会报错）
    ldap: { enabled: flag('OVERLEAF_LDAP_ENABLED', false) },
    saml: { enabled: flag('OVERLEAF_SAML_ENABLED', false) },
  },

  // ---- 品牌化 ----
  branding: {
    siteName: process.env.OVERLEAF_SITE_NAME || 'Ayakaleaf',
    // sub_filter 由 nginx 层执行，这里只提供文案来源
    hideFooter: flag('OVERLEAF_HIDE_FOOTER', false),
  },

  // ---- Pro 功能开关 ----
  // 默认全关：这些能力要么需要外部凭据（AI/同步），要么会改变服务行为，
  // 静默开启会让用户在不知情的情况下产生外发请求。
  features: {
    gitBridge: flag('OVERLEAF_GIT_BRIDGE_ENABLED', false),
    ai: flag('OVERLEAF_AI_ENABLED', false),
    templateGallery: flag('OVERLEAF_TEMPLATE_GALLERY_ENABLED', false),
    integrationsSync: flag('OVERLEAF_INTEGRATIONS_SYNC_ENABLED', false),
    zotero: flag('OVERLEAF_ZOTERO_ENABLED', false),
    mendeley: flag('OVERLEAF_MENDELEY_ENABLED', false),
    recaptcha: flag('OVERLEAF_RECAPTCHA_ENABLED', false),
    hibp: flag('OVERLEAF_HIBP_ENABLED', false),
  },

  // ---- 多语言 ----
  // en 固定主端口；其余语言由 nginx conf.d 按 sitePort+偏移 分配
  languages: {
    enabled: list('OVERLEAF_ENABLED_LANGUAGES').length > 0
      ? list('OVERLEAF_ENABLED_LANGUAGES')
      : ['en', 'zh-CN'],
  },
};
