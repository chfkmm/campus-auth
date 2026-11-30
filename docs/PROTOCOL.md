# Dr.COM eportal 协议笔记

本项目的协议细节全部来自一次真实抓包 + 门户前端 JS（`a79.htm` / `a41.js`）分析。
记录在这里，方便换学校/门户改版时快速定位要改哪几个参数。

> 所有内容仅用于让自己已经付费的校园网连接在路由器上自动认证。

## 1. 认证流程概览

```
                     ┌─────────────────────────────┐
  未认证时任意 HTTP  → │ 网关劫持，跳到门户页           │
                     │ http://<portal>/a79.htm      │
                     └──────────────┬──────────────┘
                                    │ 页面 JS 调 loadConfig 拿 page_index
                                    ▼
             GET http://<portal>:801/eportal/portal/page/loadConfig
                                    │
                                    ▼
  提交账号密码  →  GET .../eportal/portal/login?callback=dr1003&...
                                    │
                                    ▼
              dr1003({"result":1,"msg":"..."})   ← JSONP
                                    │
                                    ▼
                        AC 放行，会话绑定到 wlan_user_ip
```

要点：**会话是绑在 IP 上的**，不是 MAC，也不是浏览器。所以 NAT 后面的所有设备共享同一个会话——
这也是“路由器认证一次，全家都能上网”的原因。

## 2. 登录接口

```
GET http://10.10.11.11:801/eportal/portal/login?<参数>
```

| 参数 | 示例 | 说明 |
|---|---|---|
| `callback` | `dr1003` | JSONP 回调名，响应会原样包裹 |
| `login_method` | `1` | 认证方式；`1` = eportal 接口（`0` 是老的 `/eportal/?c=ACSetting` 表单） |
| `user_account` | `,0,13800000000` | **必须带 `,0,` 前缀**；运营商后缀如 `@dx` 拼在账号后 |
| `user_password` | `******` | 明文；门户页面上没有 JS 加密（`en_md5=0`） |
| `wlan_user_ip` | `10.20.30.40` | 认证设备的出口 IP，**错了会被拒**（`用户IP不匹配`） |
| `wlan_user_ipv6` | 空 | 有 v6 时填 |
| `wlan_user_mac` | `000000000000` | 门户不校验时全零即可 |
| `wlan_ac_ip` / `wlan_ac_name` | 空 | 指定 AC；留空由网关自己判断 |
| `page_index` | `AbCdEf1234567890` | **门户页面实例号**，门户靠它找账号的“套餐组”；为空会报 `请先配置注册套餐组ID！` |
| `authex_enable` | `1` | 运营商选择，对应页面里的 `carrier`：1 校园用户 2 电信 3 联通 |
| `jsVersion` | `4.2.1` | 前端版本 |
| `terminal_type` | `1` | 终端类型 |
| `lang` | `zh-cn` | 语言 |
| `v` | `1796050081` | 时间戳/随机数，防缓存 |

## 3. 响应

```javascript
dr1003({"result":1,"msg":"Portal协议认证成功！","ret_code":2,...})
dr1003({"result":0,"msg":"账号或密码不正确","ret_code":1})
```

- `result`：`1` / `"ok"` 成功，`0` 失败
- `msg`：门户给的中文原因，排错主要看它

常见 `msg`：

| msg | 含义 |
|---|---|
| `账号或密码不正确` | 密码错，或账号缺运营商后缀 |
| `请先配置注册套餐组ID！` | `page_index` 为空/失效 |
| `用户IP不匹配：x.x.x.x` | `wlan_user_ip` 不是门户看到的地址 |
| `该账号已在线` / `超过最大在线数` | 旧会话还挂着，需要先在门户下线 |

## 4. page_index 从哪来

门户页 `a41.js` 里的 `getPageInfo()`：

```js
var url = page.portal_api + 'page/loadConfig';
var data = {
  program_index: me.name,
  wlan_vlan_id: term.vlan,
  wlan_user_ip: util.base64encode(term.ip),   // 注意是 base64
  ...
};
// 返回 json.data.page_index / program_index / login_method ...
```

所以 `page_index` 是**服务端按页面配置下发的**，不是随机数。想拿它：

```bash
IP=10.20.30.40
B64=$(printf '%s' "$IP" | base64)
curl -s "http://10.10.11.11:801/eportal/portal/page/loadConfig?callback=dr1001&program_index=&wlan_vlan_id=&wlan_user_ip=$B64&wlan_user_ipv6=&wlan_user_ssid=&wlan_user_areaid=&wlan_ac_ip=&wlan_ap_mac=&gw_id=&v=1"
```

返回里的 `data.page_index` 就是要填的值。实测有些门户首页直接 200 返回、URL 里不带参数，
这时自动抓不到，只能像上面这样调接口或从浏览器抓包里抄。

## 5. 注销

```
GET .../eportal/portal/logout?callback=dr1004&login_method=1&user_account=,0,<账号>
    &wlan_user_ip=<ip>&wlan_user_mac=...&wlan_ac_ip=&wlan_ac_name=&jsVersion=4.2.1&v=<ts>
```

## 6. 其他有用接口

| 接口 | 用途 |
|---|---|
| `.../eportal/portal/mac/find?user_account=,0,<账号>` | 查该账号当前在线会话（IP/时长/流量），确认认证是否真的生效 |
| `.../eportal/portal/err_code` | 把错误码翻译成人话 |
| `.../eportal/portal/page/loadConfig` | 拿 `page_index`、`login_method`、是否需要 MD5 等页面配置 |

## 7. 前端文件里的线索

`a79.htm` 里那堆变量不是随便写的，认证方式由它们决定：

```js
authexenable='0';          // 是否启用旁路扩展
authtype=1;                // 登录协议
authloginpath='/eportal/?c=ACSetting&a=Login';  // 老接口（login_method=0 时才用）
authuserfield='DDDDD';     // 老表单的账号字段
authpassfield='upass';     // 老表单的密码字段
carrier='{"yys":...}';     // 运营商选项，对应 authex_enable
```

`a41.js` 里 `page.portal_api = 'http://<host>:801/eportal/portal/'`，
所以新接口就是 `portal_api + 'login'` / `'logout'` / `'page/loadConfig'`。

## 8. 换一所学校要改什么

1. 打开未认证时的门户页，记下地址（可能是 `10.x.x.x`、`192.168.x.x`，端口不一定是 801）；
2. F12 → Network，登录一次，找那条 `login` 请求；
3. 对比本文件第 2 节的参数表，把不一样的填进 `/etc/campus-auth.conf`：
   - 接口地址 → `PORTAL_URL`
   - 账号前缀/后缀 → `USER_ACCOUNT_TEMPLATE` / `ACCOUNT_SUFFIX`
   - `page_index` → `PAGE_INDEX`
   - 运营商 → `ISP`
4. `campus-auth.sh --diag` 会打印将要发送的完整 URL（密码打码），和抓包逐字对比即可。
