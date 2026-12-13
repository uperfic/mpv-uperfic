"""Private, atomic per-user network connection storage."""
from __future__ import annotations

import base64
import copy
from contextlib import contextmanager
import ctypes
from ctypes import wintypes
import json
import hashlib
import os
from pathlib import Path
import re
import secrets
import threading
import time
from urllib.parse import quote, unquote, urlsplit, urlunsplit

HISTORY_PER_PROFILE = 16
HISTORY_TOTAL = 256
STORE_MAX_BYTES = 2 * 1024 * 1024


class ConnectionError(Exception):
    def __init__(self, code, message, **details):
        super().__init__(message)
        self.code, self.message, self.details = code, message, details


def logical_path(value):
    if not isinstance(value, str) or len(value) > 8192 or any(ord(c) < 32 for c in value):
        raise ConnectionError('path', '目录路径无效')
    if '\\' in value:
        raise ConnectionError('path', '目录路径请使用正斜杠')
    parts = value.split('/')
    if any(part in ('.', '..') for part in parts):
        raise ConnectionError('path', '目录路径不能包含上级跳转')
    return '/' + '/'.join(part for part in parts if part)


def _crypt(value, decrypt=False):
    if os.name != 'nt':
        raise ConnectionError('credentials', '当前凭据存储需要 Windows 用户加密支持')

    class Blob(ctypes.Structure):
        _fields_ = [('size', wintypes.DWORD), ('data', ctypes.POINTER(ctypes.c_ubyte))]

    data = ctypes.create_string_buffer(value)
    source = Blob(len(value), ctypes.cast(data, ctypes.POINTER(ctypes.c_ubyte)))
    output = Blob()
    crypt32 = ctypes.WinDLL('crypt32', use_last_error=True)
    kernel32 = ctypes.WinDLL('kernel32', use_last_error=True)
    fn = crypt32.CryptUnprotectData if decrypt else crypt32.CryptProtectData
    fn.restype = wintypes.BOOL
    fn.argtypes = [ctypes.POINTER(Blob), ctypes.c_void_p, ctypes.c_void_p,
                   ctypes.c_void_p, ctypes.c_void_p, wintypes.DWORD, ctypes.POINTER(Blob)]
    kernel32.LocalFree.argtypes = [ctypes.c_void_p]
    kernel32.LocalFree.restype = ctypes.c_void_p
    if not fn(ctypes.byref(source), None, None, None, None, 1, ctypes.byref(output)):
        raise ConnectionError('credentials_unavailable', '无法读取此 Windows 用户保存的凭据，请重新填写密码或密钥口令')
    try:
        return ctypes.string_at(output.data, output.size)
    finally:
        kernel32.LocalFree(output.data)


def protect(value):
    if not value:
        return ''
    if os.name != 'nt':
        # Linux has no DPAPI. The connections file is player-owned and written
        # with user-only permissions; use an explicit local encoding so saved
        # passwords survive restarts without pretending to be OS-encrypted.
        return 'plain:' + base64.b64encode(value.encode('utf-8')).decode('ascii')
    return 'dpapi:' + base64.b64encode(_crypt(value.encode('utf-8'))).decode('ascii')


def reveal(value):
    if not value:
        return ''
    if value.startswith('plain:'):
        try:
            return base64.b64decode(value[6:], validate=True).decode('utf-8')
        except Exception:
            raise ConnectionError('credentials_unavailable', '凭据格式无法读取，请重新填写') from None
    if not value.startswith('dpapi:'):
        raise ConnectionError('credentials_unavailable', '凭据格式无法读取，请重新填写')
    try:
        return _crypt(base64.b64decode(value[6:], validate=True), True).decode('utf-8')
    except ConnectionError:
        raise
    except Exception:
        raise ConnectionError('credentials_unavailable', '凭据格式无法读取，请重新填写') from None


def _text(value, limit=4096):
    if not isinstance(value, str) or len(value) > limit or any(ord(c) < 32 for c in value):
        raise ConnectionError('configuration', '连接字段包含无效字符或内容过长')
    return value


def normalize(profile, previous=None):
    if not isinstance(profile, dict):
        raise ConnectionError('configuration', '连接资料无效')
    old = previous or {}
    data = copy.deepcopy(old)
    for key in ('name', 'type', 'address', 'username', 'password', 'domain', 'share',
                'root', 'auth', 'private_key', 'passphrase', 'host_key'):
        if key in profile:
            value = _text(profile[key])
            if key in ('password', 'passphrase') and not value and old.get(key) and not profile.get('clear_' + key):
                continue
            data[key] = value if key in ('password', 'passphrase') else value.strip()
    for key in ('password', 'passphrase'):
        if profile.get('clear_' + key):
            data[key] = ''
    kind = data.get('type', 'alist')
    if kind not in ('alist', 'webdav', 'smb', 'sftp'):
        raise ConnectionError('configuration', '请选择有效的连接类型')
    address = data.get('address', '').strip()
    if not address:
        raise ConnectionError('configuration', '请填写服务器地址')
    if kind == 'smb' and address.startswith('\\\\'):
        address = 'smb://' + address[2:].replace('\\', '/')
    elif '://' not in address:
        address = {'alist': 'http://', 'webdav': 'http://', 'smb': 'smb://', 'sftp': 'sftp://'}[kind] + address
    try:
        parsed = urlsplit(address)
        expected = ('http', 'https') if kind in ('alist', 'webdav') else (kind,)
        if parsed.scheme.lower() not in expected or not parsed.hostname or parsed.query or parsed.fragment or parsed.password:
            raise ValueError()
        if parsed.username:
            data.setdefault('username', unquote(parsed.username))
            if not data.get('username'):
                data['username'] = unquote(parsed.username)
        port = (parsed.port if profile.get('address') != old.get('address') and parsed.port else profile.get('port', parsed.port or
                           {'http': 80, 'https': 443, 'smb': 445, 'sftp': 22}[parsed.scheme]))
        if port in ('', None):
            port = parsed.port or {'http': 80, 'https': 443, 'smb': 445, 'sftp': 22}[parsed.scheme]
        if isinstance(port, bool) or not 1 <= int(port) <= 65535:
            raise ValueError()
        host = parsed.hostname
        netloc = ('[' + host + ']' if ':' in host else host) + ':' + str(int(port))
        path = logical_path(unquote(parsed.path))
    except (ValueError, KeyError):
        raise ConnectionError('configuration', '服务器地址、协议或端口无效') from None
    if kind == 'smb':
        pieces = path.strip('/').split('/') if path != '/' else []
        share = data.get('share') or (pieces[0] if pieces else '')
        if not share or '/' in share or '\\' in share or share in ('.', '..'):
            raise ConnectionError('configuration', '请填写 SMB 共享名，例如 Media')
        data['share'] = share
        if pieces and pieces[0].casefold() == share.casefold():
            pieces = pieces[1:]
        if pieces and profile.get('root', '') in ('', '/'):
            data['root'] = '/' + '/'.join(pieces)
        path = '/' + share
    elif kind == 'sftp':
        if path != '/' and profile.get('root', '') in ('', '/'):
            data['root'] = path
        path = '/'
    data.update(type=kind, address=urlunsplit((parsed.scheme.lower(), netloc, quote(path.rstrip('/'), safe='/'), '', '')),
                port=int(port), root=logical_path(data.get('root') or '/'))
    data.setdefault('auth', 'password')
    if data['auth'] not in ('password', 'anonymous', 'key') or (kind != 'sftp' and data['auth'] == 'key'):
        raise ConnectionError('configuration', '当前类型不支持所选认证方式')
    if kind == 'sftp' and (data['auth'] == 'anonymous' or not data.get('username')):
        raise ConnectionError('configuration', 'SFTP 需要填写账号并选择密码或私钥认证')
    if kind == 'sftp' and data['auth'] == 'key' and not data.get('private_key'):
        raise ConnectionError('configuration', '请选择 SFTP 私钥文件')
    data['name'] = _text(data.get('name') or host, 128)
    data['id'] = old.get('id') or secrets.token_hex(8)
    if not re.fullmatch(r'[a-zA-Z0-9_-]{1,64}', data['id']):
        raise ConnectionError('configuration', '连接标识无效')
    data['revision'] = int(old.get('revision') or 0) + 1
    data['last_dir'] = logical_path(old.get('last_dir') or '/')
    return data


def public_profile(profile, status='saved', message=''):
    fields = ('id', 'name', 'type', 'address', 'username', 'domain', 'share', 'root',
              'port', 'auth', 'private_key', 'last_dir', 'revision')
    result = {key: profile.get(key, '') for key in fields}
    result.update(password_set=bool(profile.get('password')), passphrase_set=bool(profile.get('passphrase')),
                  status=status, message=message)
    return result


class Store:
    def __init__(self, config):
        self.config = Path(config).resolve()
        self.path = self.config / 'files/network-connections.json'
        self.lock = threading.RLock()
        self.data = {'version': 1, 'profiles': [], 'history': [], 'active_id': '', 'default_id': ''}
        self.unreadable = set()
        self.locked_secrets = {}
        self.unreadable_history = set()
        self.locked_history_secrets = {}
        self._commit_context = threading.local()
        self.disk_hash = None
        self._load()

    def _load(self):
        if self.path.exists():
            try:
                if self.path.stat().st_size > STORE_MAX_BYTES:
                    raise ValueError()
                data = json.loads(self.path.read_text(encoding='utf-8-sig'))
                if (data.get('version') != 1 or not isinstance(data.get('profiles'), list) or len(data['profiles']) > 100
                        or not isinstance(data.get('history', []), list) or len(data.get('history', [])) > HISTORY_TOTAL):
                    raise ValueError()
                data.setdefault('history', [])
                self.data = data
                self.disk_hash = hashlib.sha256(self.path.read_bytes()).digest()
                for profile in self.data['profiles']:
                    for key in ('password', 'passphrase'):
                        try:
                            profile[key] = reveal(profile.get(key, ''))
                        except ConnectionError:
                            self.locked_secrets[(profile['id'], key)] = profile.get(key, '')
                            profile[key] = ''
                            self.unreadable.add(profile['id'])
                identities = set()
                for profile in self.data['history']:
                    identity = (profile['id'], int(profile['revision']))
                    if (identity in identities or identity[1] < 1
                            or not re.fullmatch(r'[a-zA-Z0-9_-]{1,64}', identity[0])):
                        raise ValueError()
                    identities.add(identity)
                    for key in ('password', 'passphrase'):
                        try:
                            profile[key] = reveal(profile.get(key, ''))
                        except ConnectionError:
                            self.locked_history_secrets[(*identity, key)] = profile.get(key, '')
                            profile[key] = ''
                            self.unreadable_history.add(identity)
            except ConnectionError:
                raise
            except Exception:
                raise ConnectionError('store', '连接列表无法读取，原文件已保留，请检查配置备份') from None

    @contextmanager
    def commit_guard(self, callback):
        """Recheck cancellation after lock waits and immediately before replacement."""
        previous = getattr(self._commit_context, 'callback', None)
        self._commit_context.callback = callback
        try:
            yield
        finally:
            self._commit_context.callback = previous

    def _check_commit(self):
        callback = getattr(self._commit_context, 'callback', None)
        if callback:
            callback()

    def _write(self):
        self.path.parent.mkdir(parents=True, exist_ok=True)
        lock_path = self.path.with_suffix('.lock')
        owned = False
        deadline = time.monotonic() + 3
        try:
            while not owned:
                try:
                    fd = os.open(lock_path, os.O_CREAT | os.O_EXCL | os.O_WRONLY)
                    os.write(fd, str(os.getpid()).encode('ascii'))
                    os.close(fd)
                    owned = True
                except FileExistsError:
                    try:
                        if time.time() - lock_path.stat().st_mtime > 30:
                            lock_path.unlink(missing_ok=True)
                            continue
                    except OSError:
                        pass
                    if time.monotonic() >= deadline:
                        raise ConnectionError('busy', '另一播放器正在保存连接，请稍后重试')
                    time.sleep(.025)
            self._check_commit()
            self._write_unlocked()
        finally:
            if owned:
                lock_path.unlink(missing_ok=True)

    def _write_unlocked(self):
        current_hash = hashlib.sha256(self.path.read_bytes()).digest() if self.path.exists() else None
        if current_hash != self.disk_hash:
            raise ConnectionError('changed', '另一播放器已更新连接，请刷新连接列表后重试')
        data = copy.deepcopy(self.data)
        for profile in data['profiles']:
            for key in ('password', 'passphrase'):
                identity = (profile['id'], key)
                profile[key] = self.locked_secrets[identity] if identity in self.locked_secrets else protect(profile.get(key, ''))
        for profile in data.get('history', []):
            for key in ('password', 'passphrase'):
                identity = (profile['id'], int(profile['revision']), key)
                profile[key] = self.locked_history_secrets[identity] if identity in self.locked_history_secrets else protect(profile.get(key, ''))
        encoded = json.dumps(data, ensure_ascii=False, indent=2)
        while len(encoded.encode('utf-8')) > STORE_MAX_BYTES and data.get('history'):
            data['history'].pop(0)
            encoded = json.dumps(data, ensure_ascii=False, indent=2)
        if len(encoded.encode('utf-8')) > STORE_MAX_BYTES:
            raise ConnectionError('capacity', '连接资料过大，请精简连接后重试')
        self.path.parent.mkdir(parents=True, exist_ok=True)
        target = self.path.with_name(self.path.name + '.' + secrets.token_hex(5) + '.tmp')
        try:
            with target.open('x', encoding='utf-8', newline='\n') as out:
                out.write(encoded)
                out.flush()
                os.fsync(out.fileno())
            self._check_commit()
            os.replace(target, self.path)
            self.disk_hash = hashlib.sha256(self.path.read_bytes()).digest()
            retained = {(p['id'], int(p['revision'])) for p in data.get('history', [])}
            self.data['history'] = [p for p in self.data.get('history', []) if (p['id'], int(p['revision'])) in retained]
            self.locked_history_secrets = {key: value for key, value in self.locked_history_secrets.items() if key[:2] in retained}
            self.unreadable_history.intersection_update(retained)
        finally:
            target.unlink(missing_ok=True)

    def refresh(self):
        with self.lock:
            digest = hashlib.sha256(self.path.read_bytes()).digest() if self.path.exists() else None
            if digest != self.disk_hash:
                self.unreadable = set()
                self.locked_secrets = {}
                self.unreadable_history = set()
                self.locked_history_secrets = {}
                self._load()

    def get(self, profile_id):
        with self.lock:
            for item in self.data['profiles']:
                if item['id'] == profile_id:
                    if profile_id in self.unreadable:
                        raise ConnectionError('credentials_unavailable', '此连接凭据需要重新填写')
                    return copy.deepcopy(item)
        raise ConnectionError('not_found', '连接已移除，请刷新连接列表')

    def prepare(self, value):
        previous = None
        if value.get('id'):
            with self.lock:
                previous = next((copy.deepcopy(p) for p in self.data['profiles'] if p['id'] == value['id']), None)
                if previous is None:
                    raise ConnectionError('not_found', '连接已移除，请刷新连接列表')
                if value.get('revision') is not None and value['revision'] != previous['revision']:
                    raise ConnectionError('changed', '连接已在其它窗口修改，请重新打开编辑')
                if value['id'] in self.unreadable and not value.get('password') and not value.get('passphrase') and value.get('auth') != 'anonymous':
                    raise ConnectionError('credentials_unavailable', '原凭据无法读取，请重新填写密码或私钥口令')
        return normalize(value, previous)

    def get_revision(self, profile_id, revision):
        with self.lock:
            current = next((p for p in self.data['profiles'] if p['id'] == profile_id), None)
            if current is None:
                raise ConnectionError('not_found', '连接已移除，请刷新连接列表')
            if current['revision'] == revision:
                return self.get(profile_id)
            identity = (profile_id, revision)
            if identity in self.unreadable_history:
                raise ConnectionError('credentials_unavailable', '此历史连接凭据无法读取，请使用当前连接重新打开目录')
            for profile in self.data.get('history', []):
                if (profile['id'], profile['revision']) == identity:
                    return copy.deepcopy(profile)
        raise ConnectionError('changed', '此连接历史版本已超过保留范围，请使用当前连接重新打开目录')

    def _remember_revision(self, profile):
        identity = (profile['id'], int(profile['revision']))
        history = self.data.setdefault('history', [])
        if not any((p['id'], int(p['revision'])) == identity for p in history):
            history.append(copy.deepcopy(profile))
            for key in ('password', 'passphrase'):
                locked = self.locked_secrets.get((profile['id'], key))
                if locked is not None:
                    self.locked_history_secrets[(*identity, key)] = locked
                    self.unreadable_history.add(identity)
        counts, retained = {}, []
        for item in reversed(history):
            profile_id = item['id']
            if counts.get(profile_id, 0) < HISTORY_PER_PROFILE and len(retained) < HISTORY_TOTAL:
                retained.append(item)
                counts[profile_id] = counts.get(profile_id, 0) + 1
        self.data['history'] = list(reversed(retained))
        identities = {(p['id'], int(p['revision'])) for p in retained}
        self.locked_history_secrets = {key: value for key, value in self.locked_history_secrets.items() if key[:2] in identities}
        self.unreadable_history.intersection_update(identities)

    def put(self, profile, activate=False):
        with self.lock:
            old = copy.deepcopy(self.data)
            previous_locked = dict(self.locked_secrets)
            previous_history_locked = dict(self.locked_history_secrets)
            previous_unreadable = set(self.unreadable)
            previous_history_unreadable = set(self.unreadable_history)
            try:
                index = next((i for i, p in enumerate(self.data['profiles']) if p['id'] == profile['id']), None)
                if index is None:
                    if len(self.data['profiles']) >= 100:
                        raise ConnectionError('capacity', '连接数量已达到上限')
                    self.data['profiles'].append(copy.deepcopy(profile))
                else:
                    if int(self.data['profiles'][index]['revision']) + 1 != profile['revision']:
                        raise ConnectionError('changed', '连接已在其它窗口修改，请重新打开编辑')
                    self._remember_revision(self.data['profiles'][index])
                    self.data['profiles'][index] = copy.deepcopy(profile)
                if activate or not self.data['active_id']:
                    self.data['active_id'] = profile['id']
                if not self.data['default_id']:
                    self.data['default_id'] = profile['id']
                locked = {key: value for key, value in self.locked_secrets.items() if key[0] == profile['id']}
                for key in locked:
                    self.locked_secrets.pop(key)
                try:
                    self._write()
                except Exception:
                    self.locked_secrets.update(locked)
                    raise
                self.unreadable.discard(profile['id'])
            except Exception:
                self.data = old
                self.locked_secrets = previous_locked
                self.locked_history_secrets = previous_history_locked
                self.unreadable = previous_unreadable
                self.unreadable_history = previous_history_unreadable
                raise

    def update(self, profile_id, **values):
        with self.lock:
            old = copy.deepcopy(self.data)
            item = next((p for p in self.data['profiles'] if p['id'] == profile_id), None)
            if item is None:
                raise ConnectionError('not_found', '连接已移除，请刷新连接列表')
            try:
                if 'last_dir' in values:
                    item['last_dir'] = logical_path(values['last_dir'])
                for key in ('active_id', 'default_id'):
                    if key in values:
                        self.data[key] = profile_id
                self._write()
            except Exception:
                self.data = old
                raise

    def delete(self, profile_id):
        with self.lock:
            old = copy.deepcopy(self.data)
            self.data['profiles'] = [p for p in self.data['profiles'] if p['id'] != profile_id]
            self.data['history'] = [p for p in self.data.get('history', []) if p['id'] != profile_id]
            fallback = self.data['profiles'][0]['id'] if self.data['profiles'] else ''
            for key in ('active_id', 'default_id'):
                if self.data[key] == profile_id:
                    self.data[key] = fallback
            try:
                self._write()
                self.locked_secrets = {key: value for key, value in self.locked_secrets.items() if key[0] != profile_id}
                self.locked_history_secrets = {key: value for key, value in self.locked_history_secrets.items() if key[0] != profile_id}
                self.unreadable.discard(profile_id)
                self.unreadable_history = {key for key in self.unreadable_history if key[0] != profile_id}
            except Exception:
                self.data = old
                raise
