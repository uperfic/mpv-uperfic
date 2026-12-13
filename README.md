<div align="center">

<img src="tools/icons/uperfic-mpv.svg" width="110" alt="mpv-Uperfic">

# mpv-Uperfic

**一套开箱即用的 mpv 配置**：uosc 界面、播放记录、弹幕、在线媒体、缩略图预览、字幕全流程、蓝光菜单。
纯 Lua 脚本实现，Linux 与 Windows 共用一份配置。

[![License](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE.md)
[![mpv](https://img.shields.io/badge/mpv-0.36%2B-691f1f.svg)](https://mpv.io)
[![Platform](https://img.shields.io/badge/platform-Linux%20%7C%20Windows-lightgrey.svg)](#安装)

<img src="docs/ui-menu.webp" width="440" alt="右键菜单"> <img src="docs/ui-history.webp" width="440" alt="播放记录">

配色取自 Logo 本身（底 `#160A13`、主色红 `#F4515C`、激活洋红 `#E0236B`），桌面图标与启动页图同一套 SVG 源文件。

</div>

## 功能

| 分类 | 说明 |
| --- | --- |
| **界面 (uosc)** | 底栏 + 右键菜单 + 搜索面板，中英双语；开关类 OSD 统一「名称：开/关」；图标字体按需下载 |
| **播放记录** | 记录存 `state/recent.jsonl`，可筛选/排序/搜索/删除条目；`Ctrl+n` 存快照，支持断点续播 |
| **弹幕** | B 站 / 巴哈 / 斗鱼 / 抖音；ASS 弹幕、彩色、智能补色、密度/速度/透明度、关键词屏蔽；按显示器刷新率自适应 |
| **在线媒体** | B 站（含直播/雪碧图进度条预览）、YouTube、抖音、斗鱼、虎牙；账号 Cookie 按平台隔离（0600），扫码登录；AList/WebDAV 网盘浏览（`ALT+a`） |
| **字幕** | 同名自动加载、`Fonts/` 目录字体探测、ASSRT 在线搜索、`alass` 时间轴同步、内封字幕导出、AI 字幕、主/次字幕独立样式 |
| **画面** | 动态去黑边、去色带、反交错、ICC 自动校色、Anime4K/RAVU 着色器按显存分级；截图/动图/片段无损剪切 |
| **窗口** | 置顶三态（KDE Wayland 走 KWin D-Bus）、最小化暂停或仅留音频、画中画、音乐模式、起播全屏 |
| **工程性** | 状态统一存 `state/state.json`（`flock` + 原子 rename）；日志按级别过滤并滚动；平台差异集中在 `mpv.d/platform/*.conf` 与 `script-modules/uperfic-platform.lua` |

## 安装

> 需要 **mpv 0.36+**（脚本用到 `script-modules`、`user-data`、`overlay-add`）。

**Linux**

```bash
git clone https://github.com/uperfic/mpv-uperfic.git ~/.config/mpv   # 已有配置先备份
sudo apt install mpv ffmpeg yt-dlp alass fontconfig wl-clipboard xdg-utils libbluray-bdj default-jre
tools/fonts/fetch-osd-fonts.sh        # 图标字体（必需，仓库不带字体）
python3 tools/platform/doctor.py      # 自检
```

**Windows**

```powershell
# 1. 下载 mpv git 构建（shinchiro/mpv-winbuild-cmake），解压到 D:\mpv
# 2. 克隆成 portable_config（与 mpv.exe 同级）
git clone https://github.com/uperfic/mpv-uperfic.git D:\mpv\portable_config
# 3. Git Bash 里下图标字体
bash tools/fonts/fetch-osd-fonts.sh
# 4. 自检
powershell -ExecutionPolicy Bypass -File tools\platform\smoke.ps1
```

文本字体全部用系统自带（Windows: `Microsoft YaHei UI` + DirectWrite；Linux: Noto CJK），不需要额外装字体。

> ⚠️ **Windows 版尚未实机测试**，请按试用对待；遇到问题先跑 `tools\platform\smoke.ps1`，附输出提 issue。

打 Windows 便携包：`python3 tools/package/build-windows-package.py --verify`（不含 mpv 二进制，自动排除 Cookie/日志/状态）。

## 依赖（缺了不影响启动，只是对应功能不可用）

| 功能 | 需要 |
| --- | --- |
| 在线视频解析 / 直播 | `yt-dlp`；在线媒体与账号登录需 Python 3.10+（`requests`） |
| 字幕时间轴同步 | `alass`（推荐）或 `ffsubsync` |
| 导出动图/片段/字幕、AI 字幕 | `ffmpeg` / `ffprobe` |
| 蓝光 BD-J 菜单 | JDK 17 + `libbluray-bdj` |
| 剪贴板、打开目录 | Linux：`wl-clipboard`、`xdg-utils`；Windows 用系统 API |

可执行文件放 `bin/`（优先于 PATH）或 `online-media/runtime/`，脚本自动找到。

## 字体

仓库**不含任何字体文件**（第三方字体有 Apache-2.0 / OFL 许可，不再分发），首次使用跑一次：

```bash
tools/fonts/fetch-osd-fonts.sh            # uosc 必需：uosc_icons.otf + uosc_textures.ttf（约 0.4MB）
tools/fonts/fetch-osd-fonts.sh --legacy   # 连带 Material 图标字体（自制 OSD 图标时才需要）
tools/fonts/fetch-osd-fonts.sh --check    # 检查是否齐
```

默认走 jsDelivr（国内可达），失败自动回退 `raw.githubusercontent.com`；Windows 手动下载命令见 [`fonts/osd/README.md`](fonts/osd/README.md)。

- 装到 `fonts/osd/`（`mpv.d/osd.conf` 里 `osd-fonts-dir=~~/fonts/osd` 指过去）；该目录只放图标字体，中文字体用系统的。
- 自带字幕字体：放 `fonts/sub/`，在 profile 里设 `sub-fonts-dir=~~/fonts/sub`；视频同目录的 `Fonts/` 也会被自动识别。

## 快捷键（完整列表见 [`input.conf`](input.conf)，每项都带 `#menu:` 注释）

| 快捷键 | 功能 |
| --- | --- |
| `SPACE` / `←` `→` / `SHIFT+←→` | 播放暂停 / ±5s / ±1s 精确 |
| `o` / `CTRL+o` / `ALT+a` | 内置文件浏览器 / 原生打开对话框 / 网盘 |
| `N` / `CTRL+n` / `CTRL+h` | 播放记录菜单 / 存快照 / 开关播放记录 |
| `F7` `F8` `F10` `F11` / `y` `j` | 播放列表 / 章节 / 音轨 / 字幕 / 选音轨 / 选字幕 |
| `b` / `p` / `ALT+t` / `ALT+h` | 最小化 / 画中画 / 置顶三态 / 最小化后只留音频 |
| `CTRL+d` / `CTRL+D` | 开/关弹幕 / 弹幕菜单 |
| `s` `S` `CTRL+s` / `w` `CTRL+w` | 截图（同源尺寸/带字幕/窗口）/ 动图标记与导出 |
| `c` / `CTRL+C` / `A` `C` `D` `d` | 片段标记 / 清除标记 / 宽高比·去黑边·去色带·反交错 |
| `CTRL+f` / `CTRL+ALT+m` / `ALT+m` / `ALT+f` | 在线字幕 / 时间轴同步 / 导出内封字幕 / AI 字幕 |
| `ALT+c` `ALT+e` `ALT+r` / `ALT+w` `ALT+g` | 章节标记/改名/删除 / 导出 `chp`、`ogm` |

## 配置结构

```
~/.config/mpv/
├── mpv.conf                 入口：按顺序 include mpv.d/（顺序即优先级）
├── mpv.d/                   general / video / audio / subtitles / osd / profiles / auto-profiles
│   └── platform/            linux.conf / windows.conf / current.conf
├── input.conf               快捷键 + 右键菜单（单文件）
├── script-opts/*.conf       各脚本参数
├── scripts/ script-modules/ Lua 脚本与公共模块
└── state/ files/ cache/     运行后生成：状态、历史、日志、输出、缓存
```

改这里的顺序就是优先级：`mpv.d/` 后值覆盖前值，平台差异放 `mpv.d/platform/*.conf`。改动 `mpv.conf`、`input.conf`、`scripts/`、`script-opts/` 后需重启 mpv 生效。

## 自带工具

| 路径 | 作用 |
| --- | --- |
| `tools/platform/doctor.py` | 体检：配置解析、平台选择、依赖是否齐全 |
| `tools/platform/switch.py` | 切换/校验平台（`--platform windows --write` / `--check`） |
| `tools/package/build-windows-package.py` | 打 Windows 便携包（改 `current.conf`、排除 Cookie/日志/状态） |
| `tools/icons/render-icons.sh` | 三档 SVG → 全部 hicolor 尺寸 + 启动页图（`--install` 才写入系统） |
| `tools/config-tool/` `tools/mpv-web/` | PySide6 图形配置工具 / 浏览器「用 mpv 播放」按钮 |

## 仓库里不会有的东西

`.gitignore` 已挡掉，克隆下来是干净配置：`state/`（播放记录、书签、设置、日志）、`online-media/*-cookies.txt`、`tools/mpv-web/mpv-web.env`（复制 `.example` 自己生成 token）、`fonts/osd/`（用脚本下载）、`fonts/sub/`（你自备）、`cache/ files/ dist/`、`script-assets/startup-format-logos/runtime/`。

## 致谢

- **[mpv-Yaozhi](https://github.com/Yaozhil/mpv-Yaozhi)**（YaoPlayer）— 分叉起点：中文化整合包思路、uosc 中文化与右键菜单骨架、弹幕/网盘/章节/截图脚本组织方式。
- **[uosc](https://github.com/tomasklaen/uosc)** — 底栏、菜单、搜索面板框架；本仓库在其上做了大量二次开发（历史菜单、网盘子菜单、语言切换、配色、光标定位修复）。
- 以及 [uosc_danmaku](https://github.com/Tony15246/uosc_danmaku)、[thumbfast](https://github.com/po5/thumbfast)、[Anime4K](https://github.com/bloc97/Anime4K)、[RAVU](https://github.com/bjin/mpv-prescalers)、[yt-dlp](https://github.com/yt-dlp/yt-dlp)、[alass](https://github.com/kaegi/alass)、[ffmpeg](https://ffmpeg.org)、Material Icons 图标集。

各脚本头部保留了原作者信息；第三方着色器、字体、图标遵循其自身许可。

## 许可

[MIT](LICENSE.md)。仅供个人媒体播放，不含任何破解或版权规避手段；在线媒体功能只是调用公开接口与用户自己的账号 Cookie。
