-- ETLP may prepend its queue before mpv finishes loading scripts. Native
-- playlist resume then selects another episode (or the first item). Preserve
-- the explicitly opened single entry before any media is actually opened.
local mp = require 'mp'
local msg = require 'mp.msg'

local initial = mp.get_property_native('playlist') or {}
local target = #initial == 1 and initial[1] or nil
local original_start = mp.get_property_native('options/playlist-start')
local function automatic_start()
    local value = mp.get_property_native('options/playlist-start')
    return (value == 'auto' or value == 'no')
        and not mp.get_property_bool('option-info/playlist-start/set-from-commandline', false)
end
local active = target ~= nil and target.id ~= nil and type(target.filename) == 'string'
    and target.filename ~= '' and automatic_start()
    and mp.get_property_number('playlist-playing-pos', -1) < 0
    and mp.get_property('path', '') == ''
local pipe_seen, queue_done = false, false

local function same(a, b)
    return a ~= nil and b ~= nil and tostring(a) == tostring(b)
end
local function finish()
    active, target = false, nil
end

mp.register_script_message('etlp-cmd-pipe', function(pipe)
    if active and type(pipe) == 'string' and pipe ~= '' then pipe_seen = true end
end)
mp.register_script_message('etlp-playlist-done', function()
    if active then queue_done = true end
end)
mp.register_event('start-file', finish)

-- prepare_playlist has already run here, but start-file, watch-later loading
-- and opening the selected file have not. A new current entry makes this core
-- iteration return; the next iteration starts the right entry exactly once.
mp.add_hook('on_before_start_file', 0, function()
    if not active then return end
    local intended = target
    local eligible = pipe_seen and queue_done and automatic_start()
        and mp.get_property_native('options/playlist-start') == original_start
        and mp.get_property_number('playlist-playing-pos', -1) < 0
    finish() -- Consume before any command, including a command that fails.
    if not eligible then return end

    local playlist = mp.get_property_native('playlist') or {}
    local index
    for i, entry in ipairs(playlist) do
        if same(entry.id, intended.id) then index = i - 1; break end
    end
    local current = mp.get_property_number('playlist-current-pos', -1)
    if index == nil or current < 0 or current == index then return end
    msg.verbose('preserving explicitly opened ETLP entry before first playback')
    local ok = pcall(mp.commandv, 'playlist-play-index', tostring(index))
    if not ok then msg.warn('unable to preserve ETLP startup selection') end
end)
