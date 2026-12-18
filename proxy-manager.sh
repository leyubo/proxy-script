#!/usr/bin/env bash
# ==============================================================================
# Proxy Manager v2.2 - sing-box & Xray 双内核全功能管理脚本 (小白直用修复版)
# 功能: 一键部署5大协议 | Hy2 端口跳跃 | Clash(Mihomo)+v2Ray 聚合与单协议订阅
#       内核自动检测更新 | 脚本自更新 | 服务端防BT/防私网/WARP分流 | BBR 加速
# 适用系统: Debian 11/12, Ubuntu 20.04/22.04/24.04 (amd64 / arm64)
# ==============================================================================

set -uo pipefail

# --- 基础配置 (如需脚本自动更新，将 SCRIPT_URL 改成你自己的 GitHub Raw 链接) ---
SCRIPT_VERSION="2.2.0"
SCRIPT_PATH="/usr/local/bin/proxy-mgr"
SCRIPT_URL="https://raw.githubusercontent.com/leyubo/proxy-script/refs/heads/main/proxy-manager.sh"

WORK_DIR="/etc/proxy-mgr"
NODES_JSON="${WORK_DIR}/nodes.json"
SUB_DIR="${WORK_DIR}/sub"
SUB_META="${WORK_DIR}/sub.meta"
CERT_DIR="${WORK_DIR}/certs"
GEN_SUB_PY="${WORK_DIR}/gen_sub.py"
SUB_SERVER_PY="${WORK_DIR}/sub_server.py"
LOG_FILE="/var/log/proxy-mgr.log"

XRAY_BIN="/usr/local/bin/xray"
XRAY_ASSET_DIR="/usr/local/share/xray"
XRAY_CONF="${WORK_DIR}/xray.json"
SB_BIN="/usr/local/bin/sing-box"
SB_CONF="${WORK_DIR}/sing-box.json"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;36m'
NC='\033[0m'

log() {
    mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
    echo -e "[$(date '+%F %T')] $*" >> "$LOG_FILE" 2>/dev/null || true
}
info() { echo -e "${BLUE}[INFO]${NC} $*"; log "INFO: $*"; }
ok()   { echo -e "${GREEN}[OK]${NC} $*"; log "OK: $*"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $*"; log "WARN: $*"; }
err()  { echo -e "${RED}[ERROR]${NC} $*"; log "ERROR: $*"; exit 1; }

check_root() {
    if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
        err "请先切换到 root 权限后再运行 (输入 sudo -i 回车)"
    fi
}

check_os() {
    if ! command -v apt-get >/dev/null 2>&1; then
        err "当前系统不支持 apt-get，请使用 Debian 11/12 或 Ubuntu 20.04/22.04/24.04"
    fi
}

detect_arch() {
    local raw_arch
    raw_arch="$(uname -m)"
    case "$raw_arch" in
        x86_64|amd64)
            ARCH_SB="amd64"
            ARCH_XRAY="64"
            ;;
        aarch64|arm64)
            ARCH_SB="arm64"
            ARCH_XRAY="arm64-v8a"
            ;;
        *)
            err "不支持的 CPU 架构: ${raw_arch}"
            ;;
    esac
}

install_self_copy() {
    local current_file=""
    current_file="$(readlink -f "$0" 2>/dev/null || true)"
    if [[ -n "$current_file" && -f "$current_file" && "$current_file" != "$SCRIPT_PATH" ]]; then
        install -m 755 "$current_file" "$SCRIPT_PATH" 2>/dev/null || true
    fi
}

install_deps() {
    mkdir -p "$WORK_DIR" "$SUB_DIR" "$CERT_DIR" "$XRAY_ASSET_DIR"
    touch "$LOG_FILE"
    if [[ ! -s "$NODES_JSON" ]]; then
        echo '{}' > "$NODES_JSON"
    fi

    local need_install=0
    local cmd
    for cmd in jq curl unzip tar openssl python3 iptables netfilter-persistent crontab; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            need_install=1
            break
        fi
    done

    if [[ "$need_install" -eq 1 ]]; then
        info "首次运行正在安装基础工具 (curl/jq/unzip/python3/cron/iptables 等)，请耐心等待 10-60 秒..."
        export DEBIAN_FRONTEND=noninteractive
        if ! apt-get update -y >>"$LOG_FILE" 2>&1; then
            warn "软件源更新时出现提示，继续尝试安装依赖..."
        fi
        if ! apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" \
            curl jq unzip tar openssl cron python3 iptables iptables-persistent netfilter-persistent >>"$LOG_FILE" 2>&1; then
            err "依赖安装失败，请运行 tail -n 30 ${LOG_FILE} 查看原因"
        fi
        ok "基础工具安装完成"
    fi

    write_helper_scripts
}

get_public_ip() {
    local ip=""
    ip="$(curl -4 -fsSL --max-time 5 https://api.ipify.org 2>/dev/null || true)"
    if [[ -z "$ip" ]]; then
        ip="$(curl -4 -fsSL --max-time 5 https://ifconfig.me 2>/dev/null || true)"
    fi
    if [[ -z "$ip" ]]; then
        ip="$(curl -fsSL --max-time 5 https://api64.ipify.org 2>/dev/null || true)"
    fi
    ip="$(printf '%s' "$ip" | tr -d '[:space:]')"
    if [[ -z "$ip" ]]; then
        ip="$(hostname -I 2>/dev/null | awk '{print $1}' | tr -d '[:space:]' || true)"
    fi
    if [[ -z "$ip" ]]; then
        ip="VPS_IP"
    fi
    printf '%s' "$ip"
}

format_uri_host() {
    local host="$1"
    if [[ "$host" == *:* ]]; then
        printf '[%s]' "$host"
    else
        printf '%s' "$host"
    fi
}

get_listen_addr() {
    if [[ -f /proc/net/if_inet6 ]]; then
        printf '::'
    else
        printf '0.0.0.0'
    fi
}

valid_port() {
    local p="$1"
    [[ "$p" =~ ^[0-9]+$ ]] && (( p >= 1 && p <= 65535 ))
}

get_latest_tag() {
    local repo="$1"
    local tag=""
    tag="$(curl -fsSL --max-time 15 --retry 2 "https://api.github.com/repos/${repo}/releases/latest" 2>/dev/null | jq -r '.tag_name // empty' 2>/dev/null || true)"
    if [[ -z "$tag" ]]; then
        local eff_url=""
        eff_url="$(curl -fsSLI -o /dev/null -w '%{url_effective}' --max-time 15 "https://github.com/${repo}/releases/latest" 2>/dev/null || true)"
        if [[ "$eff_url" == */releases/tag/* ]]; then
            tag="${eff_url##*/releases/tag/}"
        fi
    fi
    tag="$(printf '%s' "$tag" | tr -d '[:space:]')"
    printf '%s' "$tag"
}

open_firewall_port() {
    local port="$1"
    local proto="$2"
    if command -v ufw >/dev/null 2>&1; then
        if ufw status 2>/dev/null | grep -q "Status: active"; then
            ufw allow "${port}/${proto}" >/dev/null 2>&1 || true
        fi
    fi
}

ensure_self_signed_cert() {
    if [[ ! -s "${CERT_DIR}/self.crt" || ! -s "${CERT_DIR}/self.key" ]]; then
        info "正在生成自签名 TLS 证书..."
        if ! openssl ecparam -name prime256v1 -genkey -noout -out "${CERT_DIR}/self.key" >>"$LOG_FILE" 2>&1; then
            err "私钥生成失败，请检查 openssl"
        fi
        if ! openssl req -x509 -new -nodes -key "${CERT_DIR}/self.key" -out "${CERT_DIR}/self.crt" \
            -subj "/CN=bing.com" -days 3650 >>"$LOG_FILE" 2>&1; then
            err "证书生成失败，请检查 openssl"
        fi
    fi
}

# --- 写入订阅生成器与安全只读 HTTP 服务 ---
write_helper_scripts() {
    cat > "$GEN_SUB_PY" <<'PYEOF'
import base64
import json
import os
import sys

nodes_file = sys.argv[1]
out_dir = sys.argv[2]

if not os.path.exists(nodes_file) or os.path.getsize(nodes_file) == 0:
    sys.exit(0)

with open(nodes_file, "r", encoding="utf-8") as f:
    data = json.load(f)

nodes = list(data.values())
single_dir = os.path.join(out_dir, "single")
os.makedirs(single_dir, exist_ok=True)


def q(val):
    return json.dumps(str(val), ensure_ascii=False)


def build_clash_proxy(n):
    t = n["type"]
    lines = [f"  - name: {q(n['name'])}"]
    if t == "vless-vision":
        lines += [
            "    type: vless",
            f"    server: {q(n['server'])}",
            f"    port: {int(n['port'])}",
            f"    uuid: {q(n['uuid'])}",
            "    network: tcp",
            "    tls: true",
            "    udp: true",
            "    flow: xtls-rprx-vision",
            f"    servername: {q(n['sni'])}",
            "    client-fingerprint: chrome",
            "    reality-opts:",
            f"      public-key: {q(n['pbk'])}",
            f"      short-id: {q(n['sid'])}",
        ]
    elif t == "vless-grpc":
        lines += [
            "    type: vless",
            f"    server: {q(n['server'])}",
            f"    port: {int(n['port'])}",
            f"    uuid: {q(n['uuid'])}",
            "    network: grpc",
            "    tls: true",
            "    udp: true",
            f"    servername: {q(n['sni'])}",
            "    client-fingerprint: chrome",
            "    reality-opts:",
            f"      public-key: {q(n['pbk'])}",
            f"      short-id: {q(n['sid'])}",
            "    grpc-opts:",
            f"      grpc-service-name: {q(n['service_name'])}",
        ]
    elif t == "hysteria2":
        lines += [
            "    type: hysteria2",
            f"    server: {q(n['server'])}",
            f"    port: {int(n['port'])}",
        ]
        if n.get("ports"):
            lines.append(f"    ports: {q(n['ports'])}")
        lines += [
            f"    password: {q(n['password'])}",
            f"    sni: {q(n['sni'])}",
            "    skip-cert-verify: true",
        ]
    elif t == "tuic":
        lines += [
            "    type: tuic",
            f"    server: {q(n['server'])}",
            f"    port: {int(n['port'])}",
            f"    uuid: {q(n['uuid'])}",
            f"    password: {q(n['password'])}",
            "    alpn:",
            "      - h3",
            "    disable-sni: false",
            "    reduce-rtt: true",
            "    udp-relay-mode: native",
            "    congestion-controller: bbr",
            f"    sni: {q(n['sni'])}",
            "    skip-cert-verify: true",
        ]
    elif t == "ss2022":
        lines += [
            "    type: ss",
            f"    server: {q(n['server'])}",
            f"    port: {int(n['port'])}",
            f"    cipher: {q(n['cipher'])}",
            f"    password: {q(n['password'])}",
            "    udp: true",
        ]
    return "\n".join(lines)


def build_clash_yaml(node_list):
    names = [n["name"] for n in node_list]
    if not names:
        return "proxies: []\n"
    proxy_blocks = "\n".join(build_clash_proxy(n) for n in node_list)
    name_lines = "\n".join(f"      - {q(nm)}" for nm in names)
    return f"""port: 7890
socks-port: 7891
allow-lan: false
mode: rule
log-level: info
ipv6: true

dns:
  enable: true
  ipv6: true
  enhanced-mode: fake-ip
  nameserver:
    - https://dns.alidns.com/dns-query
    - https://doh.pub/dns-query
  fallback:
    - https://1.1.1.1/dns-query
    - https://8.8.8.8/dns-query
  fallback-filter:
    geoip: true
    geoip-code: CN

proxies:
{proxy_blocks}

proxy-groups:
  - name: "节点选择"
    type: select
    proxies:
      - "自动选择"
{name_lines}
      - DIRECT

  - name: "自动选择"
    type: url-test
    url: http://www.gstatic.com/generate_204
    interval: 300
    proxies:
{name_lines}

rules:
  - GEOIP,LAN,DIRECT,no-resolve
  - GEOSITE,cn,DIRECT
  - GEOIP,CN,DIRECT,no-resolve
  - MATCH,节点选择
"""


all_uris = "\n".join(n["uri"] for n in nodes if n.get("uri"))
all_b64 = base64.b64encode((all_uris + "\n").encode("utf-8")).decode("ascii") if all_uris else ""
with open(os.path.join(out_dir, "v2ray.txt"), "w", encoding="utf-8") as f:
    f.write(all_b64)

with open(os.path.join(out_dir, "clash.yaml"), "w", encoding="utf-8") as f:
    f.write(build_clash_yaml(nodes))

for n in nodes:
    tag = n["tag"]
    single_b64 = base64.b64encode((n["uri"] + "\n").encode("utf-8")).decode("ascii")
    with open(os.path.join(single_dir, f"{tag}.txt"), "w", encoding="utf-8") as f:
        f.write(single_b64)
    with open(os.path.join(single_dir, f"{tag}.yaml"), "w", encoding="utf-8") as f:
        f.write(build_clash_yaml([n]))
PYEOF

    cat > "$SUB_SERVER_PY" <<'PYEOF'
import os
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

base_dir = os.path.realpath(sys.argv[1])
port = int(sys.argv[2])
token = sys.argv[3]
token_root = os.path.realpath(os.path.join(base_dir, token))
allowed_prefix = f"/{token}/"


class SubHandler(BaseHTTPRequestHandler):
    def _serve(self, send_body=True):
        path = self.path.split("?", 1)[0]
        if not path.startswith(allowed_prefix) or ".." in path:
            self.send_error(404, "Not Found")
            return
        full_path = os.path.realpath(os.path.join(base_dir, path.lstrip("/")))
        if not full_path.startswith(token_root + os.sep) or not os.path.isfile(full_path):
            self.send_error(404, "Not Found")
            return
        with open(full_path, "rb") as f:
            content = f.read()
        self.send_response(200)
        if full_path.endswith(".yaml"):
            self.send_header("Content-Type", "text/yaml; charset=utf-8")
            self.send_header("Content-Disposition", f'inline; filename="{os.path.basename(full_path)}"')
        else:
            self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("profile-update-interval", "24")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(content)))
        self.end_headers()
        if send_body:
            self.wfile.write(content)

    def do_GET(self):
        self._serve(send_body=True)

    def do_HEAD(self):
        self._serve(send_body=False)

    def log_message(self, format, *args):
        return


ThreadingHTTPServer(("0.0.0.0", port), SubHandler).serve_forever()
PYEOF
}

# --- 初始化配置文件 (含默认防 BT / 防私网分流) ---
init_xray_conf() {
    if [[ -s "$XRAY_CONF" ]]; then
        return 0
    fi
    cat > "$XRAY_CONF" <<EOF
{
  "log": { "loglevel": "warning" },
  "inbounds": [],
  "outbounds": [
    { "protocol": "freedom", "tag": "direct" },
    { "protocol": "blackhole", "tag": "block" }
  ],
  "routing": {
    "domainStrategy": "IPIfNonMatch",
    "rules": [
      { "type": "field", "protocol": ["bittorrent"], "outboundTag": "block" },
      { "type": "field", "ip": ["geoip:private"], "outboundTag": "block" }
    ]
  }
}
EOF
}

init_sb_conf() {
    if [[ -s "$SB_CONF" ]]; then
        return 0
    fi
    cat > "$SB_CONF" <<EOF
{
  "log": { "level": "warn", "timestamp": true },
  "inbounds": [],
  "outbounds": [
    { "type": "direct", "tag": "direct" }
  ],
  "route": {
    "rules": [
      { "action": "sniff" },
      { "protocol": ["bittorrent"], "action": "reject" },
      { "ip_is_private": true, "action": "reject" }
    ],
    "final": "direct"
  }
}
EOF
}

# --- 开启 BBR 网络加速 ---
enable_bbr() {
    if sysctl net.ipv4.tcp_congestion_control 2>/dev/null | grep -q "bbr"; then
        ok "BBR 已处于开启状态"
        return 0
    fi
    info "正在开启 BBR 加速..."
    cat > /etc/sysctl.d/99-proxy-bbr.conf <<EOF
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.ipv4.tcp_fastopen = 3
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
EOF
    if sysctl --system >>"$LOG_FILE" 2>&1; then
        ok "BBR 及网络参数优化已生效"
    else
        warn "BBR 参数写入完成，但部分内核参数可能不被当前虚拟化支持"
    fi
}

# --- 安装/更新 Xray 内核 ---
install_or_update_xray() {
    local latest_tag="" current_ver="none"
    latest_tag="$(get_latest_tag "XTLS/Xray-core")"
    if [[ -z "$latest_tag" ]]; then
        warn "无法获取 Xray 最新版本（可能是 GitHub 网络暂时不通）"
        return 1
    fi
    local clean_latest="${latest_tag#v}"
    if [[ -x "$XRAY_BIN" ]]; then
        current_ver="$("$XRAY_BIN" version 2>/dev/null | head -n1 | awk '{print $2}' || echo "unknown")"
    fi
    if [[ "$current_ver" == "$clean_latest" && -s "${XRAY_ASSET_DIR}/geoip.dat" && -s "${XRAY_ASSET_DIR}/geosite.dat" ]]; then
        ok "Xray 已是最新版本 (${current_ver})"
        return 0
    fi

    info "正在下载安装 Xray: ${current_ver} -> ${clean_latest}..."
    local tmp_dir
    tmp_dir="$(mktemp -d)"
    local dl_url="https://github.com/XTLS/Xray-core/releases/download/${latest_tag}/Xray-linux-${ARCH_XRAY}.zip"
    if ! curl -fsSL --max-time 120 --retry 3 -o "${tmp_dir}/xray.zip" "$dl_url"; then
        rm -rf "$tmp_dir"
        warn "Xray 下载失败: ${dl_url}"
        return 1
    fi
    if ! unzip -qo "${tmp_dir}/xray.zip" -d "$tmp_dir"; then
        rm -rf "$tmp_dir"
        warn "Xray 解压失败"
        return 1
    fi

    local new_bin=""
    new_bin="$(find "$tmp_dir" -type f -name "xray" | head -n1 || true)"
    if [[ -z "$new_bin" ]]; then
        rm -rf "$tmp_dir"
        warn "压缩包中未找到 xray 可执行文件"
        return 1
    fi

    mkdir -p "$XRAY_ASSET_DIR"
    if [[ -f "${tmp_dir}/geoip.dat" ]]; then
        install -m 644 "${tmp_dir}/geoip.dat" "${XRAY_ASSET_DIR}/geoip.dat"
    fi
    if [[ -f "${tmp_dir}/geosite.dat" ]]; then
        install -m 644 "${tmp_dir}/geosite.dat" "${XRAY_ASSET_DIR}/geosite.dat"
    fi

    if [[ -x "$XRAY_BIN" ]]; then
        cp -f "$XRAY_BIN" "${XRAY_BIN}.bak" 2>/dev/null || true
    fi
    install -m 755 "$new_bin" "$XRAY_BIN"
    rm -rf "$tmp_dir"

    if [[ -f /etc/systemd/system/proxy-xray.service && -s "$XRAY_CONF" ]]; then
        if XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -config "$XRAY_CONF" >/dev/null 2>&1; then
            systemctl restart proxy-xray
            ok "Xray 已更新至 ${clean_latest} 并重启服务"
        else
            if [[ -x "${XRAY_BIN}.bak" ]]; then
                mv -f "${XRAY_BIN}.bak" "$XRAY_BIN"
                systemctl restart proxy-xray 2>/dev/null || true
            fi
            warn "新版 Xray 与现有配置不兼容，已自动回滚旧版本"
            return 1
        fi
    else
        ok "Xray 安装成功 (${clean_latest})"
    fi
    rm -f "${XRAY_BIN}.bak" 2>/dev/null || true
    return 0
}

# --- 安装/更新 sing-box 内核 ---
install_or_update_singbox() {
    local latest_tag="" current_ver="none"
    latest_tag="$(get_latest_tag "SagerNet/sing-box")"
    if [[ -z "$latest_tag" ]]; then
        warn "无法获取 sing-box 最新版本（可能是 GitHub 网络暂时不通）"
        return 1
    fi
    local clean_latest="${latest_tag#v}"
    if [[ -x "$SB_BIN" ]]; then
        current_ver="$("$SB_BIN" version 2>/dev/null | head -n1 | awk '{print $3}' || echo "unknown")"
    fi
    if [[ "$current_ver" == "$clean_latest" ]]; then
        ok "sing-box 已是最新版本 (${current_ver})"
        return 0
    fi

    info "正在下载安装 sing-box: ${current_ver} -> ${clean_latest}..."
    local tmp_dir
    tmp_dir="$(mktemp -d)"
    local dl_url="https://github.com/SagerNet/sing-box/releases/download/${latest_tag}/sing-box-${clean_latest}-linux-${ARCH_SB}.tar.gz"
    if ! curl -fsSL --max-time 120 --retry 3 -o "${tmp_dir}/sb.tar.gz" "$dl_url"; then
        rm -rf "$tmp_dir"
        warn "sing-box 下载失败: ${dl_url}"
        return 1
    fi
    if ! tar -xzf "${tmp_dir}/sb.tar.gz" -C "$tmp_dir"; then
        rm -rf "$tmp_dir"
        warn "sing-box 解压失败"
        return 1
    fi

    local new_bin=""
    new_bin="$(find "$tmp_dir" -type f -name "sing-box" | head -n1 || true)"
    if [[ -z "$new_bin" ]]; then
        rm -rf "$tmp_dir"
        warn "压缩包中未找到 sing-box 可执行文件"
        return 1
    fi

    if [[ -x "$SB_BIN" ]]; then
        cp -f "$SB_BIN" "${SB_BIN}.bak" 2>/dev/null || true
    fi
    install -m 755 "$new_bin" "$SB_BIN"
    rm -rf "$tmp_dir"

    if [[ -f /etc/systemd/system/proxy-singbox.service && -s "$SB_CONF" ]]; then
        if "$SB_BIN" check -c "$SB_CONF" >/dev/null 2>&1; then
            systemctl restart proxy-singbox
            ok "sing-box 已更新至 ${clean_latest} 并重启服务"
        else
            if [[ -x "${SB_BIN}.bak" ]]; then
                mv -f "${SB_BIN}.bak" "$SB_BIN"
                systemctl restart proxy-singbox 2>/dev/null || true
            fi
            warn "新版 sing-box 与现有配置不兼容，已自动回滚旧版本"
            return 1
        fi
    else
        ok "sing-box 安装成功 (${clean_latest})"
    fi
    rm -f "${SB_BIN}.bak" 2>/dev/null || true
    return 0
}

# --- 重载 systemd 服务 ---
reload_xray_service() {
    cat > /etc/systemd/system/proxy-xray.service <<EOF
[Unit]
Description=Xray Service (Proxy Manager)
After=network.target

[Service]
Type=simple
Environment=XRAY_LOCATION_ASSET=${XRAY_ASSET_DIR}
ExecStart=${XRAY_BIN} run -config ${XRAY_CONF}
Restart=on-failure
RestartSec=5s
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
    if ! XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -config "$XRAY_CONF" >>"$LOG_FILE" 2>&1; then
        warn "Xray 配置校验失败，请运行 XRAY_LOCATION_ASSET=${XRAY_ASSET_DIR} ${XRAY_BIN} run -test -config ${XRAY_CONF} 查看报错"
        return 1
    fi
    systemctl daemon-reload
    systemctl enable proxy-xray >/dev/null 2>&1 || true
    systemctl restart proxy-xray
    return 0
}

reload_sb_service() {
    cat > /etc/systemd/system/proxy-singbox.service <<EOF
[Unit]
Description=sing-box Service (Proxy Manager)
After=network.target

[Service]
Type=simple
ExecStart=${SB_BIN} run -c ${SB_CONF}
Restart=on-failure
RestartSec=5s
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
    if ! "$SB_BIN" check -c "$SB_CONF" >>"$LOG_FILE" 2>&1; then
        warn "sing-box 配置校验失败，请运行 ${SB_BIN} check -c ${SB_CONF} 查看报错"
        return 1
    fi
    systemctl daemon-reload
    systemctl enable proxy-singbox >/dev/null 2>&1 || true
    systemctl restart proxy-singbox
    return 0
}

# --- 订阅元数据与生成 ---
ensure_sub_meta() {
    if [[ ! -s "$SUB_META" ]]; then
        local token port
        token="$(openssl rand -hex 12)"
        port="$(shuf -i 30000-55000 -n 1)"
        echo "SUB_TOKEN=${token}" > "$SUB_META"
        echo "SUB_PORT=${port}" >> "$SUB_META"
    fi
}

save_node_json() {
    local tag="$1"
    local obj="$2"
    if [[ ! -s "$NODES_JSON" ]]; then
        echo '{}' > "$NODES_JSON"
    fi
    if jq --arg k "$tag" --argjson v "$obj" '.[$k] = $v' "$NODES_JSON" > "${NODES_JSON}.tmp"; then
        mv "${NODES_JSON}.tmp" "$NODES_JSON"
        rebuild_subscription
    else
        rm -f "${NODES_JSON}.tmp"
        warn "保存节点元数据失败: ${tag}"
    fi
}

rebuild_subscription() {
    ensure_sub_meta
    # shellcheck disable=SC1090
    source "$SUB_META"
    mkdir -p "${SUB_DIR}/${SUB_TOKEN}/single"
    "$(command -v python3)" "$GEN_SUB_PY" "$NODES_JSON" "${SUB_DIR}/${SUB_TOKEN}"
}

print_all_sub_links() {
    ensure_sub_meta
    # shellcheck disable=SC1090
    source "$SUB_META"
    local ip uri_ip
    ip="$(get_public_ip)"
    uri_ip="$(format_uri_host "$ip")"

    echo -e "\n${GREEN}========================================================${NC}"
    echo -e "${GREEN}   订阅链接汇总 (请保存好随机 Token 链接，不要泄露)${NC}"
    echo -e "${GREEN}========================================================${NC}"
    echo -e "${BLUE}[聚合 - 适合 Clash Verge Rev / Mihomo Party / Stash]${NC}"
    echo -e "${YELLOW}http://${uri_ip}:${SUB_PORT}/${SUB_TOKEN}/clash.yaml${NC}\n"
    echo -e "${BLUE}[聚合 - 适合 v2rayN / v2rayNG / Shadowrocket / Karing]${NC}"
    echo -e "${YELLOW}http://${uri_ip}:${SUB_PORT}/${SUB_TOKEN}/v2ray.txt${NC}\n"

    if [[ -s "$NODES_JSON" ]]; then
        local tags=""
        tags="$(jq -r 'keys[]' "$NODES_JSON" 2>/dev/null || true)"
        if [[ -n "$tags" ]]; then
            echo -e "${BLUE}[各单协议独立订阅]${NC}"
            while IFS= read -r tag; do
                [[ -z "$tag" ]] && continue
                local name
                name="$(jq -r --arg k "$tag" '.[$k].name' "$NODES_JSON")"
                echo -e "  * ${GREEN}${name}${NC} (${tag}):"
                echo -e "    v2Ray: ${YELLOW}http://${uri_ip}:${SUB_PORT}/${SUB_TOKEN}/single/${tag}.txt${NC}"
                echo -e "    Clash: ${YELLOW}http://${uri_ip}:${SUB_PORT}/${SUB_TOKEN}/single/${tag}.yaml${NC}"
            done <<< "$tags"
            echo ""
        fi
    fi

    echo -e "${YELLOW}[提醒] 如在云厂商后台启用了安全组/防火墙，请放行:${NC}"
    echo -e "  TCP: 443, 8443, 21443, ${SUB_PORT} (或你自定义的端口)"
    echo -e "  UDP: 20443, 20883, 21443 (如开了端口跳跃，还需放行对应 UDP 段)\n"
}

setup_sub_service() {
    rebuild_subscription
    # shellcheck disable=SC1090
    source "$SUB_META"
    local py_bin
    py_bin="$(command -v python3)"
    cat > /etc/systemd/system/proxy-sub.service <<EOF
[Unit]
Description=Proxy Subscription Hardened HTTP Server
After=network.target

[Service]
Type=simple
ExecStart=${py_bin} ${SUB_SERVER_PY} ${SUB_DIR} ${SUB_PORT} ${SUB_TOKEN}
Restart=always
RestartSec=3s

[Install]
WantedBy=multi-user.target
EOF
    open_firewall_port "$SUB_PORT" "tcp"
    systemctl daemon-reload
    systemctl enable proxy-sub >/dev/null 2>&1 || true
    systemctl restart proxy-sub
    print_all_sub_links
}

# --- 协议 1: Xray VLESS + Vision + REALITY ---
add_xray_reality_vision() {
    if [[ "${SKIP_UPDATE:-0}" != "1" || ! -x "$XRAY_BIN" ]]; then
        install_or_update_xray || return 1
    fi
    init_xray_conf

    local port sni uuid keys priv pub sid ip uri_ip uri listen_ip node_json meta_json
    if [[ "${1:-}" == "auto" ]]; then
        port=443
        sni="www.microsoft.com"
    else
        read -rp "监听端口 [直接回车默认 443]: " port
        port="$(printf '%s' "${port:-443}" | tr -d '[:space:]')"
        read -rp "SNI 伪装域名 [直接回车默认 www.microsoft.com]: " sni
        sni="$(printf '%s' "${sni:-www.microsoft.com}" | tr -d '[:space:]')"
    fi
    if ! valid_port "$port"; then
        warn "端口无效: ${port}"
        return 1
    fi

    uuid="$("$XRAY_BIN" uuid)"
    keys="$("$XRAY_BIN" x25519)"
    priv="$(printf '%s\n' "$keys" | awk '/[Pp]rivate/ {print $NF; exit}' | tr -d '[:space:]')"
    pub="$(printf '%s\n' "$keys" | awk '/([Pp]ublic|[Pp]assword)/ {print $NF; exit}' | tr -d '[:space:]')"
    if [[ -z "$uuid" || -z "$priv" || -z "$pub" ]]; then
        warn "生成 Xray 密钥失败: ${keys}"
        return 1
    fi
    sid="$(openssl rand -hex 8)"
    ip="$(get_public_ip)"
    uri_ip="$(format_uri_host "$ip")"
    listen_ip="0.0.0.0"
    if [[ "$ip" == *:* ]]; then
        listen_ip="::"
    fi

    node_json="$(jq -n --arg l "$listen_ip" --argjson p "$port" --arg u "$uuid" --arg s "$sni" --arg pr "$priv" --arg sid "$sid" '{
      tag: "vless-reality-vision", listen: $l, port: $p, protocol: "vless",
      settings: { clients: [{ id: $u, flow: "xtls-rprx-vision" }], decryption: "none" },
      streamSettings: {
        network: "tcp", security: "reality",
        realitySettings: { show: false, dest: ($s + ":443"), xver: 0, serverNames: [$s], privateKey: $pr, shortIds: [$sid] }
      },
      sniffing: { enabled: true, destOverride: ["http", "tls", "quic"] }
    }')"
    jq --argjson n "$node_json" '.inbounds = ([.inbounds[] | select(.tag != "vless-reality-vision")] + [$n])' "$XRAY_CONF" > "${XRAY_CONF}.tmp" && mv "${XRAY_CONF}.tmp" "$XRAY_CONF"
    open_firewall_port "$port" "tcp"
    reload_xray_service || return 1

    uri="vless://${uuid}@${uri_ip}:${port}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${sni}&fp=chrome&pbk=${pub}&sid=${sid}&type=tcp#Xray-Vision-REALITY"
    meta_json="$(jq -n --arg tag "vless-reality-vision" --arg name "Xray-Vision-REALITY" --arg type "vless-vision" \
      --arg server "$ip" --argjson port "$port" --arg uuid "$uuid" --arg sni "$sni" \
      --arg pbk "$pub" --arg sid "$sid" --arg uri "$uri" \
      '{tag:$tag, name:$name, type:$type, server:$server, port:$port, uuid:$uuid, sni:$sni, pbk:$pbk, sid:$sid, uri:$uri}')"
    save_node_json "vless-reality-vision" "$meta_json"
    ok "Xray-Vision-REALITY 创建成功 (TCP ${port})"
}

# --- 协议 2: Xray VLESS + gRPC + REALITY ---
add_xray_reality_grpc() {
    if [[ "${SKIP_UPDATE:-0}" != "1" || ! -x "$XRAY_BIN" ]]; then
        install_or_update_xray || return 1
    fi
    init_xray_conf

    local port sni sname uuid keys priv pub sid ip uri_ip uri listen_ip node_json meta_json
    if [[ "${1:-}" == "auto" ]]; then
        port=8443
        sni="www.apple.com"
    else
        read -rp "监听端口 [直接回车默认 8443]: " port
        port="$(printf '%s' "${port:-8443}" | tr -d '[:space:]')"
        read -rp "SNI 伪装域名 [直接回车默认 www.apple.com]: " sni
        sni="$(printf '%s' "${sni:-www.apple.com}" | tr -d '[:space:]')"
    fi
    if ! valid_port "$port"; then
        warn "端口无效: ${port}"
        return 1
    fi

    sname="grpc$(openssl rand -hex 3)"
    uuid="$("$XRAY_BIN" uuid)"
    keys="$("$XRAY_BIN" x25519)"
    priv="$(printf '%s\n' "$keys" | awk '/[Pp]rivate/ {print $NF; exit}' | tr -d '[:space:]')"
    pub="$(printf '%s\n' "$keys" | awk '/([Pp]ublic|[Pp]assword)/ {print $NF; exit}' | tr -d '[:space:]')"
    if [[ -z "$uuid" || -z "$priv" || -z "$pub" ]]; then
        warn "生成 Xray 密钥失败: ${keys}"
        return 1
    fi
    sid="$(openssl rand -hex 8)"
    ip="$(get_public_ip)"
    uri_ip="$(format_uri_host "$ip")"
    listen_ip="0.0.0.0"
    if [[ "$ip" == *:* ]]; then
        listen_ip="::"
    fi

    node_json="$(jq -n --arg l "$listen_ip" --argjson p "$port" --arg u "$uuid" --arg s "$sni" --arg pr "$priv" --arg sid "$sid" --arg sn "$sname" '{
      tag: "vless-reality-grpc", listen: $l, port: $p, protocol: "vless",
      settings: { clients: [{ id: $u }], decryption: "none" },
      streamSettings: {
        network: "grpc", security: "reality",
        grpcSettings: { serviceName: $sn },
        realitySettings: { show: false, dest: ($s + ":443"), xver: 0, serverNames: [$s], privateKey: $pr, shortIds: [$sid] }
      },
      sniffing: { enabled: true, destOverride: ["http", "tls", "quic"] }
    }')"
    jq --argjson n "$node_json" '.inbounds = ([.inbounds[] | select(.tag != "vless-reality-grpc")] + [$n])' "$XRAY_CONF" > "${XRAY_CONF}.tmp" && mv "${XRAY_CONF}.tmp" "$XRAY_CONF"
    open_firewall_port "$port" "tcp"
    reload_xray_service || return 1

    uri="vless://${uuid}@${uri_ip}:${port}?encryption=none&security=reality&sni=${sni}&fp=chrome&pbk=${pub}&sid=${sid}&type=grpc&serviceName=${sname}#Xray-gRPC-REALITY"
    meta_json="$(jq -n --arg tag "vless-reality-grpc" --arg name "Xray-gRPC-REALITY" --arg type "vless-grpc" \
      --arg server "$ip" --argjson port "$port" --arg uuid "$uuid" --arg sni "$sni" \
      --arg pbk "$pub" --arg sid "$sid" --arg sn "$sname" --arg uri "$uri" \
      '{tag:$tag, name:$name, type:$type, server:$server, port:$port, uuid:$uuid, sni:$sni, pbk:$pbk, sid:$sid, service_name:$sn, uri:$uri}')"
    save_node_json "vless-reality-grpc" "$meta_json"
    ok "Xray-gRPC-REALITY 创建成功 (TCP ${port})"
}

# --- 协议 3: sing-box Hysteria2 (含端口跳跃) ---
add_sb_hy2() {
    if [[ "${SKIP_UPDATE:-0}" != "1" || ! -x "$SB_BIN" ]]; then
        install_or_update_singbox || return 1
    fi
    init_sb_conf
    ensure_self_signed_cert

    local port hop_range="" password ip uri_ip uri listen_ip mport_param="" ports_clash="" hop_fmt="" node_json meta_json
    if [[ "${1:-}" == "auto" ]]; then
        port=20443
        hop_range="${2:-}"
    else
        read -rp "实际监听端口 (UDP) [直接回车默认 20443]: " port
        port="$(printf '%s' "${port:-20443}" | tr -d '[:space:]')"
        read -rp "是否开启端口跳跃? 输入范围(如 25000:45000，不懂就直接回车跳过): " hop_range
    fi
    if ! valid_port "$port"; then
        warn "端口无效: ${port}"
        return 1
    fi

    hop_range="$(printf '%s' "$hop_range" | sed 's/[[:space:]]//g; s/：/:/g; s/[~—–]/-/g')"
    password="$(openssl rand -base64 18 | tr -dc 'a-zA-Z0-9')"
    listen_ip="$(get_listen_addr)"

    node_json="$(jq -n --arg l "$listen_ip" --argjson p "$port" --arg pwd "$password" --arg crt "${CERT_DIR}/self.crt" --arg key "${CERT_DIR}/self.key" '{
      type: "hysteria2", tag: "hy2-in", listen: $l, listen_port: $p,
      users: [{ password: $pwd }],
      tls: { enabled: true, certificate_path: $crt, key_path: $key }
    }')"
    jq --argjson n "$node_json" '.inbounds = ([.inbounds[] | select(.tag != "hy2-in")] + [$n])' "$SB_CONF" > "${SB_CONF}.tmp" && mv "${SB_CONF}.tmp" "$SB_CONF"
    open_firewall_port "$port" "udp"

    if [[ -n "$hop_range" ]]; then
        if [[ "$hop_range" =~ ^[0-9]+[:-][0-9]+$ ]]; then
            hop_fmt="${hop_range//-/:}"
            ports_clash="${hop_range//:/-}"
            open_firewall_port "$hop_fmt" "udp"
            iptables -t nat -D PREROUTING -p udp --dport "$hop_fmt" -j REDIRECT --to-ports "$port" 2>/dev/null || true
            iptables -t nat -A PREROUTING -p udp --dport "$hop_fmt" -j REDIRECT --to-ports "$port"
            ip6tables -t nat -D PREROUTING -p udp --dport "$hop_fmt" -j REDIRECT --to-ports "$port" 2>/dev/null || true
            ip6tables -t nat -A PREROUTING -p udp --dport "$hop_fmt" -j REDIRECT --to-ports "$port" 2>/dev/null || true
            netfilter-persistent save >/dev/null 2>&1 || true
            mport_param="&mport=${ports_clash}"
            ok "端口跳跃已开启并保存: UDP ${hop_fmt} -> ${port}"
        else
            warn "端口跳跃范围格式不正确 (${hop_range})，已跳过跳跃设置，仅启用单端口 ${port}"
        fi
    fi

    reload_sb_service || return 1
    ip="$(get_public_ip)"
    uri_ip="$(format_uri_host "$ip")"
    uri="hysteria2://${password}@${uri_ip}:${port}?insecure=1&sni=bing.com${mport_param}#sing-box-Hy2"
    meta_json="$(jq -n --arg tag "hy2-in" --arg name "sing-box-Hy2" --arg type "hysteria2" \
      --arg server "$ip" --argjson port "$port" --arg ports "$ports_clash" \
      --arg pwd "$password" --arg sni "bing.com" --arg uri "$uri" \
      '{tag:$tag, name:$name, type:$type, server:$server, port:$port, ports:$ports, password:$pwd, sni:$sni, uri:$uri}')"
    save_node_json "hy2-in" "$meta_json"
    ok "sing-box-Hy2 创建成功 (UDP ${port})"
}

# --- 协议 4: sing-box TUIC v5 ---
add_sb_tuic() {
    if [[ "${SKIP_UPDATE:-0}" != "1" || ! -x "$SB_BIN" ]]; then
        install_or_update_singbox || return 1
    fi
    init_sb_conf
    ensure_self_signed_cert

    local port uuid password ip uri_ip uri listen_ip node_json meta_json
    if [[ "${1:-}" == "auto" ]]; then
        port=20883
    else
        read -rp "TUIC 监听端口 (UDP) [直接回车默认 20883]: " port
        port="$(printf '%s' "${port:-20883}" | tr -d '[:space:]')"
    fi
    if ! valid_port "$port"; then
        warn "端口无效: ${port}"
        return 1
    fi

    uuid="$(cat /proc/sys/kernel/random/uuid)"
    password="$(openssl rand -base64 16 | tr -dc 'a-zA-Z0-9')"
    listen_ip="$(get_listen_addr)"

    node_json="$(jq -n --arg l "$listen_ip" --argjson p "$port" --arg u "$uuid" --arg pwd "$password" --arg crt "${CERT_DIR}/self.crt" --arg key "${CERT_DIR}/self.key" '{
      type: "tuic", tag: "tuic-in", listen: $l, listen_port: $p,
      users: [{ uuid: $u, password: $pwd }],
      congestion_control: "bbr",
      tls: { enabled: true, alpn: ["h3"], certificate_path: $crt, key_path: $key }
    }')"
    jq --argjson n "$node_json" '.inbounds = ([.inbounds[] | select(.tag != "tuic-in")] + [$n])' "$SB_CONF" > "${SB_CONF}.tmp" && mv "${SB_CONF}.tmp" "$SB_CONF"
    open_firewall_port "$port" "udp"
    reload_sb_service || return 1

    ip="$(get_public_ip)"
    uri_ip="$(format_uri_host "$ip")"
    uri="tuic://${uuid}:${password}@${uri_ip}:${port}?congestion_control=bbr&alpn=h3&sni=bing.com&allow_insecure=1#sing-box-TUICv5"
    meta_json="$(jq -n --arg tag "tuic-in" --arg name "sing-box-TUICv5" --arg type "tuic" \
      --arg server "$ip" --argjson port "$port" --arg uuid "$uuid" \
      --arg pwd "$password" --arg sni "bing.com" --arg uri "$uri" \
      '{tag:$tag, name:$name, type:$type, server:$server, port:$port, uuid:$uuid, password:$pwd, sni:$sni, uri:$uri}')"
    save_node_json "tuic-in" "$meta_json"
    ok "sing-box-TUICv5 创建成功 (UDP ${port})"
}

# --- 协议 5: sing-box Shadowsocks 2022 ---
add_sb_ss2022() {
    if [[ "${SKIP_UPDATE:-0}" != "1" || ! -x "$SB_BIN" ]]; then
        install_or_update_singbox || return 1
    fi
    init_sb_conf

    local port password ip uri_ip listen_ip userinfo uri node_json meta_json
    if [[ "${1:-}" == "auto" ]]; then
        port=21443
    else
        read -rp "SS2022 监听端口 (TCP+UDP) [直接回车默认 21443]: " port
        port="$(printf '%s' "${port:-21443}" | tr -d '[:space:]')"
    fi
    if ! valid_port "$port"; then
        warn "端口无效: ${port}"
        return 1
    fi

    password="$(openssl rand -base64 32 | tr -d '[:space:]')"
    listen_ip="$(get_listen_addr)"

    node_json="$(jq -n --arg l "$listen_ip" --argjson p "$port" --arg pwd "$password" '{
      type: "shadowsocks", tag: "ss2022-in", listen: $l, listen_port: $p,
      method: "2022-blake3-aes-256-gcm", password: $pwd
    }')"
    jq --argjson n "$node_json" '.inbounds = ([.inbounds[] | select(.tag != "ss2022-in")] + [$n])' "$SB_CONF" > "${SB_CONF}.tmp" && mv "${SB_CONF}.tmp" "$SB_CONF"
    open_firewall_port "$port" "tcp"
    open_firewall_port "$port" "udp"
    reload_sb_service || return 1

    ip="$(get_public_ip)"
    uri_ip="$(format_uri_host "$ip")"
    userinfo="$(printf '2022-blake3-aes-256-gcm:%s' "$password" | base64 -w 0)"
    uri="ss://${userinfo}@${uri_ip}:${port}#sing-box-SS2022"
    meta_json="$(jq -n --arg tag "ss2022-in" --arg name "sing-box-SS2022" --arg type "ss2022" \
      --arg server "$ip" --argjson port "$port" --arg cipher "2022-blake3-aes-256-gcm" \
      --arg pwd "$password" --arg uri "$uri" \
      '{tag:$tag, name:$name, type:$type, server:$server, port:$port, cipher:$cipher, password:$pwd, uri:$uri}')"
    save_node_json "ss2022-in" "$meta_json"
    ok "sing-box-SS2022 创建成功 (TCP+UDP ${port})"
}

# --- 一键部署全部 5 大协议并生成全套订阅 ---
deploy_all_protocols() {
    local hop_range=""
    read -rp "是否为 Hysteria2 开启端口跳跃? 如 25000:45000 (不懂请直接按回车跳过): " hop_range
    info "开始一键部署全部 5 大主流协议，请稍候..."
    install_or_update_xray || warn "Xray 内核安装失败，将跳过 Xray 协议"
    install_or_update_singbox || warn "sing-box 内核安装失败，将跳过 sing-box 协议"

    export SKIP_UPDATE=1
    if [[ -x "$XRAY_BIN" ]]; then
        add_xray_reality_vision auto || true
        add_xray_reality_grpc auto || true
    fi
    if [[ -x "$SB_BIN" ]]; then
        add_sb_hy2 auto "$hop_range" || true
        add_sb_tuic auto || true
        add_sb_ss2022 auto || true
    fi
    unset SKIP_UPDATE

    enable_bbr
    install_self_copy
    setup_sub_service
    ok "一键部署流程完成！以后输入 proxy-mgr 随时打开此菜单"
}

# --- 服务端分流管理 ---
add_domain_routing() {
    echo -e "\n${BLUE}--- 服务端分流规则管理 ---${NC}"
    echo "1. 添加屏蔽域名 (如广告/滥用域名 -> 直接拦截)"
    echo "2. 接入本地 WARP SOCKS5 (用于 OpenAI / Netflix 解锁分流)"
    read -rp "请选择 [1-2]: " rc
    if [[ "$rc" == "1" ]]; then
        local dom=""
        read -rp "输入要屏蔽的域名后缀 (如 doubleclick.net): " dom
        dom="$(printf '%s' "$dom" | tr -d '[:space:]')"
        [[ -z "$dom" ]] && return 0
        if [[ -s "$XRAY_CONF" ]]; then
            jq --arg d "domain:${dom}" '.routing.rules += [{type:"field", domain:[$d], outboundTag:"block"}]' "$XRAY_CONF" > "${XRAY_CONF}.tmp" && mv "${XRAY_CONF}.tmp" "$XRAY_CONF"
            reload_xray_service || true
        fi
        if [[ -s "$SB_CONF" ]]; then
            jq --arg d "$dom" '.route.rules += [{domain_suffix:[$d], action:"reject"}]' "$SB_CONF" > "${SB_CONF}.tmp" && mv "${SB_CONF}.tmp" "$SB_CONF"
            reload_sb_service || true
        fi
        ok "已将 ${dom} 加入屏蔽列表"
    elif [[ "$rc" == "2" ]]; then
        info "说明: 本功能需本机先运行 WARP SOCKS5 服务 (例如监听 127.0.0.1:40000)"
        local wp=""
        read -rp "请输入 WARP SOCKS5 端口 [直接回车默认 40000]: " wp
        wp="$(printf '%s' "${wp:-40000}" | tr -d '[:space:]')"
        if ! valid_port "$wp"; then
            warn "端口无效: ${wp}"
            return 1
        fi
        if [[ -s "$SB_CONF" ]]; then
            jq --argjson p "$wp" '
              .outbounds = ([.outbounds[] | select(.tag != "warp-out")] + [{type:"socks", tag:"warp-out", server:"127.0.0.1", server_port:$p}]) |
              .route.rules = ([.route.rules[] | select(.outbound != "warp-out")] + [{domain_suffix:["openai.com","chatgpt.com","netflix.com","nflxvideo.net"], action:"route", outbound:"warp-out"}])
            ' "$SB_CONF" > "${SB_CONF}.tmp" && mv "${SB_CONF}.tmp" "$SB_CONF"
            reload_sb_service || true
        fi
        if [[ -s "$XRAY_CONF" ]]; then
            jq --argjson p "$wp" '
              .outbounds = ([.outbounds[] | select(.tag != "warp-out")] + [{protocol:"socks", tag:"warp-out", settings:{servers:[{address:"127.0.0.1", port:$p}]}}]) |
              .routing.rules = ([.routing.rules[] | select(.outboundTag != "warp-out")] + [{type:"field", domain:["geosite:openai","geosite:netflix"], outboundTag:"warp-out"}])
            ' "$XRAY_CONF" > "${XRAY_CONF}.tmp" && mv "${XRAY_CONF}.tmp" "$XRAY_CONF"
            reload_xray_service || true
        fi
        ok "OpenAI / Netflix 已分流至本地 WARP (${wp})"
    fi
}

# --- 脚本自更新与 Cron 定时更新 ---
self_update() {
    if [[ "$SCRIPT_URL" == *"YOUR_USERNAME"* ]]; then
        warn "尚未设置你自己的 SCRIPT_URL，跳过脚本自更新（内核更新不受影响）"
        return 0
    fi
    info "正在检测脚本更新..."
    local tmp_script
    tmp_script="$(mktemp)"
    if curl -fsSL --max-time 30 --retry 2 "$SCRIPT_URL" -o "$tmp_script" && bash -n "$tmp_script"; then
        install -m 755 "$tmp_script" "$SCRIPT_PATH"
        rm -f "$tmp_script"
        ok "脚本已更新至最新版"
    else
        rm -f "$tmp_script"
        warn "脚本更新下载或校验失败，保留当前版本"
    fi
}

setup_auto_update_cron() {
    install_self_copy
    systemctl enable --now cron >/dev/null 2>&1 || true
    local cur_cron=""
    cur_cron="$(crontab -l 2>/dev/null || true)"
    {
        printf '%s\n' "$cur_cron" | grep -v "proxy-mgr --auto-update" || true
        echo "0 4 * * * ${SCRIPT_PATH} --auto-update >> ${LOG_FILE} 2>&1"
    } | crontab -
    ok "已设置每日凌晨 04:00 自动检测并更新 Xray / sing-box 内核"
}

pause_back() {
    echo ""
    read -rp "按回车键返回主菜单..." _dummy || true
}

# --- 主菜单 ---
main_menu() {
    check_root
    check_os
    detect_arch
    install_deps

    if [[ "${1:-}" == "--auto-update" ]]; then
        install_or_update_xray || true
        install_or_update_singbox || true
        self_update || true
        exit 0
    fi

    while true; do
        clear 2>/dev/null || true
        echo -e "${BLUE}========================================================${NC}"
        echo -e "   Proxy Manager v${SCRIPT_VERSION} (sing-box + Xray 全能版)"
        echo -e "${BLUE}========================================================${NC}"
        echo -e "  1. [一键] 部署全部 5 大主流协议 + 生成全套订阅"
        echo -e "  2. [Xray]     VLESS + Vision + REALITY"
        echo -e "  3. [Xray]     VLESS + gRPC + REALITY"
        echo -e "  4. [sing-box] Hysteria2 (支持端口跳跃)"
        echo -e "  5. [sing-box] TUIC v5"
        echo -e "  6. [sing-box] Shadowsocks 2022"
        echo -e "  7. 生成/刷新/查看 订阅链接 (Clash + v2Ray + 单协议)"
        echo -e "  8. 服务端分流管理 (屏蔽域名 / WARP 解锁分流)"
        echo -e "  9. 立即更新 Xray / sing-box 内核 & 脚本"
        echo -e " 10. 开启系统 BBR / 开启每日自动更新 (Cron)"
        echo -e " 11. 查看所有服务状态与已建节点链接"
        echo -e "  0. 退出"
        echo -e "${BLUE}========================================================${NC}"
        local choice=""
        read -rp "请选择操作 [0-11]: " choice || exit 0
        case "$choice" in
            1) deploy_all_protocols; pause_back ;;
            2) add_xray_reality_vision && print_all_sub_links; pause_back ;;
            3) add_xray_reality_grpc && print_all_sub_links; pause_back ;;
            4) add_sb_hy2 && print_all_sub_links; pause_back ;;
            5) add_sb_tuic && print_all_sub_links; pause_back ;;
            6) add_sb_ss2022 && print_all_sub_links; pause_back ;;
            7) setup_sub_service; pause_back ;;
            8) add_domain_routing; pause_back ;;
            9) install_or_update_xray || true; install_or_update_singbox || true; self_update || true; pause_back ;;
            10) enable_bbr; setup_auto_update_cron; pause_back ;;
            11)
                systemctl status proxy-xray proxy-singbox proxy-sub --no-pager -l 2>/dev/null || true
                echo -e "\n--- 已建节点链接 ---"
                if [[ -s "$NODES_JSON" ]]; then
                    jq -r 'to_entries[] | "[\(.value.name)] \(.value.uri)"' "$NODES_JSON"
                else
                    echo "暂无已建节点"
                fi
                pause_back
                ;;
            0) exit 0 ;;
            *) warn "请输入 0 到 11 之间的数字"; sleep 1 ;;
        esac
    done
}

main_menu "$@"
# === END OF SCRIPT ===
