"""Resolve supported live-room pages to short-lived media URLs.

The script has one machine-readable JSON object on stdout.  It never prints
cookies, authorization headers, or signed stream URLs in error details.
"""

from __future__ import annotations

import argparse
import html
import http.client
import json
import os
import re
import ssl
import struct
import sys
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor, as_completed
from html.parser import HTMLParser
from http.cookiejar import MozillaCookieJar
from pathlib import Path
from typing import Any, Iterable
from urllib.parse import parse_qsl, urlencode, urljoin, urlsplit, urlunsplit

import requests
import streamlink
from streamlink import Streamlink
from streamlink.exceptions import NoPluginError, NoStreamsError, PluginError

# 同目录的共享展示层：解析器只负责交事实，怎么写给用户看由 quality_display 统一决定。
# 脚本由播放器以绝对路径直接执行、测试用 importlib/runpy 加载，两种方式都要能找到
# 同级模块，所以显式把脚本所在目录放进 sys.path（与 douyin_live_danmaku.py 同一做法）。
sys.path.insert(0, str(Path(__file__).resolve().parent))
from quality_display import (
    BITRATE_DECLARED,
    BITRATE_MEASURED,
    BITRATE_NOMINAL,
    BITRATE_TIER,
    QualityFacts,
    bitrate_choice,
    confirmed_source,
    facts_equivalent,
    format_bitrate,
    playback_primary_key,
    playback_same_codec_key,
    protocol_of,
    render_label,
    render_summary,
    resolution_from_text,
    sort_menu_options,
)
from huya_live_info import SDR_COMPAT_ID as HUYA_SDR_COMPAT_ID, tier_id as huya_tier_id
from bilibili_live_variants import (
    eotf_label, live_room_token, match_quality_id,
    quality_choice as bilibili_variant_choice,
    quality_id as bilibili_variant_id,
)


USER_AGENT = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
    "AppleWebKit/537.36 (KHTML, like Gecko) "
    "Chrome/132.0.0.0 Safari/537.36"
)
ALLOWED_HEADERS = {"user-agent", "referer", "origin"}
KINDS = {
    "douyin-live", "douyin-share", "bilibili-live",
    "douyu-live", "huya-live",
}
DOUYIN_REDIRECT_HOSTS = {
    "v.douyin.com",
    "live.douyin.com",
    "douyin.com",
    "www.douyin.com",
    "www.iesdouyin.com",
}
# B 站直播的档位号 → 档位名。这份表必须与主路径 `resolve_bilibili.py` 的
# ``LIVE_QN_LABELS`` 一致：同一个档位号在两条路径上要写出同一个名字，少一项就会
# 让兜底路径把 15000 显示成「画质 15000」，与主路径的「2K」对不上。
BILIBILI_QN_NAMES = {
    30000: "杜比",
    20000: "4K",
    15000: "2K",
    10000: "原画",
    400: "蓝光",
    250: "超清",
    150: "高清",
    80: "流畅",
}


def emit(payload: dict[str, Any]) -> int:
    # Keep the machine-readable boundary deterministic on Windows.  The
    # embeddable runtime otherwise uses the active ANSI code page, but mpv
    # consumes captured subprocess output as UTF-8.
    output = json.dumps(payload, ensure_ascii=False, separators=(",", ":")) + "\n"
    sys.stdout.buffer.write(output.encode("utf-8"))
    sys.stdout.buffer.flush()
    return 0 if payload.get("ok") else 2


def clean_text(value: Any, limit: int = 240) -> str | None:
    if value is None:
        return None
    value = " ".join(str(value).replace("\x00", "").split())
    return value[:limit] or None


def sanitize_detail(value: Any) -> str:
    text = clean_text(value, 600) or ""
    text = re.sub(
        r"(?i)(cookie|authorization|token|sign|auth|session|sessdata)\s*[:=]\s*[^\s,;]+",
        r"\1=<redacted>",
        text,
    )
    text = re.sub(r"https?://[^\s\]\[\"']+", redact_url_match, text)
    return text[:600]


def redact_url_match(match: re.Match[str]) -> str:
    try:
        parts = urlsplit(match.group(0))
        return urlunsplit((parts.scheme, parts.netloc, parts.path, "", ""))
    except ValueError:
        return "<redacted-url>"


def load_netscape_cookies(session: Any, cookie_file: str | None) -> None:
    """Attach a user-imported Netscape cookie file, if one is present.

    Bilibili's live endpoint only returns 原画 (10000) to a caller it can
    identify; an anonymous request is clamped to 超清 (250). Douyu withholds
    原画 the same way in rooms that offer 蓝光 tiers: the same ``getH5PlayV1``
    request is served 蓝光4M (``rate=4``) anonymously and 原画 (``rate=0``)
    once the cookie identifies the account. Missing or malformed cookies must
    therefore stay silent and leave the anonymous path intact rather than
    failing the resolve — douyu treats an invalid or expired cookie as
    anonymous, so a stale file only costs the tier, never the playback.
    """
    if not cookie_file or not os.path.isfile(cookie_file):
        return
    try:
        jar = MozillaCookieJar(cookie_file)
        jar.load(ignore_discard=True, ignore_expires=True)
        session.http.cookies.update(jar)
    except (OSError, ValueError):
        return


def load_live_plugin_dirs(session: Any, plugin_dirs: str | None) -> None:
    """Sideload local Streamlink plugins so they override the built-in ones.

    ``StreamlinkPlugins.load_path`` records overrides and ``match_url`` only
    loads the built-in plugin when the name is not already loaded, so a local
    ``bilibili.py`` replaces the vendored one while the vendored wheel stays
    byte-identical.
    """
    if not plugin_dirs:
        return
    for path in plugin_dirs.split(os.pathsep):
        path = path.strip()
        if path and os.path.isdir(path):
            session.plugins.load_path(path)


def douyu_room_from_page(body: str) -> tuple[str | None, str | None]:
    """Read the actual player room, never a recommendation elsewhere in the page."""
    room_ids: set[str] = set()

    class PlayerParser(HTMLParser):
        def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
            values = dict(attrs)
            classes = (values.get("class") or "").split()
            if any(name == "playerWrap" or name.startswith("playerWrap__") for name in classes):
                room = values.get("data-room-id") or ""
                if re.fullmatch(r"[1-9][0-9]{0,11}", room):
                    room_ids.add(room)

    PlayerParser().feed(body)
    # Both are assignments to the current page's player, not generic room_id keys.
    for pattern in [r"\$ROOM\.room_id\s*=\s*['\"]?([1-9][0-9]{0,11})\b",
                    r"getLegacyFirstStream\(\s*\{\s*roomID\s*:\s*([1-9][0-9]{0,11})\b"]:
        room_ids.update(re.findall(pattern, body))
    if len(room_ids) != 1:
        return None, None
    title = re.search(r"<title>(.*?)</title>", body, re.I | re.S)
    return next(iter(room_ids)), clean_text(html.unescape(title[1]).split("_", 1)[0]) if title else None


def canonicalize(url: str, kind: str) -> tuple[str | None, str | None]:
    try:
        parts = urlsplit(url.strip())
        port = parts.port
    except ValueError:
        return None, "链接格式不正确"

    if parts.scheme.lower() not in {"http", "https"} or parts.username or parts.password:
        return None, "只支持普通 HTTPS/HTTP 网页链接"
    if port not in {None, 80, 443}:
        return None, "直播网页链接使用了不支持的端口"

    host = (parts.hostname or "").lower().rstrip(".")
    path = parts.path or "/"
    if kind == "douyin-live":
        if host not in {"live.douyin.com", "douyin.com", "www.douyin.com"}:
            return None, "当前只支持抖音直播间链接，不支持普通抖音视频"
        room = path.strip("/").split("/", 1)[0]
        followed_room = re.fullmatch(r"/follow/live/(\d{4,})/?", path)
        if host in {"douyin.com", "www.douyin.com"} and followed_room:
            room = followed_room.group(1)
        # 分类/推荐/搜索页不是房间（live.douyin.com/categorynew/4_103?live_web_rid=…），
        # 地址栏 query 里的 live_web_rid 才是真实房间号。路径本身是有效房间号时
        # 仍以路径为准——live_web_rid 只是来源推荐位，可能指向另一个房间。
        if room.lower() in {"categorynew", "category", "recommend",
                            "hot", "follow", "search"} or not room:
            query_room = dict(parse_qsl(parts.query)).get("live_web_rid", "")
            if re.fullmatch(r"\d{4,}", query_room):
                room = query_room
            else:
                return None, "这是抖音直播分类/推荐页，不是直播间；请复制直播间地址"
        # 非 live. 域名上不止直播页带 live_web_rid，普通视频页/用户页也可能挂着它。
        # 路由只放行直播页过来，这里再要求路径段本身就是房间号，避免把
        # www.douyin.com/video/… 这类链接拼成直播间地址。
        if host != "live.douyin.com" and not re.fullmatch(r"\d{4,}", room):
            return None, "当前只支持抖音直播间链接，不支持普通抖音视频"
        if not room or not re.fullmatch(r"[A-Za-z0-9_-]+", room):
            return None, "没有识别到有效的抖音直播间号"
        return f"https://live.douyin.com/{room}", None

    if kind == "douyin-share":
        if host not in {"v.douyin.com", "www.iesdouyin.com"}:
            return None, "当前链接不是受支持的抖音直播分享链接"
        if not path.strip("/"):
            return None, "抖音分享链接不完整"
        return urlunsplit(("https", host, path, parts.query, "")), None

    if kind == "bilibili-live":
        if host != "live.bilibili.com":
            return None, "当前链接不是 B 站直播间"
        room = live_room_token(url)
        if not room:
            return None, "没有识别到有效的 B 站直播间号"
        return f"https://live.bilibili.com/{room}", None

    if kind == "douyu-live":
        if host not in {"douyu.com", "www.douyu.com", "m.douyu.com"}:
            return None, "当前链接不是受支持的斗鱼直播间"
        room_match = re.fullmatch(r"/(?:topic/)?(\d+)/?", path)
        if not room_match:
            return None, "没有识别到有效的斗鱼直播间号"
        return f"https://www.douyu.com/{room_match.group(1)}", None

    if kind == "huya-live":
        if host not in {"huya.com", "www.huya.com", "m.huya.com"}:
            return None, "当前链接不是受支持的虎牙直播间"
        channel = path.strip("/").split("/", 1)[0]
        reserved = {"", "l", "live", "lives", "category", "g", "m", "search"}
        if channel.lower() in reserved or not re.fullmatch(r"[A-Za-z0-9_-]+", channel):
            return None, "没有识别到有效的虎牙直播间号"
        return f"https://www.huya.com/{channel}", None

    return None, "不支持的解析类型"


def resolve_douyin_share(url: str, timeout: float) -> tuple[str | None, str | None]:
    """Follow a bounded, Douyin-only redirect chain and accept live rooms only."""
    session = requests.Session()
    session.headers.update({"User-Agent": USER_AGENT})
    current = url

    for _ in range(6):
        try:
            response = session.get(current, allow_redirects=False, timeout=timeout)
        except requests.RequestException as exc:
            return None, sanitize_detail(exc) or "share redirect request failed"

        try:
            if 300 <= response.status_code < 400 and response.headers.get("Location"):
                target = urljoin(current, response.headers["Location"])
                parts = urlsplit(target)
                host = (parts.hostname or "").lower().rstrip(".")
                try:
                    port = parts.port
                except ValueError:
                    return None, "share redirect contained an invalid port"
                if parts.scheme.lower() not in {"http", "https"} or host not in DOUYIN_REDIRECT_HOSTS \
                        or port not in {None, 80, 443}:
                    return None, "share redirect left the Douyin allowlist"
                current = target
                continue

            parts = urlsplit(current)
            host = (parts.hostname or "").lower().rstrip(".")
            if host == "live.douyin.com":
                room = parts.path.strip("/").split("/", 1)[0]
                if re.fullmatch(r"[A-Za-z0-9_-]+", room or ""):
                    return f"https://live.douyin.com/{room}", None

            share_room = re.search(r"/share/live/([A-Za-z0-9_-]+)", parts.path)
            if share_room:
                return f"https://live.douyin.com/{share_room.group(1)}", None

            # Some share pages finish on an HTML landing page instead of a 3xx.
            # Only accept an explicit live.douyin.com room URL from that page.
            body = response.text[:1_000_000]
            live_match = re.search(r"https?://live\.douyin\.com/([A-Za-z0-9_-]+)", body)
            if live_match:
                return f"https://live.douyin.com/{live_match.group(1)}", None
            return None, "share target was not a live room"
        finally:
            response.close()

    return None, "too many Douyin share redirects"


def safe_headers(stream: Any, canonical_url: str) -> dict[str, str]:
    headers: dict[str, str] = {
        "User-Agent": USER_AGENT,
        "Referer": canonical_url,
    }
    host = (urlsplit(canonical_url).hostname or "").lower()
    if host.endswith("huya.com"):
        headers["Referer"] = "https://www.huya.com/"
        headers["Origin"] = "https://www.huya.com"
    elif host.endswith("douyu.com"):
        headers["Referer"] = "https://www.douyu.com/"
    args = getattr(stream, "args", None)
    source = args.get("headers") if isinstance(args, dict) else None
    if isinstance(source, dict):
        for key, value in source.items():
            if str(key).lower() in ALLOWED_HEADERS and value:
                headers[str(key)] = clean_text(value, 512) or ""
    return headers


def captured_quality_labels(response: Any, kind: str) -> dict[str, str]:
    """Read platform display names from responses Streamlink already requested."""
    labels: dict[str, str] = {}
    try:
        response_url = str(getattr(response, "url", ""))
        body = bytes(getattr(response, "content", b"")).decode("utf-8", "strict")
        if kind == "huya-live" and "huya.com/" in response_url:
            match = re.search(r'"vMultiStreamInfo"\s*:\s*(\[.*?\])', body, re.S)
            for item in json.loads(match.group(1)) if match else []:
                bitrate = int(item.get("iBitRate", 0))
                quality_id = "source" if bitrate == 0 else f"{bitrate}k"
                label = clean_text(item.get("sDisplayName"), 80)
                if label:
                    labels[quality_id] = label
        elif kind == "douyu-live" and "/lapi/live/getH5PlayV1/" in response_url:
            payload = json.loads(body)
            data = payload.get("data") if isinstance(payload, dict) else None
            for item in data.get("multirates", []) if isinstance(data, dict) else []:
                bitrate = int(item.get("bit", 0))
                quality_id = "source" if bitrate == 0 else f"{bitrate}k"
                label = clean_text(item.get("name"), 80)
                if label:
                    labels[quality_id] = label
    except (UnicodeDecodeError, ValueError, TypeError, AttributeError):
        pass
    return labels


def captured_huya_hevc_tiers(response: Any) -> set[str] | None:
    """读虎牙 vMultiStreamInfo，返回「支持 HEVC」的档位 id 集合。

    虎牙同一档位会同时下发 H.264 与 H.265 两条（iCodecType 0/1，iBitRate 相同），
    网页播放器把 H.265 那条显示成「2K HDR」。Streamlink 插件只读 iBitRate 且请求
    参数里写死 codec=264，所以只能由这里判断哪些档可以改要 HEVC。
    读不到或结构不符时返回 None，调用方必须保持原样，不要猜。
    """
    try:
        response_url = str(getattr(response, "url", ""))
        if "huya.com/" not in response_url:
            return None
        body = bytes(getattr(response, "content", b"")).decode("utf-8", "strict")
        match = re.search(r'"vMultiStreamInfo"\s*:\s*(\[.*?\])', body, re.S)
        if not match:
            return None
        tiers: set[str] = set()
        for item in json.loads(match.group(1)):
            if not isinstance(item, dict):
                continue
            bitrate = int(item.get("iBitRate", 0) or 0)
            quality_id = "source" if bitrate == 0 else f"{bitrate}k"
            codec_type = int(item.get("iCodecType", 0) or 0)
            hevc_bitrate = int(item.get("iHEVCBitRate", 0) or 0)
            # iCodecType==1 是 HEVC 条目本身；H.264 条目用 iHEVCBitRate 声明同档 HEVC 码率
            if codec_type == 1 or hevc_bitrate > 0:
                tiers.add(quality_id)
        return tiers
    except (UnicodeDecodeError, ValueError, TypeError, AttributeError):
        return None


def captured_huya_tier_bitrates(response: Any) -> dict[str, int]:
    """读虎牙 `vMultiStreamInfo` 里每档的稳定档位码率参考值（bps）。

    `iBitRate` 同时参与虎牙质量档位/ratio 身份，是“这一档按什么码率等级提供”的稳定
    参考，不是播放器当前实际视频码率，也不能当成 VBR 的硬上限。复杂画面或 I 帧阶段
    stats 短时高于它是允许的。它与档位名（蓝光8M / 蓝光4M）通常逐位一致；原画档
    页面给 0 时没有这个档位参考值，再退回流内 metadata。流内 `videodatarate` 也不能
    一概当实时值：部分房间所有档位会重复同一个数字，因此页面档位字段仍优先。
    """
    try:
        response_url = str(getattr(response, "url", ""))
        if "huya.com/" not in response_url:
            return {}
        body = bytes(getattr(response, "content", b"")).decode("utf-8", "strict")
        match = re.search(r'"vMultiStreamInfo"\s*:\s*(\[.*?\])', body, re.S)
        if not match:
            return {}
        rates: dict[str, int] = {}
        for item in json.loads(match.group(1)):
            if not isinstance(item, dict):
                continue
            kbps = int(item.get("iBitRate", 0) or 0)
            if 0 < kbps <= 100_000:
                rates[f"{kbps}k"] = kbps * 1000
        return rates
    except (UnicodeDecodeError, ValueError, TypeError, AttributeError):
        return {}


def captured_huya_source_bitrate(response: Any) -> int | None:
    """读当前虎牙房间 ``gameLiveInfo.bitRate``，作为 source 的房间级稳定参考码率。

    ``vMultiStreamInfo`` 用 ``iBitRate == 0`` 标识 source，所以 source 行本身拿不到码率；
    但同一份 ``hyPlayerConfig.stream`` 里的 ``gameLiveInfo.bitRate`` 会给当前房间源流的
    房间级码率等级（例如网页显示蓝光20M时这里是 20000）。这比把 source 退回某条
    FLV ``videodatarate`` 更接近平台对该房间最高源档的定义，也不会受某条转码线路
    metadata 重复/借值影响。

    只在当前房间页的 ``gameLiveInfo`` 对象里取值；读不到、结构变化或数值异常就返回
    None，调用方继续使用原有兜底，不额外发请求、不碰签名/CDN 链。
    """
    try:
        response_url = str(getattr(response, "url", ""))
        if "huya.com/" not in response_url:
            return None
        body = bytes(getattr(response, "content", b"")).decode("utf-8", "strict")
        # Streamlink 当前同样从 hyPlayerConfig.stream.data[0].gameLiveInfo 取房间信息。
        # 用后面的 gameStreamInfoList 作为边界，避免误扫页面推荐卡片里的 bitRate。
        match = re.search(
            r'"gameLiveInfo"\s*:\s*\{(?P<body>.*?)\}\s*,\s*"gameStreamInfoList"',
            body, re.S)
        if not match:
            return None
        rate = re.search(r'"bitRate"\s*:\s*"?(\d+)"?', match.group("body"))
        if not rate:
            return None
        kbps = int(rate.group(1))
        return kbps * 1000 if 0 < kbps <= 100_000 else None
    except (UnicodeDecodeError, ValueError, TypeError, AttributeError):
        return None


def captured_huya_source_tier(response: Any) -> bool | None:
    """虎牙页面是否明确给出 Streamlink 所定义的 ``source`` 档。

    虎牙官方页面的 ``vMultiStreamInfo.iBitRate`` 被项目内置的 Streamlink 插件直接
    解释为档位身份：``iBitRate == 0`` → ``source``，非 0 → ``<bitrate>k``；插件同时
    给 ``source`` 最大质量权重，并把同一个值写进 URL 的 ``ratio``。因此这里不是
    “根据码率大小猜原画”，而是在核对平台/插件已经明确给出的**源档身份**。

    返回值只用于审计/异常检测：有 source 且同时存在其它转码档时返回 True；整张表
    都是 0 时返回 False（此时页面表本身没有区分档位的能力）；页面没读到返回 None。
    真正的虎牙源流判定以 Streamlink 的规范化档位 id ``source`` 为准，见
    ``live_source_confirmed``。
    """
    try:
        response_url = str(getattr(response, "url", ""))
        if "huya.com/" not in response_url:
            return None
        body = bytes(getattr(response, "content", b"")).decode("utf-8", "strict")
        match = re.search(r'"vMultiStreamInfo"\s*:\s*(\[.*?\])', body, re.S)
        if not match:
            return None
        tiers: set[str] = set()
        for item in json.loads(match.group(1)):
            if not isinstance(item, dict):
                continue
            kbps = int(item.get("iBitRate", 0) or 0)
            tiers.add("source" if kbps == 0 else f"{kbps}k")
        return "source" in tiers and len(tiers) > 1
    except (UnicodeDecodeError, ValueError, TypeError, AttributeError):
        return None


def captured_douyu_source_tiers(response: Any) -> set[str] | None:
    """斗鱼接口表里「接口自己标成 `rate == 0`」的那一行，以及它是不是就叫「原画」。

    斗鱼把每一档的请求参数 `rate` 与标称码率 `bit` 分成两个字段：`rate == 0` 的那一
    行就是插件的 `first_data`（`streamlink/plugins/douyu.py`：`if rate == 0: data =
    first_data`，其余各档再按自己的 rate 单独要一次），也就是这一间的最高档、主播
    源流。但**档位 id 是 `bit`，而 `bit` 是这条流当时的动态码率**：同一场里连发几次
    请求，原画那一行的 `bit` 每次都不同（实测 `793400`：7764k → 7704k；`9999`：
    20173k → 20162k → 20181k），所以这里交出的是 **id 的集合**，调用方按集合成员判断，
    不能假设两次响应会给出同一个 id。

    「`rate == 0`」与「官方名去掉尾部标称值后是『原画』」来自同一次响应的同一行，只算
    **一条**证据（与虎牙 `captured_huya_source_tier` 同理）；第二条证据只能来自流本身
    （这一档流内声明的码率不低于其它档）。表里没有 `rate == 0` 的行、或那一行的档位词
    不是「原画」时返回空集合：这一行这次认不出来，既不构成证据也不构成否定。响应读不了
    返回 None。
    """
    try:
        response_url = str(getattr(response, "url", ""))
        if "/lapi/live/getH5PlayV1/" not in response_url:
            return None
        body = bytes(getattr(response, "content", b"")).decode("utf-8", "strict")
        payload = json.loads(body)
        data = payload.get("data") if isinstance(payload, dict) else None
        if not isinstance(data, dict):
            return None
        tiers: set[str] = set()
        for item in data.get("multirates") or []:
            if not isinstance(item, dict):
                continue
            try:
                # 接口的每一行都带 rate（插件按它决定要不要另发一次请求）。这一项
                # 读不出来时这一行不构成证据，跳过而不是把整张表判成读不了。
                rate = int(item.get("rate"))
            except (TypeError, ValueError):
                continue
            if rate != 0:
                continue
            if tier_word(item.get("name")) == "原画":
                bit = int(item.get("bit", 0) or 0)
                tiers.add("source" if bit == 0 else f"{bit}k")
        return tiers
    except (UnicodeDecodeError, ValueError, TypeError, AttributeError):
        return None


def captured_douyu_source_ids(response: Any) -> set[str] | None:
    """斗鱼接口 `rate == 0` 那一行的档位 id，**不看平台叫它什么名字**。

    `captured_douyu_source_tiers` 是「这一档就是原画」的证据链，要求平台名剥离尾部
    标称后仍是「原画」；登录后斗鱼会把这一档改叫实际规格（实测 `998`：匿名时
    「原画1080P60」，登录后直接叫「1080P60」），那条证据链就没有了。可 id 还需要
    它：这一行的 id 是主播推流码率、每轮解析都会变，切档时要认出本轮的它是哪一条，
    否则旧 id 一条都命不中。这里只认接口自己标的 `rate == 0`，与名字无关——同样的
    原因，一次解析会连发几次请求、这一行的 id 每次都不同，所以交出的也是集合。
    响应读不了返回 None。
    """
    try:
        response_url = str(getattr(response, "url", ""))
        if "/lapi/live/getH5PlayV1/" not in response_url:
            return None
        body = bytes(getattr(response, "content", b"")).decode("utf-8", "strict")
        payload = json.loads(body)
        data = payload.get("data") if isinstance(payload, dict) else None
        if not isinstance(data, dict):
            return None
        ids: set[str] = set()
        for item in data.get("multirates") or []:
            if not isinstance(item, dict):
                continue
            try:
                rate = int(item.get("rate"))
                bit = int(item.get("bit", 0) or 0)
            except (TypeError, ValueError):
                continue
            if rate == 0:
                ids.add("source" if bit == 0 else f"{bit}k")
        return ids
    except (UnicodeDecodeError, ValueError, TypeError, AttributeError):
        return None


def named_tier_bitrate(name: str | None) -> int | None:
    """档位名里写明的标称码率：「蓝光20M」→ 20000000（bps）、「蓝光4M」→ 4000000。

    虎牙与斗鱼都会把码率写进档位名（虎牙四个转码档、斗鱼的「蓝光4M」），这种
    名字后面不再重复一项码率；名字里没有码率的（`超清` / `高清` / `蓝光` /
    斗鱼的 `原画1080P60`）才补。只认结尾的「数字 + M」：`2K HDR`、`原画1080P60`
    这类结尾不是 M，一律返回 None——不猜。
    """
    match = re.fullmatch(r".*?(\d+(?:\.\d+)?)\s*[Mm]", (name or "").strip())
    if not match:
        return None
    megabits = float(match.group(1))
    return int(round(megabits * 1_000_000)) if 0 < megabits <= 1000 else None


# 两个平台都会把标称值写进档位名尾部：斗鱼写分辨率与帧率（`原画1080P60` /
# `原画2K60` / `原画480P30`），虎牙与斗鱼都写标称码率（`蓝光4M` / `蓝光20M`）。
TIER_NOMINAL_SUFFIX = re.compile(
    r"\s*(?:\d+(?:\.\d+)?\s*[KPkp]\d*|\d+(?:\.\d+)?\s*[Mm])\s*$")


def tier_word(name: str | None) -> str | None:
    """档位名去掉尾部的标称值，只留平台自己的档位词：`原画1080P60`→`原画`、
    `蓝光4M`→`蓝光`、`超清`→`超清`。

    菜单的第一栏是平台叫法，分辨率 / 帧率 / 码率三栏给的是流里的真实值与标称码率
    独立一项。平台名尾部那串数字是标称，和它们并排出现会让同一行自相矛盾（斗鱼
    标称 480P30 的那档实测是 854×480）、行长短不齐，也让「蓝光4M」看起来像一档
    而不是「蓝光」档加 4 Mbps。只认结尾的「数字 + K/P + 数字」（2K60、1080P60）
    与「数字 + M」（4M、20M）两种形状；名字整串都是标称数字时原样返回，不猜也
    不留空——摘空了就猜不出这一档叫什么。
    """
    text = (name or "").strip()
    stripped = TIER_NOMINAL_SUFFIX.sub("", text)
    return stripped or text or None


# 斗鱼登录后给授权用户多下发的两三档走的是营销写法：实测 998 登录后叫 `4K超高清` /
# `2K超高清`，收掉营销后缀就是档位词；而源流档在登录态下直接叫 `1080P60`，整串都是
# 标称，走的下面那条规则（见 `douyu_display_tier`）。
DOUYU_TIER_MARKETING_SUFFIX = re.compile(r"(?:超高清|高清)\s*$")

# 「分辨率 + 帧率」整串都是标称的档位名：`1080P60` / `480P30`。登录态下平台只写这一
# 串的就是主播源流档，第一栏写「原画」而不是这串标称（见 `douyu_display_tier`）。
DOUYU_TIER_RESOLUTION_FPS = re.compile(r"^(\d+)([KPkp])\d+$")


def douyu_display_tier(name: str | None) -> str | None:
    """斗鱼档位名进菜单第一栏时的写法：`4K超高清`→`4K`、`2K超高清`→`2K`、
    `1080P60`→`原画`。

    第一栏只留档位词，标称一律不留：紧随其后就是这一档的真实分辨率 / 编码 / 帧率 /
    码率（标称 1080P60 那档实测 1080p63、标称 480P30 的实测 854×480），名字里再写
    一遍标称，同一行会出现两次数字、还可能和真实值打架（`1080P60 · 1080p · 63 FPS`
    里的 60 与 63 并排）。只影响展示：`raw_label` 与切档判据读的都是平台原文，
    `facts.tier` 不参与排序。摘空了就原样返回，不猜也不留空。

    整串都是「分辨率 + 帧率」时写平台自己的「原画」，不照抄那串标称：这一档就是主播
    源流档——平台只在匿名态给它档位词（同一档实测匿名时叫「原画1080P60」、登录后直接
    叫「1080P60」，见 `remap_douyu_preferred_quality`）。照抄标称会让第一栏与紧随其后的
    分辨率栏撞成同一行两个 1080P（`1080P · 1080p · 63 FPS`）。转码档（蓝光 / 超清 /
    高清）与 4K/2K 营销档的名字里都带档位词或「超高清」，走不到这一支。
    """
    text = (name or "").strip()
    if not text:
        return None
    stripped = DOUYU_TIER_MARKETING_SUFFIX.sub("", text).strip()
    if DOUYU_TIER_RESOLUTION_FPS.match(stripped):
        return "原画"
    return stripped or text


def stream_protocol(name: str, url: Any = None) -> str | None:
    """这一条线路的容器协议：先看媒体地址，再看 B 站的流名。

    虎牙、斗鱼都只有 FLV 一种投递（实测地址一律 ``.flv``），抖音与 B 站同档
    会有 HLS/FLV 两条线路，地址后缀就能分开。B 站兜底路径的流名自带协议
    （``httpstream_*`` 是 v1 接口的 FLV，``hls*`` 是 HLS），地址认不出时才用它。
    认不出的返回 None，菜单里整栏省略——协议只影响展示，不参与线路选择。
    """
    return protocol_of(url) or protocol_of(name) or ("FLV" if name.startswith("httpstream") else None)



def declared_bitrate_highest(tier: Any, params: dict[str, dict[str, Any]] | None) -> bool | None:
    """这一档流内声明的码率不低于其它档——源流的第二条证据。

    虎牙与抖音的页面标称值都可能缺位（虎牙的原画档页面一律给 0，抖音的 `uhd` 档
    被原画的动态值顶替后摘掉），而流自己在 `onMetaData` 里声明的码率是实测值，
    源流那一档正常就是最高的那条。两档以上有声明值时才参与判定：只有一个数说明
    不了高低。本档没有声明值（探针超时、流里没写）同样返回 None——缺一个数不能
    当成否定，否则一次探针失败就会把源流档降级成平台原名。
    """
    declared: dict[Any, int] = {}
    for name, item in (params or {}).items():
        if isinstance(item, dict) and item.get("bitrate"):
            declared[name] = int(item["bitrate"])
    mine = declared.get(tier)
    if mine is None or len(declared) < 2:
        return None
    return mine >= max(declared.values())


def douyin_origin_declared(params: dict[str, dict[str, Any]] | None) -> bool | None:
    """抖音页面有没有承认这一间有原画档。

    页面自己的档位表（`options.qualities` / `stream_data`）里列出 `origin` 或 `or4`
    时算承认；单独给出原画宽高的房间（`stream_url.extra`）也算——那同样是页面在说
    「这一间有原画」。表里只有别的档时返回「没有」：这是两条来源互相矛盾（媒体地址
    写着 `_or4`、页面表里却没有原画），按「任一信号否定就退回平台原名」处理。整张
    表都没读到返回 None，不判定也不否决。
    """
    if not params:
        return None
    return "origin" in params


# 会做源流判定、并把判定结果交出来的平台。虎牙的档位名是套餐名（「蓝光20M」既不是
# 码率也不是画质档），抖音干脆不摆档位词，这两个平台因此还要**改名**（第一栏写
# 「原画」）；斗鱼的第一栏本来就是平台自己的「原画」写法，不改名。三个平台的候选与
# 菜单项都多带 `raw_label`（平台原始名）与 `source_confirmed`（是否由多信号确认过）：
# 前两个用它写第一栏；三个平台都把它作为“完全同规格”下的平局事实，而不再让 source
# 身份压过更高的真实分辨率/FPS。判定结果仍一致地交出来，供日志与测试核对
# 「凭什么这样写 / 这样排」。B 站不参与源流判定，也就不写这两个字段。
SOURCE_RENAME_KINDS = {"huya-live", "douyin-live", "douyu-live"}


def live_source_confirmed(
    kind: str,
    name: str,
    served_tier: str | int | None,
    tier_params: dict[str, dict[str, Any]] | None,
    page_zero: bool | None = None,
    page_origins: set[str] | None = None,
) -> bool:
    """这一档是不是主播的真实源流。

    各平台的“源流”语义并不相同，不能强行套同一条多信号规则：

    - 虎牙：项目内置 Streamlink 插件把 ``vMultiStreamInfo.iBitRate == 0`` 直接规范化
      成档位 id ``source``，并给它最高质量权重；这是平台适配器自己的档位身份，不是
      我们根据实时码率做的推断。虎牙允许 2K/更高码率的转码档存在，因此“源流码率
      必须最高”这个附加条件反而会把真实 source 错降级成「蓝光」。所以虎牙只要当前
      规范化档位 id 是 ``source``，就认定为原画；``page_zero`` 只保留作审计，不参与
      否决，也不会改变默认起播顺序。
    - 抖音：仍要求地址后缀、页面原画声明、流内码率三类证据一致。
    - 斗鱼：仍要求平台 ``rate == 0`` 原画行 + 流内码率证据，缺一条就不认定。平台自己
      的“原画”文字不参与排序：确认过的原画才置顶，没确认的按真实分辨率/帧率/码率排
      （平台在原画之上另卖 4K/2K 档的房间属于这一类，菜单与起播都按真实规格走）。

    `page_origins` 是斗鱼接口自己标出来的源流档位 id 集合：这个 id 是该档当时的动态
    码率，同一场里两次响应就会不同（见 `captured_douyu_source_tiers`），所以按集合
    成员判断，空集合与 None 一样表示这一条这次判不了。
    """
    if kind == "huya-live":
        # 这是 Streamlink 虎牙插件的原生语义：插件生成 `source` 的唯一条件就是
        # `iBitRate == 0`，并给它 sys.maxsize 级别的最高权重。不要再拿
        # `declared_bitrate_highest()` 二次否决——虎牙允许 1440p/高码率转码档高于
        # 1080p 主播源流，码率不是“是否源流”的可靠判据。
        return name == "source"
    if kind == "douyin-live":
        return confirmed_source((
            None if not served_tier else served_tier == "or4",
            douyin_origin_declared(tier_params),
            declared_bitrate_highest(DOUYIN_TIER_QUALITY.get(str(served_tier)), tier_params),
        ))
    if kind == "douyu-live":
        return confirmed_source((
            None if not page_origins else (name in page_origins),
            declared_bitrate_highest(name, tier_params),
        ))
    return False


def live_transcode_confirmed(
    kind: str,
    name: str,
    served_tier: str | int | None,
    tier_params: dict[str, dict[str, Any]] | None,
    platform_labels: dict[str, str] | None = None,
    page_zero: bool | None = None,
    page_origins: set[str] | None = None,
) -> bool:
    """按各平台现有显示约定，给菜单行标记“转码”。

    这不是按分辨率、码率或“看起来不像原画”反推：
    - 虎牙：沿用源档与其它档位的旧提示规则，不表示逐线路处理管线已经实测；
    - 斗鱼：同一 ``multirates`` 表明确给出 ``rate == 0`` 原画行，其余固定 id 才算转码；
    - 抖音：页面明确声明 origin，且当前媒体 URL 自己写着 ``_uhd/_hd/_sd/_ld``。

    证据不完整一律 False，UI 宁可不显示右侧“转码”提示，也不猜。
    """
    labels = platform_labels or {}
    if kind == "huya-live":
        return page_zero is True and name != "source" and name in labels
    if kind == "douyu-live":
        return bool(page_origins) and name in labels and name not in (page_origins or set())
    if kind == "douyin-live":
        return (douyin_origin_declared(tier_params) is True
                and str(served_tier or "") in {"uhd", "hd", "sd", "ld"})
    return False


def huya_upgrade_to_hevc(url: str) -> str:
    """把虎牙流地址的 codec 参数改成 265（HEVC/H.265）。

    wsSecret 的签名只覆盖 seqid/ctype/stream_name/wsTime，不含 codec，
    因此改这个参数不会破坏签名（已用真实流实测：codec=265 返回 HEVC）。
    认不出结构时原样返回。
    """
    try:
        parts = urlsplit(url)
        query = parse_qsl(parts.query, keep_blank_values=True)
    except ValueError:
        return url
    if not any(key == "codec" for key, _ in query):
        return url
    rebuilt = [(key, "265" if key == "codec" else value) for key, value in query]
    return urlunsplit((parts.scheme, parts.netloc, parts.path,
                       urlencode(rebuilt), parts.fragment))


HUYA_CODEC_NAMES = {"264": "AVC", "265": "HEVC"}


def huya_served_codec(url: str | None) -> str | None:
    """这条线路真正会播的编码，取自媒体地址自己的 `codec` 参数。

    插件取流时写死 `codec=264`（H.264），只有 HEVC 探测成功后 `prefer_huya_hevc`
    会把最高档的地址改成 `codec=265`，所以这个参数就是播放器实际拿到的那种编码，
    与 `prefer_huya_hevc` 的动作天然一致。认不出时返回 None，菜单上就不标编码。
    """
    if not url:
        return None
    try:
        query = parse_qsl(urlsplit(url).query, keep_blank_values=True)
    except ValueError:
        return None
    for key, value in query:
        if key == "codec":
            return HUYA_CODEC_NAMES.get(value)
    return None


def huya_flv_hevc_header(data: bytes) -> bool | None:
    """Recognize a complete HEVC sequence header; None means more bytes needed."""
    if len(data) < 9:
        return None
    if data[:3] != b"FLV" or data[3] != 1:
        return False
    offset = int.from_bytes(data[5:9], "big")
    if not 9 <= offset <= 65536:
        return False
    offset += 4  # PreviousTagSize0
    while len(data) >= offset + 11:
        tag_type = data[offset] & 31
        size = int.from_bytes(data[offset + 1:offset + 4], "big")
        payload = offset + 11
        if tag_type == 9:
            # Legacy CodecID 12 and Enhanced FLV hvc1 both carry the HEVC
            # configuration record after their five-byte video header.
            if size < 28:
                return False
            if len(data) < payload + 28:
                return None
            header = data[payload:payload + 6]
            if header[0] & 0x80:
                return header[0] & 15 == 0 and header[1:5] == b"hvc1" and header[5] == 1
            if header[0] & 15 != 12 or header[1] != 0:
                return False
            if header[5] == 1:
                return True  # HEVCDecoderConfigurationRecord (hvcC)
            # Huya also sends legacy CodecID 12 with Annex B VPS/SPS/PPS.
            # Wait for the entire sequence tag and require all parameter sets;
            # codec metadata or an arbitrary 00 00 01 alone is not sufficient.
            if len(data) < payload + size:
                return None
            nal_units = re.split(b"\x00\x00(?:\x00)?\x01", bytes(data[payload + 5:payload + size]))
            if nal_units[0] or len(nal_units) < 4:
                return False
            types = {unit[0] >> 1 & 63 for unit in nal_units[1:]
                     if len(unit) >= 3 and not unit[0] & 128 and unit[1] & 7}
            return {32, 33, 34}.issubset(types)
        offset = payload + size + 4
    return None


def huya_hevc_playable(url: str, headers: dict[str, str], timeout: float = 1.5) -> bool:
    """Bound the optional probe and require HEVC bytes, not an arbitrary HTTP 200."""
    if timeout <= 0:
        return False
    deadline = time.monotonic() + timeout
    try:
        # Huya's TX edge often redirects to another media edge. Follow at most
        # two hops within the same budget; a 302 is not evidence of no HEVC.
        for hop in range(3):
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return False
            socket_timeout = min(.75, remaining / 2)
            with requests.get(url, headers=headers, stream=True,
                              timeout=(socket_timeout, socket_timeout), allow_redirects=False) as resp:
                if resp.status_code in {301, 302, 303, 307, 308}:
                    location = getattr(resp, "headers", {}).get("Location", "")
                    target = requests.compat.urljoin(url, location)
                    if not location or hop == 2 or urlsplit(target).scheme not in {"http", "https"}:
                        return False
                    url = target
                    continue
                if resp.status_code != 200:
                    return False
                data = bytearray()
                for chunk in resp.iter_content(4096):
                    if time.monotonic() >= deadline:
                        return False
                    data.extend(chunk)
                    if len(data) > 65536:
                        return False
                    result = huya_flv_hevc_header(data)
                    if result is not None:
                        return result
                return False
    except (requests.RequestException, ValueError, OSError):
        return False
    return False


def prefer_huya_hevc(candidates: list[dict[str, Any]], tiers: set[str],
                     deadline: float, max_candidates: int) -> list[dict[str, Any]]:
    """Try at most two CDNs for the chosen tier, preserving original fallbacks."""
    if not candidates or candidates[0]["quality_id"] not in tiers:
        return candidates[:max_candidates]
    target = candidates[0]["quality_id"]
    attempted: set[str] = set()
    for candidate in candidates:
        if candidate["quality_id"] != target:
            continue
        remaining = deadline - time.monotonic()
        if remaining <= 0 or len(attempted) >= 2:
            break
        url = huya_upgrade_to_hevc(candidate["url"])
        host = urlsplit(url).netloc.lower()
        if url == candidate["url"] or host in attempted:
            continue
        attempted.add(host)
        if huya_hevc_playable(url, candidate["headers"], timeout=min(1.5, remaining)):
            # 编码不在这里拼进标签：地址换成 `codec=265` 之后由调用方按统一格式
            # （档位 · 分辨率 · 编码 · 帧率 · 码率）重排，菜单与提示才不会一个说
            # AVC、一个说 HEVC。
            upgraded = {**candidate, "url": url}
            # A Huya codec change can also change resolution/FPS. Do not reuse
            # the AVC facts for the HEVC line, even if metadata probing fails.
            remaining = max(0, deadline - time.monotonic())
            upgraded["_huya_params"] = flv_quality_params(
                flv_metadata(url, candidate["headers"], min(.8, remaining)))
            return [upgraded, *candidates][:max_candidates]
    return candidates[:max_candidates]


def amf0_object(data: bytes, offset: int, depth: int = 0) -> tuple[dict[str, Any], int] | None:
    """Read an AMF0 object body; None means malformed or truncated."""
    if depth >= 4:
        return None
    result: dict[str, Any] = {}
    while True:
        if len(data) < offset + 3:
            return None
        if data[offset:offset + 3] == b"\x00\x00\x09":
            return result, offset + 3
        size = int.from_bytes(data[offset:offset + 2], "big")
        if len(data) < offset + 2 + size:
            return None
        key = data[offset + 2:offset + 2 + size].decode("utf-8", "replace")
        read = amf0_value(data, offset + 2 + size, depth + 1)
        if read is None:
            return None
        result[key], offset = read


def amf0_value(data: bytes, offset: int, depth: int = 0) -> tuple[Any, int] | None:
    """Read one AMF0 value as (value, next offset); None means unsupported."""
    if offset >= len(data):
        return None
    marker = data[offset]
    offset += 1
    if marker == 0x00 and len(data) >= offset + 8:
        return struct.unpack(">d", data[offset:offset + 8])[0], offset + 8
    if marker == 0x01 and len(data) >= offset + 1:
        return bool(data[offset]), offset + 1
    if marker == 0x02 and len(data) >= offset + 2:
        size = int.from_bytes(data[offset:offset + 2], "big")
        if len(data) < offset + 2 + size:
            return None
        body = data[offset + 2:offset + 2 + size]
        return body.decode("utf-8", "replace"), offset + 2 + size
    if marker == 0x03:
        return amf0_object(data, offset, depth + 1)
    if marker in (0x05, 0x06):
        return None, offset
    if marker == 0x07 and len(data) >= offset + 2:
        return None, offset + 2
    if marker == 0x08 and len(data) >= offset + 4:
        # ECMA array: four-byte count, then the same key/value pairs as an
        # object, also terminated by the 00 00 09 end marker.
        return amf0_object(data, offset + 4, depth + 1)
    if marker == 0x0A and len(data) >= offset + 4:
        count = int.from_bytes(data[offset:offset + 4], "big")
        offset += 4
        for _ in range(count):
            read = amf0_value(data, offset, depth + 1)
            if read is None:
                return None
            offset = read[1]
        return None, offset
    if marker == 0x0B and len(data) >= offset + 10:
        return None, offset + 10
    if marker == 0x0C and len(data) >= offset + 4:
        size = int.from_bytes(data[offset:offset + 4], "big")
        if len(data) < offset + 4 + size:
            return None
        body = data[offset + 4:offset + 4 + size]
        return body.decode("utf-8", "replace"), offset + 4 + size
    return None


def flv_metadata_header(data: bytes) -> dict[str, Any] | None:
    """Read the FLV's script-tag onMetaData from its opening bytes.

    Same shape as `huya_flv_hevc_header`: the caller feeds it the opening bytes
    of a live stream, and None doubles as "not enough bytes yet". A live FLV
    declares its real video parameters here — width/height/framerate — which is
    the only place some platforms publish them; the web page and the SDK
    payloads carry the tier name and the bitrate but not the resolution.
    """
    if len(data) < 13 or data[:3] != b"FLV" or data[3] != 1:
        return None
    offset = int.from_bytes(data[5:9], "big")
    if not 9 <= offset <= 65536:
        return None
    offset += 4  # PreviousTagSize0
    while len(data) >= offset + 11:
        tag_type = data[offset] & 31
        size = int.from_bytes(data[offset + 1:offset + 4], "big")
        payload = offset + 11
        if len(data) < payload + size:
            return None
        if tag_type == 18:
            name = amf0_value(data[payload:payload + size], 0)
            if name is not None and name[0] == "onMetaData":
                meta = amf0_value(data[payload:payload + size], name[1])
                if meta is not None and isinstance(meta[0], dict):
                    return meta[0]
            # 别的 script tag（onTextData 等）不是终点，继续往后找 onMetaData。
        offset = payload + size + 4
    return None


# 斗鱼 CDN 节点只提供静态 RSA 密钥交换的套件：实测握手结果是 TLS 1.2 的
# `AES256-GCM-SHA384`（套件名里没有 ECDHE），而 Python 3.14 默认的套件串
# （`ssl._DEFAULT_CIPHERS`，17 个套件）全是 ECDHE/DHE 家族，两边在 ClientHello
# 阶段就谈不拢，服务端直接回 `SSLV3_ALERT_HANDSHAKE_FAILURE`——同一地址 curl 与
# mpv 都能播，只有这个运行时读不到流。`AESGCM` / `CHACHA20` 两个别名同时包含
# ECDHE、DHE 与静态 RSA 三种密钥交换，把它们补回来后握手立刻成功；安全级别仍是
# `create_default_context` 默认的 2，证书照常校验，弱套件（MD5 / RC4 / DES /
# 3DES / EXPORT / PSK / SRP / DSS / SEED / IDEA / CAMELLIA / AESCCM）与 SHA-1
# 套件一并排除。只影响读流开头这几 KB，播放仍旧由 mpv 自己建连。
STREAM_TLS_CIPHERS = (
    "AESGCM:CHACHA20:!aNULL:!eNULL:!MD5:!RC4:!DES:!3DES:!EXPORT:!PSK:!SRP"
    ":!DSS:!SEED:!IDEA:!CAMELLIA:!AESCCM:!SHA1"
)


def _flv_opening_bytes(url: str, headers: dict[str, str], timeout: float) -> bytes:
    """用显式 TLS 上下文读流开头若干字节（见 `STREAM_TLS_CIPHERS`）。

    走这条路有两种情形：`requests` 连握手都完不成（换套件才能谈拢），以及
    `requests` 那两次尝试都栽在网络抖动上（换一条连接重问）。界与
    `_flv_metadata_once` 同口径：最多 `timeout` 秒、最多读满 64KB、拿到 onMetaData
    就停，失败静默返回空 bytes——所有调用方都把「没字节」与「没元数据」当作同一
    件事。
    """
    if timeout <= 0:
        return b""
    deadline = time.monotonic() + timeout
    context = ssl.create_default_context()
    context.set_ciphers(STREAM_TLS_CIPHERS)
    opener = urllib.request.build_opener(urllib.request.HTTPSHandler(context=context))
    request = urllib.request.Request(url, headers=headers)
    try:
        with opener.open(request, timeout=min(.8, timeout)) as response:
            if getattr(response, "status", 200) != 200:
                return b""
            data = bytearray()
            while time.monotonic() < deadline:
                chunk = response.read(4096)
                if not chunk:
                    break
                data.extend(chunk)
                if flv_metadata_header(bytes(data)) is not None:
                    break
                if len(data) >= 65536:
                    break
            return bytes(data)
    except (OSError, http.client.HTTPException, ValueError):
        # OSError 覆盖 urllib 的 URLError 与 ssl.SSLError（两者都是它的子类）。
        return b""


def _flv_metadata_once(url: str, headers: dict[str, str],
                       attempt_timeout: float
                       ) -> tuple[dict[str, Any] | None, bool, bool]:
    """取一次。返回 (元数据, 是否值得重试, 是否 TLS 谈不拢)。

    「读满上限仍没有 onMetaData」不算值得重试——那说明这条流确实没有，再问一次
    也还是没有；网络类失败（状态码、超时、流提前结束）则值得。TLS 握手失败单独
    标出来：它不是「再等一次就好」，同一套密码套件再撞一遍结果一样，得换套件
    （见 `_flv_opening_bytes`）。
    """
    deadline = time.monotonic() + attempt_timeout
    socket_timeout = min(.8, attempt_timeout)
    try:
        with requests.get(url, headers=headers, stream=True,
                          timeout=(socket_timeout, socket_timeout),
                          allow_redirects=True) as resp:
            if resp.status_code != 200:
                return None, True, False
            data = bytearray()
            for chunk in resp.iter_content(4096):
                data.extend(chunk)
                meta = flv_metadata_header(bytes(data))
                if meta is not None:
                    return meta, False, False
                if len(data) >= 65536:
                    return None, False, False
                if time.monotonic() >= deadline:
                    return None, True, False
            # 流提前结束，多半是被 CDN 掐了，值得再试一次
            return None, True, False
    except requests.exceptions.SSLError:
        return None, False, True
    except (requests.RequestException, ValueError, OSError):
        return None, True, False


def flv_metadata(url: str, headers: dict[str, str],
                 timeout: float = 1.5) -> dict[str, Any] | None:
    """Read one stream's declared onMetaData; None when it cannot be read.

    Deliberately bounded the same way as `huya_hevc_playable`: a slow CDN must
    not stall the resolve, and a missing answer simply leaves the label short
    one number. Redirects must be followed — the CDN hands a 302 to another
    edge host for roughly a quarter of the requests, and bailing on it was the
    whole reason the label stayed empty every few resolves.

    整个预算内最多试两次。实测同一房间在同一台机器上连跑 40 次探测全部成功，但
    在播放器启动窗口里会随机丢掉 1~3 档：解析器这时正和播放器的建流、弹幕连接
    抢网络，冷 DNS 加五条并发 TLS 握手，某条连接偶尔超过单次尝试的超时。单次
    超时卡在 0.75 秒时这种抖动会被记成「读不到」，而它其实只差一点。所以单次
    尝试放宽到 0.8 秒，并允许在剩余预算内重试一次——典型路径仍然只发一次请求。

    两次网络尝试都没成时，剩下的预算再交给 `_flv_opening_bytes`（自建连接、显式
    套件）问最后一次：整档甚至整次解析丢参数就是丢在这一步——超时、非 200、CDN
    提前掐断与 TLS 谈不拢在 `requests` 眼里是四种不同的失败，但换一条连接重问
    往往直接拿到同一个 onMetaData。只有「读满上限确实没有 onMetaData」不重试，
    那是流本身没声明，换取法也一样。
    """
    if timeout <= 0:
        return None
    deadline = time.monotonic() + timeout
    for _ in range(2):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            break
        meta, retryable, tls_blocked = _flv_metadata_once(url, headers, min(.8, remaining))
        if meta is not None:
            return meta
        if tls_blocked:
            # 握手谈不拢的节点：不再用同一套握手重试，剩下的预算交给显式套件。
            break
        if not retryable:
            return None
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        return None
    data = _flv_opening_bytes(url, headers, min(.8, remaining))
    return flv_metadata_header(data) if data else None


def douyin_flv_coderate_value(meta: dict[str, Any] | None) -> int | None:
    """Douyin tier bitrate declared in onMetaData; None when absent or absurd."""
    if not isinstance(meta, dict):
        return None
    try:
        rate = int(float(meta.get("fp_coderate")))
    except (TypeError, ValueError):
        return None
    return rate if 10_000 <= rate <= 200_000_000 else None


def douyin_flv_coderate_header(data: bytes) -> int | None:
    """Douyin tier bitrate from the stream's own FLV onMetaData; None if absent."""
    return douyin_flv_coderate_value(flv_metadata_header(data))


def douyin_flv_coderate(url: str, headers: dict[str, str],
                        timeout: float = 1.5) -> int | None:
    """Douyin tier bitrate read from the stream itself; None when unavailable."""
    return douyin_flv_coderate_value(flv_metadata(url, headers, timeout))


FLV_VIDEO_CODECS = {7: "AVC", 12: "HEVC"}


def flv_video_codec(meta: dict[str, Any] | None) -> str | None:
    """流自己声明的视频编码；认不出的 codec id 不给答案，不猜。

    FLV onMetaData 的 `videocodecid` 是固定枚举（7 = AVC/H.264，12 = HEVC/H.265），
    与菜单其它平台同一拼写。斗鱼各档都是 AVC，但 `cdnsWithName[].isH265` 说明它
    会下发 HEVC，所以要按流里的声明走而不是按平台假设。
    """
    if not isinstance(meta, dict):
        return None
    try:
        codec_id = int(float(meta.get("videocodecid")))
    except (TypeError, ValueError):
        return None
    return FLV_VIDEO_CODECS.get(codec_id)


def flv_quality_params(meta: dict[str, Any] | None) -> dict[str, Any]:
    """Playable parameters declared by one stream; missing ones are omitted.

    分辨率与帧率直接取流自己的声明值——这正是播放器实际解码的参数，与菜单
    标称值和页面档位名都可能对不上（虎牙 `500k` 的官方名写着 500 Kbps，流里
    的实际参数是 800×450 / 24fps；斗鱼的档位名也自己写着分辨率帧率，实测同样
    对不上）。拿不到就不给这一项，不猜也不借别的档。
    """
    if not isinstance(meta, dict):
        return {}
    result: dict[str, Any] = {}
    width, height = meta.get("width"), meta.get("height")
    if all(isinstance(v, (int, float)) and v > 0 for v in (width, height)):
        result["resolution"] = f"{int(width)}×{int(height)}"
    fps = meta.get("framerate") or meta.get("fps")
    if isinstance(fps, (int, float)) and 0 < fps <= 240:
        result["fps"] = float(fps)
    codec = flv_video_codec(meta)
    if codec:
        result["codec"] = codec
    # `videodatarate` 在 FLV onMetaData 里按约定是 kbps（虎牙 qitux 四档
    # 8000/4000/2000/500 与页面 `iBitRate` 常逐位吻合），这里折成 bps 存。它是
    # 编码器/流 metadata 给出的目标或参考码率，不是当前瞬时吞吐；VBR 实际码率可短时
    # 高于它。上限 200000 兼作单位哨兵：真按 bps 写的流（8000000）会被挡掉。虎牙
    # 仅把它当档位参考兜底：部分房间所有档位都重复同一个值，所以页面的质量档位字段
    # 仍优先（见 `resolve`）。
    rate = meta.get("videodatarate")
    if isinstance(rate, (int, float)) and 0 < rate <= 200_000:
        result["bitrate"] = int(round(rate * 1000))
    return result


def live_tier_params(entries: list[tuple[str, Any]], canonical_url: str,
                     timeout: float = 1.5, *,
                     same_tier_fallback: bool = False) -> dict[str, dict[str, Any]]:
    """每个档位的实测参数，读自该档 FLV 开头的 onMetaData。

    虎牙页面（`vMultiStreamInfo`）只给档位名与标称码率和编码类型，房间级的
    `iFrameRate` 是唯一的帧率且不区分档位；每档真实的宽高与帧率只存在于流里，
    实测五个档位彼此不同（2560×1440 / 1920×1080 / 1280×720 / 800×450）。斗鱼
    同样如此：`multirates` 只带档位名与标称码率，档位名里的分辨率帧率是标称的，
    实测与真实值对不上。逐档发一次小请求就够——onMetaData 是第一个 tag，读满一个
    4KB 分片就有——但五档串行会把解析整体拖长一秒以上，所以并发取。取不到的那一档
    就不显示参数，绝不拿别的档的值顶替。
    """
    targets: dict[str, tuple[str, dict[str, str]]] = {}
    for name, stream in entries:
        if not name or name in targets:
            continue
        url = _stream_url(stream)
        if url:
            targets[name] = (url, safe_headers(stream, canonical_url))
    if not targets:
        return {}
    if same_tier_fallback:
        if timeout <= 0:
            return {}
        # Huya only: one tier retains its existing total probe budget. Reserve
        # part of it for a different CDN rather than retrying the same edge for
        # the entire window. A queued tier does not receive a new batch budget.
        routes = {name: [target] for name, target in targets.items()}

        def identity(name: str, url: str) -> tuple[str, str, tuple[str, ...], str] | None:
            try:
                parts = urlsplit(url)
                codec = huya_served_codec(url)
                protocol = stream_protocol(name, url)
                query = parse_qsl(parts.query)
                codecs = tuple(value for key, value in query if key == "codec")
                ratios = tuple(value for key, value in query if key == "ratio")
                if (codec and protocol == "FLV" and len(codecs) == 1
                        and len(ratios) == 1 and parts.hostname):
                    return codec, protocol, ratios, parts.hostname.lower()
            except ValueError:
                pass
            return None

        first_identities = {name: identity(name, target[0])
                            for name, target in targets.items()}
        for name, stream in entries:
            if name not in routes or len(routes[name]) >= 2:
                continue
            url = _stream_url(stream)
            first = first_identities[name]
            other = identity(name, url)
            if first and other and first[:3] == other[:3] and first[3] != other[3]:
                routes[name].append((url, safe_headers(stream, canonical_url)))

        workers = min(len(routes), 4)
        started = time.monotonic()
        # Previously each queued wave could consume another full timeout.
        # Keep that existing upper envelope; fallback must fit inside it.
        batch_deadline = started + ((len(routes) + workers - 1) // workers) * timeout

        def probe_tier(name: str) -> dict[str, Any]:
            tier_deadline = min(batch_deadline, time.monotonic() + timeout)
            facts: dict[str, Any] = {}
            expected = first_identities[name]
            choices = routes[name]
            for index, (url, headers) in enumerate(choices):
                if all(key in facts for key in ("resolution", "fps", "bitrate")):
                    break
                remaining = tier_deadline - time.monotonic()
                if remaining <= 0:
                    break
                # Only the first attempt shares its remainder with a pending
                # fallback. A quick failure gives the backup unused headroom.
                budget = remaining / (len(choices) - index)
                try:
                    item = flv_quality_params(flv_metadata(url, headers, budget))
                except Exception:
                    continue
                if expected and item.get("codec") and item["codec"] != expected[0]:
                    continue
                # Matching tier/ratio/codec/protocol is necessary, but a CDN
                # can still answer with a different rendition. Never mix its
                # conflicting dimensions/FPS with the first edge's facts.
                if any(key in facts and key in item and facts[key] != item[key]
                       for key in ("resolution", "fps", "codec")):
                    continue
                for key, value in item.items():
                    facts.setdefault(key, value)
            return facts

        params: dict[str, dict[str, Any]] = {}
        # All threads are joined: the resolver leaves no outstanding metadata
        # reads when it returns. Socket-stage timeouts remain those of the
        # existing reader, so the deadline is an admission budget, not a hard
        # real-time network guarantee (DNS/connect/read can finish later).
        with ThreadPoolExecutor(max_workers=workers) as pool:
            pending = {pool.submit(probe_tier, name): name for name in routes}
            for future in as_completed(pending):
                try:
                    item = future.result()
                except Exception:
                    continue
                if item:
                    params[pending[future]] = item
        return params
    params: dict[str, dict[str, Any]] = {}
    with ThreadPoolExecutor(max_workers=min(len(targets), 4)) as pool:
        pending = {pool.submit(flv_metadata, url, headers, timeout): name
                   for name, (url, headers) in targets.items()}
        for future in as_completed(pending):
            try:
                meta = future.result()
            except Exception:  # 线程里的意外不能掀翻整次解析
                continue
            item = flv_quality_params(meta)
            if item:
                params[pending[future]] = item
    return params


def douyu_probe_entries(
    plugin_class: Any,
    session: Any,
    resolved_url: str,
    kind: str,
) -> list[tuple[str, Any]]:
    """斗鱼逐档探测专用的第二份解析：一份「用掉也不心疼」的地址。

    斗鱼签名的流地址是**一次性**的（实测，见 docs/feedback/20260915-live-quality-bitrate-audit.md
    第十轮）：同一条地址连第二次——哪怕第一次是完整拉满六秒的正常播放——都会在 0.2 秒
    内被 CDN 掐断。逐档探测读的正是播放器要播的那份地址，于是起播永远踩在「第二次
    连接」上：`Opening done` 之后 0.01~0.3 秒就 Stream ends prematurely，mpv 自动重连
    仍是同一条地址、仍然被掐，退回 playlist 里的下一条候选（另一个档位的地址，还没被
    用过）才播得下去——用户看到的就是一直断流、而且画质掉了一档。

    所以探测一律另开一份：再走一次 `plugin.streams()`，斗鱼插件不吃缓存，这一次拿到
    的是新签名，用掉就丢，播放器那份从头到尾没人碰。第二份拿不到（房间刚下播、
    接口抽风）时返回空表——这时宁可不探测，只少菜单中栏，也不能动播放那份。
    """
    try:
        probe_plugin = plugin_class(session, resolved_url)
        probe_streams = probe_plugin.streams()
    except Exception:  # 第二份失败只是没有探测对象，不是解析失败
        return []
    if not probe_streams:
        return []
    return ordered_streams(probe_plugin, probe_streams, None, kind)


def douyu_tier_params(
    plugin_class: Any,
    session: Any,
    resolved_url: str,
    canonical_url: str,
    kind: str,
    entries: list[tuple[str, Any]],
    labels: dict[str, str],
    timeout: float,
) -> dict[str, dict[str, Any]]:
    """斗鱼各档的实测参数，按档位名贴回播放那份；读不到的换一份新地址补一次。

    两层麻烦叠在这里。①地址一次性：探过的地址就没法播了（见 `douyu_probe_entries`），
    所以只能探另一份解析的地址。②档位 id 跨解析不稳定：原画那条的 id 就是房间当前动态
    码率，实测同一场里 `12127k` 与 `12170k` 并存——两次响应各测一次，按 id 贴会贴空，
    菜单就少一整档的中栏。房间自己给的档位名（原画 / 蓝光 / 超清 / 高清）跨解析稳定，
    所以按名字对齐：探测档的官方名与播放档的官方名相同，这一档的参数就归它；接口没给
    名字时退回按 id 对齐，至少不比只有一次解析时更差。

    `flv_metadata` 自带的重试与兜底都在同一条地址上重连，对一次性地址等于白读，所以
    读不到的那一档补读走新的一份解析而不是原地重试；最多补一份，再读不到就这项不显示。
    """
    played: dict[str, str | None] = {}
    for quality, _stream in entries:
        if quality and quality not in played:
            played[quality] = labels.get(quality)

    def target(probe_id: str) -> str | None:
        name = labels.get(probe_id)
        if name:
            named = [q for q, official in played.items() if official == name]
            if len(named) == 1:
                return named[0]
        return probe_id if probe_id in played else None

    params: dict[str, dict[str, Any]] = {}
    deadline = time.monotonic() + timeout
    for _ in range(2):  # 一份正常读，一份只为补没读到的档
        if all(quality in params for quality in played):
            break
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            break
        fresh = []
        for entry in douyu_probe_entries(plugin_class, session, resolved_url, kind):
            quality = target(entry[0])
            if quality and quality not in params:
                fresh.append(entry)
        if not fresh:
            break
        for probe_id, item in live_tier_params(fresh, canonical_url, timeout=remaining).items():
            quality = target(probe_id)
            if quality:
                params[quality] = item
    return params


def captured_douyin_stream_info(
    response: Any,
) -> tuple[str | None, dict[str, dict[str, Any]]]:
    """Extract Douyin origin HLS and actual quality parameters from its page."""
    quality_ids = {
        "origin": "origin",
        "uhd": "full_hd1",
        # Douyin 的 HLS 原画地址在部分房间用 `_or4` 后缀标记（FLV 同档）。
        "or4": "origin",
        "full_hd1": "full_hd1",
        "hd": "hd1",
        "hd1": "hd1",
        "sd": "sd2",
        "sd2": "sd2",
        "ld": "sd1",
        "sd1": "sd1",
    }
    metadata: dict[str, dict[str, Any]] = {}
    metadata_scores: dict[str, tuple[int, int, int]] = {}

    def dictionary(value: Any) -> dict[str, Any]:
        if isinstance(value, dict):
            return value
        if isinstance(value, str):
            try:
                parsed = json.loads(value)
                return parsed if isinstance(parsed, dict) else {}
            except (ValueError, TypeError):
                return {}
        return {}

    def bounded_number(value: Any, maximum: float) -> float | None:
        number = float(value)
        return number if 0 < number <= maximum else None

    def normalized_resolution(*values: Any) -> str | None:
        for value in values:
            resolution = clean_text(value, 32)
            if resolution and re.fullmatch(r"\d{2,5}[xX×]\d{2,5}", resolution):
                return resolution.lower().replace("x", "×")
        return None

    try:
        response_url = str(getattr(response, "url", ""))
        if "live.douyin.com/" not in response_url:
            return None, metadata
        body = bytes(getattr(response, "content", b"")).decode("utf-8", "strict")
        matches = re.findall(
            r'self\.__pace_f\.push\(\[\d+,("\w+:.+?")]\)</script>',
            body,
        )
        for encoded in reversed(matches):
            if "state" not in encoded or "streamStore" not in encoded:
                continue
            outer = json.loads(encoded)
            nodes = json.loads(re.sub(r"^\w+:", "", outer))
            for node in nodes if isinstance(nodes, list) else []:
                state = node.get("state") if isinstance(node, dict) else None
                room = ((((state or {}).get("roomStore") or {}).get("roomInfo") or {}).get("room") or {})
                if room.get("status") != 2:
                    continue
                stream_url = room.get("stream_url") or {}
                # `hls_pull_url` 字段时有时无；missing 时不再整体跳过这个房间，
                # 地址选择交给下方按 map/单条依次回退的逻辑处理。
                # Douyin can omit a top-tier resolution in room.stream_url
                # while publishing the same sdk_key with complete metadata in
                # room.web_stream_url. Merge only identical sdk tiers. The
                # primary stream keeps its codec/fps/bitrate; the web stream
                # may only fill fields which are genuinely absent.
                stream_sources = [(1, stream_url)]
                web_stream_url = dictionary(room.get("web_stream_url"))
                if web_stream_url:
                    stream_sources.append((0, web_stream_url))

                for source_priority, source_stream in stream_sources:
                    sdk_data = dictionary(source_stream.get("live_core_sdk_data"))
                    pull_data = dictionary(sdk_data.get("pull_data"))
                    options = dictionary(pull_data.get("options"))
                    qualities = options.get("qualities")
                    for item in qualities if isinstance(qualities, list) else []:
                        if not isinstance(item, dict):
                            continue
                        sdk_key = (clean_text(item.get("sdk_key"), 32) or "").lower()
                        quality_id = quality_ids.get(sdk_key)
                        if not quality_id:
                            continue

                        details: dict[str, Any] = {}
                        display_name = clean_text(item.get("name"), 32)
                        if display_name:
                            details["name"] = display_name
                        resolution = normalized_resolution(item.get("resolution"))
                        if resolution:
                            details["resolution"] = resolution
                        try:
                            fps = bounded_number(item.get("fps"), 240)
                            if fps is not None:
                                details["fps"] = fps
                        except (TypeError, ValueError):
                            pass
                        try:
                            bitrate = bounded_number(item.get("v_bit_rate"), 1_000_000_000)
                            if bitrate is not None:
                                details["bitrate"] = int(bitrate)
                        except (TypeError, ValueError):
                            pass
                        codec = (clean_text(item.get("v_codec"), 24) or "").lower()
                        # 菜单上的编码拼写与 B 站、虎牙一致：AVC / HEVC。
                        codec_names = {
                            "264": "AVC", "h264": "AVC", "avc": "AVC",
                            "265": "HEVC", "h265": "HEVC", "hevc": "HEVC",
                        }
                        if codec:
                            details["codec"] = codec_names.get(codec, codec.upper())
                        try:
                            level = int(item.get("level", 0))
                        except (TypeError, ValueError):
                            level = 0
                        score = (
                            source_priority,
                            sum(key in details for key in ("resolution", "fps", "bitrate")),
                            level,
                        )
                        existing = metadata.get(quality_id, {})
                        if score > metadata_scores.get(quality_id, (-1, -1, -1)):
                            merged = dict(existing)
                            merged.update(details)
                            metadata[quality_id] = merged
                            metadata_scores[quality_id] = score
                        else:
                            merged = metadata.setdefault(quality_id, {})
                            for key, value in details.items():
                                merged.setdefault(key, value)

                    # Some live rooms publish a same-tier resolution in
                    # stream_data.main/sdk_params instead of options.qualities.
                    stream_data = dictionary(pull_data.get("stream_data"))
                    stream_entries = dictionary(stream_data.get("data"))
                    for stream_key, raw_item in stream_entries.items():
                        item = dictionary(raw_item)
                        sdk_key = (clean_text(item.get("sdk_key"), 32)
                                   or clean_text(stream_key, 32) or "").lower()
                        quality_id = quality_ids.get(sdk_key)
                        if not quality_id:
                            continue
                        main = dictionary(item.get("main"))
                        sdk_params = dictionary(main.get("sdk_params"))
                        resolution = normalized_resolution(
                            item.get("resolution"), main.get("resolution"),
                            sdk_params.get("resolution"),
                        )
                        if resolution:
                            details = metadata.setdefault(quality_id, {})
                            details.setdefault("resolution", resolution)

                # 抖音把原画那条**动态**码率也挂在 `uhd` 上（实测 4/4 房间两值
                # 逐位相同，且同一房间两次采样还会从 20.76 变成 20.16 Mbps——
                # 它跟着推流端走，是 `default_bitrate` 那一档的数字）。贴到
                # `_uhd` 转码档上就是拿别的档的值顶替：实测该档只有 8.3 Mbps。
                # 这一档自己的数字在流里（见 `douyin_flv_coderate`），此处先
                # 摘掉，等拿到真实值再补；两个档数值不重复时保留，那说明接口
                # 确实分档下发了。
                origin_bitrate = metadata.get("origin", {}).get("bitrate")
                if origin_bitrate and \
                        metadata.get("full_hd1", {}).get("bitrate") == origin_bitrate:
                    metadata["full_hd1"].pop("bitrate", None)

                # Some H.264 room payloads leave the top quality's resolution
                # blank in both option lists. `extra` publishes a source
                # width/height for that tier, but it is an upstream-reported
                # value that can overstate the actual stream (observed
                # 1920×1440 reported where the decoder reads 1440×1080), so it
                # is only the last resort for origin. `uhd`/`full_hd1` is a
                # distinct transcoded tier; its dimensions must stay separate.
                extra = dictionary(stream_url.get("extra"))
                try:
                    width = int(extra.get("width", 0))
                    height = int(extra.get("height", 0))
                except (TypeError, ValueError):
                    width = height = 0
                if 16 <= width <= 32768 and 16 <= height <= 32768:
                    origin_details = metadata.setdefault("origin", {})
                    if not origin_details.get("resolution"):
                        origin_details["resolution"] = f"{width}×{height}"

                # FULL_HD1 is a transport key, not a metadata alias. Its URL
                # can serve either _or4 or _uhd; quality_label selects the
                # matching SDK tier from that suffix without copying fields.

                # 两个字段都不可单独信任：单条 hls_pull_url 曾被观察到返回
                # 标清档（`_sd`）而页面仍称它最高画质；反过来，map 里的
                # FULL_HD1 在有真原画的房间会指向转码 `_uhd`（实测 8-13
                # Mbps），而单条 hls_pull_url 才是 `_or4` 原画（实测 19-28
                # Mbps）。所以两个字段都取，按媒体地址里的真实档位排序，谁
                # 高用谁；同档时保留 FULL_HD1 优先的原有取舍。
                chosen = None
                hls_map = dictionary(stream_url.get("hls_pull_url_map"))
                ranked_hls: list[tuple[int, int, str]] = []
                for hls_order, candidate in enumerate((
                    hls_map.get("FULL_HD1"),
                    stream_url.get("hls_pull_url"),
                )):
                    if not isinstance(candidate, str):
                        continue
                    if not candidate.startswith(("https://", "http://")):
                        continue
                    variant_parts = urlsplit(candidate)
                    if (variant_parts.username or variant_parts.password
                            or not variant_parts.hostname):
                        continue
                    rank = douyin_stream_rank(candidate)
                    # 认不出后缀的线路排到最后，但仍可作为兜底使用。
                    ranked_hls.append((
                        rank if rank is not None else len(DOUYIN_TIER_QUALITY),
                        hls_order, candidate))
                if ranked_hls:
                    ranked_hls.sort(key=lambda item: (item[0], item[1]))
                    chosen = ranked_hls[0][2]
                return chosen, metadata
    except (UnicodeDecodeError, ValueError, TypeError, AttributeError):
        pass
    return None, metadata


def captured_douyin_origin(response: Any) -> str | None:
    """Compatibility wrapper for callers that only need the origin HLS URL."""
    return captured_douyin_stream_info(response)[0]


# 抖音把真实档位写在媒体地址的路径标签里（`_or4` 原画、`_uhd` 蓝光…）。
# FLV 用 `.flv`；HLS 既有 `_uhd/index.m3u8` 这种目录式，也有 `_or4.m3u8`
# 这种点号式。三种都要认出来——漏掉点号式会让 HLS 线路全部识别失败，
# 档位排序退化成按字段顺序取，标签也会失准。
DOUYIN_TIER_SUFFIX = re.compile(
    r"_(uhd|or4|hd|sd|ld)(?:\.flv|\.m3u8|\.ts|/)", re.IGNORECASE)
DOUYIN_TIER_QUALITY = {
    "uhd": "full_hd1", "or4": "origin", "hd": "hd1",
    "sd": "sd2", "ld": "sd1",
}


def douyin_tier_suffix(value: Any) -> str | None:
    """返回抖音媒体地址里的档位后缀（不含下划线），无法识别时为 None。"""
    if not isinstance(value, str):
        return None
    match = DOUYIN_TIER_SUFFIX.search(value)
    return match.group(1).lower() if match else None


def douyin_stream_rank(url: str) -> int | None:
    """按地址后缀给出高到低的次序；返回 None 表示不是抖音媒体地址。"""
    suffix = douyin_tier_suffix(url)
    if suffix is None or suffix not in DOUYIN_TIER_QUALITY:
        return None
    return ("or4", "uhd", "hd", "sd", "ld").index(suffix)


# `format_bitrate` 随统一展示层搬到同目录的 quality_display.py：码率栏怎么写是菜单
# 的事，五个平台共用一份实现，这里不再留副本。


# B 站直播把服务端实际给出的档位写进媒体地址的 `qn` 查询参数，每种容器和编码
# 都带这个参数（v2 的 `ts`/`fmp4` 按请求档返回，v1 的 FLV 则恒定 `qn=150`）。
# 接口返回什么档就按什么档标，不按房间或账号硬编码。
BILIBILI_QN_PARAM = re.compile(r"[?&]qn=(?P<qn>\d+)(?:[&#]|$)")

# 编码以插件写进流名的声明为准：`hls` 是 AVC，`hls_av1`/`hls_hevc` 是另外两种。
# 不从地址反推——同一编码在不同档位用不同 token（原画 `_proav1`、蓝光 `_av1`、
# 超清 `_miniav1`），路径不可靠。后缀同时要能识别 Streamlink 追加的 `_alt`。
BILIBILI_STREAM_CODEC = re.compile(
    r"^(?:hls|httpstream_v2)_(?P<codec>avc|hevc|av1)(?:_(?:pq|hlg))?(?:_alt\d*)?$")
BILIBILI_CODEC_NAMES = {"avc": "AVC", "hevc": "HEVC", "av1": "AV1"}
# 同档位实测码率 avc > hevc > av1（原画 641/396/344 kbps），默认按这个顺序取。
BILIBILI_CODEC_RANK = {"avc": 3, "hevc": 2, "av1": 1}
# 菜单里会出现的编码：每一档的档位行是 AVC（同档实测码率 avc > hevc > av1，
# 它排在同档最前），只有最高档多列一条 AV1 供主动省流量。HEVC 不进菜单——它
# 码率比 AVC 低，又不如同档 AV1 省（实测原画 264 449k / 265 256k / AV1
# 211k），夹在中间既不是最保真的也不是最省的，只会让同一分辨率多出一行。
BILIBILI_MENU_CODECS = ("avc", "av1")
# 菜单不列 720p 以下的档位，与主路径 `resolve_bilibili.py` 的 `LIVE_MENU_MIN_QN`
# 同一条规则：80 流畅、150 高清(480p) 这些没人会选，摆着只是让菜单多一行。
# 低于这条线的线路仍然留在候选里，高档线路挂了照样能顶上。
BILIBILI_MENU_MIN_QN = 250
# AV1 的标签里已经有码率，这句话补的是标签看不出来的那部分：硬解能力。
# 必须短：hint 是右侧按文字实测宽度分配的独立列，会直接和标题抢宽度，提示越长
# 标题越短（「原画 · 1080p · AV1 · 60 FPS · 203 Kbps」就会被截成「原画 · 1080p · …」）。
# 行首已经写着 AV1，这里不必再重复编码名。
BILIBILI_AV1_HINT = "部分设备软解"

# 菜单 id：`qn:10000`、`qn:10000:codec:av1`，并兼容早先的裸档位号 `10000`。
BILIBILI_QUALITY_ID = re.compile(
    r"^(?:qn:)?(?P<qn>\d+)(?::codec:?)?(?P<codec>[a-z0-9]+)?$")


def bilibili_stream_qn(value: Any) -> int | None:
    """取 B 站媒体地址声明的画质档位；已经是档位号时原样返回。"""
    if isinstance(value, int):
        return value
    if not isinstance(value, str):
        try:
            qn = int(getattr(value, "bilibili_qn", None))
            return qn if qn > 0 else None
        except (TypeError, ValueError):
            return bilibili_stream_qn(_stream_url(value))
    match = BILIBILI_QN_PARAM.search(value)
    return int(match.group("qn")) if match else None


def bilibili_qn_name(qn: int | None) -> str | None:
    if qn is None:
        return None
    return BILIBILI_QN_NAMES.get(qn) or f"画质 {qn}"


def bilibili_quality_choice(quality_id: str | None) -> tuple[int | None, str | None]:
    """把菜单 id 拆成 (档位, 编码)，任一不认识就交回默认。

    只认接口自己声明过的档位（`accept_qn` 就是这一组），别的值一律当没选，
    交回插件默认的原画，避免把任意输入直接送进请求。档位不认识时编码一并作废：
    「无效档位 + 有效编码」不是用户能选出来的组合。
    """
    qn, codec, _eotf = bilibili_variant_choice(quality_id)
    return qn, codec


def bilibili_stream_codec(value: Any) -> str:
    """取插件在流名里声明的编码；v1 的 `httpstream` 与裸 `hls` 都是 AVC。

    认不出编码时一律当 AVC：`hls_alt`/`hls_alt2` 这类 Streamlink 给的重复名不
    代表任何编码，落回 AVC 才不会把兜底线路误标成 AV1。
    """
    declared = getattr(value, "bilibili_codec", None)
    if declared in BILIBILI_CODEC_NAMES:
        return declared
    match = BILIBILI_STREAM_CODEC.match(str(value or ""))
    codec = match.group("codec") if match else None
    return codec if codec in BILIBILI_CODEC_NAMES else "avc"


def bilibili_codec_name(codec: str | None) -> str | None:
    return BILIBILI_CODEC_NAMES.get(codec or "")


def bilibili_stream_bitrate(stream: Any) -> int | None:
    """插件挂在流对象上的实时编码码率；读不到就不显示。

    ``bilibili_bitrate_bps`` 是覆盖插件自己的属性，不是 Streamlink 的：B 站直播
    下发的是媒体清单，没有 ``EXT-X-STREAM-INF`` 可以取带宽，Streamlink 也就没有
    任何码率可填。拿不到时返回 None，菜单上少一个数字，不拿别的档的值顶替。
    """
    try:
        bitrate = int(getattr(stream, "bilibili_bitrate_bps", None))
    except (TypeError, ValueError):
        return None
    return bitrate if bitrate > 0 else None


def bilibili_stream_resolution(stream: Any) -> str | None:
    """插件挂在流对象上的实测分辨率；读不到就不显示。

    ``bilibili_resolution`` 与 ``bilibili_bitrate_bps`` 同源同因：直播下发的是
    媒体清单，没有 ``EXT-X-STREAM-INF`` 可以读 ``RESOLUTION``，接口自己的
    ``media_info`` 是唯一来源。v1 的 ``httpstream`` 走的是退役接口，没有这个
    字段，那一行就少一列——不拿档位名反推分辨率，同一个档位在不同房间的实际
    分辨率并不相同（实测高清 480p、超清 720p、蓝光与原画都是 1080p）。

    宽高都在时插件写的是 ``1920×1080``，只有高度时写平台叫法（``1080p``／``4K``）：
    两种都是事实，只是精度不同，这里只管把乘号归一成统一展示层用的那一个（ASCII
    ``1920x1080`` 也认，谁写进来的都收敛成同一种写法）。
    """
    value = getattr(stream, "bilibili_resolution", None)
    if not isinstance(value, str):
        return None
    return resolution_from_text(value) or clean_text(value, 16)


def bilibili_quality_id(qn: int, codec: str, eotf: int | None = 0) -> str:
    """菜单 id。AVC 不带后缀，与主路径 `resolve_bilibili.py` 保持同一种写法。"""
    return bilibili_variant_id(qn, codec, eotf)


def bilibili_stream_identity(name: str, stream: Any) -> tuple[int | None, int | None, str]:
    """接口给出的实际档位与颜色身份优先；旧 v1 不推断 HDR。"""
    codec = bilibili_stream_codec(stream) if getattr(stream, "bilibili_codec", None) else bilibili_stream_codec(name)
    eotf = getattr(stream, "bilibili_eotf", None)
    return bilibili_stream_qn(stream), eotf if eotf in {0, 1, 2} else None, codec


def bilibili_cover_codecs(
    ordered: list[tuple[str, Any]],
    max_candidates: int,
) -> int:
    """把候选数上限抬高到足够覆盖每个「档位 + 编码」的第一条线路。

    ``ordered_streams`` 把同一编码的线路连续排列（同档 AVC 全部先于 HEVC，
    HEVC 全部先于 AV1），所以只按条数截断时排在最后的编码会被整体挤掉：房间
    实测给了 avc 三条、hevc 三条、av1 两条，上限 6 正好在 AV1 之前截断，菜单
    里就再也看不到 AV1——而最高档那条 AV1 现在是唯一保留的编码备选，每个档位
    行也各自要靠该档第一条 AVC 撑着。抬高幅度只到「每种编码至少一条」，其余
    仍按原顺序截断。
    """
    first_seen: dict[tuple[Any, Any], int] = {}
    for index, (name, stream) in enumerate(ordered):
        pair = bilibili_stream_identity(name, stream)
        first_seen.setdefault(pair, index)
    needed = max(first_seen.values(), default=-1) + 1
    return max(max_candidates, needed)


def quality_facts(
    name: str,
    kind: str,
    index: int,
    platform_labels: dict[str, str] | None = None,
    tier_params: dict[str, dict[str, Any]] | None = None,
    served_tier: str | int | None = None,
    served_codec: str | None = None,
    served_bitrate: int | None = None,
    served_resolution: str | None = None,
    served_protocol: str | None = None,
    source_confirmed: bool = False,
    served_hdr: str | None = None,
    served_fps: float | None = None,
) -> QualityFacts:
    """把这一档的展示事实抽出来，怎么写交给 `quality_display` 统一决定。

    这里只回答「这一档是什么」：平台自己的档位词、流里读到的分辨率/编码/帧率、
    码率**及其来源**（稳定档位参考 / 可靠声明值 / 平台标称），以及这一档是不是主播的真实源流
    （`source_confirmed`，由 `live_source_confirmed` 按平台语义判定，本函数不负责判，
    只负责显示成「原画」）。字段顺序、缺项怎么办、大小写与分隔符全是展示层的事
    ——五个平台共用一套，接新平台时也只需要在这里给出它的事实。
    """
    protocol = served_protocol or stream_protocol(name)
    if kind == "bilibili-live":
        # 档位取自媒体地址自己声明的 `qn`，不是「最高可用」这类笼统说法：同一次
        # 解析既能拿到原画也能拿到低档兜底线路，标签必须区分它们。编码同理——
        # 同一档位会同时给出 AVC 和 AV1，菜单上必须看得出选的是哪一种。
        # 码率也一并标出：同一档三种编码的码率差得很远（原画 avc 641k /
        # hevc 396k / av1 344k），不摆出来就分不清哪种是等价选择、哪种是降级。
        # 与 API 主路径 `resolve_bilibili.py` 同屏出现时拼写必须一致，两边都走
        # 这一套渲染，所以一致是构造出来的，不再靠人肉对齐两处字符串。
        # 协议排在最末一栏：同一对「档位 + 编码」的第 N 条线路才由 `alternate`
        # 标出（备份线路），协议本身是「这条线路用什么容器投递」，与画质无关，
        # 所以只是如实写出来，不参与排序也不影响播放。
        return QualityFacts(
            tier=bilibili_qn_name(served_tier),
            resolution=served_resolution,
            codec=bilibili_codec_name(served_codec),
            hdr=served_hdr,
            fps=served_fps,
            bitrate=served_bitrate,
            # B 站 realtime_avg_bw 是编码器的实时平均带宽字段，不把它包装成“精确声明值”。
            # 统一以估算值展示（≈），排序仍可使用该值且不改变线路选择。
            bitrate_kind=BITRATE_MEASURED if served_bitrate else None,
            protocol=protocol,
            alternate=index,
            normalize_live_label=True,
        )
    captured = platform_labels.get(name) if platform_labels else None
    # 虎牙和斗鱼不能拿到名字就返回：平台给的档位名只是一个字段（虎牙是标称码率、
    # 斗鱼是分辨率帧率或档位词），得在下面逐档取出事实。其它平台的名字就是完整标签。
    if captured and kind not in {"huya-live", "douyu-live"}:
        return QualityFacts(tier=captured, raw_label=captured)
    details = (tier_params or {}).get(name, {})
    if kind == "huya-live":
        tier: str | None = None
        tier_rate: int | None = None
        if captured:
            # 官方名（「蓝光8M」「超清」「蓝光30M」）去掉尾部的标称码率，只留档位词：
            # 码率是紧随其后的独立一栏，这一栏不该把同一个数字再说一遍。同房间顶三档
            # 都叫「蓝光」时菜单里就是三行同名，靠分辨率 / 帧率 / 码率三栏区分——名字
            # 里的数字只是套餐标称（实测同一档声明 8000 kbps、名字写着「蓝光30M」），
            # 摆回第一栏既让同一个数说两遍，又容易被当成这一档的真实码率。
            tier = tier_word(captured) or captured
        elif name == "source":
            tier = "蓝光原画 / 最高画质"
        else:
            bitrate = re.fullmatch(r"(\d+)k", name)
            if bitrate:
                # 档位名本身就是从这档的标称码率来的（4000k → 蓝光 4 Mbps），所以
                # 码率交给展示层的码率栏，不塞进档位词里。
                kbps = int(bitrate.group(1))
                tier_rate = kbps * 1000
                if kbps >= 4000:
                    tier = "蓝光"
                elif kbps >= 2000:
                    tier = "超清"
                elif kbps <= 1000:
                    tier = "流畅"
                else:
                    tier = "高清"
        if tier:
            # 分辨率/帧率都取自这一档流里的声明值——官方名里的数字只是标称码率，
            # 各档真实分辨率并不相同（1440p / 1080p / 720p / 450p），不读流就分不清
            # 「蓝光8M」和「蓝光20M」差在哪。编码取该行线路地址的 `codec` 参数。
            # 码率栏显示“档位稳定参考值”，不是当前实际吞吐，也不承诺是硬上限。
            # 取值链：页面 `iBitRate` → 规范化档位 id → 该流 onMetaData 的目标/参考值 →
            # 仅从官方档位名拆出的套餐数字。前三者能稳定代表这一档，菜单写普通 Mbps；
            # 最后一项证据最弱，只在前面都拿不到时兜底，并明确写「标称」。因此虎牙
            # 菜单显示 8 Mbps、stats 某一刻跑到 10~12 Mbps 并不矛盾：前者回答“这是什么
            # 档位”，后者回答“当前实际跑多少”。排序也只在同编码、同真实规格内使用它。
            bitrate, bitrate_kind = bitrate_choice((
                (details.get("tier_bitrate"), BITRATE_TIER),
                (tier_rate, BITRATE_TIER),
                (details.get("bitrate"), BITRATE_TIER),
                (named_tier_bitrate(captured), BITRATE_NOMINAL),
            ))
            return QualityFacts(
                tier=tier,
                source=source_confirmed,
                resolution=details.get("resolution"),
                codec=served_codec,
                fps=details.get("fps"),
                bitrate=bitrate,
                bitrate_kind=bitrate_kind,
                protocol=protocol,
                raw_label=captured or name,
                normalize_live_label=True,
            )
        # 认不出的档位名落到下面的通用档位词。
    if kind == "douyu-live":
        # 斗鱼的档位 id 就是接口给这一档的标称码率（`18173k` / `900k`），只有接口
        # 把标称给成 0 的档才会落到 `source` 这类名字上。
        kbps = int(name[:-1]) if re.fullmatch(r"\d+k", name) else None
        if captured:
            # 第一栏是平台自己的档位词（原画 / 蓝光 / 超清 / 高清），逐字保留平台叫法、
            # 不套用虎牙的写法；平台写在名字尾部的标称值一律摘掉——分辨率帧率只是
            # 标称（实测与真实值对不上），标称码率是紧随其后的独立一栏（「蓝光4M」
            # 该读成蓝光档 + 4 Mbps）。
            # 码率栏与虎牙同一语义：接口档位 id → 该流 metadata 的目标/参考值 → 仅从
            # 官方名字拆出的套餐数字。前两项是稳定档位参考，不等于播放器当前实时码率，
            # 最后一项才显式写「标称」。
            if source_confirmed:
                # 斗鱼 rate==0 原画行的 `bit` 会随相邻请求轻微变化，它更像当前/近期
                # 平均码率，不是稳定 quality tier（本文件前面也据此把原画 id 当动态 id
                # 处理）。若流自己的 onMetaData 给了 videodatarate，优先把那一项当
                # 声明/目标参考；否则才把动态 `bit` 以 ≈ 的 measured 语义展示。
                bitrate, bitrate_kind = bitrate_choice((
                    (details.get("bitrate"), BITRATE_DECLARED),
                    (kbps * 1000 if kbps else None, BITRATE_MEASURED),
                    (named_tier_bitrate(captured), BITRATE_NOMINAL),
                ))
            else:
                bitrate, bitrate_kind = bitrate_choice((
                    (kbps * 1000 if kbps else None, BITRATE_TIER),
                    (details.get("bitrate"), BITRATE_DECLARED),
                    (named_tier_bitrate(captured), BITRATE_NOMINAL),
                ))
            # 帧率仍然是「这一档流自己的声明值」：斗鱼转码档的 onMetaData 一律带
            # framerate，原画档是主播推流的直通，写不写这个键取决于主播那一端的编码
            # 器——实测同一批房间里有的写（9999 → 60 FPS）、有的整条流里连
            # `framerate` 这个字符串都不存在（793400 / 6442973 / 475252 / 757122）。
            # 接口、档位表、房间页面都没有帧率字段（见 docs/feedback/
            # 20260915-live-quality-bitrate-audit.md 第十五轮），所以读不到就不显示，
            # 不按别的档或经验补齐。
            return QualityFacts(
                # 先摘平台写在名字尾部的标称（`原画1080P60`→`原画`），再收掉营销后缀与
                # 整串标称的第一栏写法（`4K超高清`→`4K`、`1080P60`→`原画`）。
                tier=douyu_display_tier(tier_word(captured) or captured),
                source=source_confirmed,
                resolution=details.get("resolution"),
                codec=details.get("codec"),
                fps=details.get("fps"),
                bitrate=bitrate,
                bitrate_kind=bitrate_kind,
                protocol=protocol,
                raw_label=captured,
            )
        if name == "source":
            return QualityFacts(tier="原画 / 最高画质", protocol=protocol, raw_label=name)
        if kbps:
            return QualityFacts(bitrate=kbps * 1000, bitrate_kind=BITRATE_TIER,
                                protocol=protocol, raw_label=name)
    labels = {
        "origin": "原画",
        "full_hd1": "蓝光",
        "hd1": "高清",
        "sd2": "标清",
        "sd1": "流畅",
    }
    label = labels.get(name, name.replace("_", " ").upper())
    if kind != "douyin-live":
        return QualityFacts(tier=label, source=source_confirmed, raw_label=captured or name)

    # 协议必须按原始流名判断（地址认不出时）：`origin` 是脚本注入的 HLS 线路，
    # 其余名字都是 Streamlink 给出的 FLV/HTTP 流。下面的档位重命名只用于显示和
    # 取参数，若改用重命名后的名字，`_or4`/`_uhd` 的 FLV 线路会被错误标成 HLS。
    protocol = protocol or ("HLS" if name == "origin" else "FLV")
    if served_tier:
        tier_quality = DOUYIN_TIER_QUALITY.get(served_tier)
        if tier_quality:
            # 同一个 FULL_HD1 字段可能是 `_or4` 原画或 `_uhd` 转码档。
            # HLS/FLV 都按实际后缀取 SDK 元数据，不能因传输字段同名借档。
            label = labels.get(tier_quality, label)
            name = tier_quality
    details = (tier_params or {}).get(name, {})
    # 抖音这一档不摆档位词，菜单从分辨率开头：官方档位名是页面自己给的（同一个
    # 「高清」在不同房间对应的实际分辨率并不一致），页面没给时更只能靠猜，而
    # 分辨率、帧率、码率都是实测值。选中的是哪一档由 `quality_id` 决定，与显示
    # 无关，所以去掉档位词不影响切换；只有确认得了是本地源流的那一档才摆上「原画」。
    # 编码来自页面 `v_codec`（这一档自己声明的），与 B 站同拼写；帧率数值不筛选——
    # B 站那条「只有 30/60 才显示」是因为 B 站只提供这两档，抖音实测会下发 59
    # 这种真实值，藏掉是丢信息而不是去噪。
    # 协议排在最后一栏：抖音的高清线路（脚本注入的 HLS）和其余 FLV 线路是不同的
    # 流名，写出来才知道这一行是哪种容器。
    # 官方档位名和技术参数一个都没有时用 `label` 兜底，否则这一行只剩协议名。
    return QualityFacts(
        source=source_confirmed,
        resolution=details.get("resolution"),
        codec=details.get("codec"),
        fps=details.get("fps"),
        bitrate=details.get("bitrate"),
        # 抖音 origin/or4 的 v_bit_rate 会随推流端实时变化，同一房间相邻采样可变化；
        # 因此只把源流数字标成 ≈ 的 measured。转码档的 v_bit_rate / fp_coderate 仍是
        # 该档自己的稳定声明/目标参考，继续用普通数字。
        bitrate_kind=(BITRATE_MEASURED if name == "origin" else BITRATE_DECLARED)
        if details.get("bitrate") else None,
        protocol=protocol,
        fallback=label,
        # 平台原始名给页面自己的档位名，页面没给才退回档位 id（origin / full_hd1）：
        # 这一栏只进日志与调试，要的是能对回平台的那个词，不是我们映射后的中文档位。
        raw_label=details.get("name") or name,
    )


def quality_label(
    name: str,
    kind: str,
    index: int,
    platform_labels: dict[str, str] | None = None,
    tier_params: dict[str, dict[str, Any]] | None = None,
    served_tier: str | int | None = None,
    served_codec: str | None = None,
    served_bitrate: int | None = None,
    served_resolution: str | None = None,
    served_protocol: str | None = None,
    source_confirmed: bool = False,
    served_hdr: str | None = None,
    served_fps: float | None = None,
) -> str:
    """菜单行与「当前清晰度」提示共用的文案；B站直播保留源动态范围。

    签名与全部调用点保持不变：外面只关心拿到一句话；这一档的事实由 `quality_facts`
    取，怎么拼由 `quality_display` 统一做。
    """
    return render_label(quality_facts(
        name, kind, index, platform_labels, tier_params, served_tier,
        served_codec, served_bitrate, served_resolution, served_protocol,
        source_confirmed, served_hdr, served_fps), live=True)


def semantic_quality(name: str, kind: str) -> str:
    if kind == "huya-live":
        match = re.fullmatch(r"[^_]+_(source|\d+k)(?:_alt)?", name)
        if match:
            return match.group(1)
    return name


def _stream_url(stream: Any) -> str:
    """玩家流对象的短期地址；读不到时报空串，不抛异常。"""
    try:
        value = stream.to_url()
    except (AttributeError, TypeError, ValueError):
        return ""
    return value if isinstance(value, str) else ""


def _douyin_stream_rank(stream: Any) -> int | None:
    return douyin_stream_rank(_stream_url(stream))


def _stream_type(stream: Any) -> str:
    try:
        return str(type(stream).shortname() or "http")
    except (AttributeError, TypeError, ValueError):
        return "http"


def ordered_streams(
    plugin: Any,
    streams: dict[str, Any],
    preferred_quality: str | None,
    kind: str,
) -> list[tuple[str, Any]]:
    # Exclude aliases and let the plugin's own quality weights define the
    # highest-to-lowest order. This preserves a stable quality ID for UI use.
    # Douyin's plugin ranks an opaque FULL_HD1 above an equally opaque SD1 and
    # weights SD2 below SD1, which puts the tiers in the wrong order on screen
    # (SD2 is 720p while SD1 is 540p); the media URL's own suffix is the only
    # authoritative order available, so use it when every stream carries one.
    douyin_rank = bool(streams) and all(
        douyin_stream_rank(_stream_url(stream)) is not None
        for name, stream in streams.items() if name not in {"best", "worst"}
    )
    # Bilibili's plugin weights the v1 `httpstream` above every v2 `hls` line,
    # but that retired endpoint always serves 高清 (qn=150), the lowest tier.
    # Ranking by the plugin's name-only weights therefore plays the worst
    # available quality by default; the `qn` in each resolved URL is the only
    # authoritative order. HLS wins a same-tier tie because both routes carry
    # the original stream while the HLS container is the more capable one.
    bilibili_rank = kind == "bilibili-live" and bool(streams) and all(
        bilibili_stream_qn(stream) is not None
        for name, stream in streams.items() if name not in {"best", "worst"}
    )
    # 菜单选中的是「档位 + 编码」这一对：选了原画 AV1，默认就该是原画 AV1，
    # 而紧跟其后的兜底仍是同档 AVC，不会跳到别的档位的 AV1。
    bilibili_qn_choice, bilibili_codec_choice, bilibili_eotf_choice = (
        bilibili_variant_choice(preferred_quality) if bilibili_rank else (None, None, None))
    # Legacy choices can address an old API response with unknown color facts,
    # but their adopted identity must remain explicit and stable.
    if bilibili_rank and bilibili_qn_choice is not None:
        ids = [bilibili_quality_id(qn, codec, eotf)
               for name, stream in streams.items() if name not in {"best", "worst"}
               for qn, eotf, codec in [bilibili_stream_identity(name, stream)]
               if qn in BILIBILI_QN_NAMES]
        matched = match_quality_id(preferred_quality, ids)
        if matched:
            bilibili_qn_choice, bilibili_codec_choice, bilibili_eotf_choice = bilibili_variant_choice(matched)
    ranked: list[tuple[float, int, str, str, Any]] = []
    for name, stream in streams.items():
        if name in {"best", "worst"}:
            continue
        try:
            weight = float(plugin.stream_weight(name)[0])
        except (TypeError, ValueError):
            weight = 0.0
        tier = douyin_stream_rank(_stream_url(stream)) if douyin_rank else None
        if bilibili_rank:
            tier = bilibili_stream_qn(stream)
        ranked.append((
            weight, 0 if tier is None else tier,
            name, semantic_quality(name, kind), stream,
        ))

    def sort_key(item: tuple[float, int, str, str, Any]) -> tuple[Any, ...]:
        weight, tier, name, semantic, stream = item
        if bilibili_rank:
            # 档位由插件按菜单选择直接向接口要，这里只需把高到低排稳：档位优先，
            # 同档 AVC 先于 HEVC/AV1（实测同档码率就是这个顺序），再按协议权重。
            # 流名的 `_alt` 后缀不可用——Streamlink 给同类型流分配 `_alt` 的顺序
            # 取决于一次排序的稳定性，重启后可能互换。
            _qn, eotf, codec = bilibili_stream_identity(name, stream)
            chosen = (bilibili_qn_choice is not None
                      and codec == (bilibili_codec_choice or "avc")
                      and tier == bilibili_qn_choice and eotf == bilibili_eotf_choice)
            # 同 qn + 同编码时优先接口给出的实时平均码率更高的线路；
            # 不跨编码硬比码率，编码顺序仍由 BILIBILI_CODEC_RANK 决定。
            bitrate = bilibili_stream_bitrate(stream) or 0
            return (
                0 if chosen else 1,
                1 if eotf in {1, 2} else 0,
                -tier,
                -BILIBILI_CODEC_RANK.get(codec, 0),
                0 if eotf == 0 else 1,
                -bitrate,
                -weight,
                name,
            )
        if douyin_rank:
            return (semantic != preferred_quality, tier, name)
        return (semantic != preferred_quality, -weight, name)

    ranked.sort(key=sort_key)
    result: list[tuple[str, Any]] = []
    seen_objects: set[int] = set()

    # Huya's cross-tier/CDN interleave is intentionally **not** applied here.
    # At this stage only plugin/platform order is known; the final first tier can
    # still change after real resolution/FPS facts are probed.  Applying the same
    # interleave both here and in ``rank_live_entries_by_actual_quality`` used to
    # duplicate policy and made the meaning of "first" drift.  Preserve the raw
    # per-tier/CDN order here, then interleave exactly once after actual-quality
    # ranking has chosen the real first tier.
    iterable = [(semantic, stream) for _weight, _tier, _name, semantic, stream in ranked]

    for name, stream in iterable:
        if id(stream) in seen_objects:
            continue
        seen_objects.add(id(stream))
        result.append((name, stream))

    # A plugin can expose only the aliases. Retain that unusual case without
    # losing playback, while keeping the normal menu free of a vague "best" ID.
    if not result and streams.get("best") is not None:
        result.append(("best", streams["best"]))
    return result


def rank_live_entries_by_actual_quality(
    entries: list[tuple[str, Any]],
    kind: str,
    platform_labels: dict[str, str] | None,
    tier_params: dict[str, dict[str, Any]] | None,
    preferred_quality: str | None = None,
    origin_url: str | None = None,
    page_zero: bool | None = None,
    page_origins: set[str] | None = None,
) -> list[tuple[str, Any]]:
    """按真实媒体规格重排**播放档位组**，不改变同档 CDN 的先后。

    适用于虎牙 / 斗鱼 / 抖音。旧逻辑主要依赖插件权重：虎牙会把 ``source``
    永远设成最高权重，即使房间另有更高分辨率的 2K/4K 转码；斗鱼/抖音也可能
    因平台档位名或字段顺序，让默认档与真实媒体规格不一致。这里在逐档探针已经
    拿到宽高、帧率和可靠码率后，先按真实分辨率与帧率分档；只有两条线路属于
    同一编码族时，才继续比较可靠视频码率，并把 source 作为完全同规格下的平局项。
    不同编码族之间保留平台原有策略顺序，不直接横比 Mbps。

    用户显式点选的 ``preferred_quality`` 始终第一；同一档位内部的 CDN 顺序完全
    保持插件给出的顺序（虎牙仍是 TX > HW > HS > AL），只重排“档位组”。所以这是
    默认画质/跨档 fallback 策略，不会破坏同档 CDN 稳定性优化。
    """
    if kind not in {"huya-live", "douyu-live", "douyin-live"} or not entries:
        return list(entries)

    groups: dict[str, list[tuple[str, Any]]] = {}
    order: list[str] = []
    group_facts: dict[str, QualityFacts] = {}
    for index, (quality, stream) in enumerate(entries):
        if quality not in groups:
            groups[quality] = []
            order.append(quality)
        groups[quality].append((quality, stream))

        url = origin_url if quality == "origin" and stream is None else _stream_url(stream)
        served_tier = douyin_tier_suffix(url) if kind == "douyin-live" else None
        served_codec = huya_served_codec(url) if kind == "huya-live" else None
        facts = quality_facts(
            quality, kind, index, platform_labels, tier_params,
            served_tier=served_tier, served_codec=served_codec,
            served_protocol=stream_protocol(quality, url),
            source_confirmed=live_source_confirmed(
                kind, quality, served_tier, tier_params, page_zero, page_origins),
        )
        previous = group_facts.get(quality)
        if previous is None:
            group_facts[quality] = facts
        else:
            current_primary = playback_primary_key(facts)
            previous_primary = playback_primary_key(previous)
            if current_primary > previous_primary:
                group_facts[quality] = facts
            elif current_primary == previous_primary:
                current_codec = str(facts.codec or "").strip().upper()
                previous_codec = str(previous.codec or "").strip().upper()
                # 同一个 quality id 偶尔会挂多条 CDN/协议线路。只有编码族也一致时
                # 才允许码率/source 决定哪条事实代表这一档；跨编码仍保留第一条，
                # 不让 Mbps 意外改变平台的编码策略。
                if (current_codec and current_codec == previous_codec
                        and playback_same_codec_key(facts) > playback_same_codec_key(previous)):
                    group_facts[quality] = facts

    # 先按真实分辨率/FPS 分档；同一主规格内，码率只在**同编码族**之间比较。
    # 不同编码族保留平台原有相对位置，避免把 AVC/HEVC/AV1 的 Mbps 直接横向比较。
    primary_buckets: dict[tuple[int, int, float], list[str]] = {}
    for quality in order:
        primary_buckets.setdefault(playback_primary_key(group_facts.get(quality)), []).append(quality)

    ranked: list[str] = []
    for primary in sorted(primary_buckets, reverse=True):
        bucket = primary_buckets[primary]
        codec_queues: dict[str, list[str]] = {}
        codec_by_quality: dict[str, str] = {}
        for quality in bucket:
            facts = group_facts.get(quality)
            # 编码未知时不能假设两档可比：给每个未知档独立分组，保持平台原序。
            codec = str(facts.codec or "").strip().upper() if facts else ""
            codec_key = codec or f"__unknown__:{quality}"
            codec_by_quality[quality] = codec_key
            codec_queues.setdefault(codec_key, []).append(quality)
        for codec_key, qualities in codec_queues.items():
            if not codec_key.startswith("__unknown__:"):
                qualities.sort(
                    key=lambda quality: playback_same_codec_key(group_facts.get(quality)),
                    reverse=True,
                )
        # 按原来的“编码槽位”吐出：同编码内部可以换高低，不跨编码改变平台策略。
        for original in bucket:
            ranked.append(codec_queues[codec_by_quality[original]].pop(0))

    if preferred_quality in groups:
        ranked.remove(preferred_quality)
        ranked.insert(0, preferred_quality)

    # 虎牙保留“首档先放两条 CDN，再给其它档各一条”的容错布局；只是“首档”
    # 现在是实际最高画质/用户点选档，而不是插件硬编码的 source。
    if kind == "huya-live" and ranked:
        first = ranked[0]
        # Duplicate platform rows become _alt streams on the same CDN. Give
        # the two early fallback slots to distinct hosts before such aliases.
        distinct, aliases, hosts = [], [], set()
        for entry in groups[first]:
            host = urlsplit(_stream_url(entry[1]) or "").netloc.lower()
            if host in hosts:
                aliases.append(entry)
            else:
                hosts.add(host)
                distinct.append(entry)
        first_lines = distinct + aliases
        result = list(first_lines[:2])
        result.extend(groups[quality][0] for quality in ranked[1:] if groups[quality])
        result.extend(first_lines[2:])
        for quality in ranked[1:]:
            result.extend(groups[quality][1:])
        return result

    result: list[tuple[str, Any]] = []
    for quality in ranked:
        result.extend(groups[quality])
    return result


def douyin_prefer_low_latency(
    seq: list[tuple[str, Any]],
    origin_entry: tuple[str, None],
    origin_rank: int | None = None,
) -> list[tuple[str, Any]]:
    """决定抖音 origin（HLS）线路在候选序列里的位置。

    同一档位同时提供 HLS 与 FLV 时，FLV 延迟明显更低。但抖音顶层的 FLV
    （`FULL_HD1` → `_uhd`）与单条 HLS 并不总是同档：实测 `_or4` 原画约
    19-28 Mbps，`_uhd` 只有 8-13 Mbps。因此按地址里的真实档位决定顺序——
    origin 档位更高时排最前（画质优先），同档或更低时仍让 FLV 在前（延迟
    优先）。房间没有 FLV 线路、或最高档不是 `full_hd1` 时，origin 仍排最前。
    """
    if seq and seq[0][0] == "full_hd1":
        first_rank = douyin_stream_rank(_stream_url(seq[0][1]))
        if (origin_rank is not None and first_rank is not None
                and origin_rank < first_rank):
            return [origin_entry, *seq]
        return [seq[0], origin_entry, *seq[1:]]
    return [origin_entry, *seq]


def huya_menu_unknown_neighbors(
    options: list[dict[str, Any]], facts_of: dict[str, QualityFacts],
) -> list[dict[str, Any]]:
    """缺实测参数时，仅将明确平台分类放回已识别的同类菜单项旁。

    不猜分辨率、不改事实、候选或已识别项间的顺序。没有已识别同类作锚点时，
    维持原排序；不把未知的 4K 名称当成已经验证的 2160p。
    """
    result = list(options)
    for category in ("4K", "2K"):
        unknown = []
        anchors = []
        for option in result:
            facts = facts_of.get(str(option.get("id") or ""))
            label = str(facts.raw_label or "").strip() if facts else ""
            if not facts or not (re.fullmatch(category + r"(?:\s+HDR)?", label, re.I)
                                 or (category == "4K" and label == "4K SDR 兼容")):
                continue
            (anchors if facts.resolution else unknown).append(option)
        if not unknown or not anchors:
            continue
        unknown_ids = {str(option.get("id") or "") for option in unknown}
        anchor_ids = {str(option.get("id") or "") for option in anchors}
        result = [option for option in result
                  if str(option.get("id") or "") not in unknown_ids]
        position = max(index for index, option in enumerate(result)
                       if str(option.get("id") or "") in anchor_ids) + 1
        result[position:position] = unknown
    return result


def bilibili_quality_options(candidates: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """把 B 站直播已解析出的候选映射成清晰度菜单项。

    只列本次解析真实拿到的线路：接口在 `accept_qn` 里广告、但当前账号或房间
    没有返回的档位不进菜单，更不伪造地址去凑档。

    SDR 每个档位只占一行，取该档的 AVC：同档实测码率 avc > hevc > av1，所以 AVC
    就是「清晰度 + 码率最高的那条」，也是 ``ordered_streams`` 排在最前、候选[0]
    与菜单首项都是它的那条。同一档的其余线路（另几种编码、另一个 CDN 主机、
    另一种协议容器）不占菜单位置，地址仍留在候选里，主线路失败时照常接管。

    唯一多列的是最高档的 AV1：它比 AVC 省流量（实测原画 264 449k / AV1
    211k），是主动降码率的备选；摆在低档位上没有取舍价值，所以只跟最高档。
    SDR 的 HEVC 不重复列出；HDR/HLG 按独立色彩身份保留每种实际可用编码。

    最高档按档位号取，不看候选顺序：用户选过非最高档时 ``ordered_streams``
    会把那一档提到最前，跟着候选跑会让 AV1 一起降到低档上去。

    低于 720p 的档位不列（``BILIBILI_MENU_MIN_QN``）：它们只作为候选留在后面
    兜底。整份菜单都被这一条过滤掉时（房间最高只有 480p）按原样列全，菜单不能
    空——用户总得有个能点的档位。
    """
    def collect(min_qn: int | None) -> dict[Any, dict[str, dict[str, Any]]]:
        tiers: dict[Any, dict[str, dict[str, Any]]] = {}
        for candidate in candidates:
            tier = candidate.get("tier")
            codec = candidate.get("codec")
            eotf = candidate.get("eotf")
            if tier is None or codec not in BILIBILI_CODEC_NAMES:
                continue
            if min_qn is not None and tier < min_qn:
                continue
            # HDR/HLG are separate choices even when their qn and codec match
            # SDR. HEVC must be retained here because it often is the only HDR
            # encoding supplied by a room.
            tiers.setdefault((tier, eotf), {}).setdefault(codec, candidate)
        return tiers

    by_tier = collect(BILIBILI_MENU_MIN_QN)
    if not by_tier:
        # 过滤掉之后一条不剩：退回未过滤的候选，菜单不能是空的。
        by_tier = collect(None)

    top_tier = max((tier for tier, _eotf in by_tier), default=None)
    options: list[dict[str, Any]] = []
    for tier, eotf in sorted(by_tier, key=lambda key: (-key[0], {0: 0, None: 1, 1: 2, 2: 3}.get(key[1], 4))):
        variants = by_tier[tier, eotf]
        # 档位行优先用 AVC；某档只有 AV1 时不能让这一档整个消失。
        main = variants.get("avc") or variants.get("hevc") or variants.get("av1")
        if main is not None:
            main_codec = main.get("codec")
            option: dict[str, Any] = {
                "id": bilibili_quality_id(tier, main_codec, eotf),
                "label": main.get("quality") or "线路",
                "selectable": True,
            }
            if main_codec == "av1":
                option["hint"] = BILIBILI_AV1_HINT
            options.append(option)
        extras = ([variants[codec] for codec in ("avc", "hevc", "av1")
                   if codec in variants and variants[codec] is not main]
                  if eotf in {1, 2} else
                  [variants["av1"]] if tier == top_tier and "av1" in variants
                  and variants["av1"] is not main else [])
        for extra in extras:
            codec = extra["codec"]
            options.append({
                "id": bilibili_quality_id(tier, codec, eotf),
                "label": extra.get("quality") or "线路",
                **({"hint": BILIBILI_AV1_HINT} if codec == "av1" else {}),
                "selectable": True,
            })
    return options


# 虎牙最低的「流畅」档不进菜单：这一档只有 800×450 / 24fps，摆在菜单里只会被
# 误点。只从菜单去掉，候选线路照旧保留——切档按 `quality_id` 匹配菜单项与候选，
# 少一行不影响任何已选中的档，也不会让菜单里的档位和实际播放的档位错位。
HUYA_HIDDEN_QUALITIES = {"流畅"}


def menu_quality_names(names: Iterable[str], kind: str,
                       platform_labels: dict[str, str] | None = None) -> list[str]:
    """菜单要展示的档位名（保持解析顺序）；被隐藏的档位仅对虎牙生效。"""
    items = list(names)
    if kind != "huya-live":
        return items
    labels = platform_labels or {}
    kept = [name for name in items if labels.get(name) not in HUYA_HIDDEN_QUALITIES]
    # 全被滤掉时退回原样：菜单不能是空的。官方名读不到时也不滤，不靠猜。
    return kept or items


def fold_duplicate_options(rows: Iterable[tuple[QualityFacts, dict[str, Any]]],
                           keep: str | None = None) -> list[dict[str, Any]]:
    """菜单里真正重复的档位只留一行。

    菜单项按**流名**生成，而流名不等于档位：虎牙一个语义档位下挂着多条 CDN 线路，
    抖音同一个「最高档」字段既可能是原画也可能是转码档（按地址后缀取参数），两个流名
    因此可能落到同一档、写出同一行字。判重口径是两条一起看：

    * 文案逐字相同——这是用户实际能看到的东西，看不出区别才叫重复；
    * 核心参数（档位/分辨率/编码/帧率/HDR）等价——`facts_equivalent`。单看文案会在
      将来有人改文案时误伤；单看核心参数会折叠抖音同一档的 HLS/FLV 两条线路，而那是
      两条不同的流（延迟、协议都不同），用户仍可能想手动选其中一条。

    留下的是既有排序策略排在前面那条（`ordered_streams` / `douyin_prefer_low_latency`
    已经决定了谁该先播），`keep` 那条例外：它正在播，菜单要能标出「当前就是这一行」，
    所以它顶掉同组已发出的那条、位置不变。被折叠的档位对应的地址仍留在候选里兜底，
    切档也不受影响：它本来就和留下的那条等价。`unavailable:` / `status:` 这类占位行
    不参与——它们不是可切换的档位，折叠只会让「这一档为什么没有线路」少一行解释。
    """
    # 同一段可见文案下面可能存在多个“参数不等价组”。旧实现每个 label 只记第一组，
    # 于是 A、B 两组先后出现后，第三条若与 B 重复仍只会拿去和 A 比，漏掉重复项。
    # 这里为每个 label 保存全部已发出的等价组，仍只折叠真正等价的那一组。
    emitted: dict[str, list[tuple[QualityFacts, int]]] = {}
    options: list[dict[str, Any]] = []
    for facts, option in rows:
        quality_id = str(option.get("id") or "")
        label = str(option.get("label") or "")
        if not label or quality_id.startswith(("unavailable:", "status:")):
            options.append(option)
            continue
        groups = emitted.setdefault(label, [])
        previous = next((group for group in groups if facts_equivalent(facts, group[0])), None)
        if previous is None:
            groups.append((facts, len(options)))
            options.append(option)
            continue
        if quality_id == keep:
            options[previous[1]] = option
            # 更新该等价组的代表 facts；其它非等价组保持原位。
            groups[groups.index(previous)] = (facts, previous[1])
    return options


def remap_douyu_preferred_quality(
    preferred_quality: str | None,
    streams: dict[str, Any],
    platform_labels: dict[str, str],
    source_ids: set[str] | None = None,
) -> str | None:
    """把斗鱼上一轮的动态“原画 id”映射到本轮新 id，避免切档偶发失效。

    斗鱼原画的流名来自接口 ``bit``，同一场直播连续两次解析也会变化，例如
    ``7764k → 7704k``。菜单点击后会启动新一轮解析；若仍拿旧 id 与本轮 stream 名逐字
    比较，就没有任何一条能命中。固定转码档（4000k/2000k/900k）不会这样漂移。

    为保持既有 ``quality_id`` 兼容性，这里不改对外 id：只有当传入 id 本轮已不存在、
    且它看起来像高于所有固定转码档的动态码率 id 时，才映射到本轮平台明确标为「原画」
    的唯一 stream 名。不能可靠判断就原样返回，宁可不猜。

    登录后斗鱼会把这一档改叫实际规格名（实测 ``998``：匿名时叫「原画1080P60」，
    登录后叫「1080P60」），名字里已经没有「原画」二字，上面那条判据一条也找不出来，
    而这一档的 id 仍旧每轮都变。``source_ids`` 是接口自己标的 ``rate == 0`` 那一行
    （见 ``captured_douyu_source_ids``），与平台叫法无关，名字判据落空时用它兜底；
    同样只在本轮能唯一认出这一条时才映射。
    """
    if not preferred_quality:
        return preferred_quality

    available = {
        semantic_quality(name, "douyu-live")
        for name in streams
        if name not in {"best", "worst"}
    }
    if preferred_quality in available:
        return preferred_quality

    origin_ids = [
        quality_id for quality_id, label in platform_labels.items()
        if quality_id in available and tier_word(label) == "原画"
    ]
    if len(origin_ids) != 1:
        # 名字里认不出原画档时，改认接口 rate == 0 那一行。传入 id 本轮已不存在、
        # 又是动态码率形态（固定转码档的 id 恒定，不会走到这里），且按码率距离算
        # 最接近的也是它，才映射过去——本轮各档之间差着几千 kbps，而同一场直播里
        # 源流码率的正常波动远小于这个距离；靠不住就不猜。
        fallback = [value for value in (source_ids or ()) if value in available]
        old = re.fullmatch(r"(\d+)k", preferred_quality)
        # These are stable transcoding ids, not the changing rate==0 source.
        # A temporarily missing tier can otherwise be mistaken for the source
        # when it happens to be the numerically closest remaining stream.
        if preferred_quality in {"4000k", "2000k", "900k"}:
            return preferred_quality
        if len(fallback) == 1 and old:
            source = fallback[0]
            distances = [
                (abs(int(match.group(1)) - int(old.group(1))), quality_id)
                for quality_id in available
                if (match := re.fullmatch(r"(\d+)k", quality_id))
            ]
            if re.fullmatch(r"(\d+)k", source) and distances:
                if min(distances, key=lambda item: item[0])[1] == source:
                    return source
        return preferred_quality
    if preferred_quality == "source":
        return origin_ids[0]

    old = re.fullmatch(r"(\d+)k", preferred_quality)
    if not old:
        return preferred_quality
    old_kbps = int(old.group(1))
    fixed_kbps = []
    for quality_id in available:
        if quality_id in origin_ids:
            continue
        match = re.fullmatch(r"(\d+)k", quality_id)
        if match:
            fixed_kbps.append(int(match.group(1)))
    if fixed_kbps and old_kbps > max(fixed_kbps):
        return origin_ids[0]
    return preferred_quality


def resolve(
    url: str,
    kind: str,
    timeout: float,
    max_candidates: int,
    preferred_quality: str | None,
    cookie_file: str | None = None,
    plugin_dirs: str | None = None,
) -> dict[str, Any]:
    started = time.monotonic()
    canonical_url, error = canonicalize(url, kind)
    if error or not canonical_url:
        return {
            "ok": False,
            "code": "unsupported_url",
            "user_message": error or "不支持的链接",
            "detail": "URL did not pass the exact live-room allowlist",
        }

    if kind == "douyin-share":
        canonical_url, redirect_error = resolve_douyin_share(canonical_url, timeout)
        if not canonical_url:
            return {
                "ok": False,
                "code": "not_a_live_share",
                "user_message": "该抖音分享链接不是直播间；当前不支持抖音普通视频",
                "detail": redirect_error or "share link did not resolve to a live room",
            }
        kind = "douyin-live"

    session = Streamlink()
    session.set_option("http-timeout", timeout)
    session.set_option("stream-timeout", max(timeout, 20.0))
    session.set_option("user-input-requester", None)
    session.http.headers.update({"User-Agent": USER_AGENT})
    # Must precede plugin resolution: a sideloaded plugin only wins while its
    # name is absent from the session's loaded-plugin table.
    load_live_plugin_dirs(session, plugin_dirs)
    if kind in {"bilibili-live", "douyu-live", "douyin-live"}:
        # These platforms bind the live tier to identity. An anonymous Bilibili
        # caller is clamped to 超清; Douyu withholds 原画 in rooms that offer
        # 蓝光 tiers, and Douyin serves anonymous viewers a lower tier / preview
        # stream on some rooms — the imported account cookie is what unlocks it.
        load_netscape_cookies(session, cookie_file)
    page_title = None
    if kind == "douyu-live":
        # Public short room numbers can differ from the API's actual room ID.
        # The retired betard endpoint can return HTML, so use the page's player.
        try:
            page = session.http.get(canonical_url)
            room_id, page_title = douyu_room_from_page(page.text)
            if room_id:
                canonical_url = f"https://www.douyu.com/{room_id}"
        except (PluginError, requests.RequestException, ValueError):
            pass  # Keep the existing direct-room path if the page is unavailable.
    platform_labels: dict[str, str] = {}
    bilibili_pairs: dict[tuple[Any, Any], int] = {}
    douyin_origin: dict[str, str] = {}
    douyin_quality_params: dict[str, dict[str, Any]] = {}
    douyu_origin_ids: set[str] = set()
    douyu_source_ids: set[str] = set()
    huya_hevc: dict[str, set[str]] = {}
    huya_sdr_compat: set[str] = set()
    huya_tier_bitrates: dict[str, int] = {}
    huya_source_bitrate: dict[str, int] = {}
    huya_page_zero: dict[str, bool] = {}
    if kind in {"douyin-live", "douyu-live", "huya-live"}:
        def capture_labels(response: Any, *args: Any, **kwargs: Any) -> Any:
            if kind == "douyin-live":
                origin, params = captured_douyin_stream_info(response)
                if origin:
                    douyin_origin["url"] = origin
                douyin_quality_params.update(params)
            else:
                captured = captured_quality_labels(response, kind)
                if kind == "douyu-live":
                    # 斗鱼一次解析会连发好几次 getH5PlayV1：先按 rate=0 取回整张表
                    # （插件就是拿这一份当 first_data、流名也由它生成），再逐档按各自
                    # 的 rate 各要一次。整张表每次都会重算原画那一行的 `bit`（它是这条
                    # 流当时的动态码率），于是后到的响应会把先到的 id 覆盖掉，而流名用
                    # 的是先到的那一个——实测 793400：流名 7948k，中间一份响应写 7885k，
                    # 这一档就查不到自己的名字，菜单那一行只剩一个码率。所以斗鱼按
                    # 「先到先得」合并：后到的响应只补没见过的键，不覆盖已有的。
                    # 同一档的非原画行 id 是恒定的（4000k / 2000k / 900k），覆盖与不
                    # 覆盖都一样；只有原画那一行会受影响。
                    for key, value in captured.items():
                        platform_labels.setdefault(key, value)
                    tiers = captured_douyu_source_tiers(response)
                    if tiers:
                        douyu_origin_ids.update(tiers)
                    source_ids = captured_douyu_source_ids(response)
                    if source_ids:
                        douyu_source_ids.update(source_ids)
                else:
                    platform_labels.update(captured)
                if kind == "huya-live":
                    tiers = captured_huya_hevc_tiers(response)
                    if tiers is not None:
                        huya_hevc["tiers"] = tiers
                    huya_tier_bitrates.update(captured_huya_tier_bitrates(response))
                    source_rate = captured_huya_source_bitrate(response)
                    if source_rate:
                        huya_source_bitrate["value"] = source_rate
                    page_zero = captured_huya_source_tier(response)
                    if page_zero is not None:
                        huya_page_zero["value"] = page_zero
            return response

        session.http.hooks.setdefault("response", []).append(capture_labels)

    try:
        plugin_name, plugin_class, resolved_url = session.resolve_url(canonical_url, follow_redirect=False)
        expected = {
            "douyin-live": "douyin",
            "bilibili-live": "bilibili",
            "douyu-live": "douyu",
            "huya-live": "huya",
        }.get(kind)
        if plugin_name != expected:
            raise NoPluginError
        if kind == "bilibili-live":
            # 菜单 id 里的档位直接作为接口请求参数；没有选择时插件默认要原画。
            # 编码不参与请求——接口一次返回全部编码，由 ordered_streams 排序。
            plugin = plugin_class(session, resolved_url,
                                  quality_qn=bilibili_quality_choice(preferred_quality)[0])
        else:
            plugin = plugin_class(session, resolved_url)
        streams = plugin.streams()
        if kind == "bilibili-live" and preferred_quality:
            available_ids = [bilibili_quality_id(qn, codec, eotf)
                             for name, stream in streams.items() if name not in {"best", "worst"}
                             for qn, eotf, codec in [bilibili_stream_identity(name, stream)]
                             if qn in BILIBILI_QN_NAMES]
            matched = match_quality_id(preferred_quality, available_ids)
            if matched:
                preferred_quality = matched
            elif bilibili_variant_choice(preferred_quality)[0] is not None:
                return {
                    "ok": False,
                    "code": "preferred_quality_unavailable",
                    "user_message": "直播间当前没有返回所选清晰度，请重新选择",
                    "preferred_quality": preferred_quality,
                }
        if kind == "huya-live" and getattr(plugin, "live_tiers", None):
            # Dynamic RPC metadata must match the tiers used to create streams.
            # Do not mix stale HTML codec/rate labels into the updated table.
            rows = plugin.live_tiers
            huya_sdr_compat = {huya_tier_id(row) for row in rows if row.get('_sdr_compat')}
            platform_labels = {huya_tier_id(row): clean_text(row.get("sDisplayName"), 80)
                               for row in rows}
            huya_hevc["tiers"] = {huya_tier_id(row) for row in rows
                                  if int(row.get("iHEVCBitRate", -1)) > 0}
            # iBitRate is also an opaque enhanced-tier identifier (20100 is
            # NOT proof of 20.1 Mbps). For RPC tiers use media metadata instead.
            huya_tier_bitrates.clear()
        if not streams:
            return {
                "ok": False,
                "code": "offline_or_unavailable",
                "user_message": "直播间当前未开播，或暂时没有可用线路",
                "detail": f"{plugin_name} returned no streams",
            }

        # 斗鱼原画的 stream id 来自动态 bit，同一场相邻两次解析也可能变化。菜单点击
        # 会启动新一轮解析，因此先把上一轮旧 id 映射到本轮平台明确标出的原画 id；
        # 固定转码档仍按原 id 精确匹配，不改变对外 quality_id 结构。
        if kind == "douyu-live":
            preferred_quality = remap_douyu_preferred_quality(
                preferred_quality, streams, platform_labels, douyu_source_ids)

        candidates: list[dict[str, Any]] = []
        seen_urls: set[str] = set()
        quality_order = ordered_streams(plugin, streams, None, kind)
        ordered = ordered_streams(plugin, streams, preferred_quality, kind)
        origin_url = douyin_origin.get("url")
        if origin_url:
            origin_entry = ("origin", None)
            origin_rank = douyin_stream_rank(origin_url)
            quality_order = douyin_prefer_low_latency(
                quality_order, origin_entry, origin_rank)
            if preferred_quality == "origin":
                ordered = [origin_entry, *ordered]
            elif preferred_quality and ordered and ordered[0][0] == preferred_quality:
                # Explicit menu choices outrank the default quality/latency
                # policy, including FULL_HD1 and same-tier HLS selections.
                ordered = [ordered[0], origin_entry, *ordered[1:]]
            else:
                ordered = douyin_prefer_low_latency(
                    ordered, origin_entry, origin_rank)

        if kind == "bilibili-live":
            # 上限不得把某个编码整条挤出候选，否则菜单里会凭空少一种编码。
            max_candidates = bilibili_cover_codecs(ordered, max_candidates)

        # 虎牙页面只给档位名与标称码率，分辨率/帧率只有流里有（实测五个档位
        # 各不相同），所以在组标签之前先读一次。问的是改 HEVC 之前的 H.264
        # 地址；HEVC 升级后单独读取新流，不能复用 AVC 的分辨率帧率。整个探测
        # 并发且有界，读不到就只显示官方档位名，绝不猜也不借别的档。
        tier_params: dict[str, dict[str, Any]] = douyin_quality_params
        if kind == "huya-live":
            # An optional compatibility choice must not consume the existing
            # tiers' startup probe budget unless the user selects it.
            probe_order = (quality_order if preferred_quality in huya_sdr_compat else
                           [entry for entry in quality_order if entry[0] not in huya_sdr_compat])
            tier_params = live_tier_params(
                probe_order, canonical_url,
                timeout=min(1.5, max(0, timeout - (time.monotonic() - started))),
                same_tier_fallback=True)
            # 页面质量档位码率贴到对应档位，作为菜单里的稳定参考值首选。它用于说明
            # “这一档是什么”和同规格排序，不是实时实际码率/硬上限；原画档页面给 0 时
            # 再退回该流 onMetaData 的目标/参考值。
            for quality, rate in huya_tier_bitrates.items():
                if rate:
                    tier_params.setdefault(quality, {})["tier_bitrate"] = int(rate)
            # source 在 vMultiStreamInfo 里用 iBitRate=0 表身份，本身没有码率数字；
            # 房间级 gameLiveInfo.bitRate 才是平台给这一间最高源档的稳定参考。
            # 只在确实读到时覆盖 source 的码率参考，读不到保持原有 metadata 兜底。
            source_rate = huya_source_bitrate.get("value")
            if source_rate:
                tier_params.setdefault("source", {})["tier_bitrate"] = int(source_rate)
        elif kind == "douyu-live":
            # 斗鱼的 `multirates` 只带档位名与标称码率：分辨率、编码、帧率三样都只
            # 在流里（档位名自己写着 1080P60 / 480P30，但那只是标称，实测与真实值
            # 对不上），菜单要摆真实值就得逐档读一次流开头。与虎牙同一套探测，差别
            # 只在探谁：斗鱼地址用一次就废，探了播放那份就没得播（见
            # `douyu_probe_entries`），所以探的是另解析一份，`quality_order` 一次不读。
            tier_params = douyu_tier_params(
                plugin_class, session, resolved_url, canonical_url, kind,
                quality_order, platform_labels,
                min(2.5, max(0, timeout - (time.monotonic() - started))))

        quality_names = list(dict.fromkeys(item[0] for item in quality_order))
        # Compatibility is an explicit SDR choice, never a new silent fallback
        # for native HDR. Keep the full table for the menu; a selected compat
        # tier may retry its own CDNs, but must not switch to native HDR/2K.
        # Filter before ranking/interleaving so existing CDN order stays intact.
        if kind == "huya-live" and preferred_quality == HUYA_SDR_COMPAT_ID:
            if preferred_quality not in quality_names:
                return {
                    "ok": False,
                    "code": "preferred_quality_unavailable",
                    "user_message": "直播间当前没有返回所选清晰度，请重新选择",
                    "preferred_quality": preferred_quality,
                }
            ordered = [entry for entry in ordered if entry[0] == preferred_quality]
        elif huya_sdr_compat:
            ordered = [entry for entry in ordered if entry[0] not in huya_sdr_compat]

        # 播放默认档位在媒体事实拿齐之后再决定。菜单与起播现在共用“真实规格优先”
        # 的主原则：先看真实分辨率/FPS；同编码族同规格时才继续比较可靠视频码率，
        # source 只作最终平局项。用户点选的档位永远保持第一，同档 CDN 次序不动。
        ordered = rank_live_entries_by_actual_quality(
            ordered, kind, platform_labels, tier_params, preferred_quality,
            origin_url=origin_url, page_zero=huya_page_zero.get("value"),
            page_origins=douyu_origin_ids,
        )

        # 第一栏只留平台自己的档位词（`tier_word` 摘掉名字尾部的标称值）。同房间
        # 顶几档都叫「蓝光」时菜单里就是几行同名，靠分辨率 / 帧率 / 码率三栏区分：
        # 名字里的数字是套餐/档位标称，不是当前实时码率，摆回第一栏只会重复并误导。
        for quality, stream in ordered:
            if len(candidates) >= (max(2, max_candidates) if kind == "huya-live" else max_candidates):
                break
            if quality == "origin" and stream is None:
                stream_url = origin_url
                stream_type = "hls"
                stream_headers = {"User-Agent": USER_AGENT, "Referer": canonical_url}
            else:
                try:
                    stream_url = stream.to_url()
                except (TypeError, ValueError, AttributeError):
                    continue
                stream_type = _stream_type(stream)
                stream_headers = safe_headers(stream, canonical_url)
            if not isinstance(stream_url, str) or not stream_url.startswith(("https://", "http://")):
                continue
            if stream_url in seen_urls:
                continue
            seen_urls.add(stream_url)
            served_tier = None
            served_codec = None
            served_bitrate = None
            served_resolution = None
            served_eotf = None
            served_fps = None
            if kind == "douyin-live":
                # 一律按地址里的真实后缀标档。单条 hls_pull_url 有时只是标清
                # 档（`_sd`），也有房间的顶层线路实际是转码 `_uhd`；标签必须
                # 跟着地址走，替抖音改写档位只会让菜单和实际画出不一致。
                served_tier = douyin_tier_suffix(stream_url)
                # `uhd` 那一档的码率被接口用原画的动态值顶替后摘掉了（见
                # captured_douyin_stream_info）：这一档真正的数字只在流里，
                # 读一次 FLV 开头即可。读不到就仍然不显示——菜单少一个数字
                # 可以接受，贴一个别的档的数字不行。
                details = douyin_quality_params.get("full_hd1")
                if (served_tier == "uhd" and details is not None
                        and not details.get("bitrate")):
                    rate = douyin_flv_coderate(stream_url, stream_headers)
                    if rate:
                        details["bitrate"] = rate
            elif kind == "bilibili-live":
                # 档位取自媒体地址声明的 `qn`，菜单与实际播出的档位才会一致。
                served_tier, served_eotf, served_codec = bilibili_stream_identity(quality, stream)
                served_bitrate = bilibili_stream_bitrate(stream)
                served_resolution = bilibili_stream_resolution(stream)
                served_fps = getattr(stream, "bilibili_fps", None)
            # 「备用线路 N」按同一对 (档位, 编码) 的顺序数，不按全局序号：菜单里
            # 每对只留一条，用全局序号会出现「备用线路 2」却是该档唯一一条。
            label_index = len(candidates)
            if kind == "bilibili-live" and served_tier is not None:
                pair = (served_tier, served_eotf, served_codec)
                label_index = bilibili_pairs.get(pair, 0)
                bilibili_pairs[pair] = label_index + 1
            facts = quality_facts(
                clean_text(quality, 80) or "best", kind, label_index,
                platform_labels, tier_params, served_tier, served_codec,
                served_bitrate, served_resolution,
                served_protocol=stream_protocol(quality, stream_url),
                source_confirmed=live_source_confirmed(
                    kind, quality, served_tier, tier_params, huya_page_zero.get("value"),
                    douyu_origin_ids),
                served_hdr=eotf_label(served_eotf) if kind == "bilibili-live" else None,
                served_fps=served_fps)
            candidate: dict[str, Any] = {
                "quality_id": clean_text(quality, 80) or "best",
                "quality": render_label(facts, live=True),
                "type": stream_type,
                "url": stream_url,
                "headers": stream_headers,
            }
            summary = render_summary(facts)
            if summary:
                # 主菜单那一行只写「档位 · 分辨率 · 帧率」；完整的一行留给展开后的
                # 子项与状态信息。取不到时这一项不出现，Lua 侧退回完整标签。
                candidate["quality_summary"] = summary
            if kind in SOURCE_RENAME_KINDS:
                # 平台原始名与源流/转码身份一并交出去供日志与测试核对；显示层只在
                # 证据可靠时只通过右侧 hint/value 提示，不把“[转码]”粗暴塞进质量字符串。
                candidate["raw_label"] = facts.raw_label
                candidate["source_confirmed"] = facts.source
                candidate["transcode_confirmed"] = live_transcode_confirmed(
                    kind, str(candidate["quality_id"]), served_tier, tier_params,
                    platform_labels, huya_page_zero.get("value"), douyu_origin_ids)
            if kind == "bilibili-live" and served_tier is not None:
                # 菜单以「档位 + 编码」作为可切换标识，选中哪一档就向接口要哪一档。
                candidate["tier"] = served_tier
                candidate["qn"] = served_tier
                candidate["codec"] = served_codec
                candidate["eotf"] = served_eotf
                candidate["dynamic_range"] = eotf_label(served_eotf)
                candidate["color_metadata"] = getattr(stream, "bilibili_color_metadata", {})
                if served_fps:
                    candidate["fps"] = served_fps
                candidate["quality_id"] = bilibili_quality_id(served_tier, served_codec, served_eotf)
            candidates.append(candidate)

        if not candidates:
            return {
                "ok": False,
                "code": "no_direct_stream",
                "user_message": "已找到直播间，但没有得到播放器可直接打开的线路",
                "detail": f"{plugin_name} streams were not URL-translatable",
            }

        if kind == "huya-live":
            # HEVC probing deliberately follows candidates[0]: that is the user's
            # explicit choice when present, otherwise the real highest-quality
            # tier selected above.  Do not anchor this probe to platform `source`
            # identity; a higher-resolution 2K tier deserves the limited probe
            # budget when it is the stream we are actually about to play.
            # The probe remains bounded and always keeps a working H.264 fallback.
            deadline = min(started + max(0, timeout - .5), time.monotonic() + 3)
            candidates = prefer_huya_hevc(candidates, huya_hevc.get("tiers", set()),
                                          deadline, max_candidates)

        # 菜单展示用：每个清晰度标签对应的真实流地址档位。
        douyin_served: dict[str, str] = {}
        for candidate in candidates:
            quality_id = str(candidate.get("quality_id") or "")
            if not quality_id or quality_id in douyin_served:
                continue
            suffix = douyin_tier_suffix(candidate.get("url"))
            if suffix:
                douyin_served[quality_id] = suffix

        # 每条线路用什么容器投递：先从**完整档位表**预填，避免 max_candidates 截断后
        # 菜单仍有这一档、但因为它没进候选而丢掉 AVC/FLV/HLS 栏。随后再用真正进入
        # candidates 的地址覆盖：若首档经过 HEVC 升级/协议切换，菜单必须跟最终会播的
        # 那条一致。这里只解析 URL/流名，不额外连接媒体地址。
        served_protocols: dict[str, str] = {}
        for quality_id, stream in quality_order:
            url = origin_url if quality_id == "origin" and stream is None else _stream_url(stream)
            protocol = stream_protocol(quality_id, url)
            if quality_id and protocol and quality_id not in served_protocols:
                served_protocols[quality_id] = protocol
        if origin_url:
            served_protocols.setdefault("origin", stream_protocol("origin", origin_url) or "HLS")
        for candidate in candidates:
            quality_id = str(candidate.get("quality_id") or "")
            protocol = stream_protocol(quality_id, candidate.get("url"))
            if quality_id and protocol:
                served_protocols[quality_id] = protocol

        # 虎牙要标出这一行真正会播的编码：HEVC 探测成功后最高档的线路地址已被
        # `prefer_huya_hevc` 换成 `codec=265`，编码必须跟着地址走，不能停在探测前
        # 的 AVC。候选的「当前清晰度」提示与菜单共用同一个拼装函数，所以在探测之后
        # 重排一次候选标签，两处逐字一致。
        huya_served: dict[str, str] = {}
        huya_menu_params = dict(tier_params)
        if kind == "huya-live":
            # 与协议同理：先把完整虎牙档位的基础编码补齐，防止未进入有限候选数组
            # 的菜单行只剩“原画 · 1440p · 60 FPS · 8 Mbps”而缺 AVC / FLV。
            for quality_id, stream in quality_order:
                codec = huya_served_codec(_stream_url(stream))
                if quality_id and codec and quality_id not in huya_served:
                    huya_served[quality_id] = codec
            # 真正候选优先；HEVC 探测成功的首档会在这里把基础 AVC 覆盖成 HEVC。
            selected_tiers: set[str] = set()
            for candidate in candidates:
                quality_id = str(candidate.get("quality_id") or "")
                codec = huya_served_codec(candidate.get("url"))
                if quality_id and codec and quality_id not in selected_tiers:
                    huya_served[quality_id] = codec
                    selected_tiers.add(quality_id)
                    if "_huya_params" in candidate:
                        huya_menu_params[quality_id] = {
                            "tier_bitrate": tier_params.get(quality_id, {}).get("tier_bitrate"),
                            **candidate["_huya_params"],
                        }
            for index, candidate in enumerate(candidates):
                quality_id = str(candidate.get("quality_id") or "")
                candidate_params = tier_params
                if "_huya_params" in candidate:
                    candidate_params = {**tier_params, quality_id: {
                        "tier_bitrate": tier_params.get(quality_id, {}).get("tier_bitrate"),
                        **candidate.pop("_huya_params"),
                    }}
                facts = quality_facts(
                    quality_id, kind, index, platform_labels, candidate_params,
                    served_codec=huya_served_codec(candidate.get("url")),
                    served_protocol=stream_protocol(quality_id, candidate.get("url")),
                    source_confirmed=live_source_confirmed(
                        kind, quality_id, None, tier_params, huya_page_zero.get("value"),
                        douyu_origin_ids))
                candidate["quality"] = render_label(facts, live=True)
                summary = render_summary(facts)
                if summary:
                    candidate["quality_summary"] = summary
                else:
                    candidate.pop("quality_summary", None)
                candidate["raw_label"] = facts.raw_label
                candidate["source_confirmed"] = facts.source
                candidate["transcode_confirmed"] = live_transcode_confirmed(
                    kind, quality_id, None, tier_params, platform_labels,
                    huya_page_zero.get("value"), douyu_origin_ids)
            # 这里只重算 HEVC 探测后的标签，**绝不再按 UI 画质排序 candidates**。
            # 候选数组属于播放策略：起播档、同档 CDN fallback、协议/线路优先级都由
            # `ordered_streams` / `prefer_huya_hevc` 决定。菜单可以把 1440p 2K 摆在
            # 1080p 蓝光上面，但不能因此偷偷改变播放器默认先播哪条。

        def live_option(name: str, index: int) -> tuple[QualityFacts, dict[str, Any]]:
            """一个菜单项：与候选的「当前清晰度」提示共用同一份事实与同一处渲染。

            事实一并交出来，供 `fold_duplicate_options` 判「这一行和前面那行是不是
            同一个档位」——它比渲染结果更稳，不必去拆标签文本。
            """
            served_tier = douyin_served.get(name) if kind == "douyin-live" else None
            facts = quality_facts(
                name, kind, index, platform_labels,
                huya_menu_params if kind == "huya-live" else tier_params,
                served_tier=served_tier,
                served_codec=huya_served.get(name) if kind == "huya-live" else None,
                served_protocol=served_protocols.get(name),
                source_confirmed=live_source_confirmed(
                    kind, name, served_tier, tier_params, huya_page_zero.get("value"),
                    douyu_origin_ids))
            option: dict[str, Any] = {"id": name, "label": render_label(facts, live=True)}
            if kind in SOURCE_RENAME_KINDS:
                option["raw_label"] = facts.raw_label
                option["source_confirmed"] = facts.source
                transcode = live_transcode_confirmed(
                    kind, name, served_tier, tier_params, platform_labels,
                    huya_page_zero.get("value"), douyu_origin_ids)
                option["transcode_confirmed"] = transcode
                if transcode:
                    # 复用 uosc 原生右侧 hint/value 视觉：与“开启 / 关闭 / 自动”同层级，
                    # 不使用胶囊标签，避免辅助身份抢过左侧媒体规格。
                    option["hint"] = "转码"
            return facts, option

        def menu_options() -> list[dict[str, Any]]:
            """菜单项的交出顺序：先折叠重复档位，再按统一规则重排一次展示顺序。

            重排只作用于这份展示数组——切档按 `quality_id` 在候选里找线路，候选
            顺序、线路优先级与播放顺序都不看它。B 站直播的菜单由接口返回的档位
            顺序给出（每个「档位 + 编码」一行，构造上不会有重复行），本就不按平台
            名字的字符串排，这一处不重排。
            """
            if kind == "bilibili-live":
                return bilibili_quality_options(candidates)
            rows = [live_option(quality, index) for index, quality in enumerate(
                menu_quality_names(quality_names, kind, platform_labels))]
            options = fold_duplicate_options(rows, preferred_quality)
            # 折叠之后再排：留下哪条重复行、id 是什么，都与改动前逐字相同。
            facts_of = {str(option.get("id") or ""): facts for facts, option in rows}
            result = sort_menu_options(options, facts_of)
            return huya_menu_unknown_neighbors(result, facts_of) if kind == "huya-live" else result

        return {
            "ok": True,
            "platform": {
                "douyin-live": "douyin",
                "bilibili-live": "bilibili",
                "douyu-live": "douyu",
                "huya-live": "huya",
            }[kind],
            "content_type": "live",
            "canonical_url": canonical_url,
            "title": clean_text(plugin.get_title()) or page_title,
            "author": clean_text(plugin.get_author()),
            "resolver": "streamlink",
            "resolver_version": streamlink.__version__,
            # 虎牙/斗鱼/抖音的菜单不直接照抄平台线路权重：平台所谓“原画”不一定是
            # 实际最高分辨率。折叠后按真实规格统一重排（见 `menu_options`），与默认起播
            # 共用分辨率/FPS 优先的主原则；平台档位名与标称码率都不参与跨档高低判断。
            # B 站菜单按实际 qn/EOTF 稳定排列，当前选择只高亮，不跟候选优先级跳位。
            # `preferred_quality` 只在折叠时保住正在播的那一条（菜单要能标出「当前就是
            # 这一行」），不再影响顺序：当前档位只高亮，不置顶。
            "qualities": menu_options(),
            "candidates": candidates,
            # 解析器实际采用的目标档位。斗鱼原画的 id 就是接口给的动态码率，同一场
            # 直播相邻两次解析都会变（7764k → 7704k），`remap_douyu_preferred_quality`
            # 会把调用方传来的旧 id 映射到本轮的新 id。映射结果必须回给调用方：不然
            # 它只能拿点选时的旧 id 去逐字比对候选，一条都命不中，表现为「该档位当前
            # 没有可用线路」——而线路其实是好的。其它平台不漂移，这里原样回传。
            "preferred_quality": preferred_quality,
        }
    except NoPluginError as exc:
        return {
            "ok": False,
            "code": "resolver_mismatch",
            "user_message": "该链接暂时无法由内置直播解析器识别",
            "detail": sanitize_detail(exc) or "no matching Streamlink plugin",
        }
    except NoStreamsError as exc:
        return {
            "ok": False,
            "code": "offline_or_unavailable",
            "user_message": "直播间当前未开播，或暂时没有可用线路",
            "detail": sanitize_detail(exc) or "plugin reported no streams",
        }
    except (PluginError, OSError, ValueError) as exc:
        return {
            "ok": False,
            "code": "resolve_failed",
            "user_message": "直播解析失败，请检查网络后重试",
            "detail": sanitize_detail(exc) or exc.__class__.__name__,
        }
    except Exception as exc:  # Keep the player-facing process bounded and machine-readable.
        return {
            "ok": False,
            "code": "unexpected_error",
            "user_message": "直播解析器遇到异常，请稍后重试",
            "detail": sanitize_detail(exc) or exc.__class__.__name__,
        }


def default_plugin_dirs() -> str:
    """Sideloaded Streamlink plugins, kept beside this resolver."""
    return os.path.join(os.path.dirname(os.path.abspath(__file__)), "plugins")


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("--url", required=True)
    parser.add_argument("--kind", required=True, choices=sorted(KINDS))
    parser.add_argument("--timeout", type=float, default=15.0)
    parser.add_argument("--max-candidates", type=int, default=4)
    parser.add_argument("--quality-id")
    parser.add_argument("--cookie-file")
    parser.add_argument("--plugin-dirs", default=default_plugin_dirs())
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    timeout = min(max(args.timeout, 3.0), 30.0)
    max_candidates = min(max(args.max_candidates, 1), 6)
    return emit(resolve(args.url, args.kind, timeout, max_candidates,
                        args.quality_id, args.cookie_file, args.plugin_dirs))


if __name__ == "__main__":
    raise SystemExit(main())
