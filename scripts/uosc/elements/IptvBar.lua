-- IPTV-only dock. It borrows the active uosc theme, font, icons and visibility
-- primitives. Ordinary media keeps the original timeline and controls.
local Element=require('elements/Element')
local style=require('lib/iptv-style')
local tr=require('lib/ui-language').t
local IptvBar=class(Element)
local function ud(name,default)return mp.get_property_native('user-data/iptv/'..name,default)end
local function inside(r)return cursor.x>=r.ax and cursor.x<=r.bx and cursor.y>=r.ay and cursor.y<=r.by end
local function rect(ax,ay,bx,by)return {ax=ax,ay=ay,bx=bx,by=by}end
local function send(name,...)mp.commandv('script-message-to','iptv_playlist',name,...)end
function IptvBar:new()return Class.new(self)end
function IptvBar:init()
    Element.init(self,'iptv_bar',{render_order=15})
    self.enabled=false
    self:observe_mp_property('user-data/iptv/controls-active','bool',function(_,value)
        self.enabled=value==true;self:on_display()
        if self.enabled then self:flash()end
        request_render()
    end)
    for _,prop in ipairs({'user-data/iptv/replay','user-data/iptv/channel-name','user-data/iptv/programme','user-data/iptv/favorite','pause','mute','duration'})do
        self:observe_mp_property(prop,'native',function()
            if self.enabled and (prop=='user-data/iptv/replay'or prop=='user-data/iptv/channel-name')then self:flash()end
            request_render()
        end)
    end
    local clock=mp.add_periodic_timer(1,function()if self.enabled and self:get_visibility()>0 then request_render()end end)
    self:register_disposer(function()clock:kill()end)
end
function IptvBar:on_display()
    local s=math.max(.5,state.scale);local h=display.height
    self.compact=display.width<760*s or h<440*s
    self:set_coordinates(0,math.max(0,h-(self.compact and 120 or 136)*s),display.width,h)
end
function IptvBar:render()
    local v=self:get_visibility();if v<=.01 then return end
    -- Modal and text-input surfaces retain their own pointer/keyboard behavior.
    local menu=mp.get_property_native('user-data/uosc/menu/type')
    if menu and menu~=''or mp.get_property_native('user-data/mpv/console/open')then return end
    local a=assdraw.ass_new();local s=math.max(.5,state.scale);local t=style.theme()
    local pad=(self.compact and 14 or 26)*s;local x,right=pad,display.width-pad
    local fs=math.max(15,math.min((self.compact and 18 or 22)*s,display.width/36));local small=fs*.78
    local font=options.menu_font and options.menu_font~=''and options.menu_font or config.font
    local replay=ud('replay');local info=ud('programme')or {};local current=info.current
    local session=ud('play-session')
    local function valid()
        local menu=mp.get_property_native('user-data/uosc/menu/type')
        return self.enabled and ud('controls-active')and session==ud('play-session')
            and (not menu or menu=='')and not mp.get_property_native('user-data/mpv/console/open')
    end
    if current and (not current.stop or current.stop<=os.time())then current=nil end
    local y=self.ay;local title=replay and replay.title or current and current.title
    local name=ud('channel-name','');local group=ud('group','')
    local function label(value,tx,ty,width,size,color,bold,align)
        local chars={};local text=tostring(value or '');local opts={size=size,font=font,bold=bold==true}
        if text_width(text,opts)>width then
            for c in text:gmatch('[%z\1-\127\194-\244][\128-\191]*')do chars[#chars+1]=c end
            while #chars>0 and text_width(table.concat(chars)..'…',opts)>width do chars[#chars]=nil end
            text=table.concat(chars)..'…'
        end
        a:txt(tx,ty,align or 4,ass_escape(text),{size=size,font=font,color=color or t.text,opacity=v,bold=bold==true,wrap=2})
    end
    a:rect(self.ax,y,self.bx,self.by,{color=t.panel,opacity=v*.96})
    a:rect(x,y,right,y+.7*s,{color=t.rim,opacity=v*.24})
    local top=y+(self.compact and 20 or 26)*s
    local state_label=tr(replay and '回看'or '直播')
    local badge_padding=9*s
    local badge_width=text_width(state_label,{size=small,font=font,bold=true})+badge_padding*2
    local badge=rect(x,top-11*s,x+badge_width,top+11*s)
    style.box(a,badge,t.source,v,t.active,v*.42)
    local badge_text_x=badge.ax+badge_padding
    label(state_label,badge_text_x,top,badge_width-badge_padding*2,small,t.active,true)
    local content_x=x+badge_width+12*s
    local max_name=math.max(0,right-content_x-138*s)
    local name_width=math.min(text_width(name,{size=fs,font=font,bold=true}),max_name)
    label(name,content_x,top,max_name,fs,t.text,true)
    label(os.date('%H:%M'),right,top,80*s,fs,t.secondary,false,6)
    -- The star belongs to the channel; the bottom Favorites action opens the
    -- saved list. Both operations remain distinct in narrow windows.
    local favorite=ud('favorite',false)==true
    local star=rect(content_x+name_width+8*s,top-16*s,content_x+name_width+40*s,top+16*s)
    self.favorite_rect=star
    local star_hover=inside(star)
    if star_hover then style.control(a,star,v,favorite,true,false,'control')end
    a:icon((star.ax+star.bx)/2,top,fs*.95,favorite and 'star'or 'star_border',{color=(favorite or star_hover)and t.active or t.secondary,opacity=v})
    if v>.15 then cursor:zone('primary_down',star,self:create_action(function()if valid()then send('toggle-favorite',tostring(session))end end))end
    if star_hover and v>.72 and options.button_tooltips~=false then a:tooltip(star,tr(favorite and '取消收藏当前频道'or '收藏当前频道'))end
    local meta=tr('线路 %d / %d',tonumber(ud('line-index',1))or 1,tonumber(ud('line-count',1))or 1)
    if group~=''then meta=group..' · '..meta end
    if replay then meta=os.date('%m-%d %H:%M',replay.start)..' – '..os.date('%H:%M',replay.stop)end
    if title and title~=''then meta=meta..' · '..title end
    if replay and replay.status=='failed'then meta=tr('回看播放失败，可返回直播')
    elseif replay and mp.get_property_native('eof-reached')then meta=tr('回看已结束，可返回直播')end
    local meta_x=badge_text_x-1.5*s
    label(meta,meta_x,top+(self.compact and 25 or 30)*s,right-meta_x,small,t.secondary)
    local progress_y=self.by-(self.compact and 59 or 65)*s
    local progress=0;local duration=mp.get_property_number('duration',0);local pos=mp.get_property_number('time-pos',0)
    if replay then
        duration=duration>0 and math.min(duration,replay.stop-replay.start)or replay.stop-replay.start
        progress=duration>0 and pos/duration or 0
    elseif current then progress=(os.time()-current.start)/(current.stop-current.start)end
    progress=math.max(0,math.min(1,progress))
    a:rect(x,progress_y,right,progress_y+2*s,{color=t.track,opacity=v*.28})
    a:rect(x,progress_y,x+(right-x)*progress,progress_y+2*s,{color=t.accent,opacity=v})
    self.seek_rect=nil
    if replay and mp.get_property_native('seekable')==true and duration>0 then
        local r=rect(x,progress_y-5*s,right,progress_y+6*s);self.seek_rect=r
        if v>.15 then cursor:zone('primary_down',r,function()
            if valid()and ud('replay')~=nil then mp.commandv('seek',tostring(math.max(0,math.min(1,(cursor.x-x)/(right-x)))*duration),'absolute+exact')end
        end)end
    end
    local actions={
        {'channels','list','频道',function()send('menu')end},
        {'guide','event_note','节目单',function()send('playback-guide')end},
        {'previous','skip_previous','上一台',function()send('channel-prev')end},
        {'next','skip_next','下一台',function()send('channel-next')end},
        {'pause',state.pause and 'play_arrow'or 'pause',state.pause and '播放'or '暂停',function()mp.commandv('cycle','pause')end},
        {'favorite','star_border','收藏',function()send('favorites')end},
        {'lines','alt_route','线路',function()send('channel-lines')end},
        {'mute',state.mute and 'volume_off'or 'volume_up',state.mute and '取消静音'or '静音',function()mp.commandv('cycle','mute')end},
        {'exit','stop','退出 IPTV',function()send('stop-iptv',tostring(session))end},
    }
    if replay then
        -- Line selection belongs to live transports; archives have one URL.
        table.remove(actions,7)
        table.insert(actions,#actions,{'live','live_tv','返回直播',function()send('return-live')end})
    end
    if self.compact then
        for i=#actions,1,-1 do if actions[i][1]=='lines'then table.remove(actions,i)end end
    end
    local gap=7*s;local width=(right-x-gap*(#actions-1))/#actions
    local by=self.by-12*s;local ay=progress_y+12*s;self.buttons={}
    for i,item in ipairs(actions)do
        local r=rect(x+(i-1)*(width+gap),ay,x+(i-1)*(width+gap)+width,by)
        self.buttons[item[1]]=r
        local hover=inside(r);style.control(a,r,v,item[1]=='mute'and state.mute or false,hover,false,'control')
        local full_label=tr(item[3]);local label_text=full_label;local text_size=small*(self.compact and .90 or 1)
        if item[1]=='live'and text_width(label_text,{size=text_size,font=font})>width-12*s then label_text=tr('直播')end
        local tw=text_width(label_text,{size=text_size,font=font})
        local icon_only=width<tw+12*s;local with_icon=not icon_only and width>=tw+38*s
        local cx=(r.ax+r.bx)/2;local cy=(r.ay+r.by)/2
        local icon_size=fs*.94;local content_width=tw+icon_size+7*s
        if icon_only then a:icon(cx,cy,icon_size,item[2],{color=hover and t.active or t.text,opacity=v*.94})
        elseif with_icon then
            a:icon(cx-content_width/2+icon_size/2,cy,icon_size,item[2],{color=hover and t.active or t.text,opacity=v*.94})
            label(label_text,cx+content_width/2-tw/2,cy,tw+1,text_size,t.text,false,5)
        else label(label_text,cx,cy,width-10*s,text_size,t.text,false,5)end
        if v>.15 then cursor:zone('primary_down',r,self:create_action(function()if valid()then item[4]()end end))end
        if icon_only and hover and v>.72 and options.button_tooltips~=false then
            a:tooltip(r,full_label..(item[1]=='previous'and ' · ↑'or item[1]=='next'and ' · ↓'or ''))
        end
    end
    return a
end
return IptvBar
