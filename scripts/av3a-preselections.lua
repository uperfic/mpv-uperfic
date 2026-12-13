local i18n = dofile(require("mp").command_native({"expand-path", "~~/script-modules/uperfic-i18n.lua"}))
local mp = require 'mp'
local utils = require 'mp.utils'
local msg = require 'mp.msg'

local MENU_TYPE = 'av3a_preselections'
local PROPERTY = 'audio-av3a-content-info'
local MAX_JSON = 16384
local MAX_ITEMS = 64
local timer, request, owned
local generation = 0
local last_track, last_av3a
local loaded, entry = false, nil
local update_menu
local mode_page = false
local mode_request = 0
local MODE_OWNER = 'av3a_playback'

local mode_names = {auto = i18n.t('自动兼容（默认）'),
    native = i18n.t('原生输出（高级）'), speakers = i18n.t('7.1.4 输出（12CH）'), explicit = i18n.t('由参数指定')}

local function speaker_available(info)
    if not info or info.speaker_layout ~= '7.1.4'
        or type(info.render_modes) ~= 'table' or #info.render_modes ~= 3 then return false end
    local modes = {}
    for _, mode in ipairs(info.render_modes) do
        if (mode ~= 'native' and mode ~= 'binaural' and mode ~= 'speakers')
            or modes[mode] then return false end
        modes[mode] = true
    end
    return modes.native and modes.binaural and modes.speakers or false
end

local function content_render(info)
    return info and (info.render == 'binaural'
        or info.render == 'speakers' and speaker_available(info))
end

local function playback_state()
    local state = mp.get_property_native('user-data/av3a-playback')
    if type(state) ~= 'table' or state.version ~= 2
        or type(state.available) ~= 'boolean' or type(state.locked) ~= 'boolean'
        or not mode_names[state.policy] then return nil end
    return state
end

local function channel_label(params)
    if type(params) ~= 'table' or type(params.channels) ~= 'number'
        or params.channels < 1 or params.channels > 256
        or params.channels ~= math.floor(params.channels) then return i18n.t('待确认') end
    return tostring(params.channels) .. 'CH'
end

local function mode_hint(state)
    if not state then return i18n.t('状态暂不可用') end
    if state.pending then return i18n.t('切换中…') end
    if state.reason == 'set-option-failed' then
        return i18n.t('切换失败 · ') .. (mode_names[state.policy] or i18n.t('待确认'))
    end
    if state.reason == 'mode-unconfirmed' and not state.confirmed then
        local actual = {binaural = i18n.t('双耳'), native = i18n.t('原生 PCM'), speakers = '7.1.4'}
        return i18n.t('未确认 · 实际') .. (actual[state.actual_render] or i18n.t('待确认'))
    end
    return mode_names[state.policy] or i18n.t('待确认')
end

local function integer(value, minimum, maximum)
    return type(value) == 'number' and value == math.floor(value)
        and value >= minimum and value <= maximum
end

local function copy_map(source)
    local result = {}
    for key, value in pairs(source) do result[key] = value end
    return result
end

local function selected_audio()
    for _, track in ipairs(mp.get_property_native('track-list', {})) do
        if track.type == 'audio' and track.selected
            and track['main-selection'] == 0 then
            local codec = tostring(track.codec or ''):lower()
            return track.id, codec == 'av3a' or codec == 'avs3a'
                or codec == 'libarcdav3a'
        end
    end
end

local function text(value)
    if type(value) ~= 'string' then return '' end
    -- uosc escapes title/hint text for ASS. Never supply ass_safe_* fields.
    -- Reject excessively long names rather than cutting a UTF-8 sequence.
    if #value > 128 then return '' end
    return (value:gsub('[%z\1-\31\127]', ' '))
end

local function read_info()
    local _, av3a = selected_audio()
    if not av3a then return nil end
    local raw = mp.get_property(PROPERTY)
    if type(raw) ~= 'string' or #raw == 0 or #raw > MAX_JSON then return nil end
    local info = utils.parse_json(raw)
    if type(info) ~= 'table' or info.version ~= 1
        or (info.status ~= 'ok' and info.status ~= 'no-metadata'
            and info.status ~= 'invalid' and info.status ~= 'unsupported')
        or (info.render ~= 'native' and not content_render(info))
        or not integer(info.selected, -1, 255)
        or type(info.applied) ~= 'boolean'
        or type(info.contents) ~= 'table' or #info.contents > MAX_ITEMS
        or type(info.objects) ~= 'table' or #info.objects > MAX_ITEMS then
        return nil
    end
    local object_ids, content_ids = {}, {}
    for _, object in ipairs(info.objects) do
        if type(object) ~= 'table' or not integer(object.id, 0, 255)
            or object_ids[object.id] then return nil end
        object_ids[object.id] = object
    end
    for _, content in ipairs(info.contents) do
        if type(content) ~= 'table' or not integer(content.id, 0, 255)
            or content_ids[content.id] or type(content.objects) ~= 'table'
            or #content.objects == 0 or #content.objects > MAX_ITEMS then
            return nil
        end
        content_ids[content.id] = content
        local seen = {}
        for _, id in ipairs(content.objects) do
            if not integer(id, 0, 255) or not object_ids[id] or seen[id] then
                return nil
            end
            seen[id] = true
        end
    end
    if info.applied and (info.status ~= 'ok' or not content_render(info)
        or not content_ids[info.selected]) then return nil end
    info.object_ids, info.content_ids = object_ids, content_ids
    return info
end

-- Retain only validated scene eligibility, never a previous scene JSON.
-- The playback owner supplies file/track generations; read_info remains the
-- single validator for object/content metadata and executable selections.
local function sync_entry(info)
    local state = playback_state()
    local track, av3a = selected_audio()
    if not loaded or not av3a or not state or not state.available
        or state.track ~= track or not integer(state.file_generation, 0, 2147483647)
        or not integer(state.track_generation, 0, 2147483647) then
        entry = nil
        return
    end
    if not entry or entry.track ~= track
        or entry.file_generation ~= state.file_generation
        or entry.track_generation ~= state.track_generation then
        entry = {track = track, file_generation = state.file_generation,
            track_generation = state.track_generation, qualified = false, speaker = false}
    end
    if info and info.status == 'ok' and #info.contents > 0 then
        entry.qualified = true
        entry.speaker = speaker_available(info)
    end
end

local function publish(info)
    sync_entry(info)
    mp.set_property_native('user-data/av3a-preselections', {
        available = info ~= nil and info.status == 'ok' and #info.contents > 0,
        status = info and info.status or 'unavailable',
        menu_available = entry ~= nil and entry.qualified or false,
        track = entry and entry.track or nil,
        file_generation = entry and entry.file_generation or nil,
        track_generation = entry and entry.track_generation or nil,
        native = info ~= nil and info.render == 'native',
        count = info and #info.contents or 0,
        selected = info and info.applied and info.selected or nil,
        requested = request and request.id or nil,
    })
end

local function stop_request()
    if timer then timer:kill(); timer = nil end
    request = nil
    generation = generation + 1
end

local function menu_is_open()
    return mp.get_property_native('user-data/uosc/menu/type') == MENU_TYPE
end

local function refresh_menu(info)
    publish(info)
    if menu_is_open() then update_menu(info, true) end
end

local function content_hint(info, content)
    local names = {}
    for _, id in ipairs(content.objects) do
        local name = text(info.object_ids[id].name)
        if name ~= '' then names[#names + 1] = name end
    end
    return #names > 0 and table.concat(names, ' + ')
        or (i18n.t('对象 ID：') .. table.concat(content.objects, ', '))
end

update_menu = function(info, update)
    local items, selected_index = {}, 1
    local state = playback_state()
    local enabled = info and info.status ~= 'no-metadata' and state and state.available and not state.locked and not state.pending
    if mode_page then
        items[#items + 1] = {title = i18n.t('返回内容预选'), value = 'back'}
        local descriptions = {auto = i18n.t('对象/HOA 双耳立体声（2CH）；纯声道保持原布局'),
            speakers = i18n.t('7.1.4 声床＋点对象渲染；设备须匹配 12 路布局'),
            native = i18n.t('保留运输 PCM；不是 7.1.4 对象扬声器渲染')}
        local modes = {'auto', 'native'}
        if state and type(state.capabilities) == 'table'
            and state.capabilities.speaker == true or entry and entry.speaker then
            table.insert(modes, 2, 'speakers')
        end
        for _, mode in ipairs(modes) do
            local mode_enabled = enabled and (mode ~= 'speakers'
                or info.status == 'ok' and speaker_available(info))
            items[#items + 1] = {title = mode_names[mode], hint = descriptions[mode],
                value = 'mode:' .. mode, active = state and state.policy == mode
                    and state.confirmed and not state.pending,
                selectable = mode_enabled or false, muted = not mode_enabled}
        end
        if state and state.locked then
            items[#items + 1] = {title = i18n.t('当前由显式参数或导出设置指定'),
                hint = i18n.t('保留原参数；移除 av3a_render 参数后可在此切换'),
                selectable = false, muted = true, interaction_role = 'status'}
        end
    else
    items[#items + 1] = {title = i18n.t('输出模式'), value = 'modes',
        hint = mode_hint(state)}
    items[#items + 1] = {title = i18n.t('解码 ') .. channel_label(state and state.decoded)
        .. i18n.t(' → 输出 ') .. channel_label(state and state.output),
        selectable = false, muted = true, interaction_role = 'status'}
    if not info or info.status ~= 'ok' or #info.contents == 0 then
        local labels = {
            ['no-metadata'] = i18n.t('正在等待音轨内容元数据'),
            invalid = i18n.t('音轨内容元数据无效'),
            unsupported = i18n.t('该音轨的内容选择暂不支持'),
        }
        items[#items + 1] = {title = labels[info and info.status]
            or (entry and entry.qualified and i18n.t('正在等待音轨内容元数据')
                or i18n.t('当前音轨没有可用的 AVS3A 内容预选')),
            selectable = false, muted = true, interaction_role = 'status'}
    else
        local native = info.render == 'native'
        local content_enabled = not native and not (state and state.pending)
        if native then
            items[#items + 1] = {title = i18n.t('当前为手动原生模式，预选未应用'),
                hint = i18n.t('请切换到自动兼容或 7.1.4 输出'), selectable = false,
                muted = true, interaction_role = 'status'}
        end
        items[#items + 1] = {title = i18n.t('默认：全部对象'), value = -1,
            hint = info.selected == -1 and i18n.t('当前默认策略') or i18n.t('恢复原播放策略'),
            selectable = content_enabled, muted = not content_enabled}
        for index, content in ipairs(info.contents) do
            local active = info.applied and info.selected == content.id
            items[#items + 1] = {title = string.format(i18n.t('预选 %d'), index),
                hint = content_hint(info, content), value = content.id,
                active = active, selectable = content_enabled, muted = not content_enabled}
            if active then selected_index = #items end
        end
    end
    end
    mp.commandv('script-message-to', 'uosc', update and 'update-menu' or 'open-menu',
        utils.format_json({type = MENU_TYPE, title = mode_page and i18n.t('AV3A · 输出模式') or 'AV3A',
            min_width = 420, search_style = 'disabled', fixed_columns = true,
            uniform_title_size = true, selected_index = selected_index,
            callback = {mp.get_script_name(), 'menu-event'}, items = items,
            footnote = mode_page and i18n.t('仅对当前文件生效 · 多声道输出需设备支持相应布局')
                or i18n.t('内容预选与输出模式独立 · 对象名称来自音轨元数据')}))
end

local function open_menu()
    mode_page = false
    local info = read_info()
    publish(info)
    update_menu(info, menu_is_open())
end

local function poll_selection(serial)
    if not request or serial ~= generation then return end
    timer = nil
    local track_id, av3a = selected_audio()
    if not av3a or track_id ~= request.track then
        stop_request()
        refresh_menu(read_info())
        return
    end
    local info = read_info()
    local applied = info and info.status == 'ok' and content_render(info)
        and info.selected == request.id
        and (request.id == -1 or info.applied)
    if applied then
        local id = request.id
        stop_request()
        refresh_menu(info)
        mp.osd_message(id == -1 and i18n.t('已恢复 AVS3A 全部对象')
            or i18n.t('AVS3A 内容预选已应用'), 2)
        return
    end
    local failed = info and (info.render == 'native'
        or info.status == 'invalid' or info.status == 'unsupported')
    if failed or request.remaining <= 0 then
        stop_request()
        refresh_menu(info)
        mp.osd_message(i18n.t('AVS3A 内容预选未确认生效，请检查音轨元数据和渲染模式'), 4)
        return
    end
    request.remaining = request.remaining - 1
    refresh_menu(info)
    timer = mp.add_timeout(0.2, function() poll_selection(serial) end)
end

local function choose(id)
    if not integer(id, -1, 255) then return end
    local info = read_info()
    if not info or info.status ~= 'ok' or #info.contents == 0
        or (id ~= -1 and not info.content_ids[id]) then
        mp.osd_message(i18n.t('该 AVS3A 内容预选已不可用'), 3)
        return
    end
    local state = playback_state()
    if state and state.pending then
        mp.osd_message(i18n.t('AV3A 输出模式切换中，请等待确认后选择内容'), 3)
        return
    end
    local current = mp.get_property_native('options/ad-lavc-o')
    if type(current) ~= 'table' then return end
    if not content_render(info) or current.av3a_render ~= info.render then
        mp.osd_message(i18n.t('当前渲染模式不能应用内容预选；原设置已保留'), 4)
        return
    end
    if info.selected == id and ((id >= 0 and info.applied
        and tostring(current.av3a_content) == tostring(id))
        or (id == -1 and (current.av3a_content == nil
            or tostring(current.av3a_content) == '-1'))) then
        mp.osd_message(id == -1 and i18n.t('当前已是 AVS3A 全部对象')
            or i18n.t('当前 AVS3A 内容预选已应用'), 2)
        return
    end
    local track_id = selected_audio()
    if not owned or tostring(current.av3a_content) ~= owned.value then
        owned = {previous = current.av3a_content, track = track_id}
    end
    local next_options = copy_map(current)
    next_options.av3a_content = tostring(id)
    local ok, err = mp.set_property_native('file-local-options/ad-lavc-o', next_options)
    if not ok then
        msg.warn('AVS3A 内容预选设置失败：' .. tostring(err))
        mp.osd_message(i18n.t('AVS3A 内容预选设置失败'), 3)
        return
    end
    owned.value = tostring(id)
    stop_request()
    request = {id = id, track = track_id, remaining = 39}
    publish(info)
    local serial = generation
    timer = mp.add_timeout(0.2, function() poll_selection(serial) end)
end

local function release_owned()
    if owned then
        local current = mp.get_property_native('options/ad-lavc-o')
        if type(current) == 'table' and tostring(current.av3a_content) == owned.value then
            if current.av3a_content ~= owned.previous then
                local restored = copy_map(current)
                restored.av3a_content = owned.previous
                mp.set_property_native('file-local-options/ad-lavc-o', restored)
            end
        end
        owned = nil
    end
end

local function tracks_changed()
    local track_id, av3a = selected_audio()
    if last_track == track_id and last_av3a == av3a then return end
    last_track, last_av3a, entry = track_id, av3a, nil
    stop_request()
    if owned and owned.track ~= track_id then release_owned() end
    -- The property getter queries the current selected decoder, not a cached
    -- notification. Revalidate after clearing the previous track eligibility.
    refresh_menu(read_info())
end

local function clear()
    stop_request()
    owned, last_track, last_av3a, mode_page = nil, nil, nil, false
    loaded, entry = false, nil
    -- The core restores file-local options. Writing on end-file would alter
    -- the following file's baseline options.
    publish(nil)
    if menu_is_open() then
        mp.commandv('script-message-to', 'uosc', 'close-menu', MENU_TYPE)
    end
end

mp.register_script_message('open', open_menu)
mp.add_key_binding(nil, 'open', open_menu)
mp.register_script_message('select', function(value) choose(tonumber(value)) end)
mp.register_script_message('menu-event', function(raw)
    local event = utils.parse_json(raw)
    if type(event) == 'table' and event.type == 'activate' and not event.action then
        if event.value == 'modes' then
            mode_page = true; update_menu(read_info(), true)
        elseif event.value == 'back' then
            mode_page = false; update_menu(read_info(), true)
        elseif type(event.value) == 'string' and event.value:match('^mode:') then
            local mode = event.value:sub(6)
            local state = playback_state()
            local info = read_info()
            if state and state.available and not state.locked and not state.pending
                and (mode == 'auto' or mode == 'native'
                    or mode == 'speakers' and info and info.status == 'ok'
                        and speaker_available(info) and type(state.capabilities) == 'table'
                        and state.capabilities.speaker == true) then
                stop_request()
                mode_request = mode_request + 1
                mp.commandv('script-message-to', MODE_OWNER, 'set-mode', mode,
                    tostring(mode_request))
            end
        else choose(event.value) end
    end
end)
mp.register_event('start-file', clear)
mp.register_event('end-file', clear)
-- on_unload blocks teardown before core option restoration. Restore only our
-- still-owned key here; end-file may already refer to the following file.
mp.add_hook('on_unload', 50, function()
    stop_request()
    release_owned()
    clear()
end)
mp.register_event('file-loaded', function()
    loaded = true
    tracks_changed()
    refresh_menu(read_info())
end)
mp.observe_property('track-list', 'native', tracks_changed)
mp.observe_property('audio-av3a-content-info', 'string', function()
    -- Read the current decoder value; a queued observer argument may be old.
    refresh_menu(read_info())
end)
mp.observe_property('user-data/av3a-playback', 'native', function()
    -- Decoder readiness and owner identity publication can arrive in either
    -- order. Re-read the current decoder and validate it against that owner;
    -- sync_entry preserves only same-track eligibility while metadata is empty.
    refresh_menu(read_info())
end)
mp.register_event('audio-reconfig', function()
    if loaded then
        -- A new decoder can expose identical JSON, with no property change.
        -- This event is its reconfiguration boundary; get_property queries
        -- the current selected track's decoder, never an observer payload.
        refresh_menu(read_info())
    end
end)
