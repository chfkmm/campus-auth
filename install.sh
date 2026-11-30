#!/bin/sh
# ============================================================================
#  安装 / 升级 campus-auth（在路由器上以 root 运行）
#  用法: cd /tmp/campus-auth && sh install.sh
# ============================================================================
set -e

SRC=$(cd "$(dirname "$0")" && pwd)

[ "$(id -u)" = "0" ] || { echo "请用 root 运行"; exit 1; }
[ -d "$SRC/files" ] || { echo "找不到 $SRC/files，请在解压后的目录里运行"; exit 1; }

echo "==> 安装文件"
mkdir -p /usr/bin /etc/init.d
cp "$SRC/files/usr/bin/campus-auth.sh" /usr/bin/campus-auth.sh
chmod 755 /usr/bin/campus-auth.sh
cp "$SRC/files/etc/init.d/campus-auth" /etc/init.d/campus-auth
chmod 755 /etc/init.d/campus-auth

FRESH=0
if [ -f /etc/campus-auth.conf ]; then
    echo "==> 保留已有配置 /etc/campus-auth.conf"
else
    cp "$SRC/files/etc/campus-auth.conf" /etc/campus-auth.conf
    FRESH=1
    echo "==> 已生成 /etc/campus-auth.conf"
fi
chmod 600 /etc/campus-auth.conf

echo "==> 检查 HTTP 客户端"
if command -v curl >/dev/null 2>&1; then
    echo "    已安装 curl，使用 curl（推荐）"
else
    echo "    没有 curl，将回退到 wget/uclient-fetch（功能可用但状态判断略弱）"
    echo "    尝试安装 curl（需要当前能上网；失败不影响使用）..."
    opkg update >/dev/null 2>&1 || true
    opkg install curl >/dev/null 2>&1 && echo "    curl 安装成功" || echo "    安装失败，继续使用 wget 回退方案"
fi

echo "==> 启用开机自启"
/etc/init.d/campus-auth enable

if [ "$FRESH" = "1" ]; then
    echo
    echo "=============================================================="
    echo " 首次安装，请先填账号密码："
    echo "   vi /etc/campus-auth.conf"
    echo " 然后测一次："
    echo "   /usr/bin/campus-auth.sh --once"
    echo " 成功后启动服务："
    echo "   /etc/init.d/campus-auth start"
    echo "=============================================================="
else
    echo "==> 重启服务"
    /etc/init.d/campus-auth restart || true
    echo "    完成。查看状态: /usr/bin/campus-auth.sh --status"
fi
