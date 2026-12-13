"""Resolve an allowlisted Bilibili webpage to an mpv-friendly descriptor."""

from __future__ import annotations

import argparse
import copy
import hashlib
from concurrent.futures import ThreadPoolExecutor
from http.cookiejar import MozillaCookieJar
import json
import os
from pathlib import Path
import re
import struct
import sys
import time
from typing import Any
from urllib.parse import urlsplit, urlunsplit
from urllib.parse import parse_qs, urlencode

import requests
import yt_dlp
from yt_dlp.utils import DownloadError
from yt_dlp.version import __version__ as YT_DLP_VERSION

# 同目录的共享展示层：解析器只负责交事实，怎么写给用户看由 quality_display 统一决定。
# 脚本由播放器以绝对路径直接执行、测试用 importlib 加载，两种方式都要能找到同级模块，
# 所以显式把脚本所在目录放进 sys.path（与 douyin_live_danmaku.py 同一做法）。
sys.path.insert(0, str(Path(__file__).resolve().parent))
from bilibili_subtitles import configure_subtitles, descriptor_subtitles, descriptor_status  # noqa: E402
from bilibili_live_variants import (  # noqa: E402
    codec_eotf,
    codec_metadata,
    eotf_label,
    is_protected_codec,
    live_room_token,
    match_quality_id,
    quality_choice,
    quality_id as live_variant_id,
)
from quality_display import (  # noqa: E402 - 必须在 sys.path 就位之后
    BITRATE_DECLARED,
    BITRATE_MEASURED,
    PROTOCOL_DASH,
    QualityFacts,
    format_bitrate,
    fps_text,
    protocol_of,
    render_label,
    render_summary,
    resolution_text,
)


KINDS = {"bilibili-video", "bilibili-short", "bilibili-live"}
ALLOWED_HEADERS = {"user-agent", "referer", "origin"}
BILIBILI_HOSTS = {"bilibili.com", "www.bilibili.com", "m.bilibili.com"}
LIVE_API_ROOT = "https://api.live.bilibili.com"
BILIBILI_API_ROOT = "https://api.bilibili.com"
SMARTBOX_FNVAL = 85968
# The Smartbox API accepts a normal desktop browser UA, but some of the VVC
# CDN nodes reject that full Chrome UA for the media request itself. A short,
# stable UA is accepted by both the commercial and origin CDN paths and keeps
# the API/client identity separate from the byte-stream request.
VVC_MEDIA_USER_AGENT = "Mozilla/5.0"
# 同档位的另两种编码，按实测码率从高到低排在 AVC 之后。两者都仍解析成候选——
# AVC 那条挂了能顶上——但只有 AV1 会进菜单，且只跟最高档，见 ``live_quality_options``。
LIVE_ALTERNATE_CODECS = ("hevc", "av1")
LIVE_QN_LABELS = {
    30000: "杜比",
    20000: "4K",
    15000: "2K",
    10000: "原画",
    400: "蓝光",
    250: "超清",
    150: "高清",
    80: "流畅",
}
# 菜单不列 720p 以下的档位。B 站直播的档位号是一套平台固定的阶梯：80 流畅、
# 150 高清(480p)、250 超清(720p)、400 蓝光(1080p)、10000 原画……低于 720p 的
# 行没人会选，摆着只是让菜单多一行、还要多占一次 uosc 的宽度。档位号是权威的
# 判断依据，比从档位名里猜分辨率可靠。线路本身不删：低档候选照常留在候选里，
# 高档线路挂了仍然能顶上。
LIVE_MENU_MIN_QN = 250
# 直播流永远不结束，探针只能读固定字节后断开。onMetaData 是 FLV 的第一个 tag，
# 8 KiB 足够覆盖它和它前面的文件头。
FLV_PROBE_BYTES = 8192
# 单条探针的预算。慢边缘节点实测 0.1–1.4 秒，超过就当作这一档没有帧率信息。
FLV_PROBE_TIMEOUT = 3.0
_ANY_LIVE_EOTF = object()

# Bilibili WBI mixin key permutation. Only used by the optional VOD metadata
# request that reads support_formats.need_vip; playback still comes from yt-dlp.
# The metadata is account-agnostic: whatever cookie file this resolver receives
# is loaded into the request, so different users/accounts use the same code path.
# Explicit need_vip=true/false wins; stable qn fallback is used only when that
# quality has no explicit entitlement fact or the metadata request is unavailable.
WBI_MIXIN_KEY_ENC_TAB = (
    46, 47, 18, 2, 53, 8, 23, 32, 15, 50, 10, 31, 58, 3, 45, 35,
    27, 43, 5, 49, 33, 9, 42, 19, 29, 28, 14, 39, 12, 38, 41, 13,
    37, 48, 7, 16, 24, 55, 40, 61, 26, 17, 0, 1, 60, 51, 30, 4,
    22, 25, 54, 21, 56, 59, 6, 63, 57, 62, 11, 36, 20, 34, 44, 52,
)

# Bilibili's stable VOD quality ids whose entitlement is Big Member.  This is
# a quality-id fact, not a resolution/HDR/FPS guess: 112/116/120/125/126/127
# are the platform's 1080P+/1080P60/4K/HDR/DV/8K member tiers.  The playurl
# response remains the primary source; this set is the bounded fallback when
# anti-bot/WBI/cookie state makes ``support_formats.need_vip`` unavailable.
# It only decorates candidates that actually exist, never manufactures a tier
# and never participates in ranking, selection or fallback.
BILIBILI_VIP_QNS = frozenset({112, 116, 120, 125, 126, 127})

# Bilibili DASH metadata can expose encoder crop/padding dimensions a couple of
# pixels away from the presentation raster (for example 3842x2160 or
# 1920x1078).  Treat only an extremely small ±2 px delta around canonical
# 16:9 rasters as display-equivalent; genuinely cropped/cinematic aspect ratios
# stay exact.  This is deliberately VOD-local so live/other-platform facts are
# not silently normalized.
BILIBILI_NEAR_STANDARD_RASTERS = (
    (3840, 2160),
    (2560, 1440),
    (1920, 1080),
    (1600, 900),
    (1280, 720),
    (960, 540),
    (854, 480),
    (852, 480),
    (640, 360),
)
BILIBILI_RASTER_TOLERANCE_PX = 2


def emit(payload: dict[str, Any]) -> int:
    # The Windows embeddable runtime inherits the active ANSI code page
    # (usually GBK on Chinese systems), while mpv subprocess output is UTF-8.
    # Write bytes explicitly so titles and quality labels never depend on the
    # machine locale.
    output = json.dumps(payload, ensure_ascii=False, separators=(",", ":")) + "\n"
    sys.stdout.buffer.write(output.encode("utf-8"))
    sys.stdout.buffer.flush()
    return 0 if payload.get("ok") else 2


def clean_text(value: Any, limit: int = 300) -> str | None:
    if value is None:
        return None
    value = " ".join(str(value).replace("\x00", "").split())
    return value[:limit] or None


def bilibili_vod_chapters(info: dict[str, Any], webpage_url: str) -> list[dict[str, Any]] | None:
    """Return yt-dlp's per-cid chapters for an ordinary /video/ page.

    yt-dlp already fetched them for the current cid while extracting the same
    page, so this adds no Bilibili API request of its own. PGC/bangumi, live
    and non-video pages are deliberately left without chapters: their pages
    are not part of the ordinary-BV chapter feature.
    """
    try:
        page_path = urlsplit(webpage_url).path
    except ValueError:
        return None
    if not page_path.startswith("/video/"):
        return None
    raw = info.get("chapters")
    if not isinstance(raw, list):
        return None
    duration = info.get("duration")
    duration = float(duration) if isinstance(duration, (int, float)) else None
    seen: set[tuple[float, str]] = set()
    chapters: list[dict[str, Any]] = []
    for item in raw:
        if not isinstance(item, dict):
            continue
        title = clean_text(item.get("title"), 120)
        start = item.get("start_time")
        if not title or isinstance(start, bool) or not isinstance(start, (int, float)):
            continue
        start = float(start)
        if start < 0 or (duration is not None and start > duration + 0.5):
            continue
        key = (round(start, 3), title)
        if key in seen:
            continue
        seen.add(key)
        chapters.append({"time": round(start, 3), "title": title})
        if len(chapters) >= 200:
            break
    chapters.sort(key=lambda chapter: chapter["time"])
    return chapters or None


def redact_url(value: str) -> str:
    try:
        parts = urlsplit(value)
        return urlunsplit((parts.scheme, parts.netloc, parts.path, "", ""))
    except ValueError:
        return "<redacted-url>"


# `format_bitrate` 随统一展示层搬到同目录的 quality_display.py：码率栏怎么写是菜单
# 的事，五个平台共用一份实现，这里不再留副本（名字由上面的 import 提供，调用点不变）。


def sanitize_detail(value: Any) -> str:
    text = clean_text(value, 800) or ""
    text = re.sub(
        r"(?i)(cookie|authorization|token|sign|auth|session|sessdata)\s*[:=]\s*[^\s,;]+",
        r"\1=<redacted>",
        text,
    )
    text = re.sub(r"https?://[^\s\]\[\"']+", lambda m: redact_url(m.group(0)), text)
    return text[:800]


def loopback_http_proxy(url: str) -> str | None:
    """Return a credential-free local proxy used by the current request stack.

    Bilibili VVC CDN signatures include the requesting public IP.  On Windows,
    ``requests`` also discovers WinINET proxies from the registry, while mpv's
    libcurl does not.  Passing only a loopback proxy to mpv keeps both requests
    on the same egress without exposing or inheriting remote proxy credentials.
    """
    proxies = requests.utils.get_environ_proxies(url)
    proxy = proxies.get("https") or proxies.get("http")
    if not isinstance(proxy, str) or not proxy:
        return None
    if "://" not in proxy:
        proxy = "http://" + proxy
    try:
        parts = urlsplit(proxy)
        port = parts.port
    except ValueError:
        return None
    if parts.scheme.lower() not in {"http", "https"} \
            or (parts.hostname or "").lower() not in {"127.0.0.1", "localhost", "::1"} \
            or parts.username or parts.password or port is None:
        return None
    host = f"[{parts.hostname}]" if ":" in (parts.hostname or "") else parts.hostname
    return f"{parts.scheme.lower()}://{host}:{port}"


def validate_url(url: str, kind: str) -> tuple[str | None, str | None]:
    try:
        parts = urlsplit(url.strip())
        port = parts.port
    except ValueError:
        return None, "链接格式不正确"
    if parts.scheme.lower() not in {"http", "https"} or parts.username or parts.password:
        return None, "只支持普通 HTTPS/HTTP 网页链接"
    if port not in {None, 80, 443}:
        return None, "B站网页链接使用了不支持的端口"

    host = (parts.hostname or "").lower().rstrip(".")
    path = parts.path or "/"
    if kind == "bilibili-short":
        if host != "b23.tv" or path == "/":
            return None, "当前链接不是有效的 b23.tv 短链接"
    elif kind == "bilibili-live":
        if host != "live.bilibili.com" or live_room_token(url) is None:
            return None, "当前链接不是有效的 B 站直播间"
    else:
        is_video = bool(re.match(r"^/video/(?:[Bb][Vv][A-Za-z0-9]+|[Aa][Vv]\d+)", path))
        is_bangumi = bool(re.match(r"^/bangumi/play/(?:ep|ss|md)\d+", path, re.IGNORECASE))
        if host not in BILIBILI_HOSTS or not (is_video or is_bangumi):
            return None, "当前链接不是受支持的 B 站视频页面"
    return urlunsplit((parts.scheme.lower(), parts.netloc.lower(), path, parts.query, "")), None


def safe_headers(*sources: Any) -> dict[str, str]:
    result: dict[str, str] = {}
    for source in sources:
        if not isinstance(source, dict):
            continue
        for key, value in source.items():
            if str(key).lower() in ALLOWED_HEADERS and value:
                result[str(key)] = clean_text(value, 512) or ""
    return result


def unwrap_info(info: dict[str, Any]) -> dict[str, Any]:
    entries = info.get("entries")
    if info.get("_type") in {"playlist", "multi_video"} and entries:
        for entry in entries:
            if isinstance(entry, dict) and (entry.get("url") or entry.get("requested_formats")):
                return entry
    return info


def stream_type(item: dict[str, Any]) -> str:
    protocol = str(item.get("protocol") or "")
    if "m3u8" in protocol:
        return "hls"
    if "dash" in protocol:
        return "dash"
    return str(item.get("ext") or protocol or "http")[:40]


def has_video(item: dict[str, Any]) -> bool:
    return item.get("vcodec") not in {None, "none"}


def has_audio(item: dict[str, Any]) -> bool:
    return item.get("acodec") not in {None, "none"}


def video_bitrate_info(item: dict[str, Any]) -> tuple[int, str | None]:
    """返回 B 站点播“视频本身”的码率与来源。

    ``vbr`` 直接代表视频轨时优先使用；没有 vbr 时，视频独立轨的 ``tbr`` 可作为
    视频参考。若格式同时带音频，``tbr`` 往往是音视频总码率：只有同时拿到 ``abr``
    才用 ``tbr - abr`` 估算视频部分并以 ``≈`` 展示；否则宁可省略，避免把总码率
    写成视频码率。
    """
    def number(value: Any) -> float:
        try:
            return float(value or 0)
        except (TypeError, ValueError):
            return 0.0

    vbr = number(item.get("vbr"))
    if vbr > 0:
        return int(round(vbr * 1000)), BITRATE_DECLARED

    tbr = number(item.get("tbr"))
    if tbr <= 0:
        return 0, None
    if not has_audio(item):
        return int(round(tbr * 1000)), BITRATE_DECLARED

    abr = number(item.get("abr"))
    if abr > 0 and tbr > abr:
        return int(round((tbr - abr) * 1000)), BITRATE_MEASURED
    return 0, None


def video_bitrate(item: dict[str, Any]) -> int:
    """只返回可用于点播同档比较的可靠视频码率；不可靠时为 0。"""
    return video_bitrate_info(item)[0]


def codec_label(item: dict[str, Any]) -> str:
    codec = str(item.get("vcodec") or "").lower()
    if codec.startswith(("vvi1", "vvc", "h266")):
        return "VVC"
    if codec.startswith(("av01", "av1")):
        return "AV1"
    if codec.startswith(("dvh1", "dvhe")):
        return "Dolby Vision"
    if codec.startswith(("hev1", "hvc1", "hevc", "h265")):
        return "HEVC"
    if codec.startswith(("avc1", "h264")):
        return "AVC"
    return codec.split(".", 1)[0].upper()[:16]


def bilibili_vod_protocol(item: dict[str, Any]) -> str | None:
    """识别 B 站**点播**视频轨的投递形态。

    yt-dlp 对 B 站 DASH video 直接给 ``.m4s``/``video/mp4`` 轨 URL，``protocol``
    很多时候只是 ``https``，如果只走通用 ``protocol_of`` 就会把菜单最后的 DASH
    丢掉。这里仅在证据明确时补 DASH：

    - yt-dlp 已明确给 ``http_dash_segments`` / ``dash``；
    - URL 本身是 ``.m4s``；
    - Smartbox VVC 轨；
    - B 站标准 DASH video-only 轨：``acodec=none`` + 数字 qn/format id + MP4/M4S。

    老的 durl/progressive 条目不会因为“没有音频”就被猜成 DASH。
    """
    protocol = protocol_of(item.get("protocol"))
    if protocol:
        return protocol
    if item.get("_uperfic_vvc"):
        return PROTOCOL_DASH

    url = str(item.get("url") or "")
    try:
        path = urlsplit(url).path.lower()
    except ValueError:
        path = ""
    if path.endswith(".m4s"):
        return PROTOCOL_DASH

    format_id = str(item.get("format_id") or item.get("quality") or "")
    ext = str(item.get("ext") or "").lower()
    acodec = str(item.get("acodec") or "").lower()
    if acodec == "none" and format_id.isdigit() and ext in {"mp4", "m4s"}:
        return PROTOCOL_DASH
    return None


def bilibili_vod_dynamic_range(item: dict[str, Any]) -> str | None:
    """返回 B 站点播轨的动态范围展示值。

    yt-dlp 的 Bilibili extractor 对 qn 126/125 显式映射为 DV/HDR10；普通 DASH
    视频的 ``dynamic_range=None`` 按 yt-dlp 字段语义就是 SDR。只在已经确认这是 B 站
    DASH video 轨时把缺省写成 SDR，避免把任意缺字段条目武断标成 SDR。
    """
    raw = str(item.get("dynamic_range") or "").strip().upper().replace(" ", "")
    aliases = {
        "DV": "DV",
        "DOLBYVISION": "DV",
        "HDR10": "HDR10",
        "HDR10+": "HDR10+",
        "HDR10PLUS": "HDR10+",
        "HLG": "HLG",
        "SDR": "SDR",
    }
    if raw in aliases:
        return aliases[raw]

    try:
        qn = int(item.get("quality") or item.get("format_id") or 0)
    except (TypeError, ValueError):
        qn = 0
    if qn == 126:
        return "DV"
    if qn == 125:
        return "HDR10"

    if codec_label(item) == "Dolby Vision":
        return "DV"
    if bilibili_vod_protocol(item) == PROTOCOL_DASH:
        return "SDR"
    return None


def quality_id_of(item: dict[str, Any]) -> str:
    """点播档位的菜单 id。**只**决定切档命中，与显示文案再无关系。

    Bilibili video quality IDs are stable across codecs.  Prefer them so a
    menu choice remains valid when a short-lived CDN URL is refreshed.
    """
    format_id = str(item.get("format_id") or "")
    height = int(item.get("height") or 0)
    fps = float(item.get("fps") or 0)
    dynamic_range = bilibili_vod_dynamic_range(item) or "unknown"

    propagated_qn = bilibili_qn_of(item)
    if item.get("_uperfic_vvc"):
        return f"qn:{propagated_qn or format_id}:codec:vvc"
    if propagated_qn is not None:
        return f"qn:{propagated_qn}"
    return f"h:{height}:f:{round(fps, 3)}:dr:{dynamic_range}"


def bilibili_vod_resolution(width: Any, height: Any) -> str | None:
    """Return a clean VOD presentation resolution without hiding real crops.

    Bilibili/yt-dlp occasionally reports codec crop or padding values such as
    3842x2160 and 1920x1078 for otherwise standard 16:9 presentation tiers.
    Only a ±2 px match on *both* axes is canonicalized; 1920x816, 1440x1080,
    portrait video and other real non-standard rasters remain untouched.
    """
    try:
        wide = int(round(float(width or 0)))
        high = int(round(float(height or 0)))
    except (TypeError, ValueError):
        wide = high = 0
    if wide <= 0 or high <= 0:
        return None
    for standard_w, standard_h in BILIBILI_NEAR_STANDARD_RASTERS:
        if abs(wide - standard_w) <= BILIBILI_RASTER_TOLERANCE_PX \
                and abs(high - standard_h) <= BILIBILI_RASTER_TOLERANCE_PX:
            return resolution_text(standard_w, standard_h)
    return resolution_text(wide, high)


def quality_facts_of(item: dict[str, Any]) -> QualityFacts:
    """点播这一档的展示事实：与直播、YouTube 同一口径
    （``档位 · 分辨率 · 编码 · HDR · 帧率 · 码率 · 协议``）。

    分辨率优先用接口给的宽高写成 ``1920×1080``；只有高度时退回 ``1080p``——那是
    B 站自己的档位写法，不按 16:9 反推宽度。**点播所有可靠 FPS 都显示**：24/25/30
    同样是媒体规格，不能因为常见就从完整清晰度菜单里隐藏；NTSC 小数由统一展示层
    归一。码率优先取视频轨 ``vbr``；没有 vbr 时只对视频独立轨使用 ``tbr``，muxed
    格式只有能用 ``tbr - abr`` 分离出视频部分时才展示（并标 ``≈``），否则省略。

    动态范围与直播分开：B 站点播把 SDR/HDR10/DV 作为完整媒体规格显示。yt-dlp 对
    Bilibili DASH 普通轨用 ``dynamic_range=None`` 表示 SDR，对 qn 125/126 映射 HDR10/DV；
    本函数只在已确认 DASH video 时把缺省补成 SDR，不对未知条目瞎猜。DASH video 在
    yt-dlp 里常表现为 https 的单条 .m4s 直链，因此协议由 ``bilibili_vod_protocol``
    按来源识别，不依赖 URL 的 scheme。

    档位词只在名字里带不出分辨率的那几档出现（「原画」「杜比视界」这种），有分辨率
    的行不套用平台档位名（老线路上有「4K 超清」「1080P 高清」）：档位名的大小写和
    写法都不受我们控制，混在一个菜单里会一行一个样。
    """
    height = int(item.get("height") or 0)
    fps = float(item.get("fps") or 0)
    note = clean_text(item.get("format_note"), 80)

    tier = None
    resolution = bilibili_vod_resolution(item.get("width"), height) \
        or (f"{height}p" if height else None)
    if not resolution:
        tier = note if note and not note.isdigit() else "原画 / 最高可用"
    hdr = bilibili_vod_dynamic_range(item)
    codec = codec_label(item)
    # DV 本质仍由 HEVC 视频编码承载；菜单已有独立动态范围列时写成 ``HEVC · DV``
    # 比 ``Dolby Vision · DV`` 更像一组真正的媒体规格，也避免语义重复。
    if codec == "Dolby Vision" and hdr == "DV":
        codec = "HEVC"
    if codec and codec.lower() in " · ".join(
            value for value in (tier, resolution, hdr) if value).lower():
        codec = None
    bitrate, bitrate_kind = video_bitrate_info(item)
    protocol = bilibili_vod_protocol(item)
    return QualityFacts(
        tier=tier,
        resolution=resolution,
        codec=codec,
        hdr=hdr,
        fps=fps if fps > 0 else None,
        bitrate=bitrate if bitrate > 0 else None,
        bitrate_kind=bitrate_kind,
        protocol=protocol,
    )


def quality_label_of(item: dict[str, Any]) -> str:
    """点播菜单行的完整文案（点播照旧显示 HDR 栏，只有直播菜单不写）。"""
    return render_label(quality_facts_of(item))


def live_api_json(
    session: requests.Session,
    path: str,
    timeout: float,
    params: dict[str, Any],
) -> dict[str, Any]:
    response = session.get(LIVE_API_ROOT + path, params=params, timeout=timeout)
    try:
        response.raise_for_status()
        payload = response.json()
    finally:
        response.close()
    if not isinstance(payload, dict) or payload.get("code") != 0:
        raise ValueError("Bilibili live API returned an unsuccessful response")
    data = payload.get("data")
    if not isinstance(data, dict):
        raise ValueError("Bilibili live API returned no data")
    return data


def load_netscape_cookies(session: requests.Session, cookie_file: str | None) -> None:
    if not cookie_file or not os.path.isfile(cookie_file):
        return
    try:
        jar = MozillaCookieJar(cookie_file)
        jar.load(ignore_discard=True, ignore_expires=True)
        session.cookies.update(jar)
    except (OSError, ValueError):
        # Cookies are optional. A malformed personal file must not remove the
        # anonymous quality path or expose its contents in diagnostics.
        return


def live_play_params(room_id: int, qn: int) -> dict[str, Any]:
    return {
        "room_id": room_id,
        "protocol": "0,1",
        "format": "0,1,2",
        "codec": "0,1,2",
        "qn": qn,
        "platform": "web",
        "ptype": "8",
        "eotf": "0,1,2",
        "dolby": "5",
    }


def live_playurl(data: dict[str, Any]) -> dict[str, Any]:
    playurl_info = data.get("playurl_info")
    if not isinstance(playurl_info, dict):
        return {}
    playurl = playurl_info.get("playurl")
    return playurl if isinstance(playurl, dict) else {}


def split_quality_title(description: str | None, qn: int) -> tuple[str, str]:
    """把接口的「1080P 原画」拆成菜单要的两列：(档位, 分辨率)。

    分辨率和档位名在接口标签里是黏在一起的，菜单要分成两列（``原画 · 1080p``）。
    没有分辨率前缀的档位（4K、2K、杜比）原样当档位名，分辨率留空。
    """
    text = clean_text(description) or LIVE_QN_LABELS.get(qn) or f"直播画质 {qn}"
    head, separator, tail = text.partition(" ")
    if separator and tail:
        if re.fullmatch(r"\d+p", head, re.IGNORECASE):
            return tail, head.lower()
        if re.fullmatch(r"\d+[kK]", head):
            return tail, head.upper()
    return text, ""


def live_codec_dimensions(codec: dict[str, Any]) -> tuple[Any, Any]:
    """接口 ``media_info`` 里的真实宽高（实测每档每编码都带，v1 httpstream 没有）。

    只把接口给的数字原样传出去，缺失就是 ``None``——标签层据此退回「只有高度」
    的平台写法，绝不按 16:9 反推另一维。
    """
    media_info = codec.get("media_info")
    if not isinstance(media_info, dict):
        return None, None
    return media_info.get("width"), media_info.get("height")


def live_fps_value(frame_rate: float | None) -> float | None:
    """把 B 站探针拿到的可靠帧率交给统一展示层；无效值返回 None。

    不再只允许 30/60：25/50/29.97 等只要确实来自流 metadata，就是有效事实。
    是否把 29.97 写成 30 等标准化行为统一由 ``quality_display.normalize_fps`` 决定。
    """
    try:
        value = float(frame_rate) if frame_rate is not None else 0.0
    except (TypeError, ValueError):
        return None
    return value if value > 0 else None


def live_fps_label(frame_rate: float | None) -> str | None:
    """帧率列的文字；不摆的帧率返回 None。

    走统一展示层的 ``fps_text``：标准化与写法都只有一处（本函数曾经自己
    ``f"{value:.0f}"``，会把 25.4 这类非标准小数四舍五入成一个看起来精确的值）。
    """
    value = live_fps_value(frame_rate)
    return fps_text(value) if value else None


def live_stream_facts(
    description: str | None,
    qn: int,
    codec_label: str | None,
    bitrate: int,
    frame_rate: float | None = None,
    width: Any = None,
    height: Any = None,
    protocol: str | None = None,
    hdr: str | None = None,
) -> QualityFacts:
    """这一档直播的展示事实：``原画 · 1920×1080 · AVC · 60 FPS · 5.1 Mbps · FLV``。

    接口没给的字段整段省略（码率读不到就不写），不做占位，
    免得菜单里出现空列。

    分辨率优先用接口 ``media_info`` 里的真实宽高（宽高都在才写 ``1920×1080``）；
    拿不到宽时退回接口标签里那一截只有高度的写法（``1080P 原画`` → ``1080p``）——
    那是档位名的附属信息，不是权威分辨率，所以只在没有精确值时使用。

    码率来自接口 ``realtime_avg_bw``（该档该编码自己的实时平均带宽字段，见
    ``plugins/bilibili.py`` 的单位说明），按估算/测量值展示为 ``≈``，不伪装成精确
    固定码率；协议取接口的 ``protocol_name``（``http_hls`` /
    ``http_stream``），在这里统一归一成词表里的写法——它既是调用方传进来的平台
    原名，也可能已经是归一后的词，``protocol_of`` 对两者都成立。
    """
    # Platform marketing text is not source color evidence. EOTF supplies the
    # HDR column; strip its duplicate words (including the unwanted PQ suffix).
    if description:
        description = re.sub(r"[（(]\s*PQ\s*[）)]|HDR(?:10\+?|\s*Vivid)?|HLG",
                             "", description, flags=re.I).strip(" /·-")
    tier, resolution = split_quality_title(description, qn)
    resolution = resolution_text(width, height) or resolution
    if codec_label and codec_label.lower() in tier.lower():
        codec_label = None
    return QualityFacts(
        tier=tier,
        resolution=resolution,
        codec=codec_label,
        hdr=hdr,
        fps=live_fps_value(frame_rate),
        bitrate=bitrate if bitrate > 0 else None,
        bitrate_kind=BITRATE_MEASURED if bitrate > 0 else None,
        protocol=protocol_of(protocol),
        normalize_live_label=True,
    )


def live_stream_label(
    description: str | None,
    qn: int,
    codec_label: str | None,
    bitrate: int,
    frame_rate: float | None = None,
    width: Any = None,
    height: Any = None,
    protocol: str | None = None,
    hdr: str | None = None,
) -> str:
    """菜单和候选共用的直播文案，HDR 类型不暴露内部 EOTF 缩写。"""
    return render_label(live_stream_facts(
        description, qn, codec_label, bitrate, frame_rate, width, height,
        protocol, hdr), live=True)


def _amf0_read(data: bytes, index: int) -> tuple[Any, int]:
    """AMF0 读取，只认 onMetaData 会用到的类型。

    遇到不认识的类型抛 ValueError，由 ``flv_meta_frame_rate`` 兜住——接口给的
    是一段结构没有保证的二进制，读不动就当没有，不值得为它写全 AMF0。
    """
    marker = data[index]
    index += 1
    if marker == 0x00:  # number
        return struct.unpack(">d", data[index:index + 8])[0], index + 8
    if marker == 0x01:  # boolean
        return bool(data[index]), index + 1
    if marker == 0x02:  # string
        length = struct.unpack(">H", data[index:index + 2])[0]
        index += 2
        return data[index:index + length].decode("utf-8", "replace"), index + length
    if marker in (0x03, 0x08):  # object / ECMA array
        if marker == 0x08:
            index += 4  # 关联数组先有一个 4 字节计数，之后才是键值对
        out: dict[str, Any] = {}
        while index + 2 < len(data):
            if data[index:index + 3] == b"\x00\x00\x09":  # 对象结束标记
                return out, index + 3
            length = struct.unpack(">H", data[index:index + 2])[0]
            index += 2
            key = data[index:index + length].decode("utf-8", "replace")
            index += length
            out[key], index = _amf0_read(data, index)
        return out, len(data)
    if marker in (0x05, 0x06):  # null / undefined
        return None, index
    raise ValueError(f"AMF0 type 0x{marker:02x}")


def flv_meta_frame_rate(blob: bytes) -> float | None:
    """从 FLV 头部第一个 tag 的 onMetaData 里读编码器声明的帧率。

    直播接口自己不给帧率数字（``g_qn_desc`` 只有宽高和码率，最高档只有一个
    「高帧率」布尔标记），带数字的是写在流里的元数据。布局：9 字节文件头 +
    4 字节 PreviousTagSize0 + 11 字节 tag 头 = 24，正好是 onMetaData 的正文。
    """
    if len(blob) < 24 or blob[:3] != b"FLV" or blob[13] & 0x1F != 18:
        return None
    size = int.from_bytes(blob[14:17], "big")
    body = blob[24:24 + size]
    try:
        _name, index = _amf0_read(body, 0)
        meta, _index = _amf0_read(body, index)
    except (ValueError, IndexError, struct.error):
        return None
    if not isinstance(meta, dict):
        return None
    for key in ("fps", "framerate"):
        try:
            value = float(meta.get(key))
        except (TypeError, ValueError):
            continue
        if value > 0:
            return value
    return None


def probe_flv_frame_rate(
    url: str,
    headers: dict[str, str],
    cookie_file: str | None,
    timeout: float,
) -> float | None:
    """探一条 FLV 头的帧率。用独立的 Session：这一批是并发跑的，不共用连接池。"""
    try:
        with requests.Session() as probe:
            probe.headers.update(headers)
            load_netscape_cookies(probe, cookie_file)
            response = probe.get(url, timeout=timeout, stream=True)
            try:
                # 直播流不会结束，只能读固定字节后断开，不能等 content/EOF。
                blob = response.raw.read(FLV_PROBE_BYTES, decode_content=True) or b""
            finally:
                response.close()
    except (requests.RequestException, OSError, ValueError):
        return None
    return flv_meta_frame_rate(blob)


def live_frame_rates(
    urls: dict[Any, str],
    headers: dict[str, str],
    cookie_file: str | None,
    timeout: float,
) -> dict[Any, float]:
    """并发探每档的帧率；探不到的档位少一个字段，不影响菜单能不能用。

    每条探针自带超时上限，整批最多等 ``FLV_PROBE_TIMEOUT``，不会吃掉 resolver
    那十几秒的预算。
    """
    if not urls or timeout <= 0:
        return {}
    budget = min(FLV_PROBE_TIMEOUT, timeout)
    rates: dict[Any, float] = {}
    with ThreadPoolExecutor(max_workers=min(8, len(urls))) as pool:
        futures = [
            (pool.submit(probe_flv_frame_rate, url, headers, cookie_file, budget), qn)
            for qn, url in urls.items()
        ]
        for future, qn in futures:
            try:
                frame_rate = future.result()
            except Exception:  # noqa: BLE001 探针出问题不该拖垮整次解析
                frame_rate = None
            if frame_rate:
                rates[qn] = frame_rate
    return rates


def live_codec_urls(codec: dict[str, Any]) -> list[str]:
    """一个 codec 条目里可直接播放的 http(s) 地址。"""
    base_url = codec.get("base_url")
    url_infos = codec.get("url_info")
    if not isinstance(base_url, str) or not base_url or not isinstance(url_infos, list):
        return []
    urls: list[str] = []
    for url_info in url_infos:
        if not isinstance(url_info, dict):
            continue
        host = url_info.get("host")
        extra = url_info.get("extra") or ""
        if not isinstance(host, str) or not host.startswith(("https://", "http://")):
            continue
        stream_url = host.rstrip("/") + "/" + base_url.lstrip("/") + str(extra)
        try:
            parts = urlsplit(stream_url)
        except ValueError:
            continue
        if parts.scheme not in {"http", "https"} or not parts.hostname \
                or parts.username or parts.password:
            continue
        urls.append(stream_url)
    return urls


def live_flv_url(
    playurl: dict[str, Any],
    qn: int,
    wanted_codec: str | None = None,
    wanted_eotf: Any = _ANY_LIVE_EOTF,
) -> str | None:
    """仅探同档、同色彩、同编码的 FLV；缺流时不借用 SDR 或其它编码帧率。"""
    for stream in playurl.get("stream") or []:
        if not isinstance(stream, dict):
            continue
        protocol = str(stream.get("protocol_name") or "")
        for format_item in stream.get("format") or []:
            if not isinstance(format_item, dict):
                continue
            if protocol != "http_stream" \
                    and str(format_item.get("format_name") or "") != "flv":
                continue
            for codec in format_item.get("codec") or []:
                if not isinstance(codec, dict):
                    continue
                if is_protected_codec(codec):
                    continue
                if wanted_codec is not None and codec.get("codec_name") != wanted_codec:
                    continue
                if wanted_eotf is not _ANY_LIVE_EOTF and codec_eotf(codec) != wanted_eotf:
                    continue
                try:
                    if int(codec.get("current_qn") or 0) != qn:
                        continue
                except (TypeError, ValueError):
                    continue
                urls = live_codec_urls(codec)
                if urls:
                    return urls[0]
    return None


def live_quality_descriptions(playurl: dict[str, Any]) -> dict[tuple[int, int | None], str]:
    """同一 qn 的 SDR/HDR 描述独立保留，不能覆盖或借用另一变体的分辨率。"""
    descriptions: dict[tuple[int, int | None], str] = {}
    for item in playurl.get("g_qn_desc") or []:
        if not isinstance(item, dict):
            continue
        try:
            qn = int(item.get("qn") or 0)
        except (TypeError, ValueError):
            continue
        media = item.get("media_base_desc")
        detail = media.get("detail_desc") if isinstance(media, dict) else None
        label = clean_text(detail.get("desc"), 80) if isinstance(detail, dict) else None
        label = label or clean_text(item.get("desc"), 80) or LIVE_QN_LABELS.get(qn)
        if qn > 0 and label:
            descriptions[(qn, codec_eotf(item))] = label
    return descriptions


def live_description(descriptions: dict[Any, str], qn: int, eotf: int | None) -> str | None:
    label = descriptions.get((qn, eotf))
    # 兼容旧调用者提供的按 qn 描述表；HDR 不能借这张 SDR 表补规格。
    return label or descriptions.get((qn, None)) or descriptions.get(qn)


def live_codecs(playurl: dict[str, Any]):
    """遍历接口原始 codec 条目；附属字段始终与各自条目绑定。"""
    for stream in playurl.get("stream") or []:
        if not isinstance(stream, dict):
            continue
        for format_item in stream.get("format") or []:
            if not isinstance(format_item, dict):
                continue
            for codec in format_item.get("codec") or []:
                if isinstance(codec, dict):
                    yield codec


def live_codec_frame_rate(codec: dict[str, Any]) -> float | None:
    media_info = codec.get("media_info")
    for source in (media_info, codec):
        if not isinstance(source, dict):
            continue
        for key in ("fps", "frame_rate", "framerate"):
            rate = live_fps_value(source.get(key))
            if rate:
                return rate
    return None


def live_stream_candidate(
    playurl: dict[str, Any],
    requested_qn: int,
    descriptions: dict[Any, str],
    canonical_url: str,
    wanted_codec: str | None = None,
    frame_rate: float | None = None,
    wanted_eotf: Any = _ANY_LIVE_EOTF,
    excluded_urls: set[str] | None = None,
) -> dict[str, Any] | None:
    """Pick one stream for ``requested_qn``, preferring AVC unless ``wanted_codec`` asks otherwise.

    AV1 and HEVC are alternate encodings of the *same* tier, not extra tiers.
    Passing ``wanted_codec`` restricts the search to that encoding and returns
    ``None`` when the tier does not offer it, which is how the caller builds the
    optional per-tier AV1/HEVC entries without ever making them the default.

    The returned label carries the encoder's own ``realtime_avg_bw``. Different
    codecs are not ranked against each other by bitrate alone; the default main
    route keeps the compatibility order AVC → HEVC → AV1, then picks the highest
    measured bitrate inside that codec. FPS comes from this entry's metadata or
    an exact qn/EOTF/codec probe; another variant's FPS is never borrowed.

    The parameter is deliberately not named ``codec``: the loops below bind
    ``codec`` to each entry of the API's ``codec`` list and would shadow it.
    """
    ranked: list[tuple[tuple[int, ...], dict[str, Any], str, str, str]] = []
    protocol_rank = {"http_stream": 3, "http_hls": 2}
    format_rank_live = {"flv": 3, "fmp4": 2, "ts": 1}
    codec_rank_live = {"avc": 3, "hevc": 2, "av1": 1}

    for stream in playurl.get("stream") or []:
        if not isinstance(stream, dict):
            continue
        protocol = str(stream.get("protocol_name") or "")
        for format_item in stream.get("format") or []:
            if not isinstance(format_item, dict):
                continue
            format_name = str(format_item.get("format_name") or "")
            for codec in format_item.get("codec") or []:
                if not isinstance(codec, dict):
                    continue
                if is_protected_codec(codec):
                    continue
                try:
                    actual_qn = int(codec.get("current_qn") or 0)
                except (TypeError, ValueError):
                    continue
                if actual_qn <= 0:
                    continue
                codec_name = str(codec.get("codec_name") or "").lower()
                eotf = codec_eotf(codec)
                if wanted_eotf is not _ANY_LIVE_EOTF and eotf != wanted_eotf:
                    continue
                if wanted_codec is not None and codec_name != wanted_codec:
                    continue
                # Encoder realtime_avg_bw for this exact variant. B 站接口给的是
                # bytes/s（与 sideload 插件同口径），统一换成 bits/s；它是实时平均带宽，
                # 用来同档编码间排序没问题，但 UI 会以 ≈ 标出，不冒充固定声明码率。
                codec_bitrate = 0
                media_info = codec.get("media_info")
                if isinstance(media_info, dict):
                    try:
                        codec_bitrate = int(media_info.get("realtime_avg_bw") or 0) * 8
                    except (TypeError, ValueError):
                        codec_bitrate = 0
                for stream_url in live_codec_urls(codec):
                    if excluded_urls and stream_url in excluded_urls:
                        continue
                    rank = (
                        int(actual_qn == requested_qn),
                        {0: 3, None: 2, 1: 1, 2: 0}.get(eotf, 0),
                        # 不跨编码直接比码率：AVC/HEVC/AV1 的压缩效率不同，
                        # 单看数字大并不等于画质更高。默认主线先按兼容性编码顺序，
                        # **同编码内**再取 realtime_avg_bw 更高的那条。
                        codec_rank_live.get(codec_name, 0),
                        codec_bitrate,
                        protocol_rank.get(protocol, 0),
                        format_rank_live.get(format_name, 0),
                    )
                    # 协议跟着条目一起进排序元组：出循环后 `protocol` 只剩最后一个
                    # 条目的值，而这一行要写的是**胜出**那条的容器。
                    ranked.append((rank, codec, stream_url, format_name or protocol, protocol))

    if not ranked:
        return None
    _rank, codec, stream_url, stream_type_name, protocol_name = max(
        ranked, key=lambda item: item[0])
    # 码率取自胜出条目自己的排序键，不是循环里最后被检查的那个编码的值。
    bitrate = _rank[3]
    actual_qn = int(codec.get("current_qn") or requested_qn)
    codec_name = str(codec.get("codec_name") or "").lower()
    eotf = codec_eotf(codec)
    codec_label_live = {"avc": "AVC", "hevc": "HEVC", "av1": "AV1"}.get(
        codec_name, codec_name.upper()[:16]
    )
    # 菜单列固定成：档位 · 分辨率 · 动态范围 · 帧率 · 编码 · 协议 · 码率。同一档三种编码的码率
    # 差得很远（原画 avc 641k / hevc 396k / av1 344k），摆出来才分得清哪条是等价选择、
    # 哪条是降级；接口没给的字段整段省略，不留空列。分辨率取胜出条目自己的
    # ``media_info`` 宽高——同一档三种编码的分辨率一致，但只有这条是要播的那条。
    width, height = live_codec_dimensions(codec)
    facts = live_stream_facts(
        live_description(descriptions, actual_qn, eotf), actual_qn, codec_label_live,
        bitrate, live_codec_frame_rate(codec) or frame_rate,
        width, height, protocol_of(protocol_name), eotf_label(eotf))
    try:
        quality_id = live_variant_id(actual_qn, codec_name, eotf)
    except ValueError:
        return None
    candidate = {
        "quality_id": quality_id,
        "qn": actual_qn,
        "codec": codec_name,
        "eotf": eotf,
        "dynamic_range": eotf_label(eotf),
        "color_metadata": codec_metadata(codec),
        "quality": render_label(facts, live=True),
        "type": stream_type_name,
        "url": stream_url,
        "headers": {
            "User-Agent": (
                "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
                "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/132.0.0.0 Safari/537.36"
            ),
            "Referer": canonical_url,
        },
    }
    summary = render_summary(facts)
    if summary:
        # 主菜单那一行只写「档位 · 分辨率 · 帧率」，完整一行留给展开后的子项。
        candidate["quality_summary"] = summary
    return candidate


def live_qn_plan(
    accepted: set[int],
    preferred_qn: int | None,
) -> tuple[list[int], list[int]]:
    """B站直播的档位号安排，返回（取 playurl 的顺序，菜单顺序）。

    取档位的顺序属于**播放策略**：把点名的档位排到最前，保证 ``[:6]`` 里一定取得到
    它。菜单顺序必须与点选无关——档位号本身就是画质高低（10000 原画 > 400 蓝光 >
    250 超清），降序即菜单顺序；照取档顺序画菜单，用户在直播里切一次低档位，那一档
    就会跳到列表第一位，与 B站视频同源（见 ``menu_quality_order``）。
    """
    stable = sorted(accepted, reverse=True)
    if preferred_qn in stable:
        return [preferred_qn] + [qn for qn in stable if qn != preferred_qn], stable
    return stable, stable


def live_quality_options(
    requested_qns: list[int],
    available_qualities: dict[str, str],
    descriptions: dict[Any, str],
) -> list[dict[str, Any]]:
    """只把真正拿到可用线路的候选列入清晰度菜单。

    SDR 每档只列一条：``qn:<n>`` 这条已经由 ``live_stream_candidate`` 按实测码率
    选成该档最高的一路，所以 AVC > HEVC > AV1 里只有 AVC 会出现在档位行上。
    SDR 的 HEVC 不单独占位——它码率比 AVC 低，又不如同档 AV1 省流量（实测原画
    264 449k / 265 256k / AV1 211k），夹在中间既不是最保真的也不是最省的，
    摆出来只是让同一分辨率凭空多一行。AV1 保留，但只跟在最高档后面：它是主动
    省流量的备选，摆在低档位上没有取舍价值。HDR/HLG 则分别保留实际可用编码，
    不能过滤掉唯一的 HEVC HDR；广告但未返回的变体不占菜单位置。

    最高档 = 本次真正拿到线路的档位里档位号最大的那个，与「先请求哪一档」无关：
    取档顺序会把点名的档位提到最前（见 ``live_qn_plan``），用「第一个可用」定会让
    AV1 跟着一起降到低档上去。

    接口在 ``accept_qn`` 或说明里广告、本次却没拿到可用线路的档位不进菜单，
    与备用解析保持一致；不根据显示器能力隐藏实际可用的 HDR。

    低于 720p 的档位不列（``LIVE_MENU_MIN_QN``）：它们只作为候选留在后面兜底。
    整份菜单都被这一条过滤掉时（房间最高只有 480p）按原样列全，菜单不能空，
    用户总得有个能点的档位。完全没有真实候选时返回空列表，由调用方处理失败。
    """
    variants: dict[int, dict[int | None, dict[str, str]]] = {}
    for quality_id in available_qualities:
        qn, codec, eotf = quality_choice(quality_id)
        if qn is not None:
            variants.setdefault(qn, {}).setdefault(eotf, {})[codec or "avc"] = quality_id
    filtered = [qn for qn in requested_qns if qn >= LIVE_MENU_MIN_QN]
    if any(qn in variants for qn in filtered):
        requested_qns = filtered
    top_tier_qn = max(variants, default=None)
    options: list[dict[str, Any]] = []

    def append_available(quality_id: str) -> None:
        option = {"id": quality_id, "label": available_qualities[quality_id], "selectable": True}
        if quality_choice(quality_id)[1] == "av1":
            option["hint"] = "部分设备软解"
        options.append(option)

    for qn in requested_qns:
        groups = variants.get(qn, {})
        for eotf in (0, None, 1, 2):
            codecs = groups.get(eotf, {})
            if codecs:
                ordered = [codecs[name] for name in ("avc", "hevc", "av1") if name in codecs]
                # SDR/旧响应沿用一档一行与最高档 AV1；HDR 编码均可独立点选，
                # 特别是没有 AVC 对等流的 HEVC HDR，不能被旧菜单规则过滤。
                append_available(ordered[0])
                if eotf in {1, 2}:
                    for quality_id in ordered[1:]:
                        append_available(quality_id)
                elif qn == top_tier_qn and "av1" in codecs and codecs["av1"] != ordered[0]:
                    append_available(codecs["av1"])
    return options


def resolve_bilibili_live_api(
    canonical_url: str,
    timeout: float,
    cookie_file: str | None,
    preferred_quality: str | None,
    max_candidates: int,
) -> dict[str, Any] | None:
    room_token = live_room_token(canonical_url)
    if not room_token:
        return None

    deadline = time.monotonic() + max(0.1, timeout)
    session = requests.Session()
    session.headers.update({
        "User-Agent": (
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
            "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/132.0.0.0 Safari/537.36"
        ),
        "Referer": canonical_url,
    })
    load_netscape_cookies(session, cookie_file)
    def request(path: str, params: dict[str, Any]) -> dict[str, Any]:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise requests.Timeout("Bilibili live discovery budget exhausted")
        return live_api_json(session, path, remaining, params)
    try:
        room_init = request("/room/v1/Room/room_init", {"id": room_token})
        room_id = int(room_init.get("room_id") or 0)
        if room_id <= 0 or int(room_init.get("live_status") or 0) != 1:
            return None

        preferred_qn, _preferred_codec, preferred_eotf = quality_choice(preferred_quality)
        first_qn = preferred_qn or 10000
        first_data = request(
            "/xlive/web-room/v2/index/getRoomPlayInfo",
            live_play_params(room_id, first_qn),
        )
        first_playurl = live_playurl(first_data)
        if not first_playurl:
            return None
        descriptions = live_quality_descriptions(first_playurl)

        accepted: set[int] = {qn for qn, _eotf in descriptions}
        for codec in live_codecs(first_playurl):
            for value in [codec.get("current_qn"), *(codec.get("accept_qn") or [])]:
                try:
                    qn = int(value)
                except (TypeError, ValueError):
                    continue
                if qn > 0:
                    accepted.add(qn)
        if preferred_qn:
            accepted.add(preferred_qn)
        requested_qns, menu_qns = live_qn_plan(accepted, preferred_qn)

        # qn 始终是整数；发现请求声明全部 EOTF 能力，再按实际条目筛选变体。
        # 一次最多查询六档，HDR/编码枚举从同次响应取得，不成倍扩大网络请求。
        tiers: list[tuple[int, dict[str, Any]]] = []
        for requested_qn in requested_qns[:6]:
            try:
                playurl = first_playurl if requested_qn == first_qn else live_playurl(request(
                    "/xlive/web-room/v2/index/getRoomPlayInfo",
                    live_play_params(room_id, requested_qn)))
            except (requests.RequestException, ValueError):
                continue
            if not playurl:
                continue
            tiers.append((requested_qn, playurl))
            descriptions.update(live_quality_descriptions(playurl))

        sources: dict[str, tuple[int, int | None, str, dict[str, Any]]] = {}
        for _requested_qn, playurl in tiers:
            for codec in live_codecs(playurl):
                if is_protected_codec(codec) or not live_codec_urls(codec):
                    continue
                try:
                    qn = int(codec.get("current_qn") or 0)
                    name = str(codec.get("codec_name") or "").lower()
                    eotf = codec_eotf(codec)
                    variant_id = live_variant_id(qn, name, eotf)
                except (TypeError, ValueError):
                    continue
                sources.setdefault(variant_id, (qn, eotf, name, playurl))
        all_candidates: list[dict[str, Any]] = []
        for qn, eotf, name, playurl in sources.values():
            candidate = live_stream_candidate(playurl, qn, descriptions, canonical_url,
                                              wanted_codec=name, wanted_eotf=eotf)
            if candidate:
                all_candidates.append(candidate)
        if not all_candidates:
            if preferred_eotf in {1, 2}:
                return {"ok": False, "code": "preferred_quality_unavailable",
                        "user_message": "所选 HDR 画质暂时不可用，请重新选择清晰度"}
            return None
        # 默认先保持 SDR/旧流的解码兼容性，同色彩内优先高档 AVC。
        all_candidates.sort(key=lambda item: (
            {0: 0, None: 1, 1: 2, 2: 3}.get(item["eotf"], 4),
            -item["qn"], {"avc": 0, "hevc": 1, "av1": 2}.get(item["codec"], 3)))
        actual_preferred = match_quality_id(
            preferred_quality, (item["quality_id"] for item in all_candidates))
        if preferred_eotf in {1, 2} and actual_preferred is None:
            return {"ok": False, "code": "preferred_quality_unavailable",
                    "user_message": "所选 HDR 画质暂时不可用，请重新选择清晰度"}
        if actual_preferred:
            all_candidates.sort(key=lambda item: item["quality_id"] != actual_preferred)

        # 先保住每个菜单变体与默认兼容线路，再在预算内补编码兜底；上限只为
        # 已存在的可选项有限扩展，不让大量低档 CDN/编码挤掉 4K HDR。
        preliminary_options = live_quality_options(menu_qns, {
            item["quality_id"]: item["quality"] for item in all_candidates}, descriptions)
        keep_ids = {item["id"] for item in preliminary_options if item.get("selectable")}
        keep_ids.add(all_candidates[0]["quality_id"])
        budget = max(max_candidates, len(keep_ids))
        for candidate in all_candidates:
            if len(keep_ids) >= budget:
                break
            keep_ids.add(candidate["quality_id"])
        candidates = [item for item in all_candidates if item["quality_id"] in keep_ids]

        # 探针按 qn+EOTF+codec 独立寻址；仅探保留候选，已有本流 FPS 则不发请求。
        # 最多八条探针，避免 HDR 枚举扩大直播初始化的等待时间。
        probe_urls: dict[str, str] = {}
        for candidate in candidates:
            variant_id = candidate["quality_id"]
            qn, eotf, name, playurl = sources[variant_id]
            matching = [codec for codec in live_codecs(playurl)
                        if codec.get("current_qn") in {qn, str(qn)}
                        and str(codec.get("codec_name") or "").lower() == name
                        and codec_eotf(codec) == eotf and not is_protected_codec(codec)]
            if any(live_codec_frame_rate(codec) for codec in matching):
                continue
            flv_url = live_flv_url(playurl, qn, name, eotf)
            if flv_url:
                probe_urls[variant_id] = flv_url
            if len(probe_urls) >= 8:
                break
        frame_rates = live_frame_rates(probe_urls, {
            "User-Agent": session.headers.get("User-Agent", "Mozilla/5.0"),
            "Referer": canonical_url}, cookie_file, max(0, deadline - time.monotonic()))
        for index, candidate in enumerate(candidates):
            variant_id = candidate["quality_id"]
            if variant_id not in frame_rates:
                continue
            qn, eotf, name, playurl = sources[variant_id]
            updated = live_stream_candidate(playurl, qn, descriptions, canonical_url,
                wanted_codec=name, wanted_eotf=eotf, frame_rate=frame_rates[variant_id])
            if updated:
                candidates[index] = updated

        room_info: dict[str, Any] = {}
        try:
            room_info = request("/room/v1/Room/get_info", {"room_id": room_id})
        except (requests.RequestException, ValueError):
            pass
        available_qualities = {
            str(item["quality_id"]): item["quality"] for item in candidates
        }
        quality_options = live_quality_options(
            menu_qns, available_qualities, descriptions)
        # Keep two alternatives of the opening variant with their own metadata.
        # Explicit HDR can retry a CDN/protocol without crossing into SDR.
        opening = candidates[0]
        variant_id = opening["quality_id"]
        qn, eotf, name, playurl = sources[variant_id]
        used = {item["url"] for item in candidates}
        for _ in range(2):
            alternate = live_stream_candidate(playurl, qn, descriptions, canonical_url,
                wanted_codec=name, wanted_eotf=eotf,
                frame_rate=frame_rates.get(variant_id), excluded_urls=used)
            if not alternate:
                break
            used.add(alternate["url"])
            candidates.append(alternate)
        if preferred_eotf in {1, 2}:
            # 手动 HDR 不允许以其它色彩/编码线路冒充成功；菜单仍保留完整可选表。
            candidates = [item for item in candidates if item["quality_id"] == actual_preferred]
        return {
            "ok": True,
            "platform": "bilibili",
            "content_type": "live",
            "canonical_url": f"https://live.bilibili.com/{room_id}",
            "title": clean_text(room_info.get("title")),
            "author": clean_text(room_info.get("uname")),
            "resolver": "bilibili-live-api",
            "qualities": quality_options,
            "candidates": candidates,
            "preferred_quality": actual_preferred,
        }
    except (requests.RequestException, OSError, ValueError):
        return None
    finally:
        session.close()


def bilibili_api_json(
    session: requests.Session,
    path: str,
    timeout: float,
    params: dict[str, Any],
) -> dict[str, Any]:
    response = session.get(BILIBILI_API_ROOT + path, params=params, timeout=timeout)
    try:
        response.raise_for_status()
        payload = response.json()
    finally:
        response.close()
    if not isinstance(payload, dict) or payload.get("code") != 0:
        raise ValueError("Bilibili video API returned an unsuccessful response")
    data = payload.get("data")
    if not isinstance(data, dict):
        raise ValueError("Bilibili video API returned no data")
    return data


def video_identifiers(
    session: requests.Session,
    webpage_url: str,
    timeout: float,
) -> tuple[int, int, str | None] | None:
    """Return (aid, cid, bvid) for the current regular Bilibili VOD page."""
    parts = urlsplit(webpage_url)
    match = re.search(r"/video/(BV[A-Za-z0-9]+|av\d+)", parts.path, re.IGNORECASE)
    if not match:
        return None
    token = match.group(1)
    params = {"bvid": token} if token.lower().startswith("bv") \
        else {"aid": token[2:]}
    view = bilibili_api_json(session, "/x/web-interface/view", timeout, params)
    try:
        aid = int(view.get("aid") or 0)
        page_index = max(1, int((parse_qs(parts.query).get("p") or ["1"])[0]))
    except (TypeError, ValueError):
        return None
    pages = [item for item in (view.get("pages") or []) if isinstance(item, dict)]
    if aid <= 0 or not pages:
        return None
    page = pages[min(page_index, len(pages)) - 1]
    try:
        cid = int(page.get("cid") or 0)
    except (TypeError, ValueError):
        return None
    bvid = clean_text(view.get("bvid"), 32)
    return (aid, cid, bvid) if cid > 0 else None


def _wbi_mixin_key(session: requests.Session, timeout: float) -> str:
    nav = bilibili_api_json(session, "/x/web-interface/nav", timeout, {})
    wbi_img = nav.get("wbi_img")
    if not isinstance(wbi_img, dict):
        raise ValueError("Bilibili WBI metadata missing")

    lookup_parts: list[str] = []
    for key in ("img_url", "sub_url"):
        value = str(wbi_img.get(key) or "")
        filename = urlsplit(value).path.rsplit("/", 1)[-1]
        stem = filename.split(".", 1)[0]
        if not stem:
            raise ValueError("Bilibili WBI key missing")
        lookup_parts.append(stem)
    lookup = "".join(lookup_parts)
    try:
        return "".join(lookup[index] for index in WBI_MIXIN_KEY_ENC_TAB)[:32]
    except IndexError as exc:
        raise ValueError("Bilibili WBI key malformed") from exc


def _sign_wbi_params(
    session: requests.Session,
    timeout: float,
    params: dict[str, Any],
) -> dict[str, Any]:
    signed = dict(params)
    signed["wts"] = round(time.time())
    filtered = {
        key: "".join(char for char in str(value) if char not in "!'()*")
        for key, value in sorted(signed.items())
    }
    query = urlencode(filtered)
    filtered["w_rid"] = hashlib.md5(
        f"{query}{_wbi_mixin_key(session, timeout)}".encode("utf-8")
    ).hexdigest()
    return filtered


def _bilibili_bool_flag(value: Any) -> bool | None:
    """Parse Bilibili's bool-ish JSON flags without turning missing into false."""
    if value is True or value == 1:
        return True
    if value is False or value == 0:
        return False
    text = str(value).strip().lower() if value is not None else ""
    if text in {"true", "1"}:
        return True
    if text in {"false", "0"}:
        return False
    return None


def bilibili_vod_entitlements(
    webpage_url: str,
    timeout: float,
    cookie_file: str | None,
) -> tuple[dict[int, bool], bool]:
    """Return explicit per-qn Big Member facts plus metadata availability.

    The request loads *the caller's* cookie file, so this logic is shared by all
    users/accounts and never binds to one UID or one member cookie.  The API's
    explicit ``support_formats.need_vip`` value is authoritative when present.
    Stable member qn ids are only a bounded fallback for qualities whose flag is
    absent, or when this optional metadata request cannot be completed.

    This function never creates a stream and never participates in ranking, URL
    selection, or fallback.  It returns UI-only entitlement metadata.
    """
    explicit: dict[int, bool] = {}
    session = requests.Session()
    session.headers.update({
        "User-Agent": (
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
            "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/132.0.0.0 Safari/537.36"
        ),
        "Referer": webpage_url,
    })
    load_netscape_cookies(session, cookie_file)
    try:
        identifiers = video_identifiers(session, webpage_url, timeout)
        if not identifiers:
            return explicit, False
        aid, cid, bvid = identifiers
        identity = {"bvid": bvid} if bvid else {"avid": aid}
        params = {
            **identity,
            "cid": cid,
            "fnver": 0,
            "fnval": 4048,
            "fourk": 1,
        }
        data = bilibili_api_json(
            session,
            "/x/player/wbi/playurl",
            timeout,
            _sign_wbi_params(session, timeout, params),
        )
        support_formats = data.get("support_formats")
        if not isinstance(support_formats, list):
            return explicit, False
        for item in support_formats:
            if not isinstance(item, dict):
                continue
            try:
                qn = int(item.get("quality") or 0)
            except (TypeError, ValueError):
                continue
            if qn <= 0:
                continue
            flag = _bilibili_bool_flag(item.get("need_vip"))
            if flag is not None:
                explicit[qn] = flag
        return explicit, True
    except (requests.RequestException, OSError, ValueError):
        # Entitlement decoration must never make a playable Bilibili video fail.
        return explicit, False
    finally:
        session.close()


# ===== PGC（番剧 / 剧集）：整季正片列表 =====
#
# 只搬「稳定身份」：ep_id、页面地址、话数与标题。**这里不解析任何媒体地址**——
# 播放列表里放的是每集的页面地址，真正切到那一集时由 Lua 侧用当时的登录态重新
# 解析一次，提前解析出来的签名地址就不会在用户看完上一集之后失效。
BANGUMI_SEASON_API = "/pgc/view/web/season"
BANGUMI_PLAY_RE = re.compile(r"^/bangumi/play/(ep|ss|md)(\d+)/?$", re.IGNORECASE)
BANGUMI_EP_PAGE = "https://www.bilibili.com/bangumi/play/ep"
_BANGUMI_QUERY_PARAM = {"ep": "ep_id", "ss": "season_id", "md": "media_id"}
# 一季正片条数的上界。列表只是给播放器排队用的：接口改动或异常数据不该让我们
# 生成一个几千条的播放列表。
BANGUMI_EPISODE_LIMIT = 300
# UGC 合集（普通 BV 的 ugc_season）分集表。播放列表仍只存页面地址；
# 软上限只用于诊断，硬上限防止异常数据生成无限循环。
UGC_SEASON_API = "/x/polymer/web-space/seasons_archives_list"
UGC_SEASON_PAGE_SIZE = 30
UGC_SEASON_MAX_PAGES = 50
UGC_SEASON_SOFT_LIMIT = 2000
UGC_SEASON_HARD_LIMIT = 5000


def bangumi_play_reference(webpage_url: str) -> tuple[str, str] | None:
    """`/bangumi/play/ep123` -> ("ep_id", "123")；ss / md 同理，否则 None。"""
    try:
        parts = urlsplit(webpage_url)
    except ValueError:
        return None
    if (parts.hostname or "").lower().rstrip(".") not in BILIBILI_HOSTS:
        return None
    match = BANGUMI_PLAY_RE.match(parts.path)
    if not match:
        return None
    return _BANGUMI_QUERY_PARAM[match.group(1).lower()], match.group(2)


def _bangumi_episode_label(title: Any, long_title: Any, position: int) -> str:
    """列表行名：「第1话 遗忘的过去」。

    话数只认「标题就是纯数字」这一种——OVA / 特别篇 / 剧场版的 title 不是数字，
    那就不编话数，免得把「特别篇」写成「第1话」。标题整个缺失时才退回数组位置。
    """
    name = clean_text(long_title, 80) or ""
    text = clean_text(title, 40) or ""
    number = int(text) if text.isdigit() and len(text) <= 4 else None
    if number is None and text == "":
        number = position
    if number:
        return f"第{number}话 {name}" if name else f"第{number}话"
    return f"{text} {name}" if text and name else (name or text or "未命名")


def bangumi_season_episodes(
    webpage_url: str,
    timeout: float,
    cookie_file: str | None,
) -> dict[str, Any] | None:
    """整季**正片**列表（只有身份与显示名，没有任何媒体地址）。失败返回 None。

    正片就是接口的 `episodes`（另给 `main_section` 时以它为准）。预告 / 花絮 /
    OP / ED / SP / 特典都在 `section` 里，默认不进主列表。整季列表是装饰：
    拿不到就退回「只播当前这一集」，绝不影响本来能播的解析结果。
    """
    reference = bangumi_play_reference(webpage_url)
    if not reference:
        return None
    param, value = reference
    session = requests.Session()
    session.headers.update({
        "User-Agent": (
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
            "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/132.0.0.0 Safari/537.36"
        ),
        "Referer": "https://www.bilibili.com/",
    })
    load_netscape_cookies(session, cookie_file)
    try:
        response = session.get(
            BILIBILI_API_ROOT + BANGUMI_SEASON_API,
            params={param: value},
            timeout=timeout,
        )
        try:
            response.raise_for_status()
            payload = response.json()
        finally:
            response.close()
        if not isinstance(payload, dict) or payload.get("code") != 0:
            return None
        data = payload.get("result")
        if not isinstance(data, dict):
            data = payload.get("data")
        if not isinstance(data, dict):
            return None

        main_section = data.get("main_section")
        if isinstance(main_section, dict) and isinstance(main_section.get("episodes"), list):
            raw = main_section["episodes"]
        else:
            raw = data.get("episodes")
        if not isinstance(raw, list):
            return None

        items: list[tuple[int, Any, Any]] = []
        seen: set[int] = set()
        for item in raw:
            if not isinstance(item, dict) or len(items) >= BANGUMI_EPISODE_LIMIT:
                continue
            # `episodes` 里**混着预告**：实测这一季的「第7话 预告」就排在正片中间，
            # badge=预告、section_type=1、时长 26 秒。正片的 section_type 一律是 0，
            # 预告 / 花絮 / SP 都是非 0，所以主列表只留 0；badge 再兜一道。
            try:
                if int(item.get("section_type") or 0) > 0:
                    continue
            except (TypeError, ValueError):
                pass
            if clean_text(item.get("badge"), 20) == "预告":
                continue
            try:
                ep_id = int(item.get("id") or item.get("ep_id") or 0)
            except (TypeError, ValueError):
                continue
            if ep_id <= 0 or ep_id in seen:
                continue
            seen.add(ep_id)
            items.append((ep_id, item.get("title"), item.get("long_title")))
        if not items:
            return None

        # 话数字段是权威序号。只有整季**倒着**回来（接口或缓存异常）才翻正——
        # 正常返回原样不动，顺序本来就是网站上的顺序。
        numbers = [int(text) for _, text, _ in items
                   if isinstance(text, str) and text.isdigit() and len(text) <= 4]
        if len(numbers) == len(items) and all(a > b for a, b in zip(numbers, numbers[1:])):
            items.reverse()

        episodes = [
            {
                "ep_id": ep_id,
                "index": index,
                "label": _bangumi_episode_label(title, long_title, index),
                "url": f"{BANGUMI_EP_PAGE}{ep_id}",
            }
            for index, (ep_id, title, long_title) in enumerate(items, start=1)
        ]

        current = 0
        if param == "ep_id":
            for episode in episodes:
                if episode["ep_id"] == int(value):
                    current = episode["index"]
                    break
        else:
            # ss / md 链接播的是第一集（yt-dlp 也是这么展开的）。
            current = 1

        try:
            season_id = int(data.get("season_id") or 0)
        except (TypeError, ValueError):
            season_id = 0
        return {
            "season_id": season_id or None,
            "title": clean_text(data.get("season_title") or data.get("title"), 80),
            "total": len(episodes),
            # 当前集在正片里的序号（1 起）；0 = 当前这集不属于正片（PV / 花絮）。
            "index": current,
            "episodes": episodes,
        }
    except (requests.RequestException, OSError, ValueError):
        return None
    finally:
        session.close()


def _ugc_video_key(bvid: Any = None, aid: Any = None) -> str:
    """Normalize a UGC episode identity; only the BV prefix is case-folded."""
    text = clean_text(bvid, 32) or ""
    match = re.fullmatch(r"[Bb][Vv]([A-Za-z0-9]+)", text)
    if match:
        return "BV" + match.group(1)
    try:
        number = int(aid or 0)
    except (TypeError, ValueError):
        number = 0
    return f"av{number}" if number > 0 else ""


def _ugc_clean_label(value: Any, limit: int = 110) -> str:
    text = clean_text(value, limit) or ""
    text = re.sub(r"[\x00-\x1f\x7f]+", " ", text)
    return " ".join(text.split())


def _ugc_episode_label(
    title: Any,
    index: int,
    section_title: str,
    multiple_sections: bool,
) -> str:
    """Build a playlist label without adding a second episode number.

    Bilibili titles sometimes already start with "第N集/话/期" or "EPn".
    In that case the published title is authoritative; otherwise prefix the
    collection position. A pure numeric title is treated as a fragment.
    """
    text = _ugc_clean_label(title)
    if re.fullmatch(r"\d{1,4}", text):
        text = ""
    numbered = bool(re.match(
        r"^\s*(第\s*\d+\s*[集话期]|EP?\s*\d+)", text, re.IGNORECASE))
    label = text if numbered else (
        f"第{index}集 {text}" if text else f"第{index}集")
    if multiple_sections and section_title:
        prefix = f"【{section_title}】"
        if not label.startswith(prefix) and not label.startswith(section_title):
            label = prefix + label
    return label[:120]


def _ugc_video_url(key: str) -> str:
    return f"https://www.bilibili.com/video/{key}/"


def ugc_season_episodes(
    webpage_url: str,
    timeout: float,
    cookie_file: str | None,
) -> tuple[dict[str, Any] | None, str]:
    """Build the regular-BV ``ugc_season`` episode table.

    The returned table contains identities and page URLs only, never media
    addresses. The current video must be locatable in the final list; otherwise
    the caller falls back to the previous single-video behavior instead of
    publishing a misaligned playlist. The second tuple item is a short,
    credential-free diagnostic code (empty when no collection exists).
    """
    try:
        parts = urlsplit(webpage_url)
    except ValueError:
        return None, ""
    if (parts.hostname or "").lower().rstrip(".") not in BILIBILI_HOSTS:
        return None, ""
    match = re.search(
        r"/video/([Bb][Vv][A-Za-z0-9]+|av\d+)", parts.path, re.IGNORECASE)
    if not match:
        return None, ""
    token = match.group(1)
    session = requests.Session()
    session.headers.update({
        "User-Agent": (
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
            "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/132.0.0.0 Safari/537.36"
        ),
        "Referer": "https://www.bilibili.com/",
    })
    load_netscape_cookies(session, cookie_file)
    try:
        params = {"bvid": token} if token.lower().startswith("bv") \
            else {"aid": token[2:]}
        try:
            view = bilibili_api_json(
                session, "/x/web-interface/view", timeout, params)
        except (requests.RequestException, OSError, ValueError):
            return None, "ugc_season_api_failed"
        season = view.get("ugc_season")
        if not isinstance(season, dict):
            # A normal video simply has no collection; not an error.
            return None, ""
        try:
            season_id = int(season.get("id") or 0)
            mid = int(season.get("mid")
                      or (view.get("owner") or {}).get("mid") or 0)
            ep_count = int(season.get("ep_count") or 0)
        except (TypeError, ValueError):
            return None, "ugc_season_invalid"
        if season_id <= 0:
            return None, "ugc_season_invalid"

        current_key = _ugc_video_key(view.get("bvid"), view.get("aid"))
        if current_key == "":
            return None, "ugc_current_identity_missing"
        try:
            current_page = max(1, int(
                (parse_qs(parts.query).get("p") or ["1"])[0]))
        except (TypeError, ValueError):
            current_page = 1
        try:
            current_view_aid = int(view.get("aid") or 0)
        except (TypeError, ValueError):
            current_view_aid = 0

        entries: list[dict[str, Any]] = []
        seen: set[str] = set()
        meta: dict[str, dict[str, Any]] = {}
        view_order: list[str] = []
        section_rows: list[tuple[str, list[Any]]] = []
        raw_sections = season.get("sections")
        if isinstance(raw_sections, list):
            for section in raw_sections:
                if not isinstance(section, dict):
                    continue
                raw_episodes = section.get("episodes")
                if not isinstance(raw_episodes, list) or not raw_episodes:
                    continue
                section_rows.append((
                    _ugc_clean_label(section.get("title"), 30),
                    raw_episodes,
                ))
        multiple_sections = len(section_rows) > 1

        def add_entry(episode: Any, section_title: str) -> bool:
            if not isinstance(episode, dict):
                return False
            key = _ugc_video_key(episode.get("bvid"), episode.get("aid"))
            if key == "" or key in seen:
                return False
            index = len(entries) + 1
            try:
                aid = int(episode.get("aid") or 0)
            except (TypeError, ValueError):
                aid = 0
            url = _ugc_video_url(key)
            if (key == current_key
                    or (current_view_aid > 0 and aid == current_view_aid)) \
                    and current_page > 1:
                url += f"?p={current_page}"
            entries.append({
                "ep_id": key,
                "aid": aid,
                "index": index,
                "label": _ugc_episode_label(
                    episode.get("title"), index, section_title,
                    multiple_sections),
                "url": url,
            })
            seen.add(key)
            return True

        for section_title, raw_episodes in section_rows:
            for episode in raw_episodes:
                if isinstance(episode, dict):
                    key = _ugc_video_key(
                        episode.get("bvid"), episode.get("aid"))
                    if key != "" and key not in meta:
                        meta[key] = {
                            "bvid": episode.get("bvid"),
                            "aid": episode.get("aid"),
                            "title": episode.get("title"),
                            "section_title": section_title,
                        }
                        view_order.append(key)
                add_entry(episode, section_title)

        diagnostic = ""
        paged_archives: list[dict[str, Any]] = []
        paged_keys: set[str] = set()
        # The view payload normally contains the whole collection. If it is
        # truncated, page through the archives endpoint. When that endpoint
        # covers the current video, rebuild the list in its order so the
        # published indices remain Bilibili's collection order instead of a
        # page-local or appended order.
        if ep_count > len(entries) and mid > 0:
            page_num = 1
            pagination_deadline = time.monotonic() + max(
                2.0, min(timeout, 8.0))
            while (len(paged_archives) < ep_count
                   and len(paged_archives) < UGC_SEASON_HARD_LIMIT
                   and page_num <= UGC_SEASON_MAX_PAGES
                   and time.monotonic() < pagination_deadline):
                try:
                    data = bilibili_api_json(
                        session, UGC_SEASON_API, timeout, {
                            "mid": mid,
                            "season_id": season_id,
                            "sort_reverse": "false",
                            "page_num": page_num,
                            "page_size": UGC_SEASON_PAGE_SIZE,
                        })
                except (requests.RequestException, OSError, ValueError):
                    diagnostic = "ugc_season_pagination_failed"
                    break
                archives = data.get("archives")
                if not isinstance(archives, list) or not archives:
                    break
                added = 0
                for archive in archives:
                    if not isinstance(archive, dict):
                        continue
                    key = _ugc_video_key(
                        archive.get("bvid"), archive.get("aid"))
                    if key == "" or key in paged_keys:
                        continue
                    paged_archives.append(archive)
                    paged_keys.add(key)
                    added += 1
                if added == 0:
                    break
                page = data.get("page")
                if isinstance(page, dict):
                    try:
                        total_pages = int(page.get("page_count") or 0)
                    except (TypeError, ValueError):
                        total_pages = 0
                    if total_pages > 0 and page_num >= total_pages:
                        break
                page_num += 1

        if paged_archives:
            paged_has_current = current_key in paged_keys
            if not paged_has_current and current_view_aid > 0:
                for archive in paged_archives:
                    try:
                        archive_aid = int(archive.get("aid") or 0)
                    except (TypeError, ValueError):
                        archive_aid = 0
                    if archive_aid == current_view_aid:
                        paged_has_current = True
                        break
            if (paged_has_current
                    and len(paged_archives) >= len(entries)
                    and all(key in paged_keys for key in view_order)):
                entries, seen = [], set()
                for archive in paged_archives:
                    key = _ugc_video_key(
                        archive.get("bvid"), archive.get("aid"))
                    info = meta.get(key) or {}
                    title = info.get("title")
                    if title is None:
                        title = archive.get("title")
                    add_entry({
                        "bvid": archive.get("bvid"),
                        "aid": archive.get("aid"),
                        "title": title,
                    }, info.get("section_title") or "")
                # Keep any view-only entries outside the paginated response.
                for key in view_order:
                    if key not in seen and key in meta:
                        info = meta[key]
                        add_entry({
                            "bvid": info.get("bvid"),
                            "aid": info.get("aid"),
                            "title": info.get("title"),
                        }, info.get("section_title") or "")
            else:
                # Pagination did not cover the current video (or was shorter
                # than the view). Keep the view order instead of appending
                # page-local identities out of order; indices stay aligned
                # with the entries actually published.
                if diagnostic == "":
                    diagnostic = "ugc_season_partial"

        if len(entries) > UGC_SEASON_SOFT_LIMIT:
            diagnostic = "ugc_season_large"
        if len(entries) < ep_count and diagnostic == "":
            diagnostic = "ugc_season_partial"

        current_index = 0
        for entry in entries:
            if entry["ep_id"] == current_key:
                current_index = entry["index"]
                break
        if current_index == 0:
            # Old av videos can have bvid in the current view but not in the
            # season archive (or vice versa). Fall back to aid identity before
            # declaring the current episode missing.
            if current_view_aid > 0:
                for entry in entries:
                    if entry["aid"] == current_view_aid:
                        current_index = entry["index"]
                        current_key = entry["ep_id"]
                        break
        if current_index == 0:
            # Never publish a collection we cannot anchor the current video in.
            return None, "ugc_current_episode_missing"
        return {
            "season_id": f"ugc:{season_id}",
            "kind": "ugc",
            "title": _ugc_clean_label(season.get("title"), 80),
            "total": len(entries),
            "index": current_index,
            "current_key": current_key,
            "episodes": entries,
        }, diagnostic
    except Exception:
        return None, "ugc_season_failed"
    finally:
        session.close()


def season_episodes_for_url(
    webpage_url: str,
    timeout: float,
    cookie_file: str | None,
) -> tuple[dict[str, Any] | None, str]:
    """Dispatch PGC and UGC collection metadata without changing either path."""
    if bangumi_play_reference(webpage_url):
        return bangumi_season_episodes(webpage_url, timeout, cookie_file), ""
    return ugc_season_episodes(webpage_url, timeout, cookie_file)


def bilibili_qn_of(item: dict[str, Any]) -> int | None:
    """Read Bilibili's real VOD qn without deriving it from visible specs.

    yt-dlp's Bilibili extractor assigns DASH ``video.id`` directly to the
    format ``quality`` field, so for this resolver that numeric value is a real
    Bilibili qn (for example 116=1080P60, 120=4K).  Prefer metadata propagated
    by this resolver, then yt-dlp's Bilibili ``quality``, then a bare numeric
    format id.  Every source is range-bounded so composite format ids or generic
    strings cannot accidentally become entitlement facts.
    """
    values: list[Any] = [item.get("_bilibili_qn"), item.get("quality")]
    format_id = str(item.get("format_id") or "").strip()
    if format_id.isdigit():
        values.append(format_id)

    for value in values:
        try:
            qn = int(value or 0)
        except (TypeError, ValueError):
            continue
        if 0 < qn < 1000:
            return qn
    return None


def bilibili_is_vip_qn(
    qn: int | None,
    explicit_entitlements: dict[int, bool],
) -> bool:
    """Resolve the UI tier marker; an explicit API verdict always wins.

    The fallback table describes stable Bilibili *member-tier classes*, not the
    current account's authorization.  Therefore it remains valid when metadata
    is partial/missing; it never creates a stream or bypasses entitlement.
    """
    if not qn:
        return False
    if qn in explicit_entitlements:
        return explicit_entitlements[qn]
    # Missing/partial metadata is common under WBI/anti-bot changes. Stable qn
    # fallback is account-independent and only labels a candidate yt-dlp already
    # proved exists; it does not grant or manufacture that stream.
    return qn in BILIBILI_VIP_QNS


def _bilibili_media_identity(url: Any) -> tuple[str, str] | None:
    """Stable enough identity for copying qn metadata across signed URLs."""
    try:
        parsed = urlsplit(str(url or ""))
    except ValueError:
        return None
    host = (parsed.hostname or "").lower()
    path = parsed.path or ""
    if not host or not path:
        return None
    return host, path


def propagate_bilibili_vod_format_metadata(info: dict[str, Any]) -> None:
    """Merge richer format qn/hint data into yt-dlp's preselected streams.

    ``requested_downloads``/``requested_formats`` are separate dictionaries
    from ``formats`` and may lose the numeric qn.  They can nevertheless point
    to the exact same media URL.  Copying metadata before candidate de-dup keeps
    the default/preselected row from shadowing its richer qn sibling and losing
    the right-side ``大会员`` hint.
    """
    by_exact_url: dict[str, dict[str, Any]] = {}
    by_identity: dict[tuple[str, str], dict[str, Any]] = {}
    for item in info.get("formats") or []:
        if not isinstance(item, dict) or not has_video(item):
            continue
        qn = bilibili_qn_of(item)
        hint = clean_text(item.get("_uperfic_quality_hint"), 24)
        if qn is None and not hint:
            continue
        url = str(item.get("url") or "")
        payload = {"qn": qn, "hint": hint}
        if url:
            by_exact_url[url] = payload
            identity = _bilibili_media_identity(url)
            if identity is not None:
                by_identity[identity] = payload

    for key in ("requested_downloads", "requested_formats"):
        selected = info.get(key) or []
        if not isinstance(selected, list):
            continue
        for item in selected:
            if not isinstance(item, dict) or not has_video(item):
                continue
            url = str(item.get("url") or "")
            payload = by_exact_url.get(url)
            if payload is None:
                identity = _bilibili_media_identity(url)
                payload = by_identity.get(identity) if identity is not None else None
            if not payload:
                continue
            if payload.get("qn") is not None:
                item["_bilibili_qn"] = payload["qn"]
            if payload.get("hint"):
                item["_uperfic_quality_hint"] = payload["hint"]


def apply_bilibili_vod_access_hints(
    formats: list[dict[str, Any]],
    explicit_entitlements: dict[int, bool],
) -> None:
    """Attach UI-only entitlement facts to formats; never change selection."""
    for item in formats:
        if not isinstance(item, dict):
            continue
        qn = bilibili_qn_of(item)
        if bilibili_is_vip_qn(qn, explicit_entitlements):
            item["_uperfic_quality_hint"] = "大会员"
        elif qn in explicit_entitlements and explicit_entitlements[qn] is False:
            item.pop("_uperfic_quality_hint", None)


def apply_bilibili_candidate_access_hints(
    candidates: list[dict[str, Any]],
    explicit_entitlements: dict[int, bool],
) -> None:
    """Decorate final candidates, including yt-dlp's preselected format."""
    for candidate in candidates:
        qn = candidate.get("_bilibili_qn")
        try:
            qn = int(qn) if qn is not None else None
        except (TypeError, ValueError):
            qn = None
        if qn is None:
            match = re.match(r"^qn:(\d+)(?::|$)", str(candidate.get("quality_id") or ""))
            qn = int(match.group(1)) if match else None
        if bilibili_is_vip_qn(qn, explicit_entitlements):
            candidate["quality_hint"] = "大会员"
        elif qn in explicit_entitlements and explicit_entitlements[qn] is False:
            candidate.pop("quality_hint", None)


def smartbox_vvc_formats(
    webpage_url: str,
    timeout: float,
    cookie_file: str | None,
) -> tuple[list[dict[str, Any]], dict[str, Any] | None]:
    """Return Bilibili's opt-in VVC tracks without changing the default codec.

    yt-dlp deliberately uses the regular web playurl feature mask, which does
    not currently expose Bilibili's ``vvi1`` tracks.  Smartbox publishes those
    tracks as ordinary DASH streams.  They are added as explicit quality menu
    choices so machines without efficient VVC decoding keep the normal default.
    """
    session = requests.Session()
    session.headers.update({
        "User-Agent": (
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
            "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/132.0.0.0 Safari/537.36"
        ),
        "Referer": webpage_url,
    })
    media_proxy = loopback_http_proxy(BILIBILI_API_ROOT)
    load_netscape_cookies(session, cookie_file)
    try:
        identifiers = video_identifiers(session, webpage_url, timeout)
        if not identifiers:
            return [], None
        aid, cid, _bvid = identifiers
        data = bilibili_api_json(
            session,
            "/x/tv/smartbox/playurl",
            timeout,
            {
                "aid": aid,
                "cid": cid,
                "qn": 0,
                "fnver": 0,
                "fnval": SMARTBOX_FNVAL,
                "fourk": 1,
            },
        )
        dash = data.get("dash")
        if not isinstance(dash, dict):
            return [], None

        headers = {"User-Agent": VVC_MEDIA_USER_AGENT, "Referer": webpage_url}
        vvc_formats: list[dict[str, Any]] = []
        for item in dash.get("video") or []:
            if not isinstance(item, dict) \
                    or not str(item.get("codecs") or "").lower().startswith("vvi1"):
                continue
            stream_url = item.get("base_url") or item.get("baseUrl")
            if not isinstance(stream_url, str) or not stream_url.startswith(("https://", "http://")):
                continue
            try:
                qn = int(item.get("id") or 0)
                bandwidth = float(item.get("bandwidth") or 0)
                fps = float(item.get("frame_rate") or item.get("frameRate") or 0)
            except (TypeError, ValueError):
                continue
            vvc_formats.append({
                "format_id": str(qn),
                # 小写 p，和 quality_label_of 里「只有高度」的兜底写法一致：VVC
                # 这条的名字是解析器自己造的，同一个菜单里不该和 AVC/AV1 行差一个大小写。
                "format_note": f"{int(item.get('height') or 0)}p",
                "url": stream_url,
                "protocol": "https",
                "ext": "mp4",
                "vcodec": "vvc",
                "acodec": "none",
                "width": item.get("width"),
                "height": item.get("height"),
                "fps": fps,
                "tbr": bandwidth / 1000 if bandwidth > 0 else None,
                "http_headers": headers,
                "_uperfic_vvc": True,
                "_bilibili_qn": qn,
                "_uperfic_http_proxy": media_proxy,
            })

        audio_formats: list[dict[str, Any]] = []
        for item in dash.get("audio") or []:
            if not isinstance(item, dict):
                continue
            stream_url = item.get("base_url") or item.get("baseUrl")
            if not isinstance(stream_url, str) or not stream_url.startswith(("https://", "http://")):
                continue
            try:
                bandwidth = float(item.get("bandwidth") or 0)
            except (TypeError, ValueError):
                bandwidth = 0
            audio_formats.append({
                "format_id": str(item.get("id") or "smartbox-audio"),
                "url": stream_url,
                "protocol": "https",
                "ext": "m4a",
                "vcodec": "none",
                "acodec": str(item.get("codecs") or "aac"),
                "tbr": bandwidth / 1000 if bandwidth > 0 else None,
                "http_headers": headers,
            })
        audio = max(audio_formats, key=lambda item: float(item.get("tbr") or 0)) \
            if audio_formats else None
        return vvc_formats, audio
    except (requests.RequestException, OSError, ValueError):
        # VVC is an optional extension. The regular yt-dlp result remains a
        # complete, playable fallback if Smartbox changes or is unavailable.
        return [], None
    finally:
        session.close()


def candidate_from_streams(
    info: dict[str, Any],
    primary: dict[str, Any],
    audio: dict[str, Any] | None,
) -> dict[str, Any]:
    if has_audio(primary):
        audio = None
    # One header set is shared by mpv's primary stream and external audio.
    # Let the primary video win: VVC CDN nodes reject the full browser UA that
    # yt-dlp attaches to the regular audio format, while that audio remains
    # compatible with the short VVC media UA.
    headers = safe_headers(
        info.get("http_headers"),
        audio.get("http_headers") if audio else None,
        primary.get("http_headers"),
    )
    facts = quality_facts_of(primary)
    candidate = {
        # 显示文案与切档 id 各取各的：文案怎么写不影响这个 id 的取值。
        "quality_id": quality_id_of(primary),
        "quality": render_label(facts),
        "type": stream_type(primary),
        "url": primary["url"],
        "audio_url": audio.get("url") if audio else None,
        "headers": headers,
        "width": primary.get("width"),
        "height": primary.get("height"),
        "fps": primary.get("fps"),
        "codec": codec_label(primary) or None,
        "quality_hint": clean_text(primary.get("_uperfic_quality_hint"), 24),
        "_bilibili_qn": bilibili_qn_of(primary),
        "http_proxy": primary.get("_uperfic_http_proxy"),
    }
    summary = render_summary(facts)
    if summary:
        # 主菜单那一行只写「档位 · 分辨率 · 帧率」，完整一行留给展开后的子项。
        candidate["quality_summary"] = summary
    return candidate


def selected_candidate(info: dict[str, Any]) -> tuple[dict[str, Any] | None, dict[str, Any] | None]:
    selected = info.get("requested_downloads") or info.get("requested_formats") or []
    selected = [item for item in selected if isinstance(item, dict) and item.get("url")]

    video: dict[str, Any] | None = None
    audio: dict[str, Any] | None = None
    muxed: dict[str, Any] | None = None
    for item in selected:
        item_has_video = has_video(item)
        item_has_audio = has_audio(item)
        if item_has_video and item_has_audio and muxed is None:
            muxed = item
        elif item_has_video and video is None:
            video = item
        elif item_has_audio and audio is None:
            audio = item

    primary = muxed or video
    if primary is None and isinstance(info.get("url"), str):
        primary = info
    if primary is None:
        return None, audio
    return candidate_from_streams(info, primary, audio), audio


def format_rank(item: dict[str, Any]) -> tuple[float, ...]:
    def number(value: Any) -> float:
        try:
            return float(value or 0)
        except (TypeError, ValueError):
            return 0.0

    codec = codec_label(item)
    codec_rank = {"AV1": 4, "HEVC": 3, "Dolby Vision": 3, "AVC": 2}.get(codec, 1)
    return (
        number(item.get("height")),
        number(item.get("width")),
        number(item.get("fps")),
        number(item.get("quality")),
        float(video_bitrate(item)),
        float(codec_rank),
    )


def ranked_candidates(info: dict[str, Any]) -> list[dict[str, Any]]:
    """按真实规格降序排好的候选：不截断，也没有把点名的档位提到最前。

    它是「与本次点选无关」的基准次序：``build_candidates`` 在它之上做播放策略
    （点名档位提到最前、按上限截断），菜单在它之上取稳定顺序
    （见 ``menu_quality_order``）。
    """
    selected, selected_audio = selected_candidate(info)
    formats = [item for item in (info.get("formats") or [])
               if isinstance(item, dict) and isinstance(item.get("url"), str)]
    audio_formats = [item for item in formats if has_audio(item) and not has_video(item)]
    if selected_audio is None and audio_formats:
        selected_audio = max(audio_formats, key=lambda item: (
            float(item.get("abr") or 0), float(item.get("tbr") or 0)))

    groups: dict[str, list[dict[str, Any]]] = {}
    for item in formats:
        if not has_video(item):
            continue
        groups.setdefault(quality_id_of(item), []).append(item)

    candidates: list[dict[str, Any]] = []
    if selected:
        candidates.append(selected)
    for _quality_id, items in sorted(
        groups.items(), key=lambda pair: max(format_rank(item) for item in pair[1]), reverse=True
    ):
        primary = max(items, key=format_rank)
        candidates.append(candidate_from_streams(info, primary, selected_audio))

    deduped: list[dict[str, Any]] = []
    seen_urls: set[tuple[str, str | None]] = set()
    seen_quality: set[str] = set()
    for candidate in candidates:
        key = (str(candidate.get("url")), candidate.get("audio_url"))
        quality_id = str(candidate.get("quality_id") or "")
        if key in seen_urls or quality_id in seen_quality:
            continue
        seen_urls.add(key)
        seen_quality.add(quality_id)
        deduped.append(candidate)
    return deduped


def build_candidates(
    info: dict[str, Any],
    preferred_quality: str | None,
    max_candidates: int,
) -> list[dict[str, Any]]:
    """播放用的候选。第一条就是真正要播的那条，所以点名的档位必须排到最前。"""
    deduped = ranked_candidates(info)
    if preferred_quality:
        deduped.sort(key=lambda item: item.get("quality_id") != preferred_quality)
    return deduped[:max_candidates]


def menu_quality_order(info: dict[str, Any]) -> list[str]:
    """清晰度菜单里各行的稳定顺序（档位 id 列表），与本次点选哪一档无关。

    uosc 直接照 ``qualities`` 的数组顺序画菜单（scripts/uosc/main.lua:1035），但候选
    顺序属于**播放策略**——``build_candidates`` 会把点名的档位提到最前。菜单照抄候选
    就等于「用户切到哪一档，哪一档就跳到列表第一位」：2026-09-22 用户报告的正是这个，
    B站视频 100% 复现（切 qn:16 后菜单由 ['qn:32','qn:16'] 变成 ['qn:16','qn:32']）。
    所以菜单另取一份无偏好的基准次序。
    """
    return [str(item.get("quality_id") or "") for item in ranked_candidates(info)]


def menu_quality_items(
    info: dict[str, Any],
    candidates: list[dict[str, Any]],
) -> list[dict[str, Any]]:
    """菜单行：由候选（调用方已贴好 hint）按基准次序取出来，顺序与点选无关。

    按基准次序筛候选，而不是重排候选本身，所以 ``candidates`` 那份播放次序不受影响。
    """
    by_id = {str(item.get("quality_id") or ""): item for item in candidates}
    items = [by_id[quality_id] for quality_id in menu_quality_order(info)
             if quality_id in by_id]
    listed = {str(item.get("quality_id") or "") for item in items}
    # 被点名、却落在截断上限之外、因而排不进基准次序的档位：它正在播，必须留在菜单里
    # （否则高亮不上，也切不回它），接在末尾。
    items.extend(item for item in candidates
                 if str(item.get("quality_id") or "") not in listed)
    return items


def prefer_bilibili_dash_cdn(play_info: Any) -> Any:
    """Prefer API-provided regular DASH CDNs without rewriting signed URLs.

    yt-dlp currently discards backupUrl/backup_url. Normalize before format
    extraction so its selected streams and complete formats use the same URL.
    This is a stable preference, not a reachability test or automatic failover.
    """
    normalized = copy.deepcopy(play_info)
    if not isinstance(normalized, dict):
        return normalized
    dash = normalized.get("dash")
    if not isinstance(dash, dict):
        return normalized

    def valid_url(value: Any) -> bool:
        if not isinstance(value, str) or any(ord(char) <= 32 or ord(char) == 127 for char in value):
            return False
        try:
            parts = urlsplit(value)
            return (parts.scheme.lower() in {"http", "https"} and bool(parts.hostname)
                    and parts.username is None and parts.password is None
                    and (parts.port is None or 0 < parts.port <= 65535))
        except ValueError:
            return False

    def cdn_rank(value: str) -> int:
        host = (urlsplit(value).hostname or "").lower().rstrip(".")
        return int(any(host == domain or host.endswith("." + domain)
                       for domain in ("mcdn.bilivideo.cn", "szbdyd.com")))

    def prefer_track(track: Any) -> None:
        if not isinstance(track, dict):
            return
        main_keys = [key for key in ("baseUrl", "base_url", "url") if key in track]
        backup_keys = [key for key in ("backupUrl", "backup_url") if key in track]
        values = [track[key] for key in main_keys]
        for key in backup_keys:
            backup = track[key]
            if isinstance(backup, (list, tuple)):
                values.extend(backup)
        candidates = list(dict.fromkeys(value for value in values if valid_url(value)))
        if not candidates:
            return
        candidates.sort(key=cdn_rank)  # Stable within a CDN class; keep API order.
        for key in main_keys or ["baseUrl"]:
            track[key] = candidates[0]
        for key in backup_keys or (["backupUrl"] if len(candidates) > 1 else []):
            track[key] = candidates[1:].copy()

    def prefer_tracks(tracks: Any) -> None:
        if isinstance(tracks, dict):
            prefer_track(tracks)
        elif isinstance(tracks, (list, tuple)):
            for track in tracks:
                prefer_track(track)

    prefer_tracks(dash.get("video"))
    prefer_tracks(dash.get("audio"))
    for kind in ("dolby", "flac"):
        container = dash.get(kind)
        if isinstance(container, dict):
            prefer_tracks(container.get("audio"))
    return normalized


def configure_bilibili_dash_cdn(ydl: Any) -> None:
    """Wrap only the actual extractors owned by this YoutubeDL instance."""
    def wrap(original: Any) -> Any:
        def extract_formats(play_info: Any, *args: Any, **kwargs: Any) -> Any:
            return original(prefer_bilibili_dash_cdn(play_info), *args, **kwargs)
        extract_formats._uperfic_dash_cdn = True
        return extract_formats

    # Bangumi season/media pages delegate to the episode extractor. Cheese
    # season extracts its own episodes; wrapping it does not expand our URL
    # allowlist or grant access to any otherwise unavailable content.
    for key in ("BiliBili", "BiliBiliBangumi", "BilibiliCheese", "BilibiliCheeseSeason"):
        extractor = ydl.get_info_extractor(key)
        original = getattr(extractor, "extract_formats", None)
        if callable(original) and not getattr(original, "_uperfic_dash_cdn", False):
            extractor.extract_formats = wrap(original)


def resolve(
    url: str,
    kind: str,
    timeout: float,
    cookie_file: str | None,
    preferred_quality: str | None,
    max_candidates: int,
) -> dict[str, Any]:
    canonical, error = validate_url(url, kind)
    if error or not canonical:
        return {
            "ok": False,
            "code": "unsupported_url",
            "user_message": error or "不支持的链接",
            "detail": "URL did not pass the exact Bilibili allowlist",
        }

    if kind == "bilibili-live":
        live_descriptor = resolve_bilibili_live_api(
            canonical, timeout, cookie_file, preferred_quality, max_candidates)
        if live_descriptor:
            return live_descriptor
        if quality_choice(preferred_quality)[2] in {1, 2}:
            return {"ok": False, "code": "preferred_quality_unavailable",
                    "user_message": "所选 HDR 画质暂时不可用，请稍后重试或重新选择清晰度"}

    ydl_options: dict[str, Any] = {
        "quiet": True,
        "no_warnings": True,
        "noplaylist": True,
        "skip_download": True,
        "format": "bestvideo+bestaudio/best",
        "socket_timeout": timeout,
        "retries": 2,
        "fragment_retries": 2,
        "extractor_retries": 2,
        "cachedir": False,
    }
    if cookie_file and os.path.isfile(cookie_file):
        ydl_options["cookiefile"] = cookie_file
    if kind != "bilibili-live":
        ydl_options.update(writesubtitles=True, subtitleslangs=["all", "-danmaku"])

    # 番剧整季 / 普通 BV 合集列表；没有合集时两者都为 None/空。
    season: dict[str, Any] | None = None
    season_diagnostic = ""

    subtitle_reports = []
    try:
        with yt_dlp.YoutubeDL(ydl_options) as ydl:
            if kind != "bilibili-live":
                configure_bilibili_dash_cdn(ydl)
                subtitle_reports = configure_subtitles(ydl, min(timeout, 6.0))
            raw_info = ydl.extract_info(canonical, download=False)
        if not isinstance(raw_info, dict):
            raise DownloadError("extractor returned no media descriptor")
        info = unwrap_info(raw_info)
        if kind != "bilibili-live":
            webpage_url_for_vvc = str(
                info.get("webpage_url") or raw_info.get("webpage_url") or canonical)
            # Rights metadata is decoration only. Fetch it in parallel with the
            # optional Smartbox VVC extension so a logged-in Cookie does not turn
            # the menu decoration into additive startup latency. Either path may
            # fail independently without changing normal yt-dlp playback.
            # 番剧整季列表也走这里：它同样只是元数据，失败就当作没有整季列表。
            with ThreadPoolExecutor(max_workers=3) as executor:
                vip_future = executor.submit(
                    bilibili_vod_entitlements,
                    webpage_url_for_vvc, timeout, cookie_file)
                vvc_future = executor.submit(
                    smartbox_vvc_formats,
                    webpage_url_for_vvc, timeout, cookie_file)
                season_future = executor.submit(
                    season_episodes_for_url,
                    webpage_url_for_vvc, timeout, cookie_file)
                explicit_entitlements, _ = vip_future.result()
                vvc_formats, vvc_audio = vvc_future.result()
                season, season_diagnostic = season_future.result()

            # Copy the format dictionaries because yt-dlp also reuses parts of
            # requested_downloads/requested_formats internally.  Entitlement
            # metadata is UI-only and must never mutate ranking/playback facts.
            info = dict(info)
            formats = [dict(item) if isinstance(item, dict) else item
                       for item in (info.get("formats") or [])]
            formats.extend(vvc_formats)
            if vvc_audio:
                formats.append(vvc_audio)
            apply_bilibili_vod_access_hints(
                [item for item in formats if isinstance(item, dict)],
                explicit_entitlements)
            info["formats"] = formats

            # yt-dlp's preselected stream is stored in a separate dictionary
            # and can otherwise shadow the same qn candidate during URL de-dup.
            # Propagate qn/hint by media identity before candidates are built.
            propagate_bilibili_vod_format_metadata(info)
        candidates = build_candidates(info, preferred_quality, max_candidates)
        if kind != "bilibili-live":
            apply_bilibili_candidate_access_hints(
                candidates, explicit_entitlements)
        if not candidates:
            return {
                "ok": False,
                "code": "no_direct_stream",
                "user_message": "已识别 B 站页面，但没有得到可播放线路",
                "detail": "selected formats did not contain direct URLs",
            }

        is_live = bool(info.get("is_live") or raw_info.get("is_live"))
        webpage_url = str(info.get("webpage_url") or raw_info.get("webpage_url") or canonical)
        webpage_parts = urlsplit(webpage_url)
        webpage_host = (webpage_parts.hostname or "").lower().rstrip(".")
        if webpage_host not in BILIBILI_HOSTS | {"live.bilibili.com", "b23.tv"}:
            webpage_url = canonical
        else:
            webpage_url = urlunsplit((
                webpage_parts.scheme or "https",
                webpage_parts.netloc,
                webpage_parts.path,
                webpage_parts.query,
                "",
            ))

        descriptor: dict[str, Any] = {
            "ok": True,
            "platform": "bilibili",
            "content_type": "live" if is_live or kind == "bilibili-live" else "video",
            "canonical_url": webpage_url,
            "title": clean_text(info.get("title") or raw_info.get("title")),
            "author": clean_text(info.get("uploader") or raw_info.get("uploader")),
            "duration": info.get("duration") or raw_info.get("duration"),
            "resolver": "yt-dlp",
            "resolver_version": YT_DLP_VERSION,
            "qualities": [
                {
                    "id": item["quality_id"],
                    "label": item["quality"],
                    **({"hint": item["quality_hint"]}
                       if item.get("quality_hint") else ({
                           "hint": "部分设备软解",
                           "selectable": True,
                       } if item.get("codec") == "VVC" else {})),
                }
                for item in menu_quality_items(info, candidates)
            ],
            "candidates": candidates,
        }
        if descriptor["content_type"] == "video":
            subtitles = descriptor_subtitles(info, raw_info)
            if subtitles:
                descriptor["subtitles"] = subtitles
            descriptor["subtitle_status"] = descriptor_status(subtitle_reports, subtitles)
        chapters = bilibili_vod_chapters(info, webpage_url)
        if chapters:
            # 仅普通 BV：PGC / 直播 / 非 /video/ 页面不输出该字段。
            descriptor["chapters"] = chapters
        if season:
            # 番剧整季或普通 BV 合集才带此字段；其它页面 payload 不变。
            descriptor["season"] = season
        if season_diagnostic:
            # Short, credential-free code for the Lua-side verbose/warn log.
            descriptor["season_diagnostic"] = season_diagnostic
        return descriptor
    except DownloadError as exc:
        message = "B站直播当前未开播，或暂时没有可用线路" if kind == "bilibili-live" \
            else "B站视频解析失败，可能需要登录 Cookie 或稍后重试"
        return {
            "ok": False,
            "code": "extract_failed",
            "user_message": message,
            "detail": sanitize_detail(exc),
        }
    except (OSError, ValueError) as exc:
        return {
            "ok": False,
            "code": "resolve_failed",
            "user_message": "B站解析失败，请检查网络后重试",
            "detail": sanitize_detail(exc) or exc.__class__.__name__,
        }
    except Exception as exc:
        return {
            "ok": False,
            "code": "unexpected_error",
            "user_message": "B站解析器遇到异常，请稍后重试",
            "detail": sanitize_detail(exc) or exc.__class__.__name__,
        }


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("--url", required=True)
    parser.add_argument("--kind", required=True, choices=sorted(KINDS))
    parser.add_argument("--timeout", type=float, default=18.0)
    parser.add_argument("--cookie-file")
    parser.add_argument("--quality-id")
    parser.add_argument("--max-candidates", type=int, default=8)
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    return emit(resolve(
        args.url,
        args.kind,
        min(max(args.timeout, 3.0), 30.0),
        args.cookie_file,
        args.quality_id,
        min(max(args.max_candidates, 1), 12),
    ))


if __name__ == "__main__":
    raise SystemExit(main())
