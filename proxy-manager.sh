#!/usr/bin/env bash
# ==============================================================================
# Proxy Manager v2.5 - sing-box & Xray 双内核全功能管理脚本 (生产增强版)
# 新增: 订阅 HTTPS | 多用户支持 | 智能分流 | 端口检测 | 节点删除
# 适用系统: Debian 11/12, Ubuntu 20.04/22.04/24.04 (amd64 / arm64)
# ==============================================================================

set -uo pipefail

SCRIPT_VERSION="2.5.1"
SCRIPT_PATH="/usr/local/bin/proxy-mgr"
SCRIPT_URL="https://raw.githubusercontent.com/YOUR_USERNAME/YOUR_REPO/main/proxy-manager.sh"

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
