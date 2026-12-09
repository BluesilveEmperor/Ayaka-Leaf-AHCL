# Tasks: AHCL 对齐 PCL——AMCL 转型为纯 Ayakaleaf 鸿蒙客户端（v2）

**Input**: Design documents from `D:\Documents\02_Programming\Overleaf-Projects\Ayaka-Leaf-AHCL\spec\ayakaleaf-hosting\`（spec.md v2 + plan.md v2，均已评审批准）
**Prerequisites**: spec.md v2（已批准）、plan.md v2（已批准）
**Verification Scope**: build-and-emulator（`<!-- verification_scope: build-and-emulator -->`——构建 + 部署本机 2in1 模拟器（`hsl_2in1` / `MateBook Pro`，HarmonyOS 6.1.0(23)）+ 应用侧逐故事验收；**依赖融合开发引擎的服务栈链路标记 pending-真机**，真机可用后按清单补验收）

## Format

`[ID] [P?] [Story] Description`——`[P]` 为可并行任务（不同文件、无未完成依赖）；`[USx]` 仅出现在用户故事阶段任务上，映射 `spec.md` v2 的用户故事（US0、US1–US15、US-A~L）。v1 已完成任务保留原 ID 与结论摘要（见「v1 完成基线」），未完成任务保留原 ID 续接，新增任务自 T075 起。

## Path Conventions

- 仓库根为 `D:\Documents\02_Programming\Overleaf-Projects\Ayaka-Leaf-AHCL`，应用工程根为 `MyApplication\`；下列任务中的文件路径均为仓库相对路径（VM 侧组件另注明）。
- ArkTS 服务层：`MyApplication/feature_ayakaleaf/src/main/ets/...`；页面：`MyApplication/entry/src/main/ets/pages/ayakaleaf/...`；嵌入资源：`MyApplication/entry/src/main/resources/rawfile/ayakaleaf/...`（VM 侧组件唯一源为其下 `vm/`）。
- stack 构建脚本：`tools/ayakaleaf-stack/build-stack.sh`。
- 验证工具链：`devecocli check arkts`（改动的 .ets 全量）、`devecocli build`（构建）、`MyApplication/scripts/probe-ui.py`（entry 页面探针编译）、`bash -n` / `node --check`（VM 侧脚本）。
- **建议改造在独立 git 分支执行**（如 `transform/pcl-parity`），US0 每子步骤独立 commit，便于回退。

---

## v1 完成基线（T001–T056，已完成，保留记录）

以下任务已在 v1 实施完成（详细实施注释见 git 历史中 v1 tasks.md），本期**不重做**，仅作为基线引用：

- [X] T001–T004（Setup）：spec 目录建立；deviceTypes 结论落档（见下「关键结论 1」）；.gitignore 增补；Constants.ets ayakaleaf 常量组
- [X] T005–T012（Foundational）：feature_ayakaleaf HAR 骨架、ShareChannel、EndpointDiscovery、SecretBox、AgentClient/AgentModels、AyakaleafSettings、AyakaleafStatus 七态、VM 组件 rawfile（install.sh/agent.js 骨架/nginx 配置）
- [X] T013–T014（US1）：deviceTypes 构建验证；Ayakaleaf 入口挂载为底部 dock 末页签 + 设备门控（`isAyakaleafSupported()` 判 `2in1`，非 2in1 不渲染 TabContent）
- [X] T017–T021（US2）：EngineGuide 四步引导、AyakaleafGuidePage、deployBootstrap（逐字节 SHA256 校验 + 写入顺序语义 + 令牌稳定性）、install.sh（node 三级回退/stack 统一 incoming/自启双轨）、agent.js 心跳与 endpoint.json（ip 60s 缓存）
- [X] T023–T027（US3）：StackManifest（结构校验与摘要校验分离/分片排序/路径安全）、StackDownload（下载归应用、解压归 Agent/incoming/manifest.json 最后落盘）、Agent POST /install、build-stack.sh 初版（完整性检查/7z t 自检/data 拒入包）、磁盘预检双端
- [X] T028–T031（US4）：Agent 依赖序编排（dependsOn 拓扑序/端口就绪等待/副本集幂等初始化）、进程守护（退避重启/连续失败超限/按服务分日志）、应用侧 start/stop/probe（不信任 /start 的 200、探活判据「任意 HTTP 响应」）、AyakaleafServicePage 完整服务台（七态卡/进程列表/日志查看）
- [X] T033–T034（US5）：AyakaleafWeb 工作台组件（Cookie 注入不写 Domain/会话失效判定/重登 ≤2/本地地址门控）、WorkbenchPage 装配（绝不渲染空白 WebView）
- [X] T036–T038（US7）：editor-synctex.js 原样移植（见「关键结论 3」）、注入机制（onPageEnd 唯一注入点/只读一次缓存/注入后回读校验）、联动精度验收清单 `docs/synctex-acceptance.md`（10 必过 + 3 回归）
- [X] T040–T044（US6）：LocalUserStore（PBKDF2 600k OHOS 原生/fixedTimeEquals/首用户 ADMIN normalize/最后管理员保护/错误合并）、OverleafAccountService（八类错误体系/双 CSRF 入口/ensureSession 自愈/sid 不入 Asset）、凭据生成（`{用户名}.{目录标识}@ayaka.local` + 24 位去混淆密码）、Agent /admin/grant（mongosh 提权/matchedCount 判定/非阻塞触发）、AccountPage + GatePage + 探针编译脚本化（见「关键结论 4」）
- [X] T046–T048（US8）：FeatureEnvironment（键集对齐/凭据不全一个不注入/顺序无关指纹/profileFingerprint 含语言端口）、SettingsPage（编辑→保存并应用/表驱动开关/机密脱敏/域名校验）、漂移重建（机密走 HTTP 非机密走文件/指纹 App 算 Agent 比/只重启 web+nginx）
- [X] T051–T053（US9）：AyakaleafLanguages（18 语言表/zh→zh-CN 兼容/en 强制首位）、ayakaleaf-nginx.sh（见「关键结论 5」）、设置页语言多选 + preferredLanguage + siteUrlForLanguage
- [X] T055–T056（US10）：Agent /backup /restore（SCOPE_DIRS 显式映射/零归档即失败/归档成员白名单校验——7 组用例 + 真实恶意 tar 包验证）、BackupPage（范围胶囊/waitTask 轮询/就地确认/快照指引）

### 关键已验证结论（不得推翻重验）

1. **deviceTypes 定格 `["2in1"]`**（T002，2026-11-12 三层证据链）：`pc` 被 HMS SDK `modulecheck` schema 拒绝（allowedValues 仅 `default/phone/tablet/tv/wearable/car/2in1`；生效 schema 为 `sdk/default/hms/toolchains/modulecheck/module.json`）；鸿蒙电脑 MateBook Pro 在 SDK 语义归 `2in1`。入口门控按 `2in1` 判定即可，**不需要也不可能有 pc 特例分支**。
2. **构建体系 MC 深耦合**（T016 实测）：`check-mobilegl-build-contract.mjs --prepare` 对 default/sideload/store/desktop **四产品无条件**执行（要求 mobilegl 子模块 pin `13c1e4e0` + dist 产物匹配）；其后还有 `prepareLwjglModernSlot`（要求 JDK 18+，本机用 JDK 21）等 MC 钩子。**US0 不同步清理这些钩子则任何产品 CompileArkTS 必败**——这是 T079 的直接依据。
3. **editor-synctex.js 移植保真**（T036）：923 行 / 34012 字节 / sha256 `28d89be42267ad75506f8d7d6555536f05435c2c2ebfaf2470779184261327a2`，与参考项目逐字节一致；IIFE 内幂等守卫（注入合法）。
4. **entry 页面探针编译法**（T033/T044）：entry 整体构建被 MC 产物钩子阻塞时的验证通道，已脚本化为 `MyApplication/scripts/probe-ui.py`（复制页面进 feature_ayakaleaf/_probe、改 import、跑 CompileArkTS、报 barrel 缺符号）。US0 完成后 entry 可正常构建，探针法降级为备用。
5. **多语言必须端口 + `$http_host`**（T052）：Overleaf 按 `host:port` 匹配语言（Translations.mjs availableHosts），nginx 必须用 `$http_host`（带端口）而非 `$host`；`Accept-Encoding ""` 清空是 sub_filter 生效前提。
6. **下载归应用、解压归 Agent**（T024/T025）：应用侧下载到 `incoming/` 并最后落 `manifest.json`，VM 侧在线/离线读同一份清单，渠道在应用侧收敛。
7. **ArkTS 严格模式已踩坑集**（T041/T047）：catch 的 e 需 `as` 具体错误类型再 throw；对象字面量需显式 interface；组件状态字段不得命名 `enabled`（与基类属性冲突）；`zh` 需兼容归一为 `zh-CN`。
8. **settings.json 终于有唯一写入方**（T048）：`pushSettings()` 写 `bootstrap/settings.json`（端口/语言/品牌/注册策略），机密 env 走 `POST /feature-env` 进 VM（0600）。

---

## Phase A: US0 产品转型与 MC 解耦 (Priority: P1，最先实施) 🎯

**Goal**: MC 零残留 + 四页签 IA + 新品牌版本线 + desktop 产品全量构建通过
**Independent Test**: desktop 产品 `assembleHap` + 签名通过；全仓 grep MC 关键词零残留（spec/git 历史豁免）；stack 下载链路（迁移后下载原语）不回归；模拟器四页签无 MC 入口

### Implementation for User Story 0

- [X] T075 [US0] 依赖审计：全仓 grep MC 关键词（minecraft/Modrinth/Forge/Fabric/LWJGL/MobileGl/GameAbility/glfw/openal/launch/mods/gamecontrol 等族），产出「删除清单 + 保留白名单 + 引用图谱」（含 entry MC 页面/组件归类、commons/update/feature_system 对 MC 符号的引用点、tests 用例归属），审计报告落档 → `docs/us0-decouple-audit.md`
- [X] T076 [US0] 下载原语迁移：`feature_core/src/main/ets/**/download*`（DownloadManager/任务层，StackDownload 依赖）迁入 `commons/`（保持类名与公开契约，仅包路径调整），feature_ayakaleaf/entry 引用路径修正，`devecocli check arkts` + 模块编译通过——**本步完成且编译通过后才允许 T077 删除 feature_core** → `MyApplication/commons/src/main/ets/` 与 `MyApplication/feature_ayakaleaf/src/main/ets/service/StackDownload.ets`
- [X] T077 [US0] 删除 MC 模块与产物（按 T075 清单）：`launch/`、`mods/`、`gamecontrol/`、`account/`、`feature_core/`（其余部分）、`JavaApp/`、`JavaAudioServiceAgent/`、`JavaCpuAgent/`、`prebuilt/`、`docker/`、`entry/src/main/cpp/`、entry MC 页面与组件、`module.json5` 内 GameAbility/:game 进程与 MC 权限、MC 专属 tests → 按审计清单删除
- [X] T078 [US0] entry 信息架构重建：Index.ets 底部 dock 四页签「服务台 / 工作台 / 项目与模板 / 设置」；`pages/tabs/` 重建（ServiceTab/WorkbenchTab/ProjectsTab/SettingsTab，HomeTab/DownloadTab MC 语义移除）；通用页（About/Changelog/SoftwareUpdate/SideloadUpdate/Feedback/MessageCenter/DevTools 等，按审计白名单）挂入设置分组；AyakaleafGatePage 门禁挂入口收敛 → `MyApplication/entry/src/main/ets/pages/Index.ets` 与 `pages/tabs/`
- [X] T079 [US0] 构建体系清理：根/entry `hvigorfile.ts` 移除 MC 产物钩子（LWJGL 槽位、Java 启动器构建、**`check-mobilegl-build-contract.mjs` 及 mobilegl-pin 检查——关键结论 2**）；`scripts/` MC 脚本删除；`.gitmodules` 清理 prebuilt 子模块；`config/products.json` 收敛；`deps.lock`/`DEPENDENCY_INPUTS.json`/`gate0-evidence.lock` 按删减后状态重生成；`build-profile.json5`（根/entry）模块注册收敛 → `MyApplication/` 构建配置与 `scripts/`
- [X] T080 [US0] 品牌与版本线更新：显示名「AyakaOverleaf」（AppScope/entry `string.json`）、应用图标更新、`update.json`/updates feeds 起独立版本线（新版本号序列 + 独立 feed 路径 + release note 明示破坏性变更）、根 README 重写（Ayakaleaf 定位/设备前提/许可说明） → `MyApplication/AppScope/`、`MyApplication/entry/src/main/resources/base/media/` 与 `README.md`
- [X] T081 [US0] 构建收口：desktop 产品全量 `assembleHap` + 签名通过；全仓 MC 关键词零残留 grep（清单同 T075；`spec/` 历史与 `.git` 豁免；残留即修或清单化豁免）；HAP 体积对比 AMCL 基线（应显著缩小） → `MyApplication/` 构建产物
- [X] T082 [US0] 模拟器安装冒烟：`devecocli run` 部署 2in1 模拟器，验证四页签渲染、无任何 MC 入口、服务台/设置可达、引擎未装时引导态正常（优雅降级） → 模拟器（hsl_2in1 或 MateBook Pro）

**Checkpoint**: US0 完成——纯 Ayakaleaf 客户端成形，构建链路无 MC 依赖

---

## Phase B: 注入类功能 US-A/US-B/US-C (Priority: P1~P2)

**Goal**: PCL 三脚本移植 + InjectionBundle 合并注入；stack 包内置 Pandoc（US-A 制品部分随 Phase G）
**Independent Test**: 编译错误中文解释且点错跳行不变；PDF 单击反向跳源码；导入失败中文原因；未命中保留官方日志；注入幂等

### Implementation for User Story A/B/C

- [X] T083 [P] [US-A] [US-B] [US-C] 三脚本原样移植：`import-errors-zh.js`、`compile-errors-zh.js`、`pdf-reverse-sync.js` 从 PCL `Plain Craft Launcher 2/Resources/ayakaleaf/` 逐字节移植，sha256 与源一致并落档 docs → `MyApplication/entry/src/main/resources/rawfile/ayakaleaf/{import-errors-zh.js,compile-errors-zh.js,pdf-reverse-sync.js}`
- [X] T084 [US-B] [US-C] InjectionBundle 合并注入机制：`AyakaleafWeb.ets` 注入逻辑改造为脚本清单驱动（editor-synctex 既有 + 三新脚本 + symbol-patch 预留槽位）——onPageEnd 逐脚本幂等守卫预检 → 拼接合并一次 `runJavaScript` → 注入后守卫回读校验；拼接超限/异常兜底为逐脚本分次注入；失败仅日志不阻断 → `MyApplication/entry/src/main/ets/components/AyakaleafWeb.ets`
- [X] T085 [P] [US-B] [US-C] [US-A] 验收清单扩展：`docs/synctex-acceptance.md` 增补反向同步（PDF 单击跳行/跨文件回退）、编译错误汉化、导入失败汉化场景 → `docs/synctex-acceptance.md`

**Checkpoint**: US-A/B/C 应用侧完成（stack 制品 Pandoc 归 Phase G T104）

---

## Phase C: US-E 中文模板库 (Priority: P1)

**Goal**: 五套模板 rawfile + 一键新建（Overleaf 项目上传 API）+ XeLaTeX 可编译
**Independent Test**: 五套模板各新建项目 XeLaTeX 编译出 PDF；模板资源 SHA256 与清单一致；服务未运行可浏览、新建给引导

### Implementation for User Story E

- [X] T086 [P] [US-E] 模板资源移植：五套模板 zip（thesis/journal/exam/contest/answersheet）+ `templates-manifest.json`（名称/描述/分类/SHA256）从 PCL `templates/` 移植 → `MyApplication/entry/src/main/resources/rawfile/ayakaleaf/templates/`
- [X] T087 [US-E] TemplateLibrary 服务：启动清单校验（失败置灰入口）、模板元数据读取、一键新建编排（经 Overleaf 项目上传 API zip 建项目）；`OverleafAccountService` 扩展项目上传端点 → `MyApplication/feature_ayakaleaf/src/main/ets/templates/TemplateLibrary.ets` 与 `account/OverleafAccountService.ets`
- [X] T088 [US-E] AyakaleafTemplatesPage：「项目与模板」页签内容——模板卡片（名称/描述/分类）、一键新建、服务未运行引导、清单校验失败置灰 → `MyApplication/entry/src/main/ets/pages/ayakaleaf/AyakaleafTemplatesPage.ets`

**Checkpoint**: US-E 完成——模板库开箱即用

---

## Phase D: US-I 主题色 + US-L 资源指标 (Priority: P2)

**Goal**: 四色主题 + 明暗模式全局生效；服务台运行详情展示进程 CPU/内存
**Independent Test**: 四色切换即时生效且重启保持；深浅色下四色可读；运行中显示指标、失联态不渲染数字

### Implementation for User Story I/L

- [X] T089 [P] [US-I] ThemeProfile：四色枚举（天空蓝/龙猫蓝/死机蓝/篝火橙 `#E2680C`）+ 明暗模式（AUTO/LIGHT/DARK），持久化于应用设置，AppStorage 键广播 → `MyApplication/feature_ayakaleaf/src/main/ets/theme/ThemeProfile.ets`
- [X] T090 [US-I] 主题全局接入：SemanticColors/主题 token 管道改造为四色枚举驱动，设置页主题选择器（四色 + 明暗），全部页面消费 → `MyApplication/entry/src/main/ets/components/SemanticColors.ets` 与 `pages/ayakaleaf/AyakaleafSettingsPage.ets`
- [X] T091 [US-L] 资源指标：Agent `ps` 采样各进程 CPU/内存随心跳上报（endpoint.json `processes[]` 增 `cpuPct`/`memMb` + `stackVariant` 字段）；ServicePage 运行详情卡展示整栈内存合计，失联/停止态不渲染指标数字 → `MyApplication/entry/src/main/resources/rawfile/ayakaleaf/vm/agent.js` 与 `pages/ayakaleaf/AyakaleafServicePage.ets`

**Checkpoint**: US-I/US-L 完成

---

## Phase E: Agent API 扩展——US-D 宏包 / US-H 账号管理 / US-G MCP (Priority: P2)

**Goal**: /tlmgr 长任务、/admin/users 管理通道、MCP :8090 六工具
**Independent Test**: 宏包搜索/安装/卸载闭环（离线明确提示）；账号列表/停用/恢复/重置/授权生效；MCP context→list→read→write→compile 闭环、错误令牌 401

### Implementation for User Story D/H/G

- [X] T092 [US-D] Agent `POST /tlmgr` 实装：action search/install/remove 受控执行（perl/tlmgr 白名单、参数校验、taskId 长任务 + 日志尾部回报、离线/断网明确报错不产生半安装）→ `MyApplication/entry/src/main/resources/rawfile/ayakaleaf/vm/agent.js`
- [X] T093 [US-D] PackageManager 服务：搜索/安装/卸载编排（taskId 轮询、进度、日志尾部）、离线检测与提示 → `MyApplication/feature_ayakaleaf/src/main/ets/packages/PackageManager.ets`
- [X] T094 [US-D] AyakaleafPackagesPage：搜索框 + 结果列表（本地已装/未装标识）+ 安装/卸载长任务进度 + 日志尾部 + 离线提示；挂入「设置」二级入口 → `MyApplication/entry/src/main/ets/pages/ayakaleaf/AyakaleafPackagesPage.ets`
- [X] T095 [US-H] Agent `GET/POST /admin/users` 实装：mongosh 全量账号查询（邮箱/角色/管理员/协作标记/显示名/状态）+ suspend/restore/resetPassword/grantAdmin/revokeAdmin 操作（复用提权通道；未知 email 404）→ `MyApplication/entry/src/main/resources/rawfile/ayakaleaf/vm/agent.js`
- [X] T096 [US-H] ServerAccountView 模型与 AgentClient 扩展（列表查询与管理操作契约、错误分类）→ `MyApplication/feature_ayakaleaf/src/main/ets/agent/AgentModels.ets` 与 `AgentClient.ets`
- [X] T097 [US-H] AyakaleafServerUsersPage：账号列表（搜索/角色/协作标记/显示名）、停用/恢复/重置密码/授予撤销管理员操作（就地确认）、非本地 ADMIN 权限门控；AccountPage 增加入口 → `MyApplication/entry/src/main/ets/pages/ayakaleaf/AyakaleafServerUsersPage.ets`
- [X] T098 [US-G] Agent MCP 端点实装：Node 内置 http，:8090，JSON-RPC 2.0（initialize/tools/list/tools/call），Bearer = agentToken 派生，六工具（overleaf_context/list_files/read_file/write_file/compile/upload_file），随栈启停，错误令牌 401 → `MyApplication/entry/src/main/resources/rawfile/ayakaleaf/vm/agent.js`
- [X] T099 [US-G] 设置页 MCP 配置：endpoint 指向 VM IP:8090 的「复制 DevEco Code / 通用 JSON」配置文案、默认项目选择、令牌重置入口 → `MyApplication/entry/src/main/ets/pages/ayakaleaf/AyakaleafSettingsPage.ets`
- [ ] T100 [US-G] MCP 闭环验收：AI 客户端配置粘贴后 context→list→read→write→compile 闭环 + 错误令牌 401 + 停栈端点不可达 → 引擎（**pending-真机**；Agent 侧 `node --check` + 本地 Node 模拟请求先行验证）

**Checkpoint**: US-D/H/G 完成——Agent 编排面与 AI 工作流就绪

---

## Phase F: US-F 本地文件夹双向同步 (Priority: P2)

**Goal**: 项目 ↔ 设备文件夹双向同步（轮询防抖 + 冲突副本 + 排除表 + 降频）
**Independent Test**: 本地新建/修改推送工作台；工作台修改拉回本地；双端同改双方版本保留（冲突副本 + 提示）；.aux 等排除；服务停止跳过、恢复续传

### Implementation for User Story F

- [X] T101 [US-F] FolderSyncBinding 模型与绑定：DocumentViewPicker 选目录 + 持久化 URI 权限 + 绑定配置/索引持久化（`filesDir/ayakaleaf/sync/`）+ 权限失效转异常态 → `MyApplication/feature_ayakaleaf/src/main/ets/sync/FolderSyncBinding.ets`
- [X] T102 [US-F] FolderSyncEngine：本地轮询比对 mtime/size 索引（防抖 1.5–3s）推送 + 远端 30s 轮询拉回（Overleaf 项目文件 API）+ 冲突规则（远端落盘 + `*.conflict-YYYYMMDD-HHMMSS.扩展名` 本地副本 + 显式提示，绝不静默覆盖）+ 排除表（.aux/.log/.synctex.gz 等编译产物）+ 服务未启动跳过续传 + 页面不可见降频 → `MyApplication/feature_ayakaleaf/src/main/ets/sync/FolderSyncEngine.ets`
- [X] T103 [US-F] AyakaleafFolderSyncPage：绑定列表（状态/冲突计数）、绑定/解绑、立即同步/暂停/恢复、冲突提示中心；「项目与模板」页签增绑定入口 → `MyApplication/entry/src/main/ets/pages/ayakaleaf/AyakaleafFolderSyncPage.ets`
- [ ] T104 [US-F] 同步真机验收：冲突双方保留率、轮询能耗评估、DocumentViewPicker 持久授权有效期（重启/更新后）→ **pending-真机**

**Checkpoint**: US-F 完成——本地编辑 + Overleaf 编译混合工作流可用

---

## Phase G: US-J stack 变体与制品扩展（合并原 T049）(Priority: P2)

**Goal**: build-stack.sh 三变体 + pandoc + git-bridge jar/JVM 入 manifest；安装期变体选择
**Independent Test**: 三变体各产出可安装包且 manifest `variant` 正确；错配被拦截；cn 缺宏包经宏包面板补装闭环

### Implementation for User Story J

- [X] T105 [US-J] build-stack.sh 变体化与制品扩展（**合并原 T049**）：`--variant full|cn|hs`（变体差异集中 TeX Live 集合：full 精选完整/ cn 中文常用/ hs 高中九科）；manifest 增 `variant` 字段与包名后缀；制品纳入 Pandoc 3.x 官方 linux-arm64（US-A）与 git-bridge jar + JVM（原 T049）；`data/` 拒入包检查保持 → `tools/ayakaleaf-stack/build-stack.sh`
- [X] T106 [US-J] App 安装期变体选择与校验：设置 `stack.variant`（默认 full）、StackManifest 变体字段解析、安装按所选变体校验/加载（未选变体包跳过、幂等）、变体与清单错配拦截提示 → `MyApplication/feature_ayakaleaf/src/main/ets/service/StackManifest.ets` 与 `AyakaleafService.ets`
- [X] T107 [US-J] 三变体构建验证：full/cn/hs 各产出 manifest `variant` 正确、错配拦截用例（清单 variant 与所选不符 → 安装中止） → `tools/ayakaleaf-stack/` 构建产物

**Checkpoint**: US-J 完成（原 T049 随此完成）

---

## Phase H: 续接 US11 服务栈升级 (Priority: P2)（v1 未实施，原样续接）

**Goal**: 版本检查 → 校验升级（data 不动）→ `.prev` 回退
**Independent Test**: 新版本 stack 升级后项目数据完好；升级失败可回退

- [X] T058 [US11] 升级清单获取与版本比较（清单服务/网盘 URL、changelog 展示、minAppVersion 联动校验——US0 后为 AHCL 新版本线）→ `MyApplication/feature_ayakaleaf/src/main/ets/service/AyakaleafService.ets`
- [X] T059 [US11] Agent `POST /upgrade /rollback` 实装（下载校验→停栈→runtime/services 替换保留 `.prev`→起栈→兼容自检→失败自动回退；`data/` 全程不动）→ `MyApplication/entry/src/main/resources/rawfile/ayakaleaf/vm/agent.js`
- [X] T060 [US11] 实现 `AyakaleafUpgradePage`（版本/changelog/体积展示、升级进度、回退操作）→ `MyApplication/entry/src/main/ets/pages/ayakaleaf/AyakaleafUpgradePage.ets`
- [ ] T061 [US11] 真机验证：构造新版本 stack 升级→数据完好；模拟失败→回退可用 → **pending-真机**

---

## Phase I: 续接 US12 构建与分发流水线 (Priority: P2)（v1 未实施，随 US0 适配解耦后产物）

**Goal**: HAP + stack 双产物构建、版本对应、网盘目录约定
**Independent Test**: 本机构建产出 HAP 与 stack 包及校验文件；模拟器安装冒烟通过

- [X] T062 [US12] HAP 构建链路核对（desktop 产品 `2in1`、解耦后产物 `AHCL-desktop-{version}.hap` + `.sha256` 伴生；`build-hap.ps1`/`build-delivery.ps1` 适配新产物形态——**与 T016 合并执行**）→ `MyApplication/build-hap.ps1` 与 `build-delivery.ps1`
- [X] T063 [US12] [P] stack 构建与分片定稿（build-stack.sh 全链路在 Linux/引擎验证：制品收集、7z 分片、manifest 生成；含三变体）→ `tools/ayakaleaf-stack/build-stack.sh`
- [X] T064 [US12] 网盘发布目录约定与文档（`ayakaleaf-stack/{version}/{variant}/` 结构、版本对应说明）→ `docs/ayakaleaf-deploy-guide.md`
- [X] T065 [US12] 部署指南成文（引擎安装/共享文件夹/一条命令/双渠道 stack/三变体选择/排障 FAQ[DNS/属主/自启/IP 变化]）→ `docs/ayakaleaf-deploy-guide.md`

---

## Phase J: 续接 US13/US14/US15 + US-K v1 协作加入 (Priority: P3)

**Goal**: 局域网访问 / 符号面板补丁 / 远程协作 + 协作加入精简模式
**Independent Test**: 局域网开关联动；符号面板 10 分类；邀请码组网；非托管设备进入协作加入模式

- [X] T066 [US13] 局域网访问开关（nginx 绑定 0.0.0.0 + 访问控制 + 站点地址联动 + 漂移纳入；**MCP 端点默认不对局域网开放**——开放问题 8 于此定案）→ `MyApplication/entry/src/main/resources/rawfile/ayakaleaf/vm/nginx-overleaf.conf`、`vm/agent.js` 与设置页
- [X] T067 [US14] [P] 符号面板补丁移植（symbol-patch.js 原样移植 + 纳入 InjectionBundle 清丁、Agent 启动注入失败重试 2 次后仅告警不阻断）→ `MyApplication/entry/src/main/resources/rawfile/ayakaleaf/symbol-patch.js` 与 `vm/agent.js`
- [X] T068 [US15] 远程协作（VM 内 EasyTier arm64 二进制托管 + InviteCode base31 校验位 + CollabPage 主机/访客 UI）→ `MyApplication/feature_ayakaleaf/src/main/ets/collab/` 与页面
- [X] T108 [US-K] CollabJoinService（整段文本邀请码自动识别、可选显示名、加入协作、访问地址列表）→ `MyApplication/feature_ayakaleaf/src/main/ets/collab/CollabJoinService.ets`
- [X] T109 [US-K] AyakaleafCollabJoinPage 与设备门控：非托管设备（phone/tablet）默认进入协作加入模式（托管入口不可见）；2in1 可选切换；US15 主机侧未就绪时入口置灰并说明 → `MyApplication/entry/src/main/ets/pages/ayakaleaf/AyakaleafCollabJoinPage.ets` 与 `pages/Index.ets` 门控

---

## Phase K: 真机类任务收口（全部 **pending-真机**，真机可用后按清单执行）

> 以下任务依赖融合开发引擎 + 鸿蒙电脑真机；v2 期间保持 pending，不阻塞其余任务交付。模拟器可验证的应用侧降级态已并入 T082/T111。

- [ ] T015 [US1] ~~MC 回归冒烟~~ → **改写**：解耦后 desktop 产品全功能冒烟（Ayakaleaf 全链路：四页签 IA/门禁/服务台/工作台/设置/模板/宏包/同步/主题）→ 真机
- [X] T016 [US1] 构建合规验证：`build-hap.ps1` 全链路通过，产物命名与签名正确（**与 T062 合并执行**）→ `MyApplication/build-hap.ps1`
- [ ] T022 [US2] 真机端到端验证：鸿蒙电脑装引擎 → 按引导完成部署 → 应用显示「已部署」；重复 install.sh 幂等 → 真机
- [ ] T032 [US4] 真机验证：启动→Running→工作台可达→停止→数据完好→重启引擎后按 ≤2 步恢复（含自启探测结论落档）→ 真机
- [ ] T035 [US5] 真机 MVP 验证：部署→启动→免登录→新建项目→编译出 PDF，端到端演示 → 真机
- [ ] T039 [US7] 真机精度验收：按 `docs/synctex-acceptance.md` 全场景执行（**扩展**：含 InjectionBundle 五脚本合并注入长度/CSP 验证——开放问题 6）→ 真机
- [ ] T045 [US6] 真机验证：注册两个本地用户（独立账号、仅首个管理员）→ 重置密码 → 删号清理 → 真机
- [ ] T050 [US8] 真机验证：开启 Git-Bridge 重启后工作台 git 可用；注册策略切换生效 → 真机
- [ ] T054 [US9] 真机验证：默认配置主端口/+1 双语言互切 → 真机
- [ ] T057 [US10] 真机验证：备份→清空→恢复→回归；运行中恢复被拒 → 真机

---

## Phase L: Polish（横切收尾）

- [X] T069 [P] 核心纯逻辑单测（FeatureEnvironment 指纹、InviteCode 校验、语言映射/端口分配、EndpointDescription/manifest 解析、StackManifest SHA256 编排与变体校验、AgentClient 契约 mock、FolderSyncEngine 冲突规则、TemplateLibrary 清单校验）→ `MyApplication/tests/ayakaleaf-core/`
- [X] T070 [P] 文档更新（根 README 与 docs/：AHCL 定位、设备前提 2in1、融合引擎要求、许可合规说明[GPL/AGPL/SSPL 与二进制下载分发边界]、三变体分发说明、验收清单入口）→ `README.md` 与 `docs/`
- [X] T071 常量与残留核对（Constants.ets ayakaleaf 组唯一来源、rawfile 引导件与注入脚本校验文件齐全、设置 schema 版本化）→ `MyApplication/commons/` 与 rawfile 目录

---

## Phase M: Verification

<!-- verification_scope: build-and-emulator -->

**Purpose**: 构建修复循环 + 2in1 模拟器部署与应用侧逐故事验收（本期主通道）；服务栈全链路真机验收保持 pending-真机

- [X] T072 执行 desktop 产品全量构建（`devecocli build` / hvigor `assembleHap` + 签名）并修复全部错误（迭代直至成功）→ `MyApplication/`
- [X] T110 MC 零残留最终收口：全仓 grep 关键词清单（同 T075）零残留复核 + HAP/stack 产物体积对比归档 → 构建产物与 `docs/us0-decouple-audit.md`
- [X] T111 模拟器逐故事应用侧验收（`devecocli run` 部署 2in1 模拟器）：US0 四页签无 MC 入口；US1 门控与协作加入模式形态（模拟器 2in1 显示托管全功能）；US-E 模板浏览/清单校验/服务未运行引导；US-I 四色 + 明暗切换持久化；US-D/F/G/H 页面渲染与离线/降级态；US-K 入口置灰态；引擎未装时全部页面优雅降级不崩溃 → 模拟器（2026-12-09 spec-verify 日志级降级验收：verify_ui 通道故障，渲染/无崩溃/冷重启持久化加载/优雅降级经日志确认；主题切换等交互级断言由 T073 真机补充）
- [ ] T073 真机全链路冒烟：全新鸿蒙电脑 → 引导部署 → stack 安装（含变体选择）→ 启停 → 工作台免登录 → 编译 → 联动精度抽查（按 `docs/synctex-acceptance.md` 含合并注入）→ 备份恢复 → 升级回退 → 宏包补装 → MCP 闭环 → 同步冲突 → **pending-真机**
- [ ] T074 分发冒烟：stack 网盘/离线导入双渠道安装结果一致；manifest 错配版本与变体错配被拦截 → **pending-真机** + 构建产物
- [X] T112 用户实测 8 项缺陷修复与复验（hsl_2in1 重建部署逐项复验）：F1 关于页联系与开源仅留 GitHub 新仓库行（删邮箱/QQ，AMCL→AHCL 文案）；F2 深色模式 dock 不跟随应用主题（Index.applyTheme 增 applyAppColorMode_，显式浅色/深色锁定 ApplicationContext.setColorMode、跟随系统恢复 COLOR_MODE_NOT_SET，HDS 材质随应用级 colorMode）；F3 写入引导文件报错不可复现（AtomicWriteError 增可选底层 cause 透传 + not-committed 自动整段重试一次）；F4 赞助/反馈页改「页面建设中，敬请期待」占位；F5 设置页材质档位补传 status/hasPresets（能力不足时显示「当前设备未提供手动材质档位」提示）；F6 仓库地址全量 LZZLHY/amcl → BluesilveEmperor/Ayaka-Leaf-AHCL（Constants/update 模块/NetworkDiagnostics/rawfile/ahcl JSON/store-policies/NOTICE/oh-package author，源码零残留）；F7 分支合并见 Git 历史（transform/pcl-parity → main）；F8 AyakaleafSettingsPage 字号整体放大 56 处（11→13/12→14/13→15/14→16 对齐 SettingsPrimitives 标准）→ 2026-12-09 hsl_2in1 逐项复验 PASS（F1/F2/F4/F5/F8 截图级、F3 日志级、F6 代码级）
- [X] T113 品牌全量 AyakaOverleaf：界面/文案/标题栏全量替换为「AyakaOverleaf」（AHCL 缩写保留），随初始提交 9ddc59c 入库 → 代码级 + hsl_2in1 截图级复验 PASS
- [X] T114 三页签桌面化改造（服务台/项目与模板/设置；工作台与 dock 不动）：TemplatesPage ForEach 全宽卡片 → GridRow 瓦片网格（columns {sm:4,md:8,lg:12}、gutter 12、断点阈值 320/600/840vp 与 DeviceProfile 对齐、span 4 → SM 单列/MD 双列/LG 三列，卡片 constraintSize minHeight 210 + Blank 钉底按钮等高）；SettingsTab LG 双栏（@StorageProp screenWidthVp @Watch 派生 isWide_，宽时 Row 左外观+关于/右通用+开发者+提示，窄时原序零回归）；ServicePage DESK 宽窄双分支 + 9 个 @Builder（宽时左 5 状态+主操作+详情/右 7 入口瓦片 GridRow ComponentSize ['120vp','240vp','480vp']+分享+公告+提示，窄分支与 T113 完全一致）；GuidePage 引导页桌面化（@Prop wide 双分支：宽时左 7 说明+步骤阅读链/右 5 命令块+主按钮(限宽 300vp)+备选路径，构建块 @Builder 化宽窄共用，窄分支与 T113 完全一致）；GUIDE 与 DESK 宽分支内容整体 constraintSize maxWidth 900vp 居中（全屏 1642vp 下不再横向铺满，消除「平板拉伸」观感）；关键坑位：GridRow breakpoints.value 数组长度决定启用断点数（须给满 3 阈值 lg 档才生效）、Scroll 链内禁用 height('100%')+Blank（循环测量致卡片拉伸满屏，改 constraintSize minHeight 有界钉底）→ 2026-12-09 hsl_2in1 复验：LG(1642vp) 模板三列/设置双栏/引导页双栏限宽居中 PASS（dumpLayout + 截图识别：内容居中两侧留白、文本行 466vp、按钮 300vp 无扁宽观感）、MD(1100vp) 双列 PASS、服务台模拟器仅引导态（DESK 双栏 pending-真机，随 T073/Phase K）；T114 补充（真机反馈二轮）：悬浮 dock 遮挡根治——dock 占底部 ~77vp（barBottomMargin 24 + 栏体 ~50），服务台 8 个二级页（设置/备份/远程协作/仅加入协作/升级/账户/软件包/服务端用户）内容列统一限宽 900vp 居中 + 底部 padding 24→112vp 防遮挡，主窗口三页签可滚动内容同步补 112vp 净空（SettingsTab bs+32→bs+112、TemplatesPage bs+24→bs+112、ServicePage DESK 宽/窄、GuidePage 宽/窄、GatePage、FolderSyncPage 24→112），Workbench 为 Web 全幅不适用 → 代码级 + hsl_2in1 部署冒烟 PASS，视觉复验随 T073 真机；T114 补充（真机反馈三轮）：返回组件位置统一——服务台 9 个二级页标题行返回/取消从右侧移到标题左侧（账户/备份/远程协作/文件夹同步/部署引导/宏包面板/服务端账号/升级/服务设置，服务设置保留「取消」丢弃编辑语义），对齐通用子页头（ImmersiveTitleScaffold HDS backIcon 在左）、加入协作页与工作台 Web 顶条的既有左侧惯例 → 代码级 + hsl_2in1 部署冒烟 PASS，视觉复验随 T073 真机；T114 补充（包名与签名）：bundleName com.amcl.launcher → com.overleaf.ahcl.huawei.com 全量重命名（app.json5/AYAKALEAF_EXTERNAL_APP_FOLDER 机器契约/AppArtifactReceiptResolver 收据审计/更新 feeds（update.json + updates 全线）/UI 文案（EngineGuide/AyakaleafGuidePage）/探测代码注释/install.sh/privacy.txt/部署文档，changelog.json 历史条目按约定保留不改写）；签名链打通——AGC debug profile（DEVDebug.p7b，绑定 2 真机 UDID）+ 本机密钥库 ahcl.p12（alias ahcl）+ 证书链（叶子从 profile development-certificate 提取，中间/根 CA Huawei CBG DevRel G2/Root G2 复用 .ohos 自动签名材料），hvigor signingConfigs 拒绝明文密码（要求 ≥32 字符 IDE 加密格式）→ 改走 hap-sign-tool localSign：构建 unsigned HAP → 手动签名 → verify-app 链与摘要校验 PASS（密码仅命令行传入不落盘，build-profile.json5 保持 gitignored）；真机迁移事项：旧包 com.amcl.launcher 需卸载并存清理、共享目录 Download/com.amcl.launcher → Download/com.overleaf.ahcl.huawei.com 重命名保留数据（引擎内共享设置需重指）、应用沙箱内偏好不迁移需重设；模拟器 UDID 未列入 profile（签名包装不进模拟器，需 AGC 补设备重下发后替换 DEVDebug.p7b） → 代码级 + 签名校验 PASS，真机安装复验随 T073

---

## 📊 Dependency Graph

```mermaid
graph TD
    T075[T075 依赖审计] --> T076[T076 下载原语迁移]
    T076 --> T077[T077 MC 模块删除]
    T077 --> T078[T078 entry IA 重建]
    T077 --> T079[T079 构建体系清理]
    T078 --> T080[T080 品牌版本线]
    T079 --> T080
    T080 --> T081[T081 构建收口+零残留]
    T081 --> T082[T082 模拟器冒烟]
    T082 --> T083[T083 三脚本移植]
    T082 --> T086[T086 模板资源移植]
    T082 --> T089[T089 ThemeProfile]
    T082 --> T091[T091 资源指标]
    T083 --> T084[T084 InjectionBundle]
    T084 --> T085[T085 验收清单扩展]
    T086 --> T087[T087 TemplateLibrary 服务]
    T087 --> T088[T088 TemplatesPage]
    T089 --> T090[T090 主题全局接入]
    T091 --> T092[T092 Agent /tlmgr]
    T091 --> T095[T095 Agent /admin/users]
    T091 --> T098[T098 Agent MCP 端点]
    T092 --> T093[T093 PackageManager]
    T093 --> T094[T094 PackagesPage]
    T095 --> T096[T096 模型与客户端扩展]
    T096 --> T097[T097 ServerUsersPage]
    T098 --> T099[T099 设置页 MCP 配置]
    T099 --> T100[T100 MCP 闭环 pending-真机]
    T088 --> T101[T101 FolderSyncBinding]
    T101 --> T102[T102 FolderSyncEngine]
    T102 --> T103[T103 FolderSyncPage]
    T103 --> T104[T104 同步真机验收]
    T094 --> T105[T105 build-stack 变体化+T049]
    T105 --> T106[T106 安装期变体选择]
    T106 --> T107[T107 三变体构建验证]
    T107 --> T058[T058 升级清单]
    T058 --> T059[T059 Agent upgrade/rollback]
    T059 --> T060[T060 UpgradePage]
    T060 --> T061[T061 升级真机验收]
    T081 --> T062[T062 HAP 链路核对+T016]
    T105 --> T063[T063 stack 构建定稿]
    T062 --> T064[T064 网盘目录约定]
    T064 --> T065[T065 部署指南]
    T091 --> T066[T066 局域网访问]
    T084 --> T067[T067 符号面板补丁]
    T066 --> T068[T068 远程协作]
    T068 --> T108[T108 CollabJoinService]
    T108 --> T109[T109 CollabJoinPage+门控]
    T109 --> T069[T069 单测]
    T109 --> T070[T070 文档]
    T069 --> T071[T071 常量核对]
    T071 --> T072[T072 全量构建修复]
    T072 --> T110[T110 零残留最终收口]
    T110 --> T111[T111 模拟器逐故事验收]
    T111 --> T073[T073 真机全链路 pending-真机]
    T111 --> T074[T074 分发冒烟 pending-真机]
```

## ⚡ Parallel Execution Guide

| Phase | Tasks | Required Files | Execution Notes |
|---|---|---|---|
| B/C/D 并行 | T083 ∥ T086 ∥ T089 | rawfile 三脚本 / rawfile templates / feature_ayakaleaf theme | US0 完成后三个资源/模型任务不同文件可并行 |
| E 内部 | T092 ∥ T095 ∥ T098 | vm/agent.js（同文件但不同函数段，串行更稳） | agent.js 三处扩展建议串行提交、并行设计 |
| F ∥ E | T101–T103 ∥ T092–T099 | sync/ 与 agent/ 不同目录 | 同步引擎与 Agent API 扩展无交叉 |
| G ∥ H | T105–T107 ∥ T058–T060 | build-stack.sh 与 App 服务层 | stack 脚本在 Linux 侧验证，与 App 升级页并行 |
| J 内部 | T066 → T068 → T108 串行；T067 独立 | nginx/agent.js 与 rawfile | T067 只依赖 T084 注入清单 |
| Polish | T069 ∥ T070 | tests/ 与 docs/ | 测试与文档并行 |

## Summary Report

- **总任务数**：本期待执行 51（新增 T075–T111 共 37 + 续接 T058–T061/T062–T065/T066–T068/T069–T071/T072–T074 共 18，其中 T049 并入 T105、T016 并入 T062、T015 改写语义、原 T106–T108 槽位由 US-K 占用）；v1 已完成 T001–T056 保留为基线记录
- **按故事分布（本期）**：US0×8（T075–T082）、US-A/B/C×3（T083–T085）、US-E×3（T086–T088）、US-I×2（T089–T090）、US-L×1（T091）、US-D×3（T092–T094）、US-H×3（T095–T097）、US-G×3（T098–T100）、US-F×4（T101–T104）、US-J×3（T105–T107，含 T049 合并）、US-K×2（T108–T109）、US11×4（T058–T061）、US12×4（T062–T065）、US13/14/15×3（T066–T068）、真机收口×10（T015/T016/T022/T032/T035/T039/T045/T050/T054/T057）、Polish×3（T069–T071）、Verification×5（T072/T110/T111/T073/T074）
- **并行机会**：6 组（见 Parallel Execution Guide）
- **独立测试标准**：每阶段头部给出 Independent Test；US0 完成是全部新增功能的前置门（构建链路净化）
- **建议执行序**：US0（T075–T082）→ 注入类（T083–T085）→ 模板（T086–T088）∥ 主题/指标（T089–T091）→ Agent API（T092–T100）∥ 同步（T101–T104）→ 变体（T105–T107）→ 续接 US11/US12 → P3 + US-K → Polish → Verification
- **格式自检**：✅ 全部任务以 `- [ ]` 开头（v1 基线 `[X]` 保留）；✅ ID 唯一（T075–T111 新增，续接任务保留原 ID）；✅ 故事任务均带 `[USx]`，Polish/Verification 无故事标签；✅ 描述均含具体文件路径或明确目标

## Notes

- [P] = 不同文件且无未完成依赖，可并行
- 每任务或逻辑组完成后提交 commit；US0 建议每子步骤独立 commit（回退粒度）
- **pending-真机** 任务不阻塞交付：模拟器应用侧验收（T111）为本期验收主通道，真机清单（T073 及 Phase K）真机可用后补执行
- VM 侧组件（install.sh/agent.js/nginx 配置）修改后需重新写入共享文件夹并在引擎内重跑对应步骤才生效——联调固定回归动作
- 写 .ets 前加载 hmos-arkui-develop-skill；用 @kit.* 前加载 hmos-one-sdk-skill
- US7 为用户明确指示的重中之重（v1 已实现，真机精度验收 T039 扩展合并注入场景）
