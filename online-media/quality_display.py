"""清晰度菜单的统一展示层。

各平台解析器只负责把「事实」拿出来——这一档真实的分辨率、编码、帧率、码率及其
可信度来源，以及它到底是不是主播的真实源流——至于怎么写给人看，由这里统一决定。
这样五个平台共用同一套字段顺序与词表，接新平台时只要给事实，不必再抄一遍拼装逻辑。

规范化直播格式：``档位 · 分辨率 · [HDR] · 帧率 · 编码 · [备用线路 N] · 协议 · 码率``。
未启用规范化策略的直播及点播保留既有格式。
取不到的项整栏省略，不占位、不补默认值：菜单上少一栏是信息不足，写错一栏是撒谎。

几条口径（细节见各函数）：

- 分辨率：标准宽高对写简写（``1920×1080`` → ``1080p``），非标准/特殊画幅保留
  ``宽×高``，只有高度时退回平台自己的写法。
- 帧率：只归一明确的标准写法（NTSC 小数、标准值 ±0.1 内的实测抖动、同房 59/60 交替
  的平台动态值）；``63`` / ``94`` / ``113`` 这类偏离值原样保留，要写成 60 得由数据源
  层拿出证据，展示层不用宽容差替异常数据下结论。瞬时测量值不作为档位属性。
- 码率：清晰度菜单显示“档位稳定参考值”，不是当前瞬时吞吐，也不承诺是硬上限。平台
  质量档位字段/可靠声明值写普通数字；realtime average / 稳定窗口实测写 ``≈``；只从
  套餐名里解析出的数字写「标称」。一个值都取不到就整栏省略，绝不写 ``--``、绝不借
  别的档的值。
- 协议：``HLS`` / ``FLV`` / ``DASH``；规范化直播放在码率前，其它调用保留既有顺序。
- HDR：直播默认保留既有格式；适配器可启用 ``normalize_live_label``，按「档位 · 分辨率 ·
  HDR类型/档位HDR字样 · 帧率 · 编码 · 封装 · 码率」展示。平台名称中的HDR不写入真实 ``facts.hdr``。
- 菜单顺序（``sort_menu_options``）：与默认播放共用“真实规格优先”的主原则——真实
  分辨率 → 帧率优先；编码只用于同主规格下的稳定展示分组，可靠码率只在同编码体系内
  比较，确认 source 只作为完全同规格/同编码/同码率时的最终平局项。平台档位名（``原画`` /
  ``蓝光`` / ``2K`` / ``超清``）一律不参与排序。**这里只重排菜单项**，不碰
  ``quality_id``、线路地址、CDN fallback 与候选起播顺序；当前正在播放的档位也只高亮，
  不置顶。

只用标准库。它会被 resolve_live.py / resolve_bilibili.py / resolve_youtube.py 从
同一个目录直接 import，不该把 streamlink、yt-dlp 那些依赖跟着带进来。
"""

from __future__ import annotations

from dataclasses import dataclass, field
import re
from typing import Any, Iterable

# 分辨率栏统一写「宽×高」（U+00D7）：竖屏直播间（抖音实测 1080×1920）用 1080p
# 那种写法会看不出是横是竖，而这一栏的意义就是能和播放器实际解码的 w×h 直接对照。
RESOLUTION_SEPARATOR = "×"

# 标准分辨率简写表：**精确宽高对命中才换**，不按高度猜。非标准值（1440×1080 这种
# 特殊画幅、540×960 这种竖屏）保留原始宽高——写个对不上的简写比不写更糟。
RESOLUTION_SHORTS = {
    (3840, 2160): "2160p",
    (2560, 1440): "1440p",
    (1920, 1080): "1080p",
    (1600, 900): "900p",
    (1280, 720): "720p",
    (960, 540): "540p",
    (854, 480): "480p",
    (852, 480): "480p",  # Bilibili DASH 常见的 16:9 480p 宽度
    (640, 360): "360p",
}

# 帧率只归一「明确的标准写法」，不做宽范围吸附，分三层：
# ① 标准整数档位（下表）自身命中即原样；
# ② 有明确出处的别名，逐条列出、不靠容差猜：NTSC 小数族（标准值 ÷ 1.001 的固定
#    写法 23.976 / 29.97 / 59.94 / 119.88）与抖音页面那种同房 59/60 交替的动态值；
# ③ 实测抖动容差 ±0.1：斗鱼 9999 那类流真实节奏 59.98 / 60.02 / 60.03 贴在标准值
#    边上，只有这一层用容差，窗口故意收得极窄。
# 63 / 57 / 94 / 113 这类明显偏离值一律原样保留，要显示成 60 必须由数据源/探针层
# 拿出证据（第十二轮那版 6% 容差会把 94 吸成 100、113 吸成 120，等于替异常数据下结论；
# 119.88 距 120 有 0.12，超出 ③ 的窗口，所以它必须由 ② 逐条列出，不能指望容差）。
FPS_STANDARDS = (24.0, 25.0, 30.0, 48.0, 50.0, 60.0, 100.0, 120.0)
FPS_ALIASES = (
    (23.976, 24.0),
    (29.97, 30.0),
    (59.0, 60.0),
    (59.94, 60.0),
    (119.88, 120.0),
)
FPS_NEAR_TOLERANCE = 0.1

# 码率可信度分层。解析层给值和来源，渲染层决定怎么标。
#
# 直播菜单里的数字是“这一清晰度档位的稳定参考值”，不是播放器此刻吞吐/解码出来的
# 瞬时实际码率，也不自动解释为硬上限。VBR 直播在复杂画面/I 帧时短时高于这个数字完全
# 正常；实时值留给 stats。排序只在同编码族、同真实规格下使用可靠的稳定参考值。
BITRATE_TIER = "tier"           # 平台质量档位字段 / 请求 ratio / 稳定目标参考值（菜单写普通数字）
BITRATE_DECLARED = "declared"   # manifest / 流内 metadata 明确声明的视频码率（菜单写普通数字）
BITRATE_MEASURED = "measured"   # 平台 realtime avg / 稳定窗口实测（写 ≈）
BITRATE_NOMINAL = "nominal"     # 仅来自档位名/套餐名里的数字（写「标称」）
BITRATE_DYNAMIC = "dynamic"     # 确认 VBR 且平台不给固定参考值

# 协议词表。http/https 这种没有容器语义的投递方式不写这一栏（返回 None）。
PROTOCOL_HLS = "HLS"
PROTOCOL_FLV = "FLV"
PROTOCOL_DASH = "DASH"


def format_bitrate(bitrate: int) -> str:
    """把 bps 写成菜单里的码率栏。"""
    if bitrate >= 1_000_000:
        return f"{bitrate / 1_000_000:.1f}".rstrip("0").rstrip(".") + " Mbps"
    if bitrate >= 1_000:
        return f"{bitrate / 1_000:.0f} Kbps"
    return f"{bitrate} bps"


def dimension(value: Any) -> int | None:
    """把宽或高归一成整数像素；读不出或者不是正数时返回 None（不去猜）。"""
    try:
        number = float(value)
    except (TypeError, ValueError):
        return None
    if number <= 0:
        return None
    return int(round(number))


def resolution_text(width: Any, height: Any) -> str | None:
    """两个权威字段都在才产出 ``1920×1080``，否则返回 None 交给上层退回平台写法。

    这里给的是**事实**（精确宽高对），写给人看的简写由 ``resolution_short`` 在渲染
    时决定。只有一个高度时**不推算**宽度：``2160p`` 可能是 3840×2160 也可能是别的，
    补出来的数字一旦和实际解码值对不上，这一栏就比不写还糟。
    """
    wide, high = dimension(width), dimension(height)
    if not wide or not high:
        return None
    return f"{wide}{RESOLUTION_SEPARATOR}{high}"


def resolution_from_text(value: Any) -> str | None:
    """把平台自己写的 ``1920x1080`` 归一成 ``1920×1080``；认不出返回 None。

    只认显式的宽高对。``1080p`` 这种只有高度的写法一律不转——那是猜。
    """
    text = str(value or "").strip().lower()
    for separator in ("x", "×", "*"):
        if separator not in text:
            continue
        left, _, right = text.partition(separator)
        converted = resolution_text(left, right)
        if converted:
            return converted
    return None


def resolution_short(value: Any) -> str | None:
    """把分辨率写成人看的那一栏：标准宽高对用简写，其余原样保留。

    ``1920×1080`` → ``1080p``；``1440×1080``（特殊画幅）→ ``1440×1080``；
    ``1080p`` / ``4K`` / ``2K`` 这类平台自己只有高度的写法原样通过（不反推宽度）。
    渲染与「两条线路是不是同一份画质」的判定都走这里，避免一个写成 ``1920×1080``、
    另一个写成 ``1080p`` 而被当成两种分辨率。
    """
    text = str(value or "").strip()
    if not text:
        return None
    return _short_from_pair(text) or text


def _short_from_pair(text: str) -> str | None:
    """``1920×1080``/``1920x1080`` → ``1080p``；非标准宽高对返回规范化的宽×高。"""
    pair = resolution_from_text(text)
    if not pair:
        return None
    wide_text, _, high_text = pair.partition(RESOLUTION_SEPARATOR)
    return RESOLUTION_SHORTS.get((dimension(wide_text), dimension(high_text))) or pair


def normalize_fps(value: Any) -> float | None:
    """把明确的标准/NTSC 帧率写法归一；异常值原样返回，读不出返回 None。

    只在**展示与等价判定**里用：解析层交的原始事实不改。
    ``23.976 → 24``、``29.97 → 30``、``59.94 → 60``、``60.02 → 60``、``119.88 → 120``
    这些有明确出处（标准小数写法、实测抖动、平台动态值）才归一；``63`` / ``94`` /
    ``113`` 这类明显偏离值原样保留——它们该显示成什么，得由数据源层拿证据说话。
    """
    try:
        fps = float(value)
    except (TypeError, ValueError):
        return None
    if fps <= 0:
        return None
    for standard in FPS_STANDARDS:
        if abs(fps - standard) <= 1e-6:
            return standard
    for alias, standard in FPS_ALIASES:
        if abs(fps - alias) <= 1e-6:
            return standard
    nearest = min(FPS_STANDARDS, key=lambda standard: abs(fps - standard))
    if abs(fps - nearest) <= FPS_NEAR_TOLERANCE:
        return float(nearest)
    return fps


def fps_text(value: Any) -> str | None:
    """帧率栏：吸附后写成 ``60 FPS``。"""
    fps = normalize_fps(value)
    if not fps:
        return None
    return f"{fps:g} FPS"


def bitrate_text(bitrate: Any, kind: str | None = None) -> str | None:
    """码率栏：按来源分层标注；取不到值就返回 None（整栏省略，绝不写 ``--``）。

    ``dynamic`` 是「确认是 VBR、平台不给固定目标」，此时不写数字。
    没有 ``kind`` 的老调用点按可靠声明值处理（写数字），与改动前的显示一致。
    """
    if kind == BITRATE_DYNAMIC:
        return "动态码率"
    try:
        amount = int(bitrate) if bitrate else 0
    except (TypeError, ValueError):
        amount = 0
    if not amount:
        return None
    figure = format_bitrate(amount)
    if kind == BITRATE_MEASURED:
        return f"≈{figure}"
    if kind == BITRATE_NOMINAL:
        return f"标称 {figure}"
    return figure


def bitrate_choice(candidates: Iterable[tuple[Any, str]]) -> tuple[int | None, str | None]:
    """按可信度优先级挑第一个可用的码率，**值和来源一起**返回。

    各平台的取值链写成一串 ``(值, 来源)``，可信度从高到低排；这里取第一个非空的，
    顺手把它的来源带上，渲染层就不必再猜这个数字是从哪儿来的。
    """
    for value, kind in candidates:
        if kind == BITRATE_DYNAMIC:
            return None, BITRATE_DYNAMIC
        try:
            amount = int(value) if value else 0
        except (TypeError, ValueError):
            amount = 0
        if amount:
            return amount, kind
    return None, None


def protocol_of(value: Any) -> str | None:
    """把媒体地址 / 平台协议名 / 播放器协议名归一成协议词；认不出返回 None。

    接受三种输入：媒体地址（看路径后缀）、B 站的 ``protocol_name``
    （``http_hls`` / ``http_stream``）、播放器的 ``protocol``
    （``m3u8_native`` / ``http_dash_segments``）。认不出就省略这一栏，不猜；
    ``http``/``https`` 直链没有容器语义，也不算协议。
    """
    text = str(value or "").strip().lower()
    if not text:
        return None
    if "://" in text:
        path = text.split("?", 1)[0].split("#", 1)[0]
        for suffix, name in (
            (".m3u8", PROTOCOL_HLS),
            (".flv", PROTOCOL_FLV),
            (".mpd", PROTOCOL_DASH),
        ):
            if path.endswith(suffix):
                return name
        return None
    if "m3u8" in text or "hls" in text:
        return PROTOCOL_HLS
    if "flv" in text or text == "http_stream":
        return PROTOCOL_FLV
    if "dash" in text or text == "mpd":
        return PROTOCOL_DASH
    return None


@dataclass(frozen=True)
class QualityFacts:
    """一档清晰的展示事实。缺项一律留空，由渲染层整栏省略。"""

    tier: str | None = None          # 平台自己的档位词（已摘掉标称值），没有就不摆
    source: bool = False             # 多信号确认过的主播真实源流
    resolution: str | None = None    # 有真实宽高时是 `1920×1080`，否则平台的写法
    codec: str | None = None         # AVC / HEVC / AV1 / VP9 / VVC
    fps: float | None = None         # 平台声明的原始帧率，吸附在渲染时做
    bitrate: int | None = None       # bps；清晰度档位参考值，不代表当前瞬时吞吐
    bitrate_kind: str | None = None  # 上表的来源标记，None 视为可靠声明值
    hdr: str | None = None
    protocol: str | None = None      # HLS / FLV / DASH，位置由展示策略决定
    alternate: int = 0               # 同一档位的第 N 条兜底线路
    tail: str | None = None          # 平台自己的区分标记
    fallback: str | None = None      # 一个核心字段都取不到时的兜底词
    raw_label: str | None = None     # 平台原始名，只进日志和调试，不参与显示
    normalize_live_label: bool = field(default=False, compare=False)
    # 仅格式策略，不参与语义事实、判重或排序；当前只有虎牙适配器启用。


def _text(value: Any) -> str | None:
    text = str(value or "").strip()
    return text or None


def _tier_text(facts: QualityFacts) -> str | None:
    # 确认是主播源流就统一显示「原画」：虎牙管它叫「蓝光20M」，那是套餐名，既不是
    # 码率也不是画质档。认不出来时 tier 原样保留，绝不替平台改名。
    return "原画" if facts.source else _text(facts.tier)


_PLATFORM_HDR = re.compile(
    r"(?<![A-Za-z0-9])HDR(?:\s*[（(]\s*\d+(?:\.\d+)?\s*M\s*[）)])?(?![A-Za-z0-9])",
    re.IGNORECASE,
)


def _label_head(facts: QualityFacts, *, live: bool) -> tuple[str | None, str | None, str | None]:
    """仅拆展示列；原始tier/HDR与播放、判重事实均不改。"""
    tier = _tier_text(facts)
    resolution = resolution_short(facts.resolution)
    if not live or not facts.normalize_live_label:
        return tier, resolution, None if live else _text(facts.hdr)
    hdr = _text(facts.hdr)  # 已有真实属性优先，不从HEVC或平台名确认HDR。
    platform_hdr = _PLATFORM_HDR.search(_text(facts.tier) or "")
    if platform_hdr:
        if resolution or hdr or facts.source:
            if not facts.source:
                tier = _text(_PLATFORM_HDR.sub("", tier or ""))
            hdr = hdr or "HDR"
        else:
            # 未取得分辨率时保留原名作为兜底。若已有可靠码率，去掉名中套餐数，
            # 避免HDR(10M)与10 Mbps重复；绝不从套餐名产生一个码率值。
            if reliable_bitrate(facts) > 0:
                tier = _PLATFORM_HDR.sub("HDR", tier or "")
    return tier, resolution, hdr


def render_label(facts: QualityFacts, *, live: bool = False) -> str:
    """把事实拼成菜单行。这是全项目唯一一处拼装清晰度标签的地方。

    规范化直播采用档位→分辨率→HDR→帧率→编码→封装→码率，其它调用保持既有顺序。
    """
    parts: list[str] = []
    tier, resolution, hdr = _label_head(facts, live=live)
    codec = _text(facts.codec)
    fps = fps_text(facts.fps)
    bitrate = bitrate_text(facts.bitrate, facts.bitrate_kind)
    normalized_live = live and facts.normalize_live_label
    values = ((tier, resolution, hdr, fps, codec)
              if normalized_live
              else (tier, resolution, codec, hdr, fps, bitrate))
    for value in values:
        if value:
            parts.append(value)
    if not parts and not (normalized_live and bitrate):
        # 一个核心字段都没取到（参数一个都没探到的那一档、只有协议名的兜底线路）：
        # 先用兜底词占住标题位，否则这一行就只剩一个协议名，用户看不出它是什么档。
        parts.append(_text(facts.fallback) or "视频")
    # 尾注是「同一个核心事实之外的区分标记」：B站同档位的第 N 条兜底线路。删掉它，
    # 那几行就只能靠猜。协议排在尾注后；规范化直播将码率放到最后，其它调用沿用旧顺序。
    tail = _text(facts.tail)
    if not tail and facts.alternate:
        tail = f"备用线路 {facts.alternate}"
    if tail:
        parts.append(tail)
    protocol = _text(facts.protocol)
    if protocol:
        parts.append(protocol)
    if normalized_live and bitrate:
        parts.append(bitrate)
    return " · ".join(parts)


def render_summary(facts: QualityFacts) -> str | None:
    """主菜单那一行只写 ``档位 · 分辨率 · 帧率``（例：``原画 · 1080p · 60 FPS``）。

    规范化直播同时保留HDR类型/档位HDR字样，避免摘要丢掉不同档位的区分信息。
    编码、码率、协议、线路这些细节留给展开后的完整行；一项都取不到时返回 None，
    调用方退回完整标签（宁可长一点，也不要空着）。
    """
    parts: list[str] = []
    tier, resolution, hdr = _label_head(facts, live=True)
    for value in (tier, resolution, hdr, fps_text(facts.fps)):
        if value:
            parts.append(value)
    return " · ".join(parts) or None


def confirmed_source(signals: Iterable[bool | None]) -> bool:
    """需要独立证据的平台，用“至少两条已知且全部为真”确认主播源流。

    ``None`` 表示这个信号这次判定不了（字段没给、探针失败），它不参与也不否决。
    该 helper 目前用于抖音/斗鱼等“源流需要额外交叉验证”的路径。虎牙不走这里：
    Streamlink 虎牙插件已把平台 ``iBitRate == 0`` 定义成规范化档位 id ``source``，
    并按最高质量权重处理，因此虎牙的原画身份直接由适配器语义决定。
    """
    known = [signal for signal in signals if signal is not None]
    return len(known) >= 2 and all(known)


def facts_equivalent(left: QualityFacts, right: QualityFacts) -> bool:
    """两条线路的画质是不是同一份——只有等价才谈得上「重复线路」。

    等价键 = 档位 + 分辨率 + 编码 + 帧率（吸附到标准档后）+ HDR + 协议。分辨率、
    编码、帧率任一项缺失或不同都判不等价：认不出就不合并，宁可多留一条兜底线路；
    不同编码的线路实测码率差得很远，更不能仅凭码率大小互相淘汰。

    分辨率与帧率按**展示口径**比：``1920×1080`` 和 ``1080p`` 是同一个分辨率，
    ``59`` 和 ``60`` 是同一档帧率，不该因为平台给的写法不同就当成两条线路。

    HDR 与协议按「空值相等」比：直播平台不是 HDR 就是 SDR，字段缺失是「本来就没有」
    而不是「不知道」，两边都没有就是同类；一边有一边没有则不是重复项。协议同理——
    缺失是「认不出」，两边都认不出才视为同类，**不同的协议绝不合并**。

    码率**不**参与判定——同等情况选码率更高的那条做主线路，是选定之后的事，
    不是判定重复的条件。

    尾注同样不参与：它是「核心事实之外的区分标记」（B站同档的第 N 条兜底线路），
    线路不同但画质等价的候选该不该换个顺序播，交给各平台自己的排序策略
    （`douyin_prefer_low_latency`、虎牙的 HEVC 提档）决定。**等价不等于可以删**：
    调用点只能据此折叠用户看不出区别的重复项，兜底线路一律保留。
    """
    if _text(left.tier) != _text(right.tier):
        return False
    mine, theirs = resolution_short(left.resolution), resolution_short(right.resolution)
    if not mine or not theirs or mine != theirs:
        return False
    mine, theirs = _text(left.codec), _text(right.codec)
    if not mine or not theirs or mine != theirs:
        return False
    mine_fps, theirs_fps = normalize_fps(left.fps), normalize_fps(right.fps)
    if not mine_fps or not theirs_fps or mine_fps != theirs_fps:
        return False
    if _text(left.protocol) != _text(right.protocol):
        return False
    return _text(left.hdr) == _text(right.hdr)


# 同分辨率同帧率时的菜单编码稳定顺序：兼容性优先。这里只决定展示顺序，不改变
# 各平台实际起播/回退策略；VVC 是已识别的正式编码，单独列出，避免与未知编码同桶。
CODEC_ORDER = ("AVC", "HEVC", "AV1", "VVC")

# 排序时算数的码率来源：平台稳定档位参考值、可靠声明值与稳定实测值。仅来自档位名/
# 套餐名的“标称数字”和「动态码率」不参与——拿一个可能错的数字决定谁在上面，比不排
# 更糟。即使是可靠档位参考值，也只允许在同编码族、同真实规格下比较。
RELIABLE_BITRATES = (BITRATE_TIER, BITRATE_DECLARED, BITRATE_MEASURED)


def resolution_dimensions(value: Any) -> tuple[int, int] | None:
    """排序用的 ``(高, 宽)``：只认精确宽高对与 ``1080p`` 这种明写高度的写法。

    拿不到宽度时宽给 ``None``（不按 16:9 换算）。``4K`` / ``2K`` 这类没有确切像素的
    平台缩写返回 None——名次和显示一样，猜不得。
    """
    pair = resolution_from_text(value)
    if pair:
        wide, _, high = pair.partition(RESOLUTION_SEPARATOR)
        return dimension(high), dimension(wide)
    text = str(value or "").strip()
    if len(text) > 1 and text[-1] in "pP" and text[:-1].isdigit():
        return int(text[:-1]), None
    return None


def reliable_bitrate(facts: QualityFacts) -> int:
    """这一档能拿来按码率比较时的值（bps）；来源不可靠时是 0。"""
    if (facts.bitrate_kind or BITRATE_DECLARED) not in RELIABLE_BITRATES:
        return 0
    try:
        return max(0, int(facts.bitrate or 0))
    except (TypeError, ValueError):
        return 0


def playback_primary_key(facts: QualityFacts | None) -> tuple[int, int, float]:
    """实际播放跨档比较的主键：真实分辨率 → FPS，**大者更优**。

    这里故意不放码率与编码。码率只有在调用方确认两条线路属于同一编码族时才有
    可比性；AVC / HEVC / AV1 之间直接比较 Mbps 会把“压缩效率”误当成“画质”。
    """
    if facts is None:
        return (0, 0, 0.0)
    size = resolution_dimensions(facts.resolution)
    height, width = size if size else (0, None)
    return (height, width or 0, float(normalize_fps(facts.fps) or 0.0))


def playback_same_codec_key(facts: QualityFacts | None) -> tuple[int, int]:
    """同真实分辨率、同 FPS、**同编码族**时的平局键：可靠码率 → source。"""
    if facts is None:
        return (0, 0)
    return (reliable_bitrate(facts), 1 if facts.source else 0)


def playback_quality_key(facts: QualityFacts | None) -> tuple[int, int, float, int, int]:
    """兼容用完整质量键；只应在**同编码族**的两条线路之间直接比较。

    完整顺序是：真实分辨率 → FPS → 可靠视频码率 → source。跨编码调用点应先用
    ``playback_primary_key`` 分档，再让各平台自己的编码策略决定 AVC/HEVC/AV1 的
    相对顺序。这样 1440p60 8 Mbps 会胜过 1080p60 20 Mbps，而两个 1080p60 AVC
    档位里会优先 20 Mbps。
    """
    primary = playback_primary_key(facts)
    same_codec = playback_same_codec_key(facts)
    return (*primary, *same_codec)


def menu_order_key(facts: QualityFacts | None) -> tuple[int, int, float, int, int, int]:
    """菜单展示顺序：真实规格优先，source 不再无条件置顶。

    顺序为：真实分辨率 → FPS → 编码稳定顺序 → 同编码可靠码率 → source 平局项。
    把编码放在码率之前，保证 AVC / HEVC / AV1 / VVC 不会直接用 Mbps 横向比较；
    同一编码体系内才让更高的可靠参考码率靠前。

    这与播放侧 ``playback_primary_key`` / ``playback_same_codec_key`` 的主语义一致：
    1440p60 会稳定排在 1080p60 source 前；只有主规格完全相同才继续比较码率/source。
    """
    if facts is None:
        return (0, 0, 0.0, len(CODEC_ORDER), 0, 1)
    size = resolution_dimensions(facts.resolution)
    height, width = size if size else (0, None)
    codec = CODEC_ORDER.index(facts.codec) if facts.codec in CODEC_ORDER else len(CODEC_ORDER)
    return (
        -height,
        -(width or 0),
        -float(normalize_fps(facts.fps) or 0.0),
        codec,
        -reliable_bitrate(facts),
        0 if facts.source else 1,
    )


def sort_menu_options(options: Iterable[dict[str, Any]],
                      facts_of: dict[str, QualityFacts | None]) -> list[dict[str, Any]]:
    """按统一规则重排菜单项：只动展示顺序，id / 地址 / 候选顺序一字不动。

    ``facts_of`` 按菜单项 id 给出这一行的事实（调用点在折叠之后交进来）。切档是按
    ``id`` 在候选里找线路的，与菜单数组的次序无关，所以重排不改变任何一条线路的
    优先级与播放顺序——它只决定用户从上往下看到的次序。正在播的那一档同样只是被
    高亮，不因为「当前选中」而置顶。

    重排发生在**折叠之后**：先折叠，才能保证「哪条重复行被留下」与改动前逐字相同。
    """
    return sorted(options, key=lambda option: menu_order_key(
        facts_of.get(str(option.get("id") or ""))))


def sort_candidates(labelled: Iterable[tuple[QualityFacts | None, dict[str, Any]]],
                    keep: str | None = None) -> list[dict[str, Any]]:
    """兼容旧版本的**候选顺序保持器**（当前仓库无内部调用者）。

    保留函数名是为了避免外部/旧脚本 import 时突然断裂；新代码不要再调用它。
    历史版本曾把菜单画质排序直接套到 ``candidates`` 上，导致一个纯 UI 改动隐式改变
    起播档、CDN fallback 与平台原本的协议/线路优先级。候选顺序属于播放策略，不属于
    展示层；现在这里故意保持输入顺序不变。

    ``keep`` 仅保留在签名里兼容旧代码，不参与重排。真正的显式切档应由解析器本身在
    生成候选时把用户点名的档位放到前面，而不是由展示层二次排序。
    """
    return [candidate for _facts, candidate in labelled]
