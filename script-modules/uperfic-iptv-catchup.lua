-- Source-declared archive URLs only. No provider discovery, shell evaluation,
-- network requests or global player options. Unix epochs are timezone neutral;
-- calendar placeholders follow the provider's declared correction/local clock.
local M={}
local function finite(n)return type(n)=='number'and n==n and math.abs(n)<100000000000 end
local function http(url)
    return type(url)=='string'and #url<=16384 and url:match('^https?://[^/%s?#]+')
        and not url:find('[%z\1-\32\127|\\]')
end
local function encode(value)return tostring(value):gsub('[^%w%-_%.~]',function(c)return string.format('%%%02X',c:byte())end)end
local function append(url,query)
    local base,fragment=url:match('^(.-)(#.*)$');base=base or url;fragment=fragment or ''
    if query:sub(1,1)=='?'or query:sub(1,1)=='&'then
        query=(base:find('?',1,true)and '&'or '?')..query:sub(2)
    end
    return base..query..fragment
end
local calendar={Y='%Y',m='%m',d='%d',H='%H',M='%M',S='%S'}
local function formatted(epoch,format)
    if format:find('yyyy',1,true)then
        if #format>128 or format:find('[^yMdHhms%-%._:T]')then return end
        local tokens={yyyy='%Y',MM='%m',dd='%d',HH='%H',hh='%H',mm='%M',ss='%S'}
        for _,key in ipairs({'yyyy','MM','dd','HH','hh','mm','ss'})do
            format=format:gsub(key,function()return tokens[key]end)
        end
        return os.date(format,epoch)
    end
    if #format>128 or format:find('[^YmdHMS%-%._:T]')then return end
    return (format:gsub('[YmdHMS]',function(k)return os.date(calendar[k],epoch)end))
end
function M.url(channel,entry,now)
    now=now or os.time()
    local c=channel and channel.catchup
    if not c or channel.supported==false then return nil,'unsupported' end
    if not finite(now)or not entry or not finite(entry.start)or not finite(entry.stop)
        or entry.stop<=entry.start or entry.stop>now or entry.state~='past' then return nil,'not_past' end
    if not finite(c.days)or c.days<=0 or c.days>365 or entry.start<now-c.days*86400 then return nil,'expired' end
    if not finite(c.correction)or math.abs(c.correction)>24 then return nil,'template' end
    local start=math.floor(entry.start+c.correction*3600)
    local finish=math.floor(entry.stop+c.correction*3600)
    local duration=finish-start
    local source=c.source or '';local mode=c.mode;local url=channel.entry_url or channel.url
    if not http(url)or type(source)~='string'then return nil,'template' end
    if mode=='default'or mode=='vod'then
        if source==''then return nil,'template' end
        url=source
    elseif mode=='append'then
        if source==''then return nil,'template' end
        url=append(url,source)
    elseif mode=='shift'or mode=='archive'or mode=='timeshift'then
        url=source~=''and source or url
        url=append(url,mode=='archive'and '?archive={utc}&archive_end={utcend}'or mode=='timeshift'and '?timeshift={utc}&timenow={lutc}'or '?utc={utc}&lutc={lutc}')
    elseif mode=='flussonic'or mode=='flussonic-hls'or mode=='flussonic-dash'or mode=='flussonic-ts'then
        url=source~=''and source or url
        local path,query=url:match('^([^?#]+)(.*)$');local directory,file=path:match('^(.*)/([^/]+)$')
        if not directory then return nil,'template' end
        local ext=file:match('%.([%w]+)$')
        if mode=='flussonic-dash'or ext=='mpd'then file='archive-{utc}-{duration}.mpd'
        elseif mode=='flussonic-ts'or ext=='ts'then file='timeshift_abs-{utc}.ts'
        elseif file=='index.m3u8'then file='archive-{utc}-{duration}.m3u8'
        elseif file=='video.m3u8'then file='video-{utc}-{duration}.m3u8'
        else file='timeshift_abs-{utc}.m3u8'end
        url=directory..'/'..file..query
    elseif mode=='xc'then
        local base,path,query=url:match('^(https?://[^/]+)([^?#]*)(.*)$')
        path=path and path:gsub('^/live/','/')
        if not path then return nil,'template' end
        local user,pass,id,ext=path:match('^/([^/]+)/([^/]+)/(%d+)%.?(%w*)$')
        if not user then return nil,'template' end
        url=base..'/timeshift/'..user..'/'..pass..'/'..math.max(1,math.ceil(duration/60))..'/'..os.date('%Y-%m-%d:%H-%M',start)..'/'..id..'.'..(ext~=''and ext or 'ts')..query
    else return nil,'unsupported' end
    local values={utc=start,start=start,utcend=finish,['end']=finish,lutc=now,now=now,timestamp=now,current_utc=now,duration=duration,offset=now-entry.start}
    local invalid=false;local replaced=0
    -- Dollar-prefixed aliases have identical substitution semantics.
    url=url:gsub('%${','{')
    url=url:gsub('{([^{}]+)}',function(spec)
        replaced=replaced+1
        local boundary,format=spec:match('^%(([ben])%)(.+)$')
        if boundary then
            local result=formatted(boundary=='b'and start or boundary=='e'and finish or now,format)
            if not result then invalid=true;return ''end
            return result
        end
        local key,arg=spec:match('^([^:]+):(.+)$');key=key or spec
        if key=='catchup-id'then
            if type(entry.catchup_id)~='string'or entry.catchup_id==''then invalid=true;return ''end
            if mode=='vod'and source=='{catchup-id}'then return entry.catchup_id end
            return encode(entry.catchup_id)
        end
        local value=values[key]
        if value then
            if arg then
                if key=='duration'or key=='offset'then
                    local divisor=tonumber(arg)
                    if not divisor or divisor<1 or divisor%1~=0 then invalid=true;return ''end
                    return tostring(math.floor(value/divisor))
                end
                local result=formatted(value,arg);if not result then invalid=true;return ''end;return result
            end
            return string.format('%.0f',value)
        end
        if calendar[spec]then return os.date(calendar[spec],start)end
        invalid=true;return ''
    end)
    -- A fixed unrelated URL is not an archive template. Built-in modes encode
    -- a start even when their input URL contained no placeholders.
    if invalid or (replaced==0 and mode~='xc'and mode~='vod')or url:find('[{}]')or not http(url)then return nil,'template'end
    return url,nil,duration
end
return M
