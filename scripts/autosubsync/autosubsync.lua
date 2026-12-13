local mp = require 'mp'
local utils = require 'mp.utils'
local options = require 'mp.options'
local i18n = dofile(mp.command_native({'expand-path', '~~/script-modules/uperfic-i18n.lua'}))
local menu = require 'menu'
local sync_task = require 'sync-task'

local platform = dofile(mp.command_native({ 'expand-path', '~~/script-modules/uperfic-platform.lua' }))

local config = {
    ffmpeg_path = 'ffmpeg', ffsubsync_path = 'ffsubsync', alass_path = 'alass',
    audio_subsync_tool = 'ask', altsub_subsync_tool = 'ask', unload_old_sub = true,
}
options.read_options(config, 'autosubsync')
-- 解析顺序：script-opts 里的显式路径 > ~~/bin/<name> > PATH。
-- 解析失败时保留原值，让调用时的报错信息仍然指向用户配置的名字。
for _, executable in ipairs({'ffmpeg', 'ffsubsync', 'alass'}) do
    local key = executable .. '_path'
    if config[key] == '' then config[key] = executable end
    config[key] = platform.find(executable, config[key]) or config[key]
end

local active_menu, task, status_timer
local ref_selector, engine_selector, track_selector, task_selector
local chosen_mode, chosen_engine = 'audio', nil
local status = mp.create_osd_overlay('ass-events')
status.z = 2000
local function text(value) return i18n.t(value) end
local function escape(value)
    return tostring(value):gsub('\\', '\\e'):gsub('{', '\\{'):gsub('\n', '\\N')
end
local function busy_text()
    local current = task.current
    if not current then return '' end
    local phase = current.phase == 'extracting' and text('正在提取字幕')
        or current.phase == 'synchronizing' and text('正在同步字幕') or text('正在准备字幕同步')
    return phase .. ' · ' .. math.floor(mp.get_time() - current.started) .. text('秒')
end
local function refresh_status()
    task.publish_state()
    if not task.current or active_menu or mp.get_property_native('user-data/uosc/menu/type')
        or mp.get_property_native('user-data/mpv/console/open')
        or mp.get_property_native('user-data/stats/toggled') then status:remove(); return end
    status.res_x, status.res_y = 1280, 720
    status.data = '{\\an8\\pos(640,22)\\fs22\\bord1.5\\shad0\\1c&HFFFFFF&\\3c&H202020&}'
        .. escape(busy_text() .. ' · ' .. text('打开字幕同步菜单可取消'))
    status:update()
end
local function stop_status()
    if status_timer then status_timer:kill(); status_timer = nil end
    status:remove()
end

local bindings = {
    {'h', 'close'}, {'j', 'down'}, {'k', 'up'}, {'l', 'act'},
    {'DOWN', 'down'}, {'UP', 'up'}, {'ENTER', 'act'}, {'ESC', 'close'}, {'n', 'close'},
    {'WHEEL_DOWN', 'down'}, {'WHEEL_UP', 'up'}, {'MBTN_LEFT', 'act'}, {'MBTN_RIGHT', 'close'},
}
local function close_menu()
    if not active_menu then return end
    active_menu:erase()
    active_menu = nil
    for index in ipairs(bindings) do mp.remove_key_binding('autosubsync-menu-' .. index) end
    mp.set_property_native('user-data/autosubsync/menu-open', false)
    refresh_status()
end
local function open_menu(selected_menu)
    close_menu()
    mp.commandv('script-message-to', 'uosc', 'close-menu')
    active_menu = selected_menu
    selected_menu.selected = 1
    for index, binding in ipairs(bindings) do
        local action = binding[2]
        mp.add_forced_key_binding(binding[1], 'autosubsync-menu-' .. index, function()
            if not active_menu then return end
            if action == 'close' then close_menu() else active_menu[action](active_menu) end
        end)
    end
    mp.set_property_native('user-data/autosubsync/menu-open', true)
    status:remove()
    selected_menu:draw()
end
local function new_menu(items, action)
    local result = menu:new {
        items = items, pos_x = 50, pos_y = 50, rect_width = 640,
        text_color = 'fff5da', border_color = '2f1728', active_color = 'ff6b71', inactive_color = 'fff5da',
    }
    function result:act() action(self.selected) end
    return result
end
local function open_sync_menu()
    if task.current then
        task_selector.items = {busy_text(), text('取消字幕同步'), text('返回播放')}
        open_menu(task_selector)
        task_selector.selected = 2
        task_selector:draw()
    else
        open_menu(ref_selector)
    end
end
local function begin(mode, reference)
    close_menu()
    task:start(mode, reference, chosen_engine)
    if task.current then
        stop_status()
        status_timer = mp.add_periodic_timer(1, function()
            if active_menu == task_selector then
                task_selector.items[1] = busy_text()
                task_selector:draw()
            end
            refresh_status()
        end)
        refresh_status()
    end
end
local function track_reference_menu()
    local tracks, items = {}, {}
    local sid = mp.get_property('sid')
    for _, track in ipairs(mp.get_property_native('track-list') or {}) do
        if track.type == 'sub' and tostring(track.id) ~= sid
            and (track.codec == 'subrip' or track.codec == 'ass') then
            tracks[#tracks + 1] = track
            items[#items + 1] = string.format('%s #%s · %s · %s',
                text(track.external and '外部字幕' or '内封字幕'), track.id,
                track.lang or text('未知语言'), track.title or track.codec)
        end
    end
    if #tracks == 0 then mp.osd_message(text('没有找到受支持的字幕轨道.'), 3); return end
    items[#items + 1] = text('返回')
    track_selector = new_menu(items, function(index)
        if index <= #tracks then begin('sub', tracks[index]) else open_sync_menu() end
    end)
    open_menu(track_selector)
end
local function after_engine()
    if chosen_mode == 'audio' then begin('audio') else track_reference_menu() end
end
local function choose_engine(mode)
    chosen_mode = mode
    local preferred = mode == 'audio' and config.audio_subsync_tool or config.altsub_subsync_tool
    if preferred == 'ffsubsync' or preferred == 'alass' then
        chosen_engine = preferred
        after_engine()
    else
        open_menu(engine_selector)
    end
end

ref_selector = new_menu({text('与音频同步'), text('与其他字幕同步'), text('保存当前时轴'), text('退出')}, function(index)
    if index == 1 then choose_engine('audio')
    elseif index == 2 then choose_engine('sub')
    elseif index == 3 then begin('manual')
    else close_menu() end
end)
engine_selector = new_menu({'ffsubsync', 'alass', text('返回')}, function(index)
    if index == 3 then open_sync_menu(); return end
    chosen_engine = index == 1 and 'ffsubsync' or 'alass'
    after_engine()
end)
task_selector = new_menu({}, function(index)
    if index == 2 then task:cancel(true)
    elseif index == 3 then close_menu() end
end)

task = sync_task.new(config, i18n, function(state)
    local reopen = active_menu == task_selector
    stop_status()
    if reopen then open_menu(ref_selector) end
end)

-- Escape belongs to the currently visible menu only. Running tasks never take
-- the player's global Escape binding; reopening this menu exposes cancellation.
mp.add_key_binding('n', 'autosubsync-menu', open_sync_menu)
mp.register_script_message('autosubsync-menu', open_sync_menu)
mp.register_script_message('autosubsync-cancel', function() task:cancel(true) end)
mp.register_event('start-file', close_menu)
mp.register_event('end-file', close_menu)
mp.register_event('shutdown', function() close_menu(); stop_status() end)
mp.observe_property('user-data/uosc/menu/type', 'native', function(_, value)
    if value and active_menu and mp.get_property_native('user-data/uosc/menu/type') then close_menu() end
    refresh_status()
end)
mp.observe_property('user-data/mpv/console/open', 'bool', function(_, value)
    if value then close_menu() end
    refresh_status()
end)
mp.observe_property('user-data/stats/toggled', 'bool', refresh_status)
