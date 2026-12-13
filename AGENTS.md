# mpv-Uperfic 配置工作流（AGENTS.md）

> 工作区 `~/.config/mpv`（git 仓库，分支 `main`；`.gitignore` 已挡掉 `state/`、Cookie、`*.env`、`fonts/osd`、`fonts/sub` 等个人数据与第三方字体）。当前状态与操作规则以本文为准；决策历史与根因见 `MEMORY.md`。

## 0. 规范

- 改文件先给 diff 预览；大改动 计划 → 实施 → 验证，结束前同步本文与 `MEMORY.md`。
- 搜索用 `fdfind`/`rg`，不整目录全量读；不确定路径/函数先问。
- shell 改后跑 `shellcheck`，Lua 改后 `luac -p`。
- 不自行 `sudo`/`rm -rf`；改 `mpv.conf`、`input.conf`、`mpv.d/`、`scripts/` 后必须重启 mpv。

## 1. 环境

- Debian 13 / KDE Plasma 6.3.6 / **Wayland**；自编译 mpv `v0.42.0-dev` → `~/App/mpv/bin/mpv`。
- 构建 `~/mpv/build.sh`（`-c` 清理、`-n` 只编译、`-j N`、`--prefix`）；flags：`-Degl-wayland=enabled -Degl-x11=disabled -Ddrm=enabled -Degl-drm=enabled -Dx11=disabled`。
- `drm`/`egl-drm` 仅供 TTY/KMS；无 `/dev/dri` 的 sandbox 用 `--gpu-sw=yes` 或 `--vo=null`。

## 2. 配置结构

### 2.1 入口

- `mpv.conf` 只 include `mpv.d/*.conf`；`input.conf` 单文件（uosc 不支持 include）。
- `mpv.d/` 后值覆盖前值；常规组放 `profiles.conf`，条件组放 `auto-profiles.conf`。
- `[profile]` 段延续到文件后续内容；include 完 profiles 后不要再追加全局选项。

### 2.2 状态与历史

- 小型状态 = `state/state.json` 顶层键（`ontop`、`properties`、`keybindings`、`danmaku`、`network_media`…），只经 `script-modules/uperfic-state.lua` 读写，不新建状态文件；`danmaku` 只存 `show_danmaku`、用户改过的 `settings` 与历史，默认值在 `script-opts/uosc_danmaku.conf`。
- 历史/书签为 JSONL：`state/recent.jsonl`、`state/bookmarks.jsonl`（`path/length/time/date/epoch/title`，可选 `aid/sid`；书签可带 `id`；目录位置 `kind="dir"`），共用 `simple-log-format.lua`，由 `scripts/history.lua` 与 `bookmark-store.lua` 读写。
- 日志 `state/logs/`、写锁 `state/locks/`、迁移遗留 `state/legacy/`；目录与旧数据迁移归 `scripts/00-state-bootstrap.lua`。
- 持久化统一 `uperfic-persistence.lua`（`flock` + 原子 rename）。

### 2.3 字体与 OSD

- `fonts/sub/` 交 fontconfig 按需加载；`fonts/osd/` 只放 uosc/Material 图标字体（~0.9MB）。
- **字体不入库**：`fonts/osd/`（除 `README.md`）与 `fonts/sub/` 都在 `.gitignore` 里，第三方字体有 Apache-2.0 / OFL 许可，不再分发。首次部署跑 `tools/fonts/fetch-osd-fonts.sh`（默认 jsDelivr，失败回退 raw.githubusercontent.com；`--legacy` 连带 Material 图标字体，`--check` 只检查）；Windows 手动下载命令见 README「字体」一节。缺 `uosc_icons.otf` 时 uosc 图标会变成方框。
- **不要往 `fonts/osd/` 放 CJK 全字库**：每个 `osd-overlay` 的 libass renderer 会整份载入；OSD 中文走系统 Noto CJK。
- `subtitles.conf` 的 `sub-fonts-dir` 留空 + `sub-font-provider=fontconfig`，否则 libass 预读目录内全部字体。
- 视频同目录 `Fonts/` 由 `sub-fonts-dir-auto.lua` 处理：小目录直用，大目录 `fc-scan` 筛选软链到 `cache/fonts/slim-<hash>/`。
- `fonts.conf` 只给**未安装**的字体做别名（如 `標楷體`、`@仿宋`、`方正准圆*`、`Segoe UI`）；已装字体（楷体/仿宋/黑体/宋体/微软雅黑/Consolas）不做 alias，否则 `prefer` 会盖住真字体。

### 2.4 日志与置顶

- `log_rotate.lua`：mpv 输出 → `state/logs/mpv.raw.log` → 按级别过滤 → `mpv.log` → 清空 raw；默认 `info`，`script-message-to log_rotate set-level <level>` 或右键「工具 > 日志级别」；超 `max_size_mb`（8）滚动留 3 份；`filter=no` 关过滤。
- 置顶三态 `always`/`playing`/`off`，存 `state.json` 的 `ontop`；KDE Wayland 下原生 `ontop` 无效，`scripts/ontop_mode.lua` 走 KWin D-Bus：`qdbus6 org.kde.KWin /Scripting org.kde.kwin.Scripting.<method>`，流程 `unloadScript`→`loadScript`→`start`→`unloadScript`；脚本在 `cache/kwin-ontop-<pid>.js`（每实例一份），用完必须卸载（KWin 有加载上限），`shutdown` 时卸载并删文件；旧文件按 `/proc/<pid>` 存活情况回收。非 KDE 只保留原生 `ontop`。

### 2.5 uosc 与播放历史

- 底栏「播放记录」= `command:history:script-binding history/recent-menu?播放记录`，在 `playlist` 左侧；筛选（全部/播放记录/书签/按目录去重/仅文件/仅进度/有标题/网络协议/关键词/当前播放）与排序（添加时间/播放时间/文件名）。
- 「全部」= 历史 + 书签；书签行带「书签 ·」前缀；`kind="dir"` 只存 `bookmarks.jsonl` 给 `history-bookmark.lua`，不进菜单。`Ctrl+n` 存快照，`N` 开菜单，`Ctrl+h` 开关（`toggle-history-uosc`，旧 `open-history-uosc <filter>` 兼容）。
- 「历史与书签」子菜单：保存快照、清除历史、清除书签（先确认）；`search_submenus=true`。
- 删除后用 `update-menu` 原地刷新（`open-menu` 会 `reset_navigation()` 把光标拉回第 1 行）；删除只挂快照行 `item.actions`，快照 `value = {'loadfile', path, time, key}`（`event.index` 是过滤后下标）。
- 菜单类型用 `mp.get_property_native('user-data/uosc/menu/type')`；搜索栏用常驻 `palette`，`h` 可作首字符，`Esc` 关闭；`submenu_on_hover_only=true`。
- 激活前检查本地文件：不存在则删条 + OSD 后原地刷新，含 `://` 的跳过；`same_entry_limit=1`，`epoch` 优先、旧记录从 `date` 解析，不重写。
- 「语言 / Language」用内嵌 `items` 直调 `uperfic_language set zh-CN|en`；`keybind_to_human` 输出 `CTRL`/`ALT`/`SHIFT`/`META`。
- 右键绑 `uosc/menu-blurred-at-cursor`；左键关闭、级联 clamp 与命中矩形修复不要回退。
- 配色只在 `script-opts/uosc.conf` 的 `color=` 一行（含 `menu_*`/`time_*`/`idle_brand_*`），取自启动页图标 `script-assets/idle-branding/default-icon.bgra`（桌面图标同一份 `~/.local/share/icons/hicolor/*/apps/uperfic-mpv.png`）：底 `#160A13`、主色红 `#F4515C`、选中 `#CE3A48`、激活洋红 `#E0236B`、琥珀 `#E5BC25` 仅给 `heatmap`。

### 2.6 最小化、音乐模式与弹幕

- 最小化（`minimize-pause-resume.lua`）：`pause_on_minimize=yes` 暂停/恢复；`audio_only_on_minimize=yes`（右键「音频 > 最小化播放音频」/`ALT+h`）最小化 `vid=no` 只留音频、还原回原 `vid`，优先于暂停；音乐模式 `user-data/music-mode/minimize-bypass=yes` 跳过。摘轨前必须 `not pause`；`end-file` 先 `restore_audio_only_video()` 再清状态；`file-loaded` 重置 `hidden`/`audio_only_vid`；`vid` 所有权写 `user-data/uperfic/vid-owner`，只有当前 owner 能恢复（读该键用 `get_property_native`）。uosc 顶栏与 `b` 键先发 `script-message-to minimize_pause_resume ui-minimize` 再 `cycle window-minimized`；还原只靠 `focused` / `window-minimized=false`。
- 音乐模式（`music-mode.lua`）只看 `track-list` 是否存在非 `albumart`/`image` 视频轨道 + 音频扩展名/音频轨道，**不看 `vid`/`current-tracks`**。
- 窗口可见性（`presentation-watch.lua`）：Wayland 的 `window-minimized` 单向，用 `vo-passes` 指纹（1s 采样、连续 2 次不变 = 未出帧）判隐藏；`pause`/`paused-for-cache`/`core-idle`/`idle-active`/`vid=no` 时 `frames_expected()` 返回 unknown；`vid=no` 时只能靠 `focused`。
- 弹幕隐藏挂起：`render.lua` 的 `park_overlay_for_hidden()`/`unpark_overlay_from_hidden()`（`overlay_pause_when_hidden=yes`）在 VO 不出帧时挂起定时器并还原 `video-sync`。
- 弹幕刷新率：`AUTO_FPS_CEILING=165.5`，自动档按面板整数分频（240/360→120、480→160、540→135），60/75Hz 2× 过采样；节奏单一来源 `compute_cadence()`（`base/effective/divisor/native/native_rate`），定时器、`secondary-sub-ass-refresh-rate`、`overlay-cadence` 都取它，不要新增第二个分频函数。
- 弹幕提交：弹幕可见时切 `video-sync=display-resample` 并关闭还原（启动值非 `audio` 不介入，`overlay_display_sync=no` 关闭）。
- 本地弹幕：全局 `read_file(path)` 由 `modules/utils.lua` 提供（`parse.lua`、`sites/bahamut.lua` 依赖）。
- Lua 长跑缓存均有上限（标题表 2000、uosc `history`/`shuffle_history.paths` 2000、`width_cache` 8192、`cached_series_playlinks` 64、`time_ranges` 512）；增长主体在核心/GL 分配器。
- `alass` 在 `~/App/alass/alass` 并软链 `~/App/mpv/bin/alass`；`ffsubsync` 未安装。

### 2.7 蓝光 / BD-J

- `auto_iso_loader.lua` 只做 `.iso` → `bd://`，失败回退 DVD。
- `bluray-runtime.lua` 查找 JVM/JAR：`disc_menu.conf` 覆盖 > `JAVA_HOME`/`LIBBLURAY_CP` > 便携目录 > 系统路径，要求 `lib/server/libjvm.so` 与同版本 `libbluray-awt-j2se-*.jar`，不匹配不注入（POSIX 用 `ffi.C.setenv`）。
- `disc-menu.lua` 不硬编码 JRE；缺依赖提示 `sudo apt install default-jre libbluray-bdj`。
- Wayland 下 BD-J 由 mpv ARGB overlay 渲染，无需 X11/AWT。

### 2.8 网盘、缩略图与浏览器联动

- 文件浏览：`o` = uosc `open-file`，`CTRL+o` = `open_dialog`；mpv-file-browser 已删（勿重新引入）。
- `ALT+a` 进网盘（`webdav_shortcut.lua` 生成 `type=webdav_browser` 菜单）：`..`/刷新/返回根/搜索/排序/收藏，目录优先并显示大小/修改时间；目录项 `keep_open=true` + `update-menu` 原地刷新；只列常见音视频扩展名，同名字幕自动 `sub-add`。排序/收藏存 `state.json` 的 `network_media`；菜单必须带 `callback` 才能让 `item.actions` 生效；关闭时清 `state.browser_*`/`search` 防迟到响应重开菜单。
- `thumbfast.lua` 宽高强制取偶（非整数 HiDPI 防 BGRA stride 花屏）。片源差异统一走 `source_profile()` 三档，不要再散落 `is_adaptive_remote()`：
  - `local`：`spawn_first` 预热、`local_watchdog=4`、**不重试**、跟随 `hwdec`、去抖 0.16。
  - `alist`（`user-data/network-connections/playing`）：不预热、不重试、`remote_timeout=2.5` 守首帧并熔断当前文件、`remote_connect_timeout=8`。
  - `network`（B 站/YouTube/HLS-DASH）：独立连接、`network_watchdog=5` + `network_retries=2`、`network_connect_timeout=6`、默认 `network_hwdec=no`、去抖 0.35。
  - B 站雪碧图（`storyboard=yes`，`cache/storyboard/<cid>/`）：`x/player/videoshot` 10x10 瓦片 → raw BGRA → 悬停一次 `overlay-add`（`offset`/`stride`），attach 后 `stop_worker()` 且跳过预热；`times[i] = index[i+1]`；URL 只接受 `*.hdslb.com`/`*.bilibili.com`/`*.bilivideo.com`；出图后必须调 `info()` 发布 `ready=true`（`sb_mark_ready`），否则不画卡片边框。
  - `stop_worker`/`retry_spawn` 必须在 `spawn` 之前 `local` 前置声明；`user-data/thumbnail-preview/{status,source,profile,storyboard}` 可诊断。
- 浏览器联动 `tools/mpv-web/`：`mpv-web.user.js`（悬停按钮/资源面板）+ `mpv_web.py`（域名白名单、16KB body、`start` 限有限非负、默认必须 `MPV_WEB_TOKEN`；`mpv_env()` 补 `WAYLAND_DISPLAY`/`DISPLAY`/`PATH`，stderr 进 `state/logs/mpv-web-spawn.log`）。
  - 站点：B 站（含直播）、YouTube、**抖音**（含 `v.douyin.com` 短链、推荐流 `modal_id`）。
  - 抖音三条实测约束：① 线上播放器类名是 `douyin-player*`（不是 xgplayer），视频上盖 mask，`PLAYER_SELECTOR` 必须含 `[class*="douyin-player"]`/`[class*="xgplayer"]`，否则鼠标事件命中的 mask 到不了 `video`、按钮不出；② yt-dlp `DouyinIE` 现在要新鲜 cookie（带浏览器 cookie 也报 `Fresh cookies`），页面地址交 mpv 基本必失败；③ 所以优先发 `<video src>` 直链，没有就发嗅探到的 `douyinvod.com` 直链（无扩展名，按主机 + `mime_type=video_mp4` 判，`m4s` 分片排最后），带 `--referrer` + UA；都没有才退回页面地址。
  - 按钮**不要用 `backdrop-filter`**：盖在播放视频上会逐帧重采样 backdrop。**抖音**走一条专用规则 `IS_DOUYIN` → `placeDouyinButton()`：目标矩形（播放器/卡片）**左上角内侧 8px**（`BUTTON_INSET`），只做「卡片装不下先收进矩形 → 再夹进视口」，不用候选位/控制栏避让（早期那套会让竖版卡片上的按钮掉到底部居中）。三项防出界：① 落点框由 `douyinBox()` 决定 —— 锚点只是定位范围，真正落点取其中**面积最小的可见媒体盒**（video → 播放器宿主 → 锚点），都不行再退到全页可见 video 里与锚点相交的那个，并用 `lastPointer` 优先挑鼠标所在那张卡片（跨列 mask/轮播容器横跨相邻视频时靠它分清楚）；② 框比按钮还小时直接不画；③ `html`/`body` 带 `transform`/`filter`/`contain` 或 `zoom` 时固定定位坐标 ≠ 视口 px（实际 ≈ origin + 写入值×s），写完按实测尺寸比 `offsetWidth` 求出 s 迭代补正、最后按实测矩形拉回视口（`fixedBlockShifted()`/`pageZoomed()` 命中才量，常见情况不触发布局）。**B 站 / YouTube 保持原行为**：`PLAYER_UI_SELECTOR` 避控制栏 + 7 个外置候选位 + 内部四角兜底 + `elementsFromPoint` 判重，卡片走 `cardInnerPos()` 右下角内侧，YouTube 仍优先整格锚定（`ytCardFor()`）。
  - 测试见 `tools/mpv-web/test/README.md`（隔离 DNS + 桩 mpv，不碰真实 mpv 与 `mpv-web.service`）。

### 2.9 图标与启动页图

- 源文件只有三份，均在 `tools/icons/`：`uperfic-mpv.svg`（完整霓虹版，≥128px 与 `scalable/` 用）、`uperfic-mpv-small.svg`（32–96px 光学版：描边 34、去掉 <1px 的 RGB 虚影/外发光/网格扫描线）、`uperfic-mpv-tiny.svg`（≤24px：实色 `#ff3444` 描边 56）。
- 生成：`tools/icons/render-icons.sh [--install]` —— 优先 **librsvg**（`librsvg2-common` 的 gdk-pixbuf SVG loader + `python3-gi`，不需要 `rsvg-convert`），无 python3-gi 时回退无头 Chrome（`CHROME_BIN`）；每个尺寸按 `目标 × SS`（默认 4，上限 4096）栅格化后由 `magick -filter Lanczos` 降采样出 hicolor 全部尺寸（`16 22 24 32 36 48 64 72 96 128 192 256 512`，每档含 `@2`），同时生成 `script-assets/idle-branding/default-icon.bgra`（512×512，字节序 B,G,R,A，无预乘）。默认只写 `/tmp/uperfic-icon-build`，`--install` 才落到 `~/.local/share/icons/hicolor/` 并刷 `gtk-update-icon-cache`。
- **不要用 `magick foo.svg bar.png` 生成图标**：magick 走 SVG delegate，没装 `rsvg-convert` 时退回内置 MSVG（不支持 mask/渐变/filter），出来是错的，旧图标那身锯齿就是这么来的；装了 delegate 也还有 `-density` 默认 72dpi 的尺寸坑。
- 尺寸目录名必须是 `48x48/`、`48x48@2/`（漏了 `x` 会装进 `hicolor/48/`，图标主题不认）。装完图标要重启 plasmashell / 清 `~/.cache/icon-cache.kcache` 才看得到。
- **启动页图必须 1:1 绘制**：mpv 的 `overlay-add` 位图缩放只有 2×2 双线性、无 mipmap，512px 资产直接缩到 56–256px 会把圆角/描边的 1px 抗锯齿采成台阶（这是启动页 logo 锯齿的根因）。所以除 512px 的 `default-icon.bgra`（仅回退）外，`render-icons.sh` 还按 8px 步进生成 `script-assets/idle-branding/tiers/icon-<边长>.bgra`（56–256）；分级档同样按尺寸换光学版 SVG（≤`SMALL_MAX`=96 用 small、≥128 用完整霓虹版），和桌面图标同一尺寸才是同一个 logo。`idle-branding-image.lua` 取最接近的一档、`dw=dh=边长` 直接 1:1 画，只有目标超范围或分级缺失才缩放 512px。
- 档位/步进/基图路径不再硬编码在 Lua：`render-icons.sh` 同时产出 `script-assets/idle-branding/manifest.json`（`base`/`tiers{dir,step,sizes}`/`optical{max,svg}`/`renderer`/`supersample`），Lua 侧只读 `script-modules/uperfic-branding.lua` 的 `closest_tier()`/`tier_path()`/`manifest()`。改档位只改脚本里的 `BRANDING_TIERS` 并重跑 `--install`。
- 启动页渲染契约集中在 `script-modules/uperfic-branding.lua`（单例，`dofile(expand-path)` 加载）：`KEYS`（`user-data/uosc/idle-branding` 总开关 + `user-data/idle-branding-image/{mode,active,display-height,center-y}`）、`LAYOUT`（图案占短边 0.18、上移 -0.16、`mark_half_ratio=0.758`、`caption_ratio=0.440244`、圆角 `clamp(46s, 0.09*side, 74s)`）、`enabled()`/`state()`/`foreground_overlay_open()`/`target_size()`。`idle-branding-image.lua`（画 overlay）、`uosc/lib/utils.lua` 的 `render()` idle 分支（排版/字幕）、`uosc/lib/menus.lua`（菜单文案）都取这份定义，**不要再各自硬编码比例**。
- 启动就绪握手只有属性，不走私有消息：`user-data/startup/ready/{gpu,uosc,branding}` 由 `adaptive-quality.lua`、`uosc/main.lua` 的 `publish_idle_branding_state()`、`idle-branding-image.lua` 各自置 `yes`，`scripts/startup-window.lua` 观察三者后立刻 `force-window=immediate`（发布 `user-data/startup-window/state` = `waiting`/`ready`/`fallback`，3s 兜底），旧消息名 `adapter-ready`/`uosc-ready`/`image-ready` 仍兼容。
- **`mp.observe_property` 的 format 用 `'native'`，不要用 `'string'`**：`'string'` 会把 user-data 里的原生字符串再 JSON 编码一次（回调拿到 `"yes"` 五个字符），`value == 'yes'` 永远假。启动页总开关曾因此被误判成常开、`startup-window` 三个 ready 全 `yes` 仍走 3s 兜底。
- 桌面入口由 `tools/desktop/mpv.desktop.in` + `install-desktop-entry.sh [--dry-run|--mpv-bin PATH]` 生成/安装到 `~/.local/share/applications/mpv.desktop`：`Exec=/usr/bin/env PATH=<mpv 目录>:… mpv %U`（脚本按名字调 alass/ffmpeg 需要 PATH）、`TryExec` 同一路径、`Icon=uperfic-mpv`、`StartupWMClass=mpv`。桌面入口只管「哪个二进制 + 哪个图标 + 窗口归类」，启动页由 mpv 侧绘制，两者互不依赖。

### 2.10 平台分层（Linux / Windows）

- 平台差异只允许出现在两处：**配置**在 `mpv.d/platform/{linux,windows}.conf`，**代码**在 `script-modules/uperfic-platform.lua` 的 `M` 接口后。新增平台相关代码先看这个模块有没有对应能力（`which/find/exe/tmpdir/mkdir_p/caps/python_runtime/reveal/ipc_default`），不要再写 `sh -c`、`/tmp/`、`fc-scan`、`xdg-open`。
- 选择链：`mpv.conf` → `include=~~/mpv.d/platform/current.conf`（头部注释 `# platform=linux|windows`，内容只有一行 `include=~~/mpv.d/platform/<x>.conf`），插在 `general.conf` 之后、`profiles.conf` 之前（避免 `[profile]` 段延续）；`mpv.conf` 里是显式有序 include（base→osd→video→audio→subtitles→screenshots→scripts→general→platform/current→profiles→auto-profiles），切换平台只改 `current.conf` 一行，不动 `mpv.conf`。切换/校验用 `tools/platform/switch.py [--platform windows --write|--check|--dry-run]`，Windows 侧 `tools/platform/switch.ps1` 是同一逻辑的 PowerShell 版（便携版放在 `portable_config\` 下时路径不变）。
- 平台 fragment 只放「本平台才有意义」的项：`ao`/`audio-exclusive`/`audio-file-paths`/`sub-file-paths`/`sub-font-provider`/`osd-font-provider`/`input-ipc-server`/`gpu-api`/`gpu-context`/`hwdec`/`geometry`/`force-window`/`title-bar`/字体族。路径列表分隔符必须跟着平台走（`path_list_sep`：Linux `:`、Windows `;`），`input-ipc-server` Windows 用 `\\.\pipe\mpvsocket`。
- `scripts/00-platform.lua` 是最早加载的脚本（`scripts/` 前缀编号最小）：`platform.publish()` 发布 `user-data/uperfic/platform`、`.../caps/*`；若 `current.conf` 与真实平台不一致，打 `error` 并按 `SAFE_OVERRIDES` 就地纠正（ao/音频文件路径/字幕路径/字体 provider/IPC/geometry/force-window），`gpu-api`/`gpu-context` 因为 VO 已建只能提示 `switch.py --write`。
- 外部命令统一走 `platform.find(name, explicit)`：显式配置 → `~~/bin/<exe>`（Windows 依次试 `.exe/.cmd/.bat/.com`）→ PATH，**不经 shell**（`sh -c 'command -v $1'` 对不存在的命令返回 `status=-3` 并污染日志）。Python 脚本走 `platform.python_runtime(launcher)`：POSIX 用 `~~/online-media/runtime/python3` 启动器，Windows 用 `platform.python()`。
- 目录创建统一 `platform.mkdir_p(path)`（ffi `CreateDirectoryW` / POSIX `mkdir` 逐级，`os.execute` 兜底），不再 `os.execute('mkdir -p')`。
- 平台能力门控用 `caps`/`is_windows`：`fc-scan`+软链（`sub-fonts-dir-auto.lua` 的 `SLIM_SUPPORTED`）、`/proc/mounts`（`alist_speed_indicator.lua` 的 `HAS_PROC_MOUNTS`）、KWin D-Bus（`ontop_mode.lua` 的 `is_kde_wayland()`）、`window-minimized` 权威（`presentation-watch.lua` 的 `MINIMIZED_AUTHORITATIVE`，仅 Windows 信任它）。
- 体检：`python3 tools/platform/doctor.py`（静态 include/current.conf/选项名/分隔符 + 依赖解析）、`--simulate windows|linux`（临时目录里用本机 mpv 冒烟目标平台配置，只报真实语法错误）、Windows 端 `tools/platform/smoke.ps1`（mpv 定位、d3d11 解析、命名管道 IPC、Lua 错误扫描、`00-platform.lua` 探测）。**改完平台相关文件至少跑一遍 `doctor.py` + `--simulate`**。
- 发布：`python3 tools/package/build-windows-package.py [--with-fonts|--with-shaders|--with-logos|--with-tools] [--strip-fonts] [--fetch-fonts] [--verify]` 生成 `dist/uperfic-mpv-windows-<日期>-<内容哈希>/{portable_config/,README-Windows.md}` 与同名 zip。**默认不含 mpv 二进制**（README 指向 shinchiro/mpv-winbuild-cmake 与 mpv.io，用户自己下载后把 `portable_config` 放到 `mpv.exe` 同级），不加 `--mpv-bin` 就不带任何 exe/dll。**默认不带系统字体**：Windows 侧字体全部取系统自带的 `Microsoft YaHei UI`（`windows.conf` 的 `sub-font`/`osd-font`，`sub-font-provider=auto`→DirectWrite），只随包带 uosc 必需的 `fonts/osd` 图标字体（0.9MB，无法用系统字体替代；仓库不含该字体，打包前 `ensure_icon_fonts()` 会调 `tools/fonts/fetch-osd-fonts.sh --legacy` 自动补齐，`--fetch-fonts` 强制重下），`--strip-fonts` 可连它一起去掉；`fonts/sub` 只有 `--with-fonts` 才带（约 50MB）。包里 `current.conf` 强制改成 windows，`state/cache/files` 只留空目录占位，`tools/platform` 常带（README 自检命令要用）；**永不打包** `*-cookies.txt`、`state.json`、`recent.jsonl`、`bookmarks.jsonl`、`runtime/`、`vendor/`、`__pycache__`、`*.log`、`.config-tool/`、`tools/config-tool/`。默认 345 文件 / 9.7MB / zip 2.8MB。
- 实测坑：`mp.command_native({'expand-path','~~'})` 不解析（必须 `'~~/'` 再 `gsub('/+$','')`）；`--config-dir` 下 `~~` 指向该目录，且 `include=` 支持通配符（`mpv.d/*.conf` 可用）；`title-bar` 是 flag，写 `title-bar=yes` 而不是 `no-title-bar=no`；`gpu-api=d3d11` 在 Linux 上只是 `isn't supported` 非致命，但会以选项名建 socket 文件——冒烟要在临时目录里做。

## 3. 关键约束

- 产出目录固定写在 `~~/files/` 下（`screenshots`、`animated`、`chapters`、`cutfragments`）；脚本默认值与 `script-opts/*.conf` 必须一致。
- 着色器路径与各类路径列表分隔符跟着平台走（见 §2.10 的 `path_list_sep`：Linux `:`、Windows `;`）。
- GPU/音频后端在 `mpv.d/platform/*.conf`：Linux 固定 `gpu-api=opengl` + `hwdec=auto-copy-safe`（Vulkan 换文件会 `VK_ERROR_SURFACE_LOST_KHR`），Windows 走 `d3d11`。改这两项必须同步 `switch.py` 与 `00-platform.lua` 的 `SAFE_OVERRIDES`。
- 默认 1080p `geometry`（现在在 `mpv.d/platform/linux.conf`）；带尺寸的 `geometry` 会让 `window-scale`/`autofit` 失效。
- uosc 底栏 `controls` 不用 `gap:*`/`reserve:*`，间距统一 `controls_spacing`，只留两个 `space` 分组。
- `danmaku_area` 只在 `danmaku-switch-on` 时显示，`danmaku_menu` 常显。
- 开关 OSD 统一 `名称：开` / `名称：关`；改文案同步 `script-assets/i18n/en.json`。
- 播放进度只有一个写入方：`history.lua` → `recent.jsonl`；`save-position-on-quit`/`resume-playback` 保持 `no`；`playlistmanager.write_watch_later()` 只发 `script-message-to history flush`；续播用 `seek ... absolute exact`，菜单续播用 `{start=...}` 且 `history_load_entry` 设 `resume.suppress`。
- 判断“窗口最小化/可见”不要用 `window-minimized`（Wayland 单向），用 `presentation-watch.lua`。
- 账号 Cookie 存 `online-media/{bilibili,douyu,douyin,youtube}-cookies.txt`（Netscape、0600），由 `online-media.lua` 的 `account_cookie_file(kind)` 按平台分发，不跨平台串；入口在 `input.conf` 的「账号相关」（`bilibili_account`/`douyu_account`/`douyin_account`/`youtube_account`），另有 `tools/config-tool`「账号与 Cookie」页的同款按钮。抖音没有可用服务端二维码接口，`scripts/douyin-account.lua` + `online-media/douyin_login.py` 走「浏览器扫码 → 读本机 Firefox `cookies.sqlite`」，只复用已有登录或打开 `https://www.douyin.com/` 让用户扫码，不破解 Chrome 加密 Cookie。

## 4. 目录

```
~/.config/mpv/
├── mpv.conf / mpv.d/     入口 / 分组配置（mpv.d/platform/ 放 linux.conf、windows.conf、current.conf）
├── input.conf            快捷键与 uosc 菜单
├── scripts/ script-modules/ script-opts/  Lua 脚本、公共模块、配置
├── fonts.conf fonts/{sub,osd}/            字体映射、字幕/OSD 字体
├── shaders/ icc/ script-assets/
├── .config-tool/                         配置工具备份
├── online-media/ network-media/           在线媒体运行时、网盘服务
├── state/                state.json、JSONL、日志、legacy
├── files/                截图、动图、章节、片段
├── cache/                可重建缓存
├── bin/                  可随仓库分发的本地工具（优先级高于 PATH，见 §2.10）
├── README.md docs/       发布到 GitHub 的 README 与截图（改功能时同步）
└── tools/                mpv-web/（浏览器联动）、config-tool/（PySide6 图形化配置工具）、icons/（图标三档 SVG + 渲染脚本）、desktop/（mpv.desktop 模板 + 安装脚本）、platform/（switch.py / doctor.py / smoke.ps1 / switch.ps1）、package/（Windows 便携包打包）、fonts/（图标字体下载）
```

## 5. 验证

- 启动：`~/App/mpv/bin/mpv --gpu-sw=yes --ao=null --hwdec=no --idle=yes --input-ipc-server=/tmp/mpvsocket`
- 素材：`ffmpeg -f lavfi -i testsrc2=size=1280x720:rate=30 -f lavfi -i sine=440 -t 6 -c:v libx264 -pix_fmt yuv420p -c:a aac /tmp/testsrc.mkv`
- Lua 错误：`rg -n '\[e\]|\[f\]|Lua error|attempt to' state/logs/mpv.log`
- 窗口验证加 `--no-resume-playback`；菜单/弹幕/历史用 `screenshot-to-file` + `user-data/uosc/menu/type`；置顶读回 KWin `keepAbove`。
- 无 `/usr/bin/time`，计时用 `date +%s%N`；基准加 `--idle=no`；测内存用 `pgrep -x mpv` 再匹配 `/proc/<pid>/cmdline`。
