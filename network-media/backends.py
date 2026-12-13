"""Read-only network library backends. Credentials never leave this process.

All public paths are literal, slash-separated paths relative to a profile root.
They are not URL-decoded here. Each transport does exactly one URL encoding at
its wire boundary. SMB sessions use a private connection pool, never OS mounts.
"""
from __future__ import annotations

import base64
from collections import OrderedDict
import hashlib
import hmac
import io
import logging
import os
from pathlib import Path
import posixpath
import re
import socket
import stat as stat_module
import sys
import threading
import time
from urllib.parse import quote, unquote, urlencode, urljoin, urlsplit, urlunsplit
import xml.etree.ElementTree as ET

_HERE = Path(__file__).resolve().parent
_VENDOR = str(_HERE / "vendor")
if _VENDOR not in sys.path:
    sys.path.insert(0, _VENDOR)
requests = HTTPBasicAuth = HTTPDigestAuth = None


def _load_http():
    global requests, HTTPBasicAuth, HTTPDigestAuth
    if requests is None:
        # The short-lived loopback RPC client imports this module for error
        # types, but never opens cloud HTTP. Load the transport only when used.
        import requests as http_requests
        from requests.auth import HTTPBasicAuth as basic_auth, HTTPDigestAuth as digest_auth
        HTTPBasicAuth, HTTPDigestAuth = basic_auth, digest_auth
        requests = http_requests

TIMEOUT = (8, 35)
METADATA_BUDGET = 30
MAX_METADATA = 16 * 1024 * 1024
MAX_ENTRIES = 100000
_ARCHIVES = {".zip", ".7z", ".rar", ".tar", ".tgz", ".gz", ".bz2", ".xz", ".iso"}


class BackendError(Exception):
    def __init__(self, code, message, **details):
        super().__init__(message)
        self.code = code
        self.message = message
        self.details = details


def _fail(code, message, **details):
    raise BackendError(code, message, **details)


def _path(value):
    value = str(value or "/")
    if any(ord(c) < 32 or ord(c) == 127 for c in value) or "\\" in value:
        _fail("invalid_path", "路径包含无效字符")
    parts = value.split("/")
    if any(p in (".", "..") for p in parts):
        _fail("invalid_path", "路径不能包含上级或相对目录")
    return "/" + "/".join(p for p in parts if p)


def _name(value):
    return (isinstance(value, str) and value not in ("", ".", "..")
            and not any(c in value for c in ("/", "\\"))
            and not any(ord(c) < 32 or ord(c) == 127 for c in value))


def _join(root, path):
    root, path = _path(root), _path(path)
    return root.rstrip("/") + path if path != "/" else root


def _inside(root, target):
    root, target = root.rstrip("/") or "/", target.rstrip("/") or "/"
    return root == "/" or target == root or target.startswith(root + "/")


def _integer(value, default=0):
    try:
        number = int(value)
        return number if number >= 0 else default
    except (ValueError, TypeError, OverflowError):
        return default


def _entry(name, directory, size=0, modified=None):
    return {"name": name, "directory": bool(directory), "size": _integer(size, -1),
            "modified": modified, "archive": not directory and Path(name).suffix.lower() in _ARCHIVES}


def _window(offset, length):
    try:
        offset = int(offset)
        length = None if length is None else int(length)
    except (TypeError, ValueError, OverflowError):
        _fail("invalid_range", "读取范围无效")
    if offset < 0 or length is not None and length < 0:
        _fail("invalid_range", "读取范围无效")
    return offset, length


def _translate(exc):
    if isinstance(exc, BackendError):
        return exc
    _load_http()
    if isinstance(exc, requests.exceptions.SSLError):
        return BackendError("tls_error", "服务器证书验证失败，请检查地址和证书")
    if isinstance(exc, (TimeoutError, socket.timeout, requests.exceptions.Timeout)):
        return BackendError("timeout", "连接或读取超时，请检查服务器与网络")
    if isinstance(exc, (FileNotFoundError,)) or getattr(exc, "errno", None) == 2:
        return BackendError("not_found", "文件或目录不存在")
    if isinstance(exc, PermissionError) or getattr(exc, "errno", None) == 13:
        return BackendError("permission_denied", "没有访问该文件或目录的权限")
    return BackendError("connection_failed", "连接或读取失败，请检查地址、端口、权限与网络")


class _Stream:
    """Bounded stream with deterministic ownership and sanitized IO errors."""
    def __init__(self, source, length=None, closer=None, range_supported=True):
        self.source = source
        self.remaining = length
        self.closer = closer
        self.range_supported = range_supported
        self.closed = False

    def read(self, size=-1):
        if self.closed or self.remaining == 0:
            return b""
        if self.remaining is not None and (size < 0 or size > self.remaining):
            size = self.remaining
        try:
            data = self.source.read(size)
        except Exception as exc:
            self.close()
            raise _translate(exc) from None
        if self.remaining is not None:
            self.remaining -= len(data)
        if not data:
            self.close()
        return data

    def close(self):
        if self.closed:
            return
        self.closed = True
        try:
            self.source.close()
        finally:
            if self.closer:
                try:
                    self.closer()
                except Exception:
                    pass

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()


class _Base:
    def __init__(self, profile):
        self.profile = dict(profile)
        self.root = _path(profile.get("root", "/"))

    def close(self):
        pass

    def list_archive(self, path, inner_path="/"):
        _fail("archive_unsupported", "此连接不提供压缩包目录预览，可直接打开原文件")

    def open_archive(self, archive_path, inner_path, offset=0, length=None):
        _fail("archive_unsupported", "此连接不提供压缩包内部文件读取")


def _http_address(profile):
    address = str(profile.get("address", "")).strip()
    try:
        parsed = urlsplit(address)
        port = parsed.port
    except ValueError:
        _fail("invalid_address", "服务器地址或端口格式无效")
    if parsed.scheme.lower() not in ("http", "https") or not parsed.hostname:
        _fail("invalid_address", "请填写完整的 HTTP 或 HTTPS 服务器地址")
    if parsed.username is not None or parsed.password is not None:
        _fail("invalid_address", "请在账号和密码字段中填写凭据")
    if parsed.query or parsed.fragment or any(ord(c) < 32 for c in address):
        _fail("invalid_address", "服务器地址不能包含查询参数或片段")
    path = _path(unquote(parsed.path, errors="strict"))
    if profile.get("port"):
        try:
            port = int(profile["port"])
            if not 0 < port < 65536:
                raise ValueError
        except (TypeError, ValueError):
            _fail("invalid_address", "服务器端口无效")
    host = parsed.hostname
    host = "[" + host + "]" if ":" in host else host
    netloc = host + (":" + str(port) if port else "")
    return urlunsplit((parsed.scheme.lower(), netloc, quote(path.rstrip("/"), safe="/"), "", ""))


def _origin(url):
    p = urlsplit(url)
    if p.scheme not in ("http", "https") or not p.hostname or p.username is not None:
        _fail("invalid_response", "服务器返回了无效的下载地址")
    try:
        return p.scheme, p.hostname.lower(), p.port or (443 if p.scheme == "https" else 80)
    except ValueError:
        _fail("invalid_response", "服务器返回了无效的下载端口")


class _HTTP(_Base):
    def __init__(self, profile):
        super().__init__(profile)
        self.base = _http_address(profile)
        self.origin = _origin(self.base)
        _load_http()
        self.session = requests.Session()
        self.session.trust_env = False
        self.session.headers.update({"User-Agent": "mpv-Uperfic/network-media", "Accept-Encoding": "identity"})
        self.lock = threading.RLock()
        self.auth = None if profile.get("auth") == "anonymous" or not profile.get("username") else HTTPBasicAuth(
            str(profile.get("username", "")), str(profile.get("password", "")))

    def _request(self, method, url, *, headers=None, json=None, data=None, stream=False,
                 auth=None, external=False, deadline=None):
        current = url
        extra_session = None
        request_headers = dict(headers or {})
        deadline = deadline or time.monotonic() + (45 if stream else METADATA_BUDGET)
        try:
            for _ in range(6):
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    _fail("timeout", "服务器响应超时，请稍后重试")
                timeout = (min(TIMEOUT[0], remaining), min(TIMEOUT[1] if stream else 20, remaining))
                same_origin = _origin(current) == self.origin
                if urlsplit(url).scheme == "https" and urlsplit(current).scheme != "https":
                    _fail("redirect_blocked", "服务器尝试跳转到不安全的 HTTP 地址")
                if not same_origin and not external:
                    _fail("redirect_blocked", "服务器跳转到其它地址，请填写最终服务器地址", reason='cross_origin')
                if same_origin:
                    session = self.session
                    request_auth = auth
                    send_headers = request_headers
                else:
                    if extra_session is None:
                        extra_session = requests.Session()
                        extra_session.trust_env = False
                        extra_session.headers.update({"Accept-Encoding": "identity"})
                    session, request_auth = extra_session, None
                    send_headers = {k: v for k, v in request_headers.items()
                                    if k.lower() not in ("authorization", "cookie", "proxy-authorization")}
                with self.lock:
                    response = session.request(method, current, headers=send_headers, json=json, data=data,
                                               auth=request_auth, timeout=timeout, stream=True, allow_redirects=False)
                    challenge = response.headers.get("WWW-Authenticate", "").lower()
                    if same_origin and response.status_code == 401 and isinstance(request_auth, HTTPBasicAuth) and "digest" in challenge:
                        response.close()
                        request_auth = HTTPDigestAuth(str(self.profile.get("username", "")), str(self.profile.get("password", "")))
                        if auth is self.auth:
                            self.auth = request_auth
                        auth = request_auth
                        response = session.request(method, current, headers=send_headers, json=json, data=data,
                                                   auth=request_auth, timeout=timeout, stream=True, allow_redirects=False)
                if response.status_code not in (301, 302, 303, 307, 308):
                    if extra_session:
                        # Response owns its live connection; closing a Session only releases idle pools.
                        extra_session.close()
                    if not stream:
                        content = bytearray()
                        for chunk in response.iter_content(65536):
                            if time.monotonic() > deadline:
                                response.close()
                                _fail("timeout", "读取目录信息超时，请稍后重试")
                            content.extend(chunk)
                            if len(content) > MAX_METADATA:
                                response.close()
                                _fail("response_too_large", "服务器返回的目录信息过大")
                        response._content = bytes(content)
                        response._content_consumed = True
                    return response
                target = response.headers.get("Location", "")
                response.close()
                if not target:
                    _fail("invalid_response", "服务器跳转地址为空")
                current = urljoin(current, target)
                if method not in ("GET", "HEAD") and response.status_code in (301, 302, 303):
                    # Changing a DAV/API POST into GET would hide an incorrect endpoint.
                    _fail("redirect_blocked", "服务器接口发生跳转，请使用最终连接地址")
            _fail("redirect_loop", "服务器跳转次数过多")
        except BackendError:
            raise
        except Exception as exc:
            raise _translate(exc) from None
        finally:
            if extra_session:
                extra_session.close()

    def _check(self, response, accepted=(200, 206, 207)):
        code = response.status_code
        if code in accepted:
            return response
        response.close()
        if code == 401:
            _fail("auth_failed", "认证失败，请检查账号、密码或应用密码", status=code)
        if code == 403:
            _fail("permission_denied", "服务器拒绝访问，请检查目录权限", status=code)
        if code == 404:
            _fail("not_found", "文件、目录或服务接口不存在，请检查地址与路径", status=code)
        if code == 405:
            _fail("method_not_allowed", "该地址不支持所需协议，请检查连接类型和服务路径", status=code)
        if code == 416:
            _fail("range_not_satisfiable", "读取位置超出文件范围", status=code)
        _fail("http_error", "服务器请求失败（HTTP " + str(code) + "）", status=code)

    def _open_url(self, url, offset=0, length=None, headers=None, auth=None, external=True):
        offset, length = _window(offset, length)
        if length == 0:
            return _Stream(io.BytesIO())
        headers = dict(headers or {})
        headers["Accept-Encoding"] = "identity"
        if offset or length is not None:
            headers["Range"] = "bytes=" + str(offset) + "-" + (str(offset + length - 1) if length is not None else "")
        response = self._check(self._request("GET", url, headers=headers, auth=auth, stream=True, external=external), (200, 206))
        if response.headers.get("Content-Encoding", "identity").lower() not in ("identity", ""):
            response.close()
            _fail("invalid_range", "服务器压缩了文件响应，无法安全定位播放")
        if response.status_code == 206:
            match = re.fullmatch(r"bytes (\d+)-(\d+)/(\d+|\*)", response.headers.get("Content-Range", ""), re.I)
            if not match or int(match[1]) != offset or int(match[2]) < offset:
                response.close()
                _fail("invalid_range", "服务器返回了不匹配的文件读取范围")
            actual_length = int(match[2]) - offset + 1
            if length is not None:
                length = min(length, actual_length)
        elif offset:
            response.close()
            _fail("range_not_supported", "服务器不支持定位读取，此文件只能从头顺序播放")
        response.raw.decode_content = False
        stream = _Stream(response.raw, length, response.close, response.status_code == 206)
        stream.headers = dict(response.headers)
        stream.status_code = response.status_code
        return stream

    def _size_url(self, url, auth=None, deadline=None):
        response = self._check(self._request("GET", url, headers={"Range": "bytes=0-0", "Accept-Encoding": "identity"},
            auth=auth, stream=True, external=True, deadline=deadline), (200, 206))
        try:
            if response.headers.get("Content-Encoding", "identity").lower() not in ("identity", ""):
                return -1
            if response.status_code == 206:
                match = re.fullmatch(r"bytes 0-0/(\d+)", response.headers.get("Content-Range", ""), re.I)
                return int(match[1]) if match else -1
            return _integer(response.headers.get("Content-Length"), -1)
        finally:
            # Probe headers only. An upstream that ignores Range must not cause
            # downloading an entire film just to discover its length.
            response.close()

    def close(self):
        self.session.close()


class WebDAVBackend(_HTTP):
    _PROP = b'<?xml version="1.0" encoding="utf-8"?><d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/><d:getcontentlength/><d:getlastmodified/></d:prop></d:propfind>'

    def _url(self, path):
        return self.base.rstrip("/") + quote(_join(self.root, path), safe="/")

    def _propfind(self, path, depth):
        response = self._check(self._request("PROPFIND", self._url(path), auth=self.auth, data=self._PROP,
            headers={"Depth": str(depth), "Content-Type": "application/xml; charset=utf-8"}), (207, 200))
        if b"<!DOCTYPE" in response.content.upper() or b"<!ENTITY" in response.content.upper():
            _fail("invalid_response", "服务器返回了不安全的目录格式")
        try:
            tree = ET.fromstring(response.content)
        except ET.ParseError:
            _fail("invalid_response", "服务器没有返回有效的 WebDAV 目录，请检查服务地址")
        if tree.tag != "{DAV:}multistatus":
            _fail("invalid_response", "服务器地址不是有效的 WebDAV 目录")
        rows = []
        requested_url = self._url(path)
        requested = _path(unquote(urlsplit(requested_url).path, errors="strict"))
        for node in tree.findall("{DAV:}response"):
            href = node.findtext("{DAV:}href", "")
            resolved = urljoin(requested_url.rstrip("/") + "/", href)
            if _origin(resolved) != self.origin:
                continue
            try:
                remote = _path(unquote(urlsplit(resolved).path, errors="strict"))
            except (BackendError, UnicodeError):
                continue
            prop = None
            for ps in node.findall("{DAV:}propstat"):
                if re.search(r"\s2\d\d(?:\s|$)", ps.findtext("{DAV:}status", "")):
                    part = ps.find("{DAV:}prop")
                    if part is not None:
                        if prop is None:
                            prop = ET.Element("{DAV:}prop")
                        prop.extend(list(part))
            if prop is None:
                continue
            directory = prop.find("{DAV:}resourcetype/{DAV:}collection") is not None
            size = _integer(prop.findtext("{DAV:}getcontentlength"), -1)
            modified = prop.findtext("{DAV:}getlastmodified")
            if remote == requested:
                rows.append((None, _entry("", directory, size, modified)))
            elif depth and posixpath.dirname(remote) == requested:
                name = posixpath.basename(remote)
                if _name(name):
                    rows.append((name, _entry(name, directory, size, modified)))
            if len(rows) > MAX_ENTRIES:
                _fail("response_too_large", "目录条目过多，请缩小起始目录")
        return rows

    def list(self, path, refresh=False):
        rows = self._propfind(path, 1)
        if any(name is None and not row["directory"] for name, row in rows):
            _fail("not_directory", "起始路径不是目录，请选择有效的目录路径")
        seen = set()
        return [row for name, row in rows if name is not None and not (name in seen or seen.add(name))]

    def stat(self, path):
        for name, row in self._propfind(path, 0):
            if name is None:
                if row["size"] < 0 and not row["directory"]:
                    try:
                        row["size"] = self._size_url(self._url(path), auth=self.auth,
                                                     deadline=time.monotonic() + 15)
                    except BackendError:
                        pass
                return {"size": row["size"], "modified": row["modified"], "directory": row["directory"]}
        _fail("not_found", "服务器未返回该文件的信息")

    def open(self, path, offset=0, length=None):
        return self._open_url(self._url(path), offset, length, auth=self.auth)


def _alist_hash(data):
    for field in ('hash_info', 'hashinfo'):
        values = data.get(field)
        if isinstance(values, str):
            try:
                import json
                values = json.loads(values)
            except (ValueError, TypeError):
                continue
        if isinstance(values, dict):
            normalized = {str(k).lower().replace('-', ''): v for k, v in values.items()}
            for name, size in (('sha256', 64), ('sha1', 40), ('md5', 32)):
                value = normalized.get(name)
                if isinstance(value, str) and re.fullmatch(r'[a-fA-F0-9]{' + str(size) + '}', value):
                    return name, value.lower()
    return None


def _alist_playback_id(value):
    if (not isinstance(value, str) or not value or len(value) > 160
            or any(ord(c) < 33 or ord(c) == 127 for c in value)):
        _fail('invalid_session', '播放会话标识无效')
    return value


class _AListResolved:
    """One HTTP request's metadata and link; never a shared signed-URL cache."""
    def __init__(self, backend, path, playback=None):
        if playback is not None:
            playback = _alist_playback_id(playback)
        self.backend, self.path = backend, _path(path)
        self.data = backend._get(self.path)
        self.info = self._info(self.data)
        self.identity = _alist_hash(self.data)
        self.route = self._route(self.data)
        self.dav_compat = False
        self.playback = None
        fingerprint = (self.info['size'], str(self.info['modified']), self.identity)
        self.fingerprint = fingerprint
        with backend.route_lock:
            if playback is not None:
                session = backend.playback_sessions.get(playback)
                if session and session['path'] == self.path:
                    if session['metadata'] is not None and session['metadata'] != fingerprint:
                        session.update(route=None, fingerprint=None)
                        session['version'] += 1
                        backend.route_preferences.pop(self.path, None)
                    session['metadata'] = fingerprint
                    self.playback = (playback, session, session['version'])
                    if session['route'] == 'webdav' and session['fingerprint'] == fingerprint:
                        self.dav_compat, self.route = True, 'webdav'
            preference = backend.route_preferences.get(self.path)
            if preference and preference[0] > time.monotonic() and preference[1] == fingerprint:
                self.dav_compat, self.route = True, 'webdav'
        if self.info['size'] < 0 and not self.info['directory']:
            try:
                url, auth = backend._download(self.data, self.path)
                self.info['size'] = backend._size_url(url, auth=auth, deadline=time.monotonic() + 15)
            except BackendError:
                pass

    @staticmethod
    def _info(data):
        return {'size': _integer(data.get('size'), -1), 'modified': data.get('modified'),
                'directory': bool(data.get('is_dir'))}

    @staticmethod
    def _route(data):
        return 'raw' if data.get('raw_url') else ('signed' if data.get('sign') else 'webdav')

    def refresh(self, require_identity=False, etag=None):
        data = self.backend._get(self.path)
        info = self._info(data)
        if (info['directory'] or info['size'] < 0 or info['size'] != self.info['size']
                or self.identity and _alist_hash(data) != self.identity):
            self.forget_dav()
            _fail('file_changed', '文件信息已变化，请重新打开影片，避免续读到不同文件')
        if require_identity and not self.identity and not etag:
            _fail('recovery_unavailable', '此文件未提供可核对的版本信息，请重新打开影片')
        self.data, self.route = data, 'webdav' if self.dav_compat else self._route(data)

    def open(self, offset=0, length=None):
        if self.info['directory']:
            _fail('invalid_path', '请选择媒体文件')
        return _AListRead(self, *_window(offset, length))

    def compatible_url(self):
        if self.dav_compat:
            return self.backend.base + '/dav' + quote(self.backend._remote(self.path), safe='/'), self.backend.auth
        return self.backend._download(self.data, self.path)

    def use_dav(self):
        self.dav_compat, self.route = True, 'webdav'

    def remember_dav(self):
        fingerprint = self.fingerprint
        with self.backend.route_lock:
            if self.playback:
                key, session, version = self.playback
                if self.backend.playback_sessions.get(key) is not session or session['version'] != version:
                    return
            previous = self.backend.route_preferences.get(self.path)
            now = time.monotonic()
            if not previous or previous[0] <= now or previous[1] != fingerprint:
                self.backend.route_preferences[self.path] = (now + 60, fingerprint)
            self.backend.route_preferences.move_to_end(self.path)
            while len(self.backend.route_preferences) > 128:
                self.backend.route_preferences.popitem(last=False)
            if self.playback:
                key, session, version = self.playback
                # An ended/evicted session (or reuse of its opaque ID) cannot
                # be resurrected by a request that completed late.
                if self.backend.playback_sessions.get(key) is session and session['version'] == version:
                    session.update(route='webdav', fingerprint=fingerprint)

    def forget_dav(self):
        with self.backend.route_lock:
            if self.playback:
                key, session, version = self.playback
                if self.backend.playback_sessions.get(key) is not session or session['version'] != version:
                    return
                session.update(route=None, fingerprint=None, metadata=None)
                session['version'] += 1
            self.backend.route_preferences.pop(self.path, None)


class _AListRead:
    def __init__(self, resolved, offset, length):
        self.resolved, self.offset, self.length = resolved, offset, length
        self.delivered, self.recovery_count, self.closed = 0, 0, False
        self.etag, self.source = None, None
        self.range_supported = False
        self.preferred_dav_attempted = False
        # Keep DAV and API failures outside raw-link recovery: an API refusal
        # must never be mistaken for an expired CDN URL.
        self.source = self._initial_open()
        if self.source is not None:
            return
        try:
            self.source = self._open()
        except BackendError as exc:
            failure = exc
            status = exc.details.get('status')
            if status not in (401, 403, 410, 412) or resolved.route == 'webdav':
                raise
            if status in (401, 403, 410):
                if self.recovery_count:
                    raise
                self.recovery_count = 1
                resolved.refresh()
                try:
                    self.source = self._open()
                except BackendError as retried:
                    if retried.details.get('status') not in (401, 403, 410, 412):
                        raise
                    failure = retried
            if self.source is None:
                if self.preferred_dav_attempted:
                    raise failure
                # Metadata access already succeeded. Before delivering bytes,
                # let this same OpenList enforce its DAV read policy, as the
                # legacy entry does. Never carry CDN credentials into DAV.
                resolved.use_dav()
                self.source = self._open()

    @property
    def route(self):
        return self.resolved.route

    def _initial_open(self):
        resolved = self.resolved
        # The legacy Quark entry uses authenticated OpenList DAV. Its external
        # raw URL can stall before returning 412, including for a one-byte GET.
        # Prefer that existing route only for explicitly identified Quark files.
        if (self.length == 0 or resolved.dav_compat or resolved.route != 'raw'
                or str(resolved.data.get('provider', '')).casefold() != 'quark'):
            return None
        url, _ = resolved.compatible_url()
        if _origin(url) == resolved.backend.origin:
            return None
        self.preferred_dav_attempted = True
        resolved.use_dav()
        try:
            # A DAV redirect must not silently repeat the same slow CDN leg.
            return self._open(same_origin=True)
        except BackendError as exc:
            status = exc.details.get('status')
            redirected = exc.code == 'redirect_blocked' and exc.details.get('reason') == 'cross_origin'
            if status not in (401, 403, 404, 405, 410, 501) and not redirected:
                raise
            # Only an unsuccessful, speculative DAV attempt may return to raw.
            # Successful cached DAV keeps its original failure semantics.
            resolved.dav_compat = False
            resolved.route = resolved._route(resolved.data)
            if status in (401, 403):
                self.recovery_count = 1
                resolved.refresh()
            return None

    def _open(self, same_origin=False):
        url, auth = self.resolved.compatible_url()
        offset = self.offset + self.delivered
        remaining = None if self.length is None else self.length - self.delivered
        headers = {'If-Match': self.etag} if self.etag else None
        try:
            options = {'external': False} if same_origin else {}
            source = self.resolved.backend._open_url(url, offset, remaining, headers=headers, auth=auth, **options)
        except Exception:
            if self.resolved.dav_compat:
                self.resolved.forget_dav()
            raise
        try:
            values = {k.lower(): v for k, v in getattr(source, 'headers', {}).items()}
            kind = values.get('content-type', '').split(';', 1)[0].strip().lower()
            if kind in ('text/html', 'application/json', 'application/xml', 'text/xml', 'application/xhtml+xml'):
                _fail('invalid_response', '服务器返回了错误页面，请检查文件权限或重新打开影片')
            size = self.resolved.info['size']
            if getattr(source, 'status_code', None) == 206:
                match = re.fullmatch(r'bytes (\d+)-(\d+)/(\d+|\*)', values.get('content-range', ''), re.I)
                if (not match or int(match[1]) != offset or int(match[2]) < offset
                        or size >= 0 and (match[3] == '*' or int(match[3]) != size)
                        or remaining is not None and int(match[2]) > offset + remaining - 1):
                    _fail('invalid_range', '服务器返回的读取范围与文件信息不符，请重新打开影片')
            elif size >= 0 and values.get('content-length') and int(values['content-length']) != size:
                _fail('file_changed', '文件长度与服务器信息不符，请刷新目录后重新打开')
            value = values.get('etag', '')
            strong = value if re.fullmatch(r'"[^"\x00-\x20\x7f]+"', value) else None
            if self.etag and strong != self.etag:
                _fail('file_changed', '服务器文件版本已变化，请重新打开影片')
            if strong:
                self.etag = strong
            self.range_supported = source.range_supported
            if self.resolved.dav_compat:
                self.resolved.remember_dav()
            return source
        except Exception:
            source.close()
            if self.resolved.dav_compat:
                self.resolved.forget_dav()
            raise

    def _recover(self):
        if self.recovery_count or self.resolved.info['size'] < 0:
            _fail('read_interrupted', '媒体读取中断，请检查网络或重新打开影片')
        self.recovery_count += 1
        if self.source:
            self.source.close()
        self.resolved.refresh(require_identity=True, etag=self.etag)
        self.source = self._open()

    def read(self, size=-1):
        if self.closed:
            return b''
        expected = self.length
        if expected is None and self.resolved.info['size'] >= 0:
            expected = max(0, self.resolved.info['size'] - self.offset)
        if expected is not None and self.delivered >= expected:
            return b''
        if expected is not None and (size < 0 or size > expected - self.delivered):
            size = expected - self.delivered
        try:
            try:
                data = self.source.read(size)
            except BackendError as exc:
                if exc.code not in ('connection_failed', 'timeout', 'read_interrupted'):
                    raise
                self._recover()
                data = self.source.read(size)
            if not data and expected is not None and self.delivered < expected:
                self._recover()
                data = self.source.read(size)
                if not data:
                    _fail('read_interrupted', '媒体响应提前结束，请重新打开影片')
            self.delivered += len(data)
            return data
        except Exception:
            if self.resolved.dav_compat:
                self.resolved.forget_dav()
            self.close()
            raise

    def close(self):
        if not self.closed:
            self.closed = True
            if self.source:
                self.source.close()

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()


class AListBackend(_HTTP):
    def __init__(self, profile):
        super().__init__(profile)
        self.token = None
        self.token_lock = threading.RLock()
        self.route_lock = threading.RLock()
        self.archive_cache = {}
        self.route_preferences = OrderedDict()
        self.playback_sessions = OrderedDict()

    def begin_playback(self, path, session):
        path = _path(path)
        session = _alist_playback_id(session)
        with self.route_lock:
            existing = self.playback_sessions.get(session)
            if existing is not None:
                if existing['path'] != path:
                    _fail('invalid_session', '播放会话已绑定其它文件')
                return
            self.playback_sessions[session] = dict(path=path, fingerprint=None, route=None, metadata=None, version=0)
            while len(self.playback_sessions) > 16:
                self.playback_sessions.popitem(last=False)

    def end_playback(self, session):
        with self.route_lock:
            self.playback_sessions.pop(_alist_playback_id(session), None)

    def _login(self, deadline=None):
        if self.profile.get("auth") == "anonymous" or not self.profile.get("username"):
            self.token = ""
            return
        response = self._check(self._request("POST", self.base + "/api/auth/login", json={
            "username": str(self.profile.get("username", "")), "password": str(self.profile.get("password", ""))}, deadline=deadline), (200,))
        try:
            result = response.json()
        except ValueError:
            _fail("invalid_response", "服务器没有返回有效的 AList/OpenList 登录信息")
        if not isinstance(result, dict) or result.get("code") != 200 or not isinstance(result.get("data"), dict) or not result["data"].get("token"):
            _fail("auth_failed", "AList/OpenList 登录失败，请检查账号、密码及认证设置")
        self.token = str(result["data"]["token"])

    def _api(self, endpoint, body, deadline=None):
        with self.token_lock:
            deadline = deadline or time.monotonic() + METADATA_BUDGET
            if self.token is None:
                self._login(deadline)
            for attempt in range(2):
                response = self._request("POST", self.base + endpoint, json=body,
                                         headers={"Authorization": self.token} if self.token else {}, deadline=deadline)
                try:
                    result = response.json()
                except ValueError:
                    self._check(response, (200,))
                    _fail("invalid_response", "服务器返回了无效的 AList/OpenList 信息")
                if not isinstance(result, dict):
                    _fail("invalid_response", "服务器返回了无效的 AList/OpenList 信息")
                if response.status_code == 401 or result.get("code") == 401:
                    if not attempt and self.profile.get("auth") != "anonymous" and self.profile.get("username"):
                        self._login(deadline)
                        continue
                    _fail("auth_failed", "AList/OpenList 认证失败，请重新检查登录信息")
                self._check(response, (200,))
                code = result.get("code")
                if code == 403:
                    _fail("permission_denied", "AList/OpenList 拒绝访问，请检查目录权限")
                if code != 200 or not isinstance(result.get("data"), dict):
                    _fail("api_error", "AList/OpenList 无法完成此请求，请检查路径、权限或服务能力", status=code)
                return result["data"]

    def _remote(self, path):
        return _join(self.root, path)

    def list(self, path, refresh=False):
        return self._list_entries(path, refresh)

    def list_controlled(self, path, refresh=False, *, check_cancel=None):
        # Keep older subclasses and per-instance list overrides on their own
        # public contract; request controls must never become backend state.
        if getattr(self.list, '__func__', None) is not AListBackend.list:
            return self.list(path, refresh=refresh)
        return self._list_entries(path, refresh, check_cancel)

    def _list_entries(self, path, refresh=False, check_cancel=None):
        result, seen = [], set()
        page = 1
        deadline = time.monotonic() + 38
        while True:
            if check_cancel is not None:
                check_cancel()
            body = {"path": self._remote(path), "password": "", "page": page, "per_page": 200, "refresh": bool(refresh and page == 1)}
            try:
                data = self._api("/api/fs/list", body, deadline)
            except BackendError as exc:
                if page == 1 and refresh and exc.code in ("permission_denied", "api_error"):
                    if check_cancel is not None:
                        check_cancel()
                    body["refresh"] = False
                    data = self._api("/api/fs/list", body, deadline)
                else:
                    raise
            if check_cancel is not None:
                check_cancel()
            content = data.get("content") or []
            if not isinstance(content, list):
                _fail("invalid_response", "服务器返回了无效的目录内容")
            added = 0
            for item in content:
                if not isinstance(item, dict) or not _name(item.get("name")):
                    continue
                key = (item["name"], bool(item.get("is_dir")))
                if key in seen:
                    continue
                seen.add(key)
                result.append(_entry(item["name"], item.get("is_dir"), item.get("size"), item.get("modified") or item.get("updated_at")))
                added += 1
            total = _integer(data.get("total"), -1)
            if total >= 0 and len(result) >= total or total < 0 and len(content) < 200:
                break
            if not content:
                if total > len(result):
                    _fail("invalid_response", "服务器分页提前结束，目录信息不完整")
                break
            if not added:
                _fail("pagination_failed", "服务器未正确处理目录分页，已停止读取不完整目录")
            if len(result) >= MAX_ENTRIES or page >= 500:
                _fail("response_too_large", "目录条目过多，请缩小起始目录")
            page += 1
        return result

    def _get(self, path):
        return self._api("/api/fs/get", {"path": self._remote(path), "password": ""})

    def stat(self, path):
        return self.resolve(path).info

    def resolve(self, path, playback=None):
        return _AListResolved(self, path, playback)

    def _download(self, data, path):
        raw = str(data.get("raw_url") or "")
        if raw:
            url = urljoin(self.base + "/", raw)
            # raw_url is already signed by the storage driver. Do not attach the
            # account's token or Basic credentials to a storage/CDN URL.
            return url, None
        remote = self._remote(path)
        if data.get("sign"):
            return self.base + "/d" + quote(remote, safe="/") + "?" + urlencode({"sign": data["sign"]}), None
        return self.base + "/dav" + quote(remote, safe="/"), self.auth

    def open(self, path, offset=0, length=None):
        return self.resolve(path).open(offset, length)

    def _archive_meta(self, path):
        path = _path(path)
        with self.token_lock:
            if path not in self.archive_cache:
                data = self._api("/api/fs/archive/meta", {"path": self._remote(path), "password": "", "archive_pass": "", "refresh": False})
                if data.get("encrypted"):
                    _fail("archive_encrypted", "此压缩包需要密码，请在服务器端解锁后重试")
                self.archive_cache[path] = data
            return self.archive_cache[path]

    def list_archive(self, path, inner_path="/"):
        data = self._archive_meta(path)
        nodes = data.get("content") or []
        for part in _path(inner_path).strip("/").split("/"):
            if not part:
                continue
            node = next((n for n in nodes if isinstance(n, dict) and n.get("name") == part and n.get("is_dir")), None)
            if not node:
                _fail("not_found", "压缩包内目录不存在")
            nodes = node.get("children") or []
        return [_entry(n["name"], n.get("is_dir"), n.get("size"), n.get("modified"))
                for n in nodes if isinstance(n, dict) and _name(n.get("name"))]

    def stat_archive(self, archive_path, inner_path):
        inner_path = _path(inner_path)
        for item in self.list_archive(archive_path, posixpath.dirname(inner_path)):
            if item["name"] == posixpath.basename(inner_path):
                # Archive APIs often omit member sizes; unknown must stay unknown.
                return {"size": item["size"] or -1, "modified": item["modified"], "directory": item["directory"]}
        _fail("not_found", "压缩包内文件不存在")

    def open_archive(self, archive_path, inner_path, offset=0, length=None):
        data = self._archive_meta(archive_path)
        raw = str(data.get("raw_url") or "")
        if not raw:
            _fail("archive_unsupported", "服务器未提供压缩包内部文件读取地址")
        url = urljoin(self.base + "/", raw)
        url += ("&" if "?" in url else "?") + urlencode({"inner": _path(inner_path).lstrip("/"), "pass": "", "sign": str(data.get("sign") or "")})
        return self._open_url(url, offset, length)


class SFTPBackend(_Base):
    def __init__(self, profile):
        super().__init__(profile)
        address = str(profile.get("address", "")).strip()
        try:
            parsed = urlsplit(address if "://" in address else "sftp://" + address)
            self.host = parsed.hostname
            self.port = int(profile.get("port") or parsed.port or 22)
        except (TypeError, ValueError):
            _fail("invalid_address", "SFTP 地址或端口格式无效")
        if parsed.scheme != "sftp" or not self.host or not 0 < self.port < 65536 or parsed.query or parsed.fragment or parsed.username is not None:
            _fail("invalid_address", "请填写有效的 SFTP 地址，并在单独字段填写账号")
        self.root = _join(_path(unquote(parsed.path, errors="strict")), self.root)
        if not profile.get("username"):
            _fail("invalid_profile", "SFTP 连接需要填写账号")

    def _connect(self):
        import paramiko
        logging.getLogger("paramiko").addHandler(logging.NullHandler())
        profile = self.profile
        expected = str(profile.get("host_key") or "").strip()

        class VerifyHostKey(paramiko.MissingHostKeyPolicy):
            def missing_host_key(self, client, hostname, key):
                fingerprint = "SHA256:" + base64.b64encode(hashlib.sha256(key.asbytes()).digest()).decode().rstrip("=")
                host_key = key.get_name() + " " + key.get_base64()
                if expected and (hmac.compare_digest(expected, fingerprint) or hmac.compare_digest(expected, host_key)):
                    return
                details = dict(fingerprint=fingerprint, key_type=key.get_name(), host_key=host_key)
                if expected:
                    _fail("host_key_changed", "SFTP 服务器主机密钥已变化，请核对身份后重新确认", **details)
                _fail("host_key_required", "首次连接 SFTP，请核对服务器主机密钥指纹", **details)

        client = paramiko.SSHClient()
        client.set_missing_host_key_policy(VerifyHostKey())
        try:
            auth = profile.get("auth", "password")
            kwargs = {}
            if auth == "key":
                filename = str(profile.get("private_key") or "")
                if not filename:
                    _fail("invalid_profile", "请选择 SFTP 私钥文件")
                passphrase = str(profile.get("passphrase") or "") or None
                try:
                    kwargs["pkey"] = paramiko.PKey.from_path(filename, password=passphrase.encode() if passphrase else None)
                except Exception:
                    _fail("private_key_error", "无法读取私钥，请检查文件格式及私钥口令")
            else:
                kwargs["password"] = str(profile.get("password") or "")
            client.connect(self.host, port=self.port, username=str(profile["username"]),
                timeout=TIMEOUT[0], banner_timeout=TIMEOUT[0], auth_timeout=TIMEOUT[0], channel_timeout=TIMEOUT[0],
                look_for_keys=False, allow_agent=False, **kwargs)
            sftp = client.open_sftp()
            sftp.get_channel().settimeout(TIMEOUT[1])
            real_root = _path(sftp.normalize(self.root))
            return client, sftp, real_root
        except paramiko.AuthenticationException:
            client.close()
            _fail("auth_failed", "SFTP 认证失败，请检查账号、密码或私钥")
        except Exception as exc:
            client.close()
            raise _translate(exc) from None

    def _checked(self, sftp, root, path):
        target = _path(sftp.normalize(_join(root, path)))
        if not _inside(root, target):
            _fail("path_outside_root", "该路径或符号链接超出连接的起始目录")
        return target

    def list(self, path, refresh=False):
        client = None
        try:
            client, sftp, root = self._connect()
            rows = []
            for attr in sftp.listdir_attr(self._checked(sftp, root, path)):
                if not _name(attr.filename):
                    continue
                directory = stat_module.S_ISDIR(attr.st_mode)
                if stat_module.S_ISLNK(attr.st_mode):
                    try:
                        target = self._checked(sftp, root, _join(path, attr.filename))
                        actual = sftp.stat(target)
                        directory = stat_module.S_ISDIR(actual.st_mode)
                        attr.st_size = actual.st_size
                    except (BackendError, OSError):
                        continue
                rows.append(_entry(attr.filename, directory, attr.st_size, attr.st_mtime))
                if len(rows) > MAX_ENTRIES:
                    _fail("response_too_large", "目录条目过多，请缩小起始目录")
            return rows
        except Exception as exc:
            raise _translate(exc) from None
        finally:
            if client:
                client.close()

    def stat(self, path):
        client = None
        try:
            client, sftp, root = self._connect()
            attr = sftp.stat(self._checked(sftp, root, path))
            return {"size": attr.st_size, "modified": attr.st_mtime, "directory": stat_module.S_ISDIR(attr.st_mode)}
        except Exception as exc:
            raise _translate(exc) from None
        finally:
            if client:
                client.close()

    def open(self, path, offset=0, length=None):
        offset, length = _window(offset, length)
        client = None
        try:
            client, sftp, root = self._connect()
            file = sftp.open(self._checked(sftp, root, path), "rb", bufsize=65536)
            file.seek(offset)
            return _Stream(file, length, client.close)
        except Exception as exc:
            if client:
                client.close()
            raise _translate(exc) from None


class SMBBackend(_Base):
    def __init__(self, profile):
        super().__init__(profile)
        address = str(profile.get("address", "")).strip()
        if address.startswith("\\\\"):
            address = "smb://" + address[2:].replace("\\", "/")
        elif "://" not in address:
            address = "smb://" + address
        try:
            parsed = urlsplit(address)
            self.host = parsed.hostname
            self.port = int(profile.get("port") or parsed.port or 445)
        except (TypeError, ValueError):
            _fail("invalid_address", "SMB 地址或端口格式无效")
        if parsed.scheme != "smb" or not self.host or not 0 < self.port < 65536 or parsed.query or parsed.fragment or parsed.username is not None:
            _fail("invalid_address", "请填写有效的 SMB 服务器地址")
        parts = _path(unquote(parsed.path, errors="strict")).strip("/").split("/")
        parts = [p for p in parts if p]
        share = str(profile.get("share") or (parts.pop(0) if parts else ""))
        if not _name(share) or any(c in share for c in ':*?"<>|'):
            _fail("invalid_profile", "SMB 连接需要填写有效的共享名")
        if profile.get("share") and parts and parts[0].casefold() == share.casefold():
            parts.pop(0)
        self.share = share
        self.root = _join("/" + "/".join(parts), self.root)
        self.cache = {}
        self.lock = threading.RLock()
        guest = profile.get('auth') == 'anonymous'
        username = 'guest' if guest else str(profile.get("username") or "")
        domain = str(profile.get("domain") or "")
        if domain and not guest and "\\" not in username and "@" not in username:
            username = domain + "\\" + username
        # Explicit credentials and NTLM keep the process independent from the
        # Windows login, mapped drives, and any other profile's SMB session.
        self.kwargs = dict(username=username, password='' if guest else str(profile.get("password") or ""), port=self.port,
            connection_timeout=TIMEOUT[0], connection_cache=self.cache, auth_protocol="ntlm", require_signing=not guest)
        if not username:
            _fail("invalid_profile", "SMB 连接需要填写账号；访客服务可填写 guest")

    def _unc(self, path):
        target = _join(self.root, path)
        if any(any(c in part for c in ':*?"<>|') or part.endswith((".", " ")) for part in target.split("/") if part):
            _fail("invalid_path", "SMB 路径包含不支持的名称")
        return "\\\\" + self.host + "\\" + self.share + target.replace("/", "\\")

    def _connect(self):
        import smbclient
        with self.lock:
            try:
                smbclient.register_session(self.host, **self.kwargs)
            except Exception as exc:
                # NTSTATUS logon/password errors must not reveal server paths.
                code = getattr(exc, "status", None) or getattr(exc, "ntstatus", None)
                if code in (0xC000006D, 0xC000006A, 0xC0000064, 0xC0000072, 0xC0000234):
                    _fail("auth_failed", "SMB 认证失败，请检查账号、密码和域")
                raise _translate(exc) from None
        return smbclient

    def _no_reparse(self, smbclient, path):
        # Do not follow junction/symlink redirects beyond the configured root.
        # Shares are a protocol boundary; inspect each user-controlled segment.
        current = "\\\\" + self.host + "\\" + self.share
        for part in _join(self.root, path).strip("/").split("/"):
            if not part:
                continue
            current += "\\" + part
            attr = smbclient.stat(current, follow_symlinks=False, **self.kwargs)
            if stat_module.S_ISLNK(attr.st_mode) or getattr(attr, "st_file_attributes", 0) & 0x400:
                _fail("path_outside_root", "暂不跟随 SMB 符号链接或目录联接，请直接配置目标共享")

    def list(self, path, refresh=False):
        try:
            smbclient = self._connect()
            target = self._unc(path)
            self._no_reparse(smbclient, path)
            rows = []
            with smbclient.scandir(target, **self.kwargs) as entries:
                for item in entries:
                    if not _name(item.name) or item.is_symlink():
                        continue
                    attr = item.stat(follow_symlinks=False)
                    if getattr(attr, "st_file_attributes", 0) & 0x400:
                        continue
                    rows.append(_entry(item.name, item.is_dir(follow_symlinks=False), attr.st_size, attr.st_mtime))
                    if len(rows) > MAX_ENTRIES:
                        _fail("response_too_large", "目录条目过多，请缩小起始目录")
            return rows
        except Exception as exc:
            raise _translate(exc) from None

    def stat(self, path):
        try:
            smbclient = self._connect()
            self._no_reparse(smbclient, path)
            attr = smbclient.stat(self._unc(path), follow_symlinks=False, **self.kwargs)
            return {"size": attr.st_size, "modified": attr.st_mtime, "directory": stat_module.S_ISDIR(attr.st_mode)}
        except Exception as exc:
            raise _translate(exc) from None

    def open(self, path, offset=0, length=None):
        offset, length = _window(offset, length)
        try:
            smbclient = self._connect()
            self._no_reparse(smbclient, path)
            file = smbclient.open_file(self._unc(path), mode="rb", buffering=65536, share_access="rwd", **self.kwargs)
            file.seek(offset)
            return _Stream(file, length)
        except Exception as exc:
            raise _translate(exc) from None

    def close(self):
        import smbclient
        with self.lock:
            smbclient.reset_connection_cache(fail_on_error=False, connection_cache=self.cache)


def make_backend(profile: dict):
    if not isinstance(profile, dict):
        _fail("invalid_profile", "连接配置格式无效")
    cls = {"alist": AListBackend, "webdav": WebDAVBackend, "smb": SMBBackend, "sftp": SFTPBackend}.get(profile.get("type"))
    if cls is None:
        _fail("invalid_profile", "请选择有效的连接类型")
    try:
        return cls(profile)
    except Exception as exc:
        raise _translate(exc) from None
