-- IPTV remote controls and background subscription updates. Playback state and
-- browsing state stay separate; only an explicit tune can replace the queue.
local M = {}
local function key(c)
    local id=tostring(c.tvg_id or '')
    local name=id~='' and id or tostring(c.name or '')
    local group=tostring(c.group or '')
    return (id~='' and 'id:' or 'name:')..#name..':'..name..#group..':'..group
end
local function match(channels, saved)
    local candidates={}
    for _,c in ipairs(channels or {}) do
        if c.supported~=false then
            if key(c)==(saved.key or key(saved)) then
                if c.url==saved.url or c.url==saved.entry_url then return c end
                candidates[#candidates+1]=c
            end
        end
    end
    -- Repeated records with the same identity are provider alternate lines.
    return candidates[1]
end
M.key, M.match = key, match

function M.new(O)
    local mp,utils,store,state=O.mp,O.utils,O.store,O.state
    local navigation=dofile(mp.command_native({'expand-path','~~/script-modules/uperfic-iptv-navigation.lua'}))
    local t=O.i18n.t
    local self={cache={},job=nil,nav=nil,last=nil,previous=nil,closed=false}
    self.key=key
    local registry=store.read()
    local settings=registry and registry.settings or {refresh_minutes=1440,wrap=true,arrow_keys=true}
    local function read()
        local data,err=store.read()
        if data then registry=data;settings=data.settings end
        return data,err
    end
    local function source(id)
        local data=read();return data and store.find(data,id)
    end
    local function cached(src)
        if not src then return end
        local item=self.cache[src.id]
        if not item or item.revision~=src.revision then
            local result=store.cached(src)
            if not result then return end
            item={revision=src.revision,result=result};self.cache[src.id]=item
        end
        return item.result
    end
    local menu_actions={['menu-back']=true,['current-channel']=true,['channel-lines']=true,
        ['favorite-current']=true,favorites=true,['favorites-manage']=true,['favorite-remove']=true,
        ['remote-settings']=true,['refresh-settings']=true,['remote-toggle']=true,['refresh-frequency']=true,
        ['refresh-custom']=true}
    local function action(title,command,value,hint,active)
        return {title=t(title),hint=hint and t(hint) or nil,active=active,keep_open=menu_actions[command],
            icon=active and 'check' or nil,
            value={'script-message-to',O.script_name,command,tostring(value or '')}}
    end
    local back_titles={iptv_channels='返回频道列表',iptv_library='返回订阅列表',
        iptv_source='返回订阅详情',iptv_current='返回频道操作',
        iptv_settings='返回 IPTV 设置',iptv_favorites='返回我的收藏'}
    local function default_page(kind,value)
        local page={kind=kind,value=value or ''}
        local parent,arg
        if kind=='iptv_library' then
            if state.cache and #state.cache.channels>0 then parent='iptv_channels' end
        elseif kind=='iptv_source' then parent='iptv_library'
        elseif kind=='iptv_delete' then parent,arg='iptv_source',value
        elseif kind=='iptv_frequency' then
            parent,arg=value~='' and 'iptv_source' or 'iptv_settings',value
        elseif kind=='iptv_lines' then parent='iptv_current'
        elseif kind=='iptv_favorites' and value=='manage' then parent='iptv_favorites'
        elseif kind=='iptv_current' or kind=='iptv_favorites' then
            parent=state.cache and #state.cache.channels>0 and 'iptv_channels' or 'iptv_library'
        elseif kind=='iptv_settings' then parent='iptv_library' end
        if parent then page.parent=default_page(parent,arg or '') end
        return page
    end
    -- Each open-menu is a uosc root. Retain the real caller here, including
    -- source IDs, while same-page redraws and ancestor links reuse their path.
    function self.menu_items(kind,items,value)
        value=value or ''
        local page
        if self.returning then
            page=self.returning.kind==kind and self.returning.value==value and self.returning or default_page(kind,value)
        elseif kind~='iptv_channels' and self.page
                and mp.get_property_native('user-data/uosc/menu/type')==self.page.kind then
            local ancestor=self.page
            while ancestor do
                if ancestor.kind==kind and ancestor.value==value then page=ancestor;break end
                ancestor=ancestor.parent
            end
            page=page or {kind=kind,value=value,parent=self.page}
        end
        page=page or default_page(kind,value)
        self.page=page;self.menu_generation=(self.menu_generation or 0)+1
        if page.parent then
            local item=action(back_titles[page.parent.kind] or '返回上一级','menu-back',self.menu_generation)
            item.title='← '..item.title
            table.insert(items,1,item)
        end
        return items
    end
    function self.menu_back(token)
        if tonumber(token)~=self.menu_generation or not self.page or not self.page.parent
                or mp.get_property_native('user-data/uosc/menu/type')~=self.page.kind then return end
        local page=self.page.parent
        if (page.kind=='iptv_source' or page.kind=='iptv_frequency' and page.value~='')
                and not source(page.value) then page=default_page('iptv_library') end
        self.returning=page
        if page.kind=='iptv_channels' then O.show_menu()
        elseif page.kind=='iptv_source' then O.source_actions(page.value)
        elseif page.kind=='iptv_current' and state.active then self.channel_menu()
        elseif page.kind=='iptv_lines' and state.active then self.lines()
        elseif page.kind=='iptv_settings' then self.settings_menu()
        elseif page.kind=='iptv_frequency' then self.frequency_menu(page.value)
        elseif page.kind=='iptv_favorites' then self.favorites(page.value=='manage')
        else O.show_library() end
        self.returning=nil
    end
    local function show(kind,title,items,note,value,selection)
        self.menu_items(kind,items,value)
        mp.commandv('script-message-to','uosc','open-menu',utils.format_json({
            type=kind,title=title,items=items,min_width=520,search_style='palette',
            iptv_selection=selection,callback=selection and {O.script_name,'favorite-menu-event',selection.token}or nil,
            footnote=note and t(note) or nil}))
    end
    local function notify(text) O.notify(text) end
    local function info(text) mp.osd_message(t(text),2) end
    local function favorite(src,c)
        for _,item in ipairs(src and src.favorites or {}) do if item.key==key(c) then return true end end
        return false
    end
    local function current()
        return state.active and state.queue and state.queue.entries[state.entry_id]~=nil
    end
    local function selected_owned_entry()
        if not state.queue or mp.get_property_native('idle-active')==true then return end
        local position=mp.get_property_number('playlist-current-pos',-1)
        local entry=(mp.get_property_native('playlist')or {})[position+1]
        return entry and state.queue.entries[entry.id]and entry.id
    end
    -- Also accepts a held failed/connecting session, but never an unrelated
    -- native entry that has replaced IPTV before its start-file callback.
    function self.owns_playback()
        return state.queue~=nil and (selected_owned_entry()~=nil
            or state.active~=nil and (state.loading_new or mp.get_property_native('idle-active')==true))
    end
    local keys_enabled,media_keys_enabled=false,false
    function self.publish()
        local saved=state.active and favorite(source(state.active.source_id),state.active)or false
        if mp.get_property_native('user-data/iptv/favorite')~=saved then mp.set_property_native('user-data/iptv/favorite',saved)end
        local active=(current()or selected_owned_entry()or state.active and state.loading_new)and true or false
        if mp.get_property_native('user-data/iptv/controls-active')~=active then mp.set_property_native('user-data/iptv/controls-active',active) end
        if mp.get_property_native('user-data/iptv/previous-available')~=(self.previous~=nil) then mp.set_property_native('user-data/iptv/previous-available',self.previous~=nil) end
        local allowed=active and settings.arrow_keys and not mp.get_property_native('user-data/uosc/menu/type')
            and not mp.get_property_native('user-data/mpv/console/open',false)
        -- uosc publishes an empty string while closed on some versions.
        local menu=mp.get_property_native('user-data/uosc/menu/type')
        if menu=='' then allowed=active and settings.arrow_keys and not mp.get_property_native('user-data/mpv/console/open',false) end
        local media_allowed=active and (menu==nil or menu=='' or menu==false)
            and not mp.get_property_native('user-data/mpv/console/open',false)
        if media_allowed~=media_keys_enabled then
            media_keys_enabled=media_allowed
            if media_allowed then
                mp.add_forced_key_binding('NEXT','iptv-media-next',function()self.navigate(1)end,{repeatable=true})
                mp.add_forced_key_binding('PREV','iptv-media-previous',function()self.navigate(-1)end,{repeatable=true})
            else mp.remove_key_binding('iptv-media-next');mp.remove_key_binding('iptv-media-previous') end
        end
        if allowed~=keys_enabled then
            keys_enabled=allowed
            if allowed then
                mp.add_forced_key_binding('UP','iptv-previous-channel',function()self.navigate(-1)end,{repeatable=true})
                mp.add_forced_key_binding('DOWN','iptv-next-channel',function()self.navigate(1)end,{repeatable=true})
            else
                mp.remove_key_binding('iptv-previous-channel');mp.remove_key_binding('iptv-next-channel')
            end
        end
    end
    function self.revision(id) local src=source(id);return src and src.revision end
    function self.sync_browser()
        local src=source(state.selected_source_id)
        if src and (not state.cache or state.cache.revision~=src.revision) then
            local result=cached(src)
            if result then O.adopt(result,src.location,state.view);state.cache.revision=src.revision end
        end
    end
    function self.fresh(snapshot)
        local src=source(snapshot.source_id);local result=cached(src)
        local channel=result and match(result.channels,snapshot)
        if not channel then return snapshot end
        local cache=O.index(result,src.location)
        local fresh=O.snapshot(channel,cache,src.id)
        -- The native entry's filename remains its ownership identity. Only
        -- stream-open-filename gets the renewed transport address in on_load.
        fresh.entry_url=snapshot.entry_url
        fresh.navigation_position=snapshot.navigation_position
        return fresh
    end
    local function favorite_record(c)
        return {key=key(c),name=c.name,group=c.group,tvg_id=tostring(c.tvg_id or ''),url=c.replay and c.replay.live_url or c.url}
    end
    local function list(src,scope)
        local result=cached(src);if not result then return end
        local cache=O.index(result,src.location);cache.revision=src.revision
        local channels={}
        if scope=='favorites' then
            for _,saved in ipairs(src.favorites or {}) do
                local c=match(result.channels,saved)
                if c then channels[#channels+1]=c end
            end
            return channels,cache
        end
        for _,c in ipairs(result.channels) do
            if c.supported~=false and (scope=='all'
                or scope=='favorites' and favorite(src,c)
                or scope=='group:'..c.group) then channels[#channels+1]=c end
        end
        return channels,cache
    end
    local function scope_members(src,scope,records)
        local result=cached(src);if not result then return end
        local cache=O.index(result,src.location);cache.revision=src.revision
        records=records or navigation.capture(select(1,list(src,scope)),key)
        if O.health then O.health.expire()end
        local resolved=navigation.resolve(records,result.channels,key,function(c)
            return (scope~='favorites'or favorite(src,c))and(not O.health or not O.health.blocked(c,cache,src.id))
        end)
        local channels,positions={},{}
        for _,item in ipairs(resolved)do channels[#channels+1]=item.channel;positions[#positions+1]=item.position end
        return channels,cache,records,positions,resolved
    end
    local function tune(src,channel,scope,records,label,keep_menu)
        local channels,cache,captured,positions=scope_members(src,scope,records)
        if not channels then notify('IPTV 本地缓存不存在，请手动更新');return end
        O.play(channel.url,{cache=cache,source_id=src.id,scope=scope,scope_label=label,channels=channels,revision=src.revision,navigation=captured,navigation_positions=positions,selected_channel=channel,keep_menu=keep_menu})
    end
    function self.tune_key(id,channel_key)
        local src=source(id);local result=cached(src)
        for _,c in ipairs(result and result.channels or {})do
            if c.supported~=false and key(c)==channel_key then
                local scope=state.queue and state.queue.source_id==id and state.queue.scope
                local records=state.queue and state.queue.source_id==id and state.queue.navigation
                if not scope or scope=='favorites' and not favorite(src,c)
                        or records and not navigation.locate(records,c,key)
                        or not records and scope~='all' and scope~='favorites' and scope~='group:'..c.group then scope='group:'..c.group;records=nil end
                tune(src,c,scope,records,records and state.queue.scope_label);return true
            end
        end
        return false
    end
    function self.on_begin()
        if self.nav and not self.nav.executing then self.nav.timer:kill();self.nav=nil end
    end
    function self.cancel_navigation()
        self.on_begin()
        if self.wait_navigation then
            if self.wait_navigation.timer then self.wait_navigation.timer:kill()end
            self.wait_navigation=nil
        end
    end
    function self.started(recovered)
        local a=state.active;if not a then self.publish();return end
        local identity=a.source_id..'/'..key(a)
        if not self.last or self.last.identity~=identity then
            self.previous=self.last
            self.last={identity=identity,channel=favorite_record(a),source_id=a.source_id,
                scope=state.queue and state.queue.scope or 'group:'..a.group,
                navigation=state.queue and state.queue.navigation,scope_label=state.queue and state.queue.scope_label}
        end
        self.publish()
        -- The caller owns the recovery notice; do not schedule a programme
        -- toast over it after a successful reconnect.
        if recovered then return end
        local p=mp.get_property_number('playlist-pos',0)+1
        local message=a.name..' · '..t('频道')..' '..p..'/'..mp.get_property_number('playlist-count',1)
        if not (O.epg_notify and O.epg_notify(a,message)) then mp.osd_message(message,2) end
    end
    function self.back()
        local old=self.previous
        if not old then info('没有可返回的频道');return end
        local src=source(old.source_id);local result=cached(src)
        local channel=result and match(result.channels,old.channel)
        if not channel then notify('原频道已不在订阅列表中');return end
        tune(src,channel,old.scope,old.navigation,old.scope_label)
    end
    function self.navigate(delta)
        local selected=selected_owned_entry()
        if selected and (not state.active or state.active.queue_entry_id~=selected)then
            -- Keep TV keys owned across native STOP -> START. Replaying the
            -- queued intent after the new entry starts avoids a volume/seek
            -- fallback and avoids resolving against the station being left.
            local old=self.wait_navigation
            if old and old.timer then old.timer:kill()end
            local pending={id=selected,steps=(old and old.id==selected and old.steps or 0)+delta,tries=0}
            self.wait_navigation=pending
            local function resume()
                if self.closed or self.wait_navigation~=pending then return end
                if state.active and state.active.queue_entry_id==pending.id then
                    self.wait_navigation=nil
                    for _=1,math.min(20,math.abs(pending.steps))do self.navigate(pending.steps<0 and -1 or 1)end
                elseif selected_owned_entry()==pending.id and pending.tries<20 then
                    pending.tries=pending.tries+1;pending.timer=mp.add_timeout(.02,resume)
                else self.wait_navigation=nil end
            end
            pending.timer=mp.add_timeout(.02,resume);return
        end
        if not current() then return end
        local a=state.active;local scope=state.queue.scope;local src=source(a.source_id)
        local channels,cache,records,positions,resolved
        if src then channels,cache,records,positions,resolved=scope_members(src,scope,state.queue.navigation)end
        if not channels or #channels==0 then
            if src then info('当前切台范围没有可用频道');return end
            -- Deleted subscriptions retain their already established queue.
            local entries=mp.get_property_native('playlist') or {};local pos=mp.get_property_number('playlist-pos',0)+delta
            if settings.wrap and #entries>0 then pos=pos%#entries end
            if entries[pos+1] then mp.commandv('playlist-play-index',tostring(pos)) end
            return
        end
        local pending=self.nav and self.nav.source_id==src.id and self.nav.scope==scope and self.nav
        local at=pending and pending.position or a.navigation_position or navigation.locate(records,a,key)
        local target=navigation.step(resolved,at,delta,settings.wrap)
        if not target then return end
        if self.nav then self.nav.timer:kill() end
        local nav={source_id=src.id,scope=scope,channel=target.channel,position=target.position,session=state.play_session}
        self.nav=nav
        nav.timer=mp.add_timeout(0.16,function()
            if self.nav~=nav then return end
            if not state.active or state.play_session~=nav.session then self.nav=nil;return end
            nav.executing=true
            local latest=source(src.id)
            if not latest then self.nav=nil;return end
            if latest.revision~=src.revision then self.nav=nil;self.navigate(delta);return end
            local index
            if state.queue.revision==src.revision then
                for i,entry in ipairs(mp.get_property_native('playlist') or {}) do
                    local snapshot=state.queue.entries[entry.id]
                    if snapshot and (snapshot.navigation_position==nav.position or not snapshot.navigation_position and (snapshot.url==nav.channel.url or snapshot.entry_url==nav.channel.url))
                        and snapshot.source_id==src.id then index=i-1;break end
                end
            end
            if index then mp.set_property_bool('pause',false);mp.commandv('playlist-play-index',tostring(index))
            else tune(src,nav.channel,scope,records,state.queue.scope_label) end
            self.nav=nil
        end)
    end
    self.capture_navigation=function(channels)return navigation.capture(channels,key)end
    function self.same_navigation(channels)
        local before=state.queue and state.queue.navigation or {};local after=navigation.capture(channels,key)
        if #before~=#after then return false end
        for i,entry in ipairs(before)do if entry.key~=after[i].key or entry.url~=after[i].url then return false end end
        return true
    end
    function self.navigation_info()
        if not state.active or not state.queue then return end
        if O.health then O.health.expire()end
        local q,a=state.queue,state.active;local src=source(a.source_id)
        local memo=self.navigation_cache
        if memo and memo.health==(O.health and O.health.revision)and memo.queue==q and memo.revision==(src and src.revision)and memo.position==a.navigation_position and memo.url==a.entry_url and memo.label==q.scope_label then return memo.info end
        local channels,cache,records,positions,resolved
        if src then channels,cache,records,positions,resolved=scope_members(src,q.scope,q.navigation)end
        local at=a.navigation_position or navigation.locate(q.navigation,a,key);local ordinal
        for i,position in ipairs(positions or {})do if position==at then ordinal=i;break end end
        local label=q.scope_label or(q.scope=='all'and t('全部频道')or q.scope=='favorites'and t('我的收藏')or q.scope:match('^group:(.*)$')or t('筛选结果'))
        local info={label=label,index=ordinal,count=channels and #channels or 0,unavailable=ordinal==nil,source_id=a.source_id}
        self.navigation_cache={queue=q,revision=src and src.revision,position=a.navigation_position,url=a.entry_url,label=q.scope_label,info=info,health=O.health and O.health.revision}
        return info
    end
    local function frequency(minutes,inherit)
        if minutes==nil or minutes==-1 then return inherit and t('跟随全局设置') or t('每 24 小时') end
        if minutes==0 then return t('关闭') end
        if minutes==360 then return t('每 6 小时') elseif minutes==720 then return t('每 12 小时')
        elseif minutes==1440 then return t('每 24 小时') end
        return string.format(t('每 %d 分钟'),minutes)
    end
    local function save_settings(id,changes)
        local result,err=store.configure(id,changes)
        if not result then notify(err);return end
        read();self.publish();return true
    end
    function self.frequency_menu(id)
        local src=id~='' and source(id) or nil
        if id~='' and not src then notify('IPTV 订阅不存在');return end
        read();local selected=src and (src.refresh_minutes or -1) or settings.refresh_minutes
        local items={}
        if src then items[#items+1]=action('跟随全局设置','refresh-frequency',id..'|-1',frequency(settings.refresh_minutes),selected==-1) end
        for _,value in ipairs({0,360,720,1440}) do
            items[#items+1]=action(frequency(value),'refresh-frequency',id..'|'..value,nil,selected==value)
        end
        items[#items+1]=action('自定义间隔…','refresh-custom',id)
        show('iptv_frequency',src and src.name..' · '..t('自动更新列表') or t('全局自动更新列表'),items,'按上次成功更新时间计算；关闭播放器期间不执行任务',id)
    end
    function self.settings_menu()
        read()
        show('iptv_settings',t('IPTV 设置'),{
            action('自动更新列表','refresh-settings','',frequency(settings.refresh_minutes)),
            action('方向键切台','remote-toggle','arrow_keys',settings.arrow_keys and '已开启' or '已关闭'),
            action('首尾循环切台','remote-toggle','wrap',settings.wrap and '已开启' or '已关闭'),
        },'方向键仅在直播画面生效；菜单、输入和普通视频保留原操作')
    end
    function self.source_info(src,items)
        if src.location:lower():match('^srt://') then
            items[#items+1]={title=t('直连频道，无需更新列表'),selectable=false,muted=true}
            return
        end
        if not src.channel_count then local result=cached(src);if result then src.channel_count=#result.channels end end
        local rate=frequency(src.refresh_minutes,true)
        if src.refresh_minutes==nil or src.refresh_minutes==-1 then rate=rate..' · '..frequency(settings.refresh_minutes) end
        items[#items+1]=action('自动更新列表','refresh-settings',src.id,rate)
        items[#items+1]={title=t('上次成功更新'),hint=src.updated_epoch and os.date('%m/%d %H:%M',src.updated_epoch) or src.updated_at or t('尚未更新'),selectable=false,muted=true}
        if src.channel_count then
            local stats=src.refresh_stats
            items[#items+1]={title=t('频道数量'),hint=tostring(src.channel_count)..(stats and string.format(t(' · 新增 %d / 移除 %d'),stats.added or 0,stats.removed or 0) or ''),selectable=false,muted=true}
        end
        if src.refresh_error then items[#items+1]={title=t('自动更新失败，已保留缓存'),selectable=false,muted=true} end
    end
    function self.channel_menu()
        if not state.active then info('当前没有 IPTV 频道');return end
        local a=state.active;local src=source(a.source_id)
        local items={action(favorite(src,a) and '移出收藏' or '加入收藏','favorite-current','','当前频道'),
            action('返回刚才频道','previous-channel'),action('我的收藏…','favorites')}
        if a.replay then items[#items+1]=action('返回直播','return-live')end
        if not a.replay and #(a.line_urls or {})>1 then items[#items+1]=action('选择播放线路…','channel-lines','',string.format('%d / %d',a.line_index,#a.line_urls)) end
        items[#items+1]={title=t(mp.get_property_native('pause')and '播放'or '暂停'),value={'cycle','pause'}}
        items[#items+1]={title=t(mp.get_property_native('mute')and '取消静音'or '静音'),value={'cycle','mute'}}
        if O.epg_menu then O.epg_menu(a,items) end
        items[#items+1]=action('IPTV 设置…','remote-settings')
        items[#items+1]=action('退出 IPTV','stop-iptv',state.play_session)
        show('iptv_current',a.name,items)
    end
    function self.lines()
        local a=state.active;if not a then return end
        local items={}
        for index in ipairs(a.line_urls or {}) do
            local item=action(string.format(t('线路 %d'),index),'channel-line',state.play_session..'|'..index,nil,index==a.line_index)
            items[#items+1]=item
        end
        show('iptv_lines',t('选择播放线路'),items,'切换线路会重新连接当前频道')
    end
    function self.favorites(manage)
        local data=read();if not data then return end
        local items={};self.favorite_items={}
        self.favorite_generation=(self.favorite_generation or 0)+1
        for _,src in ipairs(data.sources) do
            local result=cached(src)
            for _,saved in ipairs(src.favorites or {}) do
                local channel=result and match(result.channels,saved)
                self.favorite_items[#self.favorite_items+1]={source_id=src.id,saved=saved,revision=src.revision}
                local item=action(channel and channel.name or saved.name,manage and 'favorite-remove' or 'favorite-play',self.favorite_generation..'|'..#self.favorite_items)
                item.title=channel and(channel.canonical_name or channel.name)or saved.name
                item.hint=src.name..(not channel and (' · '..t('暂不可用')) or '')
                item.selectable=manage or channel~=nil;item.muted=not item.selectable
                if not manage and channel then item.iptv_index=#self.favorite_items;item.keep_open=true end
                items[#items+1]=item
            end
        end
        if #items==0 then items[1]={title=t('尚未收藏频道'),selectable=false,muted=true}
        elseif not manage then table.insert(items,1,action('管理收藏…','favorites-manage')) end
        show('iptv_favorites',t(manage and '管理收藏' or '我的收藏'),items,
            manage and '选择频道即可取消收藏' or nil,manage and 'manage' or '',
            not manage and {token='favorite-'..self.favorite_generation,source='favorites'}or nil)
    end
    local function refresh_stats(old,new)
        local before,after={},{};local added,removed=0,0
        for _,c in ipairs(old and old.channels or {}) do before[key(c)]=true end
        for _,c in ipairs(new.channels) do after[key(c)]=true end
        for k in pairs(after) do if not before[k] then added=added+1 end end
        for k in pairs(before) do if not after[k] then removed=removed+1 end end
        return {added=added,removed=removed}
    end
    local function stop_job()
        local job=self.job;if not job then return end
        self.job=nil
        if job.watchdog then job.watchdog:kill() end
        if job.handle then mp.abort_async_command(job.handle) end
        store.cancel_refresh(job.source.id,job.token)
    end
    function self.cancel_source(id)
        if self.job and self.job.source.id==id then stop_job() end
    end
    function self.tick()
        if self.closed then return end
        local data=read();if not data then return end
        self.publish()
        if self.job then
            local src=store.find(data,self.job.source.id)
            local minutes=src and src.refresh_minutes
            if minutes==nil or minutes==-1 then minutes=settings.refresh_minutes end
            if not src or minutes==0 or src.revision~=self.job.source.revision or src.refresh_lease_token~=self.job.token then stop_job() end
            return
        end
        if state.resolving then return end
        for _,src in ipairs(data.sources) do
            local minutes=src.refresh_minutes
            if minutes==nil or minutes==-1 then minutes=settings.refresh_minutes end
            local now=os.time()
            if not src.location:lower():match('^srt://') and minutes>0 and now>=(src.updated_epoch or 0)+minutes*60 and now>=(src.refresh_retry_after or 0) and now>=(src.refresh_lease_until or 0) then
                local claimed=store.claim_refresh(src.id,now)
                if claimed then
                    local job={source=claimed.source,token=claimed.token,old=cached(src)};self.job=job
                    local function finish(result)
                        if self.job~=job then return end
                        self.job=nil;if job.watchdog then job.watchdog:kill() end
                        local current_source=source(src.id)
                        local rate=current_source and current_source.refresh_minutes
                        if rate==nil or rate==-1 then rate=settings.refresh_minutes end
                        local ok
                        if current_source and rate>0 and result and result.ok and result.kind=='iptv' then
                            ok=store.commit({id=src.id,type=src.type,location=src.location,expected_revision=src.revision,
                                background=true,refresh_token=job.token,refresh_stats=refresh_stats(job.old,result)},result)
                        end
                        if ok then self.cache[src.id]=nil
                        else store.refresh_failed(src.id,job.token,os.time()) end
                        mp.add_timeout(2,function()self.tick()end)
                    end
                    local args={O.python,O.resolver,src.type=='file' and '--file' or '--url',src.location,
                        '--timeout','15','--max-bytes',tostring(4*1024*1024),'--user-agent',mp.get_property('user-agent','libmpv')}
                    job.handle=mp.command_native_async({name='subprocess',playback_only=false,capture_stdout=true,capture_stderr=true,args=args},function(success,result)
                        finish(success and result and result.status==0 and utils.parse_json(result.stdout or '') or nil)
                    end)
                    if self.job==job then job.watchdog=mp.add_timeout(25,function()
                        if self.job==job then if job.handle then mp.abort_async_command(job.handle) end;finish(nil) end
                    end) end
                    return
                end
            end
        end
    end
    local function bind(name,fn) mp.register_script_message(name,fn) end
    bind('favorite-menu-event',function(lease,raw)
        if lease~='favorite-'..tostring(self.favorite_generation)or mp.get_property_native('user-data/uosc/menu/type')~='iptv_favorites'then return end
        local event=utils.parse_json(raw or '')
        if not event or event.type~='activate'or event.action or(event.modifiers and event.modifiers~='alt')then return end
        local command=event.value
        if type(command)~='table'or command[1]~='script-message-to'or command[2]~=O.script_name then return end
        if command[3]~='favorite-play'then
            if command[3]=='menu-back'or command[3]=='favorites-manage'then mp.commandv(unpack(command))end
            return
        end
        local selection=event.iptv_selection
        if type(selection)~='table'or selection.token~=lease or selection.source~='favorites'
                or type(selection.indices)~='table'or #selection.indices>10000 then return end
        local selected=type(selection.selected)=='number'and self.favorite_items[selection.selected]
        if not selected or command[4]~=self.favorite_generation..'|'..selection.selected then return end
        local src=source(selected.source_id)
        if not src or src.revision~=selected.revision then notify('频道列表已更新，请重新选择');self.favorites();return end
        local result=cached(src);local channels,seen={},{};local target
        for _,index in ipairs(selection.indices)do
            if type(index)~='number'or index%1~=0 or seen[index]or not self.favorite_items[index]then return end
            seen[index]=true;local item=self.favorite_items[index]
            if item.source_id==src.id then
                if item.revision~=src.revision then return end
                local c=result and match(result.channels,item.saved)
                if c and favorite(src,c)then channels[#channels+1]=c;if index==selection.selected then target=c end end
            end
        end
        if not target then return end
        tune(src,target,'favorites',navigation.capture(channels,key),type(selection.query)=='string'and selection.query~=''and t('收藏搜索结果')or t('我的收藏'),true)
    end)
    bind('menu-back',self.menu_back)
    bind('channel-next',function()self.navigate(1)end);bind('channel-prev',function()self.navigate(-1)end)
    bind('previous-channel',self.back);bind('current-channel',self.channel_menu);bind('channel-lines',self.lines)
    bind('channel-line',function(value)
        local session,index=value:match('^(%d+)|(%d+)$');index=tonumber(index)
        if tonumber(session)~=state.play_session or not state.active or state.active.replay or not state.active.line_urls[index] then return end
        O.reset_recovery();O.start_line(index,state.recovery.token,state.play_session)
        mp.commandv('script-message-to','uosc','close-menu','iptv_lines')
    end)
    bind('favorite-current',function()
        if not state.active then return end
        local result,err=store.favorite(state.active.source_id,favorite_record(state.active))
        if not result then notify(err);return end
        self.publish()
        self.channel_menu()
    end)
    bind('toggle-favorite',function(session)
        local a=state.active
        if not a or tonumber(session)~=state.play_session or selected_owned_entry()~=a.queue_entry_id then return end
        local result,err=store.favorite(a.source_id,favorite_record(a))
        if not result then notify(err);return end
        self.publish()
        info(result.enabled and '已加入收藏'or '已移出收藏')
    end)
    bind('favorites',function()self.favorites(false)end);bind('favorites-manage',function()self.favorites(true)end)
    bind('favorite-remove',function(index)
        local generation,position=index:match('^(%d+)|(%d+)$')
        if tonumber(generation)~=self.favorite_generation then return end
        local item=self.favorite_items and self.favorite_items[tonumber(position)]
        if not item then return end
        local ok,err=store.favorite(item.source_id,item.saved,false)
        if not ok then notify(err);return end
        self.publish()
        self.favorites(true)
    end)
    bind('favorite-play',function(index)
        local generation,position=index:match('^(%d+)|(%d+)$')
        if tonumber(generation)~=self.favorite_generation then return end
        local item=self.favorite_items and self.favorite_items[tonumber(position)]
        local src=item and source(item.source_id);local result=cached(src)
        local channel=result and match(result.channels,item.saved)
        if not channel then notify('原频道已不在订阅列表中');return end
        tune(src,channel,'favorites')
        mp.commandv('script-message-to','uosc','close-menu','iptv_favorites')
    end)
    bind('remote-settings',self.settings_menu)
    bind('refresh-settings',function(id)self.frequency_menu(id or '')end)
    bind('remote-toggle',function(name)
        if name~='wrap' and name~='arrow_keys' then return end
        read();if save_settings(nil,{[name]=not settings[name]}) then self.settings_menu() end
    end)
    bind('refresh-frequency',function(value)
        local id,minutes=value:match('^(.-)|([%-]?%d+)$');minutes=tonumber(minutes)
        if not minutes then return end
        if save_settings(id~='' and id or nil,{refresh_minutes=minutes}) then self.frequency_menu(id);self.tick() end
    end)
    bind('refresh-custom',function(id)
        O.prompt('自动更新间隔（分钟，5–10080）：','1440',function(text)
            local n=tonumber(text)
            if not n or n%1~=0 or n<5 or n>10080 then notify('请输入 5–10080 之间的整数分钟');return end
            if save_settings(id~='' and id or nil,{refresh_minutes=n}) then self.frequency_menu(id);self.tick() end
        end)
    end)
    for _,name in ipairs({'user-data/uosc/menu/type','user-data/mpv/console/open'}) do mp.observe_property(name,'native',self.publish) end
    self.startup_timer=mp.add_timeout(10,self.tick)
    self.timer=mp.add_periodic_timer(30,self.tick)
    function self.shutdown()
        self.closed=true;self.timer:kill();self.startup_timer:kill()
        if self.wait_navigation and self.wait_navigation.timer then self.wait_navigation.timer:kill();self.wait_navigation=nil end
        if self.nav then self.nav.timer:kill();self.nav=nil end
        stop_job();mp.remove_key_binding('iptv-previous-channel');mp.remove_key_binding('iptv-next-channel')
        mp.remove_key_binding('iptv-media-next');mp.remove_key_binding('iptv-media-previous')
    end
    return self
end
return M
