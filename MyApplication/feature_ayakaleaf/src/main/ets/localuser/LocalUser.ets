/**
 * LocalUser.ets — AMCL 本地账号模型与校验规则（US6 / T040）。
 *
 * 为什么 AMCL 需要一个自己的账号体系：Ayakaleaf 服务栈是**单实例**的，所有
 * 走这台机器的人共用同一个 Overleaf。不给「谁在用」建一层本地身份，就没法解释
 * 「这个项目是谁的」「谁能删谁的号」。本地账号同时是**门禁**——不知道密码就
 * 进不了工作台，也就不必依赖 Overleaf 自己的登录页做唯一防线。
 *
 * 与 Overleaf 账号的关系：本地账号是「钥匙」，Overleaf 账号是「锁孔」。
 * 每个本地用户对应一个自动开户的服务端账号（`{用户名}.{目录标识}@ayaka.local`），
 * 密码由应用生成、存进 Asset Store，用户永远不需要知道它（见 OverleafAccountService）。
 *
 * 存储里绝不出现明文密码：只有 PBKDF2 派生值与盐（PasswordHasher）。
 */
import {
  AYAKALEAF_ACCOUNT_EMAIL_SUFFIX, AYAKALEAF_PASSWORD_MIN_LENGTH, AYAKALEAF_USERNAME_PATTERN
} from 'commons';

/** 一个本地账号的持久化形态。字段名与 JSON 一一对应，新增字段必须有默认值。 */
export interface LocalUserRecord {
  /** 32 位十六进制随机 id。用它而不是用户名做外键：用户名将来可能允许改。 */
  id: string;
  /** 登录名。唯一，同时决定 Overleaf 邮箱的本地部分。 */
  userName: string;
  /** 显示名，默认等于 userName。 */
  displayName: string;
  /** PBKDF2 派生密钥（标准 Base64）。 */
  passwordHash: string;
  /** PBKDF2 盐（标准 Base64）。 */
  passwordSalt: string;
  /** 该条记录派生时用的迭代次数（老记录可能低于当前默认值）。 */
  passwordIterations: number;
  /** 派生密钥长度（字节）。 */
  passwordKeySize: number;
  /** 创建时间（毫秒时间戳）。 */
  createdAt: number;
  /** 最后一次成功登录时间；0 表示从未登录。 */
  lastLoginAt: number;
  /** 是否管理员。**第一个**注册的用户自动为管理员。 */
  isAdmin: boolean;
  /** 是否停用。停用后不能登录，但记录与数据保留。 */
  isDisabled: boolean;
}

/** 本地用户文件的整体结构。 */
export interface LocalUserFile {
  schemaVersion: number;
  users: LocalUserRecord[];
  /**
   * 当前会话的本地用户 id（空串表示未登录）。
   *
   * 存在这里而不是内存里，是为了「重启后仍处于登录态」——每次打开应用都要重新
   * 输密码的启动器，用户会直接用弱密码。
   */
  sessionUserId: string;
  updatedAt: number;
}

/** 用户名合法性检查结果。 */
export interface UserNameCheck {
  ok: boolean;
  /** 不合法时可直接展示的原因；合法时为空串。 */
  reason: string;
}

export class LocalUserRules {
  /**
   * 校验用户名。
   *
   * 规则来自 Constants（`^[A-Za-z0-9_]{3,16}$`），不是随手写的：这个名字会变成
   * Overleaf 邮箱的本地部分，含中文/空格/@ 会让开户邮箱非法；太短则容易撞名。
   */
  static checkUserName(raw: string): UserNameCheck {
    const name: string = raw.trim();
    if (name.length === 0) return { ok: false, reason: '用户名不能为空' };
    const pattern: RegExp = new RegExp(AYAKALEAF_USERNAME_PATTERN);
    if (!pattern.test(name)) {
      return { ok: false, reason: '用户名只能用 3~16 位字母、数字或下划线' };
    }
    return { ok: true, reason: '' };
  }

  /** 校验密码。只校验长度：复杂度规则会诱导用户写 `Password1!` 这类可预测密码。 */
  static checkPassword(password: string): UserNameCheck {
    if (password.length < AYAKALEAF_PASSWORD_MIN_LENGTH) {
      return { ok: false, reason: `密码至少 ${AYAKALEAF_PASSWORD_MIN_LENGTH} 位` };
    }
    return { ok: true, reason: '' };
  }

  /**
   * 由用户名推算 Overleaf 开户邮箱的本地部分。
   *
   * 只做小写化与非法字符替换，与参考实现保持同一规则：**邮箱是既成事实**，
   * 已经在服务端存在的账号不能因为规则微调就换成另一个邮箱（那会让老用户
   * 变成「新用户」并丢掉自己的项目）。
   */
  static sanitizeEmailLocalPart(userName: string): string {
    const lower: string = userName.trim().toLowerCase();
    let out: string = '';
    for (let i = 0; i < lower.length; i++) {
      const c: string = lower.charAt(i);
      const allowed: boolean = (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
        || c === '.' || c === '_' || c === '-';
      out += allowed ? c : '_';
    }
    return out.length === 0 ? 'user' : out;
  }

  /** 开户邮箱：`{用户名}.{目录标识}@ayaka.local`。 */
  static buildAccountEmail(userName: string, directoryId: string): string {
    return `${LocalUserRules.sanitizeEmailLocalPart(userName)}.${directoryId}${AYAKALEAF_ACCOUNT_EMAIL_SUFFIX}`;
  }
}
