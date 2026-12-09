import { hapTasks } from '@ohos/hvigor-ohos-plugin';

/**
 * US0 转型（T076/T079）：移除全部 MC 构建钩子。
 *
 * 原 entry/hvigorfile.ts 挂载了 10 个 MC 插件（stageSherpaRuntime /
 * prepareAudioServiceAgent / diagnosticProfile / desktopManifest /
 * prepareProductArtifact（含渲染栈构建门禁）/ prepareModernRenderSlot /
 * checkSdl3LaunchContract / syncPrebuiltJars / buildAmclLauncher），其中
 * afterNodeEvaluate 钩子在每次 hvigor sync 无条件执行并依赖 MC 预构建产物，
 * 阻塞任何模块编译。AHCL 为纯 ArkTS 应用，无 native/Java/LWJGL 构建链，
 * 仅保留内置 hapTasks。构建契约校验由 T079/T081 的收口脚本承担。
 */
export default {
  system: hapTasks, /* Built-in plugin of Hvigor. It cannot be modified. */
  plugins: [],
};
