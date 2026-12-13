#!/usr/bin/env python3
"""本地 HTTP 接收器：把浏览器（油猴脚本）发来的视频地址交给 mpv 播放。

只监听 127.0.0.1，只接受 YouTube / Bilibili / 抖音域名，避免被网页当成任意命令执行器。

用法:
    python3 mpv_web.py                # 默认 127.0.0.1:8765
    MPV_WEB_PORT=9000 python3 mpv_web.py
    MPV_WEB_TOKEN=secret python3 mpv_web.py   # 必需；油猴脚本里填同一个 token
    MPV_WEB_ALLOW_NO_TOKEN=1 python3 mpv_web.py   # 显式关闭 token（本机任意网页可调）

接口:
    GET  /health                -> {"ok": true, "auth": "token"|"none"}
    POST /play  {"url": "...", "start": 12.3}
        可选: {"referer": "https://www.bilibili.com/...", "user_agent": "..."}
        带 referer/user_agent 时新起一个 mpv（复用实例无法按文件设置请求头）。
        可选头: X-Mpv-Token: <token>
"""

import json
import math
import os
import secrets
import socket
import subprocess
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse

HOST = os.environ.get("MPV_WEB_HOST", "127.0.0.1")
PORT = int(os.environ.get("MPV_WEB_PORT", "8765"))
TOKEN = os.environ.get("MPV_WEB_TOKEN", "").strip()
# 无 token 时本机任意网页都能调用（CORS 为 *），必须显式确认才放行。
ALLOW_NO_TOKEN = os.environ.get("MPV_WEB_ALLOW_NO_TOKEN", "").lower() in ("1", "true", "yes")
MPV_BIN = os.environ.get("MPV_BIN") or os.path.expanduser("~/App/mpv/bin/mpv")

# 优先复用正在运行的 mpv，没有则新建一个进程。
SOCKET_CANDIDATES = [
    os.environ.get("MPV_IPC_SOCKET", ""),
    "/tmp/mpvsocket",
    "/tmp/mpv.sock",
    os.path.join(os.environ.get("XDG_RUNTIME_DIR", "/tmp"), "mpv.sock"),
]

ALLOWED_HOSTS = ("youtube.com", "youtu.be", "bilibili.com", "b23.tv",
                 "douyin.com", "iesdouyin.com")
# 嗅探到的直链音视频所在的 CDN 域名（仅在 referer 属于 ALLOWED_HOSTS 时放行）。
MEDIA_HOSTS = ALLOWED_HOSTS + (
    "bilivideo.com", "bilivideo.cn", "mcdn.bilivideo.cn", "szbdyd.com",
    "googlevideo.com", "akamaized.net", "hdslb.com",
    # 抖音/字节点播与直播 CDN
    "douyinvod.com", "douyinpic.com", "douyinstatic.com", "byteicdn.com",
    "ibytedtos.com", "volccdn.com", "zjcdn.com", "pstatp.com",
)
MAX_URL_LEN = 4096
MAX_BODY = 16 * 1024
MAX_HEADER_LEN = 1024
MAX_START = 10 ** 7  # 秒，约 115 天；只用来拦住 inf/离谱值


def log(*args):
    print("[mpv-web]", *args, file=sys.stderr, flush=True)


def host_allowed(host, allowed=ALLOWED_HOSTS):
    host = (host or "").lower().rstrip(".")
    return any(host == d or host.endswith("." + d) for d in allowed)


def validate_url(raw, allowed=ALLOWED_HOSTS):
    if not isinstance(raw, str):
        return None, "url must be a string"
    raw = raw.strip()
    if not raw or len(raw) > MAX_URL_LEN:
        return None, "empty or too long url"
    parsed = urlparse(raw)
    if parsed.scheme not in ("http", "https"):
        return None, "only http(s) urls are accepted"
    if not host_allowed(parsed.hostname, allowed):
        return None, "host not allowed"
    return raw, None


def clean_header(value):
    """去掉 CR/LF 等控制字符，防止通过请求头拼参数。"""
    if not isinstance(value, str):
        return ""
    value = value.replace("\r", "").replace("\n", "").strip()
    return value[:MAX_HEADER_LEN]


def ipc_command(sock_path, command):
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(2.0)
    try:
        s.connect(sock_path)
        s.sendall((json.dumps({"command": command}) + "\n").encode())
        buf = b""
        while b"\n" not in buf and len(buf) < 65536:
            chunk = s.recv(4096)
            if not chunk:
                break
            buf += chunk
        if not buf:
            return None
        return json.loads(buf.split(b"\n", 1)[0])
    finally:
        s.close()


def send_to_running_mpv(url, start):
    for path in SOCKET_CANDIDATES:
        if not path or not os.path.exists(path):
            continue
        try:
            if start and start > 0:
                result = ipc_command(path, [
                    "loadfile", url, "replace", -1, {"start": str(start)}
                ])
            else:
                result = ipc_command(path, ["loadfile", url, "replace"])
            if result and result.get("error") == "success":
                log("sent to mpv via", path)
                return True
            log("ipc error on", path, result)
        except Exception as exc:  # noqa: BLE001 - 换下一个 socket
            log("ipc failed on", path, repr(exc))
    return False


def _spawn_log():
    """mpv 的 stderr 落盘，方便查“拉起了但没窗口”这类静默失败。"""
    global _spawn_log_file
    if _spawn_log_file is not None:
        return _spawn_log_file
    path = os.path.join(
        os.path.expanduser("~"), ".config", "mpv", "state", "logs", "mpv-web-spawn.log"
    )
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        _spawn_log_file = open(path, "a", encoding="utf-8", buffering=1)  # noqa: SIM115
    except OSError:
        _spawn_log_file = subprocess.DEVNULL
    return _spawn_log_file


def detect_display_env(env):
    """补齐桌面显示变量。

    systemd user 服务只拿到最小环境，不含 WAYLAND_DISPLAY/DISPLAY；mpv 因此
    退回 DRM/KMS 直出，报 “Failed to acquire DRM master” 后退出，表现为
    “脚本拉起了 mpv 但没有窗口”。这里按 socket 存在性探测实际的会话。
    """
    runtime = env.get("XDG_RUNTIME_DIR") or "/run/user/%d" % os.getuid()
    if not env.get("WAYLAND_DISPLAY"):
        try:
            names = sorted(
                n for n in os.listdir(runtime)
                if n.startswith("wayland-") and not n.endswith(".lock")
                and not n.startswith("wayland-proxy-")
            )
        except OSError:
            names = []
        if "wayland-0" in names:
            env["WAYLAND_DISPLAY"] = "wayland-0"
        elif names:
            env["WAYLAND_DISPLAY"] = names[0]
    if not env.get("DISPLAY"):
        for idx in range(4):
            if os.path.exists("/tmp/.X11-unix/X%d" % idx):
                env["DISPLAY"] = ":%d" % idx
                break
    env.setdefault("XDG_SESSION_TYPE", "wayland" if env.get("WAYLAND_DISPLAY") else "x11")


def mpv_env():
    """给新起的 mpv 准备环境：继承当前环境，并保证 PATH/显示变量可用。

    mpv 自己会再起子进程（thumbfast -> ffmpeg、alass、yt-dlp 等）。接收器若由
    systemd/桌面启动器拉起，PATH 往往很短（缺 ~/App/mpv/bin、~/.local/bin），
    子进程会静默失败。这里把 mpv 所在目录、常见用户 bin 和系统目录显式补进 PATH；
    其它变量原样传递，token 不传给 mpv。
    """
    env = os.environ.copy()
    for key in ("MPV_WEB_TOKEN", "MPV_WEB_ALLOW_NO_TOKEN"):
        env.pop(key, None)
    detect_display_env(env)

    home = os.path.expanduser("~")
    prepend = [
        os.path.dirname(os.path.abspath(MPV_BIN)),
        os.path.join(home, "App", "mpv", "bin"),
        os.path.join(home, ".local", "bin"),
        "/usr/local/bin",
        "/usr/bin",
        "/bin",
    ]
    parts = []
    seen = set()
    for item in prepend + env.get("PATH", os.defpath).split(os.pathsep):
        if not item:
            continue
        key = os.path.normcase(os.path.normpath(item))
        if key in seen:
            continue
        seen.add(key)
        parts.append(item)
    env["PATH"] = os.pathsep.join(parts)
    return env


_spawned = []
_spawn_log_file = None


def reap_children():
    """回收已退出的 mpv 子进程，避免长时间运行后堆积僵尸进程。"""
    for proc in list(_spawned):
        if proc.poll() is not None:
            _spawned.remove(proc)


def spawn_mpv(url, start, referer="", user_agent=""):
    reap_children()
    args = [MPV_BIN]
    if start and start > 0:
        args.append("--start=%.3f" % start)
    if referer:
        args.append("--referrer=%s" % referer)
    if user_agent:
        args.append("--user-agent=%s" % user_agent)
    args.append(url)
    proc = subprocess.Popen(
        args,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=_spawn_log(),
        start_new_session=True,
        close_fds=True,
        env=mpv_env(),
    )
    _spawned.append(proc)
    log("spawned:", " ".join(args))


class Handler(BaseHTTPRequestHandler):
    server_version = "mpv-web/1.0"

    def log_message(self, fmt, *args):  # 安静一点，避免刷屏
        log("%s - %s" % (self.address_string(), fmt % args))

    def _cors(self):
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Methods", "POST, GET, OPTIONS")
        self.send_header("Access-Control-Allow-Headers", "Content-Type, X-Mpv-Token")
        self.send_header("Access-Control-Allow-Private-Network", "true")
        self.send_header("Access-Control-Max-Age", "86400")

    def _json(self, code, payload):
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self._cors()
        self.end_headers()
        self.wfile.write(body)

    def _authorized(self):
        if not TOKEN:
            return ALLOW_NO_TOKEN
        got = self.headers.get("X-Mpv-Token", "").encode("utf-8", "surrogateescape")
        return secrets.compare_digest(got, TOKEN.encode("utf-8", "surrogateescape"))

    def do_OPTIONS(self):  # noqa: N802
        self.send_response(204)
        self._cors()
        self.end_headers()

    def do_GET(self):  # noqa: N802
        if self.path.split("?", 1)[0] == "/health":
            self._json(200, {"ok": True, "auth": "token" if TOKEN else "none"})
        else:
            self._json(404, {"ok": False, "error": "not found"})

    def do_POST(self):  # noqa: N802
        if self.path.split("?", 1)[0] != "/play":
            self._json(404, {"ok": False, "error": "not found"})
            return
        if not self._authorized():
            self._json(403, {"ok": False, "error": "bad token"})
            return
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            length = 0
        if length <= 0 or length > MAX_BODY:
            self._json(400, {"ok": False, "error": "bad body"})
            return
        try:
            payload = json.loads(self.rfile.read(length).decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            self._json(400, {"ok": False, "error": "invalid json"})
            return

        referer = clean_header(payload.get("referer"))
        user_agent = clean_header(payload.get("user_agent"))

        # 带 Referer 的直链（嗅探到的音视频）只允许白名单站点发起，且直链只能在
        # MEDIA_HOSTS；这种情况下必须新起 mpv，运行中的实例不能按文件设请求头。
        allowed = ALLOWED_HOSTS
        if referer:
            ref_host = urlparse(referer).hostname
            if not host_allowed(ref_host):
                self._json(400, {"ok": False, "error": "referer not allowed"})
                return
            allowed = MEDIA_HOSTS

        url, error = validate_url(payload.get("url"), allowed)
        if error:
            self._json(400, {"ok": False, "error": error})
            return
        try:
            start = float(payload.get("start") or 0)
        except (TypeError, ValueError):
            start = 0.0
        if not math.isfinite(start):
            start = 0.0
        start = min(max(start, 0.0), MAX_START)

        try:
            if referer or user_agent:
                spawn_mpv(url, start, referer, user_agent)
            elif not send_to_running_mpv(url, start):
                spawn_mpv(url, start)
        except Exception as exc:  # noqa: BLE001
            log("play failed:", repr(exc))
            self._json(500, {"ok": False, "error": "failed to start mpv"})
            return

        self._json(200, {"ok": True})


def main():
    if not TOKEN and not ALLOW_NO_TOKEN:
        log("拒绝启动：未设置 MPV_WEB_TOKEN。")
        log("  生成并设置一个 token，再把油猴脚本里的 TOKEN 改成同一个值：")
        log("  MPV_WEB_TOKEN=$(python3 -c 'import secrets;print(secrets.token_urlsafe(24))') python3 mpv_web.py")
        log("  确认只在可信环境使用时，可显式设置 MPV_WEB_ALLOW_NO_TOKEN=1 恢复无 token 模式。")
        raise SystemExit(2)
    if not TOKEN:
        log("警告：MPV_WEB_ALLOW_NO_TOKEN=1，本机任意网页都可以调用这个接口。")

    server = ThreadingHTTPServer((HOST, PORT), Handler)
    log("listening on http://%s:%d, mpv=%s" % (HOST, PORT, MPV_BIN))
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
