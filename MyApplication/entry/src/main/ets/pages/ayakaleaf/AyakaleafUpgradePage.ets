/**
 * AyakaleafUpgradePage.ets — 服务栈升级与回退（US11 / T060）。
 *
 * 页面只编排「用户能看到的三步」：检查更新 → 下载升级 → 出问题回退。
 * 实际的脏活分两层：
 *   - 应用侧 StackDownload：下载新包到共享文件夹 incoming/（断点复用 + 摘要复核
 *     + 变体错配拦截，US-J）；
 *   - VM 侧 Agent /upgrade 长任务：停栈 → runtime/services/texlive 替换（旧目录
 *     挪进 .prev 保留一个版本周期）→ 起栈 → 站点自检 → 失败自动回退；data/ 全程不动。
 *
 * 清单地址（网盘 manifest.json 直链）由用户填写、随检查动作落盘记住——它不是
 * 机密也不是部署事实，属于「用户的偏好」，放设置里而不是每次重填。
 *
 * 回退是就地确认而不是弹窗：平板上弹窗太容易被顺手点掉，而回退会停掉正在用的服务。
 */
import { ThemeColors, COLOR_ERROR, COLOR_SUCCESS, COLOR_WARNING, COLOR_TEXT_SECONDARY } from 'commons';
import {
  AgentApiError, AgentClient, AgentTaskHandle, AgentTaskProgress, AyakaleafService,
  AyakaleafSettingsData, AyakaleafSettingsStore, StackPrepareResult, StackProgress,
  StackUpgradeView
} from 'feature_ayakaleaf';

@Component
export struct AyakaleafUpgradePage {
  @Prop theme: ThemeColors = {} as ThemeColors;
  @Prop topSafeHeight: number = 0;
  @Prop bottomSafeHeight: number = 0;

  service: AyakaleafService | null = null;
  /** 设置存储：清单地址落盘记住（store 有实例级缓存，必须与父级共用同一实例）。 */
  store: AyakaleafSettingsStore | null = null;

  onBack: () => void = (): void => {};

  @State private manifestUrl: string = '';
  @State private checking: boolean = false;
  /** 最近一次检查结果；null 表示还没查过。 */
  @State private view: StackUpgradeView | null = null;
  /** 下载 + 升级进行中；禁用全部按钮防并发。 */
  @State private busy: boolean = false;
  @State private progress: number = 0;
  @State private phase: string = '';
  @State private errorText: string = '';
  @State private noticeText: string = '';
  /** 回退的就地确认开关。 */
  @State private rollbackPending: boolean = false;

  aboutToAppear(): void {
    if (this.store !== null) this.manifestUrl = this.store.load().upgrade.manifestUrl;
  }

  /** 清单地址落盘：检查/升级前都先保存，下次进页不用重填。 */
  private persistUrl_(): void {
    if (this.store === null) return;
    const url: string = this.manifestUrl.trim();
    this.store.update((data: AyakaleafSettingsData): void => {
      data.upgrade.manifestUrl = url;
    });
  }

  private agentOrNull_(): AgentClient | null {
    return this.service !== null ? this.service.agent() : null;
  }

  private async check_(): Promise<void> {
    if (this.service === null || this.checking || this.busy) return;
    this.checking = true;
    this.errorText = '';
    this.noticeText = '';
    this.view = null;
    try {
      this.persistUrl_();
      this.view = await this.service.checkUpgrade(this.manifestUrl);
    } catch (e) {
      this.errorText = AyakaleafUpgradePage.describeFailure(e);
    } finally {
      this.checking = false;
    }
  }

  /** 检查成功且拿到新版本、版本与变体均满足时才允许发起升级。 */
  private canUpgrade(): boolean {
    const view: StackUpgradeView | null = this.view;
    return view !== null && view.hasUpdate && view.reason.length === 0
      && view.amclRequirementText.length === 0 && view.variantMismatchText.length === 0
      && this.agentOrNull_() !== null;
  }

  /**
   * 下载并升级。两段式：应用先备齐 incoming/（失败在这里就停，栈没被碰过），
   * 再交 Agent 长任务做替换安装——中途任何失败 Agent 会自动回退到旧版本。
   */
  private async upgrade_(): Promise<void> {
    const agent: AgentClient | null = this.agentOrNull_();
    if (this.service === null || agent === null || this.busy || !this.canUpgrade()) return;
    this.busy = true;
    this.progress = 0;
    this.phase = '准备下载';
    this.errorText = '';
    this.noticeText = '';
    this.rollbackPending = false;
    try {
      const prepared: StackPrepareResult = await this.service.prepareUpgrade(this.manifestUrl,
        (p: StackProgress): void => {
          this.phase = p.phase;
          if (p.bytesTotal > 0) {
            this.progress = Math.floor((p.bytesDone / p.bytesTotal) * 100);
          }
        });
      if (!prepared.ok) {
        this.errorText = prepared.reason;
        return;
      }
      this.progress = 0;
      this.phase = '已提交升级任务';
      const handle: AgentTaskHandle = await agent.upgrade();
      const final: AgentTaskProgress = await agent.waitTask(handle.taskId,
        (p: AgentTaskProgress): void => {
          this.progress = p.progress;
          this.phase = p.phase;
        });
      if (final.state === 'failed') {
        this.errorText = final.error.length > 0 ? final.error
          : (final.phase.length > 0 ? final.phase : '升级失败');
      } else {
        this.noticeText = '升级完成。若新版有异常，可在下方回退到上一版本。';
        await this.recheck_();
      }
    } catch (e) {
      this.errorText = AyakaleafUpgradePage.describeFailure(e);
    } finally {
      this.busy = false;
      this.phase = '';
    }
  }

  /** 回退：Agent 把 .prev 换回来并停栈。 */
  private async rollback_(): Promise<void> {
    const agent: AgentClient | null = this.agentOrNull_();
    if (agent === null || this.busy) return;
    this.busy = true;
    this.errorText = '';
    this.noticeText = '';
    try {
      await agent.rollback();
      this.rollbackPending = false;
      this.noticeText = '已回退到上一版本。服务现处于停止状态，请回服务台启动。';
      await this.recheck_();
    } catch (e) {
      this.errorText = AyakaleafUpgradePage.describeFailure(e);
    } finally {
      this.busy = false;
    }
  }

  /** 升级/回退后刷新检查结果；刷新失败不打断主流程，保留上一次的展示。 */
  private async recheck_(): Promise<void> {
    if (this.service === null) return;
    try {
      this.view = await this.service.checkUpgrade(this.manifestUrl);
    } catch (_) {
      // 静默：notice/error 已有明确文案，这里再报一次只会盖掉关键信息。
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
        Text('服务栈升级')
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
          // ---- 检查更新 ----
          Column({ space: 10 }) {
            Text('检查更新')
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.theme.textPrimary ?? '#000000')
            TextInput({
              text: this.manifestUrl,
              placeholder: 'https://…/ayakaleaf-stack/{version}/{variant}/manifest.json',
            })
              .fontSize(13)
              .enabled(!this.busy)
              .onChange((value: string): void => { this.manifestUrl = value; })
            Text('填写网盘上 manifest.json 的直链（按已选变体的目录），检查一次后地址会被记住。')
              .fontSize(11)
              .fontColor(COLOR_TEXT_SECONDARY)
              .width('100%')
            Button(this.checking ? '正在检查…' : '检查更新')
              .width('100%')
              .height(44)
              .enabled(!this.checking && !this.busy)
              .onClick((): void => { void this.check_(); })
          }
          .alignItems(HorizontalAlign.Start)
          .width('100%')
          .padding(16)
          .borderRadius(12)
          .backgroundColor(this.theme.bgCard ?? '#F5F5F5')

          // ---- 版本信息 + 升级执行 ----
          if (this.view !== null) {
            Column({ space: 10 }) {
              Row({ space: 10 }) {
                Column({ space: 3 }) {
                  Text('当前版本')
                    .fontSize(11)
                    .fontColor(COLOR_TEXT_SECONDARY)
                  Text(this.view.currentVersion.length > 0 ? this.view.currentVersion : '未安装')
                    .fontSize(14)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(this.theme.textPrimary ?? '#000000')
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)
                Column({ space: 3 }) {
                  Text('清单版本')
                    .fontSize(11)
                    .fontColor(COLOR_TEXT_SECONDARY)
                  Text(this.view.newVersion.length > 0 ? this.view.newVersion : '—')
                    .fontSize(14)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(this.view.hasUpdate
                      ? (this.theme.textPrimary ?? '#000000') : COLOR_TEXT_SECONDARY)
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)
                Column({ space: 3 }) {
                  Text('解包占用')
                    .fontSize(11)
                    .fontColor(COLOR_TEXT_SECONDARY)
                  Text(this.view.installedBytes > 0
                    ? AyakaleafUpgradePage.formatSize(this.view.installedBytes) : '未知')
                    .fontSize(14)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(this.theme.textPrimary ?? '#000000')
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)
              }
              .width('100%')
              .alignItems(VerticalAlign.Top)

              if (!this.view.hasUpdate && this.view.reason.length === 0) {
                Text('当前已是清单版本，或清单版本不高于已安装版本。')
                  .fontSize(12)
                  .fontColor(COLOR_TEXT_SECONDARY)
                  .width('100%')
              }

              if (this.view.changelog.length > 0) {
                Text('更新内容')
                  .fontSize(12)
                  .fontColor(COLOR_TEXT_SECONDARY)
                  .width('100%')
                ForEach(this.view.changelog, (line: string): void => {
                  Text(`· ${line}`)
                    .fontSize(12)
                    .fontColor(this.theme.textPrimary ?? '#000000')
                    .width('100%')
                }, (line: string, index: number): string => `${index}-${line}`)
              }

              if (this.view.amclRequirementText.length > 0) {
                Text(this.view.amclRequirementText)
                  .fontSize(12)
                  .fontColor(COLOR_WARNING)
                  .width('100%')
              }
              if (this.view.variantMismatchText.length > 0) {
                Text(this.view.variantMismatchText)
                  .fontSize(12)
                  .fontColor(COLOR_ERROR)
                  .width('100%')
              }

              if (this.view.hasUpdate && this.view.reason.length === 0
                && this.view.amclRequirementText.length === 0
                && this.view.variantMismatchText.length === 0) {
                Button(this.busy ? (this.phase.length > 0 ? this.phase : '处理中…')
                  : `下载并升级到 ${this.view.newVersion}`)
                  .width('100%')
                  .height(44)
                  .enabled(!this.busy)
                  .onClick((): void => { void this.upgrade_(); })

                if (this.busy) {
                  Progress({ value: this.progress, total: 100, type: ProgressType.Linear })
                    .width('100%')
                    .color(this.theme.textPrimary ?? '#000000')
                }
              }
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

          // ---- 回退 ----
          Column({ space: 10 }) {
            Text('回退到上一版本')
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.theme.textPrimary ?? '#000000')
            Text('升级会把旧版本保留一个周期（.prev）。回退时服务会先停止，'
              + '回退完成后服务处于停止状态，需回服务台手动启动。'
              + '.prev 只有一份：再执行一次升级后，可回退的就是那一次之前的状态了。')
              .fontSize(11)
              .fontColor(COLOR_TEXT_SECONDARY)
              .width('100%')

            if (this.rollbackPending) {
              Row({ space: 12 }) {
                Text('回退会停止服务并还原上一版目录（数据不动）')
                  .fontSize(11)
                  .fontColor(COLOR_ERROR)
                  .layoutWeight(1)
                Text('确认回退')
                  .fontSize(12)
                  .fontColor(this.busy ? COLOR_TEXT_SECONDARY : COLOR_ERROR)
                  .onClick((): void => { void this.rollback_(); })
                Text('取消')
                  .fontSize(12)
                  .fontColor(COLOR_TEXT_SECONDARY)
                  .onClick((): void => { this.rollbackPending = false; })
              }
              .width('100%')
            } else {
              Text(this.busy ? '处理中…' : '回退到上一版本')
                .fontSize(12)
                .fontColor(this.busy ? COLOR_TEXT_SECONDARY : COLOR_WARNING)
                .width('100%')
                .padding({ top: 4, bottom: 4 })
                .onClick((): void => {
                  if (this.busy) return;
                  this.rollbackPending = true;
                })
            }
          }
          .alignItems(HorizontalAlign.Start)
          .width('100%')
          .padding(16)
          .borderRadius(12)
          .backgroundColor(this.theme.bgCard ?? '#F5F5F5')

          // ---- 流程说明 ----
          Column({ space: 8 }) {
            Text('升级过程说明')
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.theme.textPrimary ?? '#000000')
            Text('1. 下载：新包从清单地址下载到共享文件夹 incoming/，逐文件校验 SHA256；\n'
              + '2. 替换：服务停止后，旧 runtime/services 替换为新版（旧版保留为 .prev）；\n'
              + '3. 自检：新栈启动并确认站点可访问；任何一步失败都会自动回退旧版本；\n'
              + '4. 数据：data/ 目录全程不动——项目、账号与设置不受升级影响。')
              .fontSize(12)
              .fontColor(COLOR_TEXT_SECONDARY)
              .width('100%')
            Text('清单变体与设置里所选的服务栈变体不一致时会被拦截：请先到服务设置里选择对应变体。')
              .fontSize(11)
              .fontColor(COLOR_TEXT_SECONDARY)
              .width('100%')
          }
          .alignItems(HorizontalAlign.Start)
          .width('100%')
          .padding(16)
          .borderRadius(12)
          .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
        }
        .constraintSize({ maxWidth: 900 })
        .width('100%')
        // 底部 112vp：给悬浮页签栏留出净空，滚到底时末尾组件不被页签栏盖住。
        .padding({ left: 20, right: 20, bottom: 112 })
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

  /** Agent 调用失败 → 可展示文案；连接类与业务类分开说（与备份页同模式）。 */
  static describeFailure(e: Object): string {
    const err = e as AgentApiError;
    if (err !== null && typeof err.code === 'string') {
      if (err.unreachable === true || err.code === 'engine_offline') {
        return '引擎未连接：请确认融合引擎正在运行、服务栈已部署。';
      }
      return err.message;
    }
    const plain = e as Error;
    return plain.message !== undefined ? plain.message : String(e);
  }

  /** 字节数 → `12.3 MB`。升级包动辄数百 MB，用字节数展示没有意义。 */
  static formatSize(bytes: number): string {
    if (bytes <= 0) return '—';
    if (bytes < 1024) return `${bytes} B`;
    const kb: number = bytes / 1024;
    if (kb < 1024) return `${kb.toFixed(1)} KB`;
    const mb: number = kb / 1024;
    if (mb < 1024) return `${mb.toFixed(1)} MB`;
    return `${(mb / 1024).toFixed(2)} GB`;
  }
}
