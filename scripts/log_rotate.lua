-- log_rotate.lua
-- 日志体积与级别控制。
--
-- mpv 每次设置 --log-file 都会以覆盖方式（fopen "wb"）打开文件，而日志文件
-- 又不受 --msg-level 影响，默认会写入 verbose/debug 的全部消息。因此不能
-- 在 mpv 打开的文件上原地过滤，否则重新打开时内容会被截断。
--
-- 这里采用“原始文件 + 清理文件”的管线：
--   1. mpv 只写 raw_log_file（默认 state/logs/mpv.raw.log）
--   2. 本脚本定期关闭 raw、按 level/module_levels 过滤后追加到 log_file
--   3. 清空 raw 并重新交给 mpv；log_file 只由本脚本追加
--   4. log_file 超过 max_size_mb 时滚动，保留最近 keep 份
-- 这样日志文件既能保留错误上下文，又不会把 trace/debug 全部写进去。

local mp = require 'mp'
local msg = require 'mp.msg'
local utils = require 'mp.utils'
local options = require 'mp.options'

local o = {
    -- 最终日志路径，~~ 会自动展开
    log_file = "~~/state/logs/mpv.log",
    -- mpv 直接写入的原始日志；由脚本消费后清空
    raw_log_file = "~~/state/logs/mpv.raw.log",
    -- 总共保留几份日志（含当前），最小 2
    keep = 3,
    -- 单份日志超过该大小（MB）时滚动；0 表示不限制
    max_size_mb = 8,
    -- 大小检查与过滤间隔（秒）
    check_interval = 20,
    -- 写入日志文件的最低级别：trace/debug/verbose/status/info/warn/error/fatal/no
    level = "info",
    -- 按模块覆盖级别，格式 module=level,module2=level2
    module_levels = "auto_profiles=warn,sub/ass=error",
    -- 是否按级别过滤；no 时 mpv 直接写 log_file，只做滚动
    filter = true,
}

options.read_options(o, "log_rotate")

-- ── 级别与过滤 ────────────────────────────────────────────────────────────
-- 这部分原先在 script-modules/uperfic-log.lua，现统一放在本脚本内，避免日志
-- 逻辑分散在多个文件。

-- 从详细到静默；消息等级 >= 阈值时保留。
local RANKS = {
    trace = 0, debug = 1, verbose = 2, status = 3,
    info = 4, warn = 5, error = 6, fatal = 7, no = 8,
}
local ALIASES = {
    t = "trace", d = "debug", v = "verbose", s = "status",
    i = "info", w = "warn", e = "error", f = "fatal", n = "no",
}

local function normalize_level(level)
    local value = tostring(level or ""):match("^%s*(.-)%s*$") or ""
    value = value:lower()
    if RANKS[value] then return value end
    return ALIASES[value]
end

-- 接受 "module=level,module2=level2"，允许等号与逗号两侧空白。
local function parse_overrides(text)
    local result = {}
    for item in tostring(text or ""):gmatch("[^,]+") do
        local name, level = item:match("^%s*([^=]-)%s*=%s*([%w]+)%s*$")
        local normalized = level and normalize_level(level)
        if name and name ~= "" and normalized then
            result[name] = normalized
        end
    end
    return result
end

-- 保留 mpv 的 "[time][level][module]" 行；不带前缀的续行跟随上一行，
-- 避免把多行诊断信息截成半截。
local function filter_lines(data, level, override_levels)
    local default_rank = RANKS[normalize_level(level) or "info"]
    local override_ranks = {}
    for name, value in pairs(override_levels or {}) do
        override_ranks[name] = RANKS[normalize_level(value) or "info"]
    end

    local output, kept, dropped = {}, 0, 0
    local last_kept = false
    local position = 1
    while position <= #data do
        local newline = data:find("\n", position, true)
        local line
        if newline then
            line = data:sub(position, newline)
            position = newline + 1
        else
            line = data:sub(position)
            position = #data + 1
        end

        local level_token, module = line:match("^%[[^%]]*%]%[([%a]+)%]%[([^%]]*)%]")
        local keep
        if level_token and module then
            local rank = RANKS[normalize_level(level_token) or "info"]
            keep = rank >= (override_ranks[module] or default_rank)
            last_kept = keep
        else
            keep = last_kept
        end

        if keep then
            output[#output + 1] = line
            kept = kept + 1
        else
            dropped = dropped + 1
        end
    end
    return table.concat(output), kept, dropped
end

-- ── 文件与滚动 ────────────────────────────────────────────────────────────

local MB = 1024 * 1024
local keep = math.max(2, math.floor(tonumber(o.keep) or 3))

local function truthy(value)
    return value == true or value == "yes" or value == "true" or value == 1
end

local filter_enabled = truthy(o.filter)
local overrides = parse_overrides(o.module_levels)
local configured_level = normalize_level(o.level) or "info"
local shutting_down = false

-- 把终端与日志文件的级别对齐。日志文件由本脚本过滤；终端仍受 mpv 的
-- --msg-level 控制，运行时切换级别时两处必须一起改，否则 "文件里安静、
-- 终端还在刷屏"。module_levels 的模块覆盖一并带过去。
local function apply_msg_level(level)
    local parts = { "all=" .. level }
    for name, value in pairs(overrides) do
        parts[#parts + 1] = name .. "=" .. value
    end
    local ok, err = pcall(mp.set_property, "msg-level", table.concat(parts, ","))
    if not ok then
        msg.warn("同步 msg-level 失败：" .. tostring(err))
    end
end

-- state/logs/mpv.log -> state/logs/mpv.1.log、state/logs/mpv.2.log …
local function archive_path(path, index)
    local dir, base = path:match("^(.*)/([^/]*)$")
    if not dir then
        dir, base = ".", path
    end
    local stem, ext = base:match("^(.*)(%.[^.]*)$")
    if not stem then
        stem, ext = base, ""
    end
    return string.format("%s/%s.%d%s", dir, stem, index, ext)
end

local function rotate(path)
    -- 历史槽位为 1..keep-1，先删掉即将越界的最旧一份
    os.remove(archive_path(path, keep - 1))
    -- mpv.1.log -> mpv.2.log …（从旧到新，避免覆盖）
    for i = keep - 2, 1, -1 do
        os.rename(archive_path(path, i), archive_path(path, i + 1))
    end
    -- 当前日志成为最新的历史
    os.rename(path, archive_path(path, 1))
end

local platform = dofile(mp.command_native({ 'expand-path', '~~/script-modules/uperfic-platform.lua' }))

local function ensure_parent_dir(file_path)
    local dir = file_path:match("^(.*)[/\\][^/\\]+$")
    if not dir or dir == "" then return end
    local info = utils.file_info(dir)
    if info and info.is_dir then return end
    -- The state tree may not exist yet on a fresh install.
    platform.mkdir_p(dir)
end

local function read_file(file_path)
    local file, open_error = io.open(file_path, "rb")
    if not file then return nil, open_error end
    local data = file:read("*a")
    file:close()
    return data
end

local function append_file(target, data)
    if data == nil or data == "" then return true end
    local file, open_error = io.open(target, "ab")
    if not file then return nil, open_error end
    local written, write_error = file:write(data)
    file:close()
    if not written then return nil, write_error end
    return true
end

local log_path = mp.command_native({"expand-path", o.log_file})
local raw_path = mp.command_native({"expand-path", o.raw_log_file})
local current = mp.get_property("log-file", "")
local explicit_lock = current ~= ""

-- 命令行/用户显式指定 log-file 时尊重原路径，不在该文件上做过滤。
-- 过滤依赖“关闭 raw 后清空再重新打开”的管线，直接改写会被 mpv 截断。
if explicit_lock then
    if filter_enabled then
        msg.warn("已指定 log-file，日志级别过滤自动关闭：" .. tostring(current))
    end
    filter_enabled = false
    log_path = mp.command_native({"expand-path", current})
end

local pipeline = filter_enabled
if pipeline and raw_path == log_path then
    -- 防止用户把两个路径配成同一个文件，否则消费 raw 时会丢掉最终日志
    raw_path = raw_path .. ".raw"
end

ensure_parent_dir(log_path)
if pipeline then ensure_parent_dir(raw_path) end

-- 把 raw 中已有的低级别行过滤后追加到最终日志。
local function consume_raw()
    local info = utils.file_info(raw_path)
    if not info or info.is_dir or (info.size or 0) == 0 then return true, 0 end

    local data, read_error = read_file(raw_path)
    if not data or data == "" then return false, read_error end

    local filtered, _, dropped = filter_lines(data, configured_level, overrides)
    local ok, append_error = append_file(log_path, filtered)
    if not ok then return false, append_error end
    return true, dropped
end

-- 关闭 mpv 的写入句柄，消费 raw，然后重新打开一个空的 raw。
local function flush_raw()
    if not pipeline then return false end
    mp.set_property("log-file", "")
    local ok, dropped = consume_raw()
    os.remove(raw_path)
    if not shutting_down then mp.set_property("log-file", raw_path) end
    if not ok then return false, dropped end
    return true, dropped
end

local function rotate_if_needed()
    local limit = tonumber(o.max_size_mb) or 0
    if limit <= 0 then return false end
    limit = limit * MB
    local info = utils.file_info(log_path)
    if not info or info.is_dir or (info.size or 0) <= limit then return false end
    rotate(log_path)
    return true
end

-- 初始化
if pipeline then
    -- 上次异常退出可能留下未消费的 raw：先并入旧日志，再滚动。
    consume_raw()
    os.remove(raw_path)
    local info = utils.file_info(log_path)
    if info and not info.is_dir and info.size > 0 then
        rotate(log_path)
    end
    mp.set_property("log-file", raw_path)
    -- 让终端输出与日志文件使用同一级别（module_levels 覆盖也同步）。
    apply_msg_level(configured_level)
    msg.verbose(string.format("日志级别过滤已启用：%s", configured_level))
else
    local info = utils.file_info(log_path)
    if not explicit_lock and info and not info.is_dir and info.size > 0 then
        rotate(log_path)
    elseif explicit_lock then
        msg.info("使用外部指定的日志路径：" .. log_path)
    end
    if not explicit_lock then
        mp.set_property("log-file", log_path)
    end
    msg.info("日志级别过滤已关闭，日志将保留全部级别")
end

local interval = math.max(5, tonumber(o.check_interval) or 20)
mp.add_periodic_timer(interval, function()
    if pipeline then
        local ok, dropped = flush_raw()
        if not ok then
            msg.warn("日志过滤失败：" .. tostring(dropped))
        elseif dropped and dropped > 0 then
            msg.verbose(string.format("日志级别过滤：丢弃 %d 行低级别记录", dropped))
        end
        if rotate_if_needed() then
            msg.warn(string.format("日志超过 %.1f MB，已滚动到 %s",
                tonumber(o.max_size_mb) or 0, archive_path(log_path, 1)))
        end
    elseif not explicit_lock and rotate_if_needed() then
        mp.set_property("log-file", log_path)
        msg.warn(string.format("日志超过 %.1f MB，已滚动到 %s",
            tonumber(o.max_size_mb) or 0, archive_path(log_path, 1)))
    end
end)

mp.register_script_message("set-level", function(value)
    local level = normalize_level(value)
    if not level then
        msg.warn("未知日志级别：" .. tostring(value))
        return
    end
    local dropped
    if pipeline then
        local ok
        -- 先用旧级别消费已缓冲的 raw，再切换，避免历史行被新级别追溯保留。
        ok, dropped = flush_raw()
        if not ok then msg.warn("日志过滤失败：" .. tostring(dropped)) end
    end
    configured_level = level
    -- 即使关闭了文件过滤，也让终端的 msg-level 跟随用户选择。
    apply_msg_level(level)
    if dropped and dropped > 0 then
        msg.info(string.format("日志级别已切换为 %s（丢弃 %d 行）", level, dropped))
    else
        msg.info("日志级别已切换为 " .. level)
    end
    mp.osd_message("日志级别: " .. level, 2)
end)

mp.register_script_message("status", function()
    local clean = utils.file_info(log_path)
    local raw = pipeline and utils.file_info(raw_path) or nil
    local text = string.format("日志：%s · 级别 %s · %.2f MB · raw %.2f MB · 保留 %d 份",
        log_path, configured_level,
        (clean and not clean.is_dir and clean.size or 0) / MB,
        (raw and not raw.is_dir and raw.size or 0) / MB, keep)
    msg.info(text)
    mp.osd_message(string.format("日志级别: %s · 已用 %.2f MB · 保留 %d 份",
        configured_level, (clean and not clean.is_dir and clean.size or 0) / MB, keep), 2)
end)

mp.register_event("shutdown", function()
    shutting_down = true
    if pipeline then flush_raw() end
end)
