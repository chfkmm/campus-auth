#!/bin/bash
# ============================================================================
#  提交前自检：确认仓库里没有混进真实账号、密码、token
#  用法: bash tools/check-secrets.sh
# ============================================================================
set -u
cd "$(cd "$(dirname "$0")/.." && pwd)" || exit 1

FAIL=0

# 只看会被提交的文件（git 仓库里用 ls-files，否则全部排除 .git）
if git rev-parse --git-dir >/dev/null 2>&1; then
    LIST=$(git ls-files)
else
    LIST=$(find . -type f -not -path './.git/*' | sed 's|^\./||')
fi

report() { # $1=说明 $2=命中行
    FAIL=1
    printf '\033[31m[!] %s\033[0m\n' "$1"
    printf '%s\n' "$2" | sed 's/^/    /'
}

# 1) 11 位手机号（学号/手机号账号常见形态）
HIT=$(printf '%s\n' "$LIST" | xargs grep -nHE "(USERNAME|user_account)=['\"]?1[3-9][0-9]{9}" 2>/dev/null || true)
[ -n "$HIT" ] && report "发现手机号形式的账号" "$HIT"

# 2) 看起来像真实密码的赋值（排除占位符与测试夹具）
HIT=$(printf '%s\n' "$LIST" | xargs grep -nHE "^[[:space:]]*PASSWORD=['\"][^'\"]{4,}" 2>/dev/null |
    grep -vE "你的密码|your-password|changeme|<|xxx|\*\*\*|s3cret|pass word|wrong-pass" || true)
[ -n "$HIT" ] && report "发现疑似真实密码" "$HIT"

# 3) 常见 token / 私钥痕迹
HIT=$(printf '%s\n' "$LIST" | xargs grep -nHE "(ghp_[A-Za-z0-9]{20,}|BEGIN (RSA|OPENSSH) PRIVATE KEY)" 2>/dev/null || true)
[ -n "$HIT" ] && report "发现 token 或私钥" "$HIT"

# 4) 设备上的真实配置不该进仓库（模板 files/etc/campus-auth.conf 除外）
HIT=$(printf '%s\n' "$LIST" | grep -E '(^|/)campus-auth\.conf$' | grep -v '^files/etc/campus-auth\.conf$' || true)
[ -n "$HIT" ] && report "真实配置文件不应提交（只保留 files/etc/campus-auth.conf 模板）" "$HIT"

if [ "$FAIL" = "0" ]; then
    printf '\033[32m[ok] 没发现敏感信息，可以提交\033[0m\n'
fi
exit "$FAIL"
