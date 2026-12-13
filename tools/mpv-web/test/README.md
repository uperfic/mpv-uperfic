# mpv-web 油猴脚本测试（隔离环境）

用 Playwright MCP 在**无外网、无真实 mpv、无用户 profile** 的环境里验证
`../mpv-web.user.js` 的核心流程与接收器的安全边界。

```
test/
├── prepare.sh       依赖/Chromium/测试视频/证书/补丁脚本（产物在 .cache）
├── run.sh           启动/停止夹具 8443+8444、接收器 8876（token）/8877（无 token）
├── start-mcp.sh     启动 Playwright MCP（HTTP，127.0.0.1:8931）
├── fixture_server.py  模拟 B 站/YouTube 页面 + 媒体 + 嗅探资源
├── init-gm.js       GM_xmlhttpRequest / GM_registerMenuCommand 垫片
├── run_receiver.py  加载真实 mpv_web.py，仅裁剪 IPC socket 候选
└── stub-mpv.sh      记录参数、绝不启动 mpv
```

## 安全防护（为什么可以放心跑）

- **不碰真实 mpv**：`run_receiver.py` 把 `SOCKET_CANDIDATES` 裁成不存在的路径，
  只走 `MPV_BIN=stub-mpv.sh`；测试 URL 永远不会进用户正在运行的 mpv。
- **不碰用户的 mpv-web.service**：测试用 8876/8877，8765 留给用户服务。
- **无外网**：Chromium `--host-resolver-rules` 只把测试域名映射到 127.0.0.1，
  其余 `MAP * ~NOTFOUND`；即使 IP 直连也被拦（实测 example.com / 93.184.216.34 均
  报 `ERR_NAME_NOT_RESOLVED`）。
- **无持久化**：`--isolated` 内存 profile，`--headless`，MCP 只绑 127.0.0.1。
- **token / 校验**：8876 带 `MPV_WEB_TOKEN=test-token`，8877 故意无 token。
- **脚本不改仓库文件**：prepare.sh 只生成改了端口/TOKEN 的副本到 `.cache`。

## 跑一遍

```bash
cd ~/.config/mpv/tools/mpv-web/test
./prepare.sh              # 首次：npm 包 + Chromium（npmmirror）+ 素材/证书
./run.sh start            # 夹具 + 两个隔离接收器
./start-mcp.sh            # Playwright MCP → http://127.0.0.1:8931/mcp
```

在 pi 里接入：

```
mcp install http://127.0.0.1:8931/mcp
```

然后让 agent 用 `browser_navigate` / `browser_evaluate` / `browser_hover` /
`browser_click` 驱动。测试页：

| URL | 用途 |
| --- | --- |
| `http://www.bilibili.com:8443/video/BV1xx411c7mD` | 播放器 + 进度 42.5s |
| `http://www.bilibili.com:8443/` | B 站卡片（带 `vd_source`/`spm` 追踪参数）、YouTube 卡片 |
| `https://www.youtube.com:8444/watch?v=dQw4w9WgXcQ&t=10s` | YouTube（HSTS 站点必须走 HTTPS） |
| `http://live.bilibili.com:8443/live/123` | 直播页：媒体直链 + `live.m3u8` 嗅探 |
| `https://www.douyin.com:8444/video/7300000000000000001` | 抖音视频详情：`douyin-player` 容器 + mask 覆盖层 + 控制栏 + 右侧互动竖条（复刻线上结构） |
| `https://www.douyin.com:8444/video/7300000000000000009` | 抖音直链优先：`<video src>` 是 `douyinvod.com` 直链，应发直链 + referer/UA |
| `https://www.douyin.com:8444/?modal_id=7300000000000000003` | 抖音推荐流：页面有 `<video src>` 直链时优先发直链 |
| `https://www.douyin.com:8444/feed` | 推荐流 `src` 是 `blob:`（线上 MSE 就这样）→ 退回页面地址，靠 `[data-e2e="feed-active-video"]` 的 `data-e2e-vid` 补全 |
| `https://www.douyin.com:8444/` | 抖音推荐流无 `modal_id` 时同样取活动视频 id |

注入脚本（在页面里）：

```js
const src = await (await fetch('/userscript/userscript.token.js')).text();
(0, eval)(src);
```

停止：`./run.sh stop; kill $(cat .cache/run/mcp.pid)`。

## 已验证（2026-12-13，抖音修复回归）

| 用例 | 结果 |
| --- | --- |
| 抖音详情页悬停 mask（`douyin-player-mask`）→ 出按钮（修复前无按钮，类名不在 `PLAYER_SELECTOR`） | ✅ |
| 抖音详情页点击 → 发送 `https://www.douyin.com/video/7300000000000000001` | ✅ |
| 抖音 `<video src>` 为 `douyinvod.com` 直链 → 发送直链 + `--referrer=<页面地址>` + `--user-agent=<浏览器 UA>` | ✅ |
| 抖音推荐流 `src` 为 `blob:`（拿不到直链）→ 退回页面地址，用 `data-e2e-vid` 补全成 `/video/7300000000000000002` | ✅ |
| 接收器：抖音页面地址 / CDN 直链（referer 属白名单）200；CDN 直链配 `evil.com` referer 400；`v.douyin.com` 短链 200；后缀伪造 `douyin.com.evil.com` 400 | ✅ |

## 已验证（2026-12-10，Playwright MCP 0.0.86 + Chromium 159）

| 用例 | 结果 |
| --- | --- |
| 按钮位置（2026-12-13）：**抖音**详情 / 推荐流（video / feed-active / mask / 容器）offset 均为 `[8,8]`，卡片太小时先收进矩形再夹视口 | ✅ |
| 抖音按钮出界（2026-12-13）：卡片横向滚出屏幕左侧（`left:-24px` + 更宽的 mask）→ 按钮整个落在视口内（`x=8`，不再被裁到 0 以左）；`body` 带 `translate(-12px,-9px)` / `translateX(-26px)` 时 `fixed` 包含块被换，按钮仍完整可见；视口 380px 宽时 offset 仍 `[8,8]` | ✅ |
| 抖音按钮飞出卡片（2026-12-13）：跨列大容器 + 两张卡片 → 各自 `[8,8]`；锚点内无 video（video 在兄弟节点）→ 靠 `lastPointer` 选中鼠标所在卡片；`html` zoom 1.25/0.8、`body` translate(-12,-9) / scale(1.2) → 均 `[8,8]` 且整个按钮在 video 内；90px 宽卡片 → 不绘制；贴右/贴底被裁的卡片 → 按钮仍在卡片内 | ✅ |
| 按钮位置：**B 站 / YouTube 保持原行为**——播放器按钮 (696,366)（右侧底部，避控制栏），B 站卡片右下角内侧 gap 6px，YouTube 整格右下角 gap 8px | ✅ |
| 播放器悬停 → 按钮出现在播放器右侧、不遮挡 | ✅ |
| 点击 → 发送 `https://www.bilibili.com/video/BV1xx411c7mD` + `start=42` | ✅ |
| 卡片悬停 → 用卡片链接，不取当前页；`vd_source`/`spm` 被剥掉，`start=0` | ✅ |
| 卡片悬停 → 按钮固定在卡片右下角内侧（`cardInnerPos()`），两列网格下不侵入相邻卡片 | ✅ |
| YouTube `ytd-rich-item-renderer`：悬停封面 / 标题 span / 频道名 → 按钮始终贴整格右下角、位置不变，URL 取鼠标所在链接 | ✅ |
| YouTube 嵌套结构 `ytd-rich-item-renderer > ytd-rich-grid-media / yt-lockup-view-model`：取最外层整格，悬停封面 / 标题 / 频道位置完全一致，右侧/底部内边距 8px，不压到相邻卡片 | ✅ |
| B 站卡片（`bili-video-card`）与相邻卡片：按钮各自贴所在卡片右下角内侧，互不越界 | ✅ |
| YouTube `/watch?v=ID&t=10s` → 规范成 `watch?v=ID`，进度 <3s 不带 start | ✅ |
| 右键按钮 → 资源面板列出「页面媒体直链」+ 嗅探到的 `live.m3u8` | ✅ |
| 面板选直链 → 附带 `--referrer`/`--user-agent` 新起进程 | ✅ |
| `Alt+M` 触发；Esc 关闭面板；GM 菜单命令打开面板 | ✅ |
| token 不匹配 → 403，toast 显示「调用失败：HTTP 403…」 | ✅ |
| 无 GM API 时走 `fetch` 回退（CORS 预检 204）→ 成功 | ✅ |
| 移开鼠标 350ms 后按钮隐藏（120ms 仍可见，540ms 已隐藏） | ✅ |
| 按钮显示后再插入 `z-index:2147483647` 全屏遮罩，按钮仍是 `elementFromPoint` 命中项 | ✅ |
| 面板在被遮罩覆盖时仍可命中（top layer），关闭/隐藏后遮罩恢复命中 | ✅ |
| 删掉 `showPopover/hidePopover` 的降级路径仍可显示并发送 | ✅ |
| 右侧推荐卡片 `.video-page-card-small`（封面+标题两个同地址 `<a>`）出按钮，发送去 `spm_id_from` 的 BV 地址 | ✅ |
| 搜索页卡片 `.video-list-item` 同上 | ✅ |
| 未知类名卡片（无匹配选择器）走通用兜底，按钮贴在卡片上 | ✅ |
| 一个容器里两条不同视频：按钮只取鼠标所在那条，不取外层容器 | ✅ |
| 非视频链接（`example.com`）不出按钮 | ✅ |
| 直播页 `live.bilibili.com/6`：悬停 `<video>` 与 `#live-player` 容器都出按钮，发送房间页地址 | ✅ |
| 直播页 `currentTime=42` 时点击，**不带** `--start`（普通视频页仍带 `--start=42.000`） | ✅ |
| 接收器：错误 token / 非白名单域 / 后缀伪造 `bilibili.com.evil.com` / `file:` / `javascript:` / 回环 SSRF / 坏 JSON / 空 body / >16KB body / 非法 referer → 全部 4xx | ✅ |
| referer 里的 CRLF 被剥掉；`;touch /tmp/pwned` 只作为单个参数，未执行 | ✅ |
| 浏览器外网请求全部被 DNS 规则拦截 | ✅ |

## 修复记录（2026-12-10）

1. **默认无 token 时任意网页都能调**：接收器未设置 `MPV_WEB_TOKEN` 时直接拒绝启动
   （exit 2，打印生成命令），只有显式 `MPV_WEB_ALLOW_NO_TOKEN=1` 才放行并告警；
   token 比较改用 `secrets.compare_digest`（非 ASCII 头也返回 403 而不是 500）。
2. **`start=Infinity` → `--start=inf`**：`math.isfinite()` + clamp 到 `[0, 10^7]`，
   实测 `"inf"` 不再生成 `--start`。
3. **`/health` 泄露 `MPV_BIN`**：只回 `{"ok": true, "auth": "token"|"none"}`。
4. **403 提示误导**：脚本按状态码给建议 —— 403 提示 token 不一致，其他 4xx 提示域名
   被拒，连不上才提示检查服务；实测 toast 为
   `调用失败：HTTP 403…\ntoken 不匹配：脚本里的 TOKEN 要与接收器的 MPV_WEB_TOKEN 一致`。

5. **悬浮按钮被后注入元素遮挡**：`z-index:2147483647` 仍会输给后插入的同级元素和
   全屏层；改用 Popover API（`popover="manual"` + `showPopover()`）把按钮/面板放进
   top layer，隐藏时 `hidePopover()`；不支持时退回原 z-index（已测降级路径）。
   注：popover 的 UA 样式带 `inset:0/margin:auto`，必须显式 `inset:auto/right/bottom` 复位。

回归：8876（token）200、8877（`ALLOW_NO_TOKEN=1`）无 token 200、无 token 启动被拒、
`inf` 被忽略、非 ASCII token 403、正常点击仍发送 `--start=42`。
