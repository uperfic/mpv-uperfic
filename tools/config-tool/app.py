#!/usr/bin/env python3
"""mpv 图形化配置工具（PySide6）。

按文件/主题浏览 mpv.d 与 script-opts 的参数，提供布尔、枚举、数值、路径、
Cookie 等编辑控件；保存时保留注释与原格式，并自动备份。

用法：
    .venv/bin/python tools/config-tool/app.py
"""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
import time
from dataclasses import dataclass
from pathlib import Path

from PySide6.QtCore import Qt, QUrl, QTimer
from PySide6.QtGui import QDesktopServices, QFont, QFontDatabase
from PySide6.QtWidgets import (
    QApplication, QCheckBox, QComboBox, QDialog, QDialogButtonBox, QFileDialog,
    QFrame, QGridLayout, QGroupBox, QHBoxLayout, QLabel, QLineEdit, QMainWindow,
    QMessageBox, QPushButton, QScrollArea, QSizePolicy, QSplitter, QTableWidget,
    QTableWidgetItem, QTextBrowser, QTreeWidget, QTreeWidgetItem, QVBoxLayout,
    QWidget,
)

sys.path.insert(0, str(Path(__file__).resolve().parent))
import conf_model as cm
from bilibili_login import BilibiliLoginDialog, check_bilibili_status
from douyin_login import DouyinLoginDialog, check_douyin_status


def _config_dir() -> Path:
    """定位 mpv 配置根目录：往上找第一个带 mpv.conf 的目录。"""
    here = Path(__file__).resolve().parent
    for candidate in (here.parent, here.parent.parent, here.parent.parent.parent):
        if (candidate / "mpv.conf").is_file():
            return candidate
    return here.parent.parent


CONFIG_DIR = _config_dir()

MPV_FILES = [
    "base.conf", "osd.conf", "video.conf", "audio.conf", "subtitles.conf",
    "screenshots.conf", "scripts.conf", "general.conf", "profiles.conf",
    "auto-profiles.conf",
]

# 默认精简视图：按功能分组的高频配置
FEATURED_GROUPS = [
    ("窗口与尺寸", [
        ("mpv.d/base.conf", "geometry"),
        ("mpv.d/base.conf", "autofit"),
        ("mpv.d/base.conf", "autofit-larger"),
        ("mpv.d/base.conf", "autofit-smaller"),
        ("mpv.d/base.conf", "window-scale"),
        ("mpv.d/base.conf", "window-maximized"),
        ("mpv.d/base.conf", "auto-window-resize"),
        ("mpv.d/base.conf", "hidpi-window-scale"),
        ("mpv.d/base.conf", "no-border"),
        ("mpv.d/base.conf", "no-title-bar"),
        ("mpv.d/base.conf", "cursor-autohide"),
        ("mpv.d/base.conf", "input-cursor"),
    ]),
    ("播放与解码", [
        ("mpv.d/base.conf", "vo"),
        ("mpv.d/base.conf", "gpu-api"),
        ("mpv.d/base.conf", "hwdec"),
        ("mpv.d/audio.conf", "ao"),
        ("mpv.d/base.conf", "keep-open"),
        ("mpv.d/base.conf", "save-position-on-quit"),
        ("mpv.d/base.conf", "input-ipc-server"),
    ]),
    ("画面", [
        ("mpv.d/video.conf", "scale"),
        ("mpv.d/video.conf", "dscale"),
        ("mpv.d/video.conf", "deband"),
        ("mpv.d/video.conf", "tone-mapping"),
        ("mpv.d/video.conf", "target-peak"),
        ("mpv.d/video.conf", "hdr-compute-peak"),
        ("mpv.d/video.conf", "icc-profile"),
        ("mpv.d/scripts.conf", "glsl-shaders"),
    ]),
    ("声音", [
        ("mpv.d/audio.conf", "audio-device"),
        ("mpv.d/audio.conf", "audio-channels"),
        ("mpv.d/audio.conf", "audio-exclusive"),
        ("mpv.d/audio.conf", "audio-normalize-downmix"),
    ]),
    ("字幕", [
        ("mpv.d/subtitles.conf", "sub-auto"),
        ("mpv.d/subtitles.conf", "sub-font"),
        ("mpv.d/subtitles.conf", "sub-font-size"),
        ("mpv.d/subtitles.conf", "sub-fonts-dir"),
        ("mpv.d/subtitles.conf", "sub-font-provider"),
        ("mpv.d/subtitles.conf", "sub-ass-override"),
        ("script-opts/sub_fonts_dir_auto.conf", "slim"),
    ]),
    ("截图 / 片段 / 动图", [
        ("mpv.d/screenshots.conf", "screenshot-directory"),
        ("mpv.d/screenshots.conf", "screenshot-format"),
        ("mpv.d/screenshots.conf", "screenshot-template"),
        ("script-opts/slicing_copy.conf", "target_dir"),
        ("script-opts/mpv_animated.conf", "dir"),
        ("script-opts/mpv_animated.conf", "type"),
        ("script-opts/mpv_animated.conf", "fps"),
        ("script-opts/mpv_animated.conf", "target_size_kb"),
        ("script-opts/mpv_animated.conf", "quality"),
        ("script-opts/mpv_animated.conf", "loop"),
    ]),
    ("弹幕", [
        ("script-opts/uosc_danmaku.conf", "auto_load"),
        ("script-opts/uosc_danmaku.conf", "render_mode"),
        ("script-opts/uosc_danmaku.conf", "displayarea"),
        ("script-opts/uosc_danmaku.conf", "fontsize"),
        ("script-opts/uosc_danmaku.conf", "opacity"),
        ("script-opts/uosc_danmaku.conf", "fullscreen_blackbar"),
        ("script-opts/uosc_danmaku.conf", "max_screen_danmaku"),
    ]),
    ("在线媒体", [
        ("script-opts/online_media.conf", "enabled"),
        ("script-opts/online_media.conf", "live_danmaku"),
    ]),
    ("日志与界面", [
        ("mpv.d/osd.conf", "osd-font-size"),
        ("mpv.d/osd.conf", "osd-font"),
        ("mpv.d/osd.conf", "osd-fonts-dir"),
        ("mpv.d/base.conf", "msg-level"),
        ("script-opts/log_rotate.conf", "level"),
        ("script-opts/log_rotate.conf", "module_levels"),
        ("script-opts/log_rotate.conf", "filter"),
        ("script-opts/log_rotate.conf", "log_file"),
        ("script-opts/log_rotate.conf", "keep"),
        ("script-opts/log_rotate.conf", "max_size_mb"),
        ("script-opts/log_rotate.conf", "check_interval"),
        ("script-opts/auto_shader_vram.conf", "enabled"),
    ]),
]
FEATURED = {(rel, key) for _, items in FEATURED_GROUPS for rel, key in items}
GROUP_HINTS = {
    "窗口与尺寸": "默认固定 1080p：geometry=1920x1080+50%+50%（居中），竖屏/4:3 视频加黑边。geometry 写了尺寸会覆盖 window-scale/autofit；窗口中手动放大缩小只影响当前文件。Wayland 下位置由合成器决定。",
    "截图 / 片段 / 动图": "截屏、片段和动图分别有独立目录；格式/质量等注释项在对应文件页也可配置。",
    "弹幕": "显示范围过小会让弹幕只出现在画面顶部几行；渲染模式 auto 会自动在原生 ASS 与兼容覆盖层之间选择。",
    "日志与界面": "msg-level 只控制终端输出；日志文件级别由 log_rotate 的 level/module_levels 在运行期过滤。fonts/osd 只放图标字体：libass 会把该目录整份载入每个叠加层，放 CJK 全字库会让内存翻倍；OSD 中文由 fontconfig 回退系统 Noto。",
    "字幕": "字幕字体统一由 fonts.conf 的 fonts/sub 与系统 fontconfig 按需加载（sub-fonts-dir 留空）。视频旁的 Fonts/ 目录由 sub-fonts-dir-auto.lua 逐文件指定：小目录直接用，大目录只链接 .ass 样式引用到的字体，结果缓存在 cache/fonts/。",
}

# 截图 / 片段 / 动图页：只保留各功能的核心配置
MEDIA_GROUPS = [
    ("截屏（视频 > 截屏）", [
        ("mpv.d/screenshots.conf", "screenshot-directory"),
        ("mpv.d/screenshots.conf", "screenshot-format"),
        ("mpv.d/screenshots.conf", "screenshot-template"),
        ("mpv.d/screenshots.conf", "screenshot-png-compression"),
        ("mpv.d/screenshots.conf", "screenshot-jpeg-quality"),
        ("mpv.d/screenshots.conf", "screenshot-webp-quality"),
    ]),
    ("片段剪切（视频 > 片段）", [
        ("script-opts/slicing_copy.conf", "target_dir"),
        ("script-opts/slicing_copy.conf", "overwrite"),
        ("script-opts/slicing_copy.conf", "vcodec"),
        ("script-opts/slicing_copy.conf", "acodec"),
    ]),
    ("动图导出（视频 > 动图）", [
        ("script-opts/mpv_animated.conf", "dir"),
        ("script-opts/mpv_animated.conf", "type"),
        ("script-opts/mpv_animated.conf", "rez"),
        ("script-opts/mpv_animated.conf", "fps"),
        ("script-opts/mpv_animated.conf", "target_size_kb"),
        ("script-opts/mpv_animated.conf", "lossless"),
        ("script-opts/mpv_animated.conf", "quality"),
        ("script-opts/mpv_animated.conf", "loop"),
    ]),
]

# 当前精简视图中会显示的配置文件
FEATURED_RELS = {rel for rel, _ in FEATURED}

COOKIES = [
    ("Bilibili", "online-media/bilibili-cookies.txt",
     "B 站登录态。可直接在下方扫码登录，也可从播放器账号菜单登录或导入 cookies.txt。"),
    ("斗鱼", "online-media/douyu-cookies.txt",
     "斗鱼登录态（原画档位）。可在播放器「账号相关 → 斗鱼账号」登录，或在此导入。"),
    ("抖音", "online-media/douyin-cookies.txt",
     "抖音登录态（直播清晰度）。可在播放器「账号相关 → 抖音账号登录」用浏览器扫码，或在此导入；只读 Firefox 系列浏览器的 Cookie。"),
    ("YouTube", "online-media/youtube-cookies.txt",
     "YouTube 登录态。可在播放器「账号相关 → YouTube 登录验证」获取，或在此导入。"),
]


def mono_font(size: int = 10) -> QFont:
    f = QFontDatabase.systemFont(QFontDatabase.FixedFont)
    f.setPointSize(size)
    return f


def to_portable_path(value: str, config_dir: Path = CONFIG_DIR) -> str:
    """把绝对路径转成 ~~/ 或 ~/ 形式，便于迁移。"""
    value = value.strip()
    if not value or value.startswith(("~~/", "~/")):
        return value
    try:
        p = Path(value).expanduser().resolve()
    except Exception:
        return value
    for base, prefix in ((config_dir.resolve(), "~~/"), (Path.home().resolve(), "~/")):
        try:
            rel = p.relative_to(base)
            return prefix + str(rel)
        except ValueError:
            continue
    return value


@dataclass
class Store:
    config_dir: Path
    files: dict[str, cm.ConfFile]

    @classmethod
    def load(cls, config_dir: Path) -> "Store":
        files: dict[str, cm.ConfFile] = {}
        for name in MPV_FILES:
            p = config_dir / "mpv.d" / name
            if p.is_file():
                files[f"mpv.d/{name}"] = cm.ConfFile(p, Path("mpv.d") / name)
        opts_dir = config_dir / "script-opts"
        if opts_dir.is_dir():
            for p in sorted(opts_dir.glob("*.conf")):
                files[f"script-opts/{p.name}"] = cm.ConfFile(
                    p, Path("script-opts") / p.name)
        return cls(config_dir, files)

    def entries(self) -> list[cm.Entry]:
        out = []
        for f in self.files.values():
            out.extend(f.entries)
        return out

    def dirty_count(self) -> int:
        return sum(len(f.dirty_entries()) for f in self.files.values())


class EntryRow(QWidget):
    """单行配置项：启用开关 + 键名 + 编辑控件 + 路径按钮 + 重置。"""

    def __init__(self, entry: cm.Entry, on_changed, config_dir: Path = CONFIG_DIR,
                 parent=None):
        super().__init__(parent)
        self.entry = entry
        self.on_changed = on_changed
        self.config_dir = config_dir
        self._build()

    def _build(self) -> None:
        e = self.entry
        outer = QVBoxLayout(self)
        outer.setContentsMargins(4, 3, 4, 3)
        outer.setSpacing(1)

        line = QHBoxLayout()
        line.setSpacing(6)

        self.enable = QCheckBox()
        self.enable.setToolTip("勾选=启用；取消=在配置中注释掉")
        self.enable.setChecked(e.enabled)
        self.enable.toggled.connect(self._on_enable)
        line.addWidget(self.enable)

        key = QLabel(e.key)
        key.setFont(mono_font(10))
        key.setMinimumWidth(230)
        key.setToolTip(e.key)
        line.addWidget(key)

        self.editor, self.browse = self._make_editor()
        line.addWidget(self.editor, 1)
        if self.browse:
            line.addWidget(self.browse)

        if e.kind == "path" or e.kind in ("file", "dir"):
            self.open_btn = QPushButton("打开")
            self.open_btn.setFixedWidth(56)
            self.open_btn.clicked.connect(self._open_location)
            line.addWidget(self.open_btn)

        self.reset_btn = QPushButton("重置")
        self.reset_btn.setFixedWidth(56)
        self.reset_btn.setEnabled(e.dirty)
        self.reset_btn.clicked.connect(self._reset)
        line.addWidget(self.reset_btn)

        outer.addLayout(line)

        note = e.note[0] if e.note else ""
        if e.profile:
            note = f"[{e.profile}] " + note
        if note:
            hint = QLabel(note[:96] + ("…" if len(note) > 96 else ""))
            hint.setStyleSheet("color: #888; font-size: 11px;")
            hint.setToolTip("\n".join(e.note))
            hint.setIndent(28)
            outer.addWidget(hint)

        if not e.enabled:
            self.editor.setEnabled(False)
            if self.browse:
                self.browse.setEnabled(False)

    def _make_editor(self):
        e = self.entry
        if e.kind == "bool":
            w = QComboBox()
            w.setEditable(True)
            w.addItems(["yes", "no", "auto"])
            w.setCurrentText(e.value)
            w.currentTextChanged.connect(self._on_value)
            return w, None
        if e.kind == "enum":
            w = QComboBox()
            w.setEditable(True)
            values = list(cm.ENUMS.get(e.key, []))
            if e.value and e.value not in values:
                values.insert(0, e.value)
            w.addItems(values)
            w.setCurrentText(e.value)
            w.currentTextChanged.connect(self._on_value)
            return w, None
        if e.kind in ("file", "dir"):
            edit = QLineEdit(e.value)
            edit.textChanged.connect(self._on_value)
            self._edit = edit
            btn = QPushButton("浏览…")
            btn.setFixedWidth(64)
            btn.clicked.connect(self._browse)
            return edit, btn
        if e.kind == "path":
            edit = QLineEdit(e.value)
            edit.textChanged.connect(self._on_value)
            self._edit = edit
            return edit, None
        edit = QLineEdit(e.value)
        edit.textChanged.connect(self._on_value)
        self._edit = edit
        if e.kind == "int":
            edit.setPlaceholderText("整数")
        elif e.kind == "float":
            edit.setPlaceholderText("小数")
        elif e.kind == "color":
            edit.setPlaceholderText("#RRGGBB")
        return edit, None

    def _current_text(self) -> str:
        if isinstance(self.editor, QComboBox):
            return self.editor.currentText()
        return self._edit.text()

    def _on_value(self, *_):
        self.entry.set_value(self._current_text())
        self.reset_btn.setEnabled(self.entry.dirty)
        self.on_changed(self.entry)

    def _on_enable(self, checked: bool) -> None:
        self.entry.set_enabled(checked)
        self.editor.setEnabled(checked)
        if self.browse:
            self.browse.setEnabled(checked)
        self.reset_btn.setEnabled(self.entry.dirty)
        self.on_changed(self.entry)

    def _browse(self) -> None:
        e = self.entry
        current = cm.expand_path(e.value, self.config_dir)
        if e.kind == "dir":
            path = QFileDialog.getExistingDirectory(self, f"选择 {e.key} 目录", current)
        else:
            path, _ = QFileDialog.getOpenFileName(self, f"选择 {e.key} 文件", current)
        if path:
            self._set_text(to_portable_path(path, self.config_dir))

    def _set_text(self, text: str) -> None:
        if isinstance(self.editor, QComboBox):
            self.editor.setCurrentText(text)
        else:
            self._edit.setText(text)

    def _open_location(self) -> None:
        value = cm.expand_path(self.entry.value, self.config_dir)
        p = Path(value)
        target = p if p.is_dir() else p.parent
        QDesktopServices.openUrl(QUrl.fromLocalFile(str(target)))

    def _reset(self) -> None:
        self.entry.reset()
        self._set_text(self.entry.value)
        self.enable.blockSignals(True)
        self.enable.setChecked(self.entry.enabled)
        self.enable.blockSignals(False)
        self.editor.setEnabled(self.entry.enabled)
        if self.browse:
            self.browse.setEnabled(self.entry.enabled)
        self.reset_btn.setEnabled(False)
        self.on_changed(self.entry)

    def refresh_from_entry(self) -> None:
        """外部同步模型值后刷新控件，不触发编辑回调。"""
        self.enable.blockSignals(True)
        self.enable.setChecked(self.entry.enabled)
        self.enable.blockSignals(False)
        if isinstance(self.editor, QComboBox):
            self.editor.blockSignals(True)
            self.editor.setCurrentText(self.entry.value)
            self.editor.blockSignals(False)
        elif getattr(self, "_edit", None) is not None:
            self._edit.blockSignals(True)
            self._edit.setText(self.entry.value)
            self._edit.blockSignals(False)
        self.editor.setEnabled(self.entry.enabled)
        if self.browse:
            self.browse.setEnabled(self.entry.enabled)
        self.reset_btn.setEnabled(self.entry.dirty)


class SectionLabel(QLabel):
    def __init__(self, text: str):
        super().__init__(text)
        f = self.font()
        f.setBold(True)
        f.setPointSize(f.pointSize() + 1)
        self.setFont(f)
        self.setStyleSheet("color: #4a90d9; margin-top: 10px;")


class CookiePage(QWidget):
    """Cookie 文件管理：状态、条目、导入、备份、清空。"""

    def __init__(self, config_dir: Path, status_cb):
        super().__init__()
        self.config_dir = config_dir
        self.status_cb = status_cb
        self._build()

    def _build(self) -> None:
        layout = QVBoxLayout(self)
        title = QLabel("账号与 Cookie")
        f = title.font()
        f.setBold(True)
        f.setPointSize(f.pointSize() + 3)
        title.setFont(f)
        layout.addWidget(title)
        tip = QLabel(
            "mpv 内可直接登录（账号相关菜单）。这里用于查看、导入、备份或清除本机 "
            "cookie 文件；cookie 只保存在配置目录，不会上传。")
        tip.setWordWrap(True)
        tip.setStyleSheet("color: #888;")
        layout.addWidget(tip)

        self.rows_area = QScrollArea()
        self.rows_area.setWidgetResizable(True)
        inner = QWidget()
        self.rows_layout = QVBoxLayout(inner)
        self.rows_layout.setSpacing(12)
        self.rows_area.setWidget(inner)
        layout.addWidget(self.rows_area, 1)
        self.refresh()

    def refresh(self) -> None:
        while self.rows_layout.count():
            item = self.rows_layout.takeAt(0)
            if item.widget():
                item.widget().deleteLater()

        for name, rel, desc in COOKIES:
            self.rows_layout.addWidget(self._cookie_box(name, rel, desc))
        self.rows_layout.addStretch(1)

    def _cookie_box(self, name: str, rel: str, desc: str) -> QWidget:
        path = self.config_dir / rel
        box = QGroupBox(f"{name}  —  {rel}")
        lay = QVBoxLayout(box)

        info = QLabel(desc)
        info.setWordWrap(True)
        info.setStyleSheet("color: #888;")
        lay.addWidget(info)

        exists = path.is_file()
        if exists:
            st = path.stat()
            text = f"已存在 · {st.st_size} 字节 · 修改于 {time.strftime('%Y-%m-%d %H:%M', time.localtime(st.st_mtime))}"
            entries = self._read_cookie_names(path)
            if entries:
                text += f" · {len(entries)} 条 cookie"
        else:
            text = "尚未创建（未登录或未导入）"
        status = QLabel(text)
        lay.addWidget(status)

        if name == "Bilibili":
            login_row = QHBoxLayout()
            login_row.addWidget(self._action("扫码登录", self._bili_login))
            login_row.addWidget(self._action("检查登录状态", self._bili_status))
            login_row.addStretch(1)
            lay.addLayout(login_row)
        elif name == "抖音":
            login_row = QHBoxLayout()
            login_row.addWidget(self._action("浏览器扫码登录", self._douyin_login))
            login_row.addWidget(self._action("检查登录状态", self._douyin_status))
            login_row.addStretch(1)
            lay.addLayout(login_row)

        if exists:
            table = QTableWidget(0, 3)
            table.setHorizontalHeaderLabels(["域名", "名称", "过期时间"])
            table.verticalHeader().setVisible(False)
            table.setEditTriggers(QTableWidget.NoEditTriggers)
            table.setSelectionBehavior(QTableWidget.SelectRows)
            rows = self._read_cookie_names(path)
            table.setRowCount(len(rows))
            for i, (domain, cname, expiry) in enumerate(rows):
                table.setItem(i, 0, QTableWidgetItem(domain))
                table.setItem(i, 1, QTableWidgetItem(cname))
                table.setItem(i, 2, QTableWidgetItem(expiry))
            table.setMaximumHeight(150)
            table.horizontalHeader().setStretchLastSection(True)
            lay.addWidget(table)

        buttons = QHBoxLayout()
        if exists:
            buttons.addWidget(self._action("导入…", lambda: self._import(path)))
            buttons.addWidget(self._action("备份", lambda: self._backup(path)))
            buttons.addWidget(self._action("用编辑器打开", lambda: self._open(path)))
            buttons.addWidget(self._action("清空", lambda: self._clear(path)))
        else:
            buttons.addWidget(self._action("导入…", lambda: self._import(path)))
        buttons.addWidget(self._action("打开所在目录", lambda: self._open_dir(path)))
        buttons.addStretch(1)
        lay.addLayout(buttons)
        return box

    def _bili_login(self) -> None:
        dlg = BilibiliLoginDialog(self.config_dir, self)
        if dlg.exec() == QDialog.Accepted:
            self.refresh()
            self.status_cb("B站登录成功，Cookie 已更新")

    def _bili_status(self) -> None:
        ok, text = check_bilibili_status(self.config_dir)
        QMessageBox.information(
            self, "B站登录状态", ("✓ " if ok else "✗ ") + text)

    def _douyin_login(self) -> None:
        if not (self.config_dir / "online-media" / "douyin_login.py").is_file():
            QMessageBox.warning(
                self, "抖音登录", "缺少 online-media/douyin_login.py，请重新解压完整播放器")
            return
        dlg = DouyinLoginDialog(self.config_dir, self)
        if dlg.exec() == QDialog.Accepted:
            self.refresh()
            self.status_cb("抖音登录成功，Cookie 已更新")

    def _douyin_status(self) -> None:
        ok, text = check_douyin_status(self.config_dir)
        QMessageBox.information(
            self, "抖音登录状态", ("✓ " if ok else "✗ ") + text)
    def _action(self, text: str, cb) -> QPushButton:
        btn = QPushButton(text)
        btn.setMinimumWidth(120)
        btn.clicked.connect(cb)
        return btn

    @staticmethod
    def _read_cookie_names(path: Path) -> list[tuple[str, str, str]]:
        rows = []
        try:
            text = path.read_text(encoding="utf-8", errors="replace")
        except Exception:
            return rows
        for line in text.splitlines():
            if not line or line.startswith("#"):
                continue
            parts = line.split("\t")
            if len(parts) < 7:
                continue
            domain = parts[0].lstrip(".") or parts[0]
            name = parts[5]
            try:
                expiry = time.strftime("%Y-%m-%d", time.localtime(int(parts[4])))
            except (ValueError, OSError):
                expiry = parts[4]
            rows.append((domain, name, expiry))
        return rows

    def _import(self, target: Path) -> None:
        src, _ = QFileDialog.getOpenFileName(
            self, "选择 Netscape cookies.txt", str(target.parent),
            "Cookie 文件 (*.txt);;所有文件 (*)")
        if not src:
            return
        try:
            text = Path(src).read_text(encoding="utf-8", errors="replace")
        except Exception as exc:
            QMessageBox.critical(self, "导入失败", f"无法读取文件：\n{exc}")
            return
        if not any("\t" in line and len(line.split("\t")) >= 7
                   for line in text.splitlines() if line and not line.startswith("#")):
            QMessageBox.warning(
                self, "格式不符",
                "这不是 Netscape cookies.txt（每行需要 7 个 TAB 分隔字段）。\n"
                "请从浏览器扩展或 yt-dlp 导出。")
            return
        target.parent.mkdir(parents=True, exist_ok=True)
        if target.exists():
            self._backup(target, silent=True)
        shutil.copyfile(src, target)
        os.chmod(target, 0o600)
        self.refresh()
        self.status_cb(f"已导入 {target.name}")

    def _backup(self, path: Path, silent: bool = False) -> None:
        backup_root = self.config_dir / ".config-tool" / "cookie-backup"
        backup_root.mkdir(parents=True, exist_ok=True)
        dest = backup_root / f"{path.name}.{time.strftime('%Y%m%d-%H%M%S')}.bak"
        shutil.copy2(path, dest)
        if not silent:
            QMessageBox.information(self, "已备份", str(dest))
        self.status_cb(f"Cookie 已备份到 {dest.name}")

    def _open(self, path: Path) -> None:
        QDesktopServices.openUrl(QUrl.fromLocalFile(str(path)))

    def _open_dir(self, path: Path) -> None:
        QDesktopServices.openUrl(QUrl.fromLocalFile(str(path.parent)))

    def _clear(self, path: Path) -> None:
        if QMessageBox.question(self, "清空 Cookie",
                                f"确定要删除 {path.name} 吗？\n删除前会自动备份。") != QMessageBox.Yes:
            return
        self._backup(path, silent=True)
        path.unlink(missing_ok=True)
        self.refresh()
        self.status_cb(f"已清空 {path.name}（原文件已备份）")


class MainWindow(QMainWindow):
    def __init__(self, config_dir: Path):
        super().__init__()
        self.config_dir = config_dir
        self.store = Store.load(config_dir)
        self.current_key = "mpv.d/base.conf"
        self.show_disabled = False
        self.show_advanced = False
        self.show_all_raw = False
        self.flash_timer = QTimer(self)
        self.flash_timer.setSingleShot(True)
        self.flash_timer.timeout.connect(self._update_title)

        self.setWindowTitle("mpv 配置工具")
        self.resize(1180, 800)
        self._build()
        self._refresh_tree()
        self._show_page(self.current_key)
        self._update_title()

    # ---------------- 布局 ----------------
    def _build(self) -> None:
        central = QWidget()
        self.setCentralWidget(central)
        outer = QVBoxLayout(central)
        outer.setContentsMargins(8, 8, 8, 6)
        outer.setSpacing(6)

        bar = QHBoxLayout()
        self.search = QLineEdit()
        self.search.setPlaceholderText("过滤当前页：键名或说明…")
        self.search.setClearButtonEnabled(True)
        self.search.textChanged.connect(self._apply_filter)
        bar.addWidget(self.search, 1)

        self.disabled_cb = QCheckBox("显示未启用项")
        self.disabled_cb.toggled.connect(self._on_show_disabled)
        bar.addWidget(self.disabled_cb)

        self.advanced_cb = QCheckBox("显示高级项")
        self.advanced_cb.setToolTip("显示解码器/渲染器等底层参数；默认折叠")
        self.advanced_cb.toggled.connect(self._on_show_advanced)
        bar.addWidget(self.advanced_cb)

        self.raw_cb = QCheckBox("显示全部条目")
        self.raw_cb.setToolTip("关闭时只显示常用项；打开后显示各配置文件的全部条目")
        self.raw_cb.toggled.connect(self._on_show_raw)
        bar.addWidget(self.raw_cb)

        self.search_all_btn = QPushButton("搜索全部")
        self.search_all_btn.clicked.connect(self._search_all)
        bar.addWidget(self.search_all_btn)

        self.save_btn = QPushButton("保存")
        self.save_btn.setStyleSheet("font-weight: bold;")
        self.save_btn.clicked.connect(self._save)
        bar.addWidget(self.save_btn)

        self.reload_btn = QPushButton("重新载入")
        self.reload_btn.clicked.connect(self._reload)
        bar.addWidget(self.reload_btn)
        outer.addLayout(bar)

        split = QSplitter(Qt.Horizontal)
        self.tree = QTreeWidget()
        self.tree.setHeaderHidden(True)
        self.tree.setMinimumWidth(230)
        self.tree.setMaximumWidth(340)
        self.tree.itemClicked.connect(self._on_tree_click)
        split.addWidget(self.tree)

        self.scroll = QScrollArea()
        self.scroll.setWidgetResizable(True)
        self.page = QWidget()
        self.page_layout = QVBoxLayout(self.page)
        self.page_layout.setAlignment(Qt.AlignTop)
        self.scroll.setWidget(self.page)
        split.addWidget(self.scroll)
        split.setSizes([260, 900])
        outer.addWidget(split, 1)

        self.status = self.statusBar()
        self.status.showMessage("就绪")

    # ---------------- 导航 ----------------
    def _refresh_tree(self) -> None:
        self.tree.clear()
        common = QTreeWidgetItem(["常用参数"])
        common.setData(0, Qt.UserRole, "common")
        self.tree.addTopLevelItem(common)

        mpv_root = QTreeWidgetItem(["mpv 参数"])
        mpv_root.setExpanded(True)
        for rel in self.store.files:
            if not rel.startswith("mpv.d/"):
                continue
            if not self.show_all_raw and rel not in FEATURED_RELS:
                continue
            name = Path(rel).name
            label, desc = cm.FILE_LABELS.get(name, (name, ""))
            item = QTreeWidgetItem([f"{label}  ({name})"])
            item.setData(0, Qt.UserRole, rel)
            item.setToolTip(0, desc or name)
            mpv_root.addChild(item)
        self.tree.addTopLevelItem(mpv_root)

        scripts = QTreeWidgetItem(["脚本配置"])
        for rel in self.store.files:
            if not rel.startswith("script-opts/"):
                continue
            if not self.show_all_raw and rel not in FEATURED_RELS:
                continue
            name = Path(rel).name
            label, _ = cm.FILE_LABELS.get(name, (name[:-5], ""))
            item = QTreeWidgetItem([label])
            item.setData(0, Qt.UserRole, rel)
            item.setToolTip(0, rel)
            scripts.addChild(item)
        self.tree.addTopLevelItem(scripts)

        media = QTreeWidgetItem(["截图 / 片段 / 动图"])
        media.setData(0, Qt.UserRole, "media")
        self.tree.addTopLevelItem(media)

        paths = QTreeWidgetItem(["路径"])
        paths.setData(0, Qt.UserRole, "paths")
        self.tree.addTopLevelItem(paths)

        cookies = QTreeWidgetItem(["账号与 Cookie"])
        cookies.setData(0, Qt.UserRole, "cookies")
        self.tree.addTopLevelItem(cookies)

        about = QTreeWidgetItem(["说明"])
        about.setData(0, Qt.UserRole, "about")
        self.tree.addTopLevelItem(about)

    def _on_tree_click(self, item: QTreeWidgetItem, _col: int) -> None:
        key = item.data(0, Qt.UserRole)
        if key:
            self._show_page(key)

    def _show_page(self, key: str) -> None:
        self.current_key = key
        self._clear_page()
        if key == "cookies":
            self.page_layout.addWidget(CookiePage(self.config_dir, self.status.showMessage))
        elif key == "about":
            self.page_layout.addWidget(self._about_widget())
        elif key == "paths":
            self._build_paths_page()
        elif key == "media":
            self._build_media_page()
        elif key == "common":
            self._build_common_page()
        else:
            cf = self.store.files.get(key)
            if cf is None:
                return
            label, desc = cm.FILE_LABELS.get(Path(key).name, (Path(key).name, key))
            head = QLabel(label)
            f = head.font()
            f.setBold(True)
            f.setPointSize(f.pointSize() + 3)
            head.setFont(f)
            self.page_layout.addWidget(head)
            sub = QLabel(f"{desc}  ·  {key}")
            sub.setStyleSheet("color: #888;")
            self.page_layout.addWidget(sub)
            self._build_entries_page(cf.entries, key)
        self.page_layout.addStretch(1)
        self._apply_filter(self.search.text())

    def _clear_page(self) -> None:
        while self.page_layout.count():
            item = self.page_layout.takeAt(0)
            w = item.widget()
            if w:
                w.setParent(None)
                w.deleteLater()

    # ---------------- 页面构建 ----------------
    def _build_entries_page(self, entries: list[cm.Entry], rel: str) -> None:
        shown = 0
        last_group = object()
        for e in entries:
            is_featured = (rel, e.key) in FEATURED
            if not self.show_all_raw and not is_featured:
                continue
            # 常用项即使未启用也显示，便于直接启用；其余项遵循"显示未启用项"
            if not e.enabled and not self.show_disabled and not is_featured:
                continue
            if cm.is_advanced(e) and not self.show_advanced:
                continue
            group = (e.profile or "", e.section or "")
            if group != last_group:
                last_group = group
                title = e.section or (f"配置组 [{e.profile}]" if e.profile else "")
                if e.profile and e.section:
                    title = f"{e.section} · [{e.profile}]"
                if title:
                    self.page_layout.addWidget(SectionLabel(title))
            row = EntryRow(e, self._on_entry_changed, self.config_dir)
            row.setProperty("entry", e)
            self.page_layout.addWidget(row)
            shown += 1
        if shown == 0:
            hint = QLabel("该文件没有常用项。勾选顶部「显示全部条目」查看完整参数，"
                          "或勾选「显示未启用项」查看注释项。")
            hint.setStyleSheet("color: #888; padding: 20px;")
            self.page_layout.addWidget(hint)

    def _build_common_page(self) -> None:
        head = QLabel("常用设置")
        f = head.font()
        f.setBold(True)
        f.setPointSize(f.pointSize() + 3)
        head.setFont(f)
        self.page_layout.addWidget(head)
        sub = QLabel(
            "按功能分组的常用项；只保持默认值的参数默认隐藏。"
            "需要更多参数时勾选顶部「显示全部条目」。")
        sub.setWordWrap(True)
        sub.setStyleSheet("color: #888;")
        self.page_layout.addWidget(sub)

        shown = 0
        for title, items in FEATURED_GROUPS:
            group_entries = []
            for rel, key in items:
                cf = self.store.files.get(rel)
                if not cf:
                    continue
                found = cf.all_entries(key)
                if found:
                    group_entries.append(found[0])
            if not group_entries:
                continue
            self.page_layout.addWidget(SectionLabel(title))
            hint = GROUP_HINTS.get(title)
            if hint:
                hint_label = QLabel(hint)
                hint_label.setWordWrap(True)
                hint_label.setStyleSheet(
                    "color: #888; font-size: 11px; padding-left: 8px;")
                self.page_layout.addWidget(hint_label)
            for e in group_entries:
                row = EntryRow(e, self._on_entry_changed, self.config_dir)
                row.setProperty("entry", e)
                self.page_layout.addWidget(row)
                shown += 1
        if shown == 0:
            self.page_layout.addWidget(QLabel("未找到常用参数。"))

    def _build_media_page(self) -> None:
        head = QLabel("截图 / 片段 / 动图")
        f = head.font()
        f.setBold(True)
        f.setPointSize(f.pointSize() + 3)
        head.setFont(f)
        self.page_layout.addWidget(head)
        sub = QLabel(
            "对应 uosc「视频」菜单里的截屏、片段、动图功能，仅列出核心配置。"
            "路径支持 ~~/（配置目录）和 ~/（用户目录）。"
            "更多格式细节可在勾选「显示全部条目」后到对应文件页查看。")
        sub.setWordWrap(True)
        sub.setStyleSheet("color: #888;")
        self.page_layout.addWidget(sub)

        shown = 0
        for title, items in MEDIA_GROUPS:
            group_entries = []
            for rel, key in items:
                cf = self.store.files.get(rel)
                if not cf:
                    continue
                found = cf.all_entries(key)
                if found:
                    group_entries.append(found[0])
            if not group_entries:
                continue
            self.page_layout.addWidget(SectionLabel(title))
            for e in group_entries:
                if cm.is_advanced(e) and not self.show_advanced:
                    continue
                row = EntryRow(e, self._on_entry_changed, self.config_dir)
                row.setProperty("entry", e)
                self.page_layout.addWidget(row)
                shown += 1
        if shown == 0:
            self.page_layout.addWidget(QLabel("没有可显示的媒体输出配置。"))

    def _build_paths_page(self) -> None:
        head = QLabel("路径")
        f = head.font()
        f.setBold(True)
        f.setPointSize(f.pointSize() + 3)
        head.setFont(f)
        self.page_layout.addWidget(head)
        sub = QLabel("所有涉及文件/目录的选项集中在这里。路径支持 ~~/（配置目录）和 ~/（用户目录）。")
        sub.setStyleSheet("color: #888;")
        self.page_layout.addWidget(sub)

        rows = 0
        for cf in self.store.files.values():
            for e in cf.entries:
                looks_path = e.kind in ("file", "dir", "path") or any(
                    token in e.key.lower() for token in ("dir", "file", "path", "script", "cookie"))
                if not looks_path:
                    continue
                if not e.enabled and not self.show_disabled:
                    continue
                if cm.is_advanced(e) and not self.show_advanced:
                    continue
                row = EntryRow(e, self._on_entry_changed, self.config_dir)
                row.setProperty("entry", e)
                self.page_layout.addWidget(row)
                rows += 1
        if rows == 0:
            self.page_layout.addWidget(QLabel("没有找到路径类选项。"))

    def _about_widget(self) -> QWidget:
        browser = QTextBrowser()
        browser.setOpenExternalLinks(True)
        browser.setHtml(f"""
        <h2>mpv 配置工具</h2>
        <p>编辑 <code>{self.config_dir}</code> 下的配置，保存时保留注释与格式。</p>
        <ul>
          <li><b>常用设置</b>：按窗口、播放、画面、声音、字幕、截图等分组，
              只列出高频参数；默认隐藏只需保持默认值的条目。</li>
          <li><b>全部条目</b>：勾选「显示全部条目」后，左侧
              <code>mpv.d/</code> 与 <code>script-opts/</code> 页面才显示各文件完整内容。</li>
          <li><b>窗口与尺寸</b>：默认固定 <code>1920x1080</code>（1080p），
              通过 <code>geometry=1920x1080+50%+50%</code> 居中打开；竖屏/4:3
              视频在窗口内加黑边，不拉伸画面。
              需要恢复“窗口大小等于视频分辨率”时，注释 <code>geometry</code>
              并启用 <code>window-scale=1</code> + 无尺寸的 <code>geometry=50%:50%</code>。
              <code>geometry</code> 一旦写成带尺寸的形式，会覆盖
              <code>window-scale</code> 与 <code>autofit</code>。
              <code>autofit</code>/<code>autofit-larger</code>/<code>autofit-smaller</code>
              可作为按视频比例适配的替代方案。
              <code>hidpi-window-scale=no</code> 可让 1.0 严格等于物理像素。
              Wayland 下窗口位置由合成器决定，<code>geometry</code> 的 x/y 不一定生效。
              播放中手动拖动窗口大小只影响当前文件，<code>auto-window-resize=yes</code>
              会在切换文件时重新套用固定尺寸。</li>
          <li><b>路径</b>：文件/目录选项集中展示，支持浏览选择；优先写成
              <code>~~/</code>（配置目录）或 <code>~/</code>（用户目录）。</li>
          <li><b>目录职责</b>：配置在 <code>mpv.d/</code> 与 <code>script-opts/</code>；
              运行状态统一在 <code>state/</code>（小型状态集中在 <code>state.json</code>，
              另有 <code>recent.jsonl</code>（播放历史/断点）、<code>bookmarks.jsonl</code>、
              日志与 <code>legacy/</code>）；用户产物在 <code>files/</code>
              （截图/动图/章节/片段）；<code>cache/</code> 只存可重建缓存。
              本工具只编辑配置，不改写 <code>state/</code>。</li>
          <li><b>截图 / 片段 / 动图</b>：对应 uosc「视频」菜单，集中管理截屏、
              片段剪切和动图导出的目录、格式与质量。</li>
          <li><b>高级项</b>：解码器、渲染器等底层参数默认折叠；勾选顶部
              「显示高级项」后可见。</li>
          <li><b>账号与 Cookie</b>：查看/导入/备份/清空 Netscape cookies.txt；
              密码与 cookie 值不会显示在界面上。</li>
          <li><b>保存</b>：写回前自动备份到
              <code>.config-tool/backup/&lt;时间戳&gt;/</code>，最多保留 10 次。</li>
        </ul>
        <p>修改配置后需要重启 mpv 生效。部分选项（如 <code>profile</code> 段内的参数）
           需要重启或重新加载对应 profile。</p>
        <p>配置文件：<code>mpv.d/*.conf</code>、<code>script-opts/*.conf</code>。</p>
        """)
        return browser

    # ---------------- 交互 ----------------
    def _on_entry_changed(self, entry=None) -> None:
        self._update_title()
        if self.flash_timer.isActive():
            self.flash_timer.stop()
        self.flash_timer.start(120)

    def _update_title(self) -> None:
        n = self.store.dirty_count()
        base = "mpv 配置工具"
        if n:
            self.setWindowTitle(f"{base} *  （{n} 项未保存）")
            self.save_btn.setEnabled(True)
        else:
            self.setWindowTitle(base)
            self.save_btn.setEnabled(False)
        self.status.showMessage(
            f"已加载 {len(self.store.files)} 个文件 · 未保存 {n} 项" if n
            else f"已加载 {len(self.store.files)} 个文件 · 无修改")

    def _on_show_disabled(self, checked: bool) -> None:
        self.show_disabled = checked
        self._show_page(self.current_key)

    def _on_show_advanced(self, checked: bool) -> None:
        self.show_advanced = checked
        self._show_page(self.current_key)

    def _on_show_raw(self, checked: bool) -> None:
        self.show_all_raw = checked
        if (self.current_key.startswith(("mpv.d/", "script-opts/"))
                and not checked and self.current_key not in FEATURED_RELS):
            self.current_key = "common"
        self._refresh_tree()
        self._show_page(self.current_key)

    def _apply_filter(self, text: str) -> None:
        needle = text.strip().lower()
        for i in range(self.page_layout.count()):
            w = self.page_layout.itemAt(i).widget()
            if w is None or not hasattr(w, "entry"):
                continue
            e = w.entry
            hay = (e.key + " " + " ".join(e.note) + " " + e.value).lower()
            w.setVisible(not needle or needle in hay)

    def _search_all(self) -> None:
        needle = self.search.text().strip().lower()
        if not needle:
            QMessageBox.information(self, "搜索全部", "请先在搜索框输入关键字。")
            return
        dlg = QDialog(self)
        dlg.setWindowTitle(f"搜索结果：{needle}")
        dlg.resize(900, 520)
        lay = QVBoxLayout(dlg)
        table = QTableWidget(0, 4)
        table.setHorizontalHeaderLabels(["文件", "参数", "当前值", "状态"])
        table.verticalHeader().setVisible(False)
        table.setEditTriggers(QTableWidget.NoEditTriggers)
        table.setSelectionBehavior(QTableWidget.SelectRows)
        results: list[tuple[str, cm.Entry]] = []
        for rel, cf in self.store.files.items():
            for e in cf.entries:
                hay = (e.key + " " + " ".join(e.note) + " " + e.value).lower()
                if needle in hay:
                    results.append((rel, e))
        table.setRowCount(len(results))
        for i, (rel, e) in enumerate(results):
            table.setItem(i, 0, QTableWidgetItem(rel))
            table.setItem(i, 1, QTableWidgetItem(e.key))
            table.setItem(i, 2, QTableWidgetItem(e.value))
            state = "启用" if e.enabled else "已注释"
            if cm.is_advanced(e):
                state += " · 高级"
            table.setItem(i, 3, QTableWidgetItem(state))
        table.horizontalHeader().setStretchLastSection(True)
        lay.addWidget(QLabel(f"共 {len(results)} 项，双击跳转"))
        lay.addWidget(table)

        def jump(row: int, _col: int) -> None:
            if 0 <= row < len(results):
                rel, e = results[row]
                self.search.setText(e.key)
                self._show_page(rel)
                item = self._find_tree_item(rel)
                if item:
                    self.tree.setCurrentItem(item)
                dlg.accept()

        table.cellDoubleClicked.connect(jump)
        btns = QDialogButtonBox(QDialogButtonBox.Close)
        btns.rejected.connect(dlg.reject)
        lay.addWidget(btns)
        dlg.exec()

    def _find_tree_item(self, rel: str) -> QTreeWidgetItem | None:
        for i in range(self.tree.topLevelItemCount()):
            root = self.tree.topLevelItem(i)
            for j in range(root.childCount()):
                child = root.child(j)
                if child.data(0, Qt.UserRole) == rel:
                    return child
        return None

    # ---------------- 保存 / 重载 ----------------
    def _ipc_socket(self) -> str | None:
        """从配置读取 IPC socket 路径；未配置或为相对路径时返回 None。"""
        cf = self.store.files.get("mpv.d/base.conf")
        if cf is None:
            return None
        value = cf.get("input-ipc-server")
        if not value:
            return None
        expanded = cm.expand_path(value, self.config_dir)
        return expanded if os.path.isabs(expanded) else None

    def _save(self) -> None:
        dirty_files = [f for f in self.store.files.values() if f.dirty]
        if not dirty_files:
            return
        ipc = self._ipc_socket()
        if ipc and Path(ipc).exists():
            reply = QMessageBox.question(
                self, "mpv 正在运行",
                f"检测到 mpv 正在运行（{ipc}）。\n"
                "保存后需要重启 mpv 才会生效。继续保存吗？")
            if reply != QMessageBox.Yes:
                return
        backup = cm.backup_dir_for(self.config_dir)
        errors = []
        saved = []
        for f in dirty_files:
            try:
                f.save(backup)
                saved.append(str(f.relative))
            except Exception as exc:
                errors.append(f"{f.relative}: {exc}")
        cm.prune_backups(self.config_dir / ".config-tool" / "backup", keep=10)
        self._show_page(self.current_key)
        self._update_title()
        if errors:
            QMessageBox.critical(self, "部分保存失败", "\n".join(errors))
        else:
            QMessageBox.information(
                self, "已保存",
                f"已保存 {len(saved)} 个文件。\n"
                f"备份目录：{backup}\n\n重启 mpv 后生效。")

    def _reload(self) -> None:
        if self.store.dirty_count():
            reply = QMessageBox.question(
                self, "放弃修改", "有未保存的修改，确定重新载入吗？")
            if reply != QMessageBox.Yes:
                return
        self.store = Store.load(self.config_dir)
        self._refresh_tree()
        self._show_page(self.current_key)
        self._update_title()
        self.status.showMessage("已重新载入")

    def closeEvent(self, event) -> None:
        if self.store.dirty_count():
            reply = QMessageBox.question(
                self, "未保存的修改", "有未保存的修改，确定退出吗？")
            if reply != QMessageBox.Yes:
                event.ignore()
                return
        event.accept()


def main() -> int:
    import argparse
    parser = argparse.ArgumentParser(description="mpv 图形化配置工具")
    parser.add_argument("--config-dir", default=str(CONFIG_DIR),
                        help="mpv 配置目录（默认：脚本上级目录）")
    args = parser.parse_args()

    app = QApplication([sys.argv[0]])
    app.setApplicationName("mpv 配置工具")
    app.setStyle("Fusion")
    win = MainWindow(Path(args.config_dir))
    win.show()
    return app.exec()


if __name__ == "__main__":
    sys.exit(main())
