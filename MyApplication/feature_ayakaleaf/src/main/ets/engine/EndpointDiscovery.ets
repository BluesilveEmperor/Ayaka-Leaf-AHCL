/**
 * EndpointDiscovery.ets — 通过 endpoint.json 心跳发现 VM 内 Host Agent 的地址。
 *
 * 为什么不能直连：融合开发引擎的虚机跑在 NAT 后面，IP 每次启动都可能变，
 * 且应用拿不到任何「虚机现在叫什么」的通知。共享文件夹是唯一稳定通道，
 * 于是 Agent 每 5s 把自己的 ip/port/state 写进 endpoint.json，应用每 10s 读一次。
 *
 * 判活的三个条件（缺一不可）：
 *   1. 文件存在且能解析出有效 ip/agentPort；
 *   2. tokenFingerprint 与本机持有的 agentToken 指纹一致 —— 防止共享文件夹里
 *      残留的旧 endpoint.json（例如用户装了第二个引擎、或换过 VM）把应用
 *      引到一个认证不可能通过的 Agent 上，那会表现成「一直连不上」而难以定位；
 *   3. heartbeatTs 距今不超过 30s —— 引擎被关机/休眠时 Agent 无法写「我下线了」，
 *      只能靠心跳停止来推断。
 *
 * 本类只做「发现」，不做启停：启停是 AyakaleafService 的事。这样 VM 离线时
 * 状态机可以独立地把界面切到 EngineOffline 引导页，不需要等 HTTP 超时。
 */
import { AppLogger, LOG_DOMAIN_AYAKALEAF } from 'commons';
import { AYAKALEAF_ENDPOINT_POLL_MS, AYAKALEAF_HEARTBEAT_TIMEOUT_MS } from 'commons';
import { EndpointDescription } from '../agent/AgentModels';
import { ShareChannel } from './ShareChannel';

const TAG: string = 'AyakaleafEndpoint';

/** 端点发现的判定结果。UI 据此在「未部署 / 引擎离线 / 在线」之间切换。 */
export enum EndpointPhase {
  /** 还没读过（刚启动，或尚未设置共享文件夹）。 */
  UNKNOWN = 'unknown',
  /** 心跳新鲜且指纹匹配。 */
  ONLINE = 'online',
  /** 读到过，但心跳超过阈值未更新——引擎可能已关机/休眠/Agent 挂了。 */
  STALE = 'stale',
  /** 有心跳但 tokenFingerprint 与本机不一致——这是别人的 Agent，不采用。 */
  FINGERPRINT_MISMATCH = 'fingerprint_mismatch',
  /** 共享文件夹里没有 endpoint.json——尚未部署，或共享文件夹没设置对。 */
  ABSENT = 'absent',
}

export interface EndpointState {
  phase: EndpointPhase;
  /** 仅在 ONLINE / STALE / FINGERPRINT_MISMATCH 时有值。 */
  endpoint: EndpointDescription | null;
  /** 心跳年龄（毫秒）；无心跳时为 -1。 */
  ageMs: number;
}

/** 状态变化回调。只在 phase 或其关键字段变化时触发，避免每 10s 无谓刷新 UI。 */
export type EndpointListener = (state: EndpointState) => void;

export class EndpointDiscovery {
  private readonly channel_: ShareChannel;
  private readonly fingerprintOf_: () => string;
  private timer_: number = -1;
  private state_: EndpointState = { phase: EndpointPhase.UNKNOWN, endpoint: null, ageMs: -1 };
  private listener_: EndpointListener | null = null;

  /**
   * @param channel 共享文件夹通道
   * @param fingerprintOf 返回本机 agentToken 的指纹；token 尚未生成时返回空串，
   *        此时跳过指纹比对（首次部署还没建 token，不能因此判定为别人的 Agent）。
   */
  constructor(channel: ShareChannel, fingerprintOf: () => string) {
    this.channel_ = channel;
    this.fingerprintOf_ = fingerprintOf;
  }

  /** 立即读一次并返回结果（引导页进入时可同步取一次，不必等第一个轮询周期）。 */
  refreshNow(): EndpointState {
    const next: EndpointState = this.evaluate();
    this.apply(next);
    return next;
  }

  /** 开始轮询。重复调用是幂等的（先停旧的）。 */
  start(listener: EndpointListener): void {
    this.listener_ = listener;
    this.stop();
    this.refreshNow();
    this.timer_ = setInterval(() => {
      this.apply(this.evaluate());
    }, AYAKALEAF_ENDPOINT_POLL_MS);
  }

  /** 停止轮询。页面销毁/模块卸载时调用，避免定时器泄漏。 */
  stop(): void {
    if (this.timer_ >= 0) {
      clearInterval(this.timer_);
      this.timer_ = -1;
    }
  }

  /** 当前状态快照（不触发读盘）。 */
  current(): EndpointState {
    return this.state_;
  }

  /** 当前在线端点；离线时返回 null。AgentClient 用它取地址。 */
  onlineEndpoint(): EndpointDescription | null {
    return this.state_.phase === EndpointPhase.ONLINE ? this.state_.endpoint : null;
  }

  private evaluate(): EndpointState {
    const endpoint: EndpointDescription | null = this.channel_.readEndpoint();
    if (endpoint === null) {
      return { phase: EndpointPhase.ABSENT, endpoint: null, ageMs: -1 };
    }
    const now: number = Date.now();
    const heartbeat: number = typeof endpoint.heartbeatTs === 'number' ? endpoint.heartbeatTs : 0;
    const ageMs: number = heartbeat > 0 ? now - heartbeat : -1;

    const expected: string = this.fingerprintOf_();
    if (expected.length > 0 && endpoint.tokenFingerprint !== expected) {
      // 不升级为 error：用户可能同时装了第二个引擎，这属于可解释的配置状态。
      AppLogger.warn(TAG, 'endpoint.json 的 tokenFingerprint 与本机不一致，忽略该端点', null, LOG_DOMAIN_AYAKALEAF);
      return { phase: EndpointPhase.FINGERPRINT_MISMATCH, endpoint, ageMs };
    }
    if (ageMs < 0 || ageMs > AYAKALEAF_HEARTBEAT_TIMEOUT_MS) {
      return { phase: EndpointPhase.STALE, endpoint, ageMs };
    }
    return { phase: EndpointPhase.ONLINE, endpoint, ageMs };
  }

  /** 只在「实质变化」时通知：phase 变了，或在线端点地址变了。 */
  private apply(next: EndpointState): void {
    const prev: EndpointState = this.state_;
    this.state_ = next;
    const phaseChanged: boolean = prev.phase !== next.phase;
    const addressChanged: boolean = EndpointDiscovery.addressOf(prev.endpoint) !== EndpointDiscovery.addressOf(next.endpoint);
    const stateChanged: boolean = prev.endpoint !== next.endpoint && next.endpoint !== null
      && prev.endpoint !== null && prev.endpoint.state !== next.endpoint.state;
    if (!phaseChanged && !addressChanged && !stateChanged) return;
    if (this.listener_ !== null) this.listener_(next);
  }

  private static addressOf(endpoint: EndpointDescription | null): string {
    if (endpoint === null) return '';
    return `${endpoint.ip}:${endpoint.agentPort}`;
  }
}
