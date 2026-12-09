/**
 * AyakaleafFolderSyncPage.ets — 文件夹同步绑定管理（US-F / FR-047/FR-048 / T103）。
 *
 * 「本地编辑 + Overleaf 编译」混合工作流的管理面板，四块契约直接来自 spec：
 *
 *   1. 绑定列表：状态（同步中/已暂停/异常）、冲突计数、最近同步时间（AC1）；
 *   2. 绑定/解绑：绑定走「项目选择 → 系统目录选择器 → 持久授权」链路；解绑是
 *      破坏性操作，**就地确认**（不用弹窗）——与备份页/账户中心同款理由：
 *      弹窗在平板上容易被误点，就地确认把「要动的是谁」留在屏幕上；
 *   3. 立即同步 / 暂停 / 恢复（FR-048）：立即同步 = 引擎远端循环手动跑一轮；
 *   4. 冲突提示中心：引擎通知环形缓冲的呈现口（冲突双方保留，绝不静默覆盖）。
 *
 * 分层与家法一致：双循环、三方比对、冲突副本全在 FolderSyncEngine
 * （feature_ayakaleaf/sync）；绑定/授权/索引在 FolderBindingManager。本页只呈现
 * 与转发用户意图。引擎生命周期归 AyakaleafTemplatesPage（页签根）所有——本页
 * 只接收实例，不自己 start/stop。
 *
 * 设置存储必须与引擎共享同一 AyakaleafSettingsStore 实例：store 有实例级缓存，
 * 各建一份会互相看不到对方的写入（绑定后引擎不认）。由页签根统一构造下发。
 */
import { common } from '@kit.AbilityKit';
import { ThemeColors, COLOR_ERROR, COLOR_SUCCESS, COLOR_WARNING, COLOR_TEXT_SECONDARY } from 'commons';
import {
  AgentApiError, AgentClient, AyakaleafSettingsStore, AyakaleafState, AyakaleafStatus,
  AyakaleafStatusSnapshot, BindOutcome, FolderBindingManager, FolderSyncBindingRecord,
  FolderSyncBindingState, FolderSyncEngine, McpProjectView, SyncCycleStats, SyncNotice,
  SyncNoticeKind,
} from 'feature_ayakaleaf';

/** 绑定列表/通知的近实时刷新节奏（引擎回写时间戳/冲突计数，页面定时拉取展示）。 */
const SYNC_UI_REFRESH_MS: number = 5000;

@Component
export struct AyakaleafFolderSyncPage {
  @Prop theme: ThemeColors = {} as ThemeColors;
  @Prop topSafeHeight: number = 0;
  @Prop bottomSafeHeight: number = 0;

  /** 同步引擎（生命周期归页签根；null = 设备不支持，本页只显示门禁说明）。 */
  engine: FolderSyncEngine | null = null;
  /** Agent 客户端（项目列表数据源）；null = 门面不可用。 */
  agent: AgentClient | null = null;
  /** 与引擎共享的设置存储；null = 门面不可用。 */
  settings: AyakaleafSettingsStore | null = null;

  onBack: () => void = (): void => {};

  // ---- 绑定列表 ----
  @State private bindings: FolderSyncBindingRecord[] = [];
  /** 正在「立即同步」的项目 id；空串表示空闲。 */
  @State private syncingProjectId: string = '';
  /** 待确认解绑的项目 id（就地确认态）；空串表示没有展开中的确认。 */
  @State private pendingUnbindId: string = '';

  // ---- 项目选择器（绑定第一步） ----
  @State private pickerOpen: boolean = false;
  @State private pickerLoading: boolean = false;
  @State private pickerError: string = '';
  @State private pickerProjects: McpProjectView[] = [];
  @State private pickedProjectId: string = '';
  @State private binding: boolean = false;

  // ---- 冲突提示中心 ----
  @State private notices: SyncNotice[] = [];

  @State private noticeText: string = '';
  @State private errorText: string = '';
  @State private snapshot: AyakaleafStatusSnapshot = {
    state: AyakaleafState.NOT_DEPLOYED, detail: '', changedAt: 0,
  };

  private context_: common.UIAbilityContext = AppStorage.get<common.UIAbilityContext>('uiAbilityContext')!;
  private manager_: FolderBindingManager | null = null;
  private refreshTimer_: number = -1;
  private unsubscribe_: (() => void) | null = null;

  aboutToAppear(): void {
    if (this.settings !== null) {
      this.manager_ = new FolderBindingManager(this.context_, this.settings);
    }
    this.unsubscribe_ = AyakaleafStatus.instance().subscribe((s: AyakaleafStatusSnapshot): void => {
      this.snapshot = s;
    });
    this.snapshot = AyakaleafStatus.instance().snapshot();
    this.refresh_();
    // 引擎循环在后台回写状态/时间戳/冲突计数，页面每 5s 拉一次呈现。
    this.refreshTimer_ = setInterval((): void => {
      this.refresh_();
    }, SYNC_UI_REFRESH_MS);
  }

  aboutToDisappear(): void {
    if (this.refreshTimer_ >= 0) {
      clearInterval(this.refreshTimer_);
      this.refreshTimer_ = -1;
    }
    if (this.unsubscribe_ !== null) this.unsubscribe_();
    this.unsubscribe_ = null;
  }

  /** 从管理器/引擎拉取绑定与通知快照（本地副本，重建数组即整表刷新）。 */
  private refresh_(): void {
    if (this.manager_ !== null) {
      this.bindings = this.manager_.list();
    }
    if (this.engine !== null) {
      this.notices = this.engine.notices();
    }
  }

  // ==================== 绑定 ====================

  /** 打开项目选择器：拉服务端项目列表，剔除已绑定项。 */
  private async openPicker_(): Promise<void> {
    if (this.agent === null || this.pickerLoading) return;
    this.pickerOpen = true;
    this.pickerLoading = true;
    this.pickerError = '';
    this.pickedProjectId = '';
    this.pickerProjects = [];
    try {
      const projects: McpProjectView[] = await this.agent.listMcpProjects();
      const boundIds: Set<string> = new Set<string>();
      for (const record of this.bindings) {
        boundIds.add(record.projectId);
      }
      const rest: McpProjectView[] = [];
      for (const project of projects) {
        if (!boundIds.has(project.id)) rest.push(project);
      }
      this.pickerProjects = rest;
      if (rest.length === 0) {
        this.pickerError = '没有可绑定的项目：服务端项目都已绑定，或还没有任何项目。'
          + '可先到「工作台」新建项目再回来绑定。';
      }
    } catch (e) {
      this.pickerError = AyakaleafFolderSyncPage.describeAgentFailure(e as Object);
    } finally {
      this.pickerLoading = false;
    }
  }

  /** 选定项目后走系统目录选择器完成绑定，并立即做首次双向对齐。 */
  private async bindPicked_(): Promise<void> {
    const manager: FolderBindingManager | null = this.manager_;
    if (manager === null || this.binding || this.pickedProjectId.length === 0) return;
    let projectName: string = this.pickedProjectId;
    for (const project of this.pickerProjects) {
      if (project.id === this.pickedProjectId) {
        projectName = project.name;
        break;
      }
    }
    this.binding = true;
    this.pickerError = '';
    this.errorText = '';
    this.noticeText = '';
    try {
      const outcome: BindOutcome = await manager.bind(this.pickedProjectId, projectName);
      if (!outcome.ok) {
        // 用户在系统目录选择器里点了取消：安静收起选择器，不算错误。
        if (outcome.reason === '已取消选择') {
          this.pickerOpen = false;
        } else {
          this.pickerError = outcome.reason;
        }
        return;
      }
      this.pickerOpen = false;
      const record: FolderSyncBindingRecord | null = outcome.record;
      this.noticeText = `已绑定项目「${projectName}」`
        + (record !== null ? `与文件夹「${record.displayName}」` : '')
        + '，正在首次同步。';
      // 首次双向对齐：慢循环全量比对（远端变更拉回、新文件上传）。
      if (this.engine !== null) {
        const stats: SyncCycleStats | null = await this.engine.syncNow(this.pickedProjectId);
        if (stats !== null) {
          this.noticeText = `已绑定项目「${projectName}」。首次同步：拉取 ${stats.pulled}、`
            + `推送 ${stats.pushed}、冲突 ${stats.conflicts}、失败 ${stats.errors}。`;
        }
      }
    } catch (e) {
      this.pickerError = `绑定失败：${(e as Error).message}`;
    } finally {
      this.binding = false;
      this.pickedProjectId = '';
      this.refresh_();
    }
  }

  // ==================== 列表操作 ====================

  /** 立即同步：引擎远端循环手动跑一轮（FR-048）。 */
  private async syncOne_(record: FolderSyncBindingRecord): Promise<void> {
    if (this.engine === null || this.syncingProjectId.length > 0) return;
    if (record.state !== FolderSyncBindingState.ACTIVE) return;
    this.syncingProjectId = record.projectId;
    this.errorText = '';
    this.noticeText = '';
    try {
      const stats: SyncCycleStats | null = await this.engine.syncNow(record.projectId);
      if (stats === null) {
        this.errorText = '该绑定正在后台同步，请稍候再试。';
      } else if (stats.errors > 0) {
        this.errorText = `同步完成但有失败：拉取 ${stats.pulled}、推送 ${stats.pushed}、`
          + `冲突 ${stats.conflicts}、失败 ${stats.errors}（详见下方同步提示）。`;
      } else {
        this.noticeText = `「${record.projectName}」同步完成：拉取 ${stats.pulled}、`
          + `推送 ${stats.pushed}、冲突 ${stats.conflicts}。`;
      }
    } catch (e) {
      this.errorText = `同步失败：${(e as Error).message}`;
    } finally {
      this.syncingProjectId = '';
      this.refresh_();
    }
  }

  /** 暂停/恢复切换（暂停 = 不轮询不推送、保留索引；恢复即续传）。 */
  private togglePause_(record: FolderSyncBindingRecord): void {
    if (this.manager_ === null) return;
    if (record.state === FolderSyncBindingState.ACTIVE) {
      this.manager_.setState(record.projectId, FolderSyncBindingState.PAUSED);
      this.noticeText = `「${record.projectName}」已暂停同步（恢复后会续传）。`;
    } else {
      this.manager_.setState(record.projectId, FolderSyncBindingState.ACTIVE);
      // 异常态恢复：目录是否可用由引擎下一轮重新校验，仍不可用会转回异常并提示。
      this.noticeText = `「${record.projectName}」已恢复同步。`;
    }
    this.pendingUnbindId = '';
    this.refresh_();
  }

  /** 解绑确认（就地确认的第二步）：只删绑定与索引，本地文件夹与远端项目都保留。 */
  private unbindConfirmed_(record: FolderSyncBindingRecord): void {
    if (this.manager_ === null) return;
    this.manager_.unbind(record.projectId);
    this.pendingUnbindId = '';
    this.noticeText = `已解除「${record.projectName}」的绑定（本地文件夹与远端项目均保留）。`;
    this.refresh_();
  }

  // ==================== 展示辅助 ====================

  private static stateLabel(state: string): string {
    if (state === FolderSyncBindingState.ACTIVE) return '同步中';
    if (state === FolderSyncBindingState.PAUSED) return '已暂停';
    if (state === FolderSyncBindingState.ERROR) return '异常';
    return state;
  }

  private static stateColor(state: string): string {
    if (state === FolderSyncBindingState.ACTIVE) return COLOR_SUCCESS;
    if (state === FolderSyncBindingState.PAUSED) return COLOR_TEXT_SECONDARY;
    return COLOR_ERROR;
  }

  private static noticeKindLabel(kind: SyncNoticeKind): string {
    if (kind === SyncNoticeKind.CONFLICT) return '冲突';
    if (kind === SyncNoticeKind.ERROR) return '错误';
    return '提示';
  }

  private static noticeKindColor(kind: SyncNoticeKind): string {
    if (kind === SyncNoticeKind.CONFLICT) return COLOR_WARNING;
    if (kind === SyncNoticeKind.ERROR) return COLOR_ERROR;
    return COLOR_TEXT_SECONDARY;
  }

  private static pad2(value: number): string {
    return value < 10 ? `0${value}` : `${value}`;
  }

  /** 毫秒戳 → 「MM-dd HH:mm」；0 = 尚未同步。 */
  private static formatTs(tsMs: number): string {
    if (tsMs <= 0) return '尚未同步';
    const d: Date = new Date(tsMs);
    return `${AyakaleafFolderSyncPage.pad2(d.getMonth() + 1)}-${AyakaleafFolderSyncPage.pad2(d.getDate())} `
      + `${AyakaleafFolderSyncPage.pad2(d.getHours())}:${AyakaleafFolderSyncPage.pad2(d.getMinutes())}`;
  }

  /**
   * 失败 → 可展示文案（与宏包面板同款）。引擎离线（unreachable / engine_offline）
   * 单独分支：用户先去「服务台」启动服务，比抛一串英文报错有用得多。
   */
  private static describeAgentFailure(e: Object): string {
    const err = e as AgentApiError;
    if (err !== null && typeof err.code === 'string') {
      if (err.unreachable === true || err.code === 'engine_offline') {
        return '引擎未连接：请先确认融合引擎正在运行、Ayakaleaf 服务已启动，再选择项目。';
      }
      return err.message;
    }
    const plain = e as Error;
    return plain.message !== undefined ? plain.message : String(e);
  }

  // ==================== 渲染 ====================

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
        Text('文件夹同步')
          .fontSize(22)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.theme.textPrimary ?? '#000000')
        Blank()
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 12, bottom: 8 })

      Scroll() {
        Column({ space: 14 }) {
          if (this.engine === null || this.manager_ === null) {
            // 门面拿不到（无公共下载目录）：绑定与同步都无从谈起。
            Column({ space: 8 }) {
              Text('文件夹同步不可用')
                .fontSize(16)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.theme.textPrimary ?? '#000000')
              Text('无法建立与融合开发引擎的共享通道。请检查文件访问权限后重进本页。')
                .fontSize(12)
                .fontColor(COLOR_TEXT_SECONDARY)
                .width('100%')
            }
            .alignItems(HorizontalAlign.Start)
            .width('100%')
            .padding(16)
            .borderRadius(12)
            .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
          } else {
            // ---- 顶部说明 + 绑定入口 ----
            Column({ space: 10 }) {
              Row({ space: 8 }) {
                Text('绑定列表')
                  .fontSize(16)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(this.theme.textPrimary ?? '#000000')
                  .layoutWeight(1)
                Button(this.pickerOpen ? '收起' : '绑定项目文件夹')
                  .height(36)
                  .fontSize(13)
                  .enabled(this.snapshot.state === AyakaleafState.RUNNING && !this.pickerLoading && !this.binding)
                  .onClick((): void => {
                    if (this.pickerOpen) {
                      this.pickerOpen = false;
                    } else {
                      void this.openPicker_();
                    }
                  })
              }
              .width('100%')
              .alignItems(VerticalAlign.Center)

              Text('把 Overleaf 项目与「文档/下载」目录下的本地文件夹绑定：本地保存约 2 秒内自动推送，'
                + '远端修改 30 秒内拉回；同一文件双端都改过时双方版本均保留并在此提示，绝不静默覆盖。')
                .fontSize(12)
                .lineHeight(19)
                .fontColor(COLOR_TEXT_SECONDARY)
                .width('100%')
            }
            .alignItems(HorizontalAlign.Start)
            .width('100%')
            .padding(16)
            .borderRadius(12)
            .backgroundColor(this.theme.bgCard ?? '#F5F5F5')

            // ---- 服务未运行引导（可浏览、操作需服务在线） ----
            if (this.snapshot.state !== AyakaleafState.RUNNING) {
              Row({ space: 6 }) {
                Text('提示')
                  .fontSize(11)
                  .fontColor(COLOR_WARNING)
                  .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                  .borderRadius(4)
                  .backgroundColor(this.theme.bgInput ?? '#EEEEEE')
                Text('服务未运行：可查看绑定与提示；绑定与立即同步需先到「服务台」启动 Ayakaleaf 服务。')
                  .fontSize(12)
                  .fontColor(COLOR_TEXT_SECONDARY)
                  .layoutWeight(1)
              }
              .width('100%')
              .alignItems(VerticalAlign.Top)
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

            // ---- 空列表 ----
            if (this.bindings.length === 0) {
              Column({ space: 8 }) {
                Text('还没有绑定')
                  .fontSize(14)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(this.theme.textPrimary ?? '#000000')
                Text('点击右上「绑定项目文件夹」，选择一个项目并授权本地目录，即可开始双向同步。')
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

            // ---- 绑定卡片 ----
            ForEach(this.bindings, (record: FolderSyncBindingRecord): void => {
              Column({ space: 8 }) {
                Row({ space: 8 }) {
                  Text(record.projectName)
                    .fontSize(16)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(this.theme.textPrimary ?? '#000000')
                    .layoutWeight(1)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                  Text(AyakaleafFolderSyncPage.stateLabel(record.state))
                    .fontSize(12)
                    .fontColor(AyakaleafFolderSyncPage.stateColor(record.state))
                    .padding({ left: 8, right: 8, top: 3, bottom: 3 })
                    .borderRadius(6)
                    .backgroundColor(this.theme.bgInput ?? '#EEEEEE')
                }
                .width('100%')

                Text(`本地文件夹：${record.displayName}`)
                  .fontSize(12)
                  .fontColor(COLOR_TEXT_SECONDARY)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .width('100%')

                Row({ space: 12 }) {
                  Text(`本地推送 ${AyakaleafFolderSyncPage.formatTs(record.lastLocalSyncTs)}`)
                    .fontSize(11)
                    .fontColor(COLOR_TEXT_SECONDARY)
                  Text(`远端拉回 ${AyakaleafFolderSyncPage.formatTs(record.lastRemoteSyncTs)}`)
                    .fontSize(11)
                    .fontColor(COLOR_TEXT_SECONDARY)
                }
                .width('100%')

                if (record.conflictCount > 0) {
                  Text(`累计冲突 ${record.conflictCount} 次：冲突副本与远端当前版本均已保留，详见下方同步提示。`)
                    .fontSize(11)
                    .fontColor(COLOR_WARNING)
                    .width('100%')
                }

                if (record.state === FolderSyncBindingState.ERROR) {
                  Text(record.errorMessage.length > 0 ? record.errorMessage
                    : '目录不可用（可能被移动或权限被收回）。请检查后点击「恢复」。')
                    .fontSize(11)
                    .fontColor(COLOR_ERROR)
                    .width('100%')
                }

                // ---- 操作行 ----
                Row({ space: 8 }) {
                  Button(this.syncingProjectId === record.projectId ? '同步中…' : '立即同步')
                    .layoutWeight(1)
                    .height(36)
                    .fontSize(13)
                    .enabled(this.snapshot.state === AyakaleafState.RUNNING
                      && record.state === FolderSyncBindingState.ACTIVE
                      && this.syncingProjectId.length === 0)
                    .onClick((): void => { void this.syncOne_(record); })
                  Button(record.state === FolderSyncBindingState.ACTIVE ? '暂停' : '恢复')
                    .layoutWeight(1)
                    .height(36)
                    .fontSize(13)
                    .enabled(this.syncingProjectId.length === 0)
                    .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
                    .fontColor(this.theme.textPrimary ?? '#000000')
                    .onClick((): void => { this.togglePause_(record); })
                }
                .width('100%')

                // ---- 解绑（就地确认） ----
                if (this.pendingUnbindId !== record.projectId) {
                  Text('解除绑定')
                    .fontSize(12)
                    .fontColor(COLOR_ERROR)
                    .onClick((): void => {
                      this.pendingUnbindId = record.projectId;
                    })
                } else {
                  Row({ space: 12 }) {
                    Text('解绑只删除绑定关系，本地文件夹与远端项目都保留。')
                      .fontSize(11)
                      .fontColor(COLOR_TEXT_SECONDARY)
                      .layoutWeight(1)
                    Text('确认解绑')
                      .fontSize(12)
                      .fontColor(COLOR_ERROR)
                      .onClick((): void => { this.unbindConfirmed_(record); })
                    Text('取消')
                      .fontSize(12)
                      .fontColor(COLOR_TEXT_SECONDARY)
                      .onClick((): void => {
                        this.pendingUnbindId = '';
                      })
                  }
                  .width('100%')
                  .alignItems(VerticalAlign.Center)
                }
              }
              .alignItems(HorizontalAlign.Start)
              .width('100%')
              .padding(16)
              .borderRadius(12)
              .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
            }, (record: FolderSyncBindingRecord): string => record.bindingId)

            // ---- 项目选择器（绑定第一步） ----
            if (this.pickerOpen) {
              Column({ space: 10 }) {
                Text('选择要绑定的项目')
                  .fontSize(14)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(this.theme.textPrimary ?? '#000000')
                  .width('100%')

                if (this.pickerLoading) {
                  Text('正在获取项目列表…')
                    .fontSize(12)
                    .fontColor(COLOR_TEXT_SECONDARY)
                    .width('100%')
                } else if (this.pickerError.length > 0) {
                  Text(this.pickerError)
                    .fontSize(12)
                    .fontColor(COLOR_ERROR)
                    .width('100%')
                } else {
                  ForEach(this.pickerProjects, (project: McpProjectView): void => {
                    Row({ space: 8 }) {
                      Text(project.name)
                        .fontSize(14)
                        .fontColor(this.theme.textPrimary ?? '#000000')
                        .layoutWeight(1)
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                      if (this.pickedProjectId === project.id) {
                        Text('已选')
                          .fontSize(11)
                          .fontColor(COLOR_SUCCESS)
                      }
                    }
                    .width('100%')
                    .padding({ left: 10, right: 10, top: 10, bottom: 10 })
                    .borderRadius(8)
                    .backgroundColor(this.pickedProjectId === project.id
                      ? (this.theme.bgInput ?? '#EEEEEE') : Color.Transparent)
                    .onClick((): void => {
                      this.pickedProjectId = project.id;
                    })
                  }, (project: McpProjectView): string => project.id)

                  Button(this.binding ? '绑定中…' : '选择文件夹并完成绑定')
                    .width('100%')
                    .height(40)
                    .enabled(this.pickedProjectId.length > 0 && !this.binding)
                    .onClick((): void => { void this.bindPicked_(); })
                }
              }
              .alignItems(HorizontalAlign.Start)
              .width('100%')
              .padding(16)
              .borderRadius(12)
              .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
            }

            // ---- 冲突提示中心 ----
            Column({ space: 10 }) {
              Row({ space: 8 }) {
                Text('同步提示')
                  .fontSize(16)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(this.theme.textPrimary ?? '#000000')
                  .layoutWeight(1)
                Text('清空')
                  .fontSize(12)
                  .fontColor(this.notices.length > 0
                    ? (this.theme.textPrimary ?? '#000000') : COLOR_TEXT_SECONDARY)
                  .onClick((): void => {
                    if (this.engine !== null) {
                      this.engine.clearNotices();
                      this.refresh_();
                    }
                  })
              }
              .width('100%')
              .alignItems(VerticalAlign.Center)

              if (this.notices.length === 0) {
                Text('暂无同步提示。冲突与错误会在这里集中呈现。')
                  .fontSize(12)
                  .fontColor(COLOR_TEXT_SECONDARY)
                  .width('100%')
              } else {
                ForEach(this.notices, (notice: SyncNotice, index: number): void => {
                  Row({ space: 8 }) {
                    Text(AyakaleafFolderSyncPage.noticeKindLabel(notice.kind))
                      .fontSize(11)
                      .fontColor(AyakaleafFolderSyncPage.noticeKindColor(notice.kind))
                      .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                      .borderRadius(4)
                      .backgroundColor(this.theme.bgInput ?? '#EEEEEE')
                    Column({ space: 2 }) {
                      Text(notice.message)
                        .fontSize(12)
                        .fontColor(this.theme.textPrimary ?? '#000000')
                        .width('100%')
                      Text(`「${notice.projectName}」 · ${AyakaleafFolderSyncPage.formatTs(notice.tsMs)}`)
                        .fontSize(11)
                        .fontColor(COLOR_TEXT_SECONDARY)
                        .width('100%')
                    }
                    .layoutWeight(1)
                    .alignItems(HorizontalAlign.Start)
                  }
                  .width('100%')
                  .alignItems(VerticalAlign.Top)
                }, (notice: SyncNotice, index: number): string => `${notice.tsMs}-${index}`)
              }
            }
            .alignItems(HorizontalAlign.Start)
            .width('100%')
            .padding(16)
            .borderRadius(12)
            .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
          }
        }
        .width('100%')
        // 底部 112vp：给悬浮页签栏留出净空，滚到底时末尾卡片不被页签栏盖住。
        .padding({ left: 20, right: 20, bottom: 112 })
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
