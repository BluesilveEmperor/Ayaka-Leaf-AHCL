/**
 * AyakaleafGatePage.ets — 本地账号门禁（US6）。
 *
 * 为什么 Ayakaleaf 页签要先过一道本地登录：工作台是**同一个 Overleaf 实例**给这台
 * 机器上所有人用的。没有本地身份，就无法回答「这个项目是谁的」「谁能删谁的号」，
 * 也无法把服务端账号和某个具体的人绑定起来。这道门同时替代了「记住 Overleaf 密码」
 * 的义务——密码由应用生成并存进密钥库，用户只需要记住本地账号。
 *
 * 状态只有两种形态，由 hasUsers 决定：
 *   - 没有任何本地用户 → 显示注册表单（注册即登录，首个用户自动是管理员）；
 *   - 已有本地用户 → 显示登录表单。
 * 不做「切换注册/登录」的 tab：第一次打开的人不需要看到登录框，第二次打开的人
 * 也不需要看到注册框，同时给两个入口只会让人犹豫。
 *
 * 本页持有 LocalUserStore 并自己完成注册/登录的异步调用——错误文案与 loading 状态
 * 都只在本页流转，父级只关心 onAuthenticated() 这一个结果。
 */
import { ThemeColors, COLOR_ERROR, COLOR_TEXT_SECONDARY, COLOR_SUCCESS } from 'commons';
import { LocalUserError, LocalUserRecord, LocalUserStore } from 'feature_ayakaleaf';

@Component
export struct AyakaleafGatePage {
  @Prop theme: ThemeColors = {} as ThemeColors;
  @Prop topSafeHeight: number = 0;
  @Prop bottomSafeHeight: number = 0;

  /** 由父级注入的账号存储（与账户中心共用同一个实例，避免两份缓存不一致）。 */
  store: LocalUserStore | null = null;

  /** 登录/注册成功。父级据此切到服务台。 */
  onAuthenticated: (user: LocalUserRecord) => void = (): void => {};

  @State private userName: string = '';
  @State private password: string = '';
  @State private passwordRepeat: string = '';
  @State private busy: boolean = false;
  @State private errorText: string = '';

  private hasUsers(): boolean {
    return this.store !== null && this.store.hasUsers();
  }

  private canSubmit(): boolean {
    if (this.busy) return false;
    if (this.userName.trim().length === 0 || this.password.length === 0) return false;
    if (!this.hasUsers() && this.password !== this.passwordRepeat) return false;
    return true;
  }

  private async submit_(): Promise<void> {
    if (this.store === null || !this.canSubmit()) return;
    this.busy = true;
    this.errorText = '';
    try {
      let user: LocalUserRecord;
      if (this.hasUsers()) {
        user = await this.store.login(this.userName.trim(), this.password);
      } else {
        user = await this.store.register(this.userName.trim(), this.password, '');
      }
      // 密码不留在内存里：表单值会被 @State 持有，直到页面销毁。
      this.password = '';
      this.passwordRepeat = '';
      this.busy = false;
      this.onAuthenticated(user);
    } catch (e) {
      const err = e as LocalUserError;
      // 存储类失败也要原样展示：用户需要知道「账号可能没保存」，而不是只看到输入错误。
      this.errorText = err.message;
      this.busy = false;
    }
  }

  build() {
    Column() {
      Scroll() {
        Column({ space: 18 }) {
          // ---- 品牌区 ----
          Column({ space: 6 }) {
            Text('Ayakaleaf')
              .fontSize(26)
              .fontWeight(FontWeight.Bold)
              .fontColor(this.theme.textPrimary ?? '#000000')
            Text(this.hasUsers() ? '登录本地账号以打开工作台' : '第一次使用，先创建一个本地账号')
              .fontSize(13)
              .fontColor(COLOR_TEXT_SECONDARY)
          }
          .alignItems(HorizontalAlign.Start)
          .width('100%')
          .padding({ top: 24 })

          // ---- 表单 ----
          Column({ space: 12 }) {
            Column({ space: 4 }) {
              Text('用户名')
                .fontSize(12)
                .fontColor(COLOR_TEXT_SECONDARY)
              TextInput({ placeholder: '3~16 位字母、数字或下划线', text: this.userName })
                .height(44)
                .enabled(!this.busy)
                .onChange((value: string): void => {
                  this.userName = value;
                  this.errorText = '';
                })
            }
            .alignItems(HorizontalAlign.Start)
            .width('100%')

            Column({ space: 4 }) {
              Text('密码')
                .fontSize(12)
                .fontColor(COLOR_TEXT_SECONDARY)
              TextInput({ placeholder: '至少 8 位', text: this.password })
                .type(InputType.Password)
                .height(44)
                .enabled(!this.busy)
                .onChange((value: string): void => {
                  this.password = value;
                  this.errorText = '';
                })
            }
            .alignItems(HorizontalAlign.Start)
            .width('100%')

            if (!this.hasUsers()) {
              Column({ space: 4 }) {
                Text('确认密码')
                  .fontSize(12)
                  .fontColor(COLOR_TEXT_SECONDARY)
                TextInput({ placeholder: '再输一次', text: this.passwordRepeat })
                  .type(InputType.Password)
                  .height(44)
                  .enabled(!this.busy)
                  .onChange((value: string): void => {
                    this.passwordRepeat = value;
                    this.errorText = '';
                  })
              }
              .alignItems(HorizontalAlign.Start)
              .width('100%')
            }
          }
          .width('100%')

          if (this.errorText.length > 0) {
            Text(this.errorText)
              .fontSize(13)
              .fontColor(COLOR_ERROR)
              .width('100%')
          }

          Button(this.busy ? '请稍候…' : (this.hasUsers() ? '登录' : '创建账号并进入'))
            .width('100%')
            .height(46)
            .enabled(this.canSubmit())
            .onClick((): void => { void this.submit_(); })

          // ---- 说明：为什么需要这一步 ----
          Column({ space: 6 }) {
            Text(this.hasUsers()
              ? '账号只保存在本机。忘记密码无法找回，只能删除本地账号数据后重新开始——服务端已有项目不会因此丢失。'
              : '第一个创建的账号自动成为管理员，可以向其他本地用户授权、删除服务端账号。密码经 PBKDF2 派生后存储，不会明文保存。')
              .fontSize(12)
              .fontColor(COLOR_TEXT_SECONDARY)
              .width('100%')
            if (!this.hasUsers()) {
              Text('创建账号后，应用会自动为你在服务端开一个 Ayakaleaf 账号，你不需要另外注册。')
                .fontSize(12)
                .fontColor(COLOR_SUCCESS)
                .width('100%')
            }
          }
          .alignItems(HorizontalAlign.Start)
          .width('100%')
          .padding(14)
          .borderRadius(10)
          .backgroundColor(this.theme.bgCard ?? '#F5F5F5')
        }
        .width('100%')
        // 底部 112vp：给悬浮页签栏留出净空，滚到底时末尾卡片不被页签栏盖住。
        .padding({ left: 20, right: 20, bottom: 112 })
        .constraintSize({ maxWidth: 520 })
      }
      .layoutWeight(1)
      .width('100%')
      .align(Alignment.Top)
      .scrollBar(BarState.Off)
    }
    .width('100%')
    .height('100%')
    .padding({ top: this.topSafeHeight, bottom: this.bottomSafeHeight })
    .backgroundColor(this.theme.bgPrimary ?? '#F1F3F5')
  }
}
