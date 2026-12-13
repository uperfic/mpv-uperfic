# mpv-Uperfic 平台切换（Windows / PowerShell 版，与 switch.py 等价）
# 用法（仓库根即 %APPDATA%\mpv 或便携版 portable_config）：
#   powershell -File .\tools\platform\switch.ps1 -Platform windows
#   powershell -File .\tools\platform\switch.ps1 -Check
#   powershell -File .\tools\platform\switch.ps1 -Platform linux -DryRun
[CmdletBinding()]
param(
    [ValidateSet("linux", "windows")]
    [string]$Platform = "",
    [switch]$Check,
    [switch]$DryRun
)

$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$PlatformDir = Join-Path $Root "mpv.d\platform"
$Current = Join-Path $PlatformDir "current.conf"

function Get-CurrentPlatform {
    if (-not (Test-Path $Current)) { return $null }
    $text = Get-Content $Current -Raw
    if ($text -match "(?m)^\s*#\s*platform\s*=\s*(\S+)") { return $Matches[1] }
    if ($text -match "platform/(linux|windows)\.conf") { return $Matches[1] }
    return $null
}

function Get-HostPlatform {
    if ($PSVersionTable.PSEdition -eq "Desktop" -or $env:OS -eq "Windows_NT") { return "windows" }
    return "linux"
}

function Write-PlatformFile([string]$name) {
    $fragment = Join-Path $PlatformDir "$name.conf"
    if (-not (Test-Path $fragment)) { throw "缺少 fragment: $fragment" }
    return @"
# 由 tools/platform/switch.ps1 生成；切换平台请改这里，不要手改 mpv.conf
# platform=$name
include=~~/mpv.d/platform/$name.conf
"@
}

$host_platform = Get-HostPlatform
$current = Get-CurrentPlatform

if ($Check -or -not $Platform) {
    $shown = if ($current) { $current } else { "(未设置)" }
    Write-Host "当前平台：$host_platform"
    Write-Host "current.conf：$shown"
    if ($current -ne $host_platform) {
        Write-Host "不一致：运行 `switch.ps1 -Platform $host_platform` 修正" -ForegroundColor Yellow
        exit 1
    }
    exit 0
}

$content = Write-PlatformFile $Platform
if ($DryRun) {
    Write-Host "== 预览 $Current =="
    Write-Host $content
    exit 0
}

Set-Content -Path $Current -Value $content -Encoding UTF8 -NoNewline
Write-Host "已切换 current.conf -> $Platform" -ForegroundColor Green
Write-Host "mpv 需要重启（gpu-api/gpu-context 不能在运行时更改）"
