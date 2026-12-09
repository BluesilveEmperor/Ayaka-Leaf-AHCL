/**
 * LocalUserStore.ets — 本地账号持久化与会话（US6 / T040）。
 *
 * 存哪：`filesDir/ayakaleaf/localusers.json`（与 settings.json 同目录但独立文件）。
 *
 * 三条硬约束：
 *   1. **绝不存明文密码**——只存 PBKDF2 派生值与盐；删号时连派生值一起删。
 *   2. **原子写**——登录会更新 lastLoginAt、注册会追加记录；半截 JSON 会让所有
 *      账号一次性不可用，用户唯一的出路是删文件重来（那等于丢了他的 Overleaf 绑定）。
 *   3. **第一个用户自动是管理员**——只有管理员能删别人的服务端账号，而「谁是第一个」
 *      必须由存储的既有内容决定，不能靠 UI 传参（否则删掉管理员后可以自我提升）。
 *
 * 失败语义刻意分成两类：**校验失败**抛带 kind 的错误（UI 直接展示文案），
 * **存储失败**抛 STORAGE（提示用户数据可能没保存）。两者处置完全不同，不能混。
 */
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import {
  AppLogger, AtomicFileWriter, ensureDirSync, LOG_DOMAIN_AYAKALEAF,
  AYAKALEAF_SETTINGS_DIR, AYAKALEAF_LOCAL_USER_FILE, AYAKALEAF_LOCAL_USER_SCHEMA_VERSION
} from 'commons';
import { PasswordHasher, PasswordHashRecord } from './PasswordHasher';
import { LocalUserRecord, LocalUserFile, LocalUserRules, UserNameCheck } from './LocalUser';

const TAG: string = 'AyakaleafLocalUser';

/** 本地账号操作的失败分类。UI 按 kind 决定是「改输入」还是「修环境」。 */
export enum LocalUserErrorKind {
  /** 用户名/密码不合规，或重名。用户改输入即可。 */
  INVALID_INPUT = 'invalid_input',
  /** 用户不存在或密码错误。**合并成一种**，避免探测「这个用户名是否存在」。 */
  CREDENTIAL_INVALID = 'credential_invalid',
  /** 账号已停用。 */
  DISABLED = 'disabled',
  /** 操作被拒绝（例如删掉最后一个管理员）。 */
  REJECTED = 'rejected',
  /** 文件读写失败。数据可能没保存，必须让用户知道。 */
  STORAGE = 'storage',
}

export class LocalUserError extends Error {
  readonly kind: LocalUserErrorKind;

  constructor(kind: LocalUserErrorKind, message: string) {
    super(message);
    this.name = 'LocalUserError';
    this.kind = kind;
  }
}

export class LocalUserStore {
  private readonly path_: string;
  private cached_: LocalUserFile | null = null;

  constructor(context: common.Context) {
    this.path_ = `${context.filesDir}/${AYAKALEAF_SETTINGS_DIR}/${AYAKALEAF_LOCAL_USER_FILE}`;
  }

  /** 文件绝对路径（排障/备份用）。 */
  path(): string {
    return this.path_;
  }

  /**
   * 读取账号文件。不存在时返回空结构。
   *
   * 文件损坏时**不抛错也不覆盖**：先把损坏内容记日志，然后返回空结构。真正的覆盖
   * 只发生在下一次写操作——这样用户还有机会在写入前把文件拷出来抢救。
   */
  load(): LocalUserFile {
    if (this.cached_ !== null) return this.cached_;
    let text: string = '';
    try {
      text = fs.readTextSync(this.path_);
    } catch (_) {
      this.cached_ = LocalUserStore.empty();
      return this.cached_;
    }
    if (text.length === 0) {
      this.cached_ = LocalUserStore.empty();
      return this.cached_;
    }
    try {
      const raw: LocalUserFile = JSON.parse(text) as LocalUserFile;
      this.cached_ = LocalUserStore.normalize(raw);
    } catch (e) {
      AppLogger.error(TAG, '本地账号文件解析失败（原文件保留，下次写入才会覆盖）', e as Object,
        LOG_DOMAIN_AYAKALEAF);
      this.cached_ = LocalUserStore.empty();
    }
    return this.cached_;
  }

  users(): LocalUserRecord[] {
    return this.load().users;
  }

  hasUsers(): boolean {
    return this.load().users.length > 0;
  }

  /** 当前会话用户；未登录或该用户已被删除时返回 null。 */
  current(): LocalUserRecord | null {
    const file: LocalUserFile = this.load();
    if (file.sessionUserId.length === 0) return null;
    return LocalUserStore.findById(file.users, file.sessionUserId);
  }

  findByName(userName: string): LocalUserRecord | null {
    const target: string = userName.trim().toLowerCase();
    for (const u of this.load().users) {
      if (u.userName.toLowerCase() === target) return u;
    }
    return null;
  }

  /**
   * 注册。首个用户自动成为管理员。
   *
   * 这里同步做「用户名校验 → 重名检查 → 派生 → 追加 → 落盘」的完整闭环，
   * 任何一步失败都不留下半条记录。
   */
  async register(userName: string, password: string, displayName: string): Promise<LocalUserRecord> {
    const nameCheck: UserNameCheck = LocalUserRules.checkUserName(userName);
    if (!nameCheck.ok) throw new LocalUserError(LocalUserErrorKind.INVALID_INPUT, nameCheck.reason);
    const passCheck: UserNameCheck = LocalUserRules.checkPassword(password);
    if (!passCheck.ok) throw new LocalUserError(LocalUserErrorKind.INVALID_INPUT, passCheck.reason);

    const file: LocalUserFile = this.load();
    const trimmed: string = userName.trim();
    for (const existing of file.users) {
      if (existing.userName.toLowerCase() === trimmed.toLowerCase()) {
        throw new LocalUserError(LocalUserErrorKind.INVALID_INPUT, '该用户名已被使用');
      }
    }

    const hash: PasswordHashRecord = await PasswordHasher.hash(password);
    const now: number = Date.now();
    const record: LocalUserRecord = {
      id: LocalUserStore.randomHex16(),
      userName: trimmed,
      displayName: displayName.trim().length > 0 ? displayName.trim() : trimmed,
      passwordHash: hash.hash,
      passwordSalt: hash.salt,
      passwordIterations: hash.iterations,
      passwordKeySize: hash.keySize,
      createdAt: now,
      lastLoginAt: now,
      // 首个用户是管理员：空列表时注册的那个人就是这台机器的所有者。
      isAdmin: file.users.length === 0,
      isDisabled: false,
    };
    file.users.push(record);
    file.sessionUserId = record.id;
    this.save(file);
    AppLogger.info(TAG, `已注册本地用户 ${record.userName}（管理员=${record.isAdmin}）`, LOG_DOMAIN_AYAKALEAF);
    return record;
  }

  /**
   * 登录并建立会话。
   *
   * 「用户不存在」与「密码错误」返回**同一个**错误：区分它们等于给攻击者一个
   * 用户名探测接口，而用户名恰恰是本机唯一的身份标识。
   */
  async login(userName: string, password: string): Promise<LocalUserRecord> {
    const file: LocalUserFile = this.load();
    const user: LocalUserRecord | null = LocalUserStore.findByNameIn(file.users, userName);
    if (user === null) {
      throw new LocalUserError(LocalUserErrorKind.CREDENTIAL_INVALID, '用户名或密码错误');
    }
    const ok: boolean = await PasswordHasher.verify(password, {
      hash: user.passwordHash,
      salt: user.passwordSalt,
      iterations: user.passwordIterations,
      keySize: user.passwordKeySize,
    });
    if (!ok) {
      throw new LocalUserError(LocalUserErrorKind.CREDENTIAL_INVALID, '用户名或密码错误');
    }
    if (user.isDisabled) {
      throw new LocalUserError(LocalUserErrorKind.DISABLED, '该账号已停用');
    }
    user.lastLoginAt = Date.now();
    file.sessionUserId = user.id;
    this.save(file);
    return user;
  }

  /** 退出登录（只清会话，不动账号记录）。 */
  signOut(): void {
    const file: LocalUserFile = this.load();
    if (file.sessionUserId.length === 0) return;
    file.sessionUserId = '';
    this.save(file);
  }

  /** 修改显示名。 */
  rename(id: string, displayName: string): LocalUserRecord {
    const file: LocalUserFile = this.load();
    const user: LocalUserRecord | null = LocalUserStore.findById(file.users, id);
    if (user === null) throw new LocalUserError(LocalUserErrorKind.REJECTED, '账号不存在');
    user.displayName = displayName.trim().length > 0 ? displayName.trim() : user.userName;
    this.save(file);
    return user;
  }

  /** 停用/启用账号。停用会顺带把该用户的会话踢掉。 */
  setDisabled(id: string, disabled: boolean): void {
    const file: LocalUserFile = this.load();
    const user: LocalUserRecord | null = LocalUserStore.findById(file.users, id);
    if (user === null) throw new LocalUserError(LocalUserErrorKind.REJECTED, '账号不存在');
    if (disabled && user.isAdmin && LocalUserStore.adminCount(file.users) <= 1) {
      throw new LocalUserError(LocalUserErrorKind.REJECTED, '不能停用唯一的管理员账号');
    }
    user.isDisabled = disabled;
    if (disabled && file.sessionUserId === id) file.sessionUserId = '';
    this.save(file);
  }

  /**
   * 删除账号记录。
   *
   * 拒绝删掉最后一个管理员：管理员是「能删服务端账号」的唯一角色，删空了就再也
   * 清不掉服务端残留账号，只能手工进 Mongo 处理。
   */
  remove(id: string): void {
    const file: LocalUserFile = this.load();
    const user: LocalUserRecord | null = LocalUserStore.findById(file.users, id);
    if (user === null) throw new LocalUserError(LocalUserErrorKind.REJECTED, '账号不存在');
    if (user.isAdmin && LocalUserStore.adminCount(file.users) <= 1) {
      throw new LocalUserError(LocalUserErrorKind.REJECTED, '不能删除唯一的管理员账号');
    }
    const kept: LocalUserRecord[] = [];
    for (const u of file.users) {
      if (u.id !== id) kept.push(u);
    }
    file.users = kept;
    if (file.sessionUserId === id) file.sessionUserId = '';
    this.save(file);
  }

  /** 丢弃缓存（备份恢复后需要重新读盘）。 */
  invalidate(): void {
    this.cached_ = null;
  }

  private save(file: LocalUserFile): void {
    file.schemaVersion = AYAKALEAF_LOCAL_USER_SCHEMA_VERSION;
    file.updatedAt = Date.now();
    const dir: string = this.path_.substring(0, this.path_.lastIndexOf('/'));
    try {
      ensureDirSync(dir);
      AtomicFileWriter.write(this.path_, JSON.stringify(file, null, 2));
    } catch (e) {
      AppLogger.error(TAG, '本地账号文件写入失败', e as Object, LOG_DOMAIN_AYAKALEAF);
      throw new LocalUserError(LocalUserErrorKind.STORAGE, '账号数据保存失败，请检查存储空间后重试');
    }
    this.cached_ = file;
  }

  private static empty(): LocalUserFile {
    return {
      schemaVersion: AYAKALEAF_LOCAL_USER_SCHEMA_VERSION,
      users: [],
      sessionUserId: '',
      updatedAt: 0,
    };
  }

  /**
   * 规范化：逐字段兜底。
   *
   * 与设置文件同一套「宽进严出」策略——文件可能来自旧版本、也可能被手改坏，
   * 一律按字段修，不做整份丢弃（整份丢弃 = 用户所有账号消失）。
   */
  private static normalize(raw: LocalUserFile): LocalUserFile {
    const out: LocalUserFile = LocalUserStore.empty();
    if (raw === null || raw === undefined) return out;
    if (Array.isArray(raw.users)) {
      for (const item of raw.users) {
        if (item === null || item === undefined) continue;
        const id: string = LocalUserStore.str(item.id, '');
        const userName: string = LocalUserStore.str(item.userName, '');
        if (id.length === 0 || userName.length === 0) continue;
        const record: LocalUserRecord = {
          id: id,
          userName: userName,
          displayName: LocalUserStore.str(item.displayName, userName),
          passwordHash: LocalUserStore.str(item.passwordHash, ''),
          passwordSalt: LocalUserStore.str(item.passwordSalt, ''),
          passwordIterations: LocalUserStore.num(item.passwordIterations, 600000),
          passwordKeySize: LocalUserStore.num(item.passwordKeySize, 32),
          createdAt: LocalUserStore.num(item.createdAt, 0),
          lastLoginAt: LocalUserStore.num(item.lastLoginAt, 0),
          isAdmin: item.isAdmin === true,
          isDisabled: item.isDisabled === true,
        };
        out.users.push(record);
      }
    }
    // 兜底：记录全坏时，第一个可用用户必须是管理员，否则没有人能管理服务端账号。
    if (out.users.length > 0 && LocalUserStore.adminCount(out.users) === 0) {
      out.users[0].isAdmin = true;
    }
    const session: string = LocalUserStore.str(raw.sessionUserId, '');
    // 会话指向已不存在的用户时直接清空，避免 current() 永远返回 null 却又显示「已登录」。
    out.sessionUserId = LocalUserStore.findById(out.users, session) !== null ? session : '';
    out.updatedAt = LocalUserStore.num(raw.updatedAt, 0);
    return out;
  }

  private static findById(users: LocalUserRecord[], id: string): LocalUserRecord | null {
    if (id.length === 0) return null;
    for (const u of users) {
      if (u.id === id) return u;
    }
    return null;
  }

  private static findByNameIn(users: LocalUserRecord[], userName: string): LocalUserRecord | null {
    const target: string = userName.trim().toLowerCase();
    for (const u of users) {
      if (u.userName.toLowerCase() === target) return u;
    }
    return null;
  }

  private static adminCount(users: LocalUserRecord[]): number {
    let count: number = 0;
    for (const u of users) {
      if (u.isAdmin && !u.isDisabled) count += 1;
    }
    return count;
  }

  private static str(value: string | undefined, fallback: string): string {
    return typeof value === 'string' && value.length > 0 ? value : fallback;
  }

  private static num(value: number | undefined, fallback: number): number {
    return typeof value === 'number' && isFinite(value) && value >= 0 ? value : fallback;
  }

  /** 16 字节随机 → 32 位小写十六进制。 */
  private static randomHex16(): string {
    const random: cryptoFramework.Random = cryptoFramework.createRandom();
    const bytes: Uint8Array = random.generateRandomSync(16).data;
    let hex: string = '';
    for (let i = 0; i < bytes.length; i++) {
      hex += (bytes[i] < 16 ? '0' : '') + bytes[i].toString(16);
    }
    return hex;
  }
}
