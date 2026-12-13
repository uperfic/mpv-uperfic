"""Resolve an IPTV Extended M3U URL into a channel list for YaoPlayer.

One request per import; the player never downloads the list again when the
user switches channels. HLS playlists are classified and left to mpv native
playback. HTTP/HTTPS and SRT channel URLs are supported;
rtmp/rtsp/udp are kept with supported=false, other schemes are skipped.
"""
from __future__ import annotations

import argparse
import json
import math
import re
import sys
from typing import Any
from pathlib import Path
from urllib.parse import urljoin, urlsplit

# Bundled isolated Python does not add the script directory to sys.path.
sys.path.insert(0,str(Path(__file__).resolve().parent))

import requests
from requests.exceptions import RequestException, Timeout

import certifi

MAX_BYTES = 4 * 1024 * 1024
MAX_CHANNELS = 10000
HLS_PREFIXES = (
    "#EXT-X-STREAM-INF", "#EXT-X-TARGETDURATION", "#EXT-X-MEDIA-SEQUENCE",
    "#EXT-X-ENDLIST", "#EXT-X-KEY", "#EXT-X-MAP", "#EXT-X-DISCONTINUITY",
)
SUPPORTED_SCHEMES = {"http", "https", "srt"}
UNSUPPORTED_SCHEMES = {"rtmp", "rtsp", "udp"}
IPTV_META_KEYS = {"tvg-id", "tvg-name", "tvg-logo", "group-title", "catchup", "catchup-type", "catchup-source", "catchup-days", "catchup-time", "catchup-enable", "timeshift", "tvg-rec"}
AUDIO_EXTENSIONS = {"mp3", "flac", "wav", "aac", "ogg", "opus", "m4a", "ape", "wma"}
MEDIA_EXTENSIONS = AUDIO_EXTENSIONS | {"mp4", "mkv", "webm", "avi", "mov", "m4v", "ts"}


def srt_host(url: str) -> str | None:
    if len(url) > 16384 or re.search(r"[\x00-\x20\x7f]", url):
        return None
    match = re.fullmatch(r"srt://(\[[0-9a-fA-F:.]+\]|[\w.\-]+):(\d+)(.*)", url, re.I | re.ASCII)
    if not match or not 1 <= int(match[2]) <= 65535:
        return None
    tail = match[3]
    if tail and not (tail.startswith("?") or tail.startswith("/?") or tail == "/"):
        return None
    return match[1]


def direct_srt(url: str) -> dict[str, Any]:
    host = srt_host(url)
    if not host:
        return {"ok": False, "code": "invalid_srt", "user_message": "SRT 地址无效，请检查主机和端口"}
    return {"ok": True, "kind": "iptv", "base_url": url, "title": host,
            "groups": ["SRT"], "channels": [{"name": host, "group": "SRT", "url": url,
            "protocol": "srt", "supported": True, "tvg_id": "", "tvg_name": "", "tvg_logo": ""}],
            "stats": {"total": 1, "supported": 1, "unsupported": 0, "invalid": 0, "duplicates": 0}}


def emit(payload: dict[str, Any]) -> int:
    data = json.dumps(payload, ensure_ascii=False, separators=(",", ":")) + "\n"
    sys.stdout.buffer.write(data.encode("utf-8"))
    sys.stdout.buffer.flush()
    return 0 if payload.get("ok") else 2


def clean_text(value: Any, limit: int = 200) -> str:
    if value is None:
        return ""
    return " ".join(str(value).replace("\x00", "").split())[:limit]


def decode_m3u(data: bytes) -> str:
    if data.startswith(b"\xef\xbb\xbf"):
        return data.decode("utf-8-sig")
    if data.startswith(b"\xff\xfe") or data.startswith(b"\xfe\xff"):
        return data.decode("utf-16")
    for encoding in ("utf-8", "gb18030"):
        try:
            return data.decode(encoding)
        except UnicodeDecodeError:
            continue
    raise ValueError("unsupported_encoding")


def parse_attrs(line: str) -> dict[str, str]:
    attrs = {}
    for match in re.finditer(r'([A-Za-z0-9_-]+)="([^"]*)"', line):
        attrs[match.group(1).lower()] = match.group(2)
    return attrs


def split_extinf(line: str) -> tuple[dict[str, str], str, float | None]:
    attrs = parse_attrs(line)
    quoted = False
    comma = -1
    for index, char in enumerate(line):
        if char == '"':
            quoted = not quoted
        elif char == "," and not quoted:
            comma = index
            break
    name = line[comma + 1:].strip() if comma >= 0 else ""
    duration = None
    if line.upper().startswith("#EXTINF:"):
        head = line[8:comma if comma >= 0 else len(line)].strip()
        try:
            duration = float(head.split()[0]) if head else None
        except (ValueError, IndexError):
            duration = None
    return attrs, name, duration


def catchup_metadata(header, channel, base_url):
    # Playlist defaults, with explicit per-channel disable/overrides. Invalid
    # archive metadata must never reject an otherwise playable live channel.
    values = {**header, **channel}
    if not any(k in values for k in ("catchup", "catchup-type", "catchup-source", "catchup-days", "catchup-time", "catchup-enable", "timeshift", "tvg-rec")):
        return None
    def number(key, default):
        try:
            value = float(values.get(key, default))
            return value if math.isfinite(value) else default
        except (ValueError, TypeError):
            return default
    if any(str(channel.get(k, "")).lower() in ("0", "false", "off", "none") for k in ("catchup", "catchup-type", "catchup-enable", "catchup-days", "timeshift", "tvg-rec")):
        return None
    if str(values.get("catchup-enable", "1")).lower() in ("0", "false", "off"):
        return None
    mode = str(channel.get("catchup-type", channel.get("catchup", values.get("catchup-type", values.get("catchup", ""))))).lower().strip()
    source = str(values.get("catchup-source", "")).strip()
    if any(ord(c) < 32 or ord(c) == 127 for c in source) or len(source) > 16384:
        return None
    if not mode:
        mode = "default" if source else "shift"
    if mode in ("none", "off", "false", "0"):
        return None
    mode = {"fs": "flussonic", "xtream-codes": "xc"}.get(mode, mode)
    if "timeshift" in channel and "catchup-days" not in channel:
        values["catchup-days"] = channel["timeshift"]
    if "tvg-rec" in channel and "catchup-days" not in channel and "timeshift" not in channel and number("tvg-rec", 0) > 1:
        values["catchup-days"] = channel["tvg-rec"]
    days = number("catchup-days", number("timeshift", 7))
    seconds = number("catchup-time", 0)
    days = max(days, seconds / 86400)
    if days <= 0 or days > 365 or len(mode) > 32:
        return None
    if source and mode != "append" and not source.startswith(("http://", "https://", "{catchup-id}")):
        source = urljoin(base_url, source)
    return {"mode": mode, "source": source, "days": days,
            "correction": max(-24, min(24, number("catchup-correction", 0)))}


def parse_m3u(data: bytes, base_url: str) -> dict[str, Any]:
    try:
        text = decode_m3u(data).lstrip("﻿")
    except ValueError:
        return {"ok": False, "code": "unsupported_encoding",
                "user_message": "播放列表编码无法识别，仅支持 UTF-8/UTF-16/GB18030"}
    lines = [line.strip() for line in text.splitlines()]
    first = next((line for line in lines if line), "")
    if not first.upper().startswith("#EXTM3U"):
        return {"ok": False, "code": "not_m3u",
                "user_message": "服务器返回的内容不是 M3U 播放列表（可能是 403/网页）"}
    if any(line.upper().startswith(HLS_PREFIXES) for line in lines if line.startswith("#")):
        return {"ok": True, "kind": "hls"}

    # Metadata candidates only. Importing M3U never fetches these addresses.
    header = parse_attrs(first)
    epg_candidates = []
    for attribute in ("x-tvg-url", "url-tvg"):
        for candidate in re.split(r"[,;]", header.get(attribute, "")):
            candidate = candidate.strip()
            if candidate and len(candidate) <= 16384 and len(epg_candidates) < 8:
                try:
                    resolved = urljoin(base_url, candidate)
                    scheme = urlsplit(resolved).scheme.lower()
                except ValueError:
                    continue  # Broken optional metadata must not break IPTV import.
                if scheme in ("http", "https", "file") \
                        and not any(item["location"] == resolved for item in epg_candidates):
                    epg_candidates.append({"location": resolved, "attribute": attribute})

    channels: list[dict[str, Any]] = []
    seen: set[str] = set()
    groups: list[str] = []
    stats = {"total": 0, "supported": 0, "unsupported": 0,
             "duplicates": 0, "invalid": 0}
    info: dict[str, str] | None = None
    display_name = ""
    duration = None
    has_iptv_metadata = any(key in header for key in IPTV_META_KEYS)
    durations: list[float | None] = []
    playlist_title = ""
    for line in lines:
        if not line:
            continue
        upper = line.upper()
        if upper.startswith("#PLAYLIST:"):
            playlist_title = clean_text(line[10:])
            continue
        if upper.startswith("#EXTINF"):
            info, display_name, duration = split_extinf(line)
            if any(key in info for key in IPTV_META_KEYS):
                has_iptv_metadata = True
            continue
        if line.startswith("#"):
            continue
        if info is None:
            continue
        stats["total"] += 1
        resolved = urljoin(base_url, line)
        try:
            scheme = urlsplit(resolved).scheme.lower()
        except ValueError:
            scheme = ""
        if scheme in UNSUPPORTED_SCHEMES:
            supported = False
            stats["unsupported"] += 1
        elif scheme in SUPPORTED_SCHEMES:
            if scheme == "srt" and not srt_host(resolved):
                stats["invalid"] += 1
                info = None
                continue
            supported = True
            stats["supported"] += 1
        else:
            stats["invalid"] += 1
            info = None
            continue
        if resolved in seen:
            stats["duplicates"] += 1
            info = None
            continue
        seen.add(resolved)
        name = clean_text(info.get("tvg-name")) or clean_text(display_name) \
            or clean_text(info.get("tvg-id")) or (srt_host(resolved) if scheme == "srt" else resolved)
        group = clean_text(info.get("group-title")) or "未分组"
        if group not in groups:
            groups.append(group)
        durations.append(duration)
        catchup = catchup_metadata(header, info, base_url)
        channels.append({**({"catchup": catchup} if catchup is not None else {}),
            "name": name,
            "tvg_id": clean_text(info.get("tvg-id")),
            "tvg_name": clean_text(info.get("tvg-name")),
            "tvg_logo": clean_text(info.get("tvg-logo"), 500),
            "group": group,
            "url": resolved,
            "protocol": scheme,
            "supported": supported,
        })
        if len(channels) > MAX_CHANNELS:
            return {"ok": False, "code": "too_many_channels",
                    "user_message": "频道数量过多，已超过 10000 条限制"}
        info = None

    if not channels:
        return {"ok": False, "code": "empty_list",
                "user_message": "播放列表中没有可用频道"}

    def url_extension(url: str) -> str:
        return urlsplit(url).path.lower().rsplit(".", 1)[-1] \
            if "." in urlsplit(url).path.rsplit("/", 1)[-1] else ""

    if not has_iptv_metadata:
        extensions = [url_extension(channel["url"]) for channel in channels]
        audio_only = all(ext in AUDIO_EXTENSIONS for ext in extensions)
        media_like = all(ext in MEDIA_EXTENSIONS for ext in extensions)
        positive_durations = durations and all(
            item is not None and item > 0 for item in durations)
        if audio_only:
            return {"ok": True, "kind": "audio", "base_url": base_url,
                    "title": playlist_title, "channels": channels, "stats": stats}
        if media_like and positive_durations:
            return {"ok": True, "kind": "media_playlist", "base_url": base_url,
                    "title": playlist_title, "channels": channels, "stats": stats}
    from iptv_aliases import enrich
    enrich(channels)
    return {"ok": True, "kind": "iptv", "base_url": base_url,
            "title": playlist_title, "groups": groups,
            "channels": channels, "stats": stats, "epg_candidates": epg_candidates}


def resolve(url: str, timeout: float, max_bytes: int, user_agent: str) -> dict[str, Any]:
    if url.lower().startswith("srt://"):
        return direct_srt(url)
    if not url.lower().startswith(("http://", "https://")):
        return {"ok": False, "code": "unsupported_url",
                "user_message": "仅支持 HTTP/HTTPS 播放列表地址"}
    headers = {
        "User-Agent": user_agent or "libmpv",
        "Accept": "application/vnd.apple.mpegurl, application/x-mpegURL, audio/mpegurl, */*",
    }
    try:
        response = requests.get(url, headers=headers, timeout=timeout,
                                allow_redirects=True, stream=True,
                                verify=certifi.where())
    except Timeout:
        return {"ok": False, "code": "timeout", "user_message": "播放列表请求超时"}
    except RequestException as exc:
        return {"ok": False, "code": "http_error",
                "user_message": "播放列表请求失败", "detail": clean_text(exc, 160)}
    try:
        if response.status_code >= 400:
            return {"ok": False, "code": "http_error",
                    "user_message": f"播放列表服务器返回 HTTP {response.status_code}",
                    "http_status": response.status_code}
        declared = response.headers.get("Content-Length")
        if declared and declared.isdigit() and int(declared) > max_bytes:
            return {"ok": False, "code": "too_large",
                    "user_message": "播放列表超过大小限制"}
        content = bytearray()
        for chunk in response.iter_content(65536):
            if not chunk:
                continue
            content.extend(chunk)
            if len(content) > max_bytes:
                return {"ok": False, "code": "too_large",
                        "user_message": "播放列表超过大小限制"}
        final_url = response.url or url
        return parse_m3u(bytes(content), final_url)
    finally:
        response.close()


def resolve_file(path: str, max_bytes: int) -> dict[str, Any]:
    """Explicit local import. Parsing a file never downloads its channel URLs."""
    try:
        source = Path(path)
        if not source.is_absolute():
            return {"ok": False, "code": "invalid_file", "user_message": "请输入完整的本地 M3U 文件路径"}
        with source.open("rb") as stream:
            content = stream.read(max_bytes + 1)
        if len(content) > max_bytes:
            return {"ok": False, "code": "too_large", "user_message": "播放列表超过大小限制"}
        return parse_m3u(content, source.resolve().as_uri())
    except FileNotFoundError:
        return {"ok": False, "code": "file_missing", "user_message": "本地 M3U 文件不存在，原缓存已保留"}
    except (OSError, ValueError):
        return {"ok": False, "code": "file_read", "user_message": "无法读取本地 M3U 文件，原缓存已保留"}


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(add_help=False)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--url")
    source.add_argument("--file")
    parser.add_argument("--timeout", type=float, default=15.0)
    parser.add_argument("--max-bytes", type=int, default=MAX_BYTES)
    parser.add_argument("--user-agent", default="libmpv")
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    try:
        maximum = min(max(args.max_bytes, 16384), MAX_BYTES)
        result = resolve_file(args.file, maximum) if args.file else resolve(
            args.url, min(max(args.timeout, 3.0), 40.0), maximum, args.user_agent)
    except Exception as exc:  # noqa: BLE001
        result = {"ok": False, "code": "unexpected_error",
                  "user_message": "IPTV 列表解析遇到异常",
                  "detail": clean_text(exc, 160)}
    return emit(result)


if __name__ == "__main__":
    raise SystemExit(main())
