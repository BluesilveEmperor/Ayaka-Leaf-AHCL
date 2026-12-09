/**
 * SystemNativeBridge.ets — system 域 native 桥（三层架构 · 控制反转）。
 *
 * feature_system 抽成 HAR 后不直接依赖任何 native 库；由持有 native 的宿主
 * （HAP）在启动时注入实现。当前仅涉及存储路径 native 探针。
 * 未注入时调用方各自兜底（StorageProbe 系列均有 try/catch 降级）。
 */
export interface SystemNativeBridge {
  /** native 侧文件读写探针，返回可读报告。 */
  probeNativePath(probeDir: string): string;
}

let g_sysNative: SystemNativeBridge | null = null;

/** 由持有 native 实现的宿主在启动时注入 system native 实现；传 null 卸载。 */
export function setSystemNativeBridge(b: SystemNativeBridge | null): void {
  g_sysNative = b;
}

/** 取已注入的 system native 桥；未注入即抛（调用方各自 try/catch 兜底）。 */
export function systemNative(): SystemNativeBridge {
  if (!g_sysNative) {
    throw new Error('SystemNativeBridge 未注入 — 须在启动期调用 setSystemNativeBridge()');
  }
  return g_sysNative;
}
