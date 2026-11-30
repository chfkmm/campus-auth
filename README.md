# campus-auth

[![test](https://github.com/chfkmm/campus-auth/actions/workflows/test.yml/badge.svg)](https://github.com/chfkmm/campus-auth/actions/workflows/test.yml)

> 校园网网页认证自动登录 / 掉线自动重连，跑在 **ImmortalWrt / OpenWrt** 路由器上。
> 路由器认证一次，NAT 后面所有设备共享上网。

针对 **Dr.COM（城市热点）4.x eportal** 接口：

```
GET http://10.10.11.11:801/eportal/portal/login?callback=dr1003&login_method=1
    &user_account=,0,<账号>&user_password=<密码>&wlan_user_ip=<出口IP>&page_index=<页面实例号>&...
→ dr1003({"result":1,"msg":"Portal协议认证成功！"})
```

- 纯 POSIX shell + `curl`（没有 curl 时回退 `uclient-fetch` / `wget`），不依赖 `od`、`fold`、`jq`
- 开机自启、崩溃自动重拉（procd 服务）
- 每次登录都重新探测出口 IP，DHCP 换 IP 也能跟上
- 日志里永远不写密码

协议细节见 [docs/PROTOCOL.md](docs/PROTOCOL.md)。

## 目录

- [它做什么 / 不做什么](#它做什么--不做什么)
- [为什么路由器认证一次全家能上](#为什么路由器认证一次全家能上)
- [快速开始](#快速开始)
- [配置项](#配置项)
- [换一所学校怎么改](#换一所学校怎么改)
- [命令](#命令)
- [排错](#排错)
- [安全与免责](#安全与免责)
- [开发与测试](#开发与测试)

## 它做什么 / 不做什么

**做**：

- 检测当前是否已认证（204 探针），离线才登录
- 按门户要求拼参数登录，解析 JSONP 结果，把门户的失败原因写进日志
- 掉线/换 IP 后自动重登，连续失败会退避，避免把账号刷锁
- 提供 `--status` / `--diag` / `--logout` 便于排查

**不做**：

- 不解密、不破解任何协议，只是把浏览器那次请求变成脚本
- 绕不过「同时在线上限」「定时强制下线」这类策略
- 不适用于强制专用客户端（哆点客户端 / dogcom 私有协议）的网络

## 为什么路由器认证一次全家能上

网关的会话是按 **出口 IP** 绑定的：

```
手机 ─┐
电脑 ─┼─ NAT ── 路由器 WAN(10.150.x.x) ── 网关 ── 外网
平板 ─┘                ↑
                 认证绑定的就是这个 IP
```

所以把认证交给路由器最稳：设备关机、换 WiFi、休眠都不影响；路由器重启换了 IP，脚本下一轮就会用新 IP 重新认证。

## 快速开始

### 1. 装到路由器

LuCI →「系统 → 文件传输」把 release 里的 tar.gz 传到 `/tmp`，然后 SSH：

```sh
cd /tmp
tar xzf campus-auth-*.tar.gz
cd campus-auth
sh install.sh
```

`install.sh` 会：脚本装到 `/usr/bin`、服务装到 `/etc/init.d`、生成 `/etc/campus-auth.conf`（600）、
尝试 `opkg install curl`、设置开机自启。

### 2. 填配置

```sh
vi /etc/campus-auth.conf
```

最少填这三项：

```sh
USERNAME='你的账号'
PASSWORD='你的密码'
PAGE_INDEX='抓包里的 page_index'
```

### 3. 先看诊断，再真登一次

```sh
/usr/bin/campus-auth.sh --diag    # 探针、出口 IP、将要发送的完整 URL（密码打码）
/usr/bin/campus-auth.sh --once    # 真登录一次
```

返回 0 且日志出现 `认证成功（eportal）` 即成功：

```sh
/etc/init.d/campus-auth start
/etc/init.d/campus-auth enable
```

## 配置项

| 配置 | 默认 | 说明 |
|---|---|---|
| `ENABLED` | `1` | 0 = 暂停自动认证 |
| `USERNAME` / `PASSWORD` | 空 | 校园网账号密码 |
| `PORTAL_URL` | `http://10.10.11.11:801/eportal/portal/login` | 登录接口 |
| `LOGOUT_URL` | `.../eportal/portal/logout` | 注销接口 |
| `LOGIN_STYLE` | `eportal` | `eportal` 标准接口；`raw` 用 `RAW_URL` 完全自己拼 |
| `USER_ACCOUNT_TEMPLATE` | `,0,{user}` | Dr.COM 账号前缀格式 |
| `ACCOUNT_SUFFIX` | 空 | 如 `@dx`（校园电信），配合 `ISP=2` |
| `ISP` | `1` | 即 `authex_enable`：1 校园用户 / 2 电信 / 3 联通 |
| `PAGE_INDEX` | 空 | 门户页面实例号，**多数门户必须填**，否则报「请先配置注册套餐组ID」 |
| `PORTAL_HOME` | `http://10.10.11.11/` | 门户首页，用于尝试自动取 `page_index` |
| `WLAN_USER_IP` | 空 | **空=自动探测出口 IP**；探测不准（二次 NAT）才写死 |
| `WLAN_USER_MAC` | `000000000000` | 门户不校验 MAC 时全零即可 |
| `CHECK_URLS` | 见文件 | 在线探针，任一返回 204 即在线 |
| `INTERVAL` | `60` | 检测间隔（秒） |
| `TIMEOUT` / `POST_WAIT` | `8` / `3` | 请求超时 / 登录后等几秒复检 |
| `MAX_FAILS` / `FAIL_BACKOFF` | `5` / `1800` | 连续失败几次后休眠多久 |
| `LOG_FILE` | `/var/log/campus-auth.log` | 日志（OpenWrt 的 `/var/log` 在内存里，不磨闪存） |

### 工作循环

1. 打 204 探针，在线就什么都不做；
2. 离线 → 探测出口 IP，按配置拼 GET 请求；
3. 解析 `dr1003({...})`：`result=1` 判成功并复检网络，否则把 `msg` 写进日志；
4. 连续失败 5 次 → 休眠 30 分钟再试；
5. 回到第 1 步。

## 换一所学校怎么改

只要还是 Dr.COM / 这一类 eportal 门户，通常改 3 个值就够：

1. 未认证时打开门户页，记下地址（IP、端口可能不同，不一定是 801）；
2. F12 → Network，登录一次，找那条 `login` 请求，**Copy as cURL**；
3. 对照它的参数，改 `PORTAL_URL`、`PAGE_INDEX`、`USER_ACCOUNT_TEMPLATE` / `ACCOUNT_SUFFIX` / `ISP`；
4. `--diag` 会打出将要发送的 URL（密码打码），和抓包逐字比对。

不知道 `page_index` 怎么来的，看 [docs/PROTOCOL.md](docs/PROTOCOL.md) 第 4 节。

## 命令

```sh
/usr/bin/campus-auth.sh --once      # 检测一次，需要就登录（适合 cron）
/usr/bin/campus-auth.sh --loop      # 常驻循环（服务用）
/usr/bin/campus-auth.sh --status    # 状态 + 最近日志
/usr/bin/campus-auth.sh --diag      # 诊断：探针、出口 IP、将发送的请求
/usr/bin/campus-auth.sh --logout    # 主动注销
/etc/init.d/campus-auth {start|stop|restart|enable|disable}
```

退出码：`0` 已在线或认证成功，`1` 认证失败，`2` 配置/环境错误。

## 排错

| 现象 | 原因 | 处理 |
|---|---|---|
| `认证被拒绝 (result=0): 账号或密码不正确` | 密码错，或缺运营商后缀 | 核对密码；电信/联通试 `ACCOUNT_SUFFIX='@dx'` + `ISP=2` |
| `请先配置注册套餐组ID！` | `page_index` 为空或失效 | 填 `PAGE_INDEX`（见 PROTOCOL 第 4 节） |
| `用户IP不匹配：x.x.x.x` | `wlan_user_ip` 不是门户看到的地址 | 二次 NAT 时写死 `WLAN_USER_IP` |
| `HTTP 000` / `门户返回无法解析` | 路由器不在校园网，或门户地址变了 | 在路由器上 `curl -v` 试一下门户地址 |
| 每分钟都在登录 | 探针被墙，误判离线 | 换 `CHECK_URLS` 或调大 `INTERVAL` |
| `无法自动确定本机在校园网的 IP` | 没有 `ip`/`ubus`/默认路由 | 写死 `WLAN_USER_IP` |
| 换 IP 后提示「账号已在线」 | 旧会话还挂着 | 去门户页面把旧设备下线，或等超时 |

`--diag` 的输出可以直接贴到 issue 里（密码已打码）。

## 安全与免责

- 密码以明文存在路由器 `/etc/campus-auth.conf`，已设 600；日志里不写密码。
- 门户本身是 HTTP 明文，校园网内可被嗅探——建议给校园网单独设一个密码。
- 本项目只是把浏览器上的一次登录自动化，**请遵守所在学校的网络使用规定**；因使用产生的后果由使用者自负。
- 不要把 `campus-auth.conf`（真实配置）提交到仓库；`tools/check-secrets.sh` 会帮你检查。

## 开发与测试

不需要路由器，本地用 mock 门户跑端到端测试：

```sh
bash tools/selftest.sh      # 57 项：登录、参数、密码错、IP 不匹配、JSONP 解析、循环重连……
bash tools/loopcheck.sh     # 掉线后自动重连验证
bash tools/check-secrets.sh # 提交前敏感信息检查
```

CI 见 `.github/workflows/test.yml`。

```
campus-auth/
├── install.sh                  # 路由器上一键安装
├── files/
│   ├── usr/bin/campus-auth.sh  # 主程序
│   └── etc/
│       ├── campus-auth.conf    # 配置模板（占位符，可提交）
│       └── init.d/campus-auth  # procd 服务
├── docs/PROTOCOL.md            # 协议笔记
└── tools/
    ├── mock_portal.py          # 假 eportal 门户
    ├── selftest.sh             # 端到端测试
    ├── loopcheck.sh            # 掉线重连测试
    └── check-secrets.sh        # 敏感信息检查
```

## License

[MIT](LICENSE)
