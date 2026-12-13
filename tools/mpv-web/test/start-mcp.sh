#!/bin/bash
# 启动隔离的 Playwright MCP（HTTP transport，仅 127.0.0.1:8931）。
# 浏览器限制：headless、内存 profile、DNS 只解析测试域名、其余一律 NOTFOUND。
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CACHE="${MPV_WEB_TEST_CACHE:-$HERE/.cache}"
PORT="${MPV_WEB_MCP_PORT:-8931}"
mkdir -p "$CACHE/run" "$CACHE/out"

if curl -sf -m 1 "http://127.0.0.1:$PORT/mcp" >/dev/null 2>&1 || \
   ss -ltn 2>/dev/null | grep -q ":$PORT "; then
  echo "[mcp] already listening on 127.0.0.1:$PORT"
  exit 0
fi

cat > "$CACHE/mcp-config.json" <<JSON
{
  "browser": {
    "browserName": "chromium",
    "isolated": true,
    "launchOptions": {
      "headless": true,
      "args": [
        "--host-resolver-rules=MAP www.bilibili.com 127.0.0.1, MAP m.bilibili.com 127.0.0.1, MAP live.bilibili.com 127.0.0.1, MAP player.bilibili.com 127.0.0.1, MAP www.youtube.com 127.0.0.1, MAP music.youtube.com 127.0.0.1, MAP youtu.be 127.0.0.1, MAP b23.tv 127.0.0.1, MAP www.douyin.com 127.0.0.1, MAP v.douyin.com 127.0.0.1, MAP live.douyin.com 127.0.0.1, EXCLUDE 127.0.0.1, EXCLUDE localhost, MAP * ~NOTFOUND",
        "--disable-background-networking",
        "--disable-component-update",
        "--disable-domain-reliability",
        "--disable-sync",
        "--metrics-recording-only",
        "--no-first-run"
      ]
    },
    "contextOptions": {
      "ignoreHTTPSErrors": true,
      "viewport": { "width": 1280, "height": 800 }
    },
    "initScript": ["$HERE/init-gm.js"]
  },
  "outputDir": "$CACHE/out"
}
JSON

setsid nohup node "$CACHE/node_modules/@playwright/mcp/cli.js" \
  --config "$CACHE/mcp-config.json" \
  --port "$PORT" --host 127.0.0.1 \
  --headless --isolated --ignore-https-errors --block-service-workers \
  >"$CACHE/logs/mcp.log" 2>&1 < /dev/null &
echo $! > "$CACHE/run/mcp.pid"
sleep 2

if ss -ltn 2>/dev/null | grep -q ":$PORT "; then
  echo "[mcp] listening on http://127.0.0.1:$PORT/mcp"
  echo "[mcp] 在 pi 中接入: mcp install http://127.0.0.1:$PORT/mcp"
else
  echo "[mcp] 启动失败，见 $CACHE/logs/mcp.log" >&2
  exit 1
fi
