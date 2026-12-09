<div align="center">
  <img src="./assets/ahcl-icon-216.png" width="112" height="112" alt="AHCL 图标">
  <h1>AHCL · AyakaOverleaf</h1>
  <p>在 HarmonyOS 设备上使用你的 Ayakaleaf（Overleaf 兼容）LaTeX 服务</p>
  <p><strong>简体中文</strong> · <a href="README.en.md" lang="en">English</a></p>
  <p><a href="https://github.com/LZZLHY/amcl/releases">GitHub 发行版</a> · <a href="CONTRIBUTING.md">贡献指南</a> · <a href="https://github.com/LZZLHY/amcl/issues">Issues</a></p>
</div>

AHCL（AyakaOverleaf）是连接自托管 Overleaf 兼容（Ayakaleaf）LaTeX 服务的第三方开源鸿蒙客户端，界面与工作流对齐 Plain Craft Launcher 2。2.0.0 起应用从 Minecraft 启动器（AMCL）整体转型：Minecraft 启动能力移除，首页重构为「服务台 / 工作台 / 项目与模板 / 设置」四页签。文档编译发生在你所连接的 Ayakaleaf 服务端，应用负责连接、编辑、模板、项目与同步管理。

## 设备前提

- **完整托管功能**需要 HarmonyOS 2in1 / 桌面形态设备（如 MateBook）：应用引导在本机安装 Ayakaleaf 服务栈（Agent），提供部署引导、服务台、启停与备份。服务栈运行在「**融合开发引擎**」（应用市场安装）提供的 openEuler 环境中，安装与使用步骤见[部署指南](docs/ayakaleaf-deploy-guide.md)。
- **协作加入模式**面向全部设备形态（手机 / 平板 / 电脑）：无需本地托管，粘贴主机邀请码即可接入他人协作并使用工作台（跨网络场景经 EasyTier 组网，见部署指南「远程协作」一节）。
- 应用更新自 2.0.0 起独立成线（[ahcl/](ahcl/)）：AHCL 客户端只读新线更新源；AMCL 1.x 旧版本线保持冻结，两条线互不推送。

## 服务栈与三变体

文档编译依赖 Ayakaleaf 服务栈（Overleaf 兼容服务 + TeX Live 发行版），**不内嵌于应用包（HAP）**：stack 以独立分发包形式经任意 HTTP(S) 静态托管分发，支持应用内在线下载与离线导入双渠道（分片 SHA256 校验 + 断点续传）。同一 stackVersion 提供三变体——`full`（精选完整宏包集，默认）/ `cn`（中文排版精简集）/ `hs`（高中九科覆盖），差异仅在 TeX Live 宏包集合；安装期按清单 `variant` 字段与所选变体双向校验，错配即中止。发布物约定与部署操作详见[部署与发布指南](docs/ayakaleaf-deploy-guide.md)。

## 从源码构建

公开应用工程位于 [`MyApplication/`](MyApplication/)，在 DevEco Studio 中导入该目录即可。常规构建走 `MyApplication/build-hap.ps1`（Product / HapKind / BuildMode 参数化），或使用 DevEco / Hvigor 入口；需要自行安装 HarmonyOS 工具链与签名配置。每次发布的源码快照与来源提交可在 [SOURCE_SNAPSHOT.json](MyApplication/SOURCE_SNAPSHOT.json) 核对。

界面使用 ArkTS / ArkUI。更新 feed 与版本记录位于仓库根（AMCL 旧线：`update.json`、`changelog.json`、`updates/`）与 [`ahcl/`](ahcl/)（AHCL 新线）。

## 许可说明

AHCL 自有代码采用 GPL-3.0-only，第三方组件保留各自的许可与版权。**服务栈组件的分发边界**：HAP 内不内嵌任何服务栈二进制——ayakaleaf-pro（AGPL-3.0）、MongoDB（SSPL）、TeX Live（LPPL/GPL）以及 nginx、Node.js、EasyTier 等均通过 stack 分发包（由发布者自行构建与托管）或部署时自官方源下载获取；上述组件的分发合规由构建、托管 stack 包的发布者自行负责。本项目与 Overleaf（Digital Science）及各 Ayakaleaf 服务运营方无关联或背书；Overleaf 名称与商标归其权利人所有。[许可证](LICENSE) · [第三方声明](MyApplication/NOTICE) · [贡献指南](CONTRIBUTING.md)

## 文档

- [部署与发布指南](docs/ayakaleaf-deploy-guide.md)——发布物与网盘目录约定、三线版本对应、部署操作（共享文件夹 / 一条命令部署 / 三变体 / 远程协作）与排障 FAQ；
- [编辑器联动（SyncTeX）精度验收清单](docs/synctex-acceptance.md)——注入脚本移植保真记录与全场景验收项；
- [US0 解耦审计](docs/us0-decouple-audit.md)——AMCL → AHCL 转型的零残留审计记录。

本 README 由 AI 编写。
