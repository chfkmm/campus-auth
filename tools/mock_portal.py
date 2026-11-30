#!/usr/bin/env python3
"""本地模拟 Dr.COM eportal 门户，用于验证 campus-auth.sh（不用于路由器）。

模拟的真实接口（来自抓包）:
  GET /eportal/portal/login?callback=dr1003&login_method=1&user_account=,0,账号
      &user_password=密码&wlan_user_ip=10.x.x.x&...&authex_enable=1&jsVersion=4.2.1
  返回 JSONP: dr1003({"result":1,...})
"""
import json
import sys
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

USER = "20240001"
PASSWORD = "s3cret&p@ss"
EXPECTED_IP = "10.20.30.40"

STATE = {
    "authed": False,
    "logins": 0,
    "gets": 0,
    "last_query": None,
    "last_path": None,
    "last_error": None,
}


def jsonp(callback, obj):
    return ("%s(%s)" % (callback or "dr1003", json.dumps(obj, ensure_ascii=False))).encode()


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def _send(self, code, body=b"", ctype="text/html; charset=utf-8", extra=None):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if body:
            self.wfile.write(body)

    # ---------------- GET ----------------
    def do_GET(self):
        STATE["gets"] += 1
        parsed = urllib.parse.urlparse(self.path)
        path, query = parsed.path, urllib.parse.parse_qs(parsed.query, keep_blank_values=True)

        if path == "/generate_204":
            if STATE["authed"]:
                self._send(204)
            else:
                self._send(302, b"", extra={"Location": "/a79.htm"})
        elif path == "/success.txt":
            if STATE["authed"]:
                self._send(200, b"success", "text/plain")
            else:
                self._send(302, b"", extra={"Location": "/a79.htm"})
        elif path == "/hotspot-detect.html":
            if STATE["authed"]:
                self._send(200, b"<HTML><BODY>Success</BODY></HTML>")
            else:
                self._send(302, b"", extra={"Location": "/a79.htm"})
        elif path == "/eportal/portal/login":
            self._handle_login(query)
        elif path == "/eportal/portal/logout":
            STATE["authed"] = False
            self._send(200, jsonp(query.get("callback", ["dr1004"])[0],
                                  {"result": 1, "msg": "注销成功"}), "application/javascript")
        elif path == "/stats":
            self._send(200, json.dumps(STATE, ensure_ascii=False).encode(), "application/json")
        elif path == "/reset":
            STATE.update({"authed": False, "logins": 0, "gets": 0,
                          "last_query": None, "last_path": None, "last_error": None})
            self._send(200, b"reset", "text/plain")
        elif path == "/kick":
            STATE["authed"] = False
            STATE["last_error"] = "kicked"
            self._send(200, b"kicked", "text/plain")
        elif path == "/":
            # 门户首页：跳转到带 page_index 的登录页（模拟真实重定向）
            self._send(302, b"", extra={
                "Location": "/a79.htm?page_index=PI_ABC123&wlanuserip=10.20.30.40"})
        elif path == "/a79.htm":
            self._send(200, b"<html><head><title>Dr.COMWebLoginID_0.htm</title></head>"
                            b"<body>login page</body></html>")
        else:
            self._send(404)

    def _handle_login(self, query):
        STATE["logins"] += 1
        STATE["last_path"] = "/eportal/portal/login"
        STATE["last_query"] = {k: v[0] for k, v in query.items()}
        acct = query.get("user_account", [""])[0]
        pwd = query.get("user_password", [""])[0]
        ip = query.get("wlan_user_ip", [""])[0]
        cb = query.get("callback", ["dr1003"])[0]

        if ip != EXPECTED_IP:
            STATE["authed"] = False
            STATE["last_error"] = "bad-ip"
            self._send(200, jsonp(cb, {"result": 0, "msg": "用户IP不匹配：%s" % ip,
                                       "ret_code": 4}), "application/javascript")
            return
        if acct not in (",0," + USER, ",0," + USER + "@dx") or pwd != PASSWORD:
            STATE["authed"] = False
            STATE["last_error"] = "bad-credentials"
            self._send(200, jsonp(cb, {"result": 0, "msg": "账号或密码不正确",
                                       "ret_code": 1}), "application/javascript")
            return
        STATE["authed"] = True
        STATE["last_error"] = None
        self._send(200, jsonp(cb, {"result": 1, "msg": "", "ret_code": 2,
                                   "portal_server": "10.10.11.11",
                                   "user_account": acct, "wlan_user_ip": ip}),
                   "application/javascript")

    # ---------------- POST（本门户用不到，保留 404 语义） ----------------
    def do_POST(self):
        self._send(200, b"", "text/plain")


def main():
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 18765
    srv = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    print("READY %d" % port, flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
