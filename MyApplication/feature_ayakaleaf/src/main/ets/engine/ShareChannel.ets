/**
 * ShareChannel.ets — AMCL ↔ 融合开发引擎之间唯一的文件通道。
 *
 * 为什么必须有它：应用沙箱不能执行宿主命令（`loh`），也不能访问引擎内部文件系统；
 * 融合引擎的虚机 IP 又是 NAT 动态分配。共享文件夹因此同时承担三件事：
 *   1. 下发引导件（install.sh / agent.js / nginx 配置）——用户只需在引擎内跑一条命令；
 *   2. 承载 endpoint.json 心跳，让应用发现「Agent 现在在哪」（见 EndpointDiscovery）；
 *   3. 大文件双向搬运：离线 stack 投放（incoming/）与备份导出（backups/）。
 *
 * 路径约定（唯一来源是 commons/Constants.ets 的 AYAKALEAF_* 常量）：
 *   <Download>/com.overleaf.ahcl.huawei.com/ayakaleaf-share/{bootstrap,incoming,backups}
 * 外层用**包名**而不是 "AMCL"：这是 GameStorage 的既有约定（文件管理器会把
 * `Download/<包名>` 识别为已安装应用并显示 AMCL 图标），改回旧名会让两个模块
 * 指向不同目录，共享文件夹直接失效。
 *
 * 边界：本类只管「共享文件夹这一侧」。引擎侧是否真的挂载了它，应用无法自证，
 * 只能靠 endpoint.json 心跳推断——探活语义因此放在 EndpointDiscovery。
 */
import { fileIo as fs } from '@kit.CoreFileKit';
import { Environment } from '@kit.CoreFileKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import {
  AppLogger, AtomicFileWriter, ensureDirSync,
  AYAKALEAF_EXTERNAL_APP_FOLDER, AYAKALEAF_SHARE_DIR_NAME, AYAKALEAF_SHARE_BOOTSTRAP_DIR,
  AYAKALEAF_SHARE_INCOMING_DIR, AYAKALEAF_SHARE_BACKUPS_DIR, AYAKALEAF_ENDPOINT_FILE,
  AYAKALEAF_BOOTSTRAP_MANIFEST, APP_VERSION, LOG_DOMAIN_AYAKALEAF
} from 'commons';
import {
  BootstrapManifest, BootstrapManifestEntry, EndpointDescription, ShareFileEntry, ShareProbeResult
} from '../agent/AgentModels';

const TAG: string = 'AyakaleafShare';

/** 探测用的临时文件名；每次覆盖写，避免残留堆积。 */
const PROBE_FILE: string = '.amcl-share-probe';

/** 单次列目录上限：共享文件夹是用户可写的，不能让异常堆积拖垮 UI。 */
const MAX_LIST_ENTRIES: number = 200;

export class ShareChannel {
  private readonly root_: string;

  private constructor(root: string) {
    this.root_ = root;
  }

  /**
   * 解析共享文件夹根。
   *
   * 返回 null 表示本设备拿不到公共 Download 目录（能力缺失）。本特性只在
   * 2in1（含鸿蒙电脑）可用，那里的 Environment 路线是稳定能力；拿不到就是
   * 真不可用，不做静默降级——降级到沙箱目录会让用户和引擎都找不到文件。
   */
  static resolve(): ShareChannel | null {
    let download: string = '';
    try {
      const dir: string = Environment.getUserDownloadDir();
      download = dir !== undefined && dir !== null ? dir : '';
    } catch (e) {
      AppLogger.warn(TAG, 'getUserDownloadDir 不可用，无法定位共享文件夹', e as Object, LOG_DOMAIN_AYAKALEAF);
      return null;
    }
    if (download.length === 0) return null;
    return new ShareChannel(`${download}/${AYAKALEAF_EXTERNAL_APP_FOLDER}/${AYAKALEAF_SHARE_DIR_NAME}`);
  }

  /** 共享文件夹根（应用视角的绝对路径，可直接展示给用户）。 */
  root(): string {
    return this.root_;
  }

  bootstrapDir(): string {
    return `${this.root_}/${AYAKALEAF_SHARE_BOOTSTRAP_DIR}`;
  }

  incomingDir(): string {
    return `${this.root_}/${AYAKALEAF_SHARE_INCOMING_DIR}`;
  }

  backupsDir(): string {
    return `${this.root_}/${AYAKALEAF_SHARE_BACKUPS_DIR}`;
  }

  /**
   * 建立目录骨架。幂等：已存在则什么都不做。
   *
   * 预创建备份/投放目录的意义在于把「用户该往哪放」这件事变成可见事实——
   * 用户在文件管理器里打开共享文件夹就能看到 incoming/ 与 backups/，
   * 不需要记住路径。
   */
  ensureLayout(): void {
    ensureDirSync(this.root_);
    ensureDirSync(this.bootstrapDir());
    ensureDirSync(this.incomingDir());
    ensureDirSync(this.backupsDir());
  }

  /**
   * 读写探测：真写一个文件再读回来比对。
   *
   * 不能只用 fs.access 判断「存在」——共享文件夹的典型故障是**权限或挂载失效**：
   * 目录能列出但写不进去（引擎侧 mount 掉线时就是这样）。所以必须真写一次。
   */
  probe(): ShareProbeResult {
    const probePath: string = `${this.root_}/${PROBE_FILE}`;
    const payload: string = `amcl-share-probe:${Date.now()}`;
    try {
      this.ensureLayout();
      AtomicFileWriter.write(probePath, payload);
      const readBack: string = fs.readTextSync(probePath);
      try {
        fs.unlinkSync(probePath);
      } catch (_) {
        // 清理失败不影响「可读写」结论，只是留个几十字节的垃圾文件。
      }
      if (readBack !== payload) {
        return { ok: false, root: this.root_, reason: '共享文件夹写入后读回内容不一致' };
      }
      return { ok: true, root: this.root_, reason: '' };
    } catch (e) {
      AppLogger.warn(TAG, '共享文件夹读写探测失败', e as Object, LOG_DOMAIN_AYAKALEAF);
      return { ok: false, root: this.root_, reason: ShareChannel.describeError(e) };
    }
  }

  /**
   * 写一个引导件到 bootstrap/，返回其 SHA256 与大小（供清单使用）。
   *
   * 用 AtomicFileWriter 而不是裸写：引导件是用户要在引擎里 `sh install.sh` 执行的，
   * 半截文件会被 shell 解释成别的东西——原子替换保证「要么旧版要么完整新版」。
   */
  writeBootstrapFile(name: string, data: string | Uint8Array): BootstrapManifestEntry {
    if (name.length === 0 || name.indexOf('/') >= 0 || new RegExp('[\\r\\n\\x00]').test(name)) {
      throw new Error(`引导件名无效: ${name}`);
    }
    this.ensureLayout();
    const path: string = `${this.bootstrapDir()}/${name}`;
    AtomicFileWriter.write(path, data);
    const entry: BootstrapManifestEntry = {
      name,
      sha256: ShareChannel.sha256File(path),
      size: typeof data === 'string' ? ShareChannel.utf8Length(data) : data.byteLength
    };
    return entry;
  }

  /** 写引导件清单。必须在所有 writeBootstrapFile 之后调用，否则清单与内容不一致。 */
  writeBootstrapManifest(entries: BootstrapManifestEntry[]): void {
    const manifest: BootstrapManifest = {
      schemaVersion: 1,
      amclVersion: APP_VERSION,
      files: entries
    };
    this.ensureLayout();
    AtomicFileWriter.write(`${this.bootstrapDir()}/${AYAKALEAF_BOOTSTRAP_MANIFEST}`, JSON.stringify(manifest, null, 2));
  }

  /**
   * 往 incoming/ 写一个文件（分发包、清单等）。
   *
   * Agent 侧的 `loadManifest()` 优先读 `incoming/manifest.json`——即使走在线渠道也如此。
   * 所以应用把清单落到这里，就等于「告诉 VM 该装哪个版本」，不需要再让 VM 自己联网取清单。
   */
  writeIncomingFile(name: string, data: string | Uint8Array): void {
    if (name.length === 0 || name.indexOf('/') >= 0 || new RegExp('[\\r\\n\\x00]').test(name)) {
      throw new Error(`文件名无效: ${name}`);
    }
    this.ensureLayout();
    AtomicFileWriter.write(`${this.incomingDir()}/${name}`, data);
  }

  /**
   * 读并解析 endpoint.json。
   *
   * 返回 null 的语义是「没有心跳」而不是「出错」：Agent 未安装、引擎未启动、
   * 共享文件夹未设置都会走到这里，调用方按 EngineOffline 处理即可。真正的
   * 解析失败写入日志——那意味着 Agent 写出了坏 JSON，是另一类问题。
   */
  readEndpoint(): EndpointDescription | null {
    const path: string = `${this.root_}/${AYAKALEAF_ENDPOINT_FILE}`;
    let text: string = '';
    try {
      text = fs.readTextSync(path);
    } catch (_) {
      return null;
    }
    if (text.length === 0) return null;
    try {
      const raw: EndpointDescription = JSON.parse(text) as EndpointDescription;
      if (typeof raw.ip !== 'string' || raw.ip.length === 0) return null;
      if (typeof raw.agentPort !== 'number' || raw.agentPort <= 0) return null;
      return raw;
    } catch (e) {
      AppLogger.warn(TAG, 'endpoint.json 解析失败', e as Object, LOG_DOMAIN_AYAKALEAF);
      return null;
    }
  }

  /** 列举 backups/ 下的归档（按修改时间倒序，最新的在前）。 */
  listBackups(): ShareFileEntry[] {
    return ShareChannel.listFiles(this.backupsDir());
  }

  /** 列举 incoming/ 下待导入的离线 stack 包。 */
  listIncoming(): ShareFileEntry[] {
    return ShareChannel.listFiles(this.incomingDir());
  }

  /** 删除 backups/ 下的指定归档；用户主动清理时调用。 */
  removeBackup(name: string): void {
    if (name.indexOf('/') >= 0 || name.indexOf('..') >= 0) throw new Error('归档名无效');
    fs.unlinkSync(`${this.backupsDir()}/${name}`);
  }

  /** 计算文件 SHA256（小写十六进制）。引导件与归档校验共用。 */
  static sha256File(path: string): string {
    const CHUNK_SIZE: number = 256 * 1024;
    let file: fs.File | null = null;
    try {
      const md = cryptoFramework.createMd('SHA256');
      file = fs.openSync(path, fs.OpenMode.READ_ONLY);
      const buffer: ArrayBuffer = new ArrayBuffer(CHUNK_SIZE);
      while (true) {
        const n: number = fs.readSync(file.fd, buffer);
        if (n <= 0) break;
        const chunk: cryptoFramework.DataBlob = { data: new Uint8Array(buffer, 0, n) };
        md.updateSync(chunk);
      }
      const digest: cryptoFramework.DataBlob = md.digestSync();
      return ShareChannel.toHex(digest.data);
    } finally {
      if (file !== null) {
        try { fs.closeSync(file); } catch (_) { /* 关闭失败不影响摘要结果 */ }
      }
    }
  }

  /** 计算内存字节的 SHA256（小写十六进制）。用于校验「源字节 → 落盘文件」是否完整。 */
  static sha256Bytes(data: Uint8Array): string {
    const md = cryptoFramework.createMd('SHA256');
    const blob: cryptoFramework.DataBlob = { data };
    md.updateSync(blob);
    return ShareChannel.toHex(md.digestSync().data);
  }

  /** 文件字节数。文件不存在或不可读时抛异常——调用方应把它当作「没有这个文件」。 */
  static fileSize(path: string): number {
    const stat: fs.Stat = fs.statSync(path);
    return stat.size;
  }

  /** Uint8Array → 小写十六进制。 */
  static toHex(bytes: Uint8Array): string {
    let hex: string = '';
    for (let i = 0; i < bytes.length; i++) {
      const b: number = bytes[i];
      hex += (b < 16 ? '0' : '') + b.toString(16);
    }
    return hex;
  }

  /** UTF-8 字节长度（不引入 TextEncoder 实例，避免每次写文件都新建对象）。 */
  private static utf8Length(text: string): number {
    let bytes: number = 0;
    for (let i = 0; i < text.length; i++) {
      const code: number = text.charCodeAt(i);
      if (code < 0x80) bytes += 1;
      else if (code < 0x800) bytes += 2;
      else if (code >= 0xD800 && code <= 0xDBFF) { bytes += 4; i++; }
      else bytes += 3;
    }
    return bytes;
  }

  private static listFiles(dir: string): ShareFileEntry[] {
    const result: ShareFileEntry[] = [];
    let names: string[] = [];
    try {
      names = fs.listFileSync(dir);
    } catch (_) {
      // 目录还不存在（首次部署前）不是错误，返回空列表。
      return result;
    }
    for (const name of names) {
      if (name.startsWith('.')) continue;
      if (result.length >= MAX_LIST_ENTRIES) break;
      let size: number = 0;
      let mtimeMs: number = 0;
      try {
        const stat: fs.Stat = fs.statSync(`${dir}/${name}`);
        if (stat.isDirectory()) continue;
        size = stat.size;
        mtimeMs = stat.mtime * 1000;
      } catch (_) {
        // 列举期间被删掉/无权限：跳过这个条目，不让整次列举失败。
        continue;
      }
      result.push({ name, size, mtimeMs });
    }
    result.sort((a: ShareFileEntry, b: ShareFileEntry): number => b.mtimeMs - a.mtimeMs);
    return result;
  }

  /** 把文件系统异常转成可直接展示的中文原因。 */
  private static describeError(e: Object | null): string {
    if (e === null || e === undefined) return '共享文件夹不可用';
    const err = e as Error;
    const message: string = err.message !== undefined ? err.message : '';
    if (message.indexOf('Permission') >= 0 || message.indexOf('EACCES') >= 0) {
      return '共享文件夹不可写（请检查是否已授予文件访问权限）';
    }
    if (message.indexOf('No such file') >= 0 || message.indexOf('ENOENT') >= 0) {
      return '共享文件夹不存在（请先在引擎里设置共享）';
    }
    return message.length > 0 ? `共享文件夹不可用：${message}` : '共享文件夹不可用';
  }
}
