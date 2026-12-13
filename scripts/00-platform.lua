-- 平台探测与自检：所有脚本里都能通过 user-data/uperfic/platform 读到当前平台。
--
-- 这个脚本必须最早加载（00- 前缀），因为它发布的 user-data 会被后续脚本读取；
-- 它同时是「平台分层配置」的安全网：如果 mpv.d/platform/current.conf 指向了错误
-- 平台（例如把 Linux 配置整体拷到 Windows），这里会告警并就地纠正运行期选项，
-- 避免出现「没有声音、没有 IPC」这类静默降级。
--
-- 安装期仍应运行 tools/platform/switch.py --write，这里只是兜底。
local mp = require 'mp'

local root = mp.command_native({ 'expand-path', '~~/' }):gsub('/+$', '')
local platform = dofile(root .. '/script-modules/uperfic-platform.lua')

platform.publish()

-- ── current.conf 一致性检查 ─────────────────────────────────────────────────
local function declared_platform()
    local path = mp.command_native({ 'expand-path', '~~/mpv.d/platform/current.conf' })
    local file = io.open(path, 'r')
    if not file then return nil, 'missing' end
    local declared
    for line in file:lines() do
        local value = line:match('^%s*#%s*platform=%s*(%S+)')
        if value then declared = value:lower() break end
    end
    file:close()
    return declared, 'ok'
end

-- 只在「平台不一致」时生效；不要在这里重复各平台的正价，正确来源是
-- mpv.d/platform/<平台>.conf，本表是它的最小可运行子集。
local SAFE_OVERRIDES = {
    linux = {
        ['ao'] = 'pipewire,pulse,alsa',
        ['audio-exclusive'] = 'no',
        ['audio-file-paths'] = 'audio:audios:audio 5.1:audios 5.1:audio 7.1:audios 7.1:音轨',
        ['sub-file-paths'] = 'sub:subs:subtitles:字幕',
        ['sub-font-provider'] = 'fontconfig',
        ['osd-font-provider'] = 'auto',
        ['input-ipc-server'] = '/tmp/mpvsocket',
        ['force-window'] = 'yes',
        ['geometry'] = '1920x1080+50%+50%',
    },
    windows = {
        ['ao'] = 'wasapi',
        ['audio-exclusive'] = 'no',
        ['audio-file-paths'] = 'audio;audios;audio 5.1;audios 5.1;audio 7.1;audios 7.1;音轨',
        ['sub-file-paths'] = 'sub;subs;subtitles;字幕',
        ['sub-font-provider'] = 'auto',
        ['osd-font-provider'] = 'auto',
        ['input-ipc-server'] = '\\\\.\\pipe\\mpvsocket',
        ['force-window'] = platform.is_windows and 'no' or 'yes',
        ['geometry'] = platform.is_windows and '1920x1080' or '1920x1080+50%+50%',
    },
}

local declared, state = declared_platform()
if state == 'missing' then
    mp.msg.warn('platform: mpv.d/platform/current.conf 缺失，运行时按 ' .. platform.name .. ' 兜底；请运行 tools/platform/switch.py --write')
elseif declared ~= platform.name then
    mp.msg.error(('platform: current.conf 指向 %s，但当前是 %s；请运行 tools/platform/switch.py --write')
        :format(tostring(declared), platform.name))
    local overrides = SAFE_OVERRIDES[platform.name] or {}
    local applied = {}
    for name, value in pairs(overrides) do
        local ok = pcall(mp.set_property, name, value)
        if ok then applied[#applied + 1] = name end
    end
    table.sort(applied)
    mp.msg.warn('platform: 已就地纠正 ' .. table.concat(applied, ', '))
    -- gpu-api 不在兜底范围内：它必须在创建 VO 之前定死，改选项会触发重建；
    -- 交回安装期脚本处理，这里只提示。
    if platform.is_windows then
        mp.msg.error('platform: gpu-api 需为 d3d11（Windows），请运行 tools/platform/switch.py --write 后重启 mpv')
    end
    mp.osd_message('平台配置不一致：已临时纠正 ' .. platform.name .. ' 选项，建议运行 switch.py', 6)
end

mp.msg.info(('platform: %s (fontconfig=%s, kde=%s, wayland=%s, python=%s)')
    :format(platform.name, tostring(platform.caps.fontconfig), tostring(platform.caps.kde),
        tostring(platform.caps.wayland), tostring(platform.has_python())))
