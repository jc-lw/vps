#!/bin/bash
# 基于 https://github.com/jc-lw/vps/blob/main/vless.sh 修改
# 修改目标：VLESS + WebSocket + TLS，经 Cloudflare CDN 使用优选地址
#
# 为什么不能只把原 Reality 节点的地址换成优选地址？
#   Reality 是直连 VPS 的 TCP 协议，客户端地址必须指向 VPS 本身。
#   nova28.cf.090227.xyz 是 Cloudflare 优选入口，指向 Cloudflare 边缘节点，
#   不是你的 VPS。把它填进 Reality 节点，流量会去 Cloudflare，
#   到不了源站的 Reality 入站，握手必然失败。
#   优选地址的正确用法是：VLESS-WS-TLS + Cloudflare 代理（橙色云），
#   客户端「地址」填优选地址，「SNI / Host」仍填你自己托管在
#   Cloudflare 的域名，Cloudflare 按 SNI/Host 把流量转回你的 VPS。
#
# 使用前必须准备：
#   1. 一个已托管到 Cloudflare 的域名，例如 vless.example.com
#   2. 在 Cloudflare DNS 里给该域名加 A 记录指向本机公网 IP，
#      并开启代理（橙色云朵），不能是仅 DNS（灰色云朵）
#   3. Cloudflare「SSL/TLS 加密模式」选 Full（完全），不要选 Flexible，
#      也不要选 Full (Strict)：源站用的是自签证书，Strict 会校验失败
#   4. VPS 放行 443/tcp（优选节点）和 22233/tcp（Reality 直连备用）
#
# 用法：
#   DOMAIN=vless.example.com bash vless-preferred.sh
#   或直接 bash vless-preferred.sh，按提示输入域名
# 可选环境变量：
#   PREFERRED_HOST  优选地址，默认 nova28.cf.090227.xyz
#   WS_PORT         源站/客户端端口，默认 443；
#                   若 443 被占用可用 Cloudflare 支持的 HTTPS 端口，
#                   如 8443、2053、2083、2087、2096（客户端端口随之变化）
#   WS_PATH         WebSocket 路径，默认随机生成并持久化

set -uo pipefail

# ---------- 0. 可调参数 ----------
# 先只记录环境变量里显式传入的值，默认值等读完持久化记录后再补，
# 否则重跑时默认值会盖掉上次保存的端口/优选地址等设置。
ENV_PREFERRED_HOST="${PREFERRED_HOST:-}"
ENV_DOMAIN="${DOMAIN:-}"
ENV_WS_PORT="${WS_PORT:-}"
ENV_WS_PATH="${WS_PATH:-}"
ENV_REALITY_PORT="${REALITY_PORT:-}"
ENV_DEST_SNI="${DEST_SNI:-}"
SUB_PORT="${SUB_PORT:-8081}"
PREFERRED_HOST=""; DOMAIN=""; WS_PORT=""; WS_PATH=""
REALITY_PORT=""; DEST_SNI=""

VARS_FILE="/usr/local/etc/xray/xray_vars.conf"
CONFIG_FILE="/usr/local/etc/xray/config.json"
CERT_DIR="/usr/local/etc/xray/cert"
SUB_DIR="/usr/local/etc/xray/sub"

# ---------- 1. 检查 root 权限 ----------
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

# ---------- 2. 读取或生成核心参数（持久化，兼容原脚本的 vars 文件） ----------
mkdir -p /usr/local/etc/xray "$CERT_DIR" "$SUB_DIR"

UUID=""; PRIVATE_KEY=""; PUBLIC_KEY=""; SHORT_ID=""; PORT=""
if [ -f "$VARS_FILE" ]; then
    echo "✅ 检测到已有的配置记录，直接读取并固定使用..."
    # shellcheck disable=SC1090
    source "$VARS_FILE"
fi

# 优先级：环境变量 > 持久化记录 > 默认值
# 兼容原脚本：Reality 端口原变量名是 PORT
PREFERRED_HOST="${ENV_PREFERRED_HOST:-${PREFERRED_HOST:-nova28.cf.090227.xyz}}"
DOMAIN="${ENV_DOMAIN:-${DOMAIN:-}}"
WS_PORT="${ENV_WS_PORT:-${WS_PORT:-443}}"
WS_PATH="${ENV_WS_PATH:-${WS_PATH:-}}"
REALITY_PORT="${ENV_REALITY_PORT:-${REALITY_PORT:-${PORT:-22233}}}"
DEST_SNI="${ENV_DEST_SNI:-${DEST_SNI:-apps.apple.com}}"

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

# ---------- 3. 域名：优选模式必需 ----------
# 去掉用户可能误输入的协议头、路径和末尾点
DOMAIN="$(echo "${DOMAIN:-}" | sed -E 's#^[a-zA-Z]+://##; s#/.*$##; s/\.$//')"
if [ -z "$DOMAIN" ]; then
    echo ""
    echo "优选模式需要一个已托管到 Cloudflare 的域名（橙色云代理到本机）。"
    echo "优选地址 $PREFERRED_HOST 只填在客户端「地址」里，SNI/Host 必须填这个域名。"
    if [ -r /dev/tty ]; then
        read -r -p "请输入域名（例如 vless.example.com）: " DOMAIN < /dev/tty
        DOMAIN="$(echo "$DOMAIN" | sed -E 's#^[a-zA-Z]+://##; s#/.*$##; s/\.$//')"
    fi
fi
if ! echo "$DOMAIN" | grep -qE '^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$'; then
    echo "错误：域名格式不正确：'$DOMAIN'"
    echo "用法示例：DOMAIN=vless.example.com bash vless-preferred.sh"
    exit 1
fi
if [ "$DOMAIN" = "$PREFERRED_HOST" ]; then
    echo "错误：DOMAIN 不能填优选地址本身，要填你自己托管在 Cloudflare 的域名。"
    exit 1
fi
case "$WS_PATH" in
    /*) ;;
    *) WS_PATH="/$WS_PATH" ;;
esac
if echo "$WS_PATH" | grep -qE '[[:space:]?#]'; then
    echo "错误：WS_PATH 不能包含空格、? 或 #：'$WS_PATH'"
    exit 1
fi
case "$WS_PORT" in
    443|2053|2083|2087|2096|8443) ;;
    *)
        echo "警告：WS_PORT=$WS_PORT 不是 Cloudflare 支持的 HTTPS 端口"
        echo "      （443/2053/2083/2087/2096/8443），经 Cloudflare 代理大概率连不上。"
        ;;
esac

# 保存参数供下次复用（%q 安全引用，避免特殊字符破坏 vars 文件）
{
    printf 'UUID=%q\n' "$UUID"
    printf 'PRIVATE_KEY=%q\n' "$PRIVATE_KEY"
    printf 'PUBLIC_KEY=%q\n' "$PUBLIC_KEY"
    printf 'SHORT_ID=%q\n' "$SHORT_ID"
    printf 'REALITY_PORT=%q\n' "$REALITY_PORT"
    printf 'DEST_SNI=%q\n' "$DEST_SNI"
    printf 'DOMAIN=%q\n' "$DOMAIN"
    printf 'WS_PATH=%q\n' "$WS_PATH"
    printf 'WS_PORT=%q\n' "$WS_PORT"
    printf 'PREFERRED_HOST=%q\n' "$PREFERRED_HOST"
} > "$VARS_FILE"
chmod 600 "$VARS_FILE"
echo "✅ 参数已固化保存至 $VARS_FILE"

# ---------- 4. 源站自签证书（Cloudflare Full 模式回源用） ----------
CERT_FILE="$CERT_DIR/cert.pem"
KEY_FILE="$CERT_DIR/key.pem"
CERT_MARKER="$CERT_DIR/domain.txt"
if [ ! -f "$CERT_FILE" ] || [ ! -f "$KEY_FILE" ] || [ "$(cat "$CERT_MARKER" 2>/dev/null)" != "$DOMAIN" ]; then
    echo "正在为 $DOMAIN 生成源站自签证书..."
    if ! openssl req -x509 -newkey rsa:2048 -nodes \
            -keyout "$KEY_FILE" -out "$CERT_FILE" -days 3650 \
            -subj "/CN=$DOMAIN" -addext "subjectAltName=DNS:$DOMAIN" 2>/dev/null; then
        # 老版本 openssl 不支持 -addext 时退回无 SAN 的写法
        openssl req -x509 -newkey rsa:2048 -nodes \
            -keyout "$KEY_FILE" -out "$CERT_FILE" -days 3650 \
            -subj "/CN=$DOMAIN" 2>/dev/null
    fi
    echo "$DOMAIN" > "$CERT_MARKER"
    chmod 644 "$CERT_FILE"
    chmod 600 "$KEY_FILE"
fi

# ---------- 5. 写入 Xray 配置 ----------
# 入站 1：VLESS-WS-TLS（优选节点，客户端经优选地址 + Cloudflare 到这里）
# 入站 2：原脚本的 VLESS-Reality 直连，保留作备用，优选入口失效时可切回。
#         不需要的话删掉第二个 inbound，并删掉订阅里第二个节点。
cat > "$CONFIG_FILE" <<EOF
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    {
      "tag": "vless-ws-preferred",
      "listen": "0.0.0.0",
      "port": $WS_PORT,
      "protocol": "vless",
      "settings": {
        "clients": [ { "id": "$UUID" } ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "ws",
        "security": "tls",
        "tlsSettings": {
          "alpn": ["http/1.1"],
          "certificates": [
            { "certificateFile": "$CERT_FILE", "keyFile": "$KEY_FILE" }
          ]
        },
        "wsSettings": {
          "acceptProxyProtocol": false,
          "path": "$WS_PATH",
          "host": "$DOMAIN"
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

# 若本机防火墙处于启用状态，顺手放行端口（没启用则跳过，不强行开启）
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow "$WS_PORT/tcp" >/dev/null 2>&1 || true
    ufw allow "$REALITY_PORT/tcp" >/dev/null 2>&1 || true
    ufw allow "$SUB_PORT/tcp" >/dev/null 2>&1 || true
fi
if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --permanent --add-port="$WS_PORT/tcp" >/dev/null 2>&1 || true
    firewall-cmd --permanent --add-port="$REALITY_PORT/tcp" >/dev/null 2>&1 || true
    firewall-cmd --permanent --add-port="$SUB_PORT/tcp" >/dev/null 2>&1 || true
    firewall-cmd --reload >/dev/null 2>&1 || true
fi

# ---------- 6. 重启 Xray 服务 ----------
echo "正在启动 Xray 服务..."
systemctl daemon-reload
systemctl enable xray
systemctl restart xray
sleep 2

# ---------- 7. 获取服务器 IP 与地区（沿用原脚本逻辑） ----------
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

# 域名解析提醒：若域名直接解析到本机 IP，多半没开橙色云代理
DOMAIN_IP="$(python3 -c "
import socket, sys
try:
    print(socket.gethostbyname(sys.argv[1]))
except Exception:
    pass
" "$DOMAIN" 2>/dev/null || true)"
if [ -n "$DOMAIN_IP" ] && [ "$DOMAIN_IP" = "$SERVER_IP" ]; then
    echo "⚠️  $DOMAIN 当前直接解析到本机 IP $SERVER_IP，看起来没开 Cloudflare 代理。"
    echo "    请在 Cloudflare DNS 里把这条 A 记录的云朵点成橙色（已代理），否则优选地址连不进来。"
fi

# ---------- 8. 生成分享链接 ----------
# 关键：地址 = 优选地址，SNI / Host = 自己的域名，path 必须与源站一致
WS_PATH_ENCODED="$(python3 -c "
import sys, urllib.parse
print(urllib.parse.quote(sys.argv[1], safe=''))
" "$WS_PATH")"
PREFERRED_NAME_ENCODED="$(python3 -c "
import sys, urllib.parse
print(urllib.parse.quote(sys.argv[1], safe=''))
" "$NODE_NAME 优选")"
REALITY_NAME_ENCODED="$(python3 -c "
import sys, urllib.parse
print(urllib.parse.quote(sys.argv[1], safe=''))
" "$NODE_NAME Reality直连")"

PREFERRED_LINK="vless://${UUID}@${PREFERRED_HOST}:${WS_PORT}?encryption=none&security=tls&sni=${DOMAIN}&fp=chrome&type=ws&host=${DOMAIN}&path=${WS_PATH_ENCODED}#${PREFERRED_NAME_ENCODED}"
REALITY_LINK="vless://${UUID}@${SERVER_IP}:${REALITY_PORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${DEST_SNI}&fp=chrome&pbk=${PUBLIC_KEY}&sid=${SHORT_ID}&type=tcp&headerType=none#${REALITY_NAME_ENCODED}"

# ---------- 9. 本地 Clash 订阅服务（沿用原脚本，节点改为优选在前） ----------
echo "正在配置本地 Clash 订阅服务..."
mkdir -p "$SUB_DIR"
cat > "$SUB_DIR/clash.yaml" <<EOF
proxies:
  - name: "$NODE_NAME 优选"
    type: vless
    server: $PREFERRED_HOST
    port: $WS_PORT
    uuid: $UUID
    network: ws
    tls: true
    udp: true
    servername: $DOMAIN
    client-fingerprint: chrome
    ws-opts:
      path: "$WS_PATH"
      headers:
        Host: $DOMAIN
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

systemctl daemon-reload
systemctl enable xray-sub
systemctl restart xray-sub
LOCAL_SUB_URL="http://${SERVER_IP}:${SUB_PORT}/clash.yaml"

# ---------- 10. 输出信息 ----------
echo ""
echo "=================================================="
echo " Xray VLESS 优选（WS+TLS+Cloudflare）部署完成！"
echo "=================================================="
echo "优选地址 (Address) : $PREFERRED_HOST"
echo "连接端口 (Port)    : $WS_PORT"
echo "SNI / Host         : $DOMAIN"
echo "WebSocket 路径     : $WS_PATH"
echo "用户 ID (UUID)     : $UUID"
echo "生成节点名称       : $NODE_NAME 优选"
echo "--------------------------------------------------"
echo "源站域名应解析到   : $SERVER_IP（Cloudflare A 记录，橙色云代理）"
echo "Cloudflare 加密模式: Full（完全），不要用 Flexible / Full (Strict)"
echo "=================================================="
echo "Xray 运行状态      : $(systemctl is-active xray 2>/dev/null || echo unknown)"
echo "本地订阅服务状态   : $(systemctl is-active xray-sub 2>/dev/null || echo unknown)"
echo "=================================================="
echo -e "👉 \033[33mClash 本地订阅链接:\033[0m"
echo -e "\033[36m$LOCAL_SUB_URL\033[0m"
echo "   ⚠️ 订阅是明文 HTTP 且地址可猜，里面含 UUID；不用时建议关掉："
echo "      systemctl disable --now xray-sub，并封掉 $SUB_PORT 端口"
echo ""
echo -e "👉 \033[33m优选节点分享链接 (小火箭 / V2rayN):\033[0m"
echo -e "\033[32m$PREFERRED_LINK\033[0m"
echo ""
echo -e "👉 \033[33mReality 直连备用链接:\033[0m"
echo -e "\033[32m$REALITY_LINK\033[0m"
echo "=================================================="
echo "连不上时先查：①域名橙色云是否开启 ②加密模式是否 Full"
echo "              ③VPS 是否放行 $WS_PORT/tcp ④客户端 SNI/Host 是否为 $DOMAIN"
