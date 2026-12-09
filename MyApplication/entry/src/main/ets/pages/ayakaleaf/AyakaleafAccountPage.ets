/**
 * AyakaleafAccountPage.ets — 账户中心（US6 / T044）。
 *
 * 三个职责，都围绕「本地账号 ↔ 服务端账号」这一对关系：
 *   1. 重置服务端密码——用户看不到也不需要记住那个 24 位随机密码，但一旦服务端
 *      数据被动过（例如从别的快照恢复），凭据就会失效，必须能一键重置；
 *   2. 管理面板直达——服务端的用户管理在 Overleaf 自带的 /admin 里，我们不做重复实现；
 *   3. 本地用户管理——删号时**必须联动删服务端账号**，否则 Overleaf 里会留下
 *      永远登录不了、也无法再注册（邮箱占用）的僵尸账号。
 *
 * 破坏性操作一律先就地展开确认（不用弹窗）：删除是不可逆的，而弹窗在平板上
 * 很容易被误点「确定」。就地确认会把上下文（要删的是谁）留在屏幕上。
 */
import { ThemeColors, COLOR_ERROR, COLOR_SUCCESS, COLOR_WARNING, COLOR_TEXT_SECONDARY } from 'commons';
import {
  LocalUserError, LocalUserErrorKind, LocalUserRecord, LocalUserStore,
  OverleafAccountError, OverleafAccountService
} from 'feature_ayakaleaf';

@Component
export struct AyakaleafAccountPage {
  @Prop theme: ThemeColors = {} as ThemeColors;
  @Prop topSafeHeight: number = 0;
  @Prop bottomSafeHeight: number = 0;
  /** 当前登录的本地用户。 */
  @Prop currentUser: LocalUserRecord = {
    id: '', userName: '', displayName: '', passwordHash: '', passwordSalt: '',
    passwordIterations: 0, passwordKeySize: 0, createdAt: 0, lastLoginAt: 0,
    isAdmin: false, isDisabled: false
  } as LocalUserRecord;
  @Prop siteUrl: string = '';

  store: LocalUserStore | null = null;
  account: OverleafAccountService | null = null;

  onBack: () => void = (): void => {};
  onSignOut: () => void = (): void => {};
  /** 打开服务端管理面板（父级通常用系统浏览器打开 `{site}/admin`）。 */
  onOpenAdmin: (url: string) => void = (): void => {};
  /** 打开服务端账号管理页（US-H；父级切到 ServerUsers 模式）。仅本地管理员可见入口。 */
  onOpenServerUsers: () => void = (): void => {};

  @State private users: LocalUserRecord[] = [];
  @State private errorText: string = '';
  @State private noticeText: string = '';
  /** 正在重置密码 / 正在删除时禁用其他按钮。 */
  @State private busy: boolean = false;
  /** 待确认删除的用户 id；空串表示没有待确认项。 */
  @State private pendingDeleteId: string = '';

  aboutToAppear(): void {
    this.refresh_();
  }

  private refresh_(): void {
    this.users = this.store !== null ? this.store.users() : [];
  }

  private findUser(id: string): LocalUserRecord | null {
    for (const u of this.users) {
      if (u.id === id) return u;
    }
    return null;
  }

  /** 重置当前用户的服务端密码。成功后提示新密码已保存（不展示密码本身）。 */
  private async resetPassword_(): Promise<void> {
    if (this.account === null || this.busy) return;
    this.busy = true;
    this.errorText = '';
    this.noticeText = '';
    try {
      await this.account.resetPassword(this.currentUser.userName);
      this.noticeText = '服务端密码已重置，工作台会自动使用新密码登录。';
    } catch (e) {
      const err = e as OverleafAccountError;
      this.errorText = err.message;
    } finally {
      this.busy = false;
    }
  }

  /**
   * 删除本地用户并联动删除服务端账号。
   *
   * 顺序是**先删服务端、后删本地**：反过来的话，如果服务端删除失败，我们就已经
   * 丢掉了目标用户的凭据（邮箱与密码），再也定位不到那个服务端账号，只能手工进库处理。
   */
  private async deleteUser_(target: LocalUserRecord): Promise<void> {
    if (this.store === null || this.busy) return;
    this.busy = true;
    this.errorText = '';
    this.noticeText = '';
    try {
      if (this.account !== null) {
        await this.account.deleteServerAccount(this.currentUser.userName, target.userName);
      }
      this.store.remove(target.id);
      this.pendingDeleteId = '';
      this.refresh_();
      this.noticeText = `已删除 ${target.userName}（本机记录与服务端账号）。`;
    } catch (e) {
      const err = e as OverleafAccountError;
      this.errorText = `${err.message}；${target.userName} 的本地记录已保留。`;
    } finally {
      this.busy = false;
    }
  }

  private toggleDisabled_(target: LocalUserRecord): void {
    if (this.store === null || this.busy) return;
    try {
      this.store.setDisabled(target.id, !target.isDisabled);
      this.refresh_();
      this.noticeText = target.isDisabled ? `已启用 ${target.userName}` : `已停用 ${target.userName}`;
    } catch (e) {
      const err = e as LocalUserError;
      this.errorText = err.kind === LocalUserErrorKind.REJECTED ? err.message : err.message;
    }
  }

  private adminUrl(): string {
    return this.siteUrl.length > 0 ? `${this.siteUrl}/admin` : '';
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
        Text('账户')
          .fontSize(22)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.theme.textPrimary ?? '#000000')
        Blank()
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 12, bottom: 8 })

      Scroll() {
        Column({ space: 14 }) {
          // ---- 当前用户 ----
          Column({ space: 8 }) {
            Row({ space: 8 }) {
              Text(this.currentUser.displayName.length > 0 ? this.currentUser.displayName : this.currentUser.userName)
                .fontSize(17)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.theme.textPrimary ?? '#000000')
              if (this.currentUser.isAdmin) {
                Text('管理员')
                  .fontSize(11)
                  .fontColor(COLOR_SUCCESS)
                  .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                  .borderRadius(4)
                  .backgroundColor(this.theme.bgInput ?? '#EEEEEE')
              }
              Blank()
            }
            .width('100%')
            Text(`本地账号 ${this.currentUser.userName}`)
              .fontSize(12)
              .fontColor(COLOR_TEXT_SECONDARY)
              .width('100%')
            Text(`创建于 ${AyakaleafAccountPage.formatTime(this.currentUser.createdAt)}`)
              .fontSize(12)
              .fontColor(COLOR_TEXT_SECONDARY)
              .width('100%')
          }
          .alignItems(HorizontalAlign.Start)
          .width('100%')
          .padding(16)
          .borderRadius(12)
          .backgroundColor(this.theme.bgCard ?? '#F5F5F5')

          // ---- 服务端账号操作 ----
          Column({ space: 10 }) {
            Text('Ayakaleaf 服务端账号')
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.theme.textPrimary ?? '#000000')
            Text('账号由应用自动创建，密码保存在系统密钥库中，无需手动输入。')
              .fontSize(12)
              .fontColor(COLOR_TEXT_SECONDARY)
              .width('100%')
            Row({ space: 12 }) {
              Button(this.busy ? '处理中…' : '重置服务端密码')
                .height(38)
                .enabled(!this.busy)
                .onClick((): void => { void this.resetPassword_(); })
              Button('打开管理面板')
                .height(38)
                .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
                .fontColor(this.theme.textPrimary ?? '#000000')
                .enabled(this.adminUrl().length > 0)
                .onClick((): void => { this.onOpenAdmin(this.adminUrl()); })
            }
            .width('100%')
            // 服务端账号管理入口（US-H）：列表/停用/恢复/重置/授权在二级页做，
            // 这里只放入口——账户中心已经是二级页，再塞一张管理列表会挤成一团。
            if (this.currentUser.isAdmin) {
              Button('服务端账号管理（停用 / 重置密码 / 授权）')
                .width('100%')
                .height(38)
                .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
                .fontColor(this.theme.textPrimary ?? '#000000')
                .onClick((): void => { this.onOpenServerUsers(); })
            }
            if (this.currentUser.isAdmin) {
              Text('管理面板可查看全部服务端账号、转让项目所有权。')
                .fontSize(12)
                .fontColor(COLOR_TEXT_SECONDARY)
                .width('100%')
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

          // ---- 本地用户列表 ----
          Column({ space: 10 }) {
            Row({ space: 8 }) {
              Text('本地用户')
                .fontSize(14)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.theme.textPrimary ?? '#000000')
              Blank()
              Text(`${this.users.length} 个`)
                .fontSize(12)
                .fontColor(COLOR_TEXT_SECONDARY)
            }
            .width('100%')

            ForEach(this.users, (user: LocalUserRecord): void => {
              Column({ space: 6 }) {
                Row({ space: 8 }) {
                  Text(user.userName)
                    .fontSize(14)
                    .fontColor(this.theme.textPrimary ?? '#000000')
                    .layoutWeight(1)
                  if (user.isAdmin) {
                    Text('管理员')
                      .fontSize(11)
                      .fontColor(COLOR_SUCCESS)
                  }
                  if (user.isDisabled) {
                    Text('已停用')
                      .fontSize(11)
                      .fontColor(COLOR_WARNING)
                  }
                  if (user.id === this.currentUser.id) {
                    Text('当前')
                      .fontSize(11)
                      .fontColor(COLOR_TEXT_SECONDARY)
                  }
                }
                .width('100%')

                Text(user.lastLoginAt > 0 ? `最近登录 ${AyakaleafAccountPage.formatTime(user.lastLoginAt)}` : '从未登录')
                  .fontSize(11)
                  .fontColor(COLOR_TEXT_SECONDARY)
                  .width('100%')

                // 只有管理员能管理别人；管理自己走「退出登录」而不是删号。
                if (this.currentUser.isAdmin && user.id !== this.currentUser.id) {
                  Row({ space: 12 }) {
                    if (this.pendingDeleteId === user.id) {
                      Text('删除后服务端账号一并清除，不可恢复')
                        .fontSize(11)
                        .fontColor(COLOR_ERROR)
                        .layoutWeight(1)
                      Text('确认删除')
                        .fontSize(12)
                        .fontColor(COLOR_ERROR)
                        .onClick((): void => { void this.deleteUser_(user); })
                      Text('取消')
                        .fontSize(12)
                        .fontColor(COLOR_TEXT_SECONDARY)
                        .onClick((): void => { this.pendingDeleteId = ''; })
                    } else {
                      Text(user.isDisabled ? '启用' : '停用')
                        .fontSize(12)
                        .fontColor(COLOR_TEXT_SECONDARY)
                        .onClick((): void => { this.toggleDisabled_(user); })
                      Text('删除')
                        .fontSize(12)
                        .fontColor(COLOR_ERROR)
                        .onClick((): void => { this.pendingDeleteId = user.id; })
                      Blank()
                    }
                  }
                  .width('100%')
                }
              }
              .alignItems(HorizontalAlign.Start)
              .width('100%')
              .padding({ top: 8, bottom: 8 })
            }, (user: LocalUserRecord): string => user.id)

            if (!this.currentUser.isAdmin) {
              Text('仅管理员可以停用或删除其他本地用户。')
                .fontSize(12)
                .fontColor(COLOR_TEXT_SECONDARY)
                .width('100%')
            }
          }
          .alignItems(HorizontalAlign.Start)
          .width('100%')
          .padding(16)
          .borderRadius(12)
          .backgroundColor(this.theme.bgCard ?? '#F5F5F5')

          Button('退出登录')
            .width('100%')
            .height(44)
            .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
            .fontColor(this.theme.textPrimary ?? '#000000')
            .onClick((): void => { this.onSignOut(); })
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

  /** 时间戳 → `2026-11-12 15:30`。不显示秒：账户页不需要这个精度。 */
  static formatTime(ts: number): string {
    if (ts <= 0) return '—';
    const date: Date = new Date(ts);
    const pad = (n: number): string => (n < 10 ? `0${n}` : `${n}`);
    return `${date.getFullYear()}-${pad(date.getMonth() + 1)}-${pad(date.getDate())} `
      + `${pad(date.getHours())}:${pad(date.getMinutes())}`;
  }
}
