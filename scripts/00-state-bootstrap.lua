-- Create runtime state directories and migrate legacy state files.
local mp = require 'mp'
local utils = require 'mp.utils'

local root = mp.command_native({'expand-path', '~~/'})

local platform = dofile(root .. '/script-modules/uperfic-platform.lua')

local function ensure_dir(dir)
    local info = utils.file_info(dir)
    if info and info.is_dir then return end
    -- 不经过 shell：ffi 版 mkdir 逐级创建，Windows 用 CreateDirectoryW
    platform.mkdir_p(dir)
end

for _, name in ipairs({'state', 'state/logs', 'state/locks', 'state/legacy',
    'state/legacy/watch_later', 'state/legacy/historybookmarks'}) do
    ensure_dir(root .. '/' .. name)
end

local persistence = dofile(root .. '/script-modules/uperfic-persistence.lua')
if persistence.set_lock_root then
    persistence.set_lock_root(root .. '/state/locks')
end

local function read_text(path)
    local file = io.open(path, 'rb')
    if not file then return nil end
    local text = file:read('*a')
    file:close()
    return text
end

local state = dofile(root .. '/script-modules/uperfic-state.lua')

-- Legacy danmaku history used to live in its own JSON file. Import it once,
-- then remove the old file so state.json is the only writer.
local legacy_danmaku = root .. '/state/danmaku-history.json'
local legacy_text = read_text(legacy_danmaku)
if legacy_text then
    local parsed = utils.parse_json(legacy_text)
    if type(parsed) == 'table' then
        if state.read('danmaku') == nil then
            state.write('danmaku', parsed)
        end
        os.remove(legacy_danmaku)
    end
end

-- Snapshot bookmarks live in state/bookmarks.jsonl. Migrate the old
-- simplebookmark logs once, give every row a stable id, then remove them.
local log_format = dofile(root .. '/script-modules/simple-log-format.lua')
local bookmark_path = root .. '/state/bookmarks.jsonl'
local bookmark_records = log_format.decode_bytes(read_text(bookmark_path) or '')
local migrated = false
for _, old_bookmark in ipairs({
    root .. '/state/logs/mpvBookmark.jsonl',
    root .. '/state/mpvBookmark.log',
    root .. '/state/logs/mpvBookmark.log',
}) do
    local text = read_text(old_bookmark)
    if text then
        if not log_format.is_jsonl(text) then text = log_format.legacy_to_jsonl(text) end
        for _, record in ipairs(log_format.decode_bytes(text)) do
            if not record.id then
                record.id = string.format('%d-%d-%d', tonumber(record.epoch) or os.time(),
                    math.floor((tonumber(record.time) or 0) * 1000), #bookmark_records + 1)
            end
            bookmark_records[#bookmark_records + 1] = record
        end
        migrated = true
        os.remove(old_bookmark)
    end
end
for index, record in ipairs(bookmark_records) do
    if not record.id then
        record.id = string.format('%d-%d-%d', tonumber(record.epoch) or os.time(),
            math.floor((tonumber(record.time) or 0) * 1000), index)
        migrated = true
    end
end
if migrated then
    local file = io.open(bookmark_path, 'wb')
    if file then
        file:write(log_format.encode_bytes(bookmark_records))
        file:close()
    end
end

-- Old lock files lived next to their data. The new persistence backend uses
-- state/locks exclusively, so remove the stale zero-byte lock files.
local function remove_old_locks(dir)
    for _, entry in ipairs(utils.readdir(dir) or {}) do
        if entry:match('%.uperfic%.lock$') then
            os.remove(dir .. '/' .. entry)
        end
    end
end
remove_old_locks(root .. '/state')
remove_old_locks(root .. '/script-opts')

-- ---------------------------------------------------------------------------
-- Migrate watch_later -> state/recent.jsonl and historybookmarks ->
-- state/bookmarks.jsonl. Both old stores key files by md5 of the path/dir and
-- do not record the real path, so recent.jsonl (which does) is the anchor.
-- Unmatched leftovers are moved to state/legacy/ instead of being deleted.
-- ---------------------------------------------------------------------------
local function move_to_legacy(dir, name, sub)
    ensure_dir(root .. '/state/legacy/' .. sub)
    os.rename(dir .. '/' .. name, root .. '/state/legacy/' .. sub .. '/' .. name)
end

local function md5_upper(text)
    local res = utils.subprocess({args = {'md5sum'}, stdin_data = text,
        playback_only = false, capture_stdout = true, cancellable = false})
    if res and res.status == 0 then
        local hex = res.stdout and res.stdout:match('^(%x+)')
        if hex then return hex:upper() end
    end
end

local function read_watch_later(path)
    local text = read_text(path)
    if not text then return nil end
    local values = {}
    for line in text:gmatch('[^\r\n]+') do
        local key, value = line:match('^([%w%-_]+)=(.*)$')
        if key then values[key] = value end
    end
    return values
end

local recent_path = root .. '/state/recent.jsonl'
local recent_text = read_text(recent_path)
local recent_records = recent_text and log_format.decode_bytes(recent_text) or {}
local recent_changed = false
local watch_later_dir = root .. '/state/watch_later'

-- Apply a watch_later start value to the NEWEST record of that path (the one
-- find_resume_record and compaction use), never moving a resume point backward.
local newest_index = {}
for index, record in ipairs(recent_records) do
    local path = record.path
    if type(path) == 'string' and path ~= '' and not path:find('://') then
        newest_index[path] = index
    end
end
local matched_watch = {}
local function apply_watch_later(path, record)
    local key = md5_upper(path)
    if not key then return end
    local old = read_watch_later(watch_later_dir .. '/' .. key)
    if not old then return end
    matched_watch[key] = true
    local start = tonumber(old.start)
    if start and start > 0 then
        local length = tonumber(record.length) or 0
        local time = tonumber(record.time) or 0
        -- keep finished files finished: mpv dropped those files instead
        if not (length > 0 and start >= length - 1) and start > time then
            record.time = start
            recent_changed = true
        end
    end
    local aid = tonumber(old.aid)
    if aid and aid > 0 and record.aid ~= aid then record.aid = aid; recent_changed = true end
    local sid = tonumber(old.sid)
    if sid and sid >= 0 and record.sid ~= sid then record.sid = sid; recent_changed = true end
end
for path, index in pairs(newest_index) do
    apply_watch_later(path, recent_records[index])
end

-- Write first, remove sources only after a confirmed write: a failed/short
-- write must not delete data the user cannot regenerate.
local watch_write_ok = true
if recent_changed then
    watch_write_ok = persistence.update(recent_path, function()
        return log_format.encode_bytes(recent_records)
    end) and true or false
end
if watch_write_ok then
    for key in pairs(matched_watch) do os.remove(watch_later_dir .. '/' .. key) end
end

for _, name in ipairs(utils.readdir(watch_later_dir) or {}) do
    if not name:match('^%.') and not matched_watch[name] then
        move_to_legacy(watch_later_dir, name, 'watch_later')
    end
end

-- Directory records: the old file content is the last played basename (or a
-- single space when the directory was finished). Resolve the directory from
-- recent.jsonl entries that share that basename; ambiguous/missing -> legacy.
local bookmark_store = dofile(root .. '/script-modules/bookmark-store.lua')
local history_dir = root .. '/state/historybookmarks'
for _, name in ipairs(utils.readdir(history_dir) or {}) do
    if name:match('%.mpv%.history$') then
        local file = history_dir .. '/' .. name
        local content = (read_text(file) or ''):gsub('[\r\n]+$', '')
        local target = content ~= '' and content ~= ' ' and content or ''
        local found
        if target ~= '' then
            for _, record in ipairs(recent_records) do
                local path = record.path
                if type(path) == 'string' and path ~= '' then
                    local base = path:match('([^\\/]+)$')
                    if base == target then
                        local dir = path:match('^(.*)[\\/][^\\/]+$')
                        if dir and utils.file_info(dir) then
                            if found and found ~= dir then found = false; break end
                            found = dir
                        end
                    end
                end
            end
        end
        if found and found ~= '' and bookmark_store.set_dir(found, target) then
            os.remove(file)
        else
            move_to_legacy(history_dir, name, 'historybookmarks')
        end
    end
end
