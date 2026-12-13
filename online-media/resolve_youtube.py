"""Resolve exact YouTube video URLs to selectable direct media tracks.

The helper emits one compact JSON object on stdout. Signed media URLs are only
returned inside successful descriptors consumed by mpv; error details never
contain URLs, cookies, or authorization data.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import pathlib
import re
import sys
from typing import Any
from urllib.parse import parse_qs, urlsplit

# Keep YouTube client compatibility separate from the shared Bilibili runtime.
# Verify the bundled release before importing any of its code; never hot-swap
# a yt_dlp module already imported by another caller in the same process.
YOUTUBE_RUNTIME_PATH = (pathlib.Path(__file__).resolve().parent / 'runtime' /
                        'youtube' / 'yt-dlp-2026.10.10.233141.zip')
YOUTUBE_RUNTIME_SHA256 = 'f40b6a9e4c5786360953911cab5d2f87507626b8fb7bfee3f8f1c2e5cf341fae'


def youtube_runtime_ready() -> bool:
    try:
        return hashlib.sha256(YOUTUBE_RUNTIME_PATH.read_bytes()).hexdigest() == YOUTUBE_RUNTIME_SHA256
    except OSError:
        return False


if youtube_runtime_ready() and 'yt_dlp' not in sys.modules:
    sys.path.insert(0, str(YOUTUBE_RUNTIME_PATH))

from yt_dlp import YoutubeDL
from yt_dlp.utils import DownloadError
from yt_dlp.cookies import CookieLoadError

# 同目录的共享展示层：解析器只负责交事实，怎么写给用户看由 quality_display 统一决定。
# 脚本由播放器以绝对路径直接执行、测试用 importlib 加载，两种方式都要能找到同级模块，
# 所以显式把脚本所在目录放进 sys.path（与 douyin_live_danmaku.py 同一做法）。
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from quality_display import (  # noqa: E402 - 必须在 sys.path 就位之后
    BITRATE_DECLARED,
    BITRATE_MEASURED,
    QualityFacts,
    protocol_of,
    render_label,
    render_summary,
    resolution_from_text,
    resolution_text,
)
from youtube_auth import youtube_options, validate_cookies
from youtube_cookie_import import load_cookie_file, refresh_saved_cookie


VIDEO_ID = re.compile(r"^[A-Za-z0-9_-]{11}$")
ALLOWED_HEADERS = {"user-agent", "referer", "origin"}


class QuietLogger:
    def debug(self, _message: str, *args: Any, **kwargs: Any) -> None:
        pass

    info = debug
    warning = debug
    error = debug


def emit(payload: dict[str, Any]) -> int:
    data = json.dumps(payload, ensure_ascii=False, separators=(",", ":")) + "\n"
    sys.stdout.buffer.write(data.encode("utf-8"))
    sys.stdout.buffer.flush()
    return 0 if payload.get("ok") else 2


def clean_text(value: Any, limit: int = 240) -> str | None:
    if value is None:
        return None
    text = " ".join(str(value).replace("\x00", "").split())
    return text[:limit] or None


def canonicalize(url: str) -> tuple[str | None, str | None]:
    try:
        parts = urlsplit(url.strip())
        port = parts.port
    except ValueError:
        return None, "链接格式不正确"
    if parts.scheme.lower() not in {"http", "https"} or parts.username or parts.password:
        return None, "只支持普通 YouTube HTTPS/HTTP 链接"
    if port not in {None, 80, 443}:
        return None, "YouTube 链接使用了不支持的端口"

    host = (parts.hostname or "").lower().rstrip(".")
    path = parts.path or "/"
    video_id: str | None = None
    if host == "youtu.be":
        video_id = path.strip("/").split("/", 1)[0]
    elif host in {"youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com"}:
        if path == "/watch":
            video_id = (parse_qs(parts.query).get("v") or [None])[0]
        else:
            match = re.fullmatch(r"/(?:shorts|live|embed)/([^/?#]+)/*", path)
            video_id = match.group(1) if match else None
    if not video_id or not VIDEO_ID.fullmatch(video_id):
        return None, "当前只支持单个 YouTube 视频链接"
    return f"https://www.youtube.com/watch?v={video_id}", None


def sanitize_proxy(value: str | None) -> str | None:
    value = (value or "").strip().rstrip("/")
    if not value:
        return None
    try:
        parts = urlsplit(value)
        port = parts.port
    except ValueError:
        return None
    if parts.scheme not in {"http", "https"} or parts.username or parts.password:
        return None
    if not parts.hostname or not port or parts.path not in {"", "/"}:
        return None
    return value


def safe_headers(*sources: Any) -> dict[str, str]:
    result: dict[str, str] = {}
    for source in sources:
        if not isinstance(source, dict):
            continue
        for key, value in source.items():
            if str(key).lower() in ALLOWED_HEADERS and isinstance(value, str) and value:
                result[str(key)] = value.replace("\r", "").replace("\n", "")[:512]
    return result


def codec_family(codec: Any) -> str:
    value = str(codec or "").lower()
    if value.startswith(("av01", "av1")):
        return "AV1"
    if value.startswith(("vp09", "vp9")):
        return "VP9"
    if value.startswith(("avc1", "h264")):
        return "AVC"
    if value.startswith(("hev1", "hvc1", "hevc", "h265")):
        return "HEVC"
    return clean_text(value.upper(), 16) or "视频"


def direct_url_format(item: Any) -> bool:
    if not isinstance(item, dict):
        return False
    url = item.get("url")
    protocol = str(item.get("protocol") or "").lower()
    # Live YouTube qualities commonly arrive as individual HLS manifests.
    # mpv can play these directly; dropping them forces the hook fallback and
    # loses the complete quality descriptor even though playback still works.
    return isinstance(url, str) and url.startswith(("https://", "http://")) and protocol in {
        "https", "http", "m3u8", "m3u8_native",
    }


def number(value: Any) -> float:
    try:
        return float(value or 0)
    except (TypeError, ValueError):
        return 0.0


def fps_value(item: dict[str, Any]) -> int:
    return max(0, int(round(number(item.get("fps")))))


def dynamic_label(item: dict[str, Any]) -> str:
    value = str(item.get("dynamic_range") or "").upper()
    return "HDR" if value and value not in {"SDR", "UNKNOWN"} else ""


def quality_resolution(item: dict[str, Any]) -> str | None:
    """分辨率栏：真实宽高 → 高度 → 平台写的分辨率文本，都没有才留空。

    YouTube 的 yt-dlp 条目两种都有（``width``/``height`` 是权威尺寸，``resolution``
    是它自己拼的串）。宽高都在就写 ``1920×1080``；只有高度时退回 ``1080p``——
    **不按 16:9 反推宽度**，补出来的数字一旦和实际解码值对不上，这一栏比不写还糟。
    """
    height = int(number(item.get("height")))
    return (resolution_text(item.get("width"), height)
            or (f"{height}p" if height else None)
            or resolution_from_text(item.get("resolution"))
            or clean_text(item.get("resolution"), 24))


def quality_facts_of(item: dict[str, Any]) -> QualityFacts:
    """这一档的展示事实：``分辨率 · 编码 · [HDR] · 帧率 · 声明码率 · 协议``。

    与其余平台同一口径，只是没有档位栏（YouTube 没有主播源流这回事，也没有平台
    自己的档位名）。帧率取清单声明的真实值（59.94 这类由展示层吸附到标准档）。
    码率优先取视频轨 ``vbr``；没有 vbr 时仅对视频独立轨使用 ``tbr``，muxed 格式
    只有能用 ``tbr - abr`` 分离出视频部分时才展示（并标 ``≈``），否则省略。
    协议取播放器给的 ``protocol``：HLS 清单、DASH 分段写出来，``https`` 直链没有
    容器语义就不写。
    """
    fps = fps_value(item)
    bitrate, bitrate_kind = video_bitrate_info(item)
    return QualityFacts(
        resolution=quality_resolution(item),
        codec=codec_family(item.get("vcodec")),
        hdr=dynamic_label(item) or None,
        fps=float(fps) if fps > 0 else None,
        bitrate=bitrate or None,
        bitrate_kind=bitrate_kind,
        protocol=protocol_of(item.get("protocol")),
        fallback="视频",
    )


def quality_label(item: dict[str, Any], *, live: bool = False) -> str:
    """菜单行与「当前清晰度」提示共用的文案（直播不写 HDR 栏）。"""
    return render_label(quality_facts_of(item), live=live)


def video_bitrate_info(item: dict[str, Any]) -> tuple[int, str | None]:
    """返回“视频本身”的码率与来源，避免把 muxed ``tbr`` 当视频码率。

    yt-dlp 的 ``vbr`` 是最直接的视频轨码率；没有 vbr 时，视频独立轨的 ``tbr``
    可以作为视频参考。若格式同时带音频，``tbr`` 通常是音视频总码率：只有 ``abr``
    也存在时才用 ``tbr - abr`` 估算视频部分，并以 ``≈`` 展示；连 abr 都没有就宁可
    不显示/不参与码率排序，也不把总码率冒充视频码率。
    """
    vbr = number(item.get("vbr"))
    if vbr > 0:
        return int(round(vbr * 1000)), BITRATE_DECLARED

    tbr = number(item.get("tbr"))
    if tbr <= 0:
        return 0, None
    has_audio = str(item.get("acodec") or "none").lower() != "none"
    if not has_audio:
        return int(round(tbr * 1000)), BITRATE_DECLARED

    abr = number(item.get("abr"))
    if abr > 0 and tbr > abr:
        return int(round((tbr - abr) * 1000)), BITRATE_MEASURED
    return 0, None


def video_bitrate(item: dict[str, Any]) -> int:
    """只返回可用于同规格比较的“视频本身”码率（bps）；不可靠时为 0。"""
    return video_bitrate_info(item)[0]


def codec_preference(item: dict[str, Any]) -> int:
    height = int(number(item.get("height")))
    family = codec_family(item.get("vcodec"))
    order = ({"AVC": 3, "VP9": 2, "AV1": 1, "HEVC": 0} if height <= 1080
             else {"VP9": 3, "AV1": 2, "HEVC": 1, "AVC": 0})
    return order.get(family, -1)


def representative_formats(formats: list[Any]) -> list[dict[str, Any]]:
    """每个“真实分辨率 + 帧率 + HDR + 编码”只留最高可靠码率的代表线路。

    旧实现只把 ``height`` 放进去重键，竖屏/特殊画幅或同高度不同宽度的格式会被误合并；
    同时旧版选代表线路与展示码率口径不完全一致。现在宽高都进键，并统一以
    ``video_bitrate``（只接受可确认的视频部分）为第一比较值。不同编码仍各自
    保留，避免拿 AV1/VP9/AVC 的数字直接横向判断画质。
    """
    selected: dict[tuple[int, int, int, str, str], dict[str, Any]] = {}
    for raw in formats:
        if not direct_url_format(raw):
            continue
        if str(raw.get("vcodec") or "none") == "none":
            continue
        width = int(number(raw.get("width")))
        height = int(number(raw.get("height")))
        if height <= 0 or str(raw.get("ext") or "").lower() == "mhtml":
            continue
        key = (
            width, height, fps_value(raw), dynamic_label(raw),
            codec_family(raw.get("vcodec")),
        )
        previous = selected.get(key)
        # 同真实规格、同编码只比较“视频本身”的可靠码率；不要在主键之后又拿
        # 原始 tbr（muxed 时可能是音视频总码率）把刚做的保护绕回去。
        score = (
            video_bitrate(raw),
            number(raw.get("filesize_approx")),
        )
        old_score = ((
            video_bitrate(previous),
            number(previous.get("filesize_approx")),
        ) if previous else (-1, -1))
        if score > old_score:
            selected[key] = raw
    return sorted(
        selected.values(),
        key=lambda item: (
            -int(number(item.get("height"))),
            -int(number(item.get("width"))),
            -fps_value(item),
            0 if dynamic_label(item) == "HDR" else 1,
            -codec_preference(item),
            -video_bitrate(item),
            str(item.get("format_id") or ""),
        ),
    )


def best_audio(formats: list[Any], video: dict[str, Any]) -> dict[str, Any] | None:
    if str(video.get("acodec") or "none") != "none":
        return None
    audios = [item for item in formats if direct_url_format(item)
              and str(item.get("vcodec") or "none") == "none"
              and str(item.get("acodec") or "none") != "none"
              and "drc" not in str(item.get("format_note") or "").lower()
              and not str(item.get("format_id") or "").endswith("-drc")]
    family = codec_family(video.get("vcodec"))

    def score(item: dict[str, Any]) -> tuple[int, float, float]:
        codec = str(item.get("acodec") or "").lower()
        preferred = int((family == "AVC" and codec.startswith("mp4a"))
                        or (family != "AVC" and codec.startswith("opus")))
        return preferred, number(item.get("abr")), number(item.get("tbr"))

    return max(audios, key=score) if audios else None


def format_id(item: dict[str, Any]) -> str:
    return "fmt:" + str(item.get("format_id") or "")


def resolve(
    url: str,
    timeout: float,
    max_candidates: int,
    requested_quality: str | None,
    cookie_file: pathlib.Path | None,
    js_runtime: pathlib.Path | None,
    proxy: str | None,
) -> dict[str, Any]:
    canonical_url, error = canonicalize(url)
    if error or not canonical_url:
        return {"ok": False, "code": "unsupported_url", "user_message": error or "不支持的链接"}
    if not youtube_runtime_ready():
        return {"ok": False, "code": "youtube_runtime",
                "user_message": "YouTube 解析组件缺失或校验失败，请恢复完整播放器组件"}
    if not js_runtime or not js_runtime.is_file():
        return {"ok": False, "code": "js_runtime", "user_message": "YouTube JavaScript 运行环境不完整"}

    options: dict[str, Any] = {
        **youtube_options(timeout, proxy or "", js_runtime),
        "quiet": True,
        "no_warnings": True,
        "logger": QuietLogger(),
        "noplaylist": True,
        "skip_download": True,
        "socket_timeout": timeout,
        "retries": 2,
        "fragment_retries": 2,
        "extractor_retries": 2,
        "js_runtimes": {"deno": {"path": str(js_runtime)}},
    }
    clean_proxy = sanitize_proxy(proxy)
    # yt-dlp otherwise inherits proxy environment variables on its own.  The
    # player resolves Windows' proxy once and passes that exact route here so
    # webpage extraction and the signed video/audio requests use one egress IP.
    # An explicit empty proxy also makes the direct path deterministic.
    options["proxy"] = clean_proxy or ""

    account_status = None
    authenticated_attempted = False
    refreshed = False
    try:
        # Public videos are intentionally resolved anonymously first.  Recent
        # YouTube authenticated clients can expose SVPUC/PO-token-bound formats
        # which look valid but return HTTP 403 to an external player.  Cookies
        # remain the fallback for explicit sign-in / bot-verification responses.
        try:
            with YoutubeDL(options) as ydl:
                info = ydl.extract_info(canonical_url, download=False)
        except DownloadError as anonymous_error:
            text = str(anonymous_error).lower()
            login_required = any(token in text for token in (
                "sign in", "login_required", "cookies-from-browser",
            ))
            if not login_required or not cookie_file or not cookie_file.is_file():
                raise
            authenticated_options = dict(options)
            authenticated_options["cookiefile"] = str(cookie_file)
            authenticated_attempted = True
            try:
                with YoutubeDL(authenticated_options) as ydl:
                    info = ydl.extract_info(canonical_url, download=False)
            except DownloadError:
                validation = validate_cookies(load_cookie_file(cookie_file), proxy=proxy or "", js_runtime=js_runtime)
                account_status = validation['status']
                if account_status == 'expired':
                    refresh = refresh_saved_cookie(cookie_file, proxy=proxy or "", js_runtime=js_runtime)
                    if refresh.get('ok'):
                        refreshed = True
                        account_status = 'ready'
                        # Exactly one retry of this URL after a verified refresh.
                        with YoutubeDL(authenticated_options) as ydl:
                            info = ydl.extract_info(canonical_url, download=False)
                    else:
                        raise
                else:
                    raise
    except DownloadError as exc:
        text = str(exc).lower()
        if any(token in text for token in ("sign in", "login_required", "cookies-from-browser")):
            code, message = "login_required", "YouTube 要求登录验证，请在账号菜单中获取登录状态"
            if account_status == 'ready':
                code, message = 'verification_required', 'YouTube 账号仍有效，但当前请求被要求人机验证，请更换代理出口或在浏览器验证'
            elif account_status == 'unavailable':
                code, message = 'auth_unavailable', '暂时无法确认 YouTube 登录状态，请检查代理或稍后重试'
            elif account_status == 'expired':
                message = 'YouTube 登录状态已失效，自动刷新未成功，请重新登录'
        elif any(token in text for token in ("javascript", "js challenge", "deno")):
            code, message = "js_runtime", "YouTube JavaScript 验证失败，请更新完整播放器组件"
        elif any(token in text for token in ("timed out", "timeout", "proxy", "connection")):
            code, message = "network", "YouTube 连接超时，请检查代理线路或出口质量"
        else:
            code, message = "resolve_failed", "YouTube 视频解析失败，请检查网络或登录状态"
        return {"ok": False, "code": code, "user_message": message, "detail": exc.__class__.__name__,
                "account_status": account_status, "authenticated_attempted": authenticated_attempted,
                "cookie_refreshed": refreshed}
    except CookieLoadError:
        return {"ok": False, "code": "login_required", "account_status": "invalid",
                "authenticated_attempted": authenticated_attempted, "cookie_refreshed": refreshed,
                "user_message": "YouTube Cookie 文件无法读取，请在账号菜单中重新获取登录"}
    except (OSError, ValueError) as exc:
        return {"ok": False, "code": "resolve_failed", "user_message": "YouTube 解析组件运行失败", "detail": exc.__class__.__name__}

    if not isinstance(info, dict):
        return {"ok": False, "code": "no_video", "user_message": "YouTube 没有返回可播放的视频信息"}
    formats = list(info.get("formats") or [])
    reps = representative_formats(formats)
    if not reps:
        return {"ok": False, "code": "no_direct_formats", "user_message": "没有取得可直接播放的 YouTube 清晰度"}

    selected = next((item for item in reps if format_id(item) == requested_quality), reps[0])
    selected_height = int(number(selected.get("height")))
    selected_width = int(number(selected.get("width")))
    selected_fps = fps_value(selected)
    ordered = [selected]
    # 手动选中项始终第一。失败后的备用线路先找**同真实宽高 + 同 FPS**，不再只按
    # height 把 1440×1080 与 1920×1080 混成“同分辨率”；再向不高于所选真实尺寸
    # 的档位降级，避免手动选窄画幅/低档后因 fallback 偷跳到更宽的同高度格式。
    ordered.extend(item for item in reps if item is not selected
                   and int(number(item.get("height"))) == selected_height
                   and int(number(item.get("width"))) == selected_width
                   and fps_value(item) == selected_fps)
    ordered.extend(item for item in reps if item is not selected and item not in ordered
                   and (int(number(item.get("height"))), int(number(item.get("width"))))
                   <= (selected_height, selected_width))

    common_headers = info.get("http_headers")
    is_live = info.get("is_live") is True
    candidates: list[dict[str, Any]] = []
    seen_urls: set[str] = set()
    for video in ordered:
        video_url = video.get("url")
        if not isinstance(video_url, str) or video_url in seen_urls:
            continue
        seen_urls.add(video_url)
        audio = best_audio(formats, video)
        facts = quality_facts_of(video)
        candidate: dict[str, Any] = {
            "quality_id": format_id(video),
            "quality": render_label(facts, live=is_live),
            "type": str(video.get("ext") or "http"),
            "codec": codec_family(video.get("vcodec")),
            "url": video_url,
            "headers": safe_headers(common_headers, video.get("http_headers")),
        }
        summary = render_summary(facts)
        if summary:
            # 主菜单那一行只写「分辨率 · 帧率」（YouTube 没有平台档位词），
            # 完整一行留给展开后的子项；直播的 HDR 栏也在那里才出现。
            candidate["quality_summary"] = summary
        if audio and isinstance(audio.get("url"), str):
            candidate["audio_url"] = audio["url"]
        # Only progressive HTTP files use the curl transport on older cores.
        # HLS/nested demuxer IO must retain the core's version-gated default.
        candidate["direct_media"] = (
            str(video.get("protocol") or "").lower() in {"http", "https"}
            and (not audio or str(audio.get("protocol") or "").lower() in {"http", "https"})
        )
        if clean_proxy:
            candidate["http_proxy"] = clean_proxy
        candidates.append(candidate)
        if len(candidates) >= max(1, max_candidates):
            break

    if not candidates:
        return {"ok": False, "code": "no_direct_formats", "user_message": "YouTube 直连清晰度暂时不可用"}

    # 码率已经进标签的最后一栏，不再另发 hint：同一个数字在一行里出现两次，uosc
    # 还会因为它把标题挤短（hint 与标题分列，提示越长标题越短）。
    qualities = [
        {"id": format_id(item), "label": quality_label(item, live=is_live)}
        for item in reps
    ]

    return {
        "ok": True,
        "platform": "youtube",
        "account_status": account_status,
        "cookie_refreshed": refreshed,
        "authenticated_attempted": authenticated_attempted,
        "content_type": "live" if is_live else "video",
        "canonical_url": canonical_url,
        "title": clean_text(info.get("title")),
        "author": clean_text(info.get("channel") or info.get("uploader")),
        "resolver": "yt-dlp-direct",
        "resolver_version": clean_text(getattr(sys.modules.get("yt_dlp.version"), "__version__", None)),
        "qualities": qualities,
        "candidates": candidates,
    }


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("--kind", required=True)
    parser.add_argument("--url", required=True)
    parser.add_argument("--timeout", type=float, default=18)
    parser.add_argument("--max-candidates", type=int, default=8)
    parser.add_argument("--quality-id")
    parser.add_argument("--cookie-file")
    parser.add_argument("--js-runtime")
    parser.add_argument("--proxy")
    return parser


def main() -> int:
    args = build_parser().parse_args()
    if args.kind != "youtube-video":
        return emit({"ok": False, "code": "unsupported_kind", "user_message": "不支持的 YouTube 链接类型"})
    return emit(resolve(
        args.url,
        max(5.0, min(args.timeout, 60.0)),
        max(1, min(args.max_candidates, 16)),
        args.quality_id,
        pathlib.Path(args.cookie_file) if args.cookie_file else None,
        pathlib.Path(args.js_runtime) if args.js_runtime else None,
        args.proxy,
    ))


if __name__ == "__main__":
    raise SystemExit(main())
