/**
 * FolderSyncBinding.ets — US-F 本地文件夹 ↔ 项目绑定的落地件（T101）。
 *
 * 设计核心：**沙箱路径模型，而非文档 URI 模型**。
 *
 * 为什么放弃 URI 直连：文档类 URI（`file://docs/storage/...`）只支持逐文件
 * open/stat/copy——`fs.listFile` 只接受沙箱路径，**无法枚举 URI 目录的内容**，
 * 而「枚举本地文件夹」恰恰是双向同步的第一步。2in1 设备上系统提供了另一条
 * 完整通道：`Environment.getUserDocumentDir()/getUserDownloadDir()` 把用户的
 * 「文档/下载」目录映射为应用沙箱路径，配合 normal 级 user_grant 权限
 * （READ_WRITE_DOCUMENTS_DIRECTORY / READ_WRITE_DOWNLOAD_DIRECTORY）授权后，
 * listFile/stat/open/write 全套 fs 能力可用。因此：
 *   - 绑定时用 DocumentViewPicker(FOLDER) 让用户定位目录（原生体验，只做定位）；
 *   - 从选中 URI 解析出「文档/下载」下的沙箱路径作为引擎唯一工作路径；
 *   - 仅支持「文档」「下载」目录内的文件夹（PCL 支持任意路径，本平台沙箱
 *     不允许——这是有意的能力收敛，UI 明确提示而不是静默降级）。
 *
 * 权限生命周期：user_grant 授权持久有效（除非用户在系统设置里撤销），应用
 * 每次启动现取即可；权限被撤销时目录访问抛 EACCES → 引擎把绑定转 ERROR 态
 * （见 T102），UI 引导重新授权或重新绑定——绝不静默跳过。
 *
 * 索引持久化（`filesDir/ayakaleaf/sync/{projectId}.json`）：记录上次同步成功
 * 时每个文件的 path/mtimeMs/size/sha256 快照。绑定/解绑时清空，保证换目录
 * 后首次同步走全量比对而不是拿旧索引做错误的三方判断。
 */
import { abilityAccessCtrl, common, PermissionRequestResult, Permissions } from '@kit.AbilityKit';
import { Environment, fileIo as fs, fileUri, picker } from '@kit.CoreFileKit';
import {
  AppLogger, AtomicFileWriter, ensureDirSync, LOG_DOMAIN_AYAKALEAF,
  AYAKALEAF_SYNC_INDEX_DIR, AYAKALEAF_SYNC_INDEX_SCHEMA_VERSION
} from 'commons';
import {
  AyakaleafSettingsStore, FolderSyncBindingRecord, FolderSyncBindingState
} from '../service/AyakaleafSettings';

const TAG: string = 'FolderSyncBinding';

/**
 * 默认排除表（PCL FolderSyncService 全表对齐）。
 *
 * 语义（见 isExcluded）：以 `.` 开头的条目按**后缀**匹配（'.synctex.gz' 覆盖
 * 'main.synctex.gz'）；`.conflict-` 按包含匹配（冲突副本标记）；`~$` 按前缀
 * 匹配（Office 锁文件）；其余按全名等值（不区分大小写，覆盖 Thumbs.db）。
 * 绑定时快照进记录，用户后续可按条目增删。
 */
export const DEFAULT_SYNC_EXCLUSIONS: string[] = [
  // LaTeX 编译产物
  '.aux', '.bbl', '.blg', '.fdb_latexmk', '.fls', '.lof', '.log', '.lot',
  '.nav', '.out', '.snm', '.toc', '.vrb', '.xdv', '.synctex.gz', '.synctex(busy)',
  '.run.xml', '.bcf', '.idx', '.ind', '.ilg', '.glg', '.gls', '.glo', '.abr',
  // 系统杂项
  'thumbs.db', 'desktop.ini', '.ds_store', '.tmp', '~$',
  // 本引擎自身的产物：冲突副本与同步索引
  '.conflict-'
];

/**
 * 判断文件是否被排除表命中。目录名同样过这张表（用户可以用 `.git` 这类
 * 条目整目录排除——引擎在递归枚举时对目录名调用本函数）。
 */
export function isSyncExcluded(name: string, patterns: string[]): boolean {
  if (name.length === 0) return true;
  const lower: string = name.toLowerCase();
  for (const pattern of patterns) {
    if (pattern.length === 0) continue;
    if (pattern === '.conflict-') {
      if (lower.indexOf('.conflict-') >= 0) return true;
      continue;
    }
    if (pattern === '~$') {
      if (name.indexOf('~$') === 0) return true;
      continue;
    }
    if (pattern.indexOf('.') === 0) {
      if (lower.endsWith(pattern)) return true;
      continue;
    }
    if (lower === pattern) return true;
  }
  return false;
}

// ---- 索引持久化 ----

/** 单个文件的同步快照。 */
export interface SyncIndexEntry {
  /** 项目内相对路径（'chapters/intro.tex'，POSIX 分隔符，不以 '/' 开头）。 */
  path: string;
  /** Stat.mtime（秒）× 1000。秒级精度，更细的变更判定交给 sha256 比对。 */
  mtimeMs: number;
  size: number;
  sha256: string;
}

/** 索引文件的线格式。 */
interface SyncIndexFile {
  schemaVersion: number;
  projectId: string;
  entries: SyncIndexEntry[];
}

/**
 * 同步索引存取：每条绑定一个 `{projectId}.json`。
 *
 * 读取路径上「文件不存在 / 损坏 / 字段缺失」一律返回空表：索引只是缓存，
 * 丢了就走一次全量比对（等效首次同步），绝不能让缓存故障变成同步不可用。
 */
export class SyncIndexStore {
  private readonly dir_: string;

  constructor(context: common.Context) {
    this.dir_ = `${context.filesDir}/${AYAKALEAF_SYNC_INDEX_DIR}`;
  }

  /** 索引文件绝对路径。 */
  pathOf(projectId: string): string {
    return `${this.dir_}/${projectId}.json`;
  }

  load(projectId: string): SyncIndexEntry[] {
    try {
      const text: string = fs.readTextSync(this.pathOf(projectId));
      if (text.length === 0) return [];
      const file: SyncIndexFile = JSON.parse(text) as SyncIndexFile;
      if (file === null || file === undefined || !Array.isArray(file.entries)) return [];
      const entries: SyncIndexEntry[] = [];
      for (const entry of file.entries) {
        if (entry === null || entry === undefined) continue;
        if (typeof entry.path !== 'string' || entry.path.length === 0) continue;
        entries.push({
          path: entry.path,
          mtimeMs: typeof entry.mtimeMs === 'number' && entry.mtimeMs >= 0 ? entry.mtimeMs : 0,
          size: typeof entry.size === 'number' && entry.size >= 0 ? entry.size : 0,
          sha256: typeof entry.sha256 === 'string' ? entry.sha256 : ''
        });
      }
      return entries;
    } catch (e) {
      AppLogger.warn(TAG, `读取同步索引失败（项目 ${projectId}），按空索引处理`, e as Object,
        LOG_DOMAIN_AYAKALEAF);
      return [];
    }
  }

  save(projectId: string, entries: SyncIndexEntry[]): void {
    ensureDirSync(this.dir_);
    const file: SyncIndexFile = {
      schemaVersion: AYAKALEAF_SYNC_INDEX_SCHEMA_VERSION,
      projectId: projectId,
      entries: entries
    };
    AtomicFileWriter.write(this.pathOf(projectId), JSON.stringify(file, null, 2));
  }

  /** 删除索引（解绑 / 重新绑定 / 用户清空时）。失败不抛：残留索引只影响首次比对效率。 */
  clear(projectId: string): void {
    const path: string = this.pathOf(projectId);
    try {
      if (fs.accessSync(path)) fs.unlinkSync(path);
    } catch (e) {
      AppLogger.warn(TAG, `清理同步索引失败（项目 ${projectId}）`, e as Object, LOG_DOMAIN_AYAKALEAF);
    }
  }
}

// ---- 本地目录访问（定位 / 授权 / 解析 / 校验） ----

/**
 * 目录定位与授权的底层工具。全部静态：无状态、可在任何上下文直接调用。
 */
export class LocalFolderAccess {

  /**
   * 拉起系统文件选择器选一个目录（DocumentSelectMode.FOLDER，2in1 生效）。
   *
   * @returns 选中目录的 URI；用户取消返回空串（不是错误——取消是正常路径）。
   */
  static async pickFolderUri(context: common.Context): Promise<string> {
    try {
      const options: picker.DocumentSelectOptions = new picker.DocumentSelectOptions();
      options.maxSelectNumber = 1;
      options.selectMode = picker.DocumentSelectMode.FOLDER;
      const documentPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(context);
      const uris: Array<string> = await documentPicker.select(options);
      if (uris.length === 0) return '';
      return uris[0];
    } catch (e) {
      AppLogger.warn(TAG, '目录选择器调用失败', e as Object, LOG_DOMAIN_AYAKALEAF);
      return '';
    }
  }

  /** 用户「文档」目录沙箱路径；未授权或设备不支持返回空串。 */
  static userDocumentDir(): string {
    try {
      return Environment.getUserDocumentDir();
    } catch (e) {
      return '';
    }
  }

  /** 用户「下载」目录沙箱路径；未授权或设备不支持返回空串。 */
  static userDownloadDir(): string {
    try {
      return Environment.getUserDownloadDir();
    } catch (e) {
      return '';
    }
  }

  /**
   * 请求目录级访问权限。
   *
   * 用「文档/下载」哪一档由 URI 路径段决定（不依赖 Environment——它本身就要
   * 权限才能返回路径，先有鸡还是先有蛋在这里解开：段匹配不碰文件系统）。
   *
   * 走 atManager（abilityAccessCtrl）而不是 context.requestPermissionsFromUser：
   * 后者挂在 famodelonly 的完整 Context 上，本工程拿到的 common.Context 是
   * 基础接口，没有这个方法；atManager 版本恰恰只要求基础 Context。
   *
   * @returns 是否授权成功（authResults[0] === 0）。
   */
  static async ensureDirectoryPermission(context: common.Context, folderUri: string): Promise<boolean> {
    const permission: Permissions | null = LocalFolderAccess.permissionForUri(folderUri);
    if (permission === null) return false;
    try {
      const atManager: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager();
      const permissionList: Array<Permissions> = [permission];
      const result: PermissionRequestResult =
        await atManager.requestPermissionsFromUser(context, permissionList);
      if (result.authResults.length === 0) return false;
      return result.authResults[0] === 0;
    } catch (e) {
      AppLogger.warn(TAG, '请求用户目录权限失败', e as Object, LOG_DOMAIN_AYAKALEAF);
      return false;
    }
  }

  /** 根据目标目录权限重新拉取「文档/下载」沙箱路径；两端都不可用返回空串。 */
  static resolveSandboxPath(folderUri: string): string {
    const uriPath: string = LocalFolderAccess.uriPathOf(folderUri);
    if (uriPath.length === 0) return '';
    // 1) 前缀直接命中：2in1 上 URI 路径与沙箱路径同构（同一条 /storage/Users 链）。
    const docDir: string = LocalFolderAccess.userDocumentDir();
    if (docDir.length > 0 && (uriPath === docDir || uriPath.startsWith(`${docDir}/`))) {
      return uriPath;
    }
    const dlDir: string = LocalFolderAccess.userDownloadDir();
    if (dlDir.length > 0 && (uriPath === dlDir || uriPath.startsWith(`${dlDir}/`))) {
      return uriPath;
    }
    // 2) 段拼接兜底：URI 里 /Documents/<rest> → <docDir>/<rest>。
    //    保留这条路径是因为沙箱路径的头部形态（是否带映射前缀）属于系统实现
    //    细节，段拼接只依赖「目录名」这一稳定事实。
    const docRest: string = LocalFolderAccess.remainderAfterSegment(uriPath, 'Documents');
    if (docDir.length > 0 && docRest.length > 0) return `${docDir}/${docRest}`;
    const dlRest: string = LocalFolderAccess.remainderAfterSegment(uriPath, 'Download');
    if (dlDir.length > 0 && dlRest.length > 0) return `${dlDir}/${dlRest}`;
    return '';
  }

  /** 目录可访问性 + 是目录的联合校验（绑定前与引擎每轮扫描都用）。 */
  static isDirectoryAccessible(path: string): boolean {
    if (path.length === 0) return false;
    try {
      if (!fs.accessSync(path)) return false;
      return fs.statSync(path).isDirectory();
    } catch (e) {
      return false;
    }
  }

  /** 从 URI 提取路径部分（'file://docs/a/b' → '/a/b'）；解析失败返回空串。 */
  static uriPathOf(folderUri: string): string {
    if (folderUri.length === 0) return '';
    try {
      const parsed: fileUri.FileUri = new fileUri.FileUri(folderUri);
      const path: string = parsed.path;
      return path !== null && path !== undefined ? path : '';
    } catch (e) {
      AppLogger.warn(TAG, '解析目录 URI 失败', e as Object, LOG_DOMAIN_AYAKALEAF);
      return '';
    }
  }

  /** URI 路径属于「文档」还是「下载」→ 对应权限名；两者都不是返回 null。 */
  private static permissionForUri(folderUri: string): Permissions | null {
    const uriPath: string = LocalFolderAccess.uriPathOf(folderUri);
    if (uriPath.length === 0) return null;
    const lower: string = uriPath.toLowerCase();
    const docAt: number = lower.indexOf('/documents/');
    const dlAt: number = lower.indexOf('/download/');
    // 选更靠前的命中：'/Download/backup/Documents/x' 属于下载目录。
    if (docAt >= 0 && (dlAt < 0 || docAt < dlAt)) return 'ohos.permission.READ_WRITE_DOCUMENTS_DIRECTORY';
    if (dlAt >= 0) return 'ohos.permission.READ_WRITE_DOWNLOAD_DIRECTORY';
    return null;
  }

  /**
   * 取路径中 `/<segment>/` 之后的余部（'…/Documents/latex' → 'latex'）。
   * 目录本身（'…/Documents'）返回空串——绑定整个用户目录的场景由前缀命中
   * 覆盖，这里不鼓励也不支持。
   */
  private static remainderAfterSegment(path: string, segment: string): string {
    const probe: string = `/${segment.toLowerCase()}/`;
    const lower: string = path.toLowerCase();
    const at: number = lower.indexOf(probe);
    if (at < 0) return '';
    const rest: string = path.substring(at + probe.length);
    return rest.length > 0 ? rest : '';
  }
}

// ---- 绑定管理 ----

/** 绑定操作结果。reason 可直接展示（绝不含路径细节以外的系统信息）。 */
export interface BindOutcome {
  ok: boolean;
  reason: string;
  record: FolderSyncBindingRecord | null;
}

/**
 * 绑定管理器：bind / unbind / 状态迁移 / 列表。
 *
 * 持久化走 AyakaleafSettingsStore（settings.json `sync.bindings[]`）：绑定是
 * 用户可见配置而非高频缓存，与部署设置同文件、同原子写语义；索引则独立成
 * 文件（见 SyncIndexStore 头注释）。
 */
export class FolderBindingManager {
  private readonly context_: common.Context;
  private readonly settings_: AyakaleafSettingsStore;
  private readonly index_: SyncIndexStore;

  constructor(context: common.Context, settings: AyakaleafSettingsStore) {
    this.context_ = context;
    this.settings_ = settings;
    this.index_ = new SyncIndexStore(context);
  }

  /** 全部绑定（快照副本；改动需经 bind/unbind/setState 落盘）。 */
  list(): FolderSyncBindingRecord[] {
    return this.settings_.load().sync.bindings.slice();
  }

  /** 按项目找绑定；未绑定返回 null。 */
  find(projectId: string): FolderSyncBindingRecord | null {
    for (const record of this.settings_.load().sync.bindings) {
      if (record.projectId === projectId) return record;
    }
    return null;
  }

  /**
   * 新建绑定：选目录 → 授权 → 解析沙箱路径 → 校验 → 持久化。
   *
   * 每一步失败都返回可展示的 reason，**不落半条绑定**：半条绑定（有记录但
   * 目录不可用）会让引擎每轮报错、UI 显示一条永远修不好的绑定。
   */
  async bind(projectId: string, projectName: string): Promise<BindOutcome> {
    if (projectId.length === 0) {
      return FolderBindingManager.fail('项目标识为空，无法绑定');
    }
    if (this.find(projectId) !== null) {
      return FolderBindingManager.fail('该项目已有绑定，请先解绑再重新绑定');
    }
    const folderUri: string = await LocalFolderAccess.pickFolderUri(this.context_);
    if (folderUri.length === 0) {
      return FolderBindingManager.fail('已取消选择');
    }
    const granted: boolean = await LocalFolderAccess.ensureDirectoryPermission(this.context_, folderUri);
    if (!granted) {
      return FolderBindingManager.fail('未授予目录访问权限。请在系统弹窗中允许访问对应目录，'
        + '或到系统设置 → 隐私与安全 → 权限管理中开启');
    }
    const localRootPath: string = LocalFolderAccess.resolveSandboxPath(folderUri);
    if (localRootPath.length === 0) {
      return FolderBindingManager.fail('仅支持「文档」或「下载」目录下的文件夹，'
        + '请把项目文件夹移动到这两个目录后重试');
    }
    if (!LocalFolderAccess.isDirectoryAccessible(localRootPath)) {
      return FolderBindingManager.fail('无法访问所选文件夹（目录不存在或权限未生效），请重新选择');
    }
    const displayName: string = FolderBindingManager.displayNameOf(localRootPath);
    const record: FolderSyncBindingRecord = {
      bindingId: `sync-${projectId}`,
      projectId: projectId,
      projectName: projectName.length > 0 ? projectName : projectId,
      folderUri: folderUri,
      localRootPath: localRootPath,
      displayName: displayName,
      state: FolderSyncBindingState.ACTIVE,
      lastLocalSyncTs: 0,
      lastRemoteSyncTs: 0,
      conflictCount: 0,
      excludedPatterns: DEFAULT_SYNC_EXCLUSIONS.slice(),
      errorMessage: ''
    };
    this.settings_.update((data): void => {
      data.sync.bindings.push(record);
    });
    // 换目录 = 换世界：清掉旧索引，首次同步走全量比对。
    this.index_.clear(projectId);
    AppLogger.info(TAG, `已绑定 ${displayName} ↔ 项目 ${projectName}（${projectId}）`,
      LOG_DOMAIN_AYAKALEAF);
    return { ok: true, reason: '', record: record };
  }

  /** 解绑：删记录 + 清索引。本地文件与远端项目都不动。 */
  unbind(projectId: string): boolean {
    let removed: boolean = false;
    this.settings_.update((data): void => {
      const kept: FolderSyncBindingRecord[] = [];
      for (const record of data.sync.bindings) {
        if (record.projectId === projectId) {
          removed = true;
        } else {
          kept.push(record);
        }
      }
      data.sync.bindings = kept;
    });
    if (removed) {
      this.index_.clear(projectId);
    }
    return removed;
  }

  /** 状态迁移（含可展示的错误原因；转回 ACTIVE/PAUSED 时清空 error 文案）。 */
  setState(projectId: string, state: FolderSyncBindingState, errorMessage: string = ''): void {
    this.settings_.update((data): void => {
      for (const record of data.sync.bindings) {
        if (record.projectId !== projectId) continue;
        record.state = state;
        record.errorMessage = state === FolderSyncBindingState.ERROR ? errorMessage : '';
      }
    });
  }

  private static displayNameOf(localRootPath: string): string {
    const trimmed: string = localRootPath.length > 1 && localRootPath.endsWith('/')
      ? localRootPath.substring(0, localRootPath.length - 1) : localRootPath;
    const slash: number = trimmed.lastIndexOf('/');
    return slash >= 0 && slash < trimmed.length - 1 ? trimmed.substring(slash + 1) : trimmed;
  }

  private static fail(reason: string): BindOutcome {
    return { ok: false, reason: reason, record: null };
  }
}
