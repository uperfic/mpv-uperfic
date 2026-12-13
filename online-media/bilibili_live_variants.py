"""B 站直播房间与清晰度身份的共享规则；只依赖标准库。

EOTF 是接口事实：0=SDR、1=PQ、2=HLG，None=接口未提供可靠事实。
PQ 只显示为 HDR，不能据此推断 HDR10、HDR Vivid 或杜比视界。
未知色彩信息使用独立 ID，避免与同档同编码的明确 SDR 相互覆盖。
"""

from __future__ import annotations

from collections.abc import Iterable, Mapping
from copy import deepcopy
import re
from typing import Any
from urllib.parse import urlsplit


LIVE_QNS = frozenset({80, 150, 250, 400, 10000, 15000, 20000, 30000})
LIVE_CODECS = frozenset({"avc", "hevc", "av1"})
_EOTF_NAMES = {0: "sdr", 1: "pq", 2: "hlg", None: "unknown"}
_EOTF_VALUES = {value: key for key, value in _EOTF_NAMES.items()}
_ROOM_PATH = re.compile(r"/(?:blanc/)?(?P<room>[0-9]+)/?")
_QUALITY_ID = re.compile(
    r"(?:qn:)?(?P<qn>[1-9][0-9]*)"
    r"(?::eotf:(?P<eotf>sdr|pq|hlg|unknown))?"
    r"(?::codec:(?P<codec>avc|hevc|av1))?"
)


def live_room_token(url: Any) -> str | None:
    """只接受官方直播域名的 /数字 或 /blanc/数字，忽略查询与片段。"""
    if not isinstance(url, str):
        return None
    try:
        parts = urlsplit(url.strip())
        if (parts.scheme.lower() not in {"http", "https"}
                or parts.hostname is None
                or parts.hostname.lower().rstrip(".") != "live.bilibili.com"
                or parts.username is not None or parts.password is not None
                or parts.port not in {None, 80, 443}):
            return None
    except ValueError:
        return None
    match = _ROOM_PATH.fullmatch(parts.path)
    return match.group("room") if match else None


def normalize_eotf(value: Any) -> int | None:
    """归一已知官方枚举和明确文字；不把任意 truthy 值当作 HDR。"""
    if isinstance(value, bool):
        return None
    if isinstance(value, int):
        return value if value in {0, 1, 2} else None
    if isinstance(value, str):
        token = value.strip().lower()
        names = {
            "0": 0, "sdr": 0, "eotf_sdr": 0,
            "1": 1, "pq": 1, "eotf_pq": 1,
            "2": 2, "hlg": 2, "eotf_hlg": 2,
        }
        return names.get(token)
    return None


def codec_eotf(codec: Any) -> int | None:
    """按现代颜色信息、非零 eotf、旧 hdr_type 的顺序读取单条流。

    旧接口可能同时给出默认 eotf=0 和 hdr_type=6，后者明确表示 PQ。
    现代 video_color_info.eotf=0 则是明确 SDR，必须优先于旧字段。
    media_info 中的颜色信息也来自同一条 codec，不从其它变体借用。
    """
    if not isinstance(codec, Mapping):
        return None
    media = codec.get("media_info")
    containers = [codec]
    if isinstance(media, Mapping):
        containers.append(media)
    for container in containers:
        info = container.get("video_color_info")
        if isinstance(info, Mapping):
            eotf = normalize_eotf(info.get("eotf"))
            if eotf is not None:
                return eotf
    eotf = normalize_eotf(codec.get("eotf"))
    if eotf in {1, 2}:
        return eotf
    hdr_type = codec.get("hdr_type")
    if not isinstance(hdr_type, bool):
        if hdr_type in (1, "1", 6, "6"):
            return 1
        if hdr_type in (2, "2"):
            return 2
        if hdr_type == 0 or hdr_type == "0":
            return 0
    return eotf


def eotf_label(eotf: Any) -> str | None:
    """供展示层使用的动态范围事实，未知不显示占位。"""
    return {0: "SDR", 1: "HDR", 2: "HLG HDR"}.get(normalize_eotf(eotf))


def quality_id(qn: int, codec: str = "avc", eotf: int | None = 0) -> str:
    """产生稳定身份；SDR 保留旧 ID，未知与 HDR/HLG 均使用明确后缀。"""
    if not isinstance(qn, int) or isinstance(qn, bool) or qn not in LIVE_QNS:
        raise ValueError("unsupported Bilibili live quality")
    if not isinstance(codec, str) or codec.lower() not in LIVE_CODECS:
        raise ValueError("unsupported Bilibili live codec")
    codec = codec.lower()
    if eotf is not None and normalize_eotf(eotf) is None:
        raise ValueError("unsupported Bilibili live EOTF")
    eotf = normalize_eotf(eotf)
    if eotf == 0:
        return f"qn:{qn}" if codec == "avc" else f"qn:{qn}:codec:{codec}"
    return f"qn:{qn}:eotf:{_EOTF_NAMES[eotf]}:codec:{codec}"


def quality_choice(value: Any) -> tuple[int | None, str | None, int | None]:
    """严格解析用户选择；旧裸数字/未写编码的 ID 保留 codec=None。

    未写 EOTF 的旧 ID 代表旧 SDR 选择，能否兼容未知响应由
    match_quality_id 决定。非法输入返回三项 None，不接受有效前缀后跟垃圾。
    """
    if not isinstance(value, str):
        return None, None, None
    match = _QUALITY_ID.fullmatch(value.strip())
    if not match:
        return None, None, None
    qn = int(match.group("qn"))
    if qn not in LIVE_QNS:
        return None, None, None
    eotf_name = match.group("eotf")
    # 新身份必须同时带 qn: 前缀和编码；避免同一变体产生含糊的多个新 ID。
    if eotf_name and (not value.strip().startswith("qn:") or not match.group("codec")):
        return None, None, None
    return qn, match.group("codec"), _EOTF_VALUES[eotf_name] if eotf_name else 0


def match_quality_id(requested: Any, available_ids: Iterable[str]) -> str | None:
    """返回实际存在的 ID；仅旧 SDR ID 可有条件兼容事实未知的老接口。

    明确 SDR 优先；没有同档同编码 SDR 才允许旧 ID 选择 unknown。
    显式 PQ/HLG/unknown 选择绝不跨 EOTF 回退，调用方应回传返回值作为实际选择。
    """
    qn, codec, eotf = quality_choice(requested)
    if qn is None:
        return None
    available = set(available_ids)
    codec = codec or "avc"
    exact = quality_id(qn, codec, eotf)
    if exact in available:
        return exact
    if eotf == 0 and ":eotf:" not in str(requested):
        unknown = quality_id(qn, codec, None)
        if unknown in available:
            return unknown
    return None


def codec_metadata(codec: Any) -> dict[str, Any]:
    """保留单条 codec 的原始色彩事实，深拷贝避免候选之间污染。"""
    if not isinstance(codec, Mapping):
        return {}
    fields = ("video_color_info", "eotf", "hdr_type", "metadata_types", "colorspace",
              "video_codecs", "drm_type", "drm", "drm_info", "is_drm", "encrypted", "is_encrypted")
    metadata = {key: deepcopy(codec[key]) for key in fields if key in codec}
    media = codec.get("media_info")
    if isinstance(media, Mapping):
        media_color = {key: deepcopy(media[key]) for key in fields if key in media}
        if media_color:
            metadata["media_info"] = media_color
    return metadata


def is_protected_codec(codec: Any) -> bool:
    """只拦接口明确标记的加密流，不从编码、EOTF 或清晰度名称推断 DRM。"""
    if not isinstance(codec, Mapping):
        return False
    false_values = (None, False, 0, "", "0", "false", "none", "clear")
    for key in ("drm_type", "drm", "drm_info", "is_drm", "encrypted", "is_encrypted"):
        if key not in codec:
            continue
        value = codec[key]
        if isinstance(value, str):
            value = value.strip().lower()
        if isinstance(value, Mapping):
            # 非空 DRM 对象只在自己明确声明加密时拦截；许可证字段也是明确证据。
            if is_protected_codec(value) or value.get("license_url") or value.get("license_uri"):
                return True
            continue
        if value not in false_values:
            return True
    return False
