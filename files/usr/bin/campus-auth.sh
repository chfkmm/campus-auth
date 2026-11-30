#!/bin/sh
# ============================================================================
#  campus-auth.sh — 校园网门户自动认证 / 断线重连
#
#  适配: Dr.COM(城市热点) 4.x eportal 接口
#        GET http://10.10.11.11:801/eportal/portal/login?callback=dr1003&...
#        返回 JSONP: dr1003({"result":1,...})
#  平台: ImmortalWrt / OpenWrt (busybox ash)，也兼容普通 Linux 的 dash/bash
#
#  用法:
#    campus-auth.sh --once     检测一次，必要时认证一次（适合 cron）
#    campus-auth.sh --loop     常驻循环（procd 服务用）
#    campus-auth.sh --status   查看当前状态与最近日志
#    campus-auth.sh --diag     诊断：探针、本机校园网 IP、将要发送的登录请求
#    campus-auth.sh --logout   主动注销（调试用）
#    campus-auth.sh --version
#    通用参数: --conf <文件>   指定配置文件（默认 /etc/campus-auth.conf）
#
#  退出码: 0 已在线或认证成功 / 1 认证失败 / 2 配置或环境错误
# ============================================================================

VERSION="2.0.3"
CONF="${CAMPUS_AUTH_CONF:-/etc/campus-auth.conf}"
MODE="once"
QUIET=0

# ---------------------------- 默认配置（可被配置文件覆盖） -------------------
ENABLED=1
USERNAME=""
PASSWORD=""

# eportal 登录接口（真实抓包里的地址）
PORTAL_URL="http://10.10.11.11:801/eportal/portal/login"
LOGOUT_URL="http://10.10.11.11:801/eportal/portal/logout"

# 登录方式: eportal(默认) | raw(自定义完整 URL)
LOGIN_STYLE="eportal"

# 账号拼接模板: Dr.COM 要求 ",0,账号" 这种前缀形式
USER_ACCOUNT_TEMPLATE=",0,{user}"
ACCOUNT_SUFFIX=""
ISP=1                    # 对应抓包里的 authex_enable（1=校园用户）
LOGIN_METHOD=1
JS_VERSION="4.2.1"
TERMINAL_TYPE=1
LANG="zh-cn"
CALLBACK="dr1003"
# 门户页面实例号。空 = 自动从门户首页跳转里提取；自动取不到时手填抓包里的值
PAGE_INDEX=""
# 门户首页（用于取 page_index + 建立会话 cookie），注意是 80 端口
PORTAL_HOME="http://10.10.11.11/"

# 本机在校园网的 IP（wlan_user_ip）。留空 = 自动探测出口 IP
WLAN_USER_IP=""
WLAN_USER_MAC="000000000000"
WLAN_AC_IP=""
WLAN_AC_NAME=""

# LOGIN_STYLE=raw 时使用：完整 URL 或查询串，支持 {user}/{pass}/{ip} 占位
RAW_URL=""

# 在线检测探针：任一返回 204 即认为在线
CHECK_URLS="http://connect.rom.miui.com/generate_204 http://www.gstatic.com/generate_204 http://cp.cloudflare.com/generate_204 http://detectportal.firefox.com/success.txt http://captive.apple.com/hotspot-detect.html"

INTERVAL=60
TIMEOUT=8
POST_WAIT=3
MAX_FAILS=5
FAIL_BACKOFF=1800
LOG_FILE="/var/log/campus-auth.log"
MAX_LOG_BYTES=262144
UA="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/158.0.0.0 Safari/537.36"

# ---------------------------- 内部变量 --------------------------------------
TMP=""
CODE="000"
HTTP_CLIENT=""
DETECTED_IP=""
IP_METHOD=""
STATE_FILE="/tmp/campus-auth.state"
FAIL_FILE="/tmp/campus-auth.fails"

# ---------------------------- 基础函数 --------------------------------------
_log_line() {
    if [ -n "$LOG_FILE" ]; then
        mkdir -p "${LOG_FILE%/*}" 2>/dev/null
        printf '%s\n' "$1" >>"$LOG_FILE" 2>/dev/null && return 0
    fi
    printf '%s\n' "$1" >>/tmp/campus-auth.log 2>/dev/null
    return 0
}

log() { # $1=级别 $2=内容
    _msg="$(date '+%Y-%m-%d %H:%M:%S') [$1] $2"
    _log_line "$_msg"
    [ "$QUIET" = "1" ] || printf '%s\n' "$_msg" >&2
}

die() { log ERROR "$1"; exit 2; }

rotate_log() {
    [ -f "$LOG_FILE" ] || return 0
    _sz=$(wc -c <"$LOG_FILE" 2>/dev/null | tr -d ' ')
    case "$_sz" in ''|*[!0-9]*) return 0 ;; esac
    if [ "$_sz" -gt "$MAX_LOG_BYTES" ]; then
        tail -c $((MAX_LOG_BYTES / 2)) "$LOG_FILE" >"$LOG_FILE.tmp" 2>/dev/null &&
            mv "$LOG_FILE.tmp" "$LOG_FILE" 2>/dev/null
    fi
    return 0
}

# URL 编码：纯 shell 实现，不依赖 od / printf 的字符码转换
# （ImmortalWrt 精简 busybox 常常没有 od，之前就栽在这）
urlencode() {
    _s=$1
    case "$_s" in
        *[!a-zA-Z0-9.~_-]*) : ;;
        *) printf '%s' "$_s"; return 0 ;;
    esac
    _out=""
    while [ -n "$_s" ]; do
        _c=${_s%"${_s#?}"}
        _s=${_s#?}
        case "$_c" in
            [a-zA-Z0-9.~_-]) _out="$_out$_c" ;;
            ' ')  _out="$_out%20" ;;
            '!')  _out="$_out%21" ;;
            '"')  _out="$_out%22" ;;
            '#')  _out="$_out%23" ;;
            '$')  _out="$_out%24" ;;
            '%')  _out="$_out%25" ;;
            '&')  _out="$_out%26" ;;
            "'")  _out="$_out%27" ;;
            '(')  _out="$_out%28" ;;
            ')')  _out="$_out%29" ;;
            '*')  _out="$_out%2A" ;;
            '+')  _out="$_out%2B" ;;
            ',')  _out="$_out%2C" ;;
            '/')  _out="$_out%2F" ;;
            ':')  _out="$_out%3A" ;;
            ';')  _out="$_out%3B" ;;
            '=')  _out="$_out%3D" ;;
            '?')  _out="$_out%3F" ;;
            '@')  _out="$_out%40" ;;
            '[')  _out="$_out%5B" ;;
            '\\') _out="$_out%5C" ;;
            ']')  _out="$_out%5D" ;;
            '^')  _out="$_out%5E" ;;
            '`')  _out="$_out%60" ;;
            '{')  _out="$_out%7B" ;;
            '|')  _out="$_out%7C" ;;
            '}')  _out="$_out%7D" ;;
            *)    _out="$_out$_c" ;;   # 其他字节（如中文）原样保留
        esac
    done
    printf '%s' "$_out"
}

snippet() {
    [ -s "$1" ] || return 0
    head -c 240 "$1" 2>/dev/null | tr '\n\r\t' '   ' | tr -s ' '
}

# 从 JSONP/JSON 响应里取字段（result / msg / ret_code ...）
json_value() { # stdin: 响应体  $1: 字段名
    tr -d '\r\n' |
        sed -e 's/^[^(]*(//' -e 's/)[[:space:]]*;*[[:space:]]*$//' |
        tr ',' '\n' |
        grep -m1 "\"$1\"" 2>/dev/null |
        sed 's/^[^:]*:[[:space:]]*//; s/^"//; s/[][{}"[:space:];]*$//; s/[{}]//g'
}

portal_host() {
    printf '%s' "$1" | sed -n 's|^[a-zA-Z][a-zA-Z0-9+.-]*://\([^/:]*\).*|\1|p'
}

url_scheme_host() {
    printf '%s' "$1" | sed -n 's|^\([a-zA-Z][a-zA-Z0-9+.-]*://[^/]*\).*|\1|p'
}

set_state() {
    _prev=$(cat "$STATE_FILE" 2>/dev/null)
    printf '%s\n' "$1" >"$STATE_FILE" 2>/dev/null
    if [ "$_prev" != "$1" ]; then
        case "$1" in
            online) log INFO "网络已恢复在线" ;;
            *)      log WARN "检测到未认证（离线）" ;;
        esac
    fi
    return 0
}

bump_fail() {
    _n=$(cat "$FAIL_FILE" 2>/dev/null)
    case "$_n" in ''|*[!0-9]*) _n=0 ;; esac
    _n=$((_n + 1))
    printf '%s\n' "$_n" >"$FAIL_FILE" 2>/dev/null
    printf '%s' "$_n"
}

reset_fails() { printf '0\n' >"$FAIL_FILE" 2>/dev/null; return 0; }

fails_now() {
    _n=$(cat "$FAIL_FILE" 2>/dev/null)
    case "$_n" in ''|*[!0-9]*) _n=0 ;; esac
    printf '%s' "$_n"
}

# ---------------------------- HTTP 客户端 -----------------------------------
http_init() {
    if [ -n "${CAMPUS_AUTH_HTTP:-}" ] && command -v "$CAMPUS_AUTH_HTTP" >/dev/null 2>&1; then
        HTTP_CLIENT="$CAMPUS_AUTH_HTTP"
        return 0
    fi
    if command -v curl >/dev/null 2>&1; then
        HTTP_CLIENT="curl"
    elif command -v uclient-fetch >/dev/null 2>&1; then
        HTTP_CLIENT="uclient-fetch"
    elif command -v wget >/dev/null 2>&1; then
        HTTP_CLIENT="wget"
    else
        die "找不到 curl / uclient-fetch / wget，无法发送请求"
    fi
}

http_fetch() { # $1=url $2=输出文件 -> CODE
    : >"$2" 2>/dev/null
    case "$HTTP_CLIENT" in
        curl)
            CODE=$(curl -sS -m "$TIMEOUT" -A "$UA" -e "$(url_scheme_host "$PORTAL_URL")/" \
                -c "$TMP/cookies" -b "$TMP/cookies" \
                -o "$2" -w '%{http_code}' "$1" 2>/dev/null)
            [ -n "$CODE" ] || CODE="000"
            ;;
        *)
            if "$HTTP_CLIENT" -q -T "$TIMEOUT" -O "$2" "$1" >/dev/null 2>&1; then
                CODE="200"
            else
                CODE="000"
            fi
            ;;
    esac
}

# ---------------------------- 在线检测 --------------------------------------
online_check() {
    for _u in $CHECK_URLS; do
        http_fetch "$_u" "$TMP/probe"
        [ "$CODE" = "204" ] && return 0
        if [ "$CODE" = "200" ] && [ -s "$TMP/probe" ]; then
            case "$_u" in
                *hotspot-detect*|*success.txt*) grep -qi 'success' "$TMP/probe" 2>/dev/null && return 0 ;;
            esac
        fi
        if [ "$CODE" = "200" ] && [ ! -s "$TMP/probe" ] && [ "$HTTP_CLIENT" = "curl" ]; then
            return 0
        fi
    done
    return 1
}

# ---------------------------- 本机校园网 IP ---------------------------------
# 结果放到 DETECTED_IP / IP_METHOD
detect_ip() {
    DETECTED_IP=""
    IP_METHOD=""
    _host=$(portal_host "$PORTAL_URL")
    [ -n "$_host" ] || return 1

    if [ -n "$WLAN_USER_IP" ]; then
        DETECTED_IP="$WLAN_USER_IP"
        IP_METHOD="配置文件"
        return 0
    fi

    if command -v ip >/dev/null 2>&1; then
        _ip=$(ip route get "$_host" 2>/dev/null | sed -n 's/.* src \([0-9][0-9.]*\).*/\1/p' | head -n 1)
        if [ -n "$_ip" ]; then
            DETECTED_IP="$_ip"; IP_METHOD="ip route get"
            return 0
        fi
        _dev=$(ip route 2>/dev/null | awk '$1=="default"{print $5; exit}')
        if [ -n "$_dev" ]; then
            _ip=$(ip -4 addr show dev "$_dev" 2>/dev/null | sed -n 's/.*inet \([0-9][0-9.]*\)\/.*/\1/p' | head -n 1)
            if [ -n "$_ip" ]; then
                DETECTED_IP="$_ip"; IP_METHOD="ip addr $(_dev)"
                return 0
            fi
        fi
    fi

    if command -v ubus >/dev/null 2>&1 && command -v jsonfilter >/dev/null 2>&1; then
        _ip=$(ubus call network.interface.wan status 2>/dev/null | jsonfilter -e '@["ipv4-address"][0].address' 2>/dev/null)
        case "$_ip" in
            ''|null) ;;
            *) DETECTED_IP="$_ip"; IP_METHOD="ubus wan"; return 0 ;;
        esac
    fi

    _dev=$(route -n 2>/dev/null | awk '$1=="0.0.0.0" && $2!="0.0.0.0"{print $NF; exit}')
    if [ -n "$_dev" ]; then
        _ip=$(ifconfig "$_dev" 2>/dev/null |
            sed -n 's/.*inet addr:\([0-9][0-9.]*\).*/\1/p; s/.*inet \([0-9][0-9.]*\) .*/\1/p' | head -n 1)
        if [ -n "$_ip" ]; then
            DETECTED_IP="$_ip"; IP_METHOD="ifconfig $_dev"
            return 0
        fi
    fi
    return 1
}

# ---------------------------- 构造登录请求 ----------------------------------
build_account() {
    _t="$USER_ACCOUNT_TEMPLATE"
    _esc=$(printf '%s' "$USERNAME" | sed 's/[\\&|]/\\&/g')
    case "$_t" in
        *"{user}"*) _t=$(printf '%s' "$_t" | sed "s|{user}|$_esc|") ;;
    esac
    printf '%s%s' "$_t" "$ACCOUNT_SUFFIX"
}

# 取 page_index：配置 > 门户首页跳转里的参数 > 门户首页 HTML 里的参数
# 门户用它找"你账号对应的套餐组"，缺了就会报「请先配置注册套餐组ID」
discover_page_index() {
    [ -n "$PAGE_INDEX" ] && { printf '%s' "$PAGE_INDEX"; return 0; }
    [ "$HTTP_CLIENT" = "curl" ] || return 1
    [ -n "$PORTAL_HOME" ] || return 1

    : >"$TMP/hdr"
    curl -sS -m "$TIMEOUT" -A "$UA" -c "$TMP/cookies" -b "$TMP/cookies" \
        -D "$TMP/hdr" -o "$TMP/home" "$PORTAL_HOME" >/dev/null 2>&1

    _loc=$(sed -n 's/^[Ll]ocation:[[:space:]]*//p' "$TMP/hdr" 2>/dev/null | tr -d '\r' | tail -n 1)
    _pi=$(printf '%s' "$_loc" | sed -n 's/.*[?&]page_index=\([^&#]*\).*/\1/p')
    if [ -z "$_pi" ] && [ -s "$TMP/home" ]; then
        _pi=$(grep -o "page_index=[^&\"' ]*" "$TMP/home" 2>/dev/null | head -n 1 | sed 's/^page_index=//')
    fi
    [ -n "$_pi" ] && { printf '%s' "$_pi"; return 0; }
    return 1
}

build_eportal_url() { # $1=ip [$2=page_index]
    _ip="$1"
    _page_index="${2:-$PAGE_INDEX}"
    _acct=$(build_account)
    _qs="callback=${CALLBACK}&login_method=${LOGIN_METHOD}"
    _qs="${_qs}&user_account=$(urlencode "$_acct")"
    _qs="${_qs}&user_password=$(urlencode "$PASSWORD")"
    _qs="${_qs}&wlan_user_ip=${_ip}&wlan_user_ipv6="
    _qs="${_qs}&wlan_user_mac=${WLAN_USER_MAC}&wlan_ac_ip=${WLAN_AC_IP}&wlan_ac_name=$(urlencode "$WLAN_AC_NAME")"
    _qs="${_qs}&page_index=$(urlencode "$_page_index")"
    _qs="${_qs}&authex_enable=${ISP}&jsVersion=${JS_VERSION}&terminal_type=${TERMINAL_TYPE}"
    _qs="${_qs}&lang=${LANG}&v=$(date +%s)&lang=zh"
    case "$PORTAL_URL" in
        *\?*) printf '%s&%s' "$PORTAL_URL" "$_qs" ;;
        *)    printf '%s?%s' "$PORTAL_URL" "$_qs" ;;
    esac
}

# ---------------------------- 登录动作 --------------------------------------
login_eportal() {
    if ! detect_ip; then
        log ERROR "无法自动确定本机在校园网的 IP(wlan_user_ip)；请在 $CONF 里写死 WLAN_USER_IP"
        return 1
    fi
    _pi=$(discover_page_index) || _pi=""
    _url=$(build_eportal_url "$DETECTED_IP" "$_pi")
    log INFO "提交 eportal 登录: ip=$DETECTED_IP (来源: $IP_METHOD) 账号=$(build_account) page_index=${_pi:-空}"
    http_fetch "$_url" "$TMP/resp"

    _r=$(json_value result <"$TMP/resp")
    _m=$(json_value msg <"$TMP/resp")
    log INFO "门户响应: HTTP $CODE result=${_r:-?} msg=${_m:-无}"

    case "$_r" in
        1|ok|true)
            sleep "$POST_WAIT"
            if online_check; then
                log INFO "认证成功（eportal）"
            else
                log WARN "门户返回成功，但探针仍显示离线（可能探针被学校拦截）；如确实能上网可忽略"
            fi
            return 0
            ;;
        "")
            log ERROR "门户返回无法解析: $(snippet "$TMP/resp")"
            return 1
            ;;
        *)
            log ERROR "认证被拒绝 (result=$_r): ${_m:-门户未给出原因}"
            return 1
            ;;
    esac
}

login_raw() {
    [ -n "$RAW_URL" ] || { log ERROR "LOGIN_STYLE=raw 但没有配置 RAW_URL"; return 1; }
    detect_ip >/dev/null 2>&1 || true
    _u=$(urlencode "$USERNAME")
    _p=$(urlencode "$PASSWORD")
    _ip="${DETECTED_IP:-$WLAN_USER_IP}"
    _uesc=$(printf '%s' "$_u" | sed 's/[\\&|]/\\&/g')
    _pesc=$(printf '%s' "$_p" | sed 's/[\\&|]/\\&/g')
    _url=$(printf '%s' "$RAW_URL" |
        sed -e "s|{user}|$_uesc|g" -e "s|{pass}|$_pesc|g" -e "s|{ip}|$_ip|g")
    case "$_url" in
        http://*|https://*) : ;;
        *) _url="$(url_scheme_host "$PORTAL_URL")$_url" ;;
    esac
    log INFO "提交自定义请求: $(printf '%s' "$_url" | sed 's/user_password=[^&]*/user_password=***/')"
    http_fetch "$_url" "$TMP/resp"
    _r=$(json_value result <"$TMP/resp")
    log INFO "门户响应: HTTP $CODE result=${_r:-?} $(snippet "$TMP/resp")"
    case "$_r" in
        1|ok|true) sleep "$POST_WAIT"; online_check && log INFO "认证成功（raw）"; return 0 ;;
        "") log ERROR "无法解析门户响应"; return 1 ;;
        *)  log ERROR "认证被拒绝 (result=$_r)"; return 1 ;;
    esac
}

attempt_login() {
    case "$LOGIN_STYLE" in
        eportal) login_eportal ;;
        raw)     login_raw ;;
        auto)
            if login_eportal; then return 0; fi
            [ -n "$RAW_URL" ] || return 1
            log INFO "eportal 失败，改用 RAW_URL 再试"
            login_raw
            ;;
        *) log ERROR "未知 LOGIN_STYLE=$LOGIN_STYLE"; return 1 ;;
    esac
}

# ---------------------------- 注销 ------------------------------------------
do_logout() {
    detect_ip >/dev/null 2>&1 || true
    _ip="${DETECTED_IP:-$WLAN_USER_IP}"
    [ -n "$_ip" ] || { log ERROR "无法确定 wlan_user_ip"; return 2; }
    _acct=$(build_account)
    _qs="callback=dr1004&login_method=${LOGIN_METHOD}&user_account=$(urlencode "$_acct")"
    _qs="${_qs}&wlan_user_ip=${_ip}&wlan_user_mac=${WLAN_USER_MAC}&wlan_ac_ip=${WLAN_AC_IP}"
    _qs="${_qs}&wlan_ac_name=$(urlencode "$WLAN_AC_NAME")&jsVersion=${JS_VERSION}&v=$(date +%s)"
    case "$LOGOUT_URL" in
        *\?*) _url="$LOGOUT_URL&$_qs" ;;
        *)    _url="$LOGOUT_URL?$_qs" ;;
    esac
    http_fetch "$_url" "$TMP/resp"
    log INFO "注销响应: HTTP $CODE result=$(json_value result <"$TMP/resp") msg=$(json_value msg <"$TMP/resp")"
    return 0
}

# ---------------------------- 主流程 ----------------------------------------
do_once() {
    [ "$ENABLED" = "1" ] || { log INFO "配置中已禁用 (ENABLED=0)"; return 0; }

    if online_check; then
        set_state online
        log INFO "网络在线，无需认证"
        return 0
    fi
    set_state offline

    if [ -z "$USERNAME" ] || [ -z "$PASSWORD" ]; then
        log ERROR "账号或密码未配置，请编辑 $CONF"
        return 2
    fi

    log INFO "检测到未认证，开始认证 (style=$LOGIN_STYLE)"
    if attempt_login; then
        reset_fails
        return 0
    fi
    _n=$(bump_fail)
    log ERROR "认证失败（连续第 $_n 次）"
    return 1
}

# 配置文件变化检测（cksum 可能被精简掉，逐级回退；全都没有就返回空，不影响认证）
file_sig() {
    cksum "$1" 2>/dev/null && return 0
    md5sum "$1" 2>/dev/null && return 0
    ls -l "$1" 2>/dev/null | awk '{print $5"-"$6$7$8}' 2>/dev/null
    return 0
}

do_loop() {
    trap 'log INFO "收到退出信号，停止服务"; exit 0' TERM INT
    rotate_log
    log INFO "campus-auth $VERSION 启动，检测间隔 ${INTERVAL}s"
    while :; do
        _sig=$(file_sig "$CONF")
        if [ "$_sig" != "$_last_sig" ]; then
            load_conf; check_conf; _last_sig="$_sig"
            # 配置被改动通常意味着问题已修好，清掉失败计数，别继续等长退避
            [ -n "$_started" ] && { log INFO "检测到配置变更，重新加载"; reset_fails; }
            _started=1
        fi

        if [ "$ENABLED" != "1" ]; then sleep 60; continue; fi

        if online_check; then
            set_state online
            rotate_log
            sleep "$INTERVAL"
            continue
        fi
        set_state offline

        _n=$(fails_now)
        if [ "$_n" -ge "$MAX_FAILS" ]; then
            log ERROR "已连续失败 $_n 次，暂停 ${FAIL_BACKOFF}s 再试（避免账号被锁）"
            sleep "$FAIL_BACKOFF"
            reset_fails
            continue
        fi

        if [ -z "$USERNAME" ] || [ -z "$PASSWORD" ]; then
            log ERROR "账号或密码未配置，请编辑 $CONF"
            sleep 300
            continue
        fi

        if attempt_login; then
            reset_fails
        else
            _n=$(bump_fail)
            log ERROR "认证失败（连续第 $_n 次）"
        fi
        sleep "$INTERVAL"
    done
}

do_status() {
    printf 'campus-auth 版本: %s\n' "$VERSION"
    if /etc/init.d/campus-auth running >/dev/null 2>&1 || pidof "campus-auth.sh" >/dev/null 2>&1; then
        printf '服务状态: 运行中\n'
    else
        printf '服务状态: 未运行\n'
    fi
    case "$(cat "$STATE_FILE" 2>/dev/null)" in
        online)  printf '网络状态: 在线\n' ;;
        offline) printf '网络状态: 离线（上次检测）\n' ;;
        *)       printf '网络状态: 未知\n' ;;
    esac
    printf '配置文件: %s\n' "$CONF"
    printf 'HTTP 客户端: %s\n' "${HTTP_CLIENT:-未检测}"
    printf '账号: %s  密码: %s\n' "${USERNAME:-未设置}" "$([ -n "$PASSWORD" ] && echo 已设置 || echo 未设置)"
    printf '登录接口: %s\n' "$PORTAL_URL"
    detect_ip >/dev/null 2>&1 && printf '本机校园网 IP: %s (来源: %s)\n' "$DETECTED_IP" "$IP_METHOD"
    if [ -f "$LOG_FILE" ]; then
        printf -- '---- 最近日志 ----\n'
        tail -n 12 "$LOG_FILE"
    fi
    return 0
}

do_diag() {
    printf '===== campus-auth 诊断 =====\n'
    printf '版本: %s\n' "$VERSION"
    printf '配置文件: %s' "$CONF"
    if [ -f "$CONF" ]; then
        printf ' (存在, %s)\n' "$(ls -l "$CONF" 2>/dev/null | awk '{print $1}')"
    else
        printf ' (不存在!)\n'
    fi
    printf '账号: %s  密码: %s\n' "${USERNAME:-未设置}" "$([ -n "$PASSWORD" ] && echo 已设置 || echo 未设置)"
    printf 'HTTP 客户端: %s%s\n' "$HTTP_CLIENT" "$([ "$HTTP_CLIENT" = curl ] || echo '（建议 opkg install curl）')"

    printf -- '\n----- 本机校园网 IP(wlan_user_ip) -----\n'
    if detect_ip; then
        printf '  %s  (来源: %s)\n' "$DETECTED_IP" "$IP_METHOD"
        case "$DETECTED_IP" in
            192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*|100.64.*)
                printf '  提示: 这是家用/运营商内网地址，不像校园网分配的地址。\n'
                printf '        若路由器在二次 NAT 后面，门户看到的会是上级的 IP，需要在配置里\n'
                printf '        写死 WLAN_USER_IP 为门户里显示的那个地址。\n' ;;
            10.*)
                printf '  提示: 校园网常见 10.x 网段，正常。若登录报「用户IP不匹配」，再检查。\n' ;;
        esac
    else
        printf '  探测失败（可以在配置里写死 WLAN_USER_IP）\n'
    fi

    printf -- '\n----- 在线检测 -----\n'
    for _u in $CHECK_URLS; do
        http_fetch "$_u" "$TMP/probe"
        printf '  %-52s HTTP %-4s 大小 %s\n' "$_u" "$CODE" "$(wc -c <"$TMP/probe" 2>/dev/null | tr -d ' ')"
    done
    if online_check; then printf '结论: 当前在线\n'; else printf '结论: 当前离线（需要认证）\n'; fi

    printf -- '\n----- 门户可达性 -----\n'
    _root=$(url_scheme_host "$PORTAL_URL")
    http_fetch "$_root/" "$TMP/probe"
    printf '  %s/  -> HTTP %s 大小 %s\n' "$_root" "$CODE" "$(wc -c <"$TMP/probe" 2>/dev/null | tr -d ' ')"

    printf -- '\n----- page_index（门户页面实例号） -----\n'
    if [ -n "$PAGE_INDEX" ]; then
        printf '  使用配置值: %s\n' "$PAGE_INDEX"
    elif _pi=$(discover_page_index); then
        printf '  自动获取到: %s（来自 %s）\n' "$_pi" "$PORTAL_HOME"
    else
        printf '  未取到。若登录报「请先配置注册套餐组ID」，把抓包里的 page_index 填到配置\n'
    fi

    printf -- '\n----- 将要发送的登录请求（密码已打码） ----\n'
    if detect_ip; then
        _pi2=$(discover_page_index) || _pi2=""
        _show=$(build_eportal_url "$DETECTED_IP" "$_pi2" | sed 's/user_password=[^&]*/user_password=***/')
        printf '  %s\n' "$_show"
    else
        printf '  无法构造（IP 未探测到）\n'
    fi

    printf -- '\n----- 最近日志 -----\n'
    [ -f "$LOG_FILE" ] && tail -n 15 "$LOG_FILE" || printf '  (无日志)\n'
    return 0
}

# ---------------------------- 配置与入口 ------------------------------------
load_conf() {
    [ -f "$CONF" ] || return 0
    # shellcheck disable=SC1090
    . "$CONF"
}

check_conf() {
    if [ ! -f "$CONF" ]; then
        case "$MODE" in
            status|diag) log ERROR "配置文件不存在: $CONF（下面显示默认值）" ;;
            *) die "配置文件不存在: $CONF" ;;
        esac
    fi
    case "$INTERVAL" in ''|*[!0-9]*) INTERVAL=60 ;; esac
    case "$TIMEOUT" in ''|*[!0-9]*) TIMEOUT=8 ;; esac
    case "$POST_WAIT" in ''|*[!0-9]*) POST_WAIT=3 ;; esac
    case "$MAX_FAILS" in ''|*[!0-9]*) MAX_FAILS=5 ;; esac
    case "$FAIL_BACKOFF" in ''|*[!0-9]*) FAIL_BACKOFF=1800 ;; esac
}

cleanup() {
    [ -n "$TMP" ] && [ -d "$TMP" ] && rm -rf "$TMP"
    return 0
}

usage() {
    cat <<EOF
campus-auth $VERSION — 校园网自动认证 (Dr.COM eportal)

用法: $0 [选项]
  --once        检测一次，必要时认证一次（默认）
  --loop        常驻循环（procd 服务调用）
  --status      查看服务/网络状态与最近日志
  --diag        诊断：探针、本机校园网 IP、将要发送的登录请求
  --logout      主动注销
  --conf FILE   指定配置文件（默认 $CONF）
  --quiet       不在控制台输出日志
  --version     显示版本
EOF
}

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --once) MODE="once" ;;
            --loop) MODE="loop" ;;
            --status) MODE="status" ;;
            --diag) MODE="diag" ;;
            --logout) MODE="logout" ;;
            --version|-V) printf 'campus-auth %s\n' "$VERSION"; exit 0 ;;
            --conf)
                shift
                [ -n "$1" ] || die "--conf 需要一个文件路径"
                CONF="$1"
                ;;
            --quiet|-q) QUIET=1 ;;
            --help|-h) usage; exit 0 ;;
            *) usage >&2; die "未知参数: $1" ;;
        esac
        shift
    done
}

main() {
    parse_args "$@"
    load_conf
    check_conf
    http_init

    TMP="${TMPDIR:-/tmp}/campus-auth.$$"
    mkdir -p "$TMP" || die "无法创建临时目录 $TMP"
    trap cleanup EXIT

    case "$MODE" in
        status) do_status ;;
        diag)   do_diag ;;
        logout) do_logout ;;
        loop)   do_loop ;;
        *)      do_once; exit $? ;;
    esac
}

main "$@"
