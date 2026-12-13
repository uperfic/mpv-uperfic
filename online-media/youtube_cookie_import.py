"""Local YouTube Cookie login/import helper for mpv-Uperfic.

Browser access is limited to the player's dedicated login profiles: explicit
account-menu login or one silent refresh after server-confirmed expiry.
The helper keeps only youtube.com cookies and never prints cookie values.
"""

from __future__ import annotations

import argparse
from contextlib import contextmanager
import http.cookiejar
import json
import os
import pathlib
import shutil
import subprocess
import sys
import time
import urllib.request

import websocket
from yt_dlp.cookies import YoutubeDLCookieJar
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from youtube_auth import validate_cookies, playback_proxy


AUTH_COOKIE_NAMES = {
    "SAPISID",
    "__Secure-1PAPISID",
    "__Secure-3PAPISID",
}
LOGIN_COOKIE_NAME = "LOGIN_INFO"
BROWSER_ORDER = ("chrome", "edge")
LOGIN_TIMEOUT_DEFAULT = 180
LOGIN_TIMEOUT_MIN = 30
LOGIN_TIMEOUT_MAX = 600
DEBUG_STARTUP_TIMEOUT = 15


@contextmanager
def login_operation():
    """Serialize all player exporters, including concurrent player instances."""
    folder = dedicated_profile_path("chrome").parent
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
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                acquired = True
            except OSError:
                pass
        yield acquired
    finally:
        # Closing releases the OS lock even if the helper is cancelled/killed.
        handle.close()


def dedicated_profile_running(profile: pathlib.Path) -> bool | None:
    """Inspect only occupancy of this dedicated profile, never terminate it.

    Chromium's launcher may exit after handing off to an existing browser, so
    Popen.poll() alone cannot tell whether its profile is safe to reopen.
    Only a boolean leaves PowerShell; no browser command lines are logged.
    """
    if os.name != "nt":
        try:
            target = profile.resolve()
        except OSError:
            return None
        try:
            entries = pathlib.Path("/proc").iterdir()
        except OSError:
            return None
        try:
            for entry in entries:
                if not entry.name.isdigit():
                    continue
                try:
                    args = (entry / "cmdline").read_bytes().split(b"\0")
                except OSError:
                    continue
                for index, arg in enumerate(args):
                    value = None
                    if arg.startswith(b"--user-data-dir="):
                        value = os.fsdecode(arg.split(b"=", 1)[1])
                    elif arg == b"--user-data-dir" and index + 1 < len(args):
                        value = os.fsdecode(args[index + 1])
                    if value:
                        try:
                            if pathlib.Path(value).resolve() == target:
                                return True
                        except OSError:
                            pass
        except OSError:
            return None
        return False
    script = r'''
$ErrorActionPreference = 'Stop'
$pattern = '(?i)(?:^|\s)"?--user-data-dir(?:=|\s+)"?' + [regex]::Escape($env:MPV_YOUTUBE_PROFILE) + '(?:"|\s|$)'
$active = @(Get-CimInstance Win32_Process -Filter "Name='chrome.exe' OR Name='msedge.exe'" | Where-Object { $_.CommandLine -match $pattern }).Count -gt 0
if ($active) { 'busy' } else { 'free' }
'''
    try:
        result = subprocess.run(
            ["powershell.exe", "-NoProfile", "-NonInteractive", "-Command", script],
            env={**os.environ, "MPV_YOUTUBE_PROFILE": str(profile.resolve())},
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0), timeout=8,
        )
        value = result.stdout.strip()
        if result.returncode == 0 and value in (b"busy", b"free"):
            return value == b"busy"
    except (OSError, subprocess.TimeoutExpired):
        pass
    return None


def emit(payload: dict) -> None:
    data = json.dumps(payload, ensure_ascii=False, separators=(",", ":"))
    sys.stdout.buffer.write(data.encode("utf-8"))
    sys.stdout.buffer.write(b"\n")
    sys.stdout.buffer.flush()


def is_youtube_domain(domain: str) -> bool:
    host = str(domain or "").lower().lstrip(".")
    return host == "youtube.com" or host.endswith(".youtube.com")


def is_live_cookie(cookie: http.cookiejar.Cookie, now: float | None = None) -> bool:
    now = time.time() if now is None else now
    return cookie.expires is None or cookie.expires > now


def filtered_youtube_cookies(cookies) -> list[http.cookiejar.Cookie]:
    return [
        cookie for cookie in cookies
        if is_youtube_domain(cookie.domain) and is_live_cookie(cookie)
    ]


def has_login_cookies(cookies) -> bool:
    names = {cookie.name for cookie in filtered_youtube_cookies(cookies)}
    return LOGIN_COOKIE_NAME in names and bool(names & AUTH_COOKIE_NAMES)


def load_cookie_file(path: pathlib.Path) -> list[http.cookiejar.Cookie]:
    if not path.is_file():
        return []
    jar = YoutubeDLCookieJar(str(path))
    jar.load(ignore_discard=True, ignore_expires=True)
    return filtered_youtube_cookies(jar)


def save_cookie_file(path: pathlib.Path, cookies) -> int:
    filtered = filtered_youtube_cookies(cookies)
    if not has_login_cookies(filtered):
        raise ValueError("YouTube login cookies were not found")
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name(f".{path.name}.tmp-{os.getpid()}")
    jar = YoutubeDLCookieJar(str(temporary))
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


class BrowserCookieResult:
    def __init__(self, cookies=None, code: str = "missing"):
        self.cookies = list(cookies or [])
        self.code = code


def browser_executables(browser: str) -> list[pathlib.Path]:
    if os.name != "nt":
        names = {
            "chrome": ("google-chrome", "google-chrome-stable", "chromium",
                       "chromium-browser", "chrome"),
            "edge": ("microsoft-edge", "microsoft-edge-stable", "msedge"),
        }.get(browser, ())
        found = []
        for name in names:
            executable = shutil.which(name)
            if executable:
                found.append(pathlib.Path(executable))
        return found
    local = pathlib.Path(os.environ.get("LOCALAPPDATA", ""))
    program = pathlib.Path(os.environ.get("PROGRAMFILES", ""))
    program_x86 = pathlib.Path(os.environ.get("PROGRAMFILES(X86)", ""))
    if browser == "chrome":
        relative = pathlib.Path("Google/Chrome/Application/chrome.exe")
    elif browser == "edge":
        relative = pathlib.Path("Microsoft/Edge/Application/msedge.exe")
    else:
        return []
    return [base / relative for base in (local, program, program_x86) if str(base)]


def find_browser_executable(browser: str) -> pathlib.Path | None:
    return next((path for path in browser_executables(browser) if path.is_file()), None)


def choose_browser(requested: str) -> tuple[str, pathlib.Path] | None:
    candidates = BROWSER_ORDER if requested == "auto" else (requested,)
    for browser in candidates:
        executable = find_browser_executable(browser)
        if executable:
            return browser, executable
    return None


def dedicated_profile_path(browser: str) -> pathlib.Path:
    """Keep the login profile outside the portable package and main browser."""
    folder = "Chrome" if browser == "chrome" else "Edge"
    if os.name != "nt":
        data = pathlib.Path(os.environ.get("XDG_DATA_HOME")
                            or (pathlib.Path.home() / ".local" / "share"))
        return data / "mpv-Uperfic" / "YouTubeLogin" / folder
    local = pathlib.Path(os.environ.get("LOCALAPPDATA", ""))
    if not str(local):
        local = pathlib.Path.home() / "AppData" / "Local"
    return local / "mpv-Uperfic" / "YouTubeLogin" / folder


def read_devtools_address(profile: pathlib.Path) -> str | None:
    """Read Chromium's localhost-only CDP endpoint without exposing cookies."""
    try:
        lines = (profile / "DevToolsActivePort").read_text(
            encoding="utf-8",
            errors="strict",
        ).splitlines()
        port = int(lines[0])
        path = lines[1]
    except (OSError, ValueError, IndexError, UnicodeError):
        return None
    if not 0 < port < 65536 or not path.startswith("/devtools/browser/"):
        return None
    return f"ws://127.0.0.1:{port}{path}"


def cdp_command(address: str, method: str) -> dict:
    connection = websocket.create_connection(
        address,
        timeout=2,
        suppress_origin=True,
        http_no_proxy=["127.0.0.1", "localhost"],
    )
    try:
        request_id = 1
        connection.send(json.dumps(
            {"id": request_id, "method": method},
            separators=(",", ":"),
        ))
        while True:
            response = json.loads(connection.recv())
            if response.get("id") != request_id:
                continue
            if response.get("error"):
                raise RuntimeError(str(response["error"].get("message", "CDP error")))
            result = response.get("result")
            return result if isinstance(result, dict) else {}
    finally:
        connection.close()


def cookie_from_cdp(item: dict) -> http.cookiejar.Cookie | None:
    try:
        name = str(item["name"])
        value = str(item["value"])
        domain = str(item["domain"])
    except (KeyError, TypeError, ValueError):
        return None
    if not name or not domain:
        return None
    expires_value = item.get("expires")
    try:
        expires = int(expires_value) if float(expires_value) > 0 else None
    except (TypeError, ValueError, OverflowError):
        expires = None
    path = str(item.get("path") or "/")
    rest = {"HttpOnly": None} if item.get("httpOnly") else {}
    return http.cookiejar.Cookie(
        version=0,
        name=name,
        value=value,
        port=None,
        port_specified=False,
        domain=domain,
        domain_specified=True,
        domain_initial_dot=domain.startswith("."),
        path=path,
        path_specified=True,
        secure=bool(item.get("secure")),
        expires=expires,
        discard=expires is None,
        comment=None,
        comment_url=None,
        rest=rest,
    )


def read_dedicated_cookies(profile: pathlib.Path) -> BrowserCookieResult:
    address = read_devtools_address(profile)
    if not address:
        return BrowserCookieResult(code="debug_endpoint_unavailable")
    try:
        result = cdp_command(address, "Storage.getCookies")
    except Exception:
        return BrowserCookieResult(code="debug_endpoint_unavailable")
    cookies = [
        cookie
        for item in result.get("cookies", [])
        if isinstance(item, dict) and (cookie := cookie_from_cdp(item)) is not None
    ]
    cookies = filtered_youtube_cookies(cookies)
    return BrowserCookieResult(
        cookies=cookies,
        code="ready" if has_login_cookies(cookies) else "login_pending",
    )


def close_dedicated_browser(profile: pathlib.Path) -> None:
    address = read_devtools_address(profile)
    if not address:
        return
    try:
        cdp_command(address, "Browser.close")
    except Exception:
        # Browser.close commonly drops the socket before returning a response.
        pass


def stop_hidden_browser(process, profile: pathlib.Path, address=None) -> None:
    """Stop only the helper-owned headless browser, never a user's browser."""
    if process.poll() is not None:
        return
    if address and address == read_devtools_address(profile):
        try:
            cdp_command(address, "Browser.close")
        except Exception:
            pass
    try:
        process.wait(timeout=5)
        return
    except (subprocess.TimeoutExpired, OSError):
        pass
    try:
        process.terminate()
        process.wait(timeout=2)
    except (subprocess.TimeoutExpired, OSError):
        pass


def extract_dedicated_cookies(
    executable: pathlib.Path,
    profile: pathlib.Path,
    proxy=None,
) -> BrowserCookieResult:
    """Read the closed dedicated profile through a localhost-only headless CDP."""
    running = dedicated_profile_running(profile)
    if running is not False:
        if running:
            # A cancelled helper can leave its headless browser running. Reuse
            # its existing endpoint without deleting it or closing that process.
            existing = read_dedicated_cookies(profile)
            if has_login_cookies(existing.cookies):
                return existing
        return BrowserCookieResult(code="profile_busy" if running else "profile_check_failed")
    try:
        (profile / "DevToolsActivePort").unlink(missing_ok=True)
    except OSError:
        return BrowserCookieResult(code="debug_endpoint_unavailable")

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
    creation_flags = getattr(subprocess, "CREATE_NO_WINDOW", 0)
    route = playback_proxy(proxy)
    if route:
        args.insert(-1, '--proxy-server=' + route)
    try:
        process = subprocess.Popen(
            args,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            creationflags=creation_flags,
        )
    except OSError:
        return BrowserCookieResult(code="debug_endpoint_unavailable")

    deadline = time.monotonic() + DEBUG_STARTUP_TIMEOUT
    result = BrowserCookieResult(code="debug_endpoint_unavailable")
    address = None
    while time.monotonic() < deadline:
        if process.poll() is not None:
            break
        address = read_devtools_address(profile)
        result = read_dedicated_cookies(profile)
        if has_login_cookies(result.cookies):
            break
        time.sleep(0.25)
    stop_hidden_browser(process, profile, address)
    if has_login_cookies(result.cookies):
        return BrowserCookieResult(result.cookies, "ready")
    if result.code != "debug_endpoint_unavailable":
        return BrowserCookieResult(result.cookies, "login_missing")
    return result


def dedicated_browser_login(
    browser: str,
    executable: pathlib.Path,
    profile: pathlib.Path,
    timeout: int,
    proxy=None,
) -> BrowserCookieResult:
    """Use a normal isolated window for login, then read it after user closes it."""
    login_url = (
        "https://accounts.google.com/ServiceLogin?service=youtube&"
        "continue=https%3A%2F%2Fwww.youtube.com%2F"
    )
    profile.mkdir(parents=True, exist_ok=True)
    args = [
        str(executable),
        f"--user-data-dir={profile}",
        "--disable-background-mode",
        "--no-first-run",
        "--no-default-browser-check",
        "--new-window",
        login_url,
    ]
    creation_flags = getattr(subprocess, "CREATE_NO_WINDOW", 0)
    route = playback_proxy(proxy)
    if route:
        args.insert(-1, '--proxy-server=' + route)
    running = dedicated_profile_running(profile)
    if running is None:
        return BrowserCookieResult(code="profile_check_failed")
    process = None
    if not running:
        try:
            process = subprocess.Popen(
                args, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL, creationflags=creation_flags,
            )
        except OSError:
            return BrowserCookieResult(code="browser_launch_failed")

    deadline = time.monotonic() + max(
        LOGIN_TIMEOUT_MIN,
        min(timeout, LOGIN_TIMEOUT_MAX),
    )
    while time.monotonic() < deadline:
        if (process is None or process.poll() is not None) and dedicated_profile_running(profile) is False:
            # The launcher and ALL profile processes have exited. A short delay
            # lets Chrome finish flushing cookies and release its profile lock.
            time.sleep(0.5)
            result = extract_dedicated_cookies(executable, profile, proxy)
            if result.code != "profile_busy":
                return result
        time.sleep(1)
    return BrowserCookieResult(code="login_timeout")


def command_status(cookie_file: pathlib.Path, proxy=None, js_runtime=None) -> int:
    if not cookie_file.is_file():
        emit({"ok": True, "logged_in": False, "status": "missing", "cookie_count": 0})
        return 0
    try:
        cookies = load_cookie_file(cookie_file)
    except Exception:
        emit({"ok": True, "logged_in": False, "status": "invalid", "cookie_count": 0})
        return 0
    if not has_login_cookies(cookies):
        emit({"ok": True, "logged_in": False, "status": "invalid", "cookie_count": len(cookies)})
        return 0
    result = validate_cookies(cookies, proxy=proxy, js_runtime=js_runtime)
    emit({**result, "cookie_count": len(cookies)})
    return 0


def refresh_saved_cookie(cookie_file, *, proxy=None, js_runtime=None):
    with login_operation() as acquired:
        if not acquired:
            return {'ok': False, 'logged_in': False, 'status': 'unavailable', 'validated': False}
        return _refresh_saved_cookie(cookie_file, proxy=proxy, js_runtime=js_runtime)


def _refresh_saved_cookie(cookie_file, *, proxy=None, js_runtime=None):
    """One silent refresh from existing dedicated profiles, never open login UI."""
    for browser in BROWSER_ORDER:
        executable = find_browser_executable(browser)
        profile = dedicated_profile_path(browser)
        if not executable or not profile.exists():
            continue
        result = extract_dedicated_cookies(executable, profile, proxy)
        if not has_login_cookies(result.cookies):
            continue
        validation = validate_cookies(result.cookies, proxy=proxy, js_runtime=js_runtime)
        if validation.get('ok'):
            save_cookie_file(cookie_file, result.cookies)
            return {**validation, 'browser': browser, 'profile': 'dedicated'}
    return {'ok': False, 'logged_in': False, 'status': 'expired', 'validated': False}


def command_login(cookie_file: pathlib.Path, requested_browser: str, timeout: int,
                  proxy=None, js_runtime=None, silent=False) -> int:
    with login_operation() as acquired:
        if not acquired:
            emit({'ok': False, 'code': 'login_busy', 'status': 'unavailable',
                  'message': '另一个播放器正在同步 YouTube 登录，请稍后重试'})
            return 3
        return _command_login(cookie_file, requested_browser, timeout, proxy, js_runtime, silent)


def _command_login(cookie_file: pathlib.Path, requested_browser: str, timeout: int,
                  proxy=None, js_runtime=None, silent=False) -> int:
    selection = choose_browser(requested_browser)
    if not selection:
        emit({
            "ok": False,
            "code": "browser_not_found",
            "message": "未找到 Chrome 或 Edge，请手工导入 Netscape Cookie 文件",
        })
        return 2
    browser, executable = selection

    profile = dedicated_profile_path(browser)

    # The dedicated Chromium profile is persistent by design.  Reuse it first
    # and export its current YouTube session invisibly; only open a visible
    # Google sign-in window when that profile truly has no usable login cookies.
    # This avoids repeatedly triggering Google account verification just to
    # refresh mpv-Uperfic's local Netscape cookie copy.
    source = "persistent-profile"
    result = extract_dedicated_cookies(executable, profile, proxy) if profile.exists() else BrowserCookieResult(code="missing")
    validation = validate_cookies(result.cookies, proxy=proxy, js_runtime=js_runtime) if has_login_cookies(result.cookies) else None
    # Search only the player's dedicated profiles; never silently inspect the
    # user's unrelated browser profiles. A readable DB is not a valid login.
    if requested_browser == "auto" and not (validation and validation.get("ok")):
        for candidate in BROWSER_ORDER:
            if candidate == browser:
                continue
            candidate_exe = find_browser_executable(candidate)
            candidate_profile = dedicated_profile_path(candidate)
            if not candidate_exe or not candidate_profile.exists():
                continue
            candidate_result = extract_dedicated_cookies(candidate_exe, candidate_profile, proxy)
            if not has_login_cookies(candidate_result.cookies):
                continue
            candidate_validation = validate_cookies(candidate_result.cookies, proxy=proxy, js_runtime=js_runtime)
            if candidate_validation.get("ok"):
                browser, executable, profile = candidate, candidate_exe, candidate_profile
                result, validation = candidate_result, candidate_validation
                break
    # A transport/challenge failure does not mean credentials need replacing.
    if validation and validation.get("status") == "unavailable":
        emit({**validation, "browser": browser, "profile": "dedicated", "source": source})
        return 3
    if not (validation and validation.get("ok")) and not silent:
        source = "interactive-login"
        result = dedicated_browser_login(browser, executable, profile, timeout, proxy)
        validation = validate_cookies(result.cookies, proxy=proxy, js_runtime=js_runtime) if has_login_cookies(result.cookies) else None

    if validation and not validation.get("ok"):
        emit({**validation, "browser": browser, "profile": "dedicated", "source": source})
        return 3

    if not has_login_cookies(result.cookies):
        browser_label = "Chrome" if browser == "chrome" else "Edge"
        if result.code == "login_missing":
            message = f"{browser_label} 专用窗口已关闭，但未检测到 YouTube 登录，请确认账号登录完成后重试"
        elif result.code == "browser_launch_failed":
            message = f"{browser_label} 专用登录窗口启动失败，请检查浏览器安装"
        elif result.code == "debug_endpoint_unavailable":
            message = f"{browser_label} 专用登录状态读取失败：浏览器调试接口未就绪，请稍后重试或更新浏览器"
        elif result.code == "profile_busy":
            message = f"{browser_label} 专用登录窗口仍在运行，请关闭专用窗口后同步"
        elif result.code == "profile_check_failed":
            message = f"无法确认 {browser_label} 专用窗口是否已退出，请稍后重试"
        elif result.code == "login_timeout":
            message = f"等待超时；完成登录后关闭播放器专用 {browser_label} 窗口，再点一次“获取登录”即可同步"
        else:
            message = "未读取到播放器专用的 YouTube 登录，请重新获取"
        emit({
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
        emit({
            "ok": False,
            "code": "cookie_write_failed",
            "browser": browser,
            "message": "YouTube Cookie 无法写入，请检查播放器目录权限",
        })
        return 4
    emit({
        "ok": True,
        "logged_in": True,
        "status": "ready",
        "browser": browser,
        "source": source,
        "cookie_count": count,
        "validated": True,
        "profile": "dedicated",
    })
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(add_help=False)
    subparsers = parser.add_subparsers(dest="command", required=True)
    status = subparsers.add_parser("status", add_help=False)
    status.add_argument("--cookie-file", required=True)
    login = subparsers.add_parser("login", add_help=False)
    login.add_argument("--cookie-file", required=True)
    login.add_argument("--browser", choices=("auto", "chrome", "edge"), default="auto")
    login.add_argument("--timeout", type=int, default=LOGIN_TIMEOUT_DEFAULT)
    login.add_argument("--silent", action="store_true")
    for command in (status, login):
        command.add_argument("--proxy", default=None)
        command.add_argument("--js-runtime")
    return parser


def main() -> int:
    args = build_parser().parse_args()
    cookie_file = pathlib.Path(args.cookie_file).resolve()
    if args.command == "status":
        return command_status(cookie_file, args.proxy, args.js_runtime)
    return command_login(cookie_file, args.browser, args.timeout, args.proxy, args.js_runtime, args.silent)


if __name__ == "__main__":
    raise SystemExit(main())
