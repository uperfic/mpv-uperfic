-- Inline Bilibili captions become files only after the current load accepts them.
local M = {}
function M.new(env)
    local mp, utils, t = env.mp, env.utils, env.i18n.t
    local entries, owned, by_path, serial = {}, {}, {}, 0
    local self = {}
    local source, status, retry_args, request, timer, ticket = nil, '', nil, nil, nil, 0
    local function publish(value)
        status = value or ''
        mp.set_property_native('user-data/online-media/subtitle-status', status)
        mp.set_property_bool('user-data/online-media/subtitle-can-retry', source ~= nil and status ~= 'loading')
    end
    local function cancel()
        ticket = ticket+1
        if timer then timer:kill(); timer=nil end
        if request then pcall(mp.abort_async_command, request); request=nil end
    end
    local statuses = {ready=true, partial=true, none=true, login_required=true, restricted=true,
        network_error=true, unavailable=true, account_error=true}
    local function valid_source(value)
        if type(value) ~= 'table' then return nil end
        local function number(v) return type(v)=='string' and #v <= 18 and v:match('^[1-9]%d*$') end
        if not number(value.cid) then return nil end
        if number(value.aid) then return {aid=value.aid, cid=value.cid} end
        if type(value.bvid)=='string' and #value.bvid==12 and value.bvid:match('^BV%w+$') then
            return {bvid=value.bvid, cid=value.cid}
        end
    end
    local function normalize(path) return path:gsub('\\', '/'):lower() end
    local function title(lang, ai)
        local bare = lang:lower():gsub('^ai%-', '')
        local names = {['zh-hans']='中文（简体）', ['zh-cn']='中文（简体）',
            ['zh-hant']='中文（繁体）', ['zh-tw']='中文（繁体）',
            zh='中文', en='英语', ['en-us']='英语', ['en-gb']='英语', ja='日语', ko='韩语'}
        local name = names[bare] and t(names[bare]) or bare
        return ai and t('%s（AI 生成）', name) or name
    end
    function self.reset()
        cancel(); source=nil; publish('')
        for path in pairs(owned) do if os.remove(path) then owned[path] = nil end end
        entries, by_path = {}, {}
    end
    function self.prepare(items, merge)
        local next_entries, seen, total = {}, {}, 0
        if merge then
            for _, item in ipairs(entries) do
                next_entries[#next_entries+1]=item; seen[item.key]=true; total=total+#item.data
            end
        end
        for _, item in ipairs(type(items)=='table' and items or {}) do
            if #next_entries >= 6 then break end
            local lang = type(item)=='table' and item.lang
            local data = type(item)=='table' and item.data
            if type(lang)=='string' and #lang <= 32 and lang:match('^[%a][%w%-]*$')
                    and type(data)=='string' and #data <= 524288 and data:find('-->',1,true)
                    and not data:find('\0',1,true) and total+#data <= 2097152 then
                local ai = item.ai == true or lang:lower():match('^ai%-') ~= nil
                local key = lang:lower() .. (ai and ':ai' or ':uploaded')
                if not seen[key] then
                    next_entries[#next_entries+1] = {lang=lang, data=data, key=key, ai=ai}
                    total = total+#data; seen[key] = true
                end
            end
        end
        entries = next_entries
    end
    function self.accept(items, report, active)
        self.prepare(active and items or nil)
        source = active and type(report)=='table' and valid_source(report.source) or nil
        publish(active and (type(report)=='table' and statuses[report.status] and report.status
            or (#entries>0 and 'ready' or 'unavailable')) or '')
    end
    function self.configure_retry(callback) retry_args=callback end
    function self.cancel_retry()
        cancel()
        if status=='loading' then publish('unavailable') end
    end
    local function write(item)
        -- Linux 上 TEMP/TMP 常常都没导出，/tmp 必须兜底，否则字幕永远写入失败。
        local directory = os.getenv('TEMP') or os.getenv('TMP')
        if not directory or directory=='' then directory = '/tmp' end
        if not utils.file_info(directory) or not utils.file_info(directory).is_dir then return nil end
        local path, temporary
        repeat
            serial = serial+1
            path = utils.join_path(directory, string.format('mpv-uperfic-bilibili-subtitle-%d-%d.srt', utils.getpid(), serial))
            temporary = path .. '.tmp'
        until not utils.file_info(path) and not utils.file_info(temporary)
        local file = io.open(temporary, 'wb')
        if not file then return nil end
        owned[temporary] = true
        local written = file:write(item.data)
        local closed = file:close()
        if not written or not closed or not os.rename(temporary, path) then
            if os.remove(temporary) then owned[temporary] = nil end
            return nil
        end
        owned[temporary] = nil; owned[path] = true
        item.path = path; by_path[normalize(path)] = item.key
        return path
    end
    function self.selected_key()
        local sid = tostring(mp.get_property_native('sid') or '')
        for _, track in ipairs(mp.get_property_native('track-list') or {}) do
            if track.type=='sub' and tostring(track.id)==sid and type(track['external-filename'])=='string' then
                return by_path[normalize(track['external-filename'])]
            end
        end
    end
    function self.attach(key, policy)
        local attached = {}
        for _, track in ipairs(mp.get_property_native('track-list') or {}) do
            if track.type=='sub' and type(track['external-filename'])=='string' then
                attached[normalize(track['external-filename'])] = true
            end
        end
        local selected, storage_failed, attach_failed = nil, false, false
        for _, item in ipairs(entries) do
            local path = item.path or write(item)
            if not path then storage_failed=true end
            if path and not attached[normalize(path)] then
                local bare = item.lang:lower():gsub('^ai%-', '')
                local lang = bare:match('^zh') and 'chi' or bare:match('^en') and 'eng'
                    or bare=='ja' and 'jpn' or bare=='ko' and 'kor' or bare
                local ok, result = pcall(mp.commandv, 'sub-add', path, 'auto', title(item.lang, item.ai), lang)
                if ok and result ~= false and result ~= nil then attached[normalize(path)] = true end
                if not attached[normalize(path)] then attach_failed=true end
            end
            if path and item.key==key then selected=normalize(path) end
        end
        if storage_failed or attach_failed then
            publish(storage_failed and 'storage_error' or 'attach_error')
        end
        if policy=='no' or policy=='false' then
            mp.set_property('sid', 'no')
        elseif key then
            if selected then
                for _, track in ipairs(mp.get_property_native('track-list') or {}) do
                    if track.type=='sub' and type(track['external-filename'])=='string'
                            and normalize(track['external-filename'])==selected then
                        mp.set_property_native('sid', track.id); return
                    end
                end
            end
            -- Missing or unreadable old language: never reuse its numeric ID.
            mp.set_property('sid', 'auto')
        end
    end
    function self.retry()
        if not source or request or status=='loading' or not retry_args then return end
        local args=retry_args(source)
        if not args then publish('unavailable'); return end
        cancel()
        local mine=ticket
        publish('loading')
        local function finish(success, result)
            if mine ~= ticket then return end
            ticket=ticket+1; request=nil
            if timer then timer:kill(); timer=nil end
            local value=success and type(result)=='table' and result.status==0
                and type(result.stdout)=='string' and #result.stdout<=16777216
                and utils.parse_json(result.stdout) or nil
            if type(value)~='table' or not statuses[value.status] then publish('network_error'); return end
            -- Read selection after the request: the user can change it while waiting.
            local sid=mp.get_property_native('sid')
            local secondary=mp.get_property_native('secondary-sid')
            self.prepare(value.subtitles, true)
            publish(value.status)
            self.attach()
            if sid~=nil then mp.set_property_native('sid', sid==false and 'no' or sid) end
            if secondary~=nil then mp.set_property_native('secondary-sid', secondary==false and 'no' or secondary) end
        end
        request=mp.command_native_async({name='subprocess', playback_only=false,
            capture_stdout=true, capture_stderr=false, args=args}, finish)
        timer=mp.add_timeout(12, function()
            if mine~=ticket then return end
            cancel(); publish('network_error')
        end)
    end
    mp.register_script_message('online-media-retry-subtitles', self.retry)
    return self
end
return M
