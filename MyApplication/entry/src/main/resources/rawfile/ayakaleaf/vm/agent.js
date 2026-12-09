#!/usr/bin/env node
/**
 * agent.js — 融合开发引擎（openEuler）内的 Ayakaleaf 主机代理。
 *
 * 为什么必须自研：融合引擎明确不支持 docker 与 systemctl，没有 Compose 也没有
 * 服务管理器；而应用沙箱又执行不了宿主命令（`loh`）。所以要在这台 Linux 虚机里
 * 常驻一个自己的编排面——这就是本文件。它零三方依赖，只用 Node 内置模块，
 * 因为它的运行环境是用户机器，装错一个包就会让整个部署起不来。
 *
 * 职责（四件，别再加）：
 *   1. 进程编排：按依赖序拉起 mongo→redis→12 个 Overleaf 服务→nginx，逆序停止；
 *   2. 进程守护：子进程退出按指数退避重启，连续失败超限就上报 error 而不是无限重启；
 *   3. HTTP API：0.0.0.0:8317，Bearer 鉴权，供 AMCL 调用（契约见 AMCL 侧 AgentClient.ets）；
 *   4. 心跳：每 5s 把「我在哪个 IP、什么状态」写进共享文件夹的 endpoint.json，
 *      这是 AMCL 唯一能发现 NAT 动态 IP 的方式。
 *
 * 安全边界：本进程监听 0.0.0.0（NAT 网络内可达），因此所有非 /health 请求都必须
 * 带正确的 Bearer token，且 token 比较用时间恒定算法；/exec 只接受白名单命令，
 * 绝不接受任意 shell 字符串——这是防止同网段其他机器接管用户机器的最后一道闸。
 *
 * 用法：
 *   node agent.js --root /opt/ayakaleaf --share /mnt/linux_share --token <token>
 */
'use strict';

const http = require('node:http');
const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');
const net = require('node:net');
const { spawn, spawnSync } = require('node:child_process');

// ---- 常量：与 AMCL 侧 commons/Constants.ets 必须一致 ----
const AGENT_PORT = 8317;
const HEARTBEAT_MS = 5000;
const TASK_RETENTION_MS = 60 * 60 * 1000;

// ---- 运行参数 ----
const args = parseArgs(process.argv.slice(2));
const ROOT = path.resolve(args.root || '/opt/ayakaleaf');
const SHARE = path.resolve(args.share || '/mnt/linux_share');
const TOKEN = args.token || '';
const RUNTIME_DIR = path.join(ROOT, 'runtime');   // node 运行时 + 共享 node_modules
const SERVICES_DIR = path.join(ROOT, 'services'); // overleaf 服务树
const DATA_DIR = path.join(ROOT, 'data');         // 数据，升级时全程不动
const LOG_DIR = path.join(ROOT, 'logs');
const ETC_DIR = path.join(ROOT, 'etc');
// 语言端口生成脚本与路由片段都从共享文件夹读，随 AMCL 版本一起下发，
// 不随 stack 包分发——它们是启动器侧的编排逻辑，和 Overleaf 版本无关。
const NGINX_LANG_SCRIPT = path.join(SHARE, 'bootstrap', 'ayakaleaf-nginx.sh');
const LOCATIONS_SRC = path.join(SHARE, 'bootstrap', 'overleaf-locations.conf');
const LANG_ENV = path.join(ETC_DIR, 'lang.env');
const BOOTSTRAP_SETTINGS = path.join(SHARE, 'bootstrap', 'settings.json');
// 符号面板拓展补丁（US14 / T067）：同样从共享文件夹读、随 AMCL 版本下发。
// 它是 VM 内 Node 脚本（不是浏览器注入），补丁对象是 web 前端 bundle
// （services/web/public/js/pages/ide-*.js），必须在 web 启动前落盘，
// 浏览器首屏即吃到拓展后的符号面板。
const SYMBOL_PATCH_SCRIPT = path.join(SHARE, 'bootstrap', 'symbol-patch.js');

// 鉴权开关的校验放在 main() 里：本文件可被 require 做单测，
// 那种场景下没有 --token 也不该直接退出。

/**
 * 服务定义表。dependsOn 决定启停顺序；port 仅用于探活与展示。
 * 为什么 web 系全部绑 127.0.0.1：对外只有 nginx:8080 一个入口，Overleaf 前端
 * 对 /socket.io 有同源假设，直暴端口会破坏 real-time 与多语言切换。
 */
const SERVICE_DEFS = [
  { name: 'mongo', port: 27017, kind: 'native', bin: 'mongod', args: mongoArgs(), dependsOn: [] },
  { name: 'redis', port: 6379, kind: 'native', bin: 'redis-server', args: redisArgs(), dependsOn: [] },
  { name: 'web', port: 4000, kind: 'node', script: 'services/web/app.mjs', dependsOn: ['mongo', 'redis'] },
  { name: 'real-time', port: 3026, kind: 'node', script: 'services/real-time/app.js', dependsOn: ['redis'] },
  { name: 'document-updater', port: 3003, kind: 'node', script: 'services/document-updater/app.js', dependsOn: ['mongo', 'redis'] },
  { name: 'clsi', port: 3013, kind: 'node', script: 'services/clsi/app.js', dependsOn: ['redis'] },
  { name: 'filestore', port: 3009, kind: 'node', script: 'services/filestore/app.js', dependsOn: ['mongo'] },
  { name: 'docstore', port: 3016, kind: 'node', script: 'services/docstore/app.js', dependsOn: ['mongo'] },
  { name: 'chat', port: 3010, kind: 'node', script: 'services/chat/app.js', dependsOn: ['mongo', 'redis'] },
  { name: 'notifications', port: 3042, kind: 'node', script: 'services/notifications/app.ts', dependsOn: ['mongo', 'redis'] },
  { name: 'project-history', port: 3054, kind: 'node', script: 'services/project-history/app.js', dependsOn: ['mongo', 'redis'] },
  { name: 'history-v1', port: 3100, kind: 'node', script: 'services/history-v1/app.js', dependsOn: ['mongo', 'redis'] },
  { name: 'linked-url-proxy', port: 3066, kind: 'node', script: 'services/linked-url-proxy/app.mjs', dependsOn: ['redis'] },
  { name: 'third-party-datastore', port: 3002, kind: 'node', script: 'services/third-party-datastore/app.mjs', dependsOn: ['redis'] },
  { name: 'nginx', port: 8080, kind: 'native', bin: 'nginx', args: nginxArgs(), dependsOn: ['web', 'real-time'] },
];

/** 运行态：name → { child, pid, startedAt, restarts, consecutiveFailures, stopping } */
const processes = new Map();
/** 长任务：taskId → { state, progress, phase, error, startedAt } */
const tasks = new Map();

let stackState = 'stopped'; // stopped | starting | running | stopping | error
let shuttingDown = false;
let heartbeatTimer = null;
// 虚机 IP 缓存。心跳每 5s 一次，每次都 fork 一个 bash 查路由在长期运行的守护进程里
// 是纯浪费；NAT 地址本身也不是秒级变动的，60s 刷新足够跟上变化。
let cachedIp = '';
let cachedIpAt = 0;
const IP_CACHE_MS = 60000;

// ============================================================
// 入口
// ============================================================

function main() {
  if (!TOKEN) fail('缺少 --token，拒绝以无鉴权模式启动');
  ensureLayout();
  // 基线遗留修复：这里曾调用未定义的 detectStackVersion()，首次部署即 ReferenceError。
  // 版本/变体探测由 readStackVersion()/readStackVariant() 按需完成，启动时只记一条日志。
  log(`stack 版本 ${readStackVersion() || '(未安装)'}，变体 ${readStackVariant()}`);
  writeEndpoint();
  heartbeatTimer = setInterval(writeEndpoint, HEARTBEAT_MS);
  const server = http.createServer(handleRequest);
  server.listen(AGENT_PORT, '0.0.0.0', () => {
    log(`agent listening on 0.0.0.0:${AGENT_PORT}, root=${ROOT}, share=${SHARE}`);
  });
  process.on('SIGTERM', () => void shutdown('SIGTERM'));
  process.on('SIGINT', () => void shutdown('SIGINT'));
}

/** 建立目录骨架。data 与 logs 必须存在，否则 mongod/nginx 起不来。 */
function ensureLayout() {
  for (const dir of [ROOT, RUNTIME_DIR, SERVICES_DIR, DATA_DIR, LOG_DIR, ETC_DIR, SHARE]) {
    fs.mkdirSync(dir, { recursive: true });
  }
  for (const sub of ['mongo', 'redis', 'overleaf', 'compiles']) {
    fs.mkdirSync(path.join(DATA_DIR, sub), { recursive: true });
  }
}

// ============================================================
// HTTP API
// ============================================================

async function handleRequest(req, res) {
  const url = new URL(req.url, `http://${req.headers.host || 'localhost'}`);
  const route = url.pathname;

  if (route === '/health') return json(res, 200, { ok: true });

  // 时间恒定比较：避免通过响应时间差逐字节猜 token。
  const auth = req.headers.authorization || '';
  const provided = auth.startsWith('Bearer ') ? auth.slice(7) : '';
  if (!timingSafeEqual(provided, TOKEN)) return json(res, 401, { code: 'unauthorized', message: '凭据无效' });

  // ---- 文件夹同步（US-F / T102）----
  // /sync/doc 的请求体是整篇文档原文，可能远超通用 readJson 的 1MB 上限
  // （大 .tex/.md 常见几十 MB），因此同步路由独立读体（上限 SYNC_BODY_MAX_BYTES）、
  // 独立 try/catch，鉴权与错误包装语义与主 switch 完全一致。
  if (route === '/sync/tree' || route === '/sync/doc') {
    try {
      const syncBody = await readJsonMax(req, SYNC_BODY_MAX_BYTES);
      if (syncBody === null) {
        return json(res, 413, { code: 'body_too_large', message: '请求体过大，文档同步上限 32MB' });
      }
      switch (`${req.method} ${route}`) {
        case 'POST /sync/tree': return handleSyncTree(res, syncBody);
        case 'POST /sync/doc': return await handleSyncDoc(res, syncBody);
        default: return json(res, 404, { code: 'not_found', message: '未知接口' });
      }
    } catch (e) {
      log(`API 错误 ${req.method} ${route}: ${e && e.stack ? e.stack : e}`);
      return json(res, 500, { code: 'internal_error', message: String((e && e.message) || e) });
    }
  }

  try {
    const body = await readJson(req);
    switch (`${req.method} ${route}`) {
      case 'GET /status': return json(res, 200, statusPayload());
      case 'POST /start': return await handleStart(res);
      case 'POST /stop': return await handleStop(res);
      case 'GET /logs': return handleLogs(res, url);
      case 'POST /install': return acceptTask(res, 'install', (t) => doInstall(body, t));
      case 'POST /upgrade': return acceptTask(res, 'upgrade', (t) => doUpgrade(body, t));
      case 'POST /rollback': return await handleRollback(res);
      case 'POST /backup': return acceptTask(res, 'backup', (t) => doBackup(body, t));
      case 'POST /restore': return acceptTask(res, 'restore', (t) => doRestore(body, t));
      case 'POST /admin/grant': return await handleGrant(res, body);
      case 'GET /admin/users': return await handleAdminUsersList(res);
      case 'POST /admin/users': return await handleAdminUsersAction(res, body);
      case 'POST /feature-env': return await handleFeatureEnv(res, body);
      case 'POST /restart-changed': return await handleRestartChanged(res, body);
      case 'POST /exec': return await handleExec(res, body);
      case 'POST /tlmgr': return handleTlmgr(res, body);
      case 'GET /mcp/config': return handleMcpConfigGet(res);
      case 'POST /mcp/config': return handleMcpConfigSet(res, body);
      case 'GET /mcp/projects': return handleMcpProjects(res);
      case 'POST /mcp/reset-token': return handleMcpResetToken(res);
      case 'POST /collab/host': return handleCollabHost(res, body);
      case 'POST /collab/join': return handleCollabJoin(res, body);
      case 'GET /collab/status': return handleCollabStatus(res);
      case 'POST /collab/stop': return handleCollabStop(res);
      default: {
        if (req.method === 'GET' && route.startsWith('/tasks/')) {
          const id = decodeURIComponent(route.slice('/tasks/'.length));
          const t = tasks.get(id);
          if (!t) return json(res, 404, { code: 'task_not_found', message: '任务不存在或已过期' });
          return json(res, 200, {
            taskId: id,
            state: t.state,
            progress: t.progress,
            phase: t.phase,
            error: t.error,
            // 日志尾部与结构化结果（US-D 起提供）：search 的 installed 判定靠 result，
            // 原始 tlmgr 输出靠 logTail——App 端不解析英文原文，只展示。
            logTail: t.logTail || '',
            result: t.result || null,
          });
        }
        return json(res, 404, { code: 'not_found', message: '未知接口' });
      }
    }
  } catch (e) {
    log(`API 错误 ${req.method} ${route}: ${e && e.stack ? e.stack : e}`);
    return json(res, 500, { code: 'internal_error', message: String((e && e.message) || e) });
  }
}

function statusPayload() {
  const list = [];
  for (const def of SERVICE_DEFS) {
    const p = processes.get(def.name);
    const running = !!(p && p.child && p.pid);
    // 资源采样（US-L）：只对活着的子进程读 /proc；stopped 的进程没有指标数字。
    const m = running ? sampleProcessMetrics(p.pid) : null;
    list.push({
      name: def.name,
      status: !p || !p.child ? 'stopped' : (p.stopping ? 'stopping' : 'running'),
      pid: p && p.pid ? p.pid : 0,
      uptime: p && p.startedAt ? Math.floor((Date.now() - p.startedAt) / 1000) : 0,
      cpuPct: m ? m.cpuPct : 0,
      memMb: m ? m.memMb : 0,
    });
  }
  return {
    stackVersion: readStackVersion(),
    stackVariant: readStackVariant(),
    state: stackState,
    processes: list,
    installFingerprint: readInstallFingerprint(),
    heartbeatTs: Date.now(),
  };
}

// ---- 启停 ----

async function handleStart(res) {
  if (stackState === 'running') return json(res, 200, statusPayload());
  if (stackState === 'starting') return json(res, 409, { code: 'busy', message: '正在启动中，请稍候' });
  stackState = 'starting';
  try {
    // 依赖序启动：逐个等端口就绪，避免后置服务在 mongo/redis 未就绪时崩溃。
    await startInOrder();
    stackState = 'running';
    writeEndpoint();
    // MCP 端点随栈启停：栈起来才对外提供 AI 工具面（US-G）。
    mcpListen();
    return json(res, 200, statusPayload());
  } catch (e) {
    stackState = 'error';
    writeEndpoint();
    return json(res, 500, { code: 'start_failed', message: `启动失败：${(e && e.message) || e}` });
  }
}

async function startInOrder() {
  // 每次起栈都重算 nginx 与语言端口配置：
  //   1. 用户可能在设置里改了语言/品牌/端口，FR-015 要求「下次启动自动生效」；
  //   2. 两个渲染都是纯覆盖写，重复执行没有副作用；
  //   3. 顺序不能反——nginx.conf 的 include 必须先有 conf.d/ 里的文件可包含。
  renderNginx();
  renderLanguageConfig();
  // 符号面板补丁（US14）：web 启动前落盘；失败仅告警，见 runSymbolPatch。
  runSymbolPatch();
  const ordered = topoOrder();
  for (const def of ordered) {
    if (def.name === 'mongo') await ensureReplicaSet();
    await startOne(def);
    await waitPortReady(def.port, def.name === 'mongo' ? 60000 : 30000);
    log(`${def.name} 就绪 (port ${def.port})`);
  }
}

/**
 * 符号面板拓展补丁（US14 / T067）。
 *
 * symbol-patch.js 直接改写 web 前端 bundle：R1 合并符号载荷（原生符号归并进
 * 10 分类 + LaTeX-Workshop 全量补充）、R2 分类函数换成 10 个中文分类、
 * R3 codepoint 解析加固、R4 CSS 自适应宽度。补丁自带备份基线（*.ayaka-orig）
 * 与语法校验，幂等；stack 升级覆盖 bundle 后随下次启动重跑即可恢复。
 *
 * 失败语义（任务约定）：重试 2 次（共 3 次尝试）后**仅告警不阻断**——
 * 最坏结果是符号面板退化为原生，编辑/编译主链路不受影响。
 */
function runSymbolPatch() {
  if (!fs.existsSync(SYMBOL_PATCH_SCRIPT)) {
    log('未找到 symbol-patch.js，跳过符号面板拓展（在 AMCL 重新执行「部署」可补齐）');
    return;
  }
  const pagesDir = path.join(SERVICES_DIR, 'web', 'public', 'js', 'pages');
  for (let attempt = 1; attempt <= 3; attempt++) {
    let result = null;
    try {
      result = spawnSync(process.execPath, [SYMBOL_PATCH_SCRIPT], {
        encoding: 'utf8',
        timeout: 60000,
        env: Object.assign({}, process.env, {
          AYAKA_WEB_PAGES: pagesDir,
          // R4 CSS 补丁的目录必须显式下发：symbol-patch.js 的默认值是硬编码的
          // /overleaf 前缀，而本部署的服务树在 ROOT 下——不传的话 R4 在生产
          // 永远落到不存在的路径，CSS 自适应宽度静默失效（T069 夹具回归发现）。
          AYAKA_WEB_CSS: path.join(SERVICES_DIR, 'web', 'public', 'stylesheets'),
        }),
      });
    } catch (e) {
      log(`符号面板补丁执行异常（第 ${attempt}/3 次）：${e}`);
      continue;
    }
    if (!result || result.error) {
      log(`符号面板补丁启动失败（第 ${attempt}/3 次）：${result && result.error ? result.error.message : '未知错误'}`);
      continue;
    }
    // 补丁只在 stdout 输出一行 JSON；取最后一个非空行，规避 node 自身的告警输出。
    let payload = null;
    const stdout = (result.stdout || '').trim();
    if (stdout) {
      try { payload = JSON.parse(stdout.slice(stdout.lastIndexOf('\n') + 1)); } catch (_) { /* 输出损坏按失败处理 */ }
    }
    if (payload && payload.ok) {
      if (payload.cssOk === false) log('符号面板 CSS 补丁未生效（格子可能溢出，不影响符号功能）');
      const first = Array.isArray(payload.results) && payload.results.length > 0 ? payload.results[0] : null;
      log(`符号面板拓展生效：changed=${payload.changed === true}` +
        (first && typeof first.nativeCount === 'number'
          ? `，原生符号 ${first.nativeCount} + LaTeX-Workshop 补充 ${first.addedCount}` : ''));
      return;
    }
    const reason = payload && payload.reason ? payload.reason : `exit=${result.status} stdout=${stdout.slice(0, 200)}`;
    log(`符号面板补丁未成功（第 ${attempt}/3 次）：${reason}`);
  }
  log('符号面板补丁连续 3 次未成功，跳过（仅告警不阻断，符号面板保持原生）');
}

async function handleStop(res) {
  if (stackState === 'stopped') return json(res, 200, statusPayload());
  stackState = 'stopping';
  await stopAll();
  stackState = 'stopped';
  writeEndpoint();
  return json(res, 200, statusPayload());
}

/** 逆序停止：先摘 nginx（停止对外），再停服务，最后停数据库。 */
async function stopAll() {
  const ordered = topoOrder().reverse();
  for (const def of ordered) {
    const p = processes.get(def.name);
    if (!p || !p.child) continue;
    p.stopping = true;
    try {
      p.child.kill('SIGTERM');
      await waitExit(p, 15000);
    } catch (e) {
      log(`停止 ${def.name} 失败：${e}`);
      try { p.child.kill('SIGKILL'); } catch (_) { /* 已退出 */ }
    }
    cpuSamples.delete(p.pid);
    processes.delete(def.name);
  }
  // nginx 用 pid 文件而不是子进程管理（它自己 daemonize）
  spawnSync('nginx', ['-s', 'stop', '-c', path.join(ETC_DIR, 'nginx.conf')], { stdio: 'ignore' });
  // MCP 端点随栈关闭：栈停了 AI 客户端应当「连接失败」，而不是连上一个空壳（US-G AC4）。
  mcpClose();
}

function startOne(def) {
  const existing = processes.get(def.name);
  if (existing && existing.child) return;

  const env = buildServiceEnv();
  let child;
  if (def.kind === 'node') {
    const script = path.join(ROOT, def.script);
    if (!fs.existsSync(script)) throw new Error(`服务脚本缺失：${script}（stack 未安装或损坏）`);
    child = spawn(process.execPath, [script], {
      cwd: path.dirname(script), env, stdio: ['ignore', 'pipe', 'pipe'],
    });
  } else {
    const bin = resolveNativeBin(def.bin);
    child = spawn(bin, def.args, { cwd: ROOT, env, stdio: ['ignore', 'pipe', 'pipe'] });
  }

  const logStream = fs.createWriteStream(path.join(LOG_DIR, `${def.name}.log`), { flags: 'a' });
  child.stdout.pipe(logStream);
  child.stderr.pipe(logStream);

  const state = {
    child, pid: child.pid, startedAt: Date.now(), restarts: 0, consecutiveFailures: 0, stopping: false,
  };
  processes.set(def.name, state);
  fs.writeFileSync(path.join(ROOT, `${def.name}.pid`), String(child.pid));

  child.on('exit', (code, signal) => {
    log(`${def.name} 退出 code=${code} signal=${signal}`);
    state.child = null;
    cpuSamples.delete(state.pid); // 样本随进程作废，防 pid 复用串样本
    if (state.stopping || shuttingDown) return;
    scheduleRestart(def, state);
  });
}

/**
 * 退避重启。连续失败 5 次就停手并切 error——无限重启只会把日志刷爆，
 * 让用户以为「在跑但打不开」，不如明确报错让他看日志。
 */
function scheduleRestart(def, state) {
  state.consecutiveFailures += 1;
  if (state.consecutiveFailures > 5) {
    log(`${def.name} 连续失败 ${state.consecutiveFailures} 次，停止重启并上报 error`);
    stackState = 'error';
    writeEndpoint();
    return;
  }
  const delay = Math.min(1000 * Math.pow(2, state.consecutiveFailures - 1), 30000);
  log(`${def.name} 将在 ${delay}ms 后重启（第 ${state.consecutiveFailures} 次）`);
  setTimeout(() => {
    if (shuttingDown || stackState === 'stopping' || stackState === 'stopped') return;
    try {
      startOne(def);
      state.restarts += 1;
    } catch (e) {
      log(`${def.name} 重启失败：${e}`);
      scheduleRestart(def, state);
    }
  }, delay);
}

// ---- mongo 副本集 ----

/**
 * 幂等初始化单节点副本集。
 *
 * 为什么必须有副本集：Overleaf 的 web/document-updater 使用 withTransaction 与
 * change stream，MongoDB 事务只在副本集上可用；单机模式会直接报
 * "Transaction numbers are only allowed on a replica set member"。
 */
async function ensureReplicaSet() {
  const config = {
    _id: 'overleaf',
    members: [{ _id: 0, host: '127.0.0.1:27017' }],
  };
  const script = `
    try {
      if (rs.status().ok === 1) { print('already'); quit(0); }
    } catch (e) {}
    try { rs.initiate(${JSON.stringify(config)}); print('initiated'); }
    catch (e) { print('init-failed: ' + e.message); }
  `;
  const result = spawnSync(resolveNativeBin('mongosh'), ['--quiet', '--port', '27017', '--eval', script], {
    encoding: 'utf8', timeout: 60000,
  });
  log(`副本集初始化：${(result.stdout || '').trim()} ${(result.stderr || '').trim()}`);
}

// ============================================================
// 安装 / 升级 / 回退
// ============================================================

async function doInstall(body, task) {
  const channel = (body && body.channel) === 'offline' ? 'offline' : 'online';
  report(task, 5, '准备安装');
  await stopAll();
  stackState = 'stopped';

  const manifest = await loadManifest(channel, task);
  report(task, 20, '校验制品');
  verifyArtifacts(manifest);
  checkVariantMatches(manifest);

  report(task, 40, '解压服务树');
  const archive = resolveStackArchive(channel, manifest);
  extractArchive(archive, ROOT, task);

  report(task, 80, '写入配置');
  renderSettings();
  renderNginx();
  // 语言端口必须在 nginx.conf 之后、服务启动之前生成：conf.d 缺席时
  // nginx.conf 里的 include 通配会匹配到零个文件（合法），但主端口就会摸不到
  // server 块——所以这一步不是「可选优化」，漏了等于没有对外入口。
  renderLanguageConfig();

  report(task, 90, '校验安装结果');
  const versionFile = path.join(ROOT, 'stack-version.json');
  fs.writeFileSync(versionFile, JSON.stringify({
    stackVersion: manifest.stackVersion,
    variant: manifestVariantOf(manifest),
    installedAt: new Date().toISOString(),
    channel,
  }, null, 2));

  report(task, 100, '安装完成');
  writeEndpoint();
}

/** 升级/回退共同要挪的目录：runtime/services 是服务本体，texlive 是变体差异所在。data/ 永不入列。 */
const SWAP_DIRS = ['runtime', 'services', 'texlive'];

/**
 * 升级（US11 / T059）：incoming/ 里的新包替换 runtime/services/texlive，
 * 旧目录整体挪进 prev/ 保留一个版本周期；data/ 全程不动。
 *
 * 升级包由 AMCL 预先下载进 incoming/（离线渠道语义），这里只做校验与替换——
 * VM 里不做在线下载，与应用侧 StackDownload 的分工和安装一致。
 *
 * 失败自动回退：校验/替换/起栈/自检任何一步抛错，都从 prev/ 恢复旧目录并
 * 尽量把栈拉回升级前状态。用户看到的失败应该是「还在旧版本上跑」，
 * 而不是一片白地。回退本身失败（磁盘满/文件系统坏）是极端情况：保留原始
 * 错误上抛——那才是用户要处理的问题，回退错误进日志。
 */
async function doUpgrade(body, task) {
  const wasRunning = stackState === 'running';
  const manifest = await loadManifest('offline', task);
  report(task, 20, '校验制品');
  verifyArtifacts(manifest);
  checkVariantMatches(manifest);

  const stage = path.join(ROOT, '.upgrade-stage');
  const prevRoot = path.join(ROOT, 'prev');
  fs.rmSync(stage, { recursive: true, force: true });

  try {
    report(task, 30, '解压新版本');
    extractArchive(resolveStackArchive('offline', manifest), stage, task);

    // 先验后换：解压成功但缺 runtime/services 的话，替换到一半才发现，
    // 回退成本高。此时还没动任何现有目录，直接当升级失败退出最干净。
    for (const dir of ['runtime', 'services']) {
      if (!fs.existsSync(path.join(stage, dir))) {
        throw new Error(`升级包缺少 ${dir}/ 目录（包结构不完整）`);
      }
    }

    if (wasRunning) {
      report(task, 45, '停止服务栈');
      stackState = 'stopping';
      await stopAll();
    }

    // 旧目录挪进 prev/；stack-version.json 一并保存——回退后
    // readStackVersion() 才能报对版本，不然状态页永远显示新版本号。
    fs.rmSync(prevRoot, { recursive: true, force: true });
    fs.mkdirSync(prevRoot, { recursive: true });
    for (const dir of SWAP_DIRS) {
      const src = path.join(ROOT, dir);
      if (fs.existsSync(src)) fs.renameSync(src, path.join(prevRoot, dir));
    }
    const versionFile = path.join(ROOT, 'stack-version.json');
    if (fs.existsSync(versionFile)) {
      fs.copyFileSync(versionFile, path.join(prevRoot, 'stack-version.json'));
    }

    report(task, 60, '替换目录（data 不动）');
    for (const dir of SWAP_DIRS) {
      const src = path.join(stage, dir);
      if (fs.existsSync(src)) fs.renameSync(src, path.join(ROOT, dir));
    }
    const stagedVersion = path.join(stage, 'stack-version.json');
    if (fs.existsSync(stagedVersion)) {
      fs.copyFileSync(stagedVersion, versionFile);
    } else {
      // 老格式升级包没有 stack-version.json：自己补写，别让版本号停留在旧值。
      fs.writeFileSync(versionFile, JSON.stringify({
        stackVersion: manifest.stackVersion,
        variant: manifestVariantOf(manifest),
        installedAt: new Date().toISOString(),
        channel: 'upgrade',
      }, null, 2));
    }

    if (wasRunning) {
      report(task, 80, '启动新版并自检');
      stackState = 'starting';
      await startInOrder();
      await assertSiteHealthy();
      stackState = 'running';
      writeEndpoint();
      mcpListen();
    } else {
      report(task, 90, '目录替换完成（栈保持停止）');
    }
  } catch (e) {
    log(`升级失败，自动回退：${(e && e.message) || e}`);
    try {
      await stopAll();
      rollbackFromPrev();
      if (wasRunning) {
        stackState = 'starting';
        await startInOrder();
        await assertSiteHealthy();
        stackState = 'running';
        mcpListen();
      } else {
        stackState = 'stopped';
      }
      writeEndpoint();
      log('已回退到升级前版本');
    } catch (rb) {
      stackState = 'error';
      writeEndpoint();
      log(`回退失败（需人工介入）：${(rb && rb.message) || rb}`);
    }
    throw e;
  } finally {
    fs.rmSync(stage, { recursive: true, force: true });
  }
  report(task, 100, '升级完成');
}

/** prev/ → ROOT 的目录级回退。data/ 不在挪动清单里，天然不动。 */
function rollbackFromPrev() {
  const prevRoot = path.join(ROOT, 'prev');
  for (const dir of SWAP_DIRS) {
    const src = path.join(prevRoot, dir);
    const dst = path.join(ROOT, dir);
    if (!fs.existsSync(src)) continue;
    fs.rmSync(dst, { recursive: true, force: true });
    fs.renameSync(src, dst);
  }
  const prevVersion = path.join(prevRoot, 'stack-version.json');
  if (fs.existsSync(prevVersion)) {
    fs.copyFileSync(prevVersion, path.join(ROOT, 'stack-version.json'));
  }
}

/** 兼容自检：站点端口能给出 HTTP 响应（<500）才算升级成功；60 秒内不就绪即失败。 */
async function assertSiteHealthy() {
  const port = readSitePort();
  const deadline = Date.now() + 60000;
  let lastError = '未发起请求';
  while (Date.now() < deadline) {
    try {
      const res = await fetch(`http://127.0.0.1:${port}/`, { signal: AbortSignal.timeout(5000) });
      if (res.status < 500) return; // 登录页 200 / 302 都算健康
      lastError = `HTTP ${res.status}`;
    } catch (e) {
      lastError = (e && e.message) || String(e);
    }
    await new Promise((resolve) => setTimeout(resolve, 2000));
  }
  throw new Error(`新版服务栈自检失败：站点 ${port} 端口 60 秒内未就绪（${lastError}）`);
}

async function handleRollback(res) {
  const prevRoot = path.join(ROOT, 'prev');
  // 用「prev/ 里真有可回退目录」而不是「prev/ 存在」判断：升级中断电可能留下
  // 空的 prev/，对它回退等于把现有目录删掉换回一场空。
  const hasPrev = SWAP_DIRS.some((dir) => fs.existsSync(path.join(prevRoot, dir)));
  if (!hasPrev) {
    return json(res, 409, { code: 'no_prev', message: '没有可回退的版本' });
  }
  stackState = 'stopping';
  await stopAll();
  rollbackFromPrev();
  // prev/ 已被消费：留着会让下一次回退「回」到当前版本，误导用户。
  fs.rmSync(prevRoot, { recursive: true, force: true });
  stackState = 'stopped';
  writeEndpoint();
  return json(res, 200, { ok: true });
}

// ============================================================
// 备份 / 恢复
// ============================================================

/** 归档里允许出现的顶层目录。data/ 下就这三棵是「数据」，compiles 是缓存不备份。 */
const RESTORE_ALLOWED_TOPS = ['mongo', 'redis', 'overleaf'];

/**
 * 校验归档成员路径，非法就抛错（恢复前的最后一道闸）。
 *
 * 为什么不靠 `tar --absolute-names=false`：那只能挡住绝对路径，挡不住 `../`。
 * 归档放在共享文件夹——用户（以及任何能写那个目录的程序）都能往里丢东西，
 * 所以必须自己按成员列表逐个判。
 *
 * 抽成纯函数是为了能单测：`node agent.js` 会起服务，没法 import。
 */
function validateArchiveMembers(members) {
  if (!Array.isArray(members) || members.length === 0) throw new Error('归档是空的');
  for (const member of members) {
    if (member.startsWith('/')) throw new Error(`归档包含绝对路径：${member}`);
    if (member.includes('..')) throw new Error(`归档包含上跳路径：${member}`);
    const top = member.split('/')[0];
    if (RESTORE_ALLOWED_TOPS.indexOf(top) < 0) {
      throw new Error(`归档包含白名单外的目录：${member}`);
    }
  }
}

async function doBackup(body, task) {
  const scope = String((body && body.scope) || 'all');
  // 范围名和 data/ 下的真实目录名不是一一对应：'files' 指的是 overleaf 附录目录。
  // 早期版本直接把 scope 当目录名用，于是 scope=files 会去 tar 一个不存在的
  // data/files，一个归档都不生成却照样报「备份完成」——真出事时才发现没有备份。
  const SCOPE_DIRS = {
    all: ['mongo', 'redis', 'overleaf'],
    mongo: ['mongo'],
    redis: ['redis'],
    files: ['overleaf'],
  };
  const targets = SCOPE_DIRS[scope];
  if (!targets) throw new Error(`未知备份范围：${scope}`);
  const backupsDir = path.join(SHARE, 'backups');
  fs.mkdirSync(backupsDir, { recursive: true });
  const stamp = new Date().toISOString().replace(/[:.]/g, '-');
  const created = [];
  let index = 0;
  for (const target of targets) {
    report(task, Math.round((index / targets.length) * 100), `归档 ${target}`);
    const src = path.join(DATA_DIR, target);
    if (!fs.existsSync(src)) continue;
    const out = path.join(backupsDir, `ayakaleaf-${target}-${stamp}.tar.gz`);
    const result = spawnSync('tar', ['czf', out, '-C', DATA_DIR, target], { encoding: 'utf8' });
    if (result.status !== 0) throw new Error(`归档 ${target} 失败：${result.stderr}`);
    created.push(out);
    index += 1;
  }
  // 零归档不能算成功：调用方（尤其是 UI）会把「完成」当成「我有备份了」。
  if (created.length === 0) throw new Error('没有可备份的数据目录（服务可能还没初始化）');
  report(task, 100, '备份完成');
  return { archives: created };
}

async function doRestore(body, task) {
  if (stackState !== 'stopped') {
    throw new Error('恢复前必须先停止服务（运行中恢复会写出损坏的数据库）');
  }
  const archive = String((body && body.archive) || '');
  if (!archive) throw new Error('缺少归档名');
  // 目录白名单：归档只能落在 data/ 下，防止路径穿越写到系统目录。
  const base = path.basename(archive);
  if (base !== archive) throw new Error('归档名不能包含路径分隔符');
  const file = path.join(SHARE, 'backups', base);
  if (!fs.existsSync(file)) throw new Error(`归档不存在：${base}`);
  // 归档放在共享文件夹里，那是用户可写的位置：解包前先列成员，只放行三棵子树。
  // 光校验归档*名*不够——归档*内容*才决定 tar 往哪里写。
  const listed = spawnSync('tar', ['tzf', file], { encoding: 'utf8', maxBuffer: 32 * 1024 * 1024 });
  if (listed.status !== 0) throw new Error(`归档无法读取：${listed.stderr}`);
  const members = String(listed.stdout || '').split('\n').filter((line) => line.length > 0);
  validateArchiveMembers(members);
  report(task, 30, '解包归档');
  const result = spawnSync('tar', ['xzf', file, '-C', DATA_DIR, '--no-same-owner'], { encoding: 'utf8' });
  if (result.status !== 0) throw new Error(`恢复失败：${result.stderr}`);
  report(task, 100, '恢复完成，请启动服务');
}

// ============================================================
// 账号 / 运维
// ============================================================

/** 把邮箱提升为管理员。matchedCount 让调用方能区分「改到了人」与「没这个人」。 */
async function handleGrant(res, body) {
  const email = String((body && body.email) || '');
  if (!email) return json(res, 400, { code: 'invalid_email', message: '缺少邮箱' });
  const script = `
    const r = db.users.updateOne({ email: ${JSON.stringify(email)} }, { $set: { isAdmin: true } });
    print(JSON.stringify({ matchedCount: r.matchedCount }));
  `;
  const result = spawnSync(resolveNativeBin('mongosh'), [
    '--quiet', '--port', '27017', 'sharelatex', '--eval', script,
  ], { encoding: 'utf8', timeout: 30000 });
  const out = (result.stdout || '').trim();
  let matched = 0;
  try {
    matched = JSON.parse(out.slice(out.lastIndexOf('{'))).matchedCount || 0;
  } catch (_) {
    log(`grant 输出无法解析：${out} ${result.stderr}`);
  }
  return json(res, 200, { matchedCount: matched });
}

// ============================================================
// 服务端账号管理（US-H）
// ============================================================

/**
 * mongosh 执行器：账号查询/变更统一走这里。
 *
 * 输出协议：脚本必须以 `print('@@RESULT@@' + JSON.stringify(...))` 收尾，
 * 这里按哨兵截取解析——mongosh 会把版本横幅/弃用警告混进 stdout，按行数或
 * 首字符猜 JSON 边界迟早翻车。连不上 Mongo 时按错误文本给可读原因。
 */
function mongoUsersExec(script, timeoutMs) {
  const result = spawnSync(resolveNativeBin('mongosh'),
    ['--quiet', '--port', '27017', 'sharelatex', '--eval', script],
    { encoding: 'utf8', timeout: timeoutMs || 30000, maxBuffer: 8 * 1024 * 1024 });
  const out = String(result.stdout || '');
  const stderrText = String(result.stderr || '').trim();
  const marker = out.indexOf('@@RESULT@@');
  if (marker < 0) {
    const tail = `${out.trim()} ${stderrText}`.trim().slice(0, 300);
    if (/ECONNREFUSED|MongoNetworkError|MongoServerSelectionError/i.test(tail)) {
      throw new Error('MongoDB 未启动或无法连接：请先在服务台启动服务');
    }
    throw new Error(tail.length > 0 ? tail : 'mongosh 无输出');
  }
  const text = out.slice(marker + '@@RESULT@@'.length).trim();
  const end = Math.max(text.lastIndexOf(']'), text.lastIndexOf('}'));
  if (end < 0) throw new Error('mongosh 输出无法解析');
  return JSON.parse(text.slice(0, end + 1));
}

/** 密码哈希模块（resetPassword 用）：优先复用 web 服务自带的 bcrypt，避免重复编译。 */
let bcryptModule = null;
function loadBcrypt() {
  if (bcryptModule !== null) return bcryptModule;
  const candidates = [
    path.join(SERVICES_DIR, 'web', 'node_modules', 'bcrypt'),
    path.join(SERVICES_DIR, 'web', 'node_modules', 'bcryptjs'),
    'bcrypt',
  ];
  for (const candidate of candidates) {
    try {
      const mod = require(candidate);
      if (mod && typeof mod.hashSync === 'function') {
        bcryptModule = mod;
        return bcryptModule;
      }
    } catch (_) {
      // 该候选不可用（未安装/ABI 不符）：试下一个。
    }
  }
  return null;
}

/** GET /admin/users：全量账号 → ServerAccountView[]（plan D25 契约）。 */
async function handleAdminUsersList(res) {
  const script = `
    const users = db.users.find({}, {
      email: 1, emails: 1, first_name: 1, last_name: 1,
      isAdmin: 1, suspended: 1, collabMark: 1, createdAt: 1,
    }).sort({ createdAt: 1 }).limit(500).toArray();
    print('@@RESULT@@' + JSON.stringify(users.map(function (u) {
      const email = (u.emails && u.emails[0] && u.emails[0].email) ? u.emails[0].email : (u.email || '');
      return {
        email: email,
        role: u.isAdmin === true ? 'admin' : 'user',
        isAdmin: u.isAdmin === true,
        collabMark: u.collabMark === true,
        displayName: [u.first_name, u.last_name].filter(function (n) { return !!n; }).join(' '),
        status: u.suspended === true ? 'SUSPENDED' : 'ACTIVE',
      };
    })));
  `;
  try {
    const users = mongoUsersExec(script, 30000);
    if (!Array.isArray(users)) throw new Error('账号列表格式异常');
    return json(res, 200, users);
  } catch (e) {
    return json(res, 503, { code: 'mongo_unavailable', message: `账号列表读取失败：${e.message}` });
  }
}

/**
 * POST /admin/users：suspend / restore / resetPassword / grantAdmin / revokeAdmin。
 *
 * 匹配条件同时试 `emails.email`（新 schema）与顶层 `email`（旧 schema）：
 * 登录与开户走的都是 emails 数组，但历史数据/提权通道可能只有顶层字段，
 * $or 两边都覆盖，任何一代 schema 都不会静默 404。未知 email 统一 404（plan 契约）。
 */
const ADMIN_USER_ACTIONS = ['suspend', 'restore', 'resetPassword', 'grantAdmin', 'revokeAdmin'];

async function handleAdminUsersAction(res, body) {
  const action = String((body && body.action) || '');
  const email = String((body && body.email) || '').trim().toLowerCase();
  if (!ADMIN_USER_ACTIONS.includes(action)) {
    return json(res, 400, { code: 'bad_action', message: `action 仅支持 ${ADMIN_USER_ACTIONS.join(' / ')}` });
  }
  if (!/^[^\s@]+@[^\s@]+$/.test(email)) {
    return json(res, 400, { code: 'invalid_email', message: `邮箱格式无效：${email || '(空)'}` });
  }

  let update = null;
  let newPassword = '';
  if (action === 'suspend') {
    update = { $set: { suspended: true } };
  } else if (action === 'restore') {
    update = { $set: { suspended: false } };
  } else if (action === 'grantAdmin') {
    update = { $set: { isAdmin: true } };
  } else if (action === 'revokeAdmin') {
    update = { $set: { isAdmin: false } };
  } else {
    // resetPassword：新明文口令只随本响应返回一次，绝不写日志/心跳。
    const mod = loadBcrypt();
    if (!mod) {
      return json(res, 503, { code: 'bcrypt_missing', message: '无法加载密码哈希模块（服务栈不完整），请先完成服务栈安装' });
    }
    newPassword = crypto.randomBytes(16).toString('base64url');
    const hash = mod.hashSync(newPassword, 10);
    update = { $set: { hashedPassword: hash } };
  }

  const query = { $or: [{ 'emails.email': email }, { email }] };
  const script = `
    const r = db.users.updateOne(${JSON.stringify(query)}, ${JSON.stringify(update)});
    print('@@RESULT@@' + JSON.stringify({ matchedCount: r.matchedCount }));
  `;
  try {
    const result = mongoUsersExec(script, 60000);
    const matched = (result && result.matchedCount) || 0;
    if (matched === 0) {
      return json(res, 404, { code: 'user_not_found', message: `账号 ${email} 不存在` });
    }
    log(`账号操作 ${action} 已执行（${email}）`);
    const payload = { matchedCount: 1 };
    if (action === 'resetPassword') payload.newPassword = newPassword;
    return json(res, 200, payload);
  } catch (e) {
    return json(res, 503, { code: 'mongo_unavailable', message: `账号操作失败：${e.message}` });
  }
}

/**
 * 接收 Pro 功能环境变量（含机密），写入 etc/pro-features.env。
 *
 * 为什么机密要走这条 HTTP 而不是像 settings.json 一样由 AMCL 直接写共享文件夹：
 * 共享文件夹是用户可见的普通目录，把 AI key / OAuth secret 明文写进去，等于
 * 让任何能读到那个目录的程序（以及任何一次「把目录打包发我看看」）拿到凭据。
 * Agent 通道有 Bearer 鉴权，落点在虚机内部，权限 0600。
 *
 * 指纹由 AMCL 算好一起送来：Agent 不重复实现「哪些变量算进指纹」的规则，
 * 只负责比较与落盘——两处各算一次迟早会算出不一样的结果。
 */
async function handleFeatureEnv(res, body) {
  const pairs = Array.isArray(body && body.env) ? body.env : [];
  const fingerprint = String((body && body.fingerprint) || '').trim();
  const lines = [];
  for (const pair of pairs) {
    if (!pair || typeof pair.key !== 'string') continue;
    const key = pair.key.trim();
    // 只允许合法的 shell 变量名：env 文件是按行解析的，key 里混进空白或 `=`
    // 会把整行解释成别的东西。
    if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(key)) continue;
    const value = pair.value === undefined || pair.value === null ? '' : String(pair.value);
    // 值里的换行会截断成两条变量，直接拒绝比静默截断好。
    if (value.indexOf('\n') >= 0) {
      return json(res, 400, { code: 'invalid_value', message: `变量 ${key} 的值包含换行` });
    }
    lines.push(`${key}=${value}`);
  }

  const target = path.join(ETC_DIR, 'pro-features.env');
  const stampPath = path.join(ETC_DIR, 'feature-fingerprint');
  let previous = '';
  try {
    previous = fs.readFileSync(stampPath, 'utf8').trim();
  } catch (_) {
    previous = '';
  }

  fs.mkdirSync(ETC_DIR, { recursive: true });
  // 空行也照写：配置全关时必须让文件存在且为空，否则旧的变量会一直生效——
  // 「关掉 AI 但 AI 还在」是最难自证的那种 bug。
  fs.writeFileSync(target, lines.length > 0 ? `${lines.join('\n')}\n` : '', { mode: 0o600 });
  fs.writeFileSync(stampPath, `${fingerprint}\n`, { mode: 0o600 });
  log(`已更新功能环境变量 ${lines.length} 项，指纹 ${previous || '(空)'} → ${fingerprint || '(空)'}`);
  return json(res, 200, { changed: previous !== fingerprint, fingerprint, count: lines.length });
}

/** 漂移重建：只重启受影响的进程，不做全栈重启。 */
async function handleRestartChanged(res, body) {
  const names = Array.isArray(body && body.services) ? body.services : [];
  let restarted = 0;
  // nginx 在重启前必须重渲染配置：漂移路径（语言/端口/局域网开关变化，US8/US13）
  // 走的就是这里，直接 startOne 会带着旧 conf.d 起来——「关了局域网访问但局域网
  // 还能连」「勾了日语但页脚没有」都是这里漏了。两个渲染都是纯覆盖写，幂等。
  if (names.indexOf('nginx') >= 0) {
    renderNginx();
    renderLanguageConfig();
  }
  for (const name of names) {
    const def = SERVICE_DEFS.find((d) => d.name === name);
    if (!def) continue;
    const p = processes.get(name);
    if (p && p.child) {
      p.stopping = true;
      p.child.kill('SIGTERM');
      await waitExit(p, 10000);
    }
    processes.delete(name);
    startOne(def);
    restarted += 1;
  }
  return json(res, 200, { restarted });
}

/** 白名单命令：绝不执行任意字符串。新增能力必须在这里显式加分支。 */
async function handleExec(res, body) {
  const command = String((body && body.command) || '');
  const argv = Array.isArray(body && body.args) ? body.args.map(String) : [];
  let stdout = '';
  let exitCode = 0;
  switch (command) {
    case 'mongo-ping': {
      const r = spawnSync(resolveNativeBin('mongosh'), ['--quiet', '--eval', 'db.adminCommand({ping:1}).ok'],
        { encoding: 'utf8', timeout: 15000 });
      stdout = (r.stdout || '').trim(); exitCode = r.status || 0;
      break;
    }
    case 'nginx-reload': {
      const r = spawnSync('nginx', ['-s', 'reload', '-c', path.join(ETC_DIR, 'nginx.conf')],
        { encoding: 'utf8', timeout: 15000 });
      stdout = (r.stdout || '').trim(); exitCode = r.status || 0;
      break;
    }
    case 'symbol-patch': {
      // 符号面板补丁：把 AMCL 侧写的脚本注入 web 静态资源目录（幂等覆盖）。
      const src = path.join(SHARE, 'bootstrap', 'symbol-patch.js');
      const dst = path.join(SERVICES_DIR, 'public', 'js', 'symbol-patch.js');
      if (fs.existsSync(src)) {
        fs.mkdirSync(path.dirname(dst), { recursive: true });
        fs.copyFileSync(src, dst);
        stdout = 'patched';
      } else {
        stdout = 'skipped: missing symbol-patch.js'; exitCode = 1;
      }
      break;
    }
    default:
      return json(res, 400, { code: 'unsupported_command', message: `不支持的命令：${command}` });
  }
  return json(res, 200, { stdout, exitCode, argv });
}

// ============================================================
// MCP AI Agent 端点（US-G）
// ============================================================

/**
 * 契约见 spec US-G / plan D24：独立 HTTP 服务 :8090，MCP JSON-RPC 2.0 over HTTP，
 * 六个 overleaf_* 工具。与 8317 的 Agent API 是两个面：
 *   - 8317 面：AMCL 专用，Bearer = 部署令牌，管栈；
 *   - 8090 面：AI 客户端用，Bearer = 部署令牌的独立派生值，只碰文档/编译。
 *
 * 随栈启停：栈起来才 listen，停栈即 close——栈停着的时候 AI 客户端应当
 * 「连接失败」而不是「连上但什么都干不了」（AC4）。
 *
 * 令牌派生：sha256(前缀:TOKEN:salt)，salt 落 etc/mcp-salt（0600）。这样
 * 「重新部署换 --token」与「设置页一键重置（重生 salt）」都让旧令牌下一次
 * 请求即 401（AC5），且 MCP 令牌永不单独落盘明文。
 */
const MCP_PORT = 8090;
const MCP_SALT_FILE = path.join(ETC_DIR, 'mcp-salt');
const MCP_DEFAULT_PROJECT_FILE = path.join(ETC_DIR, 'mcp-default-project');
const PROJECT_ID_RE = /^[0-9a-f]{24}$/;
// Overleaf 内部服务端口（与 SERVICE_DEFS 一致）：读写走 document-updater
// ——那是编辑器保存的确切通道（更新内存 + 落盘 docstore + 广播实时事件），
// 所以 MCP 写入「实时可见」；编译走 clsi；上传走 filestore。
const DU_PORT = 3003;
const CLSI_PORT = 3013;
const FILESTORE_PORT = 3009;

let mcpServer = null;

class McpProtocolError extends Error {
  constructor(code, message) {
    super(message);
    this.code = code;
  }
}

function mcpSalt() {
  try {
    const saved = fs.readFileSync(MCP_SALT_FILE, 'utf8').trim();
    if (saved) return saved;
  } catch (_) {
    // 首次访问：走下面的生成路径。
  }
  const salt = crypto.randomBytes(16).toString('hex');
  fs.mkdirSync(ETC_DIR, { recursive: true });
  fs.writeFileSync(MCP_SALT_FILE, `${salt}\n`, { mode: 0o600 });
  return salt;
}

function mcpToken() {
  return crypto.createHash('sha256').update(`ayakaleaf-mcp-v1:${TOKEN}:${mcpSalt()}`).digest('base64url');
}

function mcpDefaultProjectIdRaw() {
  try {
    const saved = fs.readFileSync(MCP_DEFAULT_PROJECT_FILE, 'utf8').trim().toLowerCase();
    return PROJECT_ID_RE.test(saved) ? saved : '';
  } catch (_) {
    return '';
  }
}

// ---- Agent API（8317 面）：供 AMCL 设置页读配置 / 选默认项目 / 重置令牌 ----

async function handleMcpConfigGet(res) {
  return json(res, 200, {
    port: MCP_PORT,
    token: mcpToken(),
    defaultProjectId: mcpDefaultProjectIdRaw(),
    enabled: mcpServer !== null,
  });
}

async function handleMcpConfigSet(res, body) {
  const id = String((body && body.defaultProjectId) || '').trim().toLowerCase();
  if (id && !PROJECT_ID_RE.test(id)) {
    return json(res, 400, { code: 'invalid_project', message: 'projectId 无效（应为 24 位十六进制）' });
  }
  fs.mkdirSync(ETC_DIR, { recursive: true });
  fs.writeFileSync(MCP_DEFAULT_PROJECT_FILE, id ? `${id}\n` : '');
  return json(res, 200, { defaultProjectId: id });
}

async function handleMcpResetToken(res) {
  // 重生 salt → 派生值立即变化，旧令牌下一次请求即 401（AC5）。
  const salt = crypto.randomBytes(16).toString('hex');
  fs.mkdirSync(ETC_DIR, { recursive: true });
  fs.writeFileSync(MCP_SALT_FILE, `${salt}\n`, { mode: 0o600 });
  log('MCP 令牌已重置（旧令牌即刻失效）');
  return json(res, 200, { token: mcpToken() });
}

/** GET /mcp/projects：设置页「默认项目」选择的数据源（复用工具层的项目查询）。 */
async function handleMcpProjects(res) {
  try {
    const projects = mcpListProjects();
    if (!Array.isArray(projects)) throw new Error('项目列表格式异常');
    return json(res, 200, projects);
  } catch (e) {
    return json(res, 503, { code: 'mongo_unavailable', message: `项目列表读取失败：${e.message}` });
  }
}

// ---- MCP 服务本体（8090 面）----

function mcpListen() {
  if (mcpServer) return;
  // 开放问题 8 定案（US13 / T066）：MCP 端点**默认不对局域网开放**——局域网
  // 开关打开也不改这里的绑定。监听收窄到 NAT 接口（设备经它可达，见
  // endpoint.json 的 ip），而不是 0.0.0.0；配合 Bearer 门禁（错误令牌 401）
  // 构成「仅 VM 网络面 + 令牌鉴权」两道约束。拿不到 NAT 地址（路由查询失败）
  // 时 primaryIp 退回环——宁可设备侧 AI 客户端连不上重试，也不扩大暴露面。
  const bindIp = primaryIp();
  const server = http.createServer((req, res) => { void handleMcpRequest(req, res); });
  server.on('error', (e) => {
    log(`MCP 端口 ${MCP_PORT} 监听失败（绑定 ${bindIp}）：${e && e.message}`);
    if (mcpServer === server) mcpServer = null;
  });
  server.listen(MCP_PORT, bindIp, () => {
    log(`MCP 端点已开启：${bindIp}:${MCP_PORT}（随栈启停，不对局域网开放）`);
  });
  mcpServer = server;
}

function mcpClose() {
  if (!mcpServer) return;
  const server = mcpServer;
  mcpServer = null;
  try { server.close(); } catch (_) { /* 已关闭 */ }
  log('MCP 端点已随栈关闭');
}

async function handleMcpRequest(req, res) {
  try {
    // 鉴权先行：失败 401，不读 body、不回任何项目信息（AC3）。
    const auth = req.headers.authorization || '';
    const provided = auth.startsWith('Bearer ') ? auth.slice(7) : '';
    if (!timingSafeEqual(provided, mcpToken())) {
      return json(res, 401, { error: 'unauthorized' });
    }
    if (req.method !== 'POST') return json(res, 405, { error: 'method_not_allowed' });
    const body = await readJson(req);
    if (!body || typeof body !== 'object' || body.id === undefined) {
      // JSON-RPC notification（无 id）：按约定不需要响应体。
      res.writeHead(202);
      return res.end();
    }
    const params = body.params && typeof body.params === 'object' ? body.params : {};
    try {
      const result = await mcpDispatch(String(body.method || ''), params);
      return json(res, 200, { jsonrpc: '2.0', id: body.id, result });
    } catch (e) {
      if (e instanceof McpProtocolError) {
        return json(res, 200, { jsonrpc: '2.0', id: body.id, error: { code: e.code, message: e.message } });
      }
      log(`MCP 调度内部错误：${e && e.stack ? e.stack : e}`);
      return json(res, 200, { jsonrpc: '2.0', id: body.id, error: { code: -32603, message: '服务内部错误' } });
    }
  } catch (e) {
    log(`MCP 请求处理异常：${e && e.message}`);
    try { json(res, 500, { error: 'internal' }); } catch (_) { /* 已响应 */ }
  }
}

async function mcpDispatch(method, params) {
  if (method === 'initialize') {
    // 协议版本回显客户端请求值：客户端降级连接时不必二次协商。
    const requested = params && params.protocolVersion ? String(params.protocolVersion) : '';
    return {
      protocolVersion: requested || '2024-11-05',
      capabilities: { tools: {} },
      serverInfo: { name: 'ayakaleaf-mcp', version: readStackVersion() || '0.0.0' },
    };
  }
  if (method === 'ping') return {};
  if (method === 'tools/list') {
    return {
      tools: MCP_TOOLS.map((t) => ({ name: t.name, description: t.description, inputSchema: t.inputSchema })),
    };
  }
  if (method === 'tools/call') {
    const name = String((params && params.name) || '');
    const tool = MCP_TOOLS.find((t) => t.name === name);
    if (!tool) throw new McpProtocolError(-32602, `未知工具：${name || '(空)'}`);
    const toolArgs = params && params.arguments && typeof params.arguments === 'object' ? params.arguments : {};
    try {
      const text = await tool.run(toolArgs);
      return { content: [{ type: 'text', text: String(text) }], isError: false };
    } catch (e) {
      // 工具业务失败按 MCP 惯例回 isError，而不是 JSON-RPC error——
      // 客户端要能区分「协议坏了」与「这个文件不存在」。
      return { content: [{ type: 'text', text: `工具执行失败：${(e && e.message) || e}` }], isError: true };
    }
  }
  throw new McpProtocolError(-32601, `未知 method：${method || '(空)'}`);
}

// ---- 六工具实现 ----

/**
 * 内部服务 HTTP 客户端：JSON 请求/响应 + 非 2xx 抛可读错误。
 * 全部走 127.0.0.1（服务都在本机），不经过 nginx——少一层反代少一层变量。
 */
async function overleafFetch(port, method, urlPath, bodyObj) {
  const res = await fetch(`http://127.0.0.1:${port}${urlPath}`, {
    method,
    headers: bodyObj !== undefined ? { 'Content-Type': 'application/json' } : {},
    body: bodyObj !== undefined ? JSON.stringify(bodyObj) : undefined,
  });
  const text = await res.text();
  if (!res.ok) {
    throw new Error(`内部服务(${port}) ${method} ${urlPath} 返回 ${res.status}：${text.slice(0, 200) || '(无正文)'}`);
  }
  if (!text) return {};
  try {
    return JSON.parse(text);
  } catch (_) {
    throw new Error(`内部服务(${port}) 响应无法解析：${text.slice(0, 120)}`);
  }
}

function mcpListProjects() {
  const script = `
    const ps = db.projects.find({}, { name: 1, lastUpdated: 1 })
      .sort({ lastUpdated: -1 }).limit(50).toArray();
    print('@@RESULT@@' + JSON.stringify(ps.map(function (p) {
      return { id: String(p._id), name: p.name };
    })));
  `;
  return mongoUsersExec(script, 30000);
}

/** 读单个项目文档（含 rootFolder 树）。pid 必须先过 24hex 校验再插值。 */
function mcpProjectDoc(pid, projection) {
  const script = `
    const p = db.projects.findOne({ _id: ObjectId("${pid}") }, ${projection});
    print('@@RESULT@@' + JSON.stringify(p));
  `;
  return mongoUsersExec(script, 30000);
}

/** 项目树拍平成 { path, kind: 'doc' | 'file', id } 列表（递归 folder/docs/fileRefs）。 */
function flattenProjectTree(rootFolder) {
  const files = [];
  const walk = (folder, prefix) => {
    if (!folder) return;
    for (const doc of folder.docs || []) {
      files.push({ path: prefix + doc.name, kind: 'doc', id: String(doc._id) });
    }
    for (const ref of folder.fileRefs || []) {
      files.push({ path: prefix + ref.name, kind: 'file', id: String(ref._id) });
    }
    for (const sub of folder.folders || []) {
      walk(sub, `${prefix}${sub.name}/`);
    }
  };
  walk(rootFolder, '');
  return files;
}

function mcpNormalizePath(raw) {
  const p = String(raw || '').replace(/\\/g, '/').replace(/^\/+/, '');
  if (!p || p.split('/').includes('..') || p.includes('\0')) {
    throw new Error(`文件路径无效：${raw || '(空)'}`);
  }
  return p;
}

function mcpRequireProjectId(args) {
  const raw = String((args && args.projectId) || '').trim().toLowerCase();
  if (raw && !PROJECT_ID_RE.test(raw)) {
    throw new Error(`projectId 无效：${raw}（应为 24 位十六进制）`);
  }
  return raw;
}

/** 解析目标项目：显式参数 > 设置页默认 > 最新项目。 */
function mcpResolveProject(args) {
  let id = mcpRequireProjectId(args);
  if (!id) id = mcpDefaultProjectIdRaw();
  if (!id) {
    const projects = mcpListProjects();
    if (!Array.isArray(projects) || projects.length === 0) {
      throw new Error('虚机内还没有任何 Overleaf 项目：请先在 Ayakaleaf 工作台创建项目');
    }
    id = String(projects[0].id || '').toLowerCase();
  }
  if (!PROJECT_ID_RE.test(id)) throw new Error(`projectId 无效：${id}`);
  return id;
}

function mcpProjectTreeOf(pid) {
  const doc = mcpProjectDoc(pid, '{ name: 1, rootFolder: 1, rootDoc_id: 1 }');
  if (!doc) throw new Error(`项目不存在：${pid}`);
  return doc;
}

async function mcpToolContext() {
  let projects = [];
  try {
    projects = mcpListProjects();
  } catch (e) {
    throw new Error(`项目列表读取失败：${e.message}`);
  }
  const defaultId = mcpDefaultProjectIdRaw() ||
    (projects.length > 0 ? String(projects[0].id || '').toLowerCase() : '');
  let defaultProject = null;
  let overview = [];
  if (defaultId) {
    try {
      const p = mcpProjectTreeOf(defaultId);
      defaultProject = { id: defaultId, name: p.name || '' };
      overview = flattenProjectTree(p.rootFolder).slice(0, 80);
    } catch (_) {
      // 默认项目读不出（Mongo 抖动/项目被删）：概览留空，其余照常返回。
    }
  }
  return JSON.stringify({
    service: 'Ayakaleaf（本地 Overleaf 融合引擎）',
    status: stackState,
    stackVersion: readStackVersion(),
    stackVariant: readStackVariant(),
    projects: projects.slice(0, 20),
    defaultProject,
    defaultProjectFiles: overview,
    usage: '工具用法：overleaf_list_files 列出文件；overleaf_read_file 读取文档；'
      + 'overleaf_write_file 写入已有文档（与编辑器保存同通道，实时可见）；'
      + 'overleaf_compile 编译项目；overleaf_upload_file 上传新文件（base64）。'
      + '未指定 projectId 时使用默认项目。',
  }, null, 2);
}

async function mcpToolListFiles(args) {
  const pid = mcpResolveProject(args);
  const p = mcpProjectTreeOf(pid);
  const files = flattenProjectTree(p.rootFolder);
  return JSON.stringify({ projectId: pid, name: p.name || '', total: files.length, files }, null, 2);
}

async function mcpToolReadFile(args) {
  const pid = mcpResolveProject(args);
  const target = mcpNormalizePath(args && args.path);
  const p = mcpProjectTreeOf(pid);
  const entry = flattenProjectTree(p.rootFolder).find((f) => f.path === target);
  if (!entry) {
    throw new Error(`文件不存在：${target}（可先调 overleaf_list_files 查看文件清单）`);
  }
  if (entry.kind !== 'doc') {
    throw new Error(`${target} 是上传的二进制文件，不支持文本读取`);
  }
  // 走 document-updater 的 getDoc：拿到的是与编辑器一致的最新内容（含未落盘聚合）。
  const doc = await overleafFetch(DU_PORT, 'GET', `/project/${pid}/${entry.id}`);
  const lines = Array.isArray(doc.lines) ? doc.lines : [];
  return JSON.stringify({
    projectId: pid,
    path: target,
    docId: entry.id,
    version: doc.version,
    content: lines.join('\n'),
  }, null, 2);
}

async function mcpToolWriteFile(args) {
  const pid = mcpResolveProject(args);
  const target = mcpNormalizePath(args && args.path);
  const content = args && args.content !== undefined ? String(args.content) : '';
  const p = mcpProjectTreeOf(pid);
  const entry = flattenProjectTree(p.rootFolder).find((f) => f.path === target);
  if (!entry) {
    throw new Error(`文件不存在：${target}。请先在 Overleaf 编辑器中创建该文档，或用 overleaf_upload_file 上传新文件`);
  }
  if (entry.kind !== 'doc') {
    throw new Error(`${target} 是上传的二进制文件，不支持文本写入`);
  }
  // 与编辑器保存同通道：先取当前版本，再整篇覆盖 setDoc——document-updater
  // 更新内存版本、异步落盘 docstore、广播实时事件，工作台数秒内可见（AC2）。
  const current = await overleafFetch(DU_PORT, 'GET', `/project/${pid}/${entry.id}`);
  await overleafFetch(DU_PORT, 'POST', `/project/${pid}/${entry.id}`, {
    lines: content.split('\n'),
    version: current.version,
    ranges: null,
  });
  return JSON.stringify({
    projectId: pid,
    path: target,
    written: true,
    bytes: Buffer.byteLength(content, 'utf8'),
  }, null, 2);
}

async function mcpToolCompile(args) {
  const pid = mcpResolveProject(args);
  const p = mcpProjectTreeOf(pid);
  const tree = flattenProjectTree(p.rootFolder);
  // 主文档：项目 rootDoc_id > main.tex > 首个文档。
  let rootDocId = String(p.rootDoc_id || '').toLowerCase();
  if (!PROJECT_ID_RE.test(rootDocId)) {
    const main = tree.find((f) => f.path === 'main.tex' && f.kind === 'doc');
    if (main) rootDocId = main.id;
    else rootDocId = (tree.find((f) => f.kind === 'doc') || { id: '' }).id;
  }
  const compileBody = { compile: { options: {} } };
  if (PROJECT_ID_RE.test(rootDocId)) compileBody.compile.rootDoc_id = rootDocId;
  const out = await overleafFetch(CLSI_PORT, 'POST', `/project/${pid}/compile`, compileBody);
  const c = out.compile || {};
  const status = String(c.status || 'unknown');
  return JSON.stringify({
    projectId: pid,
    status,
    outputFiles: (Array.isArray(c.outputFiles) ? c.outputFiles : [])
      .map((f) => ({ path: f.path, type: f.type })),
    hint: status === 'success'
      ? '编译成功：产物请在 Ayakaleaf 工作台的 PDF 面板查看'
      : '编译未成功：可在工作台查看错误日志（错误信息已汉化展示）',
  }, null, 2);
}

async function mcpToolUploadFile(args) {
  const pid = mcpResolveProject(args);
  const name = String((args && args.filename) || '').trim();
  const b64 = String((args && args.contentBase64) || '');
  if (!name || name.includes('/') || name.includes('\\') || name.includes('..') || name.length > 255) {
    throw new Error(`文件名无效：${name || '(空)'}`);
  }
  const bytes = Buffer.from(b64, 'base64');
  if (bytes.length === 0) {
    throw new Error('contentBase64 解码为空：请提供文件的 base64 内容');
  }
  // file_id 由 Agent 生成（24 位 hex，与树里的 ObjectId 兼容），原始字节 PUT 到 filestore。
  const fid = crypto.randomBytes(12).toString('hex');
  const res = await fetch(`http://127.0.0.1:${FILESTORE_PORT}/project/${pid}/file/${fid}`, {
    method: 'PUT',
    headers: { 'Content-Type': 'application/octet-stream' },
    body: bytes,
  });
  if (!res.ok) {
    const text = await res.text();
    throw new Error(`filestore 上传失败 ${res.status}：${text.slice(0, 200) || '(无正文)'}`);
  }
  // 挂进项目根目录的 fileRefs：树归 Overleaf 管，这里只 push 一条文件引用。
  const script = `
    const p = db.projects.findOne({ _id: ObjectId("${pid}") });
    if (!p) {
      print('@@RESULT@@' + JSON.stringify({ ok: false, error: 'project_not_found' }));
    } else {
      if (!p.rootFolder.fileRefs) { p.rootFolder.fileRefs = []; }
      p.rootFolder.fileRefs.push({
        _id: ObjectId("${fid}"),
        name: ${JSON.stringify(name)},
        created: new Date(),
      });
      db.projects.updateOne({ _id: p._id }, { $set: { rootFolder: p.rootFolder } });
      print('@@RESULT@@' + JSON.stringify({ ok: true }));
    }
  `;
  const r = mongoUsersExec(script, 30000);
  if (!r || r.ok !== true) {
    throw new Error(`文件已上传至 filestore 但挂载项目树失败：${JSON.stringify(r)}`);
  }
  return JSON.stringify({
    projectId: pid,
    filename: name,
    fileId: fid,
    uploaded: true,
    bytes: bytes.length,
  }, null, 2);
}

// ---- 文件夹同步（US-F / T102）：/sync/tree 与 /sync/doc ----

/**
 * /sync/doc 请求体上限：整篇文档原文（JSON 字符串），32MB 留足余量。
 * 通用 readJson 的 1MB 上限是为配置类请求设计的，同步路由独立读体。
 */
const SYNC_BODY_MAX_BYTES = 32 * 1024 * 1024;

/**
 * 项目文件树（供 App 端同步引擎做 docId / fileId 反查与上传定位）。
 *
 * 与 MCP overleaf_list_files 的区别：走 Agent API 面（App 鉴权调用）而非 MCP 面，
 * 返回结构化 JSON 对象而非文本——引擎每轮推送都要用，解析成本必须低。
 * mongo 不可达时 mcpProjectTreeOf 会抛错，这里映射为 404 project_not_found
 * （App 端据此提示「项目可能已删除」，与连接层 unreachable 区分开）。
 */
async function handleSyncTree(res, body) {
  const pid = String((body && body.projectId) || '').trim().toLowerCase();
  if (!PROJECT_ID_RE.test(pid)) {
    return json(res, 400, { code: 'bad_request', message: 'projectId 无效（应为 24 位十六进制）' });
  }
  let p;
  try {
    p = mcpProjectTreeOf(pid);
  } catch (e) {
    return json(res, 404, { code: 'project_not_found', message: String((e && e.message) || e) });
  }
  const files = flattenProjectTree(p.rootFolder).map((f) => ({
    path: f.path,
    kind: f.kind,
    id: f.id,
  }));
  return json(res, 200, {
    projectId: pid,
    name: p.name || '',
    rootFolderId: p.rootFolder && p.rootFolder._id ? String(p.rootFolder._id) : '',
    files,
  });
}

/**
 * 推送整篇文档（与编辑器保存同通道：doc-updater setDoc）。
 *
 * 冲突防线（FR-047「绝不静默覆盖」）：App 端随请求带上「上次同步成功时」的内容
 * 哈希 expectedSha256；这里先读远端当前内容算同一规则的哈希（lines 以 LF 拼接、
 * sha256 小写 hex——与 App 端 CRLF→LF 规范化后的哈希可比），不一致即远端已被
 * 改动 → 409 remote_conflict，App 跳过推送、交给 30s 拉取轮做三方合并。
 */
async function handleSyncDoc(res, body) {
  const pid = String((body && body.projectId) || '').trim().toLowerCase();
  const docId = String((body && body.docId) || '').trim().toLowerCase();
  if (!PROJECT_ID_RE.test(pid) || !PROJECT_ID_RE.test(docId)) {
    return json(res, 400, { code: 'bad_request', message: 'projectId/docId 无效（应为 24 位十六进制）' });
  }
  if (body === null || body === undefined || body.content === undefined) {
    return json(res, 400, { code: 'bad_request', message: '缺少 content（文档全文）' });
  }
  const content = String(body.content);
  const expectedSha256 = String((body && body.expectedSha256) || '').trim().toLowerCase();
  if (!/^[0-9a-f]{64}$/.test(expectedSha256)) {
    return json(res, 400, {
      code: 'bad_request',
      message: 'expectedSha256 无效（应为 64 位十六进制）——冲突防线不允许缺省',
    });
  }
  let current;
  try {
    current = await overleafFetch(DU_PORT, 'GET', `/project/${pid}/${docId}`);
  } catch (e) {
    const msg = String((e && e.message) || e);
    if (msg.includes('返回 404')) {
      return json(res, 404, { code: 'doc_not_found', message: '文档已在远端被删除，本次推送已跳过' });
    }
    throw e;
  }
  const lines = Array.isArray(current.lines) ? current.lines : [];
  const remoteSha256 = crypto.createHash('sha256')
    .update(Buffer.from(lines.join('\n'), 'utf8'))
    .digest('hex');
  if (remoteSha256 !== expectedSha256) {
    return json(res, 409, {
      code: 'remote_conflict',
      message: '远端文档在本轮同步后被修改，推送已跳过，等待下一轮拉取做冲突合并',
      remoteSha256,
    });
  }
  await overleafFetch(DU_PORT, 'POST', `/project/${pid}/${docId}`, {
    lines: content.split('\n'),
    version: current.version,
    ranges: null,
  });
  return json(res, 200, {
    projectId: pid,
    docId,
    written: true,
    bytes: Buffer.byteLength(content, 'utf8'),
  });
}

const MCP_TOOLS = [
  {
    name: 'overleaf_context',
    description: '获取 Ayakaleaf 服务状态、默认项目与文件树概览、工具上手说明',
    inputSchema: { type: 'object', properties: {}, additionalProperties: false },
    run: mcpToolContext,
  },
  {
    name: 'overleaf_list_files',
    description: '列出项目的全部文件路径（文档与上传文件）',
    inputSchema: {
      type: 'object',
      properties: { projectId: { type: 'string', description: '项目 ID（24 位十六进制），缺省用默认项目' } },
      additionalProperties: false,
    },
    run: mcpToolListFiles,
  },
  {
    name: 'overleaf_read_file',
    description: '读取项目内 LaTeX 文档的当前内容（与编辑器视图一致）',
    inputSchema: {
      type: 'object',
      properties: {
        projectId: { type: 'string', description: '项目 ID（24 位十六进制），缺省用默认项目' },
        path: { type: 'string', description: '文件路径，如 main.tex' },
      },
      required: ['path'],
      additionalProperties: false,
    },
    run: mcpToolReadFile,
  },
  {
    name: 'overleaf_write_file',
    description: '写入项目内已有文档（与编辑器保存同通道，工作台实时可见）',
    inputSchema: {
      type: 'object',
      properties: {
        projectId: { type: 'string', description: '项目 ID（24 位十六进制），缺省用默认项目' },
        path: { type: 'string', description: '文件路径，如 main.tex' },
        content: { type: 'string', description: '写入的完整文本内容' },
      },
      required: ['path', 'content'],
      additionalProperties: false,
    },
    run: mcpToolWriteFile,
  },
  {
    name: 'overleaf_compile',
    description: '编译项目并返回编译状态与产物清单',
    inputSchema: {
      type: 'object',
      properties: {
        projectId: { type: 'string', description: '项目 ID（24 位十六进制），缺省用默认项目' },
      },
      additionalProperties: false,
    },
    run: mcpToolCompile,
  },
  {
    name: 'overleaf_upload_file',
    description: '上传新文件（base64 编码）到项目根目录',
    inputSchema: {
      type: 'object',
      properties: {
        projectId: { type: 'string', description: '项目 ID（24 位十六进制），缺省用默认项目' },
        filename: { type: 'string', description: '文件名（不含路径分隔符）' },
        contentBase64: { type: 'string', description: '文件内容的 base64 编码' },
      },
      required: ['filename', 'contentBase64'],
      additionalProperties: false,
    },
    run: mcpToolUploadFile,
  },
];

// ============================================================
// 长任务框架
// ============================================================

/**
 * 立即返回 taskId，后台跑。
 * 为什么不用长连接：stack 安装可能持续数分钟，NAT 下的长连接容易被中间设备掐断，
 * 客户端也拿不到中间进度。
 */
function acceptTask(res, kind, runner) {
  const taskId = crypto.randomUUID();
  const task = {
    state: 'running', progress: 0, phase: '已受理', error: '', startedAt: Date.now(),
    logLines: [], logTail: '', result: null,
  };
  tasks.set(taskId, task);
  json(res, 200, { taskId, state: 'accepted' });

  setImmediate(async () => {
    try {
      await runner(task);
      task.state = 'done';
      task.progress = 100;
    } catch (e) {
      task.state = 'failed';
      task.error = String((e && e.message) || e);
      log(`${kind} 任务失败：${task.error}`);
    } finally {
      // 过期清理：任务表不能无限增长（长期运行会吃内存）。
      setTimeout(() => tasks.delete(taskId), TASK_RETENTION_MS).unref?.();
    }
  });
}

function report(task, progress, phase) {
  if (!task) return;
  task.progress = Math.max(0, Math.min(100, progress));
  task.phase = phase;
  log(`[task] ${progress}% ${phase}`);
}

// ============================================================
// tlmgr 宏包操作（US-D）
// ============================================================

/**
 * 宏包面板：search / install / remove 三个动作全走长任务协议。
 *
 * 安全边界：action 走白名单枚举、包名只放行 CTAN 命名字符集（字母数字开头 +
 * [A-Za-z0-9._+-]），参数经数组传给 spawn、不经 shell——即便上游契约被攻破，
 * 这里也拼不出任意命令。
 */
const TLMGR_ACTIONS = ['search', 'install', 'remove'];
const TLMGR_PKG_RE = /^[A-Za-z0-9][A-Za-z0-9._+-]{0,127}$/;
/** tlmgr 子进程硬超时：下载慢可以等，但挂死任务必须能被杀掉。 */
const TLMGR_TIMEOUT_MS = 15 * 60 * 1000;
/** 日志尾部上限：GET /tasks/{id} 每次轮询都带，不能无界增长。 */
const TASK_LOG_MAX_LINES = 60;
const TASK_LOG_MAX_BYTES = 16 * 1024;

function handleTlmgr(res, body) {
  const action = String((body && body.action) || '');
  const pkg = String((body && body.pkg) || '').trim();
  if (!TLMGR_ACTIONS.includes(action)) {
    return json(res, 400, { code: 'bad_action', message: 'action 仅支持 search / install / remove' });
  }
  if (!TLMGR_PKG_RE.test(pkg)) {
    return json(res, 400, { code: 'bad_package', message: `宏包名无效：${pkg || '(空)'}（仅允许字母数字与 . _ + -）` });
  }
  const bin = resolveTlmgr();
  if (!bin) {
    return json(res, 409, { code: 'texlive_missing', message: '未找到 tlmgr：stack 未安装或 TeX Live 缺失，请先完成服务栈安装' });
  }
  return acceptTask(res, `tlmgr-${action}`, (task) => runTlmgr(task, bin, action, pkg));
}

/** 日志尾部追加：保留最后 N 行、再按字节封顶，丢弃时保新不保旧。 */
function appendTaskLog(task, text) {
  if (!task || !text) return;
  const line = String(text).replace(/\s+$/, '');
  if (!line) return;
  task.logLines.push(line);
  if (task.logLines.length > TASK_LOG_MAX_LINES) {
    task.logLines.splice(0, task.logLines.length - TASK_LOG_MAX_LINES);
  }
  let tail = task.logLines.join('\n');
  if (Buffer.byteLength(tail, 'utf8') > TASK_LOG_MAX_BYTES) {
    tail = tail.slice(-TASK_LOG_MAX_BYTES);
  }
  task.logTail = tail;
}

/**
 * TeX Live 布局探查。标准 TeX Live 安装是 <root>/<year>/bin/<plat>/tlmgr，
 * stack 侧落点在 T105 定稿，这里对 ROOT/texlive 与 runtime/texlive 两处候选
 * 做容错扫描，最后回退系统 PATH——面板在布局调整前后都不至于直接 409。
 */
function resolveTlmgr() {
  const flat = [path.join(ROOT, 'texlive', 'bin', 'aarch64-linux', 'tlmgr')];
  const yearDirs = [];
  for (const root of [path.join(ROOT, 'texlive'), path.join(RUNTIME_DIR, 'texlive')]) {
    try {
      for (const entry of fs.readdirSync(root)) {
        yearDirs.push(path.join(root, entry, 'bin', 'aarch64-linux', 'tlmgr'));
      }
    } catch (_) {
      // 目录不存在：stack 未装或布局不同，继续下一候选。
    }
  }
  for (const candidate of [...yearDirs.reverse(), ...flat]) {
    if (fs.existsSync(candidate)) return candidate;
  }
  const which = spawnSync('bash', ['-c', 'command -v tlmgr'], { encoding: 'utf8', timeout: 5000 });
  const found = String((which && which.stdout) || '').trim();
  return found || null;
}

/** tlmgr 仓库地址（本地读取，不联网）：探测离线与联网重查都用它。 */
async function tlmgrRepository(bin) {
  try {
    const r = await spawnTlmgrCapture(bin, ['option', 'repository'], () => {});
    const m = String(r.output || '').match(/https?:\/\/\S+/);
    if (m) return m[0];
  } catch (_) {
    // 读不到仓库配置就回退官方镜像跳转器。
  }
  return 'https://mirror.ctan.org';
}

/** HTTP 可达性探测：拿到任意 HTTP 响应即视为联网（仅用于 tlmgr 前置离线判定）。 */
async function probeHttpReachable(url, timeoutMs) {
  try {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), timeoutMs);
    try {
      const res = await fetch(url, { method: 'HEAD', signal: controller.signal, redirect: 'follow' });
      return res.status > 0;
    } finally {
      clearTimeout(timer);
    }
  } catch (_) {
    return false;
  }
}

/**
 * 受控 tlmgr 执行：逐行回调 + 完整输出收集 + 硬超时击杀。
 * 输出截上限防止 search --reload 之类把整本 tlpdb 吐进内存。
 */
function spawnTlmgrCapture(bin, argv, onLine, timeoutMs) {
  const limit = timeoutMs || 120000;
  return new Promise((resolve) => {
    const child = spawn(bin, argv, { env: Object.assign({}, process.env, { PERL_BADLANG: '0' }) });
    let output = '';
    let pending = '';
    const feed = (chunk) => {
      output += chunk;
      if (output.length > 65536) output = output.slice(-65536);
      pending += chunk;
      const lines = pending.split('\n');
      pending = lines.pop();
      for (const line of lines) onLine(line);
    };
    const killer = setTimeout(() => {
      appendTaskLogSafe(onLine, `[agent] 超过 ${Math.round(limit / 1000)}s 未完成，强制中止`);
      try { child.kill('SIGKILL'); } catch (_) { /* 已退出 */ }
    }, limit);
    child.stdout.setEncoding('utf8');
    child.stderr.setEncoding('utf8');
    child.stdout.on('data', feed);
    child.stderr.on('data', feed);
    child.on('error', (e) => {
      clearTimeout(killer);
      onLine(`[agent] 启动失败：${e.message}`);
      resolve({ code: -1, output });
    });
    child.on('close', (code) => {
      clearTimeout(killer);
      if (pending) onLine(pending);
      resolve({ code: code === null ? -1 : code, output });
    });
  });
}

/** 超时击杀路径上的日志写入不能依赖 task 存活——空实现兜底。 */
function appendTaskLogSafe(onLine, text) {
  try { onLine(text); } catch (_) { /* 轮询回调抛错不影响击杀 */ }
}

async function runTlmgr(task, bin, action, pkg) {
  task.result = { pkg, action, installed: null };
  const feed = (line) => appendTaskLog(task, line);

  if (action === 'search') {
    report(task, 10, `查询 ${pkg}`);
    // tlmgr info 默认查本地 tlpdb（完整安装自带全年度包库，离线可用）；
    // 本地未命中再联网 --reload 重查一次，兼顾精简安装与离线明确报错。
    const first = await spawnTlmgrCapture(bin, ['info', '--data', 'name,installed', pkg], feed, 60000);
    if (first.code === 0) {
      task.result.installed = parseInstalledFlag(first.output);
      report(task, 90, '查询完成');
      return;
    }
    report(task, 40, '本地未命中，联网查询仓库');
    const repo = await tlmgrRepository(bin);
    if (!(await probeHttpReachable(repo, 8000))) {
      throw new Error(`本地宏包库未命中「${pkg}」，且引擎未联网：无法查询远端仓库，请检查网络后重试`);
    }
    const second = await spawnTlmgrCapture(bin, ['info', '--reload', '--data', 'name,installed', pkg], feed, 120000);
    if (second.code !== 0) {
      throw new Error(`仓库中未找到宏包「${pkg}」，请检查拼写后重试`);
    }
    task.result.installed = parseInstalledFlag(second.output);
    report(task, 90, '查询完成');
    return;
  }

  if (action === 'install') {
    // 联网前置探测：离线时明确失败，绝不带着半截网络状态进 install——
    // tlmgr 断在半路虽然不产生半安装，但报错是一堆英文堆栈，用户无从下手。
    report(task, 5, '检测网络连通性');
    const repo = await tlmgrRepository(bin);
    if (!(await probeHttpReachable(repo, 8000))) {
      throw new Error('引擎未联网：宏包安装需要从 TeX Live 仓库下载，请确认引擎网络后重试（未产生任何变更）');
    }
    report(task, 15, `开始安装 ${pkg}`);
  } else {
    report(task, 15, `开始卸载 ${pkg}`);
  }

  // 长任务进度：tlmgr 输出没有稳定的进度行，用 2s 定时微增给出「在动」的反馈，
  // 上限 90%——真实完成只由子进程退出决定。
  const ticker = setInterval(() => {
    if (task.progress < 90) task.progress = Math.min(90, task.progress + 2);
  }, 2000);
  ticker.unref?.();
  try {
    const r = await spawnTlmgrCapture(bin, [action, pkg], feed, TLMGR_TIMEOUT_MS);
    if (r.code !== 0) {
      throw new Error(translateTlmgrFailure(action, pkg, r.output, r.code));
    }
    task.result.installed = action === 'install';
  } finally {
    clearInterval(ticker);
  }
}

/** 解析 `tlmgr info --data name,installed` 的 `pkg,Yes/No` 行。 */
function parseInstalledFlag(output) {
  const m = String(output || '').match(/^\s*\S+,(Yes|No)\s*$/m);
  return m ? m[1] === 'Yes' : null;
}

/** tlmgr 英文报错翻译：面板只给用户看人话，原文留在日志尾部。 */
function translateTlmgrFailure(action, pkg, output, code) {
  const text = String(output || '');
  if (action === 'install') {
    if (/not present in package repository|unknown package|cannot find/i.test(text)) {
      return `仓库中未找到宏包「${pkg}」，请检查拼写后重试`;
    }
    if (/network|timed?\s*out|unreachable|could not (?:download|connect)|failed to download/i.test(text)) {
      return '下载失败：仓库连接中断或超时，请确认网络后重试（未产生半安装）';
    }
  }
  if (action === 'remove' && /not installed/i.test(text)) {
    return `宏包「${pkg}」尚未安装，无需卸载`;
  }
  return `tlmgr ${action} 失败（退出码 ${code}），详见日志尾部`;
}


// ============================================================
// stack 安装辅助
// ============================================================

async function loadManifest(channel, task) {
  report(task, 10, channel === 'offline' ? '读取离线清单' : '下载清单');
  const localManifest = path.join(SHARE, 'incoming', 'manifest.json');
  if (channel === 'offline' || fs.existsSync(localManifest)) {
    if (!fs.existsSync(localManifest)) throw new Error('离线安装缺少 incoming/manifest.json');
    return JSON.parse(fs.readFileSync(localManifest, 'utf8'));
  }
  // 在线渠道：清单地址由 AMCL 在 install.sh 里写入 etc/manifest-url
  const urlFile = path.join(ETC_DIR, 'manifest-url');
  if (!fs.existsSync(urlFile)) throw new Error('未配置在线清单地址（etc/manifest-url）');
  const url = fs.readFileSync(urlFile, 'utf8').trim();
  const res = await fetch(url);
  if (!res.ok) throw new Error(`清单下载失败 HTTP ${res.status}`);
  return await res.json();
}

/** 逐制品校验 SHA256。任何一项不匹配都中止——半个服务树比没装更危险。 */
function verifyArtifacts(manifest) {
  const artifacts = Array.isArray(manifest.artifacts) ? manifest.artifacts : [];
  for (const item of artifacts) {
    const file = path.join(SHARE, 'incoming', item.path);
    if (!fs.existsSync(file)) throw new Error(`制品缺失：${item.path}`);
    const digest = sha256File(file);
    if (item.sha256 && digest !== String(item.sha256).toLowerCase()) {
      throw new Error(`制品校验失败：${item.path}`);
    }
  }
}

function resolveStackArchive(channel, manifest) {
  // chunks 至少一片就走合并：build-stack.sh 的 7z -v 分卷哪怕单卷装得下也产
  // 出 .001 编号卷（manifest 只给 chunks 不给 archive），length > 1 的旧判定
  // 会让单分片包回退到不存在的 ayakaleaf-stack.7z 直接报「包缺失」。
  if (Array.isArray(manifest.chunks) && manifest.chunks.length > 0) {
    return mergeChunks(manifest.chunks);
  }
  const name = manifest.archive || 'ayakaleaf-stack.7z';
  const file = path.join(SHARE, 'incoming', name);
  if (!fs.existsSync(file)) throw new Error(`stack 包缺失：${name}`);
  return file;
}

/**
 * 分片合并。分片是为了绕开网盘单文件大小限制与断点续传。
 * 不用 shell `cat`：拼装路径来自 manifest，走 Node 流更可控且能校验总长。
 */
function mergeChunks(chunks) {
  const out = path.join(SHARE, 'incoming', 'ayakaleaf-stack.merged.7z');
  const fd = fs.openSync(out, 'w');
  try {
    for (const chunk of chunks) {
      const part = path.join(SHARE, 'incoming', chunk);
      if (!fs.existsSync(part)) throw new Error(`分片缺失：${chunk}`);
      fs.writeSync(fd, fs.readFileSync(part));
    }
  } finally {
    fs.closeSync(fd);
  }
  return out;
}

function extractArchive(archive, dest, task) {
  report(task, 60, '解压 stack');
  // 7z 优先（stack 用 7z 压缩，体积比 tar.gz 小约 30%）；缺失时回退 tar。
  let result = spawnSync('7z', ['x', '-y', `-o${dest}`, archive], { encoding: 'utf8', timeout: 1800000 });
  if (result.error) {
    result = spawnSync('tar', ['xf', archive, '-C', dest], { encoding: 'utf8', timeout: 1800000 });
  }
  if (result.status !== 0) throw new Error(`解压失败：${(result.stderr || '').slice(0, 500)}`);
}

// ============================================================
// 配置渲染
// ============================================================

/** 从 settings.template.mjs 生成服务栈实际使用的环境变量文件。 */
function renderSettings() {
  const template = path.join(SHARE, 'bootstrap', 'settings.template.mjs');
  const target = path.join(ETC_DIR, 'overleaf.env');
  const env = buildServiceEnv();
  if (fs.existsSync(template)) {
    fs.copyFileSync(template, path.join(ETC_DIR, 'settings.mjs'));
  }
  const lines = [];
  for (const key of Object.keys(env).sort()) {
    const value = env[key];
    if (value === undefined || value === null) continue;
    lines.push(`${key}=${JSON.stringify(String(value))}`);
  }
  fs.writeFileSync(target, lines.join('\n') + '\n', { mode: 0o600 });
  log(`已渲染 ${target}（${lines.length} 个变量）`);
}

function renderNginx() {
  const src = path.join(SHARE, 'bootstrap', 'nginx-overleaf.conf');
  if (!fs.existsSync(src)) {
    log('未找到 nginx-overleaf.conf，跳过 nginx 配置渲染');
    return;
  }
  const conf = fs.readFileSync(src, 'utf8')
    .replace(/__AYAKALEAF_ROOT__/g, ROOT)
    .replace(/__AYAKALEAF_SITE_PORT__/g, String(readSitePort()));
  const target = path.join(ETC_DIR, 'nginx.conf');
  fs.writeFileSync(target, conf);
  log(`已渲染 ${target}`);

  // 路由片段同样要落到 etc/ 下：生成的 server 块用 absolute include 引用它，
  // 不能直接指向共享文件夹——共享文件夹可能被卸载，而 nginx 启动时读不到
  // include 文件会整份配置起不来。
  if (fs.existsSync(LOCATIONS_SRC)) {
    const locations = fs.readFileSync(LOCATIONS_SRC, 'utf8').replace(/__AYAKALEAF_ROOT__/g, ROOT);
    const locationsTarget = path.join(ETC_DIR, 'overleaf-locations.conf');
    fs.writeFileSync(locationsTarget, locations);
    log(`已渲染 ${locationsTarget}`);
  } else {
    log('未找到 overleaf-locations.conf（语言 server 块将无法加载路由）');
  }
}

// ============================================================
// 环境变量
// ============================================================

/**
 * 服务栈环境变量。这些值的来源是 AMCL 写入 bootstrap/settings.json（非机密部分）
 * 与 install.sh 探测出的路径；机密（AI key 等）由 install.sh 从 AMCL 传入的
 * pro-features.env 合并，本函数不接触 Asset Store。
 */
function buildServiceEnv() {
  const nodeBin = path.join(RUNTIME_DIR, 'bin');
  const env = Object.assign({}, process.env, {
    NODE_ENV: 'production',
    PATH: `${nodeBin}:${process.env.PATH || '/usr/local/bin:/usr/bin:/bin'}`,
    OVERLEAF_MONGO_URL: 'mongodb://127.0.0.1:27017/sharelatex?replicaSet=overleaf',
    REDIS_HOST: '127.0.0.1',
    REDIS_PORT: '6379',
    EMAIL_CONFIRMATION_DISABLED: 'true',
    LISTEN_ADDRESS: '127.0.0.1',
    WEB_PORT: '4000',
    OVERLEAF_DATA_DIR: DATA_DIR,
    FILESTORE_DIR: path.join(DATA_DIR, 'overleaf'),
    // 无 docker 环境必须走本地编译；显式关闭沙箱容器路径。
    DOCKER_RUNNER: 'false',
    SANDBOXED_COMPILES: 'false',
    COMPILES_DIR: path.join(DATA_DIR, 'compiles'),
    // settings.template.mjs 用它决定加载哪些语言资源；en 必须在首位。
    OVERLEAF_ENABLED_LANGUAGES: readEnabledLanguages().join(','),
  });
  // 环境文件按「后覆盖前」的顺序合并：pro-features.env 由 AMCL 通过 Agent 下发，
  // lang.env 由 ayakaleaf-nginx.sh 生成。两者都放在 etc/ 下、都不进共享文件夹
  // （pro-features.env 里有机密，lang.env 与它同目录便于统一收紧权限）。
  for (const extra of [path.join(ETC_DIR, 'pro-features.env'), LANG_ENV]) {
    if (!fs.existsSync(extra)) continue;
    for (const line of fs.readFileSync(extra, 'utf8').split('\n')) {
      const trimmed = line.trim();
      if (!trimmed || trimmed.startsWith('#')) continue;
      const eq = trimmed.indexOf('=');
      if (eq <= 0) continue;
      env[trimmed.slice(0, eq)] = trimmed.slice(eq + 1);
    }
  }
  return env;
}

/**
 * 读 AMCL 下发的 bootstrap/settings.json（非机密部分的唯一通道）。
 *
 * 故意**不缓存**：AMCL 可能随时改设置并期望「下次启动生效」，缓存会让用户
 * 改完设置重启服务发现没变。文件只有几百字节，读一次的成本可以忽略。
 */
function readBootstrapSettings() {
  try {
    const parsed = JSON.parse(fs.readFileSync(BOOTSTRAP_SETTINGS, 'utf8'));
    return parsed && typeof parsed === 'object' ? parsed : {};
  } catch (_) {
    // 文件缺失/损坏一律当「全默认」：启动器还没写设置不该阻断服务启动。
    return {};
  }
}

function readSitePort() {
  const parsed = readBootstrapSettings();
  const port = parsed.base && parsed.base.sitePort;
  return typeof port === 'number' && port > 0 ? port : 8080;
}

/** 启用语言（原样字符串数组，交给 ayakaleaf-nginx.sh 做归一化与去重）。 */
function readEnabledLanguages() {
  const parsed = readBootstrapSettings();
  const list = parsed.language && parsed.language.enabledLanguages;
  if (!Array.isArray(list)) return ['en', 'zh-CN'];
  const result = [];
  for (const item of list) {
    if (typeof item === 'string' && item.trim().length > 0) result.push(item.trim());
  }
  return result.length > 0 ? result : ['en', 'zh-CN'];
}

/** 品牌名：空则用 Ayakaleaf。sub_filter 的替换目标必须非空，否则页脚会被抹掉。 */
function readBrandName() {
  const parsed = readBootstrapSettings();
  const name = parsed.features && parsed.features.brandName;
  return typeof name === 'string' && name.trim().length > 0 ? name.trim() : 'Ayakaleaf';
}

/** 局域网开放开关（US13）。默认关闭——静默对外暴露文档是绝对不能接受的行为。 */
function readLanOpen() {
  const parsed = readBootstrapSettings();
  return Boolean(parsed.network && parsed.network.lanOpen === true);
}

/**
 * 生成多语言端口的 nginx server 块与语言映射环境文件（US9/T052）。
 *
 * 交给 `ayakaleaf-nginx.sh` 而不是在 node 里拼字符串：这段逻辑与「端口如何分配、
 * 子域键叫什么」强耦合，而它同时被 nginx 配置和 Overleaf 的语言映射消费，
 * 放在一个可独立运行、可人工排障的 shell 里比藏在 agent 内部更可靠。
 *
 * 失败**不阻断启动**：最坏结果是语言切换不可用，主端口仍然能打开。
 *
 * 三个与监听面相关的入参（US13 / T066）：
 *   - AYAKALEAF_LAN_OPEN：局域网开关。开 → nginx 绑 0.0.0.0；
 *     关 → 回环 + NAT 接口双绑（设备经 NAT 访问、VM 内自检走回环，其余接口不监听）。
 *   - AYAKALEAF_BIND_IP：NAT 接口地址（primaryIp），关态的第二个监听点。
 *   - AYAKALEAF_LANG_HOST：语言映射 url 的 host。**始终**是 NAT 地址——
 *     映射 host 必须与浏览器实际发出的 Host 头一致，而设备浏览器永远经 NAT
 *     访问；写成 127.0.0.1 会让非主端口的语言界面静默回落英文。
 */
function renderLanguageConfig() {
  if (!fs.existsSync(NGINX_LANG_SCRIPT)) {
    log('未找到 ayakaleaf-nginx.sh，跳过语言端口生成（语言切换将不可用）');
    return false;
  }
  const lanOpen = readLanOpen();
  const natIp = primaryIp();
  const result = spawnSync('sh', [NGINX_LANG_SCRIPT], {
    encoding: 'utf8',
    timeout: 30000,
    env: Object.assign({}, process.env, {
      AYAKALEAF_ROOT: ROOT,
      AYAKALEAF_SITE_PORT: String(readSitePort()),
      AYAKALEAF_ENABLED_LANGUAGES: readEnabledLanguages().join(','),
      AYAKALEAF_BRAND: readBrandName(),
      AYAKALEAF_LAN_OPEN: lanOpen ? '1' : '0',
      AYAKALEAF_BIND_IP: natIp,
      AYAKALEAF_LANG_HOST: natIp,
    }),
  });
  if (result.status !== 0) {
    log(`语言端口生成失败：${((result.stderr || '') + (result.stdout || '')).trim().slice(0, 500)}`);
    return false;
  }
  const output = (result.stdout || '').trim();
  if (output) log(output);
  return true;
}

// ============================================================
// 平台辅助
// ============================================================

function mongoArgs() {
  return [
    '--dbpath', path.join(DATA_DIR, 'mongo'),
    '--bind_ip', '127.0.0.1',
    '--port', '27017',
    '--replSet', 'overleaf',
    // wiredTiger 缓存上限：整栈常驻内存要求 ≤2.5GB，给 mongod 留 512MB 是预算内的折中。
    '--wiredTigerCacheSizeGB', '0.5',
    '--quiet',
  ];
}

function redisArgs() {
  return [
    '--bind', '127.0.0.1',
    '--port', '6379',
    '--dir', path.join(DATA_DIR, 'redis'),
    '--appendonly', 'yes',
  ];
}

function nginxArgs() {
  return ['-c', path.join(ETC_DIR, 'nginx.conf'), '-g', 'daemon off;'];
}

/** 原生二进制优先用 stack 自带（runtime/bin），回退系统 PATH。 */
function resolveNativeBin(name) {
  const bundled = path.join(RUNTIME_DIR, 'bin', name);
  if (fs.existsSync(bundled)) return bundled;
  return name;
}

function topoOrder() {
  const ordered = [];
  const visited = new Set();
  const visit = (def) => {
    if (visited.has(def.name)) return;
    visited.add(def.name);
    for (const dep of def.dependsOn) {
      const d = SERVICE_DEFS.find((x) => x.name === dep);
      if (d) visit(d);
    }
    ordered.push(def);
  };
  for (const def of SERVICE_DEFS) visit(def);
  return ordered;
}

function waitPortReady(port, timeoutMs) {
  const deadline = Date.now() + timeoutMs;
  return new Promise((resolve, reject) => {
    const attempt = () => {
      const result = spawnSync('bash', ['-c', `exec 3<>/dev/tcp/127.0.0.1/${port}`], { timeout: 2000 });
      if (result.status === 0) return resolve();
      if (Date.now() > deadline) return reject(new Error(`端口 ${port} 在 ${timeoutMs}ms 内未就绪`));
      setTimeout(attempt, 500);
    };
    attempt();
  });
}

function waitExit(state, timeoutMs) {
  return new Promise((resolve) => {
    if (!state.child) return resolve();
    const timer = setTimeout(resolve, timeoutMs);
    state.child.once('exit', () => {
      clearTimeout(timer);
      resolve();
    });
  });
}

// ============================================================
// 资源采样（US-L）
// ============================================================

/**
 * 进程资源采样：/proc/<pid>/stat 直读 + 相邻心跳差分算 CPU%。
 *
 * 为什么不用 `ps`：心跳 5s 一轮，15 个进程每轮 fork 一批 ps 是纯浪费；
 * procfs 是零开销的内核接口，RSS 与 CPU tick 都是现成的。CPU% 必须差分——
 * `ps` 的 pcpu 是进程生命周期平均值，对「现在忙不忙」没有参考价值。
 */
const CLK_TCK = 100;       // openEuler arm64 的 USER_HZ 固定为 100
const PAGE_BYTES = 4096;   // arm64 4K 分页
/** 样本过期阈值：超过两个心跳周期没有比对的旧样本作废（防时钟跳变算出鬼值）。 */
const CPU_SAMPLE_MAX_AGE_MS = 120000;
/** pid → { ticks, at }；进程退出即清理，防 pid 复用串样本。 */
const cpuSamples = new Map();

function sampleProcessMetrics(pid) {
  if (!pid) return null;
  let stat;
  try {
    stat = fs.readFileSync(`/proc/${pid}/stat`, 'utf8');
  } catch (_) {
    cpuSamples.delete(pid);
    return null;
  }
  // comm 字段可能含空格与括号（进程名是用户可控的），砍到最后一个 ')' 再按空格切。
  // 切完后 fields[0] 是 state（原第 3 列），第 N 列 → 下标 N-3：
  //   utime(14)→11、stime(15)→12、rss(24)→21。
  const fields = stat.slice(stat.lastIndexOf(')') + 2).split(' ');
  const utime = parseInt(fields[11], 10) || 0;
  const stime = parseInt(fields[12], 10) || 0;
  const rssPages = parseInt(fields[21], 10) || 0;
  const memMb = round1((rssPages * PAGE_BYTES) / 1048576);
  const ticks = utime + stime;
  const now = Date.now();
  const prev = cpuSamples.get(pid);
  cpuSamples.set(pid, { ticks, at: now });
  if (!prev || now <= prev.at || now - prev.at > CPU_SAMPLE_MAX_AGE_MS) {
    return { cpuPct: 0, memMb }; // 首次采样/时钟异常：只有内存，CPU 差分无意义
  }
  const dTicks = ticks - prev.ticks;
  if (dTicks < 0) return { cpuPct: 0, memMb };
  const elapsedSec = (now - prev.at) / 1000;
  // 多核场景单进程可超 100%；封顶 999.9 防异常值刷屏。
  const cpuPct = Math.min(999.9, round1((dTicks / (CLK_TCK * elapsedSec)) * 100));
  return { cpuPct, memMb };
}

function round1(value) {
  return Math.round(value * 10) / 10;
}

/** 已安装 stack 的变体（full/cn/hs）；未安装或旧版清单缺字段时按默认 full 回报。 */
function readStackVariant() {
  try {
    const info = JSON.parse(fs.readFileSync(path.join(ROOT, 'stack-version.json'), 'utf8'));
    const v = String(info.variant || '');
    return v === 'cn' || v === 'hs' ? v : 'full';
  } catch (_) {
    return 'full';
  }
}

/**
 * 清单变体（US-J）：full/cn/hs。
 * 旧清单（T105 之前）没有 variant 字段——它们事实上都是 full（唯一分发形态），
 * 与 readStackVariant 的缺省语义保持一致，按 full 回报而不是报错。
 */
function manifestVariantOf(manifest) {
  const v = manifest && typeof manifest.variant === 'string' ? manifest.variant.trim() : '';
  return v || 'full';
}

/**
 * 安装期变体双向校验（US-J / FR-052）：清单 variant 必须与 AMCL 下发的所选变体
 * （bootstrap/settings.json 的 stack.variant）一致，错配立即中止。
 * 装错变体比不装更糟：cn 用户拿到 full 会白白占满磁盘，full 用户拿到 hs
 * 会大面积缺宏包。bootstrap 里没有 stack 段（旧版应用下发的）则放行——
 * 那些清单本身也没有 variant 字段，双方都按 full 走，语义自洽。
 */
function checkVariantMatches(manifest) {
  const settings = readBootstrapSettings();
  const selected = settings && settings.stack && typeof settings.stack.variant === 'string'
    ? settings.stack.variant.trim() : '';
  if (!selected) return;
  const actual = manifestVariantOf(manifest);
  if (actual !== selected) {
    throw new Error(`变体不匹配：清单是「${actual}」，应用所选是「${selected}」。`
      + '请在应用的设置里选择对应变体后重试');
  }
}

// ============================================================
// 远程协作（US15 / T068）
// ============================================================
//
// 架构对齐 PCL 侧 CollabSession：VM 内托管 EasyTier 官方 arm64 二进制
// （no_tun 模式，无虚拟网卡、无特权），App 只生成/粘贴邀请码、调 HTTP、展示。
// 发现协议（零信令服务）：
//   房主 hostname = ayaka-host-<主端口>-<语言数>（队友据此解码端口表）
//   队友 hostname = ayaka-guest-<8 位十六进制>
// 队友扫 peer 列表找房主，逐端口建立本地转发；房主侧 tcp_whitelist 只放行
// nginx 端口集，EasyTier 自身把虚拟网流量代理到本机 localhost。

/** EasyTier 组件版本（与 PCL 侧 EasyTierPackage.Version 对齐）。 */
const COLLAB_ET_VERSION = '2.6.4';
const COLLAB_DIR = path.join(ROOT, 'collab');
const COLLAB_ET_DIR = path.join(COLLAB_DIR, 'easytier');
const COLLAB_ET_CORE = path.join(COLLAB_ET_DIR, 'easytier-core');
const COLLAB_ET_CLI = path.join(COLLAB_ET_DIR, 'easytier-cli');
// 官方 v2.6.4 linux-aarch64 发布包（20.5MB）与其内两个二进制的 SHA-256。
// 固定哈希是安全边界：下载源再多，装进来的字节必须逐位一致。
const COLLAB_ET_ZIP_SHA256 = 'f533ec25a7ea714e09f645615012200278058525795cc3bb690ff011aec1a70f';
const COLLAB_ET_ZIP_SIZE = 20487230;
const COLLAB_ET_HASHES = {
  'easytier-core': '7bd504e87cad52edacb9ea84ece7397d0afb911101de623a3dfc4a4dbd9e6bb6',
  'easytier-cli': '11cd0c957e41057a49e2580ce6490d7bef8bde0a04602e5bd80a4b17cb30b984',
};
// 下载源顺序与 PCL 侧 EasyTierPackage.GetSourceUrls 一致：gitee → github → 加速镜像。
const COLLAB_ET_SOURCES = (() => {
  const asset = `easytier-linux-aarch64-v${COLLAB_ET_VERSION}.zip`;
  const github = `https://github.com/EasyTier/EasyTier/releases/download/v${COLLAB_ET_VERSION}/${asset}`;
  return [
    `https://gitee.com/easytier/EasyTier/releases/download/v${COLLAB_ET_VERSION}/${asset}`,
    github,
    'https://ghfast.top/' + github,
    'https://gh-proxy.com/' + github,
  ];
})();
// 内置社区公共节点（EasyTier 社区提供，公开信息；与 PCL CollabNodes.BuiltIn 一致）。
const COLLAB_NODES = [
  'tcp://225284.xyz:11010',
  'tcp://easytier.weiai.org.cn:11010',
  'udp://et.basd1.de:11010',
  'wss://et.chinokou.cn',
  'https://et-public.lctn.top',
];
const COLLAB_HOST_PREFIX = 'ayaka-host-';
const COLLAB_GUEST_PREFIX = 'ayaka-guest-';
// ---- 邀请码（与 PCL CollabCode / ArkTS InviteCode.ets 三方逐字对齐）----
// base31 字母表去除 0/1/I/O/L 防混淆误读；16 位，末位为位置加权校验位。
const COLLAB_ALPHABET = '23456789ABCDEFGHJKMNPQRSTUVWXYZ';
const COLLAB_DIGITS = 16;
const COLLAB_CODE_RE = /(?:A\/)?([2-9A-HJKMNP-Z]{4})[-\s]*([2-9A-HJKMNP-Z]{4})[-\s]*([2-9A-HJKMNP-Z]{4})[-\s]*([2-9A-HJKMNP-Z]{4})/i;
const COLLAB_HOST_FIND_S = 30;    // 访客寻找房主超时（秒）
const COLLAB_NODE_CONNECT_S = 10; // 连接公共节点超时（秒）
const COLLAB_CLI_TIMEOUT_MS = 10000;
const COLLAB_MONITOR_MS = 2000;
const COLLAB_OUTPUT_MAX_LINES = 120;

/** 协作会话状态（单实例；角色/阶段语义与 PCL CollabSession 一致）。 */
let collab = {
  role: 'none',          // none | host | guest
  stage: 'idle',         // idle | working | ready | failed
  statusText: '',
  inviteCode: '',
  displayName: '',
  forwards: [],          // [{ localPort, remotePort }]（访客侧）
  members: [],           // [{ hostname, ipv4, isDirect, latencyMs, tunnel }]
  connectedNodes: -1,
};
let collabProcess = null;        // easytier-core 子进程
let collabConfigPath = '';
let collabRpcPort = 0;
let collabMonitorTimer = null;
const collabOutput = [];         // 子进程输出环形缓冲（诊断用）
let collabBinaryVerified = false;

// ---- 邀请码校验（Agent 侧只校验与派生，不生成——生成在 App 侧 InviteCode.ets）----

/** 校验 16 位数字串：位置加权和（第 i 位 × (i+1)）须被 31 整除。 */
function collabChecksumOk(digits) {
  if (typeof digits !== 'string' || digits.length !== COLLAB_DIGITS) return false;
  let sum = 0;
  for (let i = 0; i < COLLAB_DIGITS; i++) {
    const index = COLLAB_ALPHABET.indexOf(digits[i]);
    if (index < 0) return false;
    sum += index * (i + 1);
  }
  return sum % 31 === 0;
}

/** 按前 15 位的位置加权和计算校验位下标：末位权重 16，模 31 逆元为 2（16×2=32≡1）。 */
function collabCheckDigitIndex(firstDigits) {
  let sum = 0;
  for (let i = 0; i < firstDigits.length; i++) {
    sum += COLLAB_ALPHABET.indexOf(firstDigits[i]) * (i + 1);
  }
  return (31 - (sum % 31)) * 2 % 31;
}

/** 格式化为 XXXX-XXXX-XXXX-XXXX（不含前缀）。 */
function collabFormatDigits(digits) {
  return `${digits.slice(0, 4)}-${digits.slice(4, 8)}-${digits.slice(8, 12)}-${digits.slice(12, 16)}`;
}

/**
 * 从任意粘贴文本中提取邀请码（大小写不敏感、允许缺失 A/ 前缀与分隔符）。
 * 返回规范形式 'A/XXXX-XXXX-XXXX-XXXX'，无效返回 null。
 */
function collabFindCode(text) {
  if (typeof text !== 'string' || text.length === 0) return null;
  const match = COLLAB_CODE_RE.exec(text);
  if (!match) return null;
  const digits = (match[1] + match[2] + match[3] + match[4]).toUpperCase();
  if (!collabChecksumOk(digits)) return null;
  return 'A/' + collabFormatDigits(digits);
}

/** 提取邀请码的 16 位原始数字串（含校验位重验）；无效返回 null。 */
function collabRawDigits(code) {
  const found = collabFindCode(code);
  if (!found) return null;
  return found.slice(2).replace(/-/g, '');
}

/** 网络名（前 8 位派生，固定 ayaka-collab- 前缀）。 */
function collabNetworkName(digits) {
  return 'ayaka-collab-' + digits.slice(0, 8);
}

/** 网络密钥（后 8 位）。 */
function collabNetworkSecret(digits) {
  return digits.slice(8);
}

// ---- EasyTier 二进制托管 ----

/** 流式 SHA-256（发布包 20MB，避免一次性读入的峰值内存）。 */
function collabSha256(file) {
  const h = crypto.createHash('sha256');
  const fd = fs.openSync(file, 'r');
  try {
    const buf = Buffer.alloc(1024 * 1024);
    let n;
    while ((n = fs.readSync(fd, buf, 0, buf.length, null)) > 0) {
      h.update(buf.subarray(0, n));
    }
  } finally {
    fs.closeSync(fd);
  }
  return h.digest('hex');
}

/** 组件是否完整（core/cli 齐全且哈希通过；进程内校验一次，与 PCL 侧同策略）。 */
function collabBinaryReady() {
  if (collabBinaryVerified) return true;
  for (const name of Object.keys(COLLAB_ET_HASHES)) {
    const file = path.join(COLLAB_ET_DIR, name);
    try {
      if (!fs.existsSync(file)) return false;
      if (collabSha256(file) !== COLLAB_ET_HASHES[name]) return false;
    } catch (_) {
      return false;
    }
  }
  collabBinaryVerified = true;
  return true;
}

/** 异步下载（curl 跟随重定向），按落盘字节数上报进度；成功 true。 */
function collabDownload(url, dest, task) {
  return new Promise((resolve) => {
    log(`开始从 ${url} 下载协作组件…`);
    report(task, 5, '正在下载协作组件…');
    const child = spawn('curl', ['-fSL', '--connect-timeout', '20', '--max-time', '600', '-o', dest, url],
      { stdio: 'ignore' });
    const timer = setInterval(() => {
      try {
        const size = fs.statSync(dest).size;
        const pct = Math.min(60, 5 + Math.floor(55 * size / COLLAB_ET_ZIP_SIZE));
        report(task, pct, `正在下载协作组件…（${(size / 1048576).toFixed(1)}MB / ${(COLLAB_ET_ZIP_SIZE / 1048576).toFixed(1)}MB）`);
      } catch (_) {
        // 文件尚未创建：保持上一条进度。
      }
    }, 1000);
    const finish = (ok) => {
      clearInterval(timer);
      resolve(ok);
    };
    child.on('error', () => finish(false));
    child.on('close', (code) => finish(code === 0));
  });
}

/** 递归收集目录下全部文件路径。 */
function collabWalkFiles(dir) {
  const out = [];
  const stack = [dir];
  while (stack.length > 0) {
    const current = stack.pop();
    for (const entry of fs.readdirSync(current, { withFileTypes: true })) {
      const full = path.join(current, entry.name);
      if (entry.isDirectory()) stack.push(full);
      else out.push(full);
    }
  }
  return out;
}

/**
 * 下载缺失/损坏的组件：逐源尝试（大小 → zip 哈希 → 解压 → 逐文件哈希），
 * 任一不符立即丢弃换源，防止篡改与损坏。全部失败抛错。
 */
async function collabEnsureBinary(task) {
  if (collabBinaryReady()) return;
  fs.mkdirSync(COLLAB_ET_DIR, { recursive: true });
  const tmpZip = path.join(COLLAB_DIR, 'easytier-download.zip.tmp');
  let lastError = '';
  for (const url of COLLAB_ET_SOURCES) {
    try {
      fs.rmSync(tmpZip, { force: true });
      const ok = await collabDownload(url, tmpZip, task);
      if (!ok) throw new Error('curl 退出非零');
      const size = fs.statSync(tmpZip).size;
      if (size !== COLLAB_ET_ZIP_SIZE) throw new Error(`发布包大小不符（${size} ≠ ${COLLAB_ET_ZIP_SIZE}）`);
      const digest = collabSha256(tmpZip);
      if (digest !== COLLAB_ET_ZIP_SHA256) throw new Error(`发布包哈希不符（${digest.slice(0, 16)}…）`);
      report(task, 65, '正在解压协作组件…');
      const tmpDir = path.join(COLLAB_DIR, 'easytier-extract.tmp');
      fs.rmSync(tmpDir, { recursive: true, force: true });
      fs.mkdirSync(tmpDir, { recursive: true });
      const extracted = spawnSync('7z', ['x', '-y', `-o${tmpDir}`, tmpZip], { encoding: 'utf8', timeout: 120000 });
      if (extracted.error || extracted.status !== 0) {
        throw new Error('7z 解压失败：' + String(extracted.stderr || extracted.error || '').slice(0, 200));
      }
      report(task, 80, '正在校验协作组件…');
      const files = collabWalkFiles(tmpDir);
      for (const name of Object.keys(COLLAB_ET_HASHES)) {
        const found = files.find((f) => path.basename(f) === name);
        if (!found) throw new Error(`发布包内未找到 ${name}`);
        const fileDigest = collabSha256(found);
        if (fileDigest !== COLLAB_ET_HASHES[name]) throw new Error(`${name} 哈希校验失败`);
        fs.chmodSync(found, 0o755);
        fs.rmSync(path.join(COLLAB_ET_DIR, name), { force: true });
        fs.renameSync(found, path.join(COLLAB_ET_DIR, name));
      }
      fs.rmSync(tmpDir, { recursive: true, force: true });
      fs.rmSync(tmpZip, { force: true });
      if (!collabBinaryReady()) throw new Error('组件安装后校验失败');
      log('协作组件下载并校验完成');
      return;
    } catch (e) {
      lastError = String((e && e.message) || e);
      log(`下载源 ${url} 失败：${lastError}`);
    }
  }
  throw new Error(`协作组件下载失败：所有下载源均不可用（${lastError}）`);
}

// ---- 配置与进程管理 ----

/** TOML 字符串转义（与 PCL EasyTierConfig.Quote 一致）。 */
function collabQuoteToml(value) {
  let quoted = '"';
  for (const c of String(value)) {
    if (c === '"' || c === '\\') quoted += '\\' + c;
    else if (c < ' ') quoted += '\\u' + c.charCodeAt(0).toString(16).toUpperCase().padStart(4, '0');
    else quoted += c;
  }
  return quoted + '"';
}

/**
 * 生成 EasyTier TOML 配置（字段为官方配置格式，语义对齐 PCL EasyTierConfig.ToToml）。
 * v1 不提供 hideIp / directOnly / 自定义节点：p2p_only 恒 false。
 */
function collabBuildToml(options) {
  const lines = [];
  lines.push('hostname = ' + collabQuoteToml(options.hostname));
  lines.push('dhcp = true');
  // 全接口随机端口监听（IPv6 自动附加）；节点仅用于 rendezvous 与中继兜底。
  lines.push('listeners = ["tcp://0.0.0.0:0", "udp://0.0.0.0:0"]');
  lines.push('tcp_whitelist = [' + options.tcpWhitelist.map(collabQuoteToml).join(', ') + ']');
  lines.push('udp_whitelist = []');
  lines.push('');
  lines.push('[network_identity]');
  lines.push('network_name = ' + collabQuoteToml(options.networkName));
  lines.push('network_secret = ' + collabQuoteToml(options.networkSecret));
  lines.push('');
  for (const peer of COLLAB_NODES) {
    lines.push('[[peer]]');
    lines.push('uri = ' + collabQuoteToml(peer));
    lines.push('');
  }
  lines.push('[flags]');
  // 无虚拟网卡、无管理员权限、无驱动
  lines.push('no_tun = true');
  lines.push('latency_first = true');
  lines.push('enable_kcp_proxy = true');
  lines.push('enable_quic_proxy = true');
  // Zstandard 压缩
  lines.push('data_compress_algo = 2');
  // 不为陌生网络担任中继
  lines.push('private_mode = true');
  lines.push('p2p_only = false');
  return lines.join('\n') + '\n';
}

function collabCapture(chunk) {
  const text = chunk.toString('utf8');
  for (const line of text.split('\n')) {
    if (line.trim().length === 0) continue;
    collabOutput.push(line);
    while (collabOutput.length > COLLAB_OUTPUT_MAX_LINES) collabOutput.shift();
  }
}

function collabOutputTail() {
  return collabOutput.slice(-12).join('\n');
}

function collabProcessAlive() {
  return !!(collabProcess && collabProcess.exitCode === null);
}

/** 当前无人监听的本地回环端口。 */
function collabFindFreePort() {
  return new Promise((resolve) => {
    const server = net.createServer();
    server.on('error', () => resolve(0));
    server.listen(0, '127.0.0.1', () => {
      const port = server.address().port;
      server.close(() => resolve(port));
    });
  });
}

/** 端口是否空闲（绑 0.0.0.0 探测——访客转发对外监听，回环空闲不算数）。 */
function collabPortFree(port) {
  return new Promise((resolve) => {
    const server = net.createServer();
    server.once('error', () => resolve(false));
    server.listen(port, '0.0.0.0', () => {
      server.close(() => resolve(true));
    });
  });
}

/** 启动 easytier-core 实例（写 TOML → 随机 RPC 端口 → spawn）。 */
function collabStartInstance(configToml, hostname) {
  collabStopProcess();
  const runtimeDir = path.join(COLLAB_ET_DIR, 'runtime');
  fs.mkdirSync(runtimeDir, { recursive: true });
  try {
    for (const stale of fs.readdirSync(runtimeDir)) {
      if (stale.endsWith('.toml')) fs.rmSync(path.join(runtimeDir, stale), { force: true });
    }
  } catch (_) {
    // 遗留配置清理失败不阻断：文件名是随机 UUID，不会互相干扰。
  }
  collabConfigPath = path.join(runtimeDir, crypto.randomUUID() + '.toml');
  fs.writeFileSync(collabConfigPath, configToml);
  collabRpcPort = 0; // 由下方 Promise 同步填入（listen 回调在事件循环前微任务内完成）
  return new Promise((resolve, reject) => {
    collabFindFreePort().then((port) => {
      collabRpcPort = port;
      collabOutput.length = 0;
      try {
        collabProcess = spawn(COLLAB_ET_CORE, ['-c', collabConfigPath, '-r', `127.0.0.1:${collabRpcPort}`, '--multi-thread'],
          { cwd: COLLAB_ET_DIR, stdio: ['ignore', 'pipe', 'pipe'] });
      } catch (e) {
        return reject(new Error('网络组件启动失败：' + String((e && e.message) || e)));
      }
      collabProcess.stdout.on('data', collabCapture);
      collabProcess.stderr.on('data', collabCapture);
      log(`协作网络实例启动（rpc ${collabRpcPort}，hostname ${hostname}）`);
      resolve();
    });
  });
}

/** 停止实例并清理监控循环（幂等）。 */
function collabStopProcess() {
  if (collabMonitorTimer) {
    clearInterval(collabMonitorTimer);
    collabMonitorTimer = null;
  }
  const proc = collabProcess;
  collabProcess = null;
  if (proc && proc.exitCode === null) {
    try { proc.kill('SIGTERM'); } catch (_) { /* 已退出 */ }
    try { proc.kill('SIGKILL'); } catch (_) { /* 已退出 */ }
  }
  if (collabConfigPath) {
    try { fs.rmSync(collabConfigPath, { force: true }); } catch (_) { /* 下次启动会清 */ }
    collabConfigPath = '';
  }
}

// ---- EasyTier CLI 桥接 ----

/** 同步跑一条 CLI 子命令；进程已死/超时/非零退出返回 null。 */
function collabCli(args) {
  if (!collabProcessAlive()) return null;
  const result = spawnSync(COLLAB_ET_CLI, ['-p', `127.0.0.1:${collabRpcPort}`, ...args],
    { encoding: 'utf8', timeout: COLLAB_CLI_TIMEOUT_MS });
  if (result.error || result.status !== 0) return null;
  return result.stdout;
}

/** 网络成员列表（含本机）；未就绪返回 null。字段语义对齐 PCL EasyTierPeer。 */
function collabPeers() {
  const out = collabCli(['-o', 'json', 'peer']);
  if (out === null) return null;
  try {
    const arr = JSON.parse(out.trim());
    if (!Array.isArray(arr)) return null;
    const peers = [];
    for (const item of arr) {
      if (!item || typeof item !== 'object') continue;
      peers.push({
        hostname: String(item.hostname || ''),
        ipv4: String(item.ipv4 || ''),
        cost: String(item.cost || ''),
        latMs: item.lat_ms === undefined ? null : Number(item.lat_ms),
        tunnel: String(item.tunnel_proto || ''),
      });
    }
    return peers;
  } catch (_) {
    return null;
  }
}

/** 已连接的公共节点数（connector status=0 计数）；未知 -1。 */
function collabConnectedNodes() {
  const out = collabCli(['-o', 'json', 'connector']);
  if (out === null) return -1;
  try {
    const arr = JSON.parse(out.trim());
    if (!Array.isArray(arr)) return -1;
    let count = 0;
    for (const item of arr) {
      if (item && typeof item === 'object' && Number(item.status) === 0) count++;
    }
    return count;
  } catch (_) {
    return -1;
  }
}

/** 添加端口转发（重试 3 次，间隔对齐 PCL EasyTierInstance.AddPortForwardAsync）。 */
async function collabAddPortForward(protocol, bind, target) {
  for (let attempt = 0; attempt < 3; attempt++) {
    const out = collabCli(['port-forward', 'add', protocol, bind, target]);
    if (out !== null) return true;
    await new Promise((resolve) => setTimeout(resolve, 500 + attempt * 1000));
  }
  log(`端口转发添加失败：${protocol} ${bind} -> ${target}`);
  return false;
}

// ---- 会话编排 ----

function collabSnapshot() {
  return {
    role: collab.role,
    stage: collab.stage,
    statusText: collab.statusText,
    inviteCode: collab.inviteCode,
    displayName: collab.displayName,
    forwards: collab.forwards.map((f) => ({ localPort: f.localPort, remotePort: f.remotePort })),
    members: collab.members.map((m) => ({
      hostname: m.hostname, ipv4: m.ipv4, isDirect: m.isDirect, latencyMs: m.latencyMs, tunnel: m.tunnel,
    })),
    connectedNodes: collab.connectedNodes,
  };
}

/** 失败收尾：停实例、落 failed 态（保留 statusText 供 UI 展示原因）。 */
function collabFailure(e) {
  collabStopProcess();
  collab.stage = 'failed';
  collab.statusText = String((e && e.message) || e);
  collab.forwards = [];
  collab.members = [];
  collab.connectedNodes = -1;
}

/** 停止并复位会话（POST /collab/stop 与 agent 退出时调用）。 */
function collabReset() {
  collabStopProcess();
  collab = {
    role: 'none', stage: 'idle', statusText: '', inviteCode: '', displayName: '',
    forwards: [], members: [], connectedNodes: -1,
  };
}

/** 就绪后的状态监控：2s 刷新成员/节点数，进程死亡即切 failed。 */
function collabStartMonitor() {
  if (collabMonitorTimer) clearInterval(collabMonitorTimer);
  collabMonitorTimer = setInterval(() => {
    if (!collabProcessAlive()) {
      if (collabMonitorTimer) {
        clearInterval(collabMonitorTimer);
        collabMonitorTimer = null;
      }
      if (collab.stage === 'ready') {
        collabStopProcess();
        collab.stage = 'failed';
        collab.statusText = '网络组件意外退出，协作已中断';
        log(`协作网络实例意外退出。最近输出：\n${collabOutputTail()}`);
      }
      return;
    }
    collab.connectedNodes = collabConnectedNodes();
    const peers = collabPeers();
    if (peers !== null) {
      collab.members = peers
        .filter((p) => p.ipv4.length > 0 && p.cost !== 'Local')
        .map((p) => ({
          hostname: p.hostname, ipv4: p.ipv4, isDirect: p.cost === 'p2p',
          latencyMs: p.latMs, tunnel: p.tunnel,
        }));
    }
  }, COLLAB_MONITOR_MS);
}

/** 房主：开启协作（长任务）。body.code 由 App 侧 InviteCode.create() 生成。 */
function handleCollabHost(res, body) {
  return acceptTask(res, 'collab-host', (t) => doCollabHost(body, t));
}

async function doCollabHost(body, task) {
  if (collab.stage === 'working' || collab.stage === 'ready') {
    throw new Error('已有协作会话进行中，请先停止当前会话');
  }
  const code = collabFindCode(String((body && body.code) || ''));
  if (!code) throw new Error('邀请码无效，请检查后重试');
  const digits = collabRawDigits(code);
  if (!digits) throw new Error('邀请码校验失败');
  if (stackState !== 'running') throw new Error('服务未运行，请先在服务台启动服务');

  collab = {
    role: 'host', stage: 'working', statusText: '正在准备协作组件…',
    inviteCode: code, displayName: '', forwards: [], members: [], connectedNodes: -1,
  };
  try {
    await collabEnsureBinary(task);
    report(task, 70, '正在启动虚拟网络…');
    collab.statusText = '正在启动虚拟网络…';
    const mainPort = readSitePort();
    const portCount = readEnabledLanguages().length;
    const whitelist = [];
    for (let i = 0; i < portCount; i++) whitelist.push(String(mainPort + i));
    const hostname = `${COLLAB_HOST_PREFIX}${mainPort}-${portCount}`;
    const toml = collabBuildToml({
      hostname,
      networkName: collabNetworkName(digits),
      networkSecret: collabNetworkSecret(digits),
      tcpWhitelist: whitelist,
    });
    await collabStartInstance(toml, hostname);
    report(task, 80, '正在连接公共节点…');
    collab.statusText = '正在连接公共节点…';
    let nodes = -1;
    for (let i = 0; i < COLLAB_NODE_CONNECT_S; i++) {
      await new Promise((resolve) => setTimeout(resolve, 1000));
      if (!collabProcessAlive()) throw new Error('网络组件启动失败：' + collabOutputTail());
      nodes = collabConnectedNodes();
      if (nodes > 0) break;
    }
    if (!(nodes > 0)) throw new Error('无法连接任何公共节点，请检查虚机网络');
    collab.connectedNodes = nodes;
    collab.stage = 'ready';
    collab.statusText = '协作已开启，等待队友加入…';
    collabStartMonitor();
    task.result = collabSnapshot();
    report(task, 100, '协作已开启');
  } catch (e) {
    collabFailure(e);
    throw e;
  }
}

/** 访客：加入协作（长任务）。body.displayName 可选（仅展示用）。 */
function handleCollabJoin(res, body) {
  return acceptTask(res, 'collab-join', (t) => doCollabJoin(body, t));
}

async function doCollabJoin(body, task) {
  if (collab.stage === 'working' || collab.stage === 'ready') {
    throw new Error('已有协作会话进行中，请先停止当前会话');
  }
  const code = collabFindCode(String((body && body.code) || ''));
  if (!code) throw new Error('邀请码无效，请检查后重新输入');
  const digits = collabRawDigits(code);
  if (!digits) throw new Error('邀请码校验失败');
  const displayName = String((body && body.displayName) || '').trim().slice(0, 32);

  collab = {
    role: 'guest', stage: 'working', statusText: '正在准备协作组件…',
    inviteCode: code, displayName, forwards: [], members: [], connectedNodes: -1,
  };
  try {
    await collabEnsureBinary(task);
    report(task, 50, '正在启动虚拟网络…');
    collab.statusText = '正在启动虚拟网络…';
    const hostname = COLLAB_GUEST_PREFIX + crypto.randomBytes(4).toString('hex');
    const toml = collabBuildToml({
      hostname,
      networkName: collabNetworkName(digits),
      networkSecret: collabNetworkSecret(digits),
      // 访客不对外提供任何端口（白名单 port 0 = 全拒绝，语义同 PCL）。
      tcpWhitelist: ['0'],
    });
    await collabStartInstance(toml, hostname);
    report(task, 60, '正在寻找房主…');
    collab.statusText = '正在寻找房主…';
    let host = null;
    for (let i = 0; i < COLLAB_HOST_FIND_S; i++) {
      await new Promise((resolve) => setTimeout(resolve, 1000));
      if (!collabProcessAlive()) throw new Error('网络组件启动失败：' + collabOutputTail());
      const peers = collabPeers();
      if (peers === null) continue;
      host = peers.find((p) => p.hostname.startsWith(COLLAB_HOST_PREFIX) && p.ipv4.length > 0) || null;
      if (host) break;
    }
    if (!host) throw new Error('未能找到房主，请确认邀请码正确且房主已开启协作');

    // 解码房主端口结构：ayaka-host-<主端口>-<语言数>
    const parts = host.hostname.slice(COLLAB_HOST_PREFIX.length).split('-');
    const mainPort = parseInt(parts[0], 10);
    const portCount = parseInt(parts[1], 10);
    if (parts.length !== 2
      || !Number.isInteger(mainPort) || !Number.isInteger(portCount)
      || mainPort <= 0 || mainPort > 65535
      || portCount <= 0 || portCount > 18) {
      throw new Error('房主端口信息解析失败：' + host.hostname);
    }

    report(task, 75, '正在建立端口转发…');
    collab.statusText = '正在建立端口转发…';
    const forwards = [];
    for (let i = 0; i < portCount; i++) {
      const remotePort = mainPort + i;
      // 本地沿用同端口号（与房主一致、便于口述）；被占用时改用空闲端口。
      // 注意 bind 0.0.0.0：访客浏览器在虚机外的应用侧，回环地址不可达。
      let localPort = remotePort;
      if (!(await collabPortFree(remotePort))) localPort = await collabFindFreePort();
      if (!localPort) throw new Error('无可用本地端口，请稍后重试');
      const ok = await collabAddPortForward('tcp', `0.0.0.0:${localPort}`, `${host.ipv4}:${remotePort}`);
      if (!ok) throw new Error(`端口转发建立失败（远程端口 ${remotePort}），请重试`);
      forwards.push({ localPort, remotePort });
    }
    collab.forwards = forwards;
    collab.stage = 'ready';
    collab.statusText = '已加入协作';
    collabStartMonitor();
    task.result = collabSnapshot();
    report(task, 100, '已加入协作');
  } catch (e) {
    collabFailure(e);
    throw e;
  }
}

function handleCollabStatus(res) {
  return json(res, 200, collabSnapshot());
}

function handleCollabStop(res) {
  collabReset();
  log('协作会话已停止');
  return json(res, 200, collabSnapshot());
}

// ============================================================
// 心跳 / 杂项
// ============================================================

/**
 * 写 endpoint.json。
 *
 * 先写临时文件再 rename：AMCL 每 10s 读这个文件，如果读到写了一半的 JSON
 * 会判定「解析失败」并切到离线态，造成界面闪烁。rename 在同一个文件系统内是原子的。
 */
function writeEndpoint() {
  const file = path.join(SHARE, 'endpoint.json');
  const payload = {
    ip: primaryIp(),
    agentPort: AGENT_PORT,
    tokenFingerprint: crypto.createHash('sha256').update(TOKEN).digest('hex').slice(0, 16),
    stackVersion: readStackVersion(),
    stackVariant: readStackVariant(),
    state: stackState,
    processes: statusPayload().processes,
    heartbeatTs: Date.now(),
  };
  try {
    const tmp = `${file}.tmp`;
    fs.writeFileSync(tmp, JSON.stringify(payload, null, 2));
    fs.renameSync(tmp, file);
  } catch (e) {
    log(`写 endpoint.json 失败：${e}（共享文件夹是否已挂载？）`);
  }
}

/** 取虚机在 NAT 网络中的地址：Routing 表默认路由对应的源地址（带 60s 缓存）。 */
function primaryIp() {
  const now = Date.now();
  if (cachedIp && now - cachedIpAt < IP_CACHE_MS) return cachedIp;
  const result = spawnSync('bash', ['-c', "ip route get 1.1.1.1 2>/dev/null | head -1 | awk '{print $7}'"],
    { encoding: 'utf8', timeout: 5000 });
  const ip = (result.stdout || '').trim();
  if (ip) {
    cachedIp = ip;
    cachedIpAt = now;
    return ip;
  }
  // 查询失败时沿用旧值：短暂的路由查询失败不该让应用看到地址跳成 127.0.0.1。
  return cachedIp || '127.0.0.1';
}

function readStackVersion() {
  try {
    const info = JSON.parse(fs.readFileSync(path.join(ROOT, 'stack-version.json'), 'utf8'));
    return String(info.stackVersion || '');
  } catch (_) {
    return '';
  }
}

function readInstallFingerprint() {
  try {
    const manifest = path.join(SERVICES_DIR, '.manifest.json');
    return crypto.createHash('sha256').update(fs.readFileSync(manifest)).digest('hex').slice(0, 16);
  } catch (_) {
    return '';
  }
}

function sha256File(file) {
  return crypto.createHash('sha256').update(fs.readFileSync(file)).digest('hex');
}

/** 时间恒定字符串比较：长度不同也走完整轮比较，避免长度泄漏。 */
function timingSafeEqual(a, b) {
  const ba = Buffer.from(String(a));
  const bb = Buffer.from(String(b));
  const len = Math.max(ba.length, bb.length);
  let diff = ba.length ^ bb.length;
  for (let i = 0; i < len; i++) {
    diff |= (ba[i] || 0) ^ (bb[i] || 0);
  }
  return diff === 0;
}

function readJson(req) {
  return new Promise((resolve) => {
    const chunks = [];
    let size = 0;
    req.on('data', (c) => {
      size += c.length;
      if (size > 1024 * 1024) {
        req.destroy();
        return resolve({});
      }
      chunks.push(c);
    });
    req.on('end', () => {
      if (chunks.length === 0) return resolve({});
      try {
        resolve(JSON.parse(Buffer.concat(chunks).toString('utf8')));
      } catch (_) {
        resolve({});
      }
    });
    req.on('error', () => resolve({}));
  });
}

/**
 * 读 JSON 请求体（上限可配置，供 /sync/* 等大请求体路由使用）。
 *
 * 与 readJson 的差异：超限时返回 null（调用方回 413）而不是静默 {}——
 * 文档推送超限必须让 App 明确知道，否则会表现为「推送成功但内容为空」。
 * 解析失败仍返回 {}（与 readJson 一致：坏 JSON 与空体同罪，交由参数校验拒绝）。
 */
function readJsonMax(req, maxBytes) {
  return new Promise((resolve) => {
    const chunks = [];
    let size = 0;
    let aborted = false;
    req.on('data', (c) => {
      size += c.length;
      if (size > maxBytes) {
        aborted = true;
        req.destroy();
        return resolve(null);
      }
      chunks.push(c);
    });
    req.on('end', () => {
      if (aborted) return resolve(null);
      if (chunks.length === 0) return resolve({});
      try {
        resolve(JSON.parse(Buffer.concat(chunks).toString('utf8')));
      } catch (_) {
        resolve({});
      }
    });
    req.on('error', () => resolve(null));
  });
}

function json(res, status, payload) {
  const body = JSON.stringify(payload);
  res.writeHead(status, { 'Content-Type': 'application/json; charset=utf-8', 'Content-Length': Buffer.byteLength(body) });
  res.end(body);
}

function log(message) {
  const line = `[${new Date().toISOString()}] ${message}`;
  console.log(line);
  try {
    fs.appendFileSync(path.join(LOG_DIR, 'agent.log'), line + '\n');
  } catch (_) {
    // 日志落盘失败不能影响主流程（例如 LOG_DIR 尚未创建的第一条日志）。
  }
}

async function shutdown(signal) {
  if (shuttingDown) return;
  shuttingDown = true;
  log(`收到 ${signal}，正在停止全部服务`);
  if (heartbeatTimer) clearInterval(heartbeatTimer);
  // 协作网络实例是唯一不属于服务栈的子进程：退出前必须一并收掉，
  // 否则 easytier-core 会在 agent 死后继续占用虚拟网。
  collabReset();
  stackState = 'stopping';
  writeEndpoint();
  await stopAll();
  stackState = 'stopped';
  writeEndpoint();
  process.exit(0);
}

function fail(message) {
  console.error(`[agent] ${message}`);
  process.exit(1);
}

function parseArgs(argv) {
  const out = {};
  for (let i = 0; i < argv.length; i++) {
    const item = argv[i];
    if (!item.startsWith('--')) continue;
    out[item.slice(2)] = argv[i + 1];
    i += 1;
  }
  return out;
}

// 只有直接执行才起服务：被 require（单测）时只导出纯函数，不碰端口与磁盘。
if (require.main === module) {
  main();
}

module.exports = {
  validateArchiveMembers,
  RESTORE_ALLOWED_TOPS,
  // 以下两个只为离线验证导出（用一个假 ROOT 跑一遍语言端口生成），
  // 服务运行时它们是内部实现细节。
  renderNginx,
  renderLanguageConfig,
  readBootstrapSettings,
  // 符号面板补丁执行体（US14）：同样只为离线验证导出——
  // 可用夹具 pages 目录直接跑，断言 stdout JSON 的 ok/changed 字段。
  runSymbolPatch,
  // 远程协作（US15）：纯函数导出供离线单测（T069）——
  // 邀请码校验/提取与 TOML 生成不依赖任何运行态。
  collabFindCode,
  collabChecksumOk,
  collabCheckDigitIndex,
  collabBuildToml,
};
