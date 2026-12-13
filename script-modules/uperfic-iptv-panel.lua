-- EPG lane for the native channel panel. Explicit archive actions are
-- revalidated against the immutable guide pointer and producer-owned channels.
local M={}
function M.new(O)
    local mp,api,utils=O.mp,O.api,O.utils
    local self={}
    local function range(date)
        local y,m,d=tostring(date):match('^(%d%d%d%d)%-(%d%d)%-(%d%d)$');if not y then return end
        local start=os.time({year=tonumber(y),month=tonumber(m),day=tonumber(d),hour=0,min=0,sec=0})
        if not start or os.date('%Y-%m-%d',start)~=date then return end
        local parts=os.date('*t',start);parts.day=parts.day+1;parts.isdst=nil
        return start,os.time(parts)
    end
    function self.cancel()
        self.current=nil;api.cancel_query()
        if self.clock then self.clock:kill();self.clock=nil end
    end
    local function decorate(c,items)
        for _,e in ipairs(items or {})do
            e.replay=O.catchup and O.catchup.url(c,e)~=nil or false
            -- Programme IDs/URLs stay with the producer, never in uosc payloads.
            e.catchup_id=nil
        end
    end
    function self.request(lease,raw)
        local req=type(raw)=='table'and raw or utils.parse_json(raw or '')
        if type(req)~='table'or not O.valid(lease,req.source)or type(req.serial)~='number'then return end
        if req.action=='replay'then
            local current=self.current;local record=self.records and self.records[req.rowid]
            if not current or current.serial~=req.serial or current.source~=req.source or not record
                    or current.index~=req.index or not O.replay then return end
            local channel=record.channel;local saved=record.entry;local cfg=api.get(req.source)
            if not cfg or not cfg.cache or cfg.cache.file~=self.file or cfg.revision~=self.revision then return end
            local session=O.session and O.session()
            if self.clock then self.clock:kill();self.clock=nil end
            api.query(req.source,{op='detail',channel=channel,rowid=saved.rowid,purpose='panel'},function(result)
                if self.current~=current or not O.valid(lease,req.source)or O.session and session~=O.session()then return end
                local e=result.ok and result.items and result.items[1]
                if e and e.start==saved.start and e.stop==saved.stop and e.title==saved.title
                        and O.catchup.url(channel,e)then O.replay(req.source,channel,e)
                else mp.osd_message(O.t('此节目暂不可回看'),3)end
                if self.current==current then self.request(lease,current)end
            end)
            return
        end
        if req.action=='close'then self.cancel();return end
        if req.action~='open'and req.action~='date'and req.action~='page'and req.action~='now'and req.action~='search'then return end
        self.cancel();self.current=req;self.records={}
        local cfg=api.get(req.source);self.file=cfg and cfg.cache and cfg.cache.file;self.revision=cfg and cfg.revision
        local function valid()return self.current==req and O.valid(lease,req.source)end
        local function send(data)
            if not valid()then return end
            data.token=lease;data.source=req.source;data.serial=req.serial
            mp.commandv('script-message-to','uosc','iptv-guide-data',utils.format_json(data))
        end
        local function query(request,callback)
            request.purpose='panel'
            api.query(req.source,request,function(result)
                if not valid()then return end
                if result.code=='stale'and not req.retry_stale then
                    self.clock=mp.add_timeout(.1,function()
                        if valid()then local retry={};for k,v in pairs(req)do retry[k]=v end;retry.retry_stale=true;self.request(lease,retry)end
                    end)
                    return
                end
                callback(result)
            end)
        end
        local channels=O.channels();local c=type(req.index)=='number'and req.index%1==0 and channels[req.index]
        if req.action=='search'then
            local query_text=type(req.query)=='string'and req.query:sub(1,384)or ''
            if #query_text<2 then send({ok=true,items={},search=true,query=query_text});return end
            local records={};local indices={}
            for index,channel in ipairs(channels)do
                records[#records+1]={name=channel.name,tvg_id=channel.tvg_id,tvg_name=channel.tvg_name,group=channel.group}
                indices[O.key(channel)]=indices[O.key(channel)]or index
            end
            query({op='search',query=query_text,current_only=req.current_only==true,channels=records,limit=40,offset=math.max(0,math.min(tonumber(req.offset)or 0,1000000))},function(result)
                for _,entry in ipairs(result.items or {})do
                    local key=result.live_keys and result.live_keys[entry.channel];entry.index=key and indices[key]
                    local channel=entry.index and channels[entry.index];entry.channel_name=channel and channel.name
                    if channel then decorate(channel,{entry})end
                end
                result.search=true;result.query=query_text;result.current_only=req.current_only==true;result.offset=tonumber(req.offset)or 0;result.live_keys=nil;send(result)
                if not result.ok then return end
                local delay=30
                for _,entry in ipairs(result.items or {})do
                    for _,boundary in ipairs({entry.start or 0,entry.stop or 0})do
                        if boundary>os.time()then delay=math.min(delay,math.max(.1,boundary-os.time()+.05))end
                    end
                end
                self.clock=mp.add_timeout(delay,function()if valid()then self.request(lease,req)end end)
            end)
            return
        end
        if not c or c.supported==false then send({ok=false,code='source_missing'});return end
        local channel={name=c.name,tvg_id=c.tvg_id,tvg_name=c.tvg_name,group=c.group}
        query({op='days',channel=channel},function(days)
            if not days.ok then send(days);return end
            local dates=days.days or {};local date=req.date
            if req.action=='now'or not date then date=os.date('%Y-%m-%d')end
            local exists=false;for _,d in ipairs(dates)do if date==d then exists=true end end
            if not exists and req.action~='now'then date=dates[#dates]end
            local begin,finish=range(date)
            if not begin then send({ok=true,items={},days=dates,index=req.index,name=c.name,match=days.match,code=days.match and days.match.state});return end
            query({op='schedule',channel=channel,begin=begin,['end']=finish,limit=40,
                offset=math.max(0,math.min(tonumber(req.offset)or 0,1000000)),
                anchor=(req.action=='now'or req.action=='open')and os.time()or nil},function(result)
                for _,e in ipairs(result.items or {})do
                    local saved={};for k,v in pairs(e)do saved[k]=v end
                    self.records[e.rowid]={channel=c,entry=saved}
                end
                decorate(c,result.items)
                result.days=dates;result.date=date;result.index=req.index;result.name=c.name;send(result)
                local delay=30
                for _,e in ipairs(result.items or {})do
                    for _,v in ipairs({e.start or 0,e.stop or 0})do if v>os.time()then delay=math.min(delay,math.max(.1,v-os.time()+.05))end end
                end
                self.clock=mp.add_timeout(delay,function()
                    if valid()then local next_req={};for k,v in pairs(req)do next_req[k]=v end
                        next_req.action='page';next_req.date=date;next_req.offset=result.offset or 0;self.request(lease,next_req)end
                end)
            end)
        end)
    end
    function self.shutdown()self.cancel();api.shutdown()end
    return self
end
return M
