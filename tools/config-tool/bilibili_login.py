"""Bilibili 扫码登录对话框与状态检查。

复用播放器自带的 online-media/bilibili_qr_login.py：
- generate：请求官方二维码，输出 BGRA 像素文件与 qrcode_key；
- poll：轮询扫码/确认状态，成功后写入 online-media/bilibili-cookies.txt；
- status：检查本地 SESSDATA 是否仍然有效。

界面只显示二维码与状态，不读取或展示任何 cookie 值。
"""

from __future__ import annotations

import json
import math
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

from PySide6.QtCore import QProcess, QTimer, Qt
from PySide6.QtGui import QImage, QPixmap
from PySide6.QtWidgets import (
    QDialog, QHBoxLayout, QLabel, QMessageBox, QProgressBar, QPushButton,
    QVBoxLayout,
)


def _helpers(config_dir: Path) -> tuple[Path, Path, Path]:
    """返回 (python, helper, cookie)。"""
    python = config_dir / "online-media" / "runtime" / "python3"
    if not python.is_file():
        python = Path(sys.executable)
    helper = config_dir / "online-media" / "bilibili_qr_login.py"
    cookie = config_dir / "online-media" / "bilibili-cookies.txt"
    return python, helper, cookie


def check_bilibili_status(config_dir: Path) -> tuple[bool, str]:
    """同步检查本地 cookie 状态（只读本地文件，不联网）。"""
    python, helper, cookie = _helpers(config_dir)
    if not cookie.is_file():
        return False, "未登录：没有 bilibili-cookies.txt"
    if not helper.is_file():
        return False, "缺少 online-media/bilibili_qr_login.py"
    try:
        proc = subprocess.run(
            [str(python), str(helper), "status", "--cookie-file", str(cookie)],
            capture_output=True, text=True, timeout=15,
        )
        line = (proc.stdout or "").strip().splitlines()
        data = json.loads(line[-1]) if line else None
    except Exception as exc:  # noqa: BLE001 - 状态检查失败需要按文本展示
        return False, f"状态检查失败：{exc}"
    if not isinstance(data, dict):
        return False, "状态检查没有返回有效结果"
    if data.get("logged_in") is True:
        return True, "已登录：SESSDATA 有效"
    status = data.get("status")
    if status == "expired":
        return False, "已登录状态已过期，请重新扫码"
    if status == "invalid":
        return False, "Cookie 文件无效，请重新扫码"
    return False, "未登录或已失效，请扫码登录"


class BilibiliLoginDialog(QDialog):
    """显示 B站官方二维码并轮询登录结果。"""

    POLL_MS = 1600
    RETRY_MS = 2800
    DEFAULT_EXPIRES = 180

    def __init__(self, config_dir: Path, parent=None):
        super().__init__(parent)
        self.config_dir = config_dir
        self.python, self.helper, self.cookie = _helpers(config_dir)
        self.qr_file = Path(tempfile.gettempdir()) / f"mpv-config-bili-{os.getpid()}.bgra"
        self.proc: QProcess | None = None
        self.qrcode_key = ""
        self.deadline = 0.0
        self._closed = False
        self._polling = False

        self.timer = QTimer(self)
        self.timer.setSingleShot(True)
        self.timer.timeout.connect(self._poll)

        self.expires_total = self.DEFAULT_EXPIRES
        self.countdown_timer = QTimer(self)
        self.countdown_timer.setInterval(1000)
        self.countdown_timer.timeout.connect(self._tick)

        self._build()
        QTimer.singleShot(0, self.start)

    # ---------------- 界面 ----------------
    def _build(self) -> None:
        self.setWindowTitle("Bilibili 扫码登录")
        self.setMinimumWidth(420)
        lay = QVBoxLayout(self)
        lay.setSpacing(10)

        tip = QLabel("使用 B站手机 App 扫描二维码，并在手机上确认登录。")
        tip.setWordWrap(True)
        lay.addWidget(tip)

        self.qr_label = QLabel("正在获取二维码…")
        self.qr_label.setAlignment(Qt.AlignCenter)
        self.qr_label.setMinimumSize(340, 340)
        self.qr_label.setStyleSheet(
            "border: 1px solid #bbb; border-radius: 6px; background: #fff; color: #666;")
        lay.addWidget(self.qr_label, 1)

        self.status_label = QLabel("")
        self.status_label.setAlignment(Qt.AlignCenter)
        self.status_label.setWordWrap(True)
        lay.addWidget(self.status_label)

        self.countdown = QProgressBar()
        self.countdown.setRange(0, self.DEFAULT_EXPIRES)
        self.countdown.setValue(0)
        self.countdown.setFormat("正在获取二维码…")
        self.countdown.setTextVisible(True)
        self.countdown.setMaximumHeight(20)
        lay.addWidget(self.countdown)

        buttons = QHBoxLayout()
        self.refresh_btn = QPushButton("刷新二维码")
        self.refresh_btn.clicked.connect(self.start)
        buttons.addWidget(self.refresh_btn)
        buttons.addStretch(1)
        self.close_btn = QPushButton("取消")
        self.close_btn.clicked.connect(self.reject)
        buttons.addWidget(self.close_btn)
        lay.addLayout(buttons)

        note = QLabel("Cookie 只保存在本机配置目录，不会上传到第三方。")
        note.setWordWrap(True)
        note.setStyleSheet("color: #888; font-size: 11px;")
        lay.addWidget(note)

    def _set_status(self, text: str, color: str = "#333") -> None:
        self.status_label.setText(text)
        self.status_label.setStyleSheet(f"color: {color};")

    # ---------------- 流程 ----------------
    def start(self) -> None:
        if self._closed:
            return
        self.timer.stop()
        self.countdown_timer.stop()
        self._polling = False
        self.qrcode_key = ""
        self.deadline = 0.0
        self.expires_total = self.DEFAULT_EXPIRES
        self.countdown.setRange(0, self.expires_total)
        self.countdown.setValue(self.expires_total)
        self.countdown.setFormat("正在获取二维码…")
        self.countdown.setStyleSheet("")
        self.refresh_btn.setEnabled(False)
        self._set_status("正在获取二维码…")
        self.qr_label.setPixmap(QPixmap())
        self.qr_label.setText("正在获取二维码…")
        self._run([
            "generate",
            "--qr-output", str(self.qr_file),
            "--size", "340",
        ], self._on_generate)

    def _on_generate(self, data: dict | None, error: str) -> None:
        if self._closed:
            return
        if not data or data.get("ok") is not True:
            msg = (data or {}).get("message") or error or "二维码生成失败，请重试"
            self._set_status(msg, "#c0392b")
            self.refresh_btn.setEnabled(True)
            return
        key = data.get("qrcode_key")
        width = int(data.get("width") or 0)
        height = int(data.get("height") or 0)
        if not key or width <= 0 or height <= 0 or not self.qr_file.is_file():
            self._set_status("二维码信息不完整，请刷新重试", "#c0392b")
            self.refresh_btn.setEnabled(True)
            return
        try:
            raw = self.qr_file.read_bytes()
            image = QImage(raw, width, height, width * 4, QImage.Format_ARGB32).copy()
        except Exception as exc:  # noqa: BLE001
            self._set_status(f"二维码读取失败：{exc}", "#c0392b")
            self.refresh_btn.setEnabled(True)
            return
        self.qrcode_key = str(key)
        self.expires_total = max(1, int(data.get("expires_in") or self.DEFAULT_EXPIRES))
        self.deadline = time.monotonic() + self.expires_total
        self.countdown.setRange(0, self.expires_total)
        self.countdown.setValue(self.expires_total)
        self.countdown.setFormat("二维码剩余 %v 秒")
        self.countdown.setStyleSheet("")
        self.qr_label.setPixmap(QPixmap.fromImage(image))
        self._set_status("等待扫码", "#2c3e50")
        self.countdown_timer.start()
        self.timer.start(500)

    def _poll(self) -> None:
        if self._closed or not self.qrcode_key:
            return
        if time.monotonic() > self.deadline:
            self._expire("二维码已过期，请刷新")
            return
        if self._polling:
            self.timer.start(self.POLL_MS)
            return
        self._polling = True
        self._run([
            "poll",
            "--qrcode-key", self.qrcode_key,
            "--cookie-file", str(self.cookie),
        ], self._on_poll)

    def _on_poll(self, data: dict | None, error: str) -> None:
        self._polling = False
        if self._closed:
            return
        if not data or data.get("ok") is not True:
            msg = (data or {}).get("message") or error or "网络暂时不可用，正在重试"
            self._set_status(msg, "#b9770e")
            self.timer.start(self.RETRY_MS)
            return
        status = str(data.get("status") or "")
        if status == "success":
            self.timer.stop()
            self.countdown_timer.stop()
            self.countdown.setValue(0)
            self.countdown.setFormat("登录成功")
            self._set_status(f"登录成功，已保存 {data.get('cookie_count', 0)} 条 Cookie", "#1e8449")
            self.refresh_btn.setEnabled(True)
            QTimer.singleShot(900, self.accept)
        elif status == "waiting_scan":
            self._set_status("等待扫码", "#2c3e50")
            self.timer.start(self.POLL_MS)
        elif status == "waiting_confirm":
            self._set_status("已扫码，请在手机确认", "#1f618d")
            self.timer.start(self.POLL_MS)
        elif status in ("expired", "rejected"):
            self._expire(str(data.get("message") or "登录未完成，请刷新二维码"))
        else:
            self._set_status(str(data.get("message") or "等待登录结果…"), "#555")
            self.timer.start(self.POLL_MS)

    def _tick(self) -> None:
        """每秒刷新二维码剩余有效期；归零时按过期处理。"""
        if self._closed or not self.qrcode_key:
            return
        remaining = max(0, int(math.ceil(self.deadline - time.monotonic())))
        self.countdown.setValue(remaining)
        if remaining <= 30:
            self.countdown.setStyleSheet(
                "QProgressBar::chunk { background-color: #e67e22; }")
        if remaining <= 0:
            self._expire("二维码已过期，请点击「刷新二维码」")

    def _expire(self, message: str) -> None:
        self.timer.stop()
        self.countdown_timer.stop()
        self.qrcode_key = ""
        self.countdown.setValue(0)
        self.countdown.setFormat("二维码已过期")
        self.countdown.setStyleSheet("")
        self.qr_label.setPixmap(QPixmap())
        self.qr_label.setText("二维码已过期\n请点击「刷新二维码」")
        self._set_status(message, "#c0392b")
        self.refresh_btn.setEnabled(True)

    # ---------------- QProcess ----------------
    def _run(self, args: list[str], callback) -> None:
        if not self.helper.is_file():
            callback(None, "缺少 online-media/bilibili_qr_login.py")
            return
        if self.proc is not None:
            old = self.proc
            old.blockSignals(True)
            old.kill()
            old.waitForFinished(800)
            old.deleteLater()
            self.proc = None

        proc = QProcess(self)
        proc.setProcessChannelMode(QProcess.SeparateChannels)
        proc.finished.connect(lambda code, _st: self._finished(proc, callback))
        proc.errorOccurred.connect(
            lambda err: self._process_error(proc, callback, err))
        proc.start(str(self.python), [str(self.helper), *args])
        self.proc = proc

    def _finished(self, proc: QProcess, callback) -> None:
        out = bytes(proc.readAllStandardOutput()).decode("utf-8", "replace").strip()
        err = bytes(proc.readAllStandardError()).decode("utf-8", "replace").strip()
        data = None
        if out:
            try:
                data = json.loads(out.splitlines()[-1])
            except (ValueError, IndexError):
                data = None
        if self.proc is proc:
            self.proc = None
        proc.deleteLater()
        if self._closed:
            return
        callback(data, err)

    def _process_error(self, proc: QProcess, callback, error) -> None:
        if error == QProcess.FailedToStart:
            if self.proc is proc:
                self.proc = None
            proc.deleteLater()
            if not self._closed:
                callback(None, f"无法启动登录组件：{self.python}")

    # ---------------- 清理 ----------------
    def closeEvent(self, event) -> None:
        self._closed = True
        self.timer.stop()
        self.countdown_timer.stop()
        if self.proc is not None:
            self.proc.kill()
            self.proc.waitForFinished(800)
            self.proc = None
        try:
            self.qr_file.unlink(missing_ok=True)
        except OSError:
            pass
        super().closeEvent(event)
