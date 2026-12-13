# 需要 PowerShell 7+（Windows 10/11 自带 5.1 也可，但 7 的 Start-Process 行为更稳）
# 用法（在配置仓库根目录执行，需先 git clone 到 %APPDATA%\mpv）：
#   powershell -ExecutionPolicy Bypass -File .\tools\platform\smoke.ps1
#   powershell -ExecutionPolicy Bypass -File .\tools\platform\smoke.ps1 -Mpv "C:\Program Files\mpv\mpv.exe"
<#
.SYNOPSIS
    mpv-Uperfic 的 Windows 冒烟：平台探测、配置解析、IPC、Lua 脚本加载、日志错误扫描。

.DESCRIPTION
    只读操作为主：会在 %TEMP% 里生成临时测试素材与日志，不碰用户状态目录。
    任一项失败则退出码为 1，便于接 CI（runner: windows-latest）。
#>
[CmdletBinding()]
param(
    [string]$Mpv = "",
    [int]$IdleSeconds = 8,
    [switch]$KeepTemp
)

$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)   # tools\platform -> 仓库根
$Script:Failures = 0
$Script:Checks = 0

function Test-Step([string]$Name, [scriptblock]$Body) {
    $Script:Checks++
    try {
        $result = & $Body
        if ($result -eq $false) { throw "返回 false" }
        Write-Host ("  [ok]   {0}" -f $Name) -ForegroundColor DarkGreen
        return $true
    } catch {
        $Script:Failures++
        Write-Host ("  [FAIL] {0}: {1}" -f $Name, $_.Exception.Message) -ForegroundColor Red
        return $false
    }
}

function Find-Mpv {
    if ($Mpv -and (Test-Path $Mpv)) { return (Resolve-Path $Mpv).Path }
    foreach ($candidate in @(
            (Join-Path $Root "bin\mpv.exe"),
            (Join-Path $env:LOCALAPPDATA "mpv\mpv.exe"),
            (Join-Path $env:ProgramFiles "mpv\mpv.exe"),
            "mpv.exe"
        )) {
        if (Test-Path $candidate) { return (Resolve-Path $candidate).Path }
        $cmd = Get-Command $candidate -ErrorAction SilentlyContinue
        if ($cmd) { return $cmd.Source }
    }
    throw "找不到 mpv.exe：用 -Mpv 指定路径"
}

Write-Host "== mpv-Uperfic Windows 冒烟 ==" -ForegroundColor Cyan
Write-Host "仓库：$Root"

# 1. mpv 二进制
$MpvBin = $null
[void](Test-Step "定位 mpv.exe" { $script:MpvBin = Find-Mpv; Write-Host "         $script:MpvBin"; $true })
if (-not $MpvBin) { Write-Host "无法继续" -ForegroundColor Red; exit 1 }
[void](Test-Step "mpv 版本可执行" {
    $v = & $MpvBin --version 2>&1 | Select-Object -First 1
    Write-Host "         $v"
    $v -match "mpv"
})

$Temp = Join-Path $env:TEMP ("uperfic-smoke-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
New-Item -ItemType Directory -Path $Temp | Out-Null
$Log = Join-Path $Temp "smoke.log"
$Pipe = "\\.\pipe\uperfic-smoke-" + [guid]::NewGuid().ToString("N").Substring(0, 6)

try {
    # 2. switch/current.conf 与当前平台一致
    [void](Test-Step "current.conf 指向 windows" {
        $current = Join-Path $Root "mpv.d\platform\current.conf"
        if (-not (Test-Path $current)) { throw "current.conf 缺失（运行 python tools\platform\switch.py --platform windows）" }
        (Get-Content $current -Raw) -match "platform=windows"
    })

    # 3. 配置解析：没有语法/未知选项错误
    [void](Test-Step "配置解析（d3d11 后端）" {
        $out = & $MpvBin "--config-dir=$Root" "--vo=gpu" "--gpu-api=d3d11" "--gpu-context=d3d11" `
            "--ao=null" "--idle=no" "--msg-level=all=warn" 2>&1
        $bad = $out | Where-Object { $_ -match "(Error parsing|setting option .* failed|isn't supported|unknown option)" }
        if ($bad) { throw ($bad -join " / ") }
        $true
    })

    # 4. 命名管道 IPC
    $proc = Start-Process -FilePath $MpvBin -PassThru -NoNewWindow -ArgumentList @(
        "--config-dir=$Root", "--idle=yes", "--vo=null", "--ao=null",
        "--input-ipc-server=$Pipe", "--msg-level=all=error"
    )
    if (-not $proc) { throw "mpv 启动失败" }
    [void](Test-Step "IPC 命名管道可连接" {
        $deadline = (Get-Date).AddSeconds(15)
        while ((Get-Date) -lt $deadline) {
            try {
                $client = New-Object System.IO.Pipes.NamedPipeClientStream(".", $Pipe.Substring(9), [System.IO.Pipes.PipeDirection]::InOut)
                $client.Connect(800)
                $writer = New-Object System.IO.StreamWriter($client)
                $writer.WriteLine('{"command":["get_property","mpv-version"]}')
                $writer.Flush()
                $reader = New-Object System.IO.StreamReader($client)
                $line = $reader.ReadLine()
                $client.Dispose()
                if ($line) { Write-Host "         $line"; return $true }
            } catch { Start-Sleep -Milliseconds 400 }
        }
        throw "15s 内未连上 $Pipe"
    })
    if ($proc) { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue }

    # 5. Lua 脚本加载：空闲启动后扫日志
    [void](Test-Step "空闲启动无 Lua 错误（${IdleSeconds}s）" {
        $p = Start-Process -FilePath $MpvBin -PassThru -NoNewWindow -RedirectStandardError $Log -ArgumentList @(
            "--config-dir=$Root", "--idle=yes", "--force-window=immediate",
            "--vo=gpu", "--gpu-api=d3d11", "--gpu-context=d3d11", "--ao=null",
            "--msg-level=all=info"
        )
        Start-Sleep -Seconds $IdleSeconds
        if (-not $p.HasExited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue; Start-Sleep -Milliseconds 500 }
        $bad = Get-Content $Log -ErrorAction SilentlyContinue |
            Where-Object { $_ -match "\[e\]|\[f\]|Lua error|attempt to" }
        if ($bad) { throw (($bad | Select-Object -First 5) -join " / ") }
        $true
    })

    # 6. 平台探测发布的属性（关键值来自 00-platform.lua）
    [void](Test-Step "00-platform.lua 探测" {
        $probe = Join-Path $Temp "probe.lua"
        $outFile = Join-Path $Temp "probe-out.txt"
        $env:UPERFIC_PROBE_OUT = $outFile
        @'
local mp = require 'mp'
local out = os.getenv('UPERFIC_PROBE_OUT')
local f = io.open(out, 'w')
f:write(tostring(mp.get_property('user-data/uperfic/platform')) .. '\n')
f:write(tostring(mp.get_property('user-data/uperfic/platform/caps/python')) .. '\n')
f:close()
'@ | Set-Content -Encoding UTF8 $probe
        $p = Start-Process -FilePath $MpvBin -PassThru -NoNewWindow -ArgumentList @(
            "--config-dir=$Root", "--idle=yes", "--vo=null", "--ao=null",
            "--script=$probe", "--msg-level=all=error"
        )
        Start-Sleep -Seconds 4
        if (-not $p.HasExited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
        (Get-Content $outFile -ErrorAction SilentlyContinue) -contains "windows"
    })
} finally {
    if (-not $KeepTemp) { Remove-Item -Recurse -Force $Temp -ErrorAction SilentlyContinue }
    else { Write-Host "临时文件保留：$Temp" }
}

Write-Host ""
if ($Script:Failures -eq 0) {
    Write-Host ("全部通过（{0} 项）" -f $Script:Checks) -ForegroundColor Green
    exit 0
}
Write-Host ("失败 {0}/{1} 项" -f $Script:Failures, $Script:Checks) -ForegroundColor Red
exit 1
