# Proxy Manager

sing-box & Xray 双内核代理管理脚本，一键部署 6 种主流协议，生成 Clash / v2ray 订阅链接。菜单化操作，部署、改端口、加用户、更新内核都在菜单里完成。

One-click sing-box & Xray proxy manager for VPS: VLESS Vision/gRPC/XHTTP + REALITY, Hysteria2 with port hopping, TUIC v5, AnyTLS, plus a Cloudflare Argo fallback node. Generates Clash / v2ray subscriptions with IPv6-entry nodes and failover groups.

## 一键安装

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/leyubo/proxy-script/main/proxy-manager.sh)
```

安装后输入 `aa` 打开管理菜单。当前版本 v2.8.28，菜单内会自动提示脚本与内核更新。

## 支持协议

- VLESS Vision + REALITY
- VLESS gRPC + REALITY
- VLESS XHTTP + REALITY
- Hysteria2（支持端口跳跃）
- TUIC v5
- AnyTLS
- WS over Cloudflare Argo 固定隧道（备用节点）

## 功能

- 一键部署全部协议，端口逐个设置（回车随机或输入指定端口），也可只给 Hysteria2 设置跳跃端口区间、或只更改某一个已部署协议的端口（其他协议不重跑，冲突时会提示重输）
- 订阅链接：有域名走 HTTPS，无域名回车用 IP HTTP 订阅
- 多用户管理，每用户独立订阅
- 服务端分流：WARP 出口（OpenAI / Netflix），菜单 3 可检测流媒体 / ChatGPT 解锁并验证 WARP 分流；也可接入上游住宅代理出口（SOCKS5 链式转发）
- BBR 加速、每日自动更新、健康检查自动重启
- 菜单显示 VPS 状态（负载 / 内存 / 硬盘 / 运行时间）、内核版本与更新提示、系统、服务器位置、IPv4/IPv6、BBR 状态、当前节点和遮罩后的聚合订阅链接（完整链接在菜单 2 查看，截图不泄露）；管理脚本有新版时，菜单标题旁以加粗亮黄色提醒，选菜单 9 更新
- Clash 代理组：自动选择 / 负载均衡 / 手动选择（服务器有公网 IPv6 时另有 IPv6自动选择 / 故障转移），广告域名直接拦截；规则走手动选择，开启 IPv6 优先时在手动选择里选“故障转移”，其余情况选“自动选择”，切网后自动重测换节点
- IPv6 入口策略（菜单 3 → 6）：一键部署默认只生成 IPv4 节点；开启后订阅多一份 `IPv6-` 前缀的直连节点（入站双栈监听），可选 IPv6 优先（故障转移，接入网无 IPv6 时自动切 IPv4）或按延迟自动选择（IPv4、IPv6 一起测速）；无公网 IPv6 的 VPS 不能开启
- 脚本更新后自动重建订阅文件，刷新 Clash 即可生效
- 内核更新安全：Xray 下载核对官方 SHA2-256 校验，sing-box 核对包内版本；更新后验活，起不来自动回滚旧版；菜单 7 可锁定内核版本，每日自动更新跳过内核
- 并发锁：菜单与每日自动更新互斥，两个终端同时操作不会互相覆盖配置
- 一键部署逐协议报成败，失败点名并给日志查看命令；订阅访问日志只记时间/来源 IP/文件名/状态码，不记订阅 UUID
- 主订阅只含管理员节点，用户节点只进各自订阅；添加全部协议、按用户分组删除
- 质检：`tests/run-tests.sh` 24 项 fixture 测试（GitHub Actions 每次推送自动跑），`tests/container-test.sh` 在 systemd 容器里验证
- Argo 隧道 Token 与订阅 Token 只保存在服务器本地文件中，不出现在进程参数里

## 系统要求

Debian 11/12、Ubuntu 20.04/22.04/24.04，x86_64 / arm64，需要 root。

## 免责声明

本脚本仅供学习交流，请遵守当地法律法规。
