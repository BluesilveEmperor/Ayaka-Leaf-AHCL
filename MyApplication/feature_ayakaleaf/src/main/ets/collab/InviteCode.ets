/**
 * InviteCode.ets — 远程协作邀请码（US15 / T068）。
 *
 * 形态：A/XXXX-XXXX-XXXX-XXXX（16 位 base31 + 位置加权模 31 校验位）。
 * 字母表去除 0/1/I/O/L 防混淆误读；前 8 位派生网络名，后 8 位为网络密钥——
 * 派生在 Agent 侧完成（collabNetworkName / collabNetworkSecret），App 只负责
 * 生成（房主）与识别（访客粘贴）。
 *
 * 校验算法与 PCL 侧 CollabCode.cs、Agent 侧 agent.js（collabChecksumOk 等）
 * 三方逐字对齐：第 i 位字母表下标 × (i+1) 求和须被 31 整除，任意单字符改动
 * 必被检出；末位（权重 16）由前 15 位加权和计算——16 × 2 = 32 ≡ 1 (mod 31)，
 * 模逆元 2 保证前 15 位和与校验位 ×16 之和恰好整除。
 *
 * 邀请码即加入协作网络的全部凭据，等同密钥，请勿公开分享。
 */
import { cryptoFramework } from '@kit.CryptoArchitectureKit';

/** 拒绝采样边界：byte < 248（31 × 8）时 % 31 均匀分布。 */
const BASE31_REJECT_LIMIT: number = 248;

export class InviteCode {
  private static readonly ALPHABET: string = '23456789ABCDEFGHJKMNPQRSTUVWXYZ';
  private static readonly PREFIX: string = 'A/';
  private static readonly DIGIT_COUNT: number = 16;
  /** 从任意文本提取：允许缺失 A/ 前缀与分隔符，大小写不敏感。 */
  private static readonly CODE_RE: RegExp =
    /(?:A\/)?([2-9A-HJKMNP-Z]{4})[-\s]*([2-9A-HJKMNP-Z]{4})[-\s]*([2-9A-HJKMNP-Z]{4})[-\s]*([2-9A-HJKMNP-Z]{4})/i;

  /** 生成新邀请码：前 15 位逐位随机（拒绝采样保证均匀），末位为校验位。 */
  static create(): string {
    const digits: string[] = [];
    for (let i: number = 0; i < InviteCode.DIGIT_COUNT - 1; i++) {
      digits.push(InviteCode.ALPHABET[InviteCode.randomDigitIndex_()]);
    }
    const first: string = digits.join('');
    digits.push(InviteCode.ALPHABET[InviteCode.checkDigitIndex_(first)]);
    return InviteCode.PREFIX + InviteCode.format_(digits.join(''));
  }

  /**
   * 从任意粘贴文本中提取邀请码。
   * 返回规范形式 'A/XXXX-XXXX-XXXX-XXXX'；未找到或校验失败返回空串。
   */
  static find(text: string): string {
    if (text.length === 0) return '';
    const match: RegExpExecArray | null = InviteCode.CODE_RE.exec(text);
    if (match === null) return '';
    const digits: string = (match[1] + match[2] + match[3] + match[4]).toUpperCase();
    if (!InviteCode.checksumOk_(digits)) return '';
    return InviteCode.PREFIX + InviteCode.format_(digits);
  }

  /** 严格校验：文本中包含合法邀请码即 true（与 find 同一识别口径）。 */
  static isValid(text: string): boolean {
    return InviteCode.find(text).length > 0;
  }

  // ---- 内部实现（与 agent.js / CollabCode.cs 对齐） ----

  /**
   * 密码学随机取一个均匀的 base31 下标。
   * 随机源失败直接抛错——邀请码是加入协作网络的全部凭据，
   * 绝不允许退化到弱随机（Math.random）兜底。
   */
  private static randomDigitIndex_(): number {
    const random: cryptoFramework.Random = cryptoFramework.createRandom();
    while (true) {
      const byte: number = random.generateRandomSync(1).data[0];
      if (byte < BASE31_REJECT_LIMIT) {
        return byte % 31;
      }
    }
  }

  /** 校验 16 位数字串：位置加权和（第 i 位 × (i+1)）须被 31 整除。 */
  private static checksumOk_(digits: string): boolean {
    if (digits.length !== InviteCode.DIGIT_COUNT) return false;
    let sum: number = 0;
    for (let i: number = 0; i < InviteCode.DIGIT_COUNT; i++) {
      const index: number = InviteCode.ALPHABET.indexOf(digits[i]);
      if (index < 0) return false;
      sum += index * (i + 1);
    }
    return sum % 31 === 0;
  }

  /** 按前 15 位加权和计算校验位下标：末位权重 16，模 31 逆元为 2。 */
  private static checkDigitIndex_(firstDigits: string): number {
    let sum: number = 0;
    for (let i: number = 0; i < firstDigits.length; i++) {
      sum += InviteCode.ALPHABET.indexOf(firstDigits[i]) * (i + 1);
    }
    return (31 - (sum % 31)) * 2 % 31;
  }

  /** 格式化为 XXXX-XXXX-XXXX-XXXX（不含前缀）。 */
  private static format_(digits: string): string {
    return `${digits.substring(0, 4)}-${digits.substring(4, 8)}-${digits.substring(8, 12)}-${digits.substring(12, 16)}`;
  }
}
