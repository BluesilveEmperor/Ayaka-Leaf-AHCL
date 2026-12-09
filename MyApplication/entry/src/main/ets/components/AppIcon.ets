/**
 * 全应用纯图标组件，只负责目录资源、主题颜色和字重。
 * 带点击区的圆形操作统一使用AppRoundIconButton；原生标题项由
 * ImmersiveTitleScaffold消费相同图标目录，避免再维护Row按钮实现。
 * iconSize与系统CustomComponent.size名称分开，根Row满足声明式容器要求。
 */

import { AppIconName, lookupIcon } from 'commons'

/**
 * 基础图标。**只画图标**，不带容器、不带点击。需要点击 / 容器请用
 * AppRoundIconButton。
 */
@Component
export struct AppIcon {
  /** 语义图标名，对应 IconCatalog 中的 entry */
  @Prop name: AppIconName = AppIconName.Help
  /** 字号 vp，默认 16 —— 注意不能叫 size（与 CustomComponent.size 冲突） */
  @Prop iconSize: number = 16
  /** 单色：直接传 ResourceColor */
  @Prop color: ResourceColor = '#1A1A1A'
  /** 字重 */
  @Prop weight: FontWeight = FontWeight.Medium

  build() {
    Row() {
      SymbolGlyph(lookupIcon(this.name).resource)
        .fontSize(this.iconSize)
        .fontColor([this.color])
        .fontWeight(this.weight)
        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
    }
    .justifyContent(FlexAlign.Center)
    .alignItems(VerticalAlign.Center)
  }
}

