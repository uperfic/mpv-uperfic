#!/usr/bin/env bash
# 由 tools/icons/*.svg 重新生成 hicolor 全尺寸 PNG 与 uosc 启动页 BGRA（含分级资产）。
#
# 渲染流程：librsvg（经 python3-gi / GdkPixbuf）把 SVG 按目标尺寸栅格化到 SS 倍边长
# 的中间图，再用 ImageMagick Lanczos 降采样到目标尺寸 —— 小尺寸边缘才是干净的抗锯齿。
# **不要直接 `magick foo.svg bar.png`**：magick 走 SVG delegate，找不到 rsvg-convert
# （librsvg2-bin 未装时的默认）就退回内置 MSVG，而 MSVG 不支持 mask / 渐变 / filter，
# 出来的图是错的；即便走 delegate，尺寸也由 -density 决定（默认 72dpi），极易算错。
# 没有 python3-gi 时回退到无头 Chrome 截图（两套渲染实测差异 RMSE 0.6%）。
#
# 启动页图除 512px 的 default-icon.bgra 外，还按 8px 步进生成 56..256 的
# tiers/icon-<边长>.bgra：mpv 的 overlay 位图缩放只有 2×2 双线性采样、没有
# mipmap，512px 缩到 ~168px 会把圆角抗锯齿采成台阶；Lua 侧挑最接近的一档
# 按 1:1 绘制。分级资产与桌面图标同样按尺寸换光学版（≤TINY_MAX / ≤SMALL_MAX /
# 完整霓虹版），同一尺寸两边才是同一个 logo。
#
# 同时生成 manifest.json（基图、分级档位、光学档位阈值）：Lua 侧只认这份清单，
# 档位/步进不再硬编码在 scripts/idle-branding-image.lua。
#
# 用法：
#   tools/icons/render-icons.sh              # 只生成到 /tmp/uperfic-icon-build
#   tools/icons/render-icons.sh --install    # 生成并安装到图标主题、刷新缓存
#   SS=8 tools/icons/render-icons.sh         # 改超采样倍数（默认 4）
#   RENDERER=chrome tools/icons/render-icons.sh   # 强制用某个渲染器（librsvg|chrome）
#   CHROME_BIN=/path/to/chrome tools/icons/render-icons.sh   # 回退渲染器的可执行文件
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
BUILD=${BUILD_DIR:-/tmp/uperfic-icon-build}
ICON_THEME=${ICON_THEME:-$HOME/.local/share/icons/hicolor}
MPV_ROOT=$(cd "$HERE/../.." && pwd)
BRANDING=$MPV_ROOT/script-assets/idle-branding/default-icon.bgra

SIZES="16 22 24 32 36 48 64 72 96 128 192 256 512"
TINY_MAX=${TINY_MAX:-24}            # ≤ 该尺寸用 optical 极小版（实色粗描边）
SMALL_MAX=${SMALL_MAX:-96}          # ≤ 该尺寸用 optical 小尺寸版
SS=${SS:-4}                         # 超采样倍数（中间图 = 目标尺寸 × SS）
SS_MAX=${SS_MAX:-4096}              # 中间图边长上限
BRANDING_PX=${BRANDING_PX:-512}     # uosc 启动页图边长（stride = 4×边长）
BRANDING_TIERS=${BRANDING_TIERS:-$(seq 56 8 256)}   # 启动页分级资产边长（1:1 绘制）

usage() { sed -n '2,25p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }
INSTALL=0
for arg in "$@"; do
	case $arg in
	--install) INSTALL=1 ;;
	-h|--help) usage 0 ;;
	*) echo "未知参数: $arg" >&2; usage 1 ;;
	esac
done

command -v magick >/dev/null || { echo "需要 ImageMagick 7（magick）" >&2; exit 1; }

# ---------------------------------------------------------------- 渲染器选择

have_gdkpixbuf() { # python3-gi 与 librsvg 的 gdk-pixbuf SVG loader 都可用才成立
	local probe rc
	probe=$(mktemp --suffix=.png)
	python3 - "$HERE/uperfic-mpv-tiny.svg" "$probe" <<-'PY' >/dev/null 2>&1 || true
	import sys
	import gi
	gi.require_version('GdkPixbuf', '2.0')
	from gi.repository import GdkPixbuf
	pb = GdkPixbuf.Pixbuf.new_from_file_at_scale(sys.argv[1], 16, 16, True)
	pb.savev(sys.argv[2], 'png', [], [])
	PY
	rc=$?
	[[ -s $probe ]] || rc=1
	rm -f "$probe"
	return $rc
}

find_chrome() {
	if [[ -n ${CHROME_BIN:-} ]]; then echo "$CHROME_BIN"; return; fi
	local c
	for c in chromium chromium-browser google-chrome google-chrome-stable \
		"$HOME/.cache/ms-playwright"/chromium-*/chrome-linux64/chrome \
		"$HOME/.cache/ms-playwright"/chromium-*/chrome-linux/chrome; do
		[[ -x $c ]] && { echo "$c"; return; }
	done
	echo "找不到 Chrome/Chromium，可用 CHROME_BIN=/path/to/chrome 指定" >&2
	return 1
}

render_svg() { # $1=svg $2=输出 png $3=边长
	python3 - "$1" "$2" "$3" <<-'PY'
	import sys
	import gi
	gi.require_version('GdkPixbuf', '2.0')
	from gi.repository import GdkPixbuf
	src, dst, size = sys.argv[1], sys.argv[2], int(sys.argv[3])
	pb = GdkPixbuf.Pixbuf.new_from_file_at_scale(src, size, size, True)
	pb.savev(dst, 'png', [], [])
	PY
}

render_chrome() { # 回退方案：无头 Chrome 截图（完整支持 SVG 滤镜）
	local svg=$1 out=$2 size=$3 tmp
	tmp=$(mktemp -d)
	cp "$svg" "$tmp/icon.svg"
	cat >"$tmp/index.html" <<-'EOF'
	<!doctype html><html><head><meta charset="utf-8"><style>
	html,body{margin:0;padding:0;background:transparent;overflow:hidden}
	img{display:block;width:100vw;height:100vh}
	</style></head><body><img src="icon.svg"></body></html>
	EOF
	"$CHROME" --headless=new --disable-gpu --hide-scrollbars --no-sandbox \
		--force-device-scale-factor=1 --default-background-color=00000000 \
		--window-size="$size,$size" --screenshot="$out" "file://$tmp/index.html" >/dev/null 2>&1
	rm -rf "$tmp"
}

render() { # $1=svg $2=输出 png $3=边长
	if [[ $RENDERER == librsvg ]]; then render_svg "$1" "$2" "$3"; else render_chrome "$1" "$2" "$3"; fi
	[[ -s $2 ]] || { echo "渲染失败: $1 @ ${3}px" >&2; return 1; }
}

scale() { # $1=源 png $2=目标边长 $3=输出
	magick "$1" -filter Lanczos -resize "${2}x${2}" -depth 8 -strip \
		-define png:color-type=6 "$3"
}

variant_svg() { # $1=目标尺寸 → 该尺寸该用的 SVG（光学三档）
	if (($1 <= TINY_MAX)); then echo "$HERE/uperfic-mpv-tiny.svg"
	elif (($1 <= SMALL_MAX)); then echo "$HERE/uperfic-mpv-small.svg"
	else echo "$HERE/uperfic-mpv.svg"
	fi
}

# ---------------------------------------------------------------- 主流程

RENDERER=${RENDERER:-}              # 可用环境变量强制（librsvg|chrome），空=自动挑
if [[ $RENDERER != chrome ]] && have_gdkpixbuf; then
	RENDERER=librsvg
	echo "渲染器 : librsvg (python3-gi)"
else
	RENDERER=chrome
	CHROME=$(find_chrome)
	echo "渲染器 : 无头 Chrome ($CHROME)"
fi
echo "构建目录: $BUILD"
mkdir -p "$BUILD"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

for s in $SIZES; do
	svg=$(variant_svg "$s")
	for mult in 1 2; do
		px=$((s * mult))
		hi=$((px * SS))
		((hi > SS_MAX)) && hi=$SS_MAX
		name=${s}x${s}
		dir=$BUILD/$name                      # 目录名沿用 hicolor 的 48x48[ @2 ] 写法
		((mult == 2)) && dir=$BUILD/$name@2
		mkdir -p "$dir"
		render "$svg" "$TMP/$px.png" "$hi"
		scale "$TMP/$px.png" "$px" "$dir/uperfic-mpv.png"
		rm -f "$TMP/$px.png"
		printf '  %-10s %4dpx\n' "$name$([[ $mult == 2 ]] && echo '@2')" "$px"
	done
done

# uosc 启动页图：BGRA、通道顺序 B,G,R,A、无预乘、逐行自上而下
to_bgra() { # $1=源 png $2=输出 bgra $3=边长
	python3 - "$1" "$2" "$3" <<-'PY'
	import sys
	from PIL import Image
	src, dst, px = sys.argv[1], sys.argv[2], int(sys.argv[3])
	im = Image.open(src).convert('RGBA')
	if im.size != (px, px):
	    im = im.resize((px, px), Image.LANCZOS)
	r, g, b, a = im.split()                 # split() 返回 R,G,B,A
	open(dst, 'wb').write(Image.merge('RGBA', (b, g, r, a)).tobytes())   # 字节序 B,G,R,A
	PY
}

hi=$((BRANDING_PX * SS))
((hi > SS_MAX)) && hi=$SS_MAX
render "$HERE/uperfic-mpv.svg" "$TMP/branding.png" "$hi"
to_bgra "$TMP/branding.png" "$BUILD/default-icon.bgra" "$BRANDING_PX"

# 分级资产：每个尺寸都从该尺寸该用的光学版 SVG 独立超采样 → Lanczos 降采样。
# 1:1 绘制时边缘即 SVG 抗锯齿；档位与桌面图标同源（≤TINY_MAX 实色版、
# ≤SMALL_MAX 加粗小尺寸版、其余完整霓虹版），同一尺寸两边看到的才是同一个 logo。
mkdir -p "$BUILD/tiers"
for s in $BRANDING_TIERS; do
	svg=$(variant_svg "$s")
	hi=$((s * SS))
	((hi > SS_MAX)) && hi=$SS_MAX
	render "$svg" "$TMP/tier.png" "$hi"
	scale "$TMP/tier.png" "$s" "$TMP/tier-$s.png"
	to_bgra "$TMP/tier-$s.png" "$BUILD/tiers/icon-$s.bgra" "$s"
	rm -f "$TMP/tier.png" "$TMP/tier-$s.png"
done

# 资产清单：Lua 侧（script-modules/uperfic-branding.lua）只认这份文件，
# 不再硬编码档位/步进；改档位只需重跑本脚本。
tier_sizes_json=$(
	sep=
	for s in $BRANDING_TIERS; do
		printf '%s%s' "$sep" "$s"
		sep=', '
	done
)
first_tier=$(echo $BRANDING_TIERS | awk '{print $1}')
second_tier=$(echo $BRANDING_TIERS | awk '{print $2}')
tier_step=$(( ${second_tier:-$first_tier} - ${first_tier:-0} ))
[[ $tier_step -lt 0 ]] && tier_step=$(( -tier_step ))
cat >"$BUILD/manifest.json" <<-EOF
{
  "base": {"file": "default-icon.bgra", "size": $BRANDING_PX},
  "tiers": {"dir": "tiers", "step": $tier_step, "sizes": [$tier_sizes_json]},
  "optical": [
    {"max": $TINY_MAX, "svg": "uperfic-mpv-tiny.svg"},
    {"max": $SMALL_MAX, "svg": "uperfic-mpv-small.svg"},
    {"max": 0, "svg": "uperfic-mpv.svg"}
  ],
  "renderer": "$RENDERER",
  "supersample": $SS
}
EOF

echo "生成完成："
du -sh "$BUILD"/16x16 "$BUILD"/512x512@2 "$BUILD/default-icon.bgra" "$BUILD"/tiers 2>/dev/null | sed 's/^/  /'
echo "  清单      $BUILD/manifest.json"

if ((INSTALL)); then
	for s in $SIZES; do
		for dir in "${s}x${s}" "${s}x${s}@2"; do
			install -Dm644 "$BUILD/$dir/uperfic-mpv.png" "$ICON_THEME/$dir/apps/uperfic-mpv.png"
		done
	done
	install -Dm644 "$HERE/uperfic-mpv.svg" "$ICON_THEME/scalable/apps/uperfic-mpv.svg"
	install -Dm644 "$BUILD/default-icon.bgra" "$BRANDING"
	install -Dm644 "$BUILD/manifest.json" "$MPV_ROOT/script-assets/idle-branding/manifest.json"
	for f in "$BUILD"/tiers/*.bgra; do
		install -Dm644 "$f" "$MPV_ROOT/script-assets/idle-branding/tiers/$(basename "$f")"
	done
	if command -v gtk-update-icon-cache >/dev/null; then
		gtk-update-icon-cache -f -t "$ICON_THEME" >/dev/null 2>&1 || true
	fi
	echo "已安装到 $ICON_THEME、$MPV_ROOT/script-assets/idle-branding/{manifest.json,default-icon.bgra,tiers/}"
fi
