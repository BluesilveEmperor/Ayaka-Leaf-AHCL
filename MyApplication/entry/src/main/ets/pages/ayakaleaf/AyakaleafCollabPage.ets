/**
 * AyakaleafCollabPage.ets — 远程协作（US15 / T068）。
 *
 * 角色双面板：
 *   房主——InviteCode.create() 生成邀请码，经 Agent 长任务下载 EasyTier 组件
 *   （首次约 20MB，逐源校验 SHA-256）并启动虚拟网络，把邀请码发给队友即可；
 *   访客——粘贴任意包含邀请码的文本（自动识别），加入后 Agent 逐端口建立
 *   转发，本页列出可访问的工作台地址。
 *
 * 编排全部在 VM 内 agent.js（collab 子系统），本页只调 AgentClient 的四个
 * collab 接口并展示快照；就绪后 3s 轮询刷新成员/节点数——与 PCL PageCollab
 * 的「UI 仅状态展示 + 按钮调度」同分层。
 */
import { pasteboard } from '@kit.BasicServicesKit';
import { ThemeColors, COLOR_ERROR, COLOR_SUCCESS, COLOR_TEXT_SECONDARY, COLOR_WARNING } from 'commons';
import {
  AgentApiError, AgentClient, AgentTaskProgress, CollabForwardView, CollabMemberView, CollabStatusView, InviteCode
} from 'feature_ayakaleaf';

/** 会话快照轮询间隔：就绪后成员/节点数按此刷新。 */
const STATUS_POLL_MS: number = 3000;

/** 邀请码输入框上限：留出「整段粘贴」的冗余（识别由正则完成）。 */
const CODE_INPUT_MAX: number = 128;

@Component
export struct AyakaleafCollabPage {
  @Prop theme: ThemeColors = {} as ThemeColors;
  @Prop topSafeHeight: number = 0;
  @Prop bottomSafeHeight: number = 0;

  agent: AgentClient | null = null;

  onBack: () => void = (): void => {};

  // ---- 会话快照（collabStatus 的直映） ----
  @State private role: string = 'none';
  @State private stage: string = 'idle';
  @State private statusText: string = '';
  @State private inviteCode: string = '';
  @State private forwards: CollabForwardView[] = [];
  @State private members: CollabMemberView[] = [];
  @State private connectedNodes: number = -1;
  // ---- 本地操作态 ----
  @State private busy: boolean = false;
  @State private progress: number = 0;
  @State private phase: string = '';
  @State private codeInput: string = '';
  @State private displayNameInput: string = '';
  @State private errorText: string = '';
  @State private noticeText: string = '';

  private pollTimer: number = -1;

  aboutToAppear(): void {
    void this.refreshStatus();
    this.pollTimer = setInterval((): void => {
      void this.refreshStatus();
    }, STATUS_POLL_MS);
  }

  aboutToDisappear(): void {
    if (this.pollTimer >= 0) {
      clearInterval(this.pollTimer);
      this.pollTimer = -1;
    }
  }

  /** 快照落地：字段直映，UI 按 role/stage 组合分支。 */
  private applyStatus(view: CollabStatusView): void {
    this.role = view.role;
    this.stage = view.stage;
    this.statusText = view.statusText;
    this.inviteCode = view.inviteCode;
    this.forwards = view.forwards;
    this.members = view.members;
    this.connectedNodes = view.connectedNodes;
  }

  /**
   * 轮询刷新。长任务进行中跳过（waitTask 回调驱动进度，轮询会与终态回读打架）；
   * 轮询失败静默——下一次 3s 自会重试，显式操作才向用户展示错误。
   */
  private async refreshStatus(): Promise<void> {
    if (this.agent === null || this.busy) return;
    try {
      const view: CollabStatusView = await this.agent.collabStatus();
      this.applyStatus(view);
    } catch (_) {
      // 静默：见上。
    }
  }

  // ---- 房主 ----

  private async startHost(): Promise<void> {
    const agent: AgentClient | null = this.agent;
    if (agent === null || this.busy) return;
    this.busy = true;
    this.errorText = '';
    this.noticeText = '';
    this.progress = 0;
    this.phase = '';
    try {
      const code: string = InviteCode.create();
      const view: CollabStatusView = await agent.collabHost(code, (p: AgentTaskProgress): void => {
        this.progress = p.progress;
        this.phase = p.phase;
      });
      this.applyStatus(view);
      this.noticeText = '协作已开启，把邀请码发给队友即可加入。';
    } catch (e) {
      this.errorText = AyakaleafCollabPage.describeFailure(e as Object);
    } finally {
      this.busy = false;
    }
  }

  // ---- 访客 ----

  private async join(): Promise<void> {
    const agent: AgentClient | null = this.agent;
    if (agent === null || this.busy) return;
    const found: string = InviteCode.find(this.codeInput.trim());
    if (found.length === 0) {
      this.errorText = '邀请码无效，请检查后重新输入（形如 A/XXXX-XXXX-XXXX-XXXX）';
      return;
    }
    this.busy = true;
    this.errorText = '';
    this.noticeText = '';
    this.progress = 0;
    this.phase = '';
    try {
      const view: CollabStatusView = await agent.collabJoin(found, this.displayNameInput.trim(),
        (p: AgentTaskProgress): void => {
          this.progress = p.progress;
          this.phase = p.phase;
        });
      this.applyStatus(view);
      this.noticeText = '已加入协作，点击下方地址打开队友的工作台。';
    } catch (e) {
      this.errorText = AyakaleafCollabPage.describeFailure(e as Object);
    } finally {
      this.busy = false;
    }
  }

  // ---- 停止 ----

  private async stopSession(): Promise<void> {
    const agent: AgentClient | null = this.agent;
    if (agent === null || this.busy) return;
    this.busy = true;
    this.errorText = '';
    try {
      await agent.collabStop();
      this.role = 'none';
      this.stage = 'idle';
      this.statusText = '';
      this.inviteCode = '';
      this.forwards = [];
      this.members = [];
      this.connectedNodes = -1;
      this.noticeText = '协作已停止。';
    } catch (e) {
      this.errorText = AyakaleafCollabPage.describeFailure(e as Object);
    } finally {
      this.busy = false;
    }
  }

  // ---- 展示辅助 ----

  /** 访客访问地址：虚机 NAT 地址 + 本地转发端口（Agent 侧绑 0.0.0.0）。 */
  private guestUrl(forward: CollabForwardView): string {
    const agent: AgentClient | null = this.agent;
    const ip: string = agent !== null ? agent.endpointIp() : '';
    return `http://${ip.length > 0 ? ip : '引擎地址'}:${forward.localPort}`;
  }

  /** 复制到剪贴板并提示；失败给出手动复制的兜底文案。 */
  private copyText(text: string, hint: string): void {
    const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
    pasteboard.getSystemPasteboard().setData(data).then((): void => {
      this.noticeText = hint;
    }).catch((): void => {
      this.errorText = '复制失败，请手动长按文本复制。';
    });
  }

  /** 成员主机名 → 友好标签（发现协议前缀转角色名，其余原样）。 */
  private static memberLabel(hostname: string): string {
    if (hostname.startsWith('ayaka-host-')) return '房主';
    if (hostname.startsWith('ayaka-guest-')) return '队友';
    return hostname;
  }

  /** 成员连接方式与延迟的合成文案。 */
  private static memberLinkText(member: CollabMemberView): string {
    const link: string = member.isDirect ? '直连' : '中继';
    const latency: string = member.latencyMs >= 0 ? `${Math.round(member.latencyMs)}ms` : '…';
    return `${link} · ${latency} · ${member.tunnel}`;
  }

  /** 会话卡状态行文案。 */
  private static stageLabel(stage: string): string {
    if (stage === 'working') return '正在建立…';
    if (stage === 'ready') return '协作进行中';
    if (stage === 'failed') return '协作已中断';
    return '未开启';
  }

  private static stageColor(stage: string): string {
    if (stage === 'ready') return COLOR_SUCCESS;
    if (stage === 'working') return COLOR_WARNING;
    if (stage === 'failed') return COLOR_ERROR;
    return COLOR_TEXT_SECONDARY;
  }

  /**
   * 失败 → 可展示文案。引擎离线（unreachable / engine_offline）单独分支：
   * 连 Agent 都够不到时该去查引擎，而不是重试协作。
   */
  static describeFailure(e: Object): string {
    const err = e as AgentApiError;
    if (err !== null && typeof err.code === 'string') {
      if (err.unreachable === true || err.code === 'engine_offline') {
        return '引擎未连接：请先确认融合引擎正在运行，再操作远程协作。';
      }
      return err.message;
    }
    const plain = e as Error;
    return plain.message !== undefined ? plain.message : String(e);
  }

  build() {
    Column() {
      // ---- 标题栏 ----
      Row({ space: 8 }) {
        // 返回固定在标题左侧（T114 统一）：对齐通用子页头与 HDS 返回惯例。
        Text('返回')
          .fontSize(14)
          .fontColor(this.theme.textPrimary ?? '#000000')
          .padding({ left: 10, right: 10, top: 6, bottom: 6 })
          .onClick((): void => { this.onBack(); })
        Text('远程协作')
          .fontSize(22)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.theme.textPrimary ?? '#000000')
        Blank()
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 12, bottom: 8 })

      Scroll() {
        // 内容限宽居中（T114）：宽窗不再横向铺满，与引导页/服务台同款处理。
        Column() {
        Column({ space: 14 }) {
          // 通道不可用：门面拿不到 agent 时提前说明，而不是让每次操作都报错。
          if (this.agent === null) {
            Text('协作通道不可用：无法访问融合引擎内的服务代理，请检查引擎连接后重进本页。')
              .fontSize(12)
              .fontColor(COLOR_WARNING)
              .width('100%')
          }

          // ---- 上一次失败的原因（重试入口在下方卡片里） ----
          if (this.stage === 'failed' && this.statusText.length > 0) {
            Text(this.statusText)
              .fontSize(13)
              .fontColor(COLOR_ERROR)
              .width('100%')
          }

          // ---- 会话进行中：状态卡（working / ready） ----
          if (this.role !== 'none' && (this.stage === 'working' || this.stage === 'ready')) {
            Column({ space: 10 }) {
              Row({ space: 8 }) {
                Text(this.role === 'host' ? '我是房主' : '我是队友')
                  .fontSize(16)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(this.theme.textPrimary ?? '#000000')
                Blank()
                Text(AyakaleafCollabPage.stageLabel(this.stage))
                  .fontSize(13)
                  .fontColor(AyakaleafCollabPage.stageColor(this.stage))
              }
              .width('100%')

              if (this.statusText.length > 0) {
                Text(this.statusText)
                  .fontSize(13)
                  .fontColor(COLOR_TEXT_SECONDARY)
                  .width('100%')
              }

              if (this.busy) {
                Progress({ value: this.progress, total: 100, type: ProgressType.Linear })
                  .width('100%')
                  .color(this.theme.textPrimary ?? '#000000')
                if (this.phase.length > 0) {
                  Text(this.phase)
                    .fontSize(12)
                    .fontColor(COLOR_TEXT_SECONDARY)
                    .width('100%')
                }
              }

              // 房主：邀请码即加入凭据，大字展示 + 一键复制。
              if (this.role === 'host' && this.stage === 'ready') {
                Column({ space: 8 }) {
                  Text('邀请码（发给队友即可加入，等同密钥，请勿公开分享）')
                    .fontSize(12)
                    .fontColor(COLOR_TEXT_SECONDARY)
                    .width('100%')
                  Row({ space: 8 }) {
                    Text(this.inviteCode)
                      .fontSize(18)
                      .fontWeight(FontWeight.Bold)
                      .fontColor(this.theme.textPrimary ?? '#000000')
                      .layoutWeight(1)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                    Button('复制')
                      .height(36)
                      .onClick((): void => {
                        this.copyText(this.inviteCode, '邀请码已复制，发给队友即可。');
                      })
                  }
                  .width('100%')
                }
                .width('100%')
              }

              // 访客：就绪后列出可访问的工作台地址。
              if (this.role === 'guest' && this.stage === 'ready') {
                Column({ space: 8 }) {
                  Text('工作台地址（主端口为英文界面，其余为房主启用的语言）')
                    .fontSize(12)
                    .fontColor(COLOR_TEXT_SECONDARY)
                    .width('100%')
                  ForEach(this.forwards, (forward: CollabForwardView) => {
                    Row({ space: 8 }) {
                      Text(this.guestUrl(forward))
                        .fontSize(14)
                        .fontColor(this.theme.textPrimary ?? '#000000')
                        .layoutWeight(1)
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                      Button('复制')
                        .height(32)
                        .fontSize(12)
                        .onClick((): void => {
                          this.copyText(this.guestUrl(forward), '地址已复制，在浏览器打开即可。');
                        })
                    }
                    .width('100%')
                  }, (forward: CollabForwardView): string => `${forward.localPort}-${forward.remotePort}`)
                }
                .width('100%')
                .alignItems(HorizontalAlign.Start)
              }

              // 公共节点数：-1（未知）不展示，避免误导。
              if (this.connectedNodes >= 0) {
                Text(`已连接公共节点：${this.connectedNodes} 个`)
                  .fontSize(12)
                  .fontColor(COLOR_TEXT_SECONDARY)
                  .width('100%')
              }

              // 成员列表（不含本机）。
              if (this.members.length > 0) {
                Column({ space: 6 }) {
                  ForEach(this.members, (member: CollabMemberView) => {
                    Row({ space: 8 }) {
                      Text(AyakaleafCollabPage.memberLabel(member.hostname))
                        .fontSize(13)
                        .fontWeight(FontWeight.Medium)
                        .fontColor(this.theme.textPrimary ?? '#000000')
                      Text(member.ipv4)
                        .fontSize(12)
                        .fontColor(COLOR_TEXT_SECONDARY)
                      Blank()
                      Text(AyakaleafCollabPage.memberLinkText(member))
                        .fontSize(12)
                        .fontColor(COLOR_TEXT_SECONDARY)
                    }
                    .width('100%')
                  }, (member: CollabMemberView): string => `${member.hostname}-${member.ipv4}`)
                }
                .width('100%')
              }

              Button('停止协作')
                .width('100%')
                .height(44)
                .backgroundColor(this.theme.bgPrimary ?? '#F1F3F5')
                .fontColor(COLOR_ERROR)
                .enabled(!this.busy)
                .onClick((): void => { void this.stopSession(); })
            }
            .alignItems(HorizontalAlign.Start)
            .width('100%')
            .padding(16)
            .borderRadius(12)
            .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
          }

          // ---- 未开会话（idle / failed）：操作卡片 ----
          if (this.role === 'none' || this.stage === 'idle' || this.stage === 'failed') {
            // 房主卡
            Column({ space: 10 }) {
              Text('开启协作')
                .fontSize(16)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.theme.textPrimary ?? '#000000')
              Text('在本机服务栈外建一张虚拟网：队友用邀请码加入，即可在浏览器访问你的工作台。'
                + '首次开启需在虚机内下载组网组件（约 20MB，逐文件校验）。')
                .fontSize(12)
                .fontColor(COLOR_TEXT_SECONDARY)
                .width('100%')
              Button(this.busy ? '处理中…' : '开启协作（我是房主）')
                .width('100%')
                .height(44)
                .enabled(!this.busy && this.agent !== null)
                .onClick((): void => { void this.startHost(); })
            }
            .alignItems(HorizontalAlign.Start)
            .width('100%')
            .padding(16)
            .borderRadius(12)
            .backgroundColor(this.theme.bgCard ?? '#F5F5F5')

            // 访客卡
            Column({ space: 10 }) {
              Text('加入协作')
                .fontSize(16)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.theme.textPrimary ?? '#000000')
              TextInput({ placeholder: '粘贴队友发来的邀请码（任意包含邀请码的文本均可）', text: this.codeInput })
                .height(42)
                .fontSize(13)
                .maxLength(CODE_INPUT_MAX)
                .backgroundColor(this.theme.bgInput ?? '#EEEEEE')
                .enabled(!this.busy)
                .onChange((value: string): void => { this.codeInput = value; })
              TextInput({ placeholder: '显示名（可选，仅用于展示）', text: this.displayNameInput })
                .height(42)
                .fontSize(13)
                .maxLength(32)
                .backgroundColor(this.theme.bgInput ?? '#EEEEEE')
                .enabled(!this.busy)
                .onChange((value: string): void => { this.displayNameInput = value; })
              Button(this.busy ? '处理中…' : '加入协作（我是队友）')
                .width('100%')
                .height(44)
                .enabled(!this.busy && this.agent !== null)
                .onClick((): void => { void this.join(); })
              Text('加入后自动建立到房主的端口转发，地址在会话卡里复制。')
                .fontSize(12)
                .fontColor(COLOR_TEXT_SECONDARY)
                .width('100%')
            }
            .alignItems(HorizontalAlign.Start)
            .width('100%')
            .padding(16)
            .borderRadius(12)
            .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
          }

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
        }
        .constraintSize({ maxWidth: 900 })
        .width('100%')
        // 底部 112vp：给悬浮页签栏留出净空，滚到底时末尾组件不被页签栏盖住。
        .padding({ left: 20, right: 20, bottom: 112 })
        .alignItems(HorizontalAlign.Start)
        }
        .width('100%')
        .alignItems(HorizontalAlign.Center)
      }
      .layoutWeight(1)
      .width('100%')
      .scrollBar(BarState.Off)
    }
    .width('100%')
    .height('100%')
    .padding({ top: this.topSafeHeight, bottom: this.bottomSafeHeight })
    .backgroundColor(this.theme.bgPrimary ?? '#F1F3F5')
  }
}
