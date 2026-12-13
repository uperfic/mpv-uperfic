#!/usr/bin/env bash
# 下载 uosc 必需的图标字体到 fonts/osd/
#
# 仓库不携带任何字体文件（避免再分发第三方字体），首次使用前跑一次本脚本。
# 默认下载 uosc 自带的两份字体；--legacy 额外下载 mpv-Yaozhi 时代用过的
# Material 图标字体（当前脚本已不引用，只有自制 OSD 图标时才需要）。
#
# 用法：
#   tools/fonts/fetch-osd-fonts.sh                 # 下到 <repo>/fonts/osd
#   tools/fonts/fetch-osd-fonts.sh --out /tmp/f    # 指定目录
#   tools/fonts/fetch-osd-fonts.sh --legacy        # 连带 Material 图标字体
#   tools/fonts/fetch-osd-fonts.sh --mirror raw    # 改用 raw.githubusercontent.com
#   tools/fonts/fetch-osd-fonts.sh --check         # 只检查现有文件

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
OUT="$REPO_ROOT/fonts/osd"
MIRROR="jsdelivr"      # jsdelivr | raw
LEGACY=0
CHECK_ONLY=0

CDN_JSDELIVR="https://cdn.jsdelivr.net/gh"
CDN_RAW="https://raw.githubusercontent.com"

usage() { sed -n '2,16p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --out)     OUT="${2:?--out 需要目录参数}"; shift 2 ;;
    --legacy)  LEGACY=1; shift ;;
    --mirror)  MIRROR="${2:?--mirror 需要 jsdelivr|raw}"; shift 2 ;;
    --check)   CHECK_ONLY=1; shift ;;
    -h|--help) usage 0 ;;
    *) echo "未知参数：$1" >&2; usage 1 ;;
  esac
done

case "$MIRROR" in
  jsdelivr) CDN="$CDN_JSDELIVR" ;;
  raw)      CDN="$CDN_RAW" ;;
  *) echo "--mirror 只支持 jsdelivr 或 raw" >&2; exit 1 ;;
esac

# name|repo 路径|近似大小|许可证
FONTS=(
  "uosc_icons.otf|tomasklaen/uosc@main/src/fonts/uosc_icons.otf|400360|Apache-2.0 (Material Icons Round)"
  "uosc_textures.ttf|tomasklaen/uosc@main/src/fonts/uosc_textures.ttf|38228|MIT (uosc)"
)
if [[ $LEGACY -eq 1 ]]; then
  FONTS+=(
    "MaterialIconsRound-Regular.otf|google/material-design-icons@master/font/MaterialIconsRound-Regular.otf|400360|Apache-2.0"
    "Material-Design-Iconic-Font.ttf|zavoloklom/material-design-iconic-font@master/dist/fonts/Material-Design-Iconic-Font.ttf|99212|SIL OFL-1.1"
  )
fi

url_for() {
  local path="$1"
  if [[ "$CDN" == "$CDN_RAW" ]]; then
    echo "https://raw.githubusercontent.com/${path/@//}"
  else
    echo "https://cdn.jsdelivr.net/gh/${path}"
  fi
}

download() {  # <url> <dest>
  if command -v curl >/dev/null 2>&1; then
    curl -fL --retry 3 --connect-timeout 10 -o "$2" "$1"
  elif command -v wget >/dev/null 2>&1; then
    wget -q -O "$2" "$1"
  else
    echo "需要 curl 或 wget" >&2; return 1
  fi
}

missing=0
if [[ $CHECK_ONLY -eq 1 ]]; then
  for spec in "${FONTS[@]}"; do
    IFS='|' read -r name _path _size _lic <<<"$spec"
    if [[ -s "$OUT/$name" ]]; then
      echo "✓ $name"
    else
      echo "✗ $name（缺）"; missing=1
    fi
  done
  [[ $missing -eq 0 ]] && echo "fontset ok: $OUT" || { echo "缺少字体，运行：tools/fonts/fetch-osd-fonts.sh" >&2; exit 1; }
  exit 0
fi

mkdir -p "$OUT"
echo "→ 目标目录：$OUT（字体约 0.9MB，不进仓库）"

for spec in "${FONTS[@]}"; do
  IFS='|' read -r name path size lic <<<"$spec"
  dest="$OUT/$name"
  url="$(url_for "$path")"
  if [[ -s "$dest" ]] && [[ "$(wc -c <"$dest")" -ge $((size * 9 / 10)) ]]; then
    echo "· $name 已存在，跳过"
    continue
  fi
  echo "↓ $name  ($lic)"
  if ! download "$url" "$dest"; then
    if [[ "$CDN" != "$CDN_RAW" ]]; then
      echo "  jsdelivr 失败，改用 raw.githubusercontent.com 重试" >&2
      download "https://raw.githubusercontent.com/${path/@//}" "$dest"
    else
      echo "  下载失败：$url" >&2
      exit 1
    fi
  fi
  got="$(wc -c <"$dest")"
  if [[ "$got" -lt $((size * 5 / 10)) ]]; then
    echo "  文件偏小（$got 字节），可能不是字体，已删除" >&2
    rm -f "$dest"; exit 1
  fi
  printf '  完成 %s 字节  md5=%s\n' "$got" "$(md5sum "$dest" | cut -d' ' -f1)"
done

cat <<EOF

完成。重启 mpv 生效（uosc 只在启动时读字体）。
- Linux  : 字体目录已由 mpv.d/osd.conf 的 osd-fonts-dir 指向 fonts/osd，无需 fc-cache
- Windows: 字体自动从 portable_config\\\\fonts\\\\osd 加载
许可：uosc 的字体随 uosc 项目（见 https://github.com/tomasklaen/uosc），
      Material 图标字体为 Apache-2.0 / OFL-1.1，随包再分发前请自行确认。
EOF
