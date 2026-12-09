#!/usr/bin/env bash
# install.sh — Ayakaleaf 服务栈在融合开发引擎（openEuler）内的一键引导安装。
#
# 为什么只有这一个脚本：融合引擎不支持 docker / systemctl，用户也不是 Linux 维护者。
# 应用侧（AMCL）受沙箱限制只能把文件放进共享文件夹，无法代跑命令——所以整套部署
# 被压缩成「在引擎终端里执行一条命令」。这个脚本必须做到：
#   1. 幂等：重复执行不破坏已有部署与数据；
#   2. 自检：缺什么依赖先装什么，装不上就明确报错而不是继续跑；
#   3. 不碰数据：data/ 目录全程不动（升级同理）。
#
# 分工（重要，决定了下面的执行顺序）：
#   install.sh  只负责「把 Agent 拉起来 + 装系统依赖 + 触发安装任务」；
#   Agent       负责真正的解压/校验/配置渲染/进程编排。
#   之所以要先拉起 Agent：安装动作本身就是 Agent 的 /install 接口，脚本不再重复实现一遍。
#
# 关于 node 的鸡生蛋问题：Agent 是 Node 脚本，可 openEuler 镜像通常不带 node，
# 而 node 又在 stack 包的 runtime/ 里。所以「启动 Agent」之前必须先拿到 node：
#   ① stack 已装 → 直接用 ${ROOT}/runtime/bin/node
#   ② 系统有 node → 临时借用
#   ③ 都没有 → 从 incoming/ 的 stack 包里只解出 runtime/（7z 是上一步刚装好的）
# 三条都不成立时明确失败，并告诉用户回 AMCL 服务台先「下载服务栈」。
#
# 用法（在融合引擎的终端里，通常是 sudo 环境）：
#   bash /mnt/linux_share/bootstrap/install.sh            # 允许联网补系统依赖
#   bash /mnt/linux_share/bootstrap/install.sh --offline  # 系统依赖不联网（缺则报错）
#
# 退出码：0 成功；1 前置条件不满足；2 依赖安装失败；3 stack 安装/校验失败。

set -euo pipefail

SHARE="${AYAKALEAF_SHARE:-}"
BOOTSTRAP=""
INCOMING=""
ROOT="${AYAKALEAF_ROOT:-/opt/ayakaleaf}"
AGENT_PORT=8317
CHANNEL="online"
# 安装任务最长等待（秒）。解压 + 首次 mongod 初始化在低速盘上可能很慢。
INSTALL_TIMEOUT=1800

# 共享根自适应。
# 融合引擎把「用户选定并共享的那个目录」固定挂到 /mnt/linux_share，但用户可能
# 共享 ayakaleaf-share 本身，也可能共享它的父目录 com.overleaf.ahcl.huawei.com——
# 两种布局在 VM 内看到的路径不同。这里按 bootstrap/ 的实际位置判定，
# 避免用户选错一级就整套部署失败（这是最容易踩且最难自查的坑）。
if [ -z "${SHARE}" ]; then
  for candidate in /mnt/linux_share /mnt/linux_share/ayakaleaf-share; do
    if [ -d "${candidate}/bootstrap" ]; then SHARE="${candidate}"; break; fi
  done
fi
[ -n "${SHARE}" ] || SHARE="/mnt/linux_share"
BOOTSTRAP="${SHARE}/bootstrap"
INCOMING="${SHARE}/incoming"

for arg in "$@"; do
  case "${arg}" in
    --offline) CHANNEL="offline" ;;
    --online)  CHANNEL="online" ;;
    -h|--help)
      sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) echo "未知参数：${arg}" >&2; exit 1 ;;
  esac
done

log()  { printf '\033[36m[ayakaleaf]\033[0m %s\n' "$*"; }
warn() { printf '\033[33m[ayakaleaf]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[31m[ayakaleaf]\033[0m %s\n' "$*" >&2; exit "${2:-1}"; }

# ------------------------------------------------------------
# 0. 前置检查
# ------------------------------------------------------------
[ -d "${SHARE}" ] || die "找不到共享文件夹 ${SHARE}。请先在融合引擎里把 AMCL 的 ayakaleaf-share 目录设为共享。" 1
[ -d "${BOOTSTRAP}" ] || die "找不到引导件目录 ${BOOTSTRAP}。请在 AMCL 里重新执行「部署」以写入引导件。" 1
[ -f "${BOOTSTRAP}/agent.js" ] || die "引导件不完整：缺少 agent.js。请在 AMCL 里重新执行「部署」。" 1

if [ "$(id -u)" -ne 0 ]; then
  if command -v sudo >/dev/null 2>&1; then
    log "需要 root 权限安装系统依赖，尝试 sudo 重新执行"
    exec sudo -E bash "$0" "$@"
  fi
  die "需要 root 权限。请用 sudo 执行本脚本。" 1
fi

ARCH="$(uname -m)"
[ "${ARCH}" = "aarch64" ] || die "当前架构 ${ARCH} 不受支持（需要 aarch64）。" 1

log "安装根目录：${ROOT}"
log "共享文件夹：${SHARE}"
log "系统依赖渠道：${CHANNEL}"

# ------------------------------------------------------------
# 1. 系统依赖（幂等）
# ------------------------------------------------------------
# 这些是服务栈真正需要的系统级依赖：
#   nginx（聚合入口 + 反代 real-time）、p7zip（解 stack 包）、perl（latexmk 依赖）、
#   imagemagick + poppler-utils（filestore 缩略图/转换）、tar/gzip（备份）、curl（自检与 CLI）。
install_system_deps() {
  local missing=()
  # 用 rpm 查包名会误判：openEuler 上 curl 常由 curl-minimal 提供，7z 由 p7zip 提供。
  # 这里按「命令是否存在」判定，包名只用于报错提示。
  for pkg in nginx p7zip perl; do
    rpm -q "${pkg}" >/dev/null 2>&1 || missing+=("${pkg}")
  done
  for cmd in 7z perl curl tar gzip; do
    command -v "${cmd}" >/dev/null 2>&1 || missing+=("${cmd}")
  done
  command -v convert >/dev/null 2>&1 || missing+=("ImageMagick")
  command -v pdftocairo >/dev/null 2>&1 || missing+=("poppler-utils")

  if [ ${#missing[@]} -eq 0 ]; then
    log "系统依赖已齐备"
    return 0
  fi

  if [ "${CHANNEL}" = "offline" ]; then
    die "离线模式缺少系统依赖：${missing[*]}。请先联网执行一次不带 --offline 的安装，或手动装好这些包。" 2
  fi

  log "安装系统依赖：${missing[*]}"
  if ! command -v dnf >/dev/null 2>&1; then
    die "缺少 dnf，无法自动安装系统依赖（${missing[*]}）。请手动安装后重试。" 2
  fi
  if ! dnf install -y "${missing[@]}"; then
    warn "系统依赖安装失败。常见原因：引擎未联网。"
    warn "可改用离线方式：在可联网的机器上下载对应 rpm 放进引擎，或手动 dnf install 后再重跑本脚本。"
    die "依赖安装失败" 2
  fi
}
install_system_deps

# ------------------------------------------------------------
# 2. 目录骨架（幂等；data 绝不删除）
# ------------------------------------------------------------
mkdir -p "${ROOT}"/{runtime,services,data,logs,etc,prev}
mkdir -p "${ROOT}"/data/{mongo,redis,overleaf,compiles}
log "目录骨架就绪：${ROOT}"

# ------------------------------------------------------------
# 2.5 磁盘空间预检
# ------------------------------------------------------------
# 解包到一半没空间会留下「看起来装好了、实际缺文件」的服务树，比直接失败难查得多。
# 阈值 3 GiB 与应用侧 AYAKALEAF 的预检保持一致（见 AyakaleafService.MIN_FREE_BYTES）。
check_disk_space() {
  local need=$((3 * 1024 * 1024 * 1024))
  local avail=""
  # df 的 --output 是 GNU 扩展，openEuler 有；拿不到就跳过预检而不是误判失败。
  avail="$(df -B1 --output=avail "${ROOT}" 2>/dev/null | tail -1 | tr -d '[:space:]')" || avail=""
  if ! printf '%s' "${avail}" | grep -Eq '^[0-9]+$'; then
    warn "无法读取 ${ROOT} 可用空间，跳过预检（请自行确认至少 3 GB 余量）"
    return 0
  fi
  if [ "${avail}" -lt "${need}" ]; then
    die "磁盘空间不足：${ROOT} 所在分区只剩 $((avail / 1024 / 1024)) MiB，需要约 3 GB。
请清理磁盘，或在融合开发引擎设置里扩容虚拟磁盘后重试。" 3
  fi
  log "可用空间检查通过（$((avail / 1024 / 1024)) MiB）"
}
check_disk_space

# ------------------------------------------------------------
# 3. Agent 凭据
# ------------------------------------------------------------
# token 由 AMCL 生成并写入 bootstrap/agent-token（它是唯一可信来源）；
# 这里只读不生成——两侧不一致会让 endpoint.json 的指纹校验失败，
# 表现成应用一直显示「引擎离线」，非常难排查。
#
# 为什么还要往 ${ROOT}/etc 复制一份：开机自启与 CLI 都依赖 token，而共享文件夹
# 在开机瞬间可能还没挂载（引擎启动顺序不定）。落在根分区才能保证自启一定读得到。
TOKEN_FILE="${BOOTSTRAP}/agent-token"
[ -f "${TOKEN_FILE}" ] || die "缺少 agent-token（请从 AMCL 重新部署以写入凭据）。" 1
TOKEN="$(tr -d '\r\n' < "${TOKEN_FILE}")"
[ -n "${TOKEN}" ] || die "agent-token 为空。" 1
umask 077
printf '%s\n' "${TOKEN}" > "${ROOT}/etc/agent-token"
# 额外写一份 systemd 能吃的环境文件：ExecStart 不经过 shell，
# 写 `--token $(cat ...)` 会被原样当成参数字面量传进去（不会被执行）。
printf 'AYAKALEAF_TOKEN=%s\n' "${TOKEN}" > "${ROOT}/etc/agent-token.env"
umask 022
chmod 600 "${ROOT}/etc/agent-token" "${ROOT}/etc/agent-token.env"

# ------------------------------------------------------------
# 4. 解析 / 暂存 stack 包
# ------------------------------------------------------------
# stack 包始终由 AMCL 放进 incoming/（应用侧有断点续传与 SHA256 校验能力，
# 引擎里没必要再实现一套下载器）。分片命名约定：ayakaleaf-stack*.7z.001/.002...
# 或整包 ayakaleaf-stack*.7z。
resolve_archive() {
  local f
  for f in "${INCOMING}"/ayakaleaf-stack*.7z; do
    [ -f "${f}" ] && { printf '%s' "${f}"; return 0; }
  done
  for f in "${INCOMING}"/ayakaleaf-stack*.7z.001; do
    [ -f "${f}" ] && { printf '%s' "${f}"; return 0; }
  done
  return 1
}

# 分片合并 + 完整性自检。7z t 会做 CRC 校验，比只看文件大小可靠得多。
# 结果通过全局变量 STAGED_ARCHIVE 回传：函数用 stdout 返回路径会跟 log 抢同一路输出，
# 调用方一做命令替换就把日志也吞进路径里了。
STAGED_ARCHIVE=""
stage_archive() {
  local src="" merged="${ROOT}/etc/stack.7z"
  STAGED_ARCHIVE=""
  if ! src="$(resolve_archive)"; then
    return 1
  fi
  case "${src}" in
    *.001)
      log "合并分片：$(basename "${src}").*"
      # shellcheck disable=SC2012
      # 注意通配：src 形如 xxx.7z.001，${src%.*} 已是 xxx.7z，
      # 拼回来必须是 xxx.7z.NNN，不能再补一次 .7z。
      cat "${src%.*}".[0-9][0-9][0-9] > "${merged}" || return 1
      ;;
    *)
      log "使用整包：$(basename "${src}")"
      cp -f "${src}" "${merged}" || return 1
      ;;
  esac
  log "校验 stack 包完整性"
  if ! 7z t "${merged}" >/dev/null 2>&1; then
    warn "stack 包完整性校验失败（可能下载/复制不完整）"
    return 1
  fi
  STAGED_ARCHIVE="${merged}"
  return 0
}

# ------------------------------------------------------------
# 5. 确保有 node（决定 Agent 能不能跑起来）
# ------------------------------------------------------------
NODE_BIN=""
STACK_ARCHIVE=""

ensure_node() {
  if [ -x "${ROOT}/runtime/bin/node" ]; then
    NODE_BIN="${ROOT}/runtime/bin/node"
    log "使用 stack 自带 node：$("${NODE_BIN}" -v)"
    return 0
  fi
  if command -v node >/dev/null 2>&1; then
    NODE_BIN="$(command -v node)"
    log "使用系统 node：$("${NODE_BIN}" -v)（stack 装好后会自动切到自带运行时）"
    return 0
  fi

  log "未找到 node 运行时，尝试从 stack 包中解出 runtime/"
  if ! stage_archive; then
    die "找不到可用的 node，也找不到 stack 包。请回到 AMCL 服务台点击「下载服务栈」，完成后再执行本命令。" 3
  fi
  STACK_ARCHIVE="${STAGED_ARCHIVE}"
  if ! 7z x -y -o"${ROOT}" "${STACK_ARCHIVE}" 'runtime/*' >/dev/null 2>&1; then
    die "从 stack 包解出 runtime/ 失败，包可能不完整。请重新下载服务栈。" 3
  fi
  [ -x "${ROOT}/runtime/bin/node" ] || die "stack 包内没有 runtime/bin/node，无法启动 Agent。" 3
  NODE_BIN="${ROOT}/runtime/bin/node"
  log "已从 stack 包解出 node：$("${NODE_BIN}" -v)"
}
ensure_node

# ------------------------------------------------------------
# 6. 启动 Host Agent
# ------------------------------------------------------------
start_agent() {
  # 幂等：已有 Agent 在跑就先停掉（token 或参数可能变了）
  if [ -f "${ROOT}/agent.pid" ]; then
    local old_pid=""
    old_pid="$(cat "${ROOT}/agent.pid" 2>/dev/null || true)"
    if [ -n "${old_pid}" ] && kill -0 "${old_pid}" 2>/dev/null; then
      log "停止已有 Agent (pid ${old_pid})"
      kill "${old_pid}" 2>/dev/null || true
      # 等它真正退出，否则新进程绑 8317 会 EADDRINUSE。
      local waited=0
      while kill -0 "${old_pid}" 2>/dev/null && [ "${waited}" -lt 10 ]; do
        sleep 1; waited=$((waited + 1))
      done
    fi
  fi

  cp "${BOOTSTRAP}/agent.js" "${ROOT}/agent.js"
  log "启动 Host Agent（端口 ${AGENT_PORT}）"
  nohup "${NODE_BIN}" "${ROOT}/agent.js" \
    --root "${ROOT}" --share "${SHARE}" --token "${TOKEN}" \
    >> "${ROOT}/logs/agent.log" 2>&1 &
  echo $! > "${ROOT}/agent.pid"
  sleep 2

  if kill -0 "$(cat "${ROOT}/agent.pid")" 2>/dev/null; then
    log "Agent 已启动 (pid $(cat "${ROOT}/agent.pid"))"
  else
    die "Agent 启动失败，请查看 ${ROOT}/logs/agent.log" 3
  fi
}
start_agent

# ------------------------------------------------------------
# 7. 触发安装任务并等待完成
# ------------------------------------------------------------
# 真正解压/校验/写配置由 Agent 完成；脚本只负责触发 + 把进度打给用户看。
# 不在这里重复实现解压逻辑：两处实现必然漂移，最后没人知道哪份才是对的。
api_post() {
  local route="$1" body="${2:-}"
  if [ -z "${body}" ]; then body='{}'; fi
  curl -sS --max-time 30 -X POST \
    -H "Authorization: Bearer ${TOKEN}" \
    -H 'Content-Type: application/json' \
    -d "${body}" \
    "http://127.0.0.1:${AGENT_PORT}${route}"
}

api_get() {
  curl -sS --max-time 30 -H "Authorization: Bearer ${TOKEN}" \
    "http://127.0.0.1:${AGENT_PORT}${1}"
}

run_install() {
  # 已在运行中的话先停栈，避免安装过程中文件被占用。
  local resp task_id state progress phase elapsed
  resp="$(api_post /install "{\"channel\":\"${CHANNEL}\"}")" || die "无法连接 Agent（端口 ${AGENT_PORT}）" 3
  task_id="$(printf '%s' "${resp}" | sed -n 's/.*"taskId":"\([^"]*\)".*/\1/p')"
  if [ -z "${task_id}" ]; then
    die "安装请求被拒绝：${resp}" 3
  fi
  log "安装任务已受理（${task_id}），开始等待…"

  elapsed=0
  local last_phase=""
  while [ "${elapsed}" -lt "${INSTALL_TIMEOUT}" ]; do
    resp="$(api_get "/tasks/${task_id}")" || true
    state="$(printf '%s' "${resp}" | sed -n 's/.*"state":"\([^"]*\)".*/\1/p')"
    progress="$(printf '%s' "${resp}" | sed -n 's/.*"progress":\([0-9]*\).*/\1/p')"
    phase="$(printf '%s' "${resp}" | sed -n 's/.*"phase":"\([^"]*\)".*/\1/p')"

    if [ "${phase}" != "${last_phase}" ] && [ -n "${phase}" ]; then
      log "  [${progress:-0}%] ${phase}"
      last_phase="${phase}"
    fi

    case "${state}" in
      done)
        log "服务栈安装完成"
        return 0
        ;;
      failed)
        local err
        err="$(printf '%s' "${resp}" | sed -n 's/.*"error":"\([^"]*\)".*/\1/p')"
        warn "安装失败：${err}"
        warn "详细日志：${ROOT}/logs/agent.log"
        return 1
        ;;
    esac
    sleep 3
    elapsed=$((elapsed + 3))
  done
  warn "安装超时（${INSTALL_TIMEOUT}s 未完成）。请用 ayakaleaf status 查看进度，或看 ${ROOT}/logs/agent.log"
  return 1
}

INSTALL_OK=0
if run_install; then
  INSTALL_OK=1
else
  warn "安装未成功完成。Agent 已就绪，修复问题后可直接重跑本脚本（幂等）。"
fi

# ------------------------------------------------------------
# 8. 自启动（尽力而为，失败不阻断）
# ------------------------------------------------------------
# 融合引擎是否支持 rc.local / systemd 尚无定论（spec 的 Open Question 2），
# 所以这里双轨探测，两条都不成立就让用户每次手动 `ayakaleaf start`。
install_autostart() {
  local autostart_ok=0
  local start_line
  # rc.local 里的 token 必须读根分区副本：开机瞬间共享文件夹未必已挂载。
  start_line="nohup ${NODE_BIN} ${ROOT}/agent.js --root ${ROOT} --share ${SHARE} --token \$(cat ${ROOT}/etc/agent-token) >> ${ROOT}/logs/agent.log 2>&1 &"

  if [ -d /etc/rc.d ]; then
    touch /etc/rc.d/rc.local 2>/dev/null || true
    if ! grep -q 'ayakaleaf/agent.js' /etc/rc.d/rc.local 2>/dev/null; then
      printf '%s\n' "${start_line}" >> /etc/rc.d/rc.local 2>/dev/null && autostart_ok=1
    else
      autostart_ok=1
    fi
    chmod +x /etc/rc.d/rc.local 2>/dev/null || true
  fi

  if command -v systemctl >/dev/null 2>&1 && [ -d /etc/systemd/system ]; then
    # ExecStart 由 systemd 直接 exec（不经 shell），所以 token 只能通过环境变量注入。
    cat > /etc/systemd/system/ayakaleaf.service <<EOF
[Unit]
Description=Ayakaleaf Host Agent
After=network.target

[Service]
Type=simple
EnvironmentFile=${ROOT}/etc/agent-token.env
ExecStart=${NODE_BIN} ${ROOT}/agent.js --root ${ROOT} --share ${SHARE} --token \${AYAKALEAF_TOKEN}
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
    systemctl enable ayakaleaf.service 2>/dev/null && autostart_ok=1
  fi

  if [ "${autostart_ok}" -eq 1 ]; then
    log "已配置开机自启"
  else
    warn "未能配置开机自启。每次启动融合引擎后请手动执行：ayakaleaf start"
  fi
}
install_autostart || warn "自启动配置失败（不影响本次安装）"

# ------------------------------------------------------------
# 9. 注册 ayakaleaf 命令
# ------------------------------------------------------------
write_cli() {
  cat > /usr/local/bin/ayakaleaf <<EOF
#!/usr/bin/env bash
# Ayakaleaf 服务栈命令行（由 install.sh 生成）。
set -euo pipefail
ROOT="${ROOT}"
PORT="${AGENT_PORT}"
TOKEN="\$(cat \${ROOT}/etc/agent-token 2>/dev/null || echo '')"
if [ -z "\${TOKEN}" ]; then
  echo "找不到 Agent 凭据（\${ROOT}/etc/agent-token）。请回 AMCL 重新部署引导件。" >&2
  exit 1
fi
api() {
  local method="\$1" route="\$2"
  curl -sS --max-time 30 -X "\${method}" \
    -H "Authorization: Bearer \${TOKEN}" \
    "http://127.0.0.1:\${PORT}\${route}"
  echo
}
case "\${1:-status}" in
  start)   api POST /start ;;
  stop)    api POST /stop ;;
  restart) api POST /stop >/dev/null; sleep 2; api POST /start ;;
  status)  api GET /status ;;
  logs)    api GET "/logs?name=\${2:-web}&tail=\${3:-100}" ;;
  backup)  api POST /backup ;;
  *) echo "用法: ayakaleaf {start|stop|restart|status|logs [服务] [行数]|backup}" ;;
esac
EOF
  chmod +x /usr/local/bin/ayakaleaf
  log "已注册命令：ayakaleaf {start|stop|restart|status|logs|backup}"
}
write_cli || warn "命令注册失败（不影响服务，可用 curl 直接调 Agent）"

# ------------------------------------------------------------
# 10. 收尾
# ------------------------------------------------------------
if [ "${INSTALL_OK}" -eq 1 ]; then
  log "安装完成。"
  log "下一步：回到 AMCL 服务台点击「启动服务」（应用会通过共享文件夹心跳自动发现本机）。"
else
  log "Agent 已就绪，但服务栈尚未装好。修复上面的问题后重新执行本脚本即可（幂等，不会丢数据）。"
fi
log "常用命令：ayakaleaf status | ayakaleaf start | ayakaleaf logs web"
if [ -n "${STACK_ARCHIVE}" ] && [ -f "${STACK_ARCHIVE}" ]; then
  log "提示：${STACK_ARCHIVE} 是暂存的 stack 包，安装成功后可以删掉以释放空间。"
fi
[ "${INSTALL_OK}" -eq 1 ] || exit 3
exit 0
