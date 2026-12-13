"""Optional Bilibili subtitles; bounded, nonfatal and kept inline until accepted."""
from __future__ import annotations

import json
import math
import re
import time
from urllib.parse import urlsplit

import requests

MAX_TRACKS = 6
MAX_TRACK_BYTES = 512 * 1024
MAX_TOTAL_BYTES = 2 * 1024 * 1024
LANG = re.compile(r'(?:ai-)?[A-Za-z]{2,3}(?:-[A-Za-z0-9]{2,8})*\Z', re.I)


def _json(session, url, deadline, *, params=None, limit=MAX_TOTAL_BYTES):
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        raise TimeoutError('subtitle budget exhausted')
    with session.get(url, params=params, timeout=min(3.0, remaining),
                     stream=True, allow_redirects=False) as response:
        response.raise_for_status()
        if response.status_code != 200:
            raise ValueError('unexpected subtitle response')
        data = bytearray()
        for chunk in response.iter_content(65536):
            data.extend(chunk)
            if len(data) > limit or time.monotonic() > deadline:
                raise ValueError('subtitle response exceeds budget')
        value = json.loads(data.decode('utf-8-sig'))
    if not isinstance(value, dict):
        raise ValueError('invalid subtitle response')
    return value


def subtitle_url(value):
    if not isinstance(value, str) or any(ord(c) <= 32 for c in value):
        return None
    if value.startswith('//'):
        value = 'https:' + value
    try:
        p = urlsplit(value)
        host = (p.hostname or '').lower().rstrip('.')
        if (p.scheme == 'https' and p.port in (None, 443) and not p.username and not p.password
                and any(host == d or host.endswith('.' + d) for d in ('hdslb.com', 'bilibili.com'))):
            return value
    except ValueError:
        pass
    return None


def json2srt(value):
    """Skip malformed cues without discarding the other valid platform cues."""
    lines = []
    total = 0
    body = value.get('body')
    if not isinstance(body, list) or len(body) > 20000:
        return ''
    def stamp(seconds):
        ms = round(seconds * 1000)
        return f'{ms//3600000:02d}:{ms//60000%60:02d}:{ms//1000%60:02d},{ms%1000:03d}'
    for cue in body:
        if not isinstance(cue, dict):
            continue
        start, end, text = cue.get('from'), cue.get('to'), cue.get('content')
        if (type(start) not in (int, float) or type(end) not in (int, float)
                or not math.isfinite(start) or not math.isfinite(end) or not 0 <= start < end < 86400
                or not isinstance(text, str) or not text.strip() or '\0' in text or len(text) > 8000):
            continue
        text = '\n'.join(line.strip() for line in text.replace('\r', '').split('\n') if line.strip())
        block = f'{len(lines)+1}\n{stamp(start)} --> {stamp(end)}\n{text}\n\n'
        total += len(block.encode('utf-8'))
        if total > MAX_TRACK_BYTES:
            return ''
        lines.append(block)
    return ''.join(lines)


def subtitle_source(video_id, cid, aid=None):
    def positive(value):
        return str(value or '').isdigit() and 0 < int(value) < 10**18
    if not positive(cid):
        return None
    if positive(aid):
        return {'aid': str(aid), 'cid': str(cid)}
    if isinstance(video_id, str) and re.fullmatch(r'BV[A-Za-z0-9]{10}', video_id):
        return {'bvid': video_id, 'cid': str(cid)}
    return None


def _failure(exc):
    code = getattr(getattr(exc, 'response', None), 'status_code', None)
    return 'login_required' if code == 401 else 'restricted' if code in (403, 412, 429) else 'network_error'


def fetch_subtitles(video_id, cid, aid=None, *, cookiejar=None, timeout=6.0, session_factory=requests.Session, report=None):
    """Use the extractor's exact CID, never guess another part from a page URL."""
    result = {}
    report = report if report is not None else {}
    report.update(status='unavailable', source=subtitle_source(video_id, cid, aid))
    try:
        if not str(cid or '').isdigit() or int(cid) <= 0:
            return result
        deadline = time.monotonic() + min(6.0, max(0.1, timeout))
        with session_factory() as session:
            session.headers.update({'User-Agent': 'Mozilla/5.0', 'Referer': 'https://www.bilibili.com/'})
            if cookiejar is not None:
                session.cookies.update(cookiejar)
            params = {'aid': aid, 'cid': cid} if aid else {'bvid': video_id, 'cid': cid}
            meta = _json(session, 'https://api.bilibili.com/x/player/wbi/v2', deadline, params=params, limit=512*1024)
            data = meta.get('data')
            if meta.get('code') != 0 or not isinstance(data, dict):
                report['status'] = 'login_required' if meta.get('code') == -101 else 'restricted' if meta.get('code') in (-352, -412, -403) else 'unavailable'
                return result
            subtitle = data.get('subtitle')
            if not isinstance(subtitle, dict):
                return result
            tracks = subtitle.get('subtitles')
            if not isinstance(tracks, list):
                return result
            report['status'] = 'login_required' if subtitle.get('need_login_subtitle') in (True, 1) else 'none'
            used = 0
            failed = None
            for track in tracks[:32]:
                if len(result) >= MAX_TRACKS:
                    break
                if time.monotonic() >= deadline:
                    failed = 'network_error'; break
                if not isinstance(track, dict):
                    failed = 'unavailable'
                    continue
                lang = track.get('lan')
                url = subtitle_url(track.get('subtitle_url'))
                if not isinstance(lang, str) or len(lang) > 32 or not LANG.fullmatch(lang) or not url or lang in result:
                    if not isinstance(lang, str) or lang not in result: failed = 'unavailable'
                    continue
                try:
                    content = json2srt(_json(session, url, deadline))
                except Exception as exc:
                    failed = _failure(exc)
                    continue  # A broken language must not hide the other tracks.
                size = len(content.encode('utf-8'))
                if not content or used + size > MAX_TOTAL_BYTES:
                    failed = 'unavailable'
                    continue
                used += size
                label = track.get('lan_doc')
                label = label[:80] if isinstance(label, str) and '\0' not in label else lang
                result[lang] = [{'ext': 'srt', 'data': content, 'name': label,
                                 'ai': lang.lower().startswith('ai-') or track.get('ai_type') in (1, 2)}]
            if result:
                report['status'] = 'partial' if failed else 'ready'
            elif failed:
                report['status'] = failed
    except Exception as exc:
        # Optional metadata cannot turn a playable video into extract_failed.
        report['status'] = _failure(exc)
        return result
    return result


def configure_subtitles(ydl, timeout):
    """Patch only extractors belonging to this resolver, never vendor/global code."""
    reports = []
    for key in ('BiliBili', 'BiliBiliBangumi', 'BilibiliCheese', 'BilibiliCheeseSeason'):
        extractor = ydl.get_info_extractor(key)
        def optional(video_id, cid, aid=None):
            report = {}
            tracks = fetch_subtitles(video_id, cid, aid, cookiejar=ydl.cookiejar, timeout=timeout, report=report)
            reports.append(report)
            return tracks
        extractor._get_subtitles = optional
    return reports


def descriptor_status(reports, tracks):
    # noplaylist normally extracts one CID. Ambiguous extractor results may not
    # offer retry: never guess a part from a webpage URL or reuse another CID.
    sources = {json.dumps(r['source'], sort_keys=True) for r in reports if r.get('source')}
    if len(sources) == 1 and all(r.get('source') for r in reports):
        return dict(reports[-1])
    return {'status': 'ready' if tracks else 'unavailable'}


def descriptor_subtitles(info, raw_info):
    exported, seen, used = [], set(), 0
    for source in (info, raw_info):
        subtitles = source.get('subtitles') if isinstance(source, dict) else None
        if not isinstance(subtitles, dict):
            continue
        for lang, tracks in subtitles.items():
            if (not isinstance(lang, str) or not LANG.fullmatch(lang) or len(lang) > 32
                    or lang.lower() in seen or not isinstance(tracks, list)):
                continue
            for item in tracks[:8]:
                if not isinstance(item, dict) or item.get('ext') != 'srt':
                    continue
                content = item.get('data')
                if not isinstance(content, str) or '\0' in content or '-->' not in content:
                    continue
                size = len(content.encode('utf-8'))
                if not 0 < size <= MAX_TRACK_BYTES or used+size > MAX_TOTAL_BYTES:
                    continue
                exported.append({'lang': lang, 'data': content, 'ai': item.get('ai') is True})
                seen.add(lang.lower()); used += size
                break
            if len(exported) >= MAX_TRACKS:
                return exported
    return exported


def main():
    import argparse
    import http.cookiejar
    import sys
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument('--bvid', default='')
    parser.add_argument('--aid')
    parser.add_argument('--cid', required=True)
    parser.add_argument('--cookie-file')
    args = parser.parse_args()
    report = {}
    if not subtitle_source(args.bvid, args.cid, args.aid):
        report['status'] = 'unavailable'; tracks = {}
    else:
        jar = None
        try:
            if args.cookie_file:
                jar = http.cookiejar.MozillaCookieJar(args.cookie_file)
                jar.load(ignore_discard=True, ignore_expires=False)  # Read-only; never save or refresh credentials.
            tracks = fetch_subtitles(args.bvid, args.cid, args.aid, cookiejar=jar, report=report)
        except (OSError, http.cookiejar.LoadError):
            report['status'] = 'account_error'; tracks = {}
    payload = {'status': report.get('status', 'unavailable'),
               'subtitles': descriptor_subtitles({'subtitles': tracks}, {})}
    sys.stdout.buffer.write(json.dumps(payload, ensure_ascii=False).encode('utf-8'))
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
