"""Bilibili live plugin override for the vendored Streamlink runtime.

Loaded by ``resolve_live.py`` through ``session.plugins.load_path()``, which
takes priority over the built-in plugin of the same name.  The vendored
``streamlink`` wheel stays byte-identical so it can be re-verified against its
own ``RECORD`` hashes; only this file carries our changes.

Changes against upstream ``streamlink.plugins.bilibili`` (8.5.0):

1. ``_get_api_v2_playinfo()`` asks for a tier instead of upstream's ``qn=0``.
   The upstream value made the endpoint fall back to 蓝光 (400) for a logged-in
   account and to 超清 (250) for an anonymous one, even though the response's
   own ``accept_qn`` advertises 10000.  The tier comes from the plugin's
   ``quality_qn`` constructor argument, which ``resolve_live.py`` sets from the
   user's menu choice; it defaults to 原画 (10000).  The server clamps to the
   highest tier the caller is actually entitled to, so anonymous viewers still
   receive 超清 and never an error, while an entitled account receives 原画.

2. ``_schema_v2_streams`` no longer drops the non-``avc`` codecs that upstream
   filters out, and ``_get_streams()`` names each stream after its codec.

   AV1 and HEVC are alternate encodings of a tier, not extra tiers: measured at
   原画 the same room serves avc 641 kbps, hevc 396 kbps and av1 344 kbps, so an
   AV1 default would silently cost bitrate *and* fall back to software decoding
   on GPUs without an AV1 decoder. ``resolve_live.py`` therefore ranks AVC
   first and offers AV1 as an opt-in menu entry, never as the default.

   Upstream's ``codec_name == "avc"`` filter would delete the AV1 stream before
   the resolver ever saw it, so it is removed here and the policy lives in one
   place (``ordered_streams``). The codec is carried in the *stream name*
   (``hls`` for avc, ``hls_av1``, ``hls_hevc``) because the resolved URLs hide
   it behind a tier-specific token (``_proav1`` at 原画 but ``_av1`` at 蓝光 and
   ``_miniav1`` at 超清), which is not reliably parseable.

   The ``ts`` and ``fmp4`` containers are both kept. ``resolve_live.py`` reads
   the served tier from the ``qn`` query parameter of the resolved URL, and the
   API puts that parameter in ``url_info.extra`` for every container and codec,
   so both are tier-readable.

3. Every yielded stream carries our own ``bilibili_bitrate_bps`` and
   ``bilibili_resolution`` attributes, fed by ``_get_api_v2_playinfo()``'s
   ``media_info`` through ``_codec_bitrate()`` and ``_codec_resolution()``.
   ``_schema_v2_streams`` therefore keeps ``media_info``, which upstream drops.
   The bitrate is per codec, so ``resolve_live.py`` labels each menu line with
   it: avc, hevc and av1 share a tier but not a bitrate, and without the figure
   the lower-bitrate alternates read as equivalent choices rather than the
   sidegrades they are. The API reports ``realtime_avg_bw`` in bytes/s; see
   ``_codec_bitrate`` for the measurement behind the x8 conversion. The UI treats
   it as a realtime/estimated average (``≈``), not a fixed declared bitrate. Both
   figures are things the live manifest cannot supply
   -- it is a media playlist, so there is no ``EXT-X-STREAM-INF`` carrying a
   ``BANDWIDTH`` or a ``RESOLUTION`` -- which is why the API's numbers are
   threaded through instead of being read off the stream.
"""

import re

from bilibili_live_variants import codec_eotf, codec_metadata, eotf_label, is_protected_codec

from streamlink.exceptions import NoStreamsError, PluginError
from streamlink.logger import getLogger
from streamlink.plugin import Plugin, pluginmatcher
from streamlink.plugin.api import validate
from streamlink.stream.hls import HLSStream
from streamlink.stream.http import HTTPStream


log = getLogger(__name__)

# 原画. ``accept_qn`` advertises the tiers a room supports; the endpoint returns
# the highest one this caller may use, so asking for the top tier is safe for
# anonymous viewers as well.
_QN_ORIGINAL = 10000


def _stream_name(codec_name: str, protocol: str = "http_hls", eotf: int | None = 0) -> str:
    """Name a v2 HLS line after its codec.

    AVC keeps upstream's bare ``hls`` name so a caller that knows nothing about
    codecs still gets the same stream it always did; the alternates carry the
    codec explicitly because their URLs cannot be told apart reliably.

    The separator must be ``_``: ``Plugin.streams()`` sanitises names with
    ``re.match(r"([A-z0-9_+]+)", name)`` and keeps only the match, so a hyphen
    would truncate ``hls_av1`` back to ``hls`` and collapse every codec onto one
    name.
    """
    codec_name = str(codec_name or "").lower()
    prefix = "hls" if protocol == "http_hls" else "httpstream_v2"
    name = prefix if codec_name in {"", "avc"} else f"{prefix}_{codec_name}"
    # Streamlink sanitises names before deduplicating them. Preserve the HDR
    # identity here as well as on the object so no SDR/HDR line can overwrite
    # another line before the resolver receives it.
    if eotf in {1, 2}:
        name += "_pq" if eotf == 1 else "_hlg"
    return name


def _codec_qn(codec: dict, url: str) -> int | None:
    try:
        value = int(codec.get("current_qn"))
        if value > 0:
            return value
    except (TypeError, ValueError):
        pass
    match = re.search(r"[?&]qn=(\d+)(?:[&#]|$)", url)
    return int(match[1]) if match else None


def _codec_fps(codec: dict) -> float | None:
    media = codec.get("media_info")
    if not isinstance(media, dict):
        return None
    for key in ("fps", "frame_rate", "framerate"):
        try:
            value = float(media.get(key))
        except (TypeError, ValueError):
            continue
        if 0 < value <= 1000:
            return value
    return None


def _codec_resolution(codec: dict) -> str | None:
    """Measured resolution of one API codec entry; None when it is absent.

    直播的 HLS 清单是媒体清单，没有 ``EXT-X-STREAM-INF`` 的 ``RESOLUTION`` 可读，
    接口自己写在 ``media_info`` 里的宽高是唯一来源（实测每档每编码都带）。

    宽高都在时写精确的 ``1920×1080``（乘号是 U+00D7，与 ``quality_display`` 的
    分辨率栏同一个字符）：这里给的是事实，标准宽高对由展示层缩成 ``1080p``，
    特殊画幅才原样显示，两者都能和播放器实际解码的 w×h 对上。只有高度时退回平台
    自己的叫法（4K/2K/1080p），**不反推宽度**——2160p 是 3840×2160 还是
    4096×2160 无从得知，猜出来的数字和实际解码值对不上。
    """
    media_info = codec.get("media_info")
    if not isinstance(media_info, dict):
        return None
    try:
        height = int(media_info.get("height") or 0)
    except (TypeError, ValueError):
        return None
    if height <= 0:
        return None
    try:
        # 宽度单独读：读不动只是拿不到精确值，退回下面的高度写法，不连高度一起丢。
        width = int(media_info.get("width") or 0)
    except (TypeError, ValueError):
        width = 0
    if width > 0:
        return f"{width}×{height}"
    if height >= 2000:
        return "4K"
    if height >= 1400:
        return "2K"
    return f"{height}p"


def _codec_bitrate(codec: dict) -> int:
    """Realtime average bandwidth of one API codec entry, in bits/s; 0 when absent.

    The live HLS manifest is a media playlist, so there is no
    ``EXT-X-STREAM-INF`` to read a bandwidth from and Streamlink never fills in
    a bitrate of its own. The API's ``realtime_avg_bw`` is the only figure
    available, and it is per codec: the same tier reports a different value for
    avc, hevc and av1.

    The field is **bytes per second**, not bits: six live rooms measured over
    the FLV tag timestamp span land within ~0.3-1.7x of ``realtime_avg_bw * 8``
    (median ~1.0), while reading it as bits/s would put a 720p60 room at
    0.09-0.28 Mbps. The menu therefore multiplies by 8 here, at the one place
    the field is read. The display layer marks it as estimated/measured instead
    of presenting it as a fixed target. Ranking is unaffected: the factor is monotonic, and
    ``ordered_streams`` compares these values only among the encodings of one
    tier (``resolve_bilibili.py``), never against a figure from elsewhere.
    """
    media_info = codec.get("media_info")
    if not isinstance(media_info, dict):
        return 0
    try:
        return int(media_info.get("realtime_avg_bw") or 0) * 8
    except (TypeError, ValueError):
        return 0


@pluginmatcher(
    re.compile(r"https?://live\.bilibili\.com/(?P<channel>[^/?#]+)"),
)
class Bilibili(Plugin):
    _URL_API_V1_PLAYURL = "https://api.live.bilibili.com/room/v1/Room/playUrl"
    _URL_API_V2_PLAYINFO = "https://api.live.bilibili.com/xlive/web-room/v2/index/getRoomPlayInfo"

    SHOW_STATUS_OFFLINE = 0
    SHOW_STATUS_ONLINE = 1
    SHOW_STATUS_ROUND = 2

    def __init__(self, *args, quality_qn: int | None = None, **kwargs):
        super().__init__(*args, **kwargs)
        # Tier to request from the v2 endpoint. Defaults to 原画 so that both an
        # anonymous and an entitled caller receive the best they are allowed.
        self.quality_qn = _QN_ORIGINAL if quality_qn is None else quality_qn

    @classmethod
    def stream_weight(cls, stream: str) -> tuple[float, str]:
        # Stream names carry the protocol and now the codec, but never the tier,
        # so this stays upstream's coarse protocol ordering. It also has to:
        # ``httpstream`` is the retired v1 endpoint, which serves 高清 (qn=150)
        # at every tier yet outranks the v2 lines here. ``ordered_streams``
        # re-ranks by the ``qn`` in the resolved URL and by codec.
        offset = 1 if "_alt" in stream else 0
        if stream.startswith("httpstream"):
            return 4 - offset, stream
        if stream.startswith("hls"):
            return 2 - offset, stream
        return super().stream_weight(stream)

    def _get_api_v1_playurl(self, room_id):
        # This retired endpoint ignores ``quality`` entirely and answers with
        # 高清 (1500) for every caller. It is kept only as a last-resort route;
        # the tier it serves is lower than any ``http_hls`` tier, so
        # ``ordered_streams`` places it after them.
        return self.session.http.get(
            self._URL_API_V1_PLAYURL,
            params={
                "cid": room_id,
                "platform": "web",
                "quality": "4",
            },
            schema=validate.Schema(
                validate.parse_json(),
                validate.any(
                    validate.all(
                        {
                            "code": 0,
                            "data": {
                                "durl": [
                                    validate.all(
                                        {
                                            "url": validate.url(),
                                        },
                                        validate.get("url"),
                                    ),
                                ],
                            },
                        },
                        validate.get(("data", "durl")),
                    ),
                    validate.all(
                        {
                            "code": int,
                        },
                        validate.transform(lambda _: []),
                    ),
                ),
            ),
        )

    @property
    def _schema_v2_streams(self):
        return validate.all(
            [
                {
                    "protocol_name": str,
                    "format": validate.all(
                        [
                            {
                                "format_name": str,
                                "codec": [
                                    {
                                        "codec_name": str,
                                        "base_url": str,
                                        "url_info": [
                                            {
                                                "host": validate.url(),
                                                "extra": str,
                                            },
                                        ],
                                        # Kept so the caller can label each line with
                                        # the bitrate and resolution the encoder
                                        # actually reports. Streamlink keeps only the
                                        # keys a schema names, so without this they
                                        # are dropped.
                                        # These are auxiliary facts, not schema
                                        # gates: preserve their real structure,
                                        # then let the shared metadata reader
                                        # reject unknown values without losing
                                        # the entire playable response.
                                        **{validate.optional(key): object for key in (
                                            "current_qn", "accept_qn", "media_info",
                                            "video_color_info", "eotf", "hdr_type",
                                            "metadata_types", "colorspace", "video_codecs",
                                            "drm", "drm_type", "drm_info", "encrypted",
                                            "is_drm", "is_encrypted",
                                        )},
                                    },
                                ],
                            },
                        ],
                    ),
                },
            ],
            validate.filter(lambda item: item["protocol_name"] in {"http_hls", "http_stream"}),
        )

    def _get_api_v2_playinfo(self, room_id):
        return self.session.http.get(
            self._URL_API_V2_PLAYINFO,
            params={
                "room_id": room_id,
                "no_playurl": 0,
                "mask": 1,
                "qn": self.quality_qn,
                "platform": "web",
                "protocol": "0,1",
                "format": "0,1,2",
                "codec": "0,1,2",
                "eotf": "0,1,2",
                "dolby": 5,
                "panorama": 1,
            },
            schema=validate.Schema(
                validate.parse_json(),
                {
                    "code": 0,
                    "data": {
                        "playurl_info": validate.none_or_all(
                            {
                                "playurl": {
                                    "stream": self._schema_v2_streams,
                                },
                            },
                            validate.get(("playurl", "stream")),
                        ),
                    },
                },
                validate.get(("data", "playurl_info")),
            ),
        )

    def _get_page_playinfo(self):
        # Upstream's primary path. The live room page no longer ships
        # ``window.__NEPTUNE_IS_MY_WAIFU__`` (it exposes __initialState and the
        # __BILIACT_* bags instead), so this returns None and the caller falls
        # back to ``_get_api_v2_playinfo``. Left intact for upstream parity.
        data = self.session.http.get(
            self.url,
            schema=validate.Schema(
                validate.parse_html(),
                validate.xml_xpath_string(".//script[contains(text(),'window.__NEPTUNE_IS_MY_WAIFU__={')][1]/text()"),
                validate.none_or_all(
                    validate.transform(str.replace, "window.__NEPTUNE_IS_MY_WAIFU__=", ""),
                    validate.parse_json(),
                    {
                        "roomInitRes": {
                            "data": {
                                "live_status": int,
                                "playurl_info": validate.none_or_all(
                                    {
                                        "playurl": {
                                            "stream": self._schema_v2_streams,
                                        },
                                    },
                                    validate.get(("playurl", "stream")),
                                ),
                            },
                        },
                        "roomInfoRes": {
                            "data": {
                                "room_info": {
                                    "live_id": int,
                                    "title": str,
                                    "area_name": str,
                                },
                                "anchor_info": {
                                    "base_info": {
                                        "uname": str,
                                    },
                                },
                            },
                        },
                    },
                    validate.union_get(
                        ("roomInfoRes", "data", "room_info", "live_id"),
                        ("roomInfoRes", "data", "anchor_info", "base_info", "uname"),
                        ("roomInfoRes", "data", "room_info", "area_name"),
                        ("roomInfoRes", "data", "room_info", "title"),
                        ("roomInitRes", "data", "live_status"),
                        ("roomInitRes", "data", "playurl_info"),
                    ),
                ),
            ),
        )
        if not data:
            return

        self.id, self.author, self.category, self.title, live_status, streams = data
        if live_status != self.SHOW_STATUS_ONLINE:
            log.info("Channel is offline")
            raise NoStreamsError

        return streams

    def _get_streams(self):
        try:
            http_streams = self._get_api_v1_playurl(self.match["channel"])
        except PluginError:
            # The retired compatibility endpoint must not block modern HDR.
            http_streams = []
        for http_stream in http_streams:
            try:
                status = self.session.http.head(http_stream, raise_for_status=False).status_code
            except PluginError:
                continue
            if status >= 400:
                continue
            yield "httpstream", HTTPStream(self.session, http_stream)

        try:
            hls_streams = self._get_page_playinfo()
        except PluginError:
            hls_streams = None
        if not hls_streams:
            log.debug("Falling back to _get_api_v2_playinfo()")
            hls_streams = self._get_api_v2_playinfo(self.match["channel"])

        for hls_stream in hls_streams or []:
            protocol = hls_stream["protocol_name"]
            for stream_format in hls_stream["format"]:
                for codec in stream_format["codec"]:
                    if is_protected_codec(codec):
                        continue
                    eotf = codec_eotf(codec)
                    name = _stream_name(codec["codec_name"], protocol, eotf)
                    bitrate = _codec_bitrate(codec)
                    resolution = _codec_resolution(codec)
                    for url_info in codec["url_info"]:
                        url = f"{url_info['host']}{codec['base_url']}{url_info['extra']}"
                        stream = (HLSStream if protocol == "http_hls" else HTTPStream)(self.session, url)
                        stream.bilibili_qn = _codec_qn(codec, url)
                        stream.bilibili_codec = str(codec["codec_name"]).lower()
                        stream.bilibili_eotf = eotf
                        stream.bilibili_hdr = eotf_label(eotf)
                        stream.bilibili_fps = _codec_fps(codec)
                        stream.bilibili_color_metadata = codec_metadata(codec)
                        if bitrate:
                            # Our own attribute, not a Streamlink one: the live
                            # manifest is a media playlist with no ``EXT-X-
                            # STREAM-INF`` to read a bandwidth from, so this is
                            # the only figure ``resolve_live.py`` can label the
                            # quality menu with. Every ``url_info`` entry of one
                            # codec is that codec at that tier, so the value
                            # holds for all of them.
                            stream.bilibili_bitrate_bps = bitrate
                        if resolution:
                            # Same reason, same scope: the manifest carries no
                            # ``RESOLUTION`` either, and the menu states the
                            # tier's resolution next to its name.
                            stream.bilibili_resolution = resolution
                        yield name, stream


__plugin__ = Bilibili
