-- Source-scoped EPG menus and bounded programme summaries. Playback stays owned
-- by IPTV. These menus never execute XML values or construct media URLs.
local M={}
function M.new(O)
    local mp,utils,api,state,store=O.mp,O.utils,O.api,O.state,O.store
    local t=O.i18n.t
    local self={serial=0,lookup={},visible=nil,guide_maps={}}
    local panel
    local candidates,origin
    local function source(id)
        local registry=store.read();return registry and store.find(registry,id)
    end
    local function token()
        self.serial=self.serial+1;return tostring(self.serial)..'-'..tostring(math.floor(mp.get_time()*1000))
    end
    local function row(title,hint)
        return {title=title,hint=hint,selectable=false,muted=true}
    end
    local function action(title,name,args,hint)
        return {title=t(title),hint=hint,keep_open=true,value={'script-message-to',O.script_name,'epg-action',self.page and self.page.token or '',name,utils.format_json(args or {})}}
    end
    local function internal_back()
        if self.page.parent then return action('← 返回上一级','back') end
        if self.page.kind=='guide' then return {title=t('← 返回频道列表'),keep_open=true,value={'script-message-to',O.script_name,'menu'}}end
        if self.page.kind=='current' then return {title=t('← 返回频道操作'),keep_open=true,value={'script-message-to',O.script_name,'current-channel'}} end
        return {title=t('← 返回订阅详情'),keep_open=true,value={'script-message-to',O.script_name,'source-actions',self.page.source}}
    end
    local function stop_clock()
        if self.clock then self.clock:kill();self.clock=nil end
    end
    local function page_clock(p,result,entries,refresh)
        stop_clock()
        local delay=30
        if result.code=='stale' and not p.retry_stale then delay=.1;p.retry_stale=true else p.retry_stale=nil end
        for _,entry in ipairs(entries or {})do
            for _,value in ipairs({entry.start or 0,entry.stop or 0})do
                if value>os.time() then delay=math.min(delay,math.max(.1,value-os.time()+.05))end
            end
        end
        self.clock=mp.add_timeout(delay,function()
            if self.page==p and mp.get_property_native('user-data/uosc/menu/type')=='iptv_epg_'..p.kind then refresh()end
        end)
    end
    local function notify(code)
        local messages={disabled='节目单已关闭',source_missing='IPTV 订阅不存在',busy='节目单正在更新',unconfigured='尚未设置节目单',no_cache='节目单尚未就绪',config_invalid='节目单设置格式无效',invalid_url='节目单地址无效',file_missing='节目单文件不存在',xml_entity='节目单包含不允许的 XML 实体',xml_malformed='节目单 XML 格式损坏',not_xmltv='文件不是 XMLTV 节目单',timeout='节目单更新超时',cancelled='已取消节目单更新'}
        mp.osd_message(t(messages[code] or '节目单操作失败，原缓存已保留'),3)
    end
    local states={unconfigured='尚未设置节目单',disabled='节目单已关闭',no_cache='节目单尚未就绪',error='节目单加载失败',loading='正在读取节目单…',unmatched='频道未匹配',conflict='频道匹配有歧义',unbound='已取消节目单匹配',manual_missing='人工绑定频道已不存在',overlap='节目时段重叠',no_programme='当前时段暂无节目',stale='节目单已过期',source_missing='订阅已删除'}
    local function state_text(value)return t(states[value] or '节目单暂不可用') end
    local function clock_time(epoch)return epoch and os.date('%H:%M',epoch) or '' end
    function self.summary(item)
        if item and item.current then
            local c=item.current
            return {text=clock_time(c.start)..'–'..clock_time(c.stop)..' '..c.title..' · '..math.floor(c.progress*100)..'%',valid_until=c.stop,
                title=c.title,start=c.start,stop=c.stop,next_title=item.next and item.next.title or nil}
        end
        return {text=state_text(item and item.state or 'loading')}
    end
    local function send(menu,items,title,extra)
        local data={type=menu,title=title,items=items,min_width=560,search_style='palette',epg_center=true}
        for key,value in pairs(extra or {})do data[key]=value end
        local same=mp.get_property_native('user-data/uosc/menu/type')==menu and self.rendered_token==self.page.token
        mp.commandv('script-message-to','uosc',same and 'update-menu' or 'open-menu',utils.format_json(data))
        self.rendered_token=self.page.token
    end
    local function page(kind,id,parent,extra)
        api.cancel_query();stop_clock();self.visible=nil
        self.input_page=nil
        self.page={kind=kind,source=id,parent=parent,token=token()}
        for key,value in pairs(extra or {})do self.page[key]=value end
        self.rendered_token=nil
        return self.page
    end
    local function prompt(title,initial,callback)
        local p=self.page;self.input_page=p;stop_clock();api.cancel_query()
        O.prompt(title,initial,function(value)
            if self.input_page~=p or self.page~=p then return end
            self.input_page=nil;callback(value)
        end)
    end
    function self.prepare(id)
        local c,err=api.get(id)
        self.menu_epg_state=err or api.jobs.refresh and api.jobs.refresh.id==id and 'loading'
            or not c and 'unconfigured'or not c.enabled and 'disabled'or not c.cache and(c.error and 'error'or 'no_cache')or 'ready'
        self.enabled_for_menu=c and c.enabled and c.cache~=nil and source(id)~=nil
        self.lookup={};self.url_lookup={};self.menu_source=id
        self.menu_cache_file=c and c.cache and c.cache.file
        self.menu_revision=c and c.revision
        self.menu_cache_error=c and c.error;self.menu_cache_updated=c and c.cache and c.cache.updated
        local src=source(id);local map=self.guide_maps[id]
        self.menu_map=map and c and c.cache and map.file==c.cache.file and map.revision==c.revision and src and map.source_revision==src.revision and map or nil
        if self.tv_source~=id or not self.menu_map then self.tv_only=false end
        return self.enabled_for_menu
    end
    function self.decorate(channel,item)
        local key=O.key(channel);item.epg_key=key;self.lookup[key]=channel;self.url_lookup[channel.url]=channel
        if state.active and state.active.source_id~=self.menu_source then item.active=false end
        local brief=self.enabled_for_menu and api.cached(self.menu_source,key,self.menu_cache_file,self.menu_revision)
        item.epg_summary=self.summary(brief or {state=self.enabled_for_menu and 'loading'or self.menu_epg_state})
    end
    function self.menu_fields(menu)
        self.menu_token=token()
        menu.epg_token=self.menu_token;menu.epg_source=self.menu_source
        menu.on_epg_visible={'script-message-to',O.script_name,'epg-visible'}
        menu.callback={O.script_name,'epg-menu-event',self.menu_token}
        if state.view.mode~='groups' then
            menu.epg_integrated=true;menu.min_width=780
            menu.iptv_layout=true;menu.iptv_script=O.script_name
            menu.iptv_reset=self.reset_browser;self.reset_browser=nil
            menu.iptv_view=state.view.mode..':'..tostring(state.view.group or '')..':'..tostring(self.tv_only)
            menu.iptv_group=state.view.mode=='group'and state.view.group or nil
            local registry=store.read()
            menu.iptv_source_name=(registry and store.find(registry,self.menu_source)or {}).name
            -- Presentation snapshot only; IDs still go through select-source.
            -- Never send subscription locations, credentials or cache payloads.
            menu.iptv_sources={}
            for _,src in ipairs(registry and registry.sources or {})do
                menu.iptv_sources[#menu.iptv_sources+1]={id=src.id,title=src.name,count=src.channel_count,
                    active=src.id==self.menu_source}
            end
            local choices=self.source_candidates(self.menu_source)
            local c=api.get(self.menu_source)
            menu.iptv_epg={state=self.menu_epg_state,candidates=#choices,
                origin=#choices==1 and choices[1].origin or nil,error=c and c.error,
                action=self.menu_epg_state=='loading'and 'cancel'or self.menu_epg_state=='disabled'and 'enable'
                    or not c and #choices==1 and 'use-source'or not c and #choices>1 and 'choose-source'
                    or c and c.enabled and 'refresh'or 'settings'}
            local tools={}
            local function tool(label,command,arg,active)
                tools[#tools+1]={title=t(label),active=active==true,value={'script-message-to',O.script_name,command,arg or ''}}
            end
            tool('全部','open-all','',state.view.mode=='all' and not self.tv_only)
            tool('仅看有节目单','epg-tv',self.menu_source,self.tv_only)
            tool('分组…','open-groups');tool('收藏','favorites');tool('节目单','epg-guide',self.menu_source)
            if state.active then tool('频道操作','current-channel')end
            menu.epg_tools=tools
            menu.bind_keys={'ctrl+g','ctrl+f','alt+1','mbtn_right'}
            menu.footnote=nil
            local channels={};for _,item in ipairs(menu.items)do if item.epg_key then channels[#channels+1]=item end end
            if self.tv_only and self.menu_map then
                local filtered={};for _,item in ipairs(channels)do if self.menu_map.keys[item.epg_key]then filtered[#filtered+1]=item end end;channels=filtered
            end
            menu.items=channels
            menu.title=t('电视直播')..' · '..(#channels)..' '..t('条频道记录')
            menu.epg_status=not self.enabled_for_menu and t('暂无节目单 · 频道可正常播放')or self.menu_map and t('节目单已加载 · %d 个逻辑频道已匹配',self.menu_map.matched) or t('节目单已加载 · 可筛选有节目单的频道')
            if self.menu_cache_error and self.menu_cache_updated then
                menu.title=menu.title..' · '..t('缓存更新于 %s',os.date('%m/%d %H:%M',self.menu_cache_updated))
                menu.epg_status=t('正在使用上次成功缓存')..' · '..menu.epg_status
            end
        end
    end
    function self.visible_query(raw)
        if not self.enabled_for_menu then return end
        local v=type(raw)=='table' and raw or utils.parse_json(raw or '')
        if not v or v.token~=self.menu_token or v.source~=state.selected_source_id or v.source~=self.menu_source
                or mp.get_property_native('user-data/uosc/menu/type')~='iptv_channels' or type(v.keys)~='table' or #v.keys>80 then return end
        self.visible=v;stop_clock()
        local channels,seen={},{ }
        for _,key in ipairs(v.keys)do local c=self.lookup[key];if c and not seen[key]then channels[#channels+1]={name=c.name,tvg_name=c.tvg_name,tvg_id=c.tvg_id,group=c.group};seen[key]=true end end
        if #channels==0 then return end
        api.query(v.source,{op='now',channels=channels},function(result)
            if self.visible~=v or self.menu_token~=v.token or state.selected_source_id~=v.source
                    or mp.get_property_native('user-data/uosc/menu/type')~='iptv_channels' then return end
            local items={};local delay=result.code=='stale' and not v.retry_stale and .1 or 30
            v.retry_stale=result.code=='stale' and not v.retry_stale or nil
            for _,c in ipairs(channels)do
                local key=O.key(c);local item=result.ok and result.items[key] or {state=result.code}
                items[key]=self.summary(item)
                if item and item.current then delay=math.min(delay,math.max(.1,item.current.stop-os.time()+.05)) end
            end
            mp.commandv('script-message-to','uosc','iptv-epg-summary',utils.format_json({token=v.token,source=v.source,items=items}))
            self.clock=mp.add_timeout(delay,function()if self.visible==v then self.visible_query(v) end end)
        end)
    end
    origin=function(c)
        if c.type=='url' then
            local authority=c.location:match('^%a+://([^/?#]+)')
            return authority and authority:gsub('^.*@','') or t('订阅地址')
        end
        return t('本地节目单') -- full path is visible only in explicit edit input
    end
    candidates=function(id)
        local src=source(id);local result=src and store.cached(src)
        return result and type(result.epg_candidates)=='table' and result.epg_candidates or {}
    end
    function self.source_candidates(id)
        local choices={}
        for index,c in ipairs(candidates(id))do
            if type(c)=='table'and type(c.location)=='string'and c.location:match('^https?://[^/%s@]+')and not c.location:find('%s')then
                choices[#choices+1]={index=index,origin=origin({type='url',location=c.location})}
            end
        end
        return choices
    end
    function self.inline_refresh(id)
        if api.jobs.refresh then notify('busy');return end
        local job={source=id};self.inline_job=job
        local ok,err=api.refresh(id,function(result)
            self.guide_maps[id]=nil
            if self.inline_job~=job then return end
            self.inline_job=nil
            if state.selected_source_id==id and self.menu_source==id and mp.get_property_native('user-data/uosc/menu/type')=='iptv_channels'then
                O.show_menu()
                if not result.ok then notify(result.code)end
            end
        end)
        if not ok then self.inline_job=nil;notify(err)end
        O.show_menu()
    end
    function self.use_source_candidate(id,index)
        if api.get(id)then return end -- never replace an existing manual/disabled source
        local choice
        for _,item in ipairs(self.source_candidates(id))do if item.index==index then choice=item;break end end
        local candidate=choice and candidates(id)[index]
        if not candidate then notify('invalid_url');return end
        local ok,err=api.configure(id,{type='url',location=candidate.location,enabled=true})
        if not ok then notify(err);return end
        self.page=nil;self.inline_refresh(id)
    end
    function self.quick_action(lease,raw)
        if lease~=self.menu_token or self.menu_source~=state.selected_source_id or mp.get_property_native('user-data/uosc/menu/type')~='iptv_channels'then return end
        local args=utils.parse_json(raw or '{}')or {};local id=self.menu_source;local c=api.get(id)
        if args.action=='use-source'and not c then
            local choices=self.source_candidates(id);if #choices==1 then self.use_source_candidate(id,choices[1].index)end
        elseif args.action=='choose-source'and not c then
            page('candidates',id,{kind='channels',source=id},{quick=true});local items={{title=t('← 返回频道列表'),keep_open=true,value={'script-message-to',O.script_name,'menu'}}}
            items[#items+1]=row(t('选择后自动保存并更新节目单'))
            for _,choice in ipairs(self.source_candidates(id))do items[#items+1]=action(t('订阅节目单 %d',choice.index),'quick-candidate',{index=choice.index},choice.origin)end
            send('iptv_epg_candidates',items,t('订阅自带节目单'))
        elseif args.action=='cancel'then api.cancel_refresh(id);self.inline_job=nil;O.show_menu()
        elseif args.action=='enable'and c then
            local ok,err=api.configure(id,{enabled=true});if not ok then notify(err)elseif c.cache then O.show_menu()else self.inline_refresh(id)end
        elseif args.action=='refresh'and c and c.enabled then self.inline_refresh(id)
        elseif args.action=='match'then
            local records=O.panel_channels();local channel=type(args.index)=='number'and records[args.index]
            if channel then self.bind_menu({source_id=id,name=channel.name,tvg_id=channel.tvg_id,tvg_name=channel.tvg_name,group=channel.group},{kind='channels',source=id})end
        elseif args.action=='settings'then self.guide(id,{kind='channels',source=id})end
    end
    function self.settings(id,parent)
        if not source(id) then notify('source_missing');return end
        page('settings',id,parent);self.render_settings()
    end
    function self.render_settings()
        local p=self.page;if not p or p.kind~='settings' then return end
        local c,err=api.get(p.source);local items={internal_back()}
        if err then items[#items+1]=row(state_text(err));send('iptv_epg_settings',items,t('节目单（EPG）'));return end
        if c then
            items[#items+1]=row(t('节目单来源'),origin(c))
            items[#items+1]=action(c.enabled and '关闭节目单' or '开启节目单','toggle',nil,t(c.enabled and '已开启' or '已关闭'))
            items[#items+1]=action('手动更新节目单','refresh')
            if api.jobs.refresh and api.jobs.refresh.id==p.source then items[#items+1]=action('取消节目单更新','cancel');items[#items+1]=row(state_text('loading')) end
            items[#items+1]=action('自动更新周期…','interval',nil,c.interval==0 and t('仅手动') or c.interval%60==0 and t('%d 小时',c.interval/60) or t('%d 分钟',c.interval))
            items[#items+1]=action(c.toast==false and '开启切台节目提示' or '关闭切台节目提示','toast')
            if c.cache then
                items[#items+1]=row(t('最近成功更新'),os.date('%m/%d %H:%M',c.cache.updated))
                items[#items+1]=row(t('节目总数'),tostring(c.cache.stats.programmes))
                items[#items+1]=row(t('EPG 频道'),tostring(c.cache.stats.channels))
                items[#items+1]=action('频道匹配诊断…','mapping')
                items[#items+1]=action('选择频道查看节目单…','choices')
                items[#items+1]=action('节目搜索…','search')
                items[#items+1]=action('清除节目单缓存','clear-cache')
            else items[#items+1]=row(state_text('no_cache')) end
            if c.error then items[#items+1]=row(t('更新失败，正在使用上次成功缓存'),t('错误：%s',c.error)) end
        else items[#items+1]=row(state_text('unconfigured')) end
        items[#items+1]=action('设置 EPG 订阅地址…','input-url')
        items[#items+1]=action('设置本地 XML / GZ 路径…','input-file')
        if #candidates(p.source)>0 then items[#items+1]=action('M3U 提供的节目单候选…','candidates') end
        send('iptv_epg_settings',items,t('节目单（EPG）'))
    end
    local function set_location(kind,value,expected)
        if self.page~=expected or not source(expected.source) then return end
        value=tostring(value or ''):match('^%s*(.-)%s*$'):gsub('^"(.-)"$','%1')
        local saved,err=api.configure(expected.source,{type=kind,location=value,enabled=true})
        if not saved then notify(err);return end
        local p=page('guide',expected.source,expected.parent)
        self.render_guide();self.start_refresh(p,true)
    end
    function self.action(lease,name,raw)
        local p=self.page
        if not p or lease~=p.token or not tostring(mp.get_property_native('user-data/uosc/menu/type') or ''):match('^iptv_epg_') then return end
        local args=utils.parse_json(raw or '{}') or {}
        if name=='quick-candidate'and p.quick then self.use_source_candidate(p.source,tonumber(args.index))
        elseif name=='back' then
            local parent=p.parent
            if parent then self.restore(parent) end
        elseif name=='toggle' or name=='toast' then
            local c=api.get(p.source)
            local ok,err=c and api.configure(p.source,name=='toggle' and {enabled=not c.enabled} or {toast=c.toast==false})
            if not ok then notify(err);return end
            self.render_settings()
        elseif name=='refresh' then self.start_refresh(p,false)
        elseif name=='cancel' then api.cancel_refresh(p.source);if p.kind=='guide'then self.render_guide()else self.render_settings()end
        elseif name=='clear-cache' then local ok,err=api.clear(p.source);if not ok then notify(err)end;self.render_settings()
        elseif name=='pick-file' then
            self.input_page=p;stop_clock();api.cancel_query()
            local accepted=O.pick_file(function(value)
                if self.page~=p or self.input_page~=p then return end
                self.input_page=nil
                if value then set_location('file',value,p)else self.guide(p.source,p.parent)end
            end)
            if not accepted then self.input_page=nil end
        elseif name=='tv' then self.open_tv(p.source)
        elseif name=='advanced' then self.settings(p.source,p)
        elseif name=='input-url' or name=='input-file' then
            local kind=name=='input-url' and 'url' or 'file';local c=api.get(p.source)
            prompt(kind=='url' and 'EPG 订阅地址：' or '本地 XML / GZ 文件路径：',c and c.type==kind and c.location or '',function(value)set_location(kind,value,p)end)
        elseif name=='interval' then
            page('interval',p.source,p)
            local items={internal_back()}
            for _,rate in ipairs({0,360,720,1440,2880})do items[#items+1]=action(rate==0 and '仅手动' or t('%d 小时',rate/60),'set-interval',{value=rate}) end
            items[#items+1]=action('自定义分钟数…','custom-interval')
            send('iptv_epg_interval',items,t('节目单更新周期'))
        elseif name=='set-interval' then
            local ok,err=api.configure(p.source,{interval=tonumber(args.value)})
            if not ok then notify(err);return end;self.restore(p.parent)
        elseif name=='custom-interval' then
            prompt('更新间隔（分钟，5–10080；0 仅手动）：','720',function(value)
                if self.page~=p then return end
                local number=tonumber(value);if not number then notify('config_invalid');return end
                local ok,err=api.configure(p.source,{interval=number});if ok then self.restore(p.parent) else notify(err) end
            end)
        elseif name=='candidates' then
            page('candidates',p.source,p);local items={internal_back()}
            items[#items+1]=row(t('来源：M3U 头部；确认后才会读取'))
            for index,c in ipairs(candidates(p.source))do
                if type(c)=='table' and type(c.location)=='string' then
                    items[#items+1]=action(t('候选 %d',index),'candidate',{index=index},tostring(c.attribute or '')..' · '..origin({type='url',location=c.location}))
                end
            end
            send('iptv_epg_candidates',items,t('节目单候选'))
        elseif name=='candidate' then
            local list=candidates(p.source);local candidate=list[tonumber(args.index)]
            if candidate and type(candidate.location)=='string' then
                -- Explicit edit/submit is the confirmation; no request on preview.
                local kind=candidate.location:match('^file:') and 'file' or 'url'
                local value=candidate.location
                if kind=='file' then value=value:gsub('^file:///',''):gsub('%%(%x%x)',function(h)return string.char(tonumber(h,16))end) end
                prompt('确认或修改节目单地址（提交后读取）：',value,function(input)set_location(kind,input,p)end)
            end
        elseif name=='mapping' then self.mapping(p.source,p)
        elseif name=='settings' then self.settings(p.source,p)
        elseif self.more_action then self.more_action(name,args,p) end
    end
    function self.restore(p)
        if p.kind=='channels'then self.page=nil;O.show_menu()
        elseif p.kind=='guide' then self.guide(p.source,p.parent)
        elseif p.kind=='settings' then self.settings(p.source,p.parent)
        elseif p.kind=='mapping' then self.mapping(p.source,p.parent)
        elseif p.kind=='current' then self.current(p.channel,p.parent)
        elseif self.restore_more then self.restore_more(p) end
    end
    function self.current_item(a,items)
        items[#items+1]={title=t('当前节目与节目表…'),keep_open=true,value={'script-message-to',O.script_name,'epg-current'}}
    end
    local function channel_records(id)
        local src=source(id);local result=src and store.cached(src);local channels={};local seen={}
        for _,c in ipairs(result and result.channels or {})do
            local key=O.key(c)
            if c.supported~=false and not seen[key] then channels[#channels+1]=c;seen[key]=true end
        end
        return channels
    end
    local function guide_channels(id)
        local channels={};for _,c in ipairs(channel_records(id))do channels[#channels+1]={name=c.name,tvg_id=c.tvg_id,tvg_name=c.tvg_name,group=c.group}end
        return channels
    end
    function self.render_guide(result)
        local p=self.page;if not p or p.kind~='guide'then return end
        local config=api.get(p.source);local items={internal_back()}
        if api.jobs.refresh and api.jobs.refresh.id==p.source then
            items[#items+1]=row(t('正在加载节目单，请稍候…'))
            items[#items+1]=action('取消节目单更新','cancel')
        elseif config and config.enabled and config.cache then
            local counts=result and result.ok and result.counts
            local map=self.guide_maps[p.source]
            if counts then
                local keys={};local matched=0
                for key,entry in pairs(result.items or {})do if entry.state=='matched'then keys[key]=true;matched=matched+1 end end
                local src=source(p.source);map={keys=keys,matched=matched,file=config.cache.file,revision=config.revision,source_revision=src and src.revision}
                self.guide_maps[p.source]=map
            end
            local src=source(p.source)
            if map and map.file==config.cache.file and map.revision==config.revision and src and map.source_revision==src.revision then
                items[#items+1]=row(t('已匹配 %d 个频道',map.matched),t('节目单已加载')..' · '..os.date('%m/%d %H:%M',config.cache.updated))
                if map.matched>0 then items[#items+1]=action('查看电视节目','tv',nil,t('只显示已匹配的频道'))
                else
                    items[#items+1]=row(t('此节目单尚未匹配当前订阅的频道'))
                    items[#items+1]=row(t('抖音等个人直播通常没有电视节目单'))
                end
            elseif result and not result.ok then items[#items+1]=row(state_text(result.code))
            else items[#items+1]=row(t('正在匹配频道…'))end
            items[#items+1]=action('节目搜索…','search')
            items[#items+1]=action('手动更新节目单','refresh')
            if config.error then items[#items+1]=row(t('更新失败，正在使用上次成功缓存'))end
        else items[#items+1]=row(state_text(config and not config.enabled and 'disabled'or config and 'no_cache'or 'unconfigured'))end
        items[#items+1]=action(config and '更换节目单文件…'or '选择节目单文件…','pick-file',nil,'XML / GZ')
        if not (config and config.enabled and config.cache) then items[#items+1]=action('设置 EPG 订阅地址…','input-url')end
        items[#items+1]=action('更多设置…','advanced')
        send('iptv_epg_guide',items,t('节目单'))
    end
    function self.guide(id,parent,open_tv)
        if not source(id)then notify('source_missing');return end
        local p=page('guide',id,parent,{open_tv=open_tv})
        self.render_guide()
        local config=api.get(id)
        if config and config.enabled and config.cache then
            api.query(id,{op='mapping',channels=guide_channels(id)},function(result)
                if self.page~=p or mp.get_property_native('user-data/uosc/menu/type')~='iptv_epg_guide'then return end
                self.render_guide(result)
                if p.open_tv and result.ok and self.guide_maps[id]and self.guide_maps[id].matched>0 then
                    self.tv_only=true;self.tv_source=id;self.page=nil;O.show_channels(id)
                end
            end)
        end
    end
    function self.open_tv(id)self.guide(id,nil,true)end
    function self.clear_filter()self.tv_only=false end
    function self.start_refresh(p,auto)
        local ok,err=api.refresh(p.source,function(result)
            self.guide_maps[p.source]=nil
            if self.page~=p then return end
            if not result.ok then notify(result.code)end
            if p.kind=='guide'then self.guide(p.source,p.parent,auto and result.ok)else self.render_settings()end
        end)
        if not ok then notify(err)end
        if p.kind=='guide'then self.render_guide()else self.render_settings()end
    end
    local function parent_back_to_channels()
        return {title=t('← 返回频道列表'),keep_open=true,value={'script-message-to',O.script_name,'menu'}}
    end
    local function replay_channel(id,logical)
        local src=source(id);local result=src and store.cached(src)
        for _,c in ipairs(result and result.channels or {})do
            if O.key(c)==O.key(logical)and(not logical.url or c.url==logical.url)and c.catchup then return c end
        end
    end
    local programme_states={current='正在播放',future='即将播出',past='已播出',start_only='结束时间未知'}
    function self.current_more(p,items,item)
        if item and item.current and item.current.rowid then items[#items+1]=action('当前节目详情…','detail',{rowid=item.current.rowid}) end
        items[#items+1]=action('多日节目表…','days')
        items[#items+1]=action('节目搜索…','search')
        items[#items+1]=action('频道节目单匹配…','bind-menu')
    end
    function self.days(channel,parent)
        local p=page('days',channel.source_id,parent,{channel=channel})
        send('iptv_epg_days',{internal_back(),row(state_text('loading'))},t('多日节目表'))
        api.query(p.source,{op='days',channel=channel},function(result)
            if self.page~=p or mp.get_property_native('user-data/uosc/menu/type')~='iptv_epg_days' then return end
            local items={internal_back()}
            if result.ok then
                for _,date in ipairs(result.days or {})do items[#items+1]=action(date,'day',{date=date},date==os.date('%Y-%m-%d') and t('今天') or nil) end
                if #items==1 then items[#items+1]=row(t('此频道没有节目记录')) end
            else items[#items+1]=row(state_text(result.code)) end
            send('iptv_epg_days',items,t('多日节目表'))
        end)
    end
    local function day_range(date)
        local y,m,d=tostring(date):match('^(%d%d%d%d)%-(%d%d)%-(%d%d)$')
        if not y then return end
        local begin=os.time({year=tonumber(y),month=tonumber(m),day=tonumber(d),hour=0,min=0,sec=0})
        if not begin or os.date('%Y-%m-%d',begin)~=date then return end
        -- Calendar next day, not +86400, so local DST transitions stay correct.
        local parts=os.date('*t',begin);parts.day=parts.day+1;parts.isdst=nil
        return begin,os.time(parts)
    end
    function self.schedule(channel,date,offset,parent,reuse)
        local begin,finish=day_range(date);if not begin then return end
        local p=reuse or page('schedule',channel.source_id,parent,{channel=channel,date=date,offset=offset or 0})
        if not reuse then send('iptv_epg_schedule',{internal_back(),row(state_text('loading'))},channel.name..' · '..date)end
        api.query(p.source,{op='schedule',channel=channel,begin=begin,['end']=finish,offset=p.offset,limit=40},function(result)
            if self.page~=p or mp.get_property_native('user-data/uosc/menu/type')~='iptv_epg_schedule' then return end
            local items={internal_back()}
            if result.ok then
                p.records={}
                if p.offset>0 then items[#items+1]=action('上一页','schedule-page',{offset=math.max(0,p.offset-40)}) end
                for _,entry in ipairs(result.items or {})do
                    p.records[entry.rowid]=entry
                    local time_label=os.date('%m/%d %H:%M',entry.start)..(entry.stop and ('–'..clock_time(entry.stop)) or '')
                    local item=action(entry.title,'detail',{rowid=entry.rowid},time_label..' · '..t(programme_states[entry.state]))
                    item.active=entry.state=='current';items[#items+1]=item
                end
                if result.more then items[#items+1]=action('下一页','schedule-page',{offset=p.offset+40}) end
                if #result.items==0 then items[#items+1]=row(t('此日期没有节目记录')) end
            else items[#items+1]=row(state_text(result.code)) end
            send('iptv_epg_schedule',items,channel.name..' · '..date)
            page_clock(p,result,result.items,function()self.schedule(channel,date,p.offset,parent,p)end)
        end)
    end
    local function wrap(value)
        local lines,current,width={},'',0
        for glyph in tostring(value or ''):gmatch('[%z\1-\127\194-\244][\128-\191]*')do
            local size=#glyph>1 and 2 or 1
            if width+size>40 then lines[#lines+1]=current;current='';width=0 end
            current=current..glyph;width=width+size
        end
        if current~='' then lines[#lines+1]=current end
        return lines
    end
    function self.detail(channel,rowid,parent,reuse)
        local p=reuse or page('detail',channel.source_id,parent,{channel=channel,rowid=rowid})
        if not reuse then send('iptv_epg_detail',{internal_back(),row(state_text('loading'))},t('节目详情'))end
        api.query(p.source,{op='detail',channel=channel,rowid=rowid},function(result)
            if self.page~=p or mp.get_property_native('user-data/uosc/menu/type')~='iptv_epg_detail' then return end
            local items={internal_back()};local entry=result.ok and result.items and result.items[1];p.entry=entry
            if entry then
                p.entry=entry
                for _,line in ipairs(wrap(entry.title))do items[#items+1]=row(line)end
                items[#items+1]=row(t(programme_states[entry.state]),os.date('%m/%d %H:%M',entry.start)..(entry.stop and ('–'..os.date('%m/%d %H:%M',entry.stop)) or ''))
                if entry.subtitle~='' then for _,line in ipairs(wrap(entry.subtitle))do items[#items+1]=row(line)end end
                if entry.category~='' then items[#items+1]=row(t('类别'),entry.category)end
                if entry.language then items[#items+1]=row(t('节目语言'),entry.language)end
                if entry.description~='' then for _,line in ipairs(wrap(entry.description))do items[#items+1]=row(line)end end
                if entry.state=='current' then items[#items+1]=action('观看此频道','watch',{rowid=entry.rowid}) end
                local channel=replay_channel(p.source,p.channel)
                if channel and O.catchup.url(channel,entry)then items[#items+1]=action('回看此节目','replay',{rowid=entry.rowid})end
                items[#items+1]=action('多日节目表…','days')
            else items[#items+1]=row(result.ok and t('节目记录已更新，请返回刷新') or state_text(result.code)) end
            send('iptv_epg_detail',items,t('节目详情'))
            page_clock(p,result,result.items,function()self.detail(channel,rowid,parent,p)end)
        end)
    end
    function self.search(id,parent,query,offset,reuse)
        if not source(id) then notify('source_missing');return end
        local p=reuse or page('search',id,parent,{query=query or '',offset=offset or 0})
        local function render(result)
            local items={p.parent and internal_back() or parent_back_to_channels()};p.records={};p.channels={}
            if result and result.ok then
                for _,c in ipairs(channel_records(id))do p.channels[O.key(c)]=c end
                if p.offset>0 then items[#items+1]=action('上一页','search-page',{offset=math.max(0,p.offset-40)})end
                for _,entry in ipairs(result.items or {})do
                    local key=result.live_keys and result.live_keys[entry.channel];local channel=key and p.channels[key]
                    if channel then
                        p.records[entry.rowid]={entry=entry,channel=channel}
                        items[#items+1]=action(channel.name..' · '..entry.title,'search-detail',{rowid=entry.rowid},os.date('%m/%d %H:%M',entry.start)..' · '..t(programme_states[entry.state]))
                    end
                end
                if result.more then items[#items+1]=action('下一页','search-page',{offset=p.offset+40})end
                if #result.items==0 then items[#items+1]=row(t('没有匹配的节目'))end
            else items[#items+1]=row(result and state_text(result.code) or t('输入至少两个字搜索节目'))end
            send('iptv_epg_search',items,t('节目搜索'),{on_search={'script-message-to',O.script_name,'epg-search-query',p.token},search_debounce=350,search_suggestion=p.query})
        end
        if not reuse then render()end
        if #p.query>=2 then
            local channels={};for _,c in ipairs(channel_records(id))do channels[#channels+1]={name=c.name,tvg_id=c.tvg_id,tvg_name=c.tvg_name,group=c.group}end
            api.query(id,{op='search',query=p.query,offset=p.offset,limit=40,channels=channels},function(result)
                if self.page~=p or mp.get_property_native('user-data/uosc/menu/type')~='iptv_epg_search' then return end
                render(result)
                page_clock(p,result,result.items,function()self.search(id,parent,p.query,p.offset,p)end)
            end)
        end
    end
    function self.bind_menu(channel,parent,query,offset)
        local p=page('bind',channel.source_id,parent,{channel=channel,query=query or '',offset=offset or 0})
        send('iptv_epg_bind',{internal_back(),row(state_text('loading'))},t('频道节目单匹配'))
        api.query(p.source,{op='channels',query=p.query,offset=p.offset,limit=40},function(result)
            if self.page~=p or mp.get_property_native('user-data/uosc/menu/type')~='iptv_epg_bind' then return end
            local items={internal_back(),row(channel.name,channel.group)}
            local config=api.get(p.source);local saved=config and config.bindings[O.key(channel)]
            items[#items+1]=row(t('匹配规则'),saved==false and t('人工取消匹配') or saved and t('人工绑定')..' · '..saved or t('自动匹配'))
            items[#items+1]=action('取消此频道节目单匹配','unbind')
            items[#items+1]=action('恢复自动匹配','auto-bind')
            if result.ok then
                if p.offset>0 then items[#items+1]=action('上一页','bind-page',{offset=math.max(0,p.offset-40)})end
                for _,c in ipairs(result.items or {})do items[#items+1]=action(c.name,'set-bind',{id=c.id},c.id..(c.conflict and ' · '..t('匹配冲突') or ''))end
                if result.more then items[#items+1]=action('下一页','bind-page',{offset=p.offset+40})end
            else items[#items+1]=row(state_text(result.code))end
            send('iptv_epg_bind',items,t('频道节目单匹配'),{on_search={'script-message-to',O.script_name,'epg-bind-query',p.token},search_debounce=350,search_suggestion=p.query})
        end)
    end
    function self.channel_choices(id,parent,query,offset)
        local p=page('choices',id,parent,{query=query or '',offset=offset or 0});p.channels={}
        local items={internal_back()};local list={};local seen=0
        for _,c in ipairs(channel_records(id))do
            if p.query=='' or c.name:lower():find(p.query:lower(),1,true) or c.group:lower():find(p.query:lower(),1,true) then
                seen=seen+1
                if seen>p.offset and #list<40 then list[#list+1]=c end
            end
        end
        if p.offset>0 then items[#items+1]=action('上一页','choices-page',{offset=math.max(0,p.offset-40)})end
        for _,c in ipairs(list)do local key=O.key(c);p.channels[key]=c;items[#items+1]=action(c.name,'choose-channel',{key=key},c.group)end
        if seen>p.offset+#list then items[#items+1]=action('下一页','choices-page',{offset=p.offset+40})end
        send('iptv_epg_choices',items,t('选择频道查看节目单'),{on_search={'script-message-to',O.script_name,'epg-choices-query',p.token},search_debounce=350,search_suggestion=p.query})
    end
    function self.more_action(name,args,p)
        if name=='days' and p.channel then self.days(p.channel,p)
        elseif name=='day' and p.channel then self.schedule(p.channel,args.date,0,p)
        elseif name=='schedule-page' then self.schedule(p.channel,p.date,tonumber(args.offset) or 0,p.parent)
        elseif name=='detail' and p.channel then self.detail(p.channel,tonumber(args.rowid),p)
        elseif name=='search-detail' and p.records[tonumber(args.rowid)] then local r=p.records[tonumber(args.rowid)];self.detail({name=r.channel.name,tvg_id=r.channel.tvg_id,tvg_name=r.channel.tvg_name,group=r.channel.group,source_id=p.source},tonumber(args.rowid),p)
        elseif name=='search' then self.search(p.source,p)
        elseif name=='search-page' then self.search(p.source,p.parent,p.query,tonumber(args.offset) or 0)
        elseif name=='bind-menu' and p.channel then self.bind_menu(p.channel,p)
        elseif name=='bind-page' then self.bind_menu(p.channel,p.parent,p.query,tonumber(args.offset) or 0)
        elseif name=='unbind' or name=='auto-bind' or name=='set-bind' then
            local value;if name=='unbind' then value=false elseif name=='set-bind' then value=args.id end
            local ok,err=api.bind(p.source,O.key(p.channel),value)
            if ok then self.bind_menu(p.channel,p.parent,p.query,p.offset)else notify(err)end
        elseif name=='choices' then self.channel_choices(p.source,p)
        elseif name=='choices-page' then self.channel_choices(p.source,p.parent,p.query,tonumber(args.offset) or 0)
        elseif name=='choose-channel' and p.channels[args.key] then
            local c=p.channels[args.key];self.current({name=c.name,tvg_id=c.tvg_id,tvg_name=c.tvg_name,group=c.group,source_id=p.source},p)
        elseif name=='replay'and p.kind=='detail'and p.entry and tonumber(args.rowid)==p.entry.rowid then
            local c=replay_channel(p.source,p.channel);local saved=p.entry;local session=state.play_session
            api.query(p.source,{op='detail',channel=p.channel,rowid=saved.rowid},function(result)
                if self.page~=p or state.play_session~=session or mp.get_property_native('user-data/uosc/menu/type')~='iptv_epg_detail'then return end
                local e=result.ok and result.items and result.items[1]
                if c and e and e.start==saved.start and e.stop==saved.stop and e.title==saved.title and O.catchup.url(c,e)then
                    O.replay(p.source,c,e)
                else mp.osd_message(t('此节目暂不可回看'),3)end
            end)
        elseif name=='watch' and p.kind=='detail' and p.entry and tonumber(args.rowid)==p.entry.rowid then
            -- Re-read immutable current pointer and clock. A future programme can
            -- never be made playable by stale UI or a forged action argument.
            local session=state.play_session
            api.query(p.source,{op='detail',channel=p.channel,rowid=p.entry.rowid},function(result)
                if self.page~=p or state.play_session~=session or mp.get_property_native('user-data/uosc/menu/type')~='iptv_epg_detail' then return end
                local entry=result.ok and result.items and result.items[1]
                if entry and entry.state=='current' and entry.start<=os.time() and entry.stop and os.time()<entry.stop then
                    mp.commandv('script-message-to','uosc','close-menu');O.tune(p.source,O.key(p.channel))
                else notify('stale')end
            end)
        end
    end
    function self.restore_more(p)
        if p.kind=='channels' then mp.commandv('script-message-to',O.script_name,'menu')
        elseif p.kind=='days' then self.days(p.channel,p.parent)
        elseif p.kind=='schedule' then self.schedule(p.channel,p.date,p.offset,p.parent)
        elseif p.kind=='detail' then self.detail(p.channel,p.rowid,p.parent)
        elseif p.kind=='search' then self.search(p.source,p.parent,p.query,p.offset)
        elseif p.kind=='bind' then self.bind_menu(p.channel,p.parent,p.query,p.offset)
        elseif p.kind=='choices' then self.channel_choices(p.source,p.parent,p.query,p.offset)end
    end
    function self.current(channel,parent,reuse)
        if not channel then return end
        local p=reuse or page('current',channel.source_id,parent,{channel=channel})
        local items={internal_back(),row(state_text('loading'))}
        if not reuse then send('iptv_epg_current',items,channel.name)end
        api.query(p.source,{op='now',channels={{name=channel.name,tvg_id=channel.tvg_id,tvg_name=channel.tvg_name,group=channel.group}}},function(result)
            if self.page~=p or mp.get_property_native('user-data/uosc/menu/type')~='iptv_epg_current' then return end
            local item=result.ok and result.items[O.key(channel)] or {state=result.code}
            items={internal_back()}
            if item and item.current then
                items[#items+1]=row(t('正在播：%s',item.current.title),clock_time(item.current.start)..'–'..clock_time(item.current.stop))
                items[#items+1]=row(t('节目进度'),tostring(math.floor(item.current.progress*100))..'%')
            else items[#items+1]=row(state_text(item and item.state)) end
            if item and item.next then items[#items+1]=row(t('接下来：%s',item.next.title),clock_time(item.next.start)) end
            local config=api.get(p.source)
            if config and config.cache and config.error then items[#items+1]=row(t('正在使用上次成功缓存'),os.date('%m/%d %H:%M',config.cache.updated))end
            if self.current_more then self.current_more(p,items,item) end
            items[#items+1]=action('节目单设置…','settings')
            send('iptv_epg_current',items,channel.name)
            local entries={};if item then if item.current then entries[#entries+1]=item.current end;if item.next then entries[#entries+1]=item.next end end
            page_clock(p,result,entries,function()self.current(channel,parent,p)end)
        end)
    end
    function self.mapping(id,parent)
        local p=page('mapping',id,parent);local items={internal_back(),row(state_text('loading'))}
        send('iptv_epg_mapping',items,t('频道匹配诊断'))
        local src=source(id);local data=src and store.cached(src)
        local channels={};for _,c in ipairs(data and data.channels or {})do channels[#channels+1]={name=c.name,tvg_id=c.tvg_id,tvg_name=c.tvg_name,group=c.group}end
        api.query(id,{op='mapping',channels=channels},function(result)
            if self.page~=p or mp.get_property_native('user-data/uosc/menu/type')~='iptv_epg_mapping' then return end
            items={internal_back()}
            if result.ok then
                for _,entry in ipairs({{'直播逻辑频道','total'},{'ID 精确匹配','id'},{'名称唯一匹配','name'},{'标准台名匹配','alias'},{'人工绑定','manual'},{'人工取消匹配','unbound'},{'未匹配','unmatched'},{'匹配冲突','conflict'},{'人工绑定目标缺失','manual_missing'}})do items[#items+1]=row(t(entry[1]),tostring(result.counts[entry[2]] or 0))end
                items[#items+1]=row(t('备线使用相同频道身份，不重复计数'))
            else items[#items+1]=row(state_text(result.code)) end
            send('iptv_epg_mapping',items,t('频道匹配诊断'))
        end)
    end
    function self.toast(channel)
        local c=api.get(channel.source_id)
        if not c or not c.enabled or c.toast==false then return '' end
        local item=api.cached(channel.source_id,O.key(channel),c.cache and c.cache.file,c.revision)
        if not item or not item.current then return '' end
        local info='\n'..t('正在播：%s',item.current.title)
        if item.next then info=info..'\n'..t('接下来：%s',item.next.title)end
        return info
    end
    if O.panel_api then
        panel=dofile(mp.command_native({'expand-path','~~/script-modules/uperfic-iptv-panel.lua'})).new({mp=mp,utils=utils,api=O.panel_api,key=O.key,
            channels=O.panel_channels,catchup=O.catchup,replay=O.replay,t=t,session=function()return state.play_session end,valid=function(lease,id)return lease==self.menu_token and id==self.menu_source and id==state.selected_source_id and mp.get_property_native('user-data/uosc/menu/type')=='iptv_channels'end})
        mp.register_script_message('epg-panel-event',panel.request)
    end
    mp.register_script_message('epg-menu-event',function(lease,raw)
        if lease~=self.menu_token or self.menu_source~=state.selected_source_id or mp.get_property_native('user-data/uosc/menu/type')~='iptv_channels' then return end
        local event=utils.parse_json(raw or '')
        if event and event.type=='key' then
            if event.id=='mbtn_right' and event.selected_item and event.selected_item.value then
                local command=event.selected_item.value
                if type(command)=='table' and command[3]=='play' then
                    local c=self.url_lookup and self.url_lookup[command[4]]
                    if c then self.current({source_id=self.menu_source,name=c.name,tvg_id=c.tvg_id,tvg_name=c.tvg_name,group=c.group},{kind='channels',source=self.menu_source})end
                end
            end
            local commands={['ctrl+g']='open-groups',['ctrl+f']='epg-search',['alt+1']='open-all'}
            local command=commands[event.id]
            if command then mp.commandv('script-message-to',O.script_name,command,command=='epg-search' and self.menu_source or '')end
            return
        end
        if not event or event.type~='activate' then return end
        local command=event.value
        if type(command)~='table' or command[1]~='script-message-to' or command[2]~=O.script_name then return end
        if event.action=='epg' or event.modifiers=='ctrl' then
            if command[3]~='play' then return end
            local c=self.url_lookup and self.url_lookup[command[4]];if c then
                self.current({source_id=self.menu_source,name=c.name,tvg_id=c.tvg_id,tvg_name=c.tvg_name,group=c.group},{kind='channels',source=self.menu_source});return
            end
            return
        end
        if event.action or event.modifiers and event.modifiers~='alt' then return end
        local allowed={play=true,['open-groups']=true,['open-all']=true,['open-group']=true,library=true,favorites=true,['current-channel']=true,['epg-search']=true,['epg-tv']=true,['epg-guide']=true,['menu-back']=true}
        if not allowed[command[3]] then return end
        if command[3]=='play'then O.play_selection(command,event);return end
        if command[3]=='open-all'or command[3]=='open-groups'or command[3]=='open-group'then self.tv_only=false end
        if not event.keep_open and not event.modifiers then mp.commandv('script-message-to','uosc','close-menu','iptv_channels')end
        mp.commandv(unpack(command))
    end)
    mp.register_script_message('epg-search',function(id)self.search(id)end)
    mp.register_script_message('epg-search-query',function(lease,query)
        local p=self.page;if p and p.kind=='search' and p.token==lease then self.search(p.source,p.parent,tostring(query):sub(1,384),0)end
    end)
    mp.register_script_message('epg-bind-query',function(lease,query)
        local p=self.page;if p and p.kind=='bind' and p.token==lease then self.bind_menu(p.channel,p.parent,tostring(query):sub(1,384),0)end
    end)
    mp.register_script_message('epg-choices-query',function(lease,query)
        local p=self.page;if p and p.kind=='choices' and p.token==lease then self.channel_choices(p.source,p.parent,tostring(query):sub(1,384),0)end
    end)
    function self.prefetch(channel)
        local id=channel.source_id
        if not source(id) then return end
        -- No wait, no media mutation; visible UI queries supersede this request.
        local session=state.play_session
        api.query(id,{op='now',purpose='prefetch',channels={{name=channel.name,tvg_id=channel.tvg_id,tvg_name=channel.tvg_name,group=channel.group}}},function(result)
            if state.play_session~=session or not state.active or state.active.replay then return end
            local item=result.ok and result.items[O.key(channel)]
            local function brief(e)return e and {title=e.title,start=e.start,stop=e.stop}or nil end
            mp.set_property_native('user-data/iptv/programme',item and {current=brief(item.current),next=brief(item.next)}or nil)
        end)
    end
    function self.notify(channel,message)
        local config=api.get(channel.source_id)
        if not config or not config.enabled or config.toast==false then return false end
        if self.toast_timer then self.toast_timer:kill() end
        local session=state.play_session;local key=O.key(channel)
        local function show()
            if not state.active or state.play_session~=session or state.active.source_id~=channel.source_id or O.key(state.active)~=key
                    or state.recovery.failed or mp.get_property_native('user-data/mpv/console/open',false) then return end
            local menu=mp.get_property_native('user-data/uosc/menu/type')
            if menu and menu~='' then return end
            local suffix=self.toast(channel)
            mp.osd_message(message..suffix,suffix~='' and 3 or 2)
        end
        self.toast_timer=mp.add_timeout(api.cached(channel.source_id,key) and .2 or .4,show)
        return true
    end
    mp.register_script_message('epg-source',function(id)self.settings(id)end)
    mp.register_script_message('epg-guide',function(id)self.guide(id~=''and id or state.selected_source_id)end)
    mp.register_script_message('epg-tv',function(id)self.open_tv(id~=''and id or state.selected_source_id)end)
    mp.register_script_message('epg-current',function()self.current(state.active)end)
    mp.register_script_message('epg-action',self.action)
    mp.register_script_message('epg-visible',self.visible_query)
    mp.register_script_message('epg-quick-action',self.quick_action)
    mp.observe_property('user-data/uosc/menu/type','native',function(_,kind)
        if kind~='iptv_channels' then self.visible=nil;if panel then panel.cancel()end end
        -- uosc emits a transient nil/old type while replacing menus. A newly
        -- requested page owns that transition until its own type is observed.
        if self.page then
            if kind=='iptv_epg_'..self.page.kind then self.page.seen=true;return end
            if self.input_page==self.page and (kind==nil or kind=='') then return end
            if not self.page.seen then return end
            self.page=nil;stop_clock();api.cancel_query(true)
        end
        if not tostring(kind or ''):match('^iptv_epg_') and kind~='iptv_channels' then stop_clock();api.cancel_query(true) end
    end)
    mp.observe_property('user-data/iptv/view','native',function()self.visible=nil;stop_clock();api.cancel_query()end)
    self.playback_clock=mp.add_periodic_timer(30,function()
        local menu=mp.get_property_native('user-data/uosc/menu/type')
        if state.active and not state.active.replay and (not menu or menu=='')then self.prefetch(state.active)end
    end)
    function self.shutdown()self.playback_clock:kill();stop_clock();if self.toast_timer then self.toast_timer:kill() end;if panel then panel.shutdown()end;api.shutdown()end
    return self
end
return M
