# mpv-web：浏览器一键用本地 mpv 播放

浏览器里点一个按钮，把当前 B 站 / YouTube / 抖音视频地址发给本机的小服务，由它交给
正在运行的 mpv（通过 IPC）或新起一个 mpv 播放。

```
tools/mpv-web/
├── mpv_web.py       本地接收器（Python 标准库，无依赖）
├── mpv-web.user.js  油猴脚本（Tampermonkey / Violentmonkey）
└── README.md
```

## 1. 启动接收器

```bash
python3 ~/.config/mpv/tools/mpv-web/mpv_web.py
```

默认监听 `127.0.0.1:8765`，只接受 `youtube.com / youtu.be / bilibili.com / b23.tv /
douyin.com / iesdouyin.com`（含 `v.`/`m.`/`live.` 子域）的 http(s) 地址。可用环境变量：

| 变量 | 默认 | 说明 |
| --- | --- | --- |
| `MPV_WEB_PORT` | `8765` | 监听端口 |
| `MPV_WEB_HOST` | `127.0.0.1` | 不要改成 `0.0.0.0`，否则局域网可调用 |
| `MPV_WEB_TOKEN` | 空（空则拒绝启动） | 脚本必须带同一个 `X-Mpv-Token` |
| `MPV_WEB_ALLOW_NO_TOKEN` | 未设置 | 显式设为 `1` 才允许无 token 运行（本机任意网页都能调用，仅限可信环境） |
| `MPV_BIN` | `~/App/mpv/bin/mpv` | 没有运行中的 mpv 时用它新起进程 |
| `MPV_IPC_SOCKET` | 依次试 `/tmp/mpvsocket`、`/tmp/mpv.sock`、`$XDG_RUNTIME_DIR/mpv.sock` | 复用已运行的 mpv |

**PATH**：新起 mpv 时会把 `MPV_BIN` 所在目录、`~/App/mpv/bin`、`~/.local/bin`、
`/usr/local/bin`、`/usr/bin`、`/bin` 补进 `PATH` 的最前面（去重），再拼上接收器
自身的 `PATH`，其余环境变量原样传递。这样即使由 systemd/桌面启动器拉起（`PATH` 很短），
mpv 里的 `thumbfast`（调 `ffmpeg`）、`alass`、`yt-dlp` 也能找到可执行文件；
`MPV_WEB_TOKEN` 不会传给 mpv 子进程。改完需**重启接收器**（`systemctl --user restart mpv-web`）才生效。

**显示环境**：systemd user 服务不继承 `WAYLAND_DISPLAY`/`DISPLAY`，mpv 会退回
DRM/KMS 直出并在 `Failed to acquire DRM master` 后退出，表现为“拉起了 mpv 但没有窗口”。
接收器在 `mpv_env()` 里按 socket 探测补齐 `WAYLAND_DISPLAY`（优先 `wayland-0`，排除
`wayland-proxy-*`）与 `DISPLAY`（`/tmp/.X11-unix/X0..X3`），并补 `XDG_SESSION_TYPE`；
unit 里另加 `Environment=WAYLAND_DISPLAY=wayland-0` 兜底。mpv 的 stderr 追加到
`state/logs/mpv-web-spawn.log`，启动失败不再被 `DEVNULL` 吞掉。

**必须设置 token**（否则拒绝启动，避免任意网页调用本地接口）：

```bash
export MPV_WEB_TOKEN=$(python3 -c 'import secrets; print(secrets.token_urlsafe(24))')
echo "把这个值填进油猴脚本的 TOKEN: $MPV_WEB_TOKEN"
python3 ~/.config/mpv/tools/mpv-web/mpv_web.py
```

确实只在可信环境（例如临时调试）才关闭校验：

```bash
MPV_WEB_ALLOW_NO_TOKEN=1 python3 ~/.config/mpv/tools/mpv-web/mpv_web.py
```

### 开机自启（可选）

`~/.config/systemd/user/mpv-web.service`：

```ini
[Unit]
Description=mpv-web local receiver
After=graphical-session.target

[Service]
ExecStart=/usr/bin/python3 %h/.config/mpv/tools/mpv-web/mpv_web.py
Environment=MPV_WEB_PORT=8765
# systemd user 服务拿不到桌面的显示变量，缺了它 mpv 会走 DRM 直出并失败：
Environment=WAYLAND_DISPLAY=wayland-0
# token 不要写进 unit（会被其他用户读到），用仅自己可读的环境文件：
EnvironmentFile=%h/.config/mpv/tools/mpv-web/mpv-web.env
Restart=on-failure

[Install]
WantedBy=default.target
```

`~/.config/mpv/tools/mpv-web/mpv-web.env`（`chmod 600`）：

```ini
MPV_WEB_TOKEN=换成你的token
```

```bash
systemctl --user daemon-reload
systemctl --user enable --now mpv-web.service
```

### Windows 11（原生运行，非 WSL）

接收器是纯标准库，Windows 上直接跑，但路径与自启方式和 Linux 不同。

1. **装 Python**（3.9+，从 [python.org](https://www.python.org/downloads/windows/) 或
   `winget install Python.Python.3.12`），勾选 “Add python.exe to PATH”，确认
   `python --version` 可用。
2. **放脚本**：把 `tools/mpv-web/` 整个目录拷到任意位置，例如
   `C:\Users\<你>\mpv-web\`。
3. **设环境变量并启动**（PowerShell）：

```powershell
# 生成 token，输出后填进油猴脚本的 TOKEN
$env:MPV_WEB_TOKEN = -join ((48..57) + (65..90) + (97..122) | Get-Random -Count 32 | % {[char]$_})
$env:MPV_WEB_TOKEN

# mpv.exe 路径按实际安装位置改
$env:MPV_BIN = "$env:USERPROFILE\App\mpv\mpv.exe"

python "$env:USERPROFILE\mpv-web\mpv_web.py"
```

`cmd.exe` 里对应 `set MPV_WEB_TOKEN=...`、`set MPV_BIN=...`。要用 `setx` 持久化
（只对新开的终端生效，且值会留在注册表里，token 泄露面比环境文件大）：

```bat
setx MPV_WEB_TOKEN "换成你的token"
setx MPV_BIN "%USERPROFILE%\App\mpv\mpv.exe"
```

4. **防火墙**：服务只监听 `127.0.0.1`，不需要入站规则；若 Windows 弹出
   “是否允许 Python 通信”，选**取消**即可（放行反而把端口暴露给局域网）。
   验证：`curl.exe http://127.0.0.1:8765/health` 返回 `{"ok": true, ...}`。
5. **开机自启**：新建 `%APPDATA%\Microsoft\Windows\Start Menu\Programs\Startup\mpv-web.cmd`
   （`Win+R` 输入 `shell:startup` 可直接打开该目录）：

```bat
@echo off
set "MPV_WEB_TOKEN=换成你的token"
set "MPV_BIN=%USERPROFILE%\App\mpv\mpv.exe"
start "" /min pythonw "%USERPROFILE%\mpv-web\mpv_web.py"
```

   token 明文放在 `Startup` 目录里，建议收紧权限（只留自己可读）：
   `icacls "%APPDATA%\Microsoft\Windows\Start Menu\Programs\Startup\mpv-web.cmd" /inheritance:r /grant:r "%USERNAME%:R"`。

Windows 上的行为差异：

- **IPC 复用不可用**：Windows 版 mpv 的 `--input-ipc-server` 是命名管道
  （`\\.\pipe\mpvsocket`），而接收器用 `AF_UNIX` socket，连不上会回退到
  **每次点按钮新起一个 mpv.exe**。想要单实例，请自行用 `mpv --input-ipc-server=\\.\pipe\mpvsocket`
  配合支持命名管道的客户端；`MPV_IPC_SOCKET` 在 Windows 上不生效。
- `MPV_BIN` 必须显式指向 `mpv.exe`（默认值 `~/App/mpv/bin/mpv` 是 Linux 路径）；
  `PATH` 补全同样生效，mpv 同目录下的 `ffmpeg.exe`、`yt-dlp.exe` 能被找到。
- 端口被占用时先查谁在听：`netstat -ano | findstr :8765`（最后一段是 PID，
  `tasklist /FI "PID eq <PID>"` 看进程），或改 `MPV_WEB_PORT` 并同步改油猴脚本的 `ENDPOINT`。
- 脚本不写注册表、不请求管理员权限；提示“拒绝访问”基本是杀软拦了 `pythonw`，
  把解释器加入信任即可。

## 2. 安装油猴脚本

1. 浏览器安装 Tampermonkey / Violentmonkey（Windows 11 的 Edge 可在
   “加载项”商店直接装 Tampermonkey，Chrome 走应用商店）。
2. 新建脚本，粘贴 `mpv-web.user.js` 的全部内容并保存。
3. 打开 B 站视频、番剧或 YouTube 视频页；把鼠标移到播放器上，会出现「使用mpv播放」
   按钮（默认贴在播放器右侧，放不下时依次改到下方/上方/左侧，不遮挡画面），点它即用
   本地 mpv 播放（从当前进度开始）。在首页/推荐流里把鼠标移到视频卡片上，同样会出现
   按钮，点击播放的是**该卡片**的视频，不是当前页面。也可以按 `Alt+M`（优先用鼠标正悬停的卡片）。

脚本结构（1.4.0 精简后，843 行，按段落分块，顺序即执行顺序）：

```
常量块            ENDPOINT/TOKEN/选择器/INSET；SELF_SELECTOR 统一排除自己的 DOM
toast()           结果提示
地址归一化        canonicalize / videoTime / isLivePage / pageTarget / mediaSrc /
                  linkUrlNear / cardUrl / embedUrl
直链嗅探          sniffWorthy / douyinDirect / addSniff / collectSniffed / bestSniff
悬停目标判定      ytCardFor / countVideoLinks / genericCard / targetFor
按钮与面板        topLayer / hideElement / ensureButton / playerUiRects / hitsRect /
                  centerBlocked / cardInnerPos / douyinBox / unstableFixedBlock /
                  placeDouyinButton / placeButton / showFor / scheduleHide /
                  shortUrl / closeChooser / openChooser
发送              send / playInMpv
事件              mouseover / mouseout / mousemove / scroll+resize(reposition) / keydown
```

精简时合并掉的重复实现：`openTopLayer`+`closeTopLayer` → `topLayer(el, on)`；
`pageZoomed`+`fixedBlockShifted` → `unstableFixedBlock()`；scroll/resize 两个匿名监听 → `reposition`；
`clampInsideViewport` 与 `clampX` 复用；`isDouyinHost()` 直接用 `IS_DOUYIN`；
四段 `style.cssText` 数组 → 字符串拼接；`mediaSrc`/`douyinBox` 的重复取值循环合并。

脚本行为：

- 悬停播放器（`video`、`#bilibili-player`、`#live-player`、`#movie_player` 等）→ 按钮贴在播放器外部（不遮挡），
  地址取当前页面，进度 ≥ 3 秒时一并发送。
- 直播（`live.bilibili.com/<房间号>`）→ 发送房间页地址交给 mpv/yt-dlp 解析，**不带进度**
  （直播的 `currentTime` 是已播时长，当进度发会让 yt-dlp 报错）。
- 抖音（`www.douyin.com/video/<id>`、`v.douyin.com` 短链、推荐流 `?modal_id=`）：**优先直链**。
  yt-dlp 的 `DouyinIE` 现在要求新鲜 cookie（带浏览器 cookie 也报
  `Fresh cookies (not necessarily logged in) are needed`），把页面地址交给 mpv 基本必失败；
  所以悬停时先取播放器 `<video src>`（非 `blob:`），没有就取嗅探到的抖音 CDN 直链
  （`douyinvod.com` 等，URL 通常没有扩展名，只能按主机 + `mime_type=video_mp4` 判），
  连同 `--referrer` + 浏览器 UA 一起下发。都拿不到才退回页面地址
  `https://www.douyin.com/video/<id>`；推荐流 URL 不变时从
  `[data-e2e="feed-active-video"][data-e2e-vid]` 取当前视频 id。抖音直播同样只走直链
  （`live.douyin.com` 页面地址不会下发）。
- 抖音线上播放器类名是 `douyin-player` / `douyin-player-controls`（**不是** xgplayer），
  且视频上面盖着一层 mask，鼠标事件命中的是 mask / 控制层；`PLAYER_SELECTOR` 里必须有
  `[class*="douyin-player"]` / `[class*="xgplayer"]`，否则 `closest()` 到不了 `video`、
  按钮根本不出现。**按钮位置**：抖音走专用规则 `IS_DOUYIN` → `placeDouyinButton()`，统一画在
  目标矩形（播放器/卡片）左上角内侧 `BUTTON_INSET=8px`，只做「卡片装不下先收进矩形 → 再夹进
  视口」，不用候选位/控制栏避让（那套会让竖版卡片上的按钮掉到底部居中）。
  落点框的选取（`douyinBox()`）：锚点只是“定位范围”，真正的落点取其中**面积最小的可见媒体盒**——
  video/audio → 播放器宿主 → 锚点本身（要求与视口相交、尺寸合理、不比锚点大）；锚点自己不含 video
  （比如外面套了一层跨列的 wrapper）时退到全页可见 video 里与锚点相交 ≥25% 的那个，并用 `lastPointer`
  优先挑鼠标所在的那张卡片，否则相邻卡片都可见时会挑错。框比按钮还小时不画（宁可不显示也不飞出卡片）。
  坐标系修正：`html`/`body` 带 `transform`/`filter`/`contain`/`zoom` 时，`position:fixed` 的写入值 ≠
  视口 px（实际 ≈ origin + 写入值 × s，s 由实测尺寸 / `offsetWidth` 求得），写完迭代补正，最后再按实测
  矩形把整个按钮夹回视口；矩形离四边都有余量且无上述变换时直接跳过测量（不额外触发布局）。
- 悬停视频卡片（`bili-video-card`、`video-page-card*`、`video-list-item*`、
  `bili-dyn-card-video`、`video-card` 等）→ 按钮贴在该卡片
  **右下角内侧**（信息行右侧的空白处），不越过卡片边界，因此不会盖住相邻卡片；
  卡片过小（放不下按钮）时仍退回外侧候选位。地址取卡片内第一个视频链接，从头播放。
  页面改版换类名时走通用兜底：沿鼠标所在链接
  向上找“去重后只含一个视频地址、尺寸像卡片”的容器。
- YouTube 首页/推荐流的一格外层是 `ytd-rich-item-renderer`（新版内部再套
  `ytd-rich-grid-media`/`yt-lockup-view-model`，封面链接与标题链接分开）→ 不在封面图或
  标题块上分别定位，而是**统一锚定最外层整格容器**（`ytCardFor()` 向上取 12 层内最外层的
  `YT_CARD_TAGS` 命中项），按钮固定在该格右下角（信息行右侧、底部留 8px）；
  地址取鼠标所在链接（鼠标在频道名等非视频链接上时取格内第一个视频链接）。
  封面、标题、频道之间移动时按钮位置不变。
- 播放器（B 站/YouTube）：按钮贴右侧或底部，`PLAYER_UI_SELECTOR` 避控制栏，
  全屏等没有空位的场景退到视口右下角。
- 鼠标从目标移向按钮时不会闪烁（延迟 350ms 隐藏，鼠标移到按钮上取消隐藏）。
- 按钮与资源面板用 Popover API 放进 **top layer**：页面之后注入的控件、弹窗、甚至全屏层
  都盖不住它（不支持 Popover 的浏览器退回 `z-index: 2147483647`）。
- YouTube：`/watch?v=ID`、`/shorts/ID`、`youtu.be/ID` 统一成 `watch?v=ID`。
- 抖音：`/video/<id>`、`?modal_id=<id>`、`iesdouyin.com/share/video/<id>` 统一成
  `www.douyin.com/video/<id>`；`v.douyin.com/<code>` 短链原样保留（前端无法跨域跟随跳转，
  交给 yt-dlp）。
- B 站：保留 `BV/av` 或番剧 `ep/ss` 路径与 `?p=N`，丢掉 `vd_source`、`spm` 等追踪参数。
- 当前进度 ≥ 3 秒时把进度一起发过去，mpv 从该处开始；否则从头播放。
  （仅悬停播放器时取进度；卡片一律从头。）
- 发送失败会给出针对性提示：403 提示 token 不一致，其他 4xx 提示地址被拒，
  连不上才提示“确认接收器已启动”。

### 嗅探页面音视频资源

- 脚本用 `PerformanceObserver` 记录页面实际请求的音视频资源（`.m3u8`、`.mpd`、
  `.mp4`、`.flv`、`.webm`、`.mp3`、`.m4a` 等；DASH/HLS 分片 `.m4s`、`.ts` 会跳过）。
- 鼠标悬停在 **播放器** 上时：页面能识别为 B 站/YouTube 视频页 → 优先用页面地址；
  否则（直播、音频页、嵌入页）自动用页面内 `<video>/<audio>` 的直链或嗅探结果。
- **右键点按钮**（或油猴菜单「mpv：选择音视频资源…」）打开资源面板，列出
  当前页面地址、页面媒体直链和嗅探到的候选，点哪条就播哪条。
- 直链会连同 `Referer`、`User-Agent` 一起发送，否则 CDN 会 403；服务端此时会
  **新起一个 mpv** 进程（运行中的实例无法按文件设置请求头）。
- 支持的页面：`bilibili.com`、`live.bilibili.com`、`player.bilibili.com`、
  `youtube.com`、`youtu.be`、`music.youtube.com`、`douyin.com`（含 `v.`/`m.`/`live.` 与
  `iesdouyin.com`）。

脚本顶部的 `TOKEN` 必须和接收器的 `MPV_WEB_TOKEN` 一致（不一致会提示“token 不匹配”）：

```js
const ENDPOINT = 'http://127.0.0.1:8765/play';
const TOKEN = 'secret';
```

## 3. 直接调接口

```bash
curl -s http://127.0.0.1:8765/health   # {"ok": true, "auth": "token"}
curl -s -X POST http://127.0.0.1:8765/play \
  -H 'Content-Type: application/json' \
  -d '{"url":"https://www.bilibili.com/video/BV1xx411c7mD","start":42}'
# 直链（嗅探结果）带上 referer，服务端会新起 mpv 并加 --referrer/--user-agent：
curl -s -X POST http://127.0.0.1:8765/play \
  -H 'Content-Type: application/json' \
  -d '{"url":"https://upos-sz-mirror.bilivideo.com/x.m3u8","referer":"https://www.bilibili.com/video/BV1xx411c7mD"}'
# 必须加 -H 'X-Mpv-Token: secret'
```

## 4. 说明

- 复用的是 mpv 自己的网络解析（`online-media` / yt-dlp），所以 B 站登录态、
  清晰度、弹幕等仍按现有 mpv 配置生效；不需要浏览器 cookie。
- 新起的 mpv 会拿到补全后的 `PATH`（见第 1 节），`thumbfast`、字幕对齐、yt-dlp
  等依赖外部命令的功能不会因接收器启动环境太干净而失效。
- 不会把任意 URL 变成命令：服务端只校验并转发地址，`file://`、内网地址、
  其他域名一律 400；`start` 只接受有限非负数值（`inf`/`nan` 归 0 并 clamp）。
  默认要求 token，`/health` 不回传本机路径。嗅探直链只额外放行 CDN 域名（`*.bilivideo.com`、
  `*.googlevideo.com`、`*.akamaized.net`、`*.szbdyd.com` 等），且必须来自
  白名单站点的 `Referer`；`Referer`/`User-Agent` 会去掉换行等控制字符。
- 和浏览器之间是 `http://127.0.0.1`，Chrome/Edge 对本地地址的 Private Network
  Access 预检已由服务端 `Access-Control-Allow-Private-Network: true` 处理；
  油猴的 `GM_xmlhttpRequest` 走扩展后台，通常不受页面 CORS 限制。
- Chrome 138+/Edge 新版本会弹“允许此网站访问本地网络上的设备”，点**允许**，
  否则按钮会提示连不上；忘了选可在地址栏左侧站点设置 → “本地网络访问”里改。
- 脚本头部已声明 `@connect 127.0.0.1`；若复制时漏掉这行，Tampermonkey 会拦下请求，
  需要在脚本设置里手动把 `127.0.0.1` 加入“用户脚本可连接的域名”。
