-- bilibili-chapters.lua
-- 把 B 站普通 BV 视频的章节（yt-dlp info.chapters，当前 cid）合并进 mpv 的
-- chapter-list。章节数据由 online-media.lua 发布到
-- user-data/online-media/chapters-json；本脚本不额外请求网络。
--
-- 所有权：mpv 读回 chapter-list 时会丢掉 title/time 之外的字段，所以所有权
-- 不能写在 chapter 对象里。这里保存本次实际写入的完整序列，按「有序子序列」
-- 判断当前列表是否仍完整包含它。只要序列被改写、删除或无法唯一匹配，就立即
-- 让渡所有权：不删除、不抢回，等下一次文件加载再重新注入。
-- 文件切换/重载时 mpv 会自行重置 chapter-list（已实测），因此只有显式关闭
-- 开关时才需要主动移除本脚本写入的章节。

local i18n = dofile(require('mp').command_native({'expand-path', '~~/script-modules/uperfic-i18n.lua'}))
local mp = require 'mp'
local msg = require 'mp.msg'
local options = require 'mp.options'
local utils = require 'mp.utils'

local o = {
    enabled = true,
    debug = false,
}
options.read_options(o, 'bilibili_chapters')

local state = {
    file_loaded = false,
    identity = '',
    owns = false,       -- 当前 chapter-list 仍完整包含 injected
    injected = nil,     -- 本脚本实际写入的章节序列
    yielded = false,    -- 检测到他人改写，本次文件内不再抢回
    writing = false,
    generation = 0,
    timer = nil,
}

local function debug(text)
    if o.debug then msg.info(text) end
end

local function chapter_equal(a, b)
    return type(a) == 'table' and type(b) == 'table'
        and type(a.time) == 'number' and type(b.time) == 'number'
        and math.abs(a.time - b.time) < 0.001
        and tostring(a.title or '') == tostring(b.title or '')
end

local function copy_chapters(list)
    local out = {}
    for _, chapter in ipairs(list or {}) do
        if type(chapter) == 'table' and type(chapter.time) == 'number' then
            out[#out + 1] = {
                time = chapter.time,
                title = tostring(chapter.title or ''),
            }
        end
    end
    return out
end

local function sort_chapters(list)
    table.sort(list, function(a, b)
        if a.time == b.time then
            return tostring(a.title or '') < tostring(b.title or '')
        end
        return a.time < b.time
    end)
    return list
end

-- 返回 wanted 在 current 中按顺序出现的位置；不完整或缺失返回 nil。
local function find_subsequence(current, wanted)
    if type(current) ~= 'table' or type(wanted) ~= 'table' or #wanted == 0 then
        return nil
    end
    local positions = {}
    local cursor = 0
    for wi = 1, #wanted do
        local found
        for i = cursor + 1, #current do
            if chapter_equal(current[i], wanted[wi]) then
                found = i
                break
            end
        end
        if not found then return nil end
        positions[#positions + 1] = found
        cursor = found
    end
    return positions
end

local function chapters_equal(a, b)
    if type(a) ~= 'table' or type(b) ~= 'table' or #a ~= #b then return false end
    for i = 1, #a do
        if not chapter_equal(a[i], b[i]) then return false end
    end
    return true
end

local function write_chapters(list)
    state.writing = true
    mp.set_property_native('chapter-list', list)
    state.writing = false
end

local function clear_ownership()
    state.owns = false
    state.injected = nil
end

-- 只删除当前列表中仍能完整识别的本脚本序列；其余章节（用户/其它脚本写入的）
-- 一律保留。识别失败就不动，避免误删。
local function remove_ours()
    if not state.owns or type(state.injected) ~= 'table' or #state.injected == 0 then
        clear_ownership()
        return false
    end
    local current = mp.get_property_native('chapter-list') or {}
    local positions = find_subsequence(current, state.injected)
    if not positions then
        msg.info('注入序列已被改写/删除，让渡所有权并保留当前章节')
        state.yielded = true
        clear_ownership()
        return false
    end
    local drop = {}
    for _, index in ipairs(positions) do drop[index] = true end
    local kept = {}
    for i, chapter in ipairs(current) do
        if not drop[i] then kept[#kept + 1] = chapter end
    end
    write_chapters(kept)
    msg.info(string.format('已移除 %d 个 B 站章节（保留 %d 个其它章节）',
        #state.injected, #kept))
    clear_ownership()
    return true
end

-- 合并时保留 existing 的条目，只追加不重复的新章节；返回合并结果与实际新增。
local function merge_chapters(existing, extra)
    local merged = copy_chapters(existing)
    local added = {}
    for _, item in ipairs(extra) do
        local duplicate = false
        for _, old in ipairs(merged) do
            if chapter_equal(old, item) then
                duplicate = true
                break
            end
        end
        if not duplicate then
            local copy = {time = item.time, title = item.title}
            merged[#merged + 1] = copy
            added[#added + 1] = copy
        end
    end
    sort_chapters(merged)
    sort_chapters(added)
    return merged, added
end

local function read_chapters()
    local raw = mp.get_property_native('user-data/online-media/chapters-json', '')
    if type(raw) ~= 'string' or raw == '' or raw == '[]' then return {} end
    local data = utils.parse_json(raw)
    if type(data) ~= 'table' then return {} end
    local chapters = {}
    for _, item in ipairs(data) do
        local chapter_time = type(item) == 'table' and tonumber(item.time) or nil
        local title = type(item) == 'table' and tostring(item.title or '') or ''
        if chapter_time and chapter_time >= 0 and title ~= '' then
            chapters[#chapters + 1] = {time = chapter_time, title = title}
        end
    end
    return sort_chapters(chapters)
end

-- user-data 是 native node；用 get_property（string 格式）读回来会带 JSON 引号，
-- 这里统一走 get_property_native，并对个别 mpv 版本的引号序列化做一次剥离。
local function user_string(name)
    local value = mp.get_property_native('user-data/online-media/' .. name, '')
    if type(value) ~= 'string' then value = tostring(value or '') end
    if #value >= 2 and value:sub(1, 1) == '"' and value:sub(-1) == '"' then
        value = value:sub(2, -2)
    end
    return value
end

local function current_identity()
    local content_type = user_string('content-type')
    local url = user_string('canonical-url')
    if content_type ~= 'video' then return '', content_type end
    if not url:match('^https?://[^/]*bilibili%.com/video/') then return '', content_type end
    return url, content_type
end

local function inject(identity, chapters)
    local current = mp.get_property_native('chapter-list') or {}

    -- 同一身份的数据刷新（例如切档后台重新解析）：内容相同就什么都不做，
    -- 避免重复写入触发 uosc 菜单重建。
    if state.owns and state.identity == identity
            and chapters_equal(state.injected, chapters) then
        return
    end

    if state.owns and type(state.injected) == 'table' and #state.injected > 0 then
        local positions = find_subsequence(current, state.injected)
        if not positions then
            msg.info('章节数据更新，但旧注入序列已不可识别；让渡所有权')
            state.yielded = true
            clear_ownership()
            return
        end
        -- 先把旧注入摘掉，剩余条目作为新基线，避免同一批章节重复。
        local drop = {}
        for _, index in ipairs(positions) do drop[index] = true end
        local kept = {}
        for i, chapter in ipairs(current) do
            if not drop[i] then kept[#kept + 1] = chapter end
        end
        current = kept
    end
    if state.yielded then return end

    local merged, added = merge_chapters(current, chapters)
    if #added == 0 then
        -- 当前列表已经包含全部目标章节（内嵌章节或上一轮写入）。没有新增
        -- 就没有所有权可言；不重复写，也不删除已有条目。
        state.identity = identity
        debug('目标章节已存在，跳过写入')
        return
    end

    write_chapters(merged)
    local readback = mp.get_property_native('chapter-list') or {}
    local ours = find_subsequence(readback, added)
    local baseline_kept = #current == 0 or find_subsequence(readback, current) ~= nil
    if not ours or not baseline_kept then
        -- 典型场景：流不可 seek 时 mpv 只保留第一个章节。保留残缺章节比
        -- 直接放弃更糟，回滚到注入前并让渡本次文件。
        write_chapters(current)
        state.identity = identity
        state.yielded = true
        msg.warn('注入未完整生效，已回滚（当前媒体可能不可 seek）')
        return
    end

    state.identity = identity
    state.owns = true
    state.injected = copy_chapters(added)
    msg.info(string.format('已注入 %d 个章节（注入前 %d，现有 %d）',
        #added, #current, #readback))
end

local schedule

local function apply_enabled(enabled, announce)
    enabled = enabled == true
    if o.enabled == enabled then return end
    o.enabled = enabled
    if enabled then
        schedule('enabled')
    else
        remove_ours()
    end
    if announce then
        mp.osd_message(i18n.t(enabled and 'B站视频章节：开' or 'B站视频章节：关'), 2)
    end
end

local function toggle()
    local next_value = not o.enabled
    mp.set_property_bool('user-data/bilibili-chapters/enabled', next_value)
    apply_enabled(next_value, true)
end

schedule = function(reason)
    state.generation = state.generation + 1
    local generation = state.generation
    if state.timer then
        state.timer:kill()
        state.timer = nil
    end
    state.timer = mp.add_timeout(0.08, function()
        state.timer = nil
        if generation ~= state.generation then return end
        if not o.enabled then
            remove_ours()
            return
        end
        if not state.file_loaded then return end
        if not mp.get_property_bool('seekable', false) then
            debug('当前媒体不可 seek，等待 seekable 后重试')
            return
        end
        local identity, content_type = current_identity()
        if identity == '' then
            -- 非 B 站普通 BV：文件切换时 mpv 已重置章节列表，这里只清理
            -- 本脚本的所有权记录，不主动改写章节。
            clear_ownership()
            debug('非 B 站普通 BV（' .. tostring(content_type) .. '），不注入')
            return
        end
        if identity ~= state.identity then
            -- 新视频/新分P：旧列表已由 mpv 重置；允许重新注入。
            clear_ownership()
            state.yielded = false
            state.identity = identity
        end
        if state.yielded then return end
        local chapters = read_chapters()
        if #chapters == 0 then
            -- 可能是切档/重新解析的中间态，不清除正在显示的章节；文件
            -- 切换时 mpv 会重置列表，显式关闭开关会走 remove_ours()。
            debug('当前解析结果没有章节')
            return
        end
        inject(identity, chapters)
    end)
end

mp.register_event('start-file', function()
    state.file_loaded = false
    state.identity = ''
    state.yielded = false
    clear_ownership()
    state.generation = state.generation + 1
    if state.timer then
        state.timer:kill()
        state.timer = nil
    end
end)

mp.register_event('file-loaded', function()
    state.file_loaded = true
    if o.enabled then schedule('file-loaded') end
end)

mp.register_event('end-file', function()
    state.file_loaded = false
    clear_ownership()
    state.generation = state.generation + 1
    if state.timer then
        state.timer:kill()
        state.timer = nil
    end
end)

-- 所有权监控：不是自己写入的变化，只要无法完整识别注入序列就让渡。
mp.observe_property('chapter-list', 'native', function(_, value)
    if state.writing or not state.owns then return end
    if not find_subsequence(value or {}, state.injected or {}) then
        msg.info('章节列表已被其它脚本或用户改写；本文件内不再维护')
        state.yielded = true
        clear_ownership()
    end
end)

mp.observe_property('user-data/online-media/chapters-json', 'string', function(_, value)
    if not o.enabled or not state.file_loaded then return end
    if type(value) ~= 'string' then return end
    schedule('chapters-data')
end)

mp.observe_property('user-data/online-media/canonical-url', 'string', function()
    if o.enabled and state.file_loaded then schedule('identity') end
end)

mp.observe_property('seekable', 'bool', function(_, value)
    if value and o.enabled and state.file_loaded then schedule('seekable') end
end)

mp.observe_property('user-data/bilibili-chapters/enabled', 'bool', function(_, value)
    if value == nil then return end
    apply_enabled(value, false)
end)
mp.set_property_bool('user-data/bilibili-chapters/enabled', o.enabled == true)

mp.add_key_binding(nil, 'toggle', toggle)
mp.register_script_message('toggle', toggle)
