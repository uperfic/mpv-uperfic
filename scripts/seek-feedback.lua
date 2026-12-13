local mp = require 'mp'

local uosc_options = {
    color = 'match=55E6F2'
}
local danmaku_options = {
    fontname = 'Microsoft YaHei',
    fontsize = 30,
    message_x = 16,
    message_y = 52,
}

local function read_selected_options(filename, target)
    local path = mp.command_native({'expand-path', '~~/script-opts/' .. filename})
    local file = path and io.open(path, 'r') or nil
    if not file then return end

    for line in file:lines() do
        if not line:match('^%s*#') then
            local key, value = line:match('^%s*([^=]+)%s*=%s*(.-)%s*$')
            if key and target[key] ~= nil then
                if type(target[key]) == 'number' then
                    target[key] = tonumber(value) or target[key]
                else
                    target[key] = value
                end
            end
        end
    end
    file:close()
end

read_selected_options('uosc.conf', uosc_options)
read_selected_options('uosc_danmaku.conf', danmaku_options)

local overlay = mp.create_osd_overlay('ass-events')
overlay.z = 3200 -- 高于弹幕 (0/1) 与弹幕状态消息 (2100)

local visible = false
local accumulated = 0
local displayed_position = 0
local last_shown_at = 0
local reset_window = 0.65

local theme = {
    match = 'F2E655',
    outline = '160B04',
}

local function rgb_to_ass(value)
    if type(value) ~= 'string' then return nil end
    local rgb = value:match('^#?(%x%x%x%x%x%x)$')
    if not rgb then return nil end
    return rgb:sub(5, 6) .. rgb:sub(3, 4) .. rgb:sub(1, 2)
end

for item in tostring(uosc_options.color):gmatch('[^,]+') do
    local name, value = item:match('^%s*([^=]+)%s*=%s*([^%s]+)%s*$')
    local converted = rgb_to_ass(value)
    if name and converted and theme[name] then
        theme[name] = converted
    end
end

local function stop_and_clear()
    visible = false
    accumulated = 0
    overlay:remove()
end

local hide_timer = mp.add_timeout(1.65, stop_and_clear)
hide_timer:kill()

local render
local sync_timer = mp.add_timeout(0.08, function()
    if not visible then return end
    displayed_position = mp.get_property_number('time-pos', displayed_position)
    render()
end)
sync_timer:kill()

local function format_delta(value)
    local absolute = math.abs(value)
    if absolute == math.floor(absolute) then
        return tostring(math.floor(absolute))
    end
    return string.format('%.2f', absolute):gsub('0+$', ''):gsub('%.$', '')
end

local function format_time(value)
    value = math.max(0, math.floor((tonumber(value) or 0) + 0.5))
    local hours = math.floor(value / 3600)
    local minutes = math.floor(value % 3600 / 60)
    local seconds = value % 60
    if hours > 0 then
        return string.format('%d:%02d:%02d', hours, minutes, seconds)
    end
    return string.format('%02d:%02d', minutes, seconds)
end

render = function()
    if not visible then return end

    local width, height = mp.get_osd_size()
    if width <= 0 or height <= 0 then return end

    local dpi_scale = mp.get_property_number('display-hidpi-scale', 1)
    local canvas_scale = math.min(width / 1280, height / 720)
    local visual_scale = math.max(dpi_scale, canvas_scale)
    local font_size = math.max(18, math.floor(17 * visual_scale + 0.5))
    local border = math.max(2, math.floor(2.4 * visual_scale + 0.5))
    local lane_gap = math.max(6, math.floor(8 * visual_scale + 0.5))
    -- 固定左上角，与 mpv OSD 的 osd-margin 对齐；不再因为弹幕可见而下移。
    local left = math.floor((tonumber(danmaku_options.message_x) or 16) + 0.5)
    local top = math.floor((tonumber(danmaku_options.message_y) or 52) + 0.5)
    -- 与弹幕状态消息错开：状态消息存在时，seek 提示排在其下方。
    local message_bottom = mp.get_property_number('user-data/uosc_danmaku/message-bottom', 0) or 0
    if message_bottom > top then top = math.floor(message_bottom + lane_gap + 0.5) end

    local duration = mp.get_property_number('duration', 0)
    local position = math.max(0, displayed_position or 0)
    if duration > 0 then position = math.min(position, duration) end
    local percent = duration > 0 and math.max(0, math.min(100, position / duration * 100)) or 0
    local direction = accumulated >= 0 and '▶' or '◀'
    local delta_text = direction .. '  ' .. format_delta(accumulated) .. ' 秒'
    local progress_text = duration > 0 and string.format(
        '%s / %s  ·  %d%%', format_time(position), format_time(duration), math.floor(percent + 0.5)
    ) or format_time(position)

    local text_x = math.floor(left + 0.5)
    local text_y = math.floor(top + 0.5)

    overlay.res_x = width
    overlay.res_y = height
    overlay.data = string.format(
        '{\\an7\\pos(%d,%d)\\fn%s\\fs%d\\fsp0\\b1\\bord%d\\blur0.35\\shad0\\1c&H%s&\\3c&H%s&}' ..
        '%s  ·  %s',
        text_x, text_y, tostring(danmaku_options.fontname), font_size, border,
        theme.match, theme.outline, delta_text, progress_text
    )
    overlay:update()
end

local function show(delta)
    delta = tonumber(delta)
    if not delta or delta == 0 then return end

    local now = mp.get_time()
    if visible and now - last_shown_at <= reset_window and accumulated * delta > 0 then
        accumulated = accumulated + delta
    else
        accumulated = delta
    end

    displayed_position = mp.get_property_number('time-pos', displayed_position)
    visible = true
    last_shown_at = now
    hide_timer:kill()
    hide_timer:resume()
    sync_timer:kill()
    sync_timer:resume()
    render()
end

mp.register_script_message('show', show)
mp.observe_property('osd-dimensions', 'native', render)
mp.observe_property('user-data/uosc_danmaku/message-bottom', 'number', function()
    if visible then render() end
end)
mp.register_event('playback-restart', function()
    if not visible then return end
    displayed_position = mp.get_property_number('time-pos', displayed_position)
    render()
end)
mp.register_event('start-file', function()
    hide_timer:kill()
    sync_timer:kill()
    stop_and_clear()
end)
