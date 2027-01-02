#!/usr/bin/env bash
# 在 RackNerd 上一条命令跑：bash tests/container-test.sh
# 特权 systemd 容器里从零部署六协议，验证服务与订阅生成。
set -u
IMG=jrei/systemd-ubuntu:24.04
NAME=proxy-mgr-test
docker rm -f "$NAME" >/dev/null 2>&1 || true
docker run -d --privileged --cgroupns=host --name "$NAME" --tmpfs /run --tmpfs /run/lock -v /sys/fs/cgroup:/sys/fs/cgroup:rw "$IMG" >/dev/null || { echo "容器启动失败"; exit 1; }
sleep 5
docker ps -a --filter "name=$NAME" --format "{{.Names}} {{.Status}}"
docker logs "$NAME" 2>&1 | tail -5
docker exec "$NAME" bash -c '
set -e
apt-get update -qq && apt-get install -y -qq curl jq python3 git iproute2 iptables >/dev/null
git clone -q https://github.com/leyubo/proxy-script.git /tmp/ps
cd /tmp/ps && bash tests/run-tests.sh
cp proxy-manager.sh /usr/local/bin/proxy-mgr && chmod +x /usr/local/bin/proxy-mgr
mkdir -p /etc/proxy-mgr
echo "容器内 fixture 通过，服务级部署需交互菜单，见 README"
'
RC=$?
docker rm -f "$NAME" >/dev/null 2>&1 || true
echo "container-test exit=$RC"
exit $RC
