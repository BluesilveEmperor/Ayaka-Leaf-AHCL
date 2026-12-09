/**
 * AgentModels.ets — Ayakaleaf 主机侧（AMCL）与 VM 内 Host Agent 之间的数据契约。
 *
 * 为什么把契约单独成文件：融合开发引擎不支持 docker/systemctl，VM 内的自研
 * Host Agent 是唯一编排面，AMCL 只能通过 HTTP（NAT 网络）与 endpoint.json
 * （共享文件夹）两个通道与它对话。契约一旦漂移，应用与 Agent 会静默错配——
 * 所以字段名、状态枚举、错误码集中在这里，agent.js 与 ArkTS 两侧逐字对齐。
 *
 * 事实来源：spec/ayakaleaf-hosting/plan.md § Data Model / Agent HTTP API 契约。
 */

/** Agent 回报的单进程状态。 */
export interface AgentProcessInfo {
  name: string;
  /** running | stopped | starting | failed | disabled */
  status: string;
  pid: number;
  /** 秒；0 表示未运行。 */
  uptime: number;
  /**
   * CPU 占用百分比（单核满载 = 100，多核可超 100）。相邻心跳差分采样（US-L）；
   * 旧版 Agent 无此字段，消费方按 0 处理。仅运行态有意义。
   */
  cpuPct?: number;
  /** 常驻内存（RSS，MB，一位小数）。旧版 Agent 无此字段，消费方按 0 处理。 */
  memMb?: number;
}

/**
 * endpoint.json —— Agent 每 5s 重写的端点描述，AMCL 每 10s 轮询。
 *
 * 存在理由：融合引擎的虚机 IP 是 NAT 动态分配的，AMCL 无法预先知道地址；
 * 共享文件夹是唯一稳定通道，Agent 把「我现在在哪」写进这个文件，应用据此
 * 发现端点。heartbeatTs 超过 30s 未更新即判定引擎离线。
 */
export interface EndpointDescription {
  /** VM 在 NAT 网络中的地址（Agent 自测得到）。 */
  ip: string;
  agentPort: number;
  /**
   * agentToken 的指纹（非 token 本身）。应用用它与本地保存的 token 指纹比对，
   * 防止共享文件夹里的旧 endpoint.json 把应用引到另一个 Agent 实例上。
   */
  tokenFingerprint: string;
  stackVersion: string;
  /** 已安装 stack 的变体（full/cn/hs，US-J）；旧版 Agent 无此字段。 */
  stackVariant?: string;
  /** 与 AyakaleafStatus 的线上取值一致：stopped/starting/running/stopping/error。 */
  state: string;
  processes: AgentProcessInfo[];
  /** 毫秒时间戳；Agent 每个心跳周期刷新。 */
  heartbeatTs: number;
}

/** Agent 统一错误体：message 可直接展示给用户，**绝不含凭据**。 */
export interface AgentErrorBody {
  code: string;
  message: string;
}

/**
 * Agent API 错误。区分「不可达」与「业务失败」：前者往往意味着引擎未启动或
 * NAT 地址变了（应触发重新发现），后者是请求本身的问题（直接展示 message）。
 */
export class AgentApiError extends Error {
  readonly code: string;
  readonly httpStatus: number;
  /** true 表示连接层面失败（DNS/连接拒绝/超时），不是 Agent 返回的业务错误。 */
  readonly unreachable: boolean;

  constructor(code: string, message: string, httpStatus: number = 0, unreachable: boolean = false) {
    super(message);
    this.name = 'AgentApiError';
    this.code = code;
    this.httpStatus = httpStatus;
    this.unreachable = unreachable;
  }
}

/** 长耗时任务（install/upgrade/backup）的受理结果；随后按 taskId 轮询进度。 */
export interface AgentTaskHandle {
  taskId: string;
  /** accepted | running | done | failed */
  state: string;
}

/** 长耗时任务进度。progress 为 0~100，phase 是可直接展示的阶段文案。 */
export interface AgentTaskProgress {
  taskId: string;
  state: string;
  progress: number;
  phase: string;
  /** 失败时的可展示原因；成功时为空串。 */
  error: string;
  /**
   * 命令输出/日志尾部（US-D 起提供）：tlmgr 逐行输出、安装脚本进度等。
   * 旧版 Agent 无此字段，消费方按空串处理。
   */
  logTail?: string;
  /** 结构化结果（US-D 起提供，目前仅 tlmgr 任务设置）；旧版 Agent 无此字段。 */
  result?: AgentTaskResult;
}

/** tlmgr 任务的结构化结果：search/install/remove 共用。 */
export interface AgentTaskResult {
  /** 宏包名。 */
  pkg: string;
  /** search | install | remove。 */
  action: string;
  /** 操作/查询后的安装态；null 或缺省表示未知（本地库未命中、操作未完成等）。 */
  installed?: boolean;
}

/**
 * 服务端账号视图（US-H / plan D25）。
 *
 * 事实来源是 Agent 的 `GET /admin/users`（mongosh 全量查询映射），App 侧只读展示
 * 与发起操作；「删除账号」不在视图里——删号走 US6 的账号中心联动，两个入口
 * 刻意分开：删号有本地凭据清理副作用，停用没有。
 */
export interface ServerAccountView {
  /** 登录邮箱（新 schema 取 emails[0].email，旧 schema 顶层 email 兜底）。 */
  email: string;
  /** admin | user（由 isAdmin 派生，仅供展示，不作为权限判断依据）。 */
  role: string;
  isAdmin: boolean;
  /** 协作标记：CollabLite 队友账号为 true；旧数据/非协作账号为 false。 */
  collabMark: boolean;
  /** first_name + last_name 拼接；未设置时为空串。 */
  displayName: string;
  /** ACTIVE | SUSPENDED。 */
  status: string;
}

/** POST /admin/users 的结果。matchedCount 恒为 1（0 的话 Agent 回 404 而不是 200）。 */
export interface ServerUserActionResult {
  matchedCount: number;
  /** 仅 resetPassword 返回：新明文口令只出现这一次，调用方负责展示与转交。 */
  newPassword?: string;
}

/** GET /status 的响应；比 endpoint.json 多出可即时查询的运行细节。 */
export interface AgentStatus {
  stackVersion: string;
  /** 已安装 stack 的变体（full/cn/hs，US-J）；旧版 Agent 无此字段。 */
  stackVariant?: string;
  state: string;
  processes: AgentProcessInfo[];
  /** 已安装 stack 的 manifest 指纹（用于漂移检测）。 */
  installFingerprint: string;
  heartbeatTs: number;
}

/** GET /logs 的响应。 */
export interface AgentLogChunk {
  name: string;
  /** 日志尾部文本；服务未运行时为空串而非报错。 */
  text: string;
}

/**
 * GET /mcp/config 的响应（US-G / plan D24）。
 *
 * MCP 端点在 VM Agent 内（默认 :8090，随栈启停），Bearer 令牌 = agentToken 的
 * 独立派生值。token 经 Agent 管理通道（8317，Bearer 部署令牌）下发到设置页，
 * 仅用于拼「复制给 AI 客户端」的配置文案——它不落明文磁盘（派生值每次现算）。
 */
export interface McpConfigView {
  /** MCP 端点端口（当前固定 8090）。 */
  port: number;
  /** MCP Bearer 令牌（agentToken 派生；重置令牌/重新部署都会变化）。 */
  token: string;
  /** 设置页选择的默认项目 ID；未设置为空串（AI 工具未指定 projectId 时用最新项目）。 */
  defaultProjectId: string;
  /** MCP 端点是否随栈在线（栈运行中才对外监听）。 */
  enabled: boolean;
}

/** GET /mcp/projects 的条目：设置页「默认项目」选择的数据源。 */
export interface McpProjectView {
  /** 项目 ID（24 位十六进制）。 */
  id: string;
  name: string;
}

/** 引导件清单：install.sh 在 VM 内据此校验 AMCL 写入的文件未被截断。 */
export interface BootstrapManifestEntry {
  /** 相对 bootstrap/ 的文件名。 */
  name: string;
  sha256: string;
  size: number;
}

export interface BootstrapManifest {
  /** 清单自身的 schema 版本。 */
  schemaVersion: number;
  /** 生成清单的 AMCL 版本，便于排障。 */
  amclVersion: string;
  files: BootstrapManifestEntry[];
}

/**
 * 一条下发给 Agent 的环境变量。
 *
 * 与 `service/FeatureEnvironment.EnvPair` 结构相同但独立声明：agent 层不该
 * 反向依赖 service 层（会形成环），而两层的字段名一旦绑死，将来改一处就得
 * 同时改另一处。
 */
export interface AgentEnvPair {
  key: string;
  value: string;
}

/** 共享文件夹里的一个条目（backups/、incoming/ 列举用）。 */
export interface ShareFileEntry {
  name: string;
  /** 字节数；取不到时为 0。 */
  size: number;
  /** 修改时间毫秒戳；取不到时为 0。 */
  mtimeMs: number;
}

/** 共享文件夹读写探测结果。 */
export interface ShareProbeResult {
  ok: boolean;
  /** 解析出的共享目录绝对路径；不可用时为空串。 */
  root: string;
  /** 失败原因（可直接展示）；成功时为空串。 */
  reason: string;
}

/** 项目文件树的单个节点（US-F 同步引擎做 docId / fileId 反查用）。 */
export interface SyncTreeNode {
  /** 项目内相对路径（POSIX 分隔符，如 `chapters/intro.tex`）。 */
  path: string;
  /** doc = 文本文档实体；file = filestore 二进制文件。 */
  kind: string;
  /** 实体 id（mongo _id）。 */
  id: string;
}

/** POST /sync/tree 的响应：项目文件树 + 根目录 id（新文件上传的 folder_id）。 */
export interface SyncTreeView {
  projectId: string;
  name: string;
  /** 项目根目录 id；上传新文件时作为 folder_id 传给 web 端。 */
  rootFolderId: string;
  files: SyncTreeNode[];
}

// ---- 远程协作（US15 / T068；字段与 agent.js collabSnapshot 逐字对齐） ----

/** 协作网络成员（GET /collab/status 的 members 条目）。 */
export interface CollabMemberView {
  /** 成员主机名（发现协议载体：ayaka-host-… / ayaka-guest-…）。 */
  hostname: string;
  /** 虚拟 IPv4 地址。 */
  ipv4: string;
  /** 是否与本成员 P2P 直连（否则经公共节点中继）。 */
  isDirect: boolean;
  /** 往返延迟毫秒；未测量为 -1。 */
  latencyMs: number;
  /** 使用的传输协议（udp / tcp / quic 等）。 */
  tunnel: string;
}

/** 一条访客侧端口转发：本机 localPort → 房主 remotePort。 */
export interface CollabForwardView {
  localPort: number;
  remotePort: number;
}

/**
 * 协作会话快照：GET /collab/status 的响应体。
 *
 * role/stage 是小写字符串枚举（role: none|host|guest；stage: idle|working|ready|failed），
 * 刻意不做成 ArkTS enum——Agent 与 ArkTS 两侧同一份字符串经 requestJson 反序列化直用，
 * UI 按 role/stage 组合分支展示。
 */
export interface CollabStatusView {
  role: string;
  stage: string;
  /** 步骤进度或失败原因（可直接展示）。 */
  statusText: string;
  /** 规范形式邀请码（A/XXXX-XXXX-XXXX-XXXX）；未参与为空串。 */
  inviteCode: string;
  /** 访客显示名（加入时传入，仅展示用）。 */
  displayName: string;
  /** 访客侧已建立的端口转发；房主为空数组。 */
  forwards: CollabForwardView[];
  /** 网络中的其他成员（不含本机）。 */
  members: CollabMemberView[];
  /** 已连接的公共节点数；未知为 -1。 */
  connectedNodes: number;
}
