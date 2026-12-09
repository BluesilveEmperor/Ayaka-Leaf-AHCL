/**
 * AyakaleafBackupPage.ets — 备份与恢复（US10 / T056）。
 *
 * 这一页存在的理由只有一个：**用户会弄坏东西**。误删项目、升级踩坑、引擎快照回滚，
 * 都得有一条「回到昨天」的路。所以它不做花活，只保证三件事：
 *
 *   1. 备份真的落在了用户能看见的地方——归档写到共享文件夹 `backups/`，
 *      用文件管理器就能拷走。云不背这个锅，用户自己手里的那份才是最后保险。
 *   2. 恢复之前一定先停服务。运行中恢复等于一边写一边覆盖数据库，
 *      结果不是「恢复到一半」而是「数据库损坏」；Agent 侧强校验，UI 侧再挡一次
 *      （挡在这里是为了让用户看到原因，而不是等一次 HTTP 400 才知道）。
 *   3. 破坏性操作就地确认。恢复会覆盖现有数据、删除归档不可撤销，
 *      这两件事都不用弹窗——弹窗在平板上很容易被顺手点掉。
 *
 * 关于「引擎快照」：那是 VM 整机快照，和这里的应用级备份是两层不同的保险，
 * 不能互相替代，页尾用一张说明卡把这个区别讲清楚，顺便提醒快照数量上限。
 */
import { ThemeColors, COLOR_ERROR, COLOR_SUCCESS, COLOR_WARNING, COLOR_TEXT_SECONDARY } from 'commons';
import {
  AgentApiError, AgentClient, AgentTaskHandle, AgentTaskProgress,
  BackupScope, ShareChannel, ShareFileEntry
} from 'feature_ayakaleaf';

/** 备份范围选项。ArkTS 不允许无类型对象字面量，选项要有显式接口。 */
interface ScopeOption {
  scope: BackupScope;
  label: string;
  hint: string;
}

const SCOPE_OPTIONS: ScopeOption[] = [
  { scope: BackupScope.ALL, label: '全量', hint: '数据库 + 缓存 + 项目文件' },
  { scope: BackupScope.MONGO, label: '仅数据库', hint: '账号、项目结构、权限' },
  { scope: BackupScope.REDIS, label: '仅缓存', hint: '编译队列与会话（一般不用单独备份）' },
  { scope: BackupScope.FILES, label: '仅项目文件', hint: 'PDF、图片、上传的源文件' },
];

/** 引擎侧快照上限。融合开发引擎对单虚拟机可保留的快照数有限，超了最早的那个会被顶掉。 */
const ENGINE_SNAPSHOT_LIMIT: number = 5;

@Component
export struct AyakaleafBackupPage {
  @Prop theme: ThemeColors = {} as ThemeColors;
  @Prop topSafeHeight: number = 0;
  @Prop bottomSafeHeight: number = 0;
  /** 服务是否正在运行。运行中禁止恢复（原因见文件头）。 */
  @Prop stackRunning: boolean = false;

  agent: AgentClient | null = null;
  share: ShareChannel | null = null;

  onBack: () => void = (): void => {};

  @State private archives: ShareFileEntry[] = [];
  @State private scope: BackupScope = BackupScope.ALL;
  /** 备份/恢复进行中；同时用来禁用所有按钮，避免并发写同一批文件。 */
  @State private busy: boolean = false;
  /** 进度百分比 0~100。 */
  @State private progress: number = 0;
  /** 当前阶段文案，直接来自 Agent 的 report()。 */
  @State private phase: string = '';
  @State private errorText: string = '';
  @State private noticeText: string = '';
  /** 待确认恢复的归档名；空串表示没有待确认项。 */
  @State private pendingRestore: string = '';
  /** 待确认删除的归档名。 */
  @State private pendingDelete: string = '';

  aboutToAppear(): void {
    this.refreshArchives_();
  }

  private refreshArchives_(): void {
    if (this.share === null) {
      this.archives = [];
      return;
    }
    try {
      this.archives = this.share.listBackups();
    } catch (e) {
      const err = e as Error;
      this.errorText = `读取备份目录失败：${err.message}`;
      this.archives = [];
    }
  }

  /**
   * 发起一次备份。
   *
   * Agent 立刻返回 taskId，真正的 tar 在后台跑——所以这里不能 await 到「完成」，
   * 必须走 waitTask 轮询，否则界面会僵住几十秒且看不到任何进展。
   */
  private async startBackup_(): Promise<void> {
    if (this.agent === null || this.busy) return;
    this.busy = true;
    this.progress = 0;
    this.phase = '准备中';
    this.errorText = '';
    this.noticeText = '';
    try {
      const handle: AgentTaskHandle = await this.agent.backup(this.scope);
      const final: AgentTaskProgress = await this.agent.waitTask(handle.taskId,
        (p: AgentTaskProgress): void => {
          this.progress = p.progress;
          this.phase = p.phase;
        });
      if (final.state === 'failed') {
        this.errorText = final.phase.length > 0 ? final.phase : '备份失败';
      } else {
        this.noticeText = `备份完成，归档已写入共享文件夹 backups/。`;
        this.refreshArchives_();
      }
    } catch (e) {
      this.errorText = AyakaleafBackupPage.describeFailure(e);
    } finally {
      this.busy = false;
      this.phase = '';
    }
  }

  /**
   * 从指定归档恢复。
   *
   * 双保险：UI 侧先挡「运行中恢复」，Agent 侧还会再挡一次。UI 这一道不是为了安全，
   * 是为了给出可读原因——否则用户只会看到一条 HTTP 400。
   */
  private async restore_(name: string): Promise<void> {
    if (this.agent === null || this.busy) return;
    if (this.stackRunning) {
      this.errorText = '请先在服务台停止服务，再执行恢复。';
      this.pendingRestore = '';
      return;
    }
    this.busy = true;
    this.progress = 0;
    this.phase = '准备中';
    this.errorText = '';
    this.noticeText = '';
    try {
      const handle: AgentTaskHandle = await this.agent.restore(name);
      const final: AgentTaskProgress = await this.agent.waitTask(handle.taskId,
        (p: AgentTaskProgress): void => {
          this.progress = p.progress;
          this.phase = p.phase;
        });
      if (final.state === 'failed') {
        this.errorText = final.phase.length > 0 ? final.phase : '恢复失败';
      } else {
        this.noticeText = `已从 ${name} 恢复，请回到服务台启动服务。`;
        this.pendingRestore = '';
      }
    } catch (e) {
      this.errorText = AyakaleafBackupPage.describeFailure(e);
    } finally {
      this.busy = false;
      this.phase = '';
    }
  }

  private removeArchive_(name: string): void {
    if (this.share === null || this.busy) return;
    try {
      this.share.removeBackup(name);
      this.pendingDelete = '';
      this.noticeText = `已删除归档 ${name}`;
      this.refreshArchives_();
    } catch (e) {
      const err = e as Error;
      this.errorText = `删除失败：${err.message}`;
    }
  }

  private scopeHint(): string {
    for (const option of SCOPE_OPTIONS) {
      if (option.scope === this.scope) return option.hint;
    }
    return '';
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
        Text('备份与恢复')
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
          // ---- 备份范围 + 执行 ----
          Column({ space: 10 }) {
            Text('新建备份')
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.theme.textPrimary ?? '#000000')
            Row({ space: 8 }) {
              ForEach(SCOPE_OPTIONS, (option: ScopeOption): void => {
                Text(option.label)
                  .fontSize(13)
                  .fontColor(option.scope === this.scope
                    ? (this.theme.textPrimary ?? '#000000') : COLOR_TEXT_SECONDARY)
                  .padding({ left: 12, right: 12, top: 7, bottom: 7 })
                  .borderRadius(8)
                  .backgroundColor(option.scope === this.scope
                    ? (this.theme.bgInput ?? '#EEEEEE') : Color.Transparent)
                  .onClick((): void => {
                    if (this.busy) return;
                    this.scope = option.scope;
                  })
              }, (option: ScopeOption): string => option.scope)
            }
            .width('100%')

            Text(this.scopeHint())
              .fontSize(12)
              .fontColor(COLOR_TEXT_SECONDARY)
              .width('100%')

            Button(this.busy ? (this.phase.length > 0 ? this.phase : '处理中…') : '立即备份')
              .width('100%')
              .height(44)
              .enabled(!this.busy)
              .onClick((): void => { void this.startBackup_(); })

            if (this.busy) {
              Progress({ value: this.progress, total: 100, type: ProgressType.Linear })
                .width('100%')
                .color(this.theme.textPrimary ?? '#000000')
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

          // ---- 归档列表 ----
          Column({ space: 10 }) {
            Row({ space: 8 }) {
              Text('已有备份')
                .fontSize(14)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.theme.textPrimary ?? '#000000')
              Blank()
              Text(`${this.archives.length} 个`)
                .fontSize(12)
                .fontColor(COLOR_TEXT_SECONDARY)
            }
            .width('100%')

            if (this.archives.length === 0) {
              Text('还没有备份。归档会保存到共享文件夹的 backups/ 目录，可以直接拷到其他设备。')
                .fontSize(12)
                .fontColor(COLOR_TEXT_SECONDARY)
                .width('100%')
            }

            ForEach(this.archives, (entry: ShareFileEntry): void => {
              Column({ space: 6 }) {
                Text(entry.name)
                  .fontSize(13)
                  .fontColor(this.theme.textPrimary ?? '#000000')
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .width('100%')
                Text(`${AyakaleafBackupPage.formatSize(entry.size)} · ${AyakaleafBackupPage.formatTime(entry.mtimeMs)}`)
                  .fontSize(11)
                  .fontColor(COLOR_TEXT_SECONDARY)
                  .width('100%')

                Row({ space: 14 }) {
                  if (this.pendingRestore === entry.name) {
                    Text('恢复会用归档覆盖当前数据，期间服务必须处于停止状态')
                      .fontSize(11)
                      .fontColor(COLOR_ERROR)
                      .layoutWeight(1)
                    Text('确认恢复')
                      .fontSize(12)
                      .fontColor(COLOR_ERROR)
                      .onClick((): void => { void this.restore_(entry.name); })
                    Text('取消')
                      .fontSize(12)
                      .fontColor(COLOR_TEXT_SECONDARY)
                      .onClick((): void => { this.pendingRestore = ''; })
                  } else if (this.pendingDelete === entry.name) {
                    Text('删除后这个归档就找不回来了')
                      .fontSize(11)
                      .fontColor(COLOR_ERROR)
                      .layoutWeight(1)
                    Text('确认删除')
                      .fontSize(12)
                      .fontColor(COLOR_ERROR)
                      .onClick((): void => { this.removeArchive_(entry.name); })
                    Text('取消')
                      .fontSize(12)
                      .fontColor(COLOR_TEXT_SECONDARY)
                      .onClick((): void => { this.pendingDelete = ''; })
                  } else {
                    Text(this.stackRunning ? '恢复（需先停服务）' : '恢复')
                      .fontSize(12)
                      .fontColor(this.stackRunning || this.busy
                        ? COLOR_TEXT_SECONDARY : (this.theme.textPrimary ?? '#000000'))
                      .onClick((): void => {
                        if (this.busy) return;
                        // 运行中也允许点：弹出的是「为什么不行」而不是静默无反应。
                        this.pendingRestore = entry.name;
                        this.errorText = '';
                      })
                    Text('删除')
                      .fontSize(12)
                      .fontColor(this.busy ? COLOR_TEXT_SECONDARY : COLOR_ERROR)
                      .onClick((): void => {
                        if (this.busy) return;
                        this.pendingDelete = entry.name;
                        this.pendingRestore = '';
                      })
                    Blank()
                  }
                }
                .width('100%')
              }
              .alignItems(HorizontalAlign.Start)
              .width('100%')
              .padding({ top: 8, bottom: 8 })
            }, (entry: ShareFileEntry): string => entry.name)
          }
          .alignItems(HorizontalAlign.Start)
          .width('100%')
          .padding(16)
          .borderRadius(12)
          .backgroundColor(this.theme.bgCard ?? '#F5F5F5')

          // ---- 引擎快照指引 ----
          Column({ space: 8 }) {
            Text('引擎整机快照（另一层保险）')
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.theme.textPrimary ?? '#000000')
            Text('上面的备份只覆盖 Ayakaleaf 的数据目录；如果整个虚拟机被改坏（系统包、运行时、启动脚本），'
              + '就得靠引擎快照回滚。两者不能互相替代。')
              .fontSize(12)
              .fontColor(COLOR_TEXT_SECONDARY)
              .width('100%')
            Text('1. 打开「融合开发引擎」，进入这台 Linux 虚拟机\n'
              + '2. 先停止 Ayakaleaf 服务（服务台 → 停止）\n'
              + '3. 快照列表里选「新建快照」，备注写清当前版本与日期\n'
              + '4. 回滚时选目标快照，等待虚拟机重启完成后再开服务')
              .fontSize(12)
              .fontColor(COLOR_TEXT_SECONDARY)
              .width('100%')
            Row({ space: 6 }) {
              Text('注意')
                .fontSize(11)
                .fontColor(COLOR_WARNING)
                .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                .borderRadius(4)
                .backgroundColor(this.theme.bgInput ?? '#EEEEEE')
              Text(`引擎最多保留 ${ENGINE_SNAPSHOT_LIMIT} 个快照，超出时最早的会被顶掉——`
                + '别把它当长期归档，重要节点请另存一份到电脑上。')
                .fontSize(12)
                .fontColor(COLOR_TEXT_SECONDARY)
                .layoutWeight(1)
            }
            .width('100%')
            .alignItems(VerticalAlign.Top)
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

  /** 把 Agent 侧错误翻成人话；连接类失败单独说，因为处理方式完全不同。 */
  static describeFailure(e: Object): string {
    const err = e as AgentApiError;
    if (err !== null && typeof err.code === 'string') {
      if (err.unreachable === true) return `引擎未响应：${err.message}`;
      return err.message;
    }
    const plain = e as Error;
    return plain.message !== undefined ? plain.message : String(e);
  }

  /** 字节数 → `12.3 MB`。备份文件动辄上百 MB，用字节数展示没有意义。 */
  static formatSize(bytes: number): string {
    if (bytes <= 0) return '—';
    if (bytes < 1024) return `${bytes} B`;
    const kb: number = bytes / 1024;
    if (kb < 1024) return `${kb.toFixed(1)} KB`;
    const mb: number = kb / 1024;
    if (mb < 1024) return `${mb.toFixed(1)} MB`;
    return `${(mb / 1024).toFixed(2)} GB`;
  }

  static formatTime(ts: number): string {
    if (ts <= 0) return '—';
    const date: Date = new Date(ts);
    const pad = (n: number): string => (n < 10 ? `0${n}` : `${n}`);
    return `${date.getFullYear()}-${pad(date.getMonth() + 1)}-${pad(date.getDate())} `
      + `${pad(date.getHours())}:${pad(date.getMinutes())}`;
  }
}
