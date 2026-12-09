/**
 * AyakaleafServicePage.ets — Ayakaleaf 本地服务台（dock 第 4 个页签的内容）。
 *
 * 这是本特性的主界面：用户在这里看到服务栈现在是什么状态、能不能用、下一步该做什么。
 * 它自己**不做**编排——所有动作都转给 AyakaleafStatus（状态）、AyakaleafService（引导件
 * 部署与探活）与 AgentClient（控制），页面只负责呈现与把用户意图变成一次调用。
 *
 * 为什么状态必须来自 AyakaleafStatus 而不是本页本地状态：心跳来自共享文件夹、
 * 进程表来自 Agent HTTP、启停结果来自探活，三个来源时间尺度不同（5s/按需/180s）。
 * 只有统一收敛到状态机，才不会出现「按钮显示运行中但工作台打不开」。
 *
 * 双模结构：未部署/引擎离线时，本页整体切到「引导」模式（AyakaleafGuidePage）；
 * 已部署后回到「服务台」。用同一个页签承载而不是新开路由，是因为这两者本就是
 * 同一件事的前后两段，用户不该在两个入口之间找路。
 *
 * 设备门控（spec FR-003）：本页只在 2in1（含鸿蒙电脑）被挂进 Tabs；手机平板上
 * 连页签都不渲染。页面内部再判一次，是为了防御未来把入口放到别处时漏判。
 */
import { common, Want } from '@kit.AbilityKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import {
  ThemeColors, AppLogger, LOG_DOMAIN_AYAKALEAF, DeviceProfile, Breakpoint,
  COLOR_SUCCESS, COLOR_WARNING, COLOR_ERROR, COLOR_TEXT_SECONDARY
} from 'commons';
import {
  AyakaleafState, AyakaleafStatus, AyakaleafStatusSnapshot, AyakaleafSettingsStore,
  AyakaleafSettingsData, AyakaleafLanguages, emptyFeatureSecrets, FeatureSecrets,
  EndpointPhase, EndpointState, AyakaleafService,
  AgentApiError, AgentLogChunk, AgentProcessInfo, AgentStatus,
  LocalUserError, LocalUserErrorKind, LocalUserRecord, LocalUserStore, OverleafAccountService
} from 'feature_ayakaleaf';
import { AyakaleafGuidePage } from './AyakaleafGuidePage';
import { AyakaleafWorkbenchPage } from './AyakaleafWorkbenchPage';
import { AyakaleafGatePage } from './AyakaleafGatePage';
import { AyakaleafAccountPage } from './AyakaleafAccountPage';
import { AyakaleafBackupPage } from './AyakaleafBackupPage';
import { AyakaleafSettingsPage } from './AyakaleafSettingsPage';
import { AyakaleafPackagesPage } from './AyakaleafPackagesPage';
import { AyakaleafServerUsersPage } from './AyakaleafServerUsersPage';
import { AyakaleafUpgradePage } from './AyakaleafUpgradePage';
import { AyakaleafCollabPage } from './AyakaleafCollabPage';
import { AyakaleafCollabJoinPage } from './AyakaleafCollabJoinPage';

/** 设备是否支持本特性：融合开发引擎只存在于笔记本形态（2in1）。 */
export function isAyakaleafSupported(): boolean {
  const type: string = deviceInfo.deviceType;
  return type === '2in1' || type === 'pc';
}

/** 页签内三种形态。不用 router 跳转，保持「同一件事的前后两段」在一个页签里。 */
enum PageMode {
  DESK = 0,
  GUIDE = 1,
  WORKBENCH = 2,
  /** 本地账号门禁（未登录时唯一可见的形态）。 */
  GATE = 3,
  /** 账户中心。 */
  ACCOUNT = 4,
  /** 备份与恢复（US10）。 */
  BACKUP = 5,
  /** 服务设置（US8/US9）。 */
  SETTINGS = 6,
  /** 宏包面板（US-D）。 */
  PACKAGES = 7,
  /** 服务端账号管理（US-H）。 */
  SERVER_USERS = 8,
  /** 服务栈升级与回退（US11）。 */
  UPGRADE = 9,
  /** 远程协作（US15）。 */
  COLLAB = 10,
  /** 「仅加入协作」精简模式（US-K）：隐藏托管面板，只保留加入链路。 */
  JOIN = 11,
}

/**
 * 首个本地用户的服务端提权状态（T043）。
 *
 * PENDING 同时表示「还没试」和「试了但服务端还没这个账号」——两者后续处理一样：
 * 下次进工作台再试一遍。GRANTED 之后不再触发，避免每次开会话都打一次 mongosh。
 */
enum AdminGrantState {
  PENDING = 0,
  RUNNING = 1,
  GRANTED = 2,
}

/** 状态 → 展示文案。不直接显示枚举值：用户看不懂 'engine_offline'。 */
function stateLabel(state: AyakaleafState): string {
  switch (state) {
    case AyakaleafState.NOT_DEPLOYED: return '尚未部署';
    case AyakaleafState.ENGINE_OFFLINE: return '引擎未连接';
    case AyakaleafState.STOPPED: return '已停止';
    case AyakaleafState.STARTING: return '启动中';
    case AyakaleafState.RUNNING: return '运行中';
    case AyakaleafState.STOPPING: return '停止中';
    case AyakaleafState.ERROR: return '出错了';
    default: return '未知状态';
  }
}

/** 状态 → 语义色。RUNNING 用成功色，两个过渡态用警示色，其余用次要色。 */
function stateColor(state: AyakaleafState): string {
  if (state === AyakaleafState.RUNNING) return COLOR_SUCCESS;
  if (state === AyakaleafState.STARTING || state === AyakaleafState.STOPPING) return COLOR_WARNING;
  if (state === AyakaleafState.ERROR) return COLOR_ERROR;
  return COLOR_TEXT_SECONDARY;
}

/** 单进程状态 → 文案 + 颜色。未知值原样显示，不吞掉 Agent 新加的取值。 */
function processLabel(status: string): string {
  switch (status) {
    case 'running': return '运行中';
    case 'stopped': return '已停止';
    case 'starting': return '启动中';
    case 'failed': return '反复失败';
    case 'disabled': return '已禁用';
    default: return status;
  }
}

function processColor(status: string): string {
  if (status === 'running') return COLOR_SUCCESS;
  if (status === 'starting') return COLOR_WARNING;
  if (status === 'failed') return COLOR_ERROR;
  return COLOR_TEXT_SECONDARY;
}

/** 运行时长：秒 → `2h13m` / `45s`。只给到分钟，进程表不需要秒级精度。 */
function formatUptime(seconds: number): string {
  if (seconds <= 0) return '';
  if (seconds < 60) return `${Math.floor(seconds)}s`;
  const minutes: number = Math.floor(seconds / 60);
  if (minutes < 60) return `${minutes}m`;
  const hours: number = Math.floor(minutes / 60);
  return `${hours}h${minutes % 60}m`;
}

/** 内存展示（US-L）：MB 起步，超过 1GB 用 GB（一位小数）。 */
function formatMemMb(mb: number): string {
  if (mb >= 1024) return `${(mb / 1024).toFixed(1)} GB`;
  return `${Math.round(mb)} MB`;
}

/**
 * Agent 调用失败 → 可展示文案。
 *
 * 「连不上」与「业务拒绝」要说清是两回事：前者用户该去查引擎/网络，后者是请求本身
 * 被拒（例如服务名写错），照抄 Agent 的 message 就是最准确的说明。
 */
function describeAgentFailure_(e: Object): string {
  if (e instanceof AgentApiError) {
    return e.unreachable
      ? '连接不上 Agent（引擎可能已休眠，或虚机地址已变），请稍后重试。'
      : e.message;
  }
  return e instanceof Error ? e.message : String(e);
}



@Component
export struct AyakaleafServicePage {
  @Prop theme: ThemeColors = {} as ThemeColors;
  @Prop topSafeHeight: number = 0;
  @Prop bottomSafeHeight: number = 0;

  @State private mode: PageMode = PageMode.DESK;
  @State private snapshot: AyakaleafStatusSnapshot =
    { state: AyakaleafState.NOT_DEPLOYED, detail: '', changedAt: 0 };
  @State private shareRoot: string = '';
  @State private shareReady: boolean = false;
  @State private shareReason: string = '';
  @State private bootstrapWritten: boolean = false;
  @State private deploying: boolean = false;
  @State private endpointPhase: EndpointPhase = EndpointPhase.UNKNOWN;
  /** 当前动作的进行中提示（启动/停止）；空串表示空闲。 */
  @State private busyText: string = '';
  /** 操作失败的可展示原因。 */
  @State private errorText: string = '';
  @State private endpointHint: string = '';

  /** 当前登录的本地用户；null 表示未登录（此时只渲染门禁）。 */
  @State private currentUser_: LocalUserRecord | null = null;
  /** 首个本地用户的服务端提权状态与失败说明（US6/T043）。 */
  @State private adminGrant: AdminGrantState = AdminGrantState.PENDING;
  @State private adminGrantNote: string = '';
  /** backups/ 里的归档数量，仅用于按钮文案（US10）。只在进入页面/从备份页返回时刷。 */
  @State private archivesCount: number = 0;
  /** 保存成功后的提示（与错误分开显示：成功用普通色，错误用红）。 */
  @State private noticeText: string = '';
  /** 设置页的编辑初值快照；null 表示还没加载（此时不渲染设置页）。 */
  private settingsSnapshot_: AyakaleafSettingsData | null = null;

  // ---- 运行详情（进程表 + 日志）。默认折叠：正常用户不需要看，排障时才展开 ----
  @State private detailOpen: boolean = false;
  @State private processes: AgentProcessInfo[] = [];
  @State private detailBusy: boolean = false;
  @State private detailError: string = '';
  /** 正在查看日志的进程名；空串表示没在看日志。 */
  @State private logName: string = '';
  @State private logText: string = '';
  @State private logBusy: boolean = false;

  /** 宽窗口（LG+）标志（T114）：DESK 态双栏仪表盘、GUIDE 引导页双栏；窄窗口维持单列堆叠。 */
  @StorageProp('screenWidthVp') @Watch('onDeskWidthChange_') private widthVp: number = 360;
  @State private deskWide_: boolean = false;

  private context_: common.UIAbilityContext = AppStorage.get<common.UIAbilityContext>('uiAbilityContext')!;
  private settings_: AyakaleafSettingsStore | null = null;
  private service_: AyakaleafService | null = null;
  private unsubscribe_: (() => void) | null = null;
  /** 本地账号存储与门禁状态（US6）。未登录时本页只渲染门禁。 */
  private userStore_: LocalUserStore | null = null;
  private account_: OverleafAccountService | null = null;

  aboutToAppear(): void {
    // @StorageProp 初值不触发 @Watch，这里补一次初始判定；后续窗口拉伸由 @Watch 接管。
    this.onDeskWidthChange_();
    if (!isAyakaleafSupported()) return;
    this.settings_ = new AyakaleafSettingsStore(this.context_);
    this.settings_.load();

    // 本地账号门禁先于一切：没有登录就不进入服务台，避免「未登录也能操作服务端」。
    this.settingsSnapshot_ = this.settings_.load();

    this.userStore_ = new LocalUserStore(this.context_);
    this.currentUser_ = this.userStore_.current();
    if (this.currentUser_ === null) this.mode = PageMode.GATE;

    // 服务门面持有共享通道、端点发现与 Agent 客户端；拿不到表示本机连公共下载目录都读不到。
    this.service_ = AyakaleafService.create(this.context_);
    if (this.service_ !== null) {
      this.shareRoot = this.service_.share().root();
      const probe = this.service_.probe(true);
      this.shareReady = probe.ok;
      this.shareReason = probe.reason;
      this.bootstrapWritten = this.service_.isBootstrapWritten();
      this.refreshArchivesCount_();
      this.service_.discovery().start((state: EndpointState): void => { this.onEndpoint_(state); });
    } else {
      this.shareReason = '未找到公共下载目录（请检查文件访问权限）';
    }

    // 服务端账号服务：站点地址用提供者形式传入——VM 的 NAT 地址会变，不能缓存字符串。
    this.account_ = new OverleafAccountService(this.context_, (): string => this.siteAddress_());

    this.unsubscribe_ = AyakaleafStatus.instance().subscribe((s: AyakaleafStatusSnapshot): void => {
      this.snapshot = s;
      // 状态回到「未部署」时自动切引导，省掉用户自己找入口；
      // 但正在引导页里操作时不要抢焦点（会打断复制命令）。
      if (this.mode === PageMode.DESK && s.state === AyakaleafState.NOT_DEPLOYED) {
        this.mode = PageMode.GUIDE;
      }
    });
  }

  aboutToDisappear(): void {
    if (this.service_ !== null) this.service_.discovery().stop();
    if (this.unsubscribe_ !== null) this.unsubscribe_();
    this.unsubscribe_ = null;
  }

  /** 窗口宽度 → 是否宽窗口（LG+）。断点体系复用 DeviceProfile（600/840vp）。 */
  private onDeskWidthChange_(): void {
    this.deskWide_ = DeviceProfile.breakpointOf(this.widthVp) === Breakpoint.LG;
  }

  /**
   * 端点发现结果 → 状态机。
   *
   * 这里是「心跳」与「用户操作」两个来源的交汇点：正在 STARTING/STOPPING 时
   * 不要被心跳的 stopped 值打断（Agent 还没真正起来/停下，会来回跳）；
   * 其他情况以心跳为准——它比上一次操作结果更可信。
   */
  private onEndpoint_(state: EndpointState): void {
    this.endpointPhase = state.phase;
    const status = AyakaleafStatus.instance();
    if (status.isTransitioning()) return;

    switch (state.phase) {
      case EndpointPhase.ONLINE: {
        if (state.endpoint !== null) {
          const variant: string = state.endpoint.stackVariant ?? '';
          const versionLabel: string = state.endpoint.stackVersion.length > 0
            ? `${state.endpoint.stackVersion}${variant.length > 0 ? `（${variant}）` : ''}`
            : '';
          this.endpointHint = `${state.endpoint.ip}:${state.endpoint.agentPort}`
            + (versionLabel.length > 0 ? ` · ${versionLabel}` : '');
        } else {
          this.endpointHint = '';
        }
        const remote = state.endpoint !== null ? state.endpoint.state : 'stopped';
        if (remote === 'running') status.setState(AyakaleafState.RUNNING, '');
        else if (remote === 'error') status.setState(AyakaleafState.ERROR, '服务进程反复失败，请查看日志');
        else status.setState(AyakaleafState.STOPPED, '');
        // 心跳出现即代表部署已生效，顺手刷新一次引导件判定（命令可能刚被执行完）。
        if (!this.bootstrapWritten && this.service_ !== null) {
          this.bootstrapWritten = this.service_.isBootstrapWritten();
        }
        break;
      }
      case EndpointPhase.STALE:
        this.endpointHint = '';
        status.setState(AyakaleafState.ENGINE_OFFLINE, '引擎心跳已过期，可能已关机或休眠');
        break;
      case EndpointPhase.FINGERPRINT_MISMATCH:
        status.setState(AyakaleafState.ENGINE_OFFLINE, '检测到另一个部署实例，凭据不匹配');
        break;
      case EndpointPhase.ABSENT:
        this.endpointHint = '';
        status.setState(AyakaleafState.NOT_DEPLOYED, '');
        break;
      default:
        break;
    }
  }

  /** 启动：交给门面做「下发 → 等 Agent 回报 → 本地探活复验」，本页只反映结果。 */
  private async startService_(): Promise<void> {
    if (this.service_ === null) return;
    const status = AyakaleafStatus.instance();
    this.errorText = '';
    this.busyText = '正在启动服务栈（站点可达后自动完成）…';
    status.setState(AyakaleafState.STARTING, '正在按依赖序启动，并等待站点可访问');
    const result = await this.service_.startStack();
    this.busyText = '';
    if (result.ok) {
      status.setState(AyakaleafState.RUNNING, '');
    } else {
      this.errorText = result.reason;
      status.setState(AyakaleafState.ERROR, result.reason);
    }
  }

  private async stopService_(): Promise<void> {
    if (this.service_ === null) return;
    const status = AyakaleafStatus.instance();
    this.errorText = '';
    this.busyText = '正在停止服务栈…';
    status.setState(AyakaleafState.STOPPING, '');
    const result = await this.service_.stopStack();
    this.busyText = '';
    if (result.ok) {
      status.setState(AyakaleafState.STOPPED, '');
    } else {
      this.errorText = result.reason;
      status.setState(AyakaleafState.ERROR, result.reason);
    }
  }

  /** 重新探测共享文件夹（引导页「重新检测」按钮）。强制真写一次，不复用缓存。 */
  private refreshProbe_(): void {
    if (this.service_ === null) return;
    this.service_.invalidateProbe();
    const probe = this.service_.probe(true);
    this.shareReady = probe.ok;
    this.shareReason = probe.reason;
    this.shareRoot = this.service_.share().root();
    this.bootstrapWritten = this.service_.isBootstrapWritten();
    this.errorText = '';
  }

  /** 部署引导件。失败原因直接展示，不做「静默重试」——用户需要知道是权限还是空间问题。 */
  private async deployBootstrap_(): Promise<void> {
    if (this.service_ === null || this.deploying) return;
    this.deploying = true;
    this.errorText = '';
    try {
      const result = await this.service_.deployBootstrap('');
      if (!result.ok) {
        this.errorText = result.reason;
      }
      this.bootstrapWritten = this.service_.isBootstrapWritten();
      this.shareReady = this.service_.probe(false).ok;
      this.shareReason = this.service_.probe(false).reason;
    } catch (e) {
      this.errorText = `写入引导文件失败：${e instanceof Error ? e.message : String(e)}`;
    } finally {
      this.deploying = false;
    }
  }

  /** 工作台地址。端点离线时返回空串，工作台页据此显示「先启动服务」。 */
  private siteAddress_(): string {
    return this.service_ !== null ? this.service_.siteUrl() : '';
  }

  // ---- 本地账号（US6） ----

  /** 门禁通过：记住当前用户并进入服务台。未部署时由状态机自己切到引导页。 */
  private onAuthenticated_(user: LocalUserRecord): void {
    this.currentUser_ = user;
    this.mode = this.snapshot.state === AyakaleafState.NOT_DEPLOYED ? PageMode.GUIDE : PageMode.DESK;
  }

  private signOut_(): void {
    if (this.userStore_ !== null) this.userStore_.signOut();
    this.currentUser_ = null;
    // 换人就要重新算提权状态：上一个人是管理员不代表这个人也是。
    this.adminGrant = AdminGrantState.PENDING;
    this.adminGrantNote = '';
    this.mode = PageMode.GATE;
  }

  /**
   * 工作台会话提供者：按需开户/登录，返回 `overleaf.sid`。
   *
   * 失败返回空串而不是抛出——工作台仍应能打开到登录页（用户可以手工登录），
   * 让一个「取不到免登录 Cookie」的问题把整个工作台挡掉是不划算的。
   */
  private async provideSession_(): Promise<string> {
    if (this.account_ === null || this.currentUser_ === null) return '';
    const user: LocalUserRecord = this.currentUser_;
    try {
      const sid: string = await this.account_.ensureSession(user.userName);
      // 提权不阻塞工作台加载：账号已经可用，管理员身份是「锦上添花」，
      // 让用户多等一次 mongosh 不值得。失败也不影响页面，故不 await。
      if (sid.length > 0) this.ensureAdminGrant_(user);
      return sid;
    } catch (e) {
      const err = e as Error;
      AppLogger.warn('AyakaleafServicePage', `免登录失败：${err.message}`, e as Object, LOG_DOMAIN_AYAKALEAF);
      return '';
    }
  }

  /**
   * 首个本地用户自动提权为 Overleaf 管理员（T043）。
   *
   * 为什么走 Agent 的 `POST /admin/grant` 而不是 Overleaf 自己的 `/admin/user/:id`：
   * 后者要求当前会话**已经是管理员**，而首个账号恰恰不是——「要管理员才能设管理员」
   * 是死锁。Agent 在 VM 内直接 `mongosh` 改 `isAdmin`，绕开这个先有鸡还是先有蛋。
   *
   * `matchedCount === 1` 才算真改到人；0 表示库里还没有这个邮箱（服务刚起来、
   * 账号还没落库），不当失败处理，下次进工作台会自动重试。
   */
  private async ensureAdminGrant_(user: LocalUserRecord): Promise<void> {
    if (!user.isAdmin) return;
    if (this.adminGrant === AdminGrantState.GRANTED || this.adminGrant === AdminGrantState.RUNNING) return;
    if (this.service_ === null || this.account_ === null) return;
    this.adminGrant = AdminGrantState.RUNNING;
    try {
      const email: string = await this.account_.buildAccountEmail(user.userName);
      const ok: boolean = await this.service_.agent().grantAdmin(email);
      if (ok) {
        this.adminGrant = AdminGrantState.GRANTED;
        this.adminGrantNote = '';
      } else {
        this.adminGrant = AdminGrantState.PENDING;
        this.adminGrantNote = '服务端还没有这个账号，稍后进入工作台会自动重试提权。';
      }
    } catch (e) {
      // 失败留在 PENDING：下一次 provideSession_ 会再试，不需要用户点任何按钮。
      this.adminGrant = AdminGrantState.PENDING;
      const err = e as Error;
      this.adminGrantNote = `提权未完成：${err.message}`;
      AppLogger.warn('AyakaleafServicePage', '管理员提权失败', e as Object, LOG_DOMAIN_AYAKALEAF);
    }
  }

  /**
   * 打开服务端管理面板。
   *
   * 用系统浏览器而不是内嵌 Web：`/admin` 是重交互页面，塞进工作台的 WebView 里
   * 会让「返回工作台」的导航栈变得混乱，而管理模式本身就是偶尔用的。
   */
  private openAdmin_(url: string): void {
    if (url.length === 0) return;
    const want: Want = {
      action: 'ohos.want.action.viewData',
      entities: ['entity.system.browsable'],
      uri: url,
    };
    try {
      this.context_.startAbility(want);
    } catch (e) {
      AppLogger.warn('AyakaleafServicePage', '打开管理面板失败', e as Object, LOG_DOMAIN_AYAKALEAF);
      this.errorText = '无法打开浏览器，请手动访问管理面板地址。';
    }
  }

  // ---- 服务设置（US8 / US9） ----

  private openSettings_(): void {
    if (this.settings_ === null) return;
    this.settingsSnapshot_ = this.settings_.load();
    this.noticeText = '';
    this.errorText = '';
    this.mode = PageMode.SETTINGS;
  }

  /**
   * 保存设置：本地落盘 → 下发非机密设置 → 下发机密 env → 需要时重建。
   *
   * 顺序不能反：先落盘保证「即使 Agent 离线，用户下次起服务也拿到新配置」；
   * 后下发保证「Agent 在线时立刻生效」。反过来一旦下发失败，本地就没记住，
   * 用户会以为保存没生效而反复点。
   *
   * 机密目前还没有设置页入口（AI key / OAuth secret 的填写 UI 未做），所以
   * 这里传空集——不是漏了，而是「没有 UI 就不该有值」，写假值只会让服务端
   * 以为自己已配置。
   */
  private async saveSettings_(data: AyakaleafSettingsData): Promise<void> {
    if (this.settings_ === null) return;
    this.settings_.save(data);
    this.settingsSnapshot_ = this.settings_.load();
    this.noticeText = '';
    this.errorText = '';
    const running: boolean = this.snapshot.state === AyakaleafState.RUNNING;
    if (this.service_ === null) {
      this.mode = PageMode.DESK;
      this.noticeText = '设置已保存（引擎未连接，下次启动服务时生效）。';
      return;
    }
    this.busyText = '正在应用设置';
    try {
      const secrets: FeatureSecrets = emptyFeatureSecrets();
      const rebuilt: boolean = await this.service_.applyFeatureSettings(this.settingsSnapshot_, secrets, running);
      this.mode = PageMode.DESK;
      this.noticeText = rebuilt
        ? '设置已保存，Web 与网关已按新配置重建。'
        : '设置已保存，下次启动服务时生效。';
    } catch (e) {
      // 本地已经落盘了，所以这里不能说「保存失败」——准确说法是「已保存但没下发成功」。
      this.errorText = `设置已保存到本机，但下发失败：${describeAgentFailure_(e)}`;
      this.mode = PageMode.DESK;
    } finally {
      this.busyText = '';
    }
  }

  /** 工作台地址：按首选语言落到对应端口（语言靠端口区分，不靠路径）。 */
  private workbenchUrl_(): string {
    if (this.service_ === null || this.settingsSnapshot_ === null) return this.siteAddress_();
    return this.service_.siteUrlForLanguage(
      this.settingsSnapshot_.language.preferredLanguage,
      this.settingsSnapshot_.language.enabledLanguages);
  }

  // ---- 备份（US10） ----

  /** 只统计数量，读失败就当 0：按钮文案不该因为目录读不到而报错。 */
  private refreshArchivesCount_(): void {
    if (this.service_ === null) return;
    try {
      this.archivesCount = this.service_.share().listBackups().length;
    } catch (e) {
      this.archivesCount = 0;
    }
  }

  private archivesCountLabel(): string {
    return this.archivesCount > 0 ? `备份与恢复（${this.archivesCount}）` : '备份与恢复';
  }

  // ---- 运行详情（T031：进程表 + 日志） ----

  /**
   * 拉一次实时进程表。
   *
   * 与心跳快照的区别：心跳 5s 一次、只带粗粒度状态；这里按需问 Agent，能拿到 pid
   * 与运行时长，是判断「某个服务是不是在反复重启」的依据。失败时**保留旧数据**——
   * 一次网络抖动不该让用户丢掉刚看到的表。
   */
  private async loadProcesses_(): Promise<void> {
    if (this.service_ === null || this.detailBusy) return;
    this.detailBusy = true;
    this.detailError = '';
    try {
      const status: AgentStatus = await this.service_.agent().status();
      this.processes = status.processes;
    } catch (e) {
      this.detailError = describeAgentFailure_(e);
    } finally {
      this.detailBusy = false;
    }
  }

  /** 展开/收起运行详情。展开时立即拉一次，避免用户看到上一次会话的陈旧进程表。 */
  private toggleDetail_(): void {
    this.detailOpen = !this.detailOpen;
    if (this.detailOpen) void this.loadProcesses_();
  }

  // ---- 资源指标（US-L） ----

  /**
   * 指标可见性：只在 RUNNING 态渲染数字。
   *
   * 失联态心跳已停（数字是旧样本）、停止态进程已退出（数字恒 0），
   * 两种情况下展示指标只会误导用户，宁可不出。
   */
  private metricsVisible_(): boolean {
    return this.snapshot.state === AyakaleafState.RUNNING;
  }

  /** 整栈内存合计（MB）：只统计运行中的进程；旧版 Agent 缺字段按 0 计。 */
  private totalStackMemMb_(): number {
    let total: number = 0;
    for (const p of this.processes) {
      if (p.status !== 'running') continue;
      total += p.memMb ?? 0;
    }
    return total;
  }

  /** 查看某个服务的日志尾部。100 行足够定位「为什么起不来」，再多就只能翻页找。 */
  private async loadLog_(name: string): Promise<void> {
    if (this.service_ === null || this.logBusy) return;
    this.logBusy = true;
    this.logName = name;
    this.logText = '';
    try {
      const chunk: AgentLogChunk = await this.service_.agent().logs(name, 200);
      this.logText = chunk.text.length > 0 ? chunk.text : '（日志为空：该服务可能还没有启动过）';
    } catch (e) {
      this.logText = `日志读取失败：${describeAgentFailure_(e)}`;
    } finally {
      this.logBusy = false;
    }
  }

  /** 主按钮：按当前状态决定动作，避免用户面对一排按钮做选择。 */
  private primaryLabel(): string {
    switch (this.snapshot.state) {
      case AyakaleafState.RUNNING: return '停止服务';
      case AyakaleafState.STOPPED: return '启动服务';
      case AyakaleafState.ERROR: return '重试启动';
      case AyakaleafState.NOT_DEPLOYED: return '开始部署';
      case AyakaleafState.ENGINE_OFFLINE: return '查看引导';
      default: return '请稍候…';
    }
  }

  private primaryEnabled(): boolean {
    const s = this.snapshot.state;
    return s !== AyakaleafState.STARTING && s !== AyakaleafState.STOPPING;
  }

  private onPrimary(): void {
    switch (this.snapshot.state) {
      case AyakaleafState.STOPPED:
      case AyakaleafState.ERROR:
        void this.startService_();
        break;
      case AyakaleafState.RUNNING:
        void this.stopService_();
        break;
      case AyakaleafState.NOT_DEPLOYED:
      case AyakaleafState.ENGINE_OFFLINE:
        // 未部署/离线统一进引导：用户要的不是一句提示，而是「具体该做什么」。
        this.refreshProbe_();
        this.mode = PageMode.GUIDE;
        break;
      default:
        break;
    }
  }

  build() {
    Column() {
      if (this.currentUser_ === null) {
        // 门禁优先于一切：未登录时连服务台都不渲染，避免「未登录也能启停服务」。
        AyakaleafGatePage({
          theme: this.theme,
          topSafeHeight: this.topSafeHeight,
          bottomSafeHeight: this.bottomSafeHeight,
          store: this.userStore_,
          onAuthenticated: (user: LocalUserRecord): void => { this.onAuthenticated_(user); },
        })
      } else if (this.mode === PageMode.GATE) {
        // 刚退出登录但状态还没来得及切：同样渲染门禁，避免闪现服务台。
        AyakaleafGatePage({
          theme: this.theme,
          topSafeHeight: this.topSafeHeight,
          bottomSafeHeight: this.bottomSafeHeight,
          store: this.userStore_,
          onAuthenticated: (user: LocalUserRecord): void => { this.onAuthenticated_(user); },
        })
      } else if (this.mode === PageMode.ACCOUNT) {
        AyakaleafAccountPage({
          theme: this.theme,
          topSafeHeight: 0,
          bottomSafeHeight: this.bottomSafeHeight,
          currentUser: this.currentUser_,
          siteUrl: this.siteAddress_(),
          store: this.userStore_,
          account: this.account_,
          onBack: (): void => { this.mode = PageMode.DESK; },
          onSignOut: (): void => { this.signOut_(); },
          onOpenAdmin: (url: string): void => { this.openAdmin_(url); },
          onOpenServerUsers: (): void => { this.mode = PageMode.SERVER_USERS; },
        })
      } else if (this.mode === PageMode.SETTINGS && this.settingsSnapshot_ !== null) {
        AyakaleafSettingsPage({
          theme: this.theme,
          topSafeHeight: 0,
          bottomSafeHeight: this.bottomSafeHeight,
          sitePort: this.settingsSnapshot_.base.sitePort,
          initial: this.settingsSnapshot_,
          // MCP 配置卡（US-G）经 Agent 管理通道即时读写；引擎未连接时卡片自显空态。
          agent: this.service_ !== null ? this.service_.agent() : null,
          onBack: (): void => { this.mode = PageMode.DESK; },
          onSave: (data: AyakaleafSettingsData): void => { void this.saveSettings_(data); },
        })
      } else if (this.mode === PageMode.BACKUP) {
        AyakaleafBackupPage({
          theme: this.theme,
          topSafeHeight: 0,
          bottomSafeHeight: this.bottomSafeHeight,
          // 运行中不允许恢复：交给页面去解释原因，别在这里静默拦掉。
          stackRunning: this.snapshot.state === AyakaleafState.RUNNING,
          agent: this.service_ !== null ? this.service_.agent() : null,
          share: this.service_ !== null ? this.service_.share() : null,
          onBack: (): void => {
            this.mode = PageMode.DESK;
            this.refreshArchivesCount_();
          },
        })
      } else if (this.mode === PageMode.SERVER_USERS) {
        AyakaleafServerUsersPage({
          theme: this.theme,
          topSafeHeight: 0,
          bottomSafeHeight: this.bottomSafeHeight,
          // 权限门控（FR-050）：仅本地 ADMIN 可管理服务端账号。
          isLocalAdmin: this.currentUser_ !== null && this.currentUser_.isAdmin,
          agent: this.service_ !== null ? this.service_.agent() : null,
          onBack: (): void => { this.mode = PageMode.ACCOUNT; },
        })
      } else if (this.mode === PageMode.PACKAGES) {
        AyakaleafPackagesPage({
          theme: this.theme,
          topSafeHeight: 0,
          bottomSafeHeight: this.bottomSafeHeight,
          // agent 由门面构造（端点 + 令牌），拿不到门面时页面自行提示通道不可用。
          agent: this.service_ !== null ? this.service_.agent() : null,
          onBack: (): void => { this.mode = PageMode.DESK; },
        })
      } else if (this.mode === PageMode.UPGRADE) {
        AyakaleafUpgradePage({
          theme: this.theme,
          topSafeHeight: 0,
          bottomSafeHeight: this.bottomSafeHeight,
          // 门面提供清单检查与 incoming/ 下载；设置存储共享父级实例（清单地址落盘）。
          service: this.service_,
          store: this.settings_,
          onBack: (): void => { this.mode = PageMode.DESK; },
        })
      } else if (this.mode === PageMode.COLLAB) {
        AyakaleafCollabPage({
          theme: this.theme,
          topSafeHeight: 0,
          bottomSafeHeight: this.bottomSafeHeight,
          // 编排全在 VM 内 agent.js 的 collab 子系统；本页只调 AgentClient 并轮询快照。
          agent: this.service_ !== null ? this.service_.agent() : null,
          onBack: (): void => { this.mode = PageMode.DESK; },
        })
      } else if (this.mode === PageMode.JOIN) {
        AyakaleafCollabJoinPage({
          theme: this.theme,
          topSafeHeight: 0,
          bottomSafeHeight: this.bottomSafeHeight,
          // 复用服务台门面（端点发现与 Agent 客户端同源）；引擎未就绪由页面自显置灰说明。
          service: this.service_,
          showBack: true,
          onBack: (): void => { this.mode = PageMode.DESK; },
        })
      } else if (this.mode === PageMode.GUIDE) {
        // 引导页自己带 topSafeHeight 内边距，所以这里传 0（外层 Column 已留了安全区）。
        AyakaleafGuidePage({
          theme: this.theme,
          topSafeHeight: 0,
          wide: this.deskWide_,
          probeOk: this.shareReady,
          probeReason: this.shareReason,
          shareRoot: this.shareRoot,
          bootstrapWritten: this.bootstrapWritten,
          endpointPhase: this.endpointPhase,
          deploying: this.deploying,
          errorText: this.errorText,
          onDeploy: (): void => { void this.deployBootstrap_(); },
          onRetryProbe: (): void => { this.refreshProbe_(); },
          onDone: (): void => { this.mode = PageMode.DESK; },
          onBack: (): void => { this.mode = PageMode.DESK; },
        })
      } else if (this.mode === PageMode.WORKBENCH) {
        AyakaleafWorkbenchPage({
          theme: this.theme,
          topSafeHeight: 0,
          // 只在真正 RUNNING 时放行；其它状态由工作台页显示「先启动服务」的引导。
          // 按首选语言落到对应端口：语言靠端口区分，不是靠路径。
          siteUrl: this.snapshot.state === AyakaleafState.RUNNING ? this.workbenchUrl_() : '',
          serviceRunning: this.snapshot.state === AyakaleafState.RUNNING,
          sessionProvider: (): Promise<string> => this.provideSession_(),
          onSessionLost: (): void => { this.errorText = '服务端登录状态已失效，请到账户中心重置密码。'; },
          onExit: (): void => { this.mode = PageMode.DESK; },
        })
      } else {
        Column() {
          this.DeskTitle_()
          Scroll() {
            Column() {
              if (this.deskWide_) {
                // 宽窗口（LG+，T114）：双栏仪表盘——左栏是「状态→主操作→运行详情」的
                // 纵向主链路，右栏放功能入口瓦片与共享状态；主任务视线不用上下扫整页。
                // 内容整体限宽居中（900vp）：全屏 1642vp 下不再横向铺满，消除「平板拉伸」观感。
                Row({ space: 14 }) {
                  Column({ space: 14 }) {
                    this.StatusCard_()
                    this.PrimaryActions_()
                    this.DetailsCard_()
                  }
                  .layoutWeight(5)

                  Column({ space: 14 }) {
                    this.EntryTilesWide_()
                    this.ShareCard_()
                    this.DeskNotices_()
                    this.NextStepHint_()
                  }
                  .layoutWeight(7)
                }
                .constraintSize({ maxWidth: 900 })
                .width('100%')
                .alignItems(VerticalAlign.Top)
                // 底部 112vp：给悬浮页签栏留出净空，滚到底时末尾卡片不被页签栏盖住。
                .padding({ left: 20, right: 20, bottom: 112 })
              } else {
                // 窄窗口：单列堆叠，顺序与 T113 及之前一致，零回归。
                Column({ space: 14 }) {
                  this.StatusCard_()
                  this.PrimaryActions_()
                  this.EntryButtonsNarrow_()
                  this.DeskNotices_()
                  this.ShareCard_()
                  this.DetailsCard_()
                  this.NextStepHint_()
                }
                .width('100%')
                // 底部 112vp：给悬浮页签栏留出净空，滚到底时末尾卡片不被页签栏盖住。
                .padding({ left: 20, right: 20, bottom: 112 })
              }
            }
            .width('100%')
            .alignItems(HorizontalAlign.Center)
          }
          .layoutWeight(1)
          .scrollBar(BarState.Off)
        }
        .width('100%')
        .height('100%')
      }
    }
    .width('100%')
    .height('100%')
    .padding({ top: this.topSafeHeight })
  }

  // ==================== DESK 态构建块（T114：宽/窄两分支共用） ====================

  /** 标题行：服务名 + 常驻账户入口。 */
  @Builder
  private DeskTitle_() {
    Row() {
      Text('Ayakaleaf 本地服务')
        .fontSize(22)
        .fontWeight(FontWeight.Bold)
        .fontColor(this.theme.textPrimary ?? '#000000')
      Blank()
      // 账户入口常驻：用户随时要能看到「我现在是谁」「换个人用」。
      if (this.currentUser_ !== null) {
        Text(this.currentUser_.displayName.length > 0
          ? this.currentUser_.displayName : this.currentUser_.userName)
          .fontSize(13)
          .fontColor(COLOR_TEXT_SECONDARY)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .padding({ left: 8, right: 8, top: 6, bottom: 6 })
          .onClick((): void => { this.mode = PageMode.ACCOUNT; })
      }
    }
    .width('100%')
    .padding({ left: 20, right: 20, top: 12, bottom: 8 })
  }

  /** 状态卡：状态灯 + 状态文案 + 部署详情与端点提示。 */
  @Builder
  private StatusCard_() {
    Column({ space: 8 }) {
      Row({ space: 8 }) {
        Circle({ width: 10, height: 10 })
          .fill(stateColor(this.snapshot.state))
        Text(stateLabel(this.snapshot.state))
          .fontSize(17)
          .fontWeight(FontWeight.Medium)
          .fontColor(stateColor(this.snapshot.state))
        Blank()
        if (this.busyText.length > 0) {
          Text(this.busyText)
            .fontSize(12)
            .fontColor(COLOR_TEXT_SECONDARY)
        }
      }
      .width('100%')

      if (this.snapshot.detail.length > 0) {
        Text(this.snapshot.detail)
          .fontSize(13)
          .fontColor(COLOR_TEXT_SECONDARY)
          .width('100%')
      }
      if (this.endpointHint.length > 0) {
        Text(`端点 ${this.endpointHint}`)
          .fontSize(12)
          .fontColor(COLOR_TEXT_SECONDARY)
          .width('100%')
      }
    }
    .alignItems(HorizontalAlign.Start)
    .width('100%')
    .padding(16)
    .borderRadius(12)
    .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
  }

  /** 主操作：按状态切换的主按钮 + 运行中才出现的「打开工作台」。 */
  @Builder
  private PrimaryActions_() {
    Button(this.primaryLabel())
      .width('100%')
      .height(46)
      .enabled(this.primaryEnabled())
      .onClick((): void => { this.onPrimary(); })

    // ---- 工作台入口：只在运行中才出现，避免用户点进去看到空白 ----
    if (this.snapshot.state === AyakaleafState.RUNNING) {
      Button('打开工作台')
        .width('100%')
        .height(46)
        .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
        .fontColor(this.theme.textPrimary ?? '#000000')
        .onClick((): void => { this.mode = PageMode.WORKBENCH; })
    }
  }

  /**
   * 宽窗口功能入口瓦片（T114）：六个二级功能一屏铺开，替代全宽按钮长列。
   * GridRow 位于右栏局部容器内，断点参考系必须取组件自身尺寸
   * （BreakpointsReference.ComponentSize），否则列数按整窗宽度算，瓦片会被挤扁。
   * 注意：value 数组长度决定启用断点数，必须给满 3 个阈值（<240 单列 / 240–480 双列 / ≥480 三列）。
   */
  @Builder
  private EntryTilesWide_() {
    GridRow({
      columns: { sm: 4, md: 8, lg: 12 },
      gutter: { x: 12, y: 12 },
      breakpoints: { reference: BreakpointsReference.ComponentSize, value: ['120vp', '240vp', '480vp'] },
    }) {
      GridCol({ span: { sm: 4, md: 4, lg: 4 } }) {
        Column({ space: 6 }) {
          Text(this.archivesCountLabel())
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.theme.textPrimary ?? '#000000')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text('归档、恢复与迁移')
            .fontSize(11)
            .fontColor(COLOR_TEXT_SECONDARY)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .alignItems(HorizontalAlign.Start)
        .width('100%')
        .padding(14)
        .borderRadius(12)
        .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
        .onClick((): void => { this.mode = PageMode.BACKUP; })
      }

      GridCol({ span: { sm: 4, md: 4, lg: 4 } }) {
        Column({ space: 6 }) {
          Text('服务设置')
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.theme.textPrimary ?? '#000000')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text('站点端口与功能开关')
            .fontSize(11)
            .fontColor(COLOR_TEXT_SECONDARY)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .alignItems(HorizontalAlign.Start)
        .width('100%')
        .padding(14)
        .borderRadius(12)
        .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
        .onClick((): void => { this.openSettings_(); })
      }

      GridCol({ span: { sm: 4, md: 4, lg: 4 } }) {
        Column({ space: 6 }) {
          Text('宏包面板')
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.theme.textPrimary ?? '#000000')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text('在线补装缺失宏包')
            .fontSize(11)
            .fontColor(COLOR_TEXT_SECONDARY)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .alignItems(HorizontalAlign.Start)
        .width('100%')
        .padding(14)
        .borderRadius(12)
        .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
        .onClick((): void => { this.mode = PageMode.PACKAGES; })
      }

      GridCol({ span: { sm: 4, md: 4, lg: 4 } }) {
        Column({ space: 6 }) {
          Text('服务栈升级')
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.theme.textPrimary ?? '#000000')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text('检查更新、升级与回退')
            .fontSize(11)
            .fontColor(COLOR_TEXT_SECONDARY)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .alignItems(HorizontalAlign.Start)
        .width('100%')
        .padding(14)
        .borderRadius(12)
        .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
        .onClick((): void => { this.mode = PageMode.UPGRADE; })
      }

      GridCol({ span: { sm: 4, md: 4, lg: 4 } }) {
        Column({ space: 6 }) {
          Text('远程协作')
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.theme.textPrimary ?? '#000000')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text('虚拟网共享本机工作台')
            .fontSize(11)
            .fontColor(COLOR_TEXT_SECONDARY)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .alignItems(HorizontalAlign.Start)
        .width('100%')
        .padding(14)
        .borderRadius(12)
        .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
        .onClick((): void => { this.mode = PageMode.COLLAB; })
      }

      GridCol({ span: { sm: 4, md: 4, lg: 4 } }) {
        Column({ space: 6 }) {
          Text('仅加入协作')
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.theme.textPrimary ?? '#000000')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text('粘贴邀请码加入房间')
            .fontSize(11)
            .fontColor(COLOR_TEXT_SECONDARY)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .alignItems(HorizontalAlign.Start)
        .width('100%')
        .padding(14)
        .borderRadius(12)
        .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
        .onClick((): void => { this.mode = PageMode.JOIN; })
      }
    }
    .width('100%')
  }

  /** 窄窗口功能入口：六个全宽按钮（与 T113 及之前的单列布局一致）。 */
  @Builder
  private EntryButtonsNarrow_() {
    // 备份入口不管服务是否运行都给：停着备份反而更干净（不会有一边写一边 tar）。
    Button(this.archivesCountLabel())
      .width('100%')
      .height(46)
      .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
      .fontColor(this.theme.textPrimary ?? '#000000')
      .onClick((): void => { this.mode = PageMode.BACKUP; })

    Button('服务设置')
      .width('100%')
      .height(46)
      .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
      .fontColor(this.theme.textPrimary ?? '#000000')
      .onClick((): void => { this.openSettings_(); })

    // 宏包面板（US-D）：精简变体缺宏包时的在线补装入口，服务停着也能查。
    Button('宏包面板')
      .width('100%')
      .height(46)
      .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
      .fontColor(this.theme.textPrimary ?? '#000000')
      .onClick((): void => { this.mode = PageMode.PACKAGES; })

    // 服务栈升级（US11）：检查更新、下载升级与回退的统一入口。
    Button('服务栈升级')
      .width('100%')
      .height(46)
      .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
      .fontColor(this.theme.textPrimary ?? '#000000')
      .onClick((): void => { this.mode = PageMode.UPGRADE; })

    // 远程协作（US15）：虚拟网共享本机工作台 / 队友加入房主的统一入口。
    Button('远程协作')
      .width('100%')
      .height(46)
      .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
      .fontColor(this.theme.textPrimary ?? '#000000')
      .onClick((): void => { this.mode = PageMode.COLLAB; })

    // 仅加入协作（US-K / D28「或用户选择时」）：2in1 用户的可选切换——
    // 隐藏托管入口，只保留粘贴邀请码 → 加入 → 地址 → 打开工作台。
    Button('仅加入协作')
      .width('100%')
      .height(46)
      .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
      .fontColor(this.theme.textPrimary ?? '#000000')
      .onClick((): void => { this.mode = PageMode.JOIN; })
  }

  /** 提示条：成功/失败说明 + 未完成的提权提示。 */
  @Builder
  private DeskNotices_() {
    if (this.noticeText.length > 0) {
      Text(this.noticeText)
        .fontSize(13)
        .fontColor(COLOR_SUCCESS)
        .width('100%')
    }
    if (this.errorText.length > 0) {
      Text(this.errorText)
        .fontSize(13)
        .fontColor(COLOR_ERROR)
        .width('100%')
    }

    // 提权只在没成功时才提示：成功后这是常态，不需要占版面。
    if (this.adminGrantNote.length > 0 && this.adminGrant !== AdminGrantState.GRANTED) {
      Text(this.adminGrantNote)
        .fontSize(12)
        .fontColor(COLOR_TEXT_SECONDARY)
        .width('100%')
    }
  }

  /** 共享文件夹状态卡。 */
  @Builder
  private ShareCard_() {
    Column({ space: 6 }) {
      Text('共享文件夹')
        .fontSize(14)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.theme.textPrimary ?? '#000000')
      Text(this.shareRoot.length > 0 ? this.shareRoot : '未找到公共下载目录（请检查文件访问权限）')
        .fontSize(12)
        .fontColor(COLOR_TEXT_SECONDARY)
        .width('100%')
      if (this.shareRoot.length > 0) {
        Text(this.shareReady ? '读写正常' : `读写异常：${this.shareReason}`)
          .fontSize(12)
          .fontColor(this.shareReady ? COLOR_SUCCESS : COLOR_WARNING)
      }
    }
    .alignItems(HorizontalAlign.Start)
    .width('100%')
    .padding(16)
    .borderRadius(12)
    .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
  }

  /** 运行详情卡：进程表 + 日志。默认折叠，排障时才展开。 */
  @Builder
  private DetailsCard_() {
    if (this.snapshot.state !== AyakaleafState.NOT_DEPLOYED
      && this.snapshot.state !== AyakaleafState.ENGINE_OFFLINE) {
      Column({ space: 10 }) {
        Row({ space: 8 }) {
          Text('运行详情')
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.theme.textPrimary ?? '#000000')
          if (this.detailBusy) {
            LoadingProgress().width(14).height(14).color(this.theme.primary ?? '#007DFF')
          }
          Blank()
          Text(this.detailOpen ? '收起' : '展开')
            .fontSize(12)
            .fontColor(COLOR_TEXT_SECONDARY)
        }
        .width('100%')
        .onClick((): void => { this.toggleDetail_(); })

        if (this.detailOpen) {
          // 整栈内存合计（US-L）：只在运行态渲染，失联/停止态不出数字。
          if (this.metricsVisible_() && this.processes.length > 0) {
            Row({ space: 6 }) {
              Text('整栈内存合计')
                .fontSize(12)
                .fontWeight(FontWeight.Medium)
                .fontColor(COLOR_TEXT_SECONDARY)
              Text(formatMemMb(this.totalStackMemMb_()))
                .fontSize(12)
                .fontColor(this.theme.textPrimary ?? '#000000')
              Blank()
              Text('各服务进程常驻内存（RSS）之和')
                .fontSize(11)
                .fontColor(COLOR_TEXT_SECONDARY)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .width('100%')
          }
          if (this.processes.length === 0) {
            Text(this.detailError.length > 0 ? this.detailError : '暂时拿不到进程列表。')
              .fontSize(12)
              .fontColor(this.detailError.length > 0 ? COLOR_ERROR : COLOR_TEXT_SECONDARY)
              .width('100%')
          }

          ForEach(this.processes, (p: AgentProcessInfo): void => {
            Row({ space: 10 }) {
              Text(p.name)
                .fontSize(13)
                .fontColor(this.theme.textPrimary ?? '#000000')
                .layoutWeight(1)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              // 单进程 CPU/内存（US-L）：与合计同一可见性门控。
              if (this.metricsVisible_() && p.status === 'running') {
                Text(`${(p.cpuPct ?? 0).toFixed(1)}% · ${formatMemMb(p.memMb ?? 0)}`)
                  .fontSize(11)
                  .fontColor(COLOR_TEXT_SECONDARY)
              }
              if (p.uptime > 0) {
                Text(formatUptime(p.uptime))
                  .fontSize(11)
                  .fontColor(COLOR_TEXT_SECONDARY)
              }
              if (p.pid > 0) {
                Text(`pid ${p.pid}`)
                  .fontSize(11)
                  .fontColor(COLOR_TEXT_SECONDARY)
              }
              Text(processLabel(p.status))
                .fontSize(12)
                .fontColor(processColor(p.status))
            }
            .width('100%')
            .padding({ top: 4, bottom: 4 })
            .onClick((): void => { void this.loadLog_(p.name); })
          }, (p: AgentProcessInfo): string => p.name)

          Row({ space: 12 }) {
            Text('刷新')
              .fontSize(12)
              .fontColor(this.theme.primary ?? '#007DFF')
              .onClick((): void => { void this.loadProcesses_(); })
            if (this.logName.length > 0) {
              Text(this.logBusy ? `正在读取 ${this.logName} 日志…` : `日志：${this.logName}`)
                .fontSize(12)
                .fontColor(COLOR_TEXT_SECONDARY)
                .layoutWeight(1)
              Text('关闭日志')
                .fontSize(12)
                .fontColor(COLOR_TEXT_SECONDARY)
                .onClick((): void => {
                  this.logName = '';
                  this.logText = '';
                })
            } else {
              Text('点进程名查看日志尾部')
                .fontSize(12)
                .fontColor(COLOR_TEXT_SECONDARY)
                .layoutWeight(1)
            }
          }
          .width('100%')

          if (this.logName.length > 0 && this.logText.length > 0) {
            Scroll() {
              Text(this.logText)
                .fontSize(11)
                .fontFamily('monospace')
                .fontColor(this.theme.textPrimary ?? '#000000')
                .width('100%')
                .textAlign(TextAlign.Start)
            }
            .width('100%')
            .constraintSize({ maxHeight: 200 })
            .padding(10)
            .borderRadius(8)
            .backgroundColor(this.theme.bgInput ?? '#EEEEEE')
            .align(Alignment.TopStart)
            .scrollBar(BarState.Auto)
          }
        }
      }
      .alignItems(HorizontalAlign.Start)
      .width('100%')
      .padding(16)
      .borderRadius(12)
      .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
    }
  }

  /** 下一步提示（按状态给出单条可执行建议，不堆清单）。 */
  @Builder
  private NextStepHint_() {
    Text(this.nextStepText())
      .fontSize(12)
      .fontColor(COLOR_TEXT_SECONDARY)
      .width('100%')
  }

  private nextStepText(): string {
    switch (this.snapshot.state) {
      case AyakaleafState.NOT_DEPLOYED:
        return '下一步：点击「开始部署」，按引导把安装文件写入共享文件夹，再到引擎终端执行一条命令。';
      case AyakaleafState.ENGINE_OFFLINE:
        return '下一步：打开融合开发引擎的 Linux 环境；若已打开，请确认共享文件夹已挂载到 /mnt/linux_share。';
      case AyakaleafState.STOPPED:
        return '下一步：点击「启动服务」，完成后即可在工作台中编辑与编译 LaTeX。';
      case AyakaleafState.RUNNING:
        return '服务已在运行。点「打开工作台」即可编辑与编译；同一地址也可在浏览器里打开。';
      default:
        return '';
    }
  }
}
