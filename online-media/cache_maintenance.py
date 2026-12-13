"""Bounded cleanup for files owned by this mpv configuration (stdlib only).

The command previews by default. Runtime callers must opt in with --apply and
run this helper asynchronously while the player is idle. No browser is killed,
no credentials are opened, and unknown/active/reparse-point content is retained.
"""
from __future__ import annotations

import argparse
import ctypes
from ctypes import wintypes
import hashlib
import json
import math
import os
from pathlib import Path
import re
import stat
import tempfile
import time

TTL = 24 * 60 * 60
CACHE_LIMIT = 256 * 1024 * 1024
ENTRY_LIMIT = 16 * 1024 * 1024
MARKER = '.mpv-uperfic-profile.json'
PROFILE = re.compile(r'mpv-uperfic-douyin-[A-Za-z0-9_-]{6,64}\Z')
SOURCE = re.compile(r'danmaku-(youku|tencent)-([A-Za-z0-9_=\-]{1,128})\.json\Z')
TEMP_FILE = re.compile(r'(?:mpv-uperfic-(?:bilibili|douyu|huya|douyin)-live-danmaku-(\d+)-\d+\.jsonl(?:\.stop)?|mpv-uperfic-probe-(\d+)-\d+-\d+\.json|uosc-danmaku-(\d+)\.ass|mpv-uperfic-bilibili-subtitle-(\d+)-\d+\.srt(?:\.tmp)?)\Z')


def is_reparse(path: Path) -> bool:
    info = path.lstat()
    return stat.S_ISLNK(info.st_mode) or bool(getattr(info, 'st_file_attributes', 0) & 0x400)


def safe_root(path: Path) -> Path | None:
    """Keep the lexical path: resolve() would conceal a junction from checks."""
    path = Path(os.path.abspath(path))
    try:
        if not path.is_dir() or any(is_reparse(p) for p in [path, *path.parents]):
            return None
    except OSError:
        return None
    return path


def direct_child(root: Path, path: Path) -> bool:
    return path.parent == root and path.name not in ('', '.', '..')


def finite_number(value) -> bool:
    # JSON booleans compare equal to 0/1 in Python, but Lua rejects them.
    if type(value) not in (int, float):
        return False
    try:
        return math.isfinite(value)
    except OverflowError:
        return False


def numeric_is(value, *allowed) -> bool:
    return finite_number(value) and value in allowed


def cache_root(config_dir) -> Path | None:
    # Installed editions intentionally link the top-level cache to LocalAppData.
    # Resolve only this explicitly selected root; entries below it stay lexical.
    if not config_dir:
        return None
    try:
        selected = Path(config_dir) / 'cache'
        return safe_root(selected.resolve(strict=True))
    except (OSError, RuntimeError):
        return None


def _kernel():
    kernel = ctypes.WinDLL('kernel32', use_last_error=True)
    kernel.OpenProcess.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
    kernel.OpenProcess.restype = wintypes.HANDLE
    kernel.CloseHandle.argtypes = [wintypes.HANDLE]
    kernel.GetExitCodeProcess.argtypes = [wintypes.HANDLE, ctypes.POINTER(wintypes.DWORD)]
    kernel.GetProcessTimes.argtypes = [wintypes.HANDLE, *([ctypes.POINTER(wintypes.FILETIME)] * 4)]
    return kernel


def process_identity(pid: int) -> dict:
    """Creation time prevents an unrelated reused PID from proving ownership."""
    if not isinstance(pid, int) or pid <= 0:
        return {'state': 'unknown'}
    if os.name != 'nt':
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return {'state': 'dead'}
        except OSError:
            return {'state': 'unknown'}
        created = None
        try:
            fields = (Path('/proc') / str(pid) / 'stat').read_text(encoding='utf-8')
            tail = fields.rsplit(')', 1)[1].split()
            # /proc/<pid>/stat field 22 (starttime) is index 19 after comm/state.
            created = int(tail[19])
        except (OSError, ValueError, IndexError):
            pass
        return {'state': 'alive', 'created': created}
    kernel = _kernel()
    handle = kernel.OpenProcess(0x1000, False, pid)
    if not handle:
        return {'state': 'dead' if ctypes.get_last_error() in (87, 1168) else 'unknown'}
    try:
        code = wintypes.DWORD()
        times = [wintypes.FILETIME() for _ in range(4)]
        if not kernel.GetExitCodeProcess(handle, ctypes.byref(code)):
            return {'state': 'unknown'}
        if code.value != 259:
            return {'state': 'dead'}
        if not kernel.GetProcessTimes(handle, *(ctypes.byref(t) for t in times)):
            return {'state': 'unknown'}
        return {'state': 'alive', 'created': (times[0].dwHighDateTime << 32) | times[0].dwLowDateTime}
    finally:
        kernel.CloseHandle(handle)


def _atomic_json(path: Path, value: dict):
    temporary = path.with_name(path.name + '.tmp-' + str(os.getpid()))
    try:
        with temporary.open('x', encoding='utf-8') as stream:
            json.dump(value, stream, ensure_ascii=False, separators=(',', ':'))
        os.replace(temporary, path)
    finally:
        try:
            temporary.unlink(missing_ok=True)
        except OSError:
            pass


def mark_profile(profile: Path, browser_pid: int | None = None) -> None:
    """Called only for the fresh profile created by douyin_live_danmaku."""
    root = safe_root(Path(tempfile.gettempdir()))
    if root is None or not direct_child(root, profile) or not PROFILE.fullmatch(profile.name) or is_reparse(profile):
        raise ValueError('invalid_owned_profile')
    owner = process_identity(os.getpid())
    browser = process_identity(browser_pid) if browser_pid else None
    if owner.get('created') is None or (browser and browser.get('created') is None):
        raise OSError('cannot_identify_owned_process')
    marker = {'version': 1, 'kind': 'douyin-browser', 'created_at': time.time(),
              'owner': {'pid': os.getpid(), 'created': owner['created']},
              'browser': {'pid': browser_pid, 'created': browser['created']} if browser else None}
    _atomic_json(profile / MARKER, marker)


def _record_inactive(value: dict | None, probe) -> bool:
    if value is None:
        return True
    if not isinstance(value, dict) or type(value.get('pid')) is not int or type(value.get('created')) is not int:
        return False
    observed = probe(value['pid'])
    return observed.get('state') == 'dead' or (observed.get('state') == 'alive'
        and observed.get('created') is not None and observed['created'] != value['created'])


def _browser_command_lines() -> list[str] | None:
    """Legacy cleanup is manual; unreadable browser processes fail closed."""
    if os.name != 'nt':
        return None
    kernel = _kernel()
    class ProcessEntry(ctypes.Structure):
        _fields_ = [('size', wintypes.DWORD), ('usage', wintypes.DWORD), ('pid', wintypes.DWORD),
                    ('heap', ctypes.c_size_t), ('module', wintypes.DWORD), ('threads', wintypes.DWORD),
                    ('parent', wintypes.DWORD), ('priority', wintypes.LONG), ('flags', wintypes.DWORD),
                    ('exe', wintypes.WCHAR * 260)]
    class UnicodeString(ctypes.Structure):
        _fields_ = [('length', wintypes.USHORT), ('maximum', wintypes.USHORT), ('buffer', ctypes.c_void_p)]
    kernel.CreateToolhelp32Snapshot.argtypes = [wintypes.DWORD, wintypes.DWORD]
    kernel.CreateToolhelp32Snapshot.restype = wintypes.HANDLE
    kernel.Process32FirstW.argtypes = [wintypes.HANDLE, ctypes.POINTER(ProcessEntry)]
    kernel.Process32NextW.argtypes = [wintypes.HANDLE, ctypes.POINTER(ProcessEntry)]
    ntdll = ctypes.WinDLL('ntdll')
    ntdll.NtQueryInformationProcess.argtypes = [wintypes.HANDLE, wintypes.ULONG, ctypes.c_void_p,
                                             wintypes.ULONG, ctypes.POINTER(wintypes.ULONG)]
    snapshot = kernel.CreateToolhelp32Snapshot(2, 0)
    if snapshot == ctypes.c_void_p(-1).value:
        return None
    commands = []
    try:
        entry = ProcessEntry(); entry.size = ctypes.sizeof(entry)
        exists = kernel.Process32FirstW(snapshot, ctypes.byref(entry))
        while exists:
            if entry.exe.lower() in ('chrome.exe', 'msedge.exe', 'chromium.exe'):
                handle = kernel.OpenProcess(0x1000, False, entry.pid)
                if not handle:
                    if ctypes.get_last_error() not in (87, 1168):
                        return None
                else:
                    try:
                        needed = wintypes.ULONG()
                        ntdll.NtQueryInformationProcess(handle, 60, None, 0, ctypes.byref(needed))
                        if not 0 < needed.value <= 1024 * 1024:
                            return None
                        buffer = ctypes.create_string_buffer(needed.value)
                        status = ntdll.NtQueryInformationProcess(handle, 60, buffer, len(buffer), ctypes.byref(needed))
                        if status < 0:
                            return None
                        string = UnicodeString.from_buffer(buffer)
                        begin, end = ctypes.addressof(buffer), ctypes.addressof(buffer) + len(buffer)
                        if string.length % 2 or not begin <= string.buffer <= end - string.length:
                            return None
                        commands.append(ctypes.wstring_at(string.buffer, string.length // 2))
                    finally:
                        kernel.CloseHandle(handle)
            exists = kernel.Process32NextW(snapshot, ctypes.byref(entry))
        return commands
    finally:
        kernel.CloseHandle(snapshot)


def exclusively_available(path: Path) -> bool:
    if os.name != 'nt':
        try:
            import fcntl
            with path.open('rb') as stream:
                fcntl.flock(stream.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            return True
        except OSError:
            return False
    kernel = _kernel()
    kernel.CreateFileW.argtypes = [wintypes.LPCWSTR, wintypes.DWORD, wintypes.DWORD,
                                 ctypes.c_void_p, wintypes.DWORD, wintypes.DWORD, wintypes.HANDLE]
    kernel.CreateFileW.restype = wintypes.HANDLE
    handle = kernel.CreateFileW(str(path), 0x80000000 | 0x40000000, 0, None, 3, 0x80, None)
    if handle == ctypes.c_void_p(-1).value:
        return False
    kernel.CloseHandle(handle)
    return True


class BudgetExceeded(Exception):
    pass


class Maintenance:
    def __init__(self, *, apply=False, seconds=1.5, max_files=512, now=None,
                 probe=process_identity, browser_lines=_browser_command_lines, details=False, scan=False):
        self.apply, self.deadline, self.max_files = apply, time.monotonic() + seconds, max_files
        self.now, self.probe, self.browser_lines = now or time.time(), probe, browser_lines
        self.details, self.visited, self.deleted = details, 0, 0
        self.scan = scan
        self.resume = {'category': 'source-json', 'cursors': {}, 'completed': [], 'profiles': {}}
        self.current_category = None
        self.advanced = 0
        self.result = {'version': 2, 'mode': 'scan' if scan else ('apply' if apply else 'preview'),
                       'apply': apply, 'candidates': 0, 'candidate_bytes': 0,
                       'deleted_files': 0, 'deleted_bytes': 0, 'deleted_profiles': 0,
                       'retained': 0, 'failures': [], 'budget_exhausted': False,
                       'complete': False, 'partial': True, 'resume_required': False}
        if details:
            self.result['items'] = []

    def check(self, visit=False):
        if visit:
            self.visited += 1
        if time.monotonic() >= self.deadline or self.deleted >= self.max_files or self.visited > self.max_files * 32:
            raise BudgetExceeded()

    def candidate(self, path, kind, size):
        self.result['candidates'] += 1
        self.result['candidate_bytes'] += size
        if self.details:
            self.result['items'].append({'path': str(path), 'kind': kind, 'bytes': size})

    def failure(self, path):
        if len(self.result['failures']) < 20:
            self.result['failures'].append(str(path))

    def _entries(self, root, pattern):
        """Only enumerate the selected root; unknown names are never stat'ed."""
        rows = []
        with os.scandir(root) as entries:
            for entry in entries:
                self.check()
                if pattern.fullmatch(entry.name):
                    rows.append(root / entry.name)
        return sorted(rows, key=lambda item: item.name)

    def _after_cursor(self, paths, category):
        cursor = self.resume['cursors'].get(category, '')
        return [path for path in paths if path.name > cursor]

    def _advance(self, category, name):
        self.resume['cursors'][category] = name
        self.advanced += 1

    def _source_row(self, path, match):
        """Single schema authority shared by cleanup and the read-only scan."""
        info = path.lstat()
        if is_reparse(path) or not stat.S_ISREG(info.st_mode):
            return info, None, 'linked-or-unknown'
        if info.st_mtime > self.now or not 0 < info.st_size <= ENTRY_LIMIT:
            return info, None, 'future-or-oversize'
        try:
            with path.open('r', encoding='utf-8') as stream:
                value = json.load(stream)
            saved = value.get('saved') if isinstance(value, dict) else None
            if (not isinstance(value, dict) or not numeric_is(value.get('version'), 1)
                or value.get('vid') != match[2] or not finite_number(saved)
                or saved > self.now or not isinstance(value.get('comments'), list)
                or not 0 < len(value['comments']) <= 100000):
                return info, None, 'unknown-format'
            if any(not isinstance(item, dict) or not finite_number(item.get('time')) or item['time'] < 0
                or not isinstance(item.get('text'), str) or not numeric_is(item.get('type'), 1, 4, 5)
                or not numeric_is(item.get('size'), 25) for item in value['comments']):
                return info, None, 'unknown-format'
            return info, max(saved, info.st_mtime), None
        except (ValueError, UnicodeError, RecursionError):
            return info, None, 'unknown-format'

    def remove_file(self, path, info):
        self.check()
        try:
            current = path.lstat()
            if (safe_root(path.parent) is None or is_reparse(path)
                or (current.st_size, current.st_mtime_ns) != (info.st_size, info.st_mtime_ns)
                or not exclusively_available(path)):
                self.result['retained'] += 1
                return False
            path.unlink()
            self.deleted += 1
            self.result['deleted_files'] += 1
            self.result['deleted_bytes'] += info.st_size
            return True
        except OSError:
            self.failure(path)
            return False

    def source_cache(self, config_dir):
        cache = cache_root(config_dir)
        if cache is None:
            if config_dir and os.path.lexists(Path(config_dir) / 'cache'):
                self.failure('source-json-root')
            return
        capacity = self.resume.get('source_capacity')
        if capacity is None:
            capacity = {'phase': 'measure', 'bytes': 0, 'newest': '', 'stamp': 0}
            self.resume['source_capacity'] = capacity
            self.resume['cursors'].pop('source-json', None)
        while True:
            for path in self._after_cursor(self._entries(cache, SOURCE), 'source-json'):
                self.check(True)
                match = SOURCE.fullmatch(path.name)
                try:
                    info, stamp, reason = self._source_row(path, match)
                    if reason:
                        self.result['retained'] += 1
                    elif capacity['phase'] == 'measure':
                        if self.now - stamp >= TTL:
                            # Expiry can progress before a large directory's
                            # capacity measurement has finished.
                            self.candidate(path, 'source-json', info.st_size)
                            if self.apply:
                                self.remove_file(path, info)
                        else:
                            # Scalar measurement survives bounded batches. No
                            # large path list or second cache file is persisted.
                            capacity['bytes'] += info.st_size
                            if (stamp, path.name) >= (capacity['stamp'], capacity['newest']):
                                capacity['stamp'], capacity['newest'] = stamp, path.name
                    elif (capacity['bytes'] > CACHE_LIMIT and path.name != capacity['newest']
                          and 300 <= self.now - stamp < TTL):
                        self.candidate(path, 'source-json', info.st_size)
                        if not self.apply or self.remove_file(path, info):
                            capacity['bytes'] = max(0, capacity['bytes'] - info.st_size)
                    self._advance('source-json', path.name)
                except OSError:
                    self.result['retained'] += 1
                    self.failure(path)
                    self._advance('source-json', path.name)
            self.resume['cursors'].pop('source-json', None)
            if capacity['phase'] == 'measure' and capacity['bytes'] > CACHE_LIMIT:
                # Deterministic lexical pruning rechecks schema, age and lock
                # using the complete measured capacity and keeps its newest row.
                capacity['phase'] = 'prune'
                self.advanced += 1
                continue
            self.resume.pop('source_capacity', None)
            return

    def _profile_files(self, profile):
        files, directories = [], []
        def visit(directory):
            self.check(True)
            if is_reparse(directory):
                raise ValueError('reparse_profile')
            for path in directory.iterdir():
                self.check(True)
                if is_reparse(path):
                    raise ValueError('reparse_profile')
                if path.is_dir():
                    visit(path); directories.append(path)
                elif path.is_file():
                    info = path.stat()
                    own_marker = path.name == MARKER and path.parent == profile
                    if (not own_marker and info.st_mtime > self.now) or not exclusively_available(path):
                        raise ValueError('busy_profile')
                    if not own_marker:
                        files.append((path, info))
                else:
                    raise ValueError('unknown_profile_content')
        visit(profile)
        return files, directories

    def _stream_profile(self, profile, value):
        """Trusted dead-owner profiles make progress without a full lock scan."""
        marker = profile / MARKER
        original = profile.lstat()
        self.candidate(profile, 'douyin-profile', 0)
        item = self.result['items'][-1] if self.details else None
        resume_at = self.resume['profiles'].get(profile.name, '')

        def advance(path):
            self.resume['profiles'][profile.name] = path.relative_to(profile).as_posix()
            self.advanced += 1

        def visit(directory):
            self.check(True)
            if safe_root(directory) is None:
                self.result['retained'] += 1
                return False
            empty = True
            for path in sorted(directory.iterdir(), key=lambda entry: entry.name):
                if path == marker:
                    continue
                try:
                    relative = path.relative_to(profile).as_posix()
                    if relative <= resume_at and not resume_at.startswith(relative + '/'):
                        # Retained entries already checked in the previous
                        # batch still prevent their directory being removed.
                        empty = False
                        continue
                    self.check(True)
                    if is_reparse(path):
                        self.result['retained'] += 1
                        empty = False
                    elif path.is_dir():
                        if visit(path):
                            self.check()
                            if self.apply:
                                if safe_root(path) is None:
                                    raise ValueError('reparse_profile')
                                path.rmdir()
                        else:
                            empty = False
                    elif path.is_file():
                        info = path.lstat()
                        if self.now - info.st_mtime < TTL:
                            self.result['retained'] += 1
                            empty = False
                            advance(path)
                            continue
                        self.result['candidate_bytes'] += info.st_size
                        if item is not None:
                            item['bytes'] += info.st_size
                        available = self.remove_file(path, info) if self.apply else exclusively_available(path)
                        if not available:
                            empty = False
                        advance(path)
                    else:
                        self.result['retained'] += 1
                        empty = False
                except (OSError, ValueError):
                    self.result['retained'] += 1
                    empty = False
                    advance(path)
            return empty

        empty = visit(profile)
        self.resume['profiles'].pop(profile.name, None)
        if not empty or not self.apply:
            return
        self.check()
        # Keep ownership through every partial pass. A concurrent new entry
        # makes rmdir fail; restore the marker for the same directory identity.
        if safe_root(profile) is None or any(path != marker for path in profile.iterdir()):
            return
        marker.unlink()
        try:
            profile.rmdir()
            self.result['deleted_profiles'] += 1
        except OSError:
            try:
                current = profile.lstat()
                if ((current.st_dev, current.st_ino) == (original.st_dev, original.st_ino)
                    and safe_root(profile) is not None and not os.path.lexists(marker)):
                    _atomic_json(marker, value)
            except OSError:
                pass
            raise

    def profile(self, root, profile, include_legacy):
        if not PROFILE.fullmatch(profile.name) or not direct_child(root, profile) or is_reparse(profile) or not profile.is_dir():
            return
        marker = profile / MARKER
        legacy = False
        try:
            if os.path.lexists(marker):
                if is_reparse(marker) or marker.stat().st_size > 4096:
                    return
                value = json.loads(marker.read_text(encoding='utf-8'))
                stamp = value.get('created_at')
                if (not numeric_is(value.get('version'), 1) or value.get('kind') != 'douyin-browser'
                    or not finite_number(stamp)
                    or self.now - stamp < TTL or not isinstance(value.get('owner'), dict)
                    or not _record_inactive(value['owner'], self.probe)
                    or not _record_inactive(value.get('browser'), self.probe)):
                    self.result['retained'] += 1
                    return
                self._stream_profile(profile, value)
                return
            else:
                legacy = True
                stamp = profile.stat().st_mtime
                if (not include_legacy or self.now - stamp < TTL
                    or not (profile / 'Local State').is_file() or not (profile / 'Default').is_dir()):
                    self.result['retained'] += 1
                    return
                commands = self.browser_lines()
                if commands is None or any(str(profile).casefold() in line.casefold() for line in commands):
                    self.result['retained'] += 1
                    return
            files, _directories = self._profile_files(profile)
            if any(self.now - info.st_mtime < TTL for _, info in files):
                self.result['retained'] += 1
                return
            self.candidate(profile, 'douyin-profile', sum(info.st_size for _, info in files))
            if not self.apply:
                return
            if legacy:
                owner = self.probe(os.getpid())
                if owner.get('created') is None:
                    self.result['retained'] += 1
                    return
                # If a bounded pass stops midway, later idle maintenance can finish.
                value = {'version': 1, 'kind': 'douyin-browser', 'created_at': stamp,
                    'owner': {'pid': os.getpid(), 'created': owner['created']}, 'browser': None}
                _atomic_json(marker, value)
            # Legacy preflight has proven the entire tree safe. Its new marker
            # makes any budget-limited partial deletion resumable automatically.
            self.result['candidates'] -= 1
            self.result['candidate_bytes'] -= sum(info.st_size for _, info in files)
            if self.details:
                self.result['items'].pop()
            self._stream_profile(profile, value)
        except (OSError, ValueError, TypeError, AttributeError, RecursionError):
            self.result['retained'] += 1

    def temporary(self, temp_root=None, include_legacy=False, category=None):
        root = safe_root(Path(temp_root or tempfile.gettempdir()))
        if root is None:
            self.failure('temporary-root')
            return
        category = category or 'temporary'
        pattern = PROFILE if category == 'douyin-profile' else TEMP_FILE
        if category == 'temporary':
            paths = self._entries(root, re.compile('(?:' + PROFILE.pattern[:-2] + '|' + TEMP_FILE.pattern[:-2] + r')\Z'))
        else:
            paths = self._entries(root, pattern)
        for path in self._after_cursor(paths, category):
            self.check(True)
            if PROFILE.fullmatch(path.name):
                self.profile(root, path, include_legacy)
                self._advance(category, path.name)
                continue
            match = TEMP_FILE.fullmatch(path.name)
            if not match or is_reparse(path) or not path.is_file():
                continue
            try:
                info = path.stat()
                pid = int(next(value for value in match.groups() if value))
                if self.now - info.st_mtime < TTL or self.probe(pid).get('state') != 'dead':
                    self.result['retained'] += 1
                    self._advance(category, path.name)
                    continue
                if not exclusively_available(path):
                    self.result['retained'] += 1
                    self._advance(category, path.name)
                    continue
                self.candidate(path, 'owned-temp', info.st_size)
                if self.apply:
                    self.remove_file(path, info)
                self._advance(category, path.name)
            except OSError:
                self.result['retained'] += 1
                self.failure(path)
                self._advance(category, path.name)
        self.resume['cursors'].pop(category, None)

    @staticmethod
    def _empty_summary():
        return {'total_files': 0, 'total_bytes': 0, 'cleanable_files': 0,
            'cleanable_bytes': 0, 'retained_files': 0, 'retained_bytes': 0,
            'complete': False, 'unknown_items': 0, 'reasons': {}}

    @staticmethod
    def _count(summary, info, cleanable=False, reason=None):
        summary['total_files'] += 1
        summary['total_bytes'] += info.st_size
        prefix = 'cleanable' if cleanable else 'retained'
        summary[prefix + '_files'] += 1
        summary[prefix + '_bytes'] += info.st_size
        if reason:
            summary['reasons'][reason] = summary['reasons'].get(reason, 0) + 1

    @staticmethod
    def _unknown(summary, reason):
        summary['unknown_items'] += 1
        summary['reasons'][reason] = summary['reasons'].get(reason, 0) + 1

    def _scan_source(self, config_dir, summary):
        selected = Path(config_dir) / 'cache' if config_dir else None
        root = cache_root(config_dir)
        if root is None:
            if selected is not None and os.path.lexists(selected):
                self._unknown(summary, 'unavailable-root')
            return
        rows = []
        for path in self._entries(root, SOURCE):
            self.check(True)
            try:
                info, stamp, reason = self._source_row(path, SOURCE.fullmatch(path.name))
                if is_reparse(path) or not stat.S_ISREG(info.st_mode):
                    self._unknown(summary, 'linked-or-unknown')
                    continue
                eligible = not reason and self.now - stamp >= TTL
                if eligible and not exclusively_available(path):
                    eligible, reason = False, 'locked'
                self._count(summary, info, eligible, reason or (None if eligible else 'recent'))
                if not reason and not eligible:
                    rows.append((stamp, path, info))
            except OSError:
                self._unknown(summary, 'unreadable')
        total = sum(info.st_size for _, _, info in rows)
        newest = max(rows, key=lambda row: (row[0], row[1].name))[1] if rows else None
        for stamp, path, info in rows:
            self.check()
            if total <= CACHE_LIMIT:
                break
            if path == newest or self.now - stamp < 300:
                continue
            if exclusively_available(path):
                summary['retained_files'] -= 1
                summary['retained_bytes'] -= info.st_size
                summary['cleanable_files'] += 1
                summary['cleanable_bytes'] += info.st_size
                summary['reasons']['recent'] -= 1
                total -= info.st_size
            else:
                summary['reasons']['recent'] -= 1
                summary['reasons']['locked'] = summary['reasons'].get('locked', 0) + 1

    def _scan_temp(self, temp_root, summary):
        root = safe_root(Path(temp_root or tempfile.gettempdir()))
        if root is None:
            self._unknown(summary, 'unavailable-root')
            return
        for path in self._entries(root, TEMP_FILE):
            self.check(True)
            try:
                info = path.lstat()
                if is_reparse(path) or not stat.S_ISREG(info.st_mode):
                    self._unknown(summary, 'linked-or-unknown')
                    continue
                match = TEMP_FILE.fullmatch(path.name)
                pid = int(next(value for value in match.groups() if value))
                reason = ('recent' if self.now - info.st_mtime < TTL else
                    'active-or-unknown-process' if self.probe(pid).get('state') != 'dead' else
                    'locked' if not exclusively_available(path) else None)
                self._count(summary, info, reason is None, reason)
            except OSError:
                self._unknown(summary, 'unreadable')

    def _scan_profiles(self, temp_root, summary, include_legacy):
        root = safe_root(Path(temp_root or tempfile.gettempdir()))
        if root is None:
            self._unknown(summary, 'unavailable-root')
            return
        for profile in self._entries(root, PROFILE):
            self.check(True)
            try:
                if is_reparse(profile) or not profile.is_dir():
                    self._unknown(summary, 'linked-or-unknown')
                    continue
                marker = profile / MARKER
                legacy = not os.path.lexists(marker)
                policy = None
                if legacy:
                    # No marker proves this directory belongs to this helper.
                    # It remains outside default statistics and deletion alike.
                    if (not include_legacy or not (profile / 'Local State').is_file()
                        or not (profile / 'Default').is_dir()):
                        self._unknown(summary, 'unverified-profile')
                        continue
                    commands = self.browser_lines()
                    if commands is None or any(str(profile).casefold() in line.casefold() for line in commands):
                        policy = 'active-or-unknown-process'
                    elif self.now - profile.stat().st_mtime < TTL:
                        policy = 'recent'
                else:
                    if is_reparse(marker) or not marker.is_file() or marker.stat().st_size > 4096:
                        self._unknown(summary, 'unknown-marker')
                        continue
                    try:
                        value = json.loads(marker.read_text(encoding='utf-8'))
                    except (ValueError, UnicodeError, RecursionError):
                        self._unknown(summary, 'unknown-marker')
                        continue
                    stamp = value.get('created_at') if isinstance(value, dict) else None
                    if (not isinstance(value, dict) or not numeric_is(value.get('version'), 1)
                        or value.get('kind') != 'douyin-browser' or not finite_number(stamp)
                        or not isinstance(value.get('owner'), dict)):
                        self._unknown(summary, 'unknown-marker')
                        continue
                    if self.now - stamp < TTL:
                        policy = 'recent'
                    elif (not _record_inactive(value['owner'], self.probe)
                        or not _record_inactive(value.get('browser'), self.probe)):
                        policy = 'active-or-unknown-process'
                legacy_rows = []
                profile_complete = False
                unknown_before = summary['unknown_items']
                def visit(directory):
                    self.check(True)
                    if is_reparse(directory):
                        self._unknown(summary, 'linked-or-unknown')
                        return
                    for path in directory.iterdir():
                        self.check(True)
                        if path == marker:
                            continue  # Ownership metadata is excluded from payload occupancy.
                        info = path.lstat()
                        if is_reparse(path):
                            self._unknown(summary, 'linked-or-unknown')
                        elif stat.S_ISDIR(info.st_mode):
                            visit(path)
                        elif stat.S_ISREG(info.st_mode):
                            reason = policy or ('recent' if self.now - info.st_mtime < TTL else
                                'locked' if not exclusively_available(path) else None)
                            if legacy:
                                legacy_rows.append((info, reason))
                            else:
                                self._count(summary, info, reason is None, reason)
                        else:
                            self._unknown(summary, 'linked-or-unknown')
                try:
                    visit(profile)
                    profile_complete = True
                finally:
                    # Legacy deletion has an all-file preflight. If any file is
                    # protected, none of that unmarked profile is cleanable.
                    if legacy_rows:
                        reason = ('incomplete-profile' if not profile_complete else
                            'linked-or-unknown' if summary['unknown_items'] != unknown_before else
                            next((reason for _, reason in legacy_rows if reason), None))
                        for info, _ in legacy_rows:
                            self._count(summary, info, reason is None, reason)
            except OSError:
                self._unknown(summary, 'unreadable')

    def snapshot(self, config_dir=None, temp_root=None, include_legacy=False):
        started = time.monotonic()
        categories = {key: self._empty_summary() for key in ('source-json', 'owned-temp', 'douyin-profile')}
        tasks = [('source-json', lambda row: self._scan_source(config_dir, row)),
            ('owned-temp', lambda row: self._scan_temp(temp_root, row)),
            ('douyin-profile', lambda row: self._scan_profiles(temp_root, row, include_legacy))]
        for key, task in tasks:
            row = categories[key]
            try:
                self.check()
                task(row)
                row['complete'] = row['unknown_items'] == 0
            except BudgetExceeded:
                self.result['budget_exhausted'] = True
                break
            except OSError:
                self._unknown(row, 'unreadable')
        summary = self._empty_summary()
        for field in ('total_files', 'total_bytes', 'cleanable_files', 'cleanable_bytes',
                      'retained_files', 'retained_bytes', 'unknown_items'):
            summary[field] = sum(row[field] for row in categories.values())
        summary['complete'] = all(row['complete'] for row in categories.values())
        self.result.update(summary=summary, categories=categories, complete=summary['complete'],
            partial=not summary['complete'], status='complete' if summary['complete'] else 'incomplete',
            visited=self.visited, elapsed_ms=round((time.monotonic() - started) * 1000))
        return self.result

    def run(self, config_dir=None, temp_root=None, include_legacy=False):
        started = time.monotonic()
        if self.scan:
            return self.snapshot(config_dir, temp_root, include_legacy)
        categories = ['source-json', 'owned-temp', 'douyin-profile']
        start = categories.index(self.resume.get('category', 'source-json'))
        ordered = categories[start:] + categories[:start]
        try:
            for category in ordered:
                if category in self.resume['completed']:
                    continue
                self.current_category = category
                self.check()
                failures_before = len(self.result['failures'])
                if category == 'source-json':
                    self.source_cache(config_dir)
                else:
                    self.temporary(temp_root, include_legacy, category)
                if len(self.result['failures']) == failures_before:
                    self.resume['completed'].append(category)
                self.advanced += 1
        except BudgetExceeded:
            self.result['budget_exhausted'] = True
        except OSError:
            self.result['status'] = 'io-error'
            self.failure(self.current_category or 'cache')
        complete = len(self.resume['completed']) == len(categories) and not self.result['failures']
        self.result.update(complete=complete, partial=not complete,
            resume_required=not complete and not self.result['failures'],
            status='complete' if complete else self.result.get('status', 'incomplete'),
            visited=self.visited, did_advance=self.advanced > 0)
        if self.current_category:
            index = categories.index(self.current_category)
            self.resume['category'] = categories[(index + 1) % len(categories)]
        self.result['next_category'] = self.resume['category']
        progress = {key: self.resume.get(key) for key in ('cursors', 'completed', 'profiles', 'source_capacity')}
        self.result['progress_token'] = hashlib.sha256(json.dumps(progress, sort_keys=True).encode()).hexdigest()[:20]
        self.result['elapsed_ms'] = round((time.monotonic() - started) * 1000)
        return self.result


def cleanup_fresh_profile(profile: Path, seconds=0.9) -> bool:
    """Retry own just-created profile only, after its browser job was closed."""
    root = safe_root(Path(tempfile.gettempdir()))
    if root is None or not direct_child(root, profile) or not PROFILE.fullmatch(profile.name):
        return False
    deadline = time.monotonic() + min(1.0, max(0, seconds))
    while True:
        worker = Maintenance(apply=True, seconds=max(.001, deadline-time.monotonic()), max_files=10000)
        try:
            if not profile.exists():
                return True
            files, directories = worker._profile_files(profile)
            for path, info in files:
                if not worker.remove_file(path, info):
                    break
            else:
                for directory in directories:
                    worker.check()
                    if safe_root(directory) is None:
                        raise ValueError('reparse_profile')
                    directory.rmdir()
                worker.check(); (profile / MARKER).unlink(missing_ok=True); profile.rmdir()
                return True
        except (OSError, ValueError, BudgetExceeded, RecursionError):
            pass
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return False
        time.sleep(min(.1, remaining))


class MaintenanceLock:
    def __init__(self, path):
        self.path, self.handle, self.stream = path, None, None

    def __enter__(self):
        try:
            if os.path.lexists(self.path) and is_reparse(self.path):
                return False
            if os.name == 'nt':
                kernel = _kernel()
                kernel.CreateFileW.argtypes = [wintypes.LPCWSTR, wintypes.DWORD, wintypes.DWORD,
                    ctypes.c_void_p, wintypes.DWORD, wintypes.DWORD, wintypes.HANDLE]
                kernel.CreateFileW.restype = wintypes.HANDLE
                handle = kernel.CreateFileW(str(self.path), 0x80000000 | 0x40000000, 0, None, 4, 0x80, None)
                if handle == ctypes.c_void_p(-1).value:
                    return False
                self.handle = handle
            else:
                import fcntl
                self.stream = self.path.open('a+b')
                fcntl.flock(self.stream.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            return True
        except OSError:
            return False

    def __exit__(self, *unused):
        if self.handle:
            _kernel().CloseHandle(self.handle)
        if self.stream:
            self.stream.close()


def _maintenance_state(path):
    if not os.path.lexists(path):
        return {}
    if is_reparse(path) or not path.is_file() or path.stat().st_size > 16384:
        raise ValueError('unknown-state')
    value = json.loads(path.read_text(encoding='utf-8'))
    if not isinstance(value, dict) or not numeric_is(value.get('version'), 1, 2):
        raise ValueError('unknown-state')
    cleanup = value.get('last_cleanup')
    if 'last_cleanup' in value:
        valid = (isinstance(cleanup, dict) and cleanup.get('scope') == 'batch'
            and cleanup.get('status') in ('complete', 'incomplete', 'io-error', 'state-write-failed')
            and type(cleanup.get('complete')) is bool
            and cleanup['complete'] == (cleanup['status'] == 'complete')
            and finite_number(cleanup.get('time')) and 0 <= cleanup['time'] < 4102444800
            and all(type(cleanup.get(key)) is int and 0 <= cleanup[key] <= 2 ** 53 - 1
                    for key in ('deleted_files', 'deleted_bytes')))
        if not valid:
            # Invalid display history is unknown, not a successful zero-byte
            # run. It does not change the ownership or deletion policy.
            value.pop('last_cleanup')
            value['_history_invalid'] = True
    resume = value.get('resume')
    if resume is not None:
        allowed = {'source-json', 'owned-temp', 'douyin-profile'}
        if (not isinstance(resume, dict) or resume.get('category') not in allowed
            or not isinstance(resume.get('cursors'), dict) or not isinstance(resume.get('profiles'), dict)
            or not isinstance(resume.get('completed'), list)
            or any(item not in allowed for item in resume['completed'])
            or len(set(resume['completed'])) != len(resume['completed'])
            or any(key not in allowed or not isinstance(item, str) or len(item) > 512
                   for key, item in resume['cursors'].items())
            or len(resume['profiles']) > 32
            or any(not PROFILE.fullmatch(key) or not isinstance(item, str) or len(item) > 2048
                   for key, item in resume['profiles'].items())):
            raise ValueError('unknown-state')
        capacity = resume.get('source_capacity')
        if capacity is not None and (not isinstance(capacity, dict)
            or capacity.get('phase') not in ('measure', 'prune')
            or type(capacity.get('bytes')) is not int or not 0 <= capacity['bytes'] <= 2 ** 63 - 1
            or not finite_number(capacity.get('stamp')) or capacity['stamp'] < 0
            or not isinstance(capacity.get('newest'), str)
            or (capacity['newest'] and not SOURCE.fullmatch(capacity['newest']))):
            raise ValueError('unknown-state')
    return value


def run_guarded(worker, config_dir=None, include_legacy=False, force=False):
    root = cache_root(config_dir) or safe_root(Path(tempfile.gettempdir()))
    if root is None:
        worker.result.update(skipped='unavailable-root', status='unavailable-root')
        return worker.result
    state = root / '.mpv-uperfic-maintenance.json'
    if not worker.apply:
        result = worker.run(config_dir, include_legacy=include_legacy)
        # Scan is strictly read-only, including lock and throttle bookkeeping.
        try:
            previous = _maintenance_state(state)
            cleanup = previous.get('last_cleanup')
            if isinstance(cleanup, dict):
                result['last_cleanup'] = {key: cleanup[key] for key in
                    ('time', 'deleted_files', 'deleted_bytes', 'status', 'scope', 'complete') if key in cleanup}
            elif previous.get('_history_invalid'):
                result['history_status'] = 'unavailable'
        except (OSError, ValueError, TypeError, AttributeError, UnicodeError):
            result['history_status'] = 'unavailable'
        return result
    lock_root = safe_root(Path(tempfile.gettempdir()))
    if lock_root is None:
        worker.result.update(skipped='unavailable-temp', status='unavailable-temp')
        return worker.result
    # TEMP is shared by portable and installed editions, so their profile sweep
    # must share one lock even when their source caches live in different roots.
    with MaintenanceLock(lock_root / '.mpv-uperfic-maintenance.lock') as acquired:
        if not acquired:
            worker.result.update(skipped='busy', status='busy', resume_required=True)
            return worker.result
        try:
            previous = _maintenance_state(state)
        except (OSError, ValueError, TypeError, AttributeError, UnicodeError):
            worker.result.update(skipped='unknown-state', status='unknown-state')
            return worker.result
        if previous.get('resume'):
            worker.resume = previous['resume']
        if not force:
            last = previous.get('last_run')
            if not previous.get('resume') and finite_number(last) and worker.now - last < 6 * 3600:
                worker.result.update(skipped='throttled', status='throttled')
                return worker.result
        result = worker.run(config_dir, include_legacy=include_legacy)
        cleanup = {'time': worker.now, 'deleted_files': result['deleted_files'],
            'deleted_bytes': result['deleted_bytes'], 'status': result['status'],
            'complete': result['complete'], 'scope': 'batch'}
        result['last_cleanup'] = cleanup
        value = {'version': 2, 'last_cleanup': cleanup}
        if result['complete']:
            value['last_run'] = worker.now
        else:
            value['resume'] = worker.resume
            if finite_number(previous.get('last_run')):
                value['last_run'] = previous['last_run']
        try:
            if os.path.lexists(state) and is_reparse(state):
                raise OSError('unknown-state')
            _atomic_json(state, value)
        except OSError:
            worker.failure(state)
            result.update(complete=False, partial=True, resume_required=False, status='state-write-failed')
        return result


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--config-dir', type=Path)
    parser.add_argument('--apply', action='store_true', help='delete eligible files (default previews only)')
    parser.add_argument('--scan', action='store_true', help='read-only occupancy and eligible-byte statistics')
    parser.add_argument('--include-legacy', action='store_true', help='explicitly inspect old unmarked Douyin profiles')
    parser.add_argument('--force', action='store_true', help='manual cleanup: bypass the six-hour maintenance throttle')
    parser.add_argument('--details', action='store_true', help='include only owned candidate paths, never URL/cookie content')
    parser.add_argument('--time-budget', type=float, default=1.5)
    parser.add_argument('--max-files', type=int, default=512)
    parser.add_argument('--result-file', type=Path)
    args = parser.parse_args(argv)
    if args.scan and args.apply:
        parser.error('--scan and --apply are mutually exclusive')
    worker = Maintenance(apply=args.apply, seconds=min(60, max(.05, args.time_budget)),
                         max_files=min(100000, max(1, args.max_files)), details=args.details, scan=args.scan)
    if (args.apply or args.scan) and os.name == 'nt':
        kernel = _kernel()
        kernel.GetCurrentProcess.restype = wintypes.HANDLE
        kernel.SetPriorityClass.argtypes = [wintypes.HANDLE, wintypes.DWORD]
        kernel.SetPriorityClass(kernel.GetCurrentProcess(), 0x00100000)
    result = run_guarded(worker, args.config_dir, args.include_legacy, args.force)
    if args.result_file:
        _atomic_json(args.result_file, result)
    print(json.dumps(result, ensure_ascii=False, separators=(',', ':')))
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
