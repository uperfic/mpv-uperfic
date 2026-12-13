local i18n = dofile(require("mp").command_native({"expand-path", "~~/script-modules/uperfic-i18n.lua"}))
-- mpv-Uperfic Atmos experiment status bridge.
-- This script stays dormant during normal Yaoplayer.exe launches. The dedicated
-- Yaoplayer-Atmos.exe launcher opts in through:
--   --script-opts-append=uperfic_atmos_mode-enabled=yes

local mp = require 'mp'
local msg = require 'mp.msg'
local options = require 'mp.options'

local o = {
    enabled = false,
}
options.read_options(o, 'uperfic_atmos_mode')

if not o.enabled then
    return
end

local supported_codecs = {
    ac3 = true,
    eac3 = true,
    truehd = true,
    mlp = true,
    dts = true,
}

-- ad_orender is an mpv audio-decoder family and is not exposed through the
-- decoder-list property. Its private options are present only in the patched
-- player, so option-info is the reliable process-level capability check.
local orender_available =
    mp.get_property_native('option-info/ad-orender-bridge-path') ~= nil

if not orender_available then
    msg.error('Atmos 启动器请求了实验模式，但 ad_orender 不可用')
    return
end

local fallback_reason = nil
local overlay_enabled = false

local function publish_overlay_status()
    mp.set_property(
        'user-data/uperfic/atmos-overlay',
        overlay_enabled and 'yes' or 'no'
    )
end

local function toggle_overlay(show_status)
    overlay_enabled = not overlay_enabled
    mp.commandv('script-message', 'omniphony-overlay', 'toggle')
    publish_overlay_status()
    if show_status then
        mp.osd_message(
            i18n.t('声场对象视图：') .. (overlay_enabled and i18n.t('开') or i18n.t('关'))
        )
    end
end

local function selected_audio_track()
    for _, track in ipairs(mp.get_property_native('track-list') or {}) do
        if track.type == 'audio' and track.selected then
            return track
        end
    end
end

local function publish_status()
    local track = selected_audio_track()
    local label = '等待片源'
    local detail = '实验播放器已进入'

    if fallback_reason then
        label = '原生回退'
        detail = fallback_reason
    elseif track then
        local codec = tostring(track.codec or ''):lower()
        local profile = tostring(track['codec-profile'] or track['codec-desc'] or '')
        local profile_lower = profile:lower()
        if profile_lower:find('atmos', 1, true) or profile_lower:find('dts:x', 1, true) then
            label = '对象音频已识别'
            detail = profile
        elseif supported_codecs[codec] then
            label = '实验解码运行中'
            detail = profile ~= '' and profile or codec:upper()
        else
            label = '原生解码'
            detail = profile ~= '' and profile or (codec ~= '' and codec:upper() or '普通音轨')
        end
    end

    mp.set_property('user-data/uperfic/atmos-mode', 'yes')
    mp.set_property('user-data/uperfic/atmos-status-label', label)
    mp.set_property('user-data/uperfic/atmos-status-detail', detail)
end

local function on_log_message(event)
    local text = tostring(event.text or '')
    local lower = text:lower()
    if lower:find('decoding natively', 1, true)
        or lower:find('liborender unavailable', 1, true)
        or lower:find('orender_create failed', 1, true)
        or lower:find('renderer reported no output layout', 1, true)
    then
        fallback_reason = '实验组件不可用，已交回 mpv 原生解码'
        publish_status()
    end
end

mp.enable_messages('warn')
mp.register_event('log-message', on_log_message)
mp.register_event('start-file', function()
    fallback_reason = nil
    publish_status()
end)
mp.register_event('file-loaded', function()
    publish_status()
    mp.add_timeout(1.0, publish_status)
    mp.add_timeout(3.0, publish_status)
end)
mp.observe_property('track-list', 'native', publish_status)

-- The patched player starts its object visualization enabled. Disable it after
-- built-in clients initialize so normal viewing is unobstructed. It remains
-- available from the Atmos details menu for users who need live diagnostics.
mp.add_timeout(0, function()
    mp.commandv('script-message', 'omniphony-overlay', 'toggle')
    publish_overlay_status()
end)

mp.register_script_message('toggle-overlay', function()
    toggle_overlay(true)
end)

mp.register_script_message('open-components', function()
    local path = mp.command_native({'expand-path', '~~/experimental/omniphony'})
    local opener = package.config:sub(1, 1) == '\\' and 'explorer.exe' or 'xdg-open'
    mp.command_native_async({
        name = 'subprocess',
        playback_only = false,
        args = {opener, path},
    }, function(success, result, error)
        if not success then
            msg.error('无法打开 Atmos 组件目录：'
                .. tostring(error or (result and result.stderr) or '未知错误'))
        end
    end)
end)

publish_status()
