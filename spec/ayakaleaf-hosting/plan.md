# Implementation Plan: AHCL 对齐 PCL——AMCL 转型为纯 Ayakaleaf 鸿蒙客户端

**Input**: Feature specification from `D:\Documents\02_Programming\Overleaf-Projects\Ayaka-Leaf-AHCL\spec\ayakaleaf-hosting\spec.md`（v2）

## Summary

将 AMCL 转型为 **AHCL（AyakaOverleaf）**——PCL（AyakaLauncher）的鸿蒙对位产品。三块工作：

1. **产品转型（US0）**：与 Minecraft 彻底解耦——删除 launch/mods/gamecontrol/account/feature_core/JavaApp 及 Java 代理模块、entry 内 MC native（cpp）与 MC 页面/组件、MC 预构建产物（prebuilt 子模块）与 MC 构建脚本/钩子；`feature_core/download` 下载原语**先迁入 commons、编译通过后才删 feature_core 其余部分**；entry 信息架构重建为「服务台 / 工作台 / 项目与模板 / 设置」；构建体系同步清理（mobilegl 契约检查对所有产品 CompileArkTS 无条件执行，不清理必败）；品牌改「AyakaOverleaf」，bundleName 保留，`update.json` 起独立版本线。
2. **功能对齐（US-A~L）**：补齐 PCL 已有而 v1 未覆盖的 11+1 项特性——文档导入 Pandoc、编译错误汉化、PDF 反向同步（三脚本移植 + 合并注入）、宏包面板（Agent `/tlmgr`）、中文模板库（rawfile + 项目 API）、本地文件夹双向同步（轮询引擎 + 冲突副本）、MCP AI Agent 接入（VM Agent 内 :8090）、服务端账号管理页（Agent `/admin/users`）、主题色四色 + 明暗、stack 三变体、CollabLite v1（主 App 内协作加入模式）、服务状态资源指标（ps 采样随心跳）。
3. **续接收尾**：v1 已完成 T001–T056 全部保留复用；续接 T049（git-bridge jar 入栈）、T058–T061（US11 升级）、T062–T065（US12 构建分发）、T066–T068（US13–15）、T069–T071（Polish）、T072–T074（Verification）及全部真机类任务。

技术路线不变（v1 已定）：服务栈跑在融合开发引擎 openEuler（glibc）内，官方 arm64 Linux 二进制；VM 内 Host Agent（`agent.js`）是唯一编排面；共享文件夹（`Download/AMCL/ayakaleaf-share` ↔ `/mnt/linux_share`）为文件通道、NAT 网络为控制/数据通道。

## Technical Context

**Language/Version**:
- 鸿蒙侧：ArkTS / ArkUI（universal family targetSdkVersion `6.1.0(23)`、compatibleSdkVersion `6.0.0(20)`；desktop family targetSdk `26.0.0`、compatibleSdk `6.0.2(22)`），hvigor 构建，HAP 交付；US0 后 native C++ 归零（entry/cpp 全删，无新增）。
- 引擎 VM 侧：Bash（install.sh）+ Node.js 24（Host Agent 单文件，零 native addon）+ nginx 配置 + MCP HTTP 端点（Node 内置 http）。

**Primary Dependencies**:
- 鸿蒙侧零新增三方库：HTTP 用 `@kit.NetworkKit`；文件/目录选择用 `@kit.CoreFileKit`（DocumentViewPicker 持久授权）；加密用 OHOS Asset Store + PBKDF2；WebView 用 ArkWeb；下载原语迁自 `feature_core/download`（libcurl + 任务层）落 commons。
- VM 侧：Node 24、MongoDB 8.0、Redis 7、nginx、TeX Live（三变体）、Pandoc 3.x（官方 linux-arm64，manifest 锁定）、git-bridge jar + JVM（stack 预置）、perl（tlmgr 前置，dnf 已含）。

**State Management**: 沿用既有模式——ArkUI `@State`/`@Link` + 应用级单例服务类（feature_ayakaleaf 服务层写法）；七态状态机 + 事件回调订阅刷新。主题色经 AppStorage 键驱动全局 token（US-I）。VM 侧 Agent 进程表（内存 + `etc/agent-state.json`）。

**Storage**:
- App 沙箱：`filesDir/ayakaleaf/`（设置、stack 清单缓存、同步绑定索引）；凭据入 OHOS Asset Store。
- 共享文件夹：`Download/AMCL/ayakaleaf-share/{bootstrap,incoming,backups}` + `endpoint.json` 心跳。
- VM 侧：`/opt/ayakaleaf/{runtime,services,data,logs,etc}`。
- 模板资源：HAP rawfile（`rawfile/ayakaleaf/templates/*.zip` + SHA256 清单）。

**Testing**: `devecocli check arkts` 静态检查 + `devecocli build`（hvigor）；entry 页面探针 `MyApplication/scripts/probe-ui.py`；纯逻辑单测用既有 `tests/` 体系（MC 专属测试随 US0 删除，Ayakaleaf 单测保留并增补）；VM 侧 `bash -n` / `node --check`；注入脚本 sha256 与 PCL 源逐字节比对；真机验收为主通道（verification_scope: build-and-device）。

**Target Platform**: 鸿蒙电脑（deviceType `2in1`）承载本地托管全功能；phone/tablet 仅协作加入模式（US-K v1）；前提：融合开发引擎（HarmonyOS 6.0+）、NAT 网络。

**Project Type**: HarmonyOS 应用（模块化工程：entry + commons + update + feature_system + feature_ayakaleaf）+ 引擎 VM 内 Bash/Node/nginx/MCP 组件 + Linux 侧 stack 构建脚本（`tools/ayakaleaf-stack/build-stack.sh`）。

**Performance Goals**: 首次部署 ≤ 30 分钟（在线）/ ≤ 15 分钟（离线导入）；启动到探活 ≤ 3 分钟；探活超时 3s、轮询 2s；心跳 5s、应用轮询 10s、离线判定 30s；本地同步防抖 1.5–3s、远端拉回轮询 30s；UI 不因服务操作阻塞（TaskPool/异步）。

**Constraints**: 许可边界（AMCL GPL-3.0-only 延续；ayakaleaf-pro AGPL-3.0、MongoDB SSPL 二进制走网盘/引擎内下载）；凭据绝不明文落盘；同步冲突绝不静默覆盖；恢复/升级前置服务停止；引擎不可用不崩溃；HAP 不携带 stack 大包；ArkTS 严格模式（无 any/unknown/as 断言）。

**Scale/Scope**: v2 新增/修改约 25–35 个 ArkTS 文件（新页面 6 + 新服务层 5 + 既有扩展 ~10 + entry IA 重建）+ VM 侧 agent.js 扩展（/tlmgr、/admin/users、MCP 端点、ps 采样）+ 3 个注入脚本与 5 套模板 rawfile 移植 + build-stack.sh 变体化；**删除项为工程主体**（MC 模块 6+、entry cpp、MC 页面/组件数百文件、prebuilt 子模块、MC 构建脚本）。

## Project Structure

### Documentation (this feature)

```text
Ayaka-Leaf-AHCL\spec\
├── feature.json                 # {"feature_directory": "spec/ayakaleaf-hosting"}
└── ayakaleaf-hosting\
    ├── spec.md                  # v2（Phase 1 产出，已评审）
    ├── plan.md                  # 本文件（Phase 2 产出，v2 改造版）
    └── tasks.md                 # Phase 3 产出（待重写）
```

### US0 模块处置表（先依赖审计，再按序删除，每步编译验证）

| 处置 | 对象 |
|---|---|
| **删除（模块）** | `launch/`、`mods/`、`gamecontrol/`、`account/`（MC 账户模块；Ayakaleaf 本地用户在 feature_ayakaleaf/localuser）、`feature_core/`（下载原语迁出后）、`JavaApp/`、`JavaAudioServiceAgent/`、`JavaCpuAgent/`、`prebuilt/`（mobilegl/mobileglues/lwjgl3 等子模块与产物）、`docker/`（gl4es 验证脚本） |
| **迁移** | `feature_core/src/main/ets/**/download*` 下载原语（DownloadManager/任务层，被 StackDownload 依赖）→ 迁入 `commons/`（保持 HAR 内包结构）；**迁移完成且 desktop 产品编译通过后才允许删除 feature_core 其余部分** |
| **删除（entry）** | `entry/src/main/cpp/`（jvm/glfw/openal/input 等 MC native）、MC 页面（McGamePage/ModBrowsePage/GameExportPage/RenderPage/VulkanPage/InputProbePage/LayoutEditorPage/LayoutListPage/VersionSettingsPage 等）、MC 组件（Mod*/Layout*/Touch*/Skin*/Version*/Game*/Loader*/InstalledResource* 等 components 内 MC 族）、`module.json5` 内 GameAbility/:game 进程与 MC 权限 |
| **保留改造** | `commons/`（+下载原语；Constants 增补）、`update/`（沿用为 AHCL 应用更新体系，起新版本线）、`feature_system/`（改造为通用设置承载）、`feature_ayakaleaf/`（升为核心业务模块）、`qa/`、`tests/`（删 MC 专属用例，保留 Ayakaleaf/通用用例）、`tools/`（ayakaleaf-stack 强化，删 MC 工具） |
| **重建（entry IA）** | 底部 dock 四页签：「服务台 / 工作台 / 项目与模板 / 设置」；`pages/tabs/` 重建（HomeTab/DownloadTab 的 MC 语义移除）；账号/备份/协作/宏包为二级页面 |
| **构建体系** | `config/products.json` 收敛；`entry/hvigorfile.ts` 与根 `hvigorfile.ts` 移除 MC 钩子（LWJGL 槽位、Java 启动器、**check-mobilegl-build-contract.mjs 对所有产品 CompileArkTS 无条件执行——必须同步删除**）；`scripts/` MC 脚本删除；`.gitmodules` 清理 prebuilt 子模块；deps.lock/DEPENDENCY_INPUTS/gate0 证据按删减后状态重生成 |
| **品牌** | AppScope/entry `string.json` 显示名 → 「AyakaOverleaf」；图标更新；`update.json`/updates feeds 独立版本线；README/docs 重写 |

**删除判定规则**（依赖审计执行依据）：全仓 grep MC 关键词（minecraft/Modrinth/Forge/Fabric/LWJGL/MobileGl/GameAbility/glfw/openal 等）→ 按文件归属模块/页面归类 → 保留白名单（Ayakaleaf 族、更新族、设置族、通用组件：RemoteImage/MarkdownView/MarqueeText/SettingsPrimitives/SemanticColors/UiMotion/SheetPageMotion/ImmersiveTitleScaffold 等）→ 其余删除。spec 历史记录与 git 历史豁免。

### 迁移后源码布局（仓库根 `D:\Documents\02_Programming\Overleaf-Projects\Ayaka-Leaf-AHCL`，应用工程根 `MyApplication\`）

```text
MyApplication\
├── build-profile.json5                          [MOD] 模块注册收敛（删 MC 模块）
├── hvigorfile.ts / deps.lock / DEPENDENCY_INPUTS.json / gate0-evidence.lock   [MOD] 重生成
├── config\products.json                         [MOD] 收敛（desktop/2in1 为主）
├── commons\                                     [MOD] +download/ 下载原语（US0 迁移目标）
├── update\                                      [KEEP] 应用更新（新版本线）
├── feature_system\                              [MOD] 通用设置承载
├── feature_ayakaleaf\                           [KEEP+EXT] ★ 核心业务 HAR（v1 已建）
│   └── src\main\ets\
│       ├── engine\    EngineGuide / ShareChannel / EndpointDiscovery          [KEEP]
│       ├── agent\     AgentClient / AgentModels                              [EXT] +tlmgr/adminUsers/mcp 契约模型
│       ├── service\   AyakaleafService / AyakaleafStatus / StackManifest /
│       │              StackDownload / FeatureEnvironment /
│       │              AyakaleafLanguages / AyakaleafSettings                 [KEEP+EXT]
│       ├── account\   OverleafAccountService                                 [EXT] +项目上传 API（模板建项目）
│       ├── localuser\ LocalUserStore / LocalUser                             [KEEP]
│       ├── crypto\    SecretBox                                             [KEEP]
│       ├── packages\  PackageManager.ets                                    [NEW] US-D 宏包面板服务（tlmgr 任务编排）
│       ├── templates\ TemplateLibrary.ets                                   [NEW] US-E 模板库服务（清单校验 + 一键新建）
│       ├── sync\      FolderSyncEngine.ets / FolderSyncBinding.ets / SyncConflict.ets   [NEW] US-F 双向同步引擎
│       ├── collab\    CollabJoinService.ets                                 [NEW] US-K v1 协作加入
│       └── theme\     ThemeProfile.ets                                      [NEW] US-I 主题档案
├── entry\
│   ├── hvigorfile.ts                            [MOD] 移除 MC 产物钩子
│   └── src\main\
│       ├── module.json5                          [MOD] 删 GameAbility/:game；新页面注册
│       ├── ets\
│       │   ├── pages\
│       │   │   ├── Index.ets                     [MOD] 四页签 dock 重建
│       │   │   ├── tabs\                         [MOD] ServiceTab / WorkbenchTab / ProjectsTab / SettingsTab
│       │   │   ├── ayakaleaf\                    [KEEP+EXT] v1 七页 + 新页：
│       │   │   │   ├── AyakaleafServicePage / GuidePage / WorkbenchPage /
│       │   │   │   │   AccountPage / SettingsPage / BackupPage / GatePage   [KEEP]
│       │   │   │   ├── AyakaleafPackagesPage.ets        [NEW] US-D 宏包面板
│       │   │   │   ├── AyakaleafTemplatesPage.ets       [NEW] US-E 项目与模板
│       │   │   │   ├── AyakaleafFolderSyncPage.ets      [NEW] US-F 同步绑定管理
│       │   │   │   ├── AyakaleafServerUsersPage.ets     [NEW] US-H 服务端账号管理
│       │   │   │   └── AyakaleafCollabJoinPage.ets      [NEW] US-K 协作加入
│       │   │   └── （MC 页面删除；通用页保留：About/Changelog/SoftwareUpdate/SideloadUpdate/Feedback/MessageCenter/DevTools 等，审计定案）
│       │   ├── components\
│       │   │   ├── AyakaleafWeb.ets              [EXT] 合并注入（四脚本）+ Cookie 注入
│       │   │   └── （MC 组件删除；通用组件保留，审计定案）
│       │   └── resources\rawfile\ayakaleaf\
│       │       ├── editor-synctex.js             [KEEP] sha256 28d89be4… 逐字节对齐 PCL
│       │       ├── import-errors-zh.js           [NEW] US-A 移植
│       │       ├── compile-errors-zh.js          [NEW] US-B 移植
│       │       ├── pdf-reverse-sync.js           [NEW] US-C 移植
│       │       ├── symbol-patch.js               [NEW] US14（T067 续接时移植）
│       │       ├── templates\{thesis,journal,exam,contest,answersheet}.zip + templates-manifest.json   [NEW] US-E
│       │       └── vm\
│       │           ├── install.sh                [EXT] pandoc/变体感知
│       │           ├── agent.js                  [EXT] ★ +/tlmgr +/admin/users +MCP:8090 +ps 采样
│       │           ├── nginx-overleaf.conf / ayakaleaf-nginx.sh / settings.template.mjs   [KEEP]
├── tools\ayakaleaf-stack\build-stack.sh          [EXT] ★ --variant full|cn|hs + pandoc + git-bridge jar + JVM
└── docs\
    ├── ayakaleaf-deploy-guide.md                 [NEW] US12 部署指南
    └── synctex-acceptance.md                     [KEEP] 联动精度验收清单（扩至四脚本）
```

**Structure Decision**: 遵循既有架构（HAR feature 模块划分 + entry 壳页面 + commons 基础设施），不引入新分层、不做 MVVM 迁移。US0 为「删减 + 迁移」而非重构：feature_ayakaleaf 服务层无 UI 依赖的既有模式延续，新能力（packages/templates/sync/collab/theme）各落一个子目录的服务类；页面落 entry `pages/ayakaleaf/`；VM 侧组件继续经 HAP rawfile 分发。下载原语迁 commons 后 StackDownload 引用路径修正，契约不变。

## Complexity Tracking

| Violation | Why Needed | Simpler Alternative Rejected Because |
|-----------|------------|-------------------------------------|
| 自研 Host Agent（VM 内 Node 常驻 + HTTP API + MCP 端点） | 引擎不支持 docker/systemctl，无编排能力；MCP 需常驻 HTTP 服务 | docker compose：引擎不支持；ArkTS 造 socket 服务器：不可行且违背端点随栈启停 |
| 共享文件夹通道 + 用户一条命令引导 | 应用沙箱无法执行 `loh`、无法访问引擎文件系统 | 应用直连 VM：无发现机制；SSH 远控：链路更脆弱 |
| VM 内 nginx 聚合层 | Overleaf 前端经 nginx 同源代理 real-time 与多语言端口 | web 直暴端口：破坏 real-time 与语言切换 |
| editor-synctex.js 923 行原样移植 + 三个脚本再移植 | 联动/汉化/反同步必须运行在页面 JS 上下文；参考实现经实测验证 | 语义重写：丢失精准度修复，违背 US7 重中之重 |
| 本地同步采用轮询（无 inotify） | OHOS 无通用文件系统监听 API | 文件监听：平台不提供；仅手动同步：违背「自动双向」需求 |
| 先迁移后删除的 US0 执行序 | StackDownload 依赖 feature_core/download；乱序破坏编译与下载链路 | 一步到位删除：构建必败；保留 feature_core：违背 MC 零残留 |
| stack 三变体分包 | 磁盘紧张设备按需部署；单包 3–4GB 不可减 | 单一完整包：高中场景磁盘浪费 |
| 引擎快照 + tar 导出双轨备份 | 快照无编程接口；tar 可迁移 | 仅任一轨：能力缺失 |

## Research & Decisions

### v1 既有决策（D1–D18，全部保留有效，节选要点）

- **D1 运行底座**：融合开发引擎 openEuler（glibc）+ 官方 arm64 二进制；musl 沙箱路线不采用。
- **D2 Agent 架构**：VM 内单 Node 进程 `agent.js`（零三方依赖），进程守护 + HTTP API（:8317 token 鉴权）+ 心跳 + 备份/升级执行。v2 在其上扩展（D24/D25/US-L），不另起进程。
- **D3 发现与通道**：共享文件夹唯一文件通道；`endpoint.json` 心跳（5s 写 / 10s 轮询 / 30s 离线判定）；控制/数据经 NAT HTTP。
- **D4 制品版本锁定**：全制品 manifest（版本 + SHA256 + 应用版本要求）强制校验。v2 扩展：pandoc、git-bridge jar、JVM 入 manifest（US-A/T049）；manifest 增 `variant` 字段（D27）。
- **D5 Mongo 副本集**：`127.0.0.1:27017` 成员 + 幂等 `rs.initiate`。
- **D6 自启双轨**：rc.local/profile 探测 + `ayakaleaf` 别名命令兜底。
- **D7 ArkWeb Cookie 注入**：`WebCookieManager` 写 `overleaf.sid`；失效自动重登 ≤2 次。
- **D8 注入机制**：`onPageEnd` + `runJavaScript` + 幂等守卫（`window.__ayakaTexSyncSelection` 等）；失败仅日志不阻断。v2 由 D21 扩展为合并注入。
- **D9 SyncTeX 脚本资源化**：原样移植 + 实测数据验收清单。
- **D10 凭据加密**：OHOS Asset Store + PBKDF2 600k。
- **D11 管理员提权**：Agent `POST /admin/grant` 经 mongosh（v2 的 /admin/users 复用此通道）。
- **D12 漂移指纹**：绑定/端口/语言/功能指纹 SHA-256 比对 → 重建受影响进程。
- **D13 备份双轨**：引擎快照指引 + Agent tar 导出。
- **D14 stack 分发**：网盘按版本目录 + 引擎内在线分片下载双渠道；版本对应两端校验。
- **D15 多语言端口**：en 主端口、其余 +1；`OVERLEAF_LANG_DOMAIN_MAPPING` + nginx conf.d。
- **D16 设备类型（v2 闭置更新）**：desktop family deviceTypes 定格 `["2in1"]`——`pc` 经 2026-11-12 真机三层证据链被 HMS SDK `modulecheck` schema 拒绝（allowedValues 无 `pc`）。**不再重验**。
- **D17 Pro 开关**：FeatureEnvironment 键集对齐参考项目；开关 → 指纹 → 重建。Git-Bridge jar+JVM 随 stack 预置（T049 并入 D27 变体体系）。
- **D18 升级数据安全**：清单校验 → 下载 → 停栈 → `runtime/`/`services/` 替换（`.prev` 保留一周期）→ 起栈 → 自检 → 失败回退；`data/` 不动。

### v2 新增决策（D19–D30）

- **D19 MC 解耦执行序（US0）**
  - **Decision**: 固定七步序：① 依赖审计（全仓 grep + 引用图谱，产出删除清单与保留白名单）→ ② `feature_core/download` 迁入 commons + StackDownload 引用修正 + 编译验证 → ③ 删 MC 模块/native/子模块/MC 脚本与 entry MC 页面组件 → ④ entry IA 重建（四页签）+ `module.json5` 清理 → ⑤ hvigorfile/products/deps/.gitmodules 构建体系清理与证据重生成 → ⑥ 品牌与版本线更新 → ⑦ desktop 产品全量 `assembleHap` + 签名 + MC 零残留 grep 收口。
  - **Rationale**: 「先增后删」保证任何中断不破坏现有编译；构建钩子（mobilegl 契约检查）在删除模块后、全量构建前必须清理，否则 CompileArkTS 必败。
  - **Alternatives considered**: 一步全删（构建必败且不可回退定位）；渐进开关（违背「彻底移除」）。

- **D20 下载原语迁移落点**
  - **Decision**: 迁入 `commons/`（保持类名与公开契约不变，仅包路径调整）；StackDownload 等 feature_ayakaleaf 引用同步修正；commons 不新增对 feature 模块的依赖（保持基础设施层纯净）。
  - **Rationale**: commons 是既有基础设施层且被 entry/feature 模块广泛依赖；新建 feature_download HAR 增加模块成本无收益。
  - **Alternatives considered**: 新建 `feature_download` HAR（多一个模块注册与维护面）；迁入 feature_ayakaleaf（基础设施反向依赖业务模块）。

- **D21 四脚本合并注入（US7/US-A/US-B/US-C/US14）**
  - **Decision**: `AyakaleafWeb.ets` 的注入逻辑改造为 **InjectionBundle**：rawfile 读取 editor-synctex/import-errors-zh/compile-errors-zh/pdf-reverse-sync（+ symbol-patch）五脚本，拼接为一次 `runJavaScript` 调用（每脚本自带幂等守卫，注入前逐脚本 `!!window.__守卫` 预检跳过已生效项）；拼接长度超限或注入异常时兜底为逐脚本分次注入；sha256 清单随包校验。
  - **Rationale**: 降低 `runJavaScript` 调用次数与页面加载开销；单脚本失败不影响其余（分次兜底）；合并长度上限与 CSP 行为集中在真机验收（原 T039 扩展）确认。
  - **Alternatives considered**: 每脚本独立注入（5 次 onPageEnd 回调内串行调用，次数多、时序脆弱）；服务端补丁注入（不可行，脚本需客户端 DOM 上下文）。

- **D22 模板库分发与建项目通道（US-E）**
  - **Decision**: 五套模板 zip（thesis/journal/exam/contest/answersheet，源自 PCL `templates/`）+ `templates-manifest.json`（名称/描述/分类/SHA256）随 HAP rawfile 分发；启动时清单校验，失败置灰入口；「一键新建」经 Overleaf 项目上传 API（zip 上传建项目，App 侧 HTTP 直连，复用 OverleafAccountService 请求基建与 sid 会话）；新建即 XeLaTeX 可编译（中文字体随 stack）。
  - **Rationale**: 模板 zip 百 KB 级，rawfile 分发成本可忽略；项目上传 API 是 Overleaf 原生能力，无需 Agent 参与。
  - **Alternatives considered**: 模板入 stack 包（依赖部署完成才能浏览，违背「服务未运行可浏览」）；模板解包为单文件逐个写入（API 面繁琐）。

- **D23 本地文件夹同步引擎（US-F）**
  - **Decision**: `FolderSyncEngine`（feature_ayakaleaf/sync）：绑定经 `DocumentViewPicker` 选目录 + 持久化 URI 权限；**本地→远端**：轮询比对 mtime/size 索引，防抖 1.5–3s，推送经 Overleaf 项目文件 API；**远端→本地**：30s 轮询拉回；**冲突**：同一文件双端修改且内容不同 → 远端版本落盘 + 本地存 `*.conflict-YYYYMMDD-HHMMSS.扩展名` 副本 + 显式提示；排除表（.aux/.log/.synctex.gz/.out/.bbl 等编译产物与临时文件）；服务未启动自动跳过、恢复续传；页面不可见降频；绑定配置与索引持久化于 `filesDir/ayakaleaf/`；权限失效转「异常」态引导重新授权。
  - **Rationale**: OHOS 无通用文件监听 API，轮询是唯一可行面；冲突规则对齐 PCL「绝不静默覆盖」红线；防抖与降频控制能耗（真机评估，开放问题 7）。
  - **Alternatives considered**: 仅单向推送（违背「双向」）；定时全量比对（无防抖，能耗高）。

- **D24 MCP 端点在 VM Agent 内实现（US-G）**
  - **Decision**: `agent.js` 内新增 MCP HTTP 端点（Node 内置 http，默认 :8090，Bearer 令牌 = agentToken 派生，随栈启停）；工具集：`overleaf_context`/`overleaf_list_files`/`overleaf_read_file`/`overleaf_write_file`（与编辑器保存同通道，实时可见）/`overleaf_compile`/`overleaf_upload_file`；设置页提供「复制 DevEco Code / 通用 JSON」配置（endpoint 指向 VM IP:8090）、默认项目选择、令牌重置。
  - **Rationale**: 避免 ArkTS 内造 socket/HTTP 服务器；Agent 已持有全部编排与文件面；令牌派生复用既有鉴权体系；端点随栈启停天然满足「停栈即不可达」。
  - **Alternatives considered**: App 内实现 MCP 服务器（ArkTS 无服务端 socket 能力，且应用退后台即失效）；独立 MCP 进程（多一个守护面）。

- **D25 服务端账号管理通道（US-H）**
  - **Decision**: Agent 扩展 `GET /admin/users`（mongosh 查询全量账号：邮箱/角色/管理员/协作标记/显示名/状态）与 `POST /admin/users`（action: suspend/restore/resetPassword/grantAdmin/revokeAdmin，复用 T043 提权通道）；App 账号中心扩展管理列表页（搜索/操作/权限门控——仅本地 ADMIN 可用）。
  - **Rationale**: 编排面统一收敛 Agent；mongosh 通道 v1 已验证；与本地用户删号联动（T044）互补。
  - **Alternatives considered**: App 直连 Overleaf admin 面板 API（管理面板 API 面不完全、且需额外会话管理）。

- **D26 主题色 token 体系（US-I）**
  - **Decision**: 四款主题色（天空蓝/龙猫蓝/死机蓝/篝火橙 `#E2680C`）+ 明暗模式（跟随系统/手动）；`ThemeProfile`（feature_ayakaleaf/theme）持久化于应用设置，经 AppStorage 键广播全局；页面经 SemanticColors/既有 token 管道消费（MC 移除后即全局生效）；深浅两套下四色对比度校验。
  - **Rationale**: 复用既有 SemanticColors/ThemeSettings 组件族，改造为四色枚举驱动，风险低。
  - **Alternatives considered**: 每页面硬编码色值（不可切换）；仅明暗无四色（违背 PCL 对齐）。

- **D27 stack 变体与制品扩展（US-J/T049/US-A）**
  - **Decision**: `build-stack.sh` 支持 `--variant full|cn|hs`：full = 精选完整宏包集（默认）；cn = 中文排版 + 常用宏包精简集；hs = 高中九科 + 技术选考覆盖；包名 `ayakaleaf-stack-{version}-{variant}.7z`，manifest 增 `variant` 字段；**变体制品差异集中在 TeX Live 集合**，runtime/services 层三变体一致；manifest 同时纳入 pandoc 3.x（US-A）与 git-bridge jar + JVM（T049）；App 安装期选择变体，按所选变体校验/加载对应包（未选变体跳过，幂等）；cn/hs 缺宏包经 US-D 在线补装闭环。
  - **Rationale**: 变体只差 TeX Live，最小化构建与维护成本；PCL 三镜像语义对齐；pandoc 用官方二进制而非 dnf（版本确定性）。
  - **Alternatives considered**: 三套独立 stack（重复 90% 内容）；仅 full 变体（磁盘紧张设备不可用）。

- **D28 协作加入模式与设备门控（US-K v1/US1）**
  - **Decision**: 主 App 内「仅加入协作」精简模式：非托管设备（phone/tablet）或用户选择时，隐藏托管入口，仅保留粘贴邀请码（自动识别整段文本）、可选显示名、加入协作、访问地址列表、打开工作台；US15 主机侧未就绪时入口置灰并说明。设备门控：托管特性仅 `2in1` 可见；协作加入面向全设备形态。v2（独立轻量 HAP + EasyTier OHOS 移植）本期不实施，路线记录于 spec。
  - **Rationale**: 分期控制风险（EasyTier 原生移植是大工程）；复用主 App 工程与 US15 邀请码模型。
  - **Alternatives considered**: 本期直接做独立 HAP（依赖未验证的 EasyTier 移植）；不支持协作加入（非托管设备无价值）。

- **D29 新版本线与品牌更新（US0）**
  - **Decision**: 对外显示名「AyakaOverleaf」；**bundleName 保留**（延续安装与更新通道）；`update.json`/updates feeds 起独立版本线（新版本号序列 + 独立 feed 路径），release note 明示破坏性变更（MC 移除）；AMCL 旧版本线不向新版推送、新版不向旧线回推。
  - **Rationale**: bundleName 变更则存量用户无法平滑升级；显示名变更不影响签名与升级。
  - **Alternatives considered**: 换 bundleName（安装通道断裂，违背 SC 目标）；沿用旧版本线号段（升级语义混乱）。

- **D30 entry 信息架构重建（US0）**
  - **Decision**: Index.ets 重建为底部 dock 四页签：「服务台（状态/启停/引导/运行详情含 US-L 指标）/ 工作台（ArkWeb）/ 项目与模板（US-E 模板库 + 项目列表 + 同步绑定入口）/ 设置（Pro 开关/注册策略/语言/主题/宏包面板入口/账号中心/备份/升级/协作）」；账号/备份/宏包/同步管理为二级页面；`pages/tabs/` 四文件重建（ServiceTab/WorkbenchTab/ProjectsTab/SettingsTab），HomeTab/DownloadTab MC 语义移除；通用页面（About/Changelog/SoftwareUpdate/Feedback/MessageCenter/DevTools 等）按审计保留挂入设置分组。
  - **Rationale**: 对齐 PCL「首页即工作流」形态；v1 七个 Ayakaleaf 页面全部保留复用为子页/二级页。
  - **Alternatives considered**: 保留旧 dock 加 Ayakaleaf 页签（MC 移除后 HomeTab 语义悬空）。

## Data Model

### v1 既有模型（保留）

- **AyakaleafStatus**（七态枚举）：`NOT_DEPLOYED`/`ENGINE_OFFLINE`/`STOPPED`/`STARTING`/`RUNNING`/`STOPPING`/`ERROR`。
- **EndpointDescription**（`endpoint.json`）：`{ ip, agentPort: 8317, tokenFingerprint, stackVersion, state, processes: [{name, status, pid, uptime}], heartbeatTs }`——**v2 扩展**：`stackVariant` 字段；`processes[]` 增 `cpuPct`/`memMb`（US-L，Agent `ps` 采样，失联态应用侧不渲染）。
- **StackManifest**：`{ stackVersion, variant, minAppVersion, artifacts: [{path, sha256, size, chunks}], services: [{name, cmd, env, port, dependsOn}] }`——v2 增 `variant`；artifacts 增 pandoc、git-bridge jar、JVM。
- **服务进程定义**：mongo/redis/agent/nginx/web/real-time/document-updater/clsi/filestore/docstore/chat/notifications/project-history/history-v1/linked-url-proxy/third-party-datastore（+可选 git-bridge）——nginx 聚合 8080 唯一对外入口。
- **FeatureEnvironment**：Pro 键值对 + 指纹（key 排序 SHA-256 前 16 位）。
- **LocalUser** / **OverleafCredential** / 备份归档模型 / 邀请码模型（`A/XXXX-XXXX-XXXX-XXXX` base31 + 校验位）：不变。

### v2 新增模型

- **TemplateBundle**（US-E）：`{ id, name, description, category, zipPath, sha256 }`；清单文件 `rawfile/ayakaleaf/templates/templates-manifest.json`；启动校验失败 → 模板入口置灰。
- **FolderSyncBinding**（US-F）：`{ projectId, projectName, folderUri, displayName, state: ACTIVE|PAUSED|ERROR, lastLocalSyncTs, lastRemoteSyncTs, conflictCount, excludedPatterns }`；索引文件 `{bindingId}` → `filesDir/ayakaleaf/sync/{projectId}.json`（path/mtime/size 快照）。
- **PackageTask**（US-D）：`{ taskId, action: search|install|remove, pkgName, progress, logTail }`——复用 Agent taskId 长任务协议。
- **McpEndpoint**（US-G）：`{ port: 8090, tokenRef（Asset 键）, defaultProjectId, enabled }`；配置 JSON 模板（DevEco Code / 通用两种文案）。
- **ThemeProfile**（US-I）：`{ color: SKY|TOTORO|CRASH|CAMPFIRE, mode: AUTO|LIGHT|DARK }`，持久化于应用设置，AppStorage 广播。
- **StackVariant**（US-J）：`full|cn|hs` 枚举；安装期选择项，与 manifest `variant` 双向校验。
- **ServerAccountView**（US-H）：`{ email, role, isAdmin, collabMark, displayName, status: ACTIVE|SUSPENDED }`——经 Agent `/admin/users` 读写。

### 设置模型扩展（App 侧持久化，`filesDir/ayakaleaf/settings.json` + Asset）

| 分组 | 字段（v2 新增部分） |
|---|---|
| 主题 | `theme.color`（默认 SKY）、`theme.mode`（默认 AUTO） |
| MCP | `mcp.enabled`、`mcp.defaultProjectId`、`mcp.tokenRef`（Asset） |
| 同步 | `sync.bindings[]`（FolderSyncBinding 序列化） |
| 变体 | `stack.variant`（安装期选择，默认 full） |
| 协作 | `collab.joined`、`collab.displayName`、`collab.addresses[]` |

## Contracts & Interfaces

### Agent HTTP API 契约（VM 内 :8317，`Authorization: Bearer <token>`）——v2 扩展后全表

| 方法/路径 | 用途 | 成功判定 |
|---|---|---|
| `GET /status` | 状态/进程表（含 CPU/内存采样）/stack 版本与变体 | 200 + Endpoint 模型 |
| `POST /start` / `POST /stop` | 依赖序启动（幂等）/ 逆序停止 | 200 |
| `GET /logs?name=&tail=` | 服务日志尾部 | 200 文本 |
| `POST /install` | stack 安装/续装（渠道 online/offline + **variant 校验**） | 200 + manifest 校验结果 |
| `POST /upgrade` / `POST /rollback` | 升级（`.prev` 语义）/ 回退 | 200 |
| `POST /backup {scope}` / `POST /restore {archive}` | tar 导出 / 恢复（前置 Stopped） | 200 |
| `POST /admin/grant {email}` | 服务端管理员提权（mongosh） | matchedCount=1 |
| `POST /restart-changed {services[]}` | 漂移重建 | 200 |
| `POST /exec` | 受控命令白名单 | 200 |
| **`POST /tlmgr`** `{action: search\|install\|remove, pkg}` **[NEW US-D]** | tlmgr 受控执行（长任务） | 202 + taskId；`GET /tasks/{id}` 轮询 |
| **`GET /admin/users`** `[NEW US-H]` | 全量服务端账号（mongosh 查询） | 200 + ServerAccountView[] |
| **`POST /admin/users`** `{action: suspend\|restore\|resetPassword\|grantAdmin\|revokeAdmin, email}` **[NEW US-H]** | 账号管理操作（mongosh 更新） | 200；未知 email 404 |

异常体系：HTTP 4xx/5xx + `{code, message}`，message 可直接展示、绝不含凭据。长任务（install/upgrade/backup/tlmgr）统一 taskId 协议：POST 返回 taskId → `GET /tasks/{id}` 轮询（阶段/百分比/日志尾部）。

### MCP 端点契约（VM 内 :8090，`Authorization: Bearer <mcpToken>`，随栈启停）[NEW US-G]

| 方法/路径 | 用途 |
|---|---|
| `POST /`（MCP 协议 initialize/tools/list/tools/call） | MCP JSON-RPC 2.0 over HTTP |
| 工具 `overleaf_context` | 服务状态/默认项目/文件树概览/上手说明 |
| 工具 `overleaf_list_files` / `overleaf_read_file` / `overleaf_write_file` | 文件面（write 与编辑器保存同通道） |
| 工具 `overleaf_compile` / `overleaf_upload_file` | 编译 / 上传 |

鉴权：mcpToken = agentToken 派生（独立派生值，重置 agentToken 或设置页重置均生效）；错误令牌 401；默认仅 VM 网络面可达（US13 局域网开启时默认仍不开放 MCP，见开放问题 8）。

### InjectionBundle 合并注入契约（entry `components/AyakaleafWeb.ets`）[NEW D21]

| 项 | 契约 |
|---|---|
| 资源清单 | `rawfile/ayakaleaf/`：editor-synctex.js（已移植）、import-errors-zh.js、compile-errors-zh.js、pdf-reverse-sync.js、symbol-patch.js（T067） |
| 移植保真 | 四脚本与 PCL 源（`Plain Craft Launcher 2/Resources/ayakaleaf/`）逐字节一致，sha256 落档 docs |
| 注入时机 | `onPageEnd`（幂等守卫预检 → 拼接合并注入 → 守卫校验 → 日志） |
| 兜底 | 拼接超限/异常 → 逐脚本分次注入；单脚本失败仅日志不阻断 |
| 验收 | 真机合并注入长度/CSP 验证（T039 扩展，含五脚本场景） |

### OverleafAccountService 扩展契约（feature_ayakaleaf `account`）[NEW US-E]

v1 既有（GET /login 解析 CSRF、POST /register、POST /login、POST /user/password/update、admin 删号）保留，新增：

| 端点 | 用途 | 成功判定 |
|---|---|---|
| `POST /api/project`（zip 上传建项目） | 模板一键新建 | 200 + projectId |
| 项目文件读写 API（US-F 推送/拉回） | 同步引擎数据面 | 200 |

### FolderSyncEngine 公共 API（feature_ayakaleaf `sync`）[NEW US-F]

| 方法 | 行为契约 |
|---|---|
| `bind(projectId, folderUri)` | 建立绑定 + 初始索引快照 + 首次双向对齐 |
| `unbind(bindingId)` | 解除绑定（本地文件保留） |
| `syncNow(bindingId)` / `pause` / `resume` | 手动立即同步 / 暂停 / 恢复 |
| 事件 | `onPushed`/`onPulled`/`onConflict(本地副本路径)`/`onError(绑定转异常)` |

### 新页面契约（entry `pages/ayakaleaf`）

- **AyakaleafPackagesPage**（US-D）：搜索框 + 结果列表（本地已装/未装标识）+ 安装/卸载长任务进度 + 日志尾部；离线提示。
- **AyakaleafTemplatesPage**（US-E）：五模板卡片（名称/描述/分类）+ 一键新建 + 服务未运行引导；清单校验失败置灰。
- **AyakaleafFolderSyncPage**（US-F）：绑定列表（状态/冲突计数）+ 绑定/解绑 + 立即同步/暂停/恢复 + 冲突提示中心。
- **AyakaleafServerUsersPage**（US-H）：账号列表（搜索/角色/协作标记）+ 停用/恢复/重置密码/授予撤销管理员；非本地 ADMIN 权限门控。
- **AyakaleafCollabJoinPage**（US-K v1）：邀请码粘贴（自动识别）+ 显示名 + 加入 + 访问地址列表 + 打开工作台；US15 未就绪置灰。
- **既有七页扩展**：ServicePage（+US-L 资源指标卡、变体显示）、SettingsPage（+主题色选择器、MCP 配置复制、宏包/同步/协作入口）、AccountPage（+服务端账号管理入口）。

### 构建与产物契约（v2 更新）

- HAP：desktop 产品（`2in1`）`AHCL-desktop-{version}.hap` + `.sha256`；`build-hap.ps1`/`build-delivery.ps1` 适配解耦后产物形态（US12）。
- Stack：`build-stack.sh --variant full|cn|hs` → `ayakaleaf-stack-{version}-{variant}.7z` + `manifest.json`（含 variant/pandoc/git-bridge）+ 分片；网盘目录 `ayakaleaf-stack/{version}/`。
- 版本对应：manifest `minAppVersion` ↔ App `update.json` 新版本线双向校验。
- MC 零残留：构建期 grep 检查（关键词清单见 US0），残留即失败（spec 历史/git 历史豁免）。

## Changelog

- 2026-11-12：v1 初版（AMCL 承载 Ayakaleaf Pro，D1–D18）。
- 2026-12-06：v2 改造重写。依据 spec.md v2（US0 转型 + US-A~L 功能对齐 + 续接收尾，FR-038~054，SC-009~015）与已批准主计划（`.deveco/plans/1796567935153-shiny-wizard.md`）：新增 D19–D30（MC 解耦执行序、下载原语迁移落点、合并注入、模板库、同步引擎、MCP 端点、账号管理通道、主题 token、stack 变体、协作加入、新版本线、entry IA 重建）；D16 闭置更新（deviceTypes 定格 `["2in1"]`，`pc` 已实测被拒）；Agent API 契约扩展（/tlmgr、/admin/users、MCP :8090、ps 采样）；数据模型新增七实体（TemplateBundle/FolderSyncBinding/PackageTask/McpEndpoint/ThemeProfile/StackVariant/ServerAccountView）；US0 模块处置表与迁移后源码布局落定。
