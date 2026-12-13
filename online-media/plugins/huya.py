"""
$description Chinese live-streaming platform for live video game broadcasts and individual live streams.
$url huya.com
$type live
$metadata id
$metadata author
$metadata title
"""

from __future__ import annotations

import base64
import hashlib
import random
import re
import time
import sys
from html import unescape as html_unescape
from pathlib import Path
from urllib.parse import parse_qsl, unquote

from streamlink.logger import getLogger
from streamlink.plugin import Plugin, pluginmatcher
from streamlink.plugin.api import validate
from streamlink.stream.http import HTTPStream
from streamlink.utils.url import update_scheme

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from huya_live_info import fetch_tiers, transport, with_4k_sdr_compat


log = getLogger(__name__)


@pluginmatcher(
    re.compile(
        r"https?://(?:www\.)?huya\.com/(?P<channel>[^/?]+)",
    ),
)
class Huya(Plugin):
    QUALITY_WEIGHTS: dict[str, int] = {}

    # Huya exposes the same quality through multiple CDNs. 2025 fixes in both
    # DouyinLiveRecorder and bililive-go converged on TX as the most reliable
    # first choice for the short-stream/2-minute-disconnect class of failures.
    # Keep the other CDNs as fallbacks instead of deleting them.
    _CDN_PRIORITY = {"TX": 4, "HW": 3, "HS": 2, "AL": 1}
    _SOURCE_WEIGHT = 1_000_000_000

    _STREAM_URL_QUERYSTRING_PARAMS = "wsTime", "fm", "ctype", "fs"

    _CONSTANTS = {
        "t": 100,
        "ver": 1,
        "sv": 2401090219,
        "codec": 264,
    }

    @classmethod
    def stream_weight(cls, stream: str) -> tuple[float, str]:
        # Streamlink calls this classmethod, so instance QUALITY_WEIGHTS cannot
        # supply its weights. Decode our stable names, including _alt aliases.
        match = re.fullmatch(r"([a-z]+)\d*_(source|\d+k)(?:_alt\d*)?", stream)
        if match:
            cdn, tier = match.groups()
            weight = cls._SOURCE_WEIGHT if tier == "source" else int(tier[:-1]) * 100
            return weight + cls._CDN_PRIORITY.get(cdn.upper(), 0), "huya"

        return super().stream_weight(stream)

    def _get_streams(self):
        data = self.session.http.get(
            self.url,
            schema=validate.Schema(
                validate.parse_html(),
                validate.xml_xpath_string(".//script[contains(text(),'var hyPlayerConfig = {')][1]/text()"),
                validate.none_or_all(
                    re.compile(r"""(?P<q>"?)stream(?P=q)\s*:\s*(?:"(?P<base64>.+?)"|(?P<json>\{.+?})\s*}\s*;)"""),
                ),
                validate.none_or_all(
                    validate.any(
                        validate.all(
                            validate.get("base64"),
                            str,
                            validate.transform(base64.b64decode),
                        ),
                        validate.all(
                            validate.get("json"),
                            str,
                        ),
                    ),
                    validate.parse_json(),
                    {
                        "data": [
                            {
                                "gameLiveInfo": {
                                    "liveId": str,
                                    "nick": str,
                                    "roomName": str,
                                },
                                "gameStreamInfoList": [
                                    validate.all(
                                        {
                                            "sCdnType": str,
                                            "sStreamName": str,
                                            "sFlvUrl": str,
                                            "sFlvUrlSuffix": str,
                                            "sFlvAntiCode": validate.all(str, validate.transform(html_unescape)),
                                            validate.optional("lPresenterUid"): int,
                                        },
                                        validate.transform(lambda row: (
                                            row["sCdnType"], row["sStreamName"], row["sFlvUrl"],
                                            row["sFlvUrlSuffix"], row["sFlvAntiCode"],
                                            row.get("lPresenterUid", 0))),
                                    ),
                                ],
                            },
                        ],
                        "vMultiStreamInfo": [{"iBitRate": int}],
                    },
                    validate.union_get(
                        ("data", 0, "gameLiveInfo", "liveId"),
                        ("data", 0, "gameLiveInfo", "nick"),
                        ("data", 0, "gameLiveInfo", "roomName"),
                        ("data", 0, "gameStreamInfoList"),
                        "vMultiStreamInfo",
                    ),
                ),
            ),
        )
        if not data:
            return

        self.id, self.author, self.title, streamdata, v_multi_stream_info = data
        self.live_tiers = fetch_tiers(
            self.session.http, streamdata[0][5] if streamdata else 0,
            timeout=min(2.0, float(self.session.get_option("http-timeout") or 2)))
        if self.live_tiers:
            self.live_tiers = with_4k_sdr_compat(self.live_tiers)
            # The web page omits tiers which the live RPC adds (including 4K).
            # iEnable describes the browser's login/promotion UI. Public CDN
            # media may still be available anonymously; let actual media
            # responses decide playback instead of treating UI flags as 403s.
            v_multi_stream_info = self.live_tiers
        # Avoid stale class-level weights if the plugin object is ever reused in
        # a long-lived process/session.
        self.QUALITY_WEIGHTS = {}

        self.session.http.headers.update({
            "Origin": "https://www.huya.com",
            "Referer": "https://www.huya.com/",
        })

        for cdn_type, stream_name, flvurl, suffix, anticode, _presenter in streamdata:
            cdn_type = cdn_type.upper()
            cdn_bonus = self._CDN_PRIORITY.get(cdn_type, 0)
            for v_stream_info in v_multi_stream_info:
                i_bit_rate = v_stream_info["iBitRate"]
                ratio, codec = transport(v_stream_info)
                qs = {k: v for k, v in dict(parse_qsl(anticode)).items() if k in self._STREAM_URL_QUERYSTRING_PARAMS}
                fs = qs.get("fs", "")
                ctype = qs.get("ctype", "huya_live")

                # Huya's TX route has a known short-stream failure mode when the
                # anti-code advertises the app-oriented tars_mp/bhct pair. The
                # established fix is huya_webh5/bgct. Do this BEFORE calculating
                # wsSecret, so the signature and the outgoing ctype agree.
                if cdn_type == "TX":
                    if ctype == "tars_mp":
                        ctype = "huya_webh5"
                    if fs == "bhct":
                        fs = "bgct"

                url = update_scheme("https://", f"{flvurl}/{stream_name}.{suffix}")
                params = self._get_stream_params(
                    qs.get("fm", ""),
                    fs,
                    ctype,
                    qs.get("wsTime", ""),
                    stream_name,
                    ratio,
                )
                params["codec"] = codec
                name = f"{cdn_type.lower()}_{'source' if i_bit_rate == 0 else f'{i_bit_rate}k'}"

                # Preserve quality order first, then CDN preference inside one
                # quality. resolve_live converts this value to float, so avoid
                # sys.maxsize where tiny CDN bonuses would disappear to float
                # precision. One kbps still outweighs every CDN bonus.
                base_weight = self._SOURCE_WEIGHT if i_bit_rate == 0 else i_bit_rate * 100
                self.QUALITY_WEIGHTS[name] = base_weight + cdn_bonus
                yield name, HTTPStream(self.session, url, params=params)

        log.debug("QUALITY_WEIGHTS: %r", self.QUALITY_WEIGHTS)

    def _get_stream_params(self, fm, fs, ctype, ws_time, stream_name, i_bit_rate):
        uid = random.randint(12340000, 12349999)
        convert_uid = (uid << 8 | uid >> (32 - 8)) & 0xFFFFFFFF
        timestamp = int(time.time() * 1000)
        seqid = uid + timestamp
        ws_secret_prefix = base64.b64decode(unquote(fm).encode()).decode().split("_")[0]
        ws_secret_hash = hashlib.md5(f"{seqid}|{ctype}|{self._CONSTANTS['t']}".encode()).hexdigest()
        ws_secret = hashlib.md5(
            f"{ws_secret_prefix}_{convert_uid}_{stream_name}_{ws_secret_hash}_{ws_time}".encode(),
        ).hexdigest()
        params = {
            "wsSecret": ws_secret,
            "wsTime": ws_time,
            "ctype": ctype,
            "fs": fs,
            "seqid": seqid,
            "u": convert_uid,
            "sdk_sid": timestamp,
            "ratio": i_bit_rate,
        }
        params.update(self._CONSTANTS)
        return params


__plugin__ = Huya
