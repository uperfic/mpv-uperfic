"""抖音登录对话框与状态检查（配置工具侧）。

抖音没有可用的服务端二维码接口，所以这里不画二维码，而是调用播放器自带的
``online-media/douyin_login.py``：
- ``login``：复用浏览器里已有的抖音登录；没有就打开 ``https://www.douyin.com/``
  让用户用手机扫码，然后轮询本机 Firefox 的 Cookie 库，成功后写入
  ``online-media/douyin-cookies.txt``；
- ``status``：只读本地文件判断「未登录 / 已过期 / 有效」，不联网。

界面只显示进度与状态文本，不读取或展示任何 cookie 值。
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import time
from pathlib import Path

from PySide6.QtCore import QProcess, QTimer, Qt
from PySide6.QtWidgets import (
    QCheckBox, QDialog, QHBoxLayout, QLabel, QProgressBar, QPushButton,
    QVBoxLayout,
)

LOGIN_WAIT_SECONDS = 180


def _helpers(config_dir: Path) -> tuple[Path, Path, Path]:
    """返回 (python, helper, cookie)。"""
    python = config_dir / "online-media" / "runtime" / "python3"
    if not python.is_file():
        python = Path(sys.executable)
    helper = config_dir / "online-media" / "douyin_login.py"
    cookie = config_dir / "online-media" / "douyin-cookies.txt"
    return python, helper, cookie


def check_douyin_status(config_dir: Path) -> tuple[bool, str]:
    """同步检查本地 cookie 状态（只读本地文件，不联网）。"""
    python, helper, cookie = _helpers(config_dir)
    if not cookie.is_file():
        return False, "未登录：没有 douyin-cookies.txt"
    if not helper.is_file():
        return False, "缺少 online-media/douyin_login.py"
    try:
        proc = subprocess.run(
            [str(python), str(helper), "status", "--cookie-file", str(cookie)],
            capture_output=True, text=True, timeout=15,
        )
        lines = (proc.stdout or "").strip().splitlines()
        data = json.loads(lines[-1]) if lines else None
    except Exception as exc:  # noqa: BLE001 - 状态检查失败按文本展示
        return False, f"状态检查失败：{exc}"
    if not isinstance(data, dict):
        return False, "状态检查没有返回有效结果"
    if data.get("logged_in") is True:
        days = data.get("expires_in_days")
        if isinstance(days, int) and days >= 0:
            return True, f"已登录：凭据约 {days} 天后过期"
        return True, "已登录：解析时会自动带上"
    status = data.get("status")
    if status == "expired":
        return False, "登录已过期，请重新扫码登录"
    if status == "invalid":
        return False, "Cookie 文件无效，请重新登录"
    return False, "未登录，请在浏览器里扫码登录"


class DouyinLoginDialog(QDialog):
    """调用 helper 打开浏览器扫码，并轮询登录结果。"""

    DEFAULT_EXPIRES = LOGIN_WAIT_SECONDS

    def __init__(self, config_dir: Path, parent=None):
        super().__init__(parent)
        self.config_dir = config_dir
        self.python, self.helper, self.cookie = _helpers(config_dir)
        self.proc: QProcess | None = None
        self.started_at = 0.0
        self._finished = False
        self._result: dict | None = None

        self.countdown_timer = QTimer(self)
        self.countdown_timer.setInterval(1000)
        self.countdown_timer.timeout.connect(self._tick)

        self._build()
        QTimer.singleShot(0, self.start)

    # ---------------- 界面 ----------------
    def _build(self) -> None:
        self.setWindowTitle("抖音登录")
        self.setMinimumWidth(440)
        lay = QVBoxLayout(self)
        lay.setSpacing(10)

        tip = QLabel(
            "抖音登录走浏览器：工具会检查本机 Firefox 里已有的抖音登录，"
            "没有就打开抖音首页，用手机 App 扫码登录；检测到登录后自动保存到\n"
            "online-media/douyin-cookies.txt（只存本机，不上传）。")
        tip.setWordWrap(True)
        lay.addWidget(tip)

        self.open_browser = QCheckBox("需要时打开浏览器到抖音首页")
        self.open_browser.setChecked(True)
        lay.addWidget(self.open_browser)

        self.bar = QProgressBar()
        self.bar.setRange(0, 0)
        lay.addWidget(self.bar)

        self.status_label = QLabel("正在读取本机抖音登录…")
        self.status_label.setWordWrap(True)
        self.status_label.setAlignment(Qt.AlignCenter)
        lay.addWidget(self.status_label)

        row = QHBoxLayout()
        self.start_button = QPushButton("重新开始")
        self.start_button.clicked.connect(self.start)
        row.addWidget(self.start_button)
        row.addStretch(1)
        self.close_button = QPushButton("取消")
        self.close_button.clicked.connect(self.cancel)
        row.addWidget(self.close_button)
        lay.addLayout(row)

    # ---------------- 流程 ----------------
    def _set_status(self, text: str) -> None:
        self.status_label.setText(text)

    def start(self) -> None:
        if self.proc is not None:
            self._stop()
        if not self.helper.is_file():
            self._fail("缺少 online-media/douyin_login.py，请重新解压完整播放器")
            return
        self._finished = False
        self._result = None
        self.bar.setRange(0, 0)
        self.bar.setVisible(True)
        self.start_button.setEnabled(False)
        self.close_button.setText("取消")
        self.started_at = time.monotonic()
        args = [
            str(self.helper), "login",
            "--cookie-file", str(self.cookie),
            "--browser", "auto",
            "--timeout", str(LOGIN_WAIT_SECONDS),
        ]
        if self.open_browser.isChecked():
            args.append("--open")
        proc = QProcess(self)
        proc.setProcessChannelMode(QProcess.SeparateChannels)
        proc.finished.connect(self._on_finished)
        proc.errorOccurred.connect(
            lambda err: self._fail(f"无法启动登录组件（{err}）")
        )
        self.proc = proc
        self._set_status("等待浏览器里的抖音登录…（手机扫码后会自动保存）")
        proc.start(str(self.python), args)
        self.countdown_timer.start()

    def _tick(self) -> None:
        if self._finished:
            return
        elapsed = int(time.monotonic() - self.started_at)
        remaining = max(0, LOGIN_WAIT_SECONDS - elapsed)
        self._set_status(
            f"等待浏览器里的抖音登录…剩余 {remaining}s\n"
            "扫码并在手机上确认后会立即保存；也可以直接在浏览器里用已有登录。")

    def _stop(self) -> None:
        self.countdown_timer.stop()
        if self.proc is not None:
            proc = self.proc
            self.proc = None
            try:
                proc.kill()
                proc.waitForFinished(2000)
            except Exception:  # noqa: BLE001 - 关闭窗口时尽力清理
                pass

    def _fail(self, text: str) -> None:
        self._finished = True
        self._stop()
        self.bar.setVisible(False)
        self.start_button.setEnabled(True)
        self._set_status(text)

    def cancel(self) -> None:
        if self._finished:
            super().reject()
            return
        self._stop()
        self._finished = True
        self.reject()

    def _on_finished(self, exit_code: int, _status) -> None:
        if self._finished:
            return
        stdout = b""
        if self.proc is not None:
            stdout = bytes(self.proc.readAllStandardOutput())
        data: dict | None = None
        for line in stdout.decode("utf-8", errors="replace").splitlines():
            line = line.strip()
            if not line.startswith("{"):
                continue
            try:
                parsed = json.loads(line)
            except ValueError:
                continue
            if isinstance(parsed, dict):
                data = parsed
        self._result = data
        if exit_code == 0 and data and data.get("logged_in") is True:
            self._finished = True
            self._stop()
            self.bar.setVisible(False)
            self._set_status("✓ 抖音登录已保存")
            super().accept()
            return
        message = (data or {}).get("message") or "抖音登录未完成"
        self._fail(message)

    def closeEvent(self, event) -> None:  # noqa: N802 - Qt 命名
        self._stop()
        self._finished = True
        super().closeEvent(event)
