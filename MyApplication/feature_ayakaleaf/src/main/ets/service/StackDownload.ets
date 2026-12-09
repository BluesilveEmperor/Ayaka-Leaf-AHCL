/**
 * StackDownload.ets — 服务栈分发包的在线下载通道。
 *
 * 为什么由**应用**下载而不是让 VM 里的 Agent 下载：
 *   1. 应用侧有现成的原生下载引擎（多源、Range 断点续传、并发、重试），VM 里没有；
 *   2. 下载结果直接落到共享文件夹的 incoming/，VM 侧读同一份文件，不需要再传一次；
 *   3. 首次安装时 VM 里可能连 node 都没有（见 install.sh 的鸡生蛋处理），
 *      让它在那种状态下再实现一套可靠的下载器不现实。
 * 所以「下载」归应用，「解压/校验/装」归 Agent，两者只通过 incoming/ 交接。
 *
 * 断点续传的实际语义：底层是按 localPath 落盘的，中途失败后重新发起会命中已下载
 * 的分段（原生按 Range 校验已写部分）。但任务表不跨进程持久化——应用被杀掉后
 * 需要用户重新点一次「下载」，已写的字节不会白费。
 */
import { http } from '@kit.NetworkKit';
import { AppLogger, LOG_DOMAIN_AYAKALEAF, ensureDirSync,
  DownloadManager, DownloadFileSpec, DownloadTaskSpec, DownloadTaskView } from 'commons';
import { ShareChannel } from '../engine/ShareChannel';
import { StackManifest, StackManifestData, StackManifestResult, StackVerifyResult } from './StackManifest';

const TAG: string = 'StackDownload';

/** 清单拉取的长度上限：清单是纯文本，超过这个量级说明拿到的不是清单。 */
const MANIFEST_MAX_BYTES: number = 512 * 1024;

/** 下载进度快照。字段刻意与 UI 需要的完全一致，避免页面再算一遍。 */
export interface StackProgress {
  /** 当前阶段文案，可直接展示。 */
  phase: string;
  filesDone: number;
  filesTotal: number;
  bytesDone: number;
  bytesTotal: number;
  /** 0..1；bytesTotal 未知时为 -1，UI 应显示不确定进度。 */
  progress: number;
  speedBps: number;
}

export type StackProgressListener = (p: StackProgress) => void;

/** 下载 + 校验的最终结果。 */
export interface StackPrepareResult {
  ok: boolean;
  reason: string;
  manifest: StackManifestData | null;
  /** 本次真正下载的文件数（0 表示全部已就绪，直接可用）。 */
  downloaded: number;
}

export class StackDownload {
  /**
   * 拉取并解析清单。
   *
   * 用系统 http 而不是下载引擎：清单很小、只需一次请求、还要立刻拿到原文做结构校验。
   * 走下载引擎反而要处理落盘与任务生命周期，得不偿失。
   */
  static async fetchManifest(url: string): Promise<StackManifestResult> {
    const trimmed: string = url !== undefined && url !== null ? url.trim() : '';
    if (trimmed.length === 0) {
      return { ok: false, manifest: null, reason: '清单地址为空（请检查设置或分发配置）' };
    }
    const request = http.createHttp();
    try {
      const response: http.HttpResponse = await request.request(trimmed, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: 15000,
        readTimeout: 30000,
        header: { 'Accept': 'application/json' } as Record<string, string>,
      });
      if (response.responseCode !== 200) {
        return { ok: false, manifest: null, reason: `清单下载失败（HTTP ${response.responseCode}）` };
      }
      const body: string = typeof response.result === 'string' ? response.result : '';
      if (body.length > MANIFEST_MAX_BYTES) {
        return { ok: false, manifest: null, reason: '清单体积异常，可能不是有效的清单文件' };
      }
      return StackManifest.parse(body);
    } catch (e) {
      AppLogger.warn(TAG, '清单拉取失败', e as Object, LOG_DOMAIN_AYAKALEAF);
      return { ok: false, manifest: null, reason: StackDownload.describeNetworkError(e) };
    } finally {
      request.destroy();
    }
  }

  /**
   * 确保 incoming/ 里已备齐清单要求的全部文件：缺什么下什么，下完复核摘要。
   *
   * @param channel 共享通道（提供 incoming/ 路径）
   * @param manifestUrl 清单地址
   * @param expectedVariant 应用侧所选的 stack 变体（full/cn/hs）：清单 variant 与它
   *        不符时立即中止——错配的包下载几百 MB 后仍会被 Agent 拦下，提前报省时省流量。
   * @param listener 进度回调，可为 null
   */
  static async prepare(channel: ShareChannel, manifestUrl: string, expectedVariant: string,
    listener: StackProgressListener | null): Promise<StackPrepareResult> {
    StackDownload.emit(listener, StackDownload.simple('正在获取分发清单'));

    const fetched: StackManifestResult = await StackDownload.fetchManifest(manifestUrl);
    if (!fetched.ok || fetched.manifest === null) {
      return { ok: false, reason: fetched.reason, manifest: null, downloaded: 0 };
    }
    const manifest: StackManifestData = fetched.manifest;

    if (!StackManifest.amclSatisfied(manifest)) {
      return {
        ok: false, reason: StackManifest.amclRequirementText(manifest), manifest, downloaded: 0
      };
    }

    // 变体错配拦截（US-J / FR-052）：宁可现在报，不下完再被 Agent 拒。
    if (!StackManifest.variantMatches(manifest, expectedVariant)) {
      return {
        ok: false, reason: StackManifest.variantMismatchText(manifest, expectedVariant),
        manifest, downloaded: 0
      };
    }

    ensureDirSync(channel.incomingDir());
    const names: string[] = StackManifest.expectedFiles(manifest);
    if (names.length === 0) {
      return { ok: false, reason: '清单里没有任何可下载的文件', manifest, downloaded: 0 };
    }

    // 先按摘要判断谁已经就绪：避免每次重装都重下几百 MB。
    const pending: string[] = [];
    for (const name of names) {
      if (!StackDownload.isReady(channel, manifest, name)) pending.push(name);
    }
    if (pending.length === 0) {
      const verified: StackVerifyResult = StackManifest.verifyIncoming(channel, manifest);
      if (!verified.ok) {
        return {
          ok: false, reason: `文件校验未通过：${verified.failures.join('；')}`, manifest, downloaded: 0
        };
      }
      // 清单最后落盘：incoming/manifest.json 的存在即代表「这批文件是齐的」，
      // install.sh 与 Agent 都靠它判断该装哪个版本。
      StackDownload.publishManifest(channel, manifest);
      return { ok: true, reason: '', manifest, downloaded: 0 };
    }

    // 地址缺失要提前报：让用户看到「清单没给地址」，而不是看它一个个 404。
    const specs: DownloadFileSpec[] = [];
    for (const name of pending) {
      const url: string = StackManifest.urlFor(manifest, name);
      if (url.length === 0) {
        return { ok: false, reason: `清单未提供 ${name} 的下载地址`, manifest, downloaded: 0 };
      }
      specs.push(StackDownload.buildSpec(channel, manifest, name, url));
    }

    StackDownload.emit(listener, {
      phase: `正在下载服务栈（${specs.length} 个文件）`,
      filesDone: 0, filesTotal: specs.length, bytesDone: 0, bytesTotal: 0, progress: 0, speedBps: 0
    });

    try {
      const taskSpec: DownloadTaskSpec = {
        name: `ayakaleaf-stack-${manifest.stackVersion}`,
        files: specs,
        shareFiles: false,
      };
      const view: DownloadTaskView = await DownloadManager.instance().createAndWait(taskSpec,
        (v: DownloadTaskView): void => {
          StackDownload.emit(listener, {
            phase: `正在下载服务栈（${v.currentFile !== '' ? v.currentFile : '准备中'}）`,
            filesDone: v.filesDone,
            filesTotal: v.filesTotal > 0 ? v.filesTotal : specs.length,
            bytesDone: v.bytesDone,
            bytesTotal: v.bytesTotal,
            progress: v.bytesTotal > 0 ? v.bytesDone / v.bytesTotal : -1,
            speedBps: v.speedBps,
          });
        });
      if (!view.success) {
        return {
          ok: false,
          reason: StackDownload.describeDownloadFailure(view),
          manifest, downloaded: 0
        };
      }
    } catch (e) {
      AppLogger.error(TAG, '服务栈下载失败', e as Object, LOG_DOMAIN_AYAKALEAF);
      return { ok: false, reason: StackDownload.describeDownloadError(e), manifest, downloaded: 0 };
    }

    // 下载完不代表文件对：共享文件夹可能空间不足写出零头，或有中间的代理改写了内容。
    StackDownload.emit(listener, StackDownload.simple('正在校验文件完整性'));
    const verified: StackVerifyResult = StackManifest.verifyIncoming(channel, manifest);
    if (!verified.ok) {
      return {
        ok: false,
        reason: `下载完成但校验未通过：${verified.failures.join('；')}`,
        manifest, downloaded: pending.length
      };
    }
    StackDownload.publishManifest(channel, manifest);
    StackDownload.emit(listener, {
      phase: '服务栈已就绪',
      filesDone: specs.length, filesTotal: specs.length,
      bytesDone: 1, bytesTotal: 1, progress: 1, speedBps: 0
    });
    return { ok: true, reason: '', manifest, downloaded: pending.length };
  }

  /**
   * 把清单落到 incoming/manifest.json。
   *
   * 这是应用与 VM 之间「装哪个版本」的交接点：Agent 的 loadManifest() 会优先读它，
   * 于是 VM 侧不必联网取清单，离线/在线两条渠道收敛成同一条路径。
   * 只在校验通过后调用——这个文件存在就等于「incoming/ 里那批文件是可用的」。
   */
  private static publishManifest(channel: ShareChannel, manifest: StackManifestData): void {
    try {
      channel.writeIncomingFile('manifest.json', JSON.stringify(manifest, null, 2));
    } catch (e) {
      AppLogger.warn(TAG, '写 incoming/manifest.json 失败', e as Object, LOG_DOMAIN_AYAKALEAF);
    }
  }

  /** 该文件是否已存在且摘要与清单一致。没给摘要的条目退化为「文件存在且非空」。 */
  private static isReady(channel: ShareChannel, manifest: StackManifestData, name: string): boolean {
    try {
      const path: string = `${channel.incomingDir()}/${name}`;
      const size: number = ShareChannel.fileSize(path);
      if (size <= 0) return false;
      const expected: string = StackManifest.digestOf(manifest, name);
      if (expected.length === 0) return true;
      return ShareChannel.sha256File(path) === expected;
    } catch (_) {
      return false;
    }
  }

  private static buildSpec(channel: ShareChannel, manifest: StackManifestData, name: string,
    url: string): DownloadFileSpec {
    const spec: DownloadFileSpec = {
      localPath: `${channel.incomingDir()}/${name}`,
      urls: [url],
      // 可信根限制在 incoming/ 内：清单来自网络，绝不能让它的 path 把文件写到别处。
      allowedRoot: channel.incomingDir(),
    };
    const expected: string = StackManifest.digestOf(manifest, name);
    if (expected.length > 0 && manifest.artifacts !== undefined) {
      for (const item of manifest.artifacts) {
        if (item.path === name && item.size !== undefined && item.size > 0) {
          spec.check = { size: item.size };
          break;
        }
      }
    }
    return spec;
  }

  private static simple(phase: string): StackProgress {
    return { phase, filesDone: 0, filesTotal: 0, bytesDone: 0, bytesTotal: 0, progress: -1, speedBps: 0 };
  }

  private static emit(listener: StackProgressListener | null, p: StackProgress): void {
    if (listener !== null) listener(p);
  }

  /** 下载引擎的失败信息 → 可直接展示的中文。 */
  private static describeDownloadFailure(view: DownloadTaskView): string {
    const detail: string = view.errorMessage !== undefined && view.errorMessage !== null ? view.errorMessage : '';
    if (view.failedFiles.length > 0) {
      const names: string[] = [];
      for (const file of view.failedFiles) {
        if (names.length < 3) names.push(file.basename);
      }
      const suffix: string = view.failedFiles.length > names.length ? ` 等 ${view.failedFiles.length} 个文件` : '';
      return `下载失败：${names.join('、')}${suffix}${detail.length > 0 ? `（${detail}）` : ''}`;
    }
    return detail.length > 0 ? `下载失败：${detail}` : '下载失败（未知原因）';
  }

  /** 区分「引擎没就绪」与「网络不通」：两者用户要做的事完全不同。 */
  private static describeDownloadError(e: Object | null): string {
    const err = e as Error;
    const message: string = err !== null && err !== undefined && err.message !== undefined ? err.message : '';
    if (message.indexOf('native') >= 0 || message.indexOf('engine') >= 0 || message.indexOf('未初始化') >= 0) {
      return '下载引擎未就绪，请重启应用后重试';
    }
    if (message.indexOf('ENOSPC') >= 0 || message.indexOf('No space') >= 0) {
      return '存储空间不足，请清理共享文件夹所在磁盘后重试';
    }
    return StackDownload.describeNetworkError(e);
  }

  /** 网络类错误的统一话术。VM 侧的联网由 install.sh 自己报，这里只管应用侧下载。 */
  private static describeNetworkError(e: Object | null): string {
    const err = e as Error;
    const message: string = err !== null && err !== undefined && err.message !== undefined ? err.message : '';
    if (message.indexOf('timeout') >= 0 || message.indexOf('Timeout') >= 0 || message.indexOf('2300028') >= 0) {
      return '连接超时，请检查网络后重试';
    }
    if (message.indexOf('2300006') >= 0 || message.indexOf('resolve') >= 0 || message.indexOf('Could not resolve') >= 0) {
      return '域名解析失败，请检查网络或代理设置';
    }
    return message.length > 0 ? `网络请求失败：${message}` : '网络请求失败';
  }
}
