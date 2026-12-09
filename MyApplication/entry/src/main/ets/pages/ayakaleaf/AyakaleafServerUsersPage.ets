/**
 * AyakaleafServerUsersPage.ets — 服务端账号管理（US-H / FR-050 / T097）。
 *
 * 账户中心「服务端账号管理」的二级页：列出 Overleaf 里的全部服务端账号
 * （搜索 / 角色 / 协作标记 / 显示名 / 状态），并提供停用 / 恢复 / 重置密码 /
 * 授予与撤销管理员五项操作。数据与操作全部经 Agent 管理端 API（`/admin/users`，
 * mongosh 提权通道），本页不直接碰数据库。
 *
 * 三条硬约束：
 *   1. 权限门控：仅本地 ADMIN 可进（入口在账户中心按 isAdmin 显隐，本页再挡一次
 *      ——防的是未来入口被放到不受控位置）；
 *   2. 破坏性操作就地确认（停用/撤销管理员/重置密码），不用弹窗——与账户中心同款
 *      理由：弹窗在平板上容易被顺手点掉，就地确认把「要动的是谁」留在屏幕上；
 *   3. 重置密码的新明文口令只显示一次：Agent 只随响应返回一次，本页展示后由用户
 *      复制转交；关掉本页就再也拿不到了（需要再重置一次）。
 *
 * 空态与错误分类（SC-013）：列表为空显示空态引导、查询失败显示错误卡与重试，
 * 绝不渲染一张白页。
 */
import { pasteboard } from '@kit.BasicServicesKit';
import { ThemeColors, COLOR_ERROR, COLOR_SUCCESS, COLOR_WARNING, COLOR_TEXT_SECONDARY } from 'commons';
import {
  AgentApiError, AgentClient, ServerAccountView, ServerUserAction, ServerUserActionResult
} from 'feature_ayakaleaf';

/** 待确认操作（就地确认态）。 */
class PendingAction {
  readonly email: string;
  readonly action: ServerUserAction;

  constructor(email: string, action: ServerUserAction) {
    this.email = email;
    this.action = action;
  }
}

@Component
export struct AyakaleafServerUsersPage {
  @Prop theme: ThemeColors = {} as ThemeColors;
  @Prop topSafeHeight: number = 0;
  @Prop bottomSafeHeight: number = 0;
  /** 仅本地管理员可用（FR-050 权限门控）。 */
  @Prop isLocalAdmin: boolean = false;

  agent: AgentClient | null = null;

  onBack: () => void = (): void => {};

  @State private users: ServerAccountView[] = [];
  @State private loading: boolean = false;
  /** 搜索关键字（邮箱/显示名模糊匹配，大小写不敏感）。 */
  @State private keyword: string = '';
  @State private busy: boolean = false;
  @State private errorText: string = '';
  @State private noticeText: string = '';
  /** 待确认的操作；null 表示没有展开中的确认。 */
  @State private pending: PendingAction | null = null;
  /** 重置密码后的新口令（仅显示一次，配复制按钮转交）。 */
  @State private newPassword: string = '';

  aboutToAppear(): void {
    if (this.isLocalAdmin) {
      void this.refresh_();
    }
  }

  private async refresh_(): Promise<void> {
    if (this.agent === null || this.loading) return;
    this.loading = true;
    this.errorText = '';
    try {
      this.users = await this.agent.listServerUsers();
    } catch (e) {
      this.users = [];
      this.errorText = AyakaleafServerUsersPage.describeFailure(e);
    } finally {
      this.loading = false;
    }
  }

  /** 关键字过滤：邮箱与显示名都参与匹配。 */
  private filteredUsers_(): ServerAccountView[] {
    const needle: string = this.keyword.trim().toLowerCase();
    if (needle.length === 0) return this.users;
    const matched: ServerAccountView[] = [];
    for (const user of this.users) {
      if (user.email.toLowerCase().indexOf(needle) >= 0
        || user.displayName.toLowerCase().indexOf(needle) >= 0) {
        matched.push(user);
      }
    }
    return matched;
  }

  /** 状态标签：SUSPENDED 单独出警示色（AC：停用后登录被拒）。 */
  private static statusLabel(status: string): string {
    if (status === 'SUSPENDED') return '已停用';
    if (status === 'ACTIVE') return '正常';
    return status;
  }

  private static actionLabel(action: ServerUserAction): string {
    switch (action) {
      case ServerUserAction.SUSPEND: return '停用';
      case ServerUserAction.RESTORE: return '恢复';
      case ServerUserAction.RESET_PASSWORD: return '重置密码';
      case ServerUserAction.GRANT_ADMIN: return '授予管理员';
      case ServerUserAction.REVOKE_ADMIN: return '撤销管理员';
      default: return '操作';
    }
  }

  /** 确认文案：让用户在点「确认」前看到这项操作意味着什么。 */
  private static confirmText(action: ServerUserAction): string {
    switch (action) {
      case ServerUserAction.SUSPEND: return '停用后该账号将无法登录，数据保留';
      case ServerUserAction.REVOKE_ADMIN: return '撤销后该账号将失去管理面板权限';
      case ServerUserAction.RESET_PASSWORD: return '旧密码立即失效，新密码仅显示一次';
      default: return '';
    }
  }

  private async act_(email: string, action: ServerUserAction): Promise<void> {
    if (this.agent === null || this.busy) return;
    this.busy = true;
    this.errorText = '';
    this.noticeText = '';
    this.newPassword = '';
    try {
      const result: ServerUserActionResult = await this.agent.serverUserAction(action, email);
      this.pending = null;
      if (action === ServerUserAction.RESET_PASSWORD
        && result.newPassword !== undefined && result.newPassword.length > 0) {
        this.newPassword = result.newPassword;
        this.noticeText = `已重置 ${email} 的密码，新密码见下方（仅显示一次，请及时复制转交）。`;
      } else {
        this.noticeText = `已完成「${AyakaleafServerUsersPage.actionLabel(action)}」：${email}`;
      }
      await this.refresh_();
    } catch (e) {
      const err = e as AgentApiError;
      if (err.code === 'user_not_found') {
        // 账号在别处被删（例如本机账户中心联动删号）：不算错误场景，刷新即可。
        this.pending = null;
        this.errorText = `账号 ${email} 已不存在（可能刚被删除），列表已刷新。`;
        await this.refresh_();
      } else {
        this.errorText = AyakaleafServerUsersPage.describeFailure(e);
      }
    } finally {
      this.busy = false;
    }
  }

  /** 新口令复制到系统剪贴板（转交队友用）。 */
  private copyPassword_(): void {
    if (this.newPassword.length === 0) return;
    const data: pasteboard.PasteData = pasteboard.createData(
      pasteboard.MIMETYPE_TEXT_PLAIN, this.newPassword);
    pasteboard.getSystemPasteboard().setData(data).catch((): void => {
      this.errorText = '复制失败，请手动抄录新密码。';
    });
    this.noticeText = '新密码已复制到剪贴板。';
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
        Text('服务端账号')
          .fontSize(22)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.theme.textPrimary ?? '#000000')
        Blank()
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 12, bottom: 8 })

      Scroll() {
        Column({ space: 14 }) {
          if (!this.isLocalAdmin) {
            // 权限门控（FR-050）：入口虽然按 isAdmin 显隐，这里再挡一次。
            Column({ space: 8 }) {
              Text('仅管理员可管理服务端账号')
                .fontSize(15)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.theme.textPrimary ?? '#000000')
              Text('服务端账号的停用与授权只对本地管理员开放。请先用管理员账号登录。')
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
            // ---- 搜索 ----
            Row({ space: 8 }) {
              TextInput({ placeholder: '搜索邮箱或显示名', text: this.keyword })
                .layoutWeight(1)
                .height(40)
                .fontSize(13)
                .backgroundColor(this.theme.bgInput ?? '#EEEEEE')
                .onChange((value: string): void => { this.keyword = value; })
              Button('刷新')
                .height(40)
                .enabled(!this.loading && !this.busy)
                .onClick((): void => { void this.refresh_(); })
            }
            .width('100%')

            if (this.loading) {
              Text('正在读取服务端账号…')
                .fontSize(13)
                .fontColor(COLOR_TEXT_SECONDARY)
                .width('100%')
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

            // ---- 新口令展示（仅重置密码后出现一次） ----
            if (this.newPassword.length > 0) {
              Column({ space: 8 }) {
                Text('新密码')
                  .fontSize(12)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(COLOR_TEXT_SECONDARY)
                Text(this.newPassword)
                  .fontSize(16)
                  .fontColor(this.theme.textPrimary ?? '#000000')
                  .fontFamily('monospace')
                  .width('100%')
                Button('复制')
                  .height(36)
                  .onClick((): void => { this.copyPassword_(); })
              }
              .alignItems(HorizontalAlign.Start)
              .width('100%')
              .padding(16)
              .borderRadius(12)
              .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
            }

            // ---- 账号列表 ----
            Column({ space: 10 }) {
              Row({ space: 8 }) {
                Text('全部账号')
                  .fontSize(14)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(this.theme.textPrimary ?? '#000000')
                Blank()
                Text(`${this.filteredUsers_().length} / ${this.users.length} 个`)
                  .fontSize(12)
                  .fontColor(COLOR_TEXT_SECONDARY)
              }
              .width('100%')

              if (!this.loading && this.users.length === 0 && this.errorText.length === 0) {
                // 空态（SC-013）：不渲染白页，给出下一步。
                Text('服务端还没有账号。注册本地账号后会自动开户；也可以先到工作台注册页手动创建。')
                  .fontSize(12)
                  .fontColor(COLOR_TEXT_SECONDARY)
                  .width('100%')
              }

              ForEach(this.filteredUsers_(), (user: ServerAccountView): void => {
                Column({ space: 6 }) {
                  Row({ space: 6 }) {
                    Text(user.displayName.length > 0 ? user.displayName : user.email)
                      .fontSize(14)
                      .fontWeight(FontWeight.Medium)
                      .fontColor(this.theme.textPrimary ?? '#000000')
                      .layoutWeight(1)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                    if (user.isAdmin) {
                      Text('管理员')
                        .fontSize(11)
                        .fontColor(COLOR_SUCCESS)
                        .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                        .borderRadius(4)
                        .backgroundColor(this.theme.bgInput ?? '#EEEEEE')
                    }
                    if (user.collabMark) {
                      Text('协作')
                        .fontSize(11)
                        .fontColor(COLOR_WARNING)
                        .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                        .borderRadius(4)
                        .backgroundColor(this.theme.bgInput ?? '#EEEEEE')
                    }
                    Text(AyakaleafServerUsersPage.statusLabel(user.status))
                      .fontSize(11)
                      .fontColor(user.status === 'SUSPENDED' ? COLOR_WARNING : COLOR_TEXT_SECONDARY)
                  }
                  .width('100%')

                  Text(user.email)
                    .fontSize(11)
                    .fontColor(COLOR_TEXT_SECONDARY)
                    .width('100%')
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })

                  this.ActionRow_(user)
                }
                .alignItems(HorizontalAlign.Start)
                .width('100%')
                .padding({ top: 8, bottom: 8 })
              }, (user: ServerAccountView): string => user.email)
            }
            .alignItems(HorizontalAlign.Start)
            .width('100%')
            .padding(16)
            .borderRadius(12)
            .backgroundColor(this.theme.bgCard ?? '#F5F5F5')

            // ---- 说明 ----
            Column({ space: 6 }) {
              Text('停用：该账号无法登录，数据与项目保留；恢复后即可再次登录。')
                .fontSize(12)
                .fontColor(COLOR_TEXT_SECONDARY)
                .width('100%')
              Text('重置密码：旧密码立即失效，新密码仅显示一次，请复制后转交给该账号的使用者。')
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
   * 单账号操作行：确认中的账号展开「确认/取消」，其余给当前状态下的可用操作。
   * 恢复/授予管理员无破坏性，直接执行；停用/撤销/重置密码先就地展开确认。
   */
  @Builder
  private ActionRow_(user: ServerAccountView) {
    if (this.pending !== null && this.pending.email === user.email) {
      Row({ space: 12 }) {
        Text(AyakaleafServerUsersPage.confirmText(this.pending.action))
          .fontSize(11)
          .fontColor(COLOR_ERROR)
          .layoutWeight(1)
        Text('确认')
          .fontSize(12)
          .fontColor(COLOR_ERROR)
          .onClick((): void => {
            const pending: PendingAction | null = this.pending;
            if (pending === null) return;
            void this.act_(pending.email, pending.action);
          })
        Text('取消')
          .fontSize(12)
          .fontColor(COLOR_TEXT_SECONDARY)
          .onClick((): void => { this.pending = null; })
      }
      .width('100%')
    } else {
      Row({ space: 14 }) {
        if (user.status === 'SUSPENDED') {
          Text('恢复')
            .fontSize(12)
            .fontColor(this.busy ? COLOR_TEXT_SECONDARY : COLOR_SUCCESS)
            .onClick((): void => { void this.act_(user.email, ServerUserAction.RESTORE); })
        } else {
          Text('停用')
            .fontSize(12)
            .fontColor(this.busy ? COLOR_TEXT_SECONDARY : COLOR_WARNING)
            .onClick((): void => {
              if (this.busy) return;
              this.pending = new PendingAction(user.email, ServerUserAction.SUSPEND);
            })
        }
        Text('重置密码')
          .fontSize(12)
          .fontColor(this.busy ? COLOR_TEXT_SECONDARY : (this.theme.textPrimary ?? '#000000'))
          .onClick((): void => {
            if (this.busy) return;
            this.pending = new PendingAction(user.email, ServerUserAction.RESET_PASSWORD);
          })
        if (user.isAdmin) {
          Text('撤销管理员')
            .fontSize(12)
            .fontColor(this.busy ? COLOR_TEXT_SECONDARY : COLOR_WARNING)
            .onClick((): void => {
              if (this.busy) return;
              this.pending = new PendingAction(user.email, ServerUserAction.REVOKE_ADMIN);
            })
        } else {
          Text('授予管理员')
            .fontSize(12)
            .fontColor(this.busy ? COLOR_TEXT_SECONDARY : (this.theme.textPrimary ?? '#000000'))
            .onClick((): void => {
              if (this.busy) return;
              this.pending = new PendingAction(user.email, ServerUserAction.GRANT_ADMIN);
            })
        }
        Blank()
      }
      .width('100%')
    }
  }

  /** 失败 → 可展示文案；连接类与业务类分开说（处理方式完全不同）。 */
  static describeFailure(e: Object): string {
    const err = e as AgentApiError;
    if (err !== null && typeof err.code === 'string') {
      if (err.unreachable === true || err.code === 'engine_offline') {
        return '引擎未连接：请确认融合引擎正在运行、Ayakaleaf 已部署，再刷新。';
      }
      return err.message;
    }
    const plain = e as Error;
    return plain.message !== undefined ? plain.message : String(e);
  }
}
