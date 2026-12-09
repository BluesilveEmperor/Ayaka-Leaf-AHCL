/**
 * AyakaleafCollabJoinPage.ets — 「仅加入协作」精简模式（US-K v1 / FR-053 / T109）。
 *
 * 面向非托管设备（phone/tablet，FR-003：托管特性仅 2in1 可见）或选择轻量形态的
 * 2in1 用户（D28「或用户选择时」）：页面不含任何托管入口，只保留
 * 「粘贴邀请码（自动识别整段文本）→ 可选显示名 → 加入协作 → 访问地址列表 →
 * 打开工作台」这一条链路。
 *
 * 编排事实与完整协作页（AyakaleafCollabPage）一致：组网组件下载、寻房主、
 * 逐端口转发全部在 VM 内 agent.js 的 collab 子系统，本页经 CollabJoinService
 * （T108）调 AgentClient 并轮询快照，不重复业务逻辑。
 *
 * 引擎就绪门控（US-K AC3）：加入入口依赖本机融合引擎在线（EasyTier 跑在
 * 本机虚机里，引擎不在线则加入无从发生）。引擎离线/通道不可用时按钮置灰并
 * 给出说明，不报错；在线后自动恢复。
 *
 * 门面来源二选一：宿主传入（2in1 服务台 PageMode.JOIN，复用服务台的端点
 * 发现与 Agent 客户端）或本页自建（非托管设备页签根，自持端点发现轮询，
 * aboutToDisappear 停止，避免定时器泄漏）。
 */
import { common, Want } from '@kit.AbilityKit';
import { pasteboard } from '@kit.BasicServicesKit';
import {
  ThemeColors, DistributionPolicy, AppLogger,
  COLOR_ERROR, COLOR_SUCCESS, COLOR_TEXT_SECONDARY, COLOR_WARNING,
} from 'commons';
import {
  AgentTaskProgress, AyakaleafService, CollabJoinService, CollabStatusView,
  EndpointPhase, EndpointState,
} from 'feature_ayakaleaf';
import { AyakaleafCollabPage } from './AyakaleafCollabPage';

const TAG = 'AHCL.CollabJoin';

/** 会话快照轮询间隔：就绪后成员/节点数按此刷新。 */
const STATUS_POLL_MS: number = 3000;

/** 邀请码输入框上限：留出「整段粘贴」的冗余（识别由正则完成）。 */
const CODE_INPUT_MAX: number = 128;

@Component
export struct AyakaleafCollabJoinPage {
  @Prop theme: ThemeColors = {} as ThemeColors;
  @Prop topSafeHeight: number = 0;
  @Prop bottomSafeHeight: number = 0;

  /** 宿主已建好的服务门面（2in1 服务台进入时传入，复用其端点发现）；留空则本页自建。 */
  service: AyakaleafService | null = null;
  /** 是否显示返回（2in1 从服务台进入时为 true；非托管设备本页是页签根，无返回）。 */
  showBack: boolean = false;
  onBack: () => void = (): void => {};

  // ---- 通道与引擎就绪（加入入口的置灰依据） ----
  @State private channelReady: boolean = true;
  @State private engineOnline: boolean = false;
  @State private engineHint: string = '';
  // ---- 会话快照（collabStatus 的直映） ----
  @State private role: string = 'none';
  @State private stage: string = 'idle';
  @State private statusText: string = '';
  @State private addresses: string[] = [];
  // ---- 本地操作态 ----
  @State private busy: boolean = false;
  @State private progress: number = 0;
  @State private phase: string = '';
  @State private codeInput: string = '';
  @State private displayNameInput: string = '';
  @State private errorText: string = '';
  @State private noticeText: string = '';

  private context_: common.UIAbilityContext = AppStorage.get<common.UIAbilityContext>('uiAbilityContext')!;
  private service_: AyakaleafService | null = null;
  private joiner_: CollabJoinService | null = null;
  /** 自建门面时本页负责端点发现的启停；复用宿主门面时不碰（宿主持有生命周期）。 */
  private ownsDiscovery_: boolean = false;
  private pollTimer: number = -1;

  aboutToAppear(): void {
    if (this.service !== null) {
      this.service_ = this.service;
      this.joiner_ = new CollabJoinService(this.service_.agent());
      this.syncEndpointState(this.service_.discovery().current());
    } else {
      // 非托管设备：本页是唯一消费者，自建门面并持有端点发现轮询。
      const created: AyakaleafService | null = AyakaleafService.create(this.context_);
      if (created === null) {
        this.channelReady = false;
        this.engineHint = '未找到公共下载目录：无法连接融合引擎内的服务代理。';
      } else {
        this.service_ = created;
        this.joiner_ = new CollabJoinService(created.agent());
        this.ownsDiscovery_ = true;
        created.discovery().start((state: EndpointState): void => { this.syncEndpointState(state); });
      }
    }
    this.pollTimer = setInterval((): void => { void this.tick(); }, STATUS_POLL_MS);
  }

  aboutToDisappear(): void {
    if (this.pollTimer >= 0) {
      clearInterval(this.pollTimer);
      this.pollTimer = -1;
    }
    if (this.ownsDiscovery_ && this.service_ !== null) {
      this.service_.discovery().stop();
    }
  }

  /** 端点状态 → 引擎就绪门控。离线各相位给出可行动说明，在线则清空提示。 */
  private syncEndpointState(state: EndpointState): void {
    this.engineOnline = state.phase === EndpointPhase.ONLINE;
    if (this.engineOnline) {
      this.engineHint = '';
      return;
    }
    switch (state.phase) {
      case EndpointPhase.STALE:
        this.engineHint = '融合引擎心跳超时：请确认引擎已启动且未休眠，加入入口就绪后自动恢复。';
        break;
      case EndpointPhase.ABSENT:
        this.engineHint = '未检测到融合引擎：请先安装并启动融合引擎，再加入协作。';
        break;
      case EndpointPhase.FINGERPRINT_MISMATCH:
        this.engineHint = '检测到其它部署实例的引擎端点：请确认本机融合引擎归属后重试。';
        break;
      default:
        this.engineHint = '正在检测融合引擎…';
        break;
    }
  }

  /**
   * 轮询：复用宿主门面时同步端点状态（宿主的发现轮询在跑，这里只读快照），
   * 引擎在线时刷新会话快照。长任务进行中跳过（waitTask 回调驱动进度）；
   * 轮询失败静默——下一次 3s 自会重试，显式操作才向用户展示错误。
   */
  private async tick(): Promise<void> {
    const service: AyakaleafService | null = this.service_;
    if (service !== null && !this.ownsDiscovery_) {
      this.syncEndpointState(service.discovery().current());
    }
    if (this.busy || !this.engineOnline) return;
    const joiner: CollabJoinService | null = this.joiner_;
    if (joiner === null) return;
    try {
      const view: CollabStatusView = await joiner.status();
      this.applyStatus(view);
    } catch (_) {
      // 静默：见上。
    }
  }

  /** 快照落地：字段直映；访问地址经 CollabJoinService 统一合成（端点 IP + 本地转发端口）。 */
  private applyStatus(view: CollabStatusView): void {
    this.role = view.role;
    this.stage = view.stage;
    this.statusText = view.statusText;
    const joiner: CollabJoinService | null = this.joiner_;
    this.addresses = joiner !== null ? joiner.addressesOf(view) : [];
  }

  // ---- 加入 ----

  private async join(): Promise<void> {
    const joiner: CollabJoinService | null = this.joiner_;
    if (joiner === null || this.busy) return;
    this.busy = true;
    this.errorText = '';
    this.noticeText = '';
    this.progress = 0;
    this.phase = '';
    try {
      // 邀请码识别与前置拒绝都在 CollabJoinService（识别口径与房主侧、Agent 侧同一算法）。
      const view: CollabStatusView = await joiner.join(this.codeInput, this.displayNameInput.trim(),
        (p: AgentTaskProgress): void => {
          this.progress = p.progress;
          this.phase = p.phase;
        });
      this.applyStatus(view);
      this.noticeText = '已加入协作，点击下方地址即可打开房主的工作台。';
    } catch (e) {
      this.errorText = AyakaleafCollabPage.describeFailure(e as Object);
    } finally {
      this.busy = false;
    }
  }

  // ---- 停止 ----

  private async stopSession(): Promise<void> {
    const joiner: CollabJoinService | null = this.joiner_;
    if (joiner === null || this.busy) return;
    this.busy = true;
    this.errorText = '';
    try {
      await joiner.stop();
      this.role = 'none';
      this.stage = 'idle';
      this.statusText = '';
      this.addresses = [];
      this.noticeText = '协作已停止。';
    } catch (e) {
      this.errorText = AyakaleafCollabPage.describeFailure(e as Object);
    } finally {
      this.busy = false;
    }
  }

  // ---- 展示辅助 ----

  /** 打开工作台：主端口地址（首条，英文界面）交给系统浏览器。 */
  private async openWorkbench(): Promise<void> {
    if (this.addresses.length === 0) return;
    const url: string = this.addresses[0];
    // 上架轨不外跳浏览器（与更新日志页同一政策），引导手动复制。
    if (DistributionPolicy.isStore()) {
      this.noticeText = '当前发布轨道无法打开浏览器，请复制地址后手动访问：' + url;
      return;
    }
    const want: Want = {
      action: 'ohos.want.action.viewData',
      entities: ['entity.system.browsable'],
      uri: url,
    };
    try {
      await this.context_.startAbility(want);
    } catch (e) {
      AppLogger.warn(TAG, '打开工作台失败', e as Object);
      this.errorText = '无法打开浏览器，请复制地址后手动访问：' + url;
    }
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

  build() {
    Column() {
      // ---- 标题栏 ----
      Row({ space: 8 }) {
        if (this.showBack) {
          Text('返回')
            .fontSize(14)
            .fontColor(this.theme.textPrimary ?? '#000000')
            .padding({ left: 10, right: 10, top: 6, bottom: 6 })
            .onClick((): void => { this.onBack(); })
        }
        Text('加入协作')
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
          // 通道不可用：门面拿不到时提前说明并保持置灰，而不是让每次操作都报错。
          if (!this.channelReady) {
            Column({ space: 6 }) {
              Text('协作通道不可用')
                .fontSize(14)
                .fontWeight(FontWeight.Medium)
                .fontColor(COLOR_WARNING)
              Text(this.engineHint)
                .fontSize(12)
                .fontColor(COLOR_TEXT_SECONDARY)
                .width('100%')
            }
            .alignItems(HorizontalAlign.Start)
            .width('100%')
            .padding(14)
            .borderRadius(12)
            .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
          }

          // 引擎未就绪：加入入口置灰的说明（US-K AC3：给出说明，不报错）。
          if (this.channelReady && !this.engineOnline) {
            Text(this.engineHint)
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

          // ---- 会话进行中（working / ready）：状态卡 ----
          if (this.role === 'guest' && (this.stage === 'working' || this.stage === 'ready')) {
            Column({ space: 10 }) {
              Row({ space: 8 }) {
                Text('已加入房主的协作')
                  .fontSize(16)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(this.theme.textPrimary ?? '#000000')
                Blank()
                Text(AyakaleafCollabJoinPage.stageLabel(this.stage))
                  .fontSize(13)
                  .fontColor(AyakaleafCollabJoinPage.stageColor(this.stage))
              }
              .width('100%')

              if (this.statusText.length > 0) {
                Text(this.statusText)
                  .fontSize(13)
                  .fontColor(COLOR_TEXT_SECONDARY)
                  .width('100%')
              }

              // 访问地址列表：主端口为英文界面，其余为房主启用的语言端口。
              if (this.addresses.length > 0) {
                Column({ space: 8 }) {
                  Text('工作台地址（主端口为英文界面，其余为房主启用的语言）')
                    .fontSize(12)
                    .fontColor(COLOR_TEXT_SECONDARY)
                    .width('100%')
                  ForEach(this.addresses, (address: string) => {
                    Row({ space: 8 }) {
                      Text(address)
                        .fontSize(14)
                        .fontColor(this.theme.textPrimary ?? '#000000')
                        .layoutWeight(1)
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                      Button('复制')
                        .height(32)
                        .fontSize(12)
                        .onClick((): void => {
                          this.copyText(address, '地址已复制，在浏览器打开即可。');
                        })
                    }
                    .width('100%')
                  }, (address: string): string => address)
                }
                .width('100%')
                .alignItems(HorizontalAlign.Start)

                // 打开工作台：主端口地址交给系统浏览器（应用内工作台指向本机托管栈，访客不适用）。
                if (this.stage === 'ready') {
                  Button('打开工作台')
                    .width('100%')
                    .height(44)
                    .enabled(!this.busy)
                    .onClick((): void => { void this.openWorkbench(); })
                }
              }

              Button('退出协作')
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

          // ---- 未入会话（none / idle / failed）：加入卡片 ----
          if (this.role !== 'guest' || this.stage === 'idle' || this.stage === 'failed') {
            Column({ space: 10 }) {
              Text('输入邀请码')
                .fontSize(16)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.theme.textPrimary ?? '#000000')
              TextInput({ placeholder: '粘贴房主分享的邀请码（任意包含邀请码的文本均可）', text: this.codeInput })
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
              Button(this.busy ? '处理中…' : '加入协作')
                .width('100%')
                .height(44)
                .enabled(!this.busy && this.channelReady && this.engineOnline)
                .onClick((): void => { void this.join(); })
              // 引擎未就绪时按钮置灰，这里解释原因（AC3：说明，不报错）。
              if (this.channelReady && !this.engineOnline) {
                Text('需融合引擎在线后才能加入：引擎就绪后此按钮自动恢复。')
                  .fontSize(12)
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
              Text('加入后自动建立到房主的端口转发；首次加入需在虚机内下载组网组件（约 20MB，逐文件校验）。')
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
