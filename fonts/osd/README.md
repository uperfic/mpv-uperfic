# fonts/osd —— uosc 图标字体（不入库）

本目录**不随仓库分发字体文件**：这些字体有自己的许可证（Material Icons Round 为
Apache-2.0，Material Design Iconic Font 为 SIL OFL-1.1），再分发需要附带许可条款，
所以改成首次使用时本地下载。

```bash
tools/fonts/fetch-osd-fonts.sh            # uosc 必需的两个：uosc_icons.otf / uosc_textures.ttf
tools/fonts/fetch-osd-fonts.sh --legacy   # 连带 Material 图标字体（自定义 OSD 图标时才要）
tools/fonts/fetch-osd-fonts.sh --check    # 检查是否齐
```

`mpv.d/osd.conf` 用 `osd-fonts-dir=~~/fonts/osd` 指向这里。

**不要在这里放中文字体**：libass 会为每个 `osd-overlay` 创建独立渲染器并把该目录里的
字体整份读入，中文 OSD 请走系统字体（Linux: Noto CJK / Windows: 微软雅黑）。
字幕字体放 `fonts/sub/`（同样被 `.gitignore` 忽略），详见仓库 README 的「字体」一节。
