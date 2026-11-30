#!/bin/bash
# ============================================================================
#  循环模式 / 掉线重连验证：踢下线后，守护进程应在一个检测周期内自动重登
#  用法: bash tools/loopcheck.sh
# ============================================================================
set -u

HERE=$(cd "$(dirname "$0")/.." && pwd)
cd "$HERE" || exit 1
PY="${PYTHON:-python3}"
PORT="${PORT:-$((18000 + RANDOM % 2000))}"
BASE="http://127.0.0.1:$PORT"
LOG=$(mktemp -t campus-loop.XXXXXX)

cleanup() {
    [ -n "${LOOP:-}" ] && kill "$LOOP" 2>/dev/null
    [ -n "${SRV:-}" ] && kill "$SRV" 2>/dev/null
    rm -f "$LOG"
}
trap cleanup EXIT

authed() { curl -s "$BASE/stats" | "$PY" -c 'import sys,json;print(json.load(sys.stdin)["authed"])'; }
logins() { curl -s "$BASE/stats" | "$PY" -c 'import sys,json;print(json.load(sys.stdin)["logins"])'; }
successes() { grep -c '认证成功（eportal）' "$LOG" 2>/dev/null || true; }

"$PY" tools/mock_portal.py "$PORT" >/dev/null 2>&1 &
SRV=$!
for _ in $(seq 1 50); do
    curl -s "$BASE/stats" >/dev/null 2>&1 && break
    sleep 0.1
done
curl -s "$BASE/reset" >/dev/null

# 清掉上一次测试留下的失败计数/状态，避免影响本次
rm -f /tmp/campus-auth.fails /tmp/campus-auth.state

CONF=$(mktemp -t campus-loop-conf.XXXXXX)
cat >"$CONF" <<EOF
ENABLED=1
USERNAME='20240001'
PASSWORD='s3cret&p@ss'
PORTAL_URL='$BASE/eportal/portal/login'
LOGOUT_URL='$BASE/eportal/portal/logout'
LOGIN_STYLE='eportal'
WLAN_USER_IP='10.20.30.40'
PORTAL_HOME='$BASE/'
PAGE_INDEX=''
CHECK_URLS='$BASE/generate_204'
INTERVAL=2
TIMEOUT=4
POST_WAIT=1
LOG_FILE='$LOG'
EOF

sh files/usr/bin/campus-auth.sh --loop --conf "$CONF" >/dev/null 2>&1 &
LOOP=$!

for _ in $(seq 1 80); do S=$(successes); [ "${S:-0}" -ge 1 ] && break; sleep 0.5; done
sleep 3
echo "第一次认证: authed=$(authed) logins=$(logins)"

P1=$(logins)
curl -s "$BASE/kick" >/dev/null
sleep 0.3
echo "已踢下线: authed=$(authed)"
for _ in $(seq 1 60); do [ "$(authed)" = "True" ] && break; sleep 0.5; done
sleep 1

P2=$(logins)
echo "重连后: authed=$(authed) logins=$P2 (之前 $P1)"
if [ "$P2" -gt "$P1" ]; then
    echo "==> 掉线后确实重新登录 ✔"
    RESULT=0
else
    echo "==> 没有重新登录 ✘"
    RESULT=1
fi

echo "---- 日志 ----"
cat "$LOG"
rm -f "$CONF"
exit $RESULT
