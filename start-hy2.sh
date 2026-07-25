#!/usr/bin/env bash
set -Eeuo pipefail

# ============================================================
# Katabump / Pterodactyl 容器专用 Hysteria 2 一键启动脚本
#
# 功能：
#   1. 无需 root、systemd、OpenRC、iptables
#   2. 自动识别面板分配的公网 IP 与端口
#   3. 自动下载适合当前 CPU 架构的 Hysteria 2
#   4. 自动生成并持久化密码、自签名证书和配置
#   5. 自动生成 hysteria2:// 分享链接并发送到 Telegram
#   6. 最后以前台方式运行，保持 Katabump 服务器在线
#
# 推荐在 Katabump Startup Command 中运行：
#   bash <(curl -fsSL https://raw.githubusercontent.com/你的用户名/仓库/main/katabump-hy2-auto.sh)
# ============================================================

# -------------------- 可通过环境变量覆盖 --------------------
HY2_SNI="${HY2_SNI:-apps.apple.com}"
HY2_MASQUERADE_URL="${HY2_MASQUERADE_URL:-https://apps.apple.com/}"
HY2_BANDWIDTH_UP="${HY2_BANDWIDTH_UP:-10 gbps}"
HY2_BANDWIDTH_DOWN="${HY2_BANDWIDTH_DOWN:-10 gbps}"

# latest = 每次启动自动查询 GitHub 最新稳定版；查询失败则使用回退版本
HYSTERIA_VERSION="${HYSTERIA_VERSION:-latest}"
HYSTERIA_FALLBACK_VERSION="${HYSTERIA_FALLBACK_VERSION:-app/v2.9.2}"

# 可以直接通过环境变量指定；未指定时自动识别/生成
HY2_PORT="${HY2_PORT:-}"
HY2_PUBLIC_IP="${HY2_PUBLIC_IP:-}"
HY2_PASSWORD="${HY2_PASSWORD:-}"
TG_BOT_TOKEN="${TG_BOT_TOKEN:-}"
TG_CHAT_ID="${TG_CHAT_ID:-}"

# 默认安装到当前用户家目录，不要求 root
HOME_DIR="${HOME:-/home/container}"
BASE_DIR="${HY2_BASE_DIR:-${HOME_DIR}/hy2-custom}"
BIN_PATH="${BASE_DIR}/hysteria"
CONFIG_FILE="${BASE_DIR}/config.yaml"
CERT_FILE="${BASE_DIR}/server.crt"
KEY_FILE="${BASE_DIR}/server.key"
STATE_FILE="${BASE_DIR}/state.env"
TG_FILE="${BASE_DIR}/telegram.env"
SHARE_FILE="${BASE_DIR}/share-link.txt"
INFO_FILE="${BASE_DIR}/server-info.txt"
PID_FILE="${BASE_DIR}/hysteria.pid"
# ------------------------------------------------------------

log() {
    printf '[%s] %s\n' "$(date '+%F %T')" "$*"
}

warn() {
    printf '[%s] 警告: %s\n' "$(date '+%F %T')" "$*" >&2
}

fatal() {
    printf '[%s] 错误: %s\n' "$(date '+%F %T')" "$*" >&2
    exit 1
}

cleanup_on_error() {
    local code=$?
    if [ "$code" -ne 0 ]; then
        warn "脚本执行失败，退出码: ${code}"
    fi
}
trap cleanup_on_error EXIT

command_exists() {
    command -v "$1" >/dev/null 2>&1
}

fetch_stdout() {
    local url="$1"

    if command_exists curl; then
        curl -fsSL --connect-timeout 10 --max-time 30 \
            -A 'katabump-hy2-installer/1.0' "$url"
    elif command_exists wget; then
        wget -qO- --timeout=30 "$url"
    else
        return 127
    fi
}

download_file() {
    local url="$1"
    local output="$2"

    if command_exists curl; then
        curl -fL --retry 3 --retry-delay 2 \
            --connect-timeout 15 --max-time 180 \
            -A 'katabump-hy2-installer/1.0' \
            -o "$output" "$url"
    elif command_exists wget; then
        wget -O "$output" --timeout=180 --tries=3 "$url"
    else
        fatal "系统缺少 curl 和 wget，无法下载 Hysteria"
    fi
}

is_valid_port() {
    local value="${1:-}"
    [[ "$value" =~ ^[0-9]+$ ]] || return 1
    [ "$value" -ge 1 ] && [ "$value" -le 65535 ]
}

is_ipv4() {
    local ip="${1:-}"
    local a b c d
    IFS='.' read -r a b c d <<< "$ip" || return 1
    for part in "$a" "$b" "$c" "$d"; do
        [[ "$part" =~ ^[0-9]+$ ]] || return 1
        [ "$part" -ge 0 ] && [ "$part" -le 255 ] || return 1
    done
}

is_ipv6() {
    local ip="${1:-}"
    [[ "$ip" == *:* ]] && [[ "$ip" =~ ^[0-9A-Fa-f:]+$ ]]
}

trim() {
    local value="${1:-}"
    value="${value#${value%%[![:space:]]*}}"
    value="${value%${value##*[![:space:]]}}"
    printf '%s' "$value"
}

shell_quote() {
    printf '%q' "$1"
}

urlencode() {
    local value="${1:-}"

    if command_exists python3; then
        python3 - "$value" <<'PY'
import sys
from urllib.parse import quote
print(quote(sys.argv[1], safe=''))
PY
        return
    fi

    # 没有 Python 时使用纯 Bash URL 编码
    local length="${#value}"
    local i char encoded=""
    local LC_ALL=C
    for ((i = 0; i < length; i++)); do
        char="${value:i:1}"
        case "$char" in
            [a-zA-Z0-9.~_-]) encoded+="$char" ;;
            *) printf -v char '%%%02X' "'$char"; encoded+="$char" ;;
        esac
    done
    printf '%s\n' "$encoded"
}

load_persisted_state() {
    mkdir -p "$BASE_DIR"
    chmod 700 "$BASE_DIR" 2>/dev/null || true

    if [ -f "$STATE_FILE" ]; then
        # 文件只由本脚本生成，并限制为当前用户可读
        # shellcheck disable=SC1090
        . "$STATE_FILE"
        HY2_PASSWORD="${HY2_PASSWORD:-${SAVED_HY2_PASSWORD:-}}"
    fi

    if [ -f "$TG_FILE" ]; then
        # shellcheck disable=SC1090
        . "$TG_FILE"
        TG_BOT_TOKEN="${TG_BOT_TOKEN:-${SAVED_TG_BOT_TOKEN:-}}"
        TG_CHAT_ID="${TG_CHAT_ID:-${SAVED_TG_CHAT_ID:-}}"
    fi
}

generate_password() {
    if [ -n "$HY2_PASSWORD" ]; then
        return
    fi

    if command_exists openssl; then
        HY2_PASSWORD="$(openssl rand -hex 16)"
    elif [ -r /dev/urandom ]; then
        HY2_PASSWORD="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
    else
        HY2_PASSWORD="$(date +%s%N | sha256sum | cut -c1-32)"
    fi
}

persist_state() {
    umask 077
    {
        printf 'SAVED_HY2_PASSWORD=%s\n' "$(shell_quote "$HY2_PASSWORD")"
    } > "$STATE_FILE"
    chmod 600 "$STATE_FILE" 2>/dev/null || true
}

save_telegram_config() {
    [ -n "$TG_BOT_TOKEN" ] || return 0
    [ -n "$TG_CHAT_ID" ] || return 0

    umask 077
    {
        printf 'SAVED_TG_BOT_TOKEN=%s\n' "$(shell_quote "$TG_BOT_TOKEN")"
        printf 'SAVED_TG_CHAT_ID=%s\n' "$(shell_quote "$TG_CHAT_ID")"
    } > "$TG_FILE"
    chmod 600 "$TG_FILE" 2>/dev/null || true
}

read_env_candidate() {
    local name="$1"
    local value="${!name:-}"
    value="$(trim "$value")"
    printf '%s' "$value"
}

detect_port_from_environment() {
    local name value
    local candidates=(
        HY2_PORT
        SERVER_PORT
        P_SERVER_PORT
        PRIMARY_PORT
        ALLOCATION_PORT
        GAME_PORT
        NODE_PORT
        APP_PORT
        PORT
    )

    for name in "${candidates[@]}"; do
        value="$(read_env_candidate "$name")"
        if is_valid_port "$value"; then
            DETECTED_PORT_SOURCE="$name"
            printf '%s\n' "$value"
            return 0
        fi
    done

    # 有些面板变量只存在于 PID 1 环境中，当前 shell 未继承
    local proc_file env_line key raw
    for proc_file in /proc/1/environ /proc/self/environ; do
        [ -r "$proc_file" ] || continue
        while IFS= read -r env_line; do
            key="${env_line%%=*}"
            raw="${env_line#*=}"
            case "$key" in
                SERVER_PORT|P_SERVER_PORT|PRIMARY_PORT|ALLOCATION_PORT|GAME_PORT|NODE_PORT|APP_PORT|PORT)
                    raw="$(trim "$raw")"
                    if is_valid_port "$raw"; then
                        DETECTED_PORT_SOURCE="${proc_file}:${key}"
                        printf '%s\n' "$raw"
                        return 0
                    fi
                    ;;
            esac
        done < <(tr '\0' '\n' < "$proc_file" 2>/dev/null || true)
    done

    return 1
}

detect_port() {
    local detected=""
    DETECTED_PORT_SOURCE=""

    if detected="$(detect_port_from_environment)" && is_valid_port "$detected"; then
        HY2_PORT="$detected"
        log "自动识别端口: ${HY2_PORT}（来源: ${DETECTED_PORT_SOURCE:-环境变量}）"
        return
    fi

    # 无法自动识别时，允许在控制台手动输入一次
    if [ -t 0 ]; then
        printf '无法自动识别 Katabump 分配端口。\n'
        printf '请查看控制台左侧 IP 后面的端口，例如 51.68.234.157:20249 中的 20249。\n'
        read -r -p '请输入端口: ' detected
        detected="$(trim "$detected")"
        if is_valid_port "$detected"; then
            HY2_PORT="$detected"
            log "使用手动输入端口: ${HY2_PORT}"
            return
        fi
    fi

    fatal "无法识别端口。请在 Katabump Variables 中添加 HY2_PORT，值为面板分配端口"
}

detect_public_ip() {
    local candidate name

    if is_ipv4 "$HY2_PUBLIC_IP" || is_ipv6 "$HY2_PUBLIC_IP"; then
        log "使用指定公网 IP: ${HY2_PUBLIC_IP}"
        return
    fi

    local env_candidates=(
        SERVER_IP
        P_SERVER_IP
        PRIMARY_IP
        PUBLIC_IP
        NODE_IP
        EXTERNAL_IP
    )

    for name in "${env_candidates[@]}"; do
        candidate="$(read_env_candidate "$name")"
        if is_ipv4 "$candidate" || is_ipv6 "$candidate"; then
            HY2_PUBLIC_IP="$candidate"
            log "从 ${name} 识别公网 IP: ${HY2_PUBLIC_IP}"
            return
        fi
    done

    local ipv4_services=(
        'https://api.ipify.org'
        'https://api.ip.sb/ip'
        'https://ifconfig.me/ip'
        'https://ipv4.icanhazip.com'
    )

    for service in "${ipv4_services[@]}"; do
        candidate="$(fetch_stdout "$service" 2>/dev/null | head -n1 | tr -d '\r\n ' || true)"
        if is_ipv4 "$candidate"; then
            HY2_PUBLIC_IP="$candidate"
            log "自动识别公网 IPv4: ${HY2_PUBLIC_IP}"
            return
        fi
    done

    local ipv6_services=(
        'https://api64.ipify.org'
        'https://api6.ipify.org'
    )

    for service in "${ipv6_services[@]}"; do
        candidate="$(fetch_stdout "$service" 2>/dev/null | head -n1 | tr -d '\r\n ' || true)"
        if is_ipv6 "$candidate"; then
            HY2_PUBLIC_IP="$candidate"
            log "自动识别公网 IPv6: ${HY2_PUBLIC_IP}"
            return
        fi
    done

    fatal "无法识别公网 IP。请添加环境变量 HY2_PUBLIC_IP"
}

detect_location() {
    local response country region city
    LOCATION_REMARK="Katabump-HY2"

    response="$(fetch_stdout "https://ipwho.is/${HY2_PUBLIC_IP}?lang=zh-CN" 2>/dev/null || true)"
    if [ -n "$response" ]; then
        country="$(printf '%s' "$response" | sed -n 's/.*"country"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)"
        region="$(printf '%s' "$response" | sed -n 's/.*"region"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)"
        city="$(printf '%s' "$response" | sed -n 's/.*"city"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)"

        if [ -n "$country" ] || [ -n "$region" ] || [ -n "$city" ]; then
            LOCATION_REMARK="${country:-Katabump} ${region:-} ${city:-} HY2"
            LOCATION_REMARK="$(printf '%s' "$LOCATION_REMARK" | tr -s ' ')"
        fi
    fi
}

resolve_hysteria_version() {
    local response latest

    if [ "$HYSTERIA_VERSION" != "latest" ]; then
        RESOLVED_VERSION="$HYSTERIA_VERSION"
        return
    fi

    response="$(fetch_stdout 'https://api.github.com/repos/apernet/hysteria/releases/latest' 2>/dev/null || true)"
    latest="$(printf '%s' "$response" | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)"

    if [[ "$latest" == app/v* ]]; then
        RESOLVED_VERSION="$latest"
    else
        warn "无法获取最新版本，使用回退版本 ${HYSTERIA_FALLBACK_VERSION}"
        RESOLVED_VERSION="$HYSTERIA_FALLBACK_VERSION"
    fi
}

download_hysteria() {
    local machine asset encoded_version direct_url mirror_url tmp_file
    machine="$(uname -m)"

    case "$machine" in
        x86_64|amd64)
            asset='hysteria-linux-amd64'
            ;;
        aarch64|arm64)
            asset='hysteria-linux-arm64'
            ;;
        armv7l|armv7)
            asset='hysteria-linux-armv7'
            ;;
        *)
            fatal "不支持的 CPU 架构: ${machine}"
            ;;
    esac

    resolve_hysteria_version
    encoded_version="${RESOLVED_VERSION//\//%2F}"
    direct_url="https://github.com/apernet/hysteria/releases/download/${encoded_version}/${asset}"
    mirror_url="https://ghfast.top/${direct_url}"
    tmp_file="${BIN_PATH}.new"

    # 已安装相同版本则不重复下载
    if [ -x "$BIN_PATH" ] && [ -f "${BASE_DIR}/version.txt" ]; then
        if [ "$(cat "${BASE_DIR}/version.txt" 2>/dev/null || true)" = "$RESOLVED_VERSION" ]; then
            log "Hysteria ${RESOLVED_VERSION} 已安装，跳过下载"
            return
        fi
    fi

    log "下载 Hysteria ${RESOLVED_VERSION}（${asset}）..."
    rm -f "$tmp_file"

    if ! download_file "$direct_url" "$tmp_file"; then
        warn "GitHub 直连下载失败，尝试镜像地址"
        rm -f "$tmp_file"
        download_file "$mirror_url" "$tmp_file" || fatal "Hysteria 下载失败"
    fi

    [ -s "$tmp_file" ] || fatal "下载文件为空"
    chmod 0755 "$tmp_file"

    if ! "$tmp_file" version >/dev/null 2>&1; then
        rm -f "$tmp_file"
        fatal "下载的 Hysteria 文件无法运行，可能下载到了错误页面"
    fi

    mv -f "$tmp_file" "$BIN_PATH"
    printf '%s\n' "$RESOLVED_VERSION" > "${BASE_DIR}/version.txt"
}

generate_certificate() {
    if [ -s "$CERT_FILE" ] && [ -s "$KEY_FILE" ]; then
        log "自签名证书已存在，继续使用"
        return
    fi

    command_exists openssl || fatal "系统缺少 openssl，无法生成自签名证书"

    log "生成 SNI 为 ${HY2_SNI} 的自签名证书..."
    rm -f "$CERT_FILE" "$KEY_FILE"

    if openssl req -x509 -nodes -newkey rsa:2048 \
        -keyout "$KEY_FILE" \
        -out "$CERT_FILE" \
        -days 3650 \
        -subj "/CN=${HY2_SNI}" \
        -addext "subjectAltName=DNS:${HY2_SNI}" \
        >/dev/null 2>&1; then
        :
    else
        # 兼容不支持 -addext 的旧版 OpenSSL
        local openssl_cfg="${BASE_DIR}/openssl-san.cnf"
        cat > "$openssl_cfg" <<EOF_OPENSSL
[req]
distinguished_name = req_distinguished_name
x509_extensions = v3_req
prompt = no

[req_distinguished_name]
CN = ${HY2_SNI}

[v3_req]
subjectAltName = @alt_names

[alt_names]
DNS.1 = ${HY2_SNI}
EOF_OPENSSL

        openssl req -x509 -nodes -newkey rsa:2048 \
            -keyout "$KEY_FILE" \
            -out "$CERT_FILE" \
            -days 3650 \
            -config "$openssl_cfg" \
            >/dev/null 2>&1 || fatal "生成自签名证书失败"
    fi

    chmod 600 "$KEY_FILE" 2>/dev/null || true
    chmod 644 "$CERT_FILE" 2>/dev/null || true
}

write_config() {
    log "写入 Hysteria 服务端配置..."

    cat > "$CONFIG_FILE" <<EOF_CONFIG
listen: :${HY2_PORT}

tls:
  cert: ${CERT_FILE}
  key: ${KEY_FILE}
  sniGuard: disable

auth:
  type: password
  password: "${HY2_PASSWORD}"

bandwidth:
  up: ${HY2_BANDWIDTH_UP}
  down: ${HY2_BANDWIDTH_DOWN}

ignoreClientBandwidth: true

masquerade:
  type: proxy
  proxy:
    url: ${HY2_MASQUERADE_URL}
    rewriteHost: true

quic:
  initStreamReceiveWindow: 16777216
  maxStreamReceiveWindow: 16777216
  initConnReceiveWindow: 33554432
  maxConnReceiveWindow: 33554432
  maxIdleTimeout: 60s
EOF_CONFIG

    chmod 600 "$CONFIG_FILE" 2>/dev/null || true
}

build_share_link() {
    local uri_host encoded_password encoded_sni encoded_remark

    if is_ipv6 "$HY2_PUBLIC_IP"; then
        uri_host="[${HY2_PUBLIC_IP}]"
    else
        uri_host="$HY2_PUBLIC_IP"
    fi

    encoded_password="$(urlencode "$HY2_PASSWORD")"
    encoded_sni="$(urlencode "$HY2_SNI")"
    encoded_remark="$(urlencode "$LOCATION_REMARK")"

    SHARE_LINK="hysteria2://${encoded_password}@${uri_host}:${HY2_PORT}/?sni=${encoded_sni}&insecure=1#${encoded_remark}"

    printf '%s\n' "$SHARE_LINK" > "$SHARE_FILE"
    {
        printf 'IP=%s\n' "$HY2_PUBLIC_IP"
        printf 'PORT=%s\n' "$HY2_PORT"
        printf 'PASSWORD=%s\n' "$HY2_PASSWORD"
        printf 'SNI=%s\n' "$HY2_SNI"
        printf 'VERSION=%s\n' "$RESOLVED_VERSION"
        printf 'REMARK=%s\n' "$LOCATION_REMARK"
        printf 'SHARE_LINK=%s\n' "$SHARE_LINK"
    } > "$INFO_FILE"
    chmod 600 "$SHARE_FILE" "$INFO_FILE" 2>/dev/null || true
}

ensure_telegram_config() {
    if [ -n "$TG_BOT_TOKEN" ] && [ -n "$TG_CHAT_ID" ]; then
        save_telegram_config
        return
    fi

    warn "未检测到 TG_BOT_TOKEN 或 TG_CHAT_ID"
    warn "为了避免泄露 Bot Token，脚本不会要求把 Token 写进公开 GitHub 仓库"

    if [ -t 0 ]; then
        if [ -z "$TG_BOT_TOKEN" ]; then
            read -r -s -p '请输入 Telegram Bot Token（输入内容不会显示）: ' TG_BOT_TOKEN
            printf '\n'
        fi
        if [ -z "$TG_CHAT_ID" ]; then
            read -r -p '请输入 Telegram Chat ID: ' TG_CHAT_ID
        fi
        TG_BOT_TOKEN="$(trim "$TG_BOT_TOKEN")"
        TG_CHAT_ID="$(trim "$TG_CHAT_ID")"
        save_telegram_config
    fi
}

send_telegram() {
    if [ -z "$TG_BOT_TOKEN" ] || [ -z "$TG_CHAT_ID" ]; then
        warn "Telegram 配置不完整，跳过消息发送"
        return 0
    fi

    local text response_file http_code
    text="$(cat <<EOF_MESSAGE
🚀 Katabump Hysteria 2 启动成功

🌐 公网 IP：${HY2_PUBLIC_IP}
🔌 UDP 端口：${HY2_PORT}
🔑 密码：${HY2_PASSWORD}
🛡 SNI：${HY2_SNI}
📦 版本：${RESOLVED_VERSION}
📍 节点名称：${LOCATION_REMARK}

订阅链接：
${SHARE_LINK}
EOF_MESSAGE
)"

    response_file="${BASE_DIR}/telegram-response.json"
    http_code=""

    if command_exists curl; then
        http_code="$(curl -sS -o "$response_file" -w '%{http_code}' \
            --connect-timeout 10 --max-time 30 \
            -X POST "https://api.telegram.org/bot${TG_BOT_TOKEN}/sendMessage" \
            --data-urlencode "chat_id=${TG_CHAT_ID}" \
            --data-urlencode "text=${text}" \
            --data-urlencode 'disable_web_page_preview=true' || true)"

        if [ "$http_code" = "200" ]; then
            log "Hysteria 分享链接已发送到 Telegram"
        else
            warn "Telegram 发送失败，HTTP ${http_code:-未知}"
            [ -f "$response_file" ] && cat "$response_file" >&2 || true
        fi
    else
        warn "系统没有 curl，无法调用 Telegram API"
    fi
}

show_result() {
    echo
    echo '============================================================'
    echo 'Katabump Hysteria 2 配置完成'
    echo '============================================================'
    printf '公网 IP       : %s\n' "$HY2_PUBLIC_IP"
    printf 'HY2 UDP 端口  : %s\n' "$HY2_PORT"
    printf '密码          : %s\n' "$HY2_PASSWORD"
    printf 'SNI           : %s\n' "$HY2_SNI"
    printf '版本          : %s\n' "$RESOLVED_VERSION"
    printf '安装目录      : %s\n' "$BASE_DIR"
    echo '------------------------------------------------------------'
    echo '分享链接：'
    printf '%s\n' "$SHARE_LINK"
    echo '------------------------------------------------------------'
    echo '注意：脚本即将以前台方式启动 Hysteria。'
    echo '不要在控制台按 Ctrl+C，否则服务器会停止。'
    echo '============================================================'
    echo
}

stop_old_process() {
    if [ -f "$PID_FILE" ]; then
        local old_pid
        old_pid="$(cat "$PID_FILE" 2>/dev/null || true)"
        if [[ "$old_pid" =~ ^[0-9]+$ ]] && kill -0 "$old_pid" 2>/dev/null; then
            log "停止旧 Hysteria 进程 PID=${old_pid}"
            kill "$old_pid" 2>/dev/null || true
            sleep 2
            kill -9 "$old_pid" 2>/dev/null || true
        fi
        rm -f "$PID_FILE"
    fi

    # 只终止当前用户、且命令行明确使用本安装目录的旧实例
    if command_exists pgrep; then
        local pid cmdline
        while IFS= read -r pid; do
            [ "$pid" = "$$" ] && continue
            cmdline="$(tr '\0' ' ' < "/proc/${pid}/cmdline" 2>/dev/null || true)"
            if [[ "$cmdline" == *"${BIN_PATH}"* ]] && [[ "$cmdline" == *"server"* ]]; then
                kill "$pid" 2>/dev/null || true
            fi
        done < <(pgrep -u "$(id -u)" -f "$BIN_PATH" 2>/dev/null || true)
    fi
}

validate_config() {
    log "检查 Hysteria 程序与配置文件..."
    "$BIN_PATH" version >/dev/null 2>&1 || fatal "Hysteria 可执行文件无法运行"
    [ -s "$CONFIG_FILE" ] || fatal "Hysteria 配置文件为空"
    grep -q "^listen: :${HY2_PORT}$" "$CONFIG_FILE" || fatal "配置文件监听端口不正确"
    grep -q '^auth:' "$CONFIG_FILE" || fatal "配置文件缺少 auth"
    grep -q '^tls:' "$CONFIG_FILE" || fatal "配置文件缺少 tls"
}

start_hysteria() {
    stop_old_process

    log "启动 Hysteria，监听 UDP ${HY2_PORT}..."
    printf '%s\n' "$$" > "$PID_FILE"

    # exec 使 Hysteria 成为容器前台主进程，面板才能正确显示在线并自动重启
    exec "$BIN_PATH" server -c "$CONFIG_FILE"
}

main() {
    log "开始配置 Katabump Hysteria 2..."

    load_persisted_state
    detect_port
    detect_public_ip
    detect_location
    generate_password
    persist_state

    download_hysteria
    generate_certificate
    write_config
    build_share_link
    validate_config

    ensure_telegram_config
    send_telegram
    show_result
    start_hysteria
}

main "$@"
