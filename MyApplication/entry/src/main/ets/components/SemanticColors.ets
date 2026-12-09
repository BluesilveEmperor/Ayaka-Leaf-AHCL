/**
 * SemanticColors.ets — 语义化配色单一事实源
 *
 * 呈现颜色遵循父层主题快照：操作文字与焦点独立于按钮填充，状态小字独立于进度填充。
 * 本域不读取主题偏好，不改变原事件或任务生命周期；资源类别与第三方品牌保持独立。
 *
 * AHCL 化（US0）后只保留与模块解耦的语义色：
 *   - SemanticTone        配套色对（前景文字色 + 浅背景色）
 *   - changelogTone       更新日志条目分类 badge 色
 * 原模组生态三族（ModSource 品牌色 / VersionChannel 通道色 / DependencyType 依赖色）
 * 随 mods HAR 一并移除。
 */

import { ThemeColors } from 'commons';

/** 一对配套色：前景文字色 + 浅背景色 */
export interface SemanticTone {
  color: ResourceColor;
  bg: ResourceColor;
}

// ============================================================================
//  更新日志分类（changelog entry type）色
// ============================================================================

/**
 * 更新日志条目分类 badge 色。type 词表见 `update` HAR 的 ChangelogTypes.ets
 * （与 AMCL-web/web/src/changelog/parse.js 的 CATEGORY_ORDER 一一对应）。
 *
 * 配色刻意与网页 /changelog 的分类色**语义对齐**（头条粉 / 新增蓝 / 优化绿 /
 * 重构紫 / 修复靛 / 注意黄），这样同一条更新在网页和 App 里是同一个颜色印象。
 * 六个分类必须互相可区分：头条不能也用主色蓝，否则和"新增"糊在一起。
 *
 * 未知 type → 走 notice（黄），与解析层「未知归 notice」的规则保持一致。
 */
export function changelogTone(type: string, theme: ThemeColors): SemanticTone {
  switch (type) {
    case 'highlight':  return { color: theme.taskRpackPink,    bg: theme.taskRpackBg };
    case 'added':      return { color: theme.actionText,          bg: theme.primaryLight };
    case 'improved':   return { color: theme.successText,          bg: theme.successBg };
    case 'refactored': return { color: theme.taskModPurple,    bg: theme.taskModBg };
    case 'fixed':      return { color: theme.taskShaderIndigo, bg: theme.taskShaderBg };
    default:           return { color: theme.warningText,          bg: theme.warningBg };
  }
}
