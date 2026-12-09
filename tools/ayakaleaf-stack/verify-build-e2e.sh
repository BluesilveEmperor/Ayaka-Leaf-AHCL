#!/usr/bin/env bash
# verify-build-e2e.sh — build-stack.sh 端到端复验（T063 定稿核对资产）。
#
# 在真实 Linux 用户态（WSL / Linux / 引擎 shell 均可，需 7z + python3 +
# GNU coreutils）用合成服务树把 build-stack.sh 全链路跑一遍：
#   - 三变体（full/cn/hs）多分片：构建 → manifest 字段（变体/分片/artifacts/
#     components/changelog/installedBytes）→ 分片 .sha256 边车 sha256sum -c
#     → 分片合并 7z 解压 → 包内 stack-version.json（stackVersion + variant）
#     → 解包后权限保留；
#   - 单分片用例：7z -v 单卷也产出 .001 编号卷，manifest 只给 chunks——
#     agent.js resolveStackArchive 的 chunks 非空即合并约定（T063 修复点）
#     依赖这个形态，回归测试 test-resolve-archive.mjs 锁定。
#
# 用法（Windows 开发机）：wsl -e bash tools/ayakaleaf-stack/verify-build-e2e.sh
# 用法（Linux）：bash tools/ayakaleaf-stack/verify-build-e2e.sh
# 失败退出码 1；工作目录用 /tmp（一次调用内完成，不跨会话保留）。
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$REPO/tools/ayakaleaf-stack/build-stack.sh"
WORK=/tmp/ayakaleaf-stack-e2e
SRC="$WORK/src"
rm -rf "$WORK"
mkdir -p "$WORK"

# ---- 最小 aarch64 ELF 头（让 file 报 "ELF 64-bit LSB ... ARM aarch64"）----
mkelf() {
  printf '\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\xb7\x00\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x40\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00' > "$1"
  chmod +x "$1"
}

# ---- 合成服务树（满足 build-stack.sh 的全部必填检查）----
mkdir -p "$SRC/runtime/bin" "$SRC/runtime/jvm/bin" "$SRC/services/git-bridge" "$SRC/texlive/bin/aarch64-linux"
for bin in node pandoc mongod redis-server nginx; do mkelf "$SRC/runtime/bin/$bin"; done
mkelf "$SRC/runtime/jvm/bin/java"
mkelf "$SRC/texlive/bin/aarch64-linux/tlmgr"
printf 'dummy-jar-bytes' > "$SRC/services/git-bridge/git-bridge-1.0.0.jar"
# 12 服务入口（与 build-stack.sh SERVICE_ENTRIES 一一对应）
declare -A ENTRIES=(
  [web]=app.mjs [real-time]=app.js [document-updater]=app.js [clsi]=app.js
  [filestore]=app.js [docstore]=app.js [chat]=app.js [notifications]=app.ts
  [project-history]=app.js [history-v1]=app.js [linked-url-proxy]=app.mjs
  [third-party-datastore]=app.mjs
)
for name in "${!ENTRIES[@]}"; do
  mkdir -p "$SRC/services/$name"
  printf 'console.log("%s")\n' "$name" > "$SRC/services/$name/${ENTRIES[$name]}"
done
# 撑体积文件：让多分片用例真的切出多片
mkdir -p "$SRC/runtime/lib"
head -c 12000 /dev/urandom > "$SRC/runtime/lib/big.so"

printf '修复单分片包解析\n新增三变体支持\n' > "$WORK/changelog.txt"

fail=0
check() { if [ "$1" = "0" ]; then echo "ok   $2"; else echo "FAIL $2"; fail=1; fi; }

run_case() {
  local variant="$1" chunk="$2" out="$3" expect_multi="$4"
  bash "$SCRIPT" --source "$SRC" --version 9.9.9 --variant "$variant" \
    --chunk-size "$chunk" --base-url "https://example.com/ayakaleaf-stack/9.9.9/$variant" \
    --changelog "$WORK/changelog.txt" --out "$out" > "$WORK/build-$variant.log" 2>&1
  local rc=$?
  check "$rc" "[$variant] build-stack.sh 退出码 0"

  # manifest 结构
  python3 - "$out/manifest.json" "$variant" "$expect_multi" <<'PY'
import json, sys
path, variant, expect_multi = sys.argv[1], sys.argv[2], sys.argv[3] == 'multi'
m = json.load(open(path, encoding='utf-8'))
errs = []
if m['stackVersion'] != '9.9.9': errs.append('stackVersion')
if m['variant'] != variant: errs.append('variant')
if m['schemaVersion'] != 1: errs.append('schemaVersion')
if m['minAmclVersion'] != '1.0.0': errs.append('minAmclVersion')
if not m.get('baseUrl', '').endswith(f'/ayakaleaf-stack/9.9.9/{variant}'): errs.append('baseUrl')
if m['changelog'] != ['修复单分片包解析', '新增三变体支持']: errs.append('changelog')
if not isinstance(m['installedBytes'], int) or m['installedBytes'] <= 0: errs.append('installedBytes')
if 'archive' in m and 'chunks' in m: errs.append('archive+chunks 并存')
if expect_multi:
    if len(m.get('chunks', [])) < 2: errs.append('chunks 应 >= 2 片')
else:
    if len(m.get('chunks', [])) != 1: errs.append('chunks 应恰 1 片')
    if 'archive' in m: errs.append('单分片不应有 archive')
arts = m.get('artifacts', [])
names = [a['path'] for a in arts]
if sorted(names) != sorted(m.get('chunks', [])): errs.append('artifacts 与 chunks 不一致')
for a in arts:
    if len(a['sha256']) != 64 or not isinstance(a['size'], int): errs.append(f'artifact 字段 {a["path"]}')
comp = m.get('components', {})
for key in ('pandoc', 'gitBridgeJar', 'jvm'):
    c = comp.get(key)
    if not c or len(c['sha256']) != 64 or c['size'] <= 0: errs.append(f'components.{key}')
if errs: print('FAIL-DETAIL ' + ','.join(errs)); sys.exit(1)
print('manifest-ok')
PY
  check "$?" "[$variant] manifest 字段完整（变体/分片/artifacts/components/changelog）"

  # 分片边车 sha256sum -c
  (cd "$out" && for f in ayakaleaf-stack-9.9.9-"$variant".7z*; do
      [ -f "$f.sha256" ] || continue
      sha256sum -c "$f.sha256" >/dev/null 2>&1
    done)
  check "$?" "[$variant] 分片 .sha256 边车 sha256sum -c 通过"

  # manifest 边车
  (cd "$out" && sha256sum -c manifest.json.sha256 >/dev/null 2>&1)
  check "$?" "[$variant] manifest.json.sha256 校验通过"

  # 解包验证（镜像 agent.js：分片合并 → 7z x）。glob 必须限定三位编号——
  # 宽 glob（.0*）会把 .sha256 边车也拼进合并流。agent.js mergeChunks 按
  # manifest.chunks 精确文件名拼接，无此问题。
  local merged="$WORK/merged-$variant.7z"
  cat "$out"/ayakaleaf-stack-9.9.9-"$variant".7z.[0-9][0-9][0-9] > "$merged"
  rm -rf "$WORK/ex-$variant"
  7z x -y -o"$WORK/ex-$variant" "$merged" >/dev/null
  check "$?" "[$variant] 分片合并后 7z 解压成功"
  python3 - "$WORK/ex-$variant/stack-version.json" "$variant" <<'PY'
import json, sys
sv, variant = json.load(open(sys.argv[1], encoding='utf-8')), sys.argv[2]
assert sv == {'stackVersion': '9.9.9', 'variant': variant}, sv
PY
  check "$?" "[$variant] 包内 stack-version.json = {stackVersion:9.9.9, variant:$variant}"
  [ -x "$WORK/ex-$variant/runtime/bin/node" ]
  check "$?" "[$variant] 解包后权限保留（node 可执行）"
}

echo "===== 三变体多分片（chunk-size 4k）====="
run_case full 4k "$WORK/out/full" multi
run_case cn   4k "$WORK/out/cn"   multi
run_case hs   4k "$WORK/out/hs"   multi

echo "===== 单分片用例（chunk-size 默认 200m → 7z -v 单卷 .001）====="
run_case full 200m "$WORK/out-single/full" single

echo "===== 单分片 manifest 喂给修复后的 resolveStackArchive 逻辑 ====="
# 提取 manifest.chunks 模拟 agent.js 判定（chunks 非空即合并）——修复的正是这里。
python3 - "$WORK/out-single/full/manifest.json" <<'PY'
import json, sys
m = json.load(open(sys.argv[1], encoding='utf-8'))
chunks = m.get('chunks', [])
assert len(chunks) == 1 and chunks[0].endswith('.7z.001'), chunks
# 修复后的约定：chunks 非空 → mergeChunks；旧代码 length>1 才合并，单分片会掉坑。
print('single-chunk-manifest-ok', chunks[0])
PY
check "$?" "单分片 manifest（chunks=[*.7z.001]）与修复后 agent.js 约定吻合"

echo ''
if [ "$fail" = "0" ]; then echo '全部端到端用例通过'; else echo '存在失败用例'; exit 1; fi
