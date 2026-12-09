/**
 * AyakaleafTemplatesPage.ets — 中文模板库（US-E / FR-046 / T088）。
 *
 * 「项目与模板」页签的内容：五套内置中文模板的卡片（名称/描述/分类/引擎）与
 * 「一键新建」。三条 UI 契约直接来自 spec 验收：
 *
 *   1. 启动清单校验失败 → 对应模板入口**置灰**并提示重装应用（AC3）；
 *   2. 服务未运行 → 模板**可浏览**，新建入口提示先启动服务（AC4）；
 *   3. 一键新建 → 经 Overleaf 项目上传 API 建出新项目，成功后到「工作台」打开（AC1）。
 *
 * 编排不在本页：清单校验与创建链路都在 TemplateLibrary（feature_ayakaleaf），
 * 本页只负责呈现与把「点了哪个模板」变成一次调用——与服务台/备份页的分层一致。
 *
 * 端点心跳轮询仍归服务台页签所有；本页只订阅 AyakaleafStatus 单例，取址时
 * refreshNow() 读一次 endpoint.json，不建第二个轮询器（与工作台页签同策略）。
 *
 * T103 起本页兼任文件夹同步（US-F）的入口与宿主：同步引擎的生命周期挂在本页
 * （页签根）——子页 AyakaleafFolderSyncPage 只做绑定管理 UI，引擎实例由这里
 * 构造、启动、停止。设置存储（AyakaleafSettingsStore）在引擎与绑定管理页之间
 * **共享同一实例**：store 有实例级缓存，各建一份会互相看不到对方的写入。
 */
import { common } from '@kit.AbilityKit';
import { ThemeColors, AppLogger, LOG_DOMAIN_AYAKALEAF, COLOR_ERROR, COLOR_SUCCESS, COLOR_WARNING, COLOR_TEXT_SECONDARY } from 'commons';
import {
  AyakaleafSettingsStore, AyakaleafState, AyakaleafStatus, AyakaleafStatusSnapshot,
  AyakaleafService, FolderSyncEngine, LocalUserRecord, LocalUserStore, OverleafAccountService,
  TemplateBundle, TemplateBundleState, TemplateCreateResult, TemplateLibrary, TemplateVerifyState,
} from 'feature_ayakaleaf';
import { isAyakaleafSupported } from './AyakaleafServicePage';
import { AyakaleafFolderSyncPage } from './AyakaleafFolderSyncPage';

const TAG: string = 'AyakaleafTemplatesPage';

/** 页签内视图：模板库（默认）/ 文件夹同步绑定管理（US-F）。 */
enum ProjectsViewMode {
  TEMPLATES = 0,
  FOLDERSYNC = 1,
}

/** 分类标识 → 展示标签。未知分类原样显示，不吞掉清单新加的取值。 */
function categoryLabel(category: string): string {
  switch (category) {
    case 'thesis': return '论文';
    case 'journal': return '期刊';
    case 'exam': return '试卷';
    case 'contest': return '竞赛';
    default: return category;
  }
}

/** 卡片视图模型：模板元数据 + 校验结果快照。重建数组即整表刷新。 */
class TemplateCardData {
  readonly bundle: TemplateBundle;
  readonly verified: boolean;
  readonly verifyNote: string;

  constructor(bundle: TemplateBundle, state: TemplateBundleState) {
    this.bundle = bundle;
    this.verified = state.state === TemplateVerifyState.VERIFIED;
    this.verifyNote = state.note;
  }
}

@Component
export struct AyakaleafTemplatesPage {
  @Prop theme: ThemeColors = {} as ThemeColors;
  @Prop topSafeHeight: number = 0;
  @Prop bottomSafeHeight: number = 0;

  /** 清单校验进行中（首次进入与手动重试）。 */
  @State private loading: boolean = true;
  /** 清单级失败（缺失/非法 JSON/结构不符）：整页只显示错误卡与重试。 */
  @State private loadError: string = '';
  @State private cards: TemplateCardData[] = [];
  @State private snapshot: AyakaleafStatusSnapshot = {
    state: AyakaleafState.NOT_DEPLOYED, detail: '', changedAt: 0,
  };
  /** 正在创建的模板 id；空串表示空闲。同一时间只允许一个创建在途。 */
  @State private creatingId: string = '';
  /** 创建成功提示（与错误分开：成功用普通色，错误用红）。 */
  @State private noticeText: string = '';
  @State private errorText: string = '';
  /** 页签内视图切换（T103）：模板库 ↔ 文件夹同步。 */
  @State private mode: ProjectsViewMode = ProjectsViewMode.TEMPLATES;

  private context_: common.UIAbilityContext = AppStorage.get<common.UIAbilityContext>('uiAbilityContext')!;
  private service_: AyakaleafService | null = null;
  private account_: OverleafAccountService | null = null;
  private library_: TemplateLibrary | null = null;
  private userStore_: LocalUserStore | null = null;
  /** 与同步引擎/绑定管理页共享的设置存储（实例级缓存，必须单实例）。 */
  private syncSettings_: AyakaleafSettingsStore | null = null;
  /** 同步引擎（US-F）：生命周期归本页签根，子页只消费实例。 */
  private syncEngine_: FolderSyncEngine | null = null;
  private unsubscribe_: (() => void) | null = null;

  aboutToAppear(): void {
    // 门面可为 null（拿不到公共下载目录）：模板仍可浏览，只是一键新建必然失败。
    this.service_ = AyakaleafService.create(this.context_);
    // 站点地址用提供者形式传入——VM 的 NAT 地址会变，不能缓存字符串。
    this.account_ = new OverleafAccountService(this.context_, (): string => this.siteAddress_());
    this.library_ = new TemplateLibrary(this.context_, this.account_);
    this.userStore_ = new LocalUserStore(this.context_);
    this.unsubscribe_ = AyakaleafStatus.instance().subscribe((s: AyakaleafStatusSnapshot): void => {
      this.snapshot = s;
    });
    this.snapshot = AyakaleafStatus.instance().snapshot();
    this.startSyncEngine_();
    void this.refreshLibrary_();
  }

  aboutToDisappear(): void {
    if (this.unsubscribe_ !== null) this.unsubscribe_();
    this.unsubscribe_ = null;
    if (this.syncEngine_ !== null) this.syncEngine_.stop();
    this.syncEngine_ = null;
  }

  /** 构造并启动同步引擎（T103）：依赖全部来自本页已装配的门面与账号链路。 */
  private startSyncEngine_(): void {
    if (this.service_ === null || this.account_ === null) return;
    this.syncSettings_ = new AyakaleafSettingsStore(this.context_);
    this.syncEngine_ = new FolderSyncEngine(this.context_, {
      agent: this.service_.agent(),
      account: this.account_,
      settings: this.syncSettings_,
      localUserName: (): string => {
        const user: LocalUserRecord | null = this.userStore_ !== null ? this.userStore_.current() : null;
        return user !== null ? user.userName : '';
      },
      isServiceOnline: (): boolean => this.snapshot.state === AyakaleafState.RUNNING,
      onNotice: null,
    });
    this.syncEngine_.start();
  }

  /** 站点地址。按需同步读一次心跳再取址；轮询归服务台页签。 */
  private siteAddress_(): string {
    if (this.service_ === null) return '';
    this.service_.discovery().refreshNow();
    return this.service_.siteUrl();
  }

  /** 清单加载 + 逐 zip 校验 → 卡片数据。模板级失败落在卡片上（置灰），不进 loadError。 */
  private async refreshLibrary_(): Promise<void> {
    if (this.library_ === null) return;
    this.loading = true;
    this.loadError = '';
    try {
      await this.library_.loadAndVerify();
      const bundles: TemplateBundle[] = this.library_.bundles();
      if (bundles.length === 0) {
        this.loadError = '模板清单加载失败：清单缺失或结构不合法，请重装应用。';
        this.cards = [];
        return;
      }
      const cards: TemplateCardData[] = [];
      for (const bundle of bundles) {
        cards.push(new TemplateCardData(bundle, this.library_.stateOf(bundle.id)));
      }
      this.cards = cards;
    } catch (e) {
      const err = e as Error;
      this.loadError = `模板清单加载失败：${err.message}`;
      this.cards = [];
    } finally {
      this.loading = false;
    }
  }

  /**
   * 一键新建。三道门都在 UI 侧先挡：未运行给引导（AC4）、未登录给引导、
   * 校验失败直接不可点（AC3）——让用户在点下去之前就知道为什么不行。
   */
  private async createOne_(card: TemplateCardData): Promise<void> {
    if (this.library_ === null || this.userStore_ === null) return;
    if (this.creatingId.length > 0) return;
    if (!card.verified) return;
    if (this.snapshot.state !== AyakaleafState.RUNNING) {
      this.noticeText = '';
      this.errorText = '服务未运行：请先到「服务台」启动 Ayakaleaf 服务，再一键新建项目。';
      return;
    }
    const user: LocalUserRecord | null = this.userStore_.current();
    if (user === null) {
      this.noticeText = '';
      this.errorText = '请先在「服务台」登录本地账号，再从模板新建项目。';
      return;
    }
    this.creatingId = card.bundle.id;
    this.errorText = '';
    this.noticeText = '';
    try {
      // 项目名默认取模板展示名；服务端重名时自动加序号（与手动上传行为一致）。
      const result: TemplateCreateResult = await this.library_.createProject(
        card.bundle.id, user.userName, card.bundle.name);
      if (result.ok) {
        this.noticeText = `项目「${card.bundle.name}」已创建，请到「工作台」页签打开。`;
      } else {
        this.errorText = result.error;
      }
    } catch (e) {
      const err = e as Error;
      this.errorText = err.message;
      AppLogger.warn(TAG, `模板新建失败：${err.message}`, e as Object, LOG_DOMAIN_AYAKALEAF);
    } finally {
      this.creatingId = '';
    }
  }

  build() {
    Column() {
      if (this.mode === ProjectsViewMode.FOLDERSYNC) {
        // ---- 文件夹同步（US-F / T103）：整页切换，安全区由子页自处理 ----
        AyakaleafFolderSyncPage({
          theme: this.theme,
          topSafeHeight: this.topSafeHeight,
          bottomSafeHeight: this.bottomSafeHeight,
          engine: this.syncEngine_,
          agent: this.service_ !== null ? this.service_.agent() : null,
          settings: this.syncSettings_,
          onBack: (): void => {
            this.mode = ProjectsViewMode.TEMPLATES;
          },
        })
      } else {
        Scroll() {
          Column({ space: 12 }) {
            Row() {
              Text('项目与模板')
                .fontSize(22)
                .fontWeight(FontWeight.Bold)
                .fontColor(this.theme.textPrimary ?? '#000000')
                .layoutWeight(1)
              Text('文件夹同步')
                .fontSize(14)
                .fontColor(this.theme.textPrimary ?? '#000000')
                .padding({ left: 10, right: 10, top: 6, bottom: 6 })
                .onClick((): void => {
                  this.mode = ProjectsViewMode.FOLDERSYNC;
                })
            }
            .width('100%')
            .padding({ top: this.topSafeHeight + 12 })
            .alignItems(VerticalAlign.Bottom)

        if (!isAyakaleafSupported()) {
          // 设备门控（FR-003）：页面内部再判一次，防御入口被放到不受控位置。
          Column({ space: 8 }) {
            Text('此设备不支持本地托管')
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.theme.textPrimary ?? '#000000')
            Text('中文模板库依赖融合开发引擎里的 Ayakaleaf 服务栈，仅在 2in1（鸿蒙电脑）形态可用。')
              .fontSize(12)
              .fontColor(COLOR_TEXT_SECONDARY)
              .width('100%')
          }
          .alignItems(HorizontalAlign.Start)
          .width('100%')
          .padding(16)
          .borderRadius(12)
          .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
        } else if (this.loading) {
          Column() {
            Text('正在校验模板资源…')
              .fontSize(13)
              .fontColor(COLOR_TEXT_SECONDARY)
          }
          .width('100%')
          .padding(16)
          .borderRadius(12)
          .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
        } else if (this.loadError.length > 0) {
          Column({ space: 10 }) {
            Text(this.loadError)
              .fontSize(13)
              .fontColor(COLOR_ERROR)
              .width('100%')
            Button('重试')
              .width('100%')
              .height(40)
              .onClick((): void => { void this.refreshLibrary_(); })
          }
          .alignItems(HorizontalAlign.Start)
          .width('100%')
          .padding(16)
          .borderRadius(12)
          .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
        } else {
          // 服务未运行引导（AC4）：可浏览，新建给引导——横幅常驻，不用弹窗。
          if (this.snapshot.state !== AyakaleafState.RUNNING) {
            Row({ space: 6 }) {
              Text('提示')
                .fontSize(11)
                .fontColor(COLOR_WARNING)
                .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                .borderRadius(4)
                .backgroundColor(this.theme.bgInput ?? '#EEEEEE')
              Text('服务未运行：模板可浏览，一键新建需先到「服务台」启动 Ayakaleaf 服务。')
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

          // 模板瓦片网格（T114）：SM 单列 / MD 双列 / LG 三列，替代全宽卡片堆叠——
          // 断点阈值与 DeviceProfile（600/840vp）对齐；页面占满窗口宽度，参考系用默认窗口尺寸。
          // 注意：value 数组长度决定启用断点数，必须给满 3 个阈值，lg 档才会生效。
          GridRow({
            columns: { sm: 4, md: 8, lg: 12 },
            gutter: { x: 12, y: 12 },
            breakpoints: { value: ['320vp', '600vp', '840vp'] },
          }) {
            ForEach(this.cards, (card: TemplateCardData): void => {
              GridCol({ span: { sm: 4, md: 4, lg: 4 } }) {
                Column({ space: 8 }) {
                  Row({ space: 8 }) {
                    Text(card.bundle.name)
                      .fontSize(15)
                      .fontWeight(FontWeight.Medium)
                      .fontColor(this.theme.textPrimary ?? '#000000')
                      .layoutWeight(1)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                    Text(categoryLabel(card.bundle.category))
                      .fontSize(11)
                      .fontColor(COLOR_TEXT_SECONDARY)
                      .padding({ left: 8, right: 8, top: 3, bottom: 3 })
                      .borderRadius(6)
                      .backgroundColor(this.theme.bgInput ?? '#EEEEEE')
                  }
                  .width('100%')

                  Text(card.bundle.description)
                    .fontSize(12)
                    .lineHeight(19)
                    .fontColor(COLOR_TEXT_SECONDARY)
                    .width('100%')
                    .maxLines(2)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })

                  Text(`${card.bundle.engine} · v${card.bundle.version} · 入口 ${card.bundle.entry}`)
                    .fontSize(11)
                    .fontColor(COLOR_TEXT_SECONDARY)
                    .width('100%')
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })

                  if (!card.verified) {
                    Text(card.verifyNote.length > 0 ? card.verifyNote : '模板资源校验失败，请重装应用')
                      .fontSize(12)
                      .fontColor(COLOR_WARNING)
                      .width('100%')
                      .maxLines(2)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                  }

                  // Blank 吃掉同行等高拉伸出来的剩余高度，把按钮钉在瓦片底部。
                  Blank()

                  Button(this.creatingId === card.bundle.id ? '创建中…'
                    : (card.verified ? '一键新建' : '暂不可用'))
                    .width('100%')
                    .height(40)
                    .enabled(card.verified && this.creatingId.length === 0)
                    .onClick((): void => { void this.createOne_(card); })
                }
                .alignItems(HorizontalAlign.Start)
                .width('100%')
                // 等高钉底：不能在 Scroll 链里用 height('100%')（循环测量会让 Blank 膨胀到
                // 整个视口、卡片被拉满全屏）；用 minHeight 给定有界高度，Blank 安全填底。
                .constraintSize({ minHeight: 210 })
                .padding(16)
                .borderRadius(12)
                .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
              }
            }, (card: TemplateCardData): string => card.bundle.id)
          }
          .width('100%')
          .alignItems(ItemAlign.Stretch)
        }
        }
        .width('100%')
        // 底部 112vp：给悬浮 dock 留出净空，滚到底时最后一行瓦片不被 dock 盖住。
        .padding({ left: 16, right: 16, bottom: this.bottomSafeHeight + 112 })
        }
        .width('100%')
        .height('100%')
        .backgroundColor(this.theme.bgPrimary ?? '#F1F3F5')
        .scrollBar(BarState.Auto)
        .align(Alignment.Top)
      }
    }
    .width('100%')
    .height('100%')
    // 页面不可见降频（FR-047）：本页签整体不可见时同步引擎切 IDLE 节奏，回前台恢复。
    .onVisibleAreaChange([0.0, 1.0], (isVisible: boolean, currentRatio: number): void => {
      if (this.syncEngine_ !== null) {
        this.syncEngine_.setThrottled(!isVisible || currentRatio < 0.5);
      }
    })
  }
}
