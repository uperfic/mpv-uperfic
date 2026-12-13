#!/bin/sh
# 测试替身：只记录参数，绝不启动真实 mpv。
printf '%s\n' "--- $(date +%s.%N)" >> "${MPV_WEB_TEST_SPAWN_LOG:-/tmp/mpv-web-spawn.log}"
i=0
for a in "$@"; do
  i=$((i + 1))
  printf 'argv[%d]=%s\n' "$i" "$a" >> "${MPV_WEB_TEST_SPAWN_LOG:-/tmp/mpv-web-spawn.log}"
done
exit 0
