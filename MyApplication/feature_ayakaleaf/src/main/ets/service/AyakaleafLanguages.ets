/**
 * AyakaleafLanguages.ets — 界面语言目录、端口分配与 Overleaf 语言域名映射（US9 / T051）。
 *
 * 为什么多语言要靠「端口」而不是「路径前缀」：Overleaf 用 **Host 头**（更准确地说，
 * `Settings.i18n.subdomainLang` 里 `url` 的 host，含端口）来判定当前界面语言——
 * 见 `services/web/app/src/infrastructure/Translations.mjs` 的
 * `availableHosts.set(new URL(spec.url).host, spec.lngCode)`。它没有 `/zh/` 这种
 * 路径维度，所以要换语言只能给「另一个 host:port」。
 *
 * 于是约定：
 *   - `en` 固定占主端口（sitePort），永远是第 0 个；
 *   - 其余启用的语言按启用顺序依次 +1；
 *   - nginx 为每个额外端口开一个 server 块，上游完全一样，只是把 Host 头
 *     固定成该端口自己的 `host:port`，并把语言映射里的地址rewrite 到当前主机。
 *
 * 映射 JSON 的键有历史包袱：`en → www`、`zh-CN → zh`。这不是随意命名，而是
 * 参考实现长期沿用的键名，改了会让老配置在升级后「语言消失」。其余语言直接用
 * 自己的代码作键。
 */
import { AYAKALEAF_DEFAULT_LANGUAGES } from 'commons';

/** 一种界面语言：Code 是服务端 lngCode，NativeName 是语言自称，Name 是中文名。 */
export interface AyakaleafLanguage {
  code: string;
  /** 语言自称，用于页脚语言选择器（用户看得懂自己的语言）。 */
  nativeName: string;
  /** 中文名，用于设置页（中文用户看得懂）。 */
  name: string;
}

/**
 * 镜像内置的 18 种界面语言。
 *
 * 顺序即设置页展示顺序；`en` 必须在首位——端口分配依赖它。这份表与
 * `ayakaleaf-pro/services/web/locales/*.json` 的 18 份资源一一对应，
 * 少一种就会出现「选了但没有翻译，整页回退英文」。
 */
export const AYAKALEAF_LANGUAGES: AyakaleafLanguage[] = [
  { code: 'en', nativeName: 'English', name: '英语' },
  { code: 'zh-CN', nativeName: '简体中文', name: '简体中文' },
  { code: 'cs', nativeName: 'Čeština', name: '捷克语' },
  { code: 'da', nativeName: 'Dansk', name: '丹麦语' },
  { code: 'de', nativeName: 'Deutsch', name: '德语' },
  { code: 'es', nativeName: 'Español', name: '西班牙语' },
  { code: 'fi', nativeName: 'Suomi', name: '芬兰语' },
  { code: 'fr', nativeName: 'Français', name: '法语' },
  { code: 'it', nativeName: 'Italiano', name: '意大利语' },
  { code: 'ja', nativeName: '日本語', name: '日语' },
  { code: 'ko', nativeName: '한국어', name: '韩语' },
  { code: 'nl', nativeName: 'Nederlands', name: '荷兰语' },
  { code: 'no', nativeName: 'Norsk', name: '挪威语' },
  { code: 'pl', nativeName: 'Polski', name: '波兰语' },
  { code: 'pt', nativeName: 'Português', name: '葡萄牙语' },
  { code: 'ru', nativeName: 'Русский', name: '俄语' },
  { code: 'sv', nativeName: 'Svenska', name: '瑞典语' },
  { code: 'tr', nativeName: 'Türkçe', name: '土耳其语' },
];

export class AyakaleafLanguages {
  /**
   * 归一化语言代码。
   *
   * 三件事：旧值 `zh` 兼容成 `zh-CN`（早期配置用过 `zh`，直接丢掉会让老用户
   * 升级后变成全英文）；大小写不敏感匹配内置表；未知代码回落 `en`。
   * 回落而不是报错，是因为语言只是个显示偏好，为一个看不懂的代码让设置读不出来
   * 不划算。
   */
  static normalize(code: string): string {
    if (code === undefined || code === null) return 'en';
    const lowered: string = code.trim().toLowerCase();
    if (lowered === 'zh') return 'zh-CN';
    for (const lang of AYAKALEAF_LANGUAGES) {
      if (lang.code.toLowerCase() === lowered) return lang.code;
    }
    return 'en';
  }

  /**
   * 把设置里的语言列表解析成「有序、去重、en 在首位」的列表。
   *
   * 空列表会得到 `['en']` 而不是空数组：全关语言等于「没有界面」，
   * 主端口必须永远有一个语言可用。这也是 nginx 主 server 块永远存在的原因。
   */
  static enabled(raw: string[]): string[] {
    const result: string[] = [];
    if (raw !== undefined && raw !== null) {
      for (const item of raw) {
        const code: string = AyakaleafLanguages.normalize(item);
        if (code === 'en') continue;
        if (result.indexOf(code) >= 0) continue;
        result.push(code);
      }
    }
    result.unshift('en');
    return result;
  }

  /** 默认启用列表（`en, zh-CN`），与 `AYAKALEAF_DEFAULT_LANGUAGES` 保持一致。 */
  static defaults(): string[] {
    return AyakaleafLanguages.enabled(AYAKALEAF_DEFAULT_LANGUAGES);
  }

  /** 语言在启用列表里的序号；未启用返回 0（= 主端口）。 */
  static indexOf(code: string, enabled: string[]): number {
    const normalized: string = AyakaleafLanguages.normalize(code);
    const index: number = enabled.indexOf(normalized);
    return index < 0 ? 0 : index;
  }

  /** 该语言绑定的端口：第 n 个语言 = sitePort + n。 */
  static portOf(code: string, enabled: string[], sitePort: number): number {
    return sitePort + AyakaleafLanguages.indexOf(code, enabled);
  }

  /** 该语言是否已在启用列表里（en 恒为 true）。 */
  static isEnabled(code: string, enabled: string[]): boolean {
    return enabled.indexOf(AyakaleafLanguages.normalize(code)) >= 0;
  }

  /** 语言是否在内置表里（用于拒绝设置页传入的未知代码）。 */
  static isSupported(code: string): boolean {
    if (code === undefined || code === null) return false;
    const lowered: string = code.trim().toLowerCase();
    if (lowered === 'zh') return true; // 旧值兼容（normalize 会归一成 zh-CN）
    for (const lang of AYAKALEAF_LANGUAGES) {
      if (lang.code.toLowerCase() === lowered) return true;
    }
    return false;
  }

  /** 语言的自称（页脚选择器展示用）；未知代码回落 `English`。 */
  static nativeName(code: string): string {
    const normalized: string = AyakaleafLanguages.normalize(code);
    for (const lang of AYAKALEAF_LANGUAGES) {
      if (lang.code === normalized) return lang.nativeName;
    }
    return 'English';
  }

  /**
   * 映射 JSON 里的子域键。
   *
   * `en → www`、`zh-CN → zh` 是历史约定（参考实现一直这么写，升级后容器配置
   * 不会无谓变化）；其余语言用自身代码。这个键只是 Overleaf 内部字典的 key，
   * 与 DNS 无关——我们所有语言都在同一个 hostname 的不同端口上。
   */
  static subdomainKey(code: string): string {
    const normalized: string = AyakaleafLanguages.normalize(code);
    if (normalized === 'en') return 'www';
    if (normalized === 'zh-CN') return 'zh';
    return normalized;
  }

  /**
   * 构造 `OVERLEAF_LANG_DOMAIN_MAPPING` 的 JSON 文本。
   *
   * `url` 里的 host **必须**与浏览器实际访问时发出的 Host 头（含端口）完全一致，
   * 否则 `availableHosts` 匹配不上，界面会静默回退到默认语言——这是「语言选项
   * 点了没反应」最常见的原因。
   *
   * 局域网开放时额外登记一组 `-local` 的 hide 条目：页脚语言选择器展示的是
   * 可分享的局域网地址（队友点了也能用），而本机经 `localhost` 访问仍要能识别
   * 语言。hide 让它不出现在选择器里，只用于识别。
   */
  static mappingJson(host: string, sitePort: number, enabled: string[], lanOpen: boolean): string {
    const entries: string[] = [];
    const localEntries: string[] = [];
    const safeHost: string = host.trim().length > 0 ? host.trim() : 'localhost';
    for (let i = 0; i < enabled.length; i++) {
      const code: string = enabled[i];
      const port: number = sitePort + i;
      const key: string = AyakaleafLanguages.subdomainKey(code);
      entries.push(`"${key}":{"lngCode":"${code}","url":"http://${safeHost}:${port}"}`);
      if (lanOpen && safeHost !== 'localhost') {
        localEntries.push(
          `"${key}-local":{"lngCode":"${code}","url":"http://localhost:${port}","hide":true}`);
      }
    }
    return `{${entries.concat(localEntries).join(',')}}`;
  }

  /** 工作台按语言偏好打开时用的地址；未启用/未知语言回落主端口。 */
  static urlFor(code: string, host: string, sitePort: number, enabled: string[]): string {
    const safeHost: string = host.trim().length > 0 ? host.trim() : 'localhost';
    return `http://${safeHost}:${AyakaleafLanguages.portOf(code, enabled, sitePort)}`;
  }
}
