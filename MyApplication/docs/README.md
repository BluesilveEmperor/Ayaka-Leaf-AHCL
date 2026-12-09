# 公开文档索引

**简体中文** · [English](../../docs/en/README.md)

构建应用源码时，从[项目首页](../README.md)开始，并使用下列工程事实文件。

| 文档 / 文件 | 用途 |
|---|---|
| [../README.md](../README.md) | 项目定位、模块结构与构建入口 |
| [../../docs/en/README.md](../../docs/en/README.md) | 公开文档索引（英文） |
| [../../docs/synctex-acceptance.md](../../docs/synctex-acceptance.md) | editor-synctex.js 逐字节移植的验收口径 |
| [../../docs/maintainers/](../../docs/maintainers/) | 维护者流程：来源同步、更新源与贡献边界 |
| [../config/products.json](../config/products.json) | 产品定义（default/desktop/store/sideload） |
| [../SOURCE_SNAPSHOT.json](../SOURCE_SNAPSHOT.json) | 同步来源、工作区状态和文件身份 |
| [../DEPENDENCY_INPUTS.json](../DEPENDENCY_INPUTS.json) | 依赖输入闭包与派生报告一致性清单 |
| [../deps.lock](../deps.lock) | 第三方依赖精确锁（当前为空锁） |
| [../gate0-evidence.lock](../gate0-evidence.lock) | native 构建选项真机证据授权（当前为空清单） |
| [../LICENSE](../LICENSE)、[../NOTICE](../NOTICE) | AHCL 自有源码许可和第三方边界 |
| [../third-party-notices/README.md](../third-party-notices/README.md) | 第三方许可正文附件说明（当前无附件） |

AHCL 为纯 ArkTS 应用：历史 MC 构建体系的文档（工具链基线、native 复现审计、
架构说明、第三方重建范围等）已随 US0 转型移除，不再列入本索引。
产品定义以 [../config/products.json](../config/products.json) 为准；
具体编译行为以 Hvigor 与构建脚本为准。

本目录不包含原始设备日志；其他内部诊断、历史施工记录和发布签名流程未复制。
公开构建应从上表中的入口开始，不依赖未迁移的内部资料。
