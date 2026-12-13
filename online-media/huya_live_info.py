"""Huya web living-info: dynamic tiers, access state and transport identity.

Wire fields follow Huya main3 GetLivingInfoReq/BeginLiveNotice/MultiStreamInfo.
No credentials or signed URLs are logged. Failure leaves the page fallback intact.
"""
from __future__ import annotations

import struct
import time
from http.cookies import SimpleCookie

import requests

from platform_live_danmaku import (
    TarsReader, tars_head, tars_int, tars_string, tars_bytes, tars_struct,
)

MAX_RESPONSE = 256 * 1024
# Official room/2610101432/vplayer.js compatibility ratios. mpv can decode
# native HDR (8192), so keep its original ratio even when browser enhancement
# support (16384) is also set. 20100 -> 19200 would silently serve 8-bit SDR.
ENHANCED_RATIOS = {4100: 17200, 4200: 17100, 20100: 19200, 4300: 17300, 14100: 14200}
SDR_COMPAT_ID = f'{ENHANCED_RATIOS[20100]}k'
HEVC_TYPES = {1, 4, 6, 8}


def tier_id(tier):
    rate = int(tier['iBitRate'])
    return 'source' if rate == 0 else f'{rate}k'


def transport(tier):
    """Return URL ratio and codec; semantic tier id stays unchanged."""
    rate = int(tier['iBitRate'])
    hevc = int(tier.get('iCodecType', 0)) in HEVC_TYPES
    if hevc and int(tier.get('iHEVCBitRate', -1)) >= 0:
        rate = int(tier['iHEVCBitRate'])
    flags = int(tier.get('iCompatibleFlag', 0))
    if flags & 16384 and not flags & 8192:
        rate = ENHANCED_RATIOS.get(rate, rate)
    return rate, 265 if hevc else 264


def with_4k_sdr_compat(tiers):
    """Expose official enhanced 4K separately, preserving native HDR transport.

    Only derive a choice when the room offers native 20100 HEVC and the
    browser-enhancement flag. Other tiers and the HTML fallback stay intact;
    this is a table expansion, with no extra network probe or saved preference.
    """
    result = list(tiers)
    compat_rate = ENHANCED_RATIOS[20100]
    if any(int(row['iBitRate']) == compat_rate for row in result):
        return result
    for index, row in enumerate(result):
        if (int(row['iBitRate']) == 20100
                and int(row.get('iCompatibleFlag', 0)) & 16384
                and transport(row) == (20100, 265)):
            result.insert(index + 1, {
                **row,
                'sDisplayName': '4K SDR 兼容',
                'iBitRate': compat_rate,
                'iHEVCBitRate': compat_rate,
                'iCompatibleFlag': 0,
                '_sdr_compat': True,
            })
            break
    return result


def request_packet(presenter, cookie=''):
    cookies = SimpleCookie()
    cookies.load(cookie)
    uid = 0
    for key in ('udb_uid', 'yyuid'):
        item = cookies.get(key)
        if item and item.value.isdigit():
            uid = int(item.value)
            break
    user = (tars_int(0, uid) + tars_string(3, 'webh5&0.1.0&websocket')
            + tars_string(4, cookie))
    req = tars_struct(0, tars_struct(0, user) + tars_int(3, presenter))
    mapping = (tars_head(0, 8) + tars_int(0, 1)
               + tars_string(0, 'tReq') + tars_bytes(1, req))
    body = (tars_int(1, 3) + tars_int(2, 0) + tars_int(3, 0) + tars_int(4, 1)
            + tars_string(5, 'liveui') + tars_string(6, 'getLivingInfo')
            + tars_bytes(7, mapping) + tars_int(8, 2000)
            + tars_head(9, 8) + tars_int(0, 0) + tars_head(10, 8) + tars_int(0, 0))
    return struct.pack('>I', len(body) + 4) + body


def parse_tiers(data):
    if not 4 < len(data) <= MAX_RESPONSE or struct.unpack('>I', data[:4])[0] != len(data):
        raise ValueError('invalid living-info packet size')
    packet = TarsReader(data[4:])
    if packet.read_int(1) != 3:
        raise ValueError('unsupported living-info version')
    reader = TarsReader(packet.read_bytes(7))
    if reader._find(0) != 8:
        raise ValueError('missing living-info map')
    count = reader._length()
    if count > 16:
        raise ValueError('oversized living-info map')
    response = None
    for _ in range(count):
        key, value = reader.read_string(0), reader.read_bytes(1)
        if key == 'tRsp':
            response = TarsReader(value).read_struct(0)
    if not response:
        raise ValueError('missing living-info response')
    living = TarsReader(response)
    if living.read_int(0) != 1:
        return []
    notice = TarsReader(living.read_struct(1))
    if notice._find(17) != 9:
        raise ValueError('missing living-info tiers')
    count = notice._length()
    if not 0 < count <= 64:
        raise ValueError('invalid living-info tier count')
    tiers = []
    for _ in range(count):
        row = TarsReader(notice.read_struct(0))
        item = {'sDisplayName': row.read_string(0)}
        for tag, key, default in ((1, 'iBitRate', -1), (2, 'iCodecType', 0),
                                 (3, 'iCompatibleFlag', 0), (4, 'iHEVCBitRate', -1),
                                 (5, 'iEnable', 1), (6, 'iEnableMethod', 0)):
            item[key] = row.read_int(tag, default)
        row.read_string(7)
        item['sTipText'] = row.read_string(8)
        item['sTagText'] = row.read_string(9)
        row.read_string(10)
        item['iFrameRate'] = row.read_int(11)
        item['iSortValue'] = row.read_int(12)
        if not 0 <= item['iBitRate'] <= 100000 or not item['sDisplayName']:
            raise ValueError('invalid living-info tier')
        tiers.append(item)
    return tiers


def fetch_tiers(http, presenter, timeout=2.0):
    if not presenter:
        return None
    try:
        # Only cookies scoped to Huya's web origin enter the WUP user struct.
        prepared = requests.Request('GET', 'https://www.huya.com/').prepare()
        cookie = requests.cookies.get_cookie_header(http.cookies, prepared) or ''
        deadline = time.monotonic() + timeout
        with http.post('https://cdnws.api.huya.com/?baseinfo=default',
                       data=request_packet(int(presenter), cookie),
                       headers={'Content-Type': 'application/octet-stream',
                                'Origin': 'https://www.huya.com',
                                'Referer': 'https://www.huya.com/'},
                       timeout=timeout, stream=True, allow_redirects=False) as response:
            response.raise_for_status()
            data = bytearray()
            for chunk in response.iter_content(8192):
                data.extend(chunk)
                if len(data) > MAX_RESPONSE or time.monotonic() > deadline:
                    raise ValueError('living-info response limit')
            return parse_tiers(bytes(data))
    except Exception:
        # No exception text: it can contain an authenticated request or URL.
        return None
