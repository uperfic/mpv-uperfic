#!/usr/bin/env python3
"""把当前配置打成 Windows 便携包（portable_config 布局）。

产出结构（`--out` 下）：

    uperfic-mpv-<ver>/
    ├── mpv.exe 等            ← 仅当给了 --mpv-bin（否则留空，用户自备 mpv）
    └── portable_config/      ← 本仓库配置的可运行子集
        ├── mpv.conf / input.conf / inputevent_key.conf / fonts.conf
        ├── mpv.d/            ← current.conf 已强制指向 windows
        ├── scripts/ script-modules/ script-opts/
        ├── fonts/osd/        ← uosc 图标字体（必须）；fonts/sub 需 --with-fonts
        ├── script-assets/    ← 启动页图标 + i18n
        ├── shaders/ icc/     ← 需 --with-shaders
        ├── online-media/ network-media/   ← 只带 .py/.txt，不带 runtime/ 与 vendor/
        ├── bin/              ← 放 alass.exe / yt-dlp.exe 等本地工具
        ├── state/ cache/ files/           ← 空目录占位
        └── README-Windows.md ← 依赖清单与启动说明

默认**不含 mpv 二进制、不含系统字体**（字体走 Windows 自带的 Microsoft YaHei UI；
只带 uosc 必需的 `fonts/osd` 图标字体，由 `tools/fonts/fetch-osd-fonts.sh`
下载，仓库本身不含字体；`--strip-fonts` 可连它一起去掉）。

默认排除（体积/本机状态）：`cache/ state/ files/ .config-tool/ __pycache__/
*.log online-media/runtime/ network-media/vendor/ script-assets/startup-format-logos/
fonts/sub/ shaders/ tools/config-tool/`。对应开关：`--with-fonts --with-shaders
--with-logos --with-tools --slim`。

用法（Windows 或 Linux 均可，Linux 上产出的是同一份跨平台配置）：
    python tools/package/build-windows-package.py
    python tools/package/build-windows-package.py --strip-fonts        # 连图标字体也不带
    python tools/package/build-windows-package.py --out D:\\dist --no-zip --verify
"""
from __future__ import annotations

import argparse
import hashlib
import os
import shutil
import subprocess
import sys
import tempfile
import time
import zipfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
NAME = "uperfic-mpv"

# 配置本体：总是带上
ALWAYS = [
    "mpv.conf", "input.conf", "inputevent_key.conf", "fonts.conf",
    "mpv.d", "scripts", "script-modules", "script-opts",
    "fonts/osd", "script-assets/idle-branding", "script-assets/i18n",
    "script-assets/window-controls", "icc", "online-media", "network-media", "bin",
    "tools/platform",  # switch/doctor/smoke，很小，README 的自检命令要用
]
# 体积大 / 可选
OPTIONAL = {
    "fonts/sub": "with-fonts",
    "shaders": "with-shaders",
    "script-assets/startup-format-logos": "with-logos",
    "tools": "with-tools",
}
# 本机状态与产物：永不打包
EXCLUDE_DIRS = {"cache", "state", "files", ".config-tool", "__pycache__", ".git", "dist", "online-media/runtime",
                "network-media/vendor", "tools/config-tool", "tools/mpv-web/test"}
EXCLUDE_NAMES = {".gitignore", "Thumbs.db", "desktop.ini"}
EXCLUDE_SUFFIX = {".log", ".pyc", ".pyo", ".bak", ".tmp", ".zip", ".sock"}
# 绝不打包：账号 cookie / 令牌 / 本机状态快照
EXCLUDE_GLOBS = ("*-cookies.txt", "*.cookie", "*token*", "*secret*", "state.json",
                 "recent.jsonl", "bookmarks.jsonl", "runtime-manifest.json")

PLACEHOLDER_DIRS = ["state", "cache", "state/logs", "state/locks", "cache/fonts",
                    "files/screenshots", "files/animated", "files/chapters", "files/cutfragments"]

README = """\
# mpv-Uperfic — Windows 配置包（portable_config）

本包**不含 mpv 本体**，也**不附带任何系统字体**：字体全部用 Windows 自带的
（`Microsoft YaHei UI` 等，见下）。目录里已有 `mpv.d/platform/current.conf`
指向 `windows.conf`（d3d11 / WASAPI / 命名管道 IPC）。

## 1. 装 mpv

1. 从 GitHub 下载 Windows 构建（x86_64，选带 `git` 的最新版）：
   <https://github.com/shinchiro/mpv-winbuild-cmake/releases>
   或上游官方说明 <https://mpv.io/installation/>。
2. 解压到任意目录（例如 `D:\\mpv`），确认里面有 `mpv.exe`。
3. 把本包里的 **`portable_config` 整个目录**放到 `mpv.exe` 同级。
   最终结构：

       D:\\mpv\\mpv.exe
       D:\\mpv\\portable_config\\mpv.conf
       D:\\mpv\\portable_config\\mpv.d\\platform\\windows.conf

启动 `mpv.exe` 即生效；不需要写 `%APPDATA%`。

## 2. 字体策略（本包不含字体文件）

| 用途 | 用的字体 | 来源 |
| --- | --- | --- |
| 字幕默认 | `Microsoft YaHei UI` | Windows 10/11 自带 |
| OSD/UI 文本 | `Microsoft YaHei UI` | Windows 10/11 自带 |
| 字幕里指定的 楷体/仿宋/黑体/宋体 | 系统同名 | Windows 自带（`simkai.ttf`/`simfang.ttf`/`simhei.ttf`/`simsun.ttc`） |
| uosc 图标 | 包内 `fonts/osd/` 的 4 个图标字体（约 0.9MB） | `tools/fonts/fetch-osd-fonts.sh --legacy` 下载（仓库不含字体文件），必需 |

- `sub-font-provider=auto`：Windows 上走 **DirectWrite**（不加装 fontconfig），字体按需取系统字体。
- **视频同目录的 `Fonts/`** 仍会被自动识别（`sub-fonts-dir-auto.lua`）：Windows 无 `fc-scan`
  与符号链接，直接整目录交给 libass，小目录无额外开销。
- 若确实要随包附带某个字体：新建 `portable_config\\fonts\\sub\\` 把 `.ttf/.otf` 放进去，
  再在 `mpv.d/profiles.conf` 里给需要它的 profile 设 `sub-fonts-dir=~~/fonts/sub`。

## 3. 依赖（按需装，缺了只影响对应功能）

| 功能 | 需要 |
| --- | --- |
| 在线视频解析 | `yt-dlp`：`pip install yt-dlp`，或放 `portable_config\\bin\\yt-dlp.exe` |
| 在线媒体/直播/账号 | Python 3.10+（`winget install Python.Python.3.12`）+ `pip install requests` |
| 字幕同步 | `alass`（放 `bin\\alass.exe`）或 `ffsubsync`（`pip install ffsubsync`） |
| 视频导出/缩略图 | `ffmpeg`/`ffprobe`：`winget install Gyan.FFmpeg`，或放 `bin\\` |
| 蓝光菜单/BD-J | JDK 17（如 Temurin）+ libbluray BD-J |

`portable_config\\bin\\` 优先级高于 PATH（见 `bin/README.md`）。

## 4. 自检

```powershell
python .\\tools\\platform\\doctor.py            # 静态 + 依赖
python .\\tools\\platform\\doctor.py --simulate windows
powershell -ExecutionPolicy Bypass -File .\\tools\\platform\\smoke.ps1
python .\\tools\\platform\\switch.py --check     # 确认 current.conf = windows
```

日志：`portable_config\\state\\logs\\mpv.log`（过滤后）与 `mpv.raw.log`（原始）。
第一次启动会在 `state\\`、`cache\\`、`files\\` 下建目录，都是本机数据，不需要备份。

## 5. 常用快捷键（完整见 `input.conf`）

`SPACE` 播放/暂停 · `←/→` 快退/快进 · `f` 全屏 · `o` 打开文件 · `ALT+a` 网盘 ·
`N` 播放记录/书签 · `Ctrl+n` 存快照 · `Ctrl+h` 开关播放记录 · `ALT+h` 最小化播放音频。

## 6. 与 Linux 版的差异

平台相关项集中在 `mpv.d/platform/{linux,windows}.conf`，其余配置与脚本完全共用。
换机器时切换平台：`python tools\\platform\\switch.py --platform windows`。
"""


def digest(path: Path) -> str:
    h = hashlib.sha1()
    for p in sorted(path.rglob("*")):
        if p.is_file():
            h.update(str(p.relative_to(path)).encode())
            h.update(str(p.stat().st_size).encode())
    return h.hexdigest()[:8]


def should_skip(rel: Path, include_tools: bool) -> bool:
    parts = rel.parts
    # 逐级前缀匹配：EXCLUDE_DIRS 里既有 "cache" 也有 "online-media/runtime" 这种多段路径
    for i in range(1, len(parts)):
        if "/".join(parts[:i]) in EXCLUDE_DIRS or parts[i - 1] in EXCLUDE_DIRS:
            return True
    if parts and parts[0] == "tools":
        if include_tools:
            return False
        # 没开 --with-tools 时只保留平台自检脚本
        if len(parts) > 1 and parts[1] == "platform":
            return False
        return True
    if rel.name in EXCLUDE_NAMES or rel.suffix in EXCLUDE_SUFFIX:
        return True
    if any(rel.match(pattern) for pattern in EXCLUDE_GLOBS):
        return True
    return False


def copy_tree(src: Path, dst: Path, include_tools: bool) -> int:
    count = 0
    for path in sorted(src.rglob("*")):
        rel = path.relative_to(REPO)
        if path.is_dir() or should_skip(rel, include_tools):
            continue
        target = dst / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(path, target)
        count += 1
    return count


def force_windows_platform(root: Path) -> None:
    current = root / "mpv.d" / "platform" / "current.conf"
    current.write_text(
        "# 由 tools/package/build-windows-package.py 生成\n"
        "# platform=windows\n"
        "include=~~/mpv.d/platform/windows.conf\n",
        encoding="utf-8",
    )


def copy_mpv(mpv_bin: Path, dest: Path) -> list[str]:
    dest.mkdir(parents=True, exist_ok=True)
    copied = []
    if mpv_bin.is_file():
        shutil.copy2(mpv_bin, dest / mpv_bin.name)
        return [mpv_bin.name]
    for item in mpv_bin.iterdir():
        if item.is_file() and (item.suffix.lower() in {".exe", ".dll"} or item.name.startswith("mpv")):
            shutil.copy2(item, dest / item.name)
            copied.append(item.name)
    return copied


def make_zip(root: Path, zip_path: Path) -> None:
    if zip_path.exists():
        zip_path.unlink()
    with zipfile.ZipFile(zip_path, "w", zipfile.ZIP_DEFLATED, compresslevel=6) as zf:
        for path in sorted(root.rglob("*")):
            if path.is_file():
                zf.write(path, path.relative_to(root.parent))
            elif path.is_dir() and not any(path.iterdir()):
                zf.writestr(str(path.relative_to(root.parent)) + "/", "")


def ensure_icon_fonts(force: bool = False) -> bool:
    """fonts/osd 缺字体时尝试用仓库脚本补齐（仓库不携带第三方字体）。"""
    out = REPO / "fonts/osd"
    script = REPO / "tools/fonts/fetch-osd-fonts.sh"
    if not force and (out / "uosc_icons.otf").exists() and (out / "uosc_textures.ttf").exists():
        return True
    if not script.exists() or shutil.which("bash") is None:
        print("  ! fonts/osd 缺少 uosc 图标字体，且无法自动下载（请手动运行 tools/fonts/fetch-osd-fonts.sh）")
        return False
    print("  · fonts/osd 缺图标字体，自动下载…")
    res = subprocess.run(["bash", str(script), "--legacy"], capture_output=True, text=True)
    if res.returncode != 0:
        tail = (res.stderr or res.stdout).strip().splitlines()
        print("  ! 自动下载失败：" + (tail[-1] if tail else "未知错误"))
        return False
    return (out / "uosc_icons.otf").exists()


def verify(root: Path, mpv: str | None, require_icon_fonts: bool = True) -> int:
    """静态校验：必带文件齐全 + current.conf 指向 windows + 可选 mpv 冒烟。"""
    problems = []
    required = ["mpv.conf", "input.conf", "mpv.d/platform/windows.conf",
                "script-modules/uperfic-platform.lua", "scripts/00-platform.lua",
                "script-assets/idle-branding/manifest.json"]
    if require_icon_fonts:
        required.append("fonts/osd")
    for name in required:
        if not (root / name).exists():
            problems.append(f"缺少 {name}")
    current = (root / "mpv.d/platform/current.conf").read_text(encoding="utf-8")
    if "platform=windows" not in current:
        problems.append("current.conf 未指向 windows")
    if "platform/current.conf" not in (root / "mpv.conf").read_text(encoding="utf-8"):
        problems.append("mpv.conf 未 include platform/current.conf")
    if mpv and Path(mpv).exists():
        out = subprocess.run([mpv, f"--config-dir={root}", "--idle=no", "--vo=null", "--ao=null",
                              "--msg-level=all=warn"], capture_output=True, text=True, timeout=120)
        pending = 0  # 本机缺 d3d11 后端时，紧跟 "isn't supported" 后面几行都是它的连带错误
        for line in (out.stdout + out.stderr).splitlines():
            s = line.strip()
            if not s:
                continue
            if "not supported" in s or "isn't supported" in s:
                pending = 2
                continue
            if pending:
                pending -= 1
                continue
            if "windows.conf" in s and ("failed" in s or "parsing" in s):
                problems.append(s)
    for item in problems:
        print(f"  ✗ {item}")
    return 1 if problems else 0


def main() -> int:
    ap = argparse.ArgumentParser(description="打包 Windows 便携配置")
    ap.add_argument("--out", default=str(REPO / "dist"), help="输出目录（默认 dist/）")
    ap.add_argument("--version", default=time.strftime("%Y%m%d"),
                    help="包名后缀（默认当天日期；配置内容哈希会附在后面）")
    ap.add_argument("--mpv-bin", help="mpv.exe 或其所在目录，给了就连二进制一起打包")
    ap.add_argument("--with-fonts", action="store_true", help="包含 fonts/sub 字幕字体（约 50MB）")
    ap.add_argument("--with-shaders", action="store_true", help="包含 shaders/（约 21MB）")
    ap.add_argument("--with-logos", action="store_true", help="包含启动格式图标（约 67MB）")
    ap.add_argument("--with-tools", action="store_true", help="包含 tools/（诊断与图标/打包脚本）")
    ap.add_argument("--slim", action="store_true", help="只带最小可运行集（等价于不加任何 --with-*）")
    ap.add_argument("--fetch-fonts", action="store_true",
                    help="打包前用 tools/fonts/fetch-osd-fonts.sh 补齐图标字体（默认也自动尝试）")
    ap.add_argument("--strip-fonts", action="store_true",
                    help="连 fonts/osd 的 4 个图标字体也不带（uosc 图标/进度条图标会消失）")
    ap.add_argument("--no-zip", action="store_true", help="只生成目录，不压 zip")
    ap.add_argument("--verify", action="store_true", help="打包后跑静态校验（有 mpv 时顺带冒烟）")
    args = ap.parse_args()

    include_tools = args.with_tools and not args.slim
    out_root = Path(args.out).expanduser().resolve()
    out_root.mkdir(parents=True, exist_ok=True)

    with tempfile.TemporaryDirectory(prefix="uperfic-pack-") as tmp:
        stage = Path(tmp) / "portable_config"
        stage.mkdir(parents=True)

        if not args.strip_fonts:
            ensure_icon_fonts(force=args.fetch_fonts)

        targets = list(ALWAYS)
        if args.strip_fonts:
            targets = [t for t in targets if t != "fonts/osd"]
        if args.with_fonts and not args.slim:
            targets.append("fonts/sub")
        if args.with_shaders and not args.slim:
            targets.append("shaders")
        if args.with_logos and not args.slim:
            targets.append("script-assets/startup-format-logos")
        if include_tools:
            targets.append("tools")

        total = 0
        for rel in targets:
            src = REPO / rel
            if not src.exists():
                print(f"  跳过（不存在）：{rel}")
                continue
            if src.is_file():
                (stage / rel).parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(src, stage / rel)
                total += 1
            else:
                total += copy_tree(src, stage, include_tools)

        for d in PLACEHOLDER_DIRS:
            (stage / d).mkdir(parents=True, exist_ok=True)
        force_windows_platform(stage)
        (stage / "README-Windows.md").write_text(README, encoding="utf-8")
        # bin/README.md 里说明的约定要跟着走（copy_tree 已带上，若被 --slim 排掉则补一份）
        if not (stage / "bin" / "README.md").exists():
            (stage / "bin").mkdir(exist_ok=True)

        name = f"{NAME}-windows-{args.version}-{digest(stage)}"
        pkg_root = out_root / name
        if pkg_root.exists():
            shutil.rmtree(pkg_root)
        pkg_root.mkdir(parents=True)
        shutil.move(str(stage), str(pkg_root / "portable_config"))

        copied_mpv = []
        if args.mpv_bin:
            mpv_path = Path(args.mpv_bin).expanduser()
            if not mpv_path.exists():
                print(f"  ! --mpv-bin 不存在：{mpv_path}")
            else:
                copied_mpv = copy_mpv(mpv_path, pkg_root)

        size_mb = sum(p.stat().st_size for p in pkg_root.rglob("*") if p.is_file()) / 1024 / 1024
        print(f"打包完成：{pkg_root}")
        print(f"  文件 {total} 个，{size_mb:.1f} MB"
              + (f"，附带 mpv 二进制 {len(copied_mpv)} 个" if copied_mpv else "（未附带 mpv.exe）"))

        if not args.no_zip:
            zip_path = out_root / f"{name}.zip"
            make_zip(pkg_root, zip_path)
            print(f"  zip：{zip_path}（{zip_path.stat().st_size / 1024 / 1024:.1f} MB）")

    if args.verify:
        print("校验：")
        rc = verify(pkg_root / "portable_config", None, not args.strip_fonts)
        print("  通过" if rc == 0 else "")
        return rc
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
