# US0 依赖审计报告（T075）

> 产出物：删除清单 + 保留白名单 + 引用图谱（entry MC 页面/组件归类、commons/update/feature_system 对 MC 符号的引用点、tests 用例归属）。
> 本报告是 T076–T081 的执行依据；执行中如有偏差以编译结果为准并回写本报告。
> 审计日期：2026-12-07（分支 `transform/pcl-parity`，v1 基线 T001–T056 之后）。

## 1. 审计方法

- **依赖闭包 BFS**：自写脚本（import 解析：`entry/X` → entry/src/main/ets、`alias/X` → 模块根 + Index.ets 兜底、相对路径 normpath），从候选保留根出发计算传递闭包。脚本：`C:\Users\HW\AppData\Local\Temp\deveco\us0_audit*.py`（临时产物，不入库）。
- **MC 关键词 grep**：`minecraft|Modrinth|Forge|Fabric|LWJGL|MobileGl|mobilegl|GameAbility|glfw|openal|Mc[A-Z]|\.minecraft|modpack|jvm` 等族（大小写敏感 + 不敏感两组），按模块统计。
- **barrel 符号提取**：逐页面/组件提取 `import { … } from '<barrel>'` 的具体符号，定位真实耦合面。

## 2. 执行摘要（关键结论）

1. **commons/Index.ets barrel 全量导出污染闭包**：任何 `import {X} from 'commons'` 都会把整个 barrel（含 MC 工具文件 McVersionUtils/GameLogPaths/JvmArgumentTokens 等）拉入编译闭包。v1 七页面闭包显示 57 个 commons 文件，其中大部分为 barrel 污染而非真实使用。**T077 删除 commons 内 MC 文件时必须同步修剪 commons/Index.ets barrel，并以编译为验收。**
2. **下载原语可整体迁 commons**：`feature_core/download` 中除 DownloadTask.ets / McDownloader.ets / phases\* 外，全部文件仅依赖 commons + 彼此，无 MC 符号。唯一剥离点：DownloadHistory.ets 的 `fromTerminalTask`（参数为 MC 类 DownloadTask，唯一调用方是被删除的 DownloadTask.ets）。
3. **通用 chrome 组件基本干净**：AppTheme/ImmersiveTitleScaffold 等 9 件套仅依赖 commons + 本地组件。仅两处 MC 引用：LoaderCatalog（重度，MC 加载器徽章系统 → 删除，AppIcon 同步剥离徽章入口）、SemanticColors（轻度，3 个 mods 枚举色板 → 本地化剥离）。
4. **EntryAbility 混合 native bridge**：同时注册 DownloadNativeEngine（留用链）与 ForgeNativeBridge/setForgeNativeBridge（MC，删除）。entry/src/main/cpp 删除后 `setDownloadNativeEngine(null)` 兜底路径成立（DownloadManager 有纯 HTTP 回退）。
5. **`MyApplication/build-profile.json5` 未被 git 追踪**（.gitignore 排除），模板 `build-profile.json5.template` 被追踪——**所有构建配置改动必须双改**（本地文件 + 模板），否则他人检出构建必败。
6. **下载历史/活动日志链判定删除**：DownloadHistoryPage/ActivityLogPage/LogShareHistoryPage 闭包深挂 MC（McSessionSnapshot/GameArchiveIO/export 链/AI 诊断链），且其语义（MC 下载历史/会话日志分享）不属 AHCL。AppMessageStore/AppNotifier（轻量消息中心）保留，MessageCenterPage 保留。

## 3. 模块处置表

| 模块/目录 | 处置 | 依据 |
|---|---|---|
| `launch/` | **删除** | MC 启动器（LWJGL/JVM/图形档位 GraphicsProfileSpec 等），DevToolsPage 引用其 graphicsProfile* 段同步剥离 |
| `mods/` | **删除** | Modrinth/CurseForge/加载器识别（detectLoaderFromId/classifyVersion/ModSource/VersionChannel/DependencyType） |
| `gamecontrol/` | **删除** | MC 触控映射/手柄 |
| `account/` | **删除** | MC 离线账号/正版皮肤账号（Ayakaleaf 账号在 feature_ayakaleaf/localuser 独立实现） |
| `feature_core/` | **迁移后删除** | download 原语先迁 commons（T076），其余（version/modloader/export/MC download phases）删除 |
| `JavaApp/`、`JavaAudioServiceAgent/`、`JavaCpuAgent/` | **删除** | MC Java 侧代理 |
| `prebuilt/`（含 3 个 git 子模块 lwjgl3/lwjgl3_src、mobileglues/mg_src、mobilegl/src） | **删除** | MC 预构建；`.gitmodules` 同步清理（MyApplication/ 与仓库根两处） |
| `docker/` | **删除** | MC 环境容器 |
| `entry/src/main/cpp/` | **删除** | MC native（jvm/glfw/openal/input/relay native 等）；entry/build-profile.json5 的 externalNativeOptions 同步移除 |
| `commons/` | **修剪** | 保留基础设施；删除纯 MC 文件并修剪 barrel（见 §6.1） |
| `update/` | **保留清理** | 应用自更新链；清理 MC 命名残留（见 §6.2） |
| `feature_system/` | **修剪** | 删除 GameStorage/VulkanCapability；PreferenceManager 清理 MC 偏好键（见 §6.3） |
| `feature_ayakaleaf/` | **保留扩展** | v1 主体；StackDownload import 改 'commons' |
| `entry/src/main/ets/sideload/` | **保留** | 应用自更新安装链（hdc/bm 签名安装），AboutPage/SoftwareUpdatePage/SideloadUpdatePage 依赖 |
| `entry/tests`（根 tests/） | **按归属删除** | 见 §7 |
| `qa/` | **保留待核** | contracts/device 两目录，构建收口时核对引用后处置 |

## 4. T076 下载原语迁移集合（feature_core → commons）

### 4.1 迁移文件清单（12 个，保持类名与公开契约，仅包路径调整）

> **T076 执行记录（2026-12-07）**：
> ① 采用**复制式迁移**——12 文件复制入 `commons/src/main/ets/download/`，feature_core 原件保留至 T077 整体删除（避免 DownloadTask/McDownloader/phases 相对引用断裂的中间态）；entry 侧对 feature_core 的引用随 T077 删除 entry MC 文件时统一改线。
> ② commons 副本内 `from 'commons'` 自引用全部改写为相对路径（AppLogger→`../utils/AppLogger`、LOG_DOMAIN_DOWNLOAD/BMCLAPI_BASE→`../common/Constants`、formatBytes/formatSpeed/formatDurationMs→`../utils/PathUtils`、formatError→`../utils/ErrorFormat`、ledger*/Ledger*→`../utils/ActivityLedger`、writeEvidenceTextAtomicAsync→`../utils/EvidenceIo`、DistributionPolicy→`../common/DistributionPolicy`）。
> ③ DownloadHistory.ets 剥离 `buildHistoryRecordFromTask`（唯一 MC 耦合，全仓无调用方）与 `import DownloadTask`。
> ④ StackDownload/UpdateChecker/ChangelogService 改 import 'commons'；feature_ayakaleaf/update 的 oh-package.json5 移除 feature_core 依赖。
> ⑤ **entry/hvigorfile.ts 提前重写为最小形式**（原为 T079 范围）：其 afterNodeEvaluate 钩子（build-cpu-agent.py 等）在每次 hvigor sync 无条件执行且依赖 MC 预构建产物，阻塞任何模块编译，T076 编译关口无法绕过，故将 10 个 MC 插件全部移除（含 check-mobilegl-build-contract 挂载点——关键结论 2 的钩子就此消除）。
> ⑥ 验证：`devecocli build --modules commons` / `--modules feature_ayakaleaf update` 均 BUILD SUCCESSFUL。
> ⑦ 本机 devecocli 版本无 `check` 子命令，静态检查以模块编译（HarCompileArkTS）替代。
> ⑧ TaskActivityOwner 依赖的 ledger API 本就在 commons（ActivityLedger.ets，2400 行，MC 段较重），T076 仅改引用路径；其 MC 段（LedgerPart.MC_LATEST/JVM/mcDir 等）的清理由 T077/T081 按零残留 grep 收口评估——如保留需在零残留清单中豁免或做 MC 段剥离手术。

| 文件 | 关键公开符号（留用方实际引用） | 迁移注意 |
|---|---|---|
| `download/DownloadManager.ets` | `DownloadManager`、`DownloadFileSpec`、`DownloadTaskSpec`、`DownloadTaskView`、`DownloadFailure`、`DownloadError`、`DownloadProgressEvent`、`DownloadCompleteEvent`、`DownloadNativeEngine`、`NativeFetchTextResult`、`NativeTaskInfo`、`setDownloadNativeEngine`、`setRelayNativeBridge`、`RelayNativeBridge`、`RelayStatsNative`、`AuthorizedTransferPolicy`、`TransferProbeResult`、`FetchTextRichResult`、`DownloadCheck` | formatBytes/formatSpeed 本就 re-export 自 commons，迁移后删 re-export |
| `download/SharedDownloadCoordinator.ets` | （内部） | 随 DownloadManager |
| `download/ProcessActivityCoordinator.ets` | （内部） | 随 DownloadManager |
| `download/UnifiedDownloadTask.ets` | `UnifiedTaskView`、`UnifiedTaskState`、`TaskCategory`、`UnifiedDownloadAdapter`、`TaskRetryStrategy`、`stateLabel`、`categoryLabel`、`aggregateProgress`、`isInProgressState`、`isActiveState`、`DownloadStateModel`? | DownloadStateModel 若定义于此一并迁；被 phases 引用部分裁剪 |
| `download/DownloadTaskRegistry.ets` | `DownloadTaskRegistry`、`getDownloadTaskRegistry`、`RegistryListener` | |
| `download/TaskActivityOwner.ets` | `getTaskActivityOwner`、`reserveTaskActivityId`、`BusinessActivity`、`BusinessActivityResult`、`ActivityStatus` | 依赖 DownloadHistory（迁） |
| `download/DownloadHistory.ets` | `getDownloadHistoryStore`、`ActivityCategory`、`ActivityRecord`、`DownloadHistoryRecord`、`ActivityStatus` | **剥离 `fromTerminalTask`（唯一 MC 耦合，参数 DownloadTask；唯一调用方 DownloadTask.ets 随 feature_core 删除）** |
| `download/NetworkDiagnostics.ets` | `runNetworkDiagnostics`、`NetworkReport`、`NetworkProbe`、`ProbeStatus`、`NetworkVerdict` | NetworkDiagnosticsSheet 保留时随迁 |
| `download/SourceProber.ets` | （SourceProber） | 依赖 RelayClient |
| `download/RelayClient.ets` | `getRelayClient` | |
| `download/RelayNativeBridge.ets` | `RelayNativeBridge` 类型定义（部分在 DownloadManager.ets） | native 引擎删除后 `setRelayNativeBridge(null)` 兜底 |
| `download/PhaseRunner.ets` | （PhaseRunner，UnifiedDownloadTask 用） | 通用任务阶段执行器，非 MC phases |

### 4.2 不迁移（留在 feature_core，随 T077 删除）

- `DownloadTask.ets`（MC 重度：McDownloader/ModLoaderManager/phases/VersionInstallLease）
- `McDownloader.ets`（MC 源路由）
- `phases/`（AssetsPhase/ClientPhase/LibrariesPhase/MergePhase/ModloaderPhase/PreparePhase/DownloadFlowState——MC 版本安装五阶段；`DownloadPhase`/`PhaseDetailModel`/`FailedFileBrief` 符号源于此链）
- `feature_core/src/main/ets/{version,modloader,export,…}` 全部
- `feature_core/Index.ets` barrel（其 download re-export 行在迁移后指向 commons 或直接随模块删除）

### 4.3 留用方 → 所需符号矩阵（迁移验收 = 以下引用全部改为 'commons' 且编译通过）

| 留用方 | 需要 |
|---|---|
| `feature_ayakaleaf/StackDownload.ets` | DownloadManager, DownloadFileSpec, DownloadTaskSpec, DownloadTaskView |
| `update/UpdateChecker.ets` | DownloadManager, DownloadFailure |
| `update/ChangelogService.ets` | DownloadManager |
| `entry/EntryAbility.ets` | setRelayNativeBridge, RelayStatsNative, RelayNativeBridge, DownloadManager, getTaskActivityOwner, setDownloadNativeEngine, DownloadNativeEngine, NativeFetchTextResult, NativeTaskInfo, DownloadTaskSpec, DownloadProgressEvent, DownloadCompleteEvent（**setForgeNativeBridge/ForgeNativeBridge 为 MC，删除调用**） |
| `entry/sideload/*` | DownloadFailure, DownloadTaskRegistry, UnifiedDownloadAdapter, UnifiedTaskView, UnifiedTaskState, TaskCategory, TaskRetryStrategy, AuthorizedTransferPolicy, DownloadManager, DownloadTaskView, DownloadFileSpec |
| `entry/pages/SoftwareUpdatePage.ets` | getDownloadTaskRegistry, TaskCategory |
| `entry/pages/DevToolsPage.ets` | DownloadManager, DownloadTaskView, formatBytes, formatSpeed |
| `entry/components/DownloadTaskSnapshot.ets`（若保留） | UnifiedTaskView, UnifiedTaskState, isInProgressState, aggregateProgress |
| `entry/components/DownloadTasksSheet.ets`、`TaskCard.ets`、`TaskDetailView.ets`（若保留） | DownloadTaskRegistry/RegistryListener/getDownloadTaskRegistry, UnifiedTaskView, UnifiedTaskState, TaskCategory, stateLabel, ActivityCategory, isActiveState（**TaskDetailView 的 McVersionTask 引用删除**） |
| `entry/components/NetworkDiagnosticsSheet.ets`（若保留） | runNetworkDiagnostics, NetworkReport, NetworkProbe, ProbeStatus, NetworkVerdict |
| `entry/components/AddAccountSheet/AccountListSheet/GameArchiveIO` 等 | **属删除族**（MC 账号/存档），不参与验收 |

### 4.4 oh-package 依赖调整（T076 一并完成）

- `feature_ayakaleaf/oh-package.json5`：dependencies 移除 `feature_core`（保留 commons）。
- `update/oh-package.json5`：同上。
- `entry/oh-package.json5`：`feature_core` 条目在 T077（entry 引用全部消除后）移除。

## 5. entry 页面/组件归类

### 5.1 页面处置

**保留（v1 Ayakaleaf 七页 + 门禁）**：`pages/ayakaleaf/`（AyakaleafServicePage/WorkbenchPage/SettingsPage/AccountPage/BackupPage/GuidePage/GatePage）。

**保留（通用页，挂入新 IA 设置分组）**：AboutPage、ChangelogPage、SoftwareUpdatePage、SideloadUpdatePage、FeedbackPage、MessageCenterPage、LocalPolicyPage、SponsorPage、DocWebPage、DevToolsPage（剥离 launch graphicsProfile 段）。

**删除（MC 语义页）**：Index.ets（重建）、HomeTab/DownloadTab/SettingsCatalog、McGamePage、ModBrowsePage、GameExportPage、RenderPage、VulkanPage、InputProbePage、LayoutEditorPage、LayoutListPage、VersionSettingsPage、DownloadHistoryPage、ActivityLogPage、LogShareHistoryPage、DesktopDeveloperToolsPage（LogShare MC 链）、SkinPage 等其余 MC 页面（以 main_pages.json 23 项逐一对照，未列入保留者皆删）。

### 5.2 组件处置

**保留（通用 chrome，白名单）**：AppIcon（剥离 LoaderCatalog 徽章入口）、AppRoundIconButton、AppTheme、AppTitleAction、DockLightMaterial、ImmersiveLightRuntime、ImmersiveTitleScaffold、SettingsPrimitives、SemanticColors（剥离 mods 枚举色板段）、WebHostView、AppMessageStore、AppNotifier、UpdateDialog、UpdateDialogLayout、UpdatePromptPresenter、UpdateReminderPolicy、MarkdownView、RemoteImage、MarqueeText、UiMotion、MotionSection、SheetPageMotion、AyakaleafWeb。

**保留（更新链）**：SideloadUpdateContent、UpdateDialogLayout 等更新族组件。

**清理或删除（MC 耦合组件）**：
- `LoaderCatalog.ets` → **删除**（MC 加载器徽章系统，mods 依赖 5 符号 ×30+ 处）；AppIcon 的 loader 徽章 API 同步删除。
- `InstalledResourcesSheet`、`VersionConfigPanel`、`VersionInstallOptions`、`VersionManagerSheet`、`VersionDownloadRows`、`ModUpdateCoordinator`、`GameExportSheet`、`GameArchiveIO`、`McSessionSnapshot`、`SkinCapeDetailSheet`、`Mod*`、`Layout*`、`Touch*`、`Skin*`、`Version*`、`Game*`、`Loader*`、`InstalledResource*`、`AccountListSheet`、`AddAccountSheet`、`DownloadFab`、`DownloadPhaseCard`、`DownloadSheet`（DownloadPhase=MC phases）、`Export*`、`CrashLogUploader`、`LogShare*`、`Evidence*`、`AiAnalysisService`、`AiDiagnostic*`、`AiReportStore`、`ActivityEvidenceService`、`ActivityShareSheet`、`ActivityLogModel` 等 → **删除**。
- `NetworkDiagnosticsSheet`、`DownloadTaskSnapshot`、`DownloadTasksSheet`、`TaskCard`、`TaskDetailView`、`PreLaunchCheckSheet`、`TaskCard` → 按新 IA 需要取舍：**建议保留 TaskCard/DownloadTasksSheet/NetworkDiagnosticsSheet**（通用任务卡/任务列表面板/网络诊断，符号均来自 §4.1 迁移集），**删除 PreLaunchCheckSheet/TaskDetailView**（MC 启动前检查/MC 版本任务详情）。最终以 T078 IA 需要定案，不阻塞 T077。

**services/export/gameability/launcherskill/sideload/runtime**：
- `sideload/` 保留（§3）；`runtime/MessageDestination.ets` 保留（MessageCenterPage 用）；`runtime/` 其余（GameRunAdmission/JdkSlotIdentity/AppJdkUpdatePlanRuntime 等 MC 运行时）删除。
- `export/`、`gameability/`、`devtools/NativeProbeRegistry`（native 探针，cpp 删除后失效）删除；`devtools/ProbeRegistryModel` 随 DevToolsPage 取舍。
- `launcherskill/`（LauncherSkillBus/SettingsSkillValues/小艺 skill 总线）：**保留但清理 MC skill 处理器**（EvidenceChoiceResult/LibraryResult/UpdatePackageSelection 中 MC 语义删除；skill 通道本身是系统能力，Settings 页语音入口用）。
- `EntryAbility.ets`：重写（保留 WindowStage 加载 + 更新检查 + DownloadNativeEngine/Relay 注册位 + MessageCenter；删 GameAbility/:game/native bridge MC 段）。

## 6. commons / update / feature_system 的 MC 符号引用点

### 6.1 commons（38 文件命中，分级）

- **删除（纯 MC 工具）**：`utils/McVersionUtils.ets`、`utils/GameLogPaths.ets`、`utils/JvmArgumentTokens.ets`、`utils/SessionEvidence.ets`、`utils/SessionCapture.ets`、`utils/SessionEnvironment.ets`、`utils/SessionRetention.ets`、`utils/EvidenceTypes.ets`、`utils/EvidenceIo.ets`、`utils/EvidencePresentation.ets`、`utils/EvidenceExcerpt.ets`、`utils/EvidenceExportSnapshot.ets`、`utils/DiagnosticBundle.ets`、`utils/ActivityLedger.ets`、`utils/LogErrorSignal.ets`、`utils/LogNoiseFilter.ets`、`utils/LogExportBudget.ets`、`utils/LogExport.ets`、`utils/LogEvent.ets`、`utils/GameLanguages.ets`、`utils/FontconfigUtils.ets`（MC 字体配置）、`common/GameResolutionPolicy.ets`、`utils/InstancePaths.ets`（.minecraft 路径）——**逐个以「真实引用者是否在保留闭包」复核后删**；barrel 同步修剪。
- **清理引用（文件保留）**：`common/Constants.ets`（72 命中：MC 常量段删除，APP_VERSION/URL 族保留）、`common/IconCatalog.ets`（MC 图标名清理）、`common/LogTags.ets`（MC 日志域清理）、`common/Theme.ets`、`common/ProductIdentity.ets`（品牌常量 → T080）、`utils/AppLogger.ets`（MC 域引用清理）、`utils/ActivityStorage.ets`、`utils/Redact.ets`、`utils/PathUtils.ets`、`utils/PreferenceSnapshot.ets`、`utils/SandboxProbe.ets`、`utils/FileUtils.ets`、`common/ChineseVariant.ets`、`common/device/HostCpuInfo.ets`、`utils/Base64Util.ets`、`common/RemoteImageCache.ets`。
- **豁免（命中为注释/通用词）**：`common/DistributionPolicy.ets`、`common/DockLight.ets`、`common/Errors.ets`、`common/ImmersiveLight.ets`、`common/SheetSizes.ets`、`common/RemoteImagePolicy.ets`、`common/RuntimeRequirementPolicy.ets`、`common/DiagnosticPolicy.ets`、`types/AppUpdateCompletion.ets`、`utils/AtomicFileWriter.ets`、`utils/ErrorFormat.ets`、`utils/LayoutStorageBudget.ets`、`utils/OwnerLayout*.ets`、`utils/PlatformEventIdentity.ets`、`utils/ProcessPreferences.ets`、`common/device/DeviceProfile.ets`、`utils/ProcessPreferences.ets` 等——收口 grep 时逐条确认。

### 6.2 update（7 文件命中，全部保留清理）

AppArtifactReceiptResolver、AppUpdatePolicy、ChangelogService、ChangelogTypes、GitHubUpdateAssetResolver、SideloadTransactionPolicy、UpdateChecker——命中为 AMCL 命名/注释/MC 资产名回退逻辑，**T080 品牌线统一清理**，无删除。

### 6.3 feature_system（8 文件命中）

- **删除**：`GameStorage.ets`（90 命中，MC 存储面板）、`VulkanCapability.ets`（MC 图形能力）。
- **清理**：`PreferenceManager.ets`（183 命中：MC 偏好键族删除，保留通用偏好管道 + Ayakaleaf/更新/设置键）、`PhoneStorageProbe.ets`、`StorageProbe.ets`（MC 路径引用清理，探针本体保留）、`AlbumSaver.ets`、`HapticUtil.ets`、`SystemNativeBridge.ets`（native 接口引用随 cpp 删除清理）。

## 7. tests 用例归属（MyApplication/tests/，40 目录）

- **删除（MC 专属，37）**：runtime-*（21）、mobilegl-*（3）、java-midi/java-sound/java-sound-ports/javasound-callbacks/openjdk-upstream（5）、jdk-probe、gl4es-draw、graphics-semantics、game-dialog、game-options、export-pipeline、offline-account、zstd-jni、host。
- **保留评估（3）**：`download-system`（下载引擎 native 用例集——native 引擎随 cpp 删除后降级纯 HTTP 路径，测试资产保留至 T081 编译验证后定去留）、`remote-image-cache`（RemoteImage 保留，随迁）、`runtime-install` 归入 runtime-* 删除。
- `qa/contracts`、`qa/device`：保留待 T079/T081 构建收口时核对引用链后处置。

## 8. 构建体系清理清单（T077/T079 执行）

1. `MyApplication/build-profile.json5` **与** `build-profile.json5.template` 双改：modules 移除 launch/mods/gamecontrol/account/feature_core/JavaApp/JavaAudioServiceAgent/JavaCpuAgent；`entry/build-profile.json5` 移除 externalNativeOptions（cpp）。
2. 根 `MyApplication/hvigorfile.ts`：保留 systemGraphicsBootstrap 插件（`scripts/graphics-bootstrap-contract.mjs`，T079 评估保留——非 MC）。
3. `entry/hvigorfile.ts`（~400 行）：删除 stageSherpaRuntime/syncPrebuiltJars/buildAmclLauncher/native/Java 钩子任务与 TARGET 钩子挂载。
4. `scripts/`：删除 MC 脚本（build-lwjgl*.py、check-mobilegl-build-contract.mjs、check-desktop-build-contract.mjs 等 ~150 中 MC 族），保留 probe-ui.py、graphics-bootstrap-contract.mjs、通用构建脚本。
5. `.gitmodules` 双处（MyApplication/ 与仓库根）清理 prebuilt 子模块；`git rm --cached` 子模块。
6. `config/products.json`：收敛产品（保留 desktop/sideload 链，universal family 随 deviceTypes 定格复核）。
7. `entry/src/main/module.json5`：删 GameAbility/:game 进程、amcl-launcher skillProfiles、MC 权限。
8. `main_pages.json` 按 §5.1 重写；`resources/base/profile/` 下 MC profile 清理。
9. `deps.lock`/`DEPENDENCY_INPUTS.json`/`gate0-evidence.lock` 按删减后状态重生成。
10. `entry/oh-package.json5` 移除 libentry.so/account/gamecontrol/mods/launch/feature_core 依赖。

## 9. 零残留 grep 关键词清单（T081/T110 验收用）

大小写敏感词族：`minecraft|Modrinth|CurseForge|NeoForge|Quilt|Fabric|Forge|LWJGL|MobileGl|mobilegl|GameAbility|glfw|GLFW|openal|OpenAL|McVersion|McDownloader|McSession|modpack|ModPack|\.minecraft`；模块名族：`from 'launch'|from 'mods'|from 'gamecontrol'|from 'account'|from 'feature_core'`（T076 后）。

**豁免**：`spec/`（历史记录）、`.git/`、`docs/us0-decouple-audit.md`（本报告自身）、git 历史、PCL 参考资源路径（`Ayaka-Leaf-PCL`）。残留即修或在本报告清单化豁免。

**T081 收口豁免清单（2026-12-08 验证，大小写敏感词族命中 13 处，全部落位于下列豁免类）**：

1. **磁盘/序列化契约（不可重命名）**：EvidenceTypes 枚举序列化值（`MINECRAFT_MAIN='minecraft-main'`、`MOBILEGLUES='mobileglues'` 等）；SessionEvidence `legacyMapping_` 与 SessionCapture 采集计划字面量（`renderer/mobileglues.log`、`/MG/latest.log`）；DownloadHistory `MODPACK` kind（`'modpack'`）与历史记录 loaderTag（`' Forge'`/`' Fabric'`）；PreferenceManager settings.json 契约键（`'mcVersion'` 等 `LAUNCHER_FIELD_DEFAULTS` 骨架）；ActivityLedger / DiagnosticBundle 诊断账本字段（`mcVersion`/`gameVersionId`）。
2. **转型叙述（有意保留）**：README / README.en、ahcl/changelog.json、ahcl/update.json、MyApplication/README.md、entry/hvigorfile.ts、third-party-notices/README.md 中的「从 MC 启动器转型」说明。
3. **工具历史快照兼容**：tools/dependency-inputs.mjs 识别旧布局的 `prebuilt|lwjgl-stack-backfill` 正则（小写不中关键词表）。
4. **大小写不敏感扫描的 false positive**：`forget`/`fire-and-forget` 含 `forge`、`fabricating` 含 `fabric`、cacert.pem 的 base64 行。

T081 构建收口结果：五模块（entry/commons/feature_ayakaleaf/feature_system/update）与 desktop 产品全量构建均通过；desktop HAP 4.37 MB（AMCL 基线随包携带 entry/libs 62.3 MB git blob / 磁盘 75.2 MB 的 MC 原生运行时 .so，已整体移除）。

**T110 零残留最终收口记录（2026-12-09，spec-verify Phase 5）**：

- 复核方法：Python 全仓扫描（`C:\Users\HW\AppData\Local\Temp\deveco\t110_zero_residue_scan.py`），关键词 = §9 大小写敏感词族 + 模块名族（单双引号双形态）；豁免 `spec/`、`.git/`、`.hvigor/`、`oh_modules/`、`node_modules/`、`build/`、`node_modules`、本报告自身；文本扩展名白名单 + 二进制（含 `\x00`）跳过 + 8MB 上限。扫描文本文件 320 个。
- **MyApplication 构建闭包内命中全部落位于 T081 豁免清单，零未豁免残留**：DownloadHistory（`'modpack'` kind / `' Forge'`·`' Fabric'` loaderTag，豁免类 1）、EvidenceTypes 序列化枚举值（豁免类 1）、SessionCapture/SessionEvidence mobileglues 采集计划字面量（豁免类 1）、entry/hvigorfile.ts 转型注释（豁免类 2）、third-party-notices/README.md（豁免类 2）。模块名族（from 'launch'|'mods'|'gamecontrol'|'account'|'feature_core'）零命中。
- **仓库级历史分发数据清单化豁免（新增豁免类 5）**：根 `changelog.json`（240,479 B，v1 AMCL 1.x 完整历史更新日志，含 MC 时代各版本发布记录）、根 `update.json`（7,922 B，与 `updates/sideload/stable.json` SHA256 逐字节相同的 sideload 更新通道分发数据副本）、`updates/sideload/stable.json`、`updates/v2/sideload/stable.json`——均为 AMCL 时代对外发布的历史分发记录，**不在应用构建闭包内**（不进 HAP），改写将破坏历史真实性与存量旧版本（1.x）的更新通道兼容，按 §9「残留即修或清单化豁免」规则豁免。
- **HAP 产物体积对比归档**（AHCL 2.0.0，desktop 产品，未签名）：`entry-desktop-unsigned.hap` = **2,505,034 bytes（2.39 MiB）**，较 T081 收口记录 4.37 MB（约 4,580,000 B 量级）继续下降，较 AMCL 基线（随包携带磁盘 75.2 MB 的 MC 原生运行时 .so + LWJGL/JDK 预构建）为净减；`entry-default-unsigned.hap` = 5,713,487 bytes。HAP 内无任何 MC 原生库/Java 预构建/JDK 资产。
- T072 全量构建：BUILD SUCCESSFUL（hvigor，1 次通过）；签名未配置回退 unsigned，与 T062 行为一致不硬失败。

## 10. 风险与注意事项

- **barrel 修剪顺序**：先 T076 迁移（feature_core barrel 仍完整可用），再 T077 删模块 + 修剪 commons/update/feature_system barrel，每步 `devecocli check arkts` + 增量编译验收。
- **DownloadHistory 契约变化**：`fromTerminalTask` 删除属公开面收缩，保留代码无调用（唯一调用方在删除集），无兼容层需要。
- **EntryAbility native 引擎**：native/JVM 域删除后不再注入下载引擎与 relay bridge（EntryAbility 已无任何 native/Java 桥接，见其文件头说明）；下载发起将抛 `DownloadNativeEngine 未注入`，属 Phase B+（Ayakaleaf 服务面重建）范围，US0 构建收口不处理。
- **build-profile 双改**：见 §2.5，遗漏模板即隐性破坏他人构建。
- **LoaderCatalog 删除的连带**：AppIcon 的 loader 徽章 API、SemanticColors 的 mods 枚举段、LoaderCatalog 的 VANILLA_CAT 缓存全部属 MC 展示层，删除后以编译 + 保留页面渲染探针验收。
