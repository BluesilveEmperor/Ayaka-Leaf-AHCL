/**
 * feature_ayakaleaf HAR 公共 API 入口（barrel）。
 *
 * 本模块承载「AMCL 在鸿蒙电脑上本地托管 ayakaleaf-pro 服务栈」的全部业务能力：
 * 共享文件夹通道、端点发现、Host Agent 客户端、设置与状态机、账号联动、
 * Pro 功能开关。UI 在 entry 的 pages/ayakaleaf/ 下，只消费本入口导出的 API。
 *
 * 依赖边界：仅 commons + feature_core。**不依赖** launch/mods/account/feature_system
 * ——MC 的启动链路与本特性无关，互相不引用才能保证本特性出问题时 MC 零影响。
 *
 * VM 侧组件（install.sh / agent.js / nginx 配置）不以代码形式进入本模块，
 * 而是作为 rawfile 资源随 HAP 分发，由 AyakaleafService 写入共享文件夹。
 */

// ---- 数据契约 ----
export * from './src/main/ets/agent/AgentModels';

// ---- 共享文件夹与端点发现 ----
export * from './src/main/ets/engine/ShareChannel';
export * from './src/main/ets/engine/EndpointDiscovery';
export * from './src/main/ets/engine/EngineGuide';

// ---- 机密存储 ----
export * from './src/main/ets/crypto/SecretBox';

// ---- Agent 客户端 ----
export * from './src/main/ets/agent/AgentClient';

// ---- 设置与状态 ----
export * from './src/main/ets/service/AyakaleafSettings';
export * from './src/main/ets/service/AyakaleafStatus';
export * from './src/main/ets/service/FeatureEnvironment';
export * from './src/main/ets/service/AyakaleafLanguages';

// ---- 主题档案（四色 + 明暗持久化与广播，US-I） ----
export * from './src/main/ets/theme/ThemeProfile';

// ---- 本地账号（门禁） ----
export * from './src/main/ets/localuser/PasswordHasher';
export * from './src/main/ets/localuser/LocalUser';
export * from './src/main/ets/localuser/LocalUserStore';

// ---- 服务端账号联动（自动开户 / 登录 / 改密 / 删号） ----
export * from './src/main/ets/account/OverleafAccountService';

// ---- 内置中文模板库（清单校验 / 一键新建） ----
export * from './src/main/ets/templates/TemplateLibrary';

// ---- 本地文件夹双向同步（绑定 / 目录授权 / 索引持久化，US-F） ----
export * from './src/main/ets/sync/FolderSyncBinding';

// ---- 本地文件夹双向同步引擎（双循环 / 三方比对 / 冲突保留，US-F） ----
export * from './src/main/ets/sync/FolderSyncEngine';

// ---- 宏包面板（tlmgr 任务编排，US-D） ----
export * from './src/main/ets/packages/PackageManager';

// ---- 远程协作邀请码（base31 + 校验位，US15 / T068） ----
export * from './src/main/ets/collab/InviteCode';

// ---- 「仅加入协作」精简模式编排（US-K v1 / T108） ----
export * from './src/main/ets/collab/CollabJoinService';

// ---- 服务栈门面（引导件部署 / 探活 / 启停编排） ----
export * from './src/main/ets/service/AyakaleafService';

// ---- 分发清单与下载 ----
export * from './src/main/ets/service/StackManifest';
export * from './src/main/ets/service/StackDownload';
