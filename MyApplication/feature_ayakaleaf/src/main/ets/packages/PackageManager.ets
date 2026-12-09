/**
 * PackageManager.ets — US-D 宏包面板的应用侧编排服务。
 *
 * 职责：把 Agent 的 tlmgr 长任务（search / install / remove）翻译成页面可直接
 * 渲染的 PackageTask（进度 + 阶段 + 日志尾部 + 安装态），并做两件 Agent 做不了的事：
 *   1. 客户端侧包名前置校验——不合格的名字在发请求之前就拒绝，省一次注定失败的
 *      NAT 往返（正则与 agent.js 的 TLMGR_PKG_RE 逐字对齐，两侧漂移会表现为
 *      「一边过一边拒」，所以改任何一边都必须同步另一边）；
 *   2. 离线分流——引擎离线（endpoint 缺失）时 AgentClient 抛 unreachable 类错误，
 *      页面据此显示「检查引擎」引导；引擎在线但虚机断网时，Agent 侧联网探测会把
 *      失败写进任务 error（「引擎未联网…」），两者在 UI 上是不同的提示路径。
 *
 * 失败语义约定：请求本身失败（离线 / 名字非法 / TeX Live 缺失）→ 抛 AgentApiError；
 * 任务受理后失败（仓库无此包 / 下载中断）→ 正常返回 state=failed 的 PackageTask，
 * error 字段可直接展示。前者是「没开始」，后者是「开始了没成」，页面的展示位置不同。
 */
import { AppLogger, LOG_DOMAIN_AYAKALEAF } from 'commons';
import { AgentApiError, AgentTaskHandle, AgentTaskProgress } from '../agent/AgentModels';
import { AgentClient, TlmgrAction } from '../agent/AgentClient';

const TAG: string = 'PackageManager';

/** 宏包名合法性：CTAN 命名字符集（与 agent.js 的 TLMGR_PKG_RE 对齐）。 */
const PKG_NAME_RE: RegExp = /^[A-Za-z0-9][A-Za-z0-9._+-]{0,127}$/;

/** 宏包安装态三值：查询/操作后才知道，未查询时是 UNKNOWN 而不是「未安装」。 */
export enum PackageInstallState {
  /** 未知：未查询过，或查询结果里没有安装态。 */
  UNKNOWN = 0,
  /** 已安装（本地 tlpdb 标记 Yes）。 */
  INSTALLED = 1,
  /** 未安装（仓库有此包但本地没有）。 */
  NOT_INSTALLED = 2,
}

/** tlmgr 任务的应用侧视图；progress 为 0~100，logTail 是可直接展示的日志尾部。 */
export interface PackageTask {
  taskId: string;
  action: TlmgrAction;
  pkgName: string;
  /** running | done | failed。 */
  state: string;
  progress: number;
  /** 可直接展示的阶段文案。 */
  phase: string;
  /** 命令输出尾部；运行中随轮询更新。 */
  logTail: string;
  /** 失败时的可展示原因；其余态为空串。 */
  error: string;
  /** 安装态：done 态下有意义，UNKNOWN 表示未查询/未知。 */
  installed: PackageInstallState;
}

export class PackageManager {
  private readonly agent_: AgentClient;

  constructor(agent: AgentClient) {
    this.agent_ = agent;
  }

  /** 客户端侧包名校验。不合格抛业务错（message 可直接展示），合格返回修剪后的名字。 */
  static validatePkgName(pkg: string): string {
    const name: string = pkg.trim();
    if (name.length === 0) {
      throw new AgentApiError('bad_package', '请输入宏包名（例如 amsmath、ctex、tikz）');
    }
    if (!PKG_NAME_RE.test(name)) {
      throw new AgentApiError('bad_package',
        `宏包名「${name}」不合法：仅允许字母、数字与 . _ + -，且以字母或数字开头`);
    }
    return name;
  }

  /** 查询宏包（本地 tlpdb 优先，未命中 Agent 会联网重查；离线时 error 给出明确提示）。 */
  async search(pkg: string, onProgress: ((task: PackageTask) => void) | null): Promise<PackageTask> {
    return await this.run(TlmgrAction.SEARCH, pkg, onProgress);
  }

  /** 在线安装宏包；离线/断网时返回 state=failed 的任务（Agent 前置联网探测）。 */
  async install(pkg: string, onProgress: ((task: PackageTask) => void) | null): Promise<PackageTask> {
    return await this.run(TlmgrAction.INSTALL, pkg, onProgress);
  }

  /** 卸载宏包（本地操作，无需联网）。 */
  async remove(pkg: string, onProgress: ((task: PackageTask) => void) | null): Promise<PackageTask> {
    return await this.run(TlmgrAction.REMOVE, pkg, onProgress);
  }

  /**
   * 发起 tlmgr 任务并轮询到终态。
   *
   * 进度回调每次轮询都触发（1s 一次）：页面据此刷新进度条与日志尾部；
   * 安装态在 search/install/remove 的 done 结果里带出。
   */
  private async run(action: TlmgrAction, pkg: string,
    onProgress: ((task: PackageTask) => void) | null): Promise<PackageTask> {
    const name: string = PackageManager.validatePkgName(pkg);
    const handle: AgentTaskHandle = await this.agent_.tlmgr(action, name);

    const finalProgress: AgentTaskProgress = await this.agent_.waitTask(handle.taskId,
      (progress: AgentTaskProgress): void => {
        if (onProgress !== null) {
          onProgress(PackageManager.fromProgress(progress, action, name));
        }
      });
    const task: PackageTask = PackageManager.fromProgress(finalProgress, action, name);
    if (task.state === 'failed') {
      AppLogger.warn(TAG, `tlmgr ${action} ${name} 失败：${task.error}`, null, LOG_DOMAIN_AYAKALEAF);
    } else {
      AppLogger.info(TAG, `tlmgr ${action} ${name} 完成（安装态 ${task.installed}）`, LOG_DOMAIN_AYAKALEAF);
    }
    return task;
  }

  /** Agent 进度 → 应用侧任务视图。字段逐一判空：旧版 Agent 没有 logTail/result。 */
  private static fromProgress(progress: AgentTaskProgress, action: TlmgrAction,
    pkg: string): PackageTask {
    let installed: PackageInstallState = PackageInstallState.UNKNOWN;
    const result = progress.result;
    if (result !== undefined && result !== null) {
      if (result.installed === true) {
        installed = PackageInstallState.INSTALLED;
      } else if (result.installed === false) {
        installed = PackageInstallState.NOT_INSTALLED;
      }
    }
    const logTail: string = progress.logTail !== undefined && progress.logTail !== null
      ? progress.logTail : '';
    const error: string = progress.error !== undefined && progress.error !== null
      ? progress.error : '';
    const state: string = progress.state === 'done' ? 'done'
      : progress.state === 'failed' ? 'failed' : 'running';
    return {
      taskId: progress.taskId,
      action: action,
      pkgName: pkg,
      state: state,
      progress: progress.progress,
      phase: progress.phase,
      logTail: logTail,
      error: error,
      installed: installed,
    };
  }
}
