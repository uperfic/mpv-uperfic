#!/usr/bin/env python3
"""Local Douyin Cookie login/import helper for mpv-Uperfic.

抖音没有可用的「服务端生成二维码」接口：``sso.douyin.com`` 的
``/passport/web/get_qrcode`` 对非浏览器请求直接回 ``路由已封禁``，``login.douyin.com``
的同名路由回 ``4031 存在安全风险``（需要 ``a_bogus`` / 验证码 SDK）。所以这里走
「浏览器扫码 + 本机读取」两条路：

* ``login``：先用浏览器里已经存在的抖音登录（本机直接复用，不弹窗）；没有登录就
  打开浏览器到抖音首页，让用户用手机扫码登录，然后轮询浏览器 Cookie 库，检测到
  登录 Cookie 立刻保存并返回。
* ``import``：一次性从浏览器 Cookie 库导入，不打开浏览器。
* ``status``：只读本机已保存的 Cookie 文件，判断「未登录 / 已过期 / 有效」。

Cookie 只保留 ``douyin.com`` / ``iesdouyin.com`` 域（``ttwid``、``s_v_web_id``、
``msToken`` 这些都是 yt-dlp 需要的），丢弃统计埋点；值既不打印也不写日志。
只支持 Firefox 系列的 Cookie 库（``cookies.sqlite`` 明文可读）；Chrome/Edge 的
Cookie 在 Linux 上是 AES 加密的，不做破解。
"""

from __future__ import annotations

import argparse
import http.cookiejar
import json
import os
import pathlib
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time

LOGIN_URL = "https://www.douyin.com/"
LOGIN_TIMEOUT_DEFAULT = 180
LOGIN_TIMEOUT_MIN = 30
LOGIN_TIMEOUT_MAX = 600
POLL_INTERVAL = 2.0

# 登录后才出现的名字。sessionid / sid_tt 是登录票据，匿名会话里没有。
LOGIN_COOKIE_NAMES = ("sessionid", "sid_tt")
# 统计埋点，与账号身份无关，不复制进本机文件。
ANALYTICS_PREFIXES = ("_ga", "Hm_lvt_", "Hm_lpvt_")
ANALYTICS_NAMES = ("HMACCOUNT",)


def emit(payload: dict, exit_code: int = 0) -> None:
    raw = json.dumps(payload, ensure_ascii=False, separators=(",", ":"))
    sys.stdout.buffer.write(raw.encode("utf-8") + b"\n")
    sys.stdout.buffer.flush()
    raise SystemExit(exit_code)


# ---------------------------------------------------------------- 域名与过滤


def is_douyin_domain(domain: str) -> bool:
    host = str(domain or "").lower().lstrip(".")
    if host.startswith("www."):
        host = host[4:]
    return host in {"douyin.com", "iesdouyin.com"} or host.endswith(
        (".douyin.com", ".iesdouyin.com")
    )


def is_analytics(name: str) -> bool:
    return name in ANALYTICS_NAMES or name.startswith(ANALYTICS_PREFIXES)


def is_live_cookie(cookie: http.cookiejar.Cookie, now: float | None = None) -> bool:
    now = time.time() if now is None else now
    return cookie.expires is None or cookie.expires > now


def filtered_cookies(cookies) -> list[http.cookiejar.Cookie]:
    return [
        cookie for cookie in cookies
        if is_douyin_domain(cookie.domain)
        and not is_analytics(cookie.name)
        and is_live_cookie(cookie)
    ]


def has_login_cookies(cookies) -> bool:
    names = {cookie.name for cookie in filtered_cookies(cookies)}
    return "sessionid" in names and bool(names & {"sid_tt", "sessionid_ss", "uid_tt"})


def login_cookie_expiry(cookies) -> float | None:
    """登录凭据里最早过期的那个时间戳；全是会话级时返回 None。"""
    expiries = [
        cookie.expires for cookie in filtered_cookies(cookies)
        if cookie.name in LOGIN_COOKIE_NAMES and cookie.expires is not None
    ]
    return min(expiries) if expiries else None


# ---------------------------------------------------------------- Cookie 文件


def load_cookie_file(path: pathlib.Path) -> list[http.cookiejar.Cookie]:
    if not path.is_file():
        return []
    jar = http.cookiejar.MozillaCookieJar(str(path))
    jar.load(ignore_discard=True, ignore_expires=True)
    return filtered_cookies(jar)


def raw_cookie_file(path: pathlib.Path) -> list[http.cookiejar.Cookie]:
    """文件里有但可能已过期的那些；只用来分辨「失效」与「从来没登录过」。"""
    jar = http.cookiejar.MozillaCookieJar(str(path))
    jar.load(ignore_discard=True, ignore_expires=True)
    return [
        cookie for cookie in jar
        if is_douyin_domain(cookie.domain) and not is_analytics(cookie.name)
    ]


def save_cookie_file(path: pathlib.Path, cookies) -> int:
    filtered = filtered_cookies(cookies)
    if not has_login_cookies(filtered):
        raise ValueError("Douyin login cookies were not found")
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name(f".{path.name}.tmp-{os.getpid()}")
    jar = http.cookiejar.MozillaCookieJar(str(temporary))
    for cookie in filtered:
        jar.set_cookie(cookie)
    try:
        jar.save(ignore_discard=True, ignore_expires=True)
        os.chmod(temporary, 0o600)
        os.replace(temporary, path)
    finally:
        try:
            temporary.unlink(missing_ok=True)
        except OSError:
            pass
    return len(filtered)


# ---------------------------------------------------------------- Firefox 读取


def firefox_roots() -> list[pathlib.Path]:
    """返回所有可能存放 profiles.ini 的目录（含 Flatpak / Snap）。"""
    home = pathlib.Path.home()
    config = pathlib.Path(os.environ.get("XDG_CONFIG_HOME") or (home / ".config"))
    candidates = [
        config / "mozilla" / "firefox",   # 本机就是这一种（非标准位置）
        home / ".mozilla" / "firefox",
        home / ".var" / "app" / "org.mozilla.firefox" / ".mozilla" / "firefox",
        home / "snap" / "firefox" / "common" / ".mozilla" / "firefox",
    ]
    seen: list[pathlib.Path] = []
    for path in candidates:
        if path not in seen:
            seen.append(path)
    return seen


def parse_profiles_ini(path: pathlib.Path) -> list[tuple[pathlib.Path, bool]]:
    """解析 profiles.ini，返回 [(profile 目录, 是否默认)]。"""
    try:
        text = path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return []
    root = path.parent
    sections: list[tuple[str, dict[str, str]]] = []
    current: dict[str, str] = {}
    section = ""

    def flush() -> None:
        nonlocal section
        if section:
            sections.append((section, dict(current)))

    for line in text.splitlines():
        line = line.strip()
        if line.startswith("[") and line.endswith("]"):
            flush()
            section = line[1:-1]
            current = {}
        elif "=" in line and section:
            key, _, value = line.partition("=")
            current[key.strip()] = value.strip()
    flush()

    install_default = ""
    for name, values in sections:
        if name.startswith("Install") and values.get("Default"):
            install_default = install_default or values["Default"]

    profiles: list[tuple[pathlib.Path, bool]] = []
    for name, values in sections:
        if not name.startswith("Profile") or not values.get("Path"):
            continue
        raw = values["Path"]
        relative = values.get("IsRelative", "1") != "0"
        directory = root / raw if relative else pathlib.Path(raw)
        if not directory.is_absolute():
            directory = root / directory
        is_default = values.get("Default") == "1" or (
            bool(install_default) and directory.name == install_default
        )
        profiles.append((directory, is_default))
    return sorted(profiles, key=lambda item: (not item[1], item[0].name))


def firefox_profiles() -> list[pathlib.Path]:
    found: list[pathlib.Path] = []
    for root in firefox_roots():
        for directory, _default in parse_profiles_ini(root / "profiles.ini"):
            if (directory / "cookies.sqlite").is_file() and directory not in found:
                found.append(directory)
        # 没有 profiles.ini 但目录里直接有 cookies.sqlite 的情况
        if (root / "cookies.sqlite").is_file() and root not in found:
            found.append(root)
    return found


def copy_sqlite(source: pathlib.Path, target: pathlib.Path) -> bool:
    """复制 Cookie 库（含 -wal/-shm），避免和正在运行的 Firefox 抢锁。"""
    try:
        shutil.copy2(source, target)
    except OSError:
        return False
    for suffix in ("-wal", "-shm"):
        side = source.with_name(source.name + suffix)
        if side.is_file():
            try:
                shutil.copy2(side, target.with_name(target.name + suffix))
            except OSError:
                pass
    return True


def read_firefox_cookies(profile: pathlib.Path) -> list[http.cookiejar.Cookie]:
    source = profile / "cookies.sqlite"
    if not source.is_file():
        return []
    with tempfile.TemporaryDirectory(prefix="mpv-uperfic-douyin-") as folder:
        target = pathlib.Path(folder) / "cookies.sqlite"
        if not copy_sqlite(source, target):
            return []
        try:
            connection = sqlite3.connect(str(target))
            rows = connection.execute(
                "select host, name, path, value, expiry, isSecure, isHttpOnly "
                "from moz_cookies where host like '%douyin%'"
            ).fetchall()
            connection.close()
        except sqlite3.Error:
            return []
    cookies: list[http.cookiejar.Cookie] = []
    for host, name, path, value, expiry, secure, http_only in rows:
        if not path or not path.startswith("/"):
            path = "/"
        expires = int(expiry) if expiry else None
        # 抖音有一部分 Cookie 用毫秒时间戳写过过期时间（如 1802158753133）。Firefox 原样
        # 存进 moz_cookies，这里统一折成秒，否则状态里会算出「两万年后过期」。
        if expires and expires > 10 ** 11:
            expires //= 1000
        cookies.append(http.cookiejar.Cookie(
            version=0,
            name=str(name),
            value=str(value),
            port=None,
            port_specified=False,
            domain=str(host),
            domain_specified=str(host).startswith("."),
            domain_initial_dot=str(host).startswith("."),
            path=str(path),
            path_specified=True,
            secure=bool(secure),
            expires=expires,
            discard=expires is None,
            comment=None,
            comment_url=None,
            rest={"HttpOnly": None} if http_only else {},
            rfc2109=False,
        ))
    return cookies


def browser_cookies() -> tuple[list[http.cookiejar.Cookie], list[str]]:
    """扫描所有 Firefox profile，返回 (合并后的 Cookie, 命中登录的 profile 路径)。"""
    everything: list[http.cookiejar.Cookie] = []
    hit: list[str] = []
    for profile in firefox_profiles():
        cookies = read_firefox_cookies(profile)
        if not cookies:
            continue
        if has_login_cookies(cookies):
            hit.append(str(profile))
        everything.extend(cookies)
    return everything, hit


def open_login_page() -> bool:
    opener = shutil.which("xdg-open") or shutil.which("gio")
    if not opener:
        return False
    args = [opener, LOGIN_URL] if opener.endswith("xdg-open") else [opener, "open", LOGIN_URL]
    try:
        subprocess.Popen(args, stdin=subprocess.DEVNULL,
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        return True
    except OSError:
        return False


# ---------------------------------------------------------------- 子命令


def command_status(cookie_file: pathlib.Path) -> int:
    """本机就能判定的登录状态：不联网、不开浏览器、不打印任何 Cookie 内容。"""
    if not cookie_file.is_file():
        emit({"ok": True, "logged_in": False, "status": "missing", "cookie_count": 0})
    try:
        raw = raw_cookie_file(cookie_file)
    except Exception:
        emit({"ok": True, "logged_in": False, "status": "invalid", "cookie_count": 0})
    cookies = filtered_cookies(raw)
    if not has_login_cookies(cookies):
        names = {cookie.name for cookie in raw}
        stale = "sessionid" in names
        emit({
            "ok": True,
            "logged_in": False,
            "status": "expired" if stale else "invalid",
            "cookie_count": len(raw),
        })
    payload = {
        "ok": True,
        "logged_in": True,
        "status": "ready",
        "cookie_count": len(cookies),
    }
    expiry = login_cookie_expiry(cookies)
    if expiry:
        payload["expires_in_days"] = max(0, int((expiry - time.time()) // 86400))
    emit(payload)


def command_import(cookie_file: pathlib.Path, timeout: int, open_page: bool) -> int:
    if not firefox_profiles():
        emit({
            "ok": False,
            "code": "browser_not_found",
            "message": "未找到 Firefox 的 Cookie 库；抖音登录只支持 Firefox 系列浏览器",
        }, 2)
    cookies, hit = browser_cookies()
    source = "existing-session"
    deadline = time.monotonic() + max(LOGIN_TIMEOUT_MIN, min(timeout, LOGIN_TIMEOUT_MAX))
    opened = False
    if not has_login_cookies(cookies) and open_page:
        opened = open_login_page()
    while not has_login_cookies(cookies) and time.monotonic() < deadline:
        time.sleep(POLL_INTERVAL)
        cookies, hit = browser_cookies()
        if has_login_cookies(cookies):
            source = "browser-scan"
            break
    if not has_login_cookies(cookies):
        emit({
            "ok": False,
            "code": "login_timeout" if opened else "login_missing",
            "status": "missing",
            "message": ("等待超时：请在浏览器里完成抖音扫码登录后再点一次“登录抖音”"
                        if opened else
                        "浏览器里没有检测到抖音登录，请先用浏览器扫码登录抖音"),
        }, 3)
    try:
        count = save_cookie_file(cookie_file, cookies)
    except Exception:
        emit({
            "ok": False,
            "code": "cookie_write_failed",
            "message": "抖音 Cookie 无法写入，请检查播放器目录权限",
        }, 4)
    payload = {
        "ok": True,
        "logged_in": True,
        "status": "ready",
        "browser": "firefox",
        "source": source,
        "cookie_count": count,
        "profiles": hit[:3],
    }
    expiry = login_cookie_expiry(cookies)
    if expiry:
        payload["expires_in_days"] = max(0, int((expiry - time.time()) // 86400))
    emit(payload)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(add_help=False)
    subparsers = parser.add_subparsers(dest="command", required=True)
    status = subparsers.add_parser("status", add_help=False)
    status.add_argument("--cookie-file", required=True)
    for name in ("login", "import"):
        sub = subparsers.add_parser(name, add_help=False)
        sub.add_argument("--cookie-file", required=True)
        sub.add_argument("--browser", choices=("auto", "firefox"), default="auto")
        sub.add_argument("--timeout", type=int, default=LOGIN_TIMEOUT_DEFAULT)
        sub.add_argument("--open", action="store_true",
                         help="没有现成登录时打开浏览器登录页")
    return parser


def main() -> int:
    args = build_parser().parse_args()
    cookie_file = pathlib.Path(args.cookie_file).resolve()
    if args.command == "status":
        return command_status(cookie_file)
    if args.command == "import":
        return command_import(cookie_file, args.timeout, open_page=False)
    return command_import(cookie_file, args.timeout, open_page=args.open)


if __name__ == "__main__":
    raise SystemExit(main())
