/**
 * FileUtils.ets — 文件操作工具
 */

import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

/**
 * 幂等递归建目录：目录已存在 = 成功；路径被非目录占用 = 抛错。
 *
 * ⚠️ 背景（2026-07-28 真机定位，JDK 下载点击即失败）：
 *   `fs.mkdirSync(path, true)` 的 recursion **只作用于中间层级**，当【目标目录本身】
 *   已存在时仍抛 EEXIST（"File exists"）。项目里 30+ 处调用点全都靠
 *   `catch (e) { /* exists *\/ }` 吞掉，唯独 JdkInstaller 直接 rethrow，于是
 *   `filesDir/jdk` 一旦存在（任何装过一次 JDK 的设备都存在），第二次下载任何版本的 JDK
 *   都会在**下载开始之前**以 "下载失败: File exists" 终止，UI 无任何进度。
 *
 * 收敛成本函数的意义：
 *   - 语义单一事实源，避免各调用点 catch 语义漂移（有的吞、有的抛）
 *   - 仍然把真错误暴露出来：权限不足 / 磁盘满 / 路径被普通文件占用
 *   - stat→mkdir 之间的并发竞争按"已成为目录即成功"处理（多任务并发建同一父目录）
 */
export function ensureDirSync(dirPath: string): void {
  if (dirPath.length === 0) throw new Error('ensureDirSync: 目录路径为空');
  if (isExistingDirectory(dirPath)) return;
  // 路径存在但不是目录（普通文件 / 链接）：不能静默当成功，否则后续写入会以更难懂的错误失败。
  if (pathExists(dirPath)) throw new Error('ensureDirSync: 路径已被非目录占用: ' + dirPath);
  try {
    fs.mkdirSync(dirPath, true);
  } catch (e) {
    // 竞争或 EEXIST：只要现在已经是目录就算成功，否则把原始错误抛给调用方。
    if (isExistingDirectory(dirPath)) return;
    throw e as Error;
  }
}

/** 路径是否为已存在的目录。不存在 / 不是目录都返回 false，不抛错。 */
function isExistingDirectory(path: string): boolean {
  try { return fs.statSync(path).isDirectory(); } catch (e) { return false; }
}

/** 路径是否已存在（任意类型：文件 / 目录 / 链接）。不抛错。 */
function pathExists(path: string): boolean {
  try { fs.statSync(path); return true; } catch (e) { return false; }
}

/**
 * 递归删除目录
 */
export function removeDirRecursive(dirPath: string): void {
  try {
    let files = fs.listFileSync(dirPath)
    for (let file of files) {
      let fullPath = dirPath + '/' + file
      try {
        // lstatSync 不跟随符号链接：若用 statSync，指向目录的 symlink 会被判为目录并递归删除
        // 链接目标（可能在 dirPath 之外）。清理解压出的不可信内容时这会造成越界删除。
        let stat = fs.lstatSync(fullPath)
        if (stat.isSymbolicLink()) {
          fs.unlinkSync(fullPath)
        } else if (stat.isDirectory()) {
          removeDirRecursive(fullPath)
        } else {
          fs.unlinkSync(fullPath)
        }
      } catch (e) {
        // 忽略单个文件删除失败
      }
    }
    fs.rmdirSync(dirPath)
  } catch (e) {
    // 忽略
  }
}

/**
 * 同步写文本文件（覆盖模式 / RW + CREATE + TRUNC）。
 *
 * 所有写 .json / 文本的场景都应改用此函数。
 *
 * 失败时抛原生异常（fs / 文件系统层），调用方按需 try/catch。
 *
 * 2026-05-23 ArkTS 严格模式：fs.openSync / writeSync / closeSync 都会报
 * 'Function may throw'。包外层 try-catch + hilog + rethrow 保持原行为，
 * 只是多了一行可观测性日志。
 */
export function writeTextFile(path: string, content: string): void {
  let file: fs.File | null = null;
  try {
    file = fs.openSync(path, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
    fs.writeSync(file.fd, content);
  } catch (e) {
    hilog.warn(0x0000, 'FileUtils', 'writeTextFile %{public}s failed: %{public}s',
      path, (e as Error).message);
    throw e as Error;
  } finally {
    if (file) {
      try { fs.closeSync(file); } catch (_) { /* ignore close error */ }
    }
  }
}
