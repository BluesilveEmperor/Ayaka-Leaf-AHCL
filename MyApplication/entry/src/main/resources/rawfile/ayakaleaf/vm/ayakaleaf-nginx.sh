#!/bin/sh
# ayakaleaf-nginx.sh — 生成多语言端口的 nginx server 块与语言映射环境文件（US9 / T052）。
#
# 谁调用它：agent.js 在启动 nginx 之前（以及 /restart-changed 命中 nginx 时）调用。
# 产物：
#   $ROOT/etc/conf.d/aya-site.conf          主端口（en）
#   $ROOT/etc/conf.d/aya-lang-<key>.conf    其余每个启用语言一个
#   $ROOT/etc/lang.env                      OVERLEAF_LANG_DOMAIN_MAPPING=...
#
# 为什么必须生成到 conf.d 而不是在模板里一次写好：
#   1. 语言集合是用户可改的，端口数量因此可变；
#   2. sub_filter 是 server/location 级指令，没法从外层「补」进别人的 server 块；
#   3. 每个语言端口的 Host 头互不相同，这份差异只能逐块生成。
#
# 幂等：只删自己生成的 `aya-*.conf`，不动用户在 conf.d 里放的其他文件。
#
# 参数全部走环境变量（agent.js 负责给），没有位置参数——这样从 cron、systemd、
# 手工排障调用时行为完全一致。
#
# 监听面（US13 / T066）：
#   AYAKALEAF_LAN_OPEN=1 → listen 0.0.0.0（局域网队友可达）；
#   否则 → listen 127.0.0.1 + listen ${AYAKALEAF_BIND_IP}（NAT 接口）。
#   关态必须双绑：设备浏览器经 NAT 地址访问站点（siteUrl 用 endpoint.json 的 ip），
#   而 VM 内的升级自检（assertSiteHealthy）走回环——只绑一个就会有一侧连不上。
#   BIND_IP 缺失/非法/回环时只保留回环监听（安全降级，不扩大暴露面）。
#
#   AYAKALEAF_LANG_HOST：语言映射 url 的 host。**始终**应是 NAT 地址——
#   映射 host 必须与浏览器实际发出的 Host 头一致，设备浏览器永远经 NAT 访问；
#   写 127.0.0.1 会让非主端口的语言界面静默回落英文。
set -eu

ROOT="${AYAKALEAF_ROOT:-/opt/ayakaleaf}"
SITE_PORT="${AYAKALEAF_SITE_PORT:-8080}"
LANGS_RAW="${AYAKALEAF_ENABLED_LANGUAGES:-en,zh-CN}"
BRAND="${AYAKALEAF_BRAND:-Ayakaleaf}"
LAN_OPEN="${AYAKALEAF_LAN_OPEN:-0}"
BIND_IP="${AYAKALEAF_BIND_IP:-}"
# 语言映射里写的 host（见上）；agent.js 现传 NAT 地址，缺省回环仅供手工排障。
LANG_HOST="${AYAKALEAF_LANG_HOST:-127.0.0.1}"

CONF_DIR="$ROOT/etc/conf.d"
LOCATIONS="$ROOT/etc/overleaf-locations.conf"
LANG_ENV="$ROOT/etc/lang.env"

if [ ! -f "$LOCATIONS" ]; then
  echo "[nginx-conf] 缺少 $LOCATIONS，无法生成 server 块" >&2
  exit 1
fi

mkdir -p "$CONF_DIR"
# 只清自己的产物：用户可能往 conf.d 里放别的 server 块，删了就是事故。
rm -f "$CONF_DIR"/aya-*.conf

if [ "$LAN_OPEN" = "1" ] || [ "$LAN_OPEN" = "true" ]; then
  LISTEN_ADDR="0.0.0.0"
else
  LISTEN_ADDR="127.0.0.1"
fi

# 关态的第二个监听点：NAT 接口。校验成 IPv4 点分格式再进配置——空串/回环/
# 乱值都不生成第二行（回环上面已经有了，乱值会让 nginx 起不来）。
BIND_IP=$(printf '%s' "$BIND_IP" | tr -d '[:space:]')
if [ "$LISTEN_ADDR" = "127.0.0.1" ] && [ "$BIND_IP" != "127.0.0.1" ] \
   && printf '%s' "$BIND_IP" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'; then
  NAT_LISTEN=1
else
  NAT_LISTEN=0
  BIND_IP=""
fi

# 品牌名里的单引号会把 sub_filter 的参数提前闭合，直接去掉。
BRAND=$(printf '%s' "$BRAND" | tr -d "'")

# ---------------------------------------------------------------------------
# 语言列表归一化：去空白、去空项、去重（大小写不敏感）、把 zh 兼容成 zh-CN、
# 把 en 摘出去（en 恒占主端口，由脚本自己补回首位）。
#
# 先 tr 成一行一个再交给 awk：awk 的字段分隔符是空白，逗号串整行会被当成
# 一个字段读进来（第一版就这么错了，于是生成出 aya-lang-en,zh-cn,ja.conf）。
# ---------------------------------------------------------------------------
LANGS=$(printf '%s' "$LANGS_RAW" | tr ',' '\n' | awk '
# 镜像内置的 18 种语言（小写）。不在这张表里的代码直接丢弃：
# 给它开一个端口只会得到一个「有端口但没有翻译」的界面，然后在页脚多出一条
# 点了没反应的选项——比不给端口更糟。
BEGIN {
  split("en zh-cn cs da de es fi fr it ja ko nl no pl pt ru sv tr", s, " ")
  for (i in s) supported[s[i]] = 1
}
{
  gsub(/[ \t\r]/, "", $0)
  if ($0 == "") next
  low = tolower($0)
  if (low == "zh") low = "zh-cn"
  if (low == "en") next
  if (!(low in supported)) next
  if (low in seen) next
  seen[low] = 1
  if (low == "zh-cn") code = "zh-CN"; else code = low
  out[n++] = code
}
END { for (i = 0; i < n; i++) print out[i] }')

# 完整有序列表（第 0 个是 en）。
FULL="en"
if [ -n "$LANGS" ]; then
  FULL="$FULL
$LANGS"
fi

# ---------------------------------------------------------------------------
# 子域键：en → www、zh-CN → zh，其余用自身代码。
# 这两个别名是历史约定，改了会让老配置升级后「语言消失」。
# ---------------------------------------------------------------------------
subdomain_key() {
  case "$1" in
    en) echo "www" ;;
    zh-CN) echo "zh" ;;
    *) echo "$1" ;;
  esac
}

# ---------------------------------------------------------------------------
# 生成每个语言的 server 块。
#
# 关键点：Host 头用 $http_host 而不是 $host。$host 不带端口，而 Overleaf 是按
# 映射里 URL 的 host（含端口）匹配界面语言的——用 $host 会让所有端口都判成
# 同一个语言，表现为「页脚切了日语但界面还是英文」。
#
# proxy_set_header Accept-Encoding "" 是必须的：sub_filter 无法处理已经被上游
# gzip 的响应，不清空这个头的话品牌替换与脚本注入会时灵时不灵（取决于上游
# 是否压缩），这种「偶发」最难查。
# ---------------------------------------------------------------------------
gen_server() {
  port="$1"
  code="$2"
  outfile="$3"
  # 关态双绑：回环（VM 内自检）+ NAT 接口（设备访问）。第二行由 NAT_LISTEN
  # 决定有无；空变量在 heredoc 里展开成空行，对 nginx 无害。
  if [ "$NAT_LISTEN" = "1" ]; then
    NAT_LISTEN_LINE="listen ${BIND_IP}:${port};"
  else
    NAT_LISTEN_LINE=""
  fi
  cat > "$outfile" <<EOF
# 由 ayakaleaf-nginx.sh 生成（语言 $code，端口 $port）。下次启动会整份覆盖。
server {
    listen ${LISTEN_ADDR}:${port};
    ${NAT_LISTEN_LINE}
    server_name _;

    proxy_http_version 1.1;
    proxy_set_header Host \$http_host;
    proxy_set_header X-Real-IP \$remote_addr;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_set_header Upgrade \$http_upgrade;
    proxy_set_header Connection \$connection_upgrade;
    proxy_set_header Accept-Encoding "";

    # 页脚语言链接的主机保持：语言映射里写的是 $LANG_HOST，若用户在别的
    # 主机名（localhost / 局域网 IP）下访问，点击语言会跨主机跳转而丢会话
    # Cookie。注入脚本把链接的 hostname 改回当前页面，只在「目标是本项目
    # 的语言端口」时才改，不会误伤外链。
    sub_filter '</head>' '<script>${LANG_JS}</script></head>';
    sub_filter 'Overleaf Community Edition' '${BRAND}';
    sub_filter 'DIGITAL SCIENCE' '${BRAND}';
    sub_filter 'Digital Science' '${BRAND}';
    sub_filter_once off;

    include ${LOCATIONS};
}
EOF
}

# 语言端口数组的 JS 文本（页脚链接识别用）。
PORTS_JS=""
i=0
for code in $FULL; do
  p=$((SITE_PORT + i))
  if [ -z "$PORTS_JS" ]; then
    PORTS_JS="\"$p\""
  else
    PORTS_JS="$PORTS_JS,\"$p\""
  fi
  i=$((i + 1))
done

LANG_JS="(function(){var ayakaPorts=[${PORTS_JS}];function fix(a){try{var u=new URL(a.href);if(u.hostname===location.hostname||ayakaPorts.indexOf(u.port)<0)return;u.hostname=location.hostname;a.href=u.href}catch(e){}}function run(){for(var l=document.links,i=0;i<l.length;i++)fix(l[i])}var q=false;function s(){if(q)return;q=true;requestAnimationFrame(function(){q=false;run()})}new MutationObserver(s).observe(document.documentElement,{childList:true,subtree:true});s()})()"

# ---------------------------------------------------------------------------
# 写盘。
# ---------------------------------------------------------------------------
i=0
for code in $FULL; do
  port=$((SITE_PORT + i))
  key=$(subdomain_key "$code")
  if [ "$i" = "0" ]; then
    gen_server "$port" "$code" "$CONF_DIR/aya-site.conf"
  else
    gen_server "$port" "$code" "$CONF_DIR/aya-lang-${key}.conf"
  fi
  i=$((i + 1))
done

# 语言映射 JSON：键为子域键，url 的 host 必须与 Host 头一致。
MAPPING="{"
i=0
for code in $FULL; do
  port=$((SITE_PORT + i))
  key=$(subdomain_key "$code")
  entry="\"$key\":{\"lngCode\":\"$code\",\"url\":\"http://${LANG_HOST}:${port}\"}"
  local_entry=""
  # 局域网开放时补一组 hide 的本机条目：页脚展示可分享地址，本机经 localhost
  # 访问仍要能识别语言。host 已经是 localhost 就不必重复。
  if [ "$LAN_OPEN" = "1" ] && [ "$LANG_HOST" != "localhost" ]; then
    local_entry=",\"${key}-local\":{\"lngCode\":\"$code\",\"url\":\"http://localhost:${port}\",\"hide\":true}"
  fi
  if [ "$i" = "0" ]; then
    MAPPING="${MAPPING}${entry}${local_entry}"
  else
    MAPPING="${MAPPING},${entry}${local_entry}"
  fi
  i=$((i + 1))
done
MAPPING="${MAPPING}}"

# 0600：映射本身不含机密，但环境文件目录里将来可能混入别的变量，
# 统一收紧权限比逐个判断更不容易出错。
umask 077
printf 'OVERLEAF_LANG_DOMAIN_MAPPING=%s\n' "$MAPPING" > "$LANG_ENV"

echo "[nginx-conf] listen=${LISTEN_ADDR}${BIND_IP:+ (+${BIND_IP})} sitePort=${SITE_PORT} host=${LANG_HOST} lanOpen=${LAN_OPEN} languages:"
for code in $FULL; do
  echo "[nginx-conf]   $code -> $(subdomain_key "$code")"
done
echo "[nginx-conf] 已生成 $(ls "$CONF_DIR"/aya-*.conf 2>/dev/null | wc -l) 个 server 块与 $LANG_ENV"
