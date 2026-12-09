/**
 * OverleafAccountService.ets — Ayakaleaf 服务端账号自动开户与登录（US6 / T041、T042）。
 *
 * 要解决的问题：工作台直接嵌 Overleaf，如果让用户自己注册/登录，那「一体化」就断了。
 * 所以每个 AMCL 本地用户对应一个**自动创建**的服务端账号：
 *   - 邮箱：`{用户名}.{目录标识8位hex}@ayaka.local`（带目录标识是为了同一台 VM 上
 *     多份启动器目录不撞号——服务端是全局单实例的）；
 *   - 密码：24 位随机串，用户永远看不到，只进 Asset Store；
 *   - 首个本地用户由 Agent 侧 mongosh 提权为管理员（见 vm/agent.js 的 /admin/grant）。
 *
 * 为什么全部走 HTTP 表单而不是调 Overleaf 内部 API：这条链路（`/login` 取
 * `ol-csrfToken` → `/register` → `/login` 取 `overleaf.sid`）是参考项目在生产里
 * 跑通过的路径。改动它等于把「账号能不能开出来」变成未知数，收益为零。
 *
 * 三条不能省的判据（都来自踩过的坑）：
 *   1. **注册返回 200 才算成功**——Overleaf 对「邮箱已存在」不返回 5xx，而是带着
 *      「已被使用」文案回 400/422；把它当成功会给用户一个登录不了的账号。
 *   2. **登录成功只认本次响应下发的 `overleaf.sid`**——服务端可能复用会话，
 *      只看 HTTP 200 会把上一次的陈旧 Cookie 当成新登录。
 *   3. **改密/删号要用登录态 CSRF**——登录会重建会话，匿名页拿到的令牌提交会被 403。
 *
 * 错误文案可以直接展示给用户；**任何日志与异常都不含密码明文或密文**。
 */
import { common } from '@kit.AbilityKit';
import { http } from '@kit.NetworkKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import {
  AppLogger, LOG_DOMAIN_AYAKALEAF, AYAKALEAF_SESSION_COOKIE,
  encodeStandardBase64, stringToUtf8
} from 'commons';
import { SecretBox, overleafCredentialAlias } from '../crypto/SecretBox';
import { LocalUserRules } from '../localuser/LocalUser';

const TAG: string = 'AyakaleafAccount';

/** 单个 HTTP 请求超时。开户/登录都在本地 VM 上，15s 已经非常宽裕。 */
const REQUEST_TIMEOUT_MS: number = 15000;
/** 项目上传超时（US-E 模板一键新建）：服务端解压导入可能耗时数秒，对齐 PCL 上传超时默认值（120s）。 */
const UPLOAD_TIMEOUT_MS: number = 120000;
/** 随机密码长度（与参考实现一致）。 */
const PASSWORD_LENGTH: number = 24;
/** 密码字符集：剔除 0/O/1/l/I 等易混淆字符——用户可能在终端里手抄它。 */
const PASSWORD_CHARS: string = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghjkmnpqrstuvwxyz23456789';

/** 失败分类。UI 按 kind 决定「改输入」还是「查环境」。 */
export enum OverleafAccountErrorKind {
  /** 连不上站点：服务没启动、端口不通、DNS 失败。 */
  SERVICE_UNAVAILABLE = 'service_unavailable',
  /** 站点有响应但没就绪：取不到 CSRF、5xx、响应不是预期结构。 */
  SERVICE_NOT_READY = 'service_not_ready',
  /** 服务端已存在同名邮箱，但本机没有对应凭据（无法登录进去）。 */
  ACCOUNT_CONFLICT = 'account_conflict',
  /** 注册被拒（非「已存在」原因）。 */
  REGISTRATION_REJECTED = 'registration_rejected',
  /** 本机凭据存在但登录失败（密码不符或账号已被删）。 */
  CREDENTIAL_INVALID = 'credential_invalid',
  /** 凭据读写失败（Asset Store 不可用、数据损坏）。 */
  CREDENTIAL_STORAGE_FAILED = 'credential_storage_failed',
  /** 改密被拒（旧密码不符 / 密码策略 / 限流）。 */
  PASSWORD_RESET_REJECTED = 'password_reset_rejected',
  /** 删号被拒（没有管理员凭据 / 管理端点拒绝）。 */
  ACCOUNT_DELETE_REJECTED = 'account_delete_rejected',
  /** 会话失效（30x / 401 / 403 / zip 下载拿到非 zip）：调用方应重登一次再试。 */
  SESSION_EXPIRED = 'session_expired',
  /** 上传被拒：项目里已存在同名文件（422 duplicate）。 */
  UPLOAD_DUPLICATE = 'upload_duplicate',
}

export class OverleafAccountError extends Error {
  readonly kind: OverleafAccountErrorKind;
  /** 涉及的账号邮箱（能取到时填充），便于用户对着日志核对。 */
  readonly email: string;

  constructor(kind: OverleafAccountErrorKind, message: string, email: string = '') {
    super(message);
    this.name = 'OverleafAccountError';
    this.kind = kind;
    this.email = email;
  }
}

/** 一组服务端凭据。**只在内存与 Asset Store 之间流转**，不进 settings.json、不进日志。 */
export interface OverleafCredential {
  email: string;
  password: string;
}

/** 一次 HTTP 调用的归一化结果。带 cookie 是因为登录判据依赖它。 */
interface HttpResponseLite {
  code: number;
  body: string;
  /** 服务端本次下发的原始 Set-Cookie 文本（可能为空串）。 */
  cookies: string;
}

/**
 * Asset Store 里实际存放的形状。
 *
 * 字段声明为可选是因为它是**外部数据**（可能被旧版本写过、也可能损坏），
 * 解析后必须逐字段校验，不能直接断言成 OverleafCredential。
 */
interface StoredCredential {
  email?: string;
  password?: string;
}

/** `/admin/users/search` 的请求体。单独声明是因为 ArkTS 不接受无类型对象字面量。 */
interface AdminSearchRequest {
  search: string;
}

export class OverleafAccountService {
  private readonly context_: common.Context;
  private readonly baseUrl_: () => string;
  /** 目录标识（8 位 hex）。懒计算：需要读文件系统，构造期不该做 IO。 */
  private directoryId_: string = '';

  /**
   * @param baseUrl 站点根地址提供者（如 `http://192.168.1.5:8080`）。用提供者而不是
   *   字符串，是因为 VM 的 NAT 地址会变，账号流程必须每次拿当前地址。
   */
  constructor(context: common.Context, baseUrl: () => string) {
    this.context_ = context;
    this.baseUrl_ = baseUrl;
  }

  // ---------------- 对外：开户 / 登录 ----------------

  /**
   * 取得（必要时创建）某本地用户的服务端账号，并登录一次。
   *
   * 幂等：本机已有凭据就直接登录；登录失败说明服务端账号被删了或密码被改过，
   * 这时**重新开户**（服务端不存在时注册会成功）——而不是把用户卡在死循环里。
   *
   * @returns 本次登录的 `overleaf.sid`（工作台注入用）。
   */
  async ensureSession(localUserName: string): Promise<string> {
    const name: string = localUserName.trim();
    if (name.length === 0) throw new OverleafAccountError(OverleafAccountErrorKind.CREDENTIAL_INVALID, '未指定本地用户');

    const stored: OverleafCredential | null = await this.readCredential(name);
    if (stored === null) {
      const created: OverleafCredential = await this.createCredential(name);
      await this.register(created);
      await this.storeCredential(name, created);
      AppLogger.info(TAG, `已为本地用户 ${name} 开设服务端账号 ${created.email}`, LOG_DOMAIN_AYAKALEAF);
      return await this.login(created);
    }

    try {
      return await this.login(stored);
    } catch (e) {
      const err = e as OverleafAccountError;
      if (err.kind !== OverleafAccountErrorKind.CREDENTIAL_INVALID) throw err;
      // 凭据对不上：可能是服务端账号被删/密码被改。按同一规则重开一次。
      AppLogger.warn(TAG, `本地凭据登录失败，尝试重新开户：${stored.email}`, LOG_DOMAIN_AYAKALEAF);
      const fresh: OverleafCredential = await this.createCredential(name);
      await this.register(fresh);
      await this.storeCredential(name, fresh);
      return await this.login(fresh);
    }
  }

  /** 仅登录并返回 sid（不改凭据）。工作台会话过期后的自动重登用它。 */
  async relogin(localUserName: string): Promise<string> {
    const credential: OverleafCredential | null = await this.readCredential(localUserName.trim());
    if (credential === null) {
      throw new OverleafAccountError(OverleafAccountErrorKind.CREDENTIAL_INVALID,
        '本机没有该用户的服务端凭据，请重新登录本地账号');
    }
    return await this.login(credential);
  }

  /**
   * 重置服务端密码：旧凭据登录 → 登录态 CSRF → `/user/password/update` → 原子写回 Asset。
   *
   * 为什么必须重新登录一次：改密接口要求登录态，且登录会重建会话——用匿名页
   * 拿到的 CSRF 提交必然 403。这一步不能省。
   */
  async resetPassword(localUserName: string): Promise<OverleafCredential> {
    const name: string = localUserName.trim();
    const credential: OverleafCredential | null = await this.readCredential(name);
    if (credential === null) {
      throw new OverleafAccountError(OverleafAccountErrorKind.CREDENTIAL_STORAGE_FAILED,
        '本机没有该用户的服务端凭据，无法重置密码', '');
    }
    await this.login(credential);
    const csrf: string = await this.fetchSessionCsrf();
    const newPassword: string = OverleafAccountService.generatePassword();

    const body: string = OverleafAccountService.formEncode([
      ['_csrf', csrf],
      ['currentPassword', credential.password],
      ['newPassword1', newPassword],
      ['newPassword2', newPassword],
    ]);
    const response: HttpResponseLite = await this.postForm('/user/password/update', body, '');
    if (response.code === 200) {
      const updated: OverleafCredential = { email: credential.email, password: newPassword };
      await this.storeCredential(name, updated);
      AppLogger.info(TAG, `已重置服务端账号密码：${credential.email}`, LOG_DOMAIN_AYAKALEAF);
      return updated;
    }
    if (response.code === 400) {
      throw new OverleafAccountError(OverleafAccountErrorKind.PASSWORD_RESET_REJECTED,
        OverleafAccountService.truncateDetail(response.body), credential.email);
    }
    if (response.code === 429) {
      throw new OverleafAccountError(OverleafAccountErrorKind.PASSWORD_RESET_REJECTED,
        '尝试过于频繁，请稍后再试', credential.email);
    }
    throw new OverleafAccountError(OverleafAccountErrorKind.SERVICE_NOT_READY,
      `服务端返回 HTTP ${response.code}，无法重置密码`, credential.email);
  }

  /**
   * 删除某本地用户的服务端账号（管理员身份执行）并清理本机凭据。
   *
   * 目标账号在服务端不存在时**只清理本机凭据**，不报错：删号的目标是「清理干净」，
   * 而不是「必须删到一次」。
   */
  async deleteServerAccount(adminLocalUserName: string, targetLocalUserName: string): Promise<void> {
    const adminName: string = adminLocalUserName.trim();
    const targetName: string = targetLocalUserName.trim();
    const admin: OverleafCredential | null = await this.readCredential(adminName);
    if (admin === null) {
      throw new OverleafAccountError(OverleafAccountErrorKind.ACCOUNT_DELETE_REJECTED,
        `本机没有管理员（${adminName}）的服务端凭据，请先用该账号打开一次工作台`);
    }
    const target: OverleafCredential | null = await this.readCredential(targetName);
    const targetEmail: string = target !== null ? target.email : await this.buildAccountEmail(targetName);

    await this.login(admin);
    const csrf: string = await this.fetchSessionCsrf();
    const userId: string = await this.adminFindUserId(csrf, targetEmail);
    if (userId.length > 0) {
      await this.adminDeleteUser(csrf, userId);
    } else {
      AppLogger.info(TAG, `服务端不存在账号 ${targetEmail}，仅清理本机凭据`, LOG_DOMAIN_AYAKALEAF);
    }
    await SecretBox.remove(overleafCredentialAlias(targetName));
  }

  /** 该本地用户是否已有服务端凭据（登录页判断「要不要自动开户」）。 */
  async hasCredential(localUserName: string): Promise<boolean> {
    return await SecretBox.has(overleafCredentialAlias(localUserName.trim()));
  }

  // ---------------- 项目创建（US-E 模板一键新建 / T087） ----------------

  /**
   * 取会话 CSRF 令牌（带指定 sid）：`GET /user/settings` 解析 `ol-csrfToken`。
   *
   * 与匿名页令牌的区别：csurf 令牌与会话绑定，登录后的写操作（项目上传）必须用
   * 会话 Cookie 换取的这一枚——匿名页拿到的令牌提交会被 403。模板一键新建链路
   * （登录 → 本方法 → 上传）与 PCL TemplateLibraryService 对齐。
   */
  async sessionCsrfToken(sid: string): Promise<string> {
    const response: HttpResponseLite = await this.get('/user/settings', sid);
    if (response.code !== 200) {
      throw new OverleafAccountError(OverleafAccountErrorKind.SERVICE_NOT_READY,
        `无法读取账号设置页（HTTP ${response.code}），无法完成该操作`);
    }
    const token: string = OverleafAccountService.extractCsrf(response.body);
    if (token.length === 0) {
      throw new OverleafAccountError(OverleafAccountErrorKind.SERVICE_NOT_READY,
        '账号设置页结构不符合预期（未找到 CSRF 令牌），服务可能尚未就绪');
    }
    return token;
  }

  /**
   * `POST /project/new/upload`：multipart 上传 zip 在服务端建出新项目。
   *
   * 链路与 PCL 对齐（镜像内 2026-11 实证）：表单字段 `name` 携带「项目名.zip」，
   * 文件字段 `qqfile` 携带 zip（remoteFileName 固定 ASCII，规避 multipart 头编码
   * 问题）；`X-CSRF-TOKEN` 头过 csurf，会话经 `overleaf.sid` Cookie 鉴权；
   * 响应 `{ success, project_id }`。服务端按官方导入流程解压全目录、识别根文档
   * 并生成唯一项目名，与手动「上传项目」行为一致。
   *
   * @param sid 登录所得 `overleaf.sid`。
   * @param csrf 会话 CSRF 令牌（见 {@link sessionCsrfToken}）。
   * @param zipFilePath 上传 zip 的沙箱路径（内容树已在 zip 根，main.tex 落根）。
   * @param projectName 项目显示名（不含 .zip 后缀，展示名经 name 字段 UTF-8 传递）。
   * @returns 新项目标识 project_id（拼 `/project/<id>` 即工作台路径）。
   */
  async uploadProjectZip(sid: string, csrf: string, zipFilePath: string, projectName: string): Promise<string> {
    const base: string = this.baseUrl_();
    if (base.length === 0) {
      throw new OverleafAccountError(OverleafAccountErrorKind.SERVICE_UNAVAILABLE,
        '服务尚未就绪（未发现端点），请先启动 Ayakaleaf 服务');
    }
    const request: http.HttpRequest = http.createHttp();
    try {
      const options: http.HttpRequestOptions = {
        method: http.RequestMethod.POST,
        header: {
          'Accept': 'application/json',
          // multipart 边界由网络栈自动附加，这里只声明大类。
          'Content-Type': 'multipart/form-data',
          'Cookie': `${AYAKALEAF_SESSION_COOKIE}=${sid}`,
          'X-Csrf-Token': csrf,
        },
        // form 字段在前、文件字段在后，与 PCL 的表单顺序一致。
        multiFormDataList: [
          { name: 'name', contentType: 'text/plain', data: `${projectName}.zip` },
          { name: 'qqfile', contentType: 'application/zip', filePath: zipFilePath, remoteFileName: 'template.zip' },
        ],
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: REQUEST_TIMEOUT_MS,
        readTimeout: UPLOAD_TIMEOUT_MS,
        usingCache: false,
      };
      const response: http.HttpResponse = await request.request(`${base}/project/new/upload`, options);
      if (response.responseCode !== 200) {
        throw new OverleafAccountError(OverleafAccountErrorKind.SERVICE_NOT_READY,
          `服务端拒绝创建项目（HTTP ${response.responseCode}），请稍后重试`);
      }
      const body: string = typeof response.result === 'string' ? response.result : '';
      return OverleafAccountService.pickProjectId(body);
    } catch (e) {
      // 业务错误（非 200 / 解析失败）原样上抛；只把连接层异常翻成「连不上」。
      if (e instanceof OverleafAccountError) throw e;
      const err = e as Error;
      AppLogger.warn(TAG, '请求 /project/new/upload 失败', e as Object, LOG_DOMAIN_AYAKALEAF);
      throw new OverleafAccountError(OverleafAccountErrorKind.SERVICE_UNAVAILABLE,
        `无法连接服务（${err.message}），请确认服务正在运行`);
    } finally {
      request.destroy();
    }
  }

  // ---------------- 单个 HTTP 动作 ----------------

  /**
   * `GET /Project/:id/download/zip`：下载项目 zip 原始字节（US-F 拉取轮）。
   *
   * 该路由打包前先 flush 文档缓存（PCL 2026-11 实证），编辑中的未落盘内容也
   * 会包含——引擎无需手动 flush。与 PCL 的差异：本平台 HTTP 栈自动跟随重定向
   * 且无法关闭，会话失效时拿到的是登录页 HTML（200），因此用 **zip 魔数校验**
   * 代替 PCL 的 30x 判据：头四个字节不是 `PK\x03\x04` 一律按会话失效处理。
   *
   * @returns zip 原始字节（已通过魔数校验）。
   * @throws SESSION_EXPIRED 会话失效（调用方 invalidate 后重登一次）。
   */
  async downloadProjectZip(sid: string, projectId: string): Promise<Uint8Array> {
    const base: string = this.baseUrl_();
    if (base.length === 0) {
      throw new OverleafAccountError(OverleafAccountErrorKind.SERVICE_UNAVAILABLE,
        '服务尚未就绪（未发现端点），请先启动 Ayakaleaf 服务');
    }
    const request: http.HttpRequest = http.createHttp();
    try {
      const options: http.HttpRequestOptions = {
        method: http.RequestMethod.GET,
        header: {
          'Accept': 'application/zip',
          'Cookie': `${AYAKALEAF_SESSION_COOKIE}=${sid}`
        },
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: REQUEST_TIMEOUT_MS,
        readTimeout: UPLOAD_TIMEOUT_MS,
        usingCache: false,
      };
      const response: http.HttpResponse = await request.request(
        `${base}/Project/${projectId}/download/zip`, options);
      if (response.responseCode === 200) {
        const bytes: Uint8Array = response.result instanceof ArrayBuffer
          ? new Uint8Array(response.result) : new Uint8Array(0);
        if (bytes.length >= 4 && bytes[0] === 0x50 && bytes[1] === 0x4B
          && bytes[2] === 0x03 && bytes[3] === 0x04) {
          return bytes;
        }
        throw new OverleafAccountError(OverleafAccountErrorKind.SESSION_EXPIRED,
          '下载项目内容失败：响应不是有效的 zip（会话可能已失效）');
      }
      throw OverleafAccountService.toSyncHttpError(response.responseCode, '下载项目内容');
    } catch (e) {
      if (e instanceof OverleafAccountError) throw e;
      const err = e as Error;
      AppLogger.warn(TAG, '请求 /Project/download/zip 失败', e as Object, LOG_DOMAIN_AYAKALEAF);
      throw new OverleafAccountError(OverleafAccountErrorKind.SERVICE_UNAVAILABLE,
        `无法连接服务（${err.message}），请确认服务正在运行`);
    } finally {
      request.destroy();
    }
  }

  /**
   * `POST /Project/:id/upload?folder_id=`：把本地新文件上传为项目实体（US-F）。
   *
   * 契约与 PCL UploadCoreAsync 逐字段对齐（镜像内 2026-11 实证）：表单 `name`
   * 携带 UTF-8 真名（multipart 文件名仅作占位，规避 Content-Disposition 非
   * ASCII 编码问题），文件走 `qqfile`（remoteFileName 固定 ASCII `file<扩展名>`），
   * 子目录文件加 `relativePath`（服务端自动创建父目录），`folder_id` 指向项目根。
   * 422 duplicate 映射为 UPLOAD_DUPLICATE（调用方提示后跳过，30s 拉取轮兜底）。
   *
   * @param relPath 项目内相对路径（POSIX 分隔符，如 `chapters/intro.tex`）。
   * @param localFilePath 文件沙箱路径（multiFormDataList 直接从文件读，不进内存）。
   */
  async uploadProjectFile(sid: string, csrf: string, projectId: string, rootFolderId: string,
    relPath: string, localFilePath: string): Promise<void> {
    const base: string = this.baseUrl_();
    if (base.length === 0) {
      throw new OverleafAccountError(OverleafAccountErrorKind.SERVICE_UNAVAILABLE,
        '服务尚未就绪（未发现端点），请先启动 Ayakaleaf 服务');
    }
    const slash: number = relPath.lastIndexOf('/');
    const fileName: string = slash >= 0 ? relPath.substring(slash + 1) : relPath;
    const directory: string = slash >= 0 ? relPath.substring(0, slash) : '';
    const dot: number = fileName.lastIndexOf('.');
    const extension: string = dot > 0 ? fileName.substring(dot) : '';
    const form: Array<http.MultiFormData> = [
      { name: 'name', contentType: 'text/plain', data: fileName },
      {
        name: 'qqfile', contentType: 'application/octet-stream',
        filePath: localFilePath, remoteFileName: `file${extension}`
      },
    ];
    if (directory.length > 0) {
      form.push({ name: 'relativePath', contentType: 'text/plain', data: `${directory}/${fileName}` });
    }
    const request: http.HttpRequest = http.createHttp();
    try {
      const options: http.HttpRequestOptions = {
        method: http.RequestMethod.POST,
        header: {
          'Accept': 'application/json',
          // multipart 边界由网络栈自动附加，这里只声明大类。
          'Content-Type': 'multipart/form-data',
          'Cookie': `${AYAKALEAF_SESSION_COOKIE}=${sid}`,
          'X-Csrf-Token': csrf,
        },
        multiFormDataList: form,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: REQUEST_TIMEOUT_MS,
        readTimeout: UPLOAD_TIMEOUT_MS,
        usingCache: false,
      };
      const response: http.HttpResponse = await request.request(
        `${base}/Project/${projectId}/upload?folder_id=${rootFolderId}`, options);
      if (response.responseCode === 200) return;
      const body: string = typeof response.result === 'string' ? response.result : '';
      if (response.responseCode === 422 && body.toLowerCase().indexOf('duplicate') >= 0) {
        throw new OverleafAccountError(OverleafAccountErrorKind.UPLOAD_DUPLICATE,
          '项目里已存在同名文件，上传被拒绝（可能已被其他协作者创建）');
      }
      throw OverleafAccountService.toSyncHttpError(response.responseCode, '上传文件');
    } catch (e) {
      if (e instanceof OverleafAccountError) throw e;
      const err = e as Error;
      AppLogger.warn(TAG, '请求 /Project/upload 失败', e as Object, LOG_DOMAIN_AYAKALEAF);
      throw new OverleafAccountError(OverleafAccountErrorKind.SERVICE_UNAVAILABLE,
        `无法连接服务（${err.message}），请确认服务正在运行`);
    } finally {
      request.destroy();
    }
  }

  /**
   * 同步链路的 HTTP 状态归一：30x/401/403 → SESSION_EXPIRED（重登一次），
   * 429 → SERVICE_NOT_READY（调用方退避 3 分钟），其余 → SERVICE_NOT_READY。
   */
  private static toSyncHttpError(code: number, action: string): OverleafAccountError {
    if (code === 301 || code === 302 || code === 303 || code === 307 || code === 401 || code === 403) {
      return new OverleafAccountError(OverleafAccountErrorKind.SESSION_EXPIRED,
        `会话已失效（HTTP ${code}），请重新登录`);
    }
    if (code === 429) {
      return new OverleafAccountError(OverleafAccountErrorKind.SERVICE_NOT_READY,
        '服务端限流（HTTP 429），请稍后重试');
    }
    return new OverleafAccountError(OverleafAccountErrorKind.SERVICE_NOT_READY,
      `${action}失败：服务端返回 HTTP ${code}`);
  }

  /** `POST /register`。200 = 成功；「已存在」单独分类，不能混进成功。 */
  async register(credential: OverleafCredential): Promise<void> {
    const csrf: string = await this.fetchAnonymousCsrf();
    const body: string = OverleafAccountService.formEncode([
      ['_csrf', csrf],
      ['email', credential.email],
      ['password', credential.password],
    ]);
    const response: HttpResponseLite = await this.postForm('/register', body, '');
    if (response.code === 200) return;
    if (response.code === 400 || response.code === 409 || response.code === 422) {
      if (OverleafAccountService.containsAlreadyRegistered(response.body)) {
        throw new OverleafAccountError(OverleafAccountErrorKind.ACCOUNT_CONFLICT,
          `服务端已存在邮箱 ${credential.email}，但本机没有它的密码，无法直接使用`, credential.email);
      }
      throw new OverleafAccountError(OverleafAccountErrorKind.REGISTRATION_REJECTED,
        `注册被服务端拒绝：${OverleafAccountService.truncateDetail(response.body)}`, credential.email);
    }
    throw new OverleafAccountError(OverleafAccountErrorKind.SERVICE_NOT_READY,
      `服务端返回 HTTP ${response.code}，注册未完成`, credential.email);
  }

  /**
   * `POST /login`，返回本次下发的 `overleaf.sid`。
   *
   * 判据：本次响应必须带 `overleaf.sid=`。只看 200 会把上一次的会话当成新登录，
   * 表现为「登录成功但一打开就掉线」。
   */
  async login(credential: OverleafCredential): Promise<string> {
    const csrf: string = await this.fetchAnonymousCsrf();
    const body: string = OverleafAccountService.formEncode([
      ['_csrf', csrf],
      ['email', credential.email],
      ['password', credential.password],
    ]);
    const response: HttpResponseLite = await this.postForm('/login', body, '');
    const sid: string = OverleafAccountService.extractSessionCookie(response.cookies);
    if (response.code !== 200 || sid.length === 0) {
      throw new OverleafAccountError(OverleafAccountErrorKind.CREDENTIAL_INVALID,
        '服务端账号登录失败（密码可能已被修改，或该账号已被删除）', credential.email);
    }
    return sid;
  }

  /** 匿名页 CSRF（`GET /login`）。 */
  private async fetchAnonymousCsrf(): Promise<string> {
    const response: HttpResponseLite = await this.get('/login', '');
    if (response.code !== 200) {
      throw new OverleafAccountError(OverleafAccountErrorKind.SERVICE_NOT_READY,
        `无法打开登录页（HTTP ${response.code}），请确认服务已启动`);
    }
    const token: string = OverleafAccountService.extractCsrf(response.body);
    if (token.length === 0) {
      throw new OverleafAccountError(OverleafAccountErrorKind.SERVICE_NOT_READY,
        '登录页结构不符合预期（未找到 CSRF 令牌），服务可能尚未就绪');
    }
    return token;
  }

  /** 登录态 CSRF（`GET /user/settings`）。改密/管理端接口必须用它。 */
  private async fetchSessionCsrf(): Promise<string> {
    const response: HttpResponseLite = await this.get('/user/settings', '');
    if (response.code !== 200) {
      throw new OverleafAccountError(OverleafAccountErrorKind.SERVICE_NOT_READY,
        `无法读取账号设置页（HTTP ${response.code}），无法完成该操作`);
    }
    const token: string = OverleafAccountService.extractCsrf(response.body);
    if (token.length === 0) {
      throw new OverleafAccountError(OverleafAccountErrorKind.SERVICE_NOT_READY,
        '账号设置页结构不符合预期（未找到 CSRF 令牌）');
    }
    return token;
  }

  /** `POST /admin/users/search` 按邮箱查 userId；查不到返回空串。 */
  private async adminFindUserId(csrf: string, email: string): Promise<string> {
    const payload: AdminSearchRequest = { search: email };
    const response: HttpResponseLite = await this.postJson('/admin/users/search',
      JSON.stringify(payload), '', csrf);
    if (response.code === 403) {
      throw new OverleafAccountError(OverleafAccountErrorKind.ACCOUNT_DELETE_REJECTED,
        '当前账号没有站点管理权限，无法删除服务端账号');
    }
    if (response.code !== 200) {
      throw new OverleafAccountError(OverleafAccountErrorKind.SERVICE_NOT_READY,
        `管理端搜索失败（HTTP ${response.code}）`);
    }
    return OverleafAccountService.pickUserId(response.body, email);
  }

  /** `POST /admin/user/:id/delete`。 */
  private async adminDeleteUser(csrf: string, userId: string): Promise<void> {
    const path: string = `/admin/user/${encodeURIComponent(userId)}/delete`;
    const response: HttpResponseLite = await this.postJson(path, '{}', '', csrf);
    if (response.code === 200) return;
    if (response.code === 403) {
      throw new OverleafAccountError(OverleafAccountErrorKind.ACCOUNT_DELETE_REJECTED,
        '当前账号没有站点管理权限，无法删除服务端账号');
    }
    if (response.code === 422) {
      throw new OverleafAccountError(OverleafAccountErrorKind.ACCOUNT_DELETE_REJECTED,
        `服务端拒绝删除：${OverleafAccountService.truncateDetail(response.body)}`);
    }
    throw new OverleafAccountError(OverleafAccountErrorKind.SERVICE_NOT_READY,
      `管理端删除失败（HTTP ${response.code}）`);
  }

  // ---------------- 凭据与身份 ----------------

  /** 生成一套新凭据（邮箱按规则推算，密码随机）。 */
  private async createCredential(localUserName: string): Promise<OverleafCredential> {
    const email: string = await this.buildAccountEmail(localUserName);
    return { email: email, password: OverleafAccountService.generatePassword() };
  }

  /**
   * 推算该本地用户的服务端邮箱。
   *
   * 目录标识取 `filesDir` 的 SHA-256 前 8 位 hex：同一安装内恒定，不同安装互不相同。
   * 代价是「重装应用会换号」——但账号数据在 VM 里，重装本来就换了部署环境。
   *
   * 公开是给「提权」用的：Agent 的 `POST /admin/grant` 按邮箱认人，
   * 调用方拿到会话之后还得知道这个邮箱才能让 mongosh 改到正确的记录。
   */
  async buildAccountEmail(localUserName: string): Promise<string> {
    if (this.directoryId_.length === 0) {
      this.directoryId_ = OverleafAccountService.directoryIdOf(this.context_.filesDir);
    }
    return LocalUserRules.buildAccountEmail(localUserName, this.directoryId_);
  }

  /** 读本机凭据。文件损坏/不存在都返回 null（由调用方决定重新开户）。 */
  private async readCredential(localUserName: string): Promise<OverleafCredential | null> {
    let raw: string = '';
    try {
      raw = await SecretBox.get(overleafCredentialAlias(localUserName));
    } catch (e) {
      const err = e as Error;
      throw new OverleafAccountError(OverleafAccountErrorKind.CREDENTIAL_STORAGE_FAILED,
        `无法读取服务端凭据：${err.message}`);
    }
    if (raw.length === 0) return null;
    try {
      const parsed: StoredCredential = JSON.parse(raw) as StoredCredential;
      const email: string = parsed.email !== undefined ? parsed.email : '';
      const password: string = parsed.password !== undefined ? parsed.password : '';
      if (email.length === 0 || password.length === 0) return null;
      return { email: email, password: password };
    } catch (e) {
      AppLogger.warn(TAG, '凭据内容无法解析，按无凭据处理', LOG_DOMAIN_AYAKALEAF);
      return null;
    }
  }

  private async storeCredential(localUserName: string, credential: OverleafCredential): Promise<void> {
    try {
      await SecretBox.put(overleafCredentialAlias(localUserName), JSON.stringify(credential));
    } catch (e) {
      const err = e as Error;
      throw new OverleafAccountError(OverleafAccountErrorKind.CREDENTIAL_STORAGE_FAILED,
        `无法保存服务端凭据：${err.message}`, credential.email);
    }
  }

  // ---------------- HTTP 底层 ----------------

  private async get(path: string, cookie: string): Promise<HttpResponseLite> {
    return await this.request(http.RequestMethod.GET, path, '', '', cookie);
  }

  private async postForm(path: string, body: string, cookie: string): Promise<HttpResponseLite> {
    return await this.request(http.RequestMethod.POST, path, body,
      'application/x-www-form-urlencoded', cookie);
  }

  private async postJson(path: string, body: string, cookie: string, csrf: string): Promise<HttpResponseLite> {
    return await this.request(http.RequestMethod.POST, path, body, 'application/json', cookie, csrf);
  }

  /**
   * 统一请求入口。
   *
   * Cookie 显式拼接而不开 `enableAutoCookie`：整套流程里只有登录响应会真正建立
   * 会话，其余请求都该带着同一个 sid。自动 Cookie 会在跨请求时复用「看起来有效」
   * 的旧值，恰好掩盖「登录其实没成功」这件事。
   */
  private async request(method: http.RequestMethod, path: string, body: string,
    contentType: string, cookie: string, csrf: string = ''): Promise<HttpResponseLite> {
    const base: string = this.baseUrl_();
    if (base.length === 0) {
      throw new OverleafAccountError(OverleafAccountErrorKind.SERVICE_UNAVAILABLE,
        '服务尚未就绪（未发现端点），请先启动 Ayakaleaf 服务');
    }
    const header: Record<string, string> = {
      'Accept': 'text/html,application/json',
    };
    if (contentType.length > 0) header['Content-Type'] = contentType;
    if (cookie.length > 0) header['Cookie'] = `${AYAKALEAF_SESSION_COOKIE}=${cookie}`;
    if (csrf.length > 0) header['X-Csrf-Token'] = csrf;

    const request: http.HttpRequest = http.createHttp();
    try {
      const options: http.HttpRequestOptions = {
        method: method,
        header: header,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: REQUEST_TIMEOUT_MS,
        readTimeout: REQUEST_TIMEOUT_MS,
        usingCache: false,
      };
      if (body.length > 0) options.extraData = body;
      const response: http.HttpResponse = await request.request(`${base}${path}`, options);
      return {
        code: response.responseCode,
        body: typeof response.result === 'string' ? response.result : '',
        cookies: response.cookies !== undefined ? response.cookies : '',
      };
    } catch (e) {
      const err = e as Error;
      AppLogger.warn(TAG, `请求 ${path} 失败`, e as Object, LOG_DOMAIN_AYAKALEAF);
      throw new OverleafAccountError(OverleafAccountErrorKind.SERVICE_UNAVAILABLE,
        `无法连接服务（${err.message}），请确认服务正在运行`);
    } finally {
      request.destroy();
    }
  }

  // ---------------- 纯函数 ----------------

  /**
   * `application/x-www-form-urlencoded` 编码。
   *
   * 不用 `URLSearchParams`（ArkTS 没有）：自行 encodeURIComponent 并补上它不编码的
   * 四个字符，否则值里出现 `!'()*` 时会与服务端解析不一致。
   */
  static formEncode(pairs: string[][]): string {
    const parts: string[] = [];
    for (const pair of pairs) {
      parts.push(`${OverleafAccountService.formEncodeComponent(pair[0])}=${OverleafAccountService.formEncodeComponent(pair[1])}`);
    }
    return parts.join('&');
  }

  private static formEncodeComponent(value: string): string {
    return encodeURIComponent(value)
      .replace(/!/g, '%21')
      .replace(/'/g, '%27')
      .replace(/\(/g, '%28')
      .replace(/\)/g, '%29')
      .replace(/\*/g, '%2A');
  }

  /** 从页面 HTML 里取 `<meta name="ol-csrfToken" content="...">` 的值。 */
  static extractCsrf(html: string): string {
    const match: RegExpMatchArray | null = html.match(/ol-csrfToken"\s+content="([^"]+)"/);
    return match === null ? '' : match[1];
  }

  /** 从 Set-Cookie 文本里取 `overleaf.sid` 的值；没有返回空串。 */
  static extractSessionCookie(cookies: string): string {
    if (cookies.length === 0) return '';
    const match: RegExpMatchArray | null = cookies.match(/overleaf\.sid=([^;,\s]+)/);
    return match === null ? '' : match[1];
  }

  /** 注册响应是否在说「这个邮箱已经注册过了」。 */
  static containsAlreadyRegistered(body: string): boolean {
    const lower: string = body.toLowerCase();
    return lower.indexOf('already') >= 0
      || body.indexOf('已被使用') >= 0
      || body.indexOf('已被注册') >= 0
      || body.indexOf('已经存在') >= 0;
  }

  /**
   * 从 `/admin/users/search` 的响应里挑出匹配邮箱的 userId。
   *
   * 优先未删除的记录；只剩已删除记录时也返回它（删除端点会拒绝，但不至于误报
   * 「服务端不存在这个账号」而跳过清理）。响应结构异常一律当「找不到」。
   */
  static pickUserId(body: string, email: string): string {
    interface AdminUser {
      id?: string;
      email?: string;
      deleted?: boolean;
    }
    interface AdminSearchResult {
      users?: AdminUser[];
    }
    let parsed: AdminSearchResult;
    try {
      parsed = JSON.parse(body) as AdminSearchResult;
    } catch (e) {
      return '';
    }
    const users: AdminUser[] | undefined = parsed.users;
    if (users === undefined || !Array.isArray(users)) return '';
    const target: string = email.toLowerCase();
    let fallback: string = '';
    for (const user of users) {
      if (user.email === undefined || user.email.toLowerCase() !== target) continue;
      if (user.id === undefined || user.id.length === 0) continue;
      if (user.deleted !== true) return user.id;
      if (fallback.length === 0) fallback = user.id;
    }
    return fallback;
  }

  /** 24 位随机密码（剔除易混淆字符）。 */
  static generatePassword(): string {
    const random: cryptoFramework.Random = cryptoFramework.createRandom();
    const bytes: Uint8Array = random.generateRandomSync(PASSWORD_LENGTH).data;
    let out: string = '';
    for (let i = 0; i < bytes.length; i++) {
      out += PASSWORD_CHARS.charAt(bytes[i] % PASSWORD_CHARS.length);
    }
    return out;
  }

  /**
   * 从 `/project/new/upload` 的响应（`{ success, project_id }`）取 project_id。
   *
   * 结构异常（含会话失效跳转登录页后的 HTML）按失败抛出——「创建结果未知」
   * 必须明说，不能把一个没有项目标识的响应当成功。
   */
  static pickProjectId(body: string): string {
    interface UploadResponse {
      project_id?: string;
    }
    let parsed: UploadResponse;
    try {
      parsed = JSON.parse(body) as UploadResponse;
    } catch (e) {
      throw new OverleafAccountError(OverleafAccountErrorKind.SERVICE_NOT_READY,
        '服务端响应解析失败，创建结果未知');
    }
    const projectId: string = parsed.project_id !== undefined ? parsed.project_id : '';
    if (projectId.length === 0) {
      throw new OverleafAccountError(OverleafAccountErrorKind.SERVICE_NOT_READY,
        '服务端响应缺少项目标识，创建未完成');
    }
    return projectId;
  }

  /**
   * 目录标识：`sha256(小写化 filesDir)` 的前 8 位 hex。
   *
   * 小写化是因为路径大小写不改变目录身份；取前 8 位是因为它只用来避免撞号，
   * 不需要抗碰撞强度——真实邮箱长度也有限制。
   */
  static directoryIdOf(filesDir: string): string {
    const md = cryptoFramework.createMd('SHA256');
    md.updateSync({ data: stringToUtf8(filesDir.toLowerCase()) });
    const digest: Uint8Array = md.digestSync().data;
    let hex: string = '';
    for (let i = 0; i < 4; i++) {
      hex += (digest[i] < 16 ? '0' : '') + digest[i].toString(16);
    }
    return hex;
  }

  /** 响应体压成单行并截断（用于给用户看的失败原因，最多 200 字）。 */
  static truncateDetail(body: string): string {
    if (body.length === 0) return '服务端未返回详细原因';
    const single: string = body.replace(/\s+/g, ' ').trim();
    if (single.length === 0) return '服务端未返回详细原因';
    return single.length <= 200 ? single : single.substring(0, 200);
  }

  /** 供测试/诊断：凭据的指纹（绝不含密码本身）。 */
  static credentialFingerprint(credential: OverleafCredential): string {
    const md = cryptoFramework.createMd('SHA256');
    md.updateSync({ data: stringToUtf8(`${credential.email}:${credential.password}`) });
    const digest: Uint8Array = md.digestSync().data;
    return encodeStandardBase64(digest).substring(0, 12);
  }
}
