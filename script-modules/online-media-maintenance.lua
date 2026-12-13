-- Cache scans are explicit and read-only; cache removal is always idle-only.
local M = {}

function M.new(env)
    local mp, utils = env.mp, env.utils
    local START_DELAY, IDLE_DELAY, INTERVAL = 30, 30, 6 * 3600
    local RETRY_DELAY, MAX_RETRIES, MAX_BATCHES = 30, 3, 256
    local not_before = mp.get_time() + START_DELAY
    local next_auto = not_before
    local idle_since = mp.get_property_bool('idle-active', false) and mp.get_time() or nil
    local playback_started = false
    local closed, ticket, wake, watchdog, request = false, 0
    local phase, failure, snapshot, last_result = 'idle'
    local job, scan_pending, scan_callbacks, scan_retries = nil, false, {}, 0
    local scan_after, job_after = 0, 0
    local self = {}

    local function copy(value)
        if type(value) ~= 'table' then return value end
        local out = {}
        for key, item in pairs(value) do out[key] = copy(item) end
        return out
    end
    local function number(value)
        return type(value) == 'number' and value == value and value >= 0
            and value < math.huge and math.floor(value) or 0
    end
    local function enabled()
        return env.enabled() == true
    end
    local function idle()
        return not playback_started and mp.get_property_bool('idle-active', false)
    end
    local function wall_time()
        return env.wall_time and env.wall_time() or os.time()
    end
    local function kill_timer(timer)
        if timer then timer:kill() end
    end
    local function state()
        return copy({phase = phase, error = failure, idle = idle(), enabled = enabled(),
            manual = job and job.manual == true or false,
            active = request ~= nil, pending = job ~= nil and request == nil,
            snapshot = snapshot, progress = job and job.progress or last_result,
            last_result = last_result})
    end
    local function publish(new_phase, error_code)
        if new_phase then phase = new_phase end
        failure = error_code
        if not closed and type(env.on_update) == 'function' then pcall(env.on_update, state()) end
    end
    local function callbacks(list, success, value)
        for _, callback in ipairs(list) do pcall(callback, success, copy(value)) end
    end
    local function stop_request()
        ticket = ticket + 1
        kill_timer(watchdog); watchdog = nil
        local old = request; request = nil
        if old then pcall(mp.abort_async_command, old.handle) end
    end
    local tick
    local function schedule(delay)
        kill_timer(wake); wake = nil
        if not closed then wake = mp.add_timeout(math.max(1, delay or 1), tick) end
    end
    local function busy()
        local status = mp.get_property('user-data/online-media/status', '')
        local switch = mp.get_property('user-data/online-media/switch-phase', 'idle')
        return status == 'resolving' or status == 'probing'
            or (switch ~= '' and switch ~= 'idle')
    end
    local function available(path)
        if type(path) ~= 'string' or path == '' then return false end
        local ok, info = pcall(utils.file_info, path)
        return ok and info and info.is_file == true
    end
    local function finish_job(status, code, rescan)
        if not job then return end
        local finished = job
        job = nil; job_after = 0
        last_result = copy(finished.progress)
        last_result.finished_at = wall_time()
        last_result.status = status
        last_result.complete = status == 'complete'
        last_result.error = code
        next_auto = mp.get_time() + INTERVAL
        local new_phase = status == 'complete' and 'complete'
            or status == 'cancelled' and 'cancelled' or 'error'
        if rescan then scan_pending = true; scan_after = 0; scan_retries = 0 end
        publish(new_phase, code)
        callbacks(finished.callbacks, status == 'complete', last_result)
    end
    local function scan_finished(success, value, code)
        local waiting = scan_callbacks
        scan_callbacks = {}; scan_pending = false; scan_retries = 0; scan_after = 0
        if success then snapshot = value end
        publish(job and (idle() and 'cleaning' or 'waiting-idle')
            or (last_result and last_result.status == 'complete' and 'complete' or (success and 'idle' or 'error')), code)
        callbacks(waiting, success, success and value or {error = code})
    end
    local function worker_failed(kind, code, retryable)
        if kind == 'scan' then
            if retryable and scan_retries < MAX_RETRIES then
                scan_retries = scan_retries + 1
                scan_after = mp.get_time() + RETRY_DELAY * 2 ^ (scan_retries - 1)
                publish('retry-wait', code); schedule(scan_after - mp.get_time())
            else
                scan_finished(false, nil, code); schedule(1)
            end
        elseif job then
            job.retries = job.retries + 1
            if retryable and job.retries <= MAX_RETRIES then
                job_after = mp.get_time() + RETRY_DELAY * 2 ^ (job.retries - 1)
                publish('retry-wait', code); schedule(job_after - mp.get_time())
            else
                finish_job('error', code, true); schedule(1)
            end
        end
    end
    local function read_result(result)
        if type(result) ~= 'table' or result.status ~= 0 or type(result.stdout) ~= 'string'
            or #result.stdout > 1024 * 1024 then return nil end
        local ok, value = pcall(utils.parse_json, result.stdout)
        return ok and type(value) == 'table' and value or nil
    end
    local function complete_request(kind, success, result)
        local value = success and read_result(result) or nil
        if not value then worker_failed(kind, 'worker-failed', true); return end
        if value.status == 'busy' or value.skipped == 'busy' then
            worker_failed(kind, 'locked', true); return
        end
        if kind == 'scan' then
            if value.mode ~= 'scan' or type(value.summary) ~= 'table'
                or type(value.complete) ~= 'boolean' or type(value.summary.complete) ~= 'boolean' then
                worker_failed(kind, 'invalid-report', false); return
            end
            scan_finished(true, value)
            schedule(1); return
        end
        if not job then return end
        if value.status == 'throttled' or value.skipped == 'throttled' then
            if job.manual and not job.forced_retry then
                -- The user may adopt an automatic request before its throttle
                -- reply arrives. Retry that one request with explicit --force.
                job.forced_retry = true; job.continuation = true
                job_after = mp.get_time() + 1
                publish('cleaning'); schedule(1)
            elseif job.manual then worker_failed(kind, 'throttled', false)
            elseif job.progress.batches == 0 then
                -- A throttle reply is only a due-date check, never a cleanup
                -- receipt. Keep the last actual cleanup result intact.
                job = nil; job_after = 0
                next_auto = mp.get_time() + INTERVAL
                publish(last_result and (last_result.status == 'complete' and 'complete' or 'error') or 'idle',
                    last_result and last_result.error or nil)
                schedule(INTERVAL)
            else
                finish_job('incomplete', 'throttled', true); schedule(1)
            end
            return
        end
        if value.apply ~= true or type(value.complete) ~= 'boolean'
            or type(value.deleted_files) ~= 'number' or type(value.deleted_bytes) ~= 'number' then
            worker_failed(kind, 'invalid-report', false); return
        end
        local progress = job.progress
        progress.batches = progress.batches + 1
        progress.removed_files = progress.removed_files + number(value.deleted_files)
        progress.removed_bytes = progress.removed_bytes + number(value.deleted_bytes)
        progress.skipped = progress.skipped + number(value.retained)
        progress.errors = progress.errors + (type(value.failures) == 'table' and #value.failures or 0)
        job.retries = 0
        local progressed = number(value.deleted_files) > 0 or value.did_advance == true
            or (type(value.progress_token) == 'string' and value.progress_token ~= ''
                and job.progress_token ~= nil and job.progress_token ~= value.progress_token)
        job.progress_token = value.progress_token
        job.no_progress = progressed and 0 or job.no_progress + 1
        local complete = value.complete == true
        if complete then
            finish_job(progress.errors > 0 and 'incomplete' or 'complete',
                progress.errors > 0 and 'some-items-failed' or nil, true)
            schedule(1)
        elseif value.resume_required == false then
            local codes = {['unknown-state'] = true, ['unavailable-root'] = true,
                ['unavailable-temp'] = true, ['state-write-failed'] = true, ['io-error'] = true}
            finish_job('incomplete', codes[value.status] and value.status or 'maintenance-unavailable', true)
            schedule(1)
        elseif job.no_progress >= 3 or progress.batches >= MAX_BATCHES
            or job.active_seconds >= 15 * 60 then
            finish_job('incomplete', job.no_progress >= 3 and 'no-progress' or 'round-limit', true)
            schedule(1)
        else
            job.continuation = true
            job_after = mp.get_time() + 2
            publish(idle() and 'cleaning' or 'waiting-idle')
            schedule(2)
        end
    end
    local function run(kind)
        local ok, paths = pcall(env.paths)
        if not ok or not paths or not available(paths.python) or not available(paths.helper)
            or type(paths.config) ~= 'string' or paths.config == '' then
            worker_failed(kind, 'helper-unavailable', true); return
        end
        local args = {paths.python, paths.helper, '--config-dir', paths.config,
            kind == 'scan' and '--scan' or '--apply', '--time-budget', kind == 'scan' and '1.5' or '0.35',
            '--max-files', kind == 'scan' and '4096' or '128'}
        if kind == 'apply' and job and (job.manual or job.continuation) then args[#args + 1] = '--force' end
        ticket = ticket + 1
        local current = ticket
        local started_at = mp.get_time()
        local started, handle = pcall(mp.command_native_async, {
            name = 'subprocess', playback_only = false,
            capture_stdout = true, capture_stderr = true, args = args,
        }, function(success, result)
            if closed or current ~= ticket then return end
            request = nil; kill_timer(watchdog); watchdog = nil
            if kind == 'apply' and job then
                job.active_seconds = job.active_seconds + math.max(0, mp.get_time() - started_at)
            end
            complete_request(kind, success, result)
        end)
        if not started or not handle then worker_failed(kind, 'worker-unavailable', true); return end
        request = {handle = handle, kind = kind}
        publish(kind == 'scan' and 'scanning' or 'cleaning')
        watchdog = mp.add_timeout(kind == 'scan' and 10 or 5, function()
            if not closed and current == ticket then
                stop_request(); worker_failed(kind, 'worker-timeout', true)
            end
        end)
    end
    local function new_job(manual, callback)
        job = {manual = manual, callbacks = {}, retries = 0, no_progress = 0,
            active_seconds = 0, continuation = false,
            progress = {batches = 0, removed_files = 0, removed_bytes = 0, skipped = 0, errors = 0}}
        if type(callback) == 'function' then job.callbacks[1] = callback end
        job_after = 0
    end

    tick = function()
        wake = nil
        if closed or request then return end
        local now = mp.get_time()
        if scan_pending and now >= scan_after then
            if busy() then publish('waiting-busy'); schedule(RETRY_DELAY); return end
            run('scan'); return
        end
        if job then
            if not job.manual and not enabled() then finish_job('cancelled', 'automatic-disabled', false); return end
            if not idle() then idle_since = nil; publish('waiting-idle'); schedule(RETRY_DELAY); return end
            idle_since = idle_since or now
            local due = math.max(job_after, job.manual and now or idle_since + IDLE_DELAY)
            if now < due then schedule(due - now); return end
            if busy() then publish('waiting-busy'); schedule(RETRY_DELAY); return end
            run('apply'); return
        end
        if scan_pending then schedule(scan_after - now); return end
        if not enabled() then return end
        if not idle() then idle_since = nil; schedule(60); return end
        idle_since = idle_since or now
        local due = math.max(not_before, idle_since + IDLE_DELAY, next_auto)
        if now < due then schedule(due - now); return end
        if busy() then schedule(RETRY_DELAY); return end
        new_job(false); run('apply')
    end

    function self.get_state() return state() end
    function self.scan(callback)
        if closed then return false end
        if type(callback) == 'function' then scan_callbacks[#scan_callbacks + 1] = callback end
        scan_pending = true
        if not (request and request.kind == 'scan') then scan_after = 0; scan_retries = 0 end
        if not request then schedule(1) end
        return true
    end
    function self.clean(callback)
        if closed then return false end
        if job then
            -- An explicit request adopts an already running idle pass.
            job.manual = true
            if type(callback) == 'function' then job.callbacks[#job.callbacks + 1] = callback end
        else new_job(true, callback) end
        publish(idle() and 'cleaning' or 'waiting-idle')
        if not request then schedule(1) end
        return true
    end
    function self.cancel()
        if closed then return false end
        local had_scan = scan_pending or (request and request.kind == 'scan')
        stop_request()
        if job then finish_job('cancelled', nil, false) end
        if had_scan then scan_finished(false, nil, 'cancelled') end
        publish('cancelled')
        next_auto = mp.get_time() + INTERVAL
        if enabled() then schedule(INTERVAL) end
        return true
    end
    function self.idle_changed(_, value)
        if closed then return end
        playback_started = value ~= true
        idle_since = value == true and mp.get_time() or nil
        if value ~= true and request and request.kind == 'apply' then
            stop_request(); publish('waiting-idle')
        end
        if not request then schedule(value == true and 1 or RETRY_DELAY) end
    end
    function self.start_file()
        if closed then return end
        playback_started = true; idle_since = nil
        if request and request.kind == 'apply' then stop_request() end
        if job then publish('waiting-idle') end
        if not request then schedule(RETRY_DELAY) end
    end
    function self.enabled_changed()
        if closed then return end
        if not enabled() and job and not job.manual then
            if request and request.kind == 'apply' then stop_request() end
            finish_job('cancelled', 'automatic-disabled', false)
        end
        publish()
        if not request then schedule(START_DELAY) end
    end
    function self.shutdown()
        if closed then return end
        closed = true
        kill_timer(wake); wake = nil
        stop_request()
        scan_callbacks = {}; job = nil; scan_pending = false
    end

    -- No filesystem access on construction or during ordinary playback.
    if enabled() then schedule(START_DELAY) end
    return self
end

return M
