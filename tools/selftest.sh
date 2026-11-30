#!/bin/bash
# ============================================================================
#  端到端自测：用 mock eportal 门户验证 campus-auth.sh
#  运行环境：Linux / macOS / Cygwin 的 bash + python3 + curl
#  用法: bash tools/selftest.sh
# ============================================================================
set -u

HERE=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT="$HERE/files/usr/bin/campus-auth.sh"
PY="${PYTHON:-python3}"
PORT="${PORT:-$((18000 + RANDOM % 2000))}"
BASE="http://127.0.0.1:$PORT"
WORK=$(mktemp -d 2>/dev/null || mktemp -d -t campus)
CONF="$WORK/test.conf"
LOG="$WORK/test.log"
PASS=0
FAIL=0

cleanup() {
    [ -n "${SRV_PID:-}" ] && kill "$SRV_PID" 2>/dev/null
    rm -rf "$WORK"
}
trap cleanup EXIT

ok()    { PASS=$((PASS + 1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
bad()   { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

stats() { curl -s "$BASE/stats"; }
field() { stats | "$PY" -c "import sys,json;print(json.load(sys.stdin).get('$1'))"; }
qval()  { stats | "$PY" -c "import sys,json;q=json.load(sys.stdin).get('last_query') or {};print(q.get('$1',''))"; }
reset_mock() { curl -s "$BASE/reset" >/dev/null; }

write_conf() { # $1=password  [$2=extra lines]
    cat >"$CONF" <<EOF
ENABLED=1
USERNAME='20240001'
PASSWORD='$1'
PORTAL_URL='$BASE/eportal/portal/login'
LOGOUT_URL='$BASE/eportal/portal/logout'
LOGIN_STYLE='eportal'
USER_ACCOUNT_TEMPLATE=',0,{user}'
ACCOUNT_SUFFIX=''
ISP=1
LOGIN_METHOD=1
JS_VERSION='4.2.1'
TERMINAL_TYPE=1
LANG='zh-cn'
CALLBACK='dr1003'
PAGE_INDEX=''
PORTAL_HOME='$BASE/'
WLAN_USER_IP='10.20.30.40'
WLAN_USER_MAC='000000000000'
WLAN_AC_IP=''
WLAN_AC_NAME=''
CHECK_URLS='$BASE/generate_204'
INTERVAL=2
TIMEOUT=4
POST_WAIT=1
MAX_FAILS=5
FAIL_BACKOFF=5
LOG_FILE='$LOG'
EOF
    [ $# -ge 2 ] && printf '%s\n' "$2" >>"$CONF"
    return 0
}

set_conf() { sed -i "s|^$1=.*|$1=$2|" "$CONF"; }

run_once() { sh "$SCRIPT" --once --conf "$CONF" >>"$WORK/out.txt" 2>&1; echo $?; }

echo "== 启动 mock eportal 门户 (端口 $PORT)"
"$PY" "$HERE/tools/mock_portal.py" "$PORT" >"$WORK/srv.log" 2>&1 &
SRV_PID=$!
for _ in $(seq 1 50); do
    grep -q READY "$WORK/srv.log" 2>/dev/null && break
    sleep 0.1
done
grep -q READY "$WORK/srv.log" || { echo "mock 启动失败"; cat "$WORK/srv.log"; exit 1; }

echo "== 语法检查"
check "sh -n 语法通过" "sh -n '$SCRIPT'"

echo "== T1 离线 -> eportal 登录成功，且参数与抓包一致"
reset_mock; write_conf 's3cret&p@ss'
rc=$(run_once)
check "退出码 0" "[ '$rc' = 0 ]"
check "门户已认证" "[ \"\$(field authed)\" = True ]"
check "只发了一次登录请求" "[ \"\$(field logins)\" = 1 ]"
check "callback=dr1003" "[ \"\$(qval callback)\" = dr1003 ]"
check "login_method=1" "[ \"\$(qval login_method)\" = 1 ]"
check "user_account=,0,20240001" "[ \"\$(qval user_account)\" = ',0,20240001' ]"
check "user_password 正确" "[ \"\$(qval user_password)\" = 's3cret&p@ss' ]"
check "wlan_user_ip 用配置值" "[ \"\$(qval wlan_user_ip)\" = 10.20.30.40 ]"
check "authex_enable=1" "[ \"\$(qval authex_enable)\" = 1 ]"
check "jsVersion=4.2.1" "[ \"\$(qval jsVersion)\" = 4.2.1 ]"
check "terminal_type=1" "[ \"\$(qval terminal_type)\" = 1 ]"
check "lang=zh-cn" "[ \"\$(qval lang)\" = zh-cn ]"
check "带 page_index 参数" "stats | grep -q page_index"
check "page_index 自动获取到 PI_ABC123" "[ \"\$(qval page_index)\" = PI_ABC123 ]"
check "日志记录认证成功" "grep -q '认证成功' '$LOG'"

echo "== T2 已在线 -> 不重复登录"
before=$(field logins)
rc=$(run_once)
after=$(field logins)
check "退出码 0" "[ '$rc' = 0 ]"
check "没有新增登录 ($before -> $after)" "[ '$before' = '$after' ]"

echo "== T3 日志里绝不出现密码"
check "日志中搜不到密码明文" "! grep -qF 's3cret&p@ss' '$LOG'"

echo "== T4 密码错误 -> 失败并显示门户口径"
reset_mock; write_conf 'wrong-pass'
rc=$(run_once)
check "退出码 1" "[ '$rc' = 1 ]"
check "门户未认证" "[ \"\$(field authed)\" = False ]"
check "日志给出 result=0" "grep -q 'result=0' '$LOG'"
check "日志带上门户 msg" "grep -q '账号或密码不正确' '$LOG'"

echo "== T5 wlan_user_ip 不匹配 -> 门户拒绝"
reset_mock; write_conf 's3cret&p@ss'
set_conf WLAN_USER_IP "'10.0.0.9'"
rc=$(run_once)
check "退出码 1" "[ '$rc' = 1 ]"
check "日志出现 IP 不匹配" "grep -q '用户IP不匹配' '$LOG'"

echo "== T6 运营商后缀 (@dx) + ISP=2"
reset_mock; write_conf 's3cret&p@ss'
set_conf ACCOUNT_SUFFIX "'@dx'"; set_conf ISP 2
rc=$(run_once)
check "退出码 0" "[ '$rc' = 0 ]"
check "user_account 带后缀" "[ \"\$(qval user_account)\" = ',0,20240001@dx' ]"
check "authex_enable=2" "[ \"\$(qval authex_enable)\" = 2 ]"

echo "== T7 raw 模式（粘贴抓包 URL + 占位符）"
reset_mock; write_conf 's3cret&p@ss'
cat >>"$CONF" <<EOF
LOGIN_STYLE='raw'
RAW_URL='$BASE/eportal/portal/login?callback=dr1009&login_method=1&user_account=,0,{user}&user_password={pass}&wlan_user_ip={ip}&authex_enable=1&jsVersion=4.2.1&terminal_type=1&lang=zh-cn&v=1'
EOF
rc=$(run_once)
check "退出码 0" "[ '$rc' = 0 ]"
check "门户已认证" "[ \"\$(field authed)\" = True ]"
check "callback 用 raw 里的 dr1009" "[ \"\$(qval callback)\" = dr1009 ]"
check "raw 里的 {pass} 被替换" "[ \"\$(qval user_password)\" = 's3cret&p@ss' ]"

echo "== T8 page_index 原样透传"
reset_mock; write_conf 's3cret&p@ss'
set_conf PAGE_INDEX "'AbCdEf1234567890'"
rc=$(run_once)
check "退出码 0" "[ '$rc' = 0 ]"
check "page_index 一致" "[ \"\$(qval page_index)\" = AbCdEf1234567890 ]"

echo "== T15 page_index 配置值优先于自动获取"
reset_mock; write_conf 's3cret&p@ss'
set_conf PAGE_INDEX "'MANUAL_999'"
rc=$(run_once)
check "退出码 0" "[ '$rc' = 0 ]"
check "page_index 用配置值" "[ \"\$(qval page_index)\" = MANUAL_999 ]"

echo "== T16 取不到 page_index 时也能降级登录"
reset_mock; write_conf 's3cret&p@ss'
set_conf PORTAL_HOME "'http://127.0.0.1:1/'"
rc=$(run_once)
check "退出码 0" "[ '$rc' = 0 ]"
check "page_index 为空" "[ \"\$(qval page_index)\" = '' ]"

echo "== T9 门户不可达"
reset_mock; write_conf 's3cret&p@ss'
set_conf PORTAL_URL "'http://127.0.0.1:1/eportal/portal/login'"
set_conf CHECK_URLS "'http://127.0.0.1:1/generate_204'"
rc=$(run_once)
check "退出码 1" "[ '$rc' = 1 ]"
check "日志说明失败" "grep -q '认证失败' '$LOG'"

echo "== T10 配置文件缺失"
rc=$(sh "$SCRIPT" --once --conf "$WORK/nope.conf" >>"$WORK/out.txt" 2>&1; echo $?)
check "退出码 2" "[ '$rc' = 2 ]"

echo "== T11 探测不到 IP 时给出明确提示"
if ! command -v ip >/dev/null 2>&1 && ! command -v ubus >/dev/null 2>&1; then
    reset_mock; write_conf 's3cret&p@ss'
    set_conf WLAN_USER_IP "''"
    rc=$(run_once)
    check "退出码 1" "[ '$rc' = 1 ]"
    check "提示写死 WLAN_USER_IP" "grep -q 'WLAN_USER_IP' '$LOG'"
else
    echo "  SKIP 本机有 ip/ubus，跳过探测失败用例"
fi

echo "== T12 注销"
reset_mock; write_conf 's3cret&p@ss'; run_once >/dev/null
check "注销前已认证" "[ \"\$(field authed)\" = True ]"
sh "$SCRIPT" --logout --conf "$CONF" >>"$WORK/out.txt" 2>&1
check "注销后未认证" "[ \"\$(field authed)\" = False ]"

echo "== T13 --status / --diag"
reset_mock; write_conf 's3cret&p@ss'
check "--status 正常退出" "sh '$SCRIPT' --status --conf '$CONF' >/dev/null 2>&1"
check "--diag 正常退出"   "sh '$SCRIPT' --diag   --conf '$CONF' >/dev/null 2>&1"
check "--diag 显示本机 IP" "sh '$SCRIPT' --diag --conf '$CONF' 2>/dev/null | grep -q '10.20.30.40'"
check "--diag 打码密码" "sh '$SCRIPT' --diag --conf '$CONF' 2>/dev/null | grep -q 'user_password=\\*\\*\\*'"
check "--diag 不泄露密码" "! sh '$SCRIPT' --diag --conf '$CONF' 2>/dev/null | grep -qF 's3cret&p@ss'"

echo "== T14 urlencode 不依赖任何外部命令（模拟精简 busybox 没有 od）"
ENC=$(sed -n '/^urlencode()/,/^}/p' "$SCRIPT")
got=$(PATH=/nonexistent /bin/sh -c "$ENC"'; urlencode ",0,13800000000 &x=1"')
check "纯 shell 编码结果正确" "[ \"\$got\" = '%2C0%2C13800000000%20%26x%3D1' ]"
got2=$(PATH=/nonexistent /bin/sh -c "$ENC"'; urlencode "plain-123_ok.go"')
check "安全字符原样输出" "[ \"\$got2\" = 'plain-123_ok.go' ]"

echo "== T15 JSONP/JSON 字段解析（真实门户返回格式）"
FN=$(sed -n '/^json_value()/,/^}/p' "$SCRIPT")
jv() { printf '%s' "$1" | /bin/sh -c "$FN"'; json_value "$1"' _ "$2"; }
check "认证成功: result" "[ \"\$(jv 'dr1003({\"result\":1,\"msg\":\"Portal协议认证成功！\"});' result)\" = 1 ]"
check "认证成功: msg 无多余引号" "[ \"\$(jv 'dr1003({\"result\":1,\"msg\":\"Portal协议认证成功！\"});' msg)\" = 'Portal协议认证成功！' ]"
check "失败: msg 带原因" "[ \"\$(jv 'dr1003({\"result\":0,\"msg\":\"账号或密码不正确\"});' msg)\" = '账号或密码不正确' ]"
check "另一种 callback 名" "[ \"\$(jv 'jsonpReturn({\"result\":1,\"msg\":\"ok\",\"list\":[{\"a\":1}]});' result)\" = 1 ]"
check "纯 JSON（无包裹）" "[ \"\$(jv '{\"result\":0,\"msg\":\"密码错误\"}' result)\" = 0 ]"

echo
echo "结果: $PASS 通过, $FAIL 失败"
[ "$FAIL" = 0 ] || { echo "---- 输出 ----"; cat "$WORK/out.txt"; exit 1; }
