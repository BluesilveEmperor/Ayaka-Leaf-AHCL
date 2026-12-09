/**
 * SecretBox.ets — 机密存储门面（OHOS Asset Store）。
 *
 * 为什么不用 settings.json 存机密：agentToken 一旦泄漏，局域网内任何人都能
 * 调 Agent 的 /exec 与 /admin/grant；Overleaf 账号密码同理。Asset Store 是
 * 系统级的密钥库（按应用隔离、落盘加密、可绑定「首次解锁后可用」），比明文
 * JSON 强得多，且不需要用户额外设置主密码。
 *
 * 分工（与 AyakaleafSettings 的契约）：
 *   - 机密本体（agentToken / Overleaf 账号密码 / inviteTokenSecret）只进 Asset；
 *   - settings.json 里**只存引用键**（alias），因此设置文件被读到也不泄漏机密；
 *   - 引用键用常量拼装，不要在别处硬编码字符串——泄漏排查时只需要看这一个文件。
 *
 * 失败语义：读不到 → 返回空串（视为「尚未生成」，由调用方决定是否初始化），
 * 而不是抛错。真异常（服务不可用/权限拒绝）才向上抛，因为那意味着后续所有
 * 需要凭据的操作都不可能成功，必须让用户看到错误。
 */
import { asset } from '@kit.AssetStoreKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { AppLogger, LOG_DOMAIN_AYAKALEAF, stringToUtf8, utf8ToString, base64UrlNoPad } from 'commons';

const TAG: string = 'AyakaleafSecretBox';

/** Asset 条目的分组标签：便于将来按分组清理，也方便用 hidumper 排查归属。 */
const ASSET_LABEL: string = 'ayakaleaf';

/** agentToken 的 Asset 别名。settings.json 里存的就是这个字符串。 */
export const ALIAS_AGENT_TOKEN: string = 'ayakaleaf.agentToken';
/** 远程协作邀请码签名密钥（US15）。 */
export const ALIAS_INVITE_SECRET: string = 'ayakaleaf.inviteTokenSecret';

/** Overleaf 账号凭据的别名：每个本地用户一条，避免多用户互相覆盖。 */
export function overleafCredentialAlias(username: string): string {
  return `ayakaleaf.overleaf.${username}`;
}

export class SecretBox {
  /**
   * 写入（或覆盖）一条机密。
   *
   * 用 OVERWRITE 而不是先删后写：先删会在删成功后、写失败前留下一个
   * 「凭据消失」的窗口，此时用户的会话与 Agent token 同时失效，表现为
   * 莫名其妙的登录失败。
   */
  static async put(alias: string, secret: string): Promise<void> {
    if (alias.length === 0 || secret.length === 0) throw new Error('机密别名与内容不能为空');
    const attributes: asset.AssetMap = new Map();
    attributes.set(asset.Tag.SECRET, stringToUtf8(secret));
    attributes.set(asset.Tag.ALIAS, stringToUtf8(alias));
    attributes.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_FIRST_UNLOCKED);
    attributes.set(asset.Tag.DATA_LABEL_NORMAL_1, stringToUtf8(ASSET_LABEL));
    attributes.set(asset.Tag.CONFLICT_RESOLUTION, asset.ConflictResolution.OVERWRITE);
    try {
      await asset.add(attributes);
    } catch (e) {
      AppLogger.error(TAG, `写入机密失败 alias=${alias}`, e as Object, LOG_DOMAIN_AYAKALEAF);
      throw new Error(`无法保存机密（${SecretBox.describeError(e)}）`);
    }
  }

  /**
   * 读取机密。不存在时返回空串——调用方用它区分「未初始化」与「读失败」。
   * 真正的系统级失败（服务不可用、数据库损坏）向上抛。
   */
  static async get(alias: string): Promise<string> {
    const query: asset.AssetMap = new Map();
    query.set(asset.Tag.ALIAS, stringToUtf8(alias));
    query.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ALL);
    try {
      const result: Array<asset.AssetMap> = await asset.query(query);
      if (result.length === 0) return '';
      const secret: asset.Value | undefined = result[0].get(asset.Tag.SECRET);
      if (secret === undefined) return '';
      return utf8ToString(secret as Uint8Array);
    } catch (e) {
      if (SecretBox.isNotFound(e)) return '';
      AppLogger.error(TAG, `读取机密失败 alias=${alias}`, e as Object, LOG_DOMAIN_AYAKALEAF);
      throw new Error(`无法读取机密（${SecretBox.describeError(e)}）`);
    }
  }

  /** 是否存在该机密。用于设置页判断「已配置/未配置」，不读明文。 */
  static async has(alias: string): Promise<boolean> {
    const query: asset.AssetMap = new Map();
    query.set(asset.Tag.ALIAS, stringToUtf8(alias));
    query.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ATTRIBUTES);
    try {
      const result: Array<asset.AssetMap> = await asset.query(query);
      return result.length > 0;
    } catch (e) {
      if (SecretBox.isNotFound(e)) return false;
      return false;
    }
  }

  /** 删除机密；不存在视为成功（幂等，便于账号删除流程重试）。 */
  static async remove(alias: string): Promise<void> {
    const query: asset.AssetMap = new Map();
    query.set(asset.Tag.ALIAS, stringToUtf8(alias));
    try {
      await asset.remove(query);
    } catch (e) {
      if (SecretBox.isNotFound(e)) return;
      AppLogger.warn(TAG, `删除机密失败 alias=${alias}`, e as Object, LOG_DOMAIN_AYAKALEAF);
    }
  }

  /**
   * 生成本机 agentToken（32 字节随机，base64url 无 padding）。
   *
   * 幂等：已有则直接返回。首次部署时由 AyakaleafService 调用，随后写进
   * bootstrap 引导件，并在 settings.json 记录其指纹供 EndpointDiscovery 比对。
   */
  static async ensureAgentToken(): Promise<string> {
    const existing: string = await SecretBox.get(ALIAS_AGENT_TOKEN);
    if (existing.length > 0) return existing;
    const random: cryptoFramework.Random = cryptoFramework.createRandom();
    const bytes: Uint8Array = random.generateRandomSync(32).data;
    const token: string = base64UrlNoPad(bytes);
    await SecretBox.put(ALIAS_AGENT_TOKEN, token);
    AppLogger.info(TAG, '已生成本机 agentToken', LOG_DOMAIN_AYAKALEAF);
    return token;
  }

  /** 读取已有 agentToken；没有则返回空串（调用方不要在这里隐式生成）。 */
  static async getAgentToken(): Promise<string> {
    return SecretBox.get(ALIAS_AGENT_TOKEN);
  }

  /**
   * agentToken 的指纹（SHA-256 前 16 个十六进制字符）。
   *
   * 这是 endpoint.json 与 settings.json 之间唯一的对账字段：Agent 只写指纹
   * （这样共享文件夹里不会出现明文 token），应用用它确认「这个端点是我配的」。
   */
  static async agentTokenFingerprint(): Promise<string> {
    const token: string = await SecretBox.getAgentToken();
    if (token.length === 0) return '';
    return SecretBox.fingerprint(token);
  }

  /** 对任意文本取指纹（同步，纯计算）。 */
  static fingerprint(text: string): string {
    const md = cryptoFramework.createMd('SHA256');
    md.updateSync({ data: stringToUtf8(text) });
    const digest: cryptoFramework.DataBlob = md.digestSync();
    let hex: string = '';
    for (let i = 0; i < 8; i++) {
      const b: number = digest.data[i];
      hex += (b < 16 ? '0' : '') + b.toString(16);
    }
    return hex;
  }

  private static isNotFound(e: Object | null): boolean {
    if (e === null || e === undefined) return false;
    const err = e as BusinessError;
    return err.code === asset.ErrorCode.NOT_FOUND;
  }

  private static describeError(e: Object | null): string {
    if (e === null || e === undefined) return '未知错误';
    const err = e as BusinessError;
    if (err.code === asset.ErrorCode.PERMISSION_DENIED) return '密钥库权限被拒绝';
    if (err.code === asset.ErrorCode.SERVICE_UNAVAILABLE) return '系统密钥库暂不可用，请稍后重试';
    if (err.code === asset.ErrorCode.DATA_CORRUPTED) return '密钥库数据损坏，请重新配置';
    const message: string = err.message !== undefined ? err.message : '';
    return message.length > 0 ? message : `错误码 ${err.code}`;
  }
}
