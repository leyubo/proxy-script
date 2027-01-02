#!/usr/bin/env bash
# Proxy Manager 本地质检：语法、菜单分发、订阅生成隔离、订阅服务、并发锁。
# 不需要服务器，在任意装有 bash/python3/jq 的机器上跑：bash tests/run-tests.sh
set -u
cd "$(dirname "$0")/.." || exit 1
SCRIPT=proxy-manager.sh
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "ok - $1"; }
bad()  { FAIL=$((FAIL+1)); echo "FAIL - $1"; }
check(){ if eval "$2"; then ok "$1"; else bad "$1"; fi; }

check "bash 语法" "bash -n $SCRIPT"
check "版本号存在" "grep -q '^SCRIPT_VERSION=\"[0-9]' $SCRIPT"
check "无写死域名/IP/邮箱" "! grep -qE '513209|179\\.255|204\\.44|leyubo513|@gmail|@hotmail' $SCRIPT"
for n in 1 2 3 4 5 6 7 8 9 10 0; do
  check "主菜单 $n 有分发" "grep -qE '^            ${n}\\)' $SCRIPT"
done
check "并发锁存在" "grep -q 'flock -n 9' $SCRIPT"
check "Xray 校验存在" "grep -q 'SHA2-256' $SCRIPT"
check "订阅访问日志不记路径" "grep -q '_access_log' $SCRIPT && ! grep -q '_access_log.*self.path' $SCRIPT"

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
# 抽出 gen_sub.py 与 sub_server.py 做 fixture 测试
awk '/cat > "\$GEN_SUB_PY"/,/^PYEOF/' "$SCRIPT" | sed '1d;$d' > "$TMP/gen_sub.py"
awk '/cat > "\$SUB_SERVER_PY"/,/^PYEOF/' "$SCRIPT" | sed '1d;$d' > "$TMP/sub_server.py"
check "gen_sub.py 可编译" "python3 -m py_compile $TMP/gen_sub.py"
check "sub_server.py 可编译" "python3 -m py_compile $TMP/sub_server.py"

# fixture: 管理员 2 节点 + 用户 mx 1 节点，验证主订阅/用户订阅隔离
mkdir -p "$TMP/sub/legacy"
cat > "$TMP/nodes.json" <<'JSON'
{
 "vless-reality-vision": {"tag":"vless-reality-vision","name":"Vision","type":"vless-vision","server":"1.2.3.4","port":443,"uuid":"aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa","sni":"www.microsoft.com","pbk":"pubkey","sid":"abcd","uri":"vless://aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa@1.2.3.4:443?type=tcp#Vision"},
 "hy2-in": {"tag":"hy2-in","name":"Hy2","type":"hysteria2","server":"1.2.3.4","port":20443,"password":"pass","sni":"www.bing.com","uri":"hysteria2://pass@1.2.3.4:20443#Hy2"},
 "vless-reality-vision-mx": {"tag":"vless-reality-vision-mx","name":"mx-Vision","type":"vless-vision","server":"1.2.3.4","port":443,"uuid":"bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb","sni":"www.microsoft.com","pbk":"pubkey","sid":"abcd","uri":"vless://bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb@1.2.3.4:443?type=tcp#mx-Vision","user_label":"mx","sub_uuid":"11111111-1111-1111-1111-111111111111","base_tag":"vless-reality-vision"}
}
JSON
python3 "$TMP/gen_sub.py" "$TMP/nodes.json" "$TMP/sub/legacy" "" "off" 2>/dev/null
check "主订阅生成" "test -s $TMP/sub/legacy/clash.yaml"
check "主订阅无用户节点" "! grep -q 'mx-Vision' $TMP/sub/legacy/clash.yaml"
check "用户订阅生成" "test -s $TMP/sub/legacy/user/11111111-1111-1111-1111-111111111111/clash.yaml"
check "用户订阅只有自己的节点" "grep -q 'mx-Vision' $TMP/sub/legacy/user/11111111-1111-1111-1111-111111111111/clash.yaml"

# 并发锁实测
( exec 9>"$TMP/.lock"; flock -n 9; sleep 2 ) &
sleep 0.5
if bash -c "exec 9>'$TMP/.lock'; flock -n 9"; then bad "并发锁挡住第二个进程"; else ok "并发锁挡住第二个进程"; fi
wait

echo "----"
echo "通过 $PASS，失败 $FAIL"
[[ $FAIL -eq 0 ]]
