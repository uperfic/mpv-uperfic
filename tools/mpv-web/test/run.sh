#!/bin/bash
# 启动/停止隔离的测试服务：夹具 8443/8444 + 隔离接收器 8876（带 token）/8877（无 token）。
# 不触碰用户正在运行的 mpv-web.service（8765）和真实 mpv。
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CACHE="${MPV_WEB_TEST_CACHE:-$HERE/.cache}"
RUN="$CACHE/run"
mkdir -p "$RUN" "$CACHE/logs"

start() {
  if curl -sf -m 1 http://127.0.0.1:8876/health >/dev/null 2>&1; then
    echo "[run] 8876 已在运行（可能是上一次未停止）"
  else
    MPV_WEB_TEST_CACHE="$CACHE" setsid nohup python3 "$HERE/fixture_server.py" \
      >"$CACHE/logs/fixture.log" 2>&1 < /dev/null &
    echo $! > "$RUN/fixture.pid"

    MPV_WEB_TEST_CACHE="$CACHE" MPV_WEB_PORT=8876 MPV_WEB_TOKEN=test-token \
      MPV_BIN="$HERE/stub-mpv.sh" MPV_WEB_TEST_SPAWN_LOG="$CACHE/spawn.log" MPV_IPC_SOCKET=/nonexistent/test-mpv.sock \
      setsid nohup python3 "$HERE/run_receiver.py" \
      >"$CACHE/logs/receiver-8876.log" 2>&1 < /dev/null &
    echo $! > "$RUN/receiver-8876.pid"

    MPV_WEB_TEST_CACHE="$CACHE" MPV_WEB_PORT=8877 MPV_WEB_ALLOW_NO_TOKEN=1 \
      MPV_BIN="$HERE/stub-mpv.sh" MPV_WEB_TEST_SPAWN_LOG="$CACHE/spawn.log" MPV_IPC_SOCKET=/nonexistent/test-mpv.sock \
      setsid nohup python3 "$HERE/run_receiver.py" \
      >"$CACHE/logs/receiver-8877.log" 2>&1 < /dev/null &
    echo $! > "$RUN/receiver-8877.pid"
    sleep 1
  fi

  echo -n "[run] fixture 8443: "; curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8443/
  echo -n "[run] receiver 8876: "; curl -s http://127.0.0.1:8876/health; echo
  echo -n "[run] receiver 8877: "; curl -s http://127.0.0.1:8877/health; echo
}

stop() {
  for f in "$RUN"/fixture.pid "$RUN"/receiver-8876.pid "$RUN"/receiver-8877.pid; do
    [ -f "$f" ] || continue
    pid="$(cat "$f")"
    kill "$pid" 2>/dev/null || true
    rm -f "$f"
  done
  echo "[run] stopped"
}

case "${1:-start}" in
  start) start ;;
  stop) stop ;;
  *) echo "用法: $0 {start|stop}" >&2; exit 2 ;;
esac
