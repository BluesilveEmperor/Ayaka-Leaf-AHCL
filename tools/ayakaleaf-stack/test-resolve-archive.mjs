#!/usr/bin/env node
/**
 * test-resolve-archive.mjs — stack 包解析的回归用例（T063 / US12）。
 *
 * 锁定 agent.js resolveStackArchive 对 build-stack.sh manifest 的解析约定：
 *   - chunks 非空（哪怕只有一片 .001）→ 必须走 mergeChunks。
 *     7z -v 分卷即使单卷装得下也产出编号卷（manifest 只给 chunks 不给
 *     archive）；旧判定 `length > 1` 会让单分片包回退到不存在的
 *     ayakaleaf-stack.7z，安装直接报「包缺失」。
 *   - 无 chunks + archive → 直接用 archive 路径，不合并。
 *   - 无 chunks 无 archive → 回退默认名 ayakaleaf-stack.7z。
 *
 * 做法与 test-variant-guards.mjs 相同：从 agent.js 原文按函数名截取声明，
 * 放进 node:vm 沙箱执行（agent.js 不能直接 require，顶层会起服务）。
 * mergeChunks 在沙箱里以桩替换，只记录是否被调用与入参。
 *
 * 用法：node tools/ayakaleaf-stack/test-resolve-archive.mjs（失败退出码 1）。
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

/**
 * 构造沙箱执行 resolveStackArchive。mergeChunks 以桩注入，返回
 * { merged: null | chunks 参数, result: 返回值或抛出的错误 }。
 */
function resolveWith(manifest) {
  const calls = { merged: null };
  const sandbox = {
    // 桩：记录调用并返回标记路径。
    mergeChunks: (chunks) => { calls.merged = chunks; return '/share/incoming/merged.7z'; },
    // path/fs/SHARE 只提供 resolveStackArchive 用到的最小面。
    path: { join: (...parts) => parts.join('/') },
    fs: { existsSync: () => true },
    SHARE: '/share',
  };
  vm.createContext(sandbox);
  vm.runInContext(extractFn('resolveStackArchive'), sandbox);
  // 先调用再取桩记录：对象字面量属性按序求值，把 calls.merged 写进同一个
  // 字面量会在调用前读到 null。
  let result = null;
  let error = null;
  try {
    result = sandbox.resolveStackArchive('offline', manifest);
  } catch (e) {
    error = e;
  }
  return { merged: calls.merged, result, error };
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

// ---- 单分片（T063 修复点）：7z -v 单卷也产出 .001，必须走合并 ----
check('单分片 chunks=[x.7z.001] → mergeChunks（修复点）', () => {
  const out = resolveWith({ chunks: ['ayakaleaf-stack-1.2.0-full.7z.001'] });
  if (out.error) throw out.error;
  if (!out.merged || out.merged.length !== 1 || out.merged[0] !== 'ayakaleaf-stack-1.2.0-full.7z.001') {
    throw new Error(`期望合并单分片，实际 merge 入参：${JSON.stringify(out.merged)}`);
  }
  if (out.result !== '/share/incoming/merged.7z') throw new Error(`期望合并产物路径，得到 ${out.result}`);
});

// ---- 多分片：照常合并 ----
check('多分片 chunks=[x.001,x.002] → mergeChunks', () => {
  const out = resolveWith({ chunks: ['a.7z.001', 'a.7z.002'] });
  if (out.error) throw out.error;
  if (!out.merged || out.merged.length !== 2) throw new Error(`期望合并两片，实际：${JSON.stringify(out.merged)}`);
});

// ---- 无 chunks + archive：直接用 archive，不合并 ----
check('archive=整包名 → 不合并直接用', () => {
  const out = resolveWith({ archive: 'ayakaleaf-stack-1.2.0-full.7z' });
  if (out.error) throw out.error;
  if (out.merged) throw new Error('不应触发 mergeChunks');
  if (out.result !== '/share/incoming/ayakaleaf-stack-1.2.0-full.7z') {
    throw new Error(`期望 archive 路径，得到 ${out.result}`);
  }
});

// ---- 无 chunks 无 archive：回退默认名 ----
check('两字段全缺 → 回退 ayakaleaf-stack.7z', () => {
  const out = resolveWith({});
  if (out.error) throw out.error;
  if (out.merged) throw new Error('不应触发 mergeChunks');
  if (out.result !== '/share/incoming/ayakaleaf-stack.7z') {
    throw new Error(`期望默认名，得到 ${out.result}`);
  }
});

if (failed > 0) {
  console.error(`\n${failed} 个用例失败`);
  process.exit(1);
}
console.log('\n全部用例通过');
