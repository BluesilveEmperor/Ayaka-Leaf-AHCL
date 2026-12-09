/**
 * FolderSyncEngine.ets — US-F 本地文件夹 ↔ 项目双向同步引擎（T102）。
 *
 * 算法与 PCL FolderSyncService 逐条对齐（2026-11 镜像内实证的通道），按本平台
 * 能力重排为两个循环：
 *
 * - **本地快循环**（2s，AYAKALEAF_SYNC_LOCAL_POLL_MS）：递归扫描绑定目录，按
 *   mtime/size 与索引比对，内容有变的**已知文本文档**立即经 Agent `/sync/doc`
 *   推送（与编辑器保存同通道，协作者实时可见）。索引里没有的文件不在这一轮
 *   推送——「新文件」必须先经远端轮确认远端确实没有，否则首次同步会把整个
 *   本地目录当作新文件盲目上传（422 风暴）。
 * - **远端慢循环**（30s，AYAKALEAF_SYNC_REMOTE_POLL_MS）：会话下载项目 zip
 *   （`/Project/:id/download/zip`，路由打包前已 flush 文档缓存）→ 解压（zlib）
 *   → 与索引（上次同步快照）三方比对 → 应用远端变更、收集推送候选并执行。
 *   三方比对同时是快循环漏检（同一秒内两次保存）的兜底：慢循环永远全量哈希。
 *
 * 冲突规则（FR-047「绝不静默覆盖」）：
 * - 推送防线：`/sync/doc` 携带 expectedSha256（上次同步成功时的内容哈希），
 *   Agent 比对远端当前内容，不一致回 409 remote_conflict → 跳过推送，交给
 *   慢循环做三方合并；
 * - 双端同改：远端落盘为当前版本，本地原文件保存为
 *   `名称.conflict-YYYYMMDD-HHMMSS.扩展名` 副本，双方版本均保留并显式提示。
 *
 * 哈希规则（与 PCL HashFile 一致）：文本文档先 CRLF→LF 规范化再 sha256（小写
 * hex；远端文档恒为 LF，本地编辑器 CRLF 保存不产生虚假差异），二进制按原始
 * 字节。Agent 端 `lines.join('\n')` 后哈希，与本侧规范化哈希可比。
 *
 * v1 范围限制（PCL 对齐）：删除/重命名不双向传播（本地删+远端未删=冻结；
 * 远端改了会复活；远端删=本地冻结）；已存在二进制文件的修改不推送（明确
 * 提示在工作台手动替换），新增二进制文件正常上传。
 *
 * 页面不可见降频（setThrottled → AYAKALEAF_SYNC_IDLE_POLL_MS）、服务未启动
 * 安静跳过、HTTP 429 退避 3 分钟、同类通知 10 分钟节流，均与 PCL 行为对齐。
 */
import { common } from '@kit.AbilityKit';
import { fileIo as fs, hash } from '@kit.CoreFileKit';
import zlib from '@ohos.zlib';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import {
  AppLogger, LOG_DOMAIN_AYAKALEAF, stringToUtf8, ensureDirSync,
  AYAKALEAF_SYNC_LOCAL_POLL_MS, AYAKALEAF_SYNC_REMOTE_POLL_MS, AYAKALEAF_SYNC_IDLE_POLL_MS
} from 'commons';
import { AgentClient } from '../agent/AgentClient';
import { AgentApiError, SyncTreeNode, SyncTreeView } from '../agent/AgentModels';
import {
  OverleafAccountError, OverleafAccountErrorKind, OverleafAccountService
} from '../account/OverleafAccountService';
import {
  AyakaleafSettingsStore, FolderSyncBindingRecord, FolderSyncBindingState
} from '../service/AyakaleafSettings';
import {
  FolderBindingManager, isSyncExcluded, LocalFolderAccess, SyncIndexEntry, SyncIndexStore
} from './FolderSyncBinding';

const TAG: string = 'FolderSyncEngine';

/** 同类通知节流窗口：与 PCL ErrorNoticeThrottle 一致（10 分钟）。 */
const NOTICE_THROTTLE_MS: number = 10 * 60 * 1000;
/** 通知环形缓冲上限。 */
const NOTICE_RING_SIZE: number = 50;
/** HTTP 429 退避时长（Overleaf /login 限流窗口 120s，留一倍余量）。 */
const RATE_LIMIT_BACKOFF_MS: number = 3 * 60 * 1000;
/** zip 解压工作目录（cacheDir 下，随系统清理）。 */
const SYNC_CACHE_DIR: string = 'ayakaleaf-sync';

/**
 * 文本文档判定（PCL OverleafProjectContentService.IsDocFile 全表）。
 * 命中的走 doc-updater setDoc 推送 / 冲突副本文本哈希；其余视为二进制走上传。
 */
const SYNC_DOC_EXTENSIONS: string[] = [
  'tex', 'sty', 'cls', 'bib', 'bst',
  'md', 'markdown', 'txt', 'csv',
  'json', 'yaml', 'yml', 'toml', 'xml',
  'html', 'htm', 'js', 'ts', 'css',
  'py', 'r', 'lua', 'sh', 'bat', 'ps1', 'texi', 'ltx'
];

/** 通知种类。 */
export enum SyncNoticeKind {
  /** 冲突（双方保留，需人工合并）。 */
  CONFLICT = 'conflict',
  /** 信息（如二进制替换指引）。 */
  INFO = 'info',
  /** 错误（本轮动作失败）。 */
  ERROR = 'error',
}

/** 一条同步通知（T103 冲突提示中心的数据源）。 */
export interface SyncNotice {
  kind: SyncNoticeKind;
  projectId: string;
  projectName: string;
  message: string;
  tsMs: number;
}

/** 一轮远端循环的统计（syncNow 返回给 UI 展示）。 */
export interface SyncCycleStats {
  pulled: number;
  pushed: number;
  conflicts: number;
  errors: number;
}

/** 引擎依赖注入。全部函数/对象由装配方（T103 页面）提供。 */
export interface FolderSyncEngineOptions {
  agent: AgentClient;
  account: OverleafAccountService;
  settings: AyakaleafSettingsStore;
  /** 当前本地用户名（服务端账号开户/登录用）。 */
  localUserName: () => string;
  /** 服务是否在线；false 时两轮安静跳过（引擎离线是常态，不通知）。 */
  isServiceOnline: () => boolean;
  /** 通知回调（UI 即时刷新）；null 表示只留环形缓冲。 */
  onNotice: ((notice: SyncNotice) => void) | null;
}

/** 本地扫描的单个文件条目。 */
interface LocalScanEntry {
  absPath: string;
  mtimeMs: number;
  size: number;
}

/** 单条绑定的运行时状态（内存态，不落盘）。 */
class BindingRuntime {
  record: FolderSyncBindingRecord;
  /** 循环互斥：快/慢两轮共用，防止同一绑定的同步动作交错。 */
  busy: boolean = false;
  /** 429 退避截止（毫秒戳）。 */
  backoffUntilMs: number = 0;
  /** 通知节流：上次通知时间与文案。 */
  lastNoticeMs: number = 0;
  lastNoticeMessage: string = '';

  constructor(record: FolderSyncBindingRecord) {
    this.record = record;
  }
}

/** 一次 zip 解压会话：文件表 + 用完清理。dispose 前 files 里的路径必须可用。 */
class ExtractedProject {
  /** 项目内相对路径 → 解压产物绝对路径。 */
  readonly files: Map<string, string> = new Map<string, string>();
  private readonly cleanupPaths_: string[] = [];

  addCleanupPath(path: string): void {
    this.cleanupPaths_.push(path);
  }

  dispose(): void {
    for (const path of this.cleanupPaths_) {
      removeRecursive(path);
    }
  }
}

export class FolderSyncEngine {
  private readonly context_: common.Context;
  private readonly options_: FolderSyncEngineOptions;
  private readonly manager_: FolderBindingManager;
  private readonly index_: SyncIndexStore;
  private runtimes_: BindingRuntime[] = [];
  private started_: boolean = false;
  private throttled_: boolean = false;
  private localTimer_: number = -1;
  private remoteTimer_: number = -1;
  /** 缓存会话（overleaf.sid）；失效置空，下一轮重登。 */
  private sid_: string = '';
  private notices_: SyncNotice[] = [];

  constructor(context: common.Context, options: FolderSyncEngineOptions) {
    this.context_ = context;
    this.options_ = options;
    this.manager_ = new FolderBindingManager(context, options.settings);
    this.index_ = new SyncIndexStore(context);
  }

  // ---------------- 生命周期 ----------------

  /** 启动双循环（幂等）。 */
  start(): void {
    if (this.started_) return;
    this.started_ = true;
    this.schedule();
    AppLogger.info(TAG, '同步引擎已启动', LOG_DOMAIN_AYAKALEAF);
  }

  /** 停止双循环（幂等）。在途周期不中断，只是不再发起新周期。 */
  stop(): void {
    if (!this.started_) return;
    this.started_ = false;
    this.schedule();
    AppLogger.info(TAG, '同步引擎已停止', LOG_DOMAIN_AYAKALEAF);
  }

  /** 页面可见性降频（true → 两轮都切到 IDLE 节奏）。 */
  setThrottled(throttled: boolean): void {
    if (this.throttled_ === throttled) return;
    this.throttled_ = throttled;
    this.schedule();
  }

  /** 立即对某绑定跑一轮远端循环（绑定/手动同步用）。未绑定返回 null。 */
  async syncNow(projectId: string): Promise<SyncCycleStats | null> {
    this.refreshRuntimes();
    const runtime: BindingRuntime | null = this.runtimeOf(projectId);
    if (runtime === null) return null;
    if (runtime.busy) return null;
    runtime.busy = true;
    try {
      return await this.runRemoteCycle(runtime);
    } finally {
      runtime.busy = false;
    }
  }

  /** 通知环形缓冲快照（最新在前）。 */
  notices(): SyncNotice[] {
    const result: SyncNotice[] = [];
    for (let i = this.notices_.length - 1; i >= 0; i--) {
      result.push(this.notices_[i]);
    }
    return result;
  }

  /** 清空通知缓冲。 */
  clearNotices(): void {
    this.notices_ = [];
  }

  /** 令缓存会话失效（下一次取会话重新登录）。 */
  invalidateSession(): void {
    this.sid_ = '';
  }

  // ---------------- 循环调度 ----------------

  private schedule(): void {
    if (this.localTimer_ >= 0) {
      clearInterval(this.localTimer_);
      this.localTimer_ = -1;
    }
    if (this.remoteTimer_ >= 0) {
      clearInterval(this.remoteTimer_);
      this.remoteTimer_ = -1;
    }
    if (!this.started_) return;
    const localMs: number = this.throttled_ ? AYAKALEAF_SYNC_IDLE_POLL_MS : AYAKALEAF_SYNC_LOCAL_POLL_MS;
    const remoteMs: number = this.throttled_ ? AYAKALEAF_SYNC_IDLE_POLL_MS : AYAKALEAF_SYNC_REMOTE_POLL_MS;
    this.localTimer_ = setInterval((): void => {
      this.fireLocalTick();
    }, localMs);
    this.remoteTimer_ = setInterval((): void => {
      this.fireRemoteTick();
    }, remoteMs);
  }

  private fireLocalTick(): void {
    this.localTick().then((): void => {
    }, (e: Object): void => {
      AppLogger.warn(TAG, '本地同步轮询异常', e, LOG_DOMAIN_AYAKALEAF);
    });
  }

  private fireRemoteTick(): void {
    this.remoteTick().then((): void => {
    }, (e: Object): void => {
      AppLogger.warn(TAG, '远端同步轮询异常', e, LOG_DOMAIN_AYAKALEAF);
    });
  }

  private async localTick(): Promise<void> {
    if (!this.started_ || !this.options_.isServiceOnline()) return;
    this.refreshRuntimes();
    for (const runtime of this.runtimes_) {
      if (runtime.busy) continue;
      runtime.busy = true;
      try {
        await this.runLocalScan(runtime);
      } finally {
        runtime.busy = false;
      }
    }
  }

  private async remoteTick(): Promise<void> {
    if (!this.started_ || !this.options_.isServiceOnline()) return;
    this.refreshRuntimes();
    for (const runtime of this.runtimes_) {
      if (runtime.busy) continue;
      runtime.busy = true;
      try {
        await this.runRemoteCycle(runtime);
      } finally {
        runtime.busy = false;
      }
    }
  }

  // ---------------- 本地快循环（2s 推送已知的文本文档变更） ----------------

  private async runLocalScan(runtime: BindingRuntime): Promise<void> {
    const record: FolderSyncBindingRecord = runtime.record;
    if (record.state !== FolderSyncBindingState.ACTIVE) return;
    if (Date.now() < runtime.backoffUntilMs) return;
    if (!this.ensureDirectoryUsable(runtime)) return;

    const entries: Map<string, SyncIndexEntry> = this.loadIndexMap(record.projectId);
    const localFiles: Map<string, LocalScanEntry> =
      FolderSyncEngine.scanLocal(record.localRootPath, record.excludedPatterns);
    const relPaths: string[] = [];
    localFiles.forEach((scan: LocalScanEntry, relPath: string): void => {
      relPaths.push(relPath);
    });
    let changed: boolean = false;
    let tree: SyncTreeView | null = null;
    let treeFetched: boolean = false;

    // 快循环只处理「索引里已有」的文件；新文件交给慢循环判定（见头注释）。
    for (const relPath of relPaths) {
      const entry: SyncIndexEntry | undefined = entries.get(relPath);
      if (entry === undefined) continue;
      const scan: LocalScanEntry = localFiles.get(relPath) as LocalScanEntry;
      if (entry.mtimeMs === scan.mtimeMs && entry.size === scan.size) continue;
      if (!FolderSyncEngine.isDocFile(relPath)) {
        this.throttledNotice(runtime, SyncNoticeKind.INFO,
          `二进制文件「${relPath}」的本地修改不支持自动同步，请在工作台项目页上传替换该文件`);
        continue;
      }
      let raw: string;
      try {
        raw = fs.readTextSync(scan.absPath);
      } catch (e) {
        this.throttledNotice(runtime, SyncNoticeKind.INFO,
          `文件「${relPath}」不是有效的 UTF-8 文本，无法作为文档同步，请在工作台手动处理`);
        continue;
      }
      const content: string = raw.replace(/\r\n/g, '\n');
      const sha: string = FolderSyncEngine.sha256Hex(stringToUtf8(content));
      if (sha === entry.sha256) {
        // 内容没变（触碰/重写同内容）：只刷新 stat，避免无谓推送。
        entry.mtimeMs = scan.mtimeMs;
        entry.size = scan.size;
        changed = true;
        continue;
      }
      if (!treeFetched) {
        tree = await this.fetchTree(record.projectId);
        treeFetched = true;
      }
      const node: SyncTreeNode | null = FolderSyncEngine.findTreeNode(tree, relPath, 'doc');
      if (node === null) continue; // 树里没有（远端已删/未建）：交给慢循环
      try {
        // expectedSha256 = 索引里的上次同步哈希（冲突防线，FR-047）。
        await this.options_.agent.pushSyncDoc(record.projectId, node.id, content, entry.sha256);
        entry.mtimeMs = scan.mtimeMs;
        entry.size = scan.size;
        entry.sha256 = sha;
        changed = true;
      } catch (e) {
        this.handleQuickPushError(runtime, relPath, e as Object);
      }
    }
    if (this.saveIndexIfChanged(record.projectId, entries, changed)) {
      this.touchRecord(record.projectId, true, 0);
    }
  }

  private handleQuickPushError(runtime: BindingRuntime, relPath: string, e: Object): void {
    if (e instanceof AgentApiError) {
      if (e.code === 'remote_conflict') return; // 交给慢循环三方合并
      if (e.unreachable || e.code === 'engine_offline' || e.code === 'no_token') return; // 引擎离线安静跳过
      if (e.code === 'doc_not_found') {
        this.throttledNotice(runtime, SyncNoticeKind.INFO,
          `文档「${relPath}」已在远端被删除，本地修改暂不同步（远端删除不传播，删除本地文件可停止提示）`);
        return;
      }
    }
    const err = e as Error;
    this.throttledNotice(runtime, SyncNoticeKind.ERROR, `推送「${relPath}」失败：${err.message}`);
  }

  // ---------------- 远端慢循环（30s 三方比对全量同步） ----------------

  private async runRemoteCycle(runtime: BindingRuntime): Promise<SyncCycleStats> {
    const record: FolderSyncBindingRecord = runtime.record;
    const stats: SyncCycleStats = { pulled: 0, pushed: 0, conflicts: 0, errors: 0 };
    if (record.state === FolderSyncBindingState.PAUSED) return stats;
    if (Date.now() < runtime.backoffUntilMs) return stats;
    if (!this.ensureDirectoryUsable(runtime)) return stats;

    // 1) 会话（进程内缓存；登录失败不区分 429——30s 节奏本身低于限流窗口）。
    let sid: string;
    try {
      sid = await this.sessionSid();
    } catch (e) {
      const err = e as Error;
      this.throttledNotice(runtime, SyncNoticeKind.ERROR, `本地同步登录失败：${err.message}`);
      return stats;
    }

    // 2) 拉取项目 zip（会话失效重登一次；429 退避 3 分钟）。
    let zipBytes: Uint8Array;
    try {
      zipBytes = await this.options_.account.downloadProjectZip(sid, record.projectId);
    } catch (e) {
      if (e instanceof OverleafAccountError
        && e.kind === OverleafAccountErrorKind.SESSION_EXPIRED) {
        this.invalidateSession();
        try {
          sid = await this.sessionSid();
          zipBytes = await this.options_.account.downloadProjectZip(sid, record.projectId);
        } catch (e2) {
          this.handlePullError(runtime, e2 as Error);
          return stats;
        }
      } else {
        this.handlePullError(runtime, e as Error);
        return stats;
      }
    }

    // 3) 解压 + 扫描 + 三方比对。解压失败（zip 损坏）按本轮失败计，
    //    不向调用方（syncNow/轮询）抛异常——UI 拿到统计与提示即可。
    let extracted: ExtractedProject;
    try {
      extracted = await this.extractProjectZip(zipBytes, record.projectId, record.excludedPatterns);
    } catch (e) {
      stats.errors++;
      this.throttledNotice(runtime, SyncNoticeKind.ERROR,
        `解包项目内容失败：${(e as Error).message}`);
      return stats;
    }
    try {
      const manifest: Map<string, SyncIndexEntry> = this.loadIndexMap(record.projectId);
      const localFiles: Map<string, LocalScanEntry> =
        FolderSyncEngine.scanLocal(record.localRootPath, record.excludedPatterns);
      const pushCandidates: string[] = [];
      const remotePaths: string[] = [];
      extracted.files.forEach((remoteAbs: string, relPath: string): void => {
        remotePaths.push(relPath);
      });

      for (const relPath of remotePaths) {
        const remoteAbs: string = extracted.files.get(relPath) as string;
        const entry: SyncIndexEntry | undefined = manifest.get(relPath);
        const scan: LocalScanEntry | undefined = localFiles.get(relPath);
        const remoteSha: string = await FolderSyncEngine.hashFile(remoteAbs, relPath);
        if (entry === undefined) {
          // 首见：绑定后新出现的远端文件。
          if (scan === undefined) {
            const localAbs: string = this.localAbsOf(record.localRootPath, relPath);
            FolderSyncEngine.copyIntoPlace(remoteAbs, localAbs);
            this.addIndexEntry(manifest, relPath, localAbs, remoteSha);
            stats.pulled++;
          } else {
            const localSha: string = await FolderSyncEngine.hashFile(scan.absPath, relPath);
            if (localSha === remoteSha) {
              this.addIndexEntry(manifest, relPath, scan.absPath, localSha);
            } else {
              FolderSyncEngine.makeConflictCopy(scan.absPath);
              FolderSyncEngine.copyIntoPlace(remoteAbs, scan.absPath);
              this.addIndexEntry(manifest, relPath, scan.absPath, remoteSha);
              stats.conflicts++;
              this.notice(runtime, SyncNoticeKind.CONFLICT,
                `「${record.projectName}」绑定目录中已存在 ${relPath} 且与项目内容不同：`
                + '已把本地原文件保存为冲突副本，项目版本覆盖同名文件。');
            }
          }
          continue;
        }
        const localSha: string | null = scan !== undefined
          ? await FolderSyncEngine.hashFile(scan.absPath, relPath) : null;
        const localChanged: boolean = localSha !== null && localSha !== entry.sha256;
        const remoteChanged: boolean = remoteSha !== entry.sha256;
        const localAbs: string = this.localAbsOf(record.localRootPath, relPath);
        if (remoteChanged && (localSha === null || localChanged)) {
          if (localSha === null) {
            // 本地已删除、远端有修改：远端版本落盘（删除不传播，修改优先）。
            FolderSyncEngine.copyIntoPlace(remoteAbs, localAbs);
            this.refreshIndexEntry(entry, localAbs, remoteSha);
            stats.pulled++;
          } else {
            // 双端同改且内容不同：冲突 → 保留双方版本。
            FolderSyncEngine.makeConflictCopy(localAbs);
            FolderSyncEngine.copyIntoPlace(remoteAbs, localAbs);
            this.refreshIndexEntry(entry, localAbs, remoteSha);
            stats.conflicts++;
            this.notice(runtime, SyncNoticeKind.CONFLICT,
              `「${relPath}」在本地与 Overleaf 两端都被修改：本地修改已保存为冲突副本，`
              + '远端版本覆盖当前文件，请对照两份内容手工合并。');
          }
        } else if (remoteChanged) {
          // 远端改、本地未改：直接应用。
          FolderSyncEngine.copyIntoPlace(remoteAbs, localAbs);
          this.refreshIndexEntry(entry, localAbs, remoteSha);
          stats.pulled++;
        } else if (localChanged) {
          // 本地改、远端未改：推送候选。
          pushCandidates.push(relPath);
        }
        // 双端均未改：无需处理。
      }

      // 本地新增（远端与索引都没有）：推送候选。
      localFiles.forEach((scan: LocalScanEntry, relPath: string): void => {
        if (manifest.has(relPath) || extracted.files.has(relPath)) return;
        pushCandidates.push(relPath);
      });

      // 4) 推送。
      if (pushCandidates.length > 0) {
        await this.pushCandidates(runtime, sid, manifest, localFiles, pushCandidates, stats);
      }

      // 5) 清理：两端都不存在的条目出索引（纯瘦身，不影响语义）。
      const pruned: string[] = [];
      manifest.forEach((entry: SyncIndexEntry, relPath: string): void => {
        if (!localFiles.has(relPath) && !extracted.files.has(relPath)) pruned.push(relPath);
      });
      for (const relPath of pruned) {
        manifest.delete(relPath);
      }

      // 6) 落盘（索引每轮保存——它是下一轮三方比对的基线，必须与已应用状态一致）。
      this.saveIndexMap(record.projectId, manifest);
      this.touchRecord(record.projectId, false, stats.conflicts);
      if (stats.pulled + stats.pushed + stats.conflicts + stats.errors > 0) {
        AppLogger.info(TAG,
          `本地同步完成（${record.projectName}）：拉取 ${stats.pulled}，推送 ${stats.pushed}，`
          + `冲突 ${stats.conflicts}，失败 ${stats.errors}`, LOG_DOMAIN_AYAKALEAF);
      }
      return stats;
    } finally {
      extracted.dispose();
    }
  }

  /** 推送候选执行（PCL push 段对齐：doc→setDoc、新文件→会话上传、二进制→提示）。 */
  private async pushCandidates(runtime: BindingRuntime, sid: string,
    manifest: Map<string, SyncIndexEntry>, localFiles: Map<string, LocalScanEntry>,
    candidates: string[], stats: SyncCycleStats): Promise<void> {
    const record: FolderSyncBindingRecord = runtime.record;
    const tree: SyncTreeView | null = await this.fetchTree(record.projectId);
    if (tree === null) {
      stats.errors++;
      this.throttledNotice(runtime, SyncNoticeKind.ERROR,
        '读取项目文件树失败，本轮推送已跳过（拉取结果已生效）');
      return;
    }
    let csrf: string = '';
    for (const relPath of candidates) {
      const scan: LocalScanEntry | undefined = localFiles.get(relPath);
      if (scan === undefined) continue;
      try {
        if (FolderSyncEngine.isDocFile(relPath)) {
          const node: SyncTreeNode | null = FolderSyncEngine.findTreeNode(tree, relPath, 'doc');
          if (node !== null) {
            await this.pushDocSlowly(runtime, manifest, relPath, scan, node);
          } else {
            // 远端不存在该文档（新建或远端已删）：走上传补建。
            csrf = await this.ensureCsrf(sid, csrf);
            await this.options_.account.uploadProjectFile(sid, csrf, record.projectId,
              tree.rootFolderId, relPath, scan.absPath);
            this.addIndexEntry(manifest, relPath, scan.absPath,
              await FolderSyncEngine.hashFile(scan.absPath, relPath));
          }
        } else {
          if (FolderSyncEngine.findTreeNode(tree, relPath, '') !== null) {
            // 已存在二进制文件的修改无法经上传接口替换（DuplicateNameError）：
            // 明确告知用户在工作台手动替换，绝不静默丢弃。
            stats.errors++;
            this.throttledNotice(runtime, SyncNoticeKind.INFO,
              `二进制文件「${relPath}」的本地修改不支持自动同步，请在工作台项目页上传替换该文件`);
            continue;
          }
          csrf = await this.ensureCsrf(sid, csrf);
          await this.options_.account.uploadProjectFile(sid, csrf, record.projectId,
            tree.rootFolderId, relPath, scan.absPath);
          this.addIndexEntry(manifest, relPath, scan.absPath,
            await FolderSyncEngine.hashFile(scan.absPath, relPath));
        }
        stats.pushed++;
      } catch (e) {
        this.handlePushError(runtime, relPath, e as Error, stats);
      }
    }
  }

  /** 慢循环文档推送：基线哈希来自索引（三方比对已确认远端未变）。 */
  private async pushDocSlowly(runtime: BindingRuntime, manifest: Map<string, SyncIndexEntry>,
    relPath: string, scan: LocalScanEntry, node: SyncTreeNode): Promise<void> {
    const entry: SyncIndexEntry | undefined = manifest.get(relPath);
    if (entry === undefined) return; // 远端有但本轮尚未建索引：矛盾态，跳过等下一轮
    const raw: string = fs.readTextSync(scan.absPath);
    const content: string = raw.replace(/\r\n/g, '\n');
    await this.options_.agent.pushSyncDoc(runtime.record.projectId, node.id, content, entry.sha256);
    this.refreshIndexEntry(entry, scan.absPath, FolderSyncEngine.sha256Hex(stringToUtf8(content)));
  }

  private handlePushError(runtime: BindingRuntime, relPath: string, e: Error,
    stats: SyncCycleStats): void {
    if (e instanceof OverleafAccountError
      && e.kind === OverleafAccountErrorKind.UPLOAD_DUPLICATE) {
      stats.errors++;
      this.throttledNotice(runtime, SyncNoticeKind.INFO,
        `「${relPath}」上传被拒：项目里已存在同名文件（可能已被其他协作者创建）`);
      return;
    }
    if (e instanceof AgentApiError && e.code === 'remote_conflict') {
      // 三方比对后远端又被改（竞态窗口）：跳过，下一轮慢循环做双方保留合并。
      stats.errors++;
      this.throttledNotice(runtime, SyncNoticeKind.CONFLICT,
        `「${relPath}」推送时远端刚好被修改，已跳过；下一轮同步会把双方版本都保留。`);
      return;
    }
    stats.errors++;
    this.throttledNotice(runtime, SyncNoticeKind.ERROR, `推送「${relPath}」失败：${e.message}`);
  }

  private handlePullError(runtime: BindingRuntime, e: Error): void {
    if (e instanceof OverleafAccountError
      && (e.kind === OverleafAccountErrorKind.SERVICE_UNAVAILABLE)) {
      return; // 服务离线是常态：安静跳过，不刷通知
    }
    if (e.message.indexOf('429') >= 0) {
      runtime.backoffUntilMs = Date.now() + RATE_LIMIT_BACKOFF_MS;
      AppLogger.warn(TAG, `${runtime.record.projectName}：服务端限流（HTTP 429），暂停同步 3 分钟后自动恢复`,
        null, LOG_DOMAIN_AYAKALEAF);
      return;
    }
    this.throttledNotice(runtime, SyncNoticeKind.ERROR, `下载项目内容失败：${e.message}`);
  }

  private async ensureCsrf(sid: string, cached: string): Promise<string> {
    if (cached.length > 0) return cached;
    return await this.options_.account.sessionCsrfToken(sid);
  }

  /** 目录可用性守卫：ERROR 态自动恢复（目录重新可访问即回 ACTIVE），反之转 ERROR。 */
  private ensureDirectoryUsable(runtime: BindingRuntime): boolean {
    const record: FolderSyncBindingRecord = runtime.record;
    const accessible: boolean = LocalFolderAccess.isDirectoryAccessible(record.localRootPath);
    if (record.state === FolderSyncBindingState.ERROR) {
      if (!accessible) return false;
      this.manager_.setState(record.projectId, FolderSyncBindingState.ACTIVE);
      runtime.record = this.manager_.find(record.projectId) as FolderSyncBindingRecord;
      this.notice(runtime, SyncNoticeKind.INFO, `绑定目录恢复可用，「${record.projectName}」同步已自动继续`);
      return true;
    }
    if (!accessible) {
      const message: string = '绑定目录不可访问（可能已被移动/删除或目录权限被撤销），同步已暂停';
      this.manager_.setState(record.projectId, FolderSyncBindingState.ERROR, message);
      runtime.record = this.manager_.find(record.projectId) as FolderSyncBindingRecord;
      this.notice(runtime, SyncNoticeKind.ERROR, message);
      return false;
    }
    return true;
  }

  // ---------------- 会话与索引 ----------------

  private async sessionSid(): Promise<string> {
    if (this.sid_.length > 0) return this.sid_;
    this.sid_ = await this.options_.account.ensureSession(this.options_.localUserName());
    return this.sid_;
  }

  private loadIndexMap(projectId: string): Map<string, SyncIndexEntry> {
    const map: Map<string, SyncIndexEntry> = new Map<string, SyncIndexEntry>();
    for (const entry of this.index_.load(projectId)) {
      map.set(entry.path, entry);
    }
    return map;
  }

  private saveIndexMap(projectId: string, map: Map<string, SyncIndexEntry>): void {
    const entries: SyncIndexEntry[] = [];
    map.forEach((entry: SyncIndexEntry): void => {
      entries.push(entry);
    });
    this.index_.save(projectId, entries);
  }

  /** 快循环条件保存：changed=false 时不动磁盘（空转不刷盘）。 */
  private saveIndexIfChanged(projectId: string, map: Map<string, SyncIndexEntry>,
    changed: boolean): boolean {
    if (!changed) return false;
    this.saveIndexMap(projectId, map);
    return true;
  }

  private addIndexEntry(map: Map<string, SyncIndexEntry>, relPath: string,
    absPath: string, sha: string): void {
    const stat: fs.Stat = fs.statSync(absPath);
    const entry: SyncIndexEntry = {
      path: relPath,
      mtimeMs: Math.floor(stat.mtime) * 1000,
      size: stat.size,
      sha256: sha
    };
    map.set(relPath, entry);
  }

  private refreshIndexEntry(entry: SyncIndexEntry, absPath: string, sha: string): void {
    const stat: fs.Stat = fs.statSync(absPath);
    entry.mtimeMs = Math.floor(stat.mtime) * 1000;
    entry.size = stat.size;
    entry.sha256 = sha;
  }

  /** 记录时间戳/冲突计数回写（settings.json，原子写）。 */
  private touchRecord(projectId: string, localSync: boolean, conflictDelta: number): void {
    const now: number = Date.now();
    this.options_.settings.update((data): void => {
      for (const record of data.sync.bindings) {
        if (record.projectId !== projectId) continue;
        if (localSync) {
          record.lastLocalSyncTs = now;
        } else {
          record.lastRemoteSyncTs = now;
        }
        record.conflictCount += conflictDelta;
      }
    });
  }

  private async fetchTree(projectId: string): Promise<SyncTreeView | null> {
    try {
      return await this.options_.agent.syncTree(projectId);
    } catch (e) {
      const err = e as AgentApiError;
      if (!err.unreachable) {
        AppLogger.warn(TAG, `读取项目文件树失败（${projectId}）`, e as Object, LOG_DOMAIN_AYAKALEAF);
      }
      return null;
    }
  }

  private static findTreeNode(tree: SyncTreeView | null, relPath: string,
    kind: string): SyncTreeNode | null {
    if (tree === null) return null;
    for (const node of tree.files) {
      if (node.path !== relPath) continue;
      if (kind.length > 0 && node.kind !== kind) continue;
      return node;
    }
    return null;
  }

  // ---------------- zip 解压 ----------------

  private async extractProjectZip(bytes: Uint8Array, projectId: string,
    patterns: string[]): Promise<ExtractedProject> {
    const result: ExtractedProject = new ExtractedProject();
    if (bytes.length === 0) return result;
    const base: string = `${this.context_.cacheDir}/${SYNC_CACHE_DIR}`;
    ensureDirSync(base);
    const stamp: number = Date.now();
    const zipPath: string = `${base}/${projectId}-${stamp}.zip`;
    const extractDir: string = `${base}/${projectId}-${stamp}-x`;
    const file: fs.File = fs.openSync(zipPath,
      fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(file.fd, bytes.buffer);
    } finally {
      fs.closeSync(file);
    }
    // 先登记清理路径再做解压：解压失败（zip 损坏等）时立即 dispose，
    // 不给 cacheDir 留孤儿目录——runRemoteCycle 的 catch 只负责提示。
    result.addCleanupPath(zipPath);
    result.addCleanupPath(extractDir);
    try {
      fs.mkdirSync(extractDir, true);
      await zlib.decompressFile(zipPath, extractDir);
      FolderSyncEngine.collectExtracted(extractDir, '', patterns, result.files);
    } catch (e) {
      result.dispose();
      throw e as Error;
    }
    return result;
  }

  private static collectExtracted(absDir: string, relPrefix: string, patterns: string[],
    out: Map<string, string>): void {
    let names: string[];
    try {
      names = fs.listFileSync(absDir);
    } catch (e) {
      return;
    }
    for (const name of names) {
      if (isSyncExcluded(name, patterns)) continue;
      const absPath: string = `${absDir}/${name}`;
      const relPath: string = FolderSyncEngine.normalizeRelPath(
        relPrefix.length === 0 ? name : `${relPrefix}/${name}`);
      if (relPath.length === 0) continue;
      let stat: fs.Stat;
      try {
        stat = fs.lstatSync(absPath);
      } catch (e) {
        continue;
      }
      if (stat.isSymbolicLink()) continue; // 防循环
      if (stat.isDirectory()) {
        FolderSyncEngine.collectExtracted(absPath, relPath, patterns, out);
        continue;
      }
      if (!stat.isFile()) continue;
      out.set(relPath, absPath);
    }
  }

  // ---------------- 本地扫描与文件工具 ----------------

  /** 递归扫描绑定目录：排除表命中（文件名与目录名都过表）的条目不进结果。 */
  private static scanLocal(root: string, patterns: string[]): Map<string, LocalScanEntry> {
    const result: Map<string, LocalScanEntry> = new Map<string, LocalScanEntry>();
    FolderSyncEngine.walkLocal(root, '', patterns, result);
    return result;
  }

  private static walkLocal(absDir: string, relPrefix: string, patterns: string[],
    out: Map<string, LocalScanEntry>): void {
    let names: string[];
    try {
      names = fs.listFileSync(absDir);
    } catch (e) {
      return; // 目录被并发删除等：按空集处理，本轮只做拉取
    }
    for (const name of names) {
      if (isSyncExcluded(name, patterns)) continue;
      const absPath: string = `${absDir}/${name}`;
      const relPath: string = FolderSyncEngine.normalizeRelPath(
        relPrefix.length === 0 ? name : `${relPrefix}/${name}`);
      if (relPath.length === 0) continue;
      let stat: fs.Stat;
      try {
        stat = fs.lstatSync(absPath);
      } catch (e) {
        continue;
      }
      if (stat.isSymbolicLink()) continue; // 防循环与逃逸
      if (stat.isDirectory()) {
        FolderSyncEngine.walkLocal(absPath, relPath, patterns, out);
        continue;
      }
      if (!stat.isFile()) continue;
      out.set(relPath, { absPath: absPath, mtimeMs: Math.floor(stat.mtime) * 1000, size: stat.size });
    }
  }

  /** 相对路径规范化（PCL NormalizeRelativePath 对齐）：统一 / 分隔、剔空段、拒绝 `..`。 */
  private static normalizeRelPath(raw: string): string {
    const segments: string[] = [];
    const parts: string[] = raw.split('/');
    for (const part of parts) {
      const seg: string = part.trim();
      if (seg.length === 0 || seg === '.') continue;
      if (seg === '..') return '';
      segments.push(seg);
    }
    return segments.join('/');
  }

  /** 文本文档判定（PCL IsDocFile 全表对齐）。 */
  private static isDocFile(relPath: string): boolean {
    const slash: number = relPath.lastIndexOf('/');
    const name: string = slash >= 0 ? relPath.substring(slash + 1) : relPath;
    const dot: number = name.lastIndexOf('.');
    if (dot < 0) return false;
    const ext: string = name.substring(dot + 1).toLowerCase();
    return SYNC_DOC_EXTENSIONS.indexOf(ext) >= 0;
  }

  /**
   * 同步哈希：文档先 CRLF→LF 规范化（远端恒 LF，本地 CRLF 保存不产生虚假差异），
   * 非法 UTF-8 或二进制按原始字节流式哈希（fs.hash，不进内存）。
   */
  private static async hashFile(absPath: string, relPath: string): Promise<string> {
    if (FolderSyncEngine.isDocFile(relPath)) {
      try {
        const text: string = fs.readTextSync(absPath);
        return FolderSyncEngine.sha256Hex(stringToUtf8(text.replace(/\r\n/g, '\n')));
      } catch (e) {
        // 非法 UTF-8：按二进制处理
      }
    }
    // fs.hash 返回大写 hex（d.ts 注明 digits and uppercase letters），统一小写。
    const digest: string = await hash.hash(absPath, 'sha256');
    return digest.toLowerCase();
  }

  /** 内存 SHA-256 → 小写 hex（与 Agent 端 crypto digest('hex') 一致）。 */
  private static sha256Hex(bytes: Uint8Array): string {
    const md: cryptoFramework.Md = cryptoFramework.createMd('SHA256');
    md.updateSync({ data: bytes });
    const digest: Uint8Array = md.digestSync().data;
    let hex: string = '';
    for (let i = 0; i < digest.length; i++) {
      hex += (digest[i] < 16 ? '0' : '') + digest[i].toString(16);
    }
    return hex;
  }

  /** 冲突副本：`名称.conflict-YYYYMMDD-HHMMSS.扩展名`，同名追加 -2/-3（PCL 对齐）。 */
  private static makeConflictCopy(localAbsPath: string): void {
    try {
      const slash: number = localAbsPath.lastIndexOf('/');
      const dir: string = slash >= 0 ? localAbsPath.substring(0, slash) : localAbsPath;
      const name: string = slash >= 0 ? localAbsPath.substring(slash + 1) : localAbsPath;
      const dot: number = name.lastIndexOf('.');
      const base: string = dot > 0 ? name.substring(0, dot) : name;
      const ext: string = dot > 0 ? name.substring(dot) : '';
      const stamp: string = FolderSyncEngine.conflictStamp();
      let candidate: string = `${dir}/${base}.conflict-${stamp}${ext}`;
      for (let i = 2; fs.accessSync(candidate); i++) {
        candidate = `${dir}/${base}.conflict-${stamp}-${i}${ext}`;
      }
      fs.copyFileSync(localAbsPath, candidate);
    } catch (e) {
      AppLogger.warn(TAG, `生成冲突副本失败：${localAbsPath}`, e as Object, LOG_DOMAIN_AYAKALEAF);
    }
  }

  private static conflictStamp(): string {
    const now: Date = new Date();
    return `${now.getFullYear()}${FolderSyncEngine.pad2(now.getMonth() + 1)}${FolderSyncEngine.pad2(now.getDate())}`
      + `-${FolderSyncEngine.pad2(now.getHours())}${FolderSyncEngine.pad2(now.getMinutes())}`
      + `${FolderSyncEngine.pad2(now.getSeconds())}`;
  }

  /** 两位零填充。 */
  private static pad2(value: number): string {
    return value < 10 ? `0${value}` : `${value}`;
  }

  private static copyIntoPlace(src: string, dst: string): void {
    const parent: string = FolderSyncEngine.parentDir(dst);
    if (parent.length > 0) {
      FolderSyncEngine.mkdirRecursive(parent);
    }
    fs.copyFileSync(src, dst);
  }

  private localAbsOf(root: string, relPath: string): string {
    const trimmed: string = root.endsWith('/') && root.length > 1
      ? root.substring(0, root.length - 1) : root;
    return `${trimmed}/${relPath}`;
  }

  private static parentDir(path: string): string {
    const slash: number = path.lastIndexOf('/');
    return slash > 0 ? path.substring(0, slash) : '';
  }

  /** 逐级建目录（沙箱路径必为绝对路径）。已存在视为成功。 */
  private static mkdirRecursive(path: string): void {
    const segments: string[] = path.split('/');
    let acc: string = '';
    for (const segment of segments) {
      if (segment.length === 0) continue;
      acc = `${acc}/${segment}`;
      if (fs.accessSync(acc)) continue;
      try {
        fs.mkdirSync(acc, false);
      } catch (e) {
        if (!fs.accessSync(acc)) throw e as Error;
      }
    }
  }

  // ---------------- 通知 ----------------

  private notice(runtime: BindingRuntime, kind: SyncNoticeKind, message: string): void {
    const record: FolderSyncBindingRecord = runtime.record;
    const notice: SyncNotice = {
      kind: kind,
      projectId: record.projectId,
      projectName: record.projectName,
      message: message,
      tsMs: Date.now()
    };
    this.notices_.push(notice);
    if (this.notices_.length > NOTICE_RING_SIZE) {
      this.notices_.shift();
    }
    if (kind === SyncNoticeKind.ERROR) {
      AppLogger.warn(TAG, `${record.projectName}：${message}`, null, LOG_DOMAIN_AYAKALEAF);
    } else {
      AppLogger.info(TAG, message, LOG_DOMAIN_AYAKALEAF);
    }
    if (this.options_.onNotice !== null) {
      this.options_.onNotice(notice);
    }
  }

  /** 节流通知：同一绑定 10 分钟内不重复提示同类同文案（后台轮询防刷屏）。 */
  private throttledNotice(runtime: BindingRuntime, kind: SyncNoticeKind, message: string): void {
    const now: number = Date.now();
    if (now - runtime.lastNoticeMs < NOTICE_THROTTLE_MS
      && runtime.lastNoticeMessage === message) {
      return;
    }
    runtime.lastNoticeMs = now;
    runtime.lastNoticeMessage = message;
    this.notice(runtime, kind, message);
  }

  // ---------------- 运行时表维护 ----------------

  private refreshRuntimes(): void {
    const records: FolderSyncBindingRecord[] = this.manager_.list();
    const kept: BindingRuntime[] = [];
    for (const record of records) {
      let runtime: BindingRuntime | null = this.runtimeOf(record.projectId);
      if (runtime === null) {
        runtime = new BindingRuntime(record);
      } else {
        runtime.record = record;
      }
      kept.push(runtime);
    }
    this.runtimes_ = kept;
  }

  private runtimeOf(projectId: string): BindingRuntime | null {
    for (const runtime of this.runtimes_) {
      if (runtime.record.projectId === projectId) return runtime;
    }
    return null;
  }
}

/**
 * 递归删除（文件/目录/符号链接）；失败静默——清理残留不影响同步正确性。
 *
 * 放在文件作用域而不是 FolderSyncEngine 的静态方法：唯一的调用方是
 * ExtractedProject.dispose（跨类），私有静态成员对它不可见。
 */
function removeRecursive(path: string): void {
  try {
    const stat: fs.Stat = fs.lstatSync(path);
    if (stat.isDirectory()) {
      const names: string[] = fs.listFileSync(path);
      for (const name of names) {
        removeRecursive(`${path}/${name}`);
      }
      fs.rmdirSync(path);
    } else {
      fs.unlinkSync(path);
    }
  } catch (e) {
    // 静默：cacheDir 残留最多占点磁盘
  }
}
