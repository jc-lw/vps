#!/bin/bash
# 基于 https://github.com/jc-lw/vps/blob/main/vless.sh 修改
# 临时隧道版：不需要自有域名
#
# 形态：VLESS + WebSocket + TLS + Cloudflare 临时隧道（TryCloudflare）+ 优选地址
#   客户端 地址 = nova28.cf.090227.xyz:443（优选地址，可用 PREFERRED_HOST 改）
#   客户端 SNI / Host = xxxx.trycloudflare.com（cloudflared 自动生成的临时隧道域名）
#   源站 Xray 只监听 127.0.0.1 的明文 WS，由 cloudflared 主动连出到 Cloudflare，
#   所以不需要域名、不需要证书、不需要开放 443。
#   原脚本的 VLESS-Reality 直连保留作备用（默认 22233）。
#
# 重要：临时隧道域名在 cloudflared 每次重启/机器重启后都会变。
#   本脚本的守护进程会在域名变化时自动重写 Clash 订阅和链接文件，
#   客户端刷新订阅即可；手动导入的分享链接则需要重新导入。
#   临时隧道是 Cloudflare 的测试通道，无可用性保证，可能被限速。
#
# 用法：
#   bash vless-tunnel-preferred.sh
# 可选环境变量：
#   PREFERRED_HOST   优选地址，默认 nova28.cf.090227.xyz
#   ORIGIN_PORT      源站 WS 本地端口，默认 18080（只监听 127.0.0.1，不要开放公网）
#   WS_PATH          WebSocket 路径，默认随机生成并持久化
#   TUNNEL_PROTOCOL  cloudflared 协议，默认 http2（更稳）；也可填 quic / auto
#   ROTATE_UUID=1    轮换 UUID 和 WS 路径（节点信息泄露后用，旧链接随即失效）

set -uo pipefail

# ---------- 0. 参数（环境变量 > 持久化记录 > 默认值） ----------
ENV_PREFERRED_HOST="${PREFERRED_HOST:-}"
ENV_ORIGIN_PORT="${ORIGIN_PORT:-}"
ENV_WS_PATH="${WS_PATH:-}"
ENV_REALITY_PORT="${REALITY_PORT:-}"
ENV_DEST_SNI="${DEST_SNI:-}"
ENV_TUNNEL_PROTOCOL="${TUNNEL_PROTOCOL:-}"
ENV_ROTATE_UUID="${ROTATE_UUID:-}"
SUB_PORT="${SUB_PORT:-8081}"

PREFERRED_HOST=""; ORIGIN_PORT=""; WS_PATH=""
REALITY_PORT=""; DEST_SNI=""; TUNNEL_PROTOCOL=""
SERVER_IP=""; NODE_NAME=""

VARS_FILE="/usr/local/etc/xray/xray_vars.conf"
CONFIG_FILE="/usr/local/etc/xray/config.json"
SUB_DIR="/usr/local/etc/xray/sub"
DOMAIN_FILE="/usr/local/etc/xray/tunnel_domain.txt"
LINKS_FILE="/usr/local/etc/xray/links.txt"
GEN_BIN="/usr/local/bin/xray-gen-sub.sh"
RUN_BIN="/usr/local/bin/xray-cloudflared-run.sh"
LOG_FILE="/var/log/xray-cloudflared.log"

# ---------- 1. 检查 root、装依赖 ----------
if [ "$EUID" -ne 0 ]; then
    echo "请使用 root 用户运行此脚本"
    exit 1
fi

echo "正在准备环境..."
if command -v apt-get >/dev/null 2>&1; then
    apt-get update -y && apt-get install -y curl unzip python3 openssl ca-certificates
elif command -v yum >/dev/null 2>&1; then
    yum install -y curl unzip python3 openssl ca-certificates
else
    echo "错误：未找到 apt-get 或 yum，请先手动安装 curl unzip python3 openssl"
    exit 1
fi

echo "开始调用官方脚本安装/更新 Xray-core..."
TMP_INSTALL="$(mktemp /tmp/xray-install.XXXXXX.sh)"
if ! curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh -o "$TMP_INSTALL"; then
    echo "错误：下载 Xray 官方安装脚本失败"
    rm -f "$TMP_INSTALL"
    exit 1
fi
bash "$TMP_INSTALL" install
rm -f "$TMP_INSTALL"

if [ ! -x "/usr/local/bin/xray" ]; then
    echo "错误：Xray 核心文件未找到。"
    exit 1
fi

# ---------- 2. 安装 cloudflared（临时隧道客户端） ----------
case "$(uname -m)" in
    x86_64|amd64)   CF_ARCH="amd64" ;;
    aarch64|arm64)  CF_ARCH="arm64" ;;
    armv7l|armhf)   CF_ARCH="arm" ;;
    *)
        echo "错误：不支持的 CPU 架构 $(uname -m)，请手动安装 cloudflared 后重试"
        exit 1
        ;;
esac

echo "正在下载 cloudflared (linux-$CF_ARCH)..."
TMP_CF="$(mktemp /tmp/cloudflared.XXXXXX)"
if curl -fsSL "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-$CF_ARCH" -o "$TMP_CF" \
        && [ -s "$TMP_CF" ]; then
    install -m 0755 "$TMP_CF" /usr/local/bin/cloudflared
    echo "✅ cloudflared 已安装：$(/usr/local/bin/cloudflared --version 2>/dev/null | head -n 1)"
elif [ -x /usr/local/bin/cloudflared ]; then
    echo "⚠️  cloudflared 下载失败，继续使用已安装的版本：$(/usr/local/bin/cloudflared --version 2>/dev/null | head -n 1)"
else
    echo "错误：cloudflared 下载失败且本机未安装，临时隧道无法建立。"
    rm -f "$TMP_CF"
    exit 1
fi
rm -f "$TMP_CF"

# ---------- 3. 读取或生成核心参数（兼容原脚本和自有域名版的 vars） ----------
mkdir -p /usr/local/etc/xray "$SUB_DIR"

UUID=""; PRIVATE_KEY=""; PUBLIC_KEY=""; SHORT_ID=""; PORT=""
if [ -f "$VARS_FILE" ]; then
    echo "✅ 检测到已有的配置记录，直接读取并固定使用..."
    # shellcheck disable=SC1090
    source "$VARS_FILE"
fi

PREFERRED_HOST="${ENV_PREFERRED_HOST:-${PREFERRED_HOST:-nova28.cf.090227.xyz}}"
ORIGIN_PORT="${ENV_ORIGIN_PORT:-${ORIGIN_PORT:-18080}}"
WS_PATH="${ENV_WS_PATH:-${WS_PATH:-}}"
REALITY_PORT="${ENV_REALITY_PORT:-${REALITY_PORT:-${PORT:-22233}}}"
DEST_SNI="${ENV_DEST_SNI:-${DEST_SNI:-apps.apple.com}}"
TUNNEL_PROTOCOL="${ENV_TUNNEL_PROTOCOL:-${TUNNEL_PROTOCOL:-http2}}"

if [ "$ENV_ROTATE_UUID" = "1" ]; then
    echo "🔄 ROTATE_UUID=1：正在轮换 UUID 和 WS 路径，旧链接将失效..."
    UUID=""
    [ -z "$ENV_WS_PATH" ] && WS_PATH=""
fi

if [ -z "${UUID:-}" ]; then
    echo "🆕 初次运行或未找到历史记录，正在生成固定的节点参数..."
    UUID="$(/usr/local/bin/xray uuid 2>/dev/null || true)"
    [ -z "$UUID" ] && UUID="$(cat /proc/sys/kernel/random/uuid)"
fi
if [ -z "${PRIVATE_KEY:-}" ] || [ -z "${PUBLIC_KEY:-}" ]; then
    KEYS="$(/usr/local/bin/xray x25519 2>&1)"
    PRIVATE_KEY="$(echo "$KEYS" | grep -iE 'Private' | awk -F ':' '{print $2}' | tr -d ' \r')"
    PUBLIC_KEY="$(echo "$KEYS" | grep -iE 'Public|Password' | awk -F ':' '{print $2}' | tr -d ' \r')"
    if [ -z "$PRIVATE_KEY" ] || [ -z "$PUBLIC_KEY" ]; then
        echo "提取密钥失败，请检查脚本兼容性。"
        exit 1
    fi
fi
# 原脚本把 SHORT_ID 写死为公开值；新装改为随机，已有记录则沿用
[ -z "${SHORT_ID:-}" ] && SHORT_ID="$(openssl rand -hex 4)"
[ -z "${WS_PATH:-}" ] && WS_PATH="/$(openssl rand -hex 8)"
case "$WS_PATH" in
    /*) ;;
    *) WS_PATH="/$WS_PATH" ;;
esac
if echo "$WS_PATH" | grep -qE '[[:space:]?#]'; then
    echo "错误：WS_PATH 不能包含空格、? 或 #：'$WS_PATH'"
    exit 1
fi
case "$TUNNEL_PROTOCOL" in
    http2|quic|auto) ;;
    *)
        echo "错误：TUNNEL_PROTOCOL 只能是 http2 / quic / auto，当前是 '$TUNNEL_PROTOCOL'"
        exit 1
        ;;
esac

# 服务器 IP 与地区（沿用原脚本逻辑；每次运行刷新，写入 vars 供守护进程用）
SERVER_IP="$(curl -fsS --max-time 5 https://api.ipify.org || curl -fsS --max-time 5 https://ipv4.icanhazip.com || true)"
SERVER_IP="$(echo "$SERVER_IP" | tr -d ' \r\n')"
[ -z "$SERVER_IP" ] && SERVER_IP="$(hostname -I 2>/dev/null | awk '{print $1}')"

echo "正在获取服务器所在地区及城市..."
NODE_NAME="$(curl -fsS --max-time 5 'http://ip-api.com/json/?lang=zh-CN' | python3 -c "
import sys, json
try:
    data = json.load(sys.stdin)
    print(f\"{data.get('country', '未知国家')}：{data.get('city', '未知城市')} VLESS\")
except Exception:
    print('未知地区 VLESS')
" 2>/dev/null || echo '未知地区 VLESS')"
[ -z "$NODE_NAME" ] && NODE_NAME="未知地区 VLESS"

{
    printf 'UUID=%q\n' "$UUID"
    printf 'PRIVATE_KEY=%q\n' "$PRIVATE_KEY"
    printf 'PUBLIC_KEY=%q\n' "$PUBLIC_KEY"
    printf 'SHORT_ID=%q\n' "$SHORT_ID"
    printf 'REALITY_PORT=%q\n' "$REALITY_PORT"
    printf 'DEST_SNI=%q\n' "$DEST_SNI"
    printf 'WS_PATH=%q\n' "$WS_PATH"
    printf 'ORIGIN_PORT=%q\n' "$ORIGIN_PORT"
    printf 'TUNNEL_PROTOCOL=%q\n' "$TUNNEL_PROTOCOL"
    printf 'PREFERRED_HOST=%q\n' "$PREFERRED_HOST"
    printf 'SERVER_IP=%q\n' "$SERVER_IP"
    printf 'NODE_NAME=%q\n' "$NODE_NAME"
    printf 'SUB_PORT=%q\n' "$SUB_PORT"
} > "$VARS_FILE"
chmod 600 "$VARS_FILE"
echo "✅ 参数已固化保存至 $VARS_FILE"

# ---------- 4. 写入 Xray 配置 ----------
# 入站 1：VLESS-WS 明文，只监听 127.0.0.1，外部只能经临时隧道进来；
#         不设 host 校验，因为临时隧道域名每次重启都会变，靠随机 WS_PATH 把关。
# 入站 2：原脚本的 VLESS-Reality 直连，保留作备用。
cat > "$CONFIG_FILE" <<EOF
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    {
      "tag": "vless-ws-tunnel",
      "listen": "127.0.0.1",
      "port": $ORIGIN_PORT,
      "protocol": "vless",
      "settings": {
        "clients": [ { "id": "$UUID" } ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "ws",
        "security": "none",
        "wsSettings": {
          "acceptProxyProtocol": false,
          "path": "$WS_PATH"
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"]
      }
    },
    {
      "tag": "vless-reality-direct",
      "listen": "0.0.0.0",
      "port": $REALITY_PORT,
      "protocol": "vless",
      "settings": {
        "clients": [ { "id": "$UUID", "flow": "xtls-rprx-vision" } ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "dest": "$DEST_SNI:443",
          "xver": 0,
          "serverNames": ["$DEST_SNI"],
          "privateKey": "$PRIVATE_KEY",
          "shortIds": ["$SHORT_ID"]
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"]
      }
    }
  ],
  "outbounds": [
    { "protocol": "freedom", "tag": "direct" },
    { "protocol": "blackhole", "tag": "blocked" }
  ]
}
EOF

echo "正在校验 Xray 配置..."
if ! /usr/local/bin/xray run -test -config "$CONFIG_FILE"; then
    echo "错误：Xray 配置校验失败，未重启服务，请检查上面的报错。"
    exit 1
fi

# ---------- 5. 订阅/链接生成器（隧道域名变化时自动重写） ----------
cat > "$GEN_BIN" <<'GENEOF'
#!/bin/bash
# 用法：xray-gen-sub.sh <临时隧道域名>
# 根据持久化参数 + 当前隧道域名，重写 Clash 订阅、分享链接和域名记录。
set -uo pipefail

TUNNEL_DOMAIN="${1:-}"
VARS_FILE="${VARS_FILE:-/usr/local/etc/xray/xray_vars.conf}"
SUB_DIR="${SUB_DIR:-/usr/local/etc/xray/sub}"
DOMAIN_FILE="${DOMAIN_FILE:-/usr/local/etc/xray/tunnel_domain.txt}"
LINKS_FILE="${LINKS_FILE:-/usr/local/etc/xray/links.txt}"

if ! echo "$TUNNEL_DOMAIN" | grep -qE '^[a-z0-9-]+\.trycloudflare\.com$'; then
    echo "xray-gen-sub: 隧道域名格式不正确：'$TUNNEL_DOMAIN'" >&2
    exit 1
fi
# shellcheck disable=SC1090
source "$VARS_FILE"
mkdir -p "$SUB_DIR" "$(dirname "$DOMAIN_FILE")"

WS_PATH_ENCODED="$(python3 -c "
import sys, urllib.parse
print(urllib.parse.quote(sys.argv[1], safe=''))
" "$WS_PATH")"
PREFERRED_NAME_ENCODED="$(python3 -c "
import sys, urllib.parse
print(urllib.parse.quote(sys.argv[1], safe=''))
" "$NODE_NAME 优选隧道")"
REALITY_NAME_ENCODED="$(python3 -c "
import sys, urllib.parse
print(urllib.parse.quote(sys.argv[1], safe=''))
" "$NODE_NAME Reality直连")"

# 关键：地址 = 优选地址，SNI / Host = 临时隧道域名，path 与源站一致
PREFERRED_LINK="vless://${UUID}@${PREFERRED_HOST}:443?encryption=none&security=tls&sni=${TUNNEL_DOMAIN}&fp=chrome&type=ws&host=${TUNNEL_DOMAIN}&path=${WS_PATH_ENCODED}#${PREFERRED_NAME_ENCODED}"
REALITY_LINK="vless://${UUID}@${SERVER_IP}:${REALITY_PORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${DEST_SNI}&fp=chrome&pbk=${PUBLIC_KEY}&sid=${SHORT_ID}&type=tcp&headerType=none#${REALITY_NAME_ENCODED}"

cat > "$SUB_DIR/clash.yaml" <<CLASHEOF
proxies:
  - name: "$NODE_NAME 优选隧道"
    type: vless
    server: $PREFERRED_HOST
    port: 443
    uuid: $UUID
    network: ws
    tls: true
    udp: true
    servername: $TUNNEL_DOMAIN
    client-fingerprint: chrome
    ws-opts:
      path: "$WS_PATH"
      headers:
        Host: $TUNNEL_DOMAIN
  - name: "$NODE_NAME Reality直连"
    type: vless
    server: $SERVER_IP
    port: $REALITY_PORT
    uuid: $UUID
    network: tcp
    tls: true
    udp: true
    flow: xtls-rprx-vision
    servername: $DEST_SNI
    client-fingerprint: chrome
    reality-opts:
      public-key: $PUBLIC_KEY
      short-id: $SHORT_ID
CLASHEOF

# 必须加引号：链接里有 &，不加引号时 source 这个文件会把 & 当成
# 后台命令分隔符，PREFERRED_LINK 赋值进不了当前 shell（曾导致
# 安装脚本最后输出时报 PREFERRED_LINK: unbound variable）。
# 链接本身不含双引号和 $，用双引号包裹后 cat 出来也能直接复制。
{
    printf 'TUNNEL_DOMAIN="%s"\n' "$TUNNEL_DOMAIN"
    printf 'PREFERRED_LINK="%s"\n' "$PREFERRED_LINK"
    printf 'REALITY_LINK="%s"\n' "$REALITY_LINK"
} > "$LINKS_FILE"
chmod 600 "$LINKS_FILE"
echo "$TUNNEL_DOMAIN" > "$DOMAIN_FILE"
GENEOF
chmod 0755 "$GEN_BIN"

# ---------- 6. cloudflared 守护进程包装器 ----------
cat > "$RUN_BIN" <<'WRAPEOF'
#!/bin/bash
# 启动临时隧道，解析出 trycloudflare 域名后自动更新订阅，再常驻等待。
set -uo pipefail

VARS_FILE="${VARS_FILE:-/usr/local/etc/xray/xray_vars.conf}"
DOMAIN_FILE="${DOMAIN_FILE:-/usr/local/etc/xray/tunnel_domain.txt}"
LOG_FILE="${LOG_FILE:-/var/log/xray-cloudflared.log}"
GEN_BIN="${GEN_BIN:-/usr/local/bin/xray-gen-sub.sh}"
CLOUDFLARED_BIN="${CLOUDFLARED_BIN:-/usr/local/bin/cloudflared}"

# shellcheck disable=SC1090
source "$VARS_FILE"
ORIGIN_PORT="${ORIGIN_PORT:-18080}"
TUNNEL_PROTOCOL="${TUNNEL_PROTOCOL:-http2}"

mkdir -p "$(dirname "$LOG_FILE")" "$(dirname "$DOMAIN_FILE")"
# 旧域名随旧进程一起失效，先删掉，避免订阅里留着连不上的地址被误用
rm -f "$DOMAIN_FILE"
: > "$LOG_FILE"

"$CLOUDFLARED_BIN" tunnel --no-autoupdate \
    --protocol "$TUNNEL_PROTOCOL" \
    --url "http://127.0.0.1:$ORIGIN_PORT" >>"$LOG_FILE" 2>&1 &
CF_PID=$!

trap 'kill "$CF_PID" 2>/dev/null; exit 0' TERM INT

FOUND=""
for _ in $(seq 1 90); do
    if ! kill -0 "$CF_PID" 2>/dev/null; then
        echo "cloudflared 已退出，日志见 $LOG_FILE" >&2
        wait "$CF_PID"
        exit $?
    fi
    FOUND="$(grep -Eo 'https://[a-z0-9-]+\.trycloudflare\.com' "$LOG_FILE" 2>/dev/null | tail -n 1 | sed 's#https://##')"
    if [ -n "$FOUND" ]; then
        echo "临时隧道域名：$FOUND"
        "$GEN_BIN" "$FOUND" || echo "警告：订阅生成失败" >&2
        break
    fi
    sleep 1
done
if [ -z "$FOUND" ]; then
    echo "警告：90 秒内未解析到临时隧道域名，日志见 $LOG_FILE" >&2
fi

wait "$CF_PID"
exit $?
WRAPEOF
chmod 0755 "$RUN_BIN"

# ---------- 7. systemd 服务 ----------
cat > /etc/systemd/system/xray-cloudflared.service <<EOF
[Unit]
Description=Cloudflare Quick Tunnel for Xray VLESS-WS
After=network-online.target xray.service
Wants=network-online.target

[Service]
Type=simple
User=root
ExecStart=$RUN_BIN
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

cat > /etc/systemd/system/xray-sub.service <<EOF
[Unit]
Description=Xray Local Clash Subscription Server
After=network.target

[Service]
Type=simple
User=root
WorkingDirectory=$SUB_DIR
ExecStart=/usr/bin/python3 -m http.server $SUB_PORT
Restart=always

[Install]
WantedBy=multi-user.target
EOF

# 防火墙：只放行 Reality 和订阅；源站 WS 在 127.0.0.1，不开放，443 也不需要
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow "$REALITY_PORT/tcp" >/dev/null 2>&1 || true
    ufw allow "$SUB_PORT/tcp" >/dev/null 2>&1 || true
fi
if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --permanent --add-port="$REALITY_PORT/tcp" >/dev/null 2>&1 || true
    firewall-cmd --permanent --add-port="$SUB_PORT/tcp" >/dev/null 2>&1 || true
    firewall-cmd --reload >/dev/null 2>&1 || true
fi

echo "正在启动 Xray、临时隧道和订阅服务..."
systemctl daemon-reload
systemctl enable xray xray-cloudflared xray-sub
systemctl restart xray
systemctl restart xray-cloudflared
systemctl restart xray-sub

# ---------- 8. 等待临时隧道域名生成 ----------
echo "正在等待 Cloudflare 分配临时隧道域名（最多 90 秒）..."
TUNNEL_DOMAIN=""
for _ in $(seq 1 90); do
    if [ -s "$DOMAIN_FILE" ] && [ -s "$LINKS_FILE" ]; then
        TUNNEL_DOMAIN="$(cat "$DOMAIN_FILE")"
        break
    fi
    sleep 1
done

LOCAL_SUB_URL="http://${SERVER_IP}:${SUB_PORT}/clash.yaml"

echo ""
echo "=================================================="
if [ -n "$TUNNEL_DOMAIN" ]; then
    PREFERRED_LINK=""; REALITY_LINK=""
    # shellcheck disable=SC1090
    source "$LINKS_FILE"
    echo " Xray VLESS 优选（临时隧道）部署完成！"
    echo "=================================================="
    echo "临时隧道域名       : $TUNNEL_DOMAIN"
    echo "优选地址 (Address) : $PREFERRED_HOST"
    echo "连接端口 (Port)    : 443"
    echo "SNI / Host         : $TUNNEL_DOMAIN"
    echo "WebSocket 路径     : $WS_PATH"
    echo "用户 ID (UUID)     : $UUID"
    echo "生成节点名称       : $NODE_NAME 优选隧道"
    echo "=================================================="
    echo "Xray 运行状态      : $(systemctl is-active xray 2>/dev/null || echo unknown)"
    echo "临时隧道状态       : $(systemctl is-active xray-cloudflared 2>/dev/null || echo unknown)"
    echo "本地订阅服务状态   : $(systemctl is-active xray-sub 2>/dev/null || echo unknown)"
    echo "=================================================="
    echo -e "👉 \033[33mClash 本地订阅链接（域名变了会自动更新，客户端刷新即可）:\033[0m"
    echo -e "\033[36m$LOCAL_SUB_URL\033[0m"
    echo "   ⚠️ 订阅是明文 HTTP 且地址可猜，里面含 UUID；不用时建议关掉："
    echo "      systemctl disable --now xray-sub，并封掉 $SUB_PORT 端口"
    echo ""
    echo -e "👉 \033[33m优选隧道节点分享链接 (小火箭 / V2rayN):\033[0m"
    echo -e "\033[32m$PREFERRED_LINK\033[0m"
    echo ""
    echo -e "👉 \033[33mReality 直连备用链接:\033[0m"
    echo -e "\033[32m$REALITY_LINK\033[0m"
    echo "=================================================="
    echo "⚠️ 临时隧道域名在重启后会变：用订阅的刷新一下就行；"
    echo "   手动导入链接的，重启后重新运行本脚本或查看 $LINKS_FILE 拿新链接。"
else
    echo " ⚠️ 临时隧道域名暂未生成，Reality 直连不受影响。"
    echo "=================================================="
    echo "请查看隧道日志排查：tail -n 50 $LOG_FILE"
    echo "常见原因：VPS 出站被拦（cloudflared 需连 Cloudflare 7844 端口）、"
    echo "          临时隧道被限速、网络无法访问 Cloudflare。"
    echo "修复后重启隧道：systemctl restart xray-cloudflared"
    echo "然后查看新链接：cat $LINKS_FILE"
    echo "Xray 运行状态      : $(systemctl is-active xray 2>/dev/null || echo unknown)"
    echo "临时隧道状态       : $(systemctl is-active xray-cloudflared 2>/dev/null || echo unknown)"
fi
echo "=================================================="
