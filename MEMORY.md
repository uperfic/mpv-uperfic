# mpv-Uperfic 维护记忆（MEMORY）

> 操作规则与当前实现见 `AGENTS.md`；本文只记**已定型的决策、根因与教训**，避免重复踩坑。
> 环境：Debian 13 / KDE Plasma / Wayland，自编译核心 `~/mpv` → `~/App/mpv`。原配置来自 Windows 便携版（D3D11/WASAPI/命名管道/`yt-dlp.exe`），迁移目标是在 Linux 下等价可用。

## 1. 平台迁移

| 问题 | 结论 |
| --- | --- |
| Windows → Debian | `gpu-api=opengl`、`ao=pipewire,pulse,alsa`、IPC `/tmp/mpvsocket`、路径分隔符 `;` → `:`；依赖改 `online-media/runtime/{python3,deno,yt-dlp}`、`wl-copy`/`wl-paste`、`xdg-open`、`gio trash`、`kdialog`/`zenity`。 |
| POSIX 持久化 | `uperfic-persistence.lua`：`flock` + `fsync` + 原子 rename；曾缺 `O_CREAT`、漏 `mp.utils`。 |
| OSD 纹理 OOM / 换文件紫屏 | `gpu-api=opengl` + `hwdec=auto-copy-safe` + 弹幕 `overlay_park=no`；Vulkan 在 NVIDIA+Wayland 换文件报 `VK_ERROR_SURFACE_LOST_KHR`，**不要改回 vulkan**。 |
| 自编译缺 OpenGL/DRM | `-Dx11=disabled -Degl-x11=disabled -Degl-wayland=enabled -Ddrm=enabled -Degl-drm=enabled`；`--gpu-api=help` 应含 `opengl`。 |
| 字体别名 | `fonts.conf` 只给未安装变体做别名；已装 楷体/仿宋/黑体/宋体/微软雅黑/Consolas 的 alias 全删（`prefer` 会盖住真字体）。 |
| 字幕字体预读 / 静默回退 | `sub-fonts-dir` 留空 + 显式 `sub-font-provider=fontconfig`，否则 libass 预读目录内全部字体。 |
| 着色器失效 / 窗口尺寸 | 着色器路径分隔符随平台（`path_list_sep`：POSIX `:`、Windows `;`）；`geometry=1920x1080+50%+50%`（现位于 `mpv.d/platform/linux.conf`），带尺寸会令 `window-scale`/`autofit` 失效。 |

## 2. uosc 与交互

| 问题 | 结论 |
| --- | --- |
| uosc 底栏/右键菜单 | `input-cursor=yes` + `cursor-autohide=1000`；`MBTN_Right` → `uosc/menu-blurred-at-cursor`；`toggle_menu_with_items()` 加 0.2s 去抖；`Menu:update_coordinates()` 与渲染用同一 cascade clamp，修左键无法关闭。 |
| 历史菜单交互 | 删除后 `update-menu` 原地刷新（`open-menu` 会 `reset_navigation()`）；快照 `value[4]` 作稳定键（搜索后 `event.index` 是过滤后下标）；`submenu_on_hover_only=true` 防键盘误展开；`keybind_to_human` 输出大写修饰键。 |
| 状态/历史碎片化 | 统一 `state.json` + `uperfic-state.lua`；播放记录/书签并入 uosc 菜单（删 `recentmenu.lua` 与旧 OSD 列表约 1400 行）；`epoch` 优先、旧记录从 `date` 解析且不重写。 |
| 断点/历史/目录三套存储 | 曾 `watch_later`、`recent.jsonl`、`historybookmarks/*.mpv.history` 互相覆盖。现由 `history.lua` 独占 `recent.jsonl`，目录位置写 `bookmarks.jsonl` 的 `kind="dir"`；旧数据按 md5 迁移，无法匹配移入 `state/legacy/`。 |
| 打开视频只有声音 | `watch_later` 断点存了 `vid=no`，mpv 应用断点全部选项（`watch-later-options` 只限写入）。改 history 独占续播，彻底不写原生断点。 |
| uosc 配色来源 | 取自启动页图标 `script-assets/idle-branding/default-icon.bgra`（512×512 BGRA，stride 2048；桌面图标为同一张 `~/.local/share/icons/hicolor/*/apps/uperfic-mpv.png`）：底 `#160A13`（图标 `#120E18`→`#2A0514` 渐变）、主色红 `#F4515C`（`match`/进度条）、选中 `#CE3A48`、激活洋红 `#E0236B`（图标第三条横杠 `#BD1E62`）、琥珀 `#E5BC25`（图标第二条横杠）只给 `heatmap`；`menu_title` 淡粉 `#F7DAE4` + 深色字 `#2A0714`；`idle_brand_*` 同步成红/深紫。`menu_active` **不要用琥珀**：它同时是「正在播放」整行底色的来源，琥珀底 + 白字对比不足（实测发土黄）。uosc 只在启动时读 `script-opts`，改完必须重启 mpv 才能看到效果。 |
| 图标/启动页图锯齿 | 桌面图标与 `idle-branding/default-icon.bgra` 原来自同一张 512 PNG，而本机没有 librsvg，`magick *.svg` 会退回内置 MSVG 渲染器（不支持 mask/渐变/filter），再把大图硬缩到小尺寸，边缘就是脏边+台阶。现改为 `tools/icons/render-icons.sh`：优先 librsvg（`librsvg2-common` 的 gdk-pixbuf SVG loader + `python3-gi`，与无头 Chrome 渲染 RMSE 0.6% 一致，不再需要 chromium）逐尺寸 `目标×4` 栅格化 → `magick -filter Lanczos` 降采样；并按尺寸换光学版（≤24 实色描边 56、32–96 描边 34、≥128 保留霓虹虚影），16–512 全档 + `@2` 齐备。 |
| 启动页 logo 圆角锯齿（第二轮） | 桌面图标修好后启动页仍锯齿：资产本身（512px、Lanczos 降采样）没问题，是 mpv 绘制时又缩了一次 —— `overlay-add` 的位图缩放只有 2×2 双线性采样、不生成 mipmap，512→~168px 时把圆角 1px 的抗锯齿和 6px 霓虹描边的 RGB 虚影采成台阶（用 2×2 双线性模型复现，与 sw 截图的平滑结果对比确认）。现按 8px 步进生成 `script-assets/idle-branding/tiers/icon-<56..256>.bgra`，`idle-branding-image.lua` 把目标尺寸 `round(target/8)*8` 后取最近档、`dw=dh=边长` 1:1 绘制（不缩放）；目标 >256 或分级缺失才回退 512px。 |

## 3. 窗口、最小化与置顶

| 问题 | 结论 |
| --- | --- |
| KDE Wayland 置顶 | 原生 `ontop` 无效；`ontop_mode.lua` 用 KWin D-Bus scripting 设 `keepAbove`，每实例一份脚本，用完卸载（KWin 有加载上限）。 |
| 最小化后弹幕仍在渲染 | overlay 由 Lua 定时器自走、与视频帧无关；最小化后 `vo-passes` 冻结但定时器仍重建 ASS（CPU 27%→15%）。`presentation-watch.lua` 1Hz 采样 `vo-passes`，连续 2 次不变即挂起（降至 0.2%）。 |
| 最小化功能从未触发 | `window-minimized` 在 Wayland 只在激活时写 `false`（单向）；改由 presentation-watch 触发、`focused` + 帧恢复作还原信号。 |
| 点暂停后只剩音频 | `vo-passes` 冻结被误判成“窗口隐藏”，而暂停本就不出帧。修：`frames_expected()` 在 `pause`/`paused-for-cache`/`core-idle`/`idle-active`/`vid=no` 返回 unknown；摘轨前要求 `not pause`；`end-file` 先恢复；加“未隐藏却仅音频”保险丝。 |
| 视频误进音乐模式 | 原按 `vid`+`current-tracks` 判定，临时 `vid=no` 即误判（`loop-playlist=inf`）；改只看 `track-list` 是否有非 `albumart`/`image` 视频轨道。 |
| `vid` 恢复冲突 | `chapterskip` 与最小化都改 `vid`；用 `user-data/uperfic/vid-owner` 仲裁，只有当前 owner 能恢复（读键用 `get_property_native`）。 |

## 4. 缩略图与网络

| 问题 | 结论 |
| --- | --- |
| 竖屏缩略图花屏 | `thumbfast.lua` 宽高强制取偶，避免非整数 HiDPI 的 BGRA stride 错误。 |
| 网络视频无缩略图 | ①接收器 `PATH` 缺 `~/App/mpv/bin`，子进程找不到 `mpv`（`Subprocess failed: init`）；②2.5s 首帧熔断误用于 B 站/YouTube（首帧常需数秒），已限定 AList/WebDAV。 |
| 缩略图按片源分档 | 各处散落 `is_adaptive_remote()` 且 `alist=yes` 仍预热（白占远程会话）。改单一 `source_profile()`：`local` 预热+4s watchdog+不重试+hwdec；`alist` 不预热/不重试+2.5s 熔断+8s 连接；`network` 独立连接+5s watchdog+2 次重试+6s+不硬解。实测本地 0.15s、HTTP 0.75s、AList 1.2s 熔断。 |
| 缩略图“有时能出有时不能” | 子进程 mpv 用相同签名 CDN URL 拉帧，B 站节点偶发 `HTTP error 503` 或 TCP 连上不响应（日志停在 `tcp: Successfully connected`）。原只在退出回调报一次错，`status` 永久停在 `available`。修：`retry_spawn()` 统一重试（2 次/0.4s），退出回调与 5s watchdog 都走它；`--network-timeout=6`；`stop_worker`/`spawn` 必须前置声明（否则 nil 全局，`attempt to call global 'stop_worker'`）。 |
| B 站雪碧图预览 | B 站不解码：`x/player/videoshot` 返回 10x10、480x270/瓦雪碧图，网页只改背景偏移。改为 `storyboard` 源：view API → videoshot → sprite JPEG 永久缓存 → raw BGRA → `overlay-add` 带 offset/stride，实测 **+0~4ms**、无子进程。`times[i]=index[i+1]`（首个时间戳是重复填充项，否则错一格，已用 yt-dlp 参考帧 MAE 3-5 验证）；只允许 hdslb/bilibili/bilivideo 域名，JSON ≤1MB、sprite ≤16MB。 |
| 时间轴预览卡片边框 | 原留白 4px + 1px 描边像黑边相框；改留白 `ceil(max(1, radius/3.5)*scale)`≈2px、描边 `max(0.5, scale*0.5)`、不透明度 0.16。libass `\bord0.5` 渲为单像素半强度线。 |

## 5. 弹幕

| 问题 | 结论 |
| --- | --- |
| 刷新率与节奏 | `AUTO_FPS_CEILING=165.5` 按面板整数分频，60/75Hz 2× 过采样。`WAYLAND_DEBUG=1` 统计 `wl_surface.commit`：`video-sync=audio` 下 overlay 更新被合并成 24 次/s，切 `display-resample` 后 53–60 次/s。分频/降档/过采样/video-sync 统一进 `compute_cadence()`，删 `danmaku-display-sync.lua` 与 `overlay_sync_*` 死代码。 |
| 本地弹幕读取 nil | `parse.lua`/`sites/bahamut.lua` 依赖全局 `read_file`，在 `modules/utils.lua` 补齐并对 `bahamut.lua` 加空内容防御。 |
| 内存增长 | 主因 mpv 核心/软件 GL 分配器保留；Lua 侧补齐 6 处上限（标题表、uosc 历史/洗牌历史/宽度缓存、弹幕系列缓存、`bangumi.labels`、fastwhisper 区间）。 |

## 6. 蓝光、网盘与浏览器联动

| 问题 | 结论 |
| --- | --- |
| 蓝光 BD-J | `bluray-runtime.lua` 按覆盖/环境变量/系统路径查同版本 JVM + JAR；`bd_get_version` 是 `(int*, int*, int*)`，不能按字符串调（段错误）。Java 21 + libbluray 1.3.4 的 `BDFileSystem: NoSuchFieldException: fs` 非致命。 |
| 文件浏览/网盘 | 删 mpv-file-browser，保留 `o`（`open-file`）与 `CTRL+o`（`open_dialog`）；`ALT+a` 网盘用 `webdav_shortcut.lua` 生成 uosc 菜单，排序/收藏存 `network_media`，搜索 `resume` 续扫，`on_close` 清状态防迟到响应。 |
| 全配置审查（2026-12） | 修 `history.lua` 坏行过滤、`percent-pos=0` 误判完播、`same_entry_limit` 换算、seek 后 2s 防抖、`--start=` 优先续播；`00-state-bootstrap.lua` 只对最新记录应用并修误移 legacy；`webdav_shortcut`/`bookmark-store`/`ontop_mode`/`online-media-subtitles` 的 callback、id、临时目录、D-Bus 校验补齐。 |
| 油猴脚本与本地接收器 | 接收器只放行 bilibili/youtube/抖音域、16KB body、默认强制 token、`Popen` 列表参数。修：无 token 时任意网页可调（改强制 `MPV_WEB_TOKEN`，`compare_digest`）、`start=inf` 原样传 mpv（`isfinite`+clamp）、`/health` 泄露 `MPV_BIN`、403 toast 误导、按钮被后注入元素遮挡（Popover API 进 top layer）、右侧推荐/搜索页卡片不识别（补选择器 + 通用兜底）、直播页误发 `--start`。 |
| 抖音支持没生效（2026-12-13） | 两个根因：① 夹具是自造的 `#sliderVideo`/xgplayer 结构，线上真实结构是 `div.douyin-player` + mask 覆盖层，`PLAYER_SELECTOR` 不认 → 悬停 mask 无按钮（用 MCP 在复刻真实结构的夹具上复现）；② 接收器服务先于 `mpv_web.py` 改动启动，域名白名单没加载。修：`PLAYER_SELECTOR` 加 `[class*="douyin-player"]`/`[class*="xgplayer"]`，抖音优先发直链（`<video src>` → `douyinvod.com` 嗅探，带 referrer/UA），重启 `mpv-web.service`；测试必须用复刻真实类名的夹具。 |
| 抖音按钮位置（2026-12-13） | B 站/YouTube 不动（仍走 `PLAYER_UI_SELECTOR` 候选位 + `cardInnerPos()` 右下角）；抖音单独用 `IS_DOUYIN` → `placeDouyinButton()`：目标矩形左上角内侧 `BUTTON_INSET=8px`，只做「卡片装不下先收进矩形 → 再夹进视口」。原因：原来那套外置候选位 + 内部四角兜底在竖版抖音卡片上会让按钮掉到卡片底部居中（截图实证）。实测抖音详情/推荐流 offset 均为 `[8,8]`，B 站播放器仍 (696,366)、B 站卡片仍贴右下角内侧、YouTube 整格仍右下角 8px。 |
| 抖音按钮出界（2026-12-13） | 用户截图（`2026-12-13_16-07.png`）里按钮在屏幕左边缘被裁：x 从 0 起、比视频卡片左缘还左 ~23 CSS px，y 正常。两个根因都防：① `douyinBox()` —— 锚点常是比视频宽、横向滚出屏幕的 mask/轮播容器，只有它跑出视口时才退回里面的 `<video>` 矩形；② `fixedBlockShifted()` —— `html`/`body` 带 `transform`/`filter`/`perspective`/`contain` 时 `position:fixed` 的包含块变了，写完 `left/top` 量一次 `getBoundingClientRect()` 补差值，最后按实测矩形把整个按钮拉回视口（两侧 `BUTTON_INSET` 余量）。矩形离四边都有余量且无祖先变换时跳过测量，不额外触发布局。坑：`showFor()` 对同一锚点提前返回，测位移后必须 `window.dispatchEvent(new Event('resize'))` 才会重新摆位。 |
| 抖音按钮飞出卡片（2026-12-13 第二次） | 只把按钮夹进视口不够：锚点（mask/轮播容器）本身就比卡片大得多，`rect.left+8` 落在视频外面。改成「锚点只当定位范围，落点取其中面积最小的可见媒体盒」：`douyinBox()` 依次试 video/audio → 播放器宿主 → 锚点，候选要求可见且不比锚点大；锚点自身不含 video 时退到全页可见 video 里与锚点相交≥25% 的那个，并用 `lastPointer`（window capture mousemove）优先挑鼠标所在卡片。框比按钮小 → 不画。固定定位坐标被祖先 `transform`/`filter`/`contain`/`zoom` 改变时（实际 ≈ origin + 写入值×s），按实测尺寸/`offsetWidth` 求 s 迭代补正，再按实测矩形夹回视口。实测：跨列容器内两张卡片各自 `[8,8]`、锚点无 video 时靠指针选中正确卡片、zoom 1.25/0.8 与 body scale 下均为 `[8,8]`、90px 窄卡片不绘制、B 站 (696,366)/YouTube gap 8px 不变。 |
| 油猴脚本精简 1.4.0（2026-12-13） | 1000 → 843 行，行为不变：合并 `openTopLayer`/`closeTopLayer`→`topLayer(el,on)`、`pageZoomed`+`fixedBlockShifted`→`unstableFixedBlock()`、scroll/resize→`reposition`、`clampInsideViewport`+`clampX` 复用、`isDouyinHost()`→直接用 `IS_DOUYIN`（顶部常量一次求值）；四段 `style.cssText` 数组改字符串拼接；`mediaSrc`/`douyinBox` 内重复取值循环合并；新增 `SELF_SELECTOR`/`px()` 两个小工具。文件按「常量 → toast → 地址归一化 → 嗅探 → 目标判定 → 按钮与面板 → 发送 → 事件」分块（README 有结构图）。回归：抖音 plain/body-transform/body-scale/html-zoom 1.25·0.8 全部 insideCard、窄卡片不画、点击 toast、右键面板 2 项且 outside-click 关闭、B 站 (696,366)、YouTube gap 8/8 + 移出隐藏。 |
| certs/ 移除（2026-12-13） | `certs/uperfic-ca-bundle.pem` 只是 certifi 公共根（121 张）的子集，与 Debian `ca-certificates` 完全重复；`mpv.d/scripts.conf` 的 `tls-ca-file=` 一并删掉，改走系统 CA。删除前备份 `/tmp/mpv-certs-backup-202612131703.tgz`。验证：`--vo=null` 播 https mp4 正常、启动与播放日志无 TLS/CA 报错。生成工具 `build/maintenance/update-ca-bundle.py` 来自 YaoPlayer，本仓库没有。 |
| 按钮压住播放器控制栏 | 根因是 `backdrop-filter:blur(4px)` 在视频上逐帧重采样 backdrop + 按钮压在控制栏上。去掉模糊；B 站/YouTube 仍靠 `PLAYER_UI_SELECTOR` 避让控制栏、底部候选取控制栏上沿（`uiTop-h-m`）防跳动（抖音已改走左上角固定位置，不需要避让）。 |
| 账号 Cookie 三条路（2026-12-13） | B站：`bilibili_qr_login.py` 服务端出二维码 → `bilibili-account.lua` 自绘 OSD 弹窗。斗鱼：`douyu_login.py` 走专用 Chromium profile + CDP 读 Cookie（`youtube_cookie_import` 薄封装）。抖音：**没有可用二维码接口**——`sso.douyin.com/passport/web/get_qrcode/` 回 403「路由已封禁」，`login.douyin.com`/`www.douyin.com` 同名路由回 `error_code:4031`（补 `ttwid`/`s_v_web_id`/`msToken` 仍 4031，需要 `a_bogus` 签名），所以 `douyin_login.py` 只能读本机 Firefox `cookies.sqlite`（含 `-wal`，复制后读）并轮询等扫码。本机无 Chrome/Edge，`runtime/python3` 也没有 `websocket`，故不复用 `youtube_cookie_import`。抖音 Cookie 过期时间常以**毫秒**写进 `moz_cookies.expiry`，读出来要 `/1000` 否则算成「两万年后过期」。 |
| 配置工具并入 tools（2026-12-13） | `config-tool/` → `tools/config-tool/`（与 `tools/mpv-web/` 同级），备份目录仍留根目录 `.config-tool/`。移动后必须改两处路径推导：`run.sh` 的 `MPV_CONFIG="$(dirname "$(dirname "$HERE")")"`，`app.py` 的 `CONFIG_DIR` 改成往上找第一个带 `mpv.conf` 的目录（原为 `parent.parent`，移动后会错成 `tools/`）。抖音登录在配置工具里是 `douyin_login.py` 的 `DouyinLoginDialog`（QProcess 跑 `douyin_login.py login --open`，QProgressBar 不定时进度 + 剩余秒数，成功 `accept()`），不是二维码弹窗。 |

## 6.5 启动页与桌面入口重构（2026-12-13）

| 问题 | 结论 |
| --- | --- |
| 启动页圆角锯齿 | 根因是 `overlay-add` 位图缩放无 mipmap（2×2 双线性），512px 资产缩到 168px 把圆角抗锯齿采成台阶。改为按 8px 步进预渲染 `tiers/icon-<边长>.bgra`（56–256）并 1:1 绘制，`display_size` 只是上限、实际尺寸随窗口短边 0.18 自适应；同时补上 `geometry=…+50%+50%` 与 overlay `x/y` 的奇偶取整，避免半像素重采样。512×512 启动窗口下 target=168（8 的倍数），1:1 路径是常态。 |
| 分级档也要光学版 | 56–96 档此前用完整霓虹版渲染，细描边+外发光在小尺寸糊成灰边；改为与桌面图标同一套 `variant_svg()` 规则（≤24 tiny / ≤96 small / 其余 full），同一尺寸两边才是同一个 logo。512 基图不变（md5 `282a8c8eb0cad8e7067bd9a06450c50f`）。 |
| 配置散落三处 | 图案路径/档位/开关/排版比例原本分散在 `idle-branding-image.lua`、`uosc/lib/utils.lua::render()`、`uosc/lib/menus.lua`，改一个数要动三个文件。抽出 `script-modules/uperfic-branding.lua`（`KEYS`/`LAYOUT`/`manifest()`/`closest_tier()`/`enabled()`/`state()`），三处都改成读契约；档位清单由 `render-icons.sh` 生成 `script-assets/idle-branding/manifest.json`，Lua 不再硬编码 `TIER_MIN/MAX/STEP`。 |
| 启动窗口握手 | 原握手是「三个布尔 + 私有消息 + 加 3s 兜底」，常规启动几乎总是走兜底。改为 `user-data/startup/ready/{gpu,uosc,branding}` 三属性（生产者各自置 `yes`）+ `startup-window.lua` 观察，实测 `startup-window/state` 从 `fallback`（3.0s）变 `ready`（0.18s）；旧消息名保留兼容。 |
| **observe_property 的 'string' 陷阱** | `mp.observe_property(name,'string',…)` 对 user-data 里的原生字符串会再 JSON 编码：回调拿到的是 `"yes"`（5 字符含引号），`value=='yes'` 永远假。用 `'native'`。这曾让启动页总开关被误判为常开、`startup-window` 三 ready 全 yes 仍走 3s 兜底。仓库里其余 `'string'` 观察点（av3a/bilibili-chapters/stats/danmaku render）未逐个核查比较逻辑。 |
| 桌面入口无来源 | `~/.local/share/applications/mpv.desktop` 一直是手写、不在仓库、没有任何生成脚本。改为 `tools/desktop/mpv.desktop.in` + `install-desktop-entry.sh`（自动找 `~/App/mpv/bin/mpv`，`Exec=/usr/bin/env PATH=<mpv 目录>:… mpv %U` 保留按名字调 alass/ffmpeg 的能力，`--dry-run` 先看结果）。启动页本来与入口无关（mpv 自己画），文档里已写明两者边界。 |

## 6.6 平台分层与 Windows 回流（2026-12-13）

| 问题 | 结论 |
| --- | --- |
| 平台差异散落在 Lua 里硬编码 | 原来是 `package.config:sub(1,1)=='\\'`、`sh -c 'command -v …'`、`/tmp`、`fc-scan`、`xdg-open`、`SystemRoot..'\\System32\\curl.exe'` 各写各的。现统一到 `script-modules/uperfic-platform.lua`（`which/find/exe/tmpdir/mkdir_p/caps/python_runtime/reveal/ipc_default` + `path_list_sep`），调用点只拿结果，不再判平台字符串。 |
| `sh -c 'command -v $1'` 判存在 | 不存在的命令返回 `status=-3` 并向日志打 `[e] Subprocess failed: init`，让「缺依赖」看起来像故障。改成 ffi `access(W_OK)` / Windows 后缀枚举，纯 Lua 无 subprocess。 |
| `~~` 展开陷阱 | `mp.command_native({'expand-path','~~'})` 返回字面 `~~`（不解析），必须 `'~~/'` 再 `gsub('/+$','')`。`--config-dir` 下 `~~` 指向该目录，`include=` 支持通配符（`mpv.d/*.conf` 可用，早年以为不支持）。 |
| 配置按平台分裂 | 8 类平台相关选项（`ao`/`audio-exclusive`/`audio-file-paths`/`sub-file-paths`/`sub-font-provider`/`osd-font-provider`/`input-ipc-server`/`gpu-api`+`gpu-context`+`hwdec`/`geometry`/`force-window`/`title-bar`/字体族）搬进 `mpv.d/platform/{linux,windows}.conf`，由 `current.conf` 选一个；`mpv.conf` 里插在 `general.conf` 之后、`profiles.conf` 之前。验收方式：138 个选项快照 `diff` 必须 IDENTICAL（第一次迁移后确认过）。 |
| 选项名/语法坑 | `title-bar` 是 flag：写 `title-bar=yes`，`no-title-bar=no` 会报 “option doesn't take a parameter”。`profile-desc/profile-cond/profile-restore` 不在 `mp --list-options` 里但合法（doctor 要放行）。`gpu-api=d3d11` 在 Linux 上只是 `isn't supported` 非致命，但若 `input-ipc-server` 是管道会**在配置目录里建出 `\\.\pipe\mpvsocket` 这样的 socket 文件**，冒烟必须在临时目录做。 |
| 平台配错时的行为 | `scripts/00-platform.lua` 最早加载，比对 `current.conf` 注释里的 `# platform=` 与真实平台：不一致就 `error` + 按 `SAFE_OVERRIDES` 就地纠正 9 个可热改选项；`gpu-api`/`gpu-context` 因 VO 已建无法热改，只提示 `switch.py --write`。 |
| IPTV 原子保存方向写反 | `uperfic-iptv-store.lua` 原本「非 Windows 直接报错」，与实现（POSIX `os.rename` 原子替换）完全相反；现两条路径都走 `platform.mkdir_p` + 原子替换。 |
| 字体不入库 | 2026-12-13 决定：`fonts/osd/`（除 `README.md`）与 `fonts/sub/` 全部 gitignore，第三方字体（Material Icons Round = Apache-2.0、Material-Design-Iconic-Font = OFL-1.1、uosc 字体 = MIT）不再随仓库分发，改由 `tools/fonts/fetch-osd-fonts.sh` 从 jsDelivr 拉（失败回退 raw.githubusercontent.com）。`uosc_icons.otf` 与 `MaterialIconsRound-Regular.otf` 是同一份二进制的改名副本，`uosc/lib/ass.lua` 里写的族名 `MaterialIconsRound-Regular` 靠 uosc_icons 的名字表即可命中，所以只下 uosc 的两份也能正常显示图标。缺字体时表现为图标变方框（不影响播放）。打包脚本 `ensure_icon_fonts()` 会自动补齐。 |
| 窗口最小化权威来源 | Wayland 单向，Windows 才有 `window-minimized` 真值；`presentation-watch.lua` 加 `MINIMIZED_AUTHORITATIVE`（仅 Windows 信任，其余仍用 `vo-passes` 指纹）。 |

## 7. 已知限制

1. **弹幕**：量大时仍增加显存/CPU，可降画布分辨率、关覆盖层或降低 `overlay_fps`。
2. **BD-J**：必要时指 JRE 17 规避 `BDFileSystem` 警告。
3. **置顶**：仅 KDE 合成器实现。
4. **`state.json`**：含真实媒体路径，清理会丢失历史匹配。
5. **窗口可见性**：只在 KDE Wayland 实测；其他合成器恢复依赖 `focused`。
6. **抖音**：yt-dlp `DouyinIE` 现在要求新鲜 cookie（带浏览器 cookie 也报 `Fresh cookies (not necessarily logged in) are needed`），页面地址交 mpv 基本必失败；脚本改为优先发 `<video src>`/嗅探到的 `douyinvod.com` 直链（带 `--referrer`+UA）。直链有时效，长时间挂着的页面可能已过期。直播 yt-dlp 不支持，只走直链。
