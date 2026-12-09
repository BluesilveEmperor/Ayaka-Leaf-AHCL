#!/usr/bin/env node
/**
 * test-variant-guards.mjs — 变体守卫的回归用例（T107 / US-J / FR-052）。
 *
 * 覆盖安装期双向校验防线（agent.js）：
 *   - checkVariantMatches：清单 variant 与应用所选（bootstrap/settings.json 的
 *     stack.variant）不符 → 抛错中止安装；匹配 / 旧清单（无 variant 字段按 full）/
 *     旧版应用（bootstrap 无 stack 段不校验）→ 放行。
 *   - manifestVariantOf：doInstall 落盘 stack-version.json 的 variant 取值
 *     （显式值 / 缺字段回退 full）。
 *
 * 做法是从 agent.js 原文按函数名截取这两个声明，放进 node:vm 的受控沙箱执行——
 * agent.js 是常驻 HTTP 服务脚本，不能直接 require（顶层就会初始化文件系统并起服务）。
 * 函数改名或签名变化时本测试会 loudly fail，提示同步维护。
 *
 * 用法：node tools/ayakaleaf-stack/test-variant-guards.mjs（失败退出码 1，可挂 CI）。
 */
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import vm from 'node:vm';

const here = dirname(fileURLToPath(import.meta.url));
const agentPath = join(here, '../../MyApplication/entry/src/main/resources/rawfile/ayakaleaf/vm/agent.js');
const source = readFileSync(agentPath, 'utf8');

/** 按花括号配对截取 `function <name>(...) {...}` 的完整声明。 */
function extractFn(name) {
  const marker = `function ${name}(`;
  const start = source.indexOf(marker);
  if (start < 0) throw new Error(`agent.js 里找不到 ${name}（改函数名要同步更新本测试）`);
  let depth = 0;
  let i = source.indexOf('{', start);
  for (; i < source.length; i++) {
    const ch = source[i];
    if (ch === '{') depth++;
    else if (ch === '}') {
      depth--;
      if (depth === 0) return source.slice(start, i + 1);
    }
  }
  throw new Error(`${name} 的函数体截取失败：花括号不配对`);
}

/** 在受控沙箱里执行提取出的守卫函数；bootstrapSettings 模拟 bootstrap/settings.json。 */
function makeGuards(bootstrapSettings) {
  const sandbox = { readBootstrapSettings: () => bootstrapSettings };
  vm.createContext(sandbox);
  vm.runInContext(`${extractFn('manifestVariantOf')}\n${extractFn('checkVariantMatches')}`, sandbox);
  return sandbox;
}

let failed = 0;
function check(label, fn) {
  try {
    fn();
    console.log(`ok   ${label}`);
  } catch (e) {
    failed++;
    console.error(`FAIL ${label}: ${e.message}`);
  }
}

function expectAbort(label, settings, manifest) {
  check(label, () => {
    try {
      makeGuards(settings).checkVariantMatches(manifest);
    } catch (e) {
      // 「变体不匹配」才是预期的中止；其它错误照样算用例失败。
      if (String(e.message).includes('变体不匹配')) return;
      throw e;
    }
    throw new Error('未按预期中止安装');
  });
}

function expectPass(label, settings, manifest) {
  check(label, () => {
    makeGuards(settings).checkVariantMatches(manifest);
  });
}

const SELECTED_FULL = { stack: { variant: 'full' } };

// ---- 错配拦截（T107 验收用例：清单 variant 与所选不符 → 安装中止） ----
expectAbort('错配拦截：清单 cn vs 所选 full → 中止', SELECTED_FULL, { variant: 'cn', stackVersion: '1' });
expectAbort('错配拦截：清单 hs vs 所选 full → 中止', SELECTED_FULL, { variant: 'hs', stackVersion: '1' });
expectAbort('错配拦截：清单 full vs 所选 cn → 中止', { stack: { variant: 'cn' } }, { variant: 'full', stackVersion: '1' });

// ---- 匹配放行 ----
expectPass('匹配放行：清单 full vs 所选 full', SELECTED_FULL, { variant: 'full', stackVersion: '1' });
expectPass('匹配放行：清单 cn vs 所选 cn', { stack: { variant: 'cn' } }, { variant: 'cn', stackVersion: '1' });
expectPass('匹配放行：清单 hs vs 所选 hs', { stack: { variant: 'hs' } }, { variant: 'hs', stackVersion: '1' });

// ---- 旧物兼容：T105 之前的清单没有 variant 字段，事实上的 full ----
expectPass('旧清单无 variant 字段 vs 所选 full → 放行', SELECTED_FULL, { stackVersion: '1' });

// ---- 旧物兼容：旧版应用下发的 bootstrap 没有 stack 段 → 不校验放行 ----
expectPass('旧 bootstrap 无 stack 段 → 放行', {}, { variant: 'cn', stackVersion: '1' });

// ---- stack-version.json 的 variant 回写取值（doInstall 落盘字段） ----
check('manifestVariantOf：显式 cn', () => {
  const v = makeGuards({}).manifestVariantOf({ variant: 'cn' });
  if (v !== 'cn') throw new Error(`期望 cn，得到 ${v}`);
});
check('manifestVariantOf：缺字段回退 full', () => {
  const v = makeGuards({}).manifestVariantOf({});
  if (v !== 'full') throw new Error(`期望 full，得到 ${v}`);
});
check('manifestVariantOf：空白串回退 full', () => {
  const v = makeGuards({}).manifestVariantOf({ variant: '  ' });
  if (v !== 'full') throw new Error(`期望 full，得到 ${v}`);
});

if (failed > 0) {
  console.error(`\n${failed} 个用例失败`);
  process.exit(1);
}
console.log('\n全部用例通过');
