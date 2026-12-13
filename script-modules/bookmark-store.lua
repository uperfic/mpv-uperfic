-- Minimal snapshot bookmark store. One JSON object per line, one file.
-- Locks are provided by uperfic-persistence and live under state/locks/.
local mp = require 'mp'
local utils = require 'mp.utils'

local format = dofile(mp.command_native({'expand-path', '~~/script-modules/simple-log-format.lua'}))
local persistence = assert(dofile(mp.command_native({'expand-path', '~~/script-modules/uperfic-persistence.lua'})))
local path = mp.command_native({'expand-path', '~~/state/bookmarks.jsonl'})

local M = {path = path}

-- 目录统一去掉尾部斜杠，避免 utils.split_path('/x/') 与迁移数据 '/x' 匹配不上
local function norm_dir(dir)
    return (dir:gsub('[\\/]+$', ''))
end

local function read_records(bytes)
    return format.decode_bytes(bytes)
end

local function write_records(records)
    return format.encode_bytes(records)
end

local function next_id(epoch, time, sequence)
    return string.format('%d-%d-%d', tonumber(epoch) or os.time(),
        math.floor((tonumber(time) or 0) * 1000), tonumber(sequence) or 0)
end

-- Give every record a stable, unique id. Old rows may share epoch+time, which
-- used to make one remove() delete several bookmarks at once.
local function assign_ids(records)
    local seen = {}
    for index, record in ipairs(records) do
        local base = record.id
        if not base or base == '' then
            base = next_id(record.epoch, record.time, index)
        end
        local id, suffix = base, 1
        while seen[id] do
            suffix = suffix + 1
            id = base .. '-' .. suffix
        end
        record.id = id
        seen[id] = true
    end
    return records
end

local function record_id(record)
    return record.id or next_id(record.epoch, record.time, 0)
end

function M.list()
    local bytes, err, code = persistence.read(path)
    if not bytes then
        if code ~= 'missing' then return {}, err end
        return {}
    end
    return assign_ids(read_records(bytes))
end

function M.add(snapshot)
    local record = format.decode(format.encode(snapshot) or '')
    if not record then return nil, '无效的书签快照' end
    local ok, err = persistence.update(path, function(bytes)
        local records = assign_ids(read_records(bytes or ''))
        record.id = next_id(record.epoch, record.time, #records + 1)
        while true do
            local clash = false
            for _, existing in ipairs(records) do
                if existing.id == record.id then clash = true; break end
            end
            if not clash then break end
            record.id = record.id .. '-x'
        end
        records[#records + 1] = record
        return write_records(records)
    end)
    if not ok then return nil, err end
    return record
end

function M.remove(id)
    if not id then return false end
    local removed = false
    local ok, err = persistence.update(path, function(bytes)
        local kept = {}
        for _, record in ipairs(assign_ids(read_records(bytes or ''))) do
            if record_id(record) == id then removed = true else kept[#kept + 1] = record end
        end
        return write_records(kept)
    end)
    return ok, err, removed
end

function M.clear()
    return persistence.update(path, function() return '' end)
end

-- 目录播放位置（history-bookmark）：按目录去重，只保留一条。
-- file 为空字符串表示该目录已看完。
function M.get_dir(dir)
    if type(dir) ~= 'string' or dir == '' then return nil end
    local key = norm_dir(dir)
    for _, record in ipairs(M.list()) do
        if record.kind == 'dir' and record.dir and norm_dir(record.dir) == key then return record end
    end
end

function M.set_dir(dir, file, epoch)
    if type(dir) ~= 'string' or dir == '' then return nil, 'invalid directory' end
    dir = norm_dir(dir)
    local record = {
        kind = 'dir',
        dir = dir,
        file = type(file) == 'string' and file or '',
        date = os.date('%Y-%m-%dT%H:%M:%S'),
        epoch = tonumber(epoch) or os.time(),
    }
    local ok, err = persistence.update(path, function(bytes)
        local records = read_records(bytes or '')
        local kept, found = {}, false
        for _, existing in ipairs(records) do
            if existing.kind == 'dir' and existing.dir and norm_dir(existing.dir) == dir then
                kept[#kept + 1] = record
                found = true
            else
                kept[#kept + 1] = existing
            end
        end
        if not found then kept[#kept + 1] = record end
        return write_records(kept)
    end)
    if not ok then return nil, err end
    return record
end

function M.clear_dir(dir)
    local key = type(dir) == 'string' and norm_dir(dir) or ''
    local removed = false
    local ok, err = persistence.update(path, function(bytes)
        local kept = {}
        for _, record in ipairs(read_records(bytes or '')) do
            if record.kind == 'dir' and record.dir and norm_dir(record.dir) == key then removed = true
            else kept[#kept + 1] = record end
        end
        return write_records(kept)
    end)
    return ok, err, removed
end

return M
