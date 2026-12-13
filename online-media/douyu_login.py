"""Local Douyu Cookie login/import helper for mpv-Uperfic.

机制照搬播放器已有的 ``youtube_cookie_import``（同一个专用配置目录思路、同一套
localhost-only CDP 读取、同一套「按进程占用判断、绝不 kill 用户浏览器」的保护），
只替换三处平台相关的东西：登录网址、Cookie 域名过滤、登录态判据。

为什么斗鱼需要登录：``getH5PlayV1`` 对匿名请求把原画压成蓝光4M（``rate=4``，
1080p30 / 4000 kbps），带上登录 Cookie 才授予 ``rate=0`` 的真源流
（实测 2560×1440@60 / 20480 kbps）。无效或过期 Cookie 会被平台当匿名处理，
不会让解析失败，所以文件坏了也只是退回匿名画质。

只保留 ``douyu.com`` 的 Cookie，且不写入统计埋点（``_ga`` / ``Hm_*`` /
``HMACCOUNT``，与身份无关）。Cookie 的值既不打印也不落日志。
"""

from __future__ import annotations

import argparse
from contextlib import contextmanager
import http.cookiejar
import os
import pathlib
import subprocess
import sys
import time

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import youtube_cookie_import as shared


# 登录后才出现的名字（实测对照：匿名会话里只有 dy_did 与颜色偏好）。
LOGIN_COOKIE_NAMES = ("acf_uid", "acf_auth")
LOGIN_URL = "https://www.douyu.com/"
# 统计埋点，与账号身份无关，不复制进本机文件。
ANALYTICS_PREFIXES = ("_ga", "Hm_lvt_", "Hm_lpvt_")
ANALYTICS_NAMES = ("HMACCOUNT",)


@contextmanager
def login_operation():
    """串行化所有播放器实例的斗鱼导出动作。

    与 YouTube 那把 export.lock 分开：一次斗鱼登录会让用户操作几分钟，不能顺带
    把 YouTube 的登录/刷新堵住（两者互不影响是明确要求）。
    """
    folder = douyu_profile_path("chrome").parent
    folder.mkdir(parents=True, exist_ok=True)
    handle = (folder / "export.lock").open("a+b")
    acquired = False
    try:
        if os.name == "nt":
            import msvcrt
            handle.seek(0)
            try:
                msvcrt.locking(handle.fileno(), msvcrt.LK_NBLCK, 1)
                acquired = True
            except OSError:
                pass
        else:
            import fcntl
            try:
                fcntl.flock(handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                acquired = True
            except OSError:
                pass
        yield acquired
    finally:
        # Closing releases the OS lock even if the helper is cancelled/killed.
        handle.close()


def douyu_profile_path(browser: str) -> pathlib.Path:
    """Keep the login profile outside the portable package and main browser."""
    folder = "Chrome" if browser == "chrome" else "Edge"
    if os.name != "nt":
        data = pathlib.Path(os.environ.get("XDG_DATA_HOME")
                            or (pathlib.Path.home() / ".local" / "share"))
        return data / "mpv-Uperfic" / "DouyuLogin" / folder
    local = pathlib.Path(os.environ.get("LOCALAPPDATA", ""))
    if not str(local):
        local = pathlib.Path.home() / "AppData" / "Local"
    return local / "mpv-Uperfic" / "DouyuLogin" / folder


def is_douyu_domain(domain: str) -> bool:
    host = str(domain or "").lower().lstrip(".")
    return host == "douyu.com" or host.endswith(".douyu.com")


def is_analytics(name: str) -> bool:
    return name in ANALYTICS_NAMES or name.startswith(ANALYTICS_PREFIXES)


def filtered_douyu_cookies(cookies) -> list[http.cookiejar.Cookie]:
    return [
        cookie for cookie in cookies
        if is_douyu_domain(cookie.domain)
        and not is_analytics(cookie.name)
        and shared.is_live_cookie(cookie)
    ]


def has_login_cookies(cookies) -> bool:
    names = {cookie.name for cookie in filtered_douyu_cookies(cookies)}
    return all(name in names for name in LOGIN_COOKIE_NAMES)


def login_cookie_expiry(cookies) -> float | None:
    """登录凭据里最早过期的那个时间戳；全是会话级时返回 None。"""
    expiries = [
        cookie.expires for cookie in filtered_douyu_cookies(cookies)
        if cookie.name in LOGIN_COOKIE_NAMES and cookie.expires is not None
    ]
    return min(expiries) if expiries else None


def load_cookie_file(path: pathlib.Path) -> list[http.cookiejar.Cookie]:
    if not path.is_file():
        return []
    jar = shared.YoutubeDLCookieJar(str(path))
    jar.load(ignore_discard=True, ignore_expires=True)
    return filtered_douyu_cookies(jar)


def raw_douyu_cookies(path: pathlib.Path) -> list[http.cookiejar.Cookie]:
    """文件里有但可能已过期的那些；只用来分辨「失效」与「从来就没登录过」。"""
    jar = shared.YoutubeDLCookieJar(str(path))
    jar.load(ignore_discard=True, ignore_expires=True)
    return [cookie for cookie in jar
            if is_douyu_domain(cookie.domain) and not is_analytics(cookie.name)]


def save_cookie_file(path: pathlib.Path, cookies) -> int:
    """Write the douyu-only copy next to the package; never log its contents."""
    filtered = filtered_douyu_cookies(cookies)
    if not has_login_cookies(filtered):
        raise ValueError("Douyu login cookies were not found")
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name(f".{path.name}.tmp-{os.getpid()}")
    jar = shared.YoutubeDLCookieJar(str(temporary))
    for cookie in filtered:
        jar.set_cookie(cookie)
    try:
        jar.save(ignore_discard=True, ignore_expires=True)
        os.replace(temporary, path)
    finally:
        try:
            temporary.unlink(missing_ok=True)
        except OSError:
            pass
    return len(filtered)


def extract_dedicated_cookies(
    executable: pathlib.Path,
    profile: pathlib.Path,
) -> shared.BrowserCookieResult:
    """Read the closed dedicated profile through a localhost-only headless CDP."""
    running = shared.dedicated_profile_running(profile)
    if running is not False:
        if running:
            existing = read_dedicated_cookies(profile)
            if has_login_cookies(existing.cookies):
                return existing
        return shared.BrowserCookieResult(code="profile_busy" if running else "profile_check_failed")
    try:
        (profile / "DevToolsActivePort").unlink(missing_ok=True)
    except OSError:
        return shared.BrowserCookieResult(code="debug_endpoint_unavailable")

    args = [
        str(executable),
        f"--user-data-dir={profile}",
        "--remote-debugging-address=127.0.0.1",
        "--remote-debugging-port=0",
        "--headless=new",
        "--disable-background-mode",
        "--no-first-run",
        "--no-default-browser-check",
        "about:blank",
    ]
    try:
        process = subprocess.Popen(
            args,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
        )
    except OSError:
        return shared.BrowserCookieResult(code="debug_endpoint_unavailable")

    deadline = time.monotonic() + shared.DEBUG_STARTUP_TIMEOUT
    result = shared.BrowserCookieResult(code="debug_endpoint_unavailable")
    address = None
    while time.monotonic() < deadline:
        if process.poll() is not None:
            break
        address = shared.read_devtools_address(profile)
        result = read_dedicated_cookies(profile)
        if has_login_cookies(result.cookies):
            break
        time.sleep(0.25)
    shared.stop_hidden_browser(process, profile, address)
    if has_login_cookies(result.cookies):
        return shared.BrowserCookieResult(result.cookies, "ready")
    if result.code != "debug_endpoint_unavailable":
        return shared.BrowserCookieResult(result.cookies, "login_missing")
    return result


def read_dedicated_cookies(profile: pathlib.Path) -> shared.BrowserCookieResult:
    address = shared.read_devtools_address(profile)
    if not address:
        return shared.BrowserCookieResult(code="debug_endpoint_unavailable")
    try:
        result = shared.cdp_command(address, "Storage.getCookies")
    except Exception:
        return shared.BrowserCookieResult(code="debug_endpoint_unavailable")
    cookies = [
        cookie
        for item in result.get("cookies", [])
        if isinstance(item, dict) and (cookie := shared.cookie_from_cdp(item)) is not None
    ]
    cookies = filtered_douyu_cookies(cookies)
    return shared.BrowserCookieResult(
        cookies=cookies,
        code="ready" if has_login_cookies(cookies) else "login_pending",
    )


def dedicated_browser_login(
    browser: str,
    executable: pathlib.Path,
    profile: pathlib.Path,
    timeout: int,
) -> shared.BrowserCookieResult:
    """Use a normal isolated window for login, then read it after user closes it."""
    profile.mkdir(parents=True, exist_ok=True)
    args = [
        str(executable),
        f"--user-data-dir={profile}",
        "--disable-background-mode",
        "--no-first-run",
        "--no-default-browser-check",
        "--new-window",
        LOGIN_URL,
    ]
    running = shared.dedicated_profile_running(profile)
    if running is None:
        return shared.BrowserCookieResult(code="profile_check_failed")
    process = None
    if not running:
        try:
            process = subprocess.Popen(
                args, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
            )
        except OSError:
            return shared.BrowserCookieResult(code="browser_launch_failed")

    deadline = time.monotonic() + max(
        shared.LOGIN_TIMEOUT_MIN,
        min(timeout, shared.LOGIN_TIMEOUT_MAX),
    )
    while time.monotonic() < deadline:
        if (process is None or process.poll() is not None) and shared.dedicated_profile_running(profile) is False:
            # The launcher and ALL profile processes have exited. A short delay
            # lets Chrome finish flushing cookies and release its profile lock.
            time.sleep(0.5)
            result = extract_dedicated_cookies(executable, profile)
            if result.code != "profile_busy":
                return result
        time.sleep(1)
    return shared.BrowserCookieResult(code="login_timeout")


def browser_label(browser: str) -> str:
    return "Edge" if browser == "edge" else "Chrome"


def command_status(cookie_file: pathlib.Path) -> int:
    """本机就能判定的登录状态：不联网、不开浏览器、不打印任何 Cookie 内容。

    斗鱼的登录 Cookie 带明确过期时间（实测 acf_auth / acf_uid 约 6 天），所以
    「失效」能在本地看出来。真的还能不能拿到原画，以清晰度菜单里那一档的实测
    分辨率为准——这里不替平台下结论。
    """
    if not cookie_file.is_file():
        shared.emit({"ok": True, "logged_in": False, "status": "missing", "cookie_count": 0})
        return 0
    try:
        raw = raw_douyu_cookies(cookie_file)
    except Exception:
        shared.emit({"ok": True, "logged_in": False, "status": "invalid", "cookie_count": 0})
        return 0
    cookies = filtered_douyu_cookies(raw)
    if not has_login_cookies(cookies):
        names = {cookie.name for cookie in raw}
        stale = any(name in names for name in LOGIN_COOKIE_NAMES)
        shared.emit({
            "ok": True,
            "logged_in": False,
            "status": "expired" if stale else "invalid",
            "cookie_count": len(raw),
        })
        return 0
    expiry = login_cookie_expiry(cookies)
    payload = {
        "ok": True,
        "logged_in": True,
        "status": "ready",
        "cookie_count": len(cookies),
    }
    if expiry:
        payload["expires_in_days"] = max(0, int((expiry - time.time()) // 86400))
    shared.emit(payload)
    return 0


def command_login(cookie_file: pathlib.Path, requested_browser: str, timeout: int) -> int:
    with login_operation() as acquired:
        if not acquired:
            shared.emit({'ok': False, 'code': 'login_busy', 'status': 'unavailable',
                         'message': '另一个播放器正在登录斗鱼，请稍后重试'})
            return 3
        return _command_login(cookie_file, requested_browser, timeout)


def _command_login(cookie_file: pathlib.Path, requested_browser: str, timeout: int) -> int:
    selection = shared.choose_browser(requested_browser)
    if not selection:
        shared.emit({
            "ok": False,
            "code": "browser_not_found",
            "message": "未找到 Chrome 或 Edge，无法打开斗鱼登录窗口",
        })
        return 2
    browser, executable = selection
    profile = douyu_profile_path(browser)

    # 专用配置目录是持久的：先无声复用里面已有的登录（重新同步、或用户之前在
    # 这个窗口登录过），只有确实没有可用登录时才开可见窗口。
    source = "persistent-profile"
    result = (extract_dedicated_cookies(executable, profile) if profile.exists()
              else shared.BrowserCookieResult(code="missing"))
    if not has_login_cookies(result.cookies):
        source = "interactive-login"
        result = dedicated_browser_login(browser, executable, profile, timeout)

    if not has_login_cookies(result.cookies):
        label = browser_label(browser)
        if result.code == "login_missing":
            message = f"{label} 专用窗口已关闭，但未检测到斗鱼登录，请确认登录完成后重试"
        elif result.code == "browser_launch_failed":
            message = f"{label} 专用登录窗口启动失败，请检查浏览器安装"
        elif result.code == "debug_endpoint_unavailable":
            message = f"{label} 专用登录状态读取失败：浏览器调试接口未就绪，请稍后重试或更新浏览器"
        elif result.code == "profile_busy":
            message = f"{label} 专用登录窗口仍在运行，请关闭专用窗口后重试"
        elif result.code == "profile_check_failed":
            message = f"无法确认 {label} 专用窗口是否已退出，请稍后重试"
        elif result.code == "login_timeout":
            message = f"等待超时；完成登录后关闭播放器专用 {label} 窗口，再点一次“登录斗鱼”即可同步"
        else:
            message = "未读取到播放器专用的斗鱼登录，请重新登录"
        shared.emit({
            "ok": False,
            "code": result.code,
            "browser": browser,
            "source": source,
            "message": message,
        })
        return 3
    try:
        count = save_cookie_file(cookie_file, result.cookies)
    except Exception:
        shared.emit({
            "ok": False,
            "code": "cookie_write_failed",
            "browser": browser,
            "message": "斗鱼 Cookie 无法写入，请检查播放器目录权限",
        })
        return 4
    payload = {
        "ok": True,
        "logged_in": True,
        "status": "ready",
        "browser": browser,
        "source": source,
        "cookie_count": count,
        "profile": "dedicated",
    }
    expiry = login_cookie_expiry(result.cookies)
    if expiry:
        payload["expires_in_days"] = max(0, int((expiry - time.time()) // 86400))
    shared.emit(payload)
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(add_help=False)
    subparsers = parser.add_subparsers(dest="command", required=True)
    status = subparsers.add_parser("status", add_help=False)
    status.add_argument("--cookie-file", required=True)
    login = subparsers.add_parser("login", add_help=False)
    login.add_argument("--cookie-file", required=True)
    login.add_argument("--browser", choices=("auto", "chrome", "edge"), default="auto")
    login.add_argument("--timeout", type=int, default=shared.LOGIN_TIMEOUT_DEFAULT)
    return parser


def main() -> int:
    args = build_parser().parse_args()
    cookie_file = pathlib.Path(args.cookie_file).resolve()
    if args.command == "status":
        return command_status(cookie_file)
    return command_login(cookie_file, args.browser, args.timeout)


if __name__ == "__main__":
    raise SystemExit(main())
