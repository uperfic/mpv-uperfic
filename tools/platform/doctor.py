#!/usr/bin/env python3
"""mpv-Uperfic 平台配置体检：静态检查 + 依赖解析 + 跨平台冒烟。

三件事：
  1. 静态：include 目标是否存在、current.conf 是否指向当前平台、选项拼写是否
     在本机 mpv 里存在（跨平台项跳过）、路径列表分隔符是否与平台一致。
  2. 依赖：把脚本里用到的外部命令按「显式配置 > ~~/bin > PATH」解析一遍，
     列出缺哪些，缺了会影响哪个功能。
  3. 冒烟：把配置复制到临时目录，把 current.conf 指向目标平台，用本机 mpv
     以 `--vo=null --ao=null --idle` 跑一次，只报「语法错误」，忽略
     「此平台不支持该选项」这类预期错误。

用法：
    python3 tools/platform/doctor.py                 # 静态 + 依赖
    python3 tools/platform/doctor.py --simulate windows
    python3 tools/platform/doctor.py --json
"""
from __future__ import annotations

import argparse
import glob
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
CONFIG_DIRS = ("mpv.d",)
PLATFORM_DIR = REPO / "mpv.d" / "platform"

# 外部命令 -> 使用它的功能（只在提示缺依赖时使用）
TOOLS = {
    "ffmpeg": ("视频导出/缩略图/字幕同步", {"linux": "apt install ffmpeg", "windows": "winget install Gyan.FFmpeg"}),
    "ffprobe": ("媒体信息", {"linux": "apt install ffmpeg", "windows": "winget install Gyan.FFmpeg"}),
    "curl": ("在线媒体/IPTV/跳段查询", {"linux": "apt install curl", "windows": "Windows 10+ 自带"}),
    "yt-dlp": ("在线视频解析", {"linux": "~~/online-media/runtime/yt-dlp", "windows": "pip install yt-dlp"}),
    "python": ("在线媒体账号/缓存维护/IPTV", {"linux": "apt install python3", "windows": "winget install Python.Python.3.12"}),
    "alass": ("字幕同步（engine=alass）", {"linux": "~~/bin/alass", "windows": "~~/bin/alass.exe"}),
    "ffsubsync": ("字幕同步（engine=ffsubsync）", {"linux": "uv tool install ffsubsync", "windows": "pip install ffsubsync"}),
    "fc-scan": ("字体目录精简（Linux 专属）", {"linux": "apt install fontconfig", "windows": "不支持"}),
    "qdbus6": ("KDE 置顶（Linux 专属）", {"linux": "apt install qdbus-qt6", "windows": "不支持"}),
    "nvidia-smi": ("显存占用（可选）", {"linux": "随驱动", "windows": "随驱动"}),
}

PATH_LIST_OPTIONS = ("audio-file-paths", "sub-file-paths", "sub-fonts-dir", "osd-fonts-dir")

# 不在 `mpv --list-options` 里但合法的写法（profile 元选项 / include）
NOT_LISTED_OPTIONS = {"include", "profile", "profile-desc", "profile-cond", "profile-restore"}


def detect_platform() -> str:
    if sys.platform.startswith("win"):
        return "windows"
    if sys.platform == "darwin":
        return "macos"
    return "linux"


def read_conf_files() -> dict[Path, str]:
    files = {}
    for directory in CONFIG_DIRS:
        for path in sorted((REPO / directory).rglob("*.conf")):
            files[path] = path.read_text(encoding="utf-8")
    entry = REPO / "mpv.conf"
    if entry.is_file():
        files[entry] = entry.read_text(encoding="utf-8")
    return files


def expand(path: str) -> Path:
    return Path(str(path).replace("~~", str(REPO)))


def static_checks(files: dict[Path, str], platform: str) -> list[str]:
    problems: list[str] = []

    # include 目标
    for path, text in files.items():
        for line in text.splitlines():
            s = line.strip()
            if s.startswith("#"):
                continue
            m = re.match(r"include\s*=\s*(.+)$", s)
            if not m:
                continue
            target = m.group(1).strip()
            resolved = expand(target)
            if "*" in target or "?" in target or "[" in target:
                # mpv 的 include 支持通配符，只要求至少匹配到一个文件
                if not glob.glob(str(resolved)):
                    problems.append(f"{path.name}: include 通配符没有匹配 -> {target}")
                continue
            if not resolved.is_file():
                problems.append(f"{path.name}: include 目标不存在 -> {target}")
            elif resolved.suffix == ".conf" and resolved.name == "current.conf":
                continue

    # current.conf 指向
    current = PLATFORM_DIR / "current.conf"
    if not current.is_file():
        problems.append("mpv.d/platform/current.conf 缺失（运行 switch.py --write）")
    else:
        declared = None
        for line in current.read_text(encoding="utf-8").splitlines():
            m = re.match(r"#\s*platform=(\S+)", line.strip())
            if m:
                declared = m.group(1)
        if declared != platform:
            problems.append(f"current.conf 指向 {declared or '未知'}，当前平台是 {platform}")

    # 平台 fragmen 自身的形状
    for name in ("linux", "windows"):
        fragment = PLATFORM_DIR / f"{name}.conf"
        if not fragment.is_file():
            problems.append(f"缺少 mpv.d/platform/{name}.conf")
            continue
        for lineno, line in enumerate(fragment.read_text(encoding="utf-8").splitlines(), 1):
            s = line.strip()
            if not s or s.startswith("#") or s.startswith("#include"):
                continue
            m = re.match(r"([a-z0-9-]+)\s*=\s*(.*)$", s)
            if not m:
                continue
            key, value = m.group(1), m.group(2)
            if key in PATH_LIST_OPTIONS:
                if name == "windows" and ";" not in value and len(value.split(":")) > 1:
                    problems.append(f"windows.conf:{lineno} {key} 用了 ':' 分隔，Windows 需要 ';'")
                if name == "linux" and ";" in value:
                    problems.append(f"linux.conf:{lineno} {key} 用了 ';' 分隔，Linux 需要 ':'")
            if key == "input-ipc-server":
                if name == "windows" and not value.startswith("\\\\.\\pipe\\"):
                    problems.append(f"windows.conf:{lineno} input-ipc-server 应为命名管道")
                if name == "linux" and not value.startswith("/"):
                    problems.append(f"linux.conf:{lineno} input-ipc-server 应为 unix socket 路径")
    return problems


def option_names(mpv_bin: str | None) -> set[str] | None:
    if not mpv_bin:
        return None
    try:
        out = subprocess.run([mpv_bin, "--list-options"], capture_output=True, text=True, timeout=30)
    except Exception:
        return None
    if out.returncode != 0:
        return None
    names = set()
    for line in out.stdout.splitlines():
        m = re.match(r"\s*--([a-z0-9-]+)", line)
        if m:
            names.add(m.group(1))
    return names or None


def check_option_names(files: dict[Path, str], known: set[str] | None) -> list[str]:
    if not known:
        return []
    problems = []
    skip_files = {"windows.conf", "linux.conf"} if detect_platform() == "linux" else set()
    for path, text in files.items():
        if path.name in skip_files:
            continue  # 跨平台 fragment 的选项本机 mpv 未必编译进来
        for lineno, line in enumerate(text.splitlines(), 1):
            s = line.strip()
            if not s or s.startswith("#"):
                continue
            m = re.match(r"#*([a-z0-9-]+)\s*=", s)
            if m and m.group(1) not in known and m.group(1) not in NOT_LISTED_OPTIONS:
                problems.append(f"{path.name}:{lineno} 选项不存在：{m.group(1)}")
    return problems


def resolve_tool(name: str, platform: str) -> str | None:
    exe = name + ".exe" if platform == "windows" and not name.endswith(".exe") else name
    bundled = REPO / "bin" / exe
    if bundled.is_file():
        return str(bundled)
    return shutil.which(exe)


def check_tools(platform: str) -> dict[str, str]:
    missing = {}
    for name, (feature, hint) in TOOLS.items():
        if resolve_tool(name, platform) is None:
            if name == "python" and resolve_tool("python3", platform):
                continue
            if name == "yt-dlp" and (REPO / "online-media" / "runtime" / "yt-dlp").is_file():
                continue
            if platform == "windows" and name in ("fc-scan", "qdbus6"):
                continue  # Linux 专属
            missing[name] = f"{feature}（{hint.get(platform, '-')}）"
    return missing


def simulate(platform: str, mpv_bin: str, verbose: bool) -> list[str]:
    with tempfile.TemporaryDirectory(prefix="uperfic-sim-") as tmp:
        # 只复制配置本身：脚本/缓存与本次冒烟无关，也能避开运行时留下的 socket 文件
        root = Path(tmp) / "config"
        root.mkdir(parents=True)
        for name in ("mpv.conf", "input.conf"):
            src = REPO / name
            if src.is_file():
                shutil.copy2(src, root / name)
        shutil.copytree(REPO / "mpv.d", root / "mpv.d", ignore_dangling_symlinks=True)
        (root / "mpv.d" / "platform" / "current.conf").write_text(
            f"# 由 doctor.py --simulate 生成\n# platform={platform}\n"
            f"include=~~/mpv.d/platform/{platform}.conf\n", encoding="utf-8")
        cmd = [mpv_bin, f"--config-dir={root}", "--idle=no", "--vo=null", "--ao=null",
               "--msg-level=all=warn"]
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=90)
        host = detect_platform()
        problems = []
        for line in (proc.stdout + proc.stderr).splitlines():
            s = line.strip()
            if not s:
                continue
            if "not supported" in s or "isn't supported" in s or "could not be parsed" in s:
                # 本机没有目标平台的驱动/后端，属预期
                continue
            # 目标平台 fragment 里本机不支持的选项（gpu-api/gpu-context/ao/...）
            m = re.search(r"platform/(linux|windows)\.conf:\d+: setting option .* failed", s)
            if m and m.group(1) != host:
                continue
            if s.startswith("[") or s.startswith("VO") or s.startswith("AO"):
                continue
            if re.search(r"(error|invalid|unknown|failed)", s, re.I):
                problems.append(s)
        if verbose:
            problems.append(f"(exit={proc.returncode})")
        return problems


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--platform", choices=("linux", "windows", "macos"))
    ap.add_argument("--mpv-bin", default=os.environ.get("MPV_BIN", "mpv"))
    ap.add_argument("--simulate", choices=("linux", "windows"), help="用本机 mpv 冒烟目标平台配置")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--verbose", action="store_true")
    args = ap.parse_args()

    platform = args.platform or detect_platform()
    files = read_conf_files()
    report: dict[str, object] = {"platform": platform}

    problems = static_checks(files, platform)
    mpv_bin = shutil.which(args.mpv_bin) or (args.mpv_bin if Path(args.mpv_bin).is_file() else None)
    known = option_names(mpv_bin)
    problems += check_option_names(files, known)
    report["static"] = problems

    missing = check_tools(platform)
    report["missing_tools"] = missing
    report["mpv_found"] = bool(mpv_bin)

    if args.simulate:
        if not mpv_bin:
            report["simulate"] = ["未找到 mpv，可执行文件无法冒烟"]
        else:
            report["simulate"] = simulate(args.simulate, mpv_bin, args.verbose)

    if args.json:
        print(json.dumps(report, ensure_ascii=False, indent=2))
    else:
        print(f"平台：{platform}   mpv：{mpv_bin or '未找到'}")
        if problems:
            print("静态检查：")
            for item in problems:
                print(f"  ✗ {item}")
        else:
            print("静态检查：通过")
        if missing:
            print("缺失依赖：")
            for name, why in missing.items():
                print(f"  - {name}: {why}")
        else:
            print("依赖解析：齐全")
        if args.simulate:
            sim = report["simulate"]
            print(f"冒烟（{args.simulate}）：")
            if sim:
                for item in sim:
                    print(f"  ✗ {item}")
            else:
                print("  通过（只忽略本机缺失后端导致的预期错误）")

    hard_fail = bool(problems) or bool(report.get("simulate"))
    return 1 if hard_fail else 0


if __name__ == "__main__":
    raise SystemExit(main())
