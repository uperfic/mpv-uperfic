-- Danmaku history is owned by the unified state store (state/state.json).
-- Keeping one writer avoids a second JSON file and its lock file.
local mp = require 'mp'
if package.loaded['uperfic.danmaku_state.v1'] then return package.loaded['uperfic.danmaku_state.v1'] end

local M = {}
local state = dofile(mp.command_native({'expand-path', '~~/script-modules/uperfic-state.lua'}))

local function as_object(value)
    return type(value) == 'table' and value or {}
end

-- Runtime-adjustable danmaku settings. These used to be written back to
-- script-opts/uosc_danmaku.conf; they now live under danmaku.settings in
-- state/state.json so every persistent danmaku value has one owner.
M.SETTING_KEYS = {
    'bold', 'fontsize', 'outline', 'shadow', 'scrolltime', 'opacity',
    'displayarea', 'smart_color', 'smart_color_percent', 'force_white',
}
local setting_keys = {}
for _, key in ipairs(M.SETTING_KEYS) do setting_keys[key] = true end

function M.read_settings()
    return as_object(M.read().settings)
end

function M.write_settings(settings)
    settings = as_object(settings)
    return M.update(function(current)
        current.settings = settings
    end)
end

function M.update_setting(key, value)
    if not setting_keys[key] then return false, 'unknown danmaku setting: ' .. tostring(key) end
    return M.update(function(current)
        local settings = as_object(current.settings)
        settings[key] = value
        current.settings = settings
    end)
end

function M.read()
    local value, err = state.read('danmaku', {})
    if type(value) ~= 'table' then return {}, err end
    return value
end

function M.update(mutate)
    return state.update('danmaku', function(current, previous_text, missing)
        local value = as_object(current)
        local changed, err = mutate(value, previous_text, missing)
        -- Legacy callers edit the table in place and return nothing. Treat that
        -- as "commit the mutated table"; false still means leave it untouched
        -- and nil + err still aborts the write.
        if changed == nil and err == nil then return value end
        return changed, err
    end)
end

function M.write(value)
    return state.write('danmaku', as_object(value))
end

package.loaded['uperfic.danmaku_state.v1'] = M
return M
