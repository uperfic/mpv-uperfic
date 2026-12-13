local mp = require 'mp'
local utils = require 'mp.utils'
local output = require 'task-output'
local sub = require 'subtitle'
local M = {}

local function external_path(track)
    local path = track and track['external-filename']
    if not path then return nil end
    -- Ordinary filesystem names may contain '+' and percent sequences.
    if path:match('^file://') then
        path = path:gsub('^file:///?', ''):gsub('%%(%x%x)', function(hex) return string.char(tonumber(hex, 16)) end)
        if path:match('^%a:/') == nil and package.config:sub(1, 1) ~= '\\' then path = '/' .. path end
    end
    return path
end

local function track_by_id(kind, id)
    for _, track in ipairs(mp.get_property_native('track-list') or {}) do
        if track.type == kind and tostring(track.id) == tostring(id) then return track end
    end
end

function M.new(config, i18n, finished)
    local self = {current = nil, generation = 0, retired = {}, loaded = {}, last_result = nil}
    local function text(value) return i18n.t(value) end
    local function publish_state(task)
        mp.set_property_native('user-data/autosubsync/task', task and {
            state = 'running', phase = task.phase, elapsed = math.floor(mp.get_time() - task.started),
        } or {state = self.last_result or 'idle', message = self.last_message})
    end
    local function cleanup(task)
        output.cleanup(task.workspace)
        self.retired[task] = nil
    end
    local function valid(task)
        return self.current == task and task.generation == self.generation
            and task.path == mp.get_property('path')
            and tostring(task.sid) == mp.get_property('sid')
    end
    local function finish(task, state, message)
        if self.current ~= task then cleanup(task); return end
        self.current, self.last_result, self.last_message = nil, state, message
        if task.timeout then task.timeout:kill(); task.timeout = nil end
        publish_state(nil)
        if task.keep_workspace and state == 'success' then self.loaded[#self.loaded + 1] = task.workspace else cleanup(task) end
        if message then mp.osd_message(message, state == 'success' and 4 or 6) end
        finished(state, message)
    end
    local function fail(task, message, detail)
        if detail then mp.msg.error('Subtitle sync: ' .. detail) end
        finish(task, 'error', message)
    end

    function self:cancel(show_feedback, state)
        local task = self.current
        if not task then return end
        self.current, self.last_result, self.last_message = nil, state or 'cancelled', nil
        if task.timeout then task.timeout:kill(); task.timeout = nil end
        publish_state(nil)
        if task.request then
            self.retired[task] = true
            mp.abort_async_command(task.request)
        else
            cleanup(task)
        end
        local message = show_feedback and text('字幕同步已取消') or nil
        if message then mp.osd_message(message, 3) end
        finished(state or 'cancelled', message)
    end

    local function run(task, args, phase, callback)
        if not valid(task) then self:cancel(false); return end
        task.phase = phase
        publish_state(task)
        task.request = mp.command_native_async({
            name = 'subprocess', playback_only = false,
            capture_stdout = true, capture_stderr = true,
            -- Backend output is diagnostic only. Prevent unbounded log capture.
            capture_size = 1024 * 1024, args = args,
        }, function(success, result, err)
            task.request = nil
            if not valid(task) then
                if self.current == task then self:cancel(false) else cleanup(task) end
                return
            end
            if not success or not result or result.status ~= 0 then
                local detail = result and (result.stderr and result.stderr ~= '' and result.stderr or result.error_string) or err
                detail = tostring(detail or (result and result.status) or 'No subprocess result')
                local reason = (result and result.status == -3) and text('无法启动工具，请检查路径')
                    or phase == 'extracting' and text('字幕提取工具执行失败') or text('字幕同步工具执行失败')
                if detail:lower():find('permission denied', 1, true) then reason = text('文件没有读写权限')
                elseif detail:lower():find('no such file', 1, true) then reason = text('工具或输入文件不存在') end
                fail(task, text('字幕同步失败：') .. reason .. ' (' .. tostring(result and result.status or err or '?') .. ')', detail)
                return
            end
            callback()
        end)
    end

    local function subtitle_file(task, track, role, callback)
        if track.external then
            local path = external_path(track)
            local info = path and utils.file_info(path)
            if not info or not info.is_file then fail(task, text('字幕同步失败：找不到字幕文件')); return end
            callback(path)
            return
        end
        local extension = ({subrip = 'srt', ass = 'ass'})[track.codec]
        if not extension or track['ff-index'] == nil then
            fail(task, text('字幕同步失败：不支持此字幕格式')); return
        end
        local path = output.file(task.workspace, role .. '.' .. extension)
        run(task, {config.ffmpeg_path, '-hide_banner', '-nostdin', '-y', '-loglevel', 'error',
            '-i', task.path, '-map', '0:' .. track['ff-index'], '-an', '-vn', '-f', extension, path},
            'extracting', function()
                local info = utils.file_info(path)
                if not info or info.size == 0 then fail(task, text('字幕同步失败：提取的字幕为空')); return end
                callback(path)
            end)
    end

    local function apply_output(task, temporary)
        if not valid(task) then self:cancel(false); return end
        local info = utils.file_info(temporary)
        if not info or info.size == 0 then fail(task, text('字幕同步失败：工具未生成有效字幕')); return end
        local path, err
        if task.keep_workspace then path = temporary else path, err = output.publish(temporary, task.destination) end
        if not path then fail(task, text('字幕同步失败：无法保存新字幕文件'), err); return end
        -- Commit only while this exact file/track task is current. Publishing never
        -- replaces an existing subtitle; a successfully saved file stays available.
        task.applying = true
        local ok = mp.commandv('sub-add', path, 'select')
        if not ok then fail(task, text('字幕已保存，但无法加载')); return end
        mp.set_property_number('sub-delay', 0)
        if config.unload_old_sub then mp.commandv('sub-remove', task.sid) end
        finish(task, 'success', text('字幕同步完成，已加载新字幕'))
    end

    function self:start(mode, reference, engine)
        if self.current then return false end
        local path = mp.get_property('path')
        local sid = mp.get_property('sid')
        local track = track_by_id('sub', sid)
        if mp.get_property_bool('idle-active', true) or not path or not track then
            mp.osd_message(text('请先播放视频并选择主字幕'), 3); return false
        end
        if track.codec ~= 'subrip' and track.codec ~= 'ass' then
            mp.osd_message(text('字幕同步失败：不支持此字幕格式'), 3); return false
        end
        local delay = mp.get_property_number('sub-delay', 0)
        if mode == 'manual' and delay == 0 then
            mp.osd_message(text('没有手动调整时轴，什么都做不了！'), 3); return false
        end
        if mode == 'sub' and not reference then
            mp.osd_message(text('没有找到受支持的字幕轨道.'), 3); return false
        end
        local audio = mode == 'audio' and track_by_id('audio', mp.get_property('aid')) or nil
        if mode == 'audio' and not audio then mp.osd_message(text('请先选择参考音轨'), 3); return false end
        local workspace, err = output.create()
        if not workspace then mp.osd_message(text('字幕同步失败：无法创建临时文件'), 4); mp.msg.error(err); return false end
        local base = external_path(track) or path
        -- Saving a new sidecar only makes sense for local input. Online input
        -- keeps its generated subtitle inside the owned workspace until unload.
        local temporary_result = base:match('^%a[%w+.-]*://') ~= nil
        local stem = base:gsub('%.[^./\\]+$', '')
        local extension = track.codec == 'ass' and '.ass' or '.srt'
        local task = {path = path, sid = sid, generation = self.generation, started = mp.get_time(),
            phase = 'preparing', workspace = workspace, delay = delay, keep_workspace = temporary_result,
            destination = temporary_result and output.file(workspace, 'saved' .. extension)
                or stem .. (mode == 'manual' and '_manual_timing' or '_retimed') .. extension}
        self.current, self.last_result, self.last_message = task, nil, nil
        task.timeout = mp.add_timeout(600, function()
            if self.current == task then
                self:cancel(false, 'timeout')
                mp.osd_message(text('字幕同步超时，已停止；可重新尝试'), 5)
            end
        end)
        publish_state(task)
        subtitle_file(task, track, 'input', function(input)
            local temporary = output.file(workspace, 'result' .. extension)
            if mode == 'manual' then
                local ok, parse_error = pcall(function()
                    local parser = track.codec == 'ass' and sub.ASS or sub.SRT
                    local subtitle = parser:populate(input)
                    if #subtitle.entries == 0 then error('No subtitle entries') end
                    subtitle:shift_timing(delay)
                    local file, open_error = io.open(temporary, 'wb')
                    if not file then error(open_error) end
                    local written, write_error = file:write(subtitle:toString())
                    local closed, close_error = file:close()
                    if not written or not closed then error(write_error or close_error) end
                end)
                if not ok then fail(task, text('字幕同步失败：无法解析或保存字幕'), tostring(parse_error)); return end
                apply_output(task, temporary)
            else
                local function sync(reference_path)
                    local args
                    if engine == 'ffsubsync' then
                        args = {config.ffsubsync_path, reference_path, '-i', input, '-o', temporary}
                        if mode == 'audio' then
                            if audio['ff-index'] == nil then fail(task, text('字幕同步失败：参考音轨不可用')); return end
                            args[#args + 1], args[#args + 2] = '--reference-stream', '0:' .. audio['ff-index']
                        end
                    else
                        args = {config.alass_path, reference_path, input, temporary}
                    end
                    run(task, args, 'synchronizing', function() apply_output(task, temporary) end)
                end
                if mode == 'sub' then subtitle_file(task, reference, 'reference', sync) else sync(path) end
            end
        end)
        return true
    end

    local function unload()
        self.generation = self.generation + 1
        self:cancel(false)
        for _, workspace in ipairs(self.loaded) do output.cleanup(workspace) end
        self.loaded = {}
    end
    mp.register_event('start-file', unload)
    mp.register_event('end-file', unload)
    mp.observe_property('sid', 'string', function(_, sid)
        local task = self.current
        if task and not task.applying and tostring(task.sid) ~= sid then self:cancel(true) end
    end)
    mp.register_event('shutdown', function()
        self:cancel(false)
        for _, workspace in ipairs(self.loaded) do output.cleanup(workspace) end
        for task in pairs(self.retired) do cleanup(task) end
    end)
    self.publish_state = function() publish_state(self.current) end
    return self
end

return M
