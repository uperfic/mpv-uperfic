local mp = require 'mp'
local options = require 'mp.options'
local utils = require 'mp.utils'
local msg = require 'mp.msg'
local i18n = dofile(mp.command_native({'expand-path', '~~/script-modules/uperfic-i18n.lua'}))
local script_source = debug.getinfo(1, 'S').source:gsub('^@', '')
local script_directory = script_source:match('^(.*)[/\\][^/\\]+$') or '.'
local maintenance = dofile(utils.join_path(script_directory, '../script-modules/online-media-maintenance.lua'))
local platform = dofile(mp.command_native({'expand-path', '~~/script-modules/uperfic-platform.lua'}))
local o = {enabled = true, python_runtime = '~~/online-media/runtime/python3'}
options.read_options(o, 'cache_maintenance')

local worker, refresh_menu
local current = {phase='idle'}
local script = mp.get_script_name()
local menu_type = 'cache-manager'
local menu_open, generation = false, 0
local opening_scan, feedback, save_warning = false, nil, nil
local awaiting_refresh = false

local function publish()
    mp.set_property_native('user-data/cache-maintenance/enabled', o.enabled == true)
    mp.set_property_native('user-data/cache-maintenance/status', {
        phase=current.phase or 'idle', manual=current.manual == true,
        pending=current.pending == true,
        statistics_available=type(current.snapshot)=='table',
        statistics_complete=type(current.snapshot)=='table' and current.snapshot.complete==true,
    })
end
worker = maintenance.new({
    mp=mp, utils=utils, msg=msg, enabled=function() return o.enabled end,
    paths=function()
        return {
            python=platform.python_runtime(mp.command_native({'expand-path', o.python_runtime})),
            helper=mp.command_native({'expand-path', '~~/online-media/cache_maintenance.py'}),
            config=mp.command_native({'expand-path', '~~/'}),
        }
    end,
    on_update=function(value)
        if type(value) == 'table' then current = value end
        publish()
        if refresh_menu then refresh_menu() end
    end,
})

local output
local function persist_enabled(enabled)
    -- Only a deliberate click touches this small config. The established
    -- subtitle output helper supplies sibling staging and atomic replacement.
    local path = mp.command_native({'expand-path', '~~/script-opts/cache_maintenance.conf'})
    if type(path) ~= 'string' or path == '' then return false end
    local function read()
        local file = io.open(path, 'rb')
        if not file then return nil end
        local data = file:read(65537)
        file:close()
        if not data or #data > 65536 then return nil end
        return data
    end
    local previous = read()
    if previous == nil then return false end
    local serialized = enabled and 'yes' or 'no'
    local bom = previous:sub(1, 3) == '\239\187\191' and previous:sub(1, 3) or ''
    local line_ending = previous:find('\r\n', 1, true) and '\r\n' or '\n'
    local content, count = ('\n' .. previous:sub(#bom + 1)):gsub(
        '([\r\n])([ \t]*enabled[ \t]*=[ \t]*)([^\r\n]*)',
        function(newline, prefix, tail)
            local comment = tail:match('#.*$')
            -- mp.options does not accept inline comments on boolean values.
            -- Preserve such comments on their own line so the next launch can
            -- read the remembered value as an exact yes/no token.
            if comment then
                local indent = prefix:match('^[ \t]*') or ''
                return newline .. indent .. comment .. line_ending .. prefix .. serialized
            end
            return newline .. prefix .. serialized .. (tail:match('[ \t]*$') or '')
        end)
    content = bom .. content:sub(2)
    if count == 0 then
        local newline = line_ending
        if content ~= '' and not content:match('[\r\n]$') then content = content .. newline end
        content = content .. 'enabled=' .. serialized .. newline
    end
    if content == previous then return true end
    if not output then
        local ok, value = pcall(dofile, utils.join_path(script_directory, '../script-modules/subtitle-output.lua'))
        if not ok then return false end
        output = value
    end
    local temporary = output.reserve(path, '.tmp', 'cache-maintenance')
    if not temporary then return false end
    local file = io.open(temporary, 'wb')
    if not file then output.discard(temporary); return false end
    local written = file:write(content)
    local closed = file:close()
    if not written or not closed or read() ~= previous then
        output.discard(temporary)
        return false
    end
    local ok, committed = pcall(output.commit, temporary, path)
    if not ok or not committed then output.discard(temporary); return false end
    return true
end


local function t(value, ...) return i18n.t(value, ...) end
local function number(value)
    return type(value) == 'number' and value == value and value >= 0 and value < math.huge and value or 0
end
local function size(value)
    value = number(value)
    if value < 1000 then return string.format('%d B', value) end
    if value < 1000000 then return string.format('%.1f KB', value/1000) end
    if value < 1000000000 then return string.format('%.1f MB', value/1000000) end
    return string.format('%.2f GB', value/1000000000)
end
local function row(title, hint, value, extra)
    local item = {title=t(title), hint=hint, value=value, selectable=value ~= nil}
    for key, entry in pairs(extra or {}) do item[key] = entry end
    return item
end
local function items_for_page()
    local cached = type(current.snapshot) == 'table' and current.snapshot or nil
    local summary = cached and type(cached.summary) == 'table' and cached.summary or nil
    local bytes = summary and number(summary.cleanable_bytes) or 0
    local complete = summary and summary.complete == true
    local job = current.manual or current.pending or current.phase == 'cleaning'
    local scanning = opening_scan or current.phase == 'scanning'
    local caption = summary and not complete and bytes > 0 and '已确认可清理' or '可清理缓存'
    local amount = summary and (complete or bytes > 0) and size(bytes) or t('暂无法统计')
    local numeric = summary and (complete or bytes > 0)
    local action = current.idle == false and '空闲后清理' or '一键清理'
    local value = 'clean'
    local completed = feedback and feedback.status == 'complete' and feedback.complete == true
    local failed = feedback and feedback.status ~= 'cancelled' and not completed
    if job and not completed then
        caption = current.phase == 'waiting-idle' and '等待空闲后清理'
            or current.phase == 'waiting-busy' and '等待其他任务结束'
            or current.phase == 'retry-wait' and '稍后继续清理' or '正在清理'
        if current.phase == 'cleaning' then
            amount = size(type(current.progress) == 'table' and current.progress.removed_bytes or 0)
            numeric = true
        end
        action = current.phase == 'waiting-idle' and '取消等待' or '取消清理'
        value = 'cancel'
    elseif scanning and not feedback then
        caption, amount, numeric = '可清理缓存', t('正在计算…'), false
        action, value = '一键清理', nil
    elseif feedback then
        -- Only the result of this panel's deliberate cleanup is shown here.
        -- Old automatic batches and incomplete scan totals are not mixed in.
        local removed = number(feedback.removed_bytes)
        if completed then
            -- Keep this deliberate action's receipt until the panel is reopened.
            -- A background capacity refresh must not turn it into a new action.
            caption, amount, numeric = '本次已清理', size(removed), true
            action, value = '✓ 清理完成', nil
        else
            caption = feedback.status == 'cancelled' and '清理已取消'
                or removed > 0 and '部分缓存未清理' or '清理未完成，请重试'
            if removed > 0 then amount, numeric = t('已清理 %s', size(removed)), false end
            if failed then action, value = '重试', 'clean' end
        end
    elseif current.phase == 'error' or current.error then
        caption, amount, numeric = '缓存统计暂不可用', t('请稍后重试'), false
        action, value = '重试', 'scan'
    end
    if feedback and awaiting_refresh and not job and not completed then
        action, value = '正在更新…', nil
    elseif not job and not scanning and value == 'clean' and complete and bytes == 0 and not failed then
        action, value = '暂时无需清理', nil
    end
    if not summary and not job and not scanning and value == 'clean' then action, value = '重试', 'scan' end
    if not summary and caption == '已确认可清理' then caption = '可清理缓存' end
    return {
        row(caption, nil, nil, {align='center', opacity=0.82, hide_separator=true}),
        row(amount, nil, nil, {align='center', bold=numeric == true, cache_capacity=numeric == true, hide_separator=true}),
        row(action, nil, value, {align='center', bold=false, active=value ~= nil, cache_primary=true, separator=true}),
        row('自动清理', t(save_warning and '仅本次生效' or o.enabled and '已开启' or '已关闭'), 'toggle'),
    }, t('缓存清理')
end
local function show(update)
    local items, title = items_for_page()
    mp.commandv('script-message-to', 'uosc', update and 'update-menu' or 'open-menu', utils.format_json({
        type=menu_type, title=title, items=items, search_style='disabled',
        min_width=280, uniform_title_size=true, hint_max_ratio=0.5,
        callback={script, 'menu-event', tostring(generation)},
    }))
end
refresh_menu = function() if menu_open then show(true) end end
local function run(name)
    if type(worker[name]) ~= 'function' then return end
    local callback
    if name == 'scan' then
        opening_scan = true
        callback = function()
            opening_scan = false
            refresh_menu()
        end
    elseif name == 'clean' then
        feedback = nil
        callback = function(_, result)
            feedback = type(result) == 'table' and result or {status='error',complete=false}
            -- Attach to the scheduler's automatic post-clean scan. The receipt
            -- stays visible; only an incomplete result needs a retry action.
            if feedback.status ~= 'cancelled' then
                awaiting_refresh = true
                worker.scan(function() awaiting_refresh=false; refresh_menu() end)
            end
            refresh_menu()
        end
    end
    local ok, accepted = pcall(worker[name], callback)
    if not ok or accepted == false then
        opening_scan = false
        mp.osd_message(t('缓存维护暂不可用，请稍后重试'), 3)
    end
    if type(worker.get_state) == 'function' then current = worker.get_state() end
    refresh_menu()
end
local function set_enabled(enabled)
    if enabled == o.enabled then publish(); refresh_menu(); return end
    o.enabled = enabled
    worker.enabled_changed()
    local ok, saved = pcall(persist_enabled, enabled)
    save_warning = not (ok and saved)
    publish(); refresh_menu()
    local message = t('自动清理：') .. t(enabled and '开' or '关')
    if not save_warning then mp.osd_message(message .. t('（仅空闲运行）'), 2)
    else
        mp.osd_message(message .. t('（设置未保存，重启后恢复）'), 4)
        msg.warn('preference changed for this session only')
    end
end
mp.register_script_message('open', function()
    generation = generation + 1; menu_open = true; feedback = nil
    if type(worker.get_state) == 'function' then current = worker.get_state() end
    show(false)
    if not current.active and not current.pending and not current.manual then run('scan') end
end)
mp.register_script_message('menu-event', function(expected, raw)
    if expected ~= tostring(generation) or type(raw) ~= 'string' or #raw > 16384 then return end
    local event = utils.parse_json(raw)
    if type(event) ~= 'table' then return end
    if event.type == 'close' then menu_open = false; return end
    if not menu_open or event.type ~= 'activate' or event.action or event.modifiers then return end
    local value = event.value
    -- Ignore delayed clicks on an action that has since become unavailable.
    local allowed = false
    for _, item in ipairs(items_for_page()) do
        if item.value == value and item.selectable then allowed = true; break end
    end
    if not allowed then return end
    if value == 'toggle' then set_enabled(not o.enabled)
    elseif value == 'scan' or value == 'clean' or value == 'cancel' then run(value) end
end)
-- Old shortcuts and scripted preferences retain their deliberate toggle semantics.
mp.register_script_message('toggle', function() set_enabled(not o.enabled) end)
mp.register_script_message('set', function(value)
    if value == 'yes' or value == 'on' or value == 'true' or value == '1' then set_enabled(true)
    elseif value == 'no' or value == 'off' or value == 'false' or value == '0' then set_enabled(false)
    else mp.osd_message(t('自动清理：开关参数应为 yes 或 no'), 3) end
end)
if type(worker.get_state) == 'function' then current = worker.get_state() end
publish()
mp.observe_property('idle-active', 'bool', worker.idle_changed)
mp.register_event('start-file', worker.start_file)
mp.register_event('shutdown', function() menu_open=false; worker.shutdown() end)
