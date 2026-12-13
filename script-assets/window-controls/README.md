# Window-control icons

uosc 顶栏在窗口和全屏模式使用的 KDE Plasma 风格窗口按钮图标。

- `window-minimize.svg`、`window-maximize.svg`、`window-restore.svg`、
  `window-close.svg`、`view-restore.svg`：取自 KDE Breeze 图标主题
  （`breeze/actions/22`），仅作为图标源文件保存在配置目录内，运行时**不读取**
  `/usr/share/icons`，便于整体迁移。
- `icons.lua`：由上述 SVG 的 22×22 路径转换得到的 ASS 绘制数据。uosc 的
  `elements/TopBar.lua` 只读取这个本地文件；如果替换了 SVG，请同步更新它。
- 所有窗口图标（最小化、最大化、还原、退出全屏、关闭）都使用统一的
  `stroke_width`（22×22 视图单位）描边。修改这一个值即可整体调整图标粗细；
  `minimize` / `maximize` 也已从填充路径改为描边折线，因此同样受该值控制。

图标状态对应：

| 状态 | 图标 |
| --- | --- |
| 窗口模式 · 最小化 | `window-minimize`（向下 chevron） |
| 窗口模式 · 最大化 | `window-maximize`（向上 chevron） |
| 窗口模式 · 已最大化（还原） | `window-restore`（菱形） |
| 全屏 · 退出全屏 | `view-restore`（四角向内箭头 + 边框） |
| 全屏 · 最小化 | `window-minimize` |
| 关闭 | `window-close` |

## 许可

图标来自 KDE Breeze 图标主题，遵循 LGPL-3.0-or-later。SVG 版权归 KDE
Contributors 所有；本目录仅作配置随附资源使用。
