-- Shared JSONL model for playback history and SimpleBookmark entries.
-- Canonical fields: path, length, time, date, epoch, title, slot, group.
local utils = require 'mp.utils'

if package.loaded['uperfic.simple_log_format.v1'] then return package.loaded['uperfic.simple_log_format.v1'] end

local M = {}

local function finite(value, fallback)
    value = tonumber(value)
    if not value or value ~= value or value == math.huge or value == -math.huge then
        return fallback
    end
    return value
end

local function seconds_from_iso(value)
    if type(value) ~= 'string' then return nil end
    local year, month, day, hour, minute, second =
        value:match('^(%d%d%d%d)%-(%d%d)%-(%d%d)[T ](%d%d):(%d%d):(%d%d)')
    if not year then return nil end
    return os.time({
        year = tonumber(year), month = tonumber(month), day = tonumber(day),
        hour = tonumber(hour), min = tonumber(minute), sec = tonumber(second),
        isdst = false,
    })
end

local function normalize(record)
    if type(record) ~= 'table' then return nil end
    -- 目录播放位置（history-bookmark）也存进同一份 bookmarks.jsonl：
    -- kind='dir' + dir（不带尾部斜杠也可）+ file（空串=该目录已看完）
    if record.kind == 'dir' then
        if type(record.dir) ~= 'string' or record.dir == '' then return nil end
        local value = {
            kind = 'dir',
            dir = record.dir,
            path = record.dir,
            length = 0,
            time = 0,
            date = tostring(record.date or ''),
            epoch = finite(record.epoch, 0),
        }
        if value.epoch <= 0 then value.epoch = seconds_from_iso(value.date) or 0 end
        if type(record.file) == 'string' then value.file = record.file end
        if type(record.id) == 'string' and record.id ~= '' then value.id = record.id end
        return value
    end
    if type(record.path) ~= 'string' or record.path == '' then
        return nil
    end
    local value = {
        path = record.path,
        length = finite(record.length, 0),
        time = finite(record.time, 0),
        date = tostring(record.date or ''),
        epoch = finite(record.epoch, 0),
    }
    if value.epoch <= 0 then value.epoch = seconds_from_iso(value.date) or 0 end
    if type(record.title) == 'string' and record.title ~= '' then value.title = record.title end
    if type(record.id) == 'string' and record.id ~= '' then value.id = record.id end
    local slot = tonumber(record.slot)
    if slot and slot > 0 then value.slot = math.floor(slot) end
    local group = tonumber(record.group)
    if group and group > 0 then value.group = math.floor(group) end
    -- 断点续播额外记住音轨/字幕轨选择（原 watch-later-options=start,aid,sid）
    local aid = tonumber(record.aid)
    if aid and aid > 0 then value.aid = math.floor(aid) end
    local sid = tonumber(record.sid)
    if sid and sid >= 0 then value.sid = math.floor(sid) end
    return value
end

function M.decode(line)
    if type(line) ~= 'string' or not line:match('^%s*{') then return nil end
    local ok, record = pcall(utils.parse_json, line)
    if not ok then return nil end
    return normalize(record)
end

function M.encode(record)
    local value = normalize(record)
    if not value then return nil end
    return utils.format_json(value)
end

-- Decode any JSONL file, ignoring malformed rows.
function M.decode_bytes(bytes)
    local records = {}
    if type(bytes) ~= 'string' or bytes == '' then return records end
    for line in (bytes .. (bytes:sub(-1) == '\n' and '' or '\n')):gmatch('(.-)\n') do
        local record = M.decode(line:gsub('\r$', ''))
        if record then records[#records + 1] = record end
    end
    return records
end

function M.encode_bytes(records)
    local lines = {}
    for _, record in ipairs(records or {}) do
        local line = M.encode(record)
        if line then lines[#lines + 1] = line end
    end
    return table.concat(lines, '\n') .. (#lines > 0 and '\n' or '')
end

-- Legacy SimpleBookmark rows are retained as an import format only. The engine
-- still manipulates rows internally, but every durable write goes back to JSONL.
local function from_legacy(line)
    if type(line) ~= 'string' or line == '' then return nil end
    local date = line:match('^%[(.-)%]')
    local title, path = line:match('^%[.-%]%s*"(.-)" | (.*) | length=')
    if not path then path = line:match('^%[.-%]%s*(.*) | length=') end
    if not path then return nil end
    local length = line:match('| length=([%d%.]+)')
    local time = line:match('| time=([%d%.]+)')
    local slot = line:match('| slot=(%d+)')
    local group = line:match('| group=(%d+)')
    return normalize({
        path = path, title = title or nil, date = date, length = length, time = time,
        slot = slot, group = group,
    })
end

local function escape_title(value)
    return tostring(value or ''):gsub('"', "'")
end

local function to_legacy(record)
    local value = normalize(record)
    if not value then return nil end
    local date = value.date
    if date == '' then date = os.date('%Y-%m-%dT%H:%M:%S', value.epoch) end
    local line = ('[%s] '):format(date)
    if value.title then line = line .. ('"%s" | '):format(escape_title(value.title)) end
    line = line .. value.path .. ' | length=' .. tostring(value.length)
        .. ' | time=' .. tostring(value.time) .. ' | '
    if value.slot then line = line .. 'slot=' .. tostring(value.slot) .. ' | ' end
    if value.group then line = line .. 'group=' .. tostring(value.group) .. ' | ' end
    return line
end

function M.is_jsonl(bytes)
    return type(bytes) == 'string' and bytes:match('^%s*{') ~= nil
end

function M.legacy_to_jsonl(bytes)
    local records = {}
    if type(bytes) ~= 'string' or bytes == '' then return '' end
    for line in (bytes .. (bytes:sub(-1) == '\n' and '' or '\n')):gmatch('(.-)\n') do
        line = line:gsub('\r$', '')
        if line ~= '' then
            local record = from_legacy(line)
            if record then records[#records + 1] = record end
        end
    end
    return M.encode_bytes(records)
end

function M.jsonl_to_legacy(bytes)
    local lines = {}
    for _, record in ipairs(M.decode_bytes(bytes)) do
        lines[#lines + 1] = to_legacy(record)
    end
    return table.concat(lines, '\n') .. (#lines > 0 and '\n' or '')
end

function M.parse_legacy_row(line)
    return from_legacy(line)
end

package.loaded['uperfic.simple_log_format.v1'] = M
return M
