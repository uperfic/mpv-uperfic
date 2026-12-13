# mpv 图形化配置工具

用桌面窗口编辑 `~/.config/mpv` 下的配置，覆盖 mpv 参数、脚本参数、路径和 Cookie。

## 启动

```bash
~/.config/mpv/tools/config-tool/run.sh
```

首次需要已安装依赖（mpv 配置根目录下的 `.venv`）：

```bash
cd ~/.config/mpv
python3 -m venv --without-pip --system-site-packages .venv
.venv/bin/python -m pip install PySide6-Essentials
```

> Debian 默认未安装 `python3-venv`（缺 `ensurepip`），因此虚拟环境使用
> `--without-pip --system-site-packages` 创建，复用系统 pip 安装依赖。
> 如果以后安装了 `python3.13-venv`，也可以改用普通 `python3 -m venv .venv`。

## 功能

- **常用设置**：按「窗口与尺寸、播放与解码、画面、声音、字幕、截图/片段/动图、
  在线媒体、界面与日志」分组，只列出高频参数；只需保持默认值的条目默认隐藏。
  窗口组包含 `geometry`（初始位置/大小）、`autofit` / `autofit-larger` /
  `autofit-smaller`（打开文件时的窗口尺寸）、`window-scale`、`window-maximized` 等。
- **mpv 参数**：按 `mpv.d/` 模块分组（基础、视频、音频、字幕、截图、脚本、配置组…）。
- **脚本配置**：`script-opts/*.conf`，每个脚本一组；含在线媒体、uosc、弹幕、日志轮转等。
- **截图 / 片段 / 动图**：对应 uosc「视频」菜单，只列核心配置——截屏目录
  （`screenshot-directory`）、格式/模板、片段剪切目录（`target_dir`）、动图输出目录
  （`dir`）以及 GIF/WebP 格式、尺寸、帧率、目标大小（`target_size_kb`）、质量、循环；
  `ffmpeg_path`、压缩等级、压缩重试等细节在「显示全部条目」后到对应文件页调整。
- **路径**：所有文件/目录类选项集中管理（含片段/动图/章节/书签/历史等输出路径），
  带浏览与「打开」按钮。日志路径（`log_rotate.conf` 的 `log_file`）也在常用设置中，
  默认指向 `state/logs/mpv.log`。
- **目录职责**：配置在 `mpv.d/` 与 `script-opts/`；运行状态统一在 `state/`
  （小型状态集中在 `state.json`，另有 `recent.jsonl`（播放历史/断点）、`bookmarks.jsonl`、`logs/`、`locks/`、
  弹幕历史在 `state.json` 的 `danmaku` 键）；用户产物在 `files/`
  （`screenshots/`、`animated/`、`chapters/`、`cutfragments/`）；
  `cache/` 只存可重建缓存。本工具只编辑配置，不改写 `state/`。
- **账号与 Cookie**：查看 B 站 / 斗鱼 / 抖音 / YouTube 的 Netscape `cookies.txt`，
  显示域名与名称（不显示值），支持导入、备份、清空、用系统编辑器打开。
- **B 站扫码登录**：在「账号与 Cookie」页点击「扫码登录」，工具调用播放器自带
  `online-media/bilibili_qr_login.py` 获取 B站官方二维码，扫码并在手机确认后
  自动写入 `bilibili-cookies.txt`；对话框会显示二维码剩余有效期（进度条 + 秒数，
  默认 180 秒），过期后提示点击「刷新二维码」；「检查登录状态」可校验 SESSDATA 是否有效。
- **抖音登录**：抖音没有可用的服务端二维码接口（`get_qrcode` 回「路由已封禁」/4031），
  所以「账号与 Cookie」页的「浏览器扫码登录」调用 `online-media/douyin_login.py`：
  先检查本机 Firefox 里已有的抖音登录，没有就打开 `https://www.douyin.com/` 让你用
  手机扫码，检测到登录后自动写入 `douyin-cookies.txt`；对话框显示剩余等待秒数，
  可取消。「检查登录状态」只读本地文件，不联网。只支持 Firefox 系列的 Cookie 库
  （Chrome/Edge 在 Linux 上加密，暂不解）。
- **搜索**：过滤当前页；「搜索全部」跨文件查找，双击跳转。
- **显示全部条目**：默认各文件页只显示常用项，左侧「脚本配置」也只列出包含
  常用项的脚本；勾选后显示 `mpv.d/` 与 `script-opts/` 的完整参数与全部脚本。
- **显示未启用项**：配置中写成 `#key=value` 的注释参数可重新启用并编辑。
- **显示高级项**：解码器、渲染器、demuxer 等底层参数默认折叠，勾选后可见；
  日常使用无需打开。

## 保存与安全

- 保存前把改动文件复制到 `.config-tool/backup/<时间戳>/`，最多保留最近 10 次。
- 写回采用临时文件 + 原子替换，保留原文件权限。
- 只修改目标行，注释、空行、区块标题与行顺序保持不变。
- 数值/枚举控件之外仍可直接输入任意值，不会限制 mpv 支持的新参数。
- 修改后需要重启 mpv 生效；若配置的 `input-ipc-server` socket 存在会提醒。

## Cookie 说明

配置里的路径：

| 平台 | 文件 |
| --- | --- |
| Bilibili | `online-media/bilibili-cookies.txt` |
| 斗鱼 | `online-media/douyu-cookies.txt` |
| 抖音 | `online-media/douyin-cookies.txt` |
| YouTube | `online-media/youtube-cookies.txt` |

也可以在播放器内「账号相关」菜单登录，登录后这里会显示状态与条目。
导入格式为 Netscape cookies.txt（每行 7 个 TAB 字段，yt-dlp / 浏览器扩展导出）。

## 文件结构

```
tools/config-tool/
├── app.py             PySide6 界面
├── bilibili_login.py  B 站扫码登录对话框
├── douyin_login.py    抖音浏览器扫码登录对话框
├── conf_model.py      配置解析 / 安全写回（无 Qt 依赖，可单测）
├── run.sh             启动脚本
├── requirements.txt   依赖版本
└── README.md
```
