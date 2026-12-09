/**
 * Constants.ets — 全局常量定义
 *
 * 统一管理颜色、字体大小、间距、运行时版本策略等常量，避免硬编码。
 */

// ===== 运行时策略 =====
// 默认游戏路由的本地保守阈值；可安装版本全集由运行时目录数据生成。
export const SUPPORTED_JDK_VERSION = '17'
/** 数字槽位与 native writer/use 锁保持同一规则；偏好读取不能因为离线目录不含它就丢失。 */
export function isJdkSlotVersion(value: string): boolean {
  return typeof value === 'string' && new RegExp('^[1-9][0-9]{0,2}$').test(value) && Number(value) >= 8;
}

// JDK 选择的特殊哨兵值：
//   - 全局设置 / 单版本覆盖里，'auto' = 按运行时目录自动路由。
//   - 单版本覆盖里，'' = 跟随全局设置；具体版本号（'8'/'17'/'21'/'25'）= 硬覆盖（即便
//     与推荐不匹配也照用，供调试"错误 JDK 也能启动"）。
export const JDK_AUTO = 'auto'

// ===== 应用信息 =====
export const APP_NAME = 'AHCL'
// 关于页与设置页共用的展示版本；发布准备时与 AppScope.versionName 同步。
export const APP_VERSION = '2.0.0'
export const APP_FULL_NAME = 'AyakaOverleaf'

// 品牌免责声明（知识产权合规）：同时满足
//   · 华为审核指南 9.5 / 1.15 的"消除混淆、不暗示与他人存在特定联系"；
//   · Overleaf / Digital Science 商标的非官方、无关联标注。
// 在首次启动隐私弹窗、关于页均显著展示；商店应用介绍也应引用同一口径。
export const BRAND_DISCLAIMER =
  'AHCL（AyakaOverleaf）是第三方开源客户端，用于连接你自己部署或获授权使用的 Overleaf 兼容（Ayakaleaf）LaTeX 服务。' +
  '本应用与 Overleaf（Digital Science）及各服务运营方均无关联，未获其授权或认可，相关名称及商标归各自权利人所有。' +
  '应用不分发 Overleaf 服务端本体；你的文档与服务数据由所连接的服务自行存储与管理。'

// ===== AMCL-web（赞助 / 反馈站点，见 AMCL-web/API.md）=====
// 已上 HTTPS 域名（nginx 反代 → Node:7438，Let's Encrypt 证书）。
// 赞助页与反馈页已随品牌切换下线（SponsorPage/FeedbackPage 暂留空占位），
// 此域名目前仅剩文档中心在用。
export const AMCL_WEB_BASE = 'https://amcl.lovedhy.cn'

// ===== 文档中心（AMCL-web /docs，内嵌 WebView 打开） =====
// ?embed=1 隐藏站点导航/页脚，只显示文档正文（供 App 内嵌）；fallback 为可读的浏览器版。
export const DOCS_NO_JIT_URL = AMCL_WEB_BASE + '/docs/no-jit?embed=1'
export const DOCS_NO_JIT_FALLBACK_URL = AMCL_WEB_BASE + '/docs/no-jit'

// 隐私政策（托管于新仓库 GitHub Pages；开屏隐私弹窗「查看完整政策」用）。
export const PRIVACY_POLICY_URL = 'https://bluesilveemperor.github.io/Ayaka-Leaf-AHCL/privacy-policy'

// ===== 检查更新（GitHub 权威源：github.com/BluesilveEmperor/Ayaka-Leaf-AHCL）=====
// 2.0 起独立版本线：AHCL 客户端只读 ahcl/ 前缀下的 feed（ahcl/update.json 及发布时的
// ahcl/updates/v2/**）；仓库根的 update.json/updates/ 属于冻结的 AMCL 1.x 旧版本线，
// 旧线不向新版推送、新版不向旧线回推（D29）。
// 比较口径：设备已装 versionCode（bundleManager）对比线上清单的 versionCode。
//
// 网络可达性：国内直连 raw.githubusercontent.com 经常被 DNS 污染/阻断，发布者静态源
// 走 GitHub Pages 双入口，fetchText 依次 fallback。
export const APP_REPO_URL = 'https://github.com/BluesilveEmperor/Ayaka-Leaf-AHCL'

// 稳定通道的末级兼容清单（新版本线入口；schema 见 UpdateChecker.UpdateManifest）。
const UPDATE_MANIFEST_RAW = 'https://raw.githubusercontent.com/BluesilveEmperor/Ayaka-Leaf-AHCL/main/ahcl/update.json'
export const UPDATE_MANIFEST_URLS: string[] = [
  UPDATE_MANIFEST_RAW,
  'https://bluesilveemperor.github.io/Ayaka-Leaf-AHCL/ahcl/update.json',
]

// ===== 更新日志（AHCL 新版本线全量历史，App 内「更新日志」页数据源）=====
// 新线 changelog 与 ahcl/ feed 同仓发布（ahcl/changelog.json），随包 rawfile 快照同内容。
// AMCL 1.x 旧线的历史日志冻结在仓库根 changelog.json，不再进入新客户端的取数链。
//
// 取源顺序（ChangelogService 依此数组顺序 fallback）：
//   1) 三个 GitHub 代理镜像（国内直连波动兜底，快的在前）；
//   2) raw.githubusercontent 权威源；
//   3) GitHub Pages。
const CHANGELOG_JSON_RAW = 'https://raw.githubusercontent.com/BluesilveEmperor/Ayaka-Leaf-AHCL/main/ahcl/changelog.json'
export const CHANGELOG_JSON_URLS: string[] = [
  'https://ghfast.top/' + CHANGELOG_JSON_RAW,
  'https://gh-proxy.com/' + CHANGELOG_JSON_RAW,
  'https://mirror.ghproxy.com/' + CHANGELOG_JSON_RAW,
  CHANGELOG_JSON_RAW,
  'https://bluesilveemperor.github.io/Ayaka-Leaf-AHCL/ahcl/changelog.json',
]
/** 随包快照的 rawfile 名（与 ahcl/changelog.json 同内容）。 */
export const CHANGELOG_RAWFILE = 'changelog.json'
/** 浏览器版更新日志兜底（新线暂无独立站点，指向 GitHub 发行列表）。 */
export const CHANGELOG_PAGE_URL = APP_REPO_URL + '/releases'

// ===== 日志 =====
// 主 domain（向后兼容：未指定 domain 的旧调用仍走这个）
// 0xA000~0xAFFF 段是 OHOS 应用约定可用的 domain 范围
export const LOG_DOMAIN = 0xA000

// 子系统 domain — DevEco Hilog 面板可按 `--domain 0xA002` 一键过滤
// 2026-05-10（LOG-P1-2）：账户/下载/启动/modloader/UI/native 五分类
export const LOG_DOMAIN_DOWNLOAD  = 0xA001
export const LOG_DOMAIN_ACCOUNT   = 0xA002
export const LOG_DOMAIN_LAUNCH    = 0xA003
export const LOG_DOMAIN_MODLOADER = 0xA004
export const LOG_DOMAIN_UI        = 0xA005
export const LOG_DOMAIN_NATIVE    = 0xA006
// Ayakaleaf 本地托管（融合引擎内服务栈编排/探活/账号联动）
export const LOG_DOMAIN_AYAKALEAF = 0xA007

// Tab 颜色
export const COLOR_TAB_ACTIVE_DEFAULT = '#007DFF'
export const COLOR_TAB_INACTIVE = '#E0E0E0'
export const COLOR_TEXT_DARK = '#333333'
export const COLOR_TEXT_LIGHT = '#FFFFFF'
export const COLOR_TEXT_SECONDARY = '#888888'
export const COLOR_TEXT_HINT = '#AAAAAA'

// 状态颜色
export const COLOR_SUCCESS = '#4CAF50'
export const COLOR_WARNING = '#FF9800'
export const COLOR_ERROR = '#F44336'
export const COLOR_DISABLED = '#999999'

// 背景
export const COLOR_BG_PANEL = '#F5F5F5'
export const COLOR_BG_LOG = '#607D8B'

// 字体
export const FONT_SIZE_TITLE = 24
export const FONT_SIZE_BODY = 13
export const FONT_SIZE_SMALL = 12
export const FONT_SIZE_TINY = 11
export const FONT_SIZE_MICRO = 10

// ===== Ayakaleaf 本地托管（融合开发引擎内运行 ayakaleaf-pro 服务栈）=====
// 事实来源：spec/ayakaleaf-hosting/plan.md（D1 运行底座 / D2 共享文件夹通道 / D5 Host Agent）。
// 本组是本特性所有路径/端口/时序的唯一来源，feature_ayakaleaf、entry 页面与
// rawfile 引导件（install.sh/agent.js）之间的取值必须与此一致；改值等于改协议。
//
// 架构前提（不可省略）：融合开发引擎是鸿蒙电脑上的 openEuler Linux 轻量虚机，
// **不支持 docker 与 systemctl**，因此没有容器编排可用——VM 内的自研 Host Agent
// 是唯一编排面；应用沙箱又无法执行宿主命令（`loh`），所以 AMCL ↔ VM 之间
// 只有两条通道：共享文件夹（文件）+ NAT 网络（HTTP）。

// —— 共享文件夹：AMCL 侧——
// 外部公共目录里的应用文件夹名是**包名**（bundleName com.overleaf.ahcl.huawei.com，机器契约）。
// 早期自定义名 'AMCL' 已被一次性迁移掉，不可回退使用。
export const AYAKALEAF_EXTERNAL_APP_FOLDER = 'com.overleaf.ahcl.huawei.com'
/** 共享文件夹目录名（位于外部应用目录下）。用户需在引擎里把它设为共享。 */
export const AYAKALEAF_SHARE_DIR_NAME = 'ayakaleaf-share'
/** 引导件落地目录：AMCL 写入 install.sh/agent.js 等，用户在引擎内执行。 */
export const AYAKALEAF_SHARE_BOOTSTRAP_DIR = 'bootstrap'
/** 离线 stack 投放目录：用户把 ayakaleaf-stack.7z 放这里，Agent 从 offline 渠道安装。 */
export const AYAKALEAF_SHARE_INCOMING_DIR = 'incoming'
/** 备份导出目录：Agent 把 tar 归档写到这里，AMCL 可列举/导出。 */
export const AYAKALEAF_SHARE_BACKUPS_DIR = 'backups'
/** 心跳/端点描述文件（Agent 每 5s 重写，AMCL 10s 轮询）。 */
export const AYAKALEAF_ENDPOINT_FILE = 'endpoint.json'
/** 引导件完整性清单（AMCL 写、install.sh 校验，逐文件 SHA256）。 */
export const AYAKALEAF_BOOTSTRAP_MANIFEST = 'bootstrap-manifest.json'

// —— 共享文件夹：VM 侧——
/** 融合开发引擎把宿主共享目录固定挂载在此（引擎行为，不可配）。 */
export const AYAKALEAF_VM_SHARE_MOUNT = '/mnt/linux_share'
/** VM 内 stack 安装根。runtime/services 可被升级替换，data 全程不动。 */
export const AYAKALEAF_VM_ROOT = '/opt/ayakaleaf'
export const AYAKALEAF_VM_RUNTIME_DIR = '/opt/ayakaleaf/runtime'
export const AYAKALEAF_VM_SERVICES_DIR = '/opt/ayakaleaf/services'
export const AYAKALEAF_VM_DATA_DIR = '/opt/ayakaleaf/data'

// —— 端口——
// nginx 聚合 8080 是**唯一对外入口**：web 与 real-time 必须同源（Overleaf 前端
// 对 /socket.io 的同源假设），因此 4000/3026 等只绑 loopback，绝不直暴。
export const AYAKALEAF_AGENT_PORT = 8317
export const AYAKALEAF_SITE_PORT = 8080
/** mongo/redis 只绑 127.0.0.1，不对外。 */
export const AYAKALEAF_MONGO_PORT = 27017
export const AYAKALEAF_REDIS_PORT = 6379

// —— 时序（毫秒）——
/** Agent 重写 endpoint.json 的周期。 */
export const AYAKALEAF_AGENT_HEARTBEAT_MS = 5000
/** AMCL 轮询 endpoint.json 的周期。 */
export const AYAKALEAF_ENDPOINT_POLL_MS = 10000
/** 心跳超过此时长未更新 → 判定引擎离线（EngineOffline）。取轮询周期的 3 倍。 */
export const AYAKALEAF_HEARTBEAT_TIMEOUT_MS = 30000
/** 启停后本地探活复验的轮询间隔。 */
export const AYAKALEAF_PROBE_INTERVAL_MS = 2000
/** 探活总超时；超时转 Error（不无限等）。 */
export const AYAKALEAF_PROBE_TIMEOUT_MS = 180000
/** 普通 Agent API 请求超时。 */
export const AYAKALEAF_AGENT_TIMEOUT_MS = 15000
/** 长耗时 Agent 任务（install/upgrade/backup）总超时；期间轮询 taskId。 */
export const AYAKALEAF_AGENT_LONG_TASK_TIMEOUT_MS = 1800000

// —— AMCL 沙箱内设置——
// 普通项走 settings.json；机密（agentToken/凭据/inviteTokenSecret）只入 Asset Store，
// settings.json 里仅存引用键——这是 SecretBox 的契约。
export const AYAKALEAF_SETTINGS_DIR = 'ayakaleaf'
export const AYAKALEAF_SETTINGS_FILE = 'settings.json'
/** 设置 schema 版本；结构性变更时递增并做迁移。v2：新增 network.lanOpen（US13 / T066）。 */
export const AYAKALEAF_SETTINGS_SCHEMA_VERSION = 2

// —— 工作台 / 账号——
/** Overleaf 会话 Cookie 名（会话失效检测与重登都依赖它）。 */
export const AYAKALEAF_SESSION_COOKIE = 'overleaf.sid'
/** 默认启用语言：en 固定主端口，其余依次 +1。 */
export const AYAKALEAF_DEFAULT_LANGUAGES: string[] = ['en', 'zh-CN']
/** 服务端本地账号邮箱后缀（用户名.目录标识8位hex@ayaka.local）。 */
export const AYAKALEAF_ACCOUNT_EMAIL_SUFFIX = '@ayaka.local'
/** 本地用户名校验规则（与 Overleaf 邮箱本地部分兼容）。 */
export const AYAKALEAF_USERNAME_PATTERN = '^[A-Za-z0-9_]{3,16}$'
/**
 * 本地用户与凭据引用文件（与 settings.json 同目录）。
 *
 * 与 settings.json 分开的理由：账号是**门禁数据**，损坏时只该丢账号、不该连带
 * 丢掉用户的部署设置；而且它的写入时机（登录、注册、删号）与设置页完全不同，
 * 混在一个文件里会让每次登录都重写整份设置。
 */
export const AYAKALEAF_LOCAL_USER_FILE = 'localusers.json'
/** 本地用户文件 schema 版本；结构性变更时递增并做迁移。 */
export const AYAKALEAF_LOCAL_USER_SCHEMA_VERSION = 1
/** 密码最小长度。上限不设死，但 UI 也应提示过长没有安全收益。 */
export const AYAKALEAF_PASSWORD_MIN_LENGTH = 8

// —— 本地文件夹双向同步（US-F）——
/**
 * 同步索引目录（filesDir 下相对路径）。
 *
 * 每条绑定一个索引文件 `{projectId}.json`：记录上次同步成功时每个文件的
 * path/mtimeMs/size/sha256 快照。与 settings.json 分开是因为它是**高频重写**
 * 的缓存型数据（每次同步成功都要落盘），混进 settings.json 会让任何一次
 * 同步都重写整份用户设置——放大损坏面且毫无收益。
 */
export const AYAKALEAF_SYNC_INDEX_DIR = 'ayakaleaf/sync'
/** 同步索引文件 schema 版本；结构性变更时递增并做迁移。 */
export const AYAKALEAF_SYNC_INDEX_SCHEMA_VERSION = 1
/** 本地变更轮询防抖窗口（毫秒）：窗口内多次改动合并为一次推送。 */
export const AYAKALEAF_SYNC_LOCAL_POLL_MS = 2000
/** 远端（工作台侧）变更轮询周期（毫秒）。 */
export const AYAKALEAF_SYNC_REMOTE_POLL_MS = 30000
/** 页面不可见（后台）时的降频轮询周期（毫秒）。 */
export const AYAKALEAF_SYNC_IDLE_POLL_MS = 120000
