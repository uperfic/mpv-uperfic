#!/usr/bin/env python3
"""生成 mpv.d/platform/current.conf —— 平台分层配置的「安装期开关」。

为什么需要它：mpv 的配置文件没有条件语法（`--include` 不支持通配、也不做变量
展开），所以 Linux / Windows 只能靠「生成一个指向平台 fragment 的小文件」实现
切换。本脚本就是这个生成器；运行期还有 `scripts/00-platform.lua` 做安全网校验。

用法：
    python3 tools/platform/switch.py              # 按当前系统写入 current.conf
    python3 tools/platform/switch.py --dry-run    # 只打印将写入的内容
    python3 tools/platform/switch.py --check      # 与当前系统不一致时退出码 1
    python3 tools/platform/switch.py --platform windows --write
"""
from __future__ import annotations

import argparse
import os
import sys
import tempfile
from pathlib import Path

PLATFORMS = ("linux", "windows", "macos")
HEADER = "# 由 tools/platform/switch.py 生成；请勿手工编辑"

REPO = Path(__file__).resolve().parents[2]
PLATFORM_DIR = REPO / "mpv.d" / "platform"
CURRENT = PLATFORM_DIR / "current.conf"


def detect(explicit: str | None) -> str:
    if explicit:
        value = explicit.lower()
        if value not in PLATFORMS:
            sys.exit(f"unknown platform: {explicit} (expected one of {', '.join(PLATFORMS)})")
        return value
    if sys.platform.startswith("win"):
        return "windows"
    if sys.platform == "darwin":
        return "macos"
    return "linux"


def render(platform: str) -> str:
    fragment = PLATFORM_DIR / f"{platform}.conf"
    if not fragment.is_file():
        sys.exit(f"missing platform fragment: {fragment}")
    return (
        f"{HEADER}\n"
        f"# 切换平台：python3 tools/platform/switch.py --write\n"
        f"# platform={platform}\n"
        f"include=~~/mpv.d/platform/{platform}.conf\n"
    )


def current_platform() -> str | None:
    try:
        text = CURRENT.read_text(encoding="utf-8")
    except FileNotFoundError:
        return None
    for line in text.splitlines():
        line = line.strip()
        if line.startswith("# platform="):
            return line.split("=", 1)[1].strip()
    return None


def write_atomic(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=str(path.parent), prefix=".current.", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(text)
        os.replace(tmp, path)
    except BaseException:
        Path(tmp).unlink(missing_ok=True)
        raise


def main() -> int:
    ap = argparse.ArgumentParser(description="switch mpv platform config")
    ap.add_argument("--platform", help="linux|windows|macos（默认按当前系统探测）")
    ap.add_argument("--check", action="store_true", help="只校验，不一致时退出码 1")
    ap.add_argument("--dry-run", action="store_true", help="只打印，不写文件")
    ap.add_argument("--write", action="store_true", help="写入 current.conf（默认行为，显式写出便于文档引用）")
    args = ap.parse_args()

    platform = detect(args.platform)
    text = render(platform)

    if args.check:
        actual = current_platform()
        if actual == platform:
            print(f"ok: current.conf -> {platform}")
            return 0
        print(f"mismatch: current.conf -> {actual or '<missing>'}, expected {platform}")
        return 1

    if args.dry_run:
        print(f"--- {CURRENT} ---")
        print(text, end="")
        return 0

    write_atomic(CURRENT, text)
    print(f"wrote {CURRENT} -> mpv.d/platform/{platform}.conf")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
