-- A separate prepare transaction: resolving a new URL must not mutate the
-- currently playing item's state or the quality-switch transaction.
local M = {}

local messages = {
    unavailable = '链接播放组件尚未就绪，请重启播放器后重试',
    unsupported = '暂不支持这个链接，请使用受支持的视频或直播页面',
    busy = '另一个链接正在准备，请先取消或稍后重试',
    resolve_failed = '链接解析失败，请检查链接、电脑网络或对应账号状态',
    timeout = '链接准备超时，当前播放保持不变，请稍后重试',
    probe_failed = '视频或音频线路暂不可用，当前播放保持不变',
    cancelled = '链接准备已取消，当前播放保持不变',
    changed = '影片或连接已变化，请重新提交链接',
    expired = '链接准备结果已过期，请重新提交',
}

local function bounded_title(value)
    local text = tostring(value or ''):gsub('[%z\1-\31\127]', ' ')
    -- Bound by UTF-8 characters, without cutting a character in half.
    local parts = {}
    for character in text:gmatch('[%z\1-\127\194-\244][\128-\191]*') do
        if #parts >= 300 then break end
        parts[#parts + 1] = character
    end
    return table.concat(parts)
end

local function valid_id(value)
    return type(value) == 'string' and #value >= 8 and #value <= 80
        and value:match('^[A-Za-z0-9_-]+$') ~= nil
end

local function valid_scope(value)
    return type(value) == 'string' and #value == 16
        and value:match('^[a-f0-9]+$') ~= nil
end

function M.new(env)
    local mp, utils = env.mp, env.utils
    local current, scope, serial = nil, '', 0
    local submitted = {}
    local cancelled, cancel_order = {}, {}

    local function reply(request, data)
        if request and type(request.id) == 'string' then env.reply(request, data) end
    end
    local function error_data(code)
        return {state = 'error', code = code, message = messages[code] or messages.resolve_failed}
    end
    local function clean_handles(job)
        if job.timer then job.timer:kill(); job.timer = nil end
        local request = job.request
        job.request = nil
        if job.temp then os.remove(job.temp); job.temp = nil end
        if request then pcall(mp.abort_async_command, request) end
    end
    local function retire(code)
        local job = current
        if not job then return end
        current = nil
        clean_handles(job)
        if job.phase ~= 'ready' then reply(job.rpc, error_data(code or 'cancelled')) end
    end
    local function owns(job)
        return current == job and job.scope == scope
            and job.generation == env.generation() and env.active()
    end
    local function fail(job, code)
        if current ~= job then return end
        current = nil
        clean_handles(job)
        reply(job.rpc, error_data(code))
    end
    local function media_url(value)
        return type(value) == 'string' and #value <= 32768
            and value:match('^https?://[^/%s]+') and not value:find('[%z\1-\32\127]')
    end
    local function ready_data(job)
        return {state = 'ready', ticket = job.ticket, title = job.title, platform = job.platform}
    end
    local function mark_ready(job, descriptor, index)
        if not owns(job) then return end
        clean_handles(job)
        job.phase = 'ready'
        job.descriptor, job.index = descriptor, index
        job.title = bounded_title(descriptor.title)
        job.platform = tostring(descriptor.platform or job.route.platform)
        job.expires = mp.get_time() + 30
        job.timer = mp.add_timeout(30, function()
            if current == job then retire('expired') end
        end)
        reply(job.rpc, ready_data(job))
        job.rpc = nil
    end

    local probe_next
    probe_next = function(job, descriptor, picks, position)
        if not owns(job) then return end
        local remaining = job.deadline - mp.get_time()
        if remaining <= 0 then fail(job, 'timeout'); return end
        local pick = picks[position]
        if not pick then fail(job, 'probe_failed'); return end
        local candidate = descriptor.candidates[pick]
        local live = descriptor.content_type == 'live' or job.route.content_type == 'live'
        local timeout = math.max(2, math.min(10, tonumber(env.probe_timeout) or 6))
        if live then timeout = math.min(timeout, 4) end
        timeout = math.min(timeout, remaining)
        local platform = tostring(descriptor.platform or job.route.platform)
        local proxy = env.candidate_proxy(platform, candidate.http_proxy)
        local payload = {url = candidate.url, headers = candidate.headers or {}, proxy = proxy,
            insecure = env.candidate_insecure(platform, proxy), timeout = timeout,
            bytes = math.max(4096, math.min(65536, tonumber(env.probe_bytes) or 65536)),
            method = platform == 'douyu' and 'HEAD' or 'GET'}
        if type(candidate.audio_url) == 'string' and candidate.audio_url ~= '' then
            if not media_url(candidate.audio_url) then probe_next(job, descriptor, picks, position + 1); return end
            payload.audio_url = candidate.audio_url
            payload.audio_headers = candidate.audio_headers or candidate.headers or {}
        end
        local temp = env.temp_path(env.token())
        local handle = io.open(temp, 'wb')
        if not handle then fail(job, 'unavailable'); return end
        local written = handle:write(utils.format_json(payload))
        local closed = handle:close()
        if not written or not closed then os.remove(temp); fail(job, 'unavailable'); return end
        job.temp = temp
        job.phase = 'probing'
        job.probe_serial = job.probe_serial + 1
        local attempt = job.probe_serial
        local budget = math.min(remaining, timeout + 1)
        local deadline = mp.get_time() + budget
        local function complete(result, timed_out)
            if not owns(job) or job.probe_serial ~= attempt then return end
            job.probe_serial = job.probe_serial + 1
            clean_handles(job)
            if not timed_out and mp.get_time() < deadline and type(result) == 'table' and result.ok == true then
                mark_ready(job, descriptor, pick)
            else
                probe_next(job, descriptor, picks, position + 1)
            end
        end
        job.request = mp.command_native_async({name = 'subprocess', playback_only = false,
            capture_stdout = true, capture_stderr = true,
            args = {env.python, env.probe, '--request', temp}}, function(_, result)
            if current ~= job then return end
            job.request = nil
            complete(result and utils.parse_json(result.stdout or '') or nil, false)
        end)
        job.timer = mp.add_timeout(budget, function() complete(nil, true) end)
    end

    local function prepare(request)
        if cancelled[request.request_id] then reply(request, error_data('cancelled')); return end
        if not env.available() then reply(request, error_data('unavailable')); return end
        local url = request.url
        if type(url) ~= 'string' or #url > 4096 or url:find('[%z\1-\32\127]') then
            reply(request, error_data('unsupported')); return
        end
        local route = env.router.classify(url)
        if not route then reply(request, error_data('unsupported')); return end
        if current then
            if current.id == request.request_id and current.url == url and current.phase == 'ready'
                    and owns(current) and mp.get_time() < current.expires then
                reply(request, ready_data(current)); return
            end
            reply(request, error_data('busy')); return
        end
        local resolver, extra = env.resolver_plan(route.kind)
        if not env.file_exists(env.python) or not env.file_exists(env.probe) or not env.file_exists(resolver) then
            reply(request, error_data('unavailable')); return
        end
        serial = serial + 1
        local job = {id = request.request_id, rpc = request, scope = scope, url = url,
            route = route, phase = 'resolving', generation = env.generation(),
            deadline = mp.get_time() + 100, probe_serial = 0, ticket = env.token(), serial = serial}
        current = job
        local args = {env.python, resolver, '--kind', route.kind, '--url', url,
            '--timeout', tostring(env.resolver_timeout), '--max-candidates', tostring(env.max_candidates)}
        for _, value in ipairs(extra or {}) do args[#args + 1] = value end
        local cookie = env.account_cookie(route.kind)
        if cookie then args[#args + 1] = '--cookie-file'; args[#args + 1] = cookie end
        job.request = mp.command_native_async({name = 'subprocess', playback_only = false,
            capture_stdout = true, capture_stderr = true, args = args}, function(_, result)
            if not owns(job) then return end
            job.request = nil
            clean_handles(job)
            if mp.get_time() >= job.deadline then fail(job, 'timeout'); return end
            local descriptor = result and utils.parse_json(result.stdout or '') or nil
            if type(descriptor) ~= 'table' or descriptor.ok ~= true or type(descriptor.candidates) ~= 'table'
                    or #descriptor.candidates == 0 or descriptor.platform ~= route.platform then
                fail(job, 'resolve_failed'); return
            end
            if type(descriptor.candidates[1]) ~= 'table' then fail(job, 'resolve_failed'); return end
            local picks, quality = {}, tostring(descriptor.candidates[1].quality_id or '')
            for index, candidate in ipairs(descriptor.candidates) do
                if type(candidate) == 'table' and media_url(candidate.url)
                        and tostring(candidate.quality_id or '') == quality then
                    picks[#picks + 1] = index
                end
            end
            probe_next(job, descriptor, picks, 1)
        end)
        job.timer = mp.add_timeout(math.max(5, math.min(90, env.resolver_budget(route.kind))), function()
            if owns(job) then fail(job, 'timeout') end
        end)
    end

    local self = {}
    function self.reset(new_scope)
        retire('changed')
        scope = valid_scope(new_scope) and new_scope or ''
        submitted = {}
        cancelled, cancel_order = {}, {}
    end
    function self.cancel(target, cancel_scope)
        if cancel_scope ~= scope then return end
        if valid_id(target) and not cancelled[target] then
            cancelled[target] = true
            cancel_order[#cancel_order + 1] = target
            if #cancel_order > 128 then cancelled[table.remove(cancel_order, 1)] = nil end
        end
        if current and current.id == target then retire('cancelled') end
    end
    function self.start_file()
        retire('changed')
    end
    function self.request(request)
        if type(request) ~= 'table' then return end
        if request.action == 'reset' then self.reset(request.scope); return end
        if request.action == 'cancel' then self.cancel(request.request_id, request.scope); return end
        if request.scope ~= scope or scope == '' or not valid_id(request.request_id) or not env.active() then
            reply(request, error_data('changed')); return
        end
        if request.action == 'prepare' then prepare(request); return end
        if request.action ~= 'commit' then reply(request, error_data('unsupported')); return end
        local old = submitted[request.request_id]
        if old and old.ticket == request.ticket then reply(request, {state = 'submitted', title = old.title}); return end
        local job = current
        if not job or job.id ~= request.request_id or job.ticket ~= request.ticket or job.phase ~= 'ready' then
            reply(request, error_data('expired')); return
        end
        if not owns(job) then retire('changed'); reply(request, error_data('changed')); return end
        if mp.get_time() >= job.expires then retire('expired'); reply(request, error_data('expired')); return end
        current = nil
        clean_handles(job)
        submitted = {[job.id] = {ticket = job.ticket, title = job.title}}
        -- The opaque ticket is consumed before dispatch. Even duplicate or late
        -- callbacks cannot replace the playlist for a second time.
        env.commit(job.url, job.descriptor, job.index, job.generation)
        reply(request, {state = 'submitted', title = job.title})
    end
    function self.shutdown()
        self.reset('')
    end
    return self
end

return M
