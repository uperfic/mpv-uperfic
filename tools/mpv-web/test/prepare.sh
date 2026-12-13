#!/bin/bash
# 一次性准备：依赖、Chromium、测试视频、自签证书、打补丁的脚本副本。
# 全部产物放在 $MPV_WEB_TEST_CACHE（默认 test/.cache），不碰仓库和用户配置。
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CACHE="${MPV_WEB_TEST_CACHE:-$HERE/.cache}"
SRC="$HERE/../mpv-web.user.js"
mkdir -p "$CACHE"

need() { command -v "$1" >/dev/null || { echo "缺少依赖：$1" >&2; exit 1; }; }
need node; need npm; need ffmpeg; need openssl; need python3

# 1) Playwright MCP + Chromium（npmmirror，避免海外 CDN 卡住）
if [ ! -f "$CACHE/node_modules/@playwright/mcp/cli.js" ]; then
  echo "[prepare] 安装 @playwright/mcp 到 $CACHE"
  npm --prefix "$CACHE" install --no-audit --no-fund @playwright/mcp
fi
if [ ! -d "$HOME/.cache/ms-playwright/chromium_headless_shell-1255" ] &&
   ! ls "$HOME/.cache/ms-playwright" 2>/dev/null | grep -q '^chromium'; then
  echo "[prepare] 下载 Chromium（npmmirror）"
  PLAYWRIGHT_DOWNLOAD_HOST=https://cdn.npmmirror.com/binaries/playwright \
    "$CACHE/node_modules/.bin/playwright" install chromium
fi

# 2) 测试素材与证书
[ -f "$CACHE/sample.webm" ] || ffmpeg -hide_banner -loglevel error \
  -f lavfi -i testsrc2=size=320x180:rate=10 -t 60 \
  -c:v libvpx -b:v 120k -an -y "$CACHE/sample.webm"

if [ ! -f "$CACHE/cert.pem" ]; then
  openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
    -keyout "$CACHE/key.pem" -out "$CACHE/cert.pem" \
    -subj '/CN=www.youtube.com' \
    -addext 'subjectAltName=DNS:www.youtube.com,DNS:youtube.com,DNS:music.youtube.com,DNS:youtu.be,DNS:www.douyin.com,DNS:v.douyin.com,DNS:live.douyin.com' 2>/dev/null
fi

# 3) 只改端口/TOKEN 的脚本副本（不改仓库里的正式脚本）
python3 - "$SRC" "$CACHE" <<'PY'
import sys
src, cache = sys.argv[1], sys.argv[2]
import re
s = open(src, encoding='utf-8').read()
assert "http://127.0.0.1:8765/play" in s and re.search(r"const TOKEN = '[^']*';", s)
s = re.sub(r"const TOKEN = '[^']*';", "const TOKEN = '__TOKEN__';", s, count=1)

def write(name, port, token):
    out = s.replace('http://127.0.0.1:8765/play', f'http://127.0.0.1:{port}/play')
    out = out.replace("const TOKEN = '__TOKEN__';", f"const TOKEN = '{token}';")
    open(f'{cache}/{name}', 'w', encoding='utf-8').write(out)

write('userscript.token.js', 8876, 'test-token')   # 带 token，成功路径
write('userscript.notoken.js', 8876, '')           # 不带 token，403 路径
write('userscript.8877.js', 8877, '')              # 无 token 服务，fetch 回退
print('[prepare] userscript copies written')
PY

echo "[prepare] done -> $CACHE"
