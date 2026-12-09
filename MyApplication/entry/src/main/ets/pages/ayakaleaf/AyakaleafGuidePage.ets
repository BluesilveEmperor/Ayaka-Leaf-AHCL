/**
 * AyakaleafGuidePage.ets — 融合开发引擎引导页（US2）。
 *
 * 设计取向：本页是**纯视图**。所有判定（共享文件夹可写？引导件写没写？心跳有没有？）
 * 都由父级喂进来，本页只负责「按状态把该做的那件事说清楚，并提供一处可点的按钮」。
 * 这样做有两个实际好处：
 *   1. 引导页不会自己读文件——父级已经有一份探测结果，本页再探测就会出现
 *      「同一屏里两个地方说法不一致」；
 *   2. 判定逻辑全部在 EngineGuide 里，可脱离 UI 直接验证。
 *
 * 文案原则（spec US2）：用户是在**另一台设备**（融合开发引擎的 Linux 终端）上操作。
 * 所以每一步都必须给出可直接照做的路径与命令，不能写「请正确配置共享文件夹」这种
 * 需要用户自己猜的话。同时必须诚实：应用检测不到引擎是否安装，只能检测共享文件夹
 * 与心跳，因此不可用时要把「可能没装 / 装了没启动 / 没设共享 / 权限不足」列全。
 */
import { promptAction } from '@kit.ArkUI';
import { pasteboard } from '@kit.BasicServicesKit';
import { ThemeColors, COLOR_SUCCESS, COLOR_WARNING, COLOR_ERROR, COLOR_TEXT_SECONDARY } from 'commons';
import { EndpointPhase, EngineGuide, GuidePhase, GuideStep, GuideStepStatus } from 'feature_ayakaleaf';

@Component
export struct AyakaleafGuidePage {
  @Prop theme: ThemeColors = {} as ThemeColors;
  @Prop topSafeHeight: number = 0;
  /** 共享文件夹读写探测结果（父级缓存值，本页不重复探测）。 */
  @Prop probeOk: boolean = false;
  @Prop probeReason: string = '';
  @Prop shareRoot: string = '';
  /** 引导件是否已完整落盘（清单 + 逐文件大小复检通过）。 */
  @Prop bootstrapWritten: boolean = false;
  @Prop endpointPhase: EndpointPhase = EndpointPhase.UNKNOWN;
  /** 部署进行中：本页禁用主按钮，避免重复写盘。 */
  @Prop deploying: boolean = false;
  @Prop errorText: string = '';
  /** 宽窗口（LG+，T114）：双栏布局——左栏步骤阅读链，右栏命令与操作；窄窗口单列。 */
  @Prop wide: boolean = false;

  /** 写入引导文件。 */
  onDeploy: () => void = (): void => {};
  /** 重新探测共享文件夹。 */
  onRetryProbe: () => void = (): void => {};
  /** 部署完成，进入服务台。 */
  onDone: () => void = (): void => {};
  /** 返回服务台（未完成也允许离开，进度会保留）。 */
  onBack: () => void = (): void => {};

  /** 复用一个 Guide 实例，避免每次重绘都重建判定对象。 */
  private guide_(): EngineGuide {
    return new EngineGuide(
      { ok: this.probeOk, root: this.shareRoot, reason: this.probeReason },
      this.bootstrapWritten,
      this.endpointPhase
    );
  }

  private phase(): GuidePhase {
    return this.guide_().phase();
  }

  private steps(): GuideStep[] {
    return this.guide_().steps();
  }

  private stepColor(status: GuideStepStatus): string {
    if (status === GuideStepStatus.DONE) return COLOR_SUCCESS;
    if (status === GuideStepStatus.CURRENT) return COLOR_WARNING;
    return COLOR_TEXT_SECONDARY;
  }

  /** 主按钮文案：随阶段变化，保证任何阶段都有唯一的「下一步」。 */
  private primaryLabel(): string {
    if (this.deploying) return '正在写入…';
    const phase: GuidePhase = this.phase();
    if (phase === GuidePhase.DEPLOYED) return '进入服务台';
    if (phase === GuidePhase.SHARE_UNUSABLE) return '重新检测共享文件夹';
    if (phase === GuidePhase.WAIT_HEARTBEAT) return '我已执行，重新检测';
    return '写入引导文件';
  }

  private primaryEnabled(): boolean {
    return !this.deploying;
  }

  private onPrimary(): void {
    if (this.deploying) return;
    const phase: GuidePhase = this.phase();
    if (phase === GuidePhase.DEPLOYED) {
      this.onDone();
      return;
    }
    if (phase === GuidePhase.READY_TO_WRITE) {
      this.onDeploy();
      return;
    }
    // SHARE_UNUSABLE 与 WAIT_HEARTBEAT 都走「再探一次」：前者重试写权限，后者重读心跳。
    this.onRetryProbe();
  }

  /** 复制命令到剪贴板。失败静默提示，不弹报错对话——复制失败不是致命问题。 */
  private async copyCommand(text: string): Promise<void> {
    try {
      const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      await pasteboard.getSystemPasteboard().setData(data);
      promptAction.showToast({ message: '命令已复制' });
    } catch (e) {
      promptAction.showToast({ message: '复制失败，请手动选择文本' });
    }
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
        Text('部署服务栈')
          .fontSize(22)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.theme.textPrimary ?? '#000000')
        Blank()
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 12, bottom: 8 })

      Scroll() {
        Column() {
          if (this.wide) {
            // 宽窗口（LG+，T114）：左栏是「说明→分步」阅读链，右栏是「命令→主操作→
            // 备选路径」操作轨——步骤照读、命令照抄，视线不用横扫整屏。
            // 内容整体限宽居中（900vp）：全屏 1642vp 下不再横向铺满，消除「平板拉伸」观感。
            Row({ space: 14 }) {
              Column({ space: 14 }) {
                this.IntroHint_()
                this.StepsList_()
              }
              .layoutWeight(7)

              Column({ space: 14 }) {
                this.CommandBlock_()
                this.ErrorLine_()
                Column() {
                  this.PrimaryAction_()
                }
                .constraintSize({ maxWidth: 300 })
                .width('100%')
                this.AltHints_()
              }
              .layoutWeight(5)
              .alignItems(HorizontalAlign.Start)
            }
            .constraintSize({ maxWidth: 900 })
            .width('100%')
            .alignItems(VerticalAlign.Top)
            // 底部 112vp：给悬浮页签栏留出净空，滚到底时备选路径不被页签栏盖住。
            .padding({ left: 20, right: 20, bottom: 112 })
          } else {
            // 窄窗口：单列堆叠，顺序与 T113 及之前一致，零回归。
            Column({ space: 14 }) {
              this.IntroHint_()
              this.StepsList_()
              this.CommandBlock_()
              this.ErrorLine_()
              this.PrimaryAction_()
              this.AltHints_()
            }
            .width('100%')
            // 底部 112vp：给悬浮页签栏留出净空，滚到底时备选路径不被页签栏盖住。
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
    .padding({ top: this.topSafeHeight })
  }

  // ==================== 构建块（T114：宽/窄两分支共用） ====================

  /** 前置说明：把「在哪操作」讲清楚，这是最容易误解的一点。 */
  @Builder
  private IntroHint_() {
    Text('以下操作在「融合开发引擎」的 Linux 环境里完成。应用负责把文件放进共享文件夹，'
      + '实际安装由你在引擎终端执行一条命令。')
      .fontSize(12)
      .fontColor(COLOR_TEXT_SECONDARY)
      .width('100%')
      .padding(12)
      .borderRadius(10)
      .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
  }

  /** 分步卡片：状态圆点 + 标题 + 完成徽章 + 详情。 */
  @Builder
  private StepsList_() {
    ForEach(this.steps(), (step: GuideStep) => {
      Column({ space: 6 }) {
        Row({ space: 8 }) {
          Circle({ width: 8, height: 8 })
            .fill(this.stepColor(step.status))
          Text(step.title)
            .fontSize(15)
            .fontWeight(step.status === GuideStepStatus.CURRENT ? FontWeight.Medium : FontWeight.Normal)
            .fontColor(step.status === GuideStepStatus.PENDING
              ? COLOR_TEXT_SECONDARY
              : (this.theme.textPrimary ?? '#000000'))
          Blank()
          if (step.status === GuideStepStatus.DONE) {
            Text('已完成')
              .fontSize(11)
              .fontColor(COLOR_SUCCESS)
          }
        }
        .width('100%')

        Text(step.detail)
          .fontSize(12)
          .lineHeight(18)
          .fontColor(COLOR_TEXT_SECONDARY)
          .width('100%')
      }
      .alignItems(HorizontalAlign.Start)
      .width('100%')
      .padding(14)
      .borderRadius(12)
      .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
    }, (step: GuideStep): string => step.id)
  }

  /** 命令块：引导件写好后才出现，避免用户在没文件时就去执行。 */
  @Builder
  private CommandBlock_() {
    if (this.bootstrapWritten && this.phase() !== GuidePhase.DEPLOYED) {
      Column({ space: 8 }) {
        Row() {
          Text('在引擎终端执行')
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.theme.textPrimary ?? '#000000')
          Blank()
          Text('复制')
            .fontSize(13)
            .fontColor(this.theme.textPrimary ?? '#000000')
            .padding({ left: 12, right: 12, top: 4, bottom: 4 })
            .borderRadius(8)
            .backgroundColor(this.theme.bgInput ?? '#E8E8E8')
            .onClick((): void => { void this.copyCommand(this.guide_().installCommand()); })
        }
        .width('100%')

        Text(this.guide_().installCommand())
          .fontSize(12)
          .fontColor(this.theme.textPrimary ?? '#000000')
          .width('100%')
          .padding(10)
          .borderRadius(8)
          .backgroundColor(this.theme.bgInput ?? '#E8E8E8')
          .copyOption(CopyOptions.LocalDevice)
      }
      .alignItems(HorizontalAlign.Start)
      .width('100%')
      .padding(14)
      .borderRadius(12)
      .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
    }
  }

  /** 错误行：有错才占位，没错不渲染。 */
  @Builder
  private ErrorLine_() {
    if (this.errorText.length > 0) {
      Text(this.errorText)
        .fontSize(13)
        .fontColor(COLOR_ERROR)
        .width('100%')
    }
  }

  /** 主操作：文案随阶段变化，保证任何阶段都有唯一的「下一步」。 */
  @Builder
  private PrimaryAction_() {
    Button(this.primaryLabel())
      .width('100%')
      .height(46)
      .enabled(this.primaryEnabled())
      .onClick((): void => { this.onPrimary(); })
  }

  /** 备选路径：共享了父目录 / 离线安装。 */
  @Builder
  private AltHints_() {
    if (this.bootstrapWritten) {
      Text(`引擎里共享的是 com.overleaf.ahcl.huawei.com 父目录时，改用：\n${this.guide_().alternateCommand()}`)
        .fontSize(11)
        .lineHeight(17)
        .fontColor(COLOR_TEXT_SECONDARY)
        .width('100%')
      Text(`已把 stack 包放进共享文件夹的 incoming/ 时，加 --offline：\n${this.guide_().offlineInstallCommand()}`)
        .fontSize(11)
        .lineHeight(17)
        .fontColor(COLOR_TEXT_SECONDARY)
        .width('100%')
    }
  }
}
