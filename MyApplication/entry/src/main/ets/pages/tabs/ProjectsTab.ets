/**
 * ProjectsTab.ets — 底部 dock「项目与模板」页签（T088，替换 T078 占位）。
 *
 * D30 契约：本页签承载 US-E 中文模板库（清单校验、一键新建），
 * 后续 US-F 同步绑定入口也挂在这里。业务全部由 AyakaleafTemplatesPage
 * 承载；本文件只是页签壳：把主题与安全区事实透传给模板页，不新增第二套状态，
 * 与 ServiceTab → AyakaleafServicePage 的分层完全一致。
 */
import { ThemeColors } from 'commons';
import { AyakaleafTemplatesPage } from '../ayakaleaf/AyakaleafTemplatesPage';

@Component
export struct ProjectsTab {
  @Prop theme: ThemeColors = {} as ThemeColors;
  @Prop topSafeHeight: number = 0;
  @Prop bottomSafeHeight: number = 0;

  build() {
    Column() {
      AyakaleafTemplatesPage({
        theme: this.theme,
        topSafeHeight: this.topSafeHeight,
        bottomSafeHeight: this.bottomSafeHeight,
      })
    }
    .width('100%')
    .height('100%')
  }
}
