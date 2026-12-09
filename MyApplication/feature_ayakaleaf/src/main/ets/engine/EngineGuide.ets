/**
 * EngineGuide.ets — 融合开发引擎的引导判定与分步文案。
 *
 * 关键约束（决定了整个引导设计）：**应用无法直接检测引擎是否安装**。
 * 融合开发引擎是宿主系统里的独立应用，AMCL 沙箱既读不到它的安装记录，
 * 也执行不了它的 `loh` 命令。因此「引擎是否就绪」只能用一个可观测的代理指标推断：
 *
 *     共享文件夹是否可读写 → 说明引擎已启动且挂载成功
 *     共享文件夹里有心跳   → 说明 Agent 已部署且正在运行
 *
 * 这个推断是单向的：可写一定代表引擎在跑；不可写**不能**断定没装引擎
 * （也可能只是路径设错、权限没给、或目录属主不对）。所以文案必须把
 * 「可能是哪几种情况」列清楚，而不是武断地说「未安装」。
 *
 * 本类只产出「阶段 + 文案 + 命令」，不做 IO（读写探测在 ShareChannel，
 * 心跳在 EndpointDiscovery）。这样引导页可以纯粹按状态渲染，也便于单测。
 */
import { AYAKALEAF_VM_SHARE_MOUNT, AYAKALEAF_SHARE_DIR_NAME } from 'commons';
import { EndpointPhase } from './EndpointDiscovery';
import { ShareProbeResult } from '../agent/AgentModels';

/** 引导阶段。UI 按它决定展示哪一步为「当前步」。 */
export enum GuidePhase {
  /** 共享文件夹不可读写：可能没装引擎 / 引擎没启动 / 共享没设置 / 权限不足。 */
  SHARE_UNUSABLE = 'share_unusable',
  /** 共享文件夹可用但还没写入引导件。 */
  READY_TO_WRITE = 'ready_to_write',
  /**
   * 引导件已写入，等安装命令生效（endpoint.json 出现心跳）。
   *
   * 注意：这里**不能**再拆出「命令已执行但还没心跳」的独立阶段——应用无法观测
   * 引擎终端的执行动作，只能看到心跳的有无。「还没执行」与「执行了但失败」在
   * 应用侧完全同构，硬造两个阶段会让 UI 显示一个它根本没证据的状态。
   */
  WAIT_HEARTBEAT = 'wait_heartbeat',
  /** 心跳正常，部署完成。 */
  DEPLOYED = 'deployed',
}

export enum GuideStepStatus {
  DONE = 'done',
  CURRENT = 'current',
  PENDING = 'pending',
}

export interface GuideStep {
  /** 稳定 id，供 UI 做 key 与埋点。 */
  id: string;
  title: string;
  /** 该步骤的具体操作说明（可直接展示，含路径与命令）。 */
  detail: string;
  status: GuideStepStatus;
}

export class EngineGuide {
  private readonly probe_: ShareProbeResult | null;
  private readonly bootstrapWritten_: boolean;
  private readonly endpointPhase_: EndpointPhase;

  /**
   * @param probe 共享文件夹读写探测结果；null 表示拿不到公共下载目录
   * @param bootstrapWritten 引导件是否已写入 bootstrap/
   * @param endpointPhase 端点发现的当前判定
   */
  constructor(probe: ShareProbeResult | null, bootstrapWritten: boolean, endpointPhase: EndpointPhase) {
    this.probe_ = probe;
    this.bootstrapWritten_ = bootstrapWritten;
    this.endpointPhase_ = endpointPhase;
  }

  /** 当前引导阶段。判定顺序：心跳 > 共享可用性 > 引导件是否已写。 */
  phase(): GuidePhase {
    if (this.endpointPhase_ === EndpointPhase.ONLINE || this.endpointPhase_ === EndpointPhase.STALE) {
      // STALE 也算「部署过」：文件在，只是引擎关了。引导页应提示去启动引擎，
      // 而不是让用户从头再装一遍。
      return GuidePhase.DEPLOYED;
    }
    if (this.probe_ === null || !this.probe_.ok) {
      return GuidePhase.SHARE_UNUSABLE;
    }
    if (this.bootstrapWritten_) {
      // 引导件已写但没有心跳：可能是命令还没执行，也可能是执行了但失败。
      // 两种都归到同一阶段，靠文案把「如果已经执行过」的分支说清楚。
      return GuidePhase.WAIT_HEARTBEAT;
    }
    return GuidePhase.READY_TO_WRITE;
  }

  /**
   * 共享文件夹在引擎内的挂载路径。
   *
   * 两种合法布局（install.sh 已自适应）：
   *   - 用户共享 ayakaleaf-share 本身 → /mnt/linux_share/bootstrap
   *   - 用户共享父目录 com.overleaf.ahcl.huawei.com → /mnt/linux_share/ayakaleaf-share/bootstrap
   * 推荐前者（路径短、命令简单），所以主命令按前者给，后者作备注。
   */
  shareMountPath(): string {
    return AYAKALEAF_VM_SHARE_MOUNT;
  }

  /** 主安装命令（推荐布局）。 */
  installCommand(): string {
    return `sudo bash ${AYAKALEAF_VM_SHARE_MOUNT}/bootstrap/install.sh`;
  }

  /** 备选安装命令（共享了父目录时用）。 */
  alternateCommand(): string {
    return `sudo bash ${AYAKALEAF_VM_SHARE_MOUNT}/${AYAKALEAF_SHARE_DIR_NAME}/bootstrap/install.sh`;
  }

  /** 离线安装命令（stack 包已放进 incoming/ 时）。 */
  offlineInstallCommand(): string {
    return `sudo bash ${AYAKALEAF_VM_SHARE_MOUNT}/bootstrap/install.sh --offline`;
  }

  /** 共享文件夹的宿主侧路径（用于文案里告诉用户该共享哪个目录）。 */
  hostSharePath(): string {
    return this.probe_ !== null ? this.probe_.root : '';
  }

  /**
   * 四步引导。每步都给出「现在该做什么」，不写泛泛而谈的说明——
   * 用户是在另一台设备（引擎终端）上操作，文案必须能直接照做。
   */
  steps(): GuideStep[] {
    const phase: GuidePhase = this.phase();
    const order: GuidePhase[] = [
      GuidePhase.SHARE_UNUSABLE, GuidePhase.READY_TO_WRITE, GuidePhase.WAIT_HEARTBEAT, GuidePhase.DEPLOYED,
    ];
    const currentIndex: number = order.indexOf(phase);
    const statusOf = (index: number): GuideStepStatus => {
      if (index < currentIndex) return GuideStepStatus.DONE;
      if (index === currentIndex) return GuideStepStatus.CURRENT;
      return GuideStepStatus.PENDING;
    };

    const steps: GuideStep[] = [];
    steps.push({
      id: 'engine-share',
      title: '1. 启动融合开发引擎并共享文件夹',
      detail: this.shareDetail(),
      status: statusOf(0),
    });
    steps.push({
      id: 'write-bootstrap',
      title: '2. 写入引导文件',
      detail: this.bootstrapWritten_
        ? '引导文件已写入共享文件夹的 bootstrap/ 目录。'
        : '点击下方「写入引导文件」，把安装脚本与 Agent 放到共享文件夹里。',
      status: statusOf(1),
    });
    steps.push({
      id: 'run-install',
      title: '3. 在引擎终端执行安装命令',
      detail: this.commandDetail(),
      status: this.bootstrapWritten_ ? statusOf(2) : GuideStepStatus.PENDING,
    });
    steps.push({
      id: 'wait-heartbeat',
      title: '4. 等待应用自动发现服务',
      detail: this.heartbeatDetail(),
      status: this.bootstrapWritten_ ? statusOf(3) : GuideStepStatus.PENDING,
    });
    return steps;
  }

  private shareDetail(): string {
    const hostPath: string = this.hostSharePath();
    const target: string = hostPath.length > 0 ? hostPath : '公共下载目录下的 com.overleaf.ahcl.huawei.com/ayakaleaf-share';
    if (this.probe_ !== null && this.probe_.ok) {
      return `共享文件夹已就绪：${hostPath}。引擎内可直接访问 ${AYAKALEAF_VM_SHARE_MOUNT}。`;
    }
    const reason: string = this.probe_ !== null ? this.probe_.reason : '未找到公共下载目录';
    return `请打开「融合开发引擎」（应用市场可安装）→ 启动 Linux 环境 → 在设置中把 ${target} 设为共享文件夹。`
      + `\n当前探测结果：${reason}。`
      + `\n如果已设置仍不可写：检查是否授予了 AMCL「下载目录」读写权限，以及该目录属主是否可写。`;
  }

  private commandDetail(): string {
    if (!this.bootstrapWritten_) return '先完成第 2 步，命令才会有效。';
    if (this.endpointPhase_ === EndpointPhase.ONLINE) return '已完成。';
    return `在引擎的 Linux 终端里执行：\n${this.installCommand()}`
      + `\n\n若你在引擎里共享的是 com.overleaf.ahcl.huawei.com 父目录，改用：\n${this.alternateCommand()}`
      + `\n\n离线安装（stack 包已放进 incoming/）加 --offline。`
      + `\n\n如果已经执行过但本页仍停在此步：在终端执行 ayakaleaf status 查看进度，或看 /opt/ayakaleaf/logs/agent.log。`;
  }

  private heartbeatDetail(): string {
    switch (this.endpointPhase_) {
      case EndpointPhase.ONLINE:
        return '已发现服务端点，部署完成。可以回到服务台启动服务栈。';
      case EndpointPhase.STALE:
        return '曾经部署过，但心跳已过期——引擎可能已关机或休眠。启动引擎后会自动恢复。';
      case EndpointPhase.FINGERPRINT_MISMATCH:
        return '发现另一个部署实例的心跳，但凭据与本机不一致。请重新写入引导文件并重跑安装命令。';
      default:
        return '安装命令执行完成后，应用会自动发现服务（每 10 秒检查一次，通常几秒内完成）。';
    }
  }
}
