local i18n = dofile(require("mp").command_native({"expand-path", "~~/script-modules/uperfic-i18n.lua"}))
local mp = require 'mp'
local msg = require 'mp.msg'
local options = require 'mp.options'
-- 窗口可见性：Wayland 下 window-minimized 不会变 true，只能靠“VO 是否还在
-- 提交新帧”判断；恢复时合成器会重新激活窗口，用 focused 作反向信号。
local presentation = dofile(mp.command_native({"expand-path", "~~/script-modules/presentation-watch.lua"}))
local persistence = dofile(mp.command_native({"expand-path", "~~/script-modules/uperfic-persistence.lua"}))
persistence.set_lock_root(mp.command_native({"expand-path", "~~/state/locks"}))

local o = {
    pause_on_minimize = true,
    audio_only_on_minimize = false,
    minimize_delay = 0.2,
    resume_delay = 0.5,
}
options.read_options(o, 'minimize_pause_resume')

local config_path = mp.command_native({
    'expand-path',
    '~~/script-opts/minimize_pause_resume.conf',
})

local resume_timer = nil
local minimize_timer = nil
local paused_by_minimize = false
local audio_only_vid = nil
local hidden = false

local function normalize_bool(value)
    if value == true then return true end
    value = tostring(value or ''):lower()
    return value == 'yes' or value == 'true' or value == '1' or value == 'on'
end

local function normalize_number(value, default)
    value = tonumber(value)
    if not value or value < 0 then return default end
    return value
end

o.pause_on_minimize = normalize_bool(o.pause_on_minimize)
o.audio_only_on_minimize = normalize_bool(o.audio_only_on_minimize)
o.minimize_delay = normalize_number(o.minimize_delay, 0.2)
o.resume_delay = normalize_number(o.resume_delay, 0.5)

local function publish_state()
    mp.set_property('user-data/minimize-pause-resume/pause-on-minimize', o.pause_on_minimize and 'yes' or 'no')
    mp.set_property('user-data/minimize-pause-resume/audio-only', o.audio_only_on_minimize and 'yes' or 'no')
    mp.set_property('user-data/minimize-pause-resume/label', o.pause_on_minimize and '已开启' or '已关闭')
    mp.set_property('user-data/minimize-pause-resume/detail', o.pause_on_minimize and '最小化后暂停播放' or '最小化后继续播放')
    mp.set_property('user-data/minimize-pause-resume/audio-only-detail',
        o.audio_only_on_minimize and '最小化后仅播放音频' or '最小化后保持画面')
end

local function persist_config()
    if not config_path then return false end
    local content =
        '# Minimize pause/resume\n'
            .. '# yes: pause video when the window is minimized, resume after restore.\n'
            .. '# no: keep video playing when the window is minimized.\n'
            .. string.format('pause_on_minimize=%s\n', o.pause_on_minimize and 'yes' or 'no')
            .. '# yes: drop the video track while minimized so audio keeps playing.\n'
            .. string.format('audio_only_on_minimize=%s\n\n', o.audio_only_on_minimize and 'yes' or 'no')
            .. '# Delay values are in seconds. Usually no need to change them.\n'
            .. string.format('minimize_delay=%s\n', o.minimize_delay)
            .. string.format('resume_delay=%s\n', o.resume_delay)
    local ok, err = persistence.update(config_path, function() return content end)
    if not ok then msg.error('Failed to save minimize pause config: ' .. tostring(err)) end
    return ok and true or false
end

-- vid ownership: chapterskip and minimize both detach the video track. Only the
-- script that actually owns the detach may restore it.
local function vid_owner()
    -- user-data strings come back with surrounding quotes through get_property;
    -- read natively and strip any that slip through.
    local owner = mp.get_property_native('user-data/uperfic/vid-owner')
    if owner == nil then return nil end
    owner = tostring(owner):gsub('^"(.*)"$', '%1')
    if owner == '' then return nil end
    return owner
end

local function set_vid_owner(owner)
    mp.set_property('user-data/uperfic/vid-owner', owner or '')
end

local function has_real_video()
    local vid = mp.get_property_native('vid')
    if not vid or vid == 'no' then return false end
    local track = mp.get_property_native('current-tracks/video')
    return not (track and track.albumart)
end

local function cancel_resume_timer()
    if resume_timer then
        resume_timer:kill()
        resume_timer = nil
    end
end

local function cancel_minimize_timer()
    if minimize_timer then
        minimize_timer:kill()
        minimize_timer = nil
    end
end

local function set_pause_on_minimize(value, show_osd)
    o.pause_on_minimize = normalize_bool(value)

    if not o.pause_on_minimize and paused_by_minimize then
        cancel_resume_timer()
        paused_by_minimize = false
        if mp.get_property_native('pause') then
            mp.set_property_native('pause', false)
        end
    end

    persist_config()
    publish_state()

    if show_osd then
        mp.osd_message(o.pause_on_minimize and i18n.t('最小化自动暂停：开') or i18n.t('最小化自动暂停：关'), 2.2)
    end
end

local function restore_audio_only_video(fallback_auto)
    if not audio_only_vid then return end
    local vid = audio_only_vid
    audio_only_vid = nil
    local owner = vid_owner()
    if owner and owner ~= 'minimize' then
        -- Another script owns the detach now; leave it alone.
        return
    end
    set_vid_owner(nil)
    local current = mp.get_property_native('vid')
    if current == 'no' or not current then
        mp.set_property_native('vid', fallback_auto and 'auto' or vid)
    end
end

local function set_audio_only(value, show_osd)
    o.audio_only_on_minimize = normalize_bool(value)
    if not o.audio_only_on_minimize then restore_audio_only_video() end
    persist_config()
    publish_state()
    if show_osd then
        mp.osd_message(o.audio_only_on_minimize and i18n.t('最小化播放音频：开') or i18n.t('最小化播放音频：关'), 2.2)
    end
end

mp.register_script_message('set', function(value)
    set_pause_on_minimize(value, true)
end)

mp.register_script_message('toggle', function()
    set_pause_on_minimize(not o.pause_on_minimize, true)
end)

mp.register_script_message('set-audio-only', function(value)
    set_audio_only(value, true)
end)

mp.register_script_message('toggle-audio-only', function()
    set_audio_only(not o.audio_only_on_minimize, true)
end)

local function apply_hidden()
    -- 暂停时不动视频轨：窗口仍是可见的，只是播放器本就不出帧（可见性判定已
    -- 把暂停排除在外，这里是第二道防线）。
    if o.audio_only_on_minimize and has_real_video()
        and not mp.get_property_native('pause') then
        if not audio_only_vid then
            audio_only_vid = mp.get_property_native('vid')
            set_vid_owner('minimize')
            mp.set_property_native('vid', 'no')
        end
        paused_by_minimize = false
        return
    end
    local music_bypass = mp.get_property_native('user-data/music-mode/minimize-bypass') == 'yes'
    -- Never clear an existing ownership flag: a restore is still pending
    -- (resume_delay) and the window was minimized again. Recomputing it from
    -- `pause` here would strand the player paused forever.
    if not paused_by_minimize then
        paused_by_minimize = o.pause_on_minimize
            and has_real_video()
            and not music_bypass
            and not mp.get_property_native('pause')
    end
    if paused_by_minimize then
        mp.set_property_native('pause', true)
    end
end

local function apply_visible()
    restore_audio_only_video()
    if paused_by_minimize then
        cancel_resume_timer()
        resume_timer = mp.add_timeout(o.resume_delay, function()
            resume_timer = nil
            if paused_by_minimize then mp.set_property_native('pause', false) end
            paused_by_minimize = false
        end)
    end
end

local function mark_hidden()
    if hidden then return end
    hidden = true
    cancel_resume_timer()
    cancel_minimize_timer()
    minimize_timer = mp.add_timeout(o.minimize_delay, function()
        minimize_timer = nil
        if hidden then apply_hidden() end
    end)
end

local function mark_visible()
    if not hidden then return end
    hidden = false
    cancel_minimize_timer()
    apply_visible()
end

-- uosc 顶栏最小化按钮与 `b` 键的显式最小化意图：先挂起（关闭弹幕/仅音频/暂停
-- 都按隐藏处理），不依赖 window-minimized 或 vo-passes 的滞后推断。
-- 真正的窗口最小化仍由调用方紧随其后执行；还原无法由 uosc 产生事件（窗口已
-- 隐藏），继续由 focused / window-minimized=false 驱动。
mp.register_script_message('ui-minimize', function()
    mark_hidden()
end)

presentation.start(function(presenting)
    if presenting == false then mark_hidden() elseif presenting == true then mark_visible() end
end)

mp.observe_property('window-minimized', 'bool', function(_, minimized)
    -- X11 / Windows 实时可用；Wayland 上只有恢复激活时才会写 false。
    if minimized then mark_hidden() elseif minimized == false then mark_visible() end
end)

mp.observe_property('focused', 'bool', function(_, focused)
    -- 取消最小化时合成器会重新激活窗口；仅播放音频（vid=no）时 VO 不出帧，
    -- 这是唯一可用的恢复信号。
    if focused == true then mark_visible() end
end)

-- 保险丝：窗口仍然可见（不在 hidden 状态）却还挂着“仅音频”，说明判定误触发，
-- 手动恢复画面，避免暂停/切轨后留下永久无视频的会话。
mp.observe_property('pause', 'bool', function(_, paused)
    if paused then return end
    if audio_only_vid and not hidden then restore_audio_only_video() end
end)

mp.register_event('file-loaded', function()
    -- 新文件重新开始，旧会话的挂起状态不要带到下一个文件。
    cancel_resume_timer()
    cancel_minimize_timer()
    paused_by_minimize = false
    audio_only_vid = nil
    hidden = false
end)

mp.register_event('end-file', function()
    cancel_resume_timer()
    cancel_minimize_timer()
    paused_by_minimize = false
    hidden = false
    -- 先恢复再清除：vid 属性会跨文件保留，否则在“仅音频”状态下换文件会继续只要音频。
    -- 用 auto 而不是旧文件的数字轨道 id：新文件的轨道 id 可能指向音频轨。
    restore_audio_only_video(true)
    audio_only_vid = nil
end)

mp.add_timeout(0, publish_state)
