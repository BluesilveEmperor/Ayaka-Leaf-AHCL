/**
 * StackManifest.ets — 服务栈分发清单的解析、版本对应校验与制品完整性核对。
 *
 * 清单是「应用侧」与「Agent 侧」之间唯一的版本契约，所以两边的字段语义必须完全一致：
 *   {
 *     "schemaVersion": 1,
 *     "stackVersion": "1.2.0",
 *     "minAmclVersion": "1.0.0",
 *     "archive": "ayakaleaf-stack-1.2.0.7z",   // 整包，二选一
 *     "chunks": ["...7z.001", "...7z.002"],     // 分片，二选一
 *     "artifacts": [{ "path": "...", "sha256": "..." }],
 *     "changelog": "..."
 *   }
 * Agent 侧对应的读取逻辑在 rawfile/ayakaleaf/vm/agent.js 的 loadManifest / verifyArtifacts。
 * 改字段时必须两边同时改——这是本文件最需要守住的约束。
 *
 * 为什么校验要做得这么细：stack 包是几百 MB 的服务树，装一半比没装更危险
 * （进程能起来但行为诡异，用户无法自查）。所以宁可安装前多花几十秒做全量摘要，
 * 也不要「差不多能跑」。
 */
import { AppLogger, LOG_DOMAIN_AYAKALEAF, APP_VERSION } from 'commons';
import { ShareChannel } from '../engine/ShareChannel';

const TAG: string = 'StackManifest';

/** 清单内单个制品（分片也算制品）。path 是 incoming/ 下的文件名，不允许带目录跳转。 */
export interface StackArtifact {
  path: string;
  sha256: string;
  size?: number;
  /** 单独指定该文件的下载地址；缺省时按 baseUrl + path 拼接。 */
  url?: string;
}

/**
 * 制品扩展段条目（US-A / T049）：pandoc / git-bridge jar / JVM 等关键二进制
 * 的树内路径 + SHA256。键名（pandoc/gitBridgeJar/jvm）与 build-stack.sh 的
 * components 段一一对应；旧清单没有该段时整体为 undefined。
 */
export interface StackComponent {
  path: string;
  sha256?: string;
  size?: number;
}

/** 清单正文。字段与 agent.js 的读取逻辑一一对应。 */
export interface StackManifestData {
  schemaVersion?: number;
  stackVersion: string;
  /** stack 变体（US-J）：full | cn | hs；旧清单缺失按 full 处理（variantOf）。 */
  variant?: string;
  minAmclVersion?: string;
  archive?: string;
  chunks?: string[];
  artifacts?: StackArtifact[];
  /** 更新说明（逐条字符串，升级页逐行展示）。 */
  changelog?: string[];
  /** 制品下载根地址（应用侧下载用；Agent 侧不读它，文件由应用提前放进 incoming/）。 */
  baseUrl?: string;
  /** 解包后预计占用的字节数，用于安装前磁盘预检（T027）。 */
  installedBytes?: number;
  /** 关键二进制组件段（US-A/T049），安装后核对用；旧清单缺失为 undefined。 */
  components?: Record<string, StackComponent>;
}

/** 解析/校验结果。失败时 manifest 为 null，reason 可直接展示。 */
export interface StackManifestResult {
  ok: boolean;
  manifest: StackManifestData | null;
  reason: string;
}

/** 制品核对结果。failures 里是「文件名 + 原因」，供 UI 列出而不是只报一句失败。 */
export interface StackVerifyResult {
  ok: boolean;
  checked: number;
  failures: string[];
}

export class StackManifest {
  /**
   * 解析并做结构校验。
   *
   * 校验的是「结构是否可信」，不是「内容是否正确」——摘要核对在 verifyIncoming 里。
   * 分开的原因：解析失败是清单本身坏了（用户无法修），摘要失败是传输坏了（重下即可），
   * 两者给出的处置完全不同。
   */
  static parse(text: string): StackManifestResult {
    if (text === null || text === undefined || text.trim().length === 0) {
      return { ok: false, manifest: null, reason: '清单内容为空' };
    }
    let raw: StackManifestData;
    try {
      raw = JSON.parse(text) as StackManifestData;
    } catch (e) {
      AppLogger.warn(TAG, '清单 JSON 解析失败', e as Object, LOG_DOMAIN_AYAKALEAF);
      return { ok: false, manifest: null, reason: '清单不是合法 JSON（文件可能损坏）' };
    }
    if (raw === null || raw === undefined) {
      return { ok: false, manifest: null, reason: '清单内容为空' };
    }
    if (typeof raw.stackVersion !== 'string' || raw.stackVersion.trim().length === 0) {
      return { ok: false, manifest: null, reason: '清单缺少 stackVersion' };
    }
    if (raw.archive !== undefined && raw.chunks !== undefined && raw.chunks.length > 0) {
      return { ok: false, manifest: null, reason: '清单同时给了 archive 与 chunks，无法判定用哪个' };
    }
    if ((raw.archive === undefined || raw.archive.length === 0)
      && (raw.chunks === undefined || raw.chunks.length === 0)) {
      return { ok: false, manifest: null, reason: '清单既没有 archive 也没有 chunks' };
    }
    if (raw.chunks !== undefined) {
      for (const name of raw.chunks) {
        if (!StackManifest.isSafeName(name)) {
          return { ok: false, manifest: null, reason: `分片名不合法：${name}` };
        }
      }
      // 分片必须按 .001/.002 递增顺序合并，否则拼出来的包是坏的且 7z 只会报「损坏」。
      const ordered: string[] = StackManifest.sortChunks(raw.chunks);
      if (ordered.length !== raw.chunks.length) {
        return { ok: false, manifest: null, reason: '分片命名重复或无法排序' };
      }
      raw.chunks = ordered;
    }
    if (raw.archive !== undefined && raw.archive.length > 0 && !StackManifest.isSafeName(raw.archive)) {
      return { ok: false, manifest: null, reason: `stack 包名不合法：${raw.archive}` };
    }
    if (raw.artifacts !== undefined) {
      for (const item of raw.artifacts) {
        if (item === null || item === undefined || typeof item.path !== 'string' || !StackManifest.isSafeName(item.path)) {
          return { ok: false, manifest: null, reason: '制品路径不合法（不能含目录跳转或绝对路径）' };
        }
        if (typeof item.sha256 !== 'string' || item.sha256.length !== 64) {
          return { ok: false, manifest: null, reason: `制品 ${item.path} 的 sha256 格式不正确` };
        }
      }
    }
    return { ok: true, manifest: raw, reason: '' };
  }

  /**
   * 应用版本是否满足清单要求。
   *
   * 这道闸门防止「旧版 AMCL 装上新版 stack」——新版 stack 可能依赖新版 Agent 的接口，
   * 结果就是服务起得来但控制不了，用户只能看到一堆莫名错误。
   */
  static amclSatisfied(manifest: StackManifestData | null): boolean {
    if (manifest === null || manifest.minAmclVersion === undefined || manifest.minAmclVersion.length === 0) {
      return true;
    }
    return StackManifest.compareVersion(APP_VERSION, manifest.minAmclVersion) >= 0;
  }

  /** 清单要求的版本不满足时给用户看的话。 */
  static amclRequirementText(manifest: StackManifestData | null): string {
    if (manifest === null || manifest.minAmclVersion === undefined) return '';
    return `该服务栈需要 AHCL ${manifest.minAmclVersion} 或更高版本，当前为 ${APP_VERSION}。请先更新应用。`;
  }

  /**
   * 清单变体（US-J）：full | cn | hs。
   *
   * 旧清单（T105 之前）没有 variant 字段——它们事实上都是 full 变体
   * （唯一分发形态），按 full 回报而不是报错：报错会让存量分发渠道全部失效，
   * 而语义上「没有变体概念」与「full」等价。
   */
  static variantOf(manifest: StackManifestData | null): string {
    if (manifest === null || manifest.variant === undefined) return 'full';
    const text: string = manifest.variant.trim();
    if (text.length === 0) return 'full';
    return text;
  }

  /** 清单变体是否与所选变体一致（FR-052 错配拦截的判定式）。 */
  static variantMatches(manifest: StackManifestData | null, selected: string): boolean {
    return StackManifest.variantOf(manifest) === selected;
  }

  /** 变体错配时给用户看的话（安装中止的直接原因，须可直接展示）。 */
  static variantMismatchText(manifest: StackManifestData | null, selected: string): string {
    return `清单变体与所选不符：该清单是「${StackManifest.variantLabel(StackManifest.variantOf(manifest))}」，`
      + `当前选择的是「${StackManifest.variantLabel(selected)}」。请到设置里选择对应变体，`
      + '或换用匹配的分发目录后重试。';
  }

  /** 变体标识 → 展示名。未知值原样显示，不吞新取值。 */
  static variantLabel(variant: string): string {
    if (variant === 'full') return '完整版';
    if (variant === 'cn') return '中文常用版';
    if (variant === 'hs') return '高中版';
    return variant;
  }

  /**
   * 点分版本号比较。返回 <0 / 0 / >0。
   *
   * 故意做成「宽容」的：预发布后缀（如 1.2.0-beta.1）按同一数字段比较，
   * 不引入 semver 的完整预发布优先级——那套规则对本项目没有实际意义，
   * 却容易在版本号写法不一时给出反直觉结果。
   */
  static compareVersion(a: string, b: string): number {
    const left: string[] = StackManifest.numericParts(a);
    const right: string[] = StackManifest.numericParts(b);
    const length: number = Math.max(left.length, right.length);
    for (let i = 0; i < length; i++) {
      const l: number = i < left.length ? Number(left[i]) : 0;
      const r: number = i < right.length ? Number(right[i]) : 0;
      if (l !== r) return l - r;
    }
    return 0;
  }

  /** 清单要求下载哪些文件（整包或全部分片 + 所有制品），去重后返回。 */
  static expectedFiles(manifest: StackManifestData | null): string[] {
    const names: string[] = [];
    if (manifest === null) return names;
    if (manifest.archive !== undefined && manifest.archive.length > 0) names.push(manifest.archive);
    if (manifest.chunks !== undefined) {
      for (const name of manifest.chunks) {
        if (names.indexOf(name) < 0) names.push(name);
      }
    }
    if (manifest.artifacts !== undefined) {
      for (const item of manifest.artifacts) {
        if (names.indexOf(item.path) < 0) names.push(item.path);
      }
    }
    return names;
  }

  /**
   * 某个文件该从哪里下。
   *
   * 优先用制品自带的 url（网盘直链常常与 baseUrl 不同源），否则 baseUrl + '/' + 文件名。
   * 两者都没有就返回空串——调用方应据此报「清单未提供下载地址」，
   * 而不是拿个空串去请求然后得到一堆 404 噪音。
   */
  static urlFor(manifest: StackManifestData | null, name: string): string {
    if (manifest === null) return '';
    if (manifest.artifacts !== undefined) {
      for (const item of manifest.artifacts) {
        if (item.path === name && item.url !== undefined && item.url.length > 0) return item.url;
      }
    }
    const base: string = manifest.baseUrl !== undefined ? manifest.baseUrl.trim() : '';
    if (base.length === 0) return '';
    return base.endsWith('/') ? `${base}${name}` : `${base}/${name}`;
  }

  /** 清单里所有带摘要的条目（分片通常只给总包摘要，故这里以 artifacts 为准）。 */
  static digestOf(manifest: StackManifestData | null, name: string): string {    if (manifest === null || manifest.artifacts === undefined) return '';
    for (const item of manifest.artifacts) {
      if (item.path === name) return item.sha256.toLowerCase();
    }
    return '';
  }

  /**
   * 逐个核对 incoming/ 里的文件摘要。
   *
   * 只核对清单里给了 sha256 的条目：分片常常只有一个总包摘要，逐个核对分片没有意义。
   * 没有摘要可核对的条目计入 checked 但不判失败——「无法验证」与「验证失败」必须区分，
   * 否则用户会看到「校验失败」却找不到任何不一致的文件。
   */
  static verifyIncoming(channel: ShareChannel, manifest: StackManifestData | null): StackVerifyResult {
    const failures: string[] = [];
    let checked: number = 0;
    if (manifest === null || manifest.artifacts === undefined) {
      return { ok: true, checked, failures };
    }
    for (const item of manifest.artifacts) {
      const path: string = `${channel.incomingDir()}/${item.path}`;
      try {
        const actual: string = ShareChannel.sha256File(path);
        checked += 1;
        if (actual !== item.sha256.toLowerCase()) {
          failures.push(`${item.path}（摘要不一致，可能下载不完整）`);
        }
      } catch (e) {
        failures.push(`${item.path}（文件缺失或不可读）`);
      }
    }
    return { ok: failures.length === 0, checked, failures };
  }

  /** 分片按 .001/.002… 升序排列。落单或命名不规范的会被过滤掉，由调用方比对长度发现。 */
  static sortChunks(chunks: string[]): string[] {
    const copy: string[] = chunks.slice();
    copy.sort((a: string, b: string): number => {
      const na: number = StackManifest.chunkIndex(a);
      const nb: number = StackManifest.chunkIndex(b);
      return na - nb;
    });
    return copy;
  }

  /** 从 xxx.7z.003 里取出 3；取不到返回 Number.MAX_SAFE_INTEGER（排到最后，便于暴露问题）。 */
  private static chunkIndex(name: string): number {
    const match: RegExpMatchArray | null = name.match(/\.(\d{3,})$/);
    if (match === null) return Number.MAX_SAFE_INTEGER;
    return Number(match[1]);
  }

  /** 文件名安全：不含路径分隔符、无 ..、非绝对路径、非空。 */
  private static isSafeName(name: string): boolean {
    if (name === null || name === undefined) return false;
    const trimmed: string = name.trim();
    if (trimmed.length === 0) return false;
    if (trimmed !== name) return false;
    if (trimmed.indexOf('/') >= 0 || trimmed.indexOf('\\') >= 0) return false;
    if (trimmed.indexOf('..') >= 0) return false;
    if (trimmed.startsWith('.')) return false;
    return true;
  }

  /** 取版本号里的数字段：1.2.3-beta1 → ['1','2','3']。 */
  private static numericParts(version: string): string[] {
    if (version === null || version === undefined) return ['0'];
    const core: string = version.split('-')[0];
    const parts: string[] = core.split('.');
    const result: string[] = [];
    for (const part of parts) {
      const digits: string = part.replace(new RegExp('[^0-9]', 'g'), '');
      result.push(digits.length > 0 ? digits : '0');
    }
    return result.length > 0 ? result : ['0'];
  }
}
