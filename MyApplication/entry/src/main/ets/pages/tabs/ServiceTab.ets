/**
 * ServiceTab.ets — 底部 dock「服务台」页签（T078）。
 *
 * AHCL 首页即服务：本地门禁、引导、状态桌面、启停、运行详情、账户中心、备份、
 * 服务设置全部由 AyakaleafServicePage 的内部 PageMode 状态机承载（v1 原样复用）。
 * 本文件只是页签壳：把主题与安全区事实透传给服务页，不新增第二套状态。
 */
import { ThemeColors } from 'commons';
import { AyakaleafServicePage } from '../ayakaleaf/AyakaleafServicePage';

@Component
export struct ServiceTab {
  @Prop theme: ThemeColors = {} as ThemeColors;
  @Prop topSafeHeight: number = 0;
  @Prop bottomSafeHeight: number = 0;

  build() {
    Column() {
      AyakaleafServicePage({
        theme: this.theme,
        topSafeHeight: this.topSafeHeight,
        bottomSafeHeight: this.bottomSafeHeight,
      })
    }
    .width('100%')
    .height('100%')
  }
}
