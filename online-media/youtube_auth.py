"""Shared YouTube transport and server-side account validation.

Never log response bodies, cookie values, account identity or signed URLs.
"""
from __future__ import annotations

import os
from pathlib import Path
from urllib.parse import urlsplit

from yt_dlp import YoutubeDL
from yt_dlp.extractor.youtube import YoutubeIE


class QuietLogger:
    def debug(self, *args, **kwargs):
        pass
    info = warning = error = debug


def normalize_proxy(value):
    value = str(value or '').strip()
    if not value:
        return ''
    if '://' not in value:
        value = 'http://' + value
    try:
        p = urlsplit(value)
        if (p.scheme in ('http', 'https') and p.hostname and p.port
                and not p.username and not p.password
                and p.path in ('', '/') and not p.query and not p.fragment):
            return value.rstrip('/')
    except ValueError:
        pass
    return ''


def playback_proxy(explicit=None):
    if explicit is not None:
        return normalize_proxy(explicit)
    for key in ('HTTPS_PROXY', 'https_proxy', 'ALL_PROXY', 'all_proxy', 'HTTP_PROXY', 'http_proxy'):
        value = normalize_proxy(os.getenv(key))
        if value:
            return value
    if os.name == 'nt':
        try:
            import winreg
            with winreg.OpenKey(winreg.HKEY_CURRENT_USER, r'Software\Microsoft\Windows\CurrentVersion\Internet Settings') as key:
                if not winreg.QueryValueEx(key, 'ProxyEnable')[0]:
                    return ''
                value = winreg.QueryValueEx(key, 'ProxyServer')[0]
            if ';' in value:
                routes = dict(part.split('=', 1) for part in value.split(';') if '=' in part)
                value = routes.get('https', routes.get('http', ''))
            return normalize_proxy(value)
        except (OSError, ValueError):
            pass
    return ''


def youtube_options(timeout=12, proxy=None, js_runtime=None):
    runtime = Path(js_runtime) if js_runtime else Path(__file__).parent / 'runtime/deno'
    result = dict(quiet=True, no_warnings=True, logger=QuietLogger(), noplaylist=True,
                  skip_download=True, socket_timeout=timeout, retries=0,
                  extractor_retries=0, fragment_retries=0, proxy=playback_proxy(proxy))
    if runtime.is_file():
        result['js_runtimes'] = {'deno': {'path': str(runtime)}}
    return result


def validate_cookies(cookies, *, proxy=None, js_runtime=None, timeout=10):
    """Check YouTube's own login boolean, never infer it from local cookie names.

    The homepage is enough; no subscriptions/history or account identity is
    extracted. An unknown response or network challenge is not proof of expiry.
    Cookies stay in memory and the downloader has no cookiefile to overwrite.
    """
    try:
        with YoutubeDL(youtube_options(timeout, proxy, js_runtime)) as ydl:
            for cookie in cookies:
                ydl.cookiejar.set_cookie(cookie)
            ie = YoutubeIE(ydl)
            page = ie._download_webpage('https://www.youtube.com/', 'account-validation')
            config = ie.extract_ytcfg('account-validation', page)
            logged_in = config.get('LOGGED_IN')
            if logged_in is True:
                return {'ok': True, 'logged_in': True, 'status': 'ready', 'validated': True}
            if logged_in is False:
                return {'ok': False, 'logged_in': False, 'status': 'expired', 'validated': True,
                        'code': 'server_signed_out', 'message': 'YouTube 登录状态已失效，请重新登录'}
            return {'ok': False, 'logged_in': False, 'status': 'unavailable', 'validated': False,
                    'code': 'validation_unavailable', 'message': 'YouTube 未确认登录状态，请检查代理或重新登录'}
    except Exception:
        return {'ok': False, 'logged_in': False, 'status': 'unavailable', 'validated': False,
                'code': 'validation_network', 'message': '暂时无法验证 YouTube 账号，请检查代理线路'}
