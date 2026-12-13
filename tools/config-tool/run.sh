#!/usr/bin/env bash
# 启动 mpv 图形化配置工具（使用 mpv 配置根目录下的 .venv）
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MPV_CONFIG="$(dirname "$(dirname "$HERE")")"
PY="$MPV_CONFIG/.venv/bin/python"
if [[ ! -x "$PY" ]]; then
    echo "未找到虚拟环境：$MPV_CONFIG/.venv" >&2
    echo "请先运行：" >&2
    echo "  python3 -m venv --without-pip --system-site-packages \"$MPV_CONFIG/.venv\"" >&2
    echo "  \"$MPV_CONFIG/.venv/bin/python\" -m pip install PySide6-Essentials" >&2
    exit 1
fi
exec "$PY" "$HERE/app.py" "$@"
