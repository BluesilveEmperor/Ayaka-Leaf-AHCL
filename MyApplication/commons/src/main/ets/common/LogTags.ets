/**
 * LogTags.ets — 全项目日志 tag 单一来源（Single Source of Truth）
 *
 * 防碰撞 + 命名一致性。全项目所有 hilog.* / AppLogger.* 调用的 tag 应从这里取。
 *
 * ArkTS 严格模式约束：
 *   - 不能用 `as const` 字典 + `typeof X[keyof typeof X]` 组合
 *     （arkts-no-untyped-obj-literals + arkts-no-type-query）
 *   - 改用 class + static readonly 字段，每个字段是 string 字面量
 *
 * 使用：
 *   import { LogTags } from '../common/LogTags';
 *   AppLogger.info(LogTags.SVC_DOWNLOAD, 'task done');
 */
export class LogTags {
  // ---- Entry / Ability ----
  static readonly ENTRY_ABILITY:   string = 'EntryAbility';
  static readonly ENTRY_BACKUP:    string = 'EntryBackupAbility';

  // ---- Utils ----
  static readonly UTIL_SANDBOX:    string = 'SandboxProbe';
  static readonly UTIL_LOGGER:     string = 'AppLogger';
}
