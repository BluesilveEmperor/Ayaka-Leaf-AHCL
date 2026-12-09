# Feature Specification: AHCL 对齐 PCL——AMCL 转型为纯 Ayakaleaf 鸿蒙客户端

**Created**: 2026-11-12（v1 初版）；2026-12-06 改造重写（v2）
**Status**: Draft（待评审）
**Input**: 以 `Ayaka-Leaf-PCL`（AyakaLauncher，Windows 桌面端，基于 PCL CE 二次开发）为功能与产品形态基准，对本仓库（Ayaka-Leaf-AHCL，现 AMCL · Axe Minecraft Launcher）进行改造。用户已确认三项决策：①**产品对齐 PCL 转型纯客户端**——与 Minecraft 彻底解耦；②**续用本特性目录并扩展**（合并续接 v1 未完成任务）；③**PCL 差距特性全部纳入**。容器运行时（PCL 的 wslc 部分）沿用 v1 既定路线：鸿蒙电脑「融合开发引擎」（openEuler Linux 子系统）。

## Overview

将 AMCL 转型为 **AHCL（AyakaOverleaf）**——PCL 的鸿蒙对位产品：一个纯 Ayakaleaf 一体化客户端，**不再包含任何 Minecraft 相关代码、页面与资源**（对齐 PCL「与 MC 完全解耦」的产品决策）。

**三块工作**：

1. **产品转型（US0）**：MC 模块（launch/mods/gamecontrol/account/feature_core/JavaApp）、entry 内 MC native（cpp）与 MC 页面、MC 预构建产物（mobilegl/mobileglues/lwjgl3 等）与 MC 构建脚本/钩子全量移除；`feature_core/download` 下载原语**先迁入 commons、编译通过后才删除 feature_core 其余部分**；entry 信息架构重构为「服务台 / 工作台 / 项目与模板 / 设置」；构建体系清理（mobilegl 契约检查等 MC 钩子对所有产品的 CompileArkTS 无条件执行，不同步清理则构建必败）；品牌与版本线更新（对外名「AyakaOverleaf」，bundleName 保留以延续安装与更新通道，`update.json` 起新版本线）。
2. **功能对齐（US-A~L）**：补齐 PCL 已有而 v1 未覆盖的 11+1 项特性（见对照矩阵）。
3. **续接收尾**：v1 已完成 T001–T056（US1~US10 主链路与 US7 SyncTeX 联动），本版合并续接 T049、T058–T074（US11 升级、US12 构建分发、US13–15 P3、Polish、Verification）及全部真机类任务。

**技术路线（v1 已定，不变）**：服务栈跑在融合开发引擎的 openEuler（glibc）内，MongoDB/Redis/Node/TeX Live 均用官方 arm64 Linux 二进制，**不依赖 musl 移植或沙箱 hack**；编排经自研 Host Agent（`agent.js`：HTTP API + 进程守护 + 心跳）完成——Agent 是唯一编排面。应用与引擎间以共享文件夹（`Download/AMCL/ayakaleaf-share` ↔ `/mnt/linux_share`）为文件通道、NAT 网络为控制/数据通道。

**设备形态（v1 已实测，结论保留）**：desktop 产品族 `deviceTypes: ["2in1"]` 保持不变（`pc` 经 2026-11-12 真机构建验证被 HMS SDK `modulecheck` schema 拒绝——allowedValues 仅 `default/phone/tablet/tv/wearable/car/2in1`；鸿蒙电脑在 SDK 语义里就是 `2in1`，证据链见 v1 tasks.md T002）。**转型后门控语义更新**：本地托管特性（部署引导/服务台/启停/备份）仅 `2in1` 设备可见；协作加入模式（US-K v1）面向全设备形态（phone/tablet/2in1），接入远端 Ayakaleaf 服务。

**分发约束（不变）**：HAP 仅携带引导件与嵌入资源（VM 脚本 + 注入 JS + 模板 zip，合计 <10MB 级）；stack 大包（3–4GB，变体化后见 US-J）**不随 HAP/Release 附带**，统一经网盘按版本分文件夹分发，或在融合引擎联网（NAT 模式）时在线分片下载。

## PCL 功能对照追溯矩阵

| PCL 功能特性 | AHCL 承载 | 状态 |
|---|---|---|
| 本地用户系统（注册/登录/多用户门禁） | US6 | ✅ v1 已实现（T040–T044） |
| 服务台一键部署/启动/停止 | US2/US3/US4 | ✅ v1 已实现（真机验收 pending） |
| 容器运行时（wslc/WSL） | 融合开发引擎（US2，对位方案） | ✅ v1 已实现 |
| 内嵌工作台 + 免登录 | US5 | ✅ v1 已实现 |
| 文档导入（Pandoc） | **US-A（新增）** | 🆕 本期 |
| 公式联动（SyncTeX 正向精准高亮） | US7 | ✅ v1 已实现（editor-synctex.js 逐字节移植） |
| PDF 反向同步 | **US-C（新增）** | 🆕 本期 |
| 编译错误汉化 | **US-B（新增）** | 🆕 本期 |
| 首启环境引导 | US2 | ✅ v1 已实现 |
| 镜像变体（完整/中文常用/高中 三变体） | **US-J（新增）** | 🆕 本期 |
| 宏包面板（tlmgr 在线补装） | **US-D（新增）** | 🆕 本期 |
| 服务状态页（进程/日志/资源） | US4 + **US-L 资源指标（新增）** | ✅ + 🆕 |
| 服务端账号管理（列表/停用/重置/授权） | US6 + **US-H 管理页（新增）** | ✅ + 🆕 |
| 中文模板库（五套模板一键新建） | **US-E（新增）** | 🆕 本期 |
| 本地文件夹双向同步 | **US-F（新增）** | 🆕 本期 |
| 轻量协作客户端（CollabLite） | **US-K（新增，分期）** | 🆕 本期交付 v1 |
| 符号面板拓展（763 符号） | US14 | ⏳ 续接（T067） |
| 镜像/stack 管理 | US3/US11 | ✅ + ⏳ 续接（T058–T061） |
| 备份恢复（快照 + 导出双轨） | US10 | ✅ v1 已实现（真机 pending） |
| 局域网共享（团队协作） | US13 | ⏳ 续接（T066） |
| 远程协作（EasyTier 异地组网） | US15 | ⏳ 续接（T068） |
| 账号数据隔离（目录便携） | US6（Asset Store 加密） | ✅ v1 已实现（对位形态） |
| Pro 功能对齐（Git-Bridge/AI/同步等开关） | US8 | ✅ v1 已实现（T049 续接：git-bridge jar 入栈） |
| 多语言界面（18 语言端口分配） | US9 | ✅ v1 已实现（真机 pending） |
| 主题色（四色 + 明暗） | **US-I（新增）** | 🆕 本期 |
| 管理员与账号联动 | US6 | ✅ v1 已实现 |
| 全量备份 | US10 | ✅ v1 已实现 |
| 镜像/stack 版本管理（升级回退） | US11 | ⏳ 续接（T058–T061） |
| 在线更新（应用本体） | update 模块 + US12 | ⏳ 续接（新版本线改造） |
| MCP AI Agent 接入 | **US-G（新增）** | 🆕 本期 |
| Minecraft 启动功能 | ——（对齐 PCL：彻底移除） | 🗑️ US0 |

## User Scenarios & Testing *(mandatory)*

### User Story 0 - MC 解耦与产品转型 (Priority: P1，最先实施)

维护者将 AMCL 与 Minecraft 彻底解耦（对齐 PCL「不再包含任何 MC 相关代码、页面与资源」）：删除 launch/mods/gamecontrol/account/JavaApp 模块、entry 内 MC native（cpp：jvm/glfw/openal/input 等）、MC 页面与资源、MC 预构建产物（prebuilt/mobilegl、mobileglues、lwjgl3）与 MC 构建脚本/钩子（check-mobilegl-build-contract、LWJGL 槽位、Java 启动器构建等）；`feature_core/download` 下载原语迁入 commons（**迁移完成且编译通过后才允许删除 feature_core 其余部分**）；entry 信息架构重构为「服务台 / 工作台 / 项目与模板 / 设置」四页签；应用对外名改「AyakaOverleaf」，bundleName 保留，`update.json`/updates feeds 起独立版本线。

**Why this priority**: 用户已拍板「对齐 PCL 转型纯客户端」——产品定位变更是后续一切功能落点的前提；且构建体系深耦合 MC（mobilegl 契约检查对所有产品的 CompileArkTS 无条件执行），不先清理则任何构建必败。

**Independent Test**: 解耦后 desktop 产品 hvigor 全量 `assembleHap` + 签名通过；全仓 grep MC 关键词（minecraft/Modrinth/Forge/Fabric/LWJGL/MobileGl/GameAbility 等）零残留；stack 分片下载链路（依赖迁移后的下载原语）行为不回归。

**Acceptance Scenarios**:

1. **Given** 解耦完成后的工程，**When** 执行 desktop 产品全量构建，**Then** `assembleHap` + 签名通过，产物可安装至鸿蒙电脑。
2. **Given** 解耦后的仓库，**When** 全仓检索 MC 相关关键词，**Then** 业务代码/资源/构建脚本零残留（spec 历史记录与 git 历史除外）。
3. **Given** 迁移至 commons 的下载原语，**When** StackDownload 执行分片下载与断点续传，**Then** 行为与迁移前一致（编译通过 + 真机冒烟）。
4. **Given** 重构后的 entry，**When** 用户启动应用，**Then** 底部 dock 为「服务台 / 工作台 / 项目与模板 / 设置」，无任何 MC 入口，服务台/工作台/设置等 v1 页面全部可达。
5. **Given** 应用信息与更新源，**When** 检查应用名与版本，**Then** 显示名为 AyakaOverleaf；update feed 为独立版本线，与 AMCL 旧版本线互不推送。

---

### User Story 1 - 产品形态与设备门控 (Priority: P1，随 US0 重构落地) *(v1 语义更新)*

应用按设备形态门控：**本地托管特性（部署引导/服务台/启停/备份）仅在 `2in1`（含鸿蒙电脑）设备可见**；**协作加入模式（US-K v1）面向全设备形态**（phone/tablet/2in1），接入远端 Ayakaleaf 服务。desktop 产品族 deviceTypes 保持 `["2in1"]`（`pc` 已实测被 HMS SDK 拒绝，v1 结论保留）。`config/products.json` 结构随 US0 收敛调整。

**Why this priority**: 门控是转型后信息架构的入口语义；deviceTypes 基线已实测落定。

**Independent Test**: 2in1 真机可见托管全功能入口；手机/平板可见协作加入模式但托管入口隐藏（或展示不支持说明）；`config/products.json` 校验通过。

**Acceptance Scenarios**:

1. **Given** 鸿蒙电脑（deviceType `2in1`）真机，**When** 启动应用，**Then** 服务台/工作台/项目与模板/设置四页签齐备，托管功能可见。
2. **Given** 手机或平板设备，**When** 启动应用，**Then** 托管入口不可见（或展示「设备不支持本地托管」说明页），协作加入模式可用。
3. **Given** `config/products.json`，**When** 校验 desktop family deviceTypes，**Then** 取值为 `["2in1"]`（`pc` 被拒结论保留，证据见 v1 tasks.md T002）。

---

### User Story 2 - 融合开发引擎引导与 Agent 首次部署 (Priority: P1) *(v1 既有，实现已完成 T017–T021，真机验收 T022 pending)*

用户首次进入服务台，应用展示分步引导：① 从应用市场安装「融合开发引擎」并启动（检测与状态指引）；② 在引擎设置中将共享文件夹指向 `Download/AMCL/ayakaleaf-share`（应用已预创建该目录）；③ 用户在引擎终端执行一条安装命令（应用写入的 `install.sh`，命令行文案直接给出）；安装脚本完成服务栈落盘、Agent 启动，Agent 将端点信息写入共享文件夹 `endpoint.json`，应用轮询发现端点后状态转为「已部署」。重复执行安装脚本幂等。

**Why this priority**: 应用无法代为执行 `loh` 命令，共享文件夹 + 一条用户命令是可行的最小桥接；没有部署就没有服务。

**Independent Test**: 鸿蒙电脑装好融合引擎后，按引导完成共享文件夹设置与一条命令执行，应用在 5 分钟内发现 `endpoint.json` 并显示「已部署/在线」；重复执行 `install.sh` 幂等。

**Acceptance Scenarios**（v1 保留）:

1. **Given** 未安装融合引擎的鸿蒙电脑，**When** 打开服务台，**Then** 引导卡展示应用市场安装入口与官方说明链接。
2. **Given** 已装引擎但共享文件夹未配置，**When** 用户进入部署引导，**Then** 应用给出将共享文件夹设为 `Download/AMCL/ayakaleaf-share` 的图文指引。
3. **Given** 共享文件夹就绪，**When** 应用完成引导件写入，**Then** 展示待执行命令（如 `sudo bash /mnt/linux_share/ayakaleaf-share/bootstrap/install.sh`）与复制按钮，命令执行后 Agent 端点被自动发现。
4. **Given** 已完成部署的环境，**When** 重新执行 `install.sh`，**Then** 已存在的组件跳过、服务不中断（幂等）。
5. **Given** 引擎未启动/已关闭（`endpoint.json` 心跳超时），**When** 用户打开服务台，**Then** 状态显示「引擎离线」并给出 `loh` 启动指引。

---

### User Story 3 - 服务栈安装与版本管理 (Priority: P1) *(v1 既有，实现已完成 T023–T027；US-J 变体化为增量)*

安装脚本（或应用触发的 Agent 安装 API）在引擎内 `/opt/ayakaleaf/` 落盘完整服务栈：Node 24（官方 linux-arm64）、MongoDB 8.0（官方 arm64）、Redis、nginx、12 个微服务源码树 + 预构建 node_modules 与 web 前端产物、精选 TeX Live；系统级依赖（p7zip、perl、imagemagick、poppler 等）经 openEuler dnf 安装。所有制品经 SHA256 校验（manifest 锁定版本）；下载渠道支持引擎内在线分片下载与共享文件夹离线导入（`ayakaleaf-stack.7z`，网盘按版本分发）双通道。TeX Live 变体选择见 US-J。

**Why this priority**: 服务栈是运行载体；版本锁定与校验决定可维护性。

**Independent Test**: 安装完成后 `/opt/ayakaleaf/manifest.json` 存在且所有制品 SHA256 校验通过；`mongod --version`/`node --version` 与 manifest 一致；离线导入与在线下载两种渠道结果一致。

**Acceptance Scenarios**（v1 保留）:

1. **Given** 引擎联网（NAT 模式），**When** 执行安装，**Then** dnf 安装系统依赖、stack 分片下载合并，全部制品 SHA256 校验通过后落盘。
2. **Given** 离线环境且共享文件夹已放入对应版本的 `ayakaleaf-stack.7z`，**When** 执行安装，**Then** 从共享文件夹解包导入，结果与在线渠道一致。
3. **Given** stack 包与当前应用版本不对应，**When** 校验 manifest，**Then** 安装中止并提示下载对应版本。
4. **Given** 制品校验失败或下载中断，**When** 重试安装，**Then** 已校验通过的制品跳过，仅补缺失/损坏分片（断点续传）。
5. **Given** 磁盘空间不足，**When** 安装前预检，**Then** 提示使用融合引擎磁盘扩容指引，不产生半部署状态。

---

### User Story 4 - 服务栈一键启停与状态监控 (Priority: P1) *(v1 既有，实现已完成 T028–T031，真机验收 T032 pending；US-L 为资源指标增量)*

用户在服务台一键启动：Agent 按依赖序拉起 MongoDB（自动幂等初始化副本集 `overleaf`，成员 `127.0.0.1:27017`）→ Redis → nginx → 12 个 Node 微服务，随后 Agent 探活轮询 `web` 直到就绪并回报。应用实时展示七态状态机（未部署/引擎离线/已停止/启动中/运行中/停止中/异常）、进程列表与各服务日志尾部；一键停止按逆序执行（数据目录保留）。心跳经 `endpoint.json` 持续刷新（含状态摘要），应用侧轮询消费。资源占用指标见 US-L。

**Why this priority**: 启停是「承载、启动 ayakaleaf-pro」的核心命题。

**Independent Test**: 部署完成后点击启动，状态流转到 Running 且 ArkWeb 可打开登录页；点击停止后端口不可访问；再次启动数据完好。

**Acceptance Scenarios**（v1 保留）:

1. **Given** 已部署未运行的服务栈，**When** 点击「启动」，**Then** 进程按序启动、Mongo 副本集幂等初始化、探活通过后状态「运行中」。
2. **Given** 运行中的服务栈，**When** 点击「停止」，**Then** 进程逆序停止，状态「已停止」，数据目录不变。
3. **Given** 启动过程 180 秒未探活通过，**When** 超时，**Then** 状态转「异常」，提供日志查看入口。
4. **Given** 某微服务进程崩溃退出，**When** Agent 守护检测到，**Then** 按退避策略自动重启该进程（连续失败超限后整栈转「异常」并上报）。
5. **Given** 引擎/VM 重启，**When** Agent 自启或用户手动拉起后，**Then** 服务台状态自动恢复同步，数据完好。
6. **Given** `endpoint.json` 心跳超时，**When** 应用轮询失败，**Then** 状态转「引擎离线」而非「异常」。

---

### User Story 5 - ArkWeb 内嵌工作台与自动登录 (Priority: P1) *(v1 既有，实现已完成 T033–T034，真机 MVP 验收 T035 pending)*

服务运行后，用户点击「打开工作台」，应用以 ArkWeb（WebView 组件）打开 `http://{vm-ip}:8080/login`，注入已保存的 `overleaf.sid` 会话 Cookie，免手动登录直达项目列表；会话失效时自动用保存的凭据重登（≤2 次）。提供「外部浏览器打开」入口。

**Why this priority**: 工作台是最终价值交付点；免登录决定「一体化」体验。

**Independent Test**: 服务 Running 后打开工作台免登录直达项目列表；新建项目并编译出 PDF。

**Acceptance Scenarios**（v1 保留）:

1. **Given** 服务运行中且已保存凭据，**When** 打开工作台，**Then** Cookie 注入后直接显示已登录项目列表。
2. **Given** 服务未运行，**When** 点击「打开工作台」，**Then** 提示先启动服务（或提供一键启动），不显示空白页。
3. **Given** 工作台内，**When** 新建项目并点击编译，**Then** 正常出 PDF 预览。
4. **Given** `overleaf.sid` 过期，**When** 工作台跳到登录页，**Then** 应用自动重登并重新注入（≤2 次），失败则停在登录页并提示。

---

### User Story 6 - 本地账号体系与服务端账号联动 (Priority: P1) *(v1 既有，实现已完成 T040–T044，真机验收 T045 pending；完整管理页见 US-H)*

应用内置本地账号门禁：注册/登录本地账号（首个自动为管理员）；注册同时向服务端自动开户（`用户名.{目录标识}@ayaka.local` + 24 位随机强密码，经 OHOS Asset Store 加密保存）；首个本地用户自动开通服务端管理员；账户中心提供服务端密码重置、管理面板入口、删号联动清理服务端账号。服务端账号的完整管理（列表/停用/恢复/授权）由 US-H 承载。

**Why this priority**: 多用户隔离与服务端账号自动化是「一体化」的关键能力。

**Independent Test**: 注册两个本地用户，各自服务端账号独立、仅首个是管理员；重置密码后新密码可登录；删除用户后服务端账号不存在。

**Acceptance Scenarios**（v1 保留）:

1. **Given** 全新环境且服务运行中，**When** 注册首个本地账号，**Then** 本地与服务端账号同时创建，服务端具备管理员权限。
2. **Given** 已有本地账号，**When** 登录，**Then** 门禁放行并恢复会话。
3. **Given** 账户中心，**When** 重置 Ayakaleaf 密码，**Then** 新密码加密更新存储且工作台可用其登录。
4. **Given** 管理员删除另一本地用户，**When** 删号执行，**Then** 其服务端账号同步删除。

---

### User Story 7 - 工作台编辑器联动与 SyncTeX 精准高亮 (Priority: P1) ★重中之重 *(v1 既有，实现已完成 T036–T038，真机精度验收 T039 pending)*

工作台内，用户在编辑器选中 LaTeX 数学公式代码（行内 `$...$`/`$$...$$`/`\(..\)`/`\[..\]` 与 equation/align/gather/cases 等数学环境）时，右侧 PDF 自动高亮对应位置并滚动定位，精度对齐参考项目最新提交：

1. **几何消歧**：拦截 `/sync/code` 响应——重复矩形去重、退化矩形丢弃、多行环境整栏宽行盒噪音判定；
2. **墨迹扩框**：MutationObserver 监听高亮元素，canvas 墨迹扫描自适应扩张，零高度矩形上下搜索墨迹种子救回；
3. **行内收窄**：旁路记录 compile 响应中 synctex.gz 地址（按 buildId），客户端解析 synctex.gz 将整行高亮收窄到公式区间；
4. **失败回退**：一切异常静默回退官方原始高亮，不报错不弹窗。

联动脚本为参考项目 `editor-synctex.js`（约 923 行，纯浏览器 JS）**原样移植**（sha256 `28d89be4…` 已逐字节核对一致）为 HAP 内嵌资源，经 ArkWeb 注入（`onPageEnd` + `runJavaScript`，幂等守卫防重复生效）。

**Why this priority**: 用户明确指示——SyncTeX 精准度改进是重中之重；编辑↔PDF 联动是 LaTeX 工作台核心体验。

**Independent Test**: 打开含行内公式、display 公式、align 多行环境、多栏排版的文档依次选中，高亮均落在公式实际墨迹范围、不误亮相邻行/栏；破坏 synctex.gz 可用性时回退官方高亮且无报错。

**Acceptance Scenarios**（v1 保留）:

1. **Given** 含行内公式的文档，**When** 选中行内公式片段，**Then** PDF 高亮收窄到公式实际区间并滚动定位。
2. **Given** display 公式（align 多行环境），**When** 选中，**Then** 高亮完整框住公式墨迹（含 align 首行零高度场景），相邻行不误亮。
3. **Given** 多栏文档，**When** 选中公式，**Then** 仅目标栏高亮（几何消歧生效）。
4. **Given** synctex.gz 不可用，**When** 触发联动，**Then** 回退官方原始高亮，无报错弹窗。
5. **Given** 页面刷新/导航，**When** 联动脚本重新注入，**Then** 注入幂等且先于用户首次联动交互完成。

---

### User Story 8 - Pro 功能开关与注册策略 (Priority: P2) *(v1 既有，实现已完成 T046–T048，T049/T050 续接)*

设置页配置 ayakaleaf-pro Pro 能力：Git-Bridge（VM 内 Java 服务，复用引擎 glibc 环境跑官方 git-bridge jar，jar 与 JVM 随 stack 预置——T049）、AI 助手、模板画廊、GitHub/GitLab/Gitea 同步、Zotero/Mendeley、reCAPTCHA、泄露密码检查、品牌化、高级环境变量透传；注册策略（开放/域名白名单/关闭）。开关默认关闭；变更后下次启动经配置漂移指纹自动重建受影响服务，数据不受影响。

**Why this priority**: 对齐参考项目 Pro 能力卖点，GUI 化控制服务端行为。

**Independent Test**: 开启 Git-Bridge 重启服务后工作台出现 git 克隆入口且 MCP 端点可达；关闭后消失。

**Acceptance Scenarios**（v1 保留）:

1. **Given** 服务已部署，**When** 开启 Git-Bridge 并启动服务，**Then** git-bridge 进程随栈启动且功能可用。
2. **Given** 注册策略设为域名白名单，**When** 服务重建启动，**Then** 仅白名单域名邮箱可自助注册。
3. **Given** 任一开关变更，**When** 下次启动服务，**Then** Agent 检测配置漂移指纹变化并按新环境变量重建受影响进程，数据目录保留。
4. **Given** 开关所需凭据未填写，**When** 开启，**Then** 该功能不注入半套配置，服务正常。

---

### User Story 9 - 多语言界面端口 (Priority: P2) *(v1 既有，实现已完成 T051–T053，真机验收 T054 pending)*

设置中启用服务端界面语言（镜像内置 18 种）：英文固定绑定主端口，其余启用语言依次 +1；页脚语言选择器可互切；简体中文默认启用（主端口 +1）。实现经 nginx `conf.d` 语言链接与 `OVERLEAF_LANG_DOMAIN_MAPPING` 环境文件。

**Why this priority**: 参考项目差异化体验之一；对中文用户是重要可用性提升。

**Independent Test**: 启用 en+zh-CN 后访问主端口显示英文、+1 端口显示简体中文，页脚切换器双向可用。

**Acceptance Scenarios**（v1 保留）:

1. **Given** 默认配置（en, zh-CN），**When** 服务启动，**Then** 主端口英文界面，主端口+1 简体中文界面。
2. **Given** 启用更多语言，**When** 服务重建，**Then** 相应端口按序分配且各语言界面可达。

---

### User Story 10 - 数据备份与恢复 (Priority: P2) *(v1 既有，实现已完成 T055–T056，真机验收 T057 pending)*

双轨备份：① **快照轨**——引导用户使用融合引擎原生快照能力（最多 5 个时间点）保护整个 VM 磁盘；② **导出轨**——Agent 对 `/opt/ayakaleaf/data/` 各目录（mongo_data/redis_data/overleaf_data/overleaf_logs）分别 `tar czf` 导出到共享文件夹备份目录，支持单目录与全量归档（含凭据导出与应用配置）。恢复要求服务栈停止，恢复后数据完整。

**Why this priority**: 论文数据安全是 LaTeX 用户刚需；快照能力由引擎原生提供，导出轨保证可迁移。

**Independent Test**: 创建项目 → 全量导出 → 清空数据 → 恢复 → 项目与账号完整回归。

**Acceptance Scenarios**（v1 保留）:

1. **Given** 服务栈已停止，**When** 全量备份，**Then** 生成含数据目录、凭据、配置的单一归档到共享文件夹。
2. **Given** 备份归档存在，**When** 恢复，**Then** 数据完整还原，启动后项目可继续编辑。
3. **Given** 服务栈运行中，**When** 尝试恢复，**Then** 拒绝并提示先停止服务。
4. **Given** 引擎快照界面，**When** 用户按指引创建快照，**Then** 快照可随时恢复（应用侧提供图文指引与快照数上限提醒）。

---

### User Story 11 - 服务栈升级与版本管理 (Priority: P2) *(v1 既有，未实施，T058–T061 续接)*

应用检查服务栈新版本（版本清单服务/网盘），展示 changelog 与体积，确认后经 Agent 执行升级：下载新 stack 分片 → 校验 → 停栈 → 替换 `runtime`/`services` 目录（旧目录保留 `.prev` 一个版本周期）→ 保留 `data/` → 起栈 → 数据兼容性校验；失败提示回退旧版本。应用本体更新沿用现有 `update.json` 体系（US0 起新版本线），升级包与 stack 版本对应关系在清单中声明。

**Why this priority**: 独立运营的生命线；数据卷原样升级是硬约束。

**Independent Test**: 构造新版本 stack 包后，旧版本可发现并完成升级，项目数据完好；升级失败可回退。

**Acceptance Scenarios**（v1 保留）:

1. **Given** 远端新版本 stack 清单，**When** 应用检查更新，**Then** 展示版本/changelog/体积，确认后自动完成下载校验升级，数据保留。
2. **Given** 升级中断电/中断，**When** 重新拉起，**Then** 检测半升级状态并安全续跑或回退，不损坏数据。
3. **Given** 新版本启动异常，**When** 用户选择回退，**Then** 恢复上一版本目录并正常启动。

---

### User Story 12 - 构建与分发流水线 (Priority: P2) *(v1 既有，未实施，T062–T065 续接；随 US0 适配解耦后产物)*

维护者在本地鸿蒙开发环境构建：desktop 产品（`2in1`）HAP 产物 + `.sha256` 伴生校验文件（解耦后 `build-hap.ps1`/`build-delivery.ps1` 需适配新产物形态）；`ayakaleaf-stack.7z` 构建脚本（在任意 Linux/引擎内执行）产出 stack 包、manifest（版本+SHA256+对应用版本的要求，US-J 后含 variant 字段）；二者版本对应关系写入网盘发布目录；部署指南成文（引擎安装/共享文件夹/一条命令/双渠道 stack/排障 FAQ）。

**Why this priority**: 交付形态与版本对应是分发约束的落地。

**Independent Test**: 本地执行构建脚本产出 HAP 与 stack 包及校验文件，真机安装冒烟通过；manifest 校验链路完整。

**Acceptance Scenarios**（v1 保留）:

1. **Given** 本机开发环境，**When** 执行 `build-hap.ps1`/hvigor 构建，**Then** 产出 desktop 产品 HAP 与 `.sha256` 伴生文件。
2. **Given** stack 构建脚本，**When** 执行，**Then** 产出 `ayakaleaf-stack.7z`、`manifest.json` 与分片。
3. **Given** 网盘发布目录，**When** 上传，**Then** 目录结构与版本对应约定一致，应用端可按清单发现。

---

### User Story 13 - 局域网访问 (Priority: P3) *(v1 既有，未实施，T066 续接)*

用户可开启「允许局域网访问」：nginx 绑定从 VM 内回环改为 `0.0.0.0`，站点地址改用宿主机局域网 IP 或 VM NAT IP，局域网队友可访问工作台；关闭后回到仅本机。需在 Agent API 层校验令牌与 nginx 访问控制。

**Why this priority**: 扩展单机为小团队共享；主场景个人使用，低优先级。

**Independent Test**: 开启后局域网另一设备访问工作台地址可打开登录页；关闭后不可达。

**Acceptance Scenarios**（v1 保留）:

1. **Given** 运行中的服务，**When** 开启局域网访问并重启服务，**Then** 局域网设备可访问。
2. **Given** 局域网开启，**When** 关闭开关，**Then** 回到仅本机绑定。

---

### User Story 14 - 符号面板拓展补丁 (Priority: P3) *(v1 既有，未实施，T067 续接)*

服务启动时应用自动经 Agent 向 Overleaf 前端注入符号面板拓展补丁（约 763 个符号、10 个中文分类，移植自参考项目），失败仅告警不阻断启动（面板回退原生 5 分类）。

**Why this priority**: 深度体验优化，锦上添花。

**Independent Test**: 补丁成功后面板显示 10 个分类；人为失败时服务正常启动且面板保持原生。

**Acceptance Scenarios**（v1 保留）:

1. **Given** 服务启动流程，**When** 补丁成功，**Then** 工作台符号面板出现拓展分类与完整符号集。
2. **Given** 补丁失败，**When** 启动继续，**Then** 服务正常就绪，仅提示补丁未生效。

---

### User Story 15 - 远程协作 (Priority: P3) *(v1 既有，未实施，T068 续接；轻量形态见 US-K)*

两台设备跨网络组建虚拟局域网：主机生成邀请码，访客输入后互相访问工作台/编辑器。VM 内运行 EasyTier（openEuler glibc 环境直接跑官方 arm64 二进制），应用侧提供主机/访客 UI 与邀请码编解码（对齐参考项目 base31+校验位方案）。访客侧运行环境前提与 US-K 分期绑定。

**Why this priority**: 增值场景，依赖外部网络质量，低优先级。

**Independent Test**: 两台不同网络设备分别作主机/访客连接后，访客可打开主机工作台。

**Acceptance Scenarios**（v1 保留）:

1. **Given** 主机端服务运行，**When** 生成邀请码并分享，**Then** 访客输入后加入虚拟网络。
2. **Given** 已组网，**When** 访客访问主机工作台地址，**Then** 可打开并登录使用。

---

### User Story A - 文档导入 Pandoc（Word / Markdown）(Priority: P2) 🆕

stack 包内置 Pandoc 3.x（官方 linux-arm64 二进制，manifest 锁定版本与 SHA256，不经 dnf 取版本不确定的包），使工作台「新建项目 → 上传文档」可直接导入 Word / Markdown；导入失败给出**中文原因提示**（`import-errors-zh.js` 移植注入，与 US-B 同机制）；超大文档自动拦截（服务端既有行为保留）。

**Why this priority**: 文档导入是 PCL 高频卖点；Pandoc 属 stack 制品问题，应用侧仅差错误提示汉化。

**Independent Test**: 服务运行时在工作台上传 .docx/.md 文件可成功建项目并编译；构造导入失败场景显示中文原因。

**Acceptance Scenarios**:

1. **Given** 含 Pandoc 的 stack 已部署、服务运行中，**When** 在工作台上传 .docx 文档导入，**Then** 项目创建成功且内容可编辑、可编译出 PDF。
2. **Given** 损坏/不支持的文档，**When** 导入失败，**Then** 工作台显示中文失败原因（而非原始英文堆栈）。
3. **Given** 超大文档，**When** 上传，**Then** 被服务端拦截并给出明确提示。
4. **Given** stack manifest，**When** 校验制品，**Then** pandoc 二进制在制品清单内且 SHA256 一致。

---

### User Story B - 编译错误汉化 (Priority: P2) 🆕

工作台编译错误日志附**中文解释**（`compile-errors-zh.js` 移植为 rawfile 注入资源，与 editor-synctex.js 同注入机制）；点错误跳源码行的官方交互保留。

**Why this priority**: 编译错误可读性是中文用户核心体验；脚本纯浏览器 JS，移植成本低。

**Independent Test**: 构造含错误（未定义命令/缺宏包）的文档编译，日志显示中文解释且点击仍可跳转源码行。

**Acceptance Scenarios**:

1. **Given** 含编译错误的文档，**When** 编译失败，**Then** 错误日志附中文解释，点错误跳源码行行为不变。
2. **Given** 未知错误模式，**When** 脚本未命中汉化表，**Then** 保留官方原始日志（不破坏、不吞错）。
3. **Given** 页面刷新/导航，**When** 脚本重新注入，**Then** 注入幂等。

---

### User Story C - PDF 反向同步 (Priority: P2) 🆕

在工作台 PDF 视图上**单击任意位置，编辑器自动跳到对应源码行并闪烁高亮**（`pdf-reverse-sync.js` 移植注入，反向 SyncTeX 定位）；跨文件定位失败时自动回退官方双击流程。

**Why this priority**: 与正向联动（US7）构成编辑↔PDF 双向闭环；纯浏览器 JS 移植。

**Independent Test**: 在 PDF 上单击公式/段落，编辑器跳到对应源码行并闪烁；构造跨文件失败场景回退官方双击。

**Acceptance Scenarios**:

1. **Given** 编译成功的文档，**When** 在 PDF 上单击某段落，**Then** 编辑器跳到对应源码行并闪烁高亮。
2. **Given** 反向定位跨文件失败，**When** 定位异常，**Then** 自动回退官方双击流程，无报错弹窗。
3. **Given** 页面刷新，**When** 脚本重注入，**Then** 注入幂等。

---

### User Story D - 宏包面板（tlmgr 在线补装）(Priority: P2) 🆕

应用内「宏包面板」页面：搜索 / 安装 / 卸载 TeX Live 宏包（tlmgr 在线补装，经 Agent 受控执行）；安装/卸载为长任务（进度 + 日志尾部展示）；精简镜像（US-J cn/hs 变体）缺宏包时在线补装形成闭环。tlmgr 操作需引擎联网（NAT），离线时明确提示。

**Why this priority**: 变体精简镜像（US-J）的闭环依赖；对齐 PCL「宏包面板」卖点。

**Independent Test**: 搜索已知宏包名返回结果；安装后文档 `\usepackage` 编译通过；卸载后移除；离线时给出明确提示。

**Acceptance Scenarios**:

1. **Given** 服务已部署且引擎联网，**When** 在宏包面板搜索宏包名，**Then** 返回匹配结果（本地已装/未装标识）。
2. **Given** 未安装的宏包，**When** 点击安装，**Then** 任务进度实时展示，完成后文档可编译使用该宏包。
3. **Given** 已安装的宏包，**When** 卸载，**Then** 移除成功且服务不受影响。
4. **Given** 引擎离线/断网，**When** 发起 tlmgr 操作，**Then** 明确提示需联网，不产生半安装状态。

---

### User Story E - 中文模板库 (Priority: P1) 🆕

内置五套中文模板（移植自参考项目 `templates/`：thesis 本科毕业论文 / journal 国内期刊 / exam 中学试卷 / contest 竞赛报告 / answersheet 答题卡），以 rawfile 资源随 HAP 分发（SHA256 清单）；「项目与模板」页一键从模板新建项目（经 Overleaf 项目上传 API 建项目），新建即可用 XeLaTeX 直接编译（中文字体随 stack 内置）。

**Why this priority**: 模板库是目标用户（中学/大学场景）开箱即用的核心价值；资源类移植风险低、优先做。

**Independent Test**: 五套模板各新建一个项目，全部可用 XeLaTeX 编译出 PDF；模板资源与源清单 SHA256 一致。

**Acceptance Scenarios**:

1. **Given** 服务运行中，**When** 在「项目与模板」页选择「本科毕业论文」模板新建项目，**Then** 项目创建成功并出现在工作台项目列表。
2. **Given** 模板新建的项目，**When** 打开并编译，**Then** XeLaTeX 编译出含中文的 PDF。
3. **Given** HAP 内模板资源，**When** 启动时校验，**Then** 与随包 SHA256 清单一致。
4. **Given** 服务未运行，**When** 浏览模板库，**Then** 模板可浏览预览信息，新建入口提示先启动服务。

---

### User Story F - 本地文件夹双向同步 (Priority: P2) 🆕

把 Ayakaleaf 项目与设备本地文件夹建立双向同步，实现「本地编辑 + Overleaf 编译」混合工作流：用户经系统目录选择器绑定项目与文件夹（持久化访问权限）；**本地 → 服务端**：本地文件保存后自动推送（轮询比对索引，约 1.5–3 秒防抖；服务未启动时自动跳过，恢复后续传）；**服务端 → 本地**：远端修改（含协作者编辑）自动拉回（30 秒轮询）。**冲突规则（绝不静默覆盖）**：同一文件双端都修改且内容不同时，以远端为当前版本落盘，本地修改保存为冲突副本 `名称.conflict-YYYYMMDD-HHMMSS.扩展名`，并弹出明确提示。编译产物与临时文件（`.aux`/`.log`/`.synctex.gz` 等）自动排除。

**Why this priority**: 对齐 PCL 高频工作流（VS Code/TeXstudio 本地编辑）；OHOS 无通用文件监听 API，采用轮询方案需防抖与可见性降频设计。

**Independent Test**: 绑定项目到空文件夹 → 本地新建/修改 .tex 自动推送至工作台 → 工作台修改自动拉回本地 → 双端同改同一文件双方版本均保留（冲突副本 + 提示）；`.aux` 等不进同步。

**Acceptance Scenarios**:

1. **Given** 运行中的服务与已绑定项目，**When** 本地编辑器保存 .tex 文件，**Then** 数秒内工作台可见更新，协作者实时看到。
2. **Given** 工作台内修改文件，**When** 远端轮询周期到达，**Then** 本地文件更新为远端内容。
3. **Given** 同一文件双端先后修改，**When** 同步触发，**Then** 远端版本落盘，本地版本保留为 `*.conflict-时间戳` 副本并提示。
4. **Given** 编译产物（.aux/.log/.synctex.gz），**When** 同步扫描，**Then** 自动排除，不推送不拉取。
5. **Given** 服务未启动，**When** 本地继续编辑，**Then** 同步自动跳过；服务恢复后自动续传（不丢更改）。
6. **Given** 绑定管理页，**When** 对绑定执行「立即同步 / 暂停 / 恢复 / 解除绑定」，**Then** 各操作生效，解除绑定后本地文件保留。

---

### User Story G - MCP AI Agent 接入 (Priority: P2) 🆕

把本地 Ayakaleaf 暴露给本机 AI 编码助手（DevEco Code / Claude Code 等）：**VM 内 Agent 提供 MCP HTTP 端点**（默认端口 `8090`，Bearer 令牌 = agentToken 派生，随栈启停），工具集对齐参考项目：`overleaf_context`（服务状态/默认项目/文件树概览/上手说明）、`overleaf_list_files`、`overleaf_read_file`、`overleaf_write_file`（与编辑器保存同通道，实时可见）、`overleaf_compile`、`overleaf_upload_file`；设置页提供「复制 DevEco Code / 通用 JSON」配置（endpoint 指向 VM IP:8090）与默认项目选择、令牌重置入口。**无需 Git-Bridge、无需个人访问令牌、无需本地克隆**。

**Why this priority**: 对齐 PCL 的 AI 工作流卖点；端点放 VM Agent 内实现（Node 原生 http），避免在 ArkTS 内造 socket/HTTP 服务器。

**Independent Test**: 配置粘贴到 AI 客户端并连接后，`overleaf_context` → `list_files` → `read_file` → `write_file` → `compile` 闭环可完成；错误令牌被 401 拒绝。

**Acceptance Scenarios**:

1. **Given** 运行中的服务栈，**When** AI 客户端以正确令牌连接 MCP 端点并调用 `overleaf_context`，**Then** 返回服务状态、默认项目与文件树概览。
2. **Given** 已连接的 agent，**When** 依次执行 list/read/write/compile，**Then** 写入在工作台数秒内可见，编译返回结果。
3. **Given** 错误/缺失令牌，**When** 请求 MCP 端点，**Then** 返回 401，不泄露任何项目信息。
4. **Given** 服务栈停止，**When** MCP 端点不可达，**Then** AI 客户端报连接失败（端点随栈启停）。
5. **Given** 设置页，**When** 重置 MCP 令牌，**Then** 旧令牌立即失效，需重新粘贴新配置。

---

### User Story H - 服务端账号管理页 (Priority: P2) 🆕

账号中心扩展「服务端账号管理」：列出服务端全部账号（搜索、角色/管理员标记、**协作标记**并显示队友显示名）；支持**停用 / 恢复 / 重置密码 / 授予或撤销管理员**；与本地用户删号联动（US6 既有）互补。数据经 Agent 管理端 API 获取与变更（复用 T043 mongosh 提权通道）。

**Why this priority**: 对齐 PCL「服务端账号管理」卖点；多用户场景的管理刚需。

**Independent Test**: 列表显示全部账号；停用后该账号无法登录；恢复后可登录；重置密码后新密码可登录；授予/撤销管理员即时生效。

**Acceptance Scenarios**:

1. **Given** 管理员身份与服务运行中，**When** 打开服务端账号管理页，**Then** 列出全部账号（含角色与协作标记）。
2. **Given** 搜索框，**When** 输入用户名/邮箱片段，**Then** 列表实时过滤。
3. **Given** 普通账号，**When** 管理员执行「停用」，**Then** 该账号登录被拒；「恢复」后可登录。
4. **Given** 普通账号，**When** 授予管理员，**Then** 其可访问管理面板；撤销后失去权限。
5. **Given** 非管理员本地用户，**When** 打开管理页，**Then** 仅读或拒绝（权限门控）。

---

### User Story I - 主题色与明暗模式 (Priority: P2) 🆕

内置四款主题色（天空蓝 / 龙猫蓝 / 死机蓝 / 篝火橙 `#E2680C`，对齐 PCL）随选随切，浅色 / 深色模式均适配（跟随系统 + 手动切换）；主题色作用于应用全部页面（MC 移除后即全局）；选择持久化。

**Why this priority**: 对齐 PCL 个性化卖点；ArkUI 主题 token 改造，风险低。

**Independent Test**: 四色切换即时生效且重启保持；深浅色切换下四色均可读（对比度抽检）；工作台（ArkWeb）内界面不受影响（服务端主题独立）。

**Acceptance Scenarios**:

1. **Given** 设置页主题色分组，**When** 选择「篝火橙」，**Then** 全部页面主色即时切换且重启后保持。
2. **Given** 系统深色模式，**When** 切换浅色，**Then** 应用按手动选择渲染，四款主题色均可读。
3. **Given** 主题色变更，**When** 停止/重启应用，**Then** 选择持久化不丢失。

---

### User Story J - TeX Live / stack 变体 (Priority: P2) 🆕

stack 提供三变体按需部署（对齐 PCL 三变体镜像）：**完整版**（精选完整宏包集，默认）、**中文常用版**（精简，中文排版 + 常用宏包保留集）、**高中版**（精简，覆盖高中九科与技术选考）；`build-stack.sh` 支持 `--variant full|cn|hs`，manifest 含 `variant` 字段，包名区分；应用内安装期选择变体，按所选变体校验/加载对应 stack 包（未选中的变体包自动跳过，幂等）；精简变体缺宏包经宏包面板（US-D）在线补装闭环。

**Why this priority**: 磁盘紧张设备的按需部署；与 US-D 构成精简镜像闭环。

**Independent Test**: 三变体各产出可安装的 stack 包且 manifest `variant` 正确；安装选择 cn 变体时 hs/full 包被跳过；cn 变体缺宏包经宏包面板补装后可编译。

**Acceptance Scenarios**:

1. **Given** 三变体 stack 包与清单，**When** 应用内选择「高中版」安装，**Then** 仅加载 hs 变体制品，其余变体包跳过（幂等重复安装无副作用）。
2. **Given** 变体包与清单 variant 不匹配，**When** 校验，**Then** 安装中止并提示选择对应变体。
3. **Given** cn 精简变体部署完成，**When** 文档使用未收录宏包编译失败，**Then** 经宏包面板在线补装后编译通过。

---

### User Story K - 轻量协作客户端（分期）(Priority: P3) 🆕

**v1（本期交付）**：主应用内「仅加入协作」精简模式——非托管设备（phone/tablet）或仅需加入他人协作的用户，界面隐藏托管入口，只保留：粘贴邀请码（自动识别整段文本中的邀请码）、可选显示名、加入协作、访问地址列表、打开工作台。**v2（远期，本期不实施）**：独立轻量 HAP + EasyTier OHOS 原生移植（spec 记录路线，对齐 PCL CollabLite ≤50MB 免安装形态）。

**Why this priority**: 扩大协作生态到非托管设备；v2 依赖 EasyTier 原生移植（大工程），分期控制风险。

**Independent Test**: 非托管设备安装应用后进入协作加入模式，输入主机邀请码可加入并获得访问地址（依赖 US15 主机侧就绪；US15 未实施前该模式入口置灰并提示）。

**Acceptance Scenarios**:

1. **Given** phone/tablet 设备，**When** 启动应用，**Then** 进入协作加入模式（托管入口不可见）。
2. **Given** 主机端协作已开启（US15），**When** 访客粘贴邀请码并加入，**Then** 显示各语言访问地址并可打开工作台。
3. **Given** US15 主机侧未实施/未开启，**When** 访客进入加入模式，**Then** 入口置灰并给出说明，不报错。

---

### User Story L - 服务状态资源指标 (Priority: P2) 🆕（US4 增量）

服务台「运行详情」在进程列表基础上展示**资源占用指标**：各服务进程 CPU / 内存占用（Agent 经 `ps` 采样随心跳上报），服务栈整体内存合计与预算提示（对齐 PCL `wslc stats` 卖点）；指标仅运行中展示，失联态不渲染数字防止误读为 0。

**Why this priority**: 服务状态页的运维完整性；实现成本低（Agent 侧 ps 采样）。

**Independent Test**: 服务运行中运行详情显示各进程 CPU/内存且数值随时间变化；停止/离线态不显示指标数字。

**Acceptance Scenarios**:

1. **Given** 运行中的服务栈，**When** 展开运行详情，**Then** 各进程显示 CPU/内存占用与整栈内存合计。
2. **Given** 引擎离线/服务停止，**When** 查看服务台，**Then** 不渲染指标数字（防误读为 0）。

---

### Edge Cases

v1 既有（保留）：

- 融合引擎未安装：引导卡展示应用市场入口，应用其余功能正常。
- 引擎已装未启动：状态「引擎离线」，给 `loh` 启动指引。
- 共享文件夹未配置/被改路径/文件为 root 属主：引导指明目标路径与属主限制。
- VM IP 动态变化：Agent 心跳持续刷新 `endpoint.json` 的 `ip` 字段，应用重新发现。
- 引擎 DNS 异常：安装脚本内置公共 DNS 配置指引；离线导入渠道不受影响。
- 无 systemctl：Agent 自启经 rc.local 探测 + 手动命令兜底。
- 服务端口在 VM 内被占用：启动前检测并提示更换端口。
- stack 包缺失/损坏/版本不对应：安装中止并明确报错，不产生半部署状态。
- 探活超时（180 秒）：转异常并提供日志入口。
- Mongo 副本集已初始化：幂等跳过。
- 配置漂移（开关/端口/局域网/语言变化）：下次启动自动重建受影响进程，数据目录保留。
- 恢复时服务运行中：拒绝并提示先停止。
- 快照数达上限（5）：指引删除最旧快照。
- 磁盘空间不足：预检告警 + 引擎扩容指引。
- 凭据存储损坏：提供重新开户重置途径，不静默吞错。
- synctex.gz 不可用（US7）：回退官方高亮，不报错。
- ArkWeb 注入失败（US7）：仅记录日志，不影响工作台其余功能。
- 多鸿蒙账户：融合引擎不支持多账户同时运行，应用检测主用户约束并提示。

v2 新增：

- MC 解耦残留（US0）：构建期对 MC 关键词的检索发现残留 → 构建失败或清单化豁免（历史文档除外）。
- 下载原语迁移中断（US0）：迁移以「先增后删」顺序执行，任何中断不破坏现有编译。
- pandoc 制品缺失/版本不符（US-A）：manifest 校验拦截；导入入口给出「stack 版本过旧，请升级服务栈」提示而非裸报错。
- 汉化脚本未命中错误模式（US-B/US-A）：保留官方原始日志，不吞错。
- 反向同步跨文件失败（US-C）：回退官方双击流程。
- tlmgr 网络不可达（US-D）：明确提示需联网；不产生半安装状态。
- 模板资源损坏/清单不符（US-E）：启动校验失败时模板入口置灰并提示重装应用。
- 同步冲突（US-F）：双方版本均保留（冲突副本 + 显式提示），绝不静默覆盖。
- 同步目标被外部删除/权限回收（US-F）：绑定转「异常」态并提示重新授权，不崩溃。
- 页面不可见时的同步轮询（US-F）：自动降频，回前台恢复。
- MCP 令牌泄露（US-G）：设置页一键重置令牌；端点仅 VM 网络面暴露（局域网开关打开时受 nginx/Agent 访问控制约束）。
- 服务端账号列表为空/查询失败（US-H）：空态提示与错误分类展示，不显示空白页。
- 深色模式下主题色对比度不足（US-I）：四色均经深浅两套 token 校验。
- 变体包与清单错配（US-J）：安装中止并提示。
- 非托管设备访问托管入口（US-K/US1）：入口隐藏或说明页。
- 资源指标采样失败（US-L）：隐藏数字，不显示 0。

## Requirements *(mandatory)*

### Functional Requirements

**US0 产品转型与 MC 解耦**

- **FR-038**: 系统 MUST 移除全部 Minecraft 相关模块（launch/mods/gamecontrol/account/feature_core/JavaApp）、entry 内 MC native 与页面、MC 预构建产物与构建钩子；`feature_core/download` 下载原语 MUST 先迁移至 commons 且编译通过后方可删除 feature_core 其余部分。
- **FR-039**: entry 信息架构 MUST 为「服务台 / 工作台 / 项目与模板 / 设置」；应用显示名 MUST 为「AyakaOverleaf」；bundleName MUST 保持不变（延续安装与更新通道）；`update.json` MUST 起独立版本线。
- **FR-040**: 解耦后仓库与构建产物 MUST 通过 MC 关键词零残留检查（历史 spec 记录与 git 历史豁免）。
- **FR-041**: 构建体系（hvigorfile/products/deps 锁与校验脚本）MUST 同步清理 MC 钩子，desktop 产品全量 `assembleHap` + 签名 MUST 通过。

**US1 产品形态与设备门控（v1 修订）**

- **FR-001**: desktop 产品族 deviceTypes MUST 为 `["2in1"]`（已实测回落：`pc` 被 HMS SDK schema 拒绝；证据链见 v1 tasks.md T002）。
- **FR-003**: 本地托管特性 MUST 仅在 `2in1`（含鸿蒙电脑）设备可见；协作加入模式 MUST 面向全设备形态。
- **FR-004**: 应用 MUST 复用现有权限（INTERNET、下载目录读写），不新增敏感权限；下载原语迁移后契约 MUST 保持不变。

**US2–US15 既有需求（v1 保留，编号不变）**

- **FR-005 ~ FR-037**: 见 v1 需求原文（引擎引导与 Agent 部署 FR-005~008；服务栈安装与版本管理 FR-009~011；启停与探活 FR-012~016；工作台 FR-017~018；编辑器联动与 SyncTeX FR-019~023；账号体系 FR-024~027；设置与功能开关 FR-028~029；备份恢复 FR-030~031；升级与分发 FR-032~034；辅助能力 FR-035~037）。其中 FR-002（MC 零改动）**由 FR-038 取代**。

**US-A 文档导入**

- **FR-042**: stack 包 MUST 内置 Pandoc 3.x 官方 linux-arm64 二进制并纳入 manifest SHA256 校验；Word / Markdown 导入失败 MUST 展示中文原因（脚本注入，未命中时保留官方日志）。

**US-B 编译错误汉化**

- **FR-043**: 编译错误日志 MUST 附中文解释；点错误跳源码行交互 MUST 保留；脚本注入 MUST 幂等。

**US-C PDF 反向同步**

- **FR-044**: PDF 视图单击 MUST 触发编辑器跳源码行并闪烁高亮；跨文件定位失败 MUST 回退官方双击流程；注入 MUST 幂等。

**US-D 宏包面板**

- **FR-045**: 应用 MUST 提供宏包搜索/安装/卸载（经 Agent 受控 tlmgr 执行）；操作 MUST 为长任务并展示进度与日志尾部；离线/断网 MUST 明确提示且不产生半安装状态。

**US-E 中文模板库**

- **FR-046**: 应用 MUST 内置五套中文模板（thesis/journal/exam/contest/answersheet，rawfile + SHA256 清单）；一键新建 MUST 经 Overleaf 项目 API 完成；模板新建的项目 MUST 可用 XeLaTeX 编译；服务未运行时模板可浏览、新建入口给引导。

**US-F 本地文件夹同步**

- **FR-047**: 系统 MUST 支持项目与设备文件夹双向同步（本地推送防抖轮询 + 远端 30 秒轮询拉回）；同一文件冲突时 MUST 双方版本均保留（远端落盘 + `*.conflict-时间戳` 本地副本 + 显式提示），绝不静默覆盖；编译产物与临时文件 MUST 自动排除；服务未启动 MUST 自动跳过且恢复后续传；页面不可见 MUST 降频。
- **FR-048**: 绑定管理 MUST 支持「立即同步 / 暂停 / 恢复 / 解除绑定」，绑定配置 MUST 持久化并在重启后恢复。

**US-G MCP 接入**

- **FR-049**: Agent MUST 提供 MCP HTTP 端点（默认 8090，Bearer 令牌鉴权，随栈启停），工具集 MUST 覆盖 `overleaf_context/list_files/read_file/write_file/compile/upload_file`；错误令牌 MUST 被拒；设置页 MUST 提供配置复制、默认项目选择与令牌重置。

**US-H 服务端账号管理页**

- **FR-050**: 账号中心 MUST 提供服务端账号列表（搜索/角色/协作标记）与停用/恢复/重置密码/授予撤销管理员操作（经 Agent 管理端 API）；非管理员 MUST 被权限门控。

**US-I 主题色**

- **FR-051**: 应用 MUST 内置四款主题色（天空蓝/龙猫蓝/死机蓝/篝火橙 #E2680C）+ 明暗模式（跟随系统 + 手动），切换即时生效且持久化；深浅模式下四色 MUST 均可读。

**US-J stack 变体**

- **FR-052**: stack 构建脚本 MUST 支持 `--variant full|cn|hs` 三变体，manifest MUST 含 `variant` 字段；安装期 MUST 按所选变体校验/加载（未选变体包跳过、幂等）；变体与清单错配 MUST 被拦截。

**US-K 轻量协作客户端**

- **FR-053**: 主应用 MUST 提供「仅加入协作」精简模式（非托管设备默认形态：粘贴邀请码/显示名/加入/访问地址/打开工作台）；US15 主机侧未就绪时入口 MUST 置灰并说明；v2 独立轻量 HAP 本期不实施（路线记录于本 spec）。

**US-L 资源指标**

- **FR-054**: Agent MUST 随心跳上报各服务进程 CPU/内存采样；服务台运行详情 MUST 展示；失联/停止态 MUST 不渲染指标数字。

### Key Entities

v1 既有（保留）：服务栈（Service Stack）、Host Agent、共享文件夹通道（Share Channel）、端点描述（EndpointDescription）、Stack Manifest、本地用户 / 服务端凭据、服务设置（Service Settings）、备份归档 / 快照、邀请码模型。

v2 新增：

- **模板资源（TemplateBundle）**: rawfile 内模板 zip + 名称/描述/分类/预览信息 + SHA256 清单条目。
- **同步绑定（FolderSyncBinding）**: 项目 ID ↔ 设备文件夹 URI（持久授权）+ 双向状态（活跃/暂停/异常）+ 冲突统计 + 排除规则。
- **宏包任务（PackageTask）**: tlmgr 操作（search/install/remove + 包名）+ 长任务进度（复用 Agent taskId 协议）。
- **MCP 端点（McpEndpoint）**: VM 内 Agent MCP HTTP 服务——端口、令牌（agentToken 派生）、默认项目、启停状态（随栈）。
- **主题档案（ThemeProfile）**: 四色枚举 + 明暗模式（AUTO/LIGHT/DARK），持久化于应用设置。
- **Stack 变体（StackVariant）**: `full|cn|hs` 三枚举，manifest 字段 + 包名后缀 + 安装期选择项。
- **服务端账号视图（ServerAccountView）**: 邮箱/角色/管理员标记/协作标记/显示名/状态，经 Agent 管理端 API 读写。

## Success Criteria *(mandatory)*

v1 既有（保留）：

- **SC-001**: 鸿蒙电脑（2in1，已装融合引擎）上，从引导到工作台可用的首次部署全流程 ≤ 30 分钟（含 stack 下载；离线导入 ≤ 15 分钟）。
- **SC-002**: 已部署环境下，点击「启动」到探活通过 ≤ 3 分钟；停止 ≤ 30 秒。
- **SC-003**: 「部署 → 启动 → 打开工作台」主流程用户交互 ≤ 8 步（其中用户手动命令仅引擎内 1 条）。
- **SC-004**: 全量备份恢复后项目/账号/设置完整可用，成功率 100%。
- **SC-005**: ~~MC 功能零回归~~ → **由 SC-009 取代**（MC 彻底移除）。
- **SC-006**: 公式联动高亮在行内/display/align 多行/多栏四类场景下均落在公式墨迹范围且不误亮。
- **SC-007**: 服务栈制品 SHA256 校验覆盖率 100%；stack 与应用版本错配 100% 被拦截。
- **SC-008**: 引擎/VM 重启后，按指引操作 ≤ 2 步恢复服务栈运行且数据完好。

v2 新增：

- **SC-009**: 解耦后全仓与构建产物 MC 关键词零残留；desktop 产品全量构建 + 签名通过；stack 下载链路功能不回归。
- **SC-010**: PCL 功能对照矩阵 29 项 100% 有承载（✅ 已实现 / ⏳ 续接任务 / 🆕 本期任务），无无主项。
- **SC-011**: 五套模板各新建项目后 XeLaTeX 编译出 PDF 成功率 100%（真机验收）。
- **SC-012**: 双向同步冲突场景双方版本保留率 100%（远端当前版 + 本地冲突副本），零静默覆盖。
- **SC-013**: MCP 闭环（context → list → read → write → compile）一次通过；错误令牌 100% 被拒。
- **SC-014**: 编译错误与导入失败在测试用例集内中文解释覆盖率 100%（未命中保留官方日志，不计失败）。
- **SC-015**: 三变体 stack 包构建产出且 manifest `variant` 正确；变体错配 100% 被拦截。

## Assumptions

- 目标设备为鸿蒙电脑（HarmonyOS 6.0+，笔记本/2in1 形态），已安装或愿意安装融合开发引擎（App Gallery 免费）；引擎 openEuler 环境为 arm64 glibc（v1 假设保留）。
- NAT 网络模式下宿主可访问 VM IP 端口；host-only 模式仅作离线备份等受限场景（v1 保留）。
- 引擎不支持 docker/systemctl/mount/IPv6/内核操作——编排面只有 Agent + 用户命令（v1 保留）。
- Pandoc 3.x、git-bridge jar、JVM、TeX Live 变体制品均存在官方 linux-arm64 发行物，可入 stack 包（版本与 SHA256 锁定）。
- OHOS 无通用文件系统监听 API，本地同步采用轮询（防抖 + 可见性降频）方案，能耗在真机验收中评估。
- 模板 zip 体积为百 KB 级，随 HAP rawfile 分发不显著增加包体。
- bundleName 保留可延续安装与更新通道；显示名变更不影响签名与升级。
- 本机已有鸿蒙开发环境（DevEco Studio + 签名证书），构建与真机冒烟可本地完成。
- 许可边界：AMCL 自有代码 GPL-3.0-only → 转型后延续 GPL-3.0-only；ayakaleaf-pro AGPL-3.0、MongoDB SSPL——二进制经网盘/引擎内下载而非 HAP 内嵌的分发边界在发布前复核。
- 服务栈资源预算（v1 保留）：内存常驻 ≤ 2.5GB + 编译峰值 ≤ 1.5GB；磁盘 3-4GB（变体化后 cn/hs 更小）+ 可选 full。

## Open Questions

v1 保留：

1. **`loh` 命令可否由三方应用代为执行**：预期不可，US2 采用「引导 + 用户一条命令」设计；若后续引擎提供应用侧 API，可升级为全自动。
2. **VM 内自启动机制**：rc.local/profile 可用性待真机验证（D6 双轨兜底）。
3. ~~`pc` deviceType 支持~~ → **已闭置**：`pc` 不被 HMS SDK 接受（2026-11-12 实测，证据见 v1 tasks.md T002）。
4. **引擎快照是否有可编程入口**：预期无，US10 快照轨仅做指引。
5. **Agent Token 通道安全性**：共享文件夹内 token 明文可见性仅限本机用户；局域网（US13）与 MCP（US-G）开启时需额外访问控制设计。

v2 新增：

6. **ArkWeb 多脚本合并注入的长度上限与 CSP**：editor-synctex.js（923 行）已验证设计但未真机验证，再叠加 compile-errors/import-errors/pdf-reverse-sync 合并注入，`runJavaScript` 长度上限与 CSP 行为集中到真机验收（原 T039 扩展）确认；兜底为分次注入。
7. **OHOS 目录轮询能耗与持久授权范围**：DocumentViewPicker 持久化 URI 权限的实际有效期（重启/更新后是否失效）与轮询功耗需真机评估；失效兜底为绑定转异常态并引导重新授权。
8. **MCP 端点暴露面**：默认仅 VM 网络面可达；US13 局域网开启后 MCP 端点是否对局域网开放（默认不开放）需在 US13 实施时定案。
9. **US-K v2（独立轻量 HAP + EasyTier OHOS 原生移植）**：本期不实施，路线与工作量估算留待独立特性评审。
