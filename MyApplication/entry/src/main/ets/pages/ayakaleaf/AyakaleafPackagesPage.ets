/**
 * AyakaleafPackagesPage.ets — 宏包面板（US-D / FR-045 / T094）。
 *
 * 精简镜像（US-J cn/hs 变体）的闭环页：文档缺宏包编译失败 → 在这里搜索 →
 * 在线补装 → 重新编译通过。四条 UI 契约直接对应 spec 验收：
 *
 *   1. 搜索已知宏包名返回结果，并给出「本地已装 / 未装」标识（AC1）；
 *   2. 安装/卸载是长任务：进度条 + 阶段 + 日志尾部实时展示（AC2/AC3）；
 *   3. 引擎离线/虚机断网：明确提示需要联网，不产生半安装（AC4）——
 *      引擎离线（endpoint 缺失）在发起请求时就会失败，虚机断网由 Agent
 *      侧联网探测把失败写进任务 error，两条路径在本页都显示为可读文案；
 *   4. 编排不在本页：taskId 轮询、进度与安装态解析都在 PackageManager
 *      （feature_ayakaleaf），本页只呈现与转发用户意图——与备份页同分层。
 */
import { ThemeColors, COLOR_ERROR, COLOR_SUCCESS, COLOR_WARNING, COLOR_TEXT_SECONDARY } from 'commons';
import {
  AgentApiError, AgentClient, PackageInstallState, PackageManager, PackageTask, TlmgrAction
} from 'feature_ayakaleaf';

/** 日志尾部展示区高度上限：tlmgr 输出逐行追加，过高会挤掉操作区。 */
const LOG_TAIL_MAX_HEIGHT: number = 180;

@Component
export struct AyakaleafPackagesPage {
  @Prop theme: ThemeColors = {} as ThemeColors;
  @Prop topSafeHeight: number = 0;
  @Prop bottomSafeHeight: number = 0;

  agent: AgentClient | null = null;

  onBack: () => void = (): void => {};

  /** 搜索框内容；提交前会 trim 并做与 Agent 一致的包名校验。 */
  @State private keyword: string = '';
  /** 任一 tlmgr 任务进行中；同时禁用搜索与安装/卸载，避免并发操作同一 TeX 树。 */
  @State private busy: boolean = false;
  @State private progress: number = 0;
  @State private phase: string = '';
  /** 命令输出尾部；随 1s 轮询刷新（US-D 日志尾部契约）。 */
  @State private logTail: string = '';
  @State private errorText: string = '';
  @State private noticeText: string = '';
  /** 最近一次查询/操作命中的宏包与安装态；hasResult=false 时结果卡不渲染。 */
  @State private hasResult: boolean = false;
  @State private resultName: string = '';
  @State private resultInstalled: PackageInstallState = PackageInstallState.UNKNOWN;

  private manager_: PackageManager | null = null;

  aboutToAppear(): void {
    if (this.agent !== null) {
      this.manager_ = new PackageManager(this.agent);
    }
  }

  /** 轮询回调：进度/阶段/日志尾部就地刷新，终态由 run_ 落定。 */
  private applyProgress_(task: PackageTask): void {
    this.progress = task.progress;
    this.phase = task.phase;
    this.logTail = task.logTail;
  }

  /** 搜索/安装/卸载统一入口：失败语义见 PackageManager 文件头（抛错 vs failed 态）。 */
  private async run_(action: TlmgrAction): Promise<void> {
    if (this.manager_ === null) return;
    if (this.busy) return;
    const name: string = this.keyword.trim();
    if (name.length === 0) {
      this.errorText = '请先输入宏包名（例如 amsmath、ctex、tikz）';
      return;
    }
    this.busy = true;
    this.progress = 0;
    this.phase = '';
    this.logTail = '';
    this.errorText = '';
    this.noticeText = '';
    try {
      const task: PackageTask = await this.dispatch_(action, name);
      this.progress = task.progress;
      this.phase = task.phase;
      this.logTail = task.logTail;
      if (task.state === 'failed') {
        this.errorText = task.error.length > 0 ? task.error : '操作失败，详见日志尾部';
        return;
      }
      this.resultName = task.pkgName;
      this.resultInstalled = task.installed;
      this.hasResult = true;
      this.noticeText = AyakaleafPackagesPage.noticeOf(action, task);
    } catch (e) {
      this.errorText = AyakaleafPackagesPage.describeFailure(e);
    } finally {
      this.busy = false;
    }
  }

  private async dispatch_(action: TlmgrAction, name: string): Promise<PackageTask> {
    // run_ 入口已保证非空；这里收窄一次供三分支共用。
    const manager: PackageManager = this.manager_ as PackageManager;
    const onProgress = (task: PackageTask): void => { this.applyProgress_(task); };
    if (action === TlmgrAction.SEARCH) {
      return await manager.search(name, onProgress);
    }
    if (action === TlmgrAction.INSTALL) {
      return await manager.install(name, onProgress);
    }
    return await manager.remove(name, onProgress);
  }

  /** 终态成功文案；安装态随任务带回，下一次搜索/操作会覆盖。 */
  private static noticeOf(action: TlmgrAction, task: PackageTask): string {
    if (action === TlmgrAction.SEARCH) {
      if (task.installed === PackageInstallState.INSTALLED) return `「${task.pkgName}」已在本地安装。`;
      if (task.installed === PackageInstallState.NOT_INSTALLED) return `「${task.pkgName}」未安装，可在线安装。`;
      return `「${task.pkgName}」查询完成，详见下方结果。`;
    }
    if (action === TlmgrAction.INSTALL) {
      return `「${task.pkgName}」安装完成，重新编译即可在文档中使用。`;
    }
    return `「${task.pkgName}」已卸载。`;
  }

  /** 安装态 → 标签与语义色（结果卡的「本地已装/未装」标识，AC1）。 */
  private static installedLabel(state: PackageInstallState): string {
    if (state === PackageInstallState.INSTALLED) return '已安装';
    if (state === PackageInstallState.NOT_INSTALLED) return '未安装';
    return '状态未知';
  }

  private static installedColor(state: PackageInstallState): string {
    if (state === PackageInstallState.INSTALLED) return COLOR_SUCCESS;
    if (state === PackageInstallState.NOT_INSTALLED) return COLOR_WARNING;
    return COLOR_TEXT_SECONDARY;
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
        Text('宏包面板')
          .fontSize(22)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.theme.textPrimary ?? '#000000')
        Blank()
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 12, bottom: 8 })

      Scroll() {
        Column({ space: 14 }) {
          // ---- 搜索 ----
          Column({ space: 10 }) {
            Row({ space: 8 }) {
              TextInput({ placeholder: '输入宏包名，如 amsmath、ctex、tikz', text: this.keyword })
                .layoutWeight(1)
                .height(42)
                .fontSize(13)
                .backgroundColor(this.theme.bgInput ?? '#EEEEEE')
                .enabled(!this.busy)
                .onChange((value: string): void => { this.keyword = value; })
                .onSubmit((): void => { void this.run_(TlmgrAction.SEARCH); })
              Button(this.busy ? '处理中…' : '搜索')
                .height(42)
                .enabled(!this.busy)
                .onClick((): void => { void this.run_(TlmgrAction.SEARCH); })
            }
            .width('100%')

            if (this.manager_ === null) {
              // 引擎门面拿不到（无公共下载目录）：请求必然失败，提前把原因说清。
              Text('引擎通道不可用：无法访问融合引擎内的 TeX Live，请检查文件访问权限后重进本页。')
                .fontSize(12)
                .fontColor(COLOR_WARNING)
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
          }
          .alignItems(HorizontalAlign.Start)
          .width('100%')
          .padding(16)
          .borderRadius(12)
          .backgroundColor(this.theme.bgCard ?? '#F5F5F5')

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

          // ---- 查询结果 ----
          if (this.hasResult) {
            Column({ space: 10 }) {
              Row({ space: 8 }) {
                Text(this.resultName)
                  .fontSize(16)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(this.theme.textPrimary ?? '#000000')
                  .layoutWeight(1)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                Text(AyakaleafPackagesPage.installedLabel(this.resultInstalled))
                  .fontSize(12)
                  .fontColor(AyakaleafPackagesPage.installedColor(this.resultInstalled))
                  .padding({ left: 8, right: 8, top: 3, bottom: 3 })
                  .borderRadius(6)
                  .backgroundColor(this.theme.bgInput ?? '#EEEEEE')
              }
              .width('100%')

              Row({ space: 12 }) {
                Button('在线安装')
                  .layoutWeight(1)
                  .height(40)
                  .enabled(!this.busy && this.resultInstalled !== PackageInstallState.INSTALLED)
                  .onClick((): void => { void this.run_(TlmgrAction.INSTALL); })
                Button('卸载')
                  .layoutWeight(1)
                  .height(40)
                  .enabled(!this.busy && this.resultInstalled !== PackageInstallState.NOT_INSTALLED)
                  .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
                  .fontColor(this.theme.textPrimary ?? '#000000')
                  .onClick((): void => { void this.run_(TlmgrAction.REMOVE); })
              }
              .width('100%')
            }
            .alignItems(HorizontalAlign.Start)
            .width('100%')
            .padding(16)
            .borderRadius(12)
            .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
          }

          // ---- 日志尾部 ----
          if (this.logTail.length > 0) {
            Column({ space: 6 }) {
              Text('日志尾部')
                .fontSize(12)
                .fontWeight(FontWeight.Medium)
                .fontColor(COLOR_TEXT_SECONDARY)
              Scroll() {
                Text(this.logTail)
                  .fontSize(11)
                  .fontColor(COLOR_TEXT_SECONDARY)
                  .fontFamily('monospace')
                  .width('100%')
              }
              .constraintSize({ maxHeight: LOG_TAIL_MAX_HEIGHT })
              .width('100%')
              .scrollBar(BarState.Auto)
            }
            .alignItems(HorizontalAlign.Start)
            .width('100%')
            .padding(16)
            .borderRadius(12)
            .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
          }

          // ---- 联网与变体说明 ----
          Column({ space: 8 }) {
            Row({ space: 6 }) {
              Text('提示')
                .fontSize(11)
                .fontColor(COLOR_WARNING)
                .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                .borderRadius(4)
                .backgroundColor(this.theme.bgInput ?? '#EEEEEE')
              Text('安装与在线查询需要引擎联网：安装前会先检测网络，离线时直接提示、不产生半安装。')
                .fontSize(12)
                .fontColor(COLOR_TEXT_SECONDARY)
                .layoutWeight(1)
            }
            .width('100%')
            .alignItems(VerticalAlign.Top)
            Text('精简变体（中文常用版 / 高中版）未收录的宏包，在文档编译报「缺宏包」时，'
              + '在这里搜索并在线补装，装完回到工作台重新编译即可。')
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
        .width('100%')
        // 底部 112vp：给悬浮页签栏留出净空，滚到底时末尾组件不被页签栏盖住。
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

  /**
   * 失败 → 可展示文案。引擎离线（unreachable / engine_offline）单独分支：
   * 该提示与「虚机断网」（任务 error 里的「引擎未联网」）是两个不同层面，
   * 前者连 Agent 都够不到，后者 Agent 在但出不了网。
   */
  static describeFailure(e: Object): string {
    const err = e as AgentApiError;
    if (err !== null && typeof err.code === 'string') {
      if (err.unreachable === true || err.code === 'engine_offline') {
        return '引擎未连接：请先确认融合引擎正在运行、Ayakaleaf 已完成部署，再操作宏包。';
      }
      return err.message;
    }
    const plain = e as Error;
    return plain.message !== undefined ? plain.message : String(e);
  }
}
