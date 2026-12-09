/**
 * CollabJoinService.ets — 「仅加入协作」精简模式的应用侧编排（US-K v1 / FR-053 / T108）。
 *
 * 面向非托管设备（phone/tablet）或仅需加入他人协作的用户：界面隐藏托管入口，
 * 只保留「粘贴邀请码（自动识别整段文本）→ 可选显示名 → 加入协作 → 访问地址
 * 列表 → 打开工作台」。本服务把这条链路收敛到一处，加入页（T109）只消费：
 *
 *   - extractCode：整段文本自动识别（转发 InviteCode.find，识别口径与
 *     房主侧生成、Agent 侧校验三方同一算法）；
 *   - join：识别 → Agent 长任务（组件下载 + 组网 + 寻找房主 + 逐端口转发）；
 *   - addressesOf：会话快照 → 可访问地址列表（端点 IP + 本地转发端口）；
 *   - status / stop：轮询与停止（与完整协作页共用 Agent 契约）。
 *
 * 失败语义与 PackageManager 同约定：请求层失败（离线 / 邀请码非法）抛
 * AgentApiError；任务受理后失败（找不到房主 / 转发失败）同样以 AgentApiError
 * 携带 Agent 的 error 文案抛出——加入模式没有「开始了没成」的中间态可展示，
 * 统一一个错误出口给页面渲染。
 */
import { AgentApiError, AgentTaskProgress, CollabStatusView } from '../agent/AgentModels';
import { AgentClient } from '../agent/AgentClient';
import { InviteCode } from './InviteCode';

export class CollabJoinService {
  private readonly agent_: AgentClient;

  constructor(agent: AgentClient) {
    this.agent_ = agent;
  }

  /**
   * 整段文本自动识别邀请码。
   * 返回规范形式 A/XXXX-XXXX-XXXX-XXXX；未识别到返回空串（页面据此提示）。
   */
  static extractCode(text: string): string {
    return InviteCode.find(text);
  }

  /**
   * 加入协作。rawText 可为任意包含邀请码的文本（粘贴原文即可，不必清洗）。
   * 邀请码非法在发请求前拒绝（省一次注定失败的 NAT 往返）；识别通过后交给
   * Agent 长任务，返回就绪后的会话快照。
   */
  async join(rawText: string, displayName: string,
    onProgress: ((progress: AgentTaskProgress) => void) | null): Promise<CollabStatusView> {
    const code: string = InviteCode.find(rawText.trim());
    if (code.length === 0) {
      throw new AgentApiError('bad_invite_code',
        '邀请码无效：请粘贴房主分享的邀请码（形如 A/XXXX-XXXX-XXXX-XXXX）');
    }
    return await this.agent_.collabJoin(code, displayName, onProgress);
  }

  /**
   * 访问地址列表：会话快照的每条本地转发 → http://<端点 IP>:<本地端口>。
   * 首条为主端口（英文界面），其余为房主启用的语言端口。
   */
  addressesOf(status: CollabStatusView): string[] {
    const ip: string = this.agent_.endpointIp();
    const addresses: string[] = [];
    for (const forward of status.forwards) {
      addresses.push(`http://${ip.length > 0 ? ip : '引擎地址'}:${forward.localPort}`);
    }
    return addresses;
  }

  /** 会话快照（加入页轮询用；未加入时 role=none / stage=idle）。 */
  async status(): Promise<CollabStatusView> {
    return await this.agent_.collabStatus();
  }

  /** 停止协作会话（幂等）。 */
  async stop(): Promise<void> {
    await this.agent_.collabStop();
  }
}
