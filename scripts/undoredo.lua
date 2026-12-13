-- Copyright (c) 2021, Eisa AlAwadhi
-- License: BSD 2-Clause License
-- UndoRedo: bounded per-file seek history. Consecutive seeks form one action.

local msg = require 'mp.msg'
local i18n = dofile(mp.command_native({'expand-path', '~~/script-modules/uperfic-i18n.lua'}))
local undo_stack, redo_stack = {}, {}
local active, last_position, pending, own_seek = false, nil, nil, false
local settle_timer
local loop_redo = false
local MAX_HISTORY = 100

local function feedback(text)
    mp.osd_message(i18n.t(text))
    msg.verbose(text)
end

local function position()
    local value = mp.get_property_number('time-pos')
    return value and value >= 0 and value < math.huge and value or nil
end

local function stop_timer()
    if settle_timer then settle_timer:kill(); settle_timer = nil end
end

local function push(stack, entry)
    stack[#stack + 1] = entry
    if #stack > MAX_HISTORY then table.remove(stack, 1) end
end

local function finish_seek()
    stop_timer()
    local target = position()
    if pending and target then
        if math.abs(target - pending.from) > 0.01 then
            push(undo_stack, {from = pending.from, to = target})
            redo_stack = {}
            loop_redo = false
        end
        pending = nil
    end
    own_seek = false
    if target then last_position = target end
end

local function schedule_finish()
    stop_timer()
    settle_timer = mp.add_timeout(0.25, function()
        settle_timer = nil
        if mp.get_property_bool('seeking', false) then schedule_finish() else finish_seek() end
    end)
end

local function reset()
    stop_timer()
    undo_stack, redo_stack = {}, {}
    active, last_position, pending, own_seek = false, nil, nil, false
    loop_redo = false
end

mp.register_event('start-file', reset)
mp.register_event('end-file', reset)
mp.register_event('file-loaded', function()
    reset()
    active = true
    last_position = position()
end)

mp.observe_property('time-pos', 'number', function(_, value)
    -- While mpv is seeking, time-pos may already describe the destination.
    -- Keep the last stable position as the origin instead of counting wall time.
    if active and not pending and not own_seek and not mp.get_property_bool('seeking', false)
        and value and value >= 0 and value < math.huge then last_position = value end
end)

mp.register_event('seek', function()
    if not active then return end
    if not own_seek and not pending and last_position then pending = {from = last_position} end
    schedule_finish()
end)

local function travel(target_key, message, empty_message)
    if not active or not mp.get_property_bool('seekable', false) then feedback(empty_message); return false end
    if pending or own_seek then finish_seek() end
    local source = target_key == 'from' and undo_stack or redo_stack
    local destination = target_key == 'from' and redo_stack or undo_stack
    local entry = source[#source]
    local current = position()
    if not entry or not current then feedback(empty_message); return false end
    local target = entry[target_key]
    own_seek = true
    local ok = mp.commandv('seek', target, 'absolute+exact')
    if not ok then own_seek = false; feedback(empty_message); return false end
    table.remove(source)
    -- Returning after some playback should return to where Undo/Redo was used.
    if target_key == 'from' then entry.to = current else entry.from = current end
    push(destination, entry)
    last_position = target
    schedule_finish()
    feedback(message)
    return true
end

local function undo()
    if travel('from', '已撤销跳转', '没有可撤销的跳转') then loop_redo = true end
end
local function redo()
    if travel('to', '已重做跳转', '没有可重做的跳转') then loop_redo = false end
end
local function undoLoop()
    if loop_redo then redo() else undo() end
end

mp.add_key_binding('ctrl+z', 'undo', undo)
mp.add_key_binding('ctrl+Z', 'undoCaps', undo)
mp.add_key_binding('ctrl+y', 'redo', redo)
mp.add_key_binding('ctrl+Y', 'redoCaps', redo)
mp.add_key_binding('ctrl+alt+z', 'undoLoop', undoLoop)
mp.add_key_binding('ctrl+alt+Z', 'undoLoopCaps', undoLoop)
mp.register_script_message('undo', undo)
mp.register_script_message('redo', redo)
mp.register_script_message('undoLoop', undoLoop)
