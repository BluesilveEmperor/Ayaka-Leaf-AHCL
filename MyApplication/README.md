# AHCL MyApplication 公开代码快照

本目录是 AHCL（AyakaOverleaf）的 HarmonyOS 应用工程：连接自托管 Overleaf 兼容（Ayakaleaf）LaTeX 服务的第三方开源客户端。公开仓库根目录同时承载应用更新 feed（AMCL 旧线与 `ahcl/` 新线）；在 DevEco Studio 中导入工程时，请选择本目录。

## 工程内容

| 路径 | 内容 |
|---|---|
| [entry/](entry/) | ArkTS/ArkUI 应用：四页签首页（服务台/工作台/项目与模板/设置）、二级页面与 HAP 资源 |
| [commons/](commons/) | 公共能力 HAR：下载、日志、主题、设备画像、常量与纯工具 |
| [feature_ayakaleaf/](feature_ayakaleaf/) | Ayakaleaf 业务 HAR：引擎通道、服务栈清单、同步与模板等模块 |
| [feature_system/](feature_system/) | 系统能力 HAR：偏好持久化、存储探测、触感反馈等 |
| [update/](update/) | 应用更新 HAR：独立版本线（ahcl/）清单解析、变更日志与侧载更新策略 |
| [config/products.json](config/products.json) | 产品族（universal/desktop）与产品定义 |
| [deps.lock](deps.lock)、[DEPENDENCY_INPUTS.json](DEPENDENCY_INPUTS.json)、[SOURCE_SNAPSHOT.json](SOURCE_SNAPSHOT.json) | 解耦后重生成的依赖身份、构建输入报告与源码快照清单 |
| [oh-package-lock.json5](oh-package-lock.json5) 等五件 | 根与各模块的 ohpm 解析锁定（可复现安装） |
| [build-hap.ps1](build-hap.ps1)、[scripts/](scripts/) | 精简后的构建入口与保留脚本集 |
| [entry/src/main/resources/rawfile/ayakaleaf/vm/](entry/src/main/resources/rawfile/ayakaleaf/vm/) | VM 侧组件唯一源（install.sh / agent.js） |

2.0.0 转型说明：Minecraft 启动相关模块（JavaApp、prebuilt、MC native 与构建钩子等）已整体移除，源码布局与构建体系按解耦后状态重建；解耦审计见仓库根 [docs/us0-decouple-audit.md](../docs/us0-decouple-audit.md)。

## 构建范围

公开快照保留应用源码、必要脚本与运行时资源，不携带作者的证书、私钥、密码、IDE/Agent 配置、设备原始日志与本地构建缓存。构建 HAP 需要自行安装 HarmonyOS 工具链；安装签名包还需要开发者自己的签名配置。`build-hap.ps1` 是常规工程构建入口，按 Product / HapKind / BuildMode 参数化。

## 阅读与许可

- [架构概览](docs/architecture.md)（转型修订进行中）：源码职责与模块链路。
- [LICENSE](LICENSE) 与 [NOTICE](NOTICE)：AHCL 自有代码的 GPL-3.0-only 条款和第三方边界。

第三方文件保留各自许可和版权归属；目录所在位置、文件扩展名或随 HAP 打包都不会改变它们的第三方属性。
