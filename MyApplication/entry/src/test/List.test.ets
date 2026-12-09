// AHCL 化（US0/T077）后 entry 单测收敛：只保留与已删 MC 域解耦的纯逻辑测试。
// 原六十余套 MC 生态用例（模组/账户/启动/渲染后端/键鼠/导出等）随对应模块一并移除。
import base64UtilTest from './Base64Util.test';
import logExportBudgetTest from './LogExportBudget.test';
import pathUtilsTest from './PathUtils.test';
import preferenceSnapshotTest from './PreferenceSnapshot.test';
import productIdentityTest from './ProductIdentity.test';
import redactTest from './Redact.test';
import updateCheckPolicyTest from './UpdateCheckPolicy.test';

export default function testsuite() {
  // 加密 + 共享工具
  base64UtilTest();
  pathUtilsTest();

  // 日志脱敏（LOG-P0-2）与导出配额（日志系统重构 P5）
  redactTest();
  logExportBudgetTest();

  // 偏好快照与产品身份 banner 纯函数层
  preferenceSnapshotTest();
  productIdentityTest();

  // 自动检查与用户「稍后」是两只独立时钟；红点不随弹窗延后而清除。
  updateCheckPolicyTest();
}
