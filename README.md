<div align="center">

<img src="tools/icons/uperfic-mpv.svg" width="120" alt="mpv-Uperfic">

# mpv-Uperfic

**一套开箱即用的 mpv 配置**：uosc 界面、播放记录与书签、弹幕、在线媒体、缩略图预览、字幕全流程、蓝光菜单——全部用 Lua 脚本实现，Linux 与 Windows 共用同一份配置。

[![License](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE.md)
[![mpv](https://img.shields.io/badge/mpv-0.36%2B-691f1f.svg)](https://mpv.io)
[![Platform](https://img.shields.io/badge/platform-Linux%20%7C%20Windows-lightgrey.svg)](#安装)

</div>

---

## 目录

- [它长什么样](#它长什么样)
- [功能](#功能)
- [安装](#安装)
  - [Linux](#linux)
  - [Windows](#windows)
- [依赖](#依赖)
- [字体](#字体)
- [快捷键速查](#快捷键速查)
- [配置怎么改](#配置怎么改)
- [自带工具](#自带工具)
- [常见问题](#常见问题)
- [致谢](#致谢)
- [许可](#许可)

## 它长什么样

<div align="center">

| 右键菜单 | 播放记录 |
| :---: | :---: |
| <img src="docs/ui-menu.webp" width="440" alt="右键菜单"> | <img src="docs/ui-history.webp" width="440" alt="播放记录"> |

</div>

- **启动页**：居中 Logo + 格式标签 + 渐变底色，GPU/uosc/图案三方就绪握手后才出窗（实测 0.18s，不用等固定 3s）。
- **底栏**：播放进度、章节、音轨/字幕、循环、播放记录、音量、全屏；间距统一，只用两个 `space` 分组。
- **右键菜单**：按「打开 / 文件 / 导航 / 画面 / 视频 / 音频 / 字幕 / 工具 / 账号相关」分组，支持模糊与二级菜单，右上角图钉=置顶三态。
- **播放记录**：底栏「播放记录」直接开历史菜单，可搜索、筛选、排序，删条目原地刷新。

配色取自 Logo 本身（底 `#160A13`、主色红 `#F4515C`、激活洋红 `#E0236B`、琥珀 `#E5BC25`），桌面图标与启动页图同一套 SVG 源文件。

## 功能

| 分类 | 说明 |
| --- | --- |
| **界面 (uosc)** | 底栏 + 右键菜单 + 搜索面板，中英双语（`uperfic_language`），开关类 OSD 统一「名称：开/关」 |
| **播放记录 / 书签** | `state/recent.jsonl` + `state/bookmarks.jsonl`；支持全部/播放记录/书签/按目录去重/仅文件/仅进度/有标题/网络协议/关键词/当前播放 筛选，按添加时间/播放时间/文件名排序；`Ctrl+n` 存快照，菜单内可删除条目 |
| **断点续播** | 播放进度只有一个写入方（`history.lua`），彻底不用 mpv 原生 `watch_later`，避免「打开只有声音」这类 `vid=no` 污染 |
| **弹幕** | B 站 / 巴哈 / 斗鱼 / 抖音；支持 ASS 字幕弹幕、彩色弹幕、智能补色、密度/速度/透明度/区域调节、关键词屏蔽；按显示器刷新率自适应（60/75Hz 2× 过采样，240/360/480/540Hz 整数分频） |
| **在线媒体** | B 站（含直播/番剧/雪碧图进度条预览）、YouTube、抖音、斗鱼、虎牙；账号 Cookie 按平台隔离存放（`online-media/*-cookies.txt`，0600），扫码登录 |
| **网盘** | AList / WebDAV 目录浏览（`ALT+a`），目录优先、显示大小/修改时间、搜索、排序、收藏，同名外挂字幕自动加载 |
| **缩略图预览** | thumbfast，按片源分三档策略（本地/AList/网络），B 站雪碧图走 `x/player/videoshot` 一次 `overlay-add` |
| **字幕** | 同名自动加载、`Fonts/` 目录字体自动探测（大目录 `fc-scan` 精简软链）、ASSRT 在线搜索下载、`alass`/`ffsubsync` 时间轴同步、内封字幕导出、AI 字幕（fast-whisper）、字幕内容列表、主/次字幕独立样式与位置 |
| **章节** | 章节菜单、静音跳转（跳过片头/对白间隙）、章节制作（`ALT+c/e/r`）、导出 `chp`/`ogm` |
| **导出** | 截图（同源尺寸/窗口尺寸、含字幕、逐帧）、动图（多段标记、可带字幕）、片段无损剪切 |
| **画面** | 动态去黑边、去色带（deband 强度可调）、反交错、ICC 自动校色、Anime4K/Ani4K/RAVU 着色器按显存自动分级 |
| **窗口** | 置顶三态（`always`/`playing`/`off`，KDE Wayland 走 KWin D-Bus）、最小化暂停或仅留音频、音乐模式、画中画、起播自动全屏、原生窗口控件 |
| **蓝光** | `.iso` 自动 `bd://`、BD-J 菜单（自动查找 JVM/libbluray BD-J JAR）、蓝光标题列表 |
| **持久化** | 置顶/按键/弹幕/网盘等状态统一存 `state/state.json`，写入走 `flock` + 原子 rename，崩溃不损坏 |
| **日志** | `log_rotate`：终端/文件双通道、按级别过滤、超 8MB 滚动保留 3 份，右键可切级别 |
| **跨平台** | 平台差异只出现在 `mpv.d/platform/*.conf` 与 `script-modules/uperfic-platform.lua`；Windows 用 d3d11/WASAPI/命名管道，Linux 用 opengl/PipeWire/Unix socket |

## 安装

> 需要 **mpv 0.36+**（本仓库在自编译 `v0.42.0-dev` 与官方 Windows git 构建上测试）。脚本依赖 mpv 的 `script-modules`、`user-data`、`overlay-add` 等特性，老版本会缺功能。

### Linux

```bash
# 1. 取配置
git clone https://github.com/uperfic/mpv-uperfic.git ~/.config/mpv   # 已有配置的话先备份

# 2. 依赖（Debian/Ubuntu 示例，按需）
sudo apt install mpv ffmpeg yt-dlp alass fontconfig librsvg2-common python3-gi \
                 wl-clipboard xdg-utils libbluray-bdj default-jre

# 3. 字体（必需：仓库不带字体文件，见「字体」一节）
tools/fonts/fetch-osd-fonts.sh

# 4. 桌面图标（可选）
tools/icons/render-icons.sh --install

# 5. 桌面入口（可选，等价于自己写 mpv.desktop）
tools/desktop/install-desktop-entry.sh

# 6. 自检
python3 tools/platform/doctor.py
python3 tools/platform/switch.py --check     # 应输出 current.conf -> linux
```

### Windows

```powershell
# 1. 下 mpv（x86_64 git 构建）：https://github.com/shinchiro/mpv-winbuild-cmake/releases
#    解压到比如 D:\mpv

# 2. 取配置：直接克隆成 portable_config（放在 mpv.exe 同级）
git clone https://github.com/uperfic/mpv-uperfic.git D:\mpv\portable_config
#    或用 release 里的 zip：解压出的 portable_config 放到 mpv.exe 同级即可

# 3. 字体（必需）：Git Bash 里跑
bash tools/fonts/fetch-osd-fonts.sh

# 4. 确认平台选择
python tools\platform\switch.py --check      # current.conf -> windows

# 5. 自检
python tools\platform\doctor.py
powershell -ExecutionPolicy Bypass -File tools\platform\smoke.ps1
```

最终结构：

```
D:\mpv\
├── mpv.exe
└── portable_config\
    ├── mpv.conf
    ├── mpv.d\platform\current.conf      ← 指向 windows.conf
    └── scripts\ script-modules\ ...
```

Windows 侧文本字体全部用系统自带（字幕/OSD = `Microsoft YaHei UI`，`sub-font-provider=auto` 走 DirectWrite），**不需要额外装字体**；唯一要自己准备的是 uosc 的图标字体（`fonts/osd/`，约 0.9MB），跑一次第 3 步的脚本即可。

> ⚠️ **Windows 版可打包，但尚未经过实机测试**
>
> Windows 配置与打包流程已经在 Linux 上完成静态校验：`tools/platform/doctor.py --simulate windows` 能完整解析 `windows.conf`，`build-windows-package.py --verify` 会检查包结构、`current.conf` 指向与必带文件（这三项目前都通过）。但**没有在真正的 Windows 机器上跑过**——D3D11 渲染、WASAPI 音频、命名管道 IPC、`title-bar`、路径分隔符、Lua 脚本里的 `find`/`mkdir_p` 分支都只做过代码级检查。
>
> 因此：Windows 版请按「试用」对待，遇到问题优先跑 `powershell -ExecutionPolicy Bypass -File tools\platform\smoke.ps1`（会检查 mpv 定位、配置解析、IPC 与日志里的 Lua 错误），把输出贴到 issue 里。Linux 侧是日常使用、反复验证过的那一份。

### 打包分发给别人

```bash
python3 tools/package/build-windows-package.py --verify
# → dist/uperfic-mpv-windows-<日期>-<哈希>.zip（不含 mpv 二进制、不含系统字体）
```

`--verify` 做的是**结构校验**（包内 `current.conf` 是否为 windows、`mpv.conf` 是否 include 平台层、`fonts/osd`、`script-opts` 等必带文件是否齐、排除项是否真的被排除），在 Linux 上就能跑通；它不能替代 Windows 实机验证。

## 依赖

缺依赖不会让 mpv 起不来，只是对应功能不可用（`doctor.py` 会列出来）。

| 功能 | 需要 |
| --- | --- |
| 在线视频解析 | `yt-dlp` |
| 在线媒体 / 直播 / 账号登录 / IPTV | Python 3.10+（`requests`） |
| 字幕时间轴同步 | `alass`（推荐）或 `ffsubsync` |
| 导出动图/片段/字幕、AI 字幕 | `ffmpeg` / `ffprobe` |
| 蓝光 BD-J 菜单 | JDK 17 + `libbluray-bdj` |
| 剪贴板、打开目录 | Linux：`wl-clipboard`、`xdg-utils`；Windows 用系统 API |
| 图标渲染（仅开发） | `librsvg2-common` + `python3-gi`（或 `CHROME_BIN`）、`imagemagick` |

可执行文件放进 `bin/`（优先于 PATH）或项目内的 `online-media/runtime/`，脚本会自动找到。

## 字体

> 仓库**不包含任何字体文件**——第三方字体有自己的许可证（Apache-2.0 / OFL），与其在仓库里再分发，不如让你本地拉一份，一条命令的事。

### 1. 图标字体（必需，uosc 界面靠它）

| 文件 | 用途 | 许可证 | 来源 |
| --- | --- | --- | --- |
| `uosc_icons.otf` | 底栏/菜单的全部图标（播放、音量、箭头…） | Apache-2.0（就是 Material Icons Round） | [uosc `src/fonts/`](https://github.com/tomasklaen/uosc/tree/main/src/fonts) |
| `uosc_textures.ttf` | 底栏进度条两侧的渐隐纹理 | MIT（uosc） | 同上 |
| `MaterialIconsRound-Regular.otf` | 可选；与 `uosc_icons.otf` 是同一份字体（只有按文件名引用时才需要） | Apache-2.0 | [google/material-design-icons](https://github.com/google/material-design-icons/blob/master/font/MaterialIconsRound-Regular.otf) |
| `Material-Design-Iconic-Font.ttf` | 可选；当前脚本已不引用，自制 OSD 图标时才可能用到（mpv-Yaozhi 遗留） | SIL OFL-1.1 | [zavoloklom/material-design-iconic-font](https://github.com/zavoloklom/material-design-iconic-font) |

下载（默认走 jsDelivr CDN，国内可达；失败自动回退 `raw.githubusercontent.com`）：

```bash
tools/fonts/fetch-osd-fonts.sh            # 只下 uosc 必需的两个
tools/fonts/fetch-osd-fonts.sh --legacy   # 连带两个 Material 图标字体
tools/fonts/fetch-osd-fonts.sh --check    # 只检查是否齐
tools/fonts/fetch-osd-fonts.sh --out /tmp/f  # 下到别处
```

Windows 上没有 bash 时，用 PowerShell 手动下（路径按自己的 `portable_config` 改）：

```powershell
$dst = "$env:USERPROFILE\mpv\portable_config\fonts\osd"
New-Item -ItemType Directory -Force $dst | Out-Null
curl.exe -fL -o "$dst\uosc_icons.otf"    https://cdn.jsdelivr.net/gh/tomasklaen/uosc@main/src/fonts/uosc_icons.otf
curl.exe -fL -o "$dst\uosc_textures.ttf" https://cdn.jsdelivr.net/gh/tomasklaen/uosc@main/src/fonts/uosc_textures.ttf
```

放哪：`fonts/osd/`（`mpv.d/osd.conf` 用 `osd-fonts-dir=~~/fonts/osd` 指过去）。**别往里放中文字体**：libass 会给每个 `osd-overlay` 建独立渲染器并把目录里的字体整份读入，中文 OSD 走系统字体（Linux: Noto CJK，Windows: 微软雅黑）。

### 2. 字幕 / OSD 文本字体（可选，用系统的就行）

- **Linux**：装系统字体即可；`mpv.d/subtitles.conf` 里 `sub-font-provider=fontconfig`、`sub-fonts-dir` 留空，`fonts.conf` 只给**未安装**的字体做别名（`標楷體`、`@仿宋`、`方正准圆*`、`Segoe UI`）。
- **Windows**：`sub-font-provider=auto` 走 DirectWrite，默认 `Microsoft YaHei UI`；楷体/仿宋/黑体/宋体直接用系统同名。
- **想自带某个字体**：放进 `fonts/sub/`（已被 `.gitignore` 忽略），再在对应 profile 里设 `sub-fonts-dir=~~/fonts/sub`；视频同目录的 `Fonts/` 也会被 `sub-fonts-dir-auto.lua` 自动识别。

### 3. 许可证提醒

Material Design Icons 是 Apache-2.0（再分发要保留 LICENSE/NOTICE），Material Design Iconic Font 是 SIL OFL-1.1（再分发要随附 OFL 副本，且不能单独售卖字体），uosc 自带字体随 uosc 的 MIT。你要把配置打包发给别人时，请自行确认包内字体的合规性——仓库不带字体，就是为了让你不必处理这一步。

## 快捷键速查

> 完整列表见 [`input.conf`](input.conf)，每个快捷键都带 `#menu:` 注释（右键菜单就是由它生成的）。

| 快捷键 | 功能 |
| --- | --- |
| `SPACE` / `←` `→` / `SHIFT+←→` / `SHIFT+↑↓` | 播放暂停 / ±5s / ±1s 精确 / ±60s 精确 |
| `o` / `CTRL+o` / `ALT+a` | 内置文件浏览器 / 原生打开对话框 / 网盘（AList-WebDAV） |
| `N` / `CTRL+n` / `CTRL+h` | 播放记录菜单 / 保存快照 / 开关播放记录 |
| `<` `>` / `PGUP` `PGDWN` / `.` | 上/下一个文件 / 上/下一章节 / 下一帧 |
| `F7` `F8` `F9` `F10` `F11` `y` `j` | 播放列表 / 章节 / 版本 / 音轨 / 字幕 / 选音轨 / 选字幕 |
| `b` / `p` / `ALT+t` / `ALT+b` / `ENTER` | 最小化 / 画中画 / 置顶三态 / 全屏 / 最大化 |
| `ALT+h` | 最小化后继续播放音频（视频轨摘除，还原自动接回） |
| `CTRL+d` / `CTRL+D` | 开/关弹幕 / 弹幕综合菜单 |
| `A` / `C` / `D` / `d` / `ALT+p` | 宽高比 / 去黑边 / 去色带 / 反交错 / 裁切填充 |
| `CTRL+←→` / `CTRL+±` / `ALT+±` / `ALT+方向` | 旋转 / 窗口缩放 / 画面缩放 / 画面平移 |
| `1`–`8` / `-` `=` / `CTRL+BS` | 对比度/明度/伽马/饱和度 / 色相 / 重置调色 |
| `s` `S` `CTRL+s` `CTRL+S` | 截图（同源尺寸/带字幕/窗口/逐帧） |
| `c` / `a` / `CTRL+C` | 片段起止标记 / 切片音频开关 / 清除标记 |
| `w` / `CTRL+w` / `CTRL+W` | 动图标记（可多段）/ 导出动图 / 导出带字幕动图 |
| `z` `x` / `r` `t` / `ALT+j` `ALT+k` | 字幕延迟 / 字幕位置 / 字幕字号 |
| `CTRL+f` / `CTRL+ALT+m` / `ALT+m` / `ALT+f` | 在线字幕下载 / 时间轴同步 / 导出内封字幕 / AI 字幕 |
| `ALT+c` `ALT+e` `ALT+r` / `ALT+w` `ALT+g` | 章节：标记/改名/删除 / 导出 chp、ogm |
| `F3` / `CTRL+z` `CTRL+x` / `i` `I` | 跳到下一个静音 / 撤销、重做跳转 / 统计信息 |
| `F2` / `ALT+y` / `CTRL+y` / `m` | 响度标准化 / 声道循环 / 音频独占 / 静音 |

## 配置怎么改

```
~/.config/mpv/
├── mpv.conf                  入口：按顺序 include mpv.d/ 各模块（顺序即优先级）
├── mpv.d/                    分组配置（后值覆盖前值）
│   ├── general.conf base.conf video.conf audio.conf subtitles.conf osd.conf ...
│   ├── profiles.conf         常规 profile
│   ├── auto-profiles.conf    条件 profile（按分辨率/帧率/HDR 等自动套用）
│   └── platform/             linux.conf / windows.conf / current.conf
├── input.conf                快捷键 + 右键菜单（uosc 不支持 include，保持单文件）
├── script-opts/*.conf        各脚本的参数
├── scripts/ script-modules/  Lua 脚本与公共模块
├── state/                    状态、历史、日志（运行后生成）
├── files/                    截图、动图、章节、片段输出目录
└── cache/                    可重建缓存
```

几条约定（踩过坑才写下来）：

- **平台差异别写进 Lua**：配置放 `mpv.d/platform/*.conf`，代码用 `script-modules/uperfic-platform.lua`（`which/find/tmpdir/mkdir_p/caps/python_runtime`）。
- **播放进度只有一个写入方**：`history.lua` → `state/recent.jsonl`；`save-position-on-quit` 与 `resume-playback` 保持 `no`。
- **状态只存 `state/state.json`**，通过 `script-modules/uperfic-state.lua` 读写，不新建状态文件。
- **不要往 `fonts/osd/` 放 CJK 全字库**：libass 会给每个 `osd-overlay` 建独立渲染器并整份读入字体。
- **改完 `mpv.conf`/`input.conf`/`scripts/` 必须重启 mpv**；uosc 只在启动时读 `script-opts`。

### 仓库里不会有的东西

`.gitignore` 已挡掉下面这些，克隆下来是干净的配置，个人数据不会跟着走：

| 路径 | 为什么 |
| --- | --- |
| `state/` | 播放记录、书签、置顶/弹幕/网盘设置、日志——纯个人数据 |
| `online-media/*-cookies.txt` | 各平台账号 Cookie |
| `tools/mpv-web/mpv-web.env` | 浏览器联动 token（复制 `mpv-web.env.example` 自己生成） |
| `fonts/osd/`、`fonts/sub/` | 第三方字体（多为版权字体，不再分发）；前者用 `tools/fonts/fetch-osd-fonts.sh` 下载，后者你自己放 |
| `script-assets/startup-format-logos/runtime/` | 启动页格式图标缓存，运行时自动重建 |
| `cache/`、`files/`、`dist/`、`.venv/`、`__pycache__/`、`*.log` | 可重建 |

发布自己的版本前建议跑一遍：`git ls-files | grep -Ei 'cookie|state|token|\.env$'`，确认没有漏网之鱼。

## 自带工具

| 路径 | 作用 |
| --- | --- |
| `tools/platform/doctor.py` | 体检：include 目标、`current.conf` 与真实平台是否一致、选项名、路径分隔符、依赖缺失；`--simulate windows\|linux` 用临时目录冒烟目标平台配置 |
| `tools/platform/switch.py` | 切换/校验平台（`--platform windows --write` / `--check` / `--dry-run`） |
| `tools/platform/smoke.ps1` | Windows 端冒烟：mpv 定位、d3d11 解析、命名管道 IPC、Lua 错误扫描 |
| `tools/package/build-windows-package.py` | 打 Windows 便携包（自动改 `current.conf`、排除 Cookie/日志/状态，产出 zip） |
| `tools/icons/render-icons.sh` | 从三档 SVG 渲染全部 hicolor 尺寸 + 启动页图（`--install` 才写入系统） |
| `tools/desktop/install-desktop-entry.sh` | 生成并安装 `mpv.desktop`（自动找 mpv 二进制） |
| `tools/config-tool/` | PySide6 图形化配置工具（备份、账号 Cookie、常用开关） |
| `tools/mpv-web/` | 浏览器联动：B 站/YouTube/抖音页面上的「用 mpv 播放」按钮 |

## 常见问题

<details>
<summary><b>启动页 / 桌面图标边缘有锯齿？</b></summary>

图标不是用 `magick foo.svg bar.png` 生成的（那会退回内置 MSVG 渲染器，不支持 mask/渐变/filter，出来全是脏边）。用 `tools/icons/render-icons.sh`：librsvg 按 `目标×4` 栅格化后用 Lanczos 降采样。启动页另有一层坑：`overlay-add` 的位图缩放只有 2×2 双线性、没有 mipmap，所以按 8px 步进预渲染了 `tiers/icon-<56..256>.bgra` 做 1:1 绘制，**不要**改回「512px 直接缩放」。
</details>

<details>
<summary><b>置顶（always on top）在 Wayland 下无效？</b></summary>

KDE Wayland 没有跨应用置顶接口，脚本走 KWin 的 D-Bus `Scripting` 注入一段 JS（每实例一份、用完即卸）。非 KDE 环境自动退回 mpv 原生 `ontop`，可能不生效。
</details>

<details>
<summary><b>打开视频只有声音、没有画面？</b></summary>

历史版本用 mpv 原生断点续播，`watch_later` 会把 `vid=no` 一起存下来。本配置改由 `history.lua` 独占续播，并强制 `save-position-on-quit=no`、`resume-playback=no`。若仍有问题，删掉 `~/.config/mpv/watch_later/` 下残留文件。
</details>

<details>
<summary><b>弹幕卡顿 / 掉帧？</b></summary>

弹幕量大时先关覆盖层或降 `overlay_fps`；脚本在弹幕可见时会把 `video-sync` 切到 `display-resample` 并关闭还原，窗口不可见（最小化/切走）时会挂起定时器。高刷新屏（240Hz+）默认整数分频，可在弹幕菜单里改。
</details>

<details>
<summary><b>抖音链接解析失败？</b></summary>

yt-dlp 的 `DouyinIE` 现在要新鲜 cookie（报 `Fresh cookies … are needed`），把页面地址直接交给 mpv 基本必失败。浏览器联动脚本因此优先发 `<video src>` 直链或嗅探到的 `douyinvod.com` 直链（带 `--referrer` 与 UA）；直链有时效，挂太久的页面需要刷新。
</details>

<details>
<summary><b>Windows 版能直接用吗？</b></summary>

能装、能打包，但**没有实机测试过**——所有 Windows 分支（d3d11/WASAPI/命名管道/`title-bar`/路径分隔符）只做过静态校验。先跑 `tools\platform\doctor.py` 与 `tools\platform\smoke.ps1` 看看报告，再按需调 `mpv.d/platform/windows.conf`；发现问题欢迎提 issue（附 mpv 版本与 `--msg-level=all=info` 的输出）。
</details>

<details>
<summary><b>Windows 上字幕字体不对 / 缺字？</b></summary>

Windows 侧用 `sub-font-provider=auto`（DirectWrite）+ `sub-font="Microsoft YaHei UI"`，依赖系统字体。字幕里指定了系统没有的字体时会回退到默认字体；要固定字体就把 `.ttf` 放进 `portable_config\fonts\sub\`，并在对应 profile 里设 `sub-fonts-dir=~~/fonts/sub`。
</details>

<details>
<summary><b>改了配置没生效？</b></summary>

`mpv.conf`/`input.conf`/`scripts/`/`script-opts/` 都需要重启 mpv（uosc 只在启动时读配置）。另外 `mpv.d/` 是「后值覆盖前值」，`include` 顺序就是优先级，`[profile]` 段会延续到文件末尾，别在 profiles 之后再写全局选项。
</details>

## 致谢

这套配置不是从零写的：界面骨架、菜单体系与大量脚本都站在这些项目之上，**特别感谢**：

- **[mpv-Yaozhi](https://github.com/Yaozhil/mpv-Yaozhi)**（YaoPlayer，作者 Yaozhil）— 本配置的分叉起点。原始的中文化 mpv 整合包思路、uosc 中文化与右键菜单骨架、弹幕/网盘/章节/截图的脚本组织方式都来自它；`LICENSE.md` 保留了它的 MIT 版权声明。
- **[uosc](https://github.com/tomasklaen/uosc)**（作者 tomasklaen）— 底栏、菜单、搜索面板、缩略图时间轴的框架。本仓库在 `scripts/uosc/` 上做了大量二次开发（历史菜单、网盘子菜单、语言切换、配色、模糊、光标定位修复等），但仍然完全依赖它的渲染与交互模型。
- [mpv](https://mpv.io) — 播放器本体（含 `libplacebo`、`libass`、`libbluray` 等组件）
- [uosc_danmaku](https://github.com/Tony15246/uosc_danmaku) — 弹幕引擎（`scripts/uosc_danmaku/` 的底子）
- [thumbfast](https://github.com/po5/thumbfast) — 缩略图预览
- [Anime4K](https://github.com/bloc97/Anime4K)、[Ani4K](https://github.com/hooke007/mpv_PlayKit)、[RAVU](https://github.com/bjin/mpv-prescalers) — 着色器
- [yt-dlp](https://github.com/yt-dlp/yt-dlp)、[alass](https://github.com/kaegi/alass)、[ffmpeg](https://ffmpeg.org) — 解析、同步、导出
- 图标字体 Material Icons / uosc 自带图标集

各脚本头部的注释里保留了原作者信息；第三方着色器、字体、图标遵循其自身许可。

## 许可

[MIT](LICENSE.md)。仅用于个人媒体播放，不含任何破解或版权规避手段；在线媒体功能只是调用公开接口与用户自己的账号 Cookie。
