-- Private IPTV sources and immutable, versioned channel snapshots.
-- Registry lock serializes writers. Commit cache first, registry pointer last.
local M = {}
local MAX_REGISTRY = 1024 * 1024
local MAX_CACHE = 16 * 1024 * 1024
local MAX_SOURCES = 32
local serial = 0
local function interval(value, inherit)
    return type(value)=='number' and value==math.floor(value)
        and ((inherit and value==-1) or value==0 or value>=5 and value<=10080)
end
local function settings(value)
    value = value or {}
    if type(value)~='table' then return nil end
    if value.refresh_minutes~=nil and not interval(value.refresh_minutes) then return nil end
    if value.wrap~=nil and type(value.wrap)~='boolean' then return nil end
    if value.arrow_keys~=nil and type(value.arrow_keys)~='boolean' then return nil end
    return {refresh_minutes=value.refresh_minutes or 1440,wrap=value.wrap~=false,arrow_keys=value.arrow_keys~=false}
end
local function utc_epoch(value)
    if type(value)~='string' then return end
    local y,m,d,h,n,s=value:match('^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)Z$')
    if not y then return end
    local local_time=os.time({year=tonumber(y),month=tonumber(m),day=tonumber(d),hour=tonumber(h),min=tonumber(n),sec=tonumber(s),isdst=false})
    if not local_time then return end
    local utc=os.date('!*t',local_time);utc.isdst=false
    local epoch=local_time+os.difftime(local_time,os.time(utc))
    if epoch>=0 and os.date('!%Y-%m-%dT%H:%M:%SZ',epoch)==value then return epoch end
end
local function array(value, limit)
    if type(value) ~= 'table' then return false end
    local count = 0
    for key in pairs(value) do
        if type(key) ~= 'number' or key < 1 or key % 1 ~= 0 then return false end
        count = count + 1
    end
    return count == #value and count <= limit
end
local function text(value, limit)
    return type(value)=='string' and #value>0 and #value<=limit and not value:find('[%z\1-\31]')
end
local function location(kind, value)
    if not text(value,16384) then return false end
    if kind=='url' then
        if value:lower():match('^https?://[^/%s?#]+') then return true end
        if value:find('[%s\127]') then return false end
        local scheme,authority,tail=value:match('^([%a]+)://([^/?#]+)(.*)$')
        if not scheme or scheme:lower()~='srt' then return false end
        local host,port=authority:match('^(%[[%x:%.]+%]):(%d+)$')
        if not host then host,port=authority:match('^([%w%.%-]+):(%d+)$') end
        port=tonumber(port)
        return host~=nil and port~=nil and port>=1 and port<=65535
            and (tail=='' or tail=='/' or tail:sub(1,1)=='?' or tail:sub(1,2)=='/?')
    end
    return kind=='file' and (value:match('^%a:[/\\].+') ~= nil or value:match('^\\\\[^\\]+\\[^\\]+') ~= nil)
end

local function identifier(value)
    return type(value) == 'string' and #value <= 100 and value:match('^[a-z0-9-]+$') ~= nil
end
local function cache_name(source)
    return type(source) == 'table' and identifier(source.id) and type(source.cache_file) == 'string'
        and source.cache_file:sub(1,#source.id) == source.id
        and source.cache_file:sub(#source.id+1):match('^%-r%d+%-[a-z0-9-]+%.json$') ~= nil
end

local function view(value)
    if type(value) ~= 'table' then return nil end
    if value.mode == 'groups' then return {mode='groups'} end
    if value.mode == 'all' then return {mode='all'} end
    if value.mode == 'group' and text(value.group,800) then
        return {mode='group', group=value.group}
    end
    return nil
end

local function valid_result(result)
    if type(result) ~= 'table' or result.ok ~= true or result.kind ~= 'iptv'
            or not array(result.channels,10000) or #result.channels < 1 then return false end
    if result.groups ~= nil then
        if not array(result.groups,10000) then return false end
        for _, group in ipairs(result.groups) do if not text(group,800) then return false end end
    end
    for _, channel in ipairs(result.channels) do
        if type(channel) ~= 'table' or not text(channel.url,16384)
                or not text(channel.name,16384) or not text(channel.group,800)
                or type(channel.supported) ~= 'boolean' then return false end
        local scheme = channel.url:match('^([%a][%w+.-]*):')
        scheme = scheme and scheme:lower() or ''
        if channel.supported and scheme ~= 'http' and scheme ~= 'https' and scheme ~= 'srt' then return false end
        if channel.supported and not location('url',channel.url) then return false end
        if not channel.supported and scheme ~= 'rtmp' and scheme ~= 'rtsp' and scheme ~= 'udp' then return false end
        local c=channel.catchup
        if c~=nil and (type(c)~='table' or not text(c.mode,32)
                or type(c.source)~='string' or #c.source>16384 or c.source:find('[%z\1-\31\127]')
                or type(c.days)~='number' or c.days~=c.days or c.days<=0 or c.days>365
                or type(c.correction)~='number' or c.correction~=c.correction or math.abs(c.correction)>24) then return false end
        for _, key in ipairs({'tvg_id','tvg_name','tvg_logo'}) do
            local value=channel[key]
            if value~=nil and (type(value)~='string' or #value>2000 or value:find('[%z\1-\31]')) then return false end
        end
    end
    return true
end

function M.new(options)
    local mp, utils, persistence = options.mp or require('mp'), options.utils or require('mp.utils'), options.persistence
    if not persistence then persistence = dofile(mp.command_native({'expand-path','~~/script-modules/uperfic-persistence.lua'})) end
    local platform = dofile(mp.command_native({'expand-path','~~/script-modules/uperfic-platform.lua'}))
    local root = assert(options.root):gsub('[/\\]+$', '')
    assert(root:match('^%a:[/\\]') or root:match('^[/\\]'), 'IPTV config root must be absolute')
    local registry_path = root .. '/state/iptv-library.json'
    local cache_root = root .. '/cache/iptv'
    local remove = options.remove or os.remove
    local pid = tonumber(mp.get_property_number('pid', 0)) or 0
    local store = {registry_path=registry_path, cache_root=cache_root}
    local now = options.now or os.time
    local function nonce()
        serial = serial + 1
        return string.format('p%x-t%x-n%x', pid, math.floor(mp.get_time()*1000000), serial)
    end
    local function blank() return {schema=1, sources={}, last_source_id='',settings=settings()} end
    local function parse(raw)
        if raw == nil then return blank() end
        if #raw > MAX_REGISTRY then return nil, 'IPTV 保存数据超过大小限制' end
        local value = utils.parse_json(raw)
        if type(value) ~= 'table' or value.schema ~= 1 or not array(value.sources,MAX_SOURCES)
                or not raw:match('"sources"%s*:%s*%[') then return nil, 'IPTV 保存数据格式无效' end
        value.settings = settings(value.settings)
        if not value.settings then return nil, 'IPTV 设置格式无效' end
        local seen = {}
        for _, source in ipairs(value.sources) do
            if type(source) ~= 'table' or not identifier(source.id) or seen[source.id]
                    or (source.type ~= 'url' and source.type ~= 'file')
                    or not location(source.type,source.location)
                    or not text(source.name,800)
                    or type(source.revision) ~= 'number' or source.revision < 1
                    or source.revision % 1 ~= 0 or source.revision>1000000000 or not cache_name(source)
                    or not view(source.last_view) then
                return nil, 'IPTV 保存数据格式无效'
            end
            if source.refresh_minutes~=nil and not interval(source.refresh_minutes,true) then return nil,'IPTV 更新间隔无效' end
            if source.favorites~=nil then
                if not array(source.favorites,500) then return nil,'IPTV 收藏格式无效' end
                for _, item in ipairs(source.favorites) do
                    if type(item)~='table' or not text(item.key,32768) or not text(item.name,16384)
                        or not text(item.group,800) or not text(item.url,16384)
                        or type(item.tvg_id)~='string' or #item.tvg_id>16384 then return nil,'IPTV 收藏格式无效' end
                end
            end
            if source.updated_epoch==nil then source.updated_epoch=utc_epoch(source.updated_at) end
            for _, key in ipairs({'updated_epoch','refresh_last_attempt','refresh_retry_after','refresh_lease_until'}) do
                if source[key]~=nil and (type(source[key])~='number' or source[key]<0 or source[key]~=source[key] or source[key]>100000000000) then return nil,'IPTV 更新状态无效' end
            end
            seen[source.id] = true
            source.last_view = view(source.last_view)
        end
        if type(value.last_source_id)~='string' or (#value.sources==0 and value.last_source_id~='')
                or (#value.sources>0 and not seen[value.last_source_id]) then return nil,'IPTV 保存数据格式无效' end
        return value
    end
    local function find(registry, id)
        for index, source in ipairs(registry.sources) do if source.id == id then return source, index end end
    end
    local function encode(value, limit)
        local raw = utils.format_json(value)
        if type(raw) ~= 'string' or #raw > limit then return nil, 'IPTV 保存数据超过大小限制' end
        if value.sources and #value.sources==0 then raw=raw:gsub('("sources"%s*:)%s*{}','%1[]') end
        return raw .. '\n'
    end
    local function directories()
        if options.ensure_directories then return options.ensure_directories(root, cache_root) end
        -- 目录创建交给平台层：POSIX 用 mkdir(2)，Windows 用 CreateDirectoryW。
        -- （旧实现只在 Windows 下可用，导致 Linux 上无法保存 IPTV 订阅。）
        local ok, err = platform.mkdir_p(root .. '/state')
        if not ok then return nil, '无法创建 IPTV 保存目录：' .. tostring(err) end
        ok, err = platform.mkdir_p(root .. '/cache')
        if not ok then return nil, '无法创建 IPTV 保存目录：' .. tostring(err) end
        ok, err = platform.mkdir_p(cache_root)
        if not ok then return nil, '无法创建 IPTV 保存目录：' .. tostring(err) end
        return true
    end
    function store.read()
        local raw, err, code = persistence.read(registry_path, MAX_REGISTRY)
        if raw==nil and code=='read' and tostring(err):find('(Windows error 3)',1,true)
                and not utils.file_info(root..'/state') then return blank() end
        if raw == nil and code ~= 'missing' then return nil, err end
        return parse(raw)
    end
    function store.cached(source)
        if not cache_name(source) then return nil, 'IPTV 订阅不存在' end
        local raw, err = persistence.read(cache_root..'/'..source.cache_file, MAX_CACHE)
        if not raw then return nil, err or 'IPTV 本地缓存不存在，请手动更新' end
        local cache = utils.parse_json(raw)
        if type(cache) ~= 'table' or cache.schema ~= 1 or cache.source_id ~= source.id
                or cache.revision ~= source.revision or not valid_result(cache.result) then
            return nil, 'IPTV 本地缓存无效，请手动更新'
        end
        return cache.result
    end
    local function update(transform)
        local ready, err = directories()
        if not ready then return nil, err end
        local result, new_cache
        local ok, failure, code = persistence.update(registry_path, function(raw)
            local registry, invalid = parse(raw)
            if not registry then return nil, invalid end
            local value, action_error, created = transform(registry)
            new_cache = created
            if not value then return nil, action_error end
            result = value
            return encode(registry, MAX_REGISTRY)
        end)
        if not ok then
            if new_cache then pcall(remove, new_cache) end
            if code == 'busy' then return nil, 'IPTV 保存正在被其他窗口使用，请重试', code end
            return nil, failure, code
        end
        return result, failure, code
    end
    function store.commit(spec, result)
        if type(spec) ~= 'table' or (spec.type ~= 'url' and spec.type ~= 'file')
                or not location(spec.type,spec.location)
                or not valid_result(result) then return nil, 'IPTV 订阅或频道数据无效' end
        return update(function(registry)
            local source
            if spec.id then
                source = find(registry, spec.id)
                if not source then return nil, 'IPTV 订阅已删除，本次更新已取消' end
                if source.revision ~= spec.expected_revision then return nil, 'IPTV 订阅已更新，请重试' end
                if spec.refresh_token and source.refresh_lease_token~=spec.refresh_token then return nil,'IPTV 更新任务已取消' end
            else
                for _, existing in ipairs(registry.sources) do
                    if existing.type == spec.type and existing.location == spec.location then source = existing; break end
                end
                if not source then
                    if #registry.sources >= MAX_SOURCES then return nil, 'IPTV 订阅最多保存 32 个' end
                    source = {id='s'..nonce(), type=spec.type, location=spec.location, name='', revision=0, last_view={mode='groups'}}
                    registry.sources[#registry.sources+1] = source
                end
            end
            local revision = source.revision + 1
            local filename = source.id..'-r'..revision..'-'..nonce()..'.json'
            local raw, invalid = encode({schema=1,source_id=source.id,revision=revision,result=result}, MAX_CACHE)
            if not raw then return nil, invalid end
            local path = cache_root..'/'..filename
            local ok, err = persistence.atomic_write(path, raw)
            if not ok then return nil, err end
            local previous_cache = source.cache_file
            source.cache_file = filename
            source.revision = revision
            source.updated_epoch = now()
            source.updated_at = os.date('!%Y-%m-%dT%H:%M:%SZ',source.updated_epoch)
            source.refresh_retry_after,source.refresh_error,source.refresh_lease_until,source.refresh_lease_token=nil,nil,nil,nil
            source.channel_count=#result.channels
            source.refresh_stats=spec.refresh_stats
            if source.name == '' then source.name = type(spec.name)=='string' and spec.name ~= '' and #spec.name<=800 and spec.name or 'IPTV '..#registry.sources end
            if not spec.background then registry.last_source_id = source.id end
            return {source=source,previous_cache=previous_cache}, nil, path
        end)
    end
    function store.configure(id, changes)
        if type(changes)~='table' then return nil,'IPTV 设置格式无效' end
        return update(function(registry)
            local target = id and find(registry,id) or registry.settings
            if not target then return nil,'IPTV 订阅不存在' end
            for key,value in pairs(changes) do
                if key=='refresh_minutes' and interval(value,id~=nil) then target[key]=value
                elseif not id and (key=='wrap' or key=='arrow_keys') and type(value)=='boolean' then target[key]=value
                else return nil,'IPTV 设置值无效' end
            end
            -- A disabled source cancels the previous background writer's lease.
            if id then target.refresh_lease_token=nil;target.refresh_lease_until=nil end
            return {settings=registry.settings,source=id and target or nil}
        end)
    end
    function store.favorite(id, item, enabled)
        if type(item)~='table' or not text(item.key,32768) or not text(item.name,16384)
            or not text(item.group,800) or not text(item.url,16384) or type(item.tvg_id)~='string' then return nil,'IPTV 收藏格式无效' end
        return update(function(registry)
            local source=find(registry,id);if not source then return nil,'IPTV 订阅不存在' end
            local items=source.favorites or {};local found
            for index,value in ipairs(items) do if value.key==item.key then found=index;break end end
            if enabled==nil then enabled=not found end
            if enabled and not found then
                if #items>=500 then return nil,'每个来源最多收藏 500 个频道' end
                items[#items+1]=item
            elseif not enabled and found then table.remove(items,found) end
            source.favorites=items;return {enabled=enabled,source=source}
        end)
    end
    function store.claim_refresh(id, timestamp)
        return update(function(registry)
            local source=find(registry,id);if not source then return nil,'IPTV 订阅不存在' end
            local minutes=source.refresh_minutes
            if minutes==nil or minutes==-1 then minutes=registry.settings.refresh_minutes end
            if minutes==0 or timestamp<(source.updated_epoch or 0)+minutes*60
                or timestamp<(source.refresh_retry_after or 0) or timestamp<(source.refresh_lease_until or 0) then return nil,'not-due' end
            source.refresh_last_attempt=timestamp;source.refresh_lease_until=timestamp+60
            source.refresh_lease_token=nonce()
            return {source=source,token=source.refresh_lease_token}
        end)
    end
    function store.refresh_failed(id, token, timestamp)
        return update(function(registry)
            local source=find(registry,id)
            if not source or source.refresh_lease_token~=token then return nil,'IPTV 更新任务已取消' end
            source.refresh_lease_until=nil;source.refresh_lease_token=nil
            source.refresh_retry_after=timestamp+600;source.refresh_error='自动更新失败，已保留缓存'
            return {source=source}
        end)
    end
    function store.cancel_refresh(id, token)
        return update(function(registry)
            local source=find(registry,id)
            if not source or source.refresh_lease_token~=token then return nil,'IPTV 更新任务已取消' end
            source.refresh_lease_until=nil;source.refresh_lease_token=nil
            return {source=source}
        end)
    end
    function store.select(id, selected_view)
        if selected_view and not view(selected_view) then return nil,'IPTV 保存数据格式无效' end
        return update(function(registry)
            local source = find(registry, id)
            if not source then return nil, 'IPTV 订阅不存在' end
            registry.last_source_id = id
            if selected_view then source.last_view = view(selected_view) end
            return {source=source}
        end)
    end
    function store.rename(id, name)
        name = type(name)=='string' and name:gsub('[%z\1-\31]', ' '):match('^%s*(.-)%s*$') or ''
        if name == '' or #name > 800 then return nil, '请输入有效的订阅名称' end
        return update(function(registry)
            local source = find(registry, id)
            if not source then return nil, 'IPTV 订阅不存在' end
            source.name = name
            return {source=source}
        end)
    end
    function store.delete(id)
        local saved, err, code = update(function(registry)
            local source, index = find(registry, id)
            if not source then return nil, 'IPTV 订阅不存在' end
            table.remove(registry.sources, index)
            if registry.last_source_id == id then registry.last_source_id = registry.sources[1] and registry.sources[1].id or '' end
            return {deleted_cache=source.cache_file,last_source_id=registry.last_source_id}
        end)
        if not saved then return nil, err, code end
        local removed, cleanup_error = remove(cache_root..'/'..saved.deleted_cache)
        if not removed then saved.cleanup_pending = true; saved.cleanup_error = cleanup_error end
        return saved, err, code
    end
    -- Only collect this store's unreferenced generated cache names, under the
    -- registry lock. User-imported M3U files are never copied or deleted here.
    function store.collect()
        return update(function(registry)
            local live, removed, pending = {}, 0, 0
            for _, source in ipairs(registry.sources) do live[source.cache_file] = true end
            for _, name in ipairs(utils.readdir(cache_root, 'files') or {}) do
                local base = name:gsub('%.uperfic%.lock$', '')
                local owned = base:match('^s[a-z0-9-]+%-r%d+%-p[a-z0-9-]+%.json$')
                if (owned and not live[base]) or name:match('^%.mpv%-persist%-%d+%-%d+%.tmp$') then
                    if remove(cache_root..'/'..name) then removed=removed+1 else pending=pending+1 end
                end
            end
            return {removed=removed,cleanup_pending=pending>0}
        end)
    end
    store.find = find
    return store
end
return M
