"""Per-player network source broker. Credentials never enter media URLs."""
from __future__ import annotations

import argparse
import base64
import copy
from collections import deque, OrderedDict
from datetime import datetime, timezone
from email.utils import parsedate_to_datetime
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import math
import mimetypes
import os
from pathlib import Path
import re
import secrets
import socket
import subprocess
import sys
import threading
import time
from urllib.parse import quote
import urllib.error
import urllib.request

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE / 'vendor'))
from connections import ConnectionError, Store, logical_path, public_profile
from backends import BackendError, make_backend


def checked_id(value):
    if not isinstance(value, str) or not re.fullmatch(r'[a-zA-Z0-9_-]{1,64}', value):
        raise ConnectionError('configuration', '连接标识无效')
    return value


class Broker:
    def __init__(self, config):
        self.store = Store(config)
        self.lock = threading.RLock()
        self.status = {}
        self.backends = {}
        self.snapshots = {}
        self.tickets = {}
        self.ticket_keys = {}
        self.verified_listing = None
        self.listing_generation = 0
        self.searches = OrderedDict()
        self.search_lock = threading.Lock()
        self.retired_backends = []
        self.cancelled = {}
        self.cancel_lock = threading.RLock()
        self.media_states = OrderedDict()
        self.media_serial = 0
        self.movie_states = OrderedDict()
        self.current_playback = None
        self.playback_order = -1.0
        self.playback_started_order = -1.0
        self.ticket_playbacks = {}
        self.owner = 0
        self.url = ''
        self.stopping = threading.Event()
        default = self.store.data.get('default_id')
        if default:
            self.store.data['active_id'] = default

    def check_cancel(self, request_id):
        with self.cancel_lock:
            if self.stopping.is_set() or self.owner and not process_alive(self.owner) or request_id and request_id in self.cancelled:
                raise ConnectionError('cancelled', '操作已取消')

    def commit(self, request_id, fn):
        with self.store.commit_guard(lambda: self.check_cancel(request_id)):
            self.check_cancel(request_id)
            return fn()

    def snapshot(self, profile):
        key = (profile['id'], int(profile['revision']))
        with self.lock:
            if key not in self.snapshots:
                self.snapshots[key] = copy.deepcopy(profile)
        return key

    def get_profile(self, payload):
        profile_id = checked_id(payload.get('id'))
        if payload.get('revision') is not None:
            try:
                revision = int(payload['revision'])
            except (ValueError, TypeError):
                raise ConnectionError('changed', '连接版本无效') from None
            with self.lock:
                old = self.snapshots.get((profile_id, revision))
                if old:
                    return copy.deepcopy(old)
            return self.store.get_revision(profile_id, revision)
        return self.store.get(profile_id)

    def backend(self, profile):
        fields = ('type', 'address', 'username', 'password', 'domain', 'share', 'root',
                  'port', 'auth', 'private_key', 'passphrase', 'host_key')
        connection = {key: profile.get(key) for key in fields}
        digest = hashlib.sha256(json.dumps(connection, sort_keys=True, ensure_ascii=False).encode('utf-8')).hexdigest()
        key = (profile['id'], int(profile['revision']), digest)
        with self.lock:
            if key not in self.backends:
                self.backends[key] = make_backend(copy.deepcopy(profile))
            return self.backends[key]

    def public(self, profile):
        state, message = self.status.get((profile['id'], profile['revision']), ('saved', ''))
        if profile['id'] in self.store.unreadable:
            state, message = 'credentials_unavailable', '请重新填写凭据'
        result = public_profile(profile, state, message)
        with self.lock:
            movie = self.movie_states.get((profile['id'], profile['revision']))
            recent = movie['media'] if movie else next((value for key, value in reversed(self.media_states.items())
                           if key[:2] == (profile['id'], profile['revision'])), None)
            if recent:
                result['media'] = self.media_public(recent)
        return result

    @staticmethod
    def media_public(state):
        result = {k: state[k] for k in ('state', 'route', 'recoveries', 'code', 'message', 'scope', 'title', 'playback_id') if k in state}
        if state.get('diagnostics'):
            result['diagnostics'] = copy.deepcopy(state['diagnostics'])
        if state.get('recent_read'):
            result['recent_read'] = copy.deepcopy(state['recent_read'])
        return result

    def media_diagnostic(self, key, serial, playback, **values):
        if not playback:
            return
        with self.lock:
            movie = self.movie_states.get(key[:2])
            if not movie or movie['id'] != playback or movie['key'] != key:
                return
            targets = []
            if movie.get('first_read_serial') == serial:
                targets.append(movie['media']['diagnostics'])
            recent = movie['media'].get('recent_read')
            if recent and recent['serial'] == serial:
                targets.append(recent)
            allowed = ('metadata_ms', 'open_ms', 'first_chunk_ms', 'bytes_sent', 'request_ms')
            for name in allowed:
                value = values.get(name)
                if isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value) and 0 <= value <= 1e15:
                    for target in targets:
                        target[name] = round(value, 2)
            if values.get('route') in ('raw', 'signed', 'webdav'):
                for target in targets:
                    target['route'] = values['route']
            if recent and recent['serial'] == serial:
                if values.get('read_state') in ('reading', 'complete', 'client_closed', 'error'):
                    recent['state'] = values['read_state']
                code = values.get('read_code')
                if code:
                    recent['code'] = code if code in ('auth_failed', 'permission_denied', 'not_found',
                        'invalid_range', 'range_not_supported', 'file_changed', 'recovery_unavailable',
                        'read_interrupted', 'timeout', 'connection_failed', 'invalid_response', 'cancelled') else 'read_failed'

    def end_playback(self, playback_id=None):
        with self.lock:
            movie = self.current_playback
            if not movie or playback_id is not None and movie['id'] != playback_id:
                return
            movie['media']['scope'] = 'recent'
            if movie['media']['state'] in ('loading', 'reading') and not movie['media'].get('confirmed'):
                movie['media']['state'] = 'stopped'
            if movie['backend'].profile['type'] == 'alist':
                movie['backend'].end_playback(movie['id'])
            self.current_playback = None

    def advance_playback(self, order):
        if isinstance(order, bool) or not isinstance(order, (int, float)) or not math.isfinite(order) or not 0 <= order <= 1e15:
            raise ConnectionError('configuration', '播放顺序标识无效')
        with self.lock:
            if order < self.playback_order:
                raise ConnectionError('cancelled', '影片已切换')
            if order > self.playback_order:
                self.end_playback()
                self.playback_order = order
        return order

    def start_playback(self, profile, path, order, request_id):
        backend = self.backend(profile)
        key = (profile['id'], profile['revision'], path)
        with self.lock:
            self.check_cancel(request_id)
            if order != self.playback_order:
                raise ConnectionError('cancelled', '影片已切换')
            if self.current_playback:
                if self.current_playback['key'] == key and self.current_playback['order'] == order:
                    return self.current_playback['id']
                raise ConnectionError('cancelled', '影片已切换')
            if order == self.playback_started_order:
                raise ConnectionError('cancelled', '本次播放已结束')
            playback_id = secrets.token_urlsafe(24)
            if profile['type'] == 'alist':
                backend.begin_playback(path, playback_id)
            movie = dict(id=playback_id, key=key, order=order, backend=backend, serial=0, first_read_serial=None,
                         media=dict(scope='current', title=path.rsplit('/', 1)[-1], state='loading', route='',
                                    recoveries=0, code='', message='', confirmed=False, diagnostics={}, playback_id=playback_id))
            self.current_playback = movie
            self.playback_started_order = order
            self.movie_states[key[:2]] = movie
            self.movie_states.move_to_end(key[:2])
            while len(self.movie_states) > 128:
                self.movie_states.popitem(last=False)
            return playback_id

    def media_begin(self, profile, path, route='', playback=None):
        with self.lock:
            self.media_serial += 1
            key = (profile['id'], profile['revision'], path)
            confirmed = bool(self.media_states.get(key, {}).get('confirmed'))
            self.media_states[key] = dict(serial=self.media_serial, state='played' if confirmed else 'reading', route=route, confirmed=confirmed,
                                          recoveries=0, code='', message='')
            self.media_states.move_to_end(key)
            while len(self.media_states) > 128:
                self.media_states.popitem(last=False)
            movie = self.current_playback
            if playback and movie and movie['id'] == playback and movie['key'] == key:
                if movie['first_read_serial'] is None:
                    movie['first_read_serial'] = self.media_serial
                movie['serial'] = self.media_serial
                movie['read_recoveries'] = 0
                movie['media'].update(state='played' if movie['media']['confirmed'] else 'reading',
                                      route=route, code='', message='',
                                      recent_read=dict(serial=self.media_serial, state='reading'))
            return key, self.media_serial

    def media_update(self, key, serial, playback=None, **values):
        with self.lock:
            current = self.media_states.get(key)
            if current and current['serial'] == serial:
                current.update(values)
            movie = self.current_playback
            if playback and movie and movie['id'] == playback and movie['key'] == key and movie['serial'] == serial:
                update = dict(values)
                if 'recoveries' in update:
                    count = max(0, int(update.pop('recoveries')))
                    movie['media']['recoveries'] += max(0, count - movie.get('read_recoveries', 0))
                    movie['read_recoveries'] = max(count, movie.get('read_recoveries', 0))
                movie['media'].update(update)

    def profiles(self):
        self.store.refresh()
        with self.store.lock:
            result = {key: self.store.data.get(key, '') for key in ('active_id', 'default_id')}
            profiles = copy.deepcopy(self.store.data['profiles'])
        # Mutations acquire broker.lock before store.lock. Do not hold the store
        # lock while public() reads media state under broker.lock.
        result['profiles'] = [self.public(p) for p in profiles]
        return dict(ok=True, **result)

    def discard_verified_listing(self):
        with self.lock:
            self.verified_listing = None
            self.listing_generation += 1
            return self.listing_generation

    def verify(self, profile, path=None, listing=None):
        backend = self.backend(profile)
        target = logical_path(path or profile.get('last_dir') or '/')
        try:
            entries = backend.list(target)
        except BackendError as exc:
            if target == '/' or exc.code != 'not_found':
                raise
            target = '/'
            entries = backend.list(target)
            profile['last_dir'] = '/'
        if profile['type'] == 'alist' and listing is not None and isinstance(entries, list) and len(entries) <= 20000:
            # Keep only the fields consumed by list(), detached from the backend.
            # One short-lived handoff, never a general directory or signed-URL cache.
            captured, characters = [], 0
            fields = {'name', 'path', 'directory', 'size', 'modified', 'archive', 'archive_playable'}
            for entry in entries:
                if not isinstance(entry, dict):
                    break
                item = {}
                valid = True
                for key, value in entry.items():
                    if key not in fields:
                        continue
                    if isinstance(value, str):
                        characters += len(value)
                    elif value is not None and not isinstance(value, (bool, int, float)):
                        valid = False
                        break
                    item[key] = value
                if not valid or characters > 4 * 1024 * 1024:
                    break
                captured.append(item)
            else:
                listing.update(key=(profile['id'], profile['revision'], target), backend=backend,
                               entries=captured, expires=time.monotonic() + 5)
        return backend

    def ticket(self, profile, path, playback=None):
        snapshot_key = self.snapshot(profile)
        key = (*snapshot_key, path)
        if playback:
            key += (playback,)
        with self.lock:
            token = self.ticket_keys.get(key)
            if token is None:
                if len(self.tickets) >= 50000:
                    raise ConnectionError('capacity', '本次浏览项目较多，请重开播放器后再试')
                token = secrets.token_urlsafe(32)
                self.ticket_keys[key] = token
                # Ticket consumers only read this frozen revision. Public and
                # backend callers still receive their own detached copies.
                self.tickets[token] = (self.snapshots[snapshot_key], path)
                if playback:
                    self.ticket_playbacks[token] = playback
        return self.url + '/media/' + token

    def _metadata_cancel_check(self, request_id):
        # Windows owner probes are expensive. Keep their short-lived throttle
        # private to this request; explicit cancel/stop still checks every time.
        next_owner_check = 0.0

        def check_cancel():
            nonlocal next_owner_check
            now = time.monotonic()
            if now >= next_owner_check:
                self.check_cancel(request_id)
                next_owner_check = now + 0.25
            else:
                with self.cancel_lock:
                    if self.stopping.is_set() or request_id and request_id in self.cancelled:
                        raise ConnectionError('cancelled', '操作已取消')

        return check_cancel

    def _list_backend(self, profile, backend, path, refresh=False, request_id='', check_cancel=None):
        if profile['type'] != 'alist':
            return backend.list(path, refresh=refresh)
        check_cancel = check_cancel or self._metadata_cancel_check(request_id)
        check_cancel()
        controlled = getattr(backend, 'list_controlled', None)
        if callable(controlled):
            entries = controlled(path, refresh=refresh, check_cancel=check_cancel)
        else:
            entries = backend.list(path, refresh=refresh)
        check_cancel()
        return entries

    def list(self, profile, path, refresh=False, request_id=''):
        path = logical_path(path)
        archive = archive_parts(path)
        check_cancel = self._metadata_cancel_check(request_id)
        backend = self.backend(profile)
        if refresh:
            self.discard_verified_listing()
        with self.lock:
            prepared, self.verified_listing = self.verified_listing, None
        entries = None
        if (not refresh and not archive and prepared and prepared['expires'] >= time.monotonic()
                and prepared['key'] == (profile['id'], profile['revision'], path) and prepared['backend'] is backend):
            with self.cancel_lock:
                if prepared['request_id'] not in self.cancelled:
                    entries = prepared['entries']
        archive_fallback = False
        try:
            if entries is None:
                entries = backend.list_archive(*archive) if archive else self._list_backend(profile, backend, path, bool(refresh), request_id, check_cancel)
        except BackendError as exc:
            if not archive or profile['type'] != 'alist' or exc.code in ('auth_failed', 'permission_denied', 'host_key_changed'):
                raise
            info = backend.stat(archive[0])
            entries = [{'name': archive[0].rsplit('/', 1)[-1], 'path': archive[0], 'directory': False,
                        'size': info.get('size'), 'archive': True, 'archive_playable': True}]
            archive_fallback = True
        finally:
            if refresh:
                self.discard_verified_listing()
        if not isinstance(entries, list) or len(entries) > 20000:
            raise ConnectionError('capacity', '此目录项目过多，请打开更具体的目录')
        result = []
        for index, entry in enumerate(entries):
            if profile['type'] == 'alist' and not archive and index % 128 == 0:
                check_cancel()
            name = entry.get('name')
            if (not isinstance(name, str) or not name or name in ('.', '..') or
                    any(ord(c) < 32 for c in name) or '/' in name or '\\' in name):
                continue
            item = {key: entry.get(key) for key in ('name', 'directory', 'size', 'modified', 'archive')}
            item['directory'] = bool(item['directory'])
            modified = item.get('modified')
            try:
                if isinstance(modified, (int, float)) and not isinstance(modified, bool):
                    item['modified'] = datetime.fromtimestamp(modified, timezone.utc).isoformat()
                elif isinstance(modified, str) and modified:
                    if re.match(r'^\d{4}-\d\d-\d\d', modified):
                        stamp = datetime.fromisoformat(modified.replace('Z', '+00:00'))
                    else:
                        stamp = parsedate_to_datetime(modified)
                    item['modified'] = stamp.replace(tzinfo=timezone.utc).isoformat() if stamp.tzinfo is None else stamp.astimezone(timezone.utc).isoformat()
            except (ValueError, TypeError, OverflowError, OSError):
                item['modified'] = None
            target = logical_path(entry.get('path') or path.rstrip('/') + '/' + name)
            item['path'] = target
            item['archive_playable'] = bool(entry.get('archive_playable'))
            if profile['type'] == 'alist' and not archive and item.get('archive') and name.lower().endswith(('.zip', '.rar', '.7z')):
                encoded = base64.urlsafe_b64encode(target.encode('utf-8')).decode('ascii').rstrip('=')
                item.update(directory=True, path='/@archive/' + encoded + '/')
            item['revision'] = profile['revision']
            if not item['directory']:
                item['url'] = 'network-media://' + profile['id'] + '/' + str(profile['revision']) + '/' + quote(target.lstrip('/'), safe='/')
                item['stream_url'] = self.ticket(profile, target)
            result.append(item)
        result.sort(key=lambda item: (not item['directory'], item['name'].casefold()))
        if profile['type'] == 'alist' and not archive:
            check_cancel()
        self.status[(profile['id'], profile['revision'])] = ('available', '')
        result = dict(ok=True, profile_id=profile['id'], profile_name=profile['name'], path=path, revision=profile['revision'], entries=result)
        if archive and archive[1] == '/':
            result['parent_path'] = archive[0].rsplit('/', 1)[0] or '/'
        if archive_fallback:
            result['notice'] = '服务器不支持压缩包预览，可打开原压缩包使用兼容读取'
        return result

    def handle(self, action, payload, request_id=''):
        if action == 'cancel':
            target = payload.get('request_id')
            if isinstance(target, str) and len(target) <= 160:
                with self.cancel_lock:
                    self.cancelled[target] = time.monotonic()
                    now = time.monotonic()
                    self.cancelled = {k: v for k, v in self.cancelled.items() if now - v < 180}
            return {'ok': True}
        self.check_cancel(request_id)
        if action in ('save', 'test', 'trust', 'activate', 'delete', 'clear_session'):
            listing_generation = self.discard_verified_listing()
        if action == 'ping':
            return {'ok': True}
        if action == 'profiles':
            return self.profiles()
        if action == 'media_event' and payload.get('event') == 'leave':
            # A same-order leave arriving after its media request must not end it.
            self.advance_playback(payload.get('playback_order'))
            return {'ok': True}
        if action in ('media_status', 'media_event'):
            profile = self.get_profile(payload)
            key = (profile['id'], profile['revision'], logical_path(payload.get('path') or '/'))
            with self.lock:
                playback_id = payload.get('playback_id')
                if playback_id:
                    movie = self.movie_states.get(key[:2])
                    if not movie or movie['id'] != playback_id or movie['key'] != key:
                        return {'ok': True, 'media': {}}
                    if action == 'media_event' and movie is self.current_playback:
                        if payload.get('event') == 'ended':
                            self.end_playback(playback_id)
                        elif payload.get('event') == 'loaded' and movie['media']['state'] != 'error':
                            movie['media'].update(state='played', confirmed=True, code='', message='')
                            duration = payload.get('load_ms')
                            if ('load_ms' not in movie['media']['diagnostics'] and isinstance(duration, (int, float))
                                    and not isinstance(duration, bool) and math.isfinite(duration) and 0 <= duration <= 3600000):
                                movie['media']['diagnostics']['load_ms'] = round(duration, 2)
                    return {'ok': True, 'media': self.media_public(movie['media'])}
                state = self.media_states.get(key)
                if action == 'media_event' and payload.get('event') == 'loaded':
                    if state and state['state'] != 'error':
                        state.update(state='played', confirmed=True, code='', message='')
                result = {name: state.get(name) for name in ('state', 'route', 'recoveries', 'code', 'message')} if state else {}
            return {'ok': True, 'media': result}
        if action == 'stop':
            self.stopping.set()
            return {'ok': True}
        if action == 'edit':
            profile_id = checked_id(payload.get('id'))
            with self.store.lock:
                profile = next((p for p in self.store.data['profiles'] if p['id'] == profile_id), None)
                if profile is None:
                    raise ConnectionError('not_found', '连接已移除，请刷新列表')
                profile = copy.deepcopy(profile)
            return {'ok': True, 'profile': self.public(profile)}
        if action in ('save', 'test', 'trust'):
            profile = self.store.prepare(payload['profile']) if isinstance(payload.get('profile'), dict) else self.get_profile(payload)
            validate = action != 'save' or payload.get('validate', True)
            if action == 'trust':
                host_key = payload.get('host_key')
                if profile['type'] != 'sftp' or not isinstance(host_key, str) or len(host_key) > 8192:
                    raise ConnectionError('host_key', '服务器指纹资料无效，请重新测试连接')
                profile['host_key'] = host_key
            try:
                if validate:
                    self.verify(profile)
                self.check_cancel(request_id)
                persist = action == 'save' or action == 'trust' and payload.get('then_action', 'save') == 'save'
                with self.lock:
                    self.check_cancel(request_id)
                    if persist:
                        self.commit(request_id, lambda: self.store.put(profile, activate=bool(payload.get('activate', True))))
                    self.status[(profile['id'], profile['revision'])] = ('available' if validate else 'saved', '')
                return {'ok': True, 'profile': self.public(profile), 'active_id': self.store.data['active_id']}
            except (BackendError, ConnectionError) as exc:
                self.failure(profile, exc)
                raise
            finally:
                self.discard_verified_listing()
        if action == 'activate':
            profile = self.get_profile(payload)
            listing = {}
            self.verify(profile, listing=listing)
            self.check_cancel(request_id)
            with self.lock:
                self.check_cancel(request_id)
                self.commit(request_id, lambda: self.store.update(profile['id'], active_id=profile['id'], last_dir=profile.get('last_dir') or '/'))
                self.status[(profile['id'], profile['revision'])] = ('available', '')
                if listing and listing_generation == self.listing_generation:
                    listing['request_id'] = request_id
                    self.verified_listing = listing
            return {'ok': True, 'profile': self.public(profile), 'active_id': profile['id']}
        if action == 'delete':
            profile_id = checked_id(payload.get('id'))
            try:
                self.commit(request_id, lambda: self.store.delete(profile_id))
            finally:
                self.discard_verified_listing()
            return self.profiles()
        if action == 'default':
            self.commit(request_id, lambda: self.store.update(checked_id(payload.get('id')), default_id=payload['id']))
            return self.profiles()
        if action == 'remember':
            self.commit(request_id, lambda: self.store.update(checked_id(payload.get('id')), last_dir=logical_path(payload.get('path') or '/')))
            return {'ok': True}
        if action == 'clear_session':
            profile_id = checked_id(payload.get('id'))
            # Media already in flight retains its source; only future connections reconnect.
            with self.lock:
                self.check_cancel(request_id)
                self.discard_verified_listing()
                keys = [key for key in self.backends if key[0] == profile_id]
                for key in keys:
                    self.retired_backends.append(self.backends.pop(key))
                profile = self.store.get(profile_id)
                self.status[(profile_id, profile['revision'])] = ('saved', '')
            return self.profiles()
        if action in ('list', 'media', 'search'):
            order = self.advance_playback(payload['playback_order']) if action == 'media' and 'playback_order' in payload else None
            profile = self.get_profile(payload)
            path = logical_path(payload.get('path') or '/')
            playback = None
            try:
                if action == 'list':
                    return self.list(profile, path, payload.get('refresh', False), request_id)
                if action == 'search':
                    return self.search(profile, path, payload, request_id)
                playback = self.start_playback(profile, path, order, request_id) if order is not None else None
                return {'ok': True, 'url': self.ticket(profile, path, playback=playback), 'title': path.rsplit('/', 1)[-1],
                        'profile_id': profile['id'], 'revision': profile['revision'], 'playback_id': playback}
            except (BackendError, ConnectionError) as exc:
                if playback:
                    self.end_playback(playback)
                if action not in ('list', 'search') or getattr(exc, 'code', '') != 'cancelled':
                    self.failure(profile, exc)
                raise
        raise ConnectionError('action', '未知的网盘操作')

    def failure(self, profile, exc):
        code = getattr(exc, 'code', '')
        if code in ('auth', 'authentication', 'unauthorized', 'auth_required', 'auth_failed'):
            state = 'auth_required'
        elif code in ('host_key_required', 'host_key_changed', 'credentials_unavailable'):
            state = code
        else:
            state = 'unreachable'
        self.status[(profile['id'], profile['revision'])] = (state, getattr(exc, 'message', '连接失败'))

    def close(self):
        self.discard_verified_listing()
        self.end_playback()
        for backend in list(self.backends.values()) + self.retired_backends:
            try:
                backend.close()
            except Exception:
                pass

    def search(self, profile, root, payload, request_id):
        keyword = payload.get('keyword', '')
        if not isinstance(keyword, str) or not 1 <= len(keyword.strip()) <= 128:
            raise ConnectionError('query', '请输入 1 到 128 字的搜索内容')
        limit, offset = payload.get('limit', 80), payload.get('offset', 0)
        if isinstance(limit, bool) or not isinstance(limit, int) or not 1 <= limit <= 200 or not isinstance(offset, int) or offset < 0:
            raise ConnectionError('query', '搜索分页参数无效')
        if not self.search_lock.acquire(blocking=False):
            raise ConnectionError('busy', '上一轮目录搜索仍在进行，请稍候')
        try:
            key = (profile['id'], profile['revision'], root, keyword.casefold().strip())
            now = time.monotonic()
            for old_key, old in list(self.searches.items()):
                if now - old['time'] > 600:
                    self.searches.pop(old_key)
            state = self.searches.get(key)
            if state is None or payload.get('refresh'):
                state = {'queue': deque([root]), 'visited': set(), 'items': [], 'scanned': 0, 'time': now, 'notice': ''}
                self.searches[key] = state
                while len(self.searches) > 8:
                    self.searches.popitem(last=False)
            self.searches.move_to_end(key)
            if payload.get('resume') or not state['visited']:
                deadline = time.monotonic() + 8
                directories = 0
                backend = self.backend(profile)
                check_cancel = self._metadata_cancel_check(request_id)
                while state['queue'] and directories < 100 and time.monotonic() < deadline:
                    self.check_cancel(request_id)
                    folder = state['queue'].popleft()
                    if folder in state['visited']:
                        continue
                    state['visited'].add(folder)
                    directories += 1
                    try:
                        rows = self._list_backend(profile, backend, folder, request_id=request_id, check_cancel=check_cancel)
                    except ConnectionError as exc:
                        if exc.code == 'cancelled':
                            state['queue'].appendleft(folder)
                            state['visited'].discard(folder)
                        raise
                    except BackendError:
                        if folder == root:
                            raise
                        state['notice'] = '部分目录暂不可读，已跳过；可进入具体目录后重试'
                        continue
                    for row in rows:
                        name = row.get('name')
                        if not isinstance(name, str) or '/' in name or '\\' in name or name in ('', '.', '..'):
                            continue
                        target = logical_path(folder.rstrip('/') + '/' + name)
                        state['scanned'] += 1
                        if row.get('directory') and len(state['queue']) + len(state['visited']) < 20000:
                            state['queue'].append(target)
                        if key[3] in name.casefold() and len(state['items']) < 5000:
                            state['items'].append({'name': name, 'directory': bool(row.get('directory')), 'path': target})
                    if len(state['items']) >= 5000 or state['scanned'] >= 200000:
                        state['queue'].clear()
                        state['notice'] = '搜索达到容量上限，请进入更具体的目录搜索'
                        break
            state['time'] = time.monotonic()
            complete = not state['queue']
            notice = state['notice'] or ('' if complete else '本轮目录搜索已暂停，可继续搜索；未扫描部分尚未包含在结果中')
            return {'ok': True, 'profile_id': profile['id'], 'revision': profile['revision'],
                    'items': state['items'][offset:offset + limit], 'scanned': state['scanned'],
                    'complete': complete, 'partial': not complete or bool(state['notice']),
                    'has_more': offset + limit < len(state['items']), 'total': len(state['items']),
                    'next_offset': min(offset + limit, len(state['items'])), 'notice': notice}
        finally:
            self.search_lock.release()


def error_result(exc):
    if isinstance(exc, (ConnectionError, BackendError)):
        return {'ok': False, 'code': exc.code, 'message': exc.message, 'details': getattr(exc, 'details', {})}
    return {'ok': False, 'code': 'internal', 'message': '网盘操作失败，请重试或检查连接配置'}


def archive_parts(path):
    if not path.startswith('/@archive/'):
        return None
    match = re.fullmatch(r'/@archive/([A-Za-z0-9_-]+)(/.*)?', path)
    if not match:
        raise ConnectionError('path', '压缩包目录地址无效')
    try:
        encoded = match[1]
        archive = base64.urlsafe_b64decode(encoded + '=' * (-len(encoded) % 4)).decode('utf-8')
        return logical_path(archive), logical_path(match[2] or '/')
    except (ValueError, UnicodeError):
        raise ConnectionError('path', '压缩包目录地址无效') from None


def range_spec(value, size):
    if not value:
        return 0, size, False
    match = re.fullmatch(r'bytes=(\d*)-(\d*)', value)
    if not match or not any(match.groups()):
        raise ValueError()
    first, last = match.groups()
    if not first:
        length = min(int(last), size)
        if length <= 0:
            raise ValueError()
        return size - length, length, True
    start = int(first)
    end = min(int(last) if last else size - 1, size - 1)
    if start >= size or end < start:
        raise ValueError()
    return start, end - start + 1, True


class Handler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def log_message(self, *_):
        pass

    def json(self, data, status=200):
        blob = json.dumps(data, ensure_ascii=False, separators=(',', ':')).encode('utf-8')
        self.send_response(status)
        self.send_header('Content-Type', 'application/json; charset=utf-8')
        self.send_header('Cache-Control', 'no-store')
        if self.close_connection:
            self.send_header('Connection', 'close')
        self.send_header('Content-Length', str(len(blob)))
        self.end_headers()
        if self.command != 'HEAD':
            self.wfile.write(blob)

    def allowed(self):
        return (self.client_address[0] == '127.0.0.1' and
                self.headers.get('Host') == '127.0.0.1:' + str(self.server.server_port))

    def discard_rejected_body(self):
        # A small already-sent body left unread can reset the Windows socket
        # before its 403 reaches the client. Drain only a bounded, framed body;
        # authorization has already failed and no RPC is ever dispatched.
        lengths = self.headers.get_all('Content-Length', [])
        if self.headers.get('Transfer-Encoding') or len(lengths) != 1 or not re.fullmatch(r'\d{1,5}', lengths[0]):
            return
        remaining = int(lengths[0])
        if remaining > 65536:
            return
        previous_timeout = self.connection.gettimeout()
        deadline = time.monotonic() + 0.2
        try:
            while remaining:
                budget = deadline - time.monotonic()
                if budget <= 0:
                    break
                self.connection.settimeout(budget)
                chunk = self.rfile.read1(min(remaining, 8192))
                if not chunk:
                    break
                remaining -= len(chunk)
        except (OSError, ValueError):
            pass
        finally:
            self.connection.settimeout(previous_timeout)

    def do_POST(self):
        if (not self.allowed() or self.path != '/rpc' or self.headers.get('Origin') or
                self.headers.get('Authorization') != 'Bearer ' + self.server.secret):
            self.close_connection = True
            self.discard_rejected_body()
            self.json({'ok': False}, 403)
            return
        try:
            length = int(self.headers.get('Content-Length', '0'))
            if not 0 < length <= 2 * 1024 * 1024:
                raise ValueError()
            request = json.loads(self.rfile.read(length).decode('utf-8'))
            result = self.server.broker.handle(request['action'], request.get('payload') or {}, request.get('request_id', ''))
        except Exception as exc:
            result = error_result(exc)
        self.json(result)

    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        token = self.path.removeprefix('/media/')
        if not self.allowed() or not self.path.startswith('/media/') or not re.fullmatch(r'[\w-]{40,80}', token):
            self.json({'ok': False}, 404)
            return
        broker = self.server.broker
        with broker.lock:
            target = broker.tickets.get(token)
            playback = broker.ticket_playbacks.get(token)
            movie = broker.current_playback
            active_playback = playback if movie and movie['id'] == playback else None
            playback_backend = movie['backend'] if active_playback else None
        if target is None:
            self.json({'ok': False}, 404)
            return
        resource = None
        state_key, state_serial = None, None
        headers_sent = False
        request_started = time.perf_counter()
        bytes_sent = 0
        first_chunk_recorded = False
        read_state, read_code = 'complete', ''
        read_size = 256 * 1024
        try:
            profile, path = target
            if self.command != 'HEAD':
                state_key, state_serial = broker.media_begin(profile, path, playback=playback)
                with broker.lock:
                    if (profile['type'] == 'alist' and active_playback and broker.current_playback is movie
                            and movie.get('first_read_serial') == state_serial):
                        # Deliver the initial container header sooner. All
                        # subsequent reads, seeks and auxiliary files keep the
                        # normal bulk-read size.
                        read_size = 64 * 1024
            metadata_started = time.perf_counter()
            backend = playback_backend if playback_backend else broker.backend(profile)
            archive = archive_parts(path)
            if not archive and callable(getattr(backend, 'resolve', None)):
                resolved = backend.resolve(path, playback=active_playback) if active_playback and profile['type'] == 'alist' else backend.resolve(path)
            else:
                resolved = None
            info = resolved.info if resolved else (backend.stat_archive(*archive) if archive else backend.stat(path))
            if state_key is not None:
                broker.media_update(state_key, state_serial, playback=playback, route=resolved.route if resolved else '')
                broker.media_diagnostic(state_key, state_serial, playback,
                                        metadata_ms=(time.perf_counter() - metadata_started) * 1000)
            size = int(info['size'])
            unknown = size < 0
            try:
                if unknown:
                    if self.headers.get('Range') not in (None, 'bytes=0-'):
                        raise BackendError('range_not_supported', '服务器未提供文件长度，此文件暂不支持定位')
                    start, length, partial = 0, None, False
                else:
                    start, length, partial = range_spec(self.headers.get('Range'), size)
            except ValueError:
                read_state, read_code = 'error', 'invalid_range'
                self.send_response(416)
                self.send_header('Content-Range', 'bytes */' + str(size))
                self.send_header('Content-Length', '0')
                self.end_headers()
                return
            if self.command != 'HEAD' and (length or unknown):
                if broker.stopping.is_set():
                    raise ConnectionError('cancelled', '播放器已退出')
                open_started = time.perf_counter()
                resource = resolved.open(start, length) if resolved else (backend.open_archive(*archive, start, length) if archive else backend.open(path, start, length))
                broker.media_update(state_key, state_serial, playback=playback, route=getattr(resource, 'route', resolved.route if resolved else ''),
                                    recoveries=getattr(resource, 'recovery_count', 0))
                broker.media_diagnostic(state_key, state_serial, playback, open_ms=(time.perf_counter() - open_started) * 1000,
                                        route=getattr(resource, 'route', resolved.route if resolved else ''))
            self.send_response(206 if partial else 200)
            self.send_header('Content-Type', mimetypes.guess_type(path)[0] or 'application/octet-stream')
            self.send_header('Accept-Ranges', 'none' if unknown else 'bytes')
            if unknown:
                self.send_header('Transfer-Encoding', 'chunked')
            else:
                self.send_header('Content-Length', str(length))
            self.send_header('Cache-Control', 'private, no-store')
            if partial:
                self.send_header('Content-Range', f'bytes {start}-{start + length - 1}/{size}')
            self.end_headers()
            headers_sent = True
            if self.command != 'HEAD':
                remaining = length
                while remaining or unknown:
                    if broker.stopping.is_set():
                        raise ConnectionError('cancelled', '播放器已退出')
                    chunk = resource.read(read_size if unknown else min(read_size, remaining))
                    if not chunk:
                        if unknown:
                            self.wfile.write(b'0\r\n\r\n')
                            break
                        raise BackendError('read_interrupted', '媒体读取提前结束，请检查网络后重新打开')
                    if not first_chunk_recorded:
                        first_chunk_recorded = True
                        read_size = 256 * 1024
                        broker.media_diagnostic(state_key, state_serial, playback,
                                                first_chunk_ms=(time.perf_counter() - request_started) * 1000)
                    if unknown:
                        self.wfile.write(format(len(chunk), 'x').encode('ascii') + b'\r\n' + chunk + b'\r\n')
                    else:
                        self.wfile.write(chunk)
                        remaining -= len(chunk)
                    bytes_sent += len(chunk)
        except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError):
            read_state = 'client_closed'
        except Exception as exc:
            read_state = 'error'
            if state_key is not None:
                failure = error_result(exc)
                read_code = failure['code']
                broker.media_update(state_key, state_serial, playback=playback, state='error', code=failure['code'], message=failure['message'])
            if not headers_sent:
                self.json(error_result(exc), 502)
            else:
                self.close_connection = True
        finally:
            if state_key is not None:
                broker.media_diagnostic(state_key, state_serial, playback, bytes_sent=bytes_sent,
                                        request_ms=(time.perf_counter() - request_started) * 1000,
                                        read_state=read_state, read_code=read_code)
            if state_key is not None and resource is not None:
                broker.media_update(state_key, state_serial, playback=playback, route=getattr(resource, 'route', resolved.route if resolved else ''),
                                    recoveries=getattr(resource, 'recovery_count', 0))
            if resource is not None:
                try:
                    resource.close()
                except Exception:
                    pass


def process_alive(pid):
    if not pid:
        return True
    if os.name == 'nt':
        import ctypes
        dll = ctypes.WinDLL('kernel32', use_last_error=True)
        dll.OpenProcess.restype = ctypes.c_void_p
        dll.OpenProcess.argtypes = [ctypes.c_ulong, ctypes.c_int, ctypes.c_ulong]
        dll.CloseHandle.argtypes = [ctypes.c_void_p]
        handle = dll.OpenProcess(0x1000, False, pid)
        if not handle:
            return False
        code = ctypes.c_ulong()
        dll.GetExitCodeProcess.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_ulong)]
        alive = bool(dll.GetExitCodeProcess(handle, ctypes.byref(code))) and code.value == 259
        dll.CloseHandle(handle)
        return alive
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def endpoint_path(config, owner):
    return Path(config).resolve() / 'cache/network-connections' / str(owner) / 'endpoint.json'


def serve(config, owner):
    ready = endpoint_path(config, owner)
    broker = Broker(config)
    broker.owner = owner
    server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
    server.daemon_threads = True
    server.secret = secrets.token_urlsafe(48)
    server.broker = broker
    broker.url = f'http://127.0.0.1:{server.server_port}'
    endpoint = {'port': server.server_port, 'secret': server.secret, 'pid': os.getpid(), 'owner': owner}
    ready.parent.mkdir(parents=True, exist_ok=True)
    temporary = ready.with_suffix('.tmp')
    temporary.write_text(json.dumps(endpoint), encoding='utf-8')
    os.replace(temporary, ready)

    def watcher():
        while not broker.stopping.wait(1):
            if not process_alive(owner):
                break
        server.shutdown()

    threading.Thread(target=watcher, daemon=True).start()
    try:
        server.serve_forever(poll_interval=.25)
    finally:
        server.server_close()
        broker.close()
        try:
            if json.loads(ready.read_text(encoding='utf-8')).get('secret') == server.secret:
                ready.unlink(missing_ok=True)
        except (OSError, ValueError):
            pass


def rpc(endpoint, request, timeout=35):
    data = json.dumps(request, ensure_ascii=False).encode('utf-8')
    url = 'http://127.0.0.1:' + str(int(endpoint['port'])) + '/rpc'
    message = urllib.request.Request(url, data, {'Content-Type': 'application/json',
                                               'Authorization': 'Bearer ' + endpoint['secret']})
    # Never inherit an HTTP proxy for the private loopback control channel.
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    with opener.open(message, timeout=timeout) as response:
        return json.load(response)


def ensure_endpoint(config, owner):
    ready = endpoint_path(config, owner)
    def current():
        try:
            endpoint = json.loads(ready.read_text(encoding='utf-8'))
            if endpoint.get('owner') == owner and process_alive(endpoint['pid']) and rpc(endpoint, {'action': 'ping'}, 1).get('ok'):
                return endpoint
        except (OSError, ValueError, KeyError, urllib.error.URLError, TimeoutError):
            pass
        return None
    result = current()
    if result:
        return result
    ready.parent.mkdir(parents=True, exist_ok=True)
    lock = ready.with_suffix('.start-lock')
    deadline = time.monotonic() + 12
    while time.monotonic() < deadline:
        result = current()
        if result:
            return result
        acquired = False
        try:
            fd = os.open(lock, os.O_CREAT | os.O_EXCL | os.O_WRONLY)
            os.close(fd)
            acquired = True
            # Recheck after winning the process-start race.
            result = current()
            if result:
                return result
            flags = subprocess.CREATE_NO_WINDOW if os.name == 'nt' else 0
            process = subprocess.Popen([sys.executable, '-B', '-X', 'utf8', str(Path(__file__).resolve()),
                                        '--config-dir', str(Path(config).resolve()), '--owner-pid', str(owner), '--serve'],
                                       stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                       creationflags=flags)
            for _ in range(100):
                result = current()
                if result:
                    return result
                if process.poll() is not None:
                    raise ConnectionError('startup', '网盘服务启动失败，请检查运行依赖与连接文件')
                time.sleep(.08)
        except FileExistsError:
            try:
                if time.time() - lock.stat().st_mtime > 20:
                    lock.unlink(missing_ok=True)
            except OSError:
                pass
            time.sleep(.08)
        finally:
            if acquired:
                lock.unlink(missing_ok=True)
    raise ConnectionError('startup', '网盘服务启动超时，请重试')


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--config-dir', required=True)
    parser.add_argument('--owner-pid', type=int, required=True)
    parser.add_argument('--request-file')
    parser.add_argument('--serve', action='store_true')
    args = parser.parse_args()
    if args.serve:
        serve(args.config_dir, args.owner_pid)
        return 0
    try:
        if not args.request_file:
            raise ValueError()
        path = Path(args.request_file)
        if path.stat().st_size > 2 * 1024 * 1024:
            raise ValueError()
        request = json.loads(path.read_text(encoding='utf-8-sig'))
        endpoint = ensure_endpoint(args.config_dir, args.owner_pid)
        result = rpc(endpoint, request)
    except Exception as exc:
        result = error_result(exc)
    print(json.dumps(result, ensure_ascii=False, separators=(',', ':')))
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
