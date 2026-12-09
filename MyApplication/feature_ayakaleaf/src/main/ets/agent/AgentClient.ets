/**
 * AgentClient.ets — VM 内 Host Agent 的 HTTP 客户端（应用侧唯一出口）。
 *
 * 为什么所有 VM 交互都必须走这里：融合引擎不支持 docker/systemctl，Agent 是
 * 唯一编排面；而 Agent 只暴露一个 Bearer 鉴权的 HTTP API。把「URL 拼装、
 * 鉴权头、超时、错误分类、长任务轮询」收敛在一处，才能保证：
 *   - 地址永远取自 EndpointDiscovery 的**当前**端点（NAT IP 会变，不能缓存）；
 *   - token 永远从 SecretBox 现取（不落明文到调用方）；
 *   - 「连不上」与「Agent 说不行」是两类错误，UI 处理方式不同（前者引导检查
 *     引擎，后者展示 message 并允许重试）。
 *
 * 长任务（install/upgrade/backup）不阻塞请求：Agent 立即返回 taskId，客户端
 * 用 waitTask 轮询 /tasks/{id} 并按回调上报进度。这是因为 stack 安装可能
 * 持续数分钟，一个长连接的 HTTP 在 NAT 下极易被中间设备掐断。
 *
 * 契约来源：plan.md § Agent HTTP API 契约。改路径/字段必须同时改 agent.js。
 */
import { http } from '@kit.NetworkKit';
import { AppLogger, LOG_DOMAIN_AYAKALEAF } from 'commons';
import {
  AYAKALEAF_AGENT_TIMEOUT_MS, AYAKALEAF_AGENT_LONG_TASK_TIMEOUT_MS, AYAKALEAF_SITE_PORT
} from 'commons';
import {
  AgentApiError, AgentEnvPair, AgentErrorBody, AgentLogChunk, AgentStatus, SyncTreeNode, SyncTreeView,
  AgentTaskHandle, AgentTaskProgress, CollabStatusView, EndpointDescription, McpConfigView, McpProjectView,
  ServerAccountView, ServerUserActionResult
} from './AgentModels';

const TAG: string = 'AyakaleafAgentClient';

/** 长任务轮询间隔：进度条不需要更细的粒度，1s 一个请求足够。 */
const TASK_POLL_MS: number = 1000;

/** install 的制品来源渠道。 */
export enum StackChannel {
  /** 引擎 NAT 联网，从清单 URL 分片下载。 */
  ONLINE = 'online',
  /** 用户把 stack 包放进共享文件夹 incoming/，从本地导入。 */
  OFFLINE = 'offline',
}

/** 备份范围：单目录或全量。 */
export enum BackupScope {
  ALL = 'all',
  MONGO = 'mongo',
  REDIS = 'redis',
  FILES = 'files',
}

/** POST /tlmgr 的受控动作（与 agent.js 的 TLMGR_ACTIONS 白名单对齐）。 */
export enum TlmgrAction {
  /** 查询宏包（本地 tlpdb 优先，未命中联网重查）。 */
  SEARCH = 'search',
  /** 在线安装（前置联网探测，离线明确报错）。 */
  INSTALL = 'install',
  /** 卸载（本地操作）。 */
  REMOVE = 'remove',
}

/** POST /admin/users 的管理操作（与 agent.js 的 ADMIN_USER_ACTIONS 白名单对齐）。 */
export enum ServerUserAction {
  /** 停用：登录被拒，数据保留。 */
  SUSPEND = 'suspend',
  /** 恢复停用的账号。 */
  RESTORE = 'restore',
  /** 重置密码：新明文口令随响应返回一次。 */
  RESET_PASSWORD = 'resetPassword',
  /** 授予管理员。 */
  GRANT_ADMIN = 'grantAdmin',
  /** 撤销管理员。 */
  REVOKE_ADMIN = 'revokeAdmin',
}

/** Agent /exec 允许的命令白名单（与 agent.js 的 ALLOWED_EXEC 对齐）。 */
export enum AgentExecCommand {
  MONGO_PING = 'mongo-ping',
  MONGO_GRANT_ADMIN = 'mongo-grant-admin',
  NGINX_RELOAD = 'nginx-reload',
  SYMBOL_PATCH = 'symbol-patch',
}

export interface AgentClientOptions {
  /** 返回当前在线端点；离线时返回 null。每次请求都调用，不要缓存结果。 */
  endpointProvider: () => EndpointDescription | null;
  /** 返回本机 agentToken（明文，仅用于组 Authorization 头）。 */
  tokenProvider: () => Promise<string>;
}

export class AgentClient {
  private readonly options_: AgentClientOptions;

  constructor(options: AgentClientOptions) {
    this.options_ = options;
  }

  // ---- 状态与启停 ----

  /** 查询栈状态。这是唯一会返回完整进程表的接口。 */
  async status(): Promise<AgentStatus> {
    const raw: AgentStatus = await this.requestJson<AgentStatus>('GET', '/status');
    return raw;
  }

  /** 依赖序启动（幂等）。Agent 内部完成探活后才返回，因此可能耗时数十秒。 */
  async start(): Promise<void> {
    await this.requestJson<Object>('POST', '/start');
  }

  /** 逆序停止（幂等）。数据目录不动。 */
  async stop(): Promise<void> {
    await this.requestJson<Object>('POST', '/stop');
  }

  /** 读取某服务日志尾部。服务未运行时返回空文本而非错误。 */
  async logs(name: string, tail: number = 200): Promise<AgentLogChunk> {
    const path: string = `/logs?name=${encodeURIComponent(name)}&tail=${tail}`;
    return await this.requestJson<AgentLogChunk>('GET', path);
  }

  // ---- 部署与版本 ----

  /** 安装/续装 stack。返回 taskId，用 waitTask 跟踪进度。 */
  async install(channel: StackChannel): Promise<AgentTaskHandle> {
    const request: InstallRequest = { channel: channel };
    return await this.requestJson<AgentTaskHandle>('POST', '/install', request);
  }

  /** 升级到清单指定版本；data/ 不动，旧 runtime/services 保留为 .prev。 */
  async upgrade(): Promise<AgentTaskHandle> {
    return await this.requestJson<AgentTaskHandle>('POST', '/upgrade');
  }

  /** 回退到 .prev。 */
  async rollback(): Promise<void> {
    await this.requestJson<Object>('POST', '/rollback');
  }

  // ---- 备份 ----

  /** 导出备份到共享文件夹 backups/。 */
  async backup(scope: BackupScope): Promise<AgentTaskHandle> {
    const request: BackupRequest = { scope: scope };
    return await this.requestJson<AgentTaskHandle>('POST', '/backup', request);
  }

  // ---- 宏包面板（US-D） ----

  /**
   * tlmgr 受控执行：三个动作全走长任务协议，返回 taskId 用 waitTask 跟踪。
   *
   * 包名校验在 Agent 侧（白名单正则），这里不做——PackageManager 已做同规则的
   * 前置校验，双份校验只会在两侧正则漂移时制造「一边过一边拒」的诡异现象。
   */
  async tlmgr(action: TlmgrAction, pkg: string): Promise<AgentTaskHandle> {
    const request: TlmgrRequest = { action: action, pkg: pkg };
    return await this.requestJson<AgentTaskHandle>('POST', '/tlmgr', request);
  }

  // ---- 服务端账号管理（US-H） ----

  /**
   * 全量服务端账号。Mongo 未启动/不可达时 Agent 回 503（code=mongo_unavailable，
   * message 含「请先启动服务」指引），未知 JSON 结构按空数组容错由页面处理空态。
   */
  async listServerUsers(): Promise<ServerAccountView[]> {
    return await this.requestJson<ServerAccountView[]>('GET', '/admin/users');
  }

  /**
   * 账号管理操作。未知邮箱 Agent 回 404（code=user_not_found）——调用方据此提示
   * 「账号已被删除」并引导刷新列表，而不是把它当网络错误。
   */
  async serverUserAction(action: ServerUserAction, email: string): Promise<ServerUserActionResult> {
    const request: ServerUserActionRequest = { action: action, email: email };
    return await this.requestJson<ServerUserActionResult>('POST', '/admin/users', request);
  }

  // ---- MCP 配置面（US-G） ----

  /** 读 MCP 端点配置（端口/派生令牌/默认项目/是否随栈在线）。 */
  async getMcpConfig(): Promise<McpConfigView> {
    return await this.requestJson<McpConfigView>('GET', '/mcp/config');
  }

  /** 全部项目（设置页「默认项目」选择的数据源；Mongo 未启动时 Agent 回 503）。 */
  async listMcpProjects(): Promise<McpProjectView[]> {
    return await this.requestJson<McpProjectView[]>('GET', '/mcp/projects');
  }

  /** 设置/清除默认项目。空串表示清除（AI 工具未指定 projectId 时用最新项目）。 */
  async setMcpDefaultProject(projectId: string): Promise<void> {
    const request: McpConfigRequest = { defaultProjectId: projectId };
    await this.requestJson<Object>('POST', '/mcp/config', request);
  }

  /**
   * 重置 MCP 令牌（旧令牌下一次请求即 401）。
   * 返回新令牌——设置页要立刻用它重拼「复制给 AI 客户端」的配置文案。
   */
  async resetMcpToken(): Promise<string> {
    const result: McpResetResult = await this.requestJson<McpResetResult>('POST', '/mcp/reset-token');
    return result.token;
  }

  // ---- 远程协作（US15 / T068）----

  /**
   * 房主：开启协作（长任务，含组件下载）。
   * code 由 InviteCode.create() 生成；Agent 校验后派生网络名/密钥并启动虚拟网络。
   * 任务完成后回读 /collab/status 拿会话快照（任务 result 不承载状态——
   * 长任务 result 字段已被 tlmgr 契约占用，避免共用漂移）。
   */
  async collabHost(code: string, onProgress: ((progress: AgentTaskProgress) => void) | null): Promise<CollabStatusView> {
    const request: CollabHostRequest = { code: code };
    const handle: AgentTaskHandle = await this.requestJson<AgentTaskHandle>('POST', '/collab/host', request);
    const final: AgentTaskProgress = await this.waitTask(handle.taskId, onProgress);
    if (final.state === 'failed') {
      throw new AgentApiError('collab_task_failed',
        final.error.length > 0 ? final.error : '协作开启失败，请稍后重试', 0, false);
    }
    return await this.collabStatus();
  }

  /** 访客：加入协作（长任务，含组件下载与端口转发建立）。 */
  async collabJoin(code: string, displayName: string,
    onProgress: ((progress: AgentTaskProgress) => void) | null): Promise<CollabStatusView> {
    const request: CollabJoinRequest = { code: code, displayName: displayName };
    const handle: AgentTaskHandle = await this.requestJson<AgentTaskHandle>('POST', '/collab/join', request);
    const final: AgentTaskProgress = await this.waitTask(handle.taskId, onProgress);
    if (final.state === 'failed') {
      throw new AgentApiError('collab_task_failed',
        final.error.length > 0 ? final.error : '加入协作失败，请稍后重试', 0, false);
    }
    return await this.collabStatus();
  }

  /** 协作会话快照（3s 轮询用；无会话时 role=none / stage=idle）。 */
  async collabStatus(): Promise<CollabStatusView> {
    return await this.requestJson<CollabStatusView>('GET', '/collab/status');
  }

  /** 停止协作会话（幂等；房主/访客通用）。 */
  async collabStop(): Promise<void> {
    await this.requestJson<Object>('POST', '/collab/stop');
  }

  /** 从备份归档恢复；前置条件是服务已停止（Agent 侧强校验）。 */
  async restore(archive: string): Promise<AgentTaskHandle> {
    const request: RestoreRequest = { archive: archive };
    return await this.requestJson<AgentTaskHandle>('POST', '/restore', request);
  }

  // ---- 文件夹同步（US-F / T102）----

  /**
   * 项目文件树（docId / fileId 反查 + 根目录 id）。
   *
   * 引擎每次推送前调用：修改的文本文档要按路径反查 docId 才能 setDoc。
   * 项目不存在时 Agent 回 404（code=project_not_found）。
   */
  async syncTree(projectId: string): Promise<SyncTreeView> {
    const request: SyncTreeRequest = { projectId: projectId };
    return await this.requestJson<SyncTreeView>('POST', '/sync/tree', request);
  }

  /**
   * 推送整篇文档（编辑器保存同通道）。
   *
   * expectedSha256 是引擎记录的「上次同步成功时」内容哈希（CRLF→LF 规范化后
   * sha256，小写 hex）：Agent 端先读远端当前内容比对，远端已变则抛
   * `AgentApiError{code: 'remote_conflict'}`——调用方跳过推送，交给拉取轮做
   * 三方合并，绝不静默覆盖。
   */
  async pushSyncDoc(projectId: string, docId: string, content: string, expectedSha256: string): Promise<void> {
    const request: SyncDocRequest = {
      projectId: projectId,
      docId: docId,
      content: content,
      expectedSha256: expectedSha256
    };
    await this.requestJson<Object>('POST', '/sync/doc', request);
  }

  // ---- 账号与运维 ----

  /**
   * 把指定邮箱提升为 Overleaf 管理员。
   * 返回 true 表示 matchedCount === 1（真改到了人），false 表示账号不存在。
   */
  async grantAdmin(email: string): Promise<boolean> {
    const request: GrantAdminRequest = { email: email };
    const result: AgentGrantResult = await this.requestJson<AgentGrantResult>('POST', '/admin/grant', request);
    return result.matchedCount === 1;
  }

  /** 配置漂移后重建指定服务（只重启受影响的，不全栈重启）。 */
  async restartChanged(services: string[]): Promise<void> {
    const request: RestartChangedRequest = { services: services };
    await this.requestJson<Object>('POST', '/restart-changed', request);
  }

  /**
   * 下发 Pro 功能环境变量（含机密）到 Agent，由它写入虚机内的 etc/pro-features.env。
   *
   * 走 HTTP 而不是写共享文件夹，是因为里面有 AI key / OAuth secret：
   * 共享文件夹是用户可见的普通目录，明文放进去等于让任何能读到它的程序拿到凭据。
   *
   * 返回 Agent 计算的「指纹是否变化」——调用方据此决定要不要 restart-changed。
   * 注意 Agent 只是比较，指纹本身由 App 算（两边各算一套迟早会算出不一样的）。
   */
  async pushFeatureEnv(env: AgentEnvPair[], fingerprint: string): Promise<boolean> {
    const request: FeatureEnvRequest = { env: env, fingerprint: fingerprint };
    const result: FeatureEnvResult = await this.requestJson<FeatureEnvResult>('POST', '/feature-env', request);
    return result.changed;
  }

  /** 受控白名单命令执行；返回 stdout 文本。 */
  async exec(command: AgentExecCommand, args: string[] = []): Promise<string> {
    const request: ExecRequest = { command: command, args: args };
    const result: AgentExecResult = await this.requestJson<AgentExecResult>('POST', '/exec', request);
    return result.stdout;
  }

  /** 站点地址（供 ArkWeb 加载）；端点离线时返回空串。 */
  siteUrl(): string {
    const endpoint: EndpointDescription | null = this.options_.endpointProvider();
    if (endpoint === null) return '';
    return `http://${endpoint.ip}:${AYAKALEAF_SITE_PORT}`;
  }

  /**
   * 当前端点 VM 的 IP（NAT 动态分配，每次现取）；端点离线时返回空串。
   * 设置页用它拼 MCP 配置文案里的 endpoint（http://<ip>:8090/）。
   */
  endpointIp(): string {
    const endpoint: EndpointDescription | null = this.options_.endpointProvider();
    return endpoint === null ? '' : endpoint.ip;
  }

  // ---- 长任务轮询 ----

  /**
   * 轮询任务直到 done/failed 或超时。
   *
   * @param onProgress 进度回调（0~100 + 阶段文案），可为 null
   * @returns 终态进度；failed 时 error 字段是可直接展示的原因
   */
  async waitTask(taskId: string, onProgress: ((progress: AgentTaskProgress) => void) | null): Promise<AgentTaskProgress> {
    const deadline: number = Date.now() + AYAKALEAF_AGENT_LONG_TASK_TIMEOUT_MS;
    while (Date.now() < deadline) {
      const progress: AgentTaskProgress = await this.taskProgress(taskId);
      if (onProgress !== null) onProgress(progress);
      if (progress.state === 'done' || progress.state === 'failed') return progress;
      await AgentClient.sleep(TASK_POLL_MS);
    }
    throw new AgentApiError('task_timeout', '操作超时，请稍后在服务台查看进度', 0, false);
  }

  /** 查询单次任务进度（不等待）。 */
  async taskProgress(taskId: string): Promise<AgentTaskProgress> {
    return await this.requestJson<AgentTaskProgress>('GET', `/tasks/${encodeURIComponent(taskId)}`);
  }

  // ---- 传输层 ----

  /**
   * 发一个请求并解析 JSON。
   *
   * 端点缺失 → 直接抛 unreachable，不发请求：这能让 UI 立刻切到 EngineOffline，
   * 而不是等一个注定失败的连接超时。
   */
  private async requestJson<T>(method: string, path: string, body?: Object): Promise<T> {
    const endpoint: EndpointDescription | null = this.options_.endpointProvider();
    if (endpoint === null) {
      throw new AgentApiError('engine_offline', '融合引擎未运行或未连接，无法访问服务', 0, true);
    }
    const token: string = await this.options_.tokenProvider();
    if (token.length === 0) {
      throw new AgentApiError('no_token', '尚未完成部署，缺少访问凭据', 0, false);
    }
    const url: string = `http://${endpoint.ip}:${endpoint.agentPort}${path}`;
    const client: http.HttpRequest = http.createHttp();
    try {
      const response: http.HttpResponse = await client.request(url, AgentClient.buildOptions(method, token, body));
      const status: number = response.responseCode;
      const text: string = typeof response.result === 'string' ? response.result : '';
      if (status >= 200 && status < 300) {
        // 空响应体（例如 POST /start 成功）也要返回一个可用对象；
        // 用 JSON.parse 而不是 `{}` 字面量：ArkTS 不接受无类型对象字面量。
        if (text.length === 0) return JSON.parse('{}') as T;
        return JSON.parse(text) as T;
      }
      throw AgentClient.toApiError(status, text);
    } catch (e) {
      if (e instanceof AgentApiError) throw e;
      // 连接层失败（拒绝/超时/DNS）：NAT 地址可能已变，交给上层重新发现。
      AppLogger.warn(TAG, `${method} ${path} 连接失败`, e as Object, LOG_DOMAIN_AYAKALEAF);
      throw new AgentApiError('unreachable', '无法连接到融合引擎内的服务，请确认引擎正在运行', 0, true);
    } finally {
      client.destroy();
    }
  }

  /**
   * 构造请求选项。header 必须内联在 HttpRequestOptions 字面量里——
   * ArkTS 不接受把 header 先赋给 Record<string,string> 再引用（无类型对象字面量）。
   */
  private static buildOptions(method: string, token: string, body: Object | undefined): http.HttpRequestOptions {
    const options: http.HttpRequestOptions = {
      method: AgentClient.methodOf(method),
      header: {
        'Content-Type': 'application/json',
        'Accept': 'application/json',
        'Authorization': 'Bearer ' + token
      },
      connectTimeout: AYAKALEAF_AGENT_TIMEOUT_MS,
      readTimeout: AYAKALEAF_AGENT_TIMEOUT_MS,
      expectDataType: http.HttpDataType.STRING
    };
    if (body !== undefined) {
      options.extraData = JSON.stringify(body);
    }
    return options;
  }

  /** 把非 2xx 响应转成带 code/message 的 AgentApiError。 */
  private static toApiError(status: number, text: string): AgentApiError {
    let code: string = `http_${status}`;
    let message: string = '';
    if (text.length > 0) {
      try {
        const body: AgentErrorBody = JSON.parse(text) as AgentErrorBody;
        if (typeof body.code === 'string' && body.code.length > 0) code = body.code;
        if (typeof body.message === 'string') message = body.message;
      } catch (_) {
        // 非 JSON 错误体（例如 nginx 的 502 HTML）：保留状态码，给通用文案。
      }
    }
    if (message.length === 0) {
      if (status === 401 || status === 403) message = '访问凭据无效，请重新完成部署以更新凭据';
      else if (status === 404) message = '服务不支持该操作（版本不匹配，请升级服务栈）';
      else if (status >= 500) message = `服务内部错误（${status}）`;
      else message = `请求失败（${status}）`;
    }
    return new AgentApiError(code, message, status, false);
  }

  private static methodOf(method: string): http.RequestMethod {
    if (method === 'POST') return http.RequestMethod.POST;
    if (method === 'PUT') return http.RequestMethod.PUT;
    if (method === 'DELETE') return http.RequestMethod.DELETE;
    return http.RequestMethod.GET;
  }

  private static sleep(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void): void => {
      setTimeout(resolve, ms);
    });
  }
}

/** POST /admin/grant 的响应体。 */
interface AgentGrantResult {
  matchedCount: number;
}

/** POST /feature-env 的请求体。 */
interface FeatureEnvRequest {
  env: AgentEnvPair[];
  fingerprint: string;
}

/** POST /feature-env 的响应体。changed 表示指纹与上次不同（需要重建）。 */
interface FeatureEnvResult {
  changed: boolean;
  fingerprint: string;
  count: number;
}

/** POST /exec 的响应体。 */
interface AgentExecResult {
  stdout: string;
  exitCode: number;
}

// ---- 请求体类型 ----
// ArkTS 不允许把无类型对象字面量传给 Object 参数，每个请求体都要有显式接口。

interface InstallRequest {
  channel: string;
}

interface BackupRequest {
  scope: string;
}

/** POST /tlmgr 的请求体。 */
interface TlmgrRequest {
  action: TlmgrAction;
  pkg: string;
}

/** POST /admin/users 的请求体。 */
interface ServerUserActionRequest {
  action: ServerUserAction;
  email: string;
}

/** POST /mcp/config 的请求体。 */
interface McpConfigRequest {
  defaultProjectId: string;
}

/** POST /mcp/reset-token 的响应体。 */
interface McpResetResult {
  token: string;
}

interface RestoreRequest {
  archive: string;
}

/** POST /sync/tree 的请求体。 */
interface SyncTreeRequest {
  projectId: string;
}

/** POST /sync/doc 的请求体。 */
interface SyncDocRequest {
  projectId: string;
  docId: string;
  content: string;
  expectedSha256: string;
}

interface GrantAdminRequest {
  email: string;
}

interface RestartChangedRequest {
  services: string[];
}

interface ExecRequest {
  command: string;
  args: string[];
}

/** POST /collab/host 的请求体。 */
interface CollabHostRequest {
  code: string;
}

/** POST /collab/join 的请求体。displayName 可选（仅展示用）。 */
interface CollabJoinRequest {
  code: string;
  displayName: string;
}
