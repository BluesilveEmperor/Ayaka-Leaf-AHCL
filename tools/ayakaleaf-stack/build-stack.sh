#!/usr/bin/env bash
# build-stack.sh — 把准备好的 Ayakaleaf 服务树打成可分发的 stack 包 + 清单。
#
# 产物（默认输出到 ./out/<version>/<variant>/）：
#   ayakaleaf-stack-<version>-<variant>.7z(.001/.002/…)  服务树压缩分片
#   manifest.json                               分发清单（版本/变体/分片/SHA256/下载根地址）
#   *.sha256                                    各分片的独立摘要（给人工核对用）
#
# 清单字段必须与两处消费方严格一致，改字段时三处同改：
#   - 应用侧解析：MyApplication/feature_ayakaleaf/src/main/ets/service/StackManifest.ets
#   - VM 侧读取：MyApplication/entry/src/main/resources/rawfile/ayakaleaf/vm/agent.js
#                （loadManifest / verifyArtifacts / resolveStackArchive）
#
# 变体（US-J / FR-052）：--variant full|cn|hs，默认 full。
#   full = 精选完整宏包集；cn = 中文排版 + 常用宏包精简集；hs = 高中九科覆盖。
#   三变体的差异**只集中在 TeX Live 集合**（texlive/ 树由构建者按变体准备）；
#   runtime/services 层三变体一致。变体写进包名、manifest `variant` 字段与
#   包内 stack-version.json，安装期按变体双向校验（应用侧 T106）。
#
# 制品扩展（US-A / T049，均入 manifest `components` 段供安装后核对）：
#   runtime/bin/pandoc          必填（官方 linux-arm64 Pandoc 3.x，FR-042；
#                               文档导入依赖，缺失即构建失败）
#   services/git-bridge/*.jar   预置（Git-Bridge 服务 jar；缺失仅告警，功能默认关）
#   runtime/jvm/bin/java        预置（跑 git-bridge jar 的 JVM；缺失仅告警）
#
# 约定：**这个脚本不负责获取 mongod/redis/node/pandoc/JVM 二进制**。它们来自哪里
# （官方 arm64 构建、自编译、镜像内提取）是构建者的判断，脚本只做「按约定摆好 →
# 校验存在性 → 打包 → 出清单」。这样做的原因：把「从哪下载某个特定版本的 MongoDB
# arm64 包」写死在脚本里，等于把一个会烂掉的 URL 变成构建的一部分；而缺件时脚本报错，
# 比装出一套起不来的服务树好得多。
#
# 用法：
#   ./build-stack.sh --source /path/to/stack-root --version 1.2.0 \
#                    --variant full \
#                    --base-url https://example.com/ayakaleaf-stack/1.2.0/full
#
# 服务树布局（--source 指向的目录必须长这样）：
#   runtime/bin/node              必填（Agent 的运行时会话）
#   runtime/bin/pandoc            必填（Pandoc 3.x 官方 linux-arm64，US-A）
#   runtime/bin/mongod            推荐（缺失则回退系统 PATH）
#   runtime/bin/redis-server      推荐
#   runtime/bin/nginx             推荐
#   runtime/lib/…                 二进制依赖的共享库（可选）
#   runtime/jvm/bin/java          预置（git-bridge 的 JVM，T049）
#   services/<name>/…             12 个 Node 服务，入口见下方 SERVICE_ENTRIES
#   services/git-bridge/*.jar     预置（Git-Bridge 服务 jar，T049）
#   texlive/                      TeX Live 树（变体差异所在；tlmgr 必须可执行）
#   data/                         绝对不允许出现（用户数据，进包即事故）

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VERSION=""
VARIANT="full"
SOURCE=""
OUT_DIR=""
BASE_URL=""
MIN_AMCL="1.0.0"
CHUNK_SIZE="200m"
CHANGELOG_FILE=""

# 12 个 Node 服务的入口文件。与 agent.js 的 SERVICE_DEFS 一一对应；
# 改这里必须同步改 agent.js，否则打包成功但 VM 里起不来。
SERVICE_ENTRIES=(
  "web:app.mjs"
  "real-time:app.js"
  "document-updater:app.js"
  "clsi:app.js"
  "filestore:app.js"
  "docstore:app.js"
  "chat:app.js"
  "notifications:app.ts"
  "project-history:app.js"
  "history-v1:app.js"
  "linked-url-proxy:app.mjs"
  "third-party-datastore:app.mjs"
)

# TeX Live 的两处候选落位（与 agent.js resolveTlmgr 的容错扫描一致）。
TEXLIVE_CANDIDATES=("texlive" "runtime/texlive")

log()  { printf '\033[36m[stack]\033[0m %s\n' "$*"; }
warn() { printf '\033[33m[stack]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[31m[stack]\033[0m %s\n' "$*" >&2; exit "${2:-1}"; }

usage() {
  sed -n '2,55p' "$0" | sed 's/^# \{0,1\}//'
  exit "${1:-0}"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --source)      SOURCE="${2:-}"; shift 2 ;;
    --version)     VERSION="${2:-}"; shift 2 ;;
    --variant)     VARIANT="${2:-}"; shift 2 ;;
    --out)         OUT_DIR="${2:-}"; shift 2 ;;
    --base-url)    BASE_URL="${2:-}"; shift 2 ;;
    --min-amcl)    MIN_AMCL="${2:-}"; shift 2 ;;
    --chunk-size)  CHUNK_SIZE="${2:-}"; shift 2 ;;
    --changelog)   CHANGELOG_FILE="${2:-}"; shift 2 ;;
    -h|--help)     usage 0 ;;
    *) die "未知参数：$1（用 --help 看用法）" 1 ;;
  esac
done

# ------------------------------------------------------------
# 0. 参数与工具检查
# ------------------------------------------------------------
[ -n "${SOURCE}" ] || die "缺少 --source（服务树根目录）" 1
[ -d "${SOURCE}" ] || die "服务树目录不存在：${SOURCE}" 1

# 变体是身份的一部分（进包名/清单/stack-version.json），白名单外一律拒绝——
# 拼错成「cnn」的包一旦发出去，安装期的变体校验会把所有客户端都拦下来。
case "${VARIANT}" in
  full|cn|hs) : ;;
  *) die "变体只能是 full / cn / hs，收到的是：${VARIANT}" 1 ;;
esac

for cmd in 7z sha256sum du; do
  command -v "${cmd}" >/dev/null 2>&1 || die "缺少 ${cmd}（7z 由 p7zip 提供）" 2
done

# 版本号优先取参数，其次读服务树里的 stack-version.json，最后拒绝继续。
# 不猜版本：版本号进了清单就是身份，猜一个会让升级逻辑彻底失效。
if [ -z "${VERSION}" ]; then
  if [ -f "${SOURCE}/stack-version.json" ]; then
    VERSION="$(sed -n 's/.*"stackVersion"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "${SOURCE}/stack-version.json" | head -1)"
  fi
fi
[ -n "${VERSION}" ] || die "缺少 --version（或在 ${SOURCE}/stack-version.json 里写 stackVersion）" 1
case "${VERSION}" in
  *[[:space:]/]*) die "版本号不能含空格或斜杠：${VERSION}" 1 ;;
esac

OUT_DIR="${OUT_DIR:-${SCRIPT_DIR}/out/${VERSION}/${VARIANT}}"
mkdir -p "${OUT_DIR}"

log "版本：${VERSION}（变体：${VARIANT}）"
log "服务树：${SOURCE}"
log "输出：${OUT_DIR}"

# ------------------------------------------------------------
# 1. 服务树完整性检查
# ------------------------------------------------------------
[ -d "${SOURCE}/runtime" ] || die "服务树缺少 runtime/" 3
[ -d "${SOURCE}/services" ] || die "服务树缺少 services/" 3
[ -x "${SOURCE}/runtime/bin/node" ] || die "缺少可执行的 runtime/bin/node（Agent 运行时必需）" 3

# 架构必须与目标 VM 一致。用 file 读 ELF header；file 缺失时退化为跳过并警告。
if command -v file >/dev/null 2>&1; then
  arch="$(file -b "${SOURCE}/runtime/bin/node" 2>/dev/null || true)"
  case "${arch}" in
    *aarch64*|*ARM\ aarch64*) : ;;
    *) die "runtime/bin/node 不是 aarch64 二进制：${arch}" 3 ;;
  esac
  log "架构检查通过：aarch64"
else
  warn "未找到 file 命令，跳过架构检查（请自行确认二进制为 aarch64）"
fi

missing_entry=0
for item in "${SERVICE_ENTRIES[@]}"; do
  name="${item%%:*}"
  entry="${item##*:}"
  if [ ! -f "${SOURCE}/services/${name}/${entry}" ]; then
    warn "缺少服务入口：services/${name}/${entry}"
    missing_entry=1
  fi
done
[ "${missing_entry}" -eq 0 ] || die "服务树不完整，缺上面列出的入口文件" 3

for bin in mongod redis-server nginx; do
  if [ -x "${SOURCE}/runtime/bin/${bin}" ]; then
    log "自带 ${bin}"
  else
    warn "未自带 ${bin}，VM 中会回退系统 PATH（需要目标机已安装）"
  fi
done

# ---- Pandoc（US-A / FR-042）：文档导入是核心卖点，缺失即构建失败 ----
PANDOC_PATH="runtime/bin/pandoc"
if [ -f "${SOURCE}/${PANDOC_PATH}" ] && [ -x "${SOURCE}/${PANDOC_PATH}" ]; then
  if command -v file >/dev/null 2>&1; then
    pandoc_arch="$(file -b "${SOURCE}/${PANDOC_PATH}" 2>/dev/null || true)"
    case "${pandoc_arch}" in
      *aarch64*|*ARM\ aarch64*) : ;;
      *) die "${PANDOC_PATH} 不是 aarch64 二进制：${pandoc_arch}（请放官方 linux-arm64 发行物）" 3 ;;
    esac
  fi
  log "自带 pandoc（${PANDOC_PATH}）"
else
  die "缺少可执行的 ${PANDOC_PATH}：stack 必须内置 Pandoc 3.x 官方 linux-arm64 二进制（FR-042），文档导入依赖它" 3
fi

# ---- TeX Live（变体差异所在）：tlmgr 必须在任一候选落位 ----
TEXLIVE_DIR=""
for candidate in "${TEXLIVE_CANDIDATES[@]}"; do
  if [ -x "${SOURCE}/${candidate}/bin/aarch64-linux/tlmgr" ]; then
    TEXLIVE_DIR="${candidate}"
    break
  fi
done
if [ -n "${TEXLIVE_DIR}" ]; then
  log "TeX Live：${TEXLIVE_DIR}/（变体 ${VARIANT} 的宏包集合）"
else
  warn "未找到 texlive/bin/aarch64-linux/tlmgr（候选：${TEXLIVE_CANDIDATES[*]}）——宏包面板与编译将不可用"
fi

# ---- git-bridge jar + JVM（T049）：随 stack 预置，缺失告警不阻断（功能默认关） ----
GITBRIDGE_JAR=""
for jar in "${SOURCE}"/services/git-bridge/*.jar; do
  if [ -f "${jar}" ]; then
    GITBRIDGE_JAR="${jar}"
    break
  fi
done
JVM_PATH="runtime/jvm/bin/java"
if [ -n "${GITBRIDGE_JAR}" ]; then
  log "自带 git-bridge jar（services/git-bridge/$(basename "${GITBRIDGE_JAR}")）"
else
  warn "未找到 services/git-bridge/*.jar：Git-Bridge 开关将不可用（功能默认关闭）"
fi
if [ -x "${SOURCE}/${JVM_PATH}" ]; then
  log "自带 JVM（${JVM_PATH}）"
else
  warn "未找到可执行的 ${JVM_PATH}：git-bridge jar 需要 JVM 才能运行"
fi

if [ -e "${SOURCE}/data" ]; then
  die "服务树里存在 data/ 目录。用户数据绝不能进分发包，请先移走。" 3
fi

# ------------------------------------------------------------
# 2. 打包
# ------------------------------------------------------------
STAGE_ROOT="${OUT_DIR}/.stage"
rm -rf "${STAGE_ROOT}"
mkdir -p "${STAGE_ROOT}"
log "复制到暂存目录（保留权限；不跟随符号链接到包外）"
cp -a "${SOURCE}/runtime" "${STAGE_ROOT}/runtime"
cp -a "${SOURCE}/services" "${STAGE_ROOT}/services"
if [ -n "${TEXLIVE_DIR}" ]; then
  cp -a "${SOURCE}/${TEXLIVE_DIR}" "${STAGE_ROOT}/${TEXLIVE_DIR}"
fi

# 包内 stack-version.json 由脚本定稿写入（版本 + 变体）：它是 VM 侧
# readStackVariant()/readStackVersion() 的数据源，变体信息必须随包走，
# 不能依赖构建者手工维护。
printf '{\n  "stackVersion": "%s",\n  "variant": "%s"\n}\n' "${VERSION}" "${VARIANT}" \
  > "${STAGE_ROOT}/stack-version.json"

ARCHIVE_BASE="${OUT_DIR}/ayakaleaf-stack-${VERSION}-${VARIANT}.7z"
rm -f "${OUT_DIR}"/ayakaleaf-stack-"${VERSION}"*.7z*

log "压缩并分片（每片 ${CHUNK_SIZE}）"
# -v 让 7z 自动切卷；单卷装得下时它仍只产出一个 .001，下面的分支会兼容两种情况。
( cd "${STAGE_ROOT}" && 7z a -t7z -mx=9 -mmt=on -v"${CHUNK_SIZE}" "${ARCHIVE_BASE}" . >/dev/null ) \
  || die "压缩失败" 3

CHUNKS=()
if [ -f "${ARCHIVE_BASE}" ]; then
  CHUNKS+=("$(basename "${ARCHIVE_BASE}")")
else
  # shellcheck disable=SC2012
  while IFS= read -r part; do
    CHUNKS+=("$(basename "${part}")")
  done < <(ls -1 "${ARCHIVE_BASE}".[0-9][0-9][0-9] 2>/dev/null | sort)
fi
[ ${#CHUNKS[@]} -gt 0 ] || die "压缩后没有找到任何产物" 3

# 自检：能列目录才算压缩成功（比只看文件存在可靠）。
log "自检压缩包可读性"
if [ ${#CHUNKS[@]} -eq 1 ] && [ -f "${OUT_DIR}/${CHUNKS[0]}" ] && [ "${CHUNKS[0]}" = "$(basename "${ARCHIVE_BASE}")" ]; then
  7z t "${OUT_DIR}/${CHUNKS[0]}" >/dev/null || die "压缩包自检失败" 3
else
  # 分片必须按序合并后才能测；这里只在临时目录里拼一次。
  tmp_merged="${OUT_DIR}/.verify-merged.7z"
  cat "${OUT_DIR}/${CHUNKS[0]%.*}".[0-9][0-9][0-9] > "${tmp_merged}"
  7z t "${tmp_merged}" >/dev/null || { rm -f "${tmp_merged}"; die "分片合并后自检失败" 3; }
  rm -f "${tmp_merged}"
fi

installed_bytes="$(du -sb "${STAGE_ROOT}" | awk '{print $1}')"
log "解包后预计占用：${installed_bytes} 字节"

# ------------------------------------------------------------
# 3. 摘要与清单
# ------------------------------------------------------------
log "计算 SHA256"
ARTIFACTS_JSON=""
for chunk in "${CHUNKS[@]}"; do
  digest="$(sha256sum "${OUT_DIR}/${chunk}" | awk '{print $1}')"
  size="$(stat -c '%s' "${OUT_DIR}/${chunk}")"
  printf '%s  %s\n' "${digest}" "${chunk}" > "${OUT_DIR}/${chunk}.sha256"
  entry="    { \"path\": \"${chunk}\", \"sha256\": \"${digest}\", \"size\": ${size} }"
  if [ -z "${ARTIFACTS_JSON}" ]; then
    ARTIFACTS_JSON="${entry}"
  else
    ARTIFACTS_JSON="${ARTIFACTS_JSON},
${entry}"
  fi
done

if [ ${#CHUNKS[@]} -eq 1 ] && [ "${CHUNKS[0]}" = "$(basename "${ARCHIVE_BASE}")" ]; then
  ARCHIVE_FIELD="  \"archive\": \"${CHUNKS[0]}\","
  CHUNKS_FIELD=""
else
  ARCHIVE_FIELD=""
  CHUNKS_JSON=""
  for chunk in "${CHUNKS[@]}"; do
    if [ -z "${CHUNKS_JSON}" ]; then CHUNKS_JSON="\"${chunk}\""; else CHUNKS_JSON="${CHUNKS_JSON}, \"${chunk}\""; fi
  done
  CHUNKS_FIELD="  \"chunks\": [${CHUNKS_JSON}],"
fi

# 制品扩展段（US-A / T049）：关键二进制的树内路径 + SHA256 + 字节数。
# 应用侧（StackManifest.components）用它做「pandoc 缺失/版本不符」的安装期
# 拦截提示；分片摘要已在 artifacts 里，这里只记树内组件，语义不同。
COMPONENTS_JSON=""
append_component() {
  # $1=清单键 $2=树内路径 $3=绝对路径
  [ -f "$3" ] || return 0
  local digest size entry
  digest="$(sha256sum "$3" | awk '{print $1}')"
  size="$(stat -c '%s' "$3")"
  entry="    \"${1}\": { \"path\": \"${2}\", \"sha256\": \"${digest}\", \"size\": ${size} }"
  if [ -z "${COMPONENTS_JSON}" ]; then
    COMPONENTS_JSON="${entry}"
  else
    COMPONENTS_JSON="${COMPONENTS_JSON},
${entry}"
  fi
}
append_component "pandoc" "${PANDOC_PATH}" "${SOURCE}/${PANDOC_PATH}"
if [ -n "${GITBRIDGE_JAR}" ]; then
  append_component "gitBridgeJar" "services/git-bridge/$(basename "${GITBRIDGE_JAR}")" "${GITBRIDGE_JAR}"
fi
append_component "jvm" "${JVM_PATH}" "${SOURCE}/${JVM_PATH}"

CHANGELOG_JSON=""
if [ -n "${CHANGELOG_FILE}" ]; then
  [ -f "${CHANGELOG_FILE}" ] || die "changelog 文件不存在：${CHANGELOG_FILE}" 1
  # 逐行拼成 JSON 数组，避免依赖 jq。
  while IFS= read -r line; do
    [ -n "${line}" ] || continue
    escaped="$(printf '%s' "${line}" | sed 's/\\/\\\\/g; s/"/\\"/g')"
    if [ -z "${CHANGELOG_JSON}" ]; then CHANGELOG_JSON="\"${escaped}\""; else CHANGELOG_JSON="${CHANGELOG_JSON}, \"${escaped}\""; fi
  done < "${CHANGELOG_FILE}"
fi

BASE_URL_FIELD=""
[ -n "${BASE_URL}" ] || warn "未提供 --base-url：清单里不含下载根地址，应用侧需自行补全"
[ -z "${BASE_URL}" ] || BASE_URL_FIELD="  \"baseUrl\": \"${BASE_URL}\","

cat > "${OUT_DIR}/manifest.json" <<EOF
{
  "schemaVersion": 1,
  "stackVersion": "${VERSION}",
  "variant": "${VARIANT}",
  "minAmclVersion": "${MIN_AMCL}",
${BASE_URL_FIELD}
${ARCHIVE_FIELD}
${CHUNKS_FIELD}
  "installedBytes": ${installed_bytes},
  "changelog": [${CHANGELOG_JSON}],
  "components": {
${COMPONENTS_JSON}
  },
  "artifacts": [
${ARTIFACTS_JSON}
  ]
}
EOF

# 清单本身也留一份摘要：分发时核对清单有没有被改过。
# 先压掉条件字段留出的空行——JSON 合法，但分发出去的清单不该看起来像手抖。
sed -i '/^[[:space:]]*$/d' "${OUT_DIR}/manifest.json"
sha256sum "${OUT_DIR}/manifest.json" | awk '{print $1"  manifest.json"}' > "${OUT_DIR}/manifest.json.sha256"

rm -rf "${STAGE_ROOT}"

# ------------------------------------------------------------
# 4. 汇总
# ------------------------------------------------------------
log "完成。产物清单："
ls -1 "${OUT_DIR}" | sed 's/^/  /'
log "分发时把整个目录上传到网盘（约定结构 ayakaleaf-stack/{version}/{variant}/），"
log "并让 --base-url 指向它。三变体各构建一次，客户端按所选变体下载对应目录。"
log "应用侧下载后会把 manifest.json 落到共享文件夹的 incoming/，VM 侧按它安装。"
