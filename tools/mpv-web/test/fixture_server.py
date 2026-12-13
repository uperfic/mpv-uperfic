#!/usr/bin/env python3
"""本地测试夹具：模拟 B 站/YouTube/抖音页面结构，仅监听 127.0.0.1:8443。

由 host-resolver-rules 把 www.bilibili.com / www.youtube.com 等映射到 127.0.0.1，
浏览器实际不会访问外网。
"""
import os
import re
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = os.path.dirname(os.path.abspath(__file__))
CACHE = os.environ.get("MPV_WEB_TEST_CACHE") or os.path.join(ROOT, ".cache")

PAGES = {
    "/": """<!doctype html><meta charset="utf-8"><title>home</title>
<style>body{font:14px sans-serif} .card{width:320px;margin:20px;border:1px solid #ccc;padding:10px}</style>
<div class="bili-video-card card" id="bili-card">
  <a href="/video/BV1xx411c7mD?vd_source=track&amp;spm=1">B 站卡片视频</a>
  <div style="height:80px;background:#eee">cover</div>
</div>
<div class="bili-video-card card" id="bili-card2">
  <a href="/video/BV1yy411c7mE">第二个卡片</a>
</div>
<ytd-rich-item-renderer class="card" id="yt-card" style="display:block">
  <div id="yt-content"><yt-lockup-view-model>
    <a id="yt-thumb" href="/watch?v=dQw4w9WgXcQ&amp;t=10s" style="display:block;height:180px;background:#ddd">封面</a>
    <div style="padding:8px 0">
      <a id="yt-title" href="/watch?v=dQw4w9WgXcQ&amp;t=10s"><span id="yt-title-span">YouTube 卡片标题</span></a>
      <a id="yt-channel" href="/@somechannel">频道名</a>
    </div>
  </yt-lockup-view-model></div>
</ytd-rich-item-renderer>
<ytd-rich-item-renderer class="card" id="yt-card2" style="display:block">
  <a id="yt-thumb2" href="/watch?v=aaaaaaaaaaa" style="display:block;height:180px;background:#cde">邻居卡片</a>
</ytd-rich-item-renderer>
""",
    "/video/BV1xx411c7mD": """<!doctype html><meta charset="utf-8"><title>BV1xx411c7mD</title>
<div id="bilibili-player" style="width:640px;height:360px;background:#000;margin:40px">
  <video id="v" src="/media/sample.webm" muted playsinline style="width:100%;height:100%"></video>
</div>
""",
    "/watch": """<!doctype html><meta charset="utf-8"><title>YouTube</title>
<div id="movie_player" style="width:640px;height:360px;background:#000;margin:40px">
  <video id="v" src="/media/sample.webm" muted playsinline style="width:100%;height:100%"></video>
</div>
""",
    "/6": """<!doctype html><meta charset="utf-8"><title>直播间 6</title>
<div id="live-player" style="width:640px;height:360px;background:#000;margin:40px">
  <video id="v" src="/media/live.webm" muted playsinline style="width:100%;height:100%"></video>
</div>
""",
    "/live/123": """<!doctype html><meta charset="utf-8"><title>live</title>
<div id="bilibili-player" style="width:640px;height:360px;background:#000;margin:40px">
  <video id="v" src="/media/live.webm" muted playsinline style="width:100%;height:100%"></video>
</div>
<script>
fetch('/media/live.m3u8').catch(()=>{});
</script>
""",
    "/media/live.m3u8": "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:2\n#EXTINF:2,\nseg1.ts\n#EXT-X-ENDLIST\n",
}

# 抖音页（同一个服务器，按 Host 分流）：detail = /video/<id>，feed = 推荐流全屏播放器。
DOUYIN_PAGES = {
    # 复刻线上（2026-12）真实结构：播放器容器类名是 douyin-player，
    # 视频上面盖一层 mask，鼠标事件命中的是 mask / 控制层，不是 <video>。
    "/video/7300000000000000001": """<!doctype html><meta charset="utf-8"><title>douyin detail</title>
<div style="padding:40px">
  <div class="douyin-player douyin-player-controls-autohide" id="dp"
       style="position:relative;width:640px;height:360px;background:#000">
    <video id="v" src="/media/sample.webm" muted playsinline style="width:100%;height:100%"></video>
    <div class="douyin-player-mask" id="mask" style="position:absolute;inset:0"></div>
    <div class="douyin-player-controls" id="ctrls"
         style="position:absolute;left:0;right:0;bottom:0;height:40px;background:rgba(0,0,0,.5)">controls</div>
    <div data-e2e="video-action" id="actions"
         style="position:absolute;right:0;top:110px;width:56px;height:200px;background:rgba(255,255,255,.08)">actions</div>
  </div>
</div>
""",
    # 播放器把直链写进 <video src>：应优先发直链（附 referer/UA），不走页面地址。
    "/video/7300000000000000009": """<!doctype html><meta charset="utf-8"><title>douyin direct</title>
<div class="douyin-player" id="dp" style="position:relative;width:640px;height:360px;background:#000;margin:40px">
  <video id="v" src="https://v3-web.douyinvod.com/fake/video/tos/cn/tos-cn-ve-15/abc/?a=6383&amp;mime_type=video_mp4"
         muted playsinline style="width:100%;height:100%"></video>
  <div class="douyin-player-mask" id="mask" style="position:absolute;inset:0"></div>
</div>
""",
    "/": """<!doctype html><meta charset="utf-8"><title>douyin feed</title>
<div class="douyin-player" id="dp" style="position:relative;width:900px;height:600px;background:#000;margin:0 auto">
  <video id="v" src="/media/sample.webm" muted playsinline style="width:100%;height:100%"></video>
  <div class="douyin-player-mask" id="mask" style="position:absolute;inset:0"></div>
  <div class="douyin-player-controls" style="position:absolute;left:0;right:0;bottom:0;height:40px;background:rgba(0,0,0,.5)">controls</div>
  <div data-e2e="video-action" style="position:absolute;right:0;top:200px;width:56px;height:260px;background:rgba(255,255,255,.08)">actions</div>
</div>
""",
    # 推荐流活动视频的 vid 写在容器属性上；URL 不带 modal_id 时靠它补全。
    # src 是 blob:（线上 MSE 就是这样），拿不到直链 → 退回页面地址，靠 vid 补全。
    "/feed": """<!doctype html><meta charset="utf-8"><title>douyin feed vid</title>
<div data-e2e="feed-active-video" data-e2e-vid="7300000000000000002"
     style="position:relative;width:900px;height:600px;background:#000">
  <video id="v" src="blob:https://www.douyin.com:8444/not-a-real-blob" muted playsinline
         style="width:100%;height:100%"></video>
  <div class="douyin-player-mask" style="position:absolute;inset:0"></div>
</div>
""",
}


class Handler(BaseHTTPRequestHandler):
    server_version = "fixture/1.0"

    def log_message(self, fmt, *args):
        print("[fixture]", self.address_string(), fmt % args, flush=True)

    def _send(self, code, body=b"", ctype="text/html; charset=utf-8", extra=None):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def do_GET(self):
        path = self.path.split("?", 1)[0]
        host = (self.headers.get("Host") or "").split(":")[0].lower()
        pages = DOUYIN_PAGES if host.endswith("douyin.com") else PAGES
        if path == "/media/live.webm":
            path = "/media/sample.webm"
        if path in pages:
            self._send(200, pages[path].encode())
            return
        if path.startswith("/userscript/") and path.endswith(".js"):
            name = os.path.basename(path)
            if name in ("userscript.token.js", "userscript.notoken.js", "userscript.8877.js"):
                self._send(200, open(os.path.join(CACHE, name), "rb").read(), "text/javascript; charset=utf-8")
                return
        if path == "/media/sample.webm":
            data = open(os.path.join(CACHE, "sample.webm"), "rb").read()
            rng = self.headers.get("Range")
            if rng:
                m = re.match(r"bytes=(\d*)-(\d*)", rng)
                start = int(m.group(1) or 0)
                end = int(m.group(2) or len(data) - 1)
                start = max(0, start)
                end = min(end, len(data) - 1)
                chunk = data[start:end + 1]
                self._send(206, chunk, "video/webm", {
                    "Content-Range": "bytes %d-%d/%d" % (start, end, len(data)),
                    "Accept-Ranges": "bytes",
                })
            else:
                self._send(200, data, "video/webm", {"Accept-Ranges": "bytes"})
            return
        self._send(404, b"not found")

    do_HEAD = do_GET


if __name__ == "__main__":
    import ssl
    import threading

    http_srv = ThreadingHTTPServer(("127.0.0.1", 8443), Handler)
    https_srv = ThreadingHTTPServer(("127.0.0.1", 8444), Handler)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(os.path.join(CACHE, "cert.pem"), os.path.join(CACHE, "key.pem"))
    https_srv.socket = ctx.wrap_socket(https_srv.socket, server_side=True)
    print("[fixture] http://127.0.0.1:8443  https://127.0.0.1:8444", flush=True)
    threading.Thread(target=https_srv.serve_forever, daemon=True).start()
    http_srv.serve_forever()
