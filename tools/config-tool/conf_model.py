"""mpv 配置文件解析与安全写回。

设计目标：
- 只修改目标行，保留原有注释、空行、区块标题和行顺序；
- 支持 `key=value`、`key = value`、以及不带 `=` 的开关（如 no-border）；
- 识别注释掉的选项（#key=value），允许在界面里重新启用；
- 保存前自动备份，原子替换，避免写坏配置。

本模块不依赖 Qt，可单独测试。
"""

from __future__ import annotations

import os
import re
import shutil
import tempfile
import time
from dataclasses import dataclass, field
from pathlib import Path

# 常见选项的已知取值，用于生成下拉框（仍允许自由输入）
ENUMS: dict[str, list[str]] = {
    "vo": ["gpu-next", "gpu", "libmpv", "null", "dmabuf-wayland", "drm"],
    "gpu-api": ["opengl", "vulkan", "auto"],
    "gpu-context": ["auto", "wayland", "waylandvk", "x11", "x11vk", "drm", "displayvk"],
    "hwdec": ["no", "auto", "auto-safe", "auto-copy", "auto-copy-safe", "yes",
              "nvdec", "nvdec-copy", "vaapi", "vaapi-copy", "vulkan", "vulkan-copy"],
    "ao": ["pipewire", "pulse", "alsa", "sdl", "null"],
    "video-sync": ["audio", "display-resample", "display-resample-vdrop",
                   "display-resample-desync", "display-tempo", "desync"],
    "interpolation": ["no", "yes", "linear", "mitchell", "gaussian",
                      "catmull_rom", "bicubic_fast", "spline16", "spline36",
                      "spline64", "lanczos", "ewa_lanczos"],
    "scale": ["bilinear", "bicubic", "spline16", "spline36", "lanczos",
              "ewa_lanczos", "ewa_lanczossharp", "fsrcnnx", "nnedi3"],
    "screenshot-format": ["jpg", "jpeg", "png", "webp", "jxl", "avif"],
    "screenshot-target": ["window", "video", "subtitles"],
    "ontop": ["no", "yes", "always", "playing"],
    "osd-level": ["0", "1", "2", "3"],
    "sub-auto": ["no", "exact", "fuzzy", "all"],
    "audio-channels": ["auto", "mono", "stereo", "2.1", "5.1", "7.1"],
    "deband": ["yes", "no"],
    "profile": ["", "fast", "default", "high-quality"],
    "level": ["trace", "debug", "verbose", "status", "info", "warn", "error", "fatal", "no"],
    "render_mode": ["auto", "overlay", "ass-track"],
}

BOOL_WORDS = {"yes", "no", "true", "false", "1", "0", "auto"}

# 明确按路径处理的选项名（另外还会根据值是否像路径推断）
PATH_KEYS = {
    "log-file", "screenshot-directory", "watch-later-dir", "gpu-shader-cache-dir",
    "icc-profile", "sub-fonts-dir", "sub-font", "audio-file", "input-conf",
    "input-ipc-server", "tls-ca-file", "external-file", "script",
    "cover-art-file", "ytdl-raw-options",
}

# 选项名 -> (中文分组名, 简短说明)；用于界面上的友好标签
FILE_LABELS = {
    "base.conf": ("基础与解码", "播放器核心、解码、功能、元数据、日志"),
    "osd.conf": ("OSD", "屏幕提示、字体、位置"),
    "video.conf": ("视频", "渲染、ICC/HDR、缩放、去色带"),
    "audio.conf": ("音频", "输出设备、声道、音量"),
    "subtitles.conf": ("字幕", "字幕渲染、字体、轨道选择"),
    "screenshots.conf": ("截图", "格式、质量、保存路径"),
    "scripts.conf": ("脚本与滤镜", "脚本加载、滤镜、着色器"),
    "general.conf": ("通用参数", "其他补充参数"),
    "profiles.conf": ("配置组", "可手动切换的 profile"),
    "auto-profiles.conf": ("条件配置组", "按文件条件自动激活的 profile"),
    "log_rotate.conf": ("日志与级别", "日志路径、文件级别、保留份数与大小"),
    "online_media.conf": ("在线媒体", "解析器、直播、Cookie 路径"),
    "uosc.conf": ("uosc 界面", "界面元素、时间轴、快捷键"),
    "uosc_danmaku.conf": ("弹幕", "弹幕渲染与样式"),
    "thumbfast.conf": ("缩略图", "缩略图生成"),
    "stats.conf": ("统计信息", "统计叠加层"),
    "auto_shader_vram.conf": ("显存自适应着色器", "按显存自动切换着色器"),
    "slicing_copy.conf": ("片段剪切", "剪切片段的保存目录与编码选项"),
    "mpv_animated.conf": ("动图导出", "GIF/WebP 输出目录、格式、质量与大小上限"),
    "autosubsync.conf": ("字幕同步", "ffmpeg / ffsubsync / alass 路径"),
    "chapter_make_read.conf": ("章节读写", "章节文件目录"),
    "startup_format_logos.conf": ("启动格式标志", "标志素材目录"),
}

# 需要文件选择器（而不是目录选择器）的键
FILE_KEYS = {
    "log-file", "icc-profile", "sub-font", "input-conf", "tls-ca-file",
    "external-file", "script", "cover-art-file",
    "youtube_js_runtime", "youtube_ytdl", "youtube_resolver",
    "python_runtime", "bilibili_cookie_file", "douyu_cookie_file",
    "youtube_cookie_file", "bilibili_cookie_file", "mpv_path",
}

DIR_KEYS = {
    "dir", "directory", "screenshot-directory", "watch-later-dir",
    "gpu-shader-cache-dir", "sub-fonts-dir", "cache-dir", "config-dir",
    "log_dir", "log_path", "shader_cache_dir", "fonts_dir", "screenshot_dir",
    "target_dir", "history_dir", "global_chapters_dir", "asset_dir",
}

_QUOTE_RE = re.compile(r'^\s*(["\'])(.*)\1\s*$', re.S)
_INLINE_COMMENT_RE = re.compile(r"(?<!\\)\s+#")


@dataclass
class Entry:
    file: "ConfFile"
    line_no: int
    raw: str
    key: str
    value: str
    enabled: bool
    quoted: bool = False
    quote_char: str = '"'
    section: str = ""
    profile: str = ""
    note: list[str] = field(default_factory=list)
    original_value: str = ""
    original_enabled: bool = True
    kind: str = "text"

    # ---- 编辑状态 ----
    @property
    def dirty(self) -> bool:
        return self.value != self.original_value or self.enabled != self.original_enabled

    def set_value(self, value: str, enabled: bool | None = None) -> None:
        self.value = value
        if enabled is not None:
            self.enabled = enabled
        self._rebuild_raw()

    def set_enabled(self, enabled: bool) -> None:
        if enabled == self.enabled:
            return
        self.enabled = enabled
        self._rebuild_raw()

    def reset(self) -> None:
        self.value = self.original_value
        self.enabled = self.original_enabled
        self._rebuild_raw()

    def _rebuild_raw(self) -> None:
        if not self.enabled:
            prefix = "#"
        else:
            prefix = ""
        value = self.value
        if self.quoted or _needs_quotes(value):
            q = self.quote_char if self.quoted else '"'
            value = q + _escape_value(value, q) + q
        line = f"{prefix}{self.key}={value}"
        # 保留原来行尾的行内注释
        comment = _extract_inline_comment(self.raw, self.enabled)
        if comment:
            line += "  # " + comment
        self.raw = line


class ConfFile:
    """一个 mpv/script-opts 配置文件。"""

    def __init__(self, path: Path, relative: Path):
        self.path = path
        self.relative = relative
        self.lines: list[str] = []
        self.entries: list[Entry] = []
        self.sections: list[str] = []
        self._load()

    # ---------- 读取 ----------
    def _load(self) -> None:
        text = self.path.read_text(encoding="utf-8", errors="replace")
        # 统计原始换行符，保存时沿用
        self.lines = text.splitlines()
        self.entries = []
        self.sections = []
        section = ""
        profile = ""
        pending_note: list[str] = []
        last_entry: Entry | None = None

        for idx, raw in enumerate(self.lines):
            stripped = raw.strip()
            if not stripped:
                pending_note = []
                last_entry = None
                continue

            if stripped.startswith("#") and not _LOOKS_LIKE_OPTION.match(stripped):
                title = _section_title(stripped)
                if title:
                    section = title
                    profile = ""
                    self.sections.append(title)
                    pending_note = []
                    last_entry = None
                else:
                    pending_note.append(_clean_comment(stripped))
                continue

            if stripped.startswith("[") and stripped.endswith("]"):
                profile = stripped[1:-1].strip()
                last_entry = None
                pending_note = []
                continue

            parsed = _parse_line(raw)
            if not parsed:
                pending_note = []
                continue

            enabled, key, value, quoted, quote_char = parsed
            entry = Entry(
                file=self, line_no=idx, raw=raw, key=key, value=value,
                enabled=enabled, quoted=quoted, quote_char=quote_char,
                section=section, profile=profile,
            )
            entry.original_value = value
            entry.original_enabled = enabled
            entry.kind = infer_kind(key, value)
            inline_note = _extract_inline_comment(raw, enabled)
            if inline_note:
                entry.note = [inline_note]
            pending_note = []
            self.entries.append(entry)
            last_entry = entry

        # 把条目后面紧跟的说明注释归入 note
        self._attach_trailing_notes()

    def _attach_trailing_notes(self) -> None:
        by_line = {e.line_no: e for e in self.entries}
        for entry in self.entries:
            notes: list[str] = []
            i = entry.line_no + 1
            while i < len(self.lines):
                s = self.lines[i].strip()
                if not s:
                    i += 1
                    if notes:
                        break
                    continue
                if s.startswith("#") and not _LOOKS_LIKE_OPTION.match(s):
                    if _section_title(s):
                        break
                    notes.append(_clean_comment(s))
                    i += 1
                    continue
                break
            if notes:
                entry.note.extend(n for n in notes if n)

    # ---------- 查询 ----------
    def all_entries(self, key: str) -> list[Entry]:
        return [e for e in self.entries if e.key == key]

    def get(self, key: str, default: str = "") -> str:
        for e in self.entries:
            if e.key == key and e.enabled:
                return e.value
        return default

    def dirty_entries(self) -> list[Entry]:
        return [e for e in self.entries if e.dirty]

    @property
    def dirty(self) -> bool:
        return any(e.dirty for e in self.entries)

    # ---------- 保存 ----------
    def to_text(self) -> str:
        lines = list(self.lines)
        for entry in self.entries:
            if entry.line_no < len(lines):
                lines[entry.line_no] = entry.raw
        text = "\n".join(lines)
        if self.lines and self.path.read_text(encoding="utf-8", errors="replace").endswith("\n"):
            text += "\n"
        return text

    def save(self, backup_dir: Path | None = None) -> Path | None:
        """备份并原子写回。返回备份文件路径（若创建了备份）。"""
        backup_path = None
        if backup_dir is not None and self.dirty:
            backup_path = backup_dir / self.relative
            backup_path.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(self.path, backup_path)

        data = self.to_text().encode("utf-8")
        fd, tmp = tempfile.mkstemp(prefix=".mpv-conf-", dir=str(self.path.parent))
        try:
            with os.fdopen(fd, "wb") as fh:
                fh.write(data)
                fh.flush()
                os.fsync(fh.fileno())
            shutil.copymode(self.path, tmp)
            os.replace(tmp, self.path)
        finally:
            if os.path.exists(tmp):
                os.unlink(tmp)

        # 重新加载，更新行号与原始值
        self._load()
        return backup_path


# ---------------------------------------------------------------------------
# 解析辅助
# ---------------------------------------------------------------------------

_LOOKS_LIKE_OPTION = re.compile(
    r"^#\s*([A-Za-z][A-Za-z0-9_.-]*)(\s*=\s*(.*))?$"
)
_OPTION_LINE = re.compile(
    r"^\s*([A-Za-z][A-Za-z0-9_.-]*)(?:\s*=\s*(.*))?$"
)


def _section_title(line: str) -> str:
    """识别区块标题行，返回标题；不是标题则返回空串。"""
    if re.fullmatch(r"#{4,}", line):
        return ""
    m = re.match(r"^##⇘⇘\s*(.+)$", line)
    if m:
        return m.group(1).strip()
    # 形如 "# 基础 #" / "## 功能 ##"
    m = re.match(r"^#{1,3}\s*(.+?)\s*#+\s*$", line)
    if m and len(m.group(1)) <= 24:
        return m.group(1).strip()
    return ""


def _clean_comment(line: str) -> str:
    text = line.lstrip("#⇘ ").strip()
    return text


def _parse_line(raw: str):
    """解析一行，返回 (enabled, key, value, quoted, quote_char) 或 None。"""
    stripped = raw.lstrip()
    if not stripped:
        return None
    enabled = True
    content = stripped
    if content.startswith("#"):
        enabled = False
        content = content.lstrip("#").strip()
    m = _OPTION_LINE.match(content)
    if not m:
        # 无 "=" 的开关，如 "no-border    # 说明"
        bare = re.match(r"^\s*([A-Za-z][A-Za-z0-9_.-]*)\s*(?:#.*)?$", content)
        if bare and enabled:
            return True, bare.group(1), "yes", False, '"'
        return None
    key = m.group(1)
    rest = m.group(2)
    if rest is None:
        if not enabled:
            # 形如 "#fullscreen" 的注释选项，视为未启用，值 unknown
            return None
        return True, key, "yes", False, '"'

    value = _strip_inline_comment(rest).strip()
    quoted = False
    quote_char = '"'
    qm = _QUOTE_RE.match(value)
    if qm:
        quoted = True
        quote_char = qm.group(1)
        value = qm.group(2)
    return enabled, key, value, quoted, quote_char


def _strip_inline_comment(value: str) -> str:
    """去掉值后面的行内注释（# 前需有空白，且不在引号内）。"""
    in_quote = None
    escaped = False
    for i, ch in enumerate(value):
        if escaped:
            escaped = False
            continue
        if ch == "\\":
            escaped = True
            continue
        if in_quote:
            if ch == in_quote:
                in_quote = None
            continue
        if ch in ('"', "'"):
            in_quote = ch
            continue
        if ch == "#" and (i == 0 or value[i - 1].isspace()):
            return value[:i]
    return value


def _extract_inline_comment(raw: str, was_enabled: bool) -> str:
    content = raw.lstrip()
    if content.startswith("#"):
        content = content.lstrip("#").strip()
    if "=" not in content:
        m = re.match(r"^\s*[A-Za-z][A-Za-z0-9_.-]*\s+#\s*(.*)$", content)
        return m.group(1).strip() if m else ""
    _, _, rest = content.partition("=")
    stripped = _strip_inline_comment(rest)
    if stripped == rest:
        return ""
    return rest[len(stripped):].lstrip(" #").strip()


def _needs_quotes(value: str) -> bool:
    return bool(value) and any(ch in value for ch in ' \t;#"') and not value.startswith("${")


def _escape_value(value: str, quote: str) -> str:
    value = value.replace("\\", "\\\\")
    if quote == '"':
        value = value.replace('"', '\\"')
    else:
        value = value.replace("'", "\\'")
    return value


def infer_kind(key: str, value: str) -> str:
    if key in ENUMS:
        return "enum"
    if key in FILE_KEYS or key.endswith(("_file", "-file")):
        return "file"
    if key in DIR_KEYS or key.endswith(("_dir", "-dir")) or "directory" in key:
        return "dir"
    if key in PATH_KEYS:
        return "path"
    if key in ("path", "file") or key.endswith(("_path", "-path")):
        return "file"
    if value.lower() in ("yes", "no"):
        return "bool"
    if re.fullmatch(r"[-+]?\d+", value):
        return "int"
    if re.fullmatch(r"[-+]?\d*\.\d+", value):
        return "float"
    if re.fullmatch(r"#[0-9A-Fa-f]{6,8}", value):
        return "color"
    return "text"


def expand_path(value: str, config_dir: Path) -> str:
    """展开 mpv 的 ~~/ → 配置目录，~/ → home。"""
    if not value:
        return value
    v = value.strip().strip('"').strip("'")
    if v.startswith("~~/"):
        return str(config_dir / v[3:])
    if v == "~~":
        return str(config_dir)
    if v.startswith("~/"):
        return str(Path.home() / v[2:])
    return v


def short_path(value: str, config_dir: Path, home: Path) -> str:
    v = expand_path(value, config_dir)
    try:
        p = Path(v)
        rel = os.path.relpath(p, home)
        if not rel.startswith(".."):
            return "~/" + rel
    except Exception:
        pass
    return v


# 面向开发者/底层实现的选项：配置工具默认折叠，勾选"显示高级项"后可见
ADVANCED_PREFIXES = (
    "vd-lavc-", "vd-queue-", "opengl-", "vulkan-", "libplacebo-",
    "demuxer-lavf-", "stream-lavf-", "hwdec-",
)
ADVANCED_KEYS = {
    "vd", "fbo-format", "gpu-dumb-mode", "gpu-debug", "debug", "verbose",
}


def is_advanced(entry: "Entry") -> bool:
    key = entry.key
    if key in ADVANCED_KEYS:
        return True
    return any(key.startswith(prefix) for prefix in ADVANCED_PREFIXES)


def backup_dir_for(config_dir: Path) -> Path:
    return config_dir / ".config-tool" / "backup" / time.strftime("%Y%m%d-%H%M%S")


def prune_backups(root: Path, keep: int = 10) -> None:
    if not root.is_dir():
        return
    dirs = sorted([d for d in root.iterdir() if d.is_dir()], key=lambda d: d.name)
    for old in dirs[:-keep]:
        shutil.rmtree(old, ignore_errors=True)
