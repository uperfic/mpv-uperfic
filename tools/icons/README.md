# tools/icons — mpv-Uperfic 图标管线

桌面/任务栏图标 `uperfic-mpv` 与 uosc 启动页图（`script-assets/idle-branding/default-icon.bgra`
与 `script-assets/idle-branding/tiers/icon-<边长>.bgra`）都由本目录的 SVG 生成，不要手工改 PNG/BGRA。

## 文件

| 文件 | 用途 |
| --- | --- |
| `uperfic-mpv.svg` | 完整霓虹版：`≥128px` 与 `hicolor/scalable/` 使用 |
| `uperfic-mpv-small.svg` | 32–96px 光学版：描边加粗到 34，去掉亚像素 RGB 虚影、外发光、HUD 网格与扫描线 |
| `uperfic-mpv-tiny.svg` | ≤24px：实色 `#ff3444` 描边 56，保证 1px 左右仍看得见边框 |
| `render-icons.sh` | 渲染 + 安装脚本（含 `manifest.json`） |

## 重新生成

```bash
tools/icons/render-icons.sh              # 仅生成到 /tmp/uperfic-icon-build，先看效果
tools/icons/render-icons.sh --install    # 装进 ~/.local/share/icons/hicolor 并刷新缓存
```

- 尺寸档：`16 22 24 32 36 48 64 72 96 128 192 256 512`，每档含 `@2` 变体。
- 渲染器：优先 **librsvg**（`librsvg2-common` 提供的 gdk-pixbuf SVG loader + `python3-gi`，
  不需要 `rsvg-convert` 或 `librsvg2-bin`）；没有 python3-gi 时回退无头 Chrome
  （`CHROME_BIN` 覆盖，默认自动找 playwright 的 chromium），两套渲染实测 RMSE 0.6%。
- 流程：每个尺寸按 `目标 × SS`（默认 4 倍，上限 4096）栅格化，再 `magick -filter Lanczos`
  降采样 —— 逐尺寸渲染比“一张 4096 缩到所有档”快 7 倍（51s → 7s）。
- **不要用 `magick foo.svg bar.png`**：magick 走 SVG delegate，本机没装 `rsvg-convert`
  时退回内置 MSVG 渲染器，它不支持 `mask`/渐变/`filter`，渲出来的图是错的（旧图标的锯齿
  就是这么来的）；即便有 delegate，尺寸也由 `-density`（默认 72dpi）决定，极易算错。

## 启动页图为什么要分级

mpv 的 overlay 位图（`overlay-add`）缩放只有 2×2 双线性采样、不生成 mipmap，512px 资产
缩到实际绘制的 ~56–256px 时圆角/霓虹描边的 1px 抗锯齿会被采成台阶。所以除 512px 的
`default-icon.bgra`（回退用）外，还按 `BRANDING_TIERS`（默认 `seq 56 8 256`）逐尺寸生成
`tiers/icon-<边长>.bgra`；`scripts/idle-branding-image.lua` 按目标尺寸四舍五入到 8px 网格，
挑最接近的一张**按 1:1 绘制**（`dw == w`），只有目标超范围或分级缺失时才缩放 512px 那张。
每档分级图同样按尺寸挑 SVG 变体：`≤SMALL_MAX`（96）用 `uperfic-mpv-small.svg`、`≥128` 用完整霓虹版，
和桌面图标同一尺寸是同一个 logo。档位不再写死在 Lua 里——脚本同时产出
`script-assets/idle-branding/manifest.json`（`base` / `tiers{dir,step,sizes}` / `optical{max,svg}` /
`renderer` / `supersample`），`script-modules/uperfic-branding.lua` 读清单做「最近一档」匹配。
改档位只改本脚本的 `BRANDING_TIERS` 再跑 `--install`。

## 生效

```bash
kbuildsycoca6 --noincremental
gtk-update-icon-cache -f -t ~/.local/share/icons/hicolor   # 脚本已带
# 仍显示旧图标时重启 plasmashell
kquitapp6 plasmashell && kstart plasmashell
```

uosc 启动页图在 mpv 启动时读取，改完重启 mpv 即可。`--install` 会把 512px 的
`default-icon.bgra` 与 `tiers/*.bgra` 一起同步到 `script-assets/idle-branding/`。
