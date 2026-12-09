/**
 * TemplateLibrary.ets — 内置中文模板库服务（US-E / FR-046 / T087）。
 *
 * 两个职责：
 *   1. **启动清单校验**：读 rawfile `ayakaleaf/templates/templates-manifest.json`
 *      （T086 落盘）并逐 zip 校验 SHA256。校验失败 → 对应模板入口置灰并提示
 *      重装应用（spec US-E AC3：HAP 内模板资源必须与随包清单一致）。
 *   2. **一键新建编排**：把模板 zip 内 `content/` 树重打包为上传 zip（剥离
 *      `content/` 前缀，`template.json`/`preview.png` 等元数据不进项目），
 *      经账号服务走 Overleaf 项目上传链路（登录 → 会话 CSRF → 上传）建出新项目。
 *
 * 上传 zip 为什么必须重打包：服务端把上传的 zip **解压成整个项目目录树**。
 * 原样上传会让项目里多出 `template.json`/`preview.png`/`content/` 三层垃圾，
 * 根文档识别也会失败——用户拿到的会是一个「打不开的模板」。
 *
 * 逐 zip SHA256 校验的意义与引导件相同：rawfile 跨的是构建产物 → 安装包 →
 * 文件系统三层转换，任何一层出问题都会让模板「看起来在、实际是半截」。
 * 清单是唯一的完整性事实来源（T086 已双端核对落档）。
 *
 * 与 PCL TemplateLibraryService 的链路对齐（镜像内 2026-11 实证）：
 *   登录（overleaf.sid）→ GET /user/settings 取 ol-csrfToken →
 *   POST /project/new/upload（multipart：name 表单字段携带「项目名.zip」，
 *   qqfile 文件字段；X-CSRF-TOKEN 头过 csurf）→ { success, project_id }。
 */
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { zlib } from '@kit.BasicServicesKit';
import { AppLogger, LOG_DOMAIN_AYAKALEAF, utf8ToString } from 'commons';
import { ShareChannel } from '../engine/ShareChannel';
import { OverleafAccountService, OverleafAccountError } from '../account/OverleafAccountService';

const TAG: string = 'TemplateLibrary';

/** 模板清单与 zip 在 rawfile 内的目录前缀。 */
const RAWFILE_TEMPLATES_DIR: string = 'ayakaleaf/templates';

/** 清单文件名（rawfile 内，T086 契约）。 */
const MANIFEST_NAME: string = 'templates-manifest.json';

/** 清单 schema 版本。结构变更时递增并同步迁移逻辑。 */
const MANIFEST_SCHEMA_VERSION: number = 1;

/** 单个模板的校验结果状态。UI 按它决定「可新建」还是「置灰 + 提示」。 */
export enum TemplateVerifyState {
  /** 尚未校验（清单加载前）。 */
  PENDING = 0,
  /** 清单与 zip 均完整。 */
  VERIFIED = 1,
  /** 校验失败：置灰入口，提示重装应用。 */
  FAILED = 2,
}

/** 模板元数据（清单条目的校验后形态；对应 plan R9 TemplateInfo / D30 TemplateBundle）。 */
export interface TemplateBundle {
  /** 模板标识（与资源 zip 文件名一致，如 `thesis`）。 */
  id: string;
  /** 展示名称（如「本科毕设」）。 */
  name: string;
  /** 场景与用法说明。 */
  description: string;
  /** 场景分类（thesis / journal / exam / contest）。 */
  category: string;
  /** 模板内容版本（SemVer）。 */
  version: string;
  /** 推荐编译引擎（如 `xelatex`）。 */
  engine: string;
  /** 入口文件（项目内相对路径，如 `main.tex`）。 */
  entry: string;
  /** zip 在 rawfile 内的相对路径（不含目录前缀的文件名）。 */
  zipPath: string;
  /** zip 字节数（辅助校验）。 */
  sizeBytes: number;
  /** zip 的 SHA256（小写十六进制，清单锁定）。 */
  sha256: string;
}

/** 单个模板的校验状态 + 可展示备注。 */
export interface TemplateBundleState {
  state: TemplateVerifyState;
  note: string;
}

/** 一键新建结果。失败时 error 可直接展示给用户。 */
export class TemplateCreateResult {
  readonly ok: boolean;
  /** 新项目标识（仅成功时有值；拼 `/project/<id>` 即工作台路径）。 */
  readonly projectId: string;
  /** 失败原因（仅失败时有值）。 */
  readonly error: string;

  constructor(ok: boolean, projectId: string, error: string) {
    this.ok = ok;
    this.projectId = projectId;
    this.error = error;
  }

  static created(projectId: string): TemplateCreateResult {
    return new TemplateCreateResult(true, projectId, '');
  }

  static failed(error: string): TemplateCreateResult {
    return new TemplateCreateResult(false, '', error);
  }
}

/** 清单 JSON 的原始形状（外部数据：解析后必须逐字段校验，不能直接当 TemplateBundle 用）。 */
interface RawTemplateManifest {
  schemaVersion?: number;
  templates?: RawTemplateEntry[];
}

interface RawTemplateEntry {
  id?: string;
  title?: string;
  description?: string;
  category?: string;
  version?: string;
  engine?: string;
  entry?: string;
  zipPath?: string;
  sizeBytes?: number;
  sha256?: string;
}

export class TemplateLibrary {
  private readonly context_: common.Context;
  private readonly account_: OverleafAccountService;
  /** 清单校验后的模板表（loadAndVerify 成功前为空）。 */
  private bundles_: TemplateBundle[] = [];
  private states_: Map<string, TemplateBundleState> = new Map<string, TemplateBundleState>();

  /**
   * @param context 应用上下文（rawfile 与 cacheDir 都从它取）。
   * @param account 服务端账号服务（一键新建复用与工作台同一账号体系）。
   */
  constructor(context: common.Context, account: OverleafAccountService) {
    this.context_ = context;
    this.account_ = account;
  }

  /** 全部内置模板（清单顺序；未加载时为空数组）。 */
  bundles(): TemplateBundle[] {
    return this.bundles_;
  }

  /** 单个模板的校验状态；未知 id 返回 PENDING（UI 按未校验处理）。 */
  stateOf(bundleId: string): TemplateBundleState {
    const state: TemplateBundleState | undefined = this.states_.get(bundleId);
    return state !== undefined ? state
      : { state: TemplateVerifyState.PENDING, note: '' };
  }

  /**
   * 读清单 + 逐 zip SHA256 校验。任何一步失败都**不抛异常**——清单级失败记入
   * 日志并由返回的空列表表达，模板级失败落在对应 stateOf().note，页面据此置灰。
   * （校验是「可浏览性」的门禁，不是「页面可用性」的门禁：资源坏了页面还得能开。）
   */
  async loadAndVerify(): Promise<void> {
    const bundles: TemplateBundle[] = [];
    try {
      const bytes: Uint8Array = this.context_.resourceManager.getRawFileContentSync(
        `${RAWFILE_TEMPLATES_DIR}/${MANIFEST_NAME}`);
      const parsed: TemplateBundle[] = TemplateLibrary.parseManifest(utf8ToString(bytes));
      for (const bundle of parsed) bundles.push(bundle);
    } catch (e) {
      AppLogger.error(TAG, '模板清单加载失败', e as Object, LOG_DOMAIN_AYAKALEAF);
      this.bundles_ = [];
      this.states_ = new Map<string, TemplateBundleState>();
      return;
    }

    const states: Map<string, TemplateBundleState> = new Map<string, TemplateBundleState>();
    for (const bundle of bundles) {
      try {
        const zipBytes: Uint8Array = this.context_.resourceManager.getRawFileContentSync(
          `${RAWFILE_TEMPLATES_DIR}/${bundle.zipPath}`);
        const actual: string = ShareChannel.sha256Bytes(zipBytes);
        if (actual === bundle.sha256) {
          states.set(bundle.id, { state: TemplateVerifyState.VERIFIED, note: '' });
          AppLogger.info(TAG, `模板校验通过：${bundle.id}（${bundle.zipPath}，${bundle.sizeBytes} 字节）`,
            LOG_DOMAIN_AYAKALEAF);
        } else {
          states.set(bundle.id, {
            state: TemplateVerifyState.FAILED,
            note: '模板资源校验失败（SHA256 与清单不一致），请重装应用',
          });
          AppLogger.warn(TAG, `模板校验失败：${bundle.id}，期望 ${bundle.sha256}，实际 ${actual}`,
            null, LOG_DOMAIN_AYAKALEAF);
        }
      } catch (e) {
        states.set(bundle.id, {
          state: TemplateVerifyState.FAILED,
          note: '模板资源缺失或不可读，请重装应用',
        });
        AppLogger.warn(TAG, `模板资源读取失败：${bundle.id}`, e as Object, LOG_DOMAIN_AYAKALEAF);
      }
    }
    this.bundles_ = bundles;
    this.states_ = states;
  }

  /**
   * 一键新建：模板 `content/` 树经服务端项目创建入口写入新项目（FR-046）。
   *
   * 全链路（重打包 → 登录 → CSRF → 上传）任一环节失败均不抛异常，以结果对象
   * 返回；只创建新项目，绝不覆盖既有项目。
   *
   * @param bundleId 模板标识。
   * @param localUserName 本地用户名（账号服务据此取/建服务端账号）。
   * @param projectName 项目显示名；空串时取模板展示名。服务端重名时自动加序号。
   */
  async createProject(bundleId: string, localUserName: string, projectName: string): Promise<TemplateCreateResult> {
    const bundle: TemplateBundle | undefined = TemplateLibrary.findBundleIn(this.bundles_, bundleId);
    if (bundle === undefined) {
      return TemplateCreateResult.failed('未找到该模板，请返回重新进入本页');
    }
    const state: TemplateBundleState = this.stateOf(bundleId);
    if (state.state !== TemplateVerifyState.VERIFIED) {
      return TemplateCreateResult.failed(state.note.length > 0 ? state.note : '模板资源未通过校验，无法创建项目');
    }
    const displayName: string = projectName.trim().length > 0 ? projectName.trim() : bundle.name;

    // workDir 按 bundle.id 隔离（id 经清单校验只含字母数字_-，无路径穿越风险）。
    const workDir: string = `${this.context_.cacheDir}/ayakaleaf-template/${bundle.id}`;
    try {
      // 1) 重打包上传 zip：content/ 前缀剥离、main.tex 落 zip 根、元数据不进项目。
      const uploadZipPath: string = await this.buildUploadZip_(bundle, workDir);
      // 2) 账号与登录（与工作台同一账号体系：本机凭据直接登录，失效则自动重开）。
      const sid: string = await this.account_.ensureSession(localUserName);
      // 3) 会话 CSRF（csurf 令牌与会话绑定，匿名页令牌提交会被 403）。
      const csrf: string = await this.account_.sessionCsrfToken(sid);
      // 4) 上传建项目，解析 { success, project_id }。
      const projectId: string = await this.account_.uploadProjectZip(sid, csrf, uploadZipPath, displayName);
      AppLogger.info(TAG, `模板 ${bundle.id} 创建项目成功：${displayName} → ${projectId}`,
        LOG_DOMAIN_AYAKALEAF);
      return TemplateCreateResult.created(projectId);
    } catch (e) {
      if (e instanceof OverleafAccountError) {
        // 账号服务的错误文案本就面向用户（不含凭据），直接透出。
        return TemplateCreateResult.failed(e.message);
      }
      const err = e as Error;
      AppLogger.warn(TAG, `模板 ${bundle.id} 创建项目失败`, e as Object, LOG_DOMAIN_AYAKALEAF);
      return TemplateCreateResult.failed(`创建项目失败：${err.message}`);
    } finally {
      this.removeTree_(workDir);
    }
  }

  // ---------------- 上传 zip 重打包 ----------------

  /**
   * 把模板包内 `content/` 树重打包为上传 zip。
   *
   * 流程：rawfile zip → 沙箱文件（zlib 只吃文件路径）→ 解压 → `content/` 拷入
   * staging（条目前缀剥离，zip 根即项目根）→ 压缩。每步都在 workDir 内完成，
   * 结束后由调用方整体清理。
   */
  private async buildUploadZip_(bundle: TemplateBundle, workDir: string): Promise<string> {
    // 半成品残留会污染本次解压结果（同名覆盖 + 旧文件混入），先整体清掉。
    this.removeTree_(workDir);
    const packageZipPath: string = `${workDir}/package.zip`;
    const extractDir: string = `${workDir}/extract`;
    const stagingDir: string = `${workDir}/project`;
    const uploadZipPath: string = `${workDir}/upload.zip`;

    fs.mkdirSync(workDir, true);
    fs.mkdirSync(extractDir, true);
    fs.mkdirSync(stagingDir, true);

    // rawfile → 沙箱文件。先拷到精确长度的 ArrayBuffer 再写，避免带 byteOffset
    // 的视图把多余字节一起落盘。
    const bytes: Uint8Array = this.context_.resourceManager.getRawFileContentSync(
      `${RAWFILE_TEMPLATES_DIR}/${bundle.zipPath}`);
    const raw: ArrayBuffer = new ArrayBuffer(bytes.byteLength);
    const view: Uint8Array = new Uint8Array(raw);
    view.set(bytes);
    const file: fs.File = fs.openSync(packageZipPath,
      fs.OpenMode.WRITE_ONLY | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(file.fd, raw);
    } finally {
      fs.closeSync(file);
    }

    await zlib.decompressFile(packageZipPath, extractDir);

    const contentDir: string = `${extractDir}/content`;
    if (!fs.accessSync(contentDir)) {
      throw new Error(`模板 ${bundle.name} 的内容包缺少 content/ 目录，请重装应用`);
    }
    const entryCount: number = TemplateLibrary.copyTree(contentDir, stagingDir);
    if (entryCount === 0) {
      throw new Error(`模板 ${bundle.name} 的内容包为空，无法创建项目`);
    }

    await zlib.compressFile(stagingDir, uploadZipPath,
      { level: zlib.CompressLevel.COMPRESS_LEVEL_DEFAULT_COMPRESSION });
    return uploadZipPath;
  }

  /** 递归拷贝目录树（保留相对结构）。返回拷贝的文件数（目录不计）。 */
  private static copyTree(src: string, dest: string): number {
    fs.mkdirSync(dest, true);
    const names: string[] = fs.listFileSync(src);
    let count: number = 0;
    for (const name of names) {
      const fromPath: string = `${src}/${name}`;
      const toPath: string = `${dest}/${name}`;
      if (fs.statSync(fromPath).isDirectory()) {
        count += TemplateLibrary.copyTree(fromPath, toPath);
      } else {
        fs.copyFileSync(fromPath, toPath);
        count += 1;
      }
    }
    return count;
  }

  /** 整体删除工作目录（rmdirSync 递归删）。失败静默：残留会被下次构建前清理。 */
  private removeTree_(path: string): void {
    try {
      if (!fs.accessSync(path)) return;
      fs.rmdirSync(path);
    } catch (_) {
      // 清理失败不阻断创建流程。
    }
  }

  // ---------------- 清单解析（纯函数，供单测 / T069） ----------------

  /** 按标识查模板；不存在返回 undefined。 */
  static findBundleIn(bundles: TemplateBundle[], bundleId: string): TemplateBundle | undefined {
    for (const bundle of bundles) {
      if (bundle.id === bundleId) return bundle;
    }
    return undefined;
  }

  /**
   * 解析并校验清单文本。任何结构性问题（非法 JSON、schemaVersion 不符、字段
   * 缺失、id 重复、路径穿越）都抛异常——清单是随包分发的受控资源，坏清单
   * 意味着构建或打包出了问题，宁可全部置灰也不带病渲染。
   */
  static parseManifest(text: string): TemplateBundle[] {
    let parsed: RawTemplateManifest;
    try {
      parsed = JSON.parse(text) as RawTemplateManifest;
    } catch (e) {
      throw new Error('模板清单不是合法的 JSON');
    }
    const list: RawTemplateEntry[] | undefined = parsed.templates;
    if (parsed.schemaVersion !== MANIFEST_SCHEMA_VERSION || list === undefined || !Array.isArray(list)) {
      throw new Error(`模板清单结构不符合预期（需要 schemaVersion=${MANIFEST_SCHEMA_VERSION} 与 templates 数组）`);
    }
    const bundles: TemplateBundle[] = [];
    const seen: Set<string> = new Set<string>();
    for (const rawEntry of list) {
      const bundle: TemplateBundle = TemplateLibrary.parseEntry(rawEntry);
      if (seen.has(bundle.id)) {
        throw new Error(`模板清单存在重复的模板标识：${bundle.id}`);
      }
      seen.add(bundle.id);
      bundles.push(bundle);
    }
    if (bundles.length === 0) {
      throw new Error('模板清单为空');
    }
    return bundles;
  }

  /** 单条清单条目的校验与归一化。id 只允许字母数字_-（它参与沙箱路径拼接）。 */
  private static parseEntry(rawEntry: RawTemplateEntry): TemplateBundle {
    const id: string = rawEntry.id !== undefined ? rawEntry.id : '';
    if (!/^[A-Za-z0-9_-]+$/.test(id)) {
      throw new Error('模板清单存在 id 缺失或含非法字符的条目');
    }
    const name: string = rawEntry.title !== undefined ? rawEntry.title : '';
    if (name.length === 0) {
      throw new Error(`模板 ${id} 缺少展示名称`);
    }
    const zipPath: string = rawEntry.zipPath !== undefined ? rawEntry.zipPath : '';
    if (zipPath.length === 0 || zipPath.indexOf('/') >= 0 || zipPath.indexOf('\\') >= 0
      || zipPath.indexOf('..') >= 0) {
      throw new Error(`模板 ${id} 的 zipPath 必须是不含路径分隔符的文件名`);
    }
    const sha256: string = rawEntry.sha256 !== undefined ? rawEntry.sha256.toLowerCase() : '';
    if (!/^[0-9a-f]{64}$/.test(sha256)) {
      throw new Error(`模板 ${id} 的 sha256 不是 64 位十六进制摘要`);
    }
    const sizeBytes: number = rawEntry.sizeBytes !== undefined && typeof rawEntry.sizeBytes === 'number'
      ? rawEntry.sizeBytes : -1;
    if (sizeBytes <= 0) {
      throw new Error(`模板 ${id} 的 sizeBytes 必须为正数`);
    }
    const description: string = rawEntry.description !== undefined ? rawEntry.description : '';
    if (description.length === 0) {
      throw new Error(`模板 ${id} 缺少描述`);
    }
    const category: string = rawEntry.category !== undefined ? rawEntry.category : '';
    if (category.length === 0) {
      throw new Error(`模板 ${id} 缺少分类`);
    }
    const engine: string = rawEntry.engine !== undefined ? rawEntry.engine : '';
    if (engine.length === 0) {
      throw new Error(`模板 ${id} 缺少编译引擎`);
    }
    const version: string = rawEntry.version !== undefined ? rawEntry.version : '';
    const entry: string = rawEntry.entry !== undefined ? rawEntry.entry : '';
    return {
      id: id,
      name: name,
      description: description,
      category: category,
      version: version,
      engine: engine,
      entry: entry,
      zipPath: zipPath,
      sizeBytes: sizeBytes,
      sha256: sha256,
    };
  }
}
