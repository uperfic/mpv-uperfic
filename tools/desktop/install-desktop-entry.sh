#!/usr/bin/env bash
# 由 tools/desktop/mpv.desktop.in 生成并安装启动器入口（~/.local/share/applications）。
#
# 入口只做三件事：找到 mpv 可执行文件、把它的目录放进 Exec 的 PATH、指向
# hicolor 里的 uperfic-mpv 图标（由 tools/icons/render-icons.sh --install 安装）。
# 启动页本身由 mpv 侧的 uosc + idle_branding_image 绘制，与本文件无关；这里
# 只保证「点图标 → 正确的二进制 + 正确的图标 + 正确的窗口归类」。
#
# 用法：
#   tools/desktop/install-desktop-entry.sh                # 自动找 mpv 并安装
#   tools/desktop/install-desktop-entry.sh --dry-run      # 只打印生成的 .desktop
#   tools/desktop/install-desktop-entry.sh --mpv-bin /path/to/mpv
#   MPV_BIN=/path/to/mpv tools/desktop/install-desktop-entry.sh
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TEMPLATE=$HERE/mpv.desktop.in
DATA_HOME=${XDG_DATA_HOME:-$HOME/.local/share}
TARGET_DIR=$DATA_HOME/applications
TARGET=$TARGET_DIR/mpv.desktop
MPV_BIN=${MPV_BIN:-}

usage() { sed -n '2,15p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

DRY_RUN=0
while (($#)); do
	case $1 in
	--dry-run) DRY_RUN=1 ;;
	--mpv-bin) MPV_BIN=${2:?--mpv-bin 需要路径}; shift ;;
	-h|--help) usage 0 ;;
	*) echo "未知参数: $1" >&2; usage 1 ;;
	esac
	shift
done

if [[ -z $MPV_BIN ]]; then
	for candidate in "$HOME/App/mpv/bin/mpv" "$(command -v mpv || true)"; do
		if [[ -n $candidate && -x $candidate ]]; then MPV_BIN=$candidate; break; fi
	done
fi
[[ -n $MPV_BIN && -x $MPV_BIN ]] || { echo "找不到可执行的 mpv，请用 --mpv-bin 指定" >&2; exit 1; }
MPV_BIN=$(readlink -f "$MPV_BIN")
MPV_DIR=$(dirname "$MPV_BIN")
EXEC="/usr/bin/env PATH=$MPV_DIR:/usr/local/bin:/usr/bin:/bin $MPV_BIN"

tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT
sed -e "s|@EXEC@|$EXEC|" -e "s|@MPV_BIN@|$MPV_BIN|" "$TEMPLATE" >"$tmp"

if ((DRY_RUN)); then
	cat "$tmp"
	exit 0
fi

mkdir -p "$TARGET_DIR"
if [[ -f $TARGET ]] && ! cmp -s "$tmp" "$TARGET"; then
	echo "将更新 $TARGET："
	diff -u "$TARGET" "$tmp" | sed 's/^/  /' || true
fi
install -Dm644 "$tmp" "$TARGET"

if command -v desktop-file-validate >/dev/null; then
	desktop-file-validate "$TARGET" || exit 1
fi
if command -v update-desktop-database >/dev/null; then
	update-desktop-database "$TARGET_DIR" >/dev/null 2>&1 || true
fi

echo "已安装: $TARGET"
echo "  可执行: $MPV_BIN"
echo "  图标  : uperfic-mpv（缺图标请跑 tools/icons/render-icons.sh --install）"
