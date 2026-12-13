# bin/

随配置分发的本地工具目录（可选）。`uperfic-platform.lua` 的 `platform.find(name)`
解析顺序是：**脚本/配置里的显式路径 → 本目录 → PATH**，所以把 `alass`、
`ffsubsync`、`yt-dlp` 之类放到这里，脚本不用改配置就能找到。

- Linux：放可执行文件本身（`alass`、`ffsubsync`），需要 `chmod +x`。
- Windows：放 `alass.exe`、`yt-dlp.exe` 等；查找时会依次尝试
  `.exe`、`.cmd`、`.bat`、`.com`。
- 二进制不入版本库（体积大、平台相关）；只保留本说明。
