-- Unified persistent state for player-owned settings.
--
-- Small values live as top-level keys of ~~/state/state.json:
--   ontop / properties / keybindings / keybindings_backup / favourites
-- Recent playback history is owned by history.lua in ~~/state/recent.jsonl.
--
-- All writes go through uperfic-persistence (flock + fsync + atomic rename), so
-- concurrent player instances can update different keys safely.
local mp = require 'mp'
local utils = require 'mp.utils'

if package.loaded['uperfic.state.v1'] then return package.loaded['uperfic.state.v1'] end

local M = {}
local persistence = dofile(mp.command_native({'expand-path', '~~/script-modules/uperfic-persistence.lua'}))
local root = mp.command_native({'expand-path', '~~/'})

M.path = root .. '/state/state.json'

local function decode_object(bytes)
    if bytes == nil then return nil end
    local document = bytes:gsub('^\239\187\191', '')
    if document:match('^%s*$') then return {} end
    local value = utils.parse_json(document)
    if type(value) ~= 'table' then return nil end
    return value
end

---Read a top-level key.
---@param key string
---@param default any
---@return any value, string|nil error
function M.read(key, default)
    local bytes, err, code = persistence.read(M.path)
    if bytes == nil then
        if code == 'missing' then return default end
        return default, err or code or 'read'
    end
    local document = decode_object(bytes)
    if not document then return default, 'invalid' end
    local value = document[key]
    if value == nil then return default end
    return value
end

---Replace a top-level key. `value == nil` removes the key.
function M.write(key, value)
    return persistence.update(M.path, function(previous, missing)
        local document = missing and {} or decode_object(previous)
        if not document then return nil, 'state.json 内容不是有效 JSON 对象' end
        document[key] = value
        return utils.format_json(document)
    end)
end

---Read-modify-write a top-level key under the store lock.
---`mutate(value, previous_text, missing)` returns the new value, `false` to
---leave the key untouched, or `nil, error` to abort (the file stays intact).
---@return boolean ok, string|nil error, string|nil committed_text
function M.update(key, mutate)
    local committed
    local ok, err = persistence.update(M.path, function(previous, missing)
        local document = missing and {} or decode_object(previous)
        if not document then return nil, 'state.json 内容不是有效 JSON 对象' end
        local value = document[key]
        local previous_text = value ~= nil and utils.format_json(value) or nil
        local changed, change_error = mutate(value, previous_text, missing)
        if changed == false then
            committed = previous_text
            return previous or '{}'
        end
        if changed == nil then return nil, change_error or 'update cancelled' end
        document[key] = changed
        local bytes = utils.format_json(document)
        if type(bytes) ~= 'string' then return nil, 'JSON serialization failed' end
        local text = utils.format_json(changed)
        committed = type(text) == 'string' and text or nil
        return bytes
    end)
    return ok == true, err, committed
end

package.loaded['uperfic.state.v1'] = M
return M
