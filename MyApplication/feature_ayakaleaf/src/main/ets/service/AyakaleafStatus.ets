/**
 * AyakaleafStatus.ets — Ayakaleaf 托管的单实例状态机与事件广播。
 *
 * 为什么要有独立状态机：这个功能的「当前状态」来自三个不同来源——
 *   - 共享文件夹（部署过没有？有没有心跳？）
 *   - Agent HTTP（服务栈在跑吗？）
 *   - 用户操作（点了启动/停止，正在等结果）
 * 三者在时间上不一致是常态（心跳 5s 一次、探活 180s 超时、HTTP 3s 超时）。
 * 如果 UI 直接读这三个来源，就会出现「按钮显示运行中但页面打不开」这类
 * 自相矛盾的画面。所以统一收敛到这里：只有状态机有资格说「现在是什么状态」。
 *
 * 七态（比参考项目多一个 EngineOffline）：
 *   NOT_DEPLOYED   —— 共享文件夹里没有心跳，从未部署（引导页）
 *   ENGINE_OFFLINE —— 部署过，但心跳过期；通常是融合引擎没启动/休眠（引导页 + 恢复提示）
 *   STOPPED        —— 引擎在线且服务栈已停（可启动）
 *   STARTING       —— 已下发启动，正在等探活
 *   RUNNING        —— 探活通过，工作台可用
 *   STOPPING       —— 已下发停止，正在等进程退出
 *   ERROR          —— 启动失败/守护连续失败/Agent 返回业务错误（展示原因 + 重试）
 *
 * 迁移不是硬门禁：真实世界会出现「启动中途引擎被关掉」（STARTING → ENGINE_OFFLINE）
 * 这种表外迁移。非法迁移只记日志不阻断——宁可状态跳变，也不能把用户锁在
 * 一个永远转圈的 STARTING 里。
 */
import { AppLogger, LOG_DOMAIN_AYAKALEAF } from 'commons';

const TAG: string = 'AyakaleafStatus';

export enum AyakaleafState {
  NOT_DEPLOYED = 'not_deployed',
  ENGINE_OFFLINE = 'engine_offline',
  STOPPED = 'stopped',
  STARTING = 'starting',
  RUNNING = 'running',
  STOPPING = 'stopping',
  ERROR = 'error',
}

/** 状态快照。detail 是可直接展示给用户的一句话说明（失败原因/当前阶段）。 */
export interface AyakaleafStatusSnapshot {
  state: AyakaleafState;
  detail: string;
  /** 最近一次状态变更的时间戳（毫秒）。UI 用它做「3 秒前更新」提示。 */
  changedAt: number;
}

export type AyakaleafStatusListener = (snapshot: AyakaleafStatusSnapshot) => void;

/** 允许的迁移表。仅用于诊断日志，不做阻断。 */
const ALLOWED_TRANSITIONS: Map<AyakaleafState, AyakaleafState[]> = new Map([
  [AyakaleafState.NOT_DEPLOYED, [AyakaleafState.ENGINE_OFFLINE, AyakaleafState.STOPPED, AyakaleafState.STARTING, AyakaleafState.ERROR]],
  [AyakaleafState.ENGINE_OFFLINE, [AyakaleafState.STOPPED, AyakaleafState.STARTING, AyakaleafState.RUNNING, AyakaleafState.ERROR, AyakaleafState.NOT_DEPLOYED]],
  [AyakaleafState.STOPPED, [AyakaleafState.STARTING, AyakaleafState.ENGINE_OFFLINE, AyakaleafState.ERROR, AyakaleafState.NOT_DEPLOYED]],
  [AyakaleafState.STARTING, [AyakaleafState.RUNNING, AyakaleafState.ERROR, AyakaleafState.ENGINE_OFFLINE, AyakaleafState.STOPPING]],
  [AyakaleafState.RUNNING, [AyakaleafState.STOPPING, AyakaleafState.ENGINE_OFFLINE, AyakaleafState.ERROR]],
  [AyakaleafState.STOPPING, [AyakaleafState.STOPPED, AyakaleafState.ERROR, AyakaleafState.ENGINE_OFFLINE]],
  [AyakaleafState.ERROR, [AyakaleafState.STARTING, AyakaleafState.STOPPED, AyakaleafState.ENGINE_OFFLINE, AyakaleafState.NOT_DEPLOYED]],
]);

export class AyakaleafStatus {
  private static instance_: AyakaleafStatus | null = null;

  private snapshot_: AyakaleafStatusSnapshot = {
    state: AyakaleafState.NOT_DEPLOYED,
    detail: '',
    changedAt: 0
  };
  private listeners_: AyakaleafStatusListener[] = [];

  static instance(): AyakaleafStatus {
    if (AyakaleafStatus.instance_ === null) AyakaleafStatus.instance_ = new AyakaleafStatus();
    return AyakaleafStatus.instance_;
  }

  /** 当前快照。返回副本，避免调用方改到内部状态。 */
  snapshot(): AyakaleafStatusSnapshot {
    return { state: this.snapshot_.state, detail: this.snapshot_.detail, changedAt: this.snapshot_.changedAt };
  }

  state(): AyakaleafState {
    return this.snapshot_.state;
  }

  /** 是否处于「可以打开工作台」的状态。 */
  isRunnable(): boolean {
    return this.snapshot_.state === AyakaleafState.RUNNING;
  }

  /** 是否正在过渡（启停中）；UI 据此禁用按钮，防止连点。 */
  isTransitioning(): boolean {
    return this.snapshot_.state === AyakaleafState.STARTING || this.snapshot_.state === AyakaleafState.STOPPING;
  }

  /**
   * 设置状态。同状态同 detail 不触发广播（轮询会高频调用它，必须去重）。
   * 非法迁移只记 warn——见文件头的理由。
   */
  setState(next: AyakaleafState, detail: string = ''): void {
    const prev: AyakaleafStatusSnapshot = this.snapshot_;
    if (prev.state === next && prev.detail === detail) return;
    if (prev.state !== next) {
      const allowed: AyakaleafState[] | undefined = ALLOWED_TRANSITIONS.get(prev.state);
      if (allowed !== undefined && allowed.indexOf(next) < 0) {
        AppLogger.warn(TAG, `非预期状态迁移 ${prev.state} → ${next}`, null, LOG_DOMAIN_AYAKALEAF);
      }
      AppLogger.info(TAG, `状态 ${prev.state} → ${next}${detail.length > 0 ? ` (${detail})` : ''}`, LOG_DOMAIN_AYAKALEAF);
    }
    this.snapshot_ = { state: next, detail, changedAt: Date.now() };
    this.broadcast(this.snapshot_);
  }

  /** 订阅状态变化，返回取消订阅函数。页面 aboutToDisappear 必须调用它。 */
  subscribe(listener: AyakaleafStatusListener): () => void {
    this.listeners_.push(listener);
    listener(this.snapshot());
    return (): void => {
      const index: number = this.listeners_.indexOf(listener);
      if (index >= 0) this.listeners_.splice(index, 1);
    };
  }

  /** 重置（仅测试与「彻底移除部署」使用）。 */
  reset(): void {
    this.setState(AyakaleafState.NOT_DEPLOYED, '');
  }

  private broadcast(snapshot: AyakaleafStatusSnapshot): void {
    // 复制一份再遍历：监听器里可能取消订阅，直接遍历原数组会漏掉后续项。
    const listeners: AyakaleafStatusListener[] = this.listeners_.slice();
    for (const listener of listeners) {
      try {
        listener(snapshot);
      } catch (e) {
        AppLogger.warn(TAG, '状态监听器抛错（已忽略）', e as Object, LOG_DOMAIN_AYAKALEAF);
      }
    }
  }
}
