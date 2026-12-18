
正在加载更早的消息…
好像你没有在订阅连接中增加这个UUID这个功能，还有增加 删除节点 / 用户（同步撤销用户凭据），每个协议你的编号，不然输入那些英文字母太麻烦了
你提的这几个地方确实应该改。我检查了当前 v2.5.1 脚本，发现有三处需要完善：

1. UUID 与订阅链接
目前脚本已经为 VLESS、TUIC 等协议生成 UUID，但 UUID 是写在订阅文件里的节点认证信息，订阅链接本身使用的是统一的 SUB_TOKEN。

我建议改成：

每个用户自动生成独立的订阅访问 UUID（独立于节点认证 UUID）。

每个人的订阅链接都不同。

删除用户时，同时撤销节点认证凭据、订阅访问 UUID 和对应订阅文件。

其他用户的订阅不受影响。

这样比直接把节点认证 UUID 暴露在订阅 URL 中更合理。

2. 添加用户改成数字选择
目前添加用户时，需要输入 vless-reality-vision 这样的英文 tag，确实不方便。

建议改为：

请选择要添加用户的协议：

1. VLESS Reality Vision
2. VLESS gRPC Reality
3. Hysteria2
4. TUIC v5
0. 返回
选择数字后，再输入用户名称即可。

3. 删除节点 / 用户改成数字选择
不再要求输入英文 tag，改为自动列出所有节点和用户：

========== 节点 / 用户管理 ==========

1. VLESS Reality Vision（主节点）
2. VLESS Reality Vision（张三）
3. VLESS Reality Vision（李四）
4. Hysteria2（主节点）
5. TUIC v5（主节点）

0. 返回
选择编号后，显示删除确认。

删除主节点时，连同关联用户一起删除；删除单个用户时，只撤销该用户的 UUID/password，不影响其他人。

我只需要确认一个地方：

你说的“订阅连接中增加 UUID”，是不是指每个人拥有一个独立的订阅 UUID，形成不同的订阅链接，而不是把 VLESS 节点认证 UUID 直接放进订阅网址？

我建议采用前一种方式。

增加UUID可以随机生成或者自己输入
可以，我已经把这个功能加入脚本了，同时把你之前提到的数字编号管理也一起完善了。

v2.6.0 已完成语法及辅助程序检查
1. 添加用户时，订阅 UUID 可以自己选择
新增用户时会出现：

订阅 UUID 设置：

1. 随机生成 UUID（推荐）
2. 自己输入 UUID

请选择 [1-2，默认 1]:
选择 1：自动生成标准 UUID。

选择 2：输入自己设置的 UUID。

自动检查 UUID 格式和重复情况。

这里的订阅 UUID 与 VLESS、TUIC 等协议的节点认证 UUID 是两回事，节点认证凭据仍由脚本自动生成。

2. 每个人拥有独立订阅链接
例如：

张三：
https://你的域名:端口/公共Token/user/张三的UUID/clash.yaml

李四：
https://你的域名:端口/公共Token/user/李四的UUID/clash.yaml
所有人共用你的域名和证书，但每个人的完整订阅链接不同。

删除用户后，会删除其个人订阅文件，并撤销对应节点认证凭据。

3. 协议改成数字选择
编号

协议

1

VLESS Reality Vision

2

VLESS gRPC Reality

3

Hysteria2

4

TUIC v5

5

Shadowsocks 2022（暂不支持追加用户）

不再需要手动输入英文协议名称。

4. 删除节点 / 用户也改成数字选择
自动列出所有节点和用户，选择编号，再输入 y 确认。

删除主节点时，同时删除关联用户；删除单个用户时，只撤销该用户的凭据，不影响其他人。

下载 v2.6.0
proxy-manager-v2.6.0.sh

约 60 KB · Bash 脚本

可用
下载 v2.6.0 完整脚本

注意： 目前完成了 Bash 语法检查、Python 辅助程序语法检查和订阅文件生成测试，尚未在真实 VPS 上完成全协议部署及客户端连接测试。

建议先不要覆盖正在运行的旧脚本，先备份 /etc/proxy-mgr，再替换 GitHub 仓库里的 proxy-manager.sh。


proxy-manager-v2.6.0.sh




#!/usr/bin/env bash
# ==============================================================================
# Proxy Manager v2.5 - sing-box & Xray 双内核全功能管理脚本 (生产增强版)
# 新增: 订阅 HTTPS | 多用户支持 | 智能分流 | 端口检测 | 节点删除
# 适用系统: Debian 11/12, Ubuntu 20.04/22.04/24.04 (amd64 / arm64)
# ==============================================================================

set -uo pipefail

SCRIPT_VERSION="2.6.0"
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
BLUE='\033[0;36m'
NC='\033[0m'

log() {
    mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
    echo -e "[$(date '+%F %T')] $*" >> "$LOG_FILE" 2>/dev/null || true
}
info() { echo -e "${BLUE}[INFO]${NC} $*"; log "INFO: $*"; }
