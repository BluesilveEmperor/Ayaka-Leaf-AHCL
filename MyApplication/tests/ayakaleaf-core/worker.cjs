'use strict';
/**
 * T069 worker — 在独立子进程里以夹具 --root/--share 加载真实 agent.js，
 * 验证依赖文件系统的三个函数：
 *   readBootstrapSettings（含损坏回落）、renderNginx（含缺 conf 跳过）、
 *   runSymbolPatch（真实 symbol-patch.js + 夹具 pages，幂等与缺脚本跳过）。
 *
 * 结果写 JSON 文件（路径来自环境变量 AYAKA_T069_RESULTS）而不是 stdout——
 * agent.js 的 log() 会往 stdout 写日志，无法作为可靠通道。
 * 本文件自身不直接跑用例时无副作用：所有夹具都由 run.mjs 在临时目录准备。
 */
const fs = require('node:fs');
const path = require('node:path');
const assert = require('node:assert/strict');

function parseArgs(argv) {
  const out = {};
  for (let i = 0; i < argv.length; i++) {
    if (!argv[i].startsWith('--')) continue;
    out[argv[i].slice(2)] = argv[i + 1];
    i += 1;
  }
  return out;
}

const fixture = parseArgs(process.argv.slice(2));
const root = path.resolve(fixture.root);
const share = path.resolve(fixture.share);
const rawfileDir = path.resolve(__dirname, '../../entry/src/main/resources/rawfile/ayakaleaf');
const agent = require(path.join(rawfileDir, 'vm/agent.js'));

// T067 验证过的最小可补丁 pages 夹具：一张原生符号表 + 5 分类 + 未加固 render。
const FIXTURE_PAGE = String.raw`var s = {};
s.exports=JSON.parse('[{"category":"Greek","command":"\\alpha ","codepoint":"U+3B1","description":"alpha"}]');
var cat = function(e){return[{id:"Greek",label:e("category_greek")},{id:"Arrows",label:e("category_arrows")},{id:"Operators",label:e("category_operators")},{id:"Relations",label:e("category_relations")},{id:"Misc",label:e("category_misc")}]};
function render(t){t.character=String.fromCodePoint(parseInt(t.codepoint.replace(/^U\+0*/,""),16));return t}
`;
const FIXTURE_CSS = '.symbol-palette{display:flex}\n.symbol-palette-item{width:42px;height:42px}\n';

const bootstrapDir = path.join(share, 'bootstrap');
const settingsPath = path.join(bootstrapDir, 'settings.json');
const pagesDir = path.join(root, 'services', 'web', 'public', 'js', 'pages');
// 真实 Overleaf 布局：stylesheets 与 js 平级（public/stylesheets）。
const stylesDir = path.join(root, 'services', 'web', 'public', 'stylesheets');
const resultsPath = process.env.AYAKA_T069_RESULTS;
const results = [];

/** 每个子用例独立 try/catch，全部跑完后一次性写回结果。 */
function run(name, fn) {
  try {
    fn();
    results.push({ name, ok: true, error: '' });
  } catch (e) {
    results.push({ name, ok: false, error: String((e && e.message) || e) });
  }
}

fs.mkdirSync(bootstrapDir, { recursive: true });
fs.mkdirSync(path.join(root, 'logs'), { recursive: true });
// 对齐 main() → ensureLayout()：renderNginx 直接写 ROOT/etc，目录必须先存在。
fs.mkdirSync(path.join(root, 'etc'), { recursive: true });

run('readBootstrapSettings: 解析 AMCL 下发的 settings.json', () => {
  fs.writeFileSync(settingsPath, JSON.stringify({
    base: { sitePort: 9527 },
    language: { enabledLanguages: ['en', 'zh-CN'] },
    features: { brandName: 'Test' },
    network: { lanOpen: false },
  }));
  const settings = agent.readBootstrapSettings();
  assert.equal(settings.base.sitePort, 9527);
  assert.deepEqual(settings.language.enabledLanguages, ['en', 'zh-CN']);
  assert.equal(settings.features.brandName, 'Test');
});

run('readBootstrapSettings: 文件损坏一律回落空对象（不阻断启动）', () => {
  fs.writeFileSync(settingsPath, '{ 这不是 JSON');
  assert.deepEqual(agent.readBootstrapSettings(), {});
});

// renderNginx 依赖 sitePort，恢复正常设置。
fs.writeFileSync(settingsPath, JSON.stringify({ base: { sitePort: 9527 } }));

run('renderNginx: 缺 nginx-overleaf.conf 时跳过且不产出 etc/nginx.conf', () => {
  assert.equal(fs.existsSync(path.join(root, 'etc', 'nginx.conf')), false);
  agent.renderNginx();
  assert.equal(fs.existsSync(path.join(root, 'etc', 'nginx.conf')), false);
});

run('renderNginx: 渲染主配置与路由片段（端口/根路径替换，无占位符残留）', () => {
  fs.writeFileSync(path.join(bootstrapDir, 'nginx-overleaf.conf'),
    'server {\n  listen __AYAKALEAF_SITE_PORT__;\n  root __AYAKALEAF_ROOT__/services/web/public;\n}\n');
  fs.writeFileSync(path.join(bootstrapDir, 'overleaf-locations.conf'),
    'location /dev/ { root __AYAKALEAF_ROOT__/data; }\n');
  agent.renderNginx();
  const conf = fs.readFileSync(path.join(root, 'etc', 'nginx.conf'), 'utf8');
  assert.ok(conf.includes('listen 9527;'), '端口未从 settings.json 渲染: ' + conf);
  assert.ok(conf.includes('root ' + root + '/services/web/public;'), '根路径占位符未替换');
  assert.ok(!conf.includes('__AYAKALEAF_'), '占位符残留');
  const locations = fs.readFileSync(path.join(root, 'etc', 'overleaf-locations.conf'), 'utf8');
  assert.ok(locations.includes('root ' + root + '/data;'), '路由片段根路径未替换');
});

run('runSymbolPatch: 真实补丁生效（标记/10分类/R3 加固/CSS）且备份基线落盘', () => {
  fs.copyFileSync(path.join(rawfileDir, 'symbol-patch.js'), path.join(bootstrapDir, 'symbol-patch.js'));
  fs.mkdirSync(pagesDir, { recursive: true });
  fs.mkdirSync(stylesDir, { recursive: true });
  fs.writeFileSync(path.join(pagesDir, 'ide-fixture.js'), FIXTURE_PAGE);
  fs.writeFileSync(path.join(stylesDir, 'style.css'), FIXTURE_CSS);
  agent.runSymbolPatch();
  const patched = fs.readFileSync(path.join(pagesDir, 'ide-fixture.js'), 'utf8');
  assert.ok(patched.includes('ayaka-symbol-patch v3'), '补丁标记缺失');
  assert.ok(patched.includes('希腊/希伯来字母'), '10 分类未生效');
  assert.ok(patched.includes('数学结构'), '10 分类未生效');
  assert.ok(patched.includes('定界符'), '10 分类未生效');
  assert.ok(patched.includes('String.fromCodePoint(parseInt(n.replace'), 'R3 解析加固未生效');
  const backup = fs.readFileSync(path.join(pagesDir, 'ide-fixture.js.ayaka-orig'), 'utf8');
  assert.equal(backup, FIXTURE_PAGE, '备份基线与原文件不一致');
  const css = fs.readFileSync(path.join(stylesDir, 'style.css'), 'utf8');
  assert.ok(css.includes('ayaka-symbol-patch-css'), 'CSS 补丁标记缺失');
});

run('runSymbolPatch: 二次执行幂等（备份基线不被覆盖）', () => {
  agent.runSymbolPatch();
  const backup = fs.readFileSync(path.join(pagesDir, 'ide-fixture.js.ayaka-orig'), 'utf8');
  assert.equal(backup, FIXTURE_PAGE, '二次运行覆盖了备份基线');
  const patched = fs.readFileSync(path.join(pagesDir, 'ide-fixture.js'), 'utf8');
  assert.ok(patched.includes('ayaka-symbol-patch v3'), '二次运行后标记丢失');
});

run('runSymbolPatch: 缺脚本时跳过且不动 pages 目录', () => {
  fs.rmSync(path.join(bootstrapDir, 'symbol-patch.js'));
  fs.writeFileSync(path.join(pagesDir, 'ide-second.js'), FIXTURE_PAGE);
  agent.runSymbolPatch();
  const second = fs.readFileSync(path.join(pagesDir, 'ide-second.js'), 'utf8');
  assert.ok(!second.includes('ayaka-symbol-patch v3'), '缺脚本时不应有补丁痕迹');
  assert.equal(fs.existsSync(path.join(pagesDir, 'ide-second.js.ayaka-orig')), false,
    '缺脚本时不应生成备份');
});

fs.writeFileSync(resultsPath, JSON.stringify(results));
process.exitCode = 0;
