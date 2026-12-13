#!/usr/bin/env python3
"""测试用接收器：加载真实 mpv_web.py，但把 IPC socket 候选裁剪为空。

宿主机上通常有真实 mpv 在跑（/tmp/mpvsocket）。若不隔离，测试请求会把测试
URL 发给用户的 mpv。这里只改 SOCKET_CANDIDATES（测试隔离），其余代码原样运行。
"""
import os
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import mpv_web  # noqa: E402

mpv_web.SOCKET_CANDIDATES = [os.environ.get("MPV_IPC_SOCKET", "/nonexistent/test-mpv.sock")]
mpv_web.main()
