#!/usr/bin/env bash
# ==============================================================================
# Proxy Manager - sing-box & Xray 双内核管理脚本（版本见 SCRIPT_VERSION）
# 新增: 订阅 HTTPS | 多用户支持 | 智能分流 | 端口检测 | 节点删除
# 适用系统: Debian 11/12, Ubuntu 20.04/22.04/24.04 (amd64 / arm64)
# ==============================================================================

set -uo pipefail

SCRIPT_VERSION="2.8.28"
SCRIPT_PATH="/usr/local/bin/proxy-mgr"
SCRIPT_URL="https://raw.githubusercontent.com/leyubo/proxy-script/main/proxy-manager.sh"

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
BRIGHT_YELLOW='\033[1;33m'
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
        x86_64|amd64) ARCH_SB="amd64"; ARCH_XRAY="64" ;;
        aarch64|arm64) ARCH_SB="arm64"; ARCH_XRAY="arm64-v8a" ;;
        *) err "不支持的 CPU 架构: ${raw_arch}" ;;
    esac
}

install_self_copy() {
    local current_file=""
    current_file="$(readlink -f "$0" 2>/dev/null || true)"
    if [[ -n "$current_file" && -f "$current_file" && "$current_file" != "$SCRIPT_PATH" ]]; then
        install -m 755 "$current_file" "$SCRIPT_PATH" 2>/dev/null || true
    fi
    if [[ ! -s "$SCRIPT_PATH" ]]; then
        # 用 bash <(curl ...) 运行时 $0 是进程替换管道，没有可复制的源文件，
        # 旧版会跳过落盘、只留一个指向不存在文件的 aa 链接，退出菜单后 aa 就找不到。
        # 这里直接从仓库下载一份落盘，保证 aa 退出后还能用。
        local tmp_script=""
        tmp_script="$(mktemp)"
        if command -v curl >/dev/null 2>&1 \
            && curl -fsL --max-time 30 --retry 3 --retry-delay 2 "$SCRIPT_URL" -o "$tmp_script" \
            && [[ $(wc -c < "$tmp_script") -gt 20000 ]] && bash -n "$tmp_script"; then
            install -m 755 "$tmp_script" "$SCRIPT_PATH" 2>/dev/null || true
        else
            warn "脚本未能落盘到 ${SCRIPT_PATH}，快捷命令 aa 本次无法设置；请改用下载后运行：curl -fsSL ${SCRIPT_URL} -o proxy-manager.sh && bash proxy-manager.sh"
        fi
        rm -f "$tmp_script"
    fi
    setup_short_command
}

# 创建快捷入口：登录 VPS 后输入 aa 即可打开管理菜单。
setup_short_command() {
    local aa_path="/usr/local/bin/aa"
    if [[ ! -s "$SCRIPT_PATH" ]]; then
        warn "脚本文件 ${SCRIPT_PATH} 不存在，未设置快捷命令 aa，避免留下失效链接。"
        return 0
    fi
    if [[ -e "$aa_path" || -L "$aa_path" ]]; then
        local existing_target=""
        existing_target="$(readlink -f "$aa_path" 2>/dev/null || true)"
        if [[ "$existing_target" != "$SCRIPT_PATH" ]]; then
            warn "检测到 ${aa_path} 已被其他程序占用，为避免覆盖，未修改 aa 命令。"
            return 0
        fi
    fi
    ln -sfn "$SCRIPT_PATH" "$aa_path"
    chmod 755 "$SCRIPT_PATH" 2>/dev/null || true
    if [[ -x "$aa_path" ]]; then
        ok "快捷命令已设置：aa"
    else
        warn "快捷命令 aa 设置后仍不可执行，请检查 ${aa_path} 与 ${SCRIPT_PATH}。"
    fi
}

secure_workdir_permissions() {
    # nodes.json / sub.meta 含全部节点凭据与订阅 Token，工作目录只允许 root 进入
    chmod 700 "$WORK_DIR" "$CERT_DIR" 2>/dev/null || true
    local f
    for f in "$NODES_JSON" "$SUB_META" "$XRAY_CONF" "$SB_CONF" "${WORK_DIR}/argo.token"; do
        [[ -f "$f" ]] && chmod 600 "$f" 2>/dev/null || true
    done
}

install_deps() {
    mkdir -p "$WORK_DIR" "$SUB_DIR" "$CERT_DIR" "$XRAY_ASSET_DIR"
    secure_workdir_permissions
    touch "$LOG_FILE"
    if [[ ! -s "$NODES_JSON" ]]; then
        echo '{}' > "$NODES_JSON"
    fi

    local need_install=0
    local cmd
    for cmd in jq curl unzip tar openssl python3 iptables netfilter-persistent crontab ss; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            need_install=1
            break
        fi
    done

    if [[ "$need_install" -eq 1 ]]; then
        info "首次运行正在安装基础工具，请耐心等待..."
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -y >>"$LOG_FILE" 2>&1 || true
        if ! apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" \
            curl jq unzip tar openssl cron python3 iptables iptables-persistent netfilter-persistent iproute2 >>"$LOG_FILE" 2>&1; then
            err "依赖安装失败，请运行 tail -n 30 ${LOG_FILE} 查看原因"
        fi
        ok "基础工具安装完成"
    fi

    write_helper_scripts
}

get_public_ip() {
    local ip=""
    ip="$(curl -4 -fsSL --max-time 5 https://api.ipify.org 2>/dev/null || true)"
    [[ -z "$ip" ]] && ip="$(curl -4 -fsSL --max-time 5 https://ifconfig.me 2>/dev/null || true)"
    [[ -z "$ip" ]] && ip="$(curl -fsSL --max-time 5 https://api64.ipify.org 2>/dev/null || true)"
    ip="$(printf '%s' "$ip" | tr -d '[:space:]')"
    [[ -z "$ip" ]] && ip="$(hostname -I 2>/dev/null | awk '{print $1}' | tr -d '[:space:]' || true)"
    [[ -z "$ip" ]] && ip="VPS_IP"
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

check_port_available() {
    local port="$1"
    if command -v ss >/dev/null 2>&1; then
        if ss -tuln | grep -qE ":${port}\s"; then
            return 1
        fi
    fi
    return 0
}

# 生成一个未被占用的随机端口（10000-60000）
random_free_port() {
    local p tries=0
    while (( tries < 50 )); do
        p="$(shuf -i 10000-60000 -n 1)"
        if check_port_available "$p"; then
            printf '%s' "$p"
            return 0
        fi
        tries=$((tries + 1))
    done
    printf '%s' "$p"
}

# 交互选端口：回车随机，输入数字用指定端口。结果写入全局变量 PICKED_PORT。
pick_port() {
    local def="$1" input=""
    read -rp "监听端口 [回车随机，或输入指定端口]: " input
    input="$(printf '%s' "$input" | tr -d '[:space:]')"
    if [[ -z "$input" || "$input" == "r" || "$input" == "R" ]]; then
        PICKED_PORT="$(random_free_port)"
        info "已随机分配端口: ${PICKED_PORT}"
    else
        PICKED_PORT="$input"
    fi
}

get_latest_tag() {
    local repo="$1"
    local tag=""
    tag="$(curl -fsSL --max-time 15 --retry 2 "https://api.github.com/repos/${repo}/releases/latest" 2>/dev/null | jq -r '.tag_name // empty' 2>/dev/null || true)"
    if [[ -z "$tag" ]]; then
        local eff_url=""
        eff_url="$(curl -fsSLI -o /dev/null -w '%{url_effective}' --max-time 15 "https://github.com/${repo}/releases/latest" 2>/dev/null || true)"
        [[ "$eff_url" == */releases/tag/* ]] && tag="${eff_url##*/releases/tag/}"
    fi
    printf '%s' "$(printf '%s' "$tag" | tr -d '[:space:]')"
}

open_firewall_port() {
    local port="$1"
    local proto="$2"
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
        ufw allow "${port}/${proto}" >/dev/null 2>&1 || true
    fi
}

ensure_self_signed_cert() {
    if [[ ! -s "${CERT_DIR}/self.crt" || ! -s "${CERT_DIR}/self.key" ]] || ! openssl x509 -in "${CERT_DIR}/self.crt" -noout -ext subjectAltName 2>/dev/null | grep -Fq "DNS:bing.com"; then
        info "正在生成自签名 TLS 证书..."
        openssl ecparam -name prime256v1 -genkey -noout -out "${CERT_DIR}/self.key" >>"$LOG_FILE" 2>&1 || err "私钥生成失败"
        openssl req -x509 -new -nodes -key "${CERT_DIR}/self.key" -out "${CERT_DIR}/self.crt" \
            -subj "/CN=bing.com" -addext "subjectAltName=DNS:bing.com,DNS:www.bing.com" -days 3650 >>"$LOG_FILE" 2>&1 || err "证书生成失败"
    fi
}

# --- 写入订阅生成器与 HTTPS 订阅服务 ---
write_helper_scripts() {
    cat > "$GEN_SUB_PY" <<'PYEOF'
import base64
import json
import os
import sys

nodes_file = sys.argv[1]
out_dir = sys.argv[2]
server_ipv6 = sys.argv[3] if len(sys.argv) > 3 else ""
ipv6_strategy = sys.argv[4] if len(sys.argv) > 4 else "priority"

if not os.path.exists(nodes_file) or os.path.getsize(nodes_file) == 0:
    sys.exit(0)

with open(nodes_file, "r", encoding="utf-8") as f:
    data = json.load(f)

nodes = list(data.values())

# IPv6 入口副本：服务器有公网 IPv6 时，每个直连节点多生成一个 IPv6 入口版本，
# 客户端自动选择组测延迟择优；接入网没有 IPv6 时该节点测不通、自动跳过。
# Argo 节点走域名，不生成副本。
if ipv6_strategy != "off" and server_ipv6 and ":" in server_ipv6:
    extra = []
    for n in nodes:
        if "argo" in n.get("type", "") or ":" in str(n.get("server", "")):
            continue
        m = dict(n)
        m["_ipv6_copy"] = True
        m["name"] = "IPv6-" + n["name"]
        m["server"] = server_ipv6
        # Hy2 端口跳跃靠 IPv4 iptables 转发，IPv6 没有对应规则，
        # 副本去掉跳跃只走主端口，否则客户端跳到无监听端口会超时。
        m.pop("ports", None)
        uri = n.get("uri", "")
        if "mport=" in uri:
            uri = uri.split("&mport=")[0] + ("#" + uri.split("#",1)[1] if "#" in uri else "")
        old = "@" + str(n.get("server", "")) + ":"
        if old in uri:
            uri = uri.replace(old, "@[" + server_ipv6 + "]:", 1)
            if "#" in uri:
                uri = uri.replace("#", "#IPv6-", 1)
            m["uri"] = uri
        extra.append(m)
    nodes = nodes + extra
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
            "      support-x25519mlkem768: true",
        ]
    elif t == "vless-grpc":
        lines += [
            "    type: vless",
            f"    server: {q(n['server'])}",
            f"    port: {int(n['port'])}",
            f"    uuid: {q(n['uuid'])}",
            "    network: grpc",
            "    tls: true",
            "    udp: false",
            f"    servername: {q(n['sni'])}",
            "    client-fingerprint: chrome",
            "    reality-opts:",
            f"      public-key: {q(n['pbk'])}",
            f"      short-id: {q(n['sid'])}",
            "      support-x25519mlkem768: true",
            "    grpc-opts:",
            f"      grpc-service-name: {q(n['service_name'])}",
        ]
    elif t == "vless-xhttp":
        lines += [
            "    type: vless",
            f"    server: {q(n['server'])}",
            f"    port: {int(n['port'])}",
            f"    uuid: {q(n['uuid'])}",
            "    network: xhttp",
            "    tls: true",
            "    udp: false",
            f"    servername: {q(n['sni'])}",
            "    client-fingerprint: chrome",
            "    reality-opts:",
            f"      public-key: {q(n['pbk'])}",
            f"      short-id: {q(n['sid'])}",
            "      support-x25519mlkem768: true",
            "    xhttp-opts:",
            f"      path: {q(n.get('path','/'))}",
            "      mode: auto",
        ]
    elif t == "vless-xhttp-argo":
        lines += [
            "    type: vless",
            f"    server: {q(n['server'])}",
            f"    port: {int(n['port'])}",
            f"    uuid: {q(n['uuid'])}",
            "    network: xhttp",
            "    tls: true",
            "    udp: false",
            f"    servername: {q(n.get('sni', n['server']))}",
            "    client-fingerprint: chrome",
            "    xhttp-opts:",
            f"      path: {q(n.get('path','/'))}",
            f"      host: {q(n.get('sni', n['server']))}",
            "      mode: packet-up",
        ]
    elif "ws" in t and "argo" in t:
        # 旧版短暂生成的 WS Argo 节点：订阅重建时不能丢掉 ws 参数，
        # 否则刷新订阅后 Argo 节点只剩名称、连不上。
        lines += [
            "    type: vless",
            f"    server: {q(n['server'])}",
            f"    port: {int(n['port'])}",
            f"    uuid: {q(n['uuid'])}",
            "    network: ws",
            "    tls: true",
            "    udp: false",
            f"    servername: {q(n.get('sni', n['server']))}",
            "    client-fingerprint: chrome",
            "    ws-opts:",
            f"      path: {q(n.get('path','/'))}",
            "      headers:",
            f"        Host: {q(n.get('sni', n['server']))}",
        ]
    elif t == "anytls":
        lines += [
            "    type: anytls",
            f"    server: {q(n['server'])}",
            f"    port: {int(n['port'])}",
            f"    password: {q(n['password'])}",
            f"    sni: {q(n.get('sni','bing.com'))}",
            "    skip-cert-verify: true",
            "    udp: true",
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
            "    reduce-rtt: true",
            "    udp-relay-mode: native",
            "    congestion-controller: bbr",
            f"    sni: {q(n['sni'])}",
            "    skip-cert-verify: true",
        ]
    return "\n".join(lines)

KNOWN_TYPES = {"vless-vision", "vless-grpc", "vless-xhttp", "vless-xhttp-argo",
               "anytls", "hysteria2", "tuic"}

def is_known(n):
    t = n.get("type", "")
    return t in KNOWN_TYPES or ("ws" in t and "argo" in t)

def build_clash_yaml(node_list):
    # 未知类型只生成名称会让 Clash 整份配置失效；宁可跳过该节点。
    node_list = [n for n in node_list if is_known(n)]
    names = [n["name"] for n in node_list]
    if not names:
        return "proxies: []\n"
    proxy_blocks = "\n".join(build_clash_proxy(n) for n in node_list)
    name_lines = "\n".join(f"      - {q(nm)}" for nm in names)
    # 有 IPv6 入口节点时加故障转移：优先 IPv6 组，接入网无 IPv6 测不通自动切自动选择。
    ipv6_names = [nm for nm in names if nm.startswith("IPv6-")]
    auto_names = names
    if ipv6_names and ipv6_strategy == "priority":
        ipv6_lines = "\n".join(f"      - {q(nm)}" for nm in ipv6_names)
        extra_groups = f"""
  - name: "IPv6自动选择"
    type: url-test
    url: http://www.gstatic.com/generate_204
    interval: 60
    tolerance: 50
    lazy: false
    proxies:
{ipv6_lines}

  - name: "故障转移"
    type: fallback
    url: http://www.gstatic.com/generate_204
    interval: 60
    lazy: false
    proxies:
      - "IPv6自动选择"
      - "自动选择"
"""
        manual_first = '      - "故障转移"\n      - "自动选择"'
        auto_names = [nm for nm in names if not nm.startswith("IPv6-")] or names
    else:
        extra_groups = ""
        manual_first = '      - "自动选择"' 
    auto_lines = "\n".join(f"      - {q(nm)}" for nm in auto_names)
    return f"""# Proxy Manager v2.6 自动生成
mixed-port: 7890
allow-lan: false
mode: rule
log-level: info
ipv6: true
find-process-mode: strict
unified-delay: true
tcp-concurrent: true
global-client-fingerprint: chrome

dns:
  enable: true
  ipv6: false
  enhanced-mode: fake-ip
  fake-ip-range: 198.18.0.1/16
  nameserver:
    - https://dns.alidns.com/dns-query
    - https://doh.pub/dns-query
  proxy-server-nameserver:
    - 223.5.5.5
    - 119.29.29.29
  fallback:
    - https://1.1.1.1/dns-query
    - https://8.8.8.8/dns-query
  fallback-filter:
    geoip: true
    geoip-code: CN

proxies:
{proxy_blocks}

proxy-groups:{extra_groups}
  - name: "自动选择"
    type: url-test
    url: http://www.gstatic.com/generate_204
    interval: 60
    tolerance: 50
    lazy: false
    proxies:
{auto_lines}

  - name: "负载均衡"
    type: load-balance
    strategy: consistent-hashing
    url: http://www.gstatic.com/generate_204
    interval: 300
    lazy: true
    proxies:
{name_lines}

  - name: "手动选择"
    type: select
    proxies:
{manual_first}
      - "负载均衡"
{name_lines}


rules:
  - IP-CIDR,10.0.0.0/8,DIRECT,no-resolve
  - IP-CIDR,172.16.0.0/12,DIRECT,no-resolve
  - IP-CIDR,192.168.0.0/16,DIRECT,no-resolve
  - IP-CIDR,127.0.0.0/8,DIRECT,no-resolve
  - IP-CIDR,169.254.0.0/16,DIRECT,no-resolve
  - IP-CIDR6,fc00::/7,DIRECT,no-resolve
  - IP-CIDR6,fe80::/10,DIRECT,no-resolve
  - IP-CIDR6,::1/128,DIRECT,no-resolve
  - GEOSITE,private,DIRECT
  - GEOSITE,category-ads-all,REJECT
  - DOMAIN-SUFFIX,browserleaks.com,手动选择
  - GEOSITE,cn,DIRECT
  - GEOIP,CN,DIRECT,no-resolve
  - GEOSITE,google,手动选择
  - GEOSITE,youtube,手动选择
  - GEOSITE,telegram,手动选择
  - GEOSITE,twitter,手动选择
  - GEOSITE,openai,手动选择
  - GEOSITE,netflix,手动选择
  - GEOSITE,github,手动选择
  - MATCH,手动选择
"""

# 主订阅只含管理员节点；添加用户的节点只进各自的 user/<uuid>/ 订阅，
# 否则管理员自己的自动选择组会混入并可能选到别人的节点。
admin_nodes = [n for n in nodes if not n.get("user_label")]
all_uris = "\n".join(n["uri"] for n in admin_nodes if n.get("uri"))
all_b64 = base64.b64encode((all_uris + "\n").encode("utf-8")).decode("ascii") if all_uris else ""
with open(os.path.join(out_dir, "v2ray.txt"), "w", encoding="utf-8") as f:
    f.write(all_b64)

with open(os.path.join(out_dir, "clash.yaml"), "w", encoding="utf-8") as f:
    f.write(build_clash_yaml(admin_nodes))

for n in nodes:
    # IPv6 副本与原节点同 tag，不能写 single/，否则会覆盖原节点的单节点订阅。
    if n.get("_ipv6_copy"):
        continue
    tag = n["tag"]
    single_b64 = base64.b64encode((n["uri"] + "\n").encode("utf-8")).decode("ascii")
    with open(os.path.join(single_dir, f"{tag}.txt"), "w", encoding="utf-8") as f:
        f.write(single_b64)
    with open(os.path.join(single_dir, f"{tag}.yaml"), "w", encoding="utf-8") as f:
        f.write(build_clash_yaml([n]))

# 为每个额外用户生成独立订阅目录，目录名为用户设置的订阅 UUID。
# 同一用户可能有多个协议节点（菜单 4 选 7），且每个直连节点还有 IPv6 副本，
# 必须按 sub_uuid 分组整组写入，逐个写会互相覆盖、最后只剩一个节点。
user_nodes = {}
for n in nodes:
    sub_uuid = n.get("sub_uuid")
    if n.get("user_label") and sub_uuid:
        user_nodes.setdefault(sub_uuid, []).append(n)
for sub_uuid, group in user_nodes.items():
    user_dir = os.path.join(out_dir, "user", sub_uuid)
    os.makedirs(user_dir, exist_ok=True)
    group_uris = "\n".join(n["uri"] for n in group if n.get("uri"))
    group_b64 = base64.b64encode((group_uris + "\n").encode("utf-8")).decode("ascii") if group_uris else ""
    with open(os.path.join(user_dir, "v2ray.txt"), "w", encoding="utf-8") as f:
        f.write(group_b64)
    with open(os.path.join(user_dir, "clash.yaml"), "w", encoding="utf-8") as f:
        f.write(build_clash_yaml(group))
PYEOF

    cat > "$SUB_SERVER_PY" <<'PYEOF'
import json
import os
import re
import ssl
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

base_dir = os.path.realpath(sys.argv[1])
if len(sys.argv) >= 8:
    # 旧版启动参数（Token 在命令行里，systemctl status 会显示）；迁移后不再使用。
    port = int(sys.argv[2])
    legacy_token = sys.argv[3]
    admin_uuid = sys.argv[4]
    nodes_file = sys.argv[5]
    cert_file = sys.argv[6]
    key_file = sys.argv[7]
else:
    # 新版只传 sub.meta 路径，端口/Token/管理员 UUID 从文件读，不进进程参数。
    meta = {}
    with open(sys.argv[2], encoding="utf-8") as f:
        for line in f:
            if "=" in line:
                k, v = line.rstrip("\n").split("=", 1)
                meta[k.strip()] = v.strip()
    port = int(meta["SUB_PORT"])
    legacy_token = meta["SUB_TOKEN"]
    admin_uuid = meta["ADMIN_SUB_UUID"]
    nodes_file = sys.argv[3]
    cert_file = sys.argv[4]
    key_file = sys.argv[5]
legacy_root = os.path.realpath(os.path.join(base_dir, legacy_token))
UUID_RE = re.compile(r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")

def user_uuids():
    try:
        with open(nodes_file, encoding="utf-8") as f:
            data = json.load(f)
        return {str(v.get("sub_uuid", "")).lower() for v in data.values()
                if v.get("user_label") and v.get("sub_uuid")}
    except Exception:
        return set()

class SubHandler(BaseHTTPRequestHandler):
    def _serve(self, send_body=True):
        raw_path = self.path.split("?", 1)[0]
        try:
            path = __import__("urllib.parse", fromlist=["unquote"]).unquote(raw_path, errors="strict")
        except Exception:
            self.send_error(404); return
        if "\\" in path or ".." in path or "%" in path or "//" in path:
            self.send_error(404); return
        parts = path.strip("/").split("/")
        target = None
        # 新格式：/<订阅UUID>/clash.yaml 或 /<订阅UUID>/v2ray.txt
        if len(parts) == 2 and UUID_RE.fullmatch(parts[0]):
            token, filename = parts
            if token.lower() == admin_uuid.lower():
                if filename in ("clash.yaml", "v2ray.txt"):
                    target = os.path.join(legacy_root, filename)
            elif token.lower() in user_uuids() and filename in ("clash.yaml", "v2ray.txt"):
                target = os.path.join(legacy_root, "user", token.lower(), filename)
        # 管理员可按单节点订阅；仍使用管理员 UUID 认证。
        elif len(parts) == 3 and UUID_RE.fullmatch(parts[0]) and parts[0].lower() == admin_uuid.lower() and parts[1] == "single":
            if re.fullmatch(r"[A-Za-z0-9_.-]+\.(yaml|txt)", parts[2]):
                target = os.path.join(legacy_root, "single", parts[2])
        # 兼容旧版 /<旧Token>/... 链接，便于升级后旧订阅短期继续使用。
        elif len(parts) >= 2 and parts[0] == legacy_token and all(x not in ("", ".", "..") for x in parts):
            target = os.path.join(base_dir, *parts)
        if not target:
            self._access_log(404, "-")
            self.send_error(404, "Not Found"); return
        full_path = os.path.realpath(target)
        # 允许管理员聚合订阅文件直接位于 legacy_root 根目录，
        # 同时仍限制所有目标必须位于 legacy_root 内，防止目录穿越。
        if not (full_path == legacy_root or full_path.startswith(legacy_root + os.sep)) or not os.path.isfile(full_path):
            self.send_error(404, "Not Found"); return
        self._access_log(200, os.path.basename(full_path))
        with open(full_path, "rb") as f:
            content = f.read()
        self.send_response(200)
        self.send_header("Content-Type", "text/yaml; charset=utf-8" if full_path.endswith(".yaml") else "text/plain; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("profile-update-interval", "24")
        self.send_header("Content-Length", str(len(content)))
        self.end_headers()
        if send_body:
            self.wfile.write(content)

    def _access_log(self, status, filename):
        # 只记时间/来源IP/文件名/状态，绝不记路径里的订阅UUID或Token
        try:
            import datetime
            log_path = os.path.join(os.path.dirname(base_dir), "sub-access.log")
            if os.path.exists(log_path) and os.path.getsize(log_path) > 1048576:
                with open(log_path, encoding="utf-8", errors="ignore") as f:
                    tail = f.readlines()[-2000:]
                with open(log_path, "w", encoding="utf-8") as f:
                    f.writelines(tail)
            with open(log_path, "a", encoding="utf-8") as f:
                f.write("%s %s %s %s\n" % (datetime.datetime.now().strftime("%F %T"),
                        self.client_address[0], filename, status))
        except Exception:
            pass
    def do_GET(self): self._serve(True)
    def do_HEAD(self): self._serve(False)
    def log_message(self, fmt, *args): return

httpd = ThreadingHTTPServer(("0.0.0.0", port), SubHandler)
if cert_file and cert_file != "none":
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(certfile=cert_file, keyfile=key_file)
    httpd.socket = context.wrap_socket(httpd.socket, server_side=True)
httpd.serve_forever()
PYEOF
}

init_xray_conf() {
    [[ -s "$XRAY_CONF" ]] && return 0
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
    [[ -s "$SB_CONF" ]] && return 0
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

enable_bbr() {
    if sysctl net.ipv4.tcp_congestion_control 2>/dev/null | grep -q "bbr"; then
        ok "BBR 已开启"
        return 0
    fi
    cat > /etc/sysctl.d/99-proxy-bbr.conf <<EOF
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.ipv4.tcp_fastopen = 3
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
EOF
    sysctl --system >>"$LOG_FILE" 2>&1 && ok "BBR 已开启" || warn "BBR 参数写入完成，部分可能不支持"
}

install_or_update_xray() {
    local latest_tag="" current_ver="none"
    latest_tag="$(get_latest_tag "XTLS/Xray-core")"
    [[ -z "$latest_tag" ]] && { warn "无法获取 Xray 最新版本"; return 1; }
    local clean_latest="${latest_tag#v}"
    [[ -x "$XRAY_BIN" ]] && current_ver="$("$XRAY_BIN" version 2>/dev/null | head -n1 | awk '{print $2}' || echo "unknown")"
    if [[ "$current_ver" == "$clean_latest" && -s "${XRAY_ASSET_DIR}/geoip.dat" ]]; then
        ok "Xray 已是最新 (${current_ver})"
        return 0
    fi
    info "正在安装/更新 Xray: ${current_ver} -> ${clean_latest}"
    local tmp_dir; tmp_dir="$(mktemp -d)"
    local dl_url="https://github.com/XTLS/Xray-core/releases/download/${latest_tag}/Xray-linux-${ARCH_XRAY}.zip"
    if ! curl -fsSL --max-time 120 --retry 3 -o "${tmp_dir}/xray.zip" "$dl_url"; then
        rm -rf "$tmp_dir"; warn "Xray 下载失败"; return 1
    fi
    # 官方每个资产旁有 .dgst 校验文件，核对 SHA2-256 再解压，防下载损坏/被换包
    local dgst expected actual
    dgst="$(curl -fsSL --max-time 30 --retry 3 "${dl_url}.dgst" 2>/dev/null || true)"
    expected="$(printf '%s' "$dgst" | sed -n 's/^SHA2-256=[[:space:]]*//p' | head -n1 | tr -d '[:space:]' | tr 'A-F' 'a-f')"
    actual="$(sha256sum "${tmp_dir}/xray.zip" 2>/dev/null | awk '{print $1}')"
    if [[ ! "$expected" =~ ^[0-9a-f]{64}$ || "$expected" != "$actual" ]]; then
        rm -rf "$tmp_dir"; warn "Xray 下载包校验失败（与官方 SHA2-256 不符），已放弃更新，旧版未动"; return 1
    fi
    unzip -qo "${tmp_dir}/xray.zip" -d "$tmp_dir" || { rm -rf "$tmp_dir"; return 1; }
    local new_bin; new_bin="$(find "$tmp_dir" -type f -name "xray" | head -n1 || true)"
    [[ -z "$new_bin" ]] && { rm -rf "$tmp_dir"; return 1; }
    mkdir -p "$XRAY_ASSET_DIR"
    [[ -f "${tmp_dir}/geoip.dat" ]] && install -m 644 "${tmp_dir}/geoip.dat" "${XRAY_ASSET_DIR}/geoip.dat"
    [[ -f "${tmp_dir}/geosite.dat" ]] && install -m 644 "${tmp_dir}/geosite.dat" "${XRAY_ASSET_DIR}/geosite.dat"
    [[ -x "$XRAY_BIN" ]] && cp -f "$XRAY_BIN" "${XRAY_BIN}.bak" 2>/dev/null || true
    install -m 755 "$new_bin" "$XRAY_BIN"
    rm -rf "$tmp_dir"
    if [[ -f /etc/systemd/system/proxy-xray.service && -s "$XRAY_CONF" ]]; then
        if XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -config "$XRAY_CONF" >/dev/null 2>&1; then
            systemctl restart proxy-xray
            sleep 2
            if ! systemctl is-active --quiet proxy-xray; then
                [[ -x "${XRAY_BIN}.bak" ]] && mv -f "${XRAY_BIN}.bak" "$XRAY_BIN" && systemctl restart proxy-xray 2>/dev/null || true
                warn "Xray 新版启动失败，已回滚旧版"
                return 1
            fi
            ok "Xray 已更新至 ${clean_latest}"
        else
            [[ -x "${XRAY_BIN}.bak" ]] && mv -f "${XRAY_BIN}.bak" "$XRAY_BIN" && systemctl restart proxy-xray 2>/dev/null || true
            warn "新版不兼容，已回滚"
            return 1
        fi
    else
        ok "Xray 安装成功 (${clean_latest})"
    fi
    rm -f "${XRAY_BIN}.bak" 2>/dev/null || true
}

install_or_update_singbox() {
    local latest_tag="" current_ver="none"
    latest_tag="$(get_latest_tag "SagerNet/sing-box")"
    [[ -z "$latest_tag" ]] && { warn "无法获取 sing-box 最新版本"; return 1; }
    local clean_latest="${latest_tag#v}"
    [[ -x "$SB_BIN" ]] && current_ver="$("$SB_BIN" version 2>/dev/null | head -n1 | awk '{print $3}' || echo "unknown")"
    if [[ "$current_ver" == "$clean_latest" ]]; then
        ok "sing-box 已是最新 (${current_ver})"
        return 0
    fi
    info "正在安装/更新 sing-box: ${current_ver} -> ${clean_latest}"
    local tmp_dir; tmp_dir="$(mktemp -d)"
    local dl_url="https://github.com/SagerNet/sing-box/releases/download/${latest_tag}/sing-box-${clean_latest}-linux-${ARCH_SB}.tar.gz"
    if ! curl -fsSL --max-time 120 --retry 3 -o "${tmp_dir}/sb.tar.gz" "$dl_url"; then
        rm -rf "$tmp_dir"; warn "sing-box 下载失败"; return 1
    fi
    tar -xzf "${tmp_dir}/sb.tar.gz" -C "$tmp_dir" || { rm -rf "$tmp_dir"; warn "sing-box 下载包损坏，已放弃更新，旧版未动"; return 1; }
    local new_bin; new_bin="$(find "$tmp_dir" -type f -name "sing-box" | head -n1 || true)"
    [[ -z "$new_bin" ]] && { rm -rf "$tmp_dir"; return 1; }
    # sing-box 官方不发布校验文件，退而核对包内二进制版本与目标版本一致再安装
    chmod +x "$new_bin" 2>/dev/null || true
    local pkg_ver; pkg_ver="$("$new_bin" version 2>/dev/null | head -n1 | awk '{print $3}')"
    if [[ "$pkg_ver" != "$clean_latest" ]]; then
        rm -rf "$tmp_dir"; warn "sing-box 下载包版本不符（包内 ${pkg_ver:-未知}，目标 ${clean_latest}），已放弃更新，旧版未动"; return 1
    fi
    [[ -x "$SB_BIN" ]] && cp -f "$SB_BIN" "${SB_BIN}.bak" 2>/dev/null || true
    install -m 755 "$new_bin" "$SB_BIN"
    rm -rf "$tmp_dir"
    if [[ -f /etc/systemd/system/proxy-singbox.service && -s "$SB_CONF" ]]; then
        if "$SB_BIN" check -c "$SB_CONF" >/dev/null 2>&1; then
            systemctl restart proxy-singbox
            sleep 2
            if ! systemctl is-active --quiet proxy-singbox; then
                [[ -x "${SB_BIN}.bak" ]] && mv -f "${SB_BIN}.bak" "$SB_BIN" && systemctl restart proxy-singbox 2>/dev/null || true
                warn "sing-box 新版启动失败，已回滚旧版"
                return 1
            fi
            ok "sing-box 已更新至 ${clean_latest}"
        else
            [[ -x "${SB_BIN}.bak" ]] && mv -f "${SB_BIN}.bak" "$SB_BIN" && systemctl restart proxy-singbox 2>/dev/null || true
            warn "新版不兼容，已回滚"
            return 1
        fi
    else
        ok "sing-box 安装成功 (${clean_latest})"
    fi
    rm -f "${SB_BIN}.bak" 2>/dev/null || true
}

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
        warn "Xray 配置校验失败"
        return 1
    fi
    systemctl daemon-reload
    systemctl enable proxy-xray >/dev/null 2>&1 || true
    systemctl restart proxy-xray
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
        warn "sing-box 配置校验失败"
        return 1
    fi
    systemctl daemon-reload
    systemctl enable proxy-singbox >/dev/null 2>&1 || true
    systemctl restart proxy-singbox
}

ensure_sub_meta() {
    mkdir -p "$WORK_DIR"
    if [[ ! -s "$SUB_META" ]]; then
        local token port admin_uuid
        token="$(openssl rand -hex 32)"
        port="$(shuf -i 30000-55000 -n 1)"
        admin_uuid="$(cat /proc/sys/kernel/random/uuid)"
        {
            echo "SUB_TOKEN=${token}"
            echo "SUB_PORT=${port}"
            echo "ADMIN_SUB_UUID=${admin_uuid}"
        } > "$SUB_META"
    else
        grep -q '^SUB_TOKEN=' "$SUB_META" || echo "SUB_TOKEN=$(openssl rand -hex 32)" >> "$SUB_META"
        grep -q '^SUB_PORT=' "$SUB_META" || echo "SUB_PORT=$(shuf -i 30000-55000 -n 1)" >> "$SUB_META"
        grep -q '^ADMIN_SUB_UUID=' "$SUB_META" || echo "ADMIN_SUB_UUID=$(cat /proc/sys/kernel/random/uuid)" >> "$SUB_META"
    fi
}

save_node_json() {
    local tag="$1"
    local obj="$2"
    [[ ! -s "$NODES_JSON" ]] && echo '{}' > "$NODES_JSON"
    if jq --arg k "$tag" --argjson v "$obj" '.[$k] = $v' "$NODES_JSON" > "${NODES_JSON}.tmp"; then
        mv "${NODES_JSON}.tmp" "$NODES_JSON"
        rebuild_subscription
    else
        rm -f "${NODES_JSON}.tmp"
        warn "保存节点失败: ${tag}"
    fi
}

rebuild_subscription() {
    ensure_sub_meta
    source "$SUB_META"
    mkdir -p "${SUB_DIR}/${SUB_TOKEN}/single"
    find "${SUB_DIR}/${SUB_TOKEN}/single" -maxdepth 1 -type f -delete 2>/dev/null || true
    rm -rf "${SUB_DIR}/${SUB_TOKEN}/user"
    local server_ipv6
    server_ipv6="$(ip -6 addr show scope global 2>/dev/null | awk '/inet6/ {split($2,a,"/"); print a[1]; exit}')"
    # IPv6 入口策略：老用户未设置时保持原行为（IPv6 优先），新装默认关闭。
    if [[ -z "${IPV6_STRATEGY:-}" ]]; then
        if [[ -s "$NODES_JSON" ]] && jq -e 'type == "object" and length > 0' "$NODES_JSON" >/dev/null 2>&1; then
            IPV6_STRATEGY="priority"
        else
            IPV6_STRATEGY="off"
        fi
        printf 'IPV6_STRATEGY=%s\n' "$IPV6_STRATEGY" >> "$SUB_META"
    fi
    python3 "$GEN_SUB_PY" "$NODES_JSON" "${SUB_DIR}/${SUB_TOKEN}" "$server_ipv6" "$IPV6_STRATEGY" || return 1
    # 记录生成订阅所用的脚本版本，进菜单时据此判断模板是否需要同步。
    sed -i '/^SUB_TEMPLATE_VERSION=/d' "$SUB_META"
    printf 'SUB_TEMPLATE_VERSION=%s\n' "$SCRIPT_VERSION" >> "$SUB_META"
}

print_all_sub_links() {
    ensure_sub_meta
    # 删除 Argo/订阅域名后，配置文件里已无对应行，但当前进程的旧变量不会被
    # source 自动清掉；先 unset 再读，避免删完仍显示旧的 Argo 域名（无端口）。
    unset ARGO_DOMAIN SUB_DOMAIN
    source "$SUB_META"
    local ip uri_ip sub_host base_url
    ip="$(get_public_ip)"
    sub_host="${SUB_DOMAIN:-$ip}"
    uri_ip="$(format_uri_host "$sub_host")"
    if [[ -n "${ARGO_DOMAIN:-}" ]]; then
        base_url="https://${ARGO_DOMAIN}"
    elif [[ -n "${SUB_DOMAIN:-}" ]]; then
        base_url="https://${uri_ip}:${SUB_PORT}"
    else
        base_url="http://${uri_ip}:${SUB_PORT}"
    fi

    echo -e "\n${GREEN}========================================================${NC}"
    echo -e "${GREEN}   HTTPS 订阅链接汇总（请保存，不要泄露 Token）${NC}"
    echo -e "${GREEN}========================================================${NC}"
    if [[ -n "${ARGO_DOMAIN:-}" ]]; then
        echo -e "${GREEN}提示：当前使用 Argo 固定隧道域名，受信任证书，无需放行订阅端口。${NC}\n"
    elif [[ -n "${SUB_DOMAIN:-}" ]]; then
        echo -e "${GREEN}提示：当前使用域名 HTTPS 受信任证书。${NC}\n"
    else
        echo -e "${YELLOW}提示：当前使用 IP HTTP 订阅（明文），链接不要泄露；有域名可绑定域名走 HTTPS。${NC}\n"
    fi
    echo -e "${BLUE}[聚合 - Clash Verge Rev/Mihomo]${NC}"
    echo -e "${YELLOW}${base_url}/${ADMIN_SUB_UUID}/clash.yaml${NC}\n"
    echo -e "${BLUE}[聚合 - v2rayN/v2rayNG/Shadowrocket]${NC}"
    echo -e "${YELLOW}${base_url}/${ADMIN_SUB_UUID}/v2ray.txt${NC}\n"

    if [[ -s "$NODES_JSON" ]]; then
        local tags
        tags="$(jq -r 'keys[]' "$NODES_JSON" 2>/dev/null || true)"
        if [[ -n "$tags" ]]; then
            echo -e "${BLUE}[各用户/协议独立订阅]${NC}"
            while IFS= read -r tag; do
                [[ -z "$tag" ]] && continue
                local name
                name="$(jq -r --arg k "$tag" '.[$k].name' "$NODES_JSON")"
                echo -e "  * ${GREEN}${name}${NC} (${tag}):"
                echo -e "    v2Ray: ${YELLOW}${base_url}/${ADMIN_SUB_UUID}/single/${tag}.txt${NC}"
                echo -e "    Clash: ${YELLOW}${base_url}/${ADMIN_SUB_UUID}/single/${tag}.yaml${NC}"
            done <<< "$tags"
            local user_list uname2 usub
            user_list="$(jq -r '[.[] | select(.user_label and .sub_uuid) | {label:.user_label, uuid:.sub_uuid}] | unique_by(.uuid)[] | "\(.label)\t\(.uuid)"' "$NODES_JSON" 2>/dev/null)"
            if [[ -n "$user_list" ]]; then
                echo -e "${BLUE}[各用户个人订阅]${NC}"
                while IFS=$'\t' read -r uname2 usub; do
                    [[ -z "$uname2" ]] && continue
                    echo -e "  * ${GREEN}${uname2}${NC}:"
                    echo -e "    v2Ray: ${YELLOW}${base_url}/${usub}/v2ray.txt${NC}"
                    echo -e "    Clash: ${YELLOW}${base_url}/${usub}/clash.yaml${NC}"
                done <<< "$user_list"
            fi
            echo ""
        fi
    fi
    echo -e "${YELLOW}[提醒] 请放行安全组: TCP ${SUB_PORT}（订阅）以及各协议端口${NC}\n"
}

# Argo 固定隧道（Cloudflare Tunnel）：订阅链接走自有域名 + 受信任证书。
# 前置条件：域名已托管到 Cloudflare；在 Cloudflare 后台 Zero Trust -> Networks -> Tunnels
# 创建隧道，Public Hostname 填子域名，Service 填 https://localhost:<订阅端口> 并开启 No TLS Verify，
# 复制隧道 Token 后运行本项。
add_xray_xhttp_argo() {
    if [[ "${SKIP_UPDATE:-0}" != "1" || ! -x "$XRAY_BIN" ]]; then install_or_update_xray || return 1; fi
    init_xray_conf
    echo -e "\n${BLUE}--- WS Argo 备用节点 ---${NC}"
    echo "前置条件：Cloudflare 隧道已建好，后台给隧道加一个 Public Hostname，"
    echo "Service 填 http://localhost:本地端口（下面输入的端口）。"
    if ! systemctl is-active --quiet proxy-argo 2>/dev/null; then
        warn "Argo 隧道服务（proxy-argo）未运行，XHTTP Argo 节点建好也连不通。"
        echo "请先选菜单 10 -> 1 输入隧道 Token 启动服务，再回来添加本节点。"
        local cont=""
        read -rp "仍要继续添加？输入 y 继续，回车取消: " cont
        [[ "$cont" == "y" || "$cont" == "Y" ]] || return 1
    fi
    local domain="" port=""
    read -rp "请输入该 Public Hostname 域名（如 xhttp.example.com）: " domain
    domain="$(printf '%s' "$domain" | tr -d '[:space:]' | sed 's#^https\?://##; s#/$##')"
    [[ -n "$domain" && "$domain" == *.* ]] || { warn "域名无效，已取消"; return 1; }
    # Argo 本地端口必须与 Cloudflare 后台 Public Hostname 的 Service 端口一致，
    # 这里回车默认 2095（不要用 pick_port，它的回车是随机端口）。
    read -rp "本地监听端口 [回车默认 2095，或输入指定端口]: " port
    port="$(printf '%s' "$port" | tr -d '[:space:]')"
    [[ -z "$port" ]] && port=2095
    valid_port "$port" || { warn "端口无效"; return 1; }

    local path uuid node_json meta_json uri
    path="/ws$(openssl rand -hex 3)"
    uuid="$("$XRAY_BIN" uuid)"
    node_json="$(jq -n --argjson p "$port" --arg u "$uuid" --arg path "$path" '{
      tag: "vless-ws-argo", listen: "127.0.0.1", port: $p, protocol: "vless",
      settings: { clients: [{ id: $u }], decryption: "none" },
      streamSettings: { network: "ws", security: "none", wsSettings: { path: $path } },
      sniffing: { enabled: true, destOverride: ["http", "tls", "quic"] }
    }')"
    jq --argjson n "$node_json" '.inbounds = ([.inbounds[] | select(.tag != "vless-xhttp-argo" and .tag != "vless-ws-argo")] + [$n])' "$XRAY_CONF" > "${XRAY_CONF}.tmp" && mv "${XRAY_CONF}.tmp" "$XRAY_CONF"
    reload_xray_service || return 1

    uri="vless://${uuid}@${domain}:443?encryption=none&security=tls&sni=${domain}&fp=chrome&type=ws&host=${domain}&path=${path}#Xray-WS-Argo"
    meta_json="$(jq -n --arg tag "vless-ws-argo" --arg name "Xray-WS-Argo" --arg type "vless-ws-argo" \
      --arg server "$domain" --argjson port 443 --arg uuid "$uuid" --arg sni "$domain" \
      --arg path "$path" --arg uri "$uri" \
      '{tag:$tag, name:$name, type:$type, server:$server, port:$port, uuid:$uuid, sni:$sni, path:$path, uri:$uri}')"
    # 旧 XHTTP Argo 节点元数据必须一并删掉，否则订阅里新旧两个 Argo 并存，
    # 客户端还会选到已失效的旧 XHTTP 节点。
    [[ -s "$NODES_JSON" ]] && jq 'del(.["vless-xhttp-argo"])' "$NODES_JSON" > "${NODES_JSON}.tmp" && mv "${NODES_JSON}.tmp" "$NODES_JSON"
    save_node_json "vless-ws-argo" "$meta_json"
    rebuild_subscription
    ok "Xray-WS-Argo 备用节点已创建（本地端口 ${port}，域名 ${domain}）"
    echo "请确认 Cloudflare 后台该 Public Hostname 的 Service 为 http://localhost:${port}"
}

delete_argo() {
    echo "1. 删除 WS Argo 备用节点"
    echo "2. 删除 Argo 固定隧道（停服务、删 Token、订阅恢复直连链接）"
    echo "0. 返回"
    read -rp "请选择 [0-2]: " dc
    case "$dc" in
        1)
            if [[ -s "$XRAY_CONF" ]]; then
                jq '.inbounds = [.inbounds[] | select(.tag != "vless-xhttp-argo" and .tag != "vless-ws-argo")]' "$XRAY_CONF" > "${XRAY_CONF}.tmp" && mv "${XRAY_CONF}.tmp" "$XRAY_CONF"
                reload_xray_service || true
            fi
            [[ -s "$NODES_JSON" ]] && jq 'del(.["vless-xhttp-argo"], .["vless-ws-argo"])' "$NODES_JSON" > "${NODES_JSON}.tmp" && mv "${NODES_JSON}.tmp" "$NODES_JSON"
            rebuild_subscription
            ok "WS Argo 备用节点已删除"
            ;;
        2)
            local confirm=""
            read -rp "确认删除 Argo 固定隧道？输入 y 确认: " confirm
            [[ "$confirm" == "y" || "$confirm" == "Y" ]] || { info "已取消"; return 0; }
            systemctl disable --now proxy-argo >/dev/null 2>&1 || true
            rm -f /etc/systemd/system/proxy-argo.service "${WORK_DIR}/argo.token"
            systemctl daemon-reload
            ensure_sub_meta
            sed -i '/^ARGO_DOMAIN=/d' "$SUB_META"
            unset ARGO_DOMAIN
            ok "Argo 固定隧道已删除，订阅恢复直连链接"
            print_all_sub_links
            ;;
        0|"") return 0 ;;
        *) warn "编号无效" ;;
    esac
}

write_argo_service() {
    # Token 用 --token-file 从 600 文件读取，不进进程参数，
    # 避免 systemctl status / ps 把完整 Token 显示出来。
    cat > /etc/systemd/system/proxy-argo.service <<EOF
[Unit]
Description=Cloudflare Tunnel (Proxy Manager Argo)
After=network-online.target proxy-sub.service
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/bin/cloudflared tunnel --no-autoupdate run --token-file ${WORK_DIR}/argo.token
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
}

# 只启动 cloudflared 隧道服务（输入 Token），不改订阅链接。
# 订阅是否走隧道域名是另一件事，见 setup_argo_subscription_domain（菜单 10 -> 4）。
setup_argo_tunnel() {
    ensure_sub_meta
    echo -e "\n${BLUE}--- Argo 隧道服务 (Cloudflare Tunnel) ---${NC}"
    echo "前置条件：域名已托管到 Cloudflare，后台 Zero Trust 已创建隧道。"
    echo "本项只启动隧道服务，不改变现有订阅链接（订阅仍用原域名+端口）。"
    local argo_token=""
    echo "Token 在 Cloudflare 后台隧道页面，形如 eyJ 开头的一长串；"
    echo "也可以把后台给的整条命令粘贴进来（如 cloudflared.exe service install eyJ...），脚本会自动提取 Token。"
    read -rp "请输入 Cloudflare 隧道 Token: " argo_token
    # 接受整条 install 命令：提取其中 eyJ 开头的 Token；只粘 Token 时原样使用。
    if [[ "$argo_token" =~ (eyJ[A-Za-z0-9._-]+) ]]; then
        argo_token="${BASH_REMATCH[1]}"
    else
        argo_token="$(printf '%s' "$argo_token" | tr -d '[:space:]"'"'"'')"
    fi
    if [[ -z "$argo_token" ]]; then
        warn "Token 为空，已取消。"
        return 1
    fi

    if ! command -v cloudflared >/dev/null 2>&1; then
        info "正在安装 cloudflared..."
        local arch cf_url
        case "$(uname -m)" in
            x86_64|amd64) arch="amd64" ;;
            aarch64|arm64) arch="arm64" ;;
            *) warn "不支持的架构: $(uname -m)"; return 1 ;;
        esac
        cf_url="https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${arch}"
        if ! curl -fsSL --retry 3 -o /usr/local/bin/cloudflared "$cf_url"; then
            warn "cloudflared 下载失败，请检查网络。"
            return 1
        fi
        chmod +x /usr/local/bin/cloudflared
    fi

    printf '%s' "$argo_token" > "${WORK_DIR}/argo.token"
    chmod 600 "${WORK_DIR}/argo.token"
    write_argo_service
    systemctl daemon-reload
    systemctl enable --now proxy-argo >/dev/null 2>&1 || systemctl restart proxy-argo
    sleep 3
    if ! systemctl is-active --quiet proxy-argo; then
        warn "Argo 隧道服务启动失败，请检查 Token。日志: journalctl -u proxy-argo -n 30"
        return 1
    fi

    ok "Argo 隧道服务已启动（proxy-argo），订阅链接未改变。"
    echo "下一步：在 Cloudflare 后台给隧道加 Public Hostname（Service 填 http://localhost:2095），"
    echo "再选菜单 10 -> 2 添加 WS Argo 备用节点。"
}

# 可选：让订阅链接也走隧道域名（与 XHTTP Argo 节点互相独立）。
# 前置：隧道服务已启动（菜单 10 -> 1），且后台该 Public Hostname 的
# Service 填 https://localhost:<订阅端口> 并开启 No TLS Verify。
setup_argo_subscription_domain() {
    ensure_sub_meta
    source "$SUB_META"
    echo -e "\n${BLUE}--- 订阅走 Argo 隧道域名 ---${NC}"
    if ! systemctl is-active --quiet proxy-argo 2>/dev/null; then
        warn "Argo 隧道服务未运行，请先选菜单 10 -> 1 输入 Token 启动服务。"
        return 1
    fi
    echo "前置条件：后台该 Public Hostname 的 Service 填 https://localhost:${SUB_PORT} 并开启 No TLS Verify。"
    local argo_domain=""
    read -rp "请输入订阅隧道域名（如 sub.example.com）: " argo_domain
    argo_domain="$(printf '%s' "$argo_domain" | tr -d '[:space:]' | sed 's#^https\?://##; s#/$##')"
    if [[ -z "$argo_domain" || "$argo_domain" != *.* ]]; then
        warn "域名无效，已取消。"
        return 1
    fi
    sed -i '/^ARGO_DOMAIN=/d' "$SUB_META"
    printf 'ARGO_DOMAIN=%s\n' "$argo_domain" >> "$SUB_META"
    ok "订阅链接已切换为 Argo 隧道域名版："
    print_all_sub_links
}

# 只查看现有订阅：不重新询问端口、管理员 UUID、域名或邮箱，也不修改订阅配置。
view_subscription_links() {
    if [[ ! -s "$SUB_META" ]]; then
        warn "尚未配置订阅服务。请先用菜单 1 一键部署生成订阅。"
        return 1
    fi
    # 节点为空也照常显示已保存的订阅链接，只提醒内容可能为空。
    if [[ ! -s "$NODES_JSON" ]] || ! jq -e 'type == "object" and length > 0' "$NODES_JSON" >/dev/null 2>&1; then
        warn "当前节点列表为空，订阅内容可能为空；以下为已保存的订阅地址。"
    fi

    # 订阅元数据仅来自本机配置文件，不向用户重复询问。
    # shellcheck disable=SC1090
    source "$SUB_META"
    if [[ -z "${SUB_PORT:-}" || -z "${ADMIN_SUB_UUID:-}" || -z "${SUB_TOKEN:-}" ]]; then
        warn "订阅配置不完整，请重新用菜单 1 一键部署生成订阅。"
        return 1
    fi

    echo -e "\n${BLUE}--- 当前订阅配置 ---${NC}"
    if systemctl is-active --quiet proxy-sub; then
        ok "订阅服务运行中"
    else
        warn "订阅服务当前未运行；以下为已保存的订阅地址，请检查服务状态。"
    fi
    print_all_sub_links
}

setup_sub_service() {
    ensure_sub_meta
    source "$SUB_META"
    local chosen_port="" chosen_admin_uuid=""
    read -rp "请输入订阅端口（直接回车使用默认值 ${SUB_PORT}）: " chosen_port
    chosen_port="${chosen_port:-$SUB_PORT}"
    if ! valid_port "$chosen_port" || (( chosen_port < 1024 )); then
        warn "端口无效，请输入 1024-65535 之间的端口"; return 1
    fi
    if [[ "$chosen_port" != "$SUB_PORT" ]] && ! check_port_available "$chosen_port"; then
        warn "端口 ${chosen_port} 已被占用，请更换端口"; return 1
    fi
    SUB_PORT="$chosen_port"
    read -rp "请输入管理员订阅 UUID（直接回车使用默认值 ${ADMIN_SUB_UUID}）: " chosen_admin_uuid
    chosen_admin_uuid="$(printf '%s' "${chosen_admin_uuid:-$ADMIN_SUB_UUID}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
    if [[ ! "$chosen_admin_uuid" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]; then
        warn "管理员订阅 UUID 格式不正确"; return 1
    fi
    if [[ -s "$NODES_JSON" ]] && jq -e --arg u "$chosen_admin_uuid" '[.[] | .sub_uuid // empty] | index($u) != null' "$NODES_JSON" >/dev/null 2>&1; then
        warn "管理员订阅 UUID 与个人订阅 UUID 重复，请更换"; return 1
    fi
    ADMIN_SUB_UUID="$chosen_admin_uuid"
    { grep -vE '^(SUB_PORT|ADMIN_SUB_UUID)=' "$SUB_META" 2>/dev/null || true; echo "SUB_PORT=${SUB_PORT}"; echo "ADMIN_SUB_UUID=${ADMIN_SUB_UUID}"; } > "${SUB_META}.tmp" && mv "${SUB_META}.tmp" "$SUB_META"
    local cert_file="${CERT_DIR}/self.crt" key_file="${CERT_DIR}/self.key"
    local sub_domain="${SUB_DOMAIN:-}" email="" py_bin
    local domain_input=""
    read -rp "订阅域名 [有域名填写域名，没有域名直接回车用 IP 订阅]: " domain_input
    sub_domain="${domain_input:-${SUB_DOMAIN:-}}"
    sub_domain="$(printf '%s' "$sub_domain" | tr -d '[:space:]')"
    if [[ -n "$sub_domain" ]]; then
        if [[ ! "$sub_domain" =~ ^([A-Za-z0-9-]+\.)+[A-Za-z]{2,}$ ]]; then
            warn "域名格式不正确，改用 IP 订阅"
            sub_domain=""
        else
            read -rp "证书联系邮箱（用于 Let's Encrypt）: " email
            if [[ ! "$email" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]]; then
                warn "邮箱格式不正确，改用 IP 订阅"
                sub_domain=""
            else
                if ! command -v certbot >/dev/null 2>&1; then
                    apt-get update -y >>"$LOG_FILE" 2>&1 || true
                    apt-get install -y certbot >>"$LOG_FILE" 2>&1 || true
                fi
                open_firewall_port 80 tcp
                if command -v certbot >/dev/null 2>&1 && certbot certonly --standalone --preferred-challenges http --non-interactive --agree-tos -m "$email" -d "$sub_domain" >>"$LOG_FILE" 2>&1; then
                    cert_file="/etc/letsencrypt/live/${sub_domain}/fullchain.pem"
                    key_file="/etc/letsencrypt/live/${sub_domain}/privkey.pem"
                    sed -i '/^SUB_DOMAIN=/d' "$SUB_META"
                    printf 'SUB_DOMAIN=%s\n' "$sub_domain" >> "$SUB_META"
                    systemctl enable --now certbot.timer >/dev/null 2>&1 || true
                    mkdir -p /etc/letsencrypt/renewal-hooks/deploy
                    printf '#!/bin/sh\nsystemctl restart proxy-sub\n' > /etc/letsencrypt/renewal-hooks/deploy/restart-proxy-sub
                    chmod 755 /etc/letsencrypt/renewal-hooks/deploy/restart-proxy-sub
                    ok "已取得受信任的 HTTPS 证书：${sub_domain}"
                else
                    warn "Let's Encrypt 证书申请失败，请检查 DNS、80 端口和安全组；本次回退到 IP 订阅"
                    sub_domain=""
                fi
            fi
        fi
    fi
    if [[ -z "$sub_domain" ]]; then
        sed -i '/^SUB_DOMAIN=/d' "$SUB_META"
        cert_file="none"
        key_file="none"
    fi
    rebuild_subscription
    source "$SUB_META"
    py_bin="$(command -v python3)"
    cat > /etc/systemd/system/proxy-sub.service <<EOF
[Unit]
Description=Proxy Subscription HTTPS Server
After=network.target
[Service]
Type=simple
ExecStart=${py_bin} ${SUB_SERVER_PY} ${SUB_DIR} ${SUB_META} ${NODES_JSON} ${cert_file} ${key_file}
Restart=always
RestartSec=3s
[Install]
WantedBy=multi-user.target
EOF
    open_firewall_port "$SUB_PORT" "tcp"
    if [[ -n "$sub_domain" ]]; then open_firewall_port 80 tcp; fi
    systemctl daemon-reload
    systemctl enable proxy-sub >/dev/null 2>&1 || true
    systemctl restart proxy-sub
    print_all_sub_links
}

# ====================== 协议添加函数 ======================

random_sni() {
    local pool=("www.microsoft.com" "www.apple.com" "www.amazon.com" "www.cloudflare.com" "www.bing.com" "www.samsung.com" "www.intel.com" "www.nvidia.com")
    echo "${pool[$((RANDOM % ${#pool[@]}))]}"
}

add_xray_reality_vision() {
    if [[ "${SKIP_UPDATE:-0}" != "1" || ! -x "$XRAY_BIN" ]]; then install_or_update_xray || return 1; fi
    init_xray_conf
    local port sni uuid keys priv pub sid ip uri_ip uri listen_ip node_json meta_json
    if [[ "${1:-}" == "auto" ]]; then
        port="${2:-443}"; sni="$(random_sni)"
    else
        pick_port 443; port="$PICKED_PORT"
        read -rp "SNI 伪装域名 [回车随机]: " sni; [[ -z "$sni" ]] && sni="$(random_sni)"
    fi
    valid_port "$port" || { warn "端口无效"; return 1; }
    check_port_available "$port" || { warn "端口 ${port} 已被占用"; return 1; }

    uuid="$("$XRAY_BIN" uuid)"
    keys="$("$XRAY_BIN" x25519)"
    priv="$(printf '%s\n' "$keys" | awk '/[Pp]rivate/ {print $NF; exit}' | tr -d '[:space:]')"
    pub="$(printf '%s\n' "$keys" | awk '/([Pp]ublic|[Pp]assword)/ {print $NF; exit}' | tr -d '[:space:]')"
    [[ -z "$uuid" || -z "$priv" || -z "$pub" ]] && { warn "密钥生成失败"; return 1; }
    sid="$(openssl rand -hex 8)"
    ip="$(get_public_ip)"; uri_ip="$(format_uri_host "$ip")"
    listen_ip="$(get_listen_addr)"

    node_json="$(jq -n --arg l "$listen_ip" --argjson p "$port" --arg u "$uuid" --arg s "$sni" --arg pr "$priv" --arg sid "$sid" '{
      tag: "vless-reality-vision", listen: $l, port: $p, protocol: "vless",
      settings: { clients: [{ id: $u, flow: "xtls-rprx-vision" }], decryption: "none" },
      streamSettings: {
        network: "tcp", security: "reality",
        realitySettings: { show: false, dest: ($s + ":443"), xver: 0, serverNames: [$s], privateKey: $pr, shortIds: [$sid], minClientVer: "1.8.0" }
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

add_xray_reality_grpc() {
    if [[ "${SKIP_UPDATE:-0}" != "1" || ! -x "$XRAY_BIN" ]]; then install_or_update_xray || return 1; fi
    init_xray_conf
    local port sni sname uuid keys priv pub sid ip uri_ip uri listen_ip node_json meta_json
    if [[ "${1:-}" == "auto" ]]; then
        port="${2:-8443}"; sni="$(random_sni)"
    else
        pick_port 8443; port="$PICKED_PORT"
        read -rp "SNI 伪装域名 [回车随机]: " sni; [[ -z "$sni" ]] && sni="$(random_sni)"
    fi
    valid_port "$port" || { warn "端口无效"; return 1; }
    check_port_available "$port" || { warn "端口 ${port} 已被占用"; return 1; }

    sname="grpc$(openssl rand -hex 3)"
    uuid="$("$XRAY_BIN" uuid)"
    keys="$("$XRAY_BIN" x25519)"
    priv="$(printf '%s\n' "$keys" | awk '/[Pp]rivate/ {print $NF; exit}' | tr -d '[:space:]')"
    pub="$(printf '%s\n' "$keys" | awk '/([Pp]ublic|[Pp]assword)/ {print $NF; exit}' | tr -d '[:space:]')"
    [[ -z "$uuid" || -z "$priv" || -z "$pub" ]] && { warn "密钥生成失败"; return 1; }
    sid="$(openssl rand -hex 8)"
    ip="$(get_public_ip)"; uri_ip="$(format_uri_host "$ip")"
    listen_ip="$(get_listen_addr)"

    node_json="$(jq -n --arg l "$listen_ip" --argjson p "$port" --arg u "$uuid" --arg s "$sni" --arg pr "$priv" --arg sid "$sid" --arg sn "$sname" '{
      tag: "vless-reality-grpc", listen: $l, port: $p, protocol: "vless",
      settings: { clients: [{ id: $u }], decryption: "none" },
      streamSettings: {
        network: "grpc", security: "reality",
        grpcSettings: { serviceName: $sn },
        realitySettings: { show: false, dest: ($s + ":443"), xver: 0, serverNames: [$s], privateKey: $pr, shortIds: [$sid], minClientVer: "1.8.0" }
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

add_xray_reality_xhttp() {
    if [[ "${SKIP_UPDATE:-0}" != "1" || ! -x "$XRAY_BIN" ]]; then install_or_update_xray || return 1; fi
    init_xray_conf
    local port sni path uuid keys priv pub sid ip uri_ip uri listen_ip node_json meta_json
    if [[ "${1:-}" == "auto" ]]; then
        port="${2:-20843}"; sni="$(random_sni)"
    else
        pick_port 20843; port="$PICKED_PORT"
        read -rp "SNI 伪装域名 [回车随机]: " sni; [[ -z "$sni" ]] && sni="$(random_sni)"
    fi
    valid_port "$port" || { warn "端口无效"; return 1; }
    check_port_available "$port" || { warn "端口 ${port} 已被占用"; return 1; }

    path="/ws$(openssl rand -hex 3)"
    uuid="$("$XRAY_BIN" uuid)"
    keys="$("$XRAY_BIN" x25519)"
    priv="$(printf '%s\n' "$keys" | awk '/[Pp]rivate/ {print $NF; exit}' | tr -d '[:space:]')"
    pub="$(printf '%s\n' "$keys" | awk '/([Pp]ublic|[Pp]assword)/ {print $NF; exit}' | tr -d '[:space:]')"
    [[ -z "$uuid" || -z "$priv" || -z "$pub" ]] && { warn "密钥生成失败"; return 1; }
    sid="$(openssl rand -hex 8)"
    ip="$(get_public_ip)"; uri_ip="$(format_uri_host "$ip")"
    listen_ip="$(get_listen_addr)"

    node_json="$(jq -n --arg l "$listen_ip" --argjson p "$port" --arg u "$uuid" --arg s "$sni" --arg pr "$priv" --arg sid "$sid" --arg path "$path" '{
      tag: "vless-reality-xhttp", listen: $l, port: $p, protocol: "vless",
      settings: { clients: [{ id: $u }], decryption: "none" },
      streamSettings: {
        network: "xhttp", security: "reality",
        xhttpSettings: { path: $path, mode: "auto" },
        realitySettings: { show: false, dest: ($s + ":443"), xver: 0, serverNames: [$s], privateKey: $pr, shortIds: [$sid], minClientVer: "1.8.0" }
      },
      sniffing: { enabled: true, destOverride: ["http", "tls", "quic"] }
    }')"
    jq --argjson n "$node_json" '.inbounds = ([.inbounds[] | select(.tag != "vless-reality-xhttp")] + [$n])' "$XRAY_CONF" > "${XRAY_CONF}.tmp" && mv "${XRAY_CONF}.tmp" "$XRAY_CONF"
    open_firewall_port "$port" "tcp"
    reload_xray_service || return 1

    uri="vless://${uuid}@${uri_ip}:${port}?encryption=none&security=reality&sni=${sni}&fp=chrome&pbk=${pub}&sid=${sid}&type=xhttp&path=${path}&mode=auto#Xray-XHTTP-REALITY"
    meta_json="$(jq -n --arg tag "vless-reality-xhttp" --arg name "Xray-XHTTP-REALITY" --arg type "vless-xhttp" \
      --arg server "$ip" --argjson port "$port" --arg uuid "$uuid" --arg sni "$sni" \
      --arg pbk "$pub" --arg sid "$sid" --arg path "$path" --arg uri "$uri" \
      '{tag:$tag, name:$name, type:$type, server:$server, port:$port, uuid:$uuid, sni:$sni, pbk:$pbk, sid:$sid, path:$path, uri:$uri}')"
    save_node_json "vless-reality-xhttp" "$meta_json"
    ok "Xray-XHTTP-REALITY 创建成功 (TCP ${port})"
}

add_sb_anytls() {
    if [[ "${SKIP_UPDATE:-0}" != "1" || ! -x "$SB_BIN" ]]; then install_or_update_singbox || return 1; fi
    init_sb_conf
    ensure_self_signed_cert
    local port password ip uri_ip uri listen_ip node_json meta_json
    if [[ "${1:-}" == "auto" ]]; then port="${2:-21483}"
    else pick_port 21483; port="$PICKED_PORT"; fi
    valid_port "$port" || { warn "端口无效"; return 1; }
    check_port_available "$port" || { warn "端口 ${port} 已被占用"; return 1; }

    password="$(openssl rand -hex 16)"
    listen_ip="$(get_listen_addr)"

    node_json="$(jq -n --arg l "$listen_ip" --argjson p "$port" --arg pwd "$password" --arg crt "${CERT_DIR}/self.crt" --arg key "${CERT_DIR}/self.key" '{
      type: "anytls", tag: "anytls-in", listen: $l, listen_port: $p,
      users: [{ password: $pwd }],
      tls: { enabled: true, certificate_path: $crt, key_path: $key }
    }')"
    jq --argjson n "$node_json" '.inbounds = ([.inbounds[] | select(.tag != "anytls-in")] + [$n])' "$SB_CONF" > "${SB_CONF}.tmp" && mv "${SB_CONF}.tmp" "$SB_CONF"
    open_firewall_port "$port" "tcp"
    reload_sb_service || return 1

    ip="$(get_public_ip)"; uri_ip="$(format_uri_host "$ip")"
    uri="anytls://${password}@${uri_ip}:${port}?insecure=1&sni=bing.com#sing-box-AnyTLS"
    meta_json="$(jq -n --arg tag "anytls-in" --arg name "sing-box-AnyTLS" --arg type "anytls" \
      --arg server "$ip" --argjson port "$port" --arg pwd "$password" \
      --arg sni "bing.com" --arg uri "$uri" \
      '{tag:$tag, name:$name, type:$type, server:$server, port:$port, password:$pwd, sni:$sni, uri:$uri}')"
    save_node_json "anytls-in" "$meta_json"
    ok "sing-box-AnyTLS 创建成功 (TCP ${port})"
}

add_sb_hy2() {
    if [[ "${SKIP_UPDATE:-0}" != "1" || ! -x "$SB_BIN" ]]; then install_or_update_singbox || return 1; fi
    init_sb_conf
    ensure_self_signed_cert
    local port hop_range="" hop_exclude="" password ip uri_ip uri listen_ip mport_param="" ports_clash="" hop_fmt="" node_json meta_json
    if [[ "${1:-}" == "auto" ]]; then
        port="${2:-20443}"; hop_range="${3:-}"; hop_exclude="${4:-}"
    else
        pick_port 20443; port="$PICKED_PORT"
        read -rp "端口跳跃范围 (如 25000:45000，直接回车跳过): " hop_range
    fi
    valid_port "$port" || { warn "端口无效"; return 1; }
    check_port_available "$port" || { warn "端口 ${port} 已被占用"; return 1; }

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

    # 无论本次是否开启跳跃，都先清理历次部署残留的跳跃转发规则：
    # 回车不开跳跃时若不清，旧规则仍会劫走落在旧段内的 Hy2/TUIC 随机端口。
    local ipt old_rule
    for ipt in iptables ip6tables; do
        while read -r old_rule; do
            [[ -n "$old_rule" ]] && $ipt -t nat -D PREROUTING $old_rule 2>/dev/null || true
        done < <($ipt -t nat -S PREROUTING 2>/dev/null | sed -n 's/^-A PREROUTING //p' | grep -- '--dport' | grep -i 'REDIRECT' || true)
    done

    if [[ -n "$hop_range" && "$hop_range" =~ ^[0-9]+[:-][0-9]+$ ]]; then
        hop_fmt="${hop_range//-/:}"
        ports_clash="${hop_range//:/-}"
        open_firewall_port "$hop_fmt" "udp"
        # 跳跃段会劫走段内其他 UDP 节点（如 TUIC 随机端口落在段内），加规则时把这些端口挖掉
        local hop_lo hop_hi seg_lo excl seg
        hop_lo="${hop_fmt%%:*}"; hop_hi="${hop_fmt##*:}"; seg_lo="$hop_lo"
        local -a hop_segments=()
        while read -r excl; do
            [[ "$excl" =~ ^[0-9]+$ ]] || continue
            (( excl < seg_lo || excl > hop_hi )) && continue
            if (( excl > seg_lo )); then
                if (( excl - 1 > seg_lo )); then hop_segments+=("${seg_lo}:$((excl - 1))"); else hop_segments+=("$seg_lo"); fi
            fi
            seg_lo=$((excl + 1))
        done < <({ printf '%s\n' "$hop_exclude"; [[ -s "$NODES_JSON" ]] && jq -r '.[] | select(.type == "tuic") | .port' "$NODES_JSON" 2>/dev/null; } | sort -n -u)
        if (( seg_lo <= hop_hi )); then
            if (( hop_hi > seg_lo )); then hop_segments+=("${seg_lo}:${hop_hi}"); else hop_segments+=("$seg_lo"); fi
        fi
        for seg in "${hop_segments[@]}"; do
            iptables -t nat -A PREROUTING -p udp --dport "$seg" -j REDIRECT --to-ports "$port"
            ip6tables -t nat -A PREROUTING -p udp --dport "$seg" -j REDIRECT --to-ports "$port" 2>/dev/null || true
        done
        netfilter-persistent save >/dev/null 2>&1 || true
        mport_param="&mport=${ports_clash}"
        ok "端口跳跃已开启: UDP ${hop_fmt} -> ${port}"
    else
        # 本次不开跳跃：把上面清掉旧规则的结果持久化，避免重启后旧规则回来。
        netfilter-persistent save >/dev/null 2>&1 || true
    fi

    reload_sb_service || return 1
    ip="$(get_public_ip)"; uri_ip="$(format_uri_host "$ip")"
    uri="hysteria2://${password}@${uri_ip}:${port}?insecure=1&sni=bing.com${mport_param}#sing-box-Hy2"
    meta_json="$(jq -n --arg tag "hy2-in" --arg name "sing-box-Hy2" --arg type "hysteria2" \
      --arg server "$ip" --argjson port "$port" --arg ports "$ports_clash" \
      --arg pwd "$password" --arg sni "bing.com" --arg uri "$uri" \
      '{tag:$tag, name:$name, type:$type, server:$server, port:$port, ports:$ports, password:$pwd, sni:$sni, uri:$uri}')"
    save_node_json "hy2-in" "$meta_json"
    ok "sing-box-Hy2 创建成功 (UDP ${port})"
}

add_sb_tuic() {
    if [[ "${SKIP_UPDATE:-0}" != "1" || ! -x "$SB_BIN" ]]; then install_or_update_singbox || return 1; fi
    init_sb_conf
    ensure_self_signed_cert
    local port uuid password ip uri_ip uri listen_ip node_json meta_json
    if [[ "${1:-}" == "auto" ]]; then port="${2:-20883}"
    else pick_port 20883; port="$PICKED_PORT"; fi
    valid_port "$port" || { warn "端口无效"; return 1; }
    check_port_available "$port" || { warn "端口 ${port} 已被占用"; return 1; }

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

    ip="$(get_public_ip)"; uri_ip="$(format_uri_host "$ip")"
    uri="tuic://${uuid}:${password}@${uri_ip}:${port}?congestion_control=bbr&alpn=h3&sni=bing.com&allow_insecure=1#sing-box-TUICv5"
    meta_json="$(jq -n --arg tag "tuic-in" --arg name "sing-box-TUICv5" --arg type "tuic" \
      --arg server "$ip" --argjson port "$port" --arg uuid "$uuid" \
      --arg pwd "$password" --arg sni "bing.com" --arg uri "$uri" \
      '{tag:$tag, name:$name, type:$type, server:$server, port:$port, uuid:$uuid, password:$pwd, sni:$sni, uri:$uri}')"
    save_node_json "tuic-in" "$meta_json"
    ok "sing-box-TUICv5 创建成功 (UDP ${port})"
}

# ====================== 多用户支持 ======================

add_user_to_protocol() {
    local base_tag="$1" display_name="$2" sub_uuid="$3"
    jq -e --arg k "$base_tag" 'has($k)' "$NODES_JSON" >/dev/null 2>&1 || { warn "尚未部署 ${base_tag}，跳过"; return 1; }
    local user_suffix new_tag base_info server port sni pbk sid service_name path
    user_suffix="$(openssl rand -hex 3)"
    new_tag="${base_tag}-u${user_suffix}"
    base_info="$(jq -c --arg k "$base_tag" '.[$k]' "$NODES_JSON")"
    server="$(echo "$base_info" | jq -r '.server')"
    port="$(echo "$base_info" | jq -r '.port')"
    sni="$(echo "$base_info" | jq -r '.sni // "bing.com"')"
    pbk="$(echo "$base_info" | jq -r '.pbk // empty')"
    sid="$(echo "$base_info" | jq -r '.sid // empty')"
    service_name="$(echo "$base_info" | jq -r '.service_name // empty')"
    path="$(echo "$base_info" | jq -r '.path // empty')"

    local new_uuid new_password uri meta_json name ports_clash mport
    name="${display_name}-$(echo "$base_info" | jq -r '.name')"
    case "$base_tag" in
        vless-reality-vision)
            new_uuid="$("$XRAY_BIN" uuid)"
            jq --arg t "$base_tag" --arg u "$new_uuid" '(.inbounds[] | select(.tag == $t) | .settings.clients) += [{id: $u, flow: "xtls-rprx-vision"}]' "$XRAY_CONF" > "${XRAY_CONF}.tmp" && mv "${XRAY_CONF}.tmp" "$XRAY_CONF"
            uri="vless://${new_uuid}@$(format_uri_host "$server"):${port}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${sni}&fp=chrome&pbk=${pbk}&sid=${sid}&type=tcp#${name}"
            meta_json="$(jq -n --arg tag "$new_tag" --arg name "$name" --arg type "vless-vision" --arg server "$server" --argjson port "$port" --arg uuid "$new_uuid" --arg sni "$sni" --arg pbk "$pbk" --arg sid "$sid" --arg uri "$uri" '{tag:$tag,name:$name,type:$type,server:$server,port:$port,uuid:$uuid,sni:$sni,pbk:$pbk,sid:$sid,uri:$uri}')" ;;
        vless-reality-grpc)
            new_uuid="$("$XRAY_BIN" uuid)"
            jq --arg t "$base_tag" --arg u "$new_uuid" '(.inbounds[] | select(.tag == $t) | .settings.clients) += [{id: $u}]' "$XRAY_CONF" > "${XRAY_CONF}.tmp" && mv "${XRAY_CONF}.tmp" "$XRAY_CONF"
            uri="vless://${new_uuid}@$(format_uri_host "$server"):${port}?encryption=none&security=reality&sni=${sni}&fp=chrome&pbk=${pbk}&sid=${sid}&type=grpc&serviceName=${service_name}#${name}"
            meta_json="$(jq -n --arg tag "$new_tag" --arg name "$name" --arg type "vless-grpc" --arg server "$server" --argjson port "$port" --arg uuid "$new_uuid" --arg sni "$sni" --arg pbk "$pbk" --arg sid "$sid" --arg sn "$service_name" --arg uri "$uri" '{tag:$tag,name:$name,type:$type,server:$server,port:$port,uuid:$uuid,sni:$sni,pbk:$pbk,sid:$sid,service_name:$sn,uri:$uri}')" ;;
        vless-reality-xhttp)
            new_uuid="$("$XRAY_BIN" uuid)"
            jq --arg t "$base_tag" --arg u "$new_uuid" '(.inbounds[] | select(.tag == $t) | .settings.clients) += [{id: $u}]' "$XRAY_CONF" > "${XRAY_CONF}.tmp" && mv "${XRAY_CONF}.tmp" "$XRAY_CONF"
            uri="vless://${new_uuid}@$(format_uri_host "$server"):${port}?encryption=none&security=reality&sni=${sni}&fp=chrome&pbk=${pbk}&sid=${sid}&type=xhttp&path=${path}&mode=auto#${name}"
            meta_json="$(jq -n --arg tag "$new_tag" --arg name "$name" --arg type "vless-xhttp" --arg server "$server" --argjson port "$port" --arg uuid "$new_uuid" --arg sni "$sni" --arg pbk "$pbk" --arg sid "$sid" --arg path "$path" --arg uri "$uri" '{tag:$tag,name:$name,type:$type,server:$server,port:$port,uuid:$uuid,sni:$sni,pbk:$pbk,sid:$sid,path:$path,uri:$uri}')" ;;
        hy2-in)
            new_password="$(openssl rand -hex 16)"
            jq --arg t "$base_tag" --arg p "$new_password" '(.inbounds[] | select(.tag == $t) | .users) += [{password:$p}]' "$SB_CONF" > "${SB_CONF}.tmp" && mv "${SB_CONF}.tmp" "$SB_CONF"
            ports_clash="$(echo "$base_info" | jq -r '.ports // empty')"; mport=""; [[ -n "$ports_clash" ]] && mport="&mport=${ports_clash}"
            uri="hysteria2://${new_password}@$(format_uri_host "$server"):${port}?insecure=1&sni=${sni}${mport}#${name}"
            meta_json="$(jq -n --arg tag "$new_tag" --arg name "$name" --arg type "hysteria2" --arg server "$server" --argjson port "$port" --arg ports "$ports_clash" --arg pwd "$new_password" --arg sni "$sni" --arg uri "$uri" '{tag:$tag,name:$name,type:$type,server:$server,port:$port,ports:$ports,password:$pwd,sni:$sni,uri:$uri}')" ;;
        tuic-in)
            new_uuid="$(cat /proc/sys/kernel/random/uuid)"; new_password="$(openssl rand -hex 16)"
            jq --arg t "$base_tag" --arg u "$new_uuid" --arg p "$new_password" '(.inbounds[] | select(.tag == $t) | .users) += [{uuid:$u,password:$p}]' "$SB_CONF" > "${SB_CONF}.tmp" && mv "${SB_CONF}.tmp" "$SB_CONF"
            uri="tuic://${new_uuid}:${new_password}@$(format_uri_host "$server"):${port}?congestion_control=bbr&alpn=h3&sni=${sni}&allow_insecure=1#${name}"
            meta_json="$(jq -n --arg tag "$new_tag" --arg name "$name" --arg type "tuic" --arg server "$server" --argjson port "$port" --arg uuid "$new_uuid" --arg pwd "$new_password" --arg sni "$sni" --arg uri "$uri" '{tag:$tag,name:$name,type:$type,server:$server,port:$port,uuid:$uuid,password:$pwd,sni:$sni,uri:$uri}')" ;;
        anytls-in)
            new_password="$(openssl rand -hex 16)"
            jq --arg t "$base_tag" --arg p "$new_password" '(.inbounds[] | select(.tag == $t) | .users) += [{password:$p}]' "$SB_CONF" > "${SB_CONF}.tmp" && mv "${SB_CONF}.tmp" "$SB_CONF"
            uri="anytls://${new_password}@$(format_uri_host "$server"):${port}?insecure=1&sni=${sni}#${name}"
            meta_json="$(jq -n --arg tag "$new_tag" --arg name "$name" --arg type "anytls" --arg server "$server" --argjson port "$port" --arg pwd "$new_password" --arg sni "$sni" --arg uri "$uri" '{tag:$tag,name:$name,type:$type,server:$server,port:$port,password:$pwd,sni:$sni,uri:$uri}')" ;;
        *) warn "未知协议 ${base_tag}"; return 1 ;;
    esac
    meta_json="$(printf '%s' "$meta_json" | jq --arg b "$base_tag" --arg n "$display_name" --arg su "$sub_uuid" '. + {base_tag:$b,user_label:$n,sub_uuid:$su}')"
    save_node_json "$new_tag" "$meta_json"
    ok "已添加用户节点: ${name}"
}

add_extra_user() {
    [[ -s "$NODES_JSON" ]] || { warn "请先创建至少一个主协议节点"; return 1; }

    echo -e "
${BLUE}--- 选择要添加用户的协议 ---${NC}"
    echo "  1. VLESS Reality Vision"
    echo "  2. VLESS gRPC Reality"
    echo "  3. VLESS XHTTP Reality"
    echo "  4. Hysteria2"
    echo "  5. TUIC v5"
    echo "  6. AnyTLS"
    echo "  7. 添加全部协议"
    echo "  0. 返回"
    read -rp "请选择协议编号 [0-7，回车默认 7 添加全部协议]: " proto_choice
    local -a base_tags=()
    case "$proto_choice" in
        1) base_tags=("vless-reality-vision") ;;
        2) base_tags=("vless-reality-grpc") ;;
        3) base_tags=("vless-reality-xhttp") ;;
        4) base_tags=("hy2-in") ;;
        5) base_tags=("tuic-in") ;;
        6) base_tags=("anytls-in") ;;
        7|"") base_tags=("vless-reality-vision" "vless-reality-grpc" "vless-reality-xhttp" "hy2-in" "tuic-in" "anytls-in") ;;
        0) return 0 ;;
        *) warn "编号无效"; return 1 ;;
    esac

    local display_name
    read -rp "请输入该用户名称（例如 Alice/张三）: " display_name
    display_name="$(printf '%s' "$display_name" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
    [[ -n "$display_name" ]] || { warn "用户名称不能为空"; return 1; }

    local sub_uuid
    read -rp "请输入该用户订阅 UUID（直接回车随机生成）: " sub_uuid
    sub_uuid="$(printf '%s' "$sub_uuid" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
    if [[ -z "$sub_uuid" ]]; then
        sub_uuid="$(cat /proc/sys/kernel/random/uuid)"
    elif [[ ! "$sub_uuid" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]; then
        warn "UUID 格式不正确"; return 1
    fi
    if jq -e --arg u "$sub_uuid" '[.[] | .sub_uuid // empty] | index($u) != null' "$NODES_JSON" >/dev/null 2>&1; then
        warn "这个订阅 UUID 已被使用，请重新添加并换一个 UUID"; return 1
    fi

    local bt added=0
    for bt in "${base_tags[@]}"; do
        add_user_to_protocol "$bt" "$display_name" "$sub_uuid" && added=$((added+1))
    done
    (( added > 0 )) || { warn "没有成功添加任何协议"; return 1; }
    reload_xray_service || true
    reload_sb_service || true
    rebuild_subscription
    ok "已添加用户：${display_name}（${added} 个协议）"
    echo -e "订阅 UUID：${GREEN}${sub_uuid}${NC}"
    echo "该 UUID 用于订阅链接访问，不是节点认证 UUID。"
    print_all_sub_links
}

delete_node() {
    [[ -s "$NODES_JSON" ]] || { warn "当前没有任何节点"; return 0; }
    local -a tags=()
    # 按用户分组排序：管理员（无 user_label）在前，其余按用户名，组内按协议顺序。
    mapfile -t tags < <(jq -r '
        def proto_order: {"vless-vision":1,"vless-grpc":2,"vless-xhttp":3,"hysteria2":4,"tuic":5,"anytls":6}[.type] // 9;
        to_entries
        | sort_by([(.value.user_label // ""), (.value | proto_order), .key])
        | .[].key' "$NODES_JSON")
    ((${#tags[@]} > 0)) || { warn "当前没有任何节点"; return 0; }
    echo -e "\n${BLUE}--- 选择要删除的节点/用户 ---${NC}"
    local i tag label owner cur_owner="__none__"
    for i in "${!tags[@]}"; do
        tag="${tags[$i]}"
        owner="$(jq -r --arg k "$tag" '.[$k].user_label // "管理员"' "$NODES_JSON")"
        if [[ "$owner" != "$cur_owner" ]]; then
            echo -e "${BLUE}[${owner}]${NC}"
            cur_owner="$owner"
        fi
        label="$(jq -r --arg k "$tag" '.[$k].name // $k' "$NODES_JSON")"
        printf '  %2d. %-28s %s\n' "$((i+1))" "$label" "[$tag]"
    done
    echo "  U. 按用户名删除（该用户全部协议）"
    echo "  0. 返回"
    local choice del_tag confirm
    read -rp "请选择编号 [0-${#tags[@]}/U]: " choice
    if [[ "$choice" == "U" || "$choice" == "u" ]]; then
        local -a users=()
        mapfile -t users < <(jq -r '[.[] | .user_label // empty] | unique[]' "$NODES_JSON")
        ((${#users[@]} > 0)) || { warn "没有额外用户"; return 0; }
        echo -e "\n${BLUE}--- 选择要删除的用户 ---${NC}"
        local ui
        for ui in "${!users[@]}"; do printf '  %2d. %s\n' "$((ui+1))" "${users[$ui]}"; done
        echo "  0. 返回"
        local uchoice uname
        read -rp "请选择用户编号 [0-${#users[@]}]: " uchoice
        [[ "$uchoice" == "0" || -z "$uchoice" ]] && return 0
        [[ "$uchoice" =~ ^[0-9]+$ ]] && (( uchoice >= 1 && uchoice <= ${#users[@]} )) || { warn "编号无效"; return 1; }
        uname="${users[$((uchoice-1))]}"
        read -rp "确认删除用户 [${uname}] 的全部协议节点？输入 y 确认: " confirm
        [[ "$confirm" == "y" || "$confirm" == "Y" ]] || { info "已取消"; return 0; }
        local utag ubase utype uuuid upwd
        while IFS=$'\t' read -r utag ubase utype uuuid upwd; do
            case "$utype" in
                vless-vision|vless-grpc|vless-xhttp)
                    [[ -s "$XRAY_CONF" && -n "$uuuid" ]] && jq --arg t "$ubase" --arg u "$uuuid" '(.inbounds[] | select(.tag == $t) | .settings.clients) |= map(select(.id != $u))' "$XRAY_CONF" > "${XRAY_CONF}.tmp" && mv "${XRAY_CONF}.tmp" "$XRAY_CONF" ;;
                hysteria2|anytls)
                    [[ -s "$SB_CONF" && -n "$upwd" ]] && jq --arg t "$ubase" --arg p "$upwd" '(.inbounds[] | select(.tag == $t) | .users) |= map(select(.password != $p))' "$SB_CONF" > "${SB_CONF}.tmp" && mv "${SB_CONF}.tmp" "$SB_CONF" ;;
                tuic)
                    [[ -s "$SB_CONF" && -n "$uuuid" ]] && jq --arg t "$ubase" --arg u "$uuuid" '(.inbounds[] | select(.tag == $t) | .users) |= map(select(.uuid != $u))' "$SB_CONF" > "${SB_CONF}.tmp" && mv "${SB_CONF}.tmp" "$SB_CONF" ;;
            esac
        done < <(jq -r --arg n "$uname" 'to_entries[] | select(.value.user_label == $n) | [.key, .value.base_tag, .value.type, (.value.uuid // ""), (.value.password // "")] | @tsv' "$NODES_JSON")
        jq --arg n "$uname" 'with_entries(select(.value.user_label != $n))' "$NODES_JSON" > "${NODES_JSON}.tmp" && mv "${NODES_JSON}.tmp" "$NODES_JSON"
        reload_xray_service || true
        reload_sb_service || true
        rebuild_subscription
        ok "用户 [${uname}] 的全部协议节点已删除"
        return 0
    fi
    [[ "$choice" == "0" || -z "$choice" ]] && return 0
    [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#tags[@]} )) || { warn "编号无效"; return 1; }
    del_tag="${tags[$((choice-1))]}"
    label="$(jq -r --arg k "$del_tag" '.[$k].name // $k' "$NODES_JSON")"
    read -rp "确认删除 [${label}]？输入 y 确认: " confirm
    [[ "$confirm" == "y" || "$confirm" == "Y" ]] || { info "已取消"; return 0; }

    local base_tag user_uuid user_password node_type child_tags
    base_tag="$(jq -r --arg k "$del_tag" '.[$k].base_tag // empty' "$NODES_JSON")"
    if [[ -n "$base_tag" ]]; then
        node_type="$(jq -r --arg k "$del_tag" '.[$k].type' "$NODES_JSON")"
        user_uuid="$(jq -r --arg k "$del_tag" '.[$k].uuid // empty' "$NODES_JSON")"
        user_password="$(jq -r --arg k "$del_tag" '.[$k].password // empty' "$NODES_JSON")"
        case "$node_type" in
            vless-vision|vless-grpc|vless-xhttp)
                if [[ -s "$XRAY_CONF" && -n "$user_uuid" ]]; then
                    jq --arg t "$base_tag" --arg u "$user_uuid" '(.inbounds[] | select(.tag == $t) | .settings.clients) |= map(select(.id != $u))' "$XRAY_CONF" > "${XRAY_CONF}.tmp" && mv "${XRAY_CONF}.tmp" "$XRAY_CONF"
                    reload_xray_service || return 1
                fi ;;
            hysteria2|anytls)
                if [[ -s "$SB_CONF" && -n "$user_password" ]]; then
                    jq --arg t "$base_tag" --arg p "$user_password" '(.inbounds[] | select(.tag == $t) | .users) |= map(select(.password != $p))' "$SB_CONF" > "${SB_CONF}.tmp" && mv "${SB_CONF}.tmp" "$SB_CONF"
                    reload_sb_service || return 1
                fi ;;
            tuic)
                if [[ -s "$SB_CONF" && -n "$user_uuid" ]]; then
                    jq --arg t "$base_tag" --arg u "$user_uuid" '(.inbounds[] | select(.tag == $t) | .users) |= map(select(.uuid != $u))' "$SB_CONF" > "${SB_CONF}.tmp" && mv "${SB_CONF}.tmp" "$SB_CONF"
                    reload_sb_service || return 1
                fi ;;
            *) warn "该用户类型未实现服务端凭据撤销。"; return 1 ;;
        esac
        jq --arg k "$del_tag" 'del(.[$k])' "$NODES_JSON" > "${NODES_JSON}.tmp" && mv "${NODES_JSON}.tmp" "$NODES_JSON"
        rebuild_subscription
        ok "用户已删除，节点认证凭据和个人订阅 UUID 均已撤销：${label}"
        return 0
    fi

    child_tags="$(jq -r --arg b "$del_tag" 'to_entries[] | select(.value.base_tag == $b) | .key' "$NODES_JSON")"
    case "$del_tag" in
        vless-reality-vision|vless-reality-grpc|vless-reality-xhttp|vless-xhttp-argo)
            if [[ -s "$XRAY_CONF" ]]; then
                jq --arg t "$del_tag" '.inbounds = [.inbounds[] | select(.tag != $t)]' "$XRAY_CONF" > "${XRAY_CONF}.tmp" && mv "${XRAY_CONF}.tmp" "$XRAY_CONF"
                reload_xray_service || return 1
            fi ;;
        hy2-in|tuic-in|anytls-in|ss2022-in)
            if [[ -s "$SB_CONF" ]]; then
                jq --arg t "$del_tag" '.inbounds = [.inbounds[] | select(.tag != $t)]' "$SB_CONF" > "${SB_CONF}.tmp" && mv "${SB_CONF}.tmp" "$SB_CONF"
                reload_sb_service || return 1
            fi ;;
        *) warn "未知节点类型，未执行删除"; return 1 ;;
    esac
    jq --arg k "$del_tag" --arg b "$del_tag" 'del(.[$k]) | with_entries(select(.value.base_tag != $b))' "$NODES_JSON" > "${NODES_JSON}.tmp" && mv "${NODES_JSON}.tmp" "$NODES_JSON"
    rebuild_subscription
    ok "主节点及其关联用户、订阅 UUID 和认证凭据已删除：${label}"
}

# 读取已部署节点端口（nodes.json），不存在输出空。
node_port_of() {
    [[ -s "$NODES_JSON" ]] || return 0
    jq -r --arg k "$1" '.[$k].port // empty' "$NODES_JSON" 2>/dev/null
}

# 只改某一个协议的端口：改入站端口 + nodes.json（含该协议的用户节点），
# 凭据不变，只重启该协议所在内核，其他协议不重跑。
change_protocol_port() {
    local tag="$1" core="$2" new_port="$3"
    if [[ "$core" == "xray" ]]; then
        jq --arg t "$tag" --argjson p "$new_port" \
            '(.inbounds[] | select(.tag == $t) | .port) = $p' "$XRAY_CONF" > "${XRAY_CONF}.tmp" \
            && mv "${XRAY_CONF}.tmp" "$XRAY_CONF" || return 1
        open_firewall_port "$new_port" "tcp"
    else
        jq --arg t "$tag" --argjson p "$new_port" \
            '(.inbounds[] | select(.tag == $t) | .listen_port) = $p' "$SB_CONF" > "${SB_CONF}.tmp" \
            && mv "${SB_CONF}.tmp" "$SB_CONF" || return 1
        if [[ "$tag" == "anytls-in" ]]; then open_firewall_port "$new_port" "tcp"; else open_firewall_port "$new_port" "udp"; fi
    fi
    # Hy2 改主端口时跳跃转发要指向新端口
    if [[ "$tag" == "hy2-in" ]]; then
        local hop_ports
        hop_ports="$(jq -r '.["hy2-in"].ports // empty' "$NODES_JSON" 2>/dev/null)"
        if [[ -n "$hop_ports" ]]; then
            local ipt old_rule
            for ipt in iptables ip6tables; do
                while read -r old_rule; do
                    [[ -n "$old_rule" ]] && $ipt -t nat -D PREROUTING $old_rule 2>/dev/null || true
                done < <($ipt -t nat -S PREROUTING 2>/dev/null | sed -n 's/^-A PREROUTING //p' | grep -- '--dport' | grep -i 'REDIRECT' || true)
            done
            iptables -t nat -A PREROUTING -p udp --dport "${hop_ports//-/:}" -j REDIRECT --to-ports "$new_port"
            ip6tables -t nat -A PREROUTING -p udp --dport "${hop_ports//-/:}" -j REDIRECT --to-ports "$new_port" 2>/dev/null || true
            netfilter-persistent save >/dev/null 2>&1 || true
        fi
    fi
    python3 - "$NODES_JSON" "$tag" "$new_port" <<'PYEOF'
import json, re, sys
path, tag, new_port = sys.argv[1], sys.argv[2], int(sys.argv[3])
with open(path) as f:
    nodes = json.load(f)
for key, node in nodes.items():
    if key == tag or node.get("base_tag") == tag:
        node["port"] = new_port
        if node.get("uri"):
            node["uri"] = re.sub(r'(@(?:\[[^\]]+\]|[^:/]+)):\d+', r'\g<1>:%d' % new_port, node["uri"], count=1)
with open(path, "w") as f:
    json.dump(nodes, f, ensure_ascii=False)
PYEOF
    if [[ "$core" == "xray" ]]; then reload_xray_service || return 1; else reload_sb_service || return 1; fi
    rebuild_subscription
}

# 只设置 Hy2 跳跃区间：清旧转发、加新转发、更新 nodes.json，Hy2 本身不重建。
set_hy2_hop_range() {
    local hop_range="$1" hy2_port="$2"
    local hop_fmt="${hop_range//-/:}" ports_clash="${hop_range//:/-}"
    local ipt old_rule
    for ipt in iptables ip6tables; do
        while read -r old_rule; do
            [[ -n "$old_rule" ]] && $ipt -t nat -D PREROUTING $old_rule 2>/dev/null || true
        done < <($ipt -t nat -S PREROUTING 2>/dev/null | sed -n 's/^-A PREROUTING //p' | grep -- '--dport' | grep -i 'REDIRECT' || true)
    done
    open_firewall_port "$hop_fmt" "udp"
    iptables -t nat -A PREROUTING -p udp --dport "$hop_fmt" -j REDIRECT --to-ports "$hy2_port"
    ip6tables -t nat -A PREROUTING -p udp --dport "$hop_fmt" -j REDIRECT --to-ports "$hy2_port" 2>/dev/null || true
    netfilter-persistent save >/dev/null 2>&1 || true
    python3 - "$NODES_JSON" "$ports_clash" <<'PYEOF'
import json, re, sys
path, ports = sys.argv[1], sys.argv[2]
with open(path) as f:
    nodes = json.load(f)
for key, node in nodes.items():
    if key == "hy2-in" or node.get("base_tag") == "hy2-in":
        node["ports"] = ports
        uri = node.get("uri", "")
        if uri:
            uri = re.sub(r'([?&])mport=[^&#]*&?', r'\1', uri)
            uri = uri.replace('?&', '?').rstrip('?&')
            sep = '&' if '?' in uri.split('#')[0] else '?'
            base, _, frag = uri.partition('#')
            node["uri"] = base + sep + 'mport=' + ports + ('#' + frag if frag else '')
with open(path, "w") as f:
    json.dump(nodes, f, ensure_ascii=False)
PYEOF
    rebuild_subscription
}

# 读取已部署节点伪装域名（nodes.json），不存在输出空。
node_sni_of() {
    [[ -s "$NODES_JSON" ]] || return 0
    jq -r --arg k "$1" '.[$k].sni // empty' "$NODES_JSON" 2>/dev/null
}

# 只改某一个 REALITY 协议的伪装域名：改入站 dest/serverNames + nodes.json
# （含该协议的用户节点），端口和凭据不变，其他协议不重跑。
change_protocol_sni() {
    local tag="$1" new_sni="$2"
    jq --arg t "$tag" --arg s "$new_sni" \
        '(.inbounds[] | select(.tag == $t) | .streamSettings.realitySettings) |= (.dest = ($s + ":443") | .serverNames = [$s])' \
        "$XRAY_CONF" > "${XRAY_CONF}.tmp" && mv "${XRAY_CONF}.tmp" "$XRAY_CONF" || return 1
    python3 - "$NODES_JSON" "$tag" "$new_sni" <<'PYEOF'
import json, re, sys
path, tag, new_sni = sys.argv[1], sys.argv[2], sys.argv[3]
with open(path) as f:
    nodes = json.load(f)
for key, node in nodes.items():
    if key == tag or node.get("base_tag") == tag:
        node["sni"] = new_sni
        if node.get("uri"):
            node["uri"] = re.sub(r'([?&])sni=[^&#]*', r'\g<1>sni=' + new_sni, node["uri"], count=1)
with open(path, "w") as f:
    json.dump(nodes, f, ensure_ascii=False)
PYEOF
    reload_xray_service || return 1
    rebuild_subscription
}

deploy_all_protocols() {
    local hop_range="" port_mode="" p_vision=443 p_grpc=8443 p_xhttp=20843 p_hy2=20443 p_tuic=20883 p_anytls=21483
    echo -e "\n${BLUE}--- 协议端口设置 ---${NC}"
    echo "  1. 设置协议端口"
    echo "  2. Hysteria2 设置跳跃端口"
    echo "  3. 更改协议端口"
    echo "  4. 更改伪装域名"
    echo "  5. 返回"
    read -rp "请选择 [1-5，默认 1]: " port_mode
    case "$port_mode" in
        5) return 2 ;;
        2)
            # 只给已部署的 Hy2 设置跳跃区间，其他协议不重跑。
            local hy2_port
            hy2_port="$(node_port_of hy2-in)"
            if [[ -z "$hy2_port" ]]; then
                warn "Hysteria2 还没有部署，请先选 1 一键部署"
                return 2
            fi
            while true; do
                read -rp "Hysteria2 跳跃端口【输入指定端口区间，如 25000:45000；输入 0 返回】: " hop_range
                hop_range="$(printf '%s' "$hop_range" | tr -d '[:space:]')"
                [[ "$hop_range" == "0" ]] && return 2
                if [[ ! "$hop_range" =~ ^[0-9]+[:-][0-9]+$ ]] \
                    || ! valid_port "${hop_range%%[: -]*}" || ! valid_port "${hop_range##*[: -]}" \
                    || (( ${hop_range%%[: -]*} >= ${hop_range##*[: -]} )); then
                    warn "端口区间无效，请按 25000:45000 格式重新输入"
                    continue
                fi
                local hop_lo="${hop_range%%[: -]*}" hop_hi="${hop_range##*[: -]}" conflict=""
                local entry
                while read -r entry; do
                    [[ -n "$entry" ]] || continue
                    if (( ${entry##*:} >= hop_lo && ${entry##*:} <= hop_hi )); then
                        conflict="${conflict} ${entry%%:*}(${entry##*:})"
                    fi
                done < <(jq -r 'to_entries[] | select(.value.base_tag == null) | "\(.value.name):\(.value.port)"' "$NODES_JSON" 2>/dev/null)
                if [[ -n "$conflict" ]]; then
                    warn "跳跃区间 ${hop_range} 与以下协议端口冲突:${conflict}，请换一个区间重新输入"
                    continue
                fi
                break
            done
            set_hy2_hop_range "$hop_range" "$hy2_port" || { warn "跳跃端口设置失败"; return 2; }
            ok "Hysteria2 跳跃区间已设置为: ${hop_range}，刷新订阅后生效"
            return 0
            ;;
        3)
            # 只更改某一个已部署协议的端口，其他协议不重跑、凭据不变。
            echo "请选择要更改端口的协议:"
            local -a list_names=("VLESS Vision" "VLESS gRPC" "VLESS XHTTP" "Hysteria2" "TUIC v5" "AnyTLS")
            local -a list_tags=(vless-reality-vision vless-reality-grpc vless-reality-xhttp hy2-in tuic-in anytls-in)
            local li lp
            for li in "${!list_names[@]}"; do
                lp="$(node_port_of "${list_tags[$li]}")"
                echo "  $((li + 1)). ${list_names[$li]} (端口: ${lp:-未部署})"
            done
            echo "  0. 返回"
            local proto_choice=""
            read -rp "请选择 [0-6]: " proto_choice
            local -a proto_names=("VLESS Vision" "VLESS gRPC" "VLESS XHTTP" "Hysteria2" "TUIC v5" "AnyTLS")
            local -a proto_tags=(vless-reality-vision vless-reality-grpc vless-reality-xhttp hy2-in tuic-in anytls-in)
            local -a proto_cores=(xray xray xray singbox singbox singbox)
            if [[ ! "$proto_choice" =~ ^[1-6]$ ]]; then
                return 2
            fi
            local idx=$((proto_choice - 1)) input dup
            local cur_port
            cur_port="$(node_port_of "${proto_tags[$idx]}")"
            if [[ -z "$cur_port" ]]; then
                warn "${proto_names[$idx]} 还没有部署，请先选 1 一键部署"
                return 2
            fi
            while true; do
                read -rp "${proto_names[$idx]}端口【当前 ${cur_port}，回车随机或输入指定端口，输入 0 返回】: " input
                input="$(printf '%s' "$input" | tr -d '[:space:]')"
                [[ "$input" == "0" ]] && return 2
                if [[ -z "$input" ]]; then
                    input="$(random_free_port)"
                    info "${proto_names[$idx]} 已随机分配端口: ${input}"
                elif ! valid_port "$input"; then
                    warn "端口无效，请输入 1-65535 的数字，或直接回车随机"
                    continue
                fi
                dup="$(jq -r --arg t "${proto_tags[$idx]}" --argjson p "$input" \
                    '[to_entries[] | select(.key != $t and .value.base_tag == null and .value.port == $p) | .value.name] | join("、")' \
                    "$NODES_JSON" 2>/dev/null)"
                if [[ -n "$dup" ]]; then
                    warn "端口 ${input} 与 ${dup} 的端口冲突，请换一个端口重新输入"
                    continue
                fi
                break
            done
            if [[ "$input" == "$cur_port" ]]; then
                info "${proto_names[$idx]} 端口未变: ${input}"
                return 0
            fi
            change_protocol_port "${proto_tags[$idx]}" "${proto_cores[$idx]}" "$input" \
                || { warn "${proto_names[$idx]} 端口更改失败"; return 2; }
            ok "${proto_names[$idx]} 端口已更改为: ${input}，刷新订阅后生效"
            return 0
            ;;
        4)
            # 只更改某一个已部署 REALITY 协议的伪装域名，其他协议不重跑。
            echo "请选择要更改伪装域名的协议:"
            local -a sni_names=("VLESS Vision" "VLESS gRPC" "VLESS XHTTP")
            local -a sni_tags=(vless-reality-vision vless-reality-grpc vless-reality-xhttp)
            local si cur_sni
            for si in "${!sni_names[@]}"; do
                cur_sni="$(node_sni_of "${sni_tags[$si]}")"
                echo "  $((si + 1)). ${sni_names[$si]} (伪装域名: ${cur_sni:-未部署})"
            done
            echo "  0. 返回"
            local sni_choice=""
            read -rp "请选择 [0-3]: " sni_choice
            if [[ ! "$sni_choice" =~ ^[1-3]$ ]]; then
                return 2
            fi
            local sidx=$((sni_choice - 1)) new_sni=""
            cur_sni="$(node_sni_of "${sni_tags[$sidx]}")"
            if [[ -z "$cur_sni" ]]; then
                warn "${sni_names[$sidx]} 还没有部署，请先选 1 一键部署"
                return 2
            fi
            while true; do
                read -rp "SNI 伪装域名 [回车随机]: " new_sni
                new_sni="$(printf '%s' "$new_sni" | tr -d '[:space:]')"
                if [[ -z "$new_sni" ]]; then
                    new_sni="$(random_sni)"
                    info "${sni_names[$sidx]} 已随机分配伪装域名: ${new_sni}"
                elif [[ ! "$new_sni" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$ ]]; then
                    warn "域名格式无效，请重新输入，或直接回车随机"
                    continue
                fi
                break
            done
            if [[ "$new_sni" == "$cur_sni" ]]; then
                info "${sni_names[$sidx]} 伪装域名未变: ${new_sni}"
                return 0
            fi
            change_protocol_sni "${sni_tags[$sidx]}" "$new_sni" \
                || { warn "${sni_names[$sidx]} 伪装域名更改失败"; return 2; }
            ok "${sni_names[$sidx]} 伪装域名已更改为: ${new_sni}，刷新订阅后生效"
            return 0
            ;;
        *)
            # 原 1-3 合并：每个协议逐个设置，回车随机、输数字用指定端口。
            local -a proto_names=("VLESS Vision" "VLESS gRPC" "VLESS XHTTP" "Hysteria2" "TUIC v5" "AnyTLS")
            local -a proto_vars=(p_vision p_grpc p_xhttp p_hy2 p_tuic p_anytls)
            local -a chosen_ports=()
            local i input dup
            for i in "${!proto_names[@]}"; do
                while true; do
                    read -rp "${proto_names[$i]}端口【回车随机或输入指定端口，输入 0 返回】: " input
                    input="$(printf '%s' "$input" | tr -d '[:space:]')"
                    [[ "$input" == "0" ]] && return 2
                    if [[ -z "$input" ]]; then
                        input="$(random_free_port)"
                        info "${proto_names[$i]} 已随机分配端口: ${input}"
                    elif ! valid_port "$input"; then
                        warn "端口无效，请输入 1-65535 的数字，或直接回车随机"
                        continue
                    fi
                    dup=0
                    local c
                    for c in "${chosen_ports[@]}"; do
                        [[ "$c" == "$input" ]] && dup=1
                    done
                    if (( dup )); then
                        warn "端口 ${input} 已被前面的协议占用，请换一个端口重新输入"
                        continue
                    fi
                    break
                done
                chosen_ports+=("$input")
                printf -v "${proto_vars[$i]}" '%s' "$input"
            done
            ;;
    esac
    info "开始一键部署全部 6 大主流协议..."
    install_or_update_xray || warn "Xray 安装失败，将跳过"
    install_or_update_singbox || warn "sing-box 安装失败，将跳过"

    export SKIP_UPDATE=1
    local failed_protos=""
    if [[ -x "$XRAY_BIN" ]]; then
        add_xray_reality_vision auto "$p_vision" || failed_protos="${failed_protos} Vision"
        add_xray_reality_grpc auto "$p_grpc" || failed_protos="${failed_protos} gRPC"
        add_xray_reality_xhttp auto "$p_xhttp" || failed_protos="${failed_protos} XHTTP"
    else
        failed_protos="${failed_protos} Vision gRPC XHTTP(Xray未安装)"
    fi
    if [[ -x "$SB_BIN" ]]; then
        add_sb_hy2 auto "$p_hy2" "$hop_range" "$p_tuic" || failed_protos="${failed_protos} Hysteria2"
        add_sb_tuic auto "$p_tuic" || failed_protos="${failed_protos} TUIC"
        add_sb_anytls auto "$p_anytls" || failed_protos="${failed_protos} AnyTLS"
    else
        failed_protos="${failed_protos} Hysteria2 TUIC AnyTLS(sing-box未安装)"
    fi
    unset SKIP_UPDATE

    enable_bbr
    install_self_copy
    setup_health_check_cron
    setup_sub_service
    if [[ -n "$failed_protos" ]]; then
        warn "一键部署完成，但以下协议失败:${failed_protos}。详情看日志: tail -n 50 ${LOG_FILE}"
    else
        ok "一键部署完成！以后输入 aa 打开菜单"
    fi
}

add_domain_routing() {
    echo -e "
${BLUE}--- 服务端分流规则管理 ---${NC}"
    echo "1. 接入 WARP（自动安装，OpenAI/Netflix 分流）"
    echo "2. 关闭 WARP 分流"
    echo "3. 流媒体/ChatGPT 解锁检测"
    echo "4. 上游住宅代理出口（SOCKS5 链式转发）"
    echo "5. 关闭住宅代理出口（恢复直连）"
    echo "6. IPv6 入口策略"
    echo "0. 返回"
    read -rp "请选择 [0-6]: " rc
    case "$rc" in
        1)
            local wp=""
            read -rp "WARP SOCKS5 端口 [默认 40000]: " wp; wp="${wp:-40000}"
            valid_port "$wp" || { warn "端口无效"; return 1; }
            if ! command -v warp-cli >/dev/null 2>&1; then
                info "正在安装 Cloudflare WARP..."
                # 最小化系统可能没有 gpg，密钥生成失败会让 apt 静默忽略该源，
                # 最后只报"找不到包"；先确保 gnupg 在，密钥失败直接报错。
                command -v gpg >/dev/null 2>&1 || apt-get install -y -qq gnupg >>"$LOG_FILE" 2>&1
                if ! curl -fsSL https://pkg.cloudflareclient.com/pubkey.gpg | gpg --yes --dearmor --output /usr/share/keyrings/cloudflare-warp-archive-keyring.gpg >>"$LOG_FILE" 2>&1; then
                    warn "WARP 源签名密钥下载/生成失败，查看日志: ${LOG_FILE}"; return 1
                fi
                local codename; codename="$(. /etc/os-release; echo "${VERSION_CODENAME:-bookworm}")"
                echo "deb [signed-by=/usr/share/keyrings/cloudflare-warp-archive-keyring.gpg] https://pkg.cloudflareclient.com/ ${codename} main" > /etc/apt/sources.list.d/cloudflare-client.list
                apt-get update -qq >>"$LOG_FILE" 2>&1 && apt-get install -y -qq cloudflare-warp >>"$LOG_FILE" 2>&1
                if ! command -v warp-cli >/dev/null 2>&1; then
                    warn "WARP 安装失败（系统版本 ${codename} 可能不受支持），查看日志: ${LOG_FILE}"; return 1
                fi
            fi
            systemctl enable --now warp-svc >/dev/null 2>&1 || true
            sleep 2
            warp-cli --accept-tos registration new >>"$LOG_FILE" 2>&1 || true
            warp-cli --accept-tos mode proxy >>"$LOG_FILE" 2>&1 || true
            warp-cli --accept-tos proxy port "$wp" >>"$LOG_FILE" 2>&1 || true
            warp-cli --accept-tos connect >>"$LOG_FILE" 2>&1 || true
            sleep 3
            if curl -s --max-time 10 --socks5 "127.0.0.1:${wp}" https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null | grep -q "warp=on"; then
                ok "WARP 已连接 (SOCKS5 127.0.0.1:${wp})"
            else
                warn "WARP 未确认连接，分流规则仍会写入；稍后可用 warp-cli status 查看"
            fi
            [[ -s "$SB_CONF" ]] && jq --argjson p "$wp" '
              .outbounds = ([.outbounds[] | select(.tag != "warp-out")] + [{type:"socks", tag:"warp-out", server:"127.0.0.1", server_port:$p}]) |
              .route.rules = ([.route.rules[] | select(.outbound != "warp-out")] + [{domain_suffix:["openai.com","chatgpt.com","netflix.com","nflxvideo.net"], action:"route", outbound:"warp-out"}])
            ' "$SB_CONF" > "${SB_CONF}.tmp" && mv "${SB_CONF}.tmp" "$SB_CONF" && reload_sb_service || true
            [[ -s "$XRAY_CONF" ]] && jq --argjson p "$wp" '
              .outbounds = ([.outbounds[] | select(.tag != "warp-out")] + [{protocol:"socks", tag:"warp-out", settings:{address:"127.0.0.1", port:$p}}]) |
              .routing.rules = ([.routing.rules[] | select(.outboundTag != "warp-out")] + [{type:"field", domain:["geosite:openai","geosite:netflix"], outboundTag:"warp-out"}])
            ' "$XRAY_CONF" > "${XRAY_CONF}.tmp" && mv "${XRAY_CONF}.tmp" "$XRAY_CONF" && reload_xray_service || true
            ok "已分流至 WARP (${wp})"
            ;;
        2)
            [[ -s "$SB_CONF" ]] && jq '.outbounds = [.outbounds[] | select(.tag != "warp-out")] | .route.rules = [.route.rules[] | select(.outbound != "warp-out")]' "$SB_CONF" > "${SB_CONF}.tmp" && mv "${SB_CONF}.tmp" "$SB_CONF" && reload_sb_service || true
            [[ -s "$XRAY_CONF" ]] && jq '.outbounds = [.outbounds[] | select(.tag != "warp-out")] | .routing.rules = [.routing.rules[] | select(.outboundTag != "warp-out")]' "$XRAY_CONF" > "${XRAY_CONF}.tmp" && mv "${XRAY_CONF}.tmp" "$XRAY_CONF" && reload_xray_service || true
            command -v warp-cli >/dev/null 2>&1 && warp-cli --accept-tos disconnect >>"$LOG_FILE" 2>&1 || true
            ok "WARP 分流已关闭"
            ;;
        3)
            echo "正在检测解锁情况（直连出口）..."
            local svc url code
            for svc in "Netflix|https://www.netflix.com/title/81280792" "Disney+|https://www.disneyplus.com/" "HBO Max|https://www.max.com/" "Amazon Prime|https://www.primevideo.com/" "Spotify|https://www.spotify.com/" "TikTok|https://www.tiktok.com/" "Gemini|https://gemini.google.com/" "Claude|https://claude.ai/"; do
                url="${svc#*|}"
                code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$url" 2>/dev/null)"
                echo "  ${svc%%|*}: $([[ "$code" == "200" || "$code" == "301" || "$code" == "302" ]] && echo 已解锁 || echo 未解锁/受限 "($code)")"
            done
            local cg yt
            cg="$(curl -s --max-time 10 https://chatgpt.com/cdn-cgi/trace 2>/dev/null | grep -o 'loc=[A-Z]*' | cut -d= -f2)"
            yt="$(curl -s --max-time 10 https://www.youtube.com/premium 2>/dev/null | grep -o '"countryCode":"[A-Z]*"' | head -1 | cut -d'"' -f4)"
            echo "  ChatGPT: $([[ -n "$cg" && "$cg" != "CN" ]] && echo 已解锁 "($cg)" || echo 未解锁)"
            echo "  YouTube Premium: ${yt:-未知}"
            # WARP 分流验证: 上面测的是直连出口, 证明不了分流; 这里查规则是否写入 + 经 WARP SOCKS 实测出口
            local warp_port="" warp_trace warp_cg warp_nf
            [[ -s "$SB_CONF" ]] && warp_port="$(jq -r '.outbounds[]? | select(.tag=="warp-out") | .server_port // empty' "$SB_CONF" 2>/dev/null | head -1)"
            [[ -z "$warp_port" && -s "$XRAY_CONF" ]] && warp_port="$(jq -r '.outbounds[]? | select(.tag=="warp-out") | (.settings.port // .settings.servers[0].port) // empty' "$XRAY_CONF" 2>/dev/null | head -1)"
            if [[ -n "$warp_port" ]]; then
                echo "WARP 分流验证（SOCKS5 127.0.0.1:${warp_port}）..."
                if [[ -s "$SB_CONF" ]] && jq -e '.route.rules[]? | select(.outbound=="warp-out")' "$SB_CONF" >/dev/null 2>&1; then
                    echo "  sing-box 分流规则: 已写入 (OpenAI/Netflix)"
                else
                    echo "  sing-box 分流规则: 未写入"
                fi
                if [[ -s "$XRAY_CONF" ]] && jq -e '.routing.rules[]? | select(.outboundTag=="warp-out")' "$XRAY_CONF" >/dev/null 2>&1; then
                    echo "  Xray 分流规则: 已写入 (OpenAI/Netflix)"
                else
                    echo "  Xray 分流规则: 未写入"
                fi
                warp_trace="$(curl -s --max-time 10 --socks5-hostname "127.0.0.1:${warp_port}" https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null)"
                if echo "$warp_trace" | grep -q "warp=on"; then
                    echo "  WARP 连接: warp=on（出口 $(echo "$warp_trace" | grep -o 'loc=[A-Z]*' | cut -d= -f2)）"
                else
                    echo "  WARP 连接: 未确认（warp-cli status 查看）"
                fi
                warp_cg="$(curl -s --max-time 10 --socks5-hostname "127.0.0.1:${warp_port}" https://chatgpt.com/cdn-cgi/trace 2>/dev/null | grep -o 'loc=[A-Z]*' | cut -d= -f2)"
                echo "  ChatGPT（经 WARP）: $([[ -n "$warp_cg" && "$warp_cg" != "CN" ]] && echo 已解锁 "($warp_cg)" || echo 未解锁)"
                warp_nf="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 --socks5-hostname "127.0.0.1:${warp_port}" https://www.netflix.com/title/81280792 2>/dev/null)"
                echo "  Netflix（经 WARP）: $([[ "$warp_nf" == "200" || "$warp_nf" == "301" || "$warp_nf" == "302" ]] && echo 已解锁 || echo 未解锁/受限 "($warp_nf)")"
            else
                echo "WARP 分流: 未接入（菜单 3 选 1 接入后，这里会验证规则和出口）"
            fi
            ;;
        4)
            local up_host="" up_port="" up_user="" up_pass=""
            read -rp "住宅代理 SOCKS5 地址: " up_host
            read -rp "住宅代理 SOCKS5 端口: " up_port
            read -rp "用户名 [无则回车]: " up_user
            [[ -n "$up_user" ]] && read -rsp "密码: " up_pass && echo
            [[ -z "$up_host" ]] && { warn "地址不能为空"; return 1; }
            valid_port "$up_port" || { warn "端口无效"; return 1; }
            info "正在测试住宅代理出口..."
            local up_ip=""
            if [[ -n "$up_user" ]]; then
                up_ip="$(curl -s --max-time 15 --socks5-hostname "${up_user}:${up_pass}@${up_host}:${up_port}" https://api.ipify.org 2>/dev/null)"
            else
                up_ip="$(curl -s --max-time 15 --socks5-hostname "${up_host}:${up_port}" https://api.ipify.org 2>/dev/null)"
            fi
            [[ -z "$up_ip" ]] && { warn "住宅代理连不上，未写入配置"; return 1; }
            ok "住宅代理出口 IP: ${up_ip}"
            [[ -s "$SB_CONF" ]] && jq --arg h "$up_host" --argjson p "$up_port" --arg u "$up_user" --arg pw "$up_pass" '
              .outbounds = ([.outbounds[] | select(.tag != "residential-out")] + [{type:"socks", tag:"residential-out", server:$h, server_port:$p} + (if $u != "" then {username:$u, password:$pw} else {} end)]) |
              .route.final = "residential-out"
            ' "$SB_CONF" > "${SB_CONF}.tmp" && mv "${SB_CONF}.tmp" "$SB_CONF" && reload_sb_service || true
            [[ -s "$XRAY_CONF" ]] && jq --arg h "$up_host" --argjson p "$up_port" --arg u "$up_user" --arg pw "$up_pass" '
              .outbounds = ([.outbounds[] | select(.tag != "residential-out")] + [{protocol:"socks", tag:"residential-out", settings:({address:$h, port:$p} + (if $u != "" then {user:$u, pass:$pw} else {} end))}]) |
              .routing.rules = ([.routing.rules[] | select(.outboundTag != "residential-out")] + [{type:"field", network:"tcp,udp", outboundTag:"residential-out"}])
            ' "$XRAY_CONF" > "${XRAY_CONF}.tmp" && mv "${XRAY_CONF}.tmp" "$XRAY_CONF" && reload_xray_service || true
            ok "已启用住宅代理出口，全部流量走 ${up_ip}（WARP 分流规则优先）"
            ;;
        5)
            [[ -s "$SB_CONF" ]] && jq '.outbounds = [.outbounds[] | select(.tag != "residential-out")] | if .route.final == "residential-out" then del(.route.final) else . end' "$SB_CONF" > "${SB_CONF}.tmp" && mv "${SB_CONF}.tmp" "$SB_CONF" && reload_sb_service || true
            [[ -s "$XRAY_CONF" ]] && jq '.outbounds = [.outbounds[] | select(.tag != "residential-out")] | .routing.rules = [.routing.rules[] | select(.outboundTag != "residential-out")]' "$XRAY_CONF" > "${XRAY_CONF}.tmp" && mv "${XRAY_CONF}.tmp" "$XRAY_CONF" && reload_xray_service || true
            ok "住宅代理出口已关闭，恢复直连"
            ;;
        6) ipv6_strategy_menu ;;
        0|"") return 0 ;;
        *) warn "编号无效" ;;
    esac
}

ipv6_strategy_menu() {
    ensure_sub_meta
    unset IPV6_STRATEGY
    source "$SUB_META"
    local cur="${IPV6_STRATEGY:-}"
    if [[ -z "$cur" ]]; then
        if [[ -s "$NODES_JSON" ]] && jq -e 'type == "object" and length > 0' "$NODES_JSON" >/dev/null 2>&1; then
            cur="priority"
        else
            cur="off"
        fi
    fi
    local cur_label
    case "$cur" in
        priority) cur_label="IPv6 优先" ;;
        latency) cur_label="按延迟自动选择" ;;
        *) cur_label="关闭" ;;
    esac
    echo -e "\n${BLUE}--- IPv6 入口策略（当前: ${cur_label}）---${NC}"
    echo "  1. IPv6 优先（故障转移，IPv6 断了自动切 IPv4）"
    echo "  2. 按延迟自动选择（IPv4、IPv6 一起测速，谁快用谁）"
    echo "  3. 关闭 IPv6 入口（只用 IPv4 节点）"
    echo "  0. 返回"
    local choice=""
    read -rp "请选择 [0-3]: " choice
    local new_strategy=""
    case "$choice" in
        1) new_strategy="priority" ;;
        2) new_strategy="latency" ;;
        3) new_strategy="off" ;;
        *) return 0 ;;
    esac
    if [[ "$new_strategy" != "off" ]]; then
        local server_ipv6
        server_ipv6="$(ip -6 addr show scope global 2>/dev/null | awk '/inet6/ {split($2,a,"/"); print a[1]; exit}')"
        if [[ -z "$server_ipv6" ]]; then
            warn "本机没有公网 IPv6，无法开启 IPv6 入口，保持当前策略"
            return 0
        fi
    fi
    sed -i '/^IPV6_STRATEGY=/d' "$SUB_META"
    printf 'IPV6_STRATEGY=%s\n' "$new_strategy" >> "$SUB_META"
    IPV6_STRATEGY="$new_strategy"
    rebuild_subscription || { warn "订阅重建失败"; return 1; }
    case "$new_strategy" in
        priority) ok "IPv6 入口策略已设为 IPv6 优先，刷新订阅后在手动选择里选「故障转移」" ;;
        latency) ok "IPv6 入口策略已设为按延迟自动选择，刷新订阅后在手动选择里选「自动选择」" ;;
        off) ok "IPv6 入口已关闭，刷新订阅后只剩 IPv4 节点" ;;
    esac
}

# 只取仓库脚本开头几 KB 读版本号，不整份下载；查不到就静默，不耽误进菜单。
script_latest_version() {
    curl -fsS --max-time 3 -r 0-4095 "$SCRIPT_URL" 2>/dev/null \
        | sed -n 's/^SCRIPT_VERSION="\([0-9][0-9.]*\)".*/\1/p' \
        | head -n1
}

# $1 是否比 $2 新（本地版更新时不提醒“更新”，避免误报降级）
version_is_newer() {
    [[ -n "${1:-}" && "$1" != "$2" ]] || return 1
    [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | tail -n1)" == "$1" ]]
}

self_update() {
    if [[ "$SCRIPT_URL" == *"YOUR_USERNAME"* ]]; then
        warn "尚未设置 SCRIPT_URL，跳过脚本自更新"
        return 0
    fi
    local tmp_script; tmp_script="$(mktemp)"
    if curl -fsL --max-time 30 --retry 3 --retry-delay 2 "$SCRIPT_URL" -o "$tmp_script" && [[ $(wc -c < "$tmp_script") -gt 20000 ]] && bash -n "$tmp_script"; then
        if [[ -f "$SCRIPT_PATH" ]]; then cp -a "$SCRIPT_PATH" "${SCRIPT_PATH}.bak.$(date +%Y%m%d%H%M%S)"; fi
        install -m 755 "$tmp_script" "$SCRIPT_PATH"
        ok "脚本已更新；旧版本已备份"
        setup_short_command
        # 用新版脚本重新生成订阅，否则客户端刷新到的仍是旧模板
        # （如已删除的代理组还会留在 Clash 里）。当前进程是旧代码，
        # 必须调用落盘的新脚本来重建。
        if [[ -s "$NODES_JSON" ]] && jq -e 'type == "object" and length > 0' "$NODES_JSON" >/dev/null 2>&1; then
            if "$SCRIPT_PATH" --rebuild-sub >/dev/null 2>&1; then
                ok "订阅已按新版脚本重新生成，客户端刷新订阅后生效"
            else
                warn "订阅重新生成失败，客户端刷新到的可能仍是旧订阅"
            fi
        fi
    else
        warn "脚本更新失败：下载文件过小或语法检查未通过，旧版本未改动"
        rm -f "$tmp_script"
        return 1
    fi
    rm -f "$tmp_script"
}

setup_auto_update_cron() {
    install_self_copy
    systemctl enable --now cron >/dev/null 2>&1 || true
    local cur_cron; cur_cron="$(crontab -l 2>/dev/null || true)"
    {
        printf '%s\n' "$cur_cron" | grep -v "proxy-mgr --auto-update" || true
        echo "0 4 * * * ${SCRIPT_PATH} --auto-update >> ${LOG_FILE} 2>&1"
    } | crontab -
    ok "已设置每日 04:00 自动更新内核"
}

health_check() {
    local svc
    for svc in proxy-xray proxy-singbox proxy-sub; do
        if systemctl list-unit-files "${svc}.service" >/dev/null 2>&1 && [[ -f "/etc/systemd/system/${svc}.service" ]]; then
            if ! systemctl is-active --quiet "$svc"; then
                echo "[$(date '+%F %T')] ${svc} 未运行，正在重启" >> "$LOG_FILE"
                systemctl restart "$svc" >/dev/null 2>&1 || true
            fi
        fi
    done
}

setup_health_check_cron() {
    install_self_copy
    systemctl enable --now cron >/dev/null 2>&1 || true
    local cur_cron; cur_cron="$(crontab -l 2>/dev/null || true)"
    {
        printf '%s\n' "$cur_cron" | grep -v "proxy-mgr --health-check" || true
        echo "*/5 * * * * ${SCRIPT_PATH} --health-check >/dev/null 2>&1"
    } | crontab -
    ok "已设置健康检查：每 5 分钟检查服务，异常自动重启"
}

uninstall_proxy_manager() {
    echo -e "\n${RED}========== 卸载 Proxy Manager ==========${NC}"
    echo "1. 卸载管理脚本及代理服务，保留配置、节点和证书数据"
    echo "2. 完全卸载（同时删除配置、节点、订阅、证书及内核程序）"
    echo "0. 取消"
    local mode=""
    read -rp "请选择 [0-2]: " mode
    [[ "$mode" == "0" || -z "$mode" ]] && { info "已取消卸载"; return 0; }
    [[ "$mode" == "1" || "$mode" == "2" ]] || { warn "选择无效"; return 1; }
    echo -e "${YELLOW}警告：卸载后代理服务将停止，现有客户端节点将无法继续连接。${NC}"
    read -rp "再次确认请输入 UNINSTALL：" confirm
    [[ "$confirm" == "UNINSTALL" ]] || { info "确认不匹配，已取消"; return 0; }

    # 清理 Hy2 跳跃转发规则（只删指向本脚本 Hy2 端口的，避免误删其他程序规则）
    local hy2_port=""
    [[ -s "$NODES_JSON" ]] && hy2_port="$(jq -r '.[] | select(.type == "hysteria2") | .port' "$NODES_JSON" 2>/dev/null | head -n1)"
    if [[ "$hy2_port" =~ ^[0-9]+$ ]]; then
        local ipt old_rule
        for ipt in iptables ip6tables; do
            while read -r old_rule; do
                [[ -n "$old_rule" ]] && $ipt -t nat -D PREROUTING $old_rule 2>/dev/null || true
            done < <($ipt -t nat -S PREROUTING 2>/dev/null | sed -n 's/^-A PREROUTING //p' | grep -- '--dport' | grep -i 'REDIRECT' | grep -E -- "--to-ports ${hy2_port}($| )" || true)
        done
        netfilter-persistent save >/dev/null 2>&1 || true
    fi

    systemctl disable --now proxy-xray proxy-singbox proxy-sub proxy-argo >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/proxy-xray.service \
          /etc/systemd/system/proxy-singbox.service \
          /etc/systemd/system/proxy-sub.service \
          /etc/systemd/system/proxy-argo.service
    systemctl daemon-reload >/dev/null 2>&1 || true

    local current_cron
    current_cron="$(crontab -l 2>/dev/null || true)"
    printf '%s\n' "$current_cron" | grep -vE 'proxy-mgr --(auto-update|health-check)' | crontab - 2>/dev/null || true

    [[ -L /usr/local/bin/aa && "$(readlink -f /usr/local/bin/aa 2>/dev/null)" == "$SCRIPT_PATH" ]] && rm -f /usr/local/bin/aa
    rm -f "$SCRIPT_PATH"

    if [[ "$mode" == "2" ]]; then
        rm -rf "$WORK_DIR"
        rm -f "$XRAY_BIN" "$SB_BIN" /usr/local/bin/cloudflared \
              /etc/letsencrypt/renewal-hooks/deploy/restart-proxy-sub
        rm -rf "$XRAY_ASSET_DIR"
        rm -f "$LOG_FILE"
        info "已删除 Proxy Manager 配置、节点订阅、证书及 Xray/sing-box 程序。"
    else
        info "已保留 ${WORK_DIR} 中的配置、节点、订阅和证书数据。"
    fi
    warn "为避免误删其他程序规则，本脚本不会清空系统防火墙规则；如曾开放代理端口，请按需手动关闭。"
    ok "Proxy Manager 已卸载。"
    exit 0
}

migrate_subscription_service() {
    # 订阅服务程序已更新（访问日志）但运行中的还是旧进程时，重启一次加载新版
    if [[ -f /etc/systemd/system/proxy-sub.service && -s "$SUB_SERVER_PY" ]] \
        && grep -q "_access_log" "$SUB_SERVER_PY" \
        && [[ ! -f "${WORK_DIR}/.sub-access-log-enabled" ]]; then
        systemctl restart proxy-sub >/dev/null 2>&1 \
            && touch "${WORK_DIR}/.sub-access-log-enabled" \
            || warn "订阅服务重启失败，访问日志未生效，请检查 proxy-sub 服务"
    fi
    # 旧版把订阅 Token 和管理员 UUID 写在 ExecStart 参数里，
    # systemctl status / ps 都能看到。改成只传 sub.meta 路径，
    # 其余参数（证书等）原样保留；已迁移则不重启服务。
    local unit=/etc/systemd/system/proxy-sub.service
    [[ -f "$unit" && -s "$SUB_META" ]] || return 0
    source "$SUB_META"
    [[ -n "${SUB_TOKEN:-}" && -n "${SUB_PORT:-}" && -n "${ADMIN_SUB_UUID:-}" ]] || return 0
    # IP 订阅模式（无域名）链接是 http，服务却可能还带着旧自签名证书走 HTTPS，
    # 客户端按 http 更新会失败；无域名时把证书参数改成 none 并重启。
    if [[ -z "${SUB_DOMAIN:-}" ]] && grep -Eq 'self\.(crt|key)' "$unit"; then
        sed -i -E 's# [^ ]*self\.crt [^ ]*self\.key( |$)# none none\1#' "$unit"
        systemctl daemon-reload >/dev/null 2>&1 || true
        systemctl restart proxy-sub >/dev/null 2>&1 || warn "订阅服务重启失败，请检查 proxy-sub 服务"
    fi
    grep -Fq " ${SUB_TOKEN} ${ADMIN_SUB_UUID} " "$unit" || return 0
    sed -i "s| ${SUB_DIR} ${SUB_PORT} ${SUB_TOKEN} ${ADMIN_SUB_UUID} | ${SUB_DIR} ${SUB_META} |" "$unit"
    if grep -Fq " ${SUB_TOKEN} " "$unit"; then
        warn "订阅服务参数迁移未完成，Token 仍在启动参数里"
        return 0
    fi
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl restart proxy-sub >/dev/null 2>&1 || warn "订阅服务升级重启失败，请进入订阅管理重新配置并检查证书"
}

migrate_xray_outbounds_flat() {
    # Xray 26.12.22 移除了嵌套出站格式 settings.servers / settings.vnext，
    # 只认扁平 settings（address/port 直接放 settings 里）。旧配置不迁移
    # 更新内核时校验失败会回滚。扁平格式旧版也认，迁移后不影响现行版本。
    [[ -s "$XRAY_CONF" ]] || return 0
    command -v jq >/dev/null 2>&1 || return 0
    jq -e '[.outbounds[]? | select(.settings.servers or .settings.vnext)] | length > 0' "$XRAY_CONF" >/dev/null 2>&1 || return 0
    local tmp="${XRAY_CONF}.tmp"
    if jq '.outbounds |= map(
            if .settings.servers then
                . as $o | .settings = ({address: $o.settings.servers[0].address, port: $o.settings.servers[0].port}
                    + (if $o.settings.servers[0].users[0].user then {user: $o.settings.servers[0].users[0].user, pass: $o.settings.servers[0].users[0].pass} else {} end))
            elif .settings.vnext then
                . as $o | .settings = ({address: $o.settings.vnext[0].address, port: $o.settings.vnext[0].port,
                    id: $o.settings.vnext[0].users[0].id, encryption: ($o.settings.vnext[0].users[0].encryption // "none")}
                    + (if $o.settings.vnext[0].users[0].flow then {flow: $o.settings.vnext[0].users[0].flow} else {} end))
            else . end)' "$XRAY_CONF" > "$tmp" 2>/dev/null \
        && jq -e . "$tmp" >/dev/null 2>&1; then
        cp -f "$XRAY_CONF" "${XRAY_CONF}.bak"
        mv -f "$tmp" "$XRAY_CONF"
        if systemctl is-active --quiet proxy-xray 2>/dev/null; then
            if systemctl restart proxy-xray >/dev/null 2>&1; then
                ok "Xray 出站配置已迁移为新版扁平格式"
            else
                cp -f "${XRAY_CONF}.bak" "$XRAY_CONF"
                systemctl restart proxy-xray >/dev/null 2>&1 || true
                warn "Xray 出站格式迁移失败，已恢复原配置"
            fi
        fi
    else
        rm -f "$tmp"
    fi
}

migrate_xray_ipv6_listen() {
    # 旧版 Xray 入站只监听 0.0.0.0，订阅里的 IPv6 入口节点连不上。
    # 服务器有公网 IPv6 时，把直连入站改监听 ::（双栈，IPv4 不受影响），
    # Argo 的 127.0.0.1 入站不动；已迁移则不重启。
    [[ -s "$XRAY_CONF" ]] || return 0
    command -v jq >/dev/null 2>&1 || return 0
    ip -6 addr show scope global 2>/dev/null | grep -q 'inet6' || return 0
    jq -e '[.inbounds[]? | select(.listen == "0.0.0.0")] | length > 0' "$XRAY_CONF" >/dev/null 2>&1 || return 0
    local tmp="${XRAY_CONF}.tmp"
    if jq '(.inbounds[]? | select(.listen == "0.0.0.0") | .listen) = "::"' "$XRAY_CONF" > "$tmp" 2>/dev/null \
        && jq -e . "$tmp" >/dev/null 2>&1; then
        cp -f "$XRAY_CONF" "${XRAY_CONF}.bak"
        mv -f "$tmp" "$XRAY_CONF"
        if systemctl is-active --quiet proxy-xray 2>/dev/null; then
            if systemctl restart proxy-xray >/dev/null 2>&1; then
                ok "Xray 入站已改双栈监听，IPv6 入口节点可用"
            else
                cp -f "${XRAY_CONF}.bak" "$XRAY_CONF"
                systemctl restart proxy-xray >/dev/null 2>&1 || true
                warn "Xray 双栈监听迁移失败，已恢复原配置"
            fi
        fi
    else
        rm -f "$tmp"
    fi
}

migrate_argo_service() {
    # 旧版 ExecStart 用 $(cat argo.token) 展开 Token，
    # systemctl status 会把完整 Token 显示出来。改用 --token-file，
    # Token 只留在 600 权限的文件里；已迁移则不重启隧道。
    local unit=/etc/systemd/system/proxy-argo.service
    [[ -f "$unit" && -s "${WORK_DIR}/argo.token" ]] || return 0
    grep -q -- "--token-file" "$unit" && return 0
    command -v cloudflared >/dev/null 2>&1 || return 0
    cloudflared tunnel run --help 2>&1 | grep -q -- "--token-file" || return 0
    write_argo_service
    systemctl daemon-reload >/dev/null 2>&1 || true
    if systemctl is-active --quiet proxy-argo 2>/dev/null; then
        systemctl restart proxy-argo >/dev/null 2>&1 || warn "Argo 隧道迁移重启失败，请检查 proxy-argo 服务"
    fi
}

pause_back() {
    echo ""
    read -rp "按回车键返回主菜单..." _dummy || true
}

acquire_lock() {
    command -v flock >/dev/null 2>&1 || return 0
    mkdir -p "$WORK_DIR"
    exec 9>"${WORK_DIR}/.lock"
    if ! flock -n 9; then
        warn "已有另一个 Proxy Manager 正在运行（菜单或自动更新），本次退出，避免配置互相覆盖"
        return 1
    fi
}

main_menu() {
    check_root
    check_os
    detect_arch
    # --show-sub 只读、--health-check 只重启服务，不占锁；
    # 菜单与 --auto-update 会改配置，必须互斥（--rebuild-sub 是自更新子进程，父进程已持锁）
    if [[ "${1:-}" != "--show-sub" && "${1:-}" != "sub" && "${1:-}" != "--health-check" && "${1:-}" != "--rebuild-sub" ]]; then
        acquire_lock || exit 1
    fi
    install_self_copy
    install_deps
    migrate_subscription_service
    migrate_argo_service
    migrate_xray_outbounds_flat
    migrate_xray_ipv6_listen

    # 自更新后由新版脚本调用：只按当前节点重建订阅文件，不动节点配置。
    if [[ "${1:-}" == "--rebuild-sub" ]]; then
        if [[ -s "$NODES_JSON" ]] && jq -e 'type == "object" and length > 0' "$NODES_JSON" >/dev/null 2>&1; then
            rebuild_subscription
        fi
        exit 0
    fi

    # 直接查看订阅：proxy-mgr --show-sub（也支持 aa --show-sub）
    if [[ "${1:-}" == "--show-sub" || "${1:-}" == "sub" ]]; then
        view_subscription_links
        exit $?
    fi

    if [[ "${1:-}" == "--uninstall" ]]; then
        uninstall_proxy_manager
    fi

    if [[ "${1:-}" == "--health-check" ]]; then
        health_check
        exit 0
    fi

    if [[ "${1:-}" == "--auto-update" ]]; then
        if [[ -f "${WORK_DIR}/kernel.lock" ]]; then
            echo "[$(date '+%F %T')] 内核已锁定，跳过内核自动更新" >> "$LOG_FILE"
        else
            install_or_update_xray || echo "[$(date '+%F %T')] Xray 自动更新失败" >> "$LOG_FILE"
            install_or_update_singbox || echo "[$(date '+%F %T')] sing-box 自动更新失败" >> "$LOG_FILE"
        fi
        self_update || echo "[$(date '+%F %T')] 脚本自更新失败" >> "$LOG_FILE"
        exit 0
    fi

    # 脚本更新后首次进菜单，订阅文件还是旧模板生成的（如已删除的代理组
    # 还在 Clash 里）。版本标记不一致时按当前节点重建一次，不动节点配置。
    if [[ -s "$NODES_JSON" && -s "$SUB_META" ]] \
        && jq -e 'type == "object" and length > 0' "$NODES_JSON" >/dev/null 2>&1 \
        && ! grep -qx "SUB_TEMPLATE_VERSION=${SCRIPT_VERSION}" "$SUB_META"; then
        if rebuild_subscription; then
            ok "订阅已按当前脚本版本重新生成，客户端刷新订阅后生效"
        else
            warn "订阅重新生成失败，客户端刷新到的可能仍是旧订阅"
        fi
    fi

    # 进菜单时查一次管理脚本最新版，整个菜单过程复用，不反复请求仓库
    local script_latest=""
    script_latest="$(script_latest_version)"
    # 菜单信息栏的联网查询只在进菜单时查一次，循环重绘复用，避免每次返回主菜单都等网络
    local cached_ipv4 cached_ipv6 cached_location cached_xray_latest cached_sb_latest
    cached_ipv4="$(get_public_ip)"
    cached_ipv6="$(curl -6 -fsS --max-time 3 https://api64.ipify.org 2>/dev/null || echo 无)"
    cached_xray_latest="$(curl -fsS --max-time 3 https://api.github.com/repos/XTLS/Xray-core/releases/latest 2>/dev/null | jq -r '.tag_name // empty' | sed 's/^v//')"
    cached_sb_latest="$(curl -fsS --max-time 3 https://api.github.com/repos/SagerNet/sing-box/releases/latest 2>/dev/null | jq -r '.tag_name // empty' | sed 's/^v//')"
    cached_location="$(curl -fsS --max-time 3 'http://ip-api.com/json/?lang=zh-CN&fields=country,regionName,city' 2>/dev/null | jq -r '[.country,.regionName,.city] | map(select(. != "")) | join(" ")' 2>/dev/null)"

    while true; do
        clear 2>/dev/null || true
        local logo_pad=$(( ($(tput cols 2>/dev/null || echo 80) - 52) / 2 ))
        [[ $logo_pad -lt 0 ]] && logo_pad=0
        local logo_spaces
        logo_spaces="$(printf '%*s' "$logo_pad" '')"
        echo -e "${logo_spaces}[1;36m _        _____   __   __   _   _    ____      ___  ${NC}"
        echo -e "${logo_spaces}[1;35m| |      |  ___|  \ \ / /  | | | |  |  _ \    / _ \ ${NC}"
        echo -e "${logo_spaces}[1;33m| |      | |__     \ V /   | | | |  | |_) |  | | | |${NC}"
        echo -e "${logo_spaces}[1;32m| |      |  __|     | |    | | | |  |  _ <   | | | |${NC}"
        echo -e "${logo_spaces}[1;34m| |____  | |___     | |    | |_| |  | |_) |  | |_| |${NC}"
        echo -e "${logo_spaces}[1;31m|______  |_____|    |_|     \___/   |____/    \___/ ${NC}"
        echo -e "${BLUE}========================================================${NC}"
        echo -e "   Proxy Manager v${SCRIPT_VERSION} (UUID 订阅 + 多用户管理)$(version_is_newer "$script_latest" "$SCRIPT_VERSION" && echo -e "  ${BRIGHT_YELLOW}← 管理脚本有更新 v${script_latest}，菜单 9 更新${NC}")"
        echo -e "${BLUE}========================================================${NC}"
        echo -e "  1. 一键部署（6 协议 + 订阅生成）"
        echo -e "  2. 查看订阅链接 (HTTPS)"
        echo -e "  3. 分流和解锁检测"
        echo -e "  4. 添加用户（多人共用服务器时使用）"
        echo -e "  5. 删除用户/节点"
        echo -e "  6. 立即更新xray/sing-box内核"
        echo -e "  7. 开启 BBR/开启每日自动更新"
        echo -e "  8. 卸载脚本/代理服务"
        echo -e "  9. 仅更新管理脚本（保留节点和配置）"
        echo -e " 10. Argo 固定隧道/WS 备用节点"
        echo -e "  0. 退出"
        echo -e "${BLUE}========================================================${NC}"
        local xray_ver sb_ver xray_state sb_state os_name ipv4 ipv6
        xray_ver="$("$XRAY_BIN" version 2>/dev/null | head -1 | awk '{print $2}')"
        sb_ver="$("$SB_BIN" version 2>/dev/null | head -1 | awk '{print $3}')"
        xray_state="$(systemctl is-active proxy-xray 2>/dev/null || echo 未运行)"
        sb_state="$(systemctl is-active proxy-singbox 2>/dev/null || echo 未运行)"
        os_name="$(. /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-未知}")"
        ipv4="$cached_ipv4"
        ipv6="$cached_ipv6"
        local xray_latest="$cached_xray_latest" sb_latest="$cached_sb_latest" location="$cached_location"
        local cpu_load mem_used disk_used uptime_str bbr_state
        cpu_load="$(awk '{print $1}' /proc/loadavg 2>/dev/null)"
        mem_used="$(free -m 2>/dev/null | awk '/^Mem:/ {printf "%d/%dMB", $3, $2}')"
        disk_used="$(df -h / 2>/dev/null | awk 'NR==2 {printf "%s/%s (%s)", $3, $2, $5}')"
        uptime_str="$(uptime -p 2>/dev/null | sed 's/^up //')"
        bbr_state="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)"
        local xray_hint="" sb_hint=""
        [[ -n "$xray_ver" && -n "$xray_latest" && "$xray_ver" != "$xray_latest" ]] && xray_hint="  ${BRIGHT_YELLOW}← 有更新，菜单 6${NC}"
        [[ -n "$sb_ver" && -n "$sb_latest" && "$sb_ver" != "$sb_latest" ]] && sb_hint="  ${BRIGHT_YELLOW}← 有更新，菜单 6${NC}"
        echo -e "${GREEN}VPS 状态及信息:${NC}"
        echo -e "  负载: ${cpu_load}  内存: ${mem_used}  硬盘: ${disk_used}  运行时间: ${uptime_str}"
        echo -e "  Xray: ${xray_ver:-未安装} (${xray_state})${xray_latest:+  最新: ${xray_latest}}${xray_hint}"
        echo -e "  sing-box: ${sb_ver:-未安装} (${sb_state})${sb_latest:+  最新: ${sb_latest}}${sb_hint}"
        echo -e "  系统: ${os_name}  位置: ${location}"
        echo -e "  IPv4: ${ipv4}  IPv6: ${ipv6}  BBR: $([[ "$bbr_state" == "bbr" ]] && echo 已开启 || echo 未开启)"
        echo -e "${BLUE}========================================================${NC}"
        if [[ -s "$NODES_JSON" ]]; then
            local node_list
            node_list="$(jq -r 'to_entries[] | select(.value.base_tag == null) | "  \(.value.name)  端口 \(.value.port)\(if .value.ports then "  跳跃 " + .value.ports else "" end)"' "$NODES_JSON" 2>/dev/null)"
            if [[ -n "$node_list" ]]; then
                echo -e "${GREEN}当前节点:${NC}"
                echo "$node_list"
                ensure_sub_meta
                unset ARGO_DOMAIN SUB_DOMAIN
                source "$SUB_META" 2>/dev/null
                local sub_host base_url
                sub_host="${SUB_DOMAIN:-$ipv4}"
                if [[ -n "${ARGO_DOMAIN:-}" ]]; then
                    base_url="https://${ARGO_DOMAIN}"
                elif [[ -n "${SUB_DOMAIN:-}" ]]; then
                    base_url="https://$(format_uri_host "$sub_host"):${SUB_PORT}"
                else
                    base_url="http://$(format_uri_host "$sub_host"):${SUB_PORT}"
                fi
                echo -e "${GREEN}聚合订阅:${NC}"
                echo -e "  Clash: ${base_url}/********/clash.yaml（完整链接菜单 2 查看）"
                echo -e "  v2ray: ${base_url}/********/v2ray.txt"
                echo -e "${BLUE}========================================================${NC}"
            fi
        fi
        local choice=""
        read -rp "请选择操作 [0-10]: " choice || exit 0
        case "$choice" in
            1) deploy_all_protocols; [[ $? -ne 2 ]] && pause_back ;;
            2) view_subscription_links; pause_back ;;
            3) add_domain_routing; pause_back ;;
            4) add_extra_user; pause_back ;;
            5) delete_node; pause_back ;;
            6) install_or_update_xray || warn "Xray 更新失败，旧版未动"; install_or_update_singbox || warn "sing-box 更新失败，旧版未动"; pause_back ;;
            7)
                echo "1. 开启 BBR/开启每日自动更新"
                if [[ -f "${WORK_DIR}/kernel.lock" ]]; then echo "2. 解锁内核版本（当前已锁定，每日自动更新跳过内核）"; else echo "2. 锁定内核版本（每日自动更新跳过内核，手动菜单 6 仍可更新）"; fi
                echo "0. 返回"
                read -rp "请选择 [0-2，默认 1]: " bbr_choice
                case "${bbr_choice:-1}" in
                    1) enable_bbr; setup_auto_update_cron; setup_health_check_cron ;;
                    2) if [[ -f "${WORK_DIR}/kernel.lock" ]]; then rm -f "${WORK_DIR}/kernel.lock"; ok "内核已解锁"; else touch "${WORK_DIR}/kernel.lock"; ok "内核已锁定，每日自动更新将跳过内核"; fi ;;
                    0) ;;
                    *) warn "无效编号" ;;
                esac
                pause_back ;;
            8) uninstall_proxy_manager ;;
            9) self_update; pause_back ;;
            10)
                echo "1. 配置 Argo 隧道 + WS 备用节点（输 Token 后建节点）"
                echo "2. 删除 Argo（备用节点/隧道服务）"
                echo "3. 订阅走 Argo 隧道域名（可选，与备用节点独立）"
                echo "4. 返回"
                read -rp "请选择 [1-4]: " argo_choice
                case "$argo_choice" in
                    1) setup_argo_tunnel && add_xray_xhttp_argo; pause_back ;;
                    2) delete_argo; pause_back ;;
                    3) setup_argo_subscription_domain; pause_back ;;
                    4) ;;
                    *) warn "编号无效"; pause_back ;;
                esac
                ;;
            0) exit 0 ;;
            *) warn "请输入 0-10"; sleep 1 ;;
        esac
    done
}

main_menu "$@"
# === END OF SCRIPT ===
