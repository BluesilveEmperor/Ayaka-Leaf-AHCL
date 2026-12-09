/**
 * PasswordHasher.ets — 本地用户密码派生（PBKDF2-HMAC-SHA256）。
 *
 * 为什么是 PBKDF2 而不是自研 hash：本地账号是**唯一的门禁**，一旦泄漏就等于把
 * 用户的 Ayakaleaf 工作台（含论文原稿）交出去。PBKDF2-HMAC-SHA256 的迭代次数能
 * 直接换算成攻击成本，OWASP 当前建议下限 600,000 —— 这个数字写进记录里，
 * 将来提升迭代次数时**老用户仍能验证**（按各自记录的 iterations 派生）。
 *
 * 为什么用系统 KDF 而不是 JS 循环实现：600k 次迭代在 ArkTS 里手写会阻塞 UI 线程
 * 数秒；`cryptoFramework.createKdf('PBKDF2|SHA256')` 走系统实现，且能异步。
 *
 * 编码选择：盐与派生密钥都用**标准 Base64**存取。不用 utf8 直存是怕 JSON 里出现
 * 不可见字符；不用 hex 是因为 Base64 更短，而这段数据每次登录都要读一遍。
 */
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { encodeStandardBase64, decodeStandardBase64 } from 'commons';

/** OWASP 对 PBKDF2-HMAC-SHA256 的建议下限。新记录一律用它。 */
export const PBKDF2_ITERATIONS: number = 600000;
/** 派生密钥长度（字节）。32 字节 = 256 bit，与 SHA-256 输出等长。 */
export const PBKDF2_KEY_SIZE: number = 32;
/** 盐长度（字节）。16 字节是 PBKDF2 的常规取值，足够避免彩虹表。 */
export const PBKDF2_SALT_SIZE: number = 16;

/** 一次派生的完整参数 + 结果，可原样持久化。 */
export interface PasswordHashRecord {
  /** 派生密钥（标准 Base64）。 */
  hash: string;
  /** 随机盐（标准 Base64）。 */
  salt: string;
  /** 本次派生用的迭代次数。 */
  iterations: number;
  /** 派生密钥长度（字节）。 */
  keySize: number;
}

export class PasswordHasher {
  /**
   * 为新密码生成盐与哈希。
   *
   * 盐必须每次新生成：多个用户用同一个密码时，哈希也必须是不同的值，
   * 否则从存储就能看出「这两个人密码一样」。
   */
  static async hash(password: string): Promise<PasswordHashRecord> {
    const random: cryptoFramework.Random = cryptoFramework.createRandom();
    const salt: Uint8Array = random.generateRandomSync(PBKDF2_SALT_SIZE).data;
    const key: Uint8Array = await PasswordHasher.derive(password, salt, PBKDF2_ITERATIONS, PBKDF2_KEY_SIZE);
    return {
      hash: encodeStandardBase64(key),
      salt: encodeStandardBase64(salt),
      iterations: PBKDF2_ITERATIONS,
      keySize: PBKDF2_KEY_SIZE,
    };
  }

  /**
   * 校验密码。
   *
   * 按记录里的 iterations/keySize 派生，而不是用当前常量——否则将来把迭代次数
   * 提到 1,200,000 时，所有老用户会突然「密码错误」。
   * 任何解析失败都返回 false（宁可让用户重置，也不要抛异常把登录流程卡死）。
   */
  static async verify(password: string, record: PasswordHashRecord): Promise<boolean> {
    if (record.hash.length === 0 || record.salt.length === 0) return false;
    let salt: Uint8Array;
    let expected: Uint8Array;
    try {
      salt = decodeStandardBase64(record.salt);
      expected = decodeStandardBase64(record.hash);
    } catch (e) {
      return false;
    }
    const iterations: number = record.iterations > 0 ? record.iterations : PBKDF2_ITERATIONS;
    const keySize: number = record.keySize > 0 ? record.keySize : expected.length;
    if (keySize <= 0) return false;
    const actual: Uint8Array = await PasswordHasher.derive(password, salt, iterations, keySize);
    return PasswordHasher.fixedTimeEquals(actual, expected);
  }

  /**
   * 恒定时间比较。
   *
   * 普通 `===` 会在第一个不同字节处返回，攻击者能用响应时间差逐字节猜出哈希；
   * 这里始终遍历完全部字节，只累积差异。
   */
  private static fixedTimeEquals(a: Uint8Array, b: Uint8Array): boolean {
    if (a.length !== b.length) return false;
    let diff: number = 0;
    for (let i = 0; i < a.length; i++) {
      diff |= (a[i] ^ b[i]);
    }
    return diff === 0;
  }

  private static async derive(password: string, salt: Uint8Array, iterations: number,
    keySize: number): Promise<Uint8Array> {
    const kdf: cryptoFramework.Kdf = cryptoFramework.createKdf('PBKDF2|SHA256');
    const spec: cryptoFramework.PBKDF2Spec = {
      algName: 'PBKDF2',
      password: password,
      salt: salt,
      iterations: iterations,
      keySize: keySize,
    };
    const secret: cryptoFramework.DataBlob = await kdf.generateSecret(spec);
    return secret.data;
  }
}
