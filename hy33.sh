#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

# ============================================================
# Katabump / Pterodactyl 容器专用 Hysteria 2 启动脚本
#
# 特点：
#   1. 不依赖 systemd / OpenRC
#   2. 不要求 root，文件全部存放在用户目录
#   3. 自动读取面板分配的公网 IP 和端口
#   4. 自动生成自签名证书及 HY2 分享链接
#   5. 启动时将分享链接发送到 Telegram
#   6. Hysteria 以前台进程运行，保证面板保持 Online
# ============================================================

# -------------------- 可配置参数 --------------------
# 推荐在 Katabump 面板环境变量中设置，不要把敏感信息写进公开仓库。
HY2_PASSWORD="${HY2_PASSWORD:-e3a5bb40be52de65}"
HY2_SNI="${HY2_SNI:-apps.apple.com}"
HYSTERIA_VERSION="${HYSTERIA_VERSION:-app/v2.2.4}"

# 可选手动覆盖。留空时自动读取 SERVER_IP / SERVER_PORT 等面板变量。
HY2_PUBLIC_IP="${HY2_PUBLIC_IP:-}"
HY2_PORT="${HY2_PORT:-}"

# Telegram。建议在面板变量中设置 TG_BOT_TOKEN、TG_CHAT_ID。
TG_BOT_TOKEN="${TG_BOT_TOKEN:-}"
TG_CHAT_ID="${TG_CHAT_ID:-}"

# 带宽参数，可通过环境变量覆盖。
HY2_BANDWIDTH_UP="${HY2_BANDWIDTH_UP:-10 gbps}"
HY2_BANDWIDTH_DOWN="${HY2_BANDWIDTH_DOWN:-10 gbps}"

# 默认工作目录。Katabump 一般为 /home/container。
HOME_DIR="${HOME:-/home/container}"
BASE_DIR="${HY2_BASE_DIR:-${HOME_DIR}/hy2-custom}"
BIN_PATH="${BASE_DIR}/hysteria"
CONFIG_FILE="${BASE_DIR}/config.yaml"
CERT_FILE="${BASE_DIR}/server.crt"
KEY_FILE="${BASE_DIR}/server.key"
SHARE_FILE="${BASE_DIR}/share-link.txt"
INFO_FILE="${BASE_DIR}/server-info.txt"
# ----------------------------------------------------

log() {
    printf '[%s] %s\n' "$(date '+%F %T')" "$*"
}

warn() {
    log "警告: $*" >&2
}

fatal() {
    log "错误: $*" >&2
    exit 1
}

on_error() {
    local exit_code=$?
    local line_no=${1:-未知}
    log "脚本在第 ${line_no} 行执行失败，退出码 ${exit_code}" >&2
    exit "$exit_code"
}
trap 'on_error "$LINENO"' ERR

command_exists() {
    command -v "$1" >/dev/null 2>&1
}

is_valid_port() {
    local port="${1:-}"
    [[ "$port" =~ ^[0-9]+$ ]] &&
        (( port >= 1 && port <= 65535 ))
}

is_ipv4() {
    local ip="${1:-}"

    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] ||
        return 1

    local IFS='.'
    local -a octets
    local octet

    read -r -a octets <<< "$ip"

    for octet in "${octets[@]}"; do
        (( octet >= 0 && octet <= 255 )) ||
            return 1
    done
}

is_usable_public_ipv4() {
    local ip="${1:-}"

    is_ipv4 "$ip" ||
        return 1

    case "$ip" in
        0.*|10.*|127.*|169.254.*|192.168.*)
            return 1
            ;;

        172.*)
            local second
            second="$(printf '%s' "$ip" | cut -d. -f2)"

            if (( second >= 16 && second <= 31 )); then
                return 1
            fi
            ;;
    esac

    return 0
}

read_pid1_environment() {
    local key="$1"

    [[ -r /proc/1/environ ]] ||
        return 1

    tr '\0' '\n' < /proc/1/environ 2>/dev/null |
        awk -F= -v wanted="$key" '
            $1 == wanted {
                sub(/^[^=]*=/, "")
                print
                exit
            }
        '
}

first_nonempty_env() {
    local key
    local value

    for key in "$@"; do
        value="${!key:-}"

        if [[ -z "$value" ]]; then
            value="$(read_pid1_environment "$key" 2>/dev/null || true)"
        fi

        if [[ -n "$value" ]]; then
            printf '%s' "$value"
            return 0
        fi
    done

    return 1
}

ensure_dependencies() {
    local missing=()
    local command_name

    for command_name in curl openssl; do
        command_exists "$command_name" ||
            missing+=("$command_name")
    done

    if (( ${#missing[@]} == 0 )); then
        return 0
    fi

    if [[ "$(id -u)" -eq 0 ]]; then
        log "缺少依赖 ${missing[*]}，尝试自动安装..."

        if command_exists apt-get; then
            apt-get update -qq

            DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
                ca-certificates \
                curl \
                openssl

        elif command_exists apk; then
            apk add --no-cache \
                ca-certificates \
                curl \
                openssl

        elif command_exists dnf; then
            dnf install -y \
                ca-certificates \
                curl \
                openssl

        elif command_exists yum; then
            yum install -y \
                ca-certificates \
                curl \
                openssl
        else
            fatal "缺少 ${missing[*]}，并且无法识别包管理器"
        fi
    else
        fatal "当前容器不是 root，并且缺少依赖: ${missing[*]}。请更换包含 curl 和 openssl 的运行镜像"
    fi

    command_exists curl ||
        fatal "curl 安装失败"

    command_exists openssl ||
        fatal "openssl 安装失败"
}

detect_server_port() {
    local candidate=""

    if is_valid_port "$HY2_PORT"; then
        printf '%s' "$HY2_PORT"
        return 0
    fi

    candidate="$(
        first_nonempty_env \
            SERVER_PORT \
            P_SERVER_PORT \
            PRIMARY_PORT \
            ALLOCATION_PORT \
            GAME_PORT \
            PORT \
            2>/dev/null || true
    )"

    # 兼容 host:port、tcp://host:port 等格式。
    if [[ "$candidate" == *:* ]]; then
        candidate="${candidate##*:}"
    fi

    candidate="${candidate%%/*}"
    candidate="$(printf '%s' "$candidate" | tr -cd '0-9')"

    if is_valid_port "$candidate"; then
        printf '%s' "$candidate"
        return 0
    fi

    fatal "无法自动识别面板分配端口。请在 Katabump 环境变量中设置 HY2_PORT"
}

detect_public_ip() {
    local candidate=""

    if is_usable_public_ipv4 "$HY2_PUBLIC_IP"; then
        printf '%s' "$HY2_PUBLIC_IP"
        return 0
    fi

    candidate="$(
        first_nonempty_env \
            PUBLIC_IP \
            SERVER_IP \
            P_SERVER_IP \
            PRIMARY_IP \
            ALLOCATION_IP \
            EXTERNAL_IP \
            2>/dev/null || true
    )"

    candidate="${candidate#http://}"
    candidate="${candidate#https://}"
    candidate="${candidate%%:*}"
    candidate="${candidate%%/*}"

    if is_usable_public_ipv4 "$candidate"; then
        printf '%s' "$candidate"
        return 0
    fi

    local endpoint

    for endpoint in \
        "https://api.ipify.org" \
        "https://ipv4.icanhazip.com" \
        "https://ifconfig.me/ip" \
        "https://api.ip.sb/ip"
    do
        candidate="$(
            curl -4fsS \
                --connect-timeout 5 \
                --max-time 10 \
                "$endpoint" \
                2>/dev/null |
                tr -d '[:space:]' || true
        )"

        if is_usable_public_ipv4 "$candidate"; then
            printf '%s' "$candidate"
            return 0
        fi
    done

    fatal "无法自动识别公网 IPv4。请在 Katabump 环境变量中设置 HY2_PUBLIC_IP"
}

urlencode() {
    local LC_ALL=C
    local input="${1:-}"
    local output=""
    local char
    local hex
    local index

    for (( index=0; index<${#input}; index++ )); do
        char="${input:index:1}"

        case "$char" in
            [a-zA-Z0-9.~_-])
                output+="$char"
                ;;

            ' ')
                output+='%20'
                ;;

            *)
                printf -v hex '%%%02X' "'$char"
                output+="$hex"
                ;;
        esac
    done

    printf '%s' "$output"
}

html_escape() {
    local value="${1:-}"

    value="${value//&/&amp;}"
    value="${value//</&lt;}"
    value="${value//>/&gt;}"

    printf '%s' "$value"
}

download_hysteria() {
    local architecture
    local asset
    local tag_encoded

    architecture="$(uname -m)"
    tag_encoded="${HYSTERIA_VERSION//\//%2F}"

    case "$architecture" in
        x86_64|amd64)
            asset="hysteria-linux-amd64"
            ;;

        aarch64|arm64)
            asset="hysteria-linux-arm64"
            ;;

        armv7l|armv7)
            asset="hysteria-linux-arm"
            ;;

        *)
            fatal "不支持的 CPU 架构: ${architecture}"
            ;;
    esac

    mkdir -p "$BASE_DIR"

    # 已有相同版本时直接复用。
    if [[ -x "$BIN_PATH" ]]; then
        if "$BIN_PATH" version 2>/dev/null |
            grep -Fq "${HYSTERIA_VERSION##*/}"
        then
            log "Hysteria ${HYSTERIA_VERSION} 已存在，跳过下载"
            return 0
        fi
    fi

    local official_url
    local mirror_url
    local temp_file

    official_url="https://github.com/apernet/hysteria/releases/download/${tag_encoded}/${asset}"
    mirror_url="https://ghfast.top/${official_url}"
    temp_file="${BIN_PATH}.download"

    rm -f "$temp_file"

    log "下载 Hysteria ${HYSTERIA_VERSION} (${architecture})..."

    if ! curl -fL \
        --retry 3 \
        --retry-delay 2 \
        --connect-timeout 10 \
        --max-time 180 \
        -o "$temp_file" \
        "$official_url"
    then
        warn "GitHub 官方地址下载失败，切换镜像地址"

        curl -fL \
            --retry 3 \
            --retry-delay 2 \
            --connect-timeout 10 \
            --max-time 180 \
            -o "$temp_file" \
            "$mirror_url"
    fi

    [[ -s "$temp_file" ]] ||
        fatal "Hysteria 下载文件为空"

    chmod 0755 "$temp_file"

    if ! "$temp_file" version >/dev/null 2>&1; then
        rm -f "$temp_file"
        fatal "下载到的 Hysteria 文件无法执行"
    fi

    mv -f "$temp_file" "$BIN_PATH"
}

generate_certificate() {
    mkdir -p "$BASE_DIR"

    if [[ -s "$CERT_FILE" && -s "$KEY_FILE" ]]; then
        log "证书已存在，继续复用"
        return 0
    fi

    log "生成自签名证书，SNI=${HY2_SNI}..."

    rm -f "$CERT_FILE" "$KEY_FILE"

    if openssl req \
        -x509 \
        -nodes \
        -newkey rsa:2048 \
        -sha256 \
        -keyout "$KEY_FILE" \
        -out "$CERT_FILE" \
        -days 3650 \
        -subj "/CN=${HY2_SNI}" \
        -addext "subjectAltName=DNS:${HY2_SNI}" \
        >/dev/null 2>&1
    then
        :
    else
        # 兼容不支持 -addext 的旧版 OpenSSL。
        openssl req \
            -x509 \
            -nodes \
            -newkey rsa:2048 \
            -sha256 \
            -keyout "$KEY_FILE" \
            -out "$CERT_FILE" \
            -days 3650 \
            -subj "/CN=${HY2_SNI}" \
            >/dev/null 2>&1
    fi

    chmod 0600 "$KEY_FILE"
}

write_config() {
    local listen_port="$1"

    cat > "$CONFIG_FILE" <<EOF_CONFIG
listen: :${listen_port}

tls:
  cert: ${CERT_FILE}
  key: ${KEY_FILE}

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
    url: https://${HY2_SNI}/
    rewriteHost: true

quic:
  initStreamReceiveWindow: 16777216
  maxStreamReceiveWindow: 16777216
  initConnReceiveWindow: 33554432
  maxConnReceiveWindow: 33554432
EOF_CONFIG
}

lookup_location() {
    local server_ip="$1"
    local response
    local country
    local region
    local country_code

    response="$(
        curl -fsS \
            --connect-timeout 5 \
            --max-time 10 \
            "https://ipwho.is/${server_ip}" \
            2>/dev/null || true
    )"

    country="$(
        printf '%s' "$response" |
            sed -n 's/.*"country":"\([^"]*\)".*/\1/p' |
            head -n1
    )"

    region="$(
        printf '%s' "$response" |
            sed -n 's/.*"region":"\([^"]*\)".*/\1/p' |
            head -n1
    )"

    country_code="$(
        printf '%s' "$response" |
            sed -n 's/.*"country_code":"\([^"]*\)".*/\1/p' |
            head -n1
    )"

    if [[ -n "$country" || -n "$region" ]]; then
        printf '%s' "${country:-${country_code:-未知地区}} ${region:-}"
    else
        printf '%s' "HY2-Katabump"
    fi
}

build_share_link() {
    local server_ip="$1"
    local server_port="$2"
    local remark="$3"
    local encoded_remark
    local encoded_sni

    encoded_remark="$(urlencode "$remark")"
    encoded_sni="$(urlencode "$HY2_SNI")"

    printf 'hysteria2://%s@%s:%s/?sni=%s&insecure=1#%s' \
        "$HY2_PASSWORD" \
        "$server_ip" \
        "$server_port" \
        "$encoded_sni" \
        "$encoded_remark"
}

write_share_info() {
    local server_ip="$1"
    local server_port="$2"
    local location="$3"
    local share_link="$4"

    printf '%s\n' "$share_link" > "$SHARE_FILE"

    cat > "$INFO_FILE" <<EOF_INFO
公网 IP: ${server_ip}
UDP 端口: ${server_port}
地区: ${location}
SNI: ${HY2_SNI}
Hysteria 版本: ${HYSTERIA_VERSION}
分享链接: ${share_link}
EOF_INFO
}

send_telegram() {
    local server_ip="$1"
    local server_port="$2"
    local location="$3"
    local share_link="$4"

    if [[ -z "$TG_BOT_TOKEN" || -z "$TG_CHAT_ID" ]]; then
        warn "未设置 TG_BOT_TOKEN 或 TG_CHAT_ID，跳过 Telegram 通知"
        return 0
    fi

    local escaped_ip
    local escaped_port
    local escaped_location
    local escaped_sni
    local escaped_link
    local message
    local response

    escaped_ip="$(html_escape "$server_ip")"
    escaped_port="$(html_escape "$server_port")"
    escaped_location="$(html_escape "$location")"
    escaped_sni="$(html_escape "$HY2_SNI")"
    escaped_link="$(html_escape "$share_link")"

    message="<b>🚀 Katabump Hysteria 2 节点已启动</b>

<b>📍 地区</b>：${escaped_location}
<b>🌐 公网 IP</b>：<code>${escaped_ip}</code>
<b>🔌 UDP 端口</b>：<code>${escaped_port}</code>
<b>🔐 SNI</b>：<code>${escaped_sni}</code>

<b>🔗 节点链接</b>：
<code>${escaped_link}</code>

<i>时间：$(date '+%F %T')</i>"

    response="$(
        curl -fsS \
            --connect-timeout 8 \
            --max-time 25 \
            -X POST \
            "https://api.telegram.org/bot${TG_BOT_TOKEN}/sendMessage" \
            --data-urlencode "chat_id=${TG_CHAT_ID}" \
            --data-urlencode "text=${message}" \
            --data-urlencode "parse_mode=HTML" \
            --data-urlencode "disable_web_page_preview=true" \
            2>/dev/null || true
    )"

    if printf '%s' "$response" |
        grep -q '"ok":true'
    then
        log "Telegram 节点通知发送成功"
    else
        warn "Telegram 通知发送失败: ${response:0:300}"
    fi
}

show_result() {
    local server_ip="$1"
    local server_port="$2"
    local location="$3"
    local share_link="$4"

    echo
    echo "============================================================"
    echo "Katabump Hysteria 2 配置完成"
    echo "============================================================"
    echo "公网 IP       : ${server_ip}"
    echo "HY2 UDP 端口  : ${server_port}"
    echo "地区           : ${location}"
    echo "SNI            : ${HY2_SNI}"
    echo "工作目录       : ${BASE_DIR}"
    echo "------------------------------------------------------------"
    echo "节点链接："
    echo "$share_link"
    echo "------------------------------------------------------------"
    echo "注意：下面将以前台模式启动 Hysteria。"
    echo "保持控制台进程运行，Katabump 服务器才会显示 Online。"
    echo "============================================================"
    echo
}

main() {
    ensure_dependencies

    mkdir -p "$BASE_DIR"

    local server_port
    local server_ip
    local location
    local share_link

    server_port="$(detect_server_port)"
    server_ip="$(detect_public_ip)"

    log "自动识别公网 IP: ${server_ip}"
    log "自动识别分配端口: ${server_port}/udp"

    download_hysteria
    generate_certificate
    write_config "$server_port"

    location="$(lookup_location "$server_ip")"

    share_link="$(
        build_share_link \
            "$server_ip" \
            "$server_port" \
            "$location"
    )"

    write_share_info \
        "$server_ip" \
        "$server_port" \
        "$location" \
        "$share_link"

    send_telegram \
        "$server_ip" \
        "$server_port" \
        "$location" \
        "$share_link"

    show_result \
        "$server_ip" \
        "$server_port" \
        "$location" \
        "$share_link"

    log "启动 Hysteria 2 前台服务..."

    cd "$BASE_DIR"

    # exec 让 Hysteria 成为容器主进程。
    # 面板可正确停止、重启和检测服务状态。
    exec "$BIN_PATH" server -c "$CONFIG_FILE"
}

main "$@"
