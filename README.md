# Proxy Manager

sing-box & Xray 双内核代理管理脚本，一键部署 6 种主流协议，生成 Clash / v2ray 订阅链接。

## 支持协议

- VLESS Vision + REALITY
- VLESS gRPC + REALITY
- VLESS XHTTP + REALITY
- Hysteria2（支持端口跳跃）
- TUIC v5
- AnyTLS
- XHTTP over Cloudflare Argo 固定隧道（备用节点）

## 一键安装

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/leyubo/proxy-script/main/proxy-manager.sh)
```

安装后输入 `aa` 打开管理菜单。

## 功能

- 一键部署全部协议，端口可默认 / 随机 / 自定义
- 订阅链接：有域名走 HTTPS，无域名回车用 IP HTTP 订阅
- 多用户管理，每用户独立订阅
- 服务端分流：WARP 出口（OpenAI / Netflix），菜单 3 可检测流媒体 / ChatGPT 解锁并验证 WARP 分流；也可接入上游住宅代理出口（SOCKS5 链式转发）
- BBR 加速、每日自动更新、健康检查自动重启
- 菜单显示内核版本与更新提示、系统、服务器位置、IPv4/IPv6、BBR 状态、当前节点和聚合订阅链接（截图分享前请遮住订阅链接）

## 系统要求

Debian 11/12、Ubuntu 20.04/22.04/24.04，x86_64 / arm64，需要 root。

## 免责声明

本脚本仅供学习交流，请遵守当地法律法规。
