-- Optional EPG data owner. Never loads media or shares IPTV recovery jobs.
local M={}
local MAX_CONFIG=2*1024*1024
local function safe_text(value,max)
    return type(value)=='string' and #value<=max and not value:find('[%z\1-\31]')
end
local function filename(value)
    return type(value)=='string' and #value==43 and value:match('^epg%-%x+%.sqlite$')~=nil
end
local function valid_location(kind,value)
    if not safe_text(value,16384) or value=='' then return false end
    if kind=='url' then
        local authority=value:match('^[hH][tT][tT][pP][sS]?://([^/?#]+)')
        return authority~=nil and authority~='' and not authority:find('@',1,true) and not value:find('%s')
    end
    return kind=='file' and (value:match('^%a:[/\\]')~=nil or value:match('^\\\\')~=nil)
end
local function blank() return {schema=1,sources={}} end
local function config_parse(raw,utils)
    if raw==nil then return blank() end
    if #raw>MAX_CONFIG then return nil end
    local data=utils.parse_json(raw)
    if type(data)~='table' or data.schema~=1 or type(data.sources)~='table' then return nil end
    -- mp.utils preserves JSON array metatables, including empty []. Map keys
    -- added to one of those tables would otherwise be silently omitted on save.
    local source_map={};for key,value in pairs(data.sources)do source_map[key]=value end;data.sources=source_map
    local count=0
    for id,c in pairs(data.sources) do
        count=count+1
        if count>32 or not safe_text(id,128) or not id:match('^s[%w%-]+$') or type(c)~='table'
                or type(c.revision)~='number' or c.revision<1 or c.revision~=math.floor(c.revision)
                or type(c.enabled)~='boolean' or not valid_location(c.type,c.location)
                or type(c.interval)~='number' or c.interval~=math.floor(c.interval) or not (c.interval==0 or c.interval>=5 and c.interval<=10080)
                or type(c.bindings)~='table' then return nil end
        if c.cache and (type(c.cache)~='table' or not filename(c.cache.file)) then return nil end
        if c.cache then
            if type(c.cache.updated)~='number' or c.cache.updated<0 or c.cache.updated>4102444800
                    or type(c.cache.stats)~='table' or type(c.cache.stats.channels)~='number' or type(c.cache.stats.programmes)~='number' then return nil end
            for _,key in ipairs({'etag','last_modified'})do if c.cache[key]~=nil and not safe_text(c.cache[key],512)then return nil end end
        end
        if c.toast~=nil and type(c.toast)~='boolean' then return nil end
        if c.error~=nil and (not safe_text(c.error,64) or not c.error:match('^[a-z_]+%d*$'))then return nil end
        if c.checked~=nil and type(c.checked)~='number' then return nil end
        if c.lease and (type(c.lease)~='table' or not safe_text(c.lease.token,128) or type(c.lease.expires)~='number')then return nil end
        local bindings=0
        for key,value in pairs(c.bindings)do
            bindings=bindings+1
            if bindings>10000 or not safe_text(key,4096) or not (value==false or safe_text(value,512))then return nil end
        end
        local map={};for key,value in pairs(c.bindings)do map[key]=value end;c.bindings=map
    end
    return data
end
M.valid_location=valid_location

function M.new(O)
    local mp,utils,store=O.mp,O.utils,O.store
    local persistence=O.persistence or dofile(mp.command_native({'expand-path','~~/script-modules/uperfic-persistence.lua'}))
    local root=O.root:gsub('[/\\]+$','')
    local path=root..'/state/iptv-epg.json'
    local cache_root=root..'/cache/iptv-epg'
    local worker=O.worker or mp.command_native({'expand-path','~~/online-media/iptv_epg.py'})
    local self={query_serial=0,jobs={},brief={},closed=false,status={}}
    local serial=0
    local function cleanup(job)
        if job.envelope then os.remove(job.envelope);job.envelope=nil end
    end
    local function nonce()
        serial=serial+1
        return string.format('p%d-t%d-n%d',mp.get_property_number('pid',0),math.floor(mp.get_time()*1000000),serial)
    end
    local function source(id)
        local registry=store.read()
        return registry and store.find(registry,id)
    end
    function self.read()
        local raw,err,code=persistence.read(path,MAX_CONFIG)
        if raw==nil and code~='missing' then
            -- A new empty library may not have state/ yet. Do not create it at startup.
            if not utils.file_info(root..'/state') then return blank() end
            return nil,'config_read'
        end
        local data=config_parse(raw,utils)
        if not data then return nil,'config_invalid' end
        return data
    end
    local function change(fn)
        local updated,why
        local ok=persistence.update(path,function(raw)
            local data=config_parse(raw,utils)
            if not data then why='config_invalid';return nil,why end
            local accepted,err=fn(data)
            if not accepted then why=err or 'stale';return nil,why end
            local encoded=utils.format_json(data)
            if #encoded>MAX_CONFIG or not config_parse(encoded,utils) then why='config_limit';return nil,why end
            updated=data;return encoded
        end)
        return ok and updated or nil,why or (not ok and 'config_save' or nil)
    end
    function self.get(id)
        local data,err=self.read();return data and data.sources[id],err
    end
    function self.cancel_query(preserve_prefetch)
        if preserve_prefetch and self.jobs.query and self.jobs.query.purpose=='prefetch' then return end
        self.query_serial=self.query_serial+1
        local job=self.jobs.query;self.jobs.query=nil
        if job then if job.watch then job.watch:kill() end;if job.request then pcall(mp.abort_async_command,job.request) end;cleanup(job) end
    end
    local function release(job)
        change(function(data)
            local c=data.sources[job.id]
            if not c or not c.lease or c.lease.token~=job.token then return nil end
            c.lease=nil;return true
        end)
    end
    function self.cancel_refresh(id)
        local job=self.jobs.refresh
        if not job or id and job.id~=id then return end
        self.jobs.refresh=nil
        if job.watch then job.watch:kill() end
        if job.request then pcall(mp.abort_async_command,job.request) end
        cleanup(job)
        release(job);self.status[job.id]='cancelled'
    end
    function self.configure(id,changes)
        if not source(id) then return nil,'source_missing' end
        self.cancel_refresh(id);self.cancel_query();self.brief={}
        return change(function(data)
            local previous=data.sources[id]
            local old_location,old_type=previous and previous.location,previous and previous.type
            local c=previous or {revision=0,enabled=true,interval=720,bindings={}}
            for key,value in pairs(changes) do
                if key~='type' and key~='location' and key~='enabled' and key~='interval' and key~='toast' then return nil,'config_invalid' end
                c[key]=value
            end
            if previous and (changes.location and changes.location~=old_location or changes.type and changes.type~=old_type)then c.cache=nil;c.bindings={} end
            c.revision=c.revision+1;c.lease=nil;c.error=nil
            data.sources[id]=c;return true
        end)
    end
    function self.bind(id,key,value)
        if not source(id) or not safe_text(key,4096) or not (value==nil or value==false or safe_text(value,512))then return nil,'binding_invalid' end
        self.cancel_refresh(id);self.cancel_query();self.brief={}
        return change(function(data)
            local c=data.sources[id];if not c then return nil,'unconfigured' end
            c.bindings[key]=value;c.revision=c.revision+1;c.lease=nil;return true
        end)
    end
    function self.remove(id)
        self.cancel_refresh(id);self.cancel_query();self.brief={}
        return change(function(data) data.sources[id]=nil;return true end)
    end
    function self.clear(id)
        self.cancel_refresh(id);self.cancel_query();self.brief={}
        return change(function(data)
            local c=data.sources[id];if not c then return nil,'unconfigured' end
            c.cache=nil;c.checked=os.time();c.error=nil;c.revision=c.revision+1;c.lease=nil;return true
        end)
    end
    local function launch(req,job,done)
        -- Reuse the project's Windows request-envelope approach; URL is never argv/log.
        job.envelope=root..'/cache/epg-request-'..nonce()..'.json'
        local file=io.open(job.envelope,'wb')
        if not file then done({ok=false,code='request_file'});return end
        local written=file:write(utils.format_json(req));file:close()
        if not written then cleanup(job);done({ok=false,code='request_file'});return end
        job.request=mp.command_native_async({name='subprocess',playback_only=false,capture_stdout=true,capture_stderr=true,
            args={O.python,'-B',worker,'--request-file',job.envelope}},function(success,result)
            cleanup(job)
            if job.watch then job.watch:kill() end
            local data=success and result and result.status==0 and utils.parse_json(result.stdout or '') or nil
            if not data then
                local error_data=result and utils.parse_json(result.stdout or '')
                data={ok=false,code=error_data and safe_text(error_data.code,64) and error_data.code or 'worker'}
            end
            done(data)
        end)
        job.watch=mp.add_timeout(req.op=='refresh' and 100 or 8,function()
            if job.request then pcall(mp.abort_async_command,job.request) end
            cleanup(job)
            done({ok=false,code='timeout'})
        end)
    end
    local function retained()
        local data=self.read();local files=utils.parse_json('[]')
        if not data then return nil end
        for _,c in pairs(data.sources)do if c.cache then files[#files+1]=c.cache.file end end
        return files
    end
    function self.refresh(id,callback)
        if self.closed or self.jobs.refresh then return nil,'busy' end
        local src=source(id);local c,err=self.get(id)
        if not src or not c or not c.enabled then return nil,err or 'disabled' end
        local job={id=id,revision=c.revision,token=nonce()}
        local claimed,claim_error=change(function(data)
            local latest=data.sources[id]
            if not latest or latest.revision~=job.revision or not latest.enabled then return nil,'stale' end
            if latest.lease and latest.lease.expires>os.time() then return nil,'busy' end
            latest.lease={token=job.token,expires=os.time()+110};return true
        end)
        if not claimed then return nil,claim_error end
        self.jobs.refresh=job;self.status[id]='loading'
        launch({op='refresh',type=c.type,location=c.location,cache_root=cache_root,old=c.cache,keep=retained()},job,function(result)
            if self.closed or self.jobs.refresh~=job then return end
            self.jobs.refresh=nil
            if not source(id) then release(job);return end
            local committed=change(function(data)
                local latest=data.sources[id]
                if not latest or latest.revision~=job.revision or not latest.enabled or not latest.lease or latest.lease.token~=job.token then return nil,'stale' end
                latest.lease=nil;latest.checked=os.time()
                if result.ok and result.not_modified and latest.cache then
                    latest.error=nil;latest.cache.checked=os.time()
                elseif result.ok and filename(result.file) and type(result.stats)=='table' then
                    latest.cache={file=result.file,stats=result.stats,updated=result.updated,checked=os.time(),etag=result.etag,last_modified=result.last_modified,bytes=result.bytes}
                    latest.error=nil
                else latest.error=safe_text(result.code,64) and result.code or 'worker' end
                return true
            end)
            if committed then
                self.brief={};self.status[id]=result.ok and 'ready' or result.code
                if callback then callback(result) end
            else release(job);if callback then callback({ok=false,code='stale'})end end
        end)
        return true
    end
    function self.query(id,request,callback)
        self.cancel_query()
        if self.closed or not source(id) then callback({ok=false,code='source_missing'});return end
        local c,err=self.get(id)
        if not c or not c.enabled or not c.cache then callback({ok=false,code=err or (c and c.enabled and 'no_cache' or c and 'disabled' or 'unconfigured')});return end
        local job={id=id,revision=c.revision,serial=self.query_serial,file=c.cache.file,purpose=request.purpose}
        self.jobs.query=job
        local req={cache_root=cache_root,file=c.cache.file,bindings=c.bindings,language=O.language and O.language() or 'zh'}
        for key,value in pairs(request)do req[key]=value end
        launch(req,job,function(result)
            if self.closed or self.jobs.query~=job or self.query_serial~=job.serial then return end
            self.jobs.query=nil
            local latest=self.get(id)
            if not source(id) or not latest or not latest.enabled or latest.revision~=job.revision or not latest.cache or latest.cache.file~=job.file then callback({ok=false,code='stale'});return end
            if result.ok and req.op=='now' then
                for key,item in pairs(result.items or {})do self.brief[id..'/'..key]={value=item,time=os.time(),file=job.file,revision=job.revision} end
            end
            callback(result)
        end)
    end
    function self.cached(id,key,expected_file,expected_revision)
        local hit=self.brief[id..'/'..key]
        if not expected_revision then local c=self.get(id);expected_file=c and c.enabled and c.cache and c.cache.file;expected_revision=c and c.revision end
        if hit and expected_file and hit.file==expected_file and hit.revision==expected_revision and os.time()-hit.time<30 then
            local item=hit.value
            if item.current and os.time()>=item.current.stop then return nil end
            return item
        end
    end
    function self.tick()
        if self.closed or self.jobs.refresh then return end
        local data=self.read();local registry=store.read()
        if not data or not registry then return end
        for _,src in ipairs(registry.sources)do
            local c=data.sources[src.id]
            if c and c.enabled and c.interval>0 and os.time()-(c.checked or 0)>=math.max(c.error and 10 or 0,c.interval)*60 then self.refresh(src.id);return end
        end
        if next(data.sources) and not self.jobs.query and (not self.last_collect or os.time()-self.last_collect>=600) then
            self.last_collect=os.time()
            local job={};self.jobs.collect=job
            launch({op='collect',cache_root=cache_root,keep=retained()},job,function()
                if self.jobs.collect==job then self.jobs.collect=nil end
            end)
        end
    end
    function self.shutdown()
        self.closed=true;self.cancel_query();self.cancel_refresh()
        local job=self.jobs.collect
        if job then if job.watch then job.watch:kill() end;if job.request then pcall(mp.abort_async_command,job.request)end;cleanup(job)end
        if self.timer then self.timer:kill() end
    end
    if not O.query_only then self.timer=mp.add_periodic_timer(60,self.tick)end
    return self
end
return M
