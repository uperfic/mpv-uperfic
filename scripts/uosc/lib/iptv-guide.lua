-- Native IPTV presentation only. All media actions remain producer-owned.
local M={};local sessions={};local serial=0
local tr=require('lib/ui-language').t
local shell=require('lib/iptv-page')
local style=require('lib/iptv-style')
local function text(value)return ass_escape(tostring(value or ''))end
local function hit(r)return cursor.x>=r.ax and cursor.x<=r.bx and cursor.y>=r.ay and cursor.y<=r.by end
local function rect(ax,ay,bx,by)return {ax=ax,ay=ay,bx=bx,by=by}end
local function stop_scroll_drag(self)
    local drag=self.iptv_scroll_drag;if not drag then return end
    cursor:off('move',drag.move);cursor:off('primary_up',drag.up);self.iptv_scroll_drag=nil;request_render()
end
local function channel_items(m)return m.search and m.search.source.items or m.items end
local function channel(self,index)
    for _,item in ipairs(channel_items(self.current)or {})do if item.iptv_index==index then return item end end
end
local function chosen(self)
    local m=self.current;return m.selected_index and m.items[m.selected_index]or m.items[1]
end
local function neutral(self)self.mouse_nav=false;self.mouse_nav_origin_x,self.mouse_nav_origin_y=cursor.x,cursor.y end
local function identity(item)return item and {key=item.iptv_key,url=item.value and item.value[4],name=item.title}end
local function find_saved(items,saved)
    if not saved then return end
    local candidate,count
    for _,item in ipairs(items or {})do
        if item.iptv_key==saved.key then
            if item.value and item.value[4]==saved.url then return item.iptv_index end
            if item.title==saved.name then candidate=item.iptv_index;count=(count or 0)+1 end
        end
    end
    if count==1 then return candidate end
end
local function leave_search(self)
    local g=self.guide
    if g.mode~='search'then return end
    g.mode='channels';g.search=nil
    self:search_query_replace(g.channel_query or '')
    local selected=find_saved(self.current.items,g.channel_selection)
    if selected then for i,item in ipairs(self.current.items)do if item.iptv_index==selected then self.current.selected_index=i;break end end end
    self:set_scroll_to(g.channel_scroll or 0)
end
function M.attach(self)
    if not self.root.iptv_layout then return end
    local key=tostring(self.root.epg_source)..'/'..tostring(self.root.iptv_view)
    if self.guide and self.guide.key==key then return self.guide end
    local remembered=sessions[key]or {}
    if self.root.iptv_reset then local copy={};for k,v in pairs(remembered)do copy[k]=v end;copy.query='';copy.scroll=0;copy.selection_identity=nil;remembered=copy end
    local g={key=key,open=remembered.open or false,index=remembered.index,focus='channels',selected=1,scroll=0,
        date=remembered.date,restore=remembered,mode='channels',rows={},days={},details={},dates_open=false,search_current=false}
    self.guide=g;return g
end
function M.save(self)
    local g=self.guide;if not g or not self.root.iptv_layout then return end
    local m=self.current;local item=chosen(self)
    sessions[g.key]={open=g.open,index=g.index,browse=identity(channel(self,g.index)),date=g.date,
        query=g.mode=='search'and g.channel_query or m.search and m.search.query or '',scroll=g.mode=='search'and g.channel_scroll or m.scroll_y,
        focus=g.focus,selection=item and item.iptv_index,selection_identity=g.mode=='search'and g.channel_selection or identity(item),program_scroll=g.scroll,offset=g.offset,
        loading=g.loading,detail=g.detail and g.rows[g.detail]and g.rows[g.detail].rowid,selected=g.rows[g.selected]and g.rows[g.selected].rowid}
    if g.search_timer then g.search_timer:kill()end
    if g.visible_timer then g.visible_timer:kill()end
end
function M.request(self,action,args)
    local g=M.attach(self);if not g then return end
    serial=serial+1;g.serial=serial
    g.locate_current=action=='now'and serial or nil
    if action=='now'then g.restore_programme=nil;g.dates_open=false;g.focus='programmes'end
    stop_scroll_drag(self)
    local req={source=self.root.epg_source,serial=serial,action=action,index=g.index,date=g.date,offset=g.offset or 0,current_only=g.search_current==true}
    for k,v in pairs(args or {})do req[k]=v end
    if action~='close'then g.loading=true end
    mp.commandv('script-message-to',self.root.iptv_script,'epg-panel-event',self.root.epg_token,utils.format_json(req))
    request_render()
end
function M.restore(self)
    local g=M.attach(self);if not g or g.restored then return end;g.restored=true
    local s=g.restore;g.restore=nil
    if s.query and s.query~=''then self:search_query_replace(s.query)end
    local selected=find_saved(self.current.items,s.selection_identity)
    if selected then for i,item in ipairs(self.current.items)do if item.iptv_index==selected then self.current.selected_index=i;break end end end
    if s.scroll then self:set_scroll_to(s.scroll)end
    if g.open then
        mp.add_timeout(.06,function()
            if not self:is_alive()or not g.open or g.serial then return end
            local index=find_saved(channel_items(self.current),s.browse)
            local item=index and channel(self,index)
            if item then
                if s.date and not s.loading then g.restore_programme=s end
                M.open(self,item,true)
                g.focus=s.focus or 'programmes'
            else g.open=false;self:update_dimensions();request_render()end
        end)
    end
end
function M.open(self,item,restore)
    local g=M.attach(self);if not item or not item.iptv_index then return end
    if not restore and g.open and g.index==item.iptv_index and g.mode=='channels'and not g.error then
        g.focus='programmes';neutral(self);request_render();return
    end
    leave_search(self)
    g.open=true;g.index=item.iptv_index;g.name=item.title;g.focus='programmes';g.mode='channels';g.selected=1;g.scroll=0
    g.rows={};g.detail=nil;g.dates_open=false;g.offset=0
    if not restore then g.date=nil;g.restore_programme=nil end
    neutral(self);self:update_dimensions()
    if restore and g.restore_programme then g.offset=g.restore_programme.offset or 0;M.request(self,'page',{offset=g.offset})else M.request(self,'open')end
end
function M.back(self)
    local g=self.guide;if not g then return false end
    if g.sources_open then g.sources_open=false
    elseif g.dates_open then g.dates_open=false
    elseif g.detail then g.detail=nil
    elseif g.open then leave_search(self);g.open=false;g.focus='channels';M.request(self,'close');self:update_dimensions()
    else return false end
    neutral(self);request_render();return true
end
function M.receive(self,data)
    local g=self.guide
    if not g or data.serial~=g.serial or data.token~=self.root.epg_token or data.source~=self.root.epg_source or not g.open then return end
    g.loading=false;g.error=not data.ok and data.code or data.match and data.match.state~='matched'and data.match.state or data.code
    local same=g.date==data.date and g.offset==(data.offset or 0)and g.search==data.search
    g.date=data.date or g.date;g.days=data.days or g.days;g.rows=data.items or {};g.more=data.more;g.offset=data.offset or 0;g.search=data.search
    g.name=data.name or g.name;g.query=data.query
    if not same or g.locate_current==data.serial then
        g.scroll=0;g.selected=1;g.detail=nil
        for i,e in ipairs(g.rows)do if e.state=='current'then g.selected=i;break end end
        g.reveal=true;g.center=true
    end
    g.locate_current=nil
    if g.restore_programme then
        local saved=g.restore_programme;g.restore_programme=nil;g.reveal=nil;g.center=nil
        for i,e in ipairs(g.rows)do if e.rowid==saved.selected then g.selected=i end;if e.rowid==saved.detail then g.detail=i end end
        g.scroll=saved.program_scroll or 0
    end
    g.selected=math.max(1,math.min(g.selected,#g.rows));request_render()
end
function M.dimensions(self)
    local g=M.attach(self);local m=self.current or self.root;local s=math.max(.5,state.scale);g.unit=s
    g.font_size=style.font_size(self)
    local margin=math.max(8,round(20*s));local maxw=display.width-margin*2
    local width=round(math.min(maxw,g.open and math.max(720*s,math.min(960*s,display.width*.84))or math.max(600*s,math.min(704*s,display.width*.78))))
    g.narrow=width<math.max(720*s,g.font_size*29)
    g.compact=g.open and g.narrow
    g.tight=display.height<390*s
    g.short=g.compact and g.tight
    if g.short then g.sources_open=false end
    g.small=display.height<420*s
    g.has_epg=self.root.iptv_epg and self.root.iptv_epg.state=='ready'
    g.setup=not g.compact and not g.has_epg and not g.small
    g.source_stacked=not g.tight and width<600*s
    g.source_extra=g.source_stacked and 40*s or 0
    g.layout=g.tight and {search=44,search_height=28,nav=78,nav_height=24,body=112,setup=112}or g.small and {search=50,search_height=34,nav=92,nav_height=26,body=130,setup=130}or {search=58,search_height=38,nav=106,nav_height=28,body=154,setup=154}
    local header=round((g.short and(g.mode=='search'and 38 or 0)or g.compact and(g.mode=='search'and 88 or 44)or g.layout.body)*s+g.source_extra)
    if g.setup then header=header+round(42*s)end
    g.footer_status=not g.tight and ((self.root.iptv_hidden or 0)>0
        or not g.has_epg and not g.setup and not g.compact or g.playback and g.playback.name)and true or false
    local footer=round(((g.tight and 48 or g.small and 84 or 88)-(not g.tight and not g.footer_status and 12 or 0))*s)
    local row=round(g.has_epg and math.max((g.small and 52 or 58)*s,g.font_size*2.35)or math.max((g.small and 44 or 48)*s,g.font_size*2.10))
    local ratio=display.height<700*s and .90 or .82
    local available=math.min(display.height-margin*2,640*s,display.height*ratio)
    local rows=math.max(2,math.floor((available-header-footer)/row))
    local height=rows*row+header+footer
    -- The narrow programme pane has variable-height cards, not channel rows.
    if g.compact then height=available end
    if height>available then height=available end
    local x,y=round((display.width-width)/2),round((display.height-height)/2)
    g.outer=rect(x,y,x+width,y+height);g.header=header;g.footer=footer;g.row=row
    shell.remember(g.outer)
    local split=g.open and not g.narrow and round(width*.52)or width
    g.list=rect(x+14*s,y+header,x+split-(g.open and not g.narrow and 22 or 14)*s,y+height-footer)
    g.panel=g.open and (g.narrow and rect(x+14*s,y+header,x+width-14*s,y+height-footer)or rect(x+split+20*s,y+header,x+width-14*s,y+height-footer))or nil
    m.width=g.list.bx-g.list.ax;m.height=g.list.by-g.list.ay;m.top=g.list.ay;m.cascade_width=width
    m.row_offsets={};m.row_heights={}
    for i in ipairs(m.items)do m.row_offsets[i]=(i-1)*row;m.row_heights[i]=row-1 end
    m.scroll_height=math.max(0,#m.items*row-m.height);self:set_scroll_to(m.scroll_y or 0)
    m.epg_tools_height=header-self.scroll_step;m.epg_status_height=0
    self:set_coordinates(g.outer.ax,g.outer.ay,g.outer.bx,g.outer.by)
end
local function fit(self,value,width,size)
    width=width*.93
    local result=tostring(value or '');local opts={font=self.font,size=size}
    if text_width(result,opts)<=width then return text(result),false end
    local chars={};for c in result:gmatch('[%z\1-\127\194-\244][\128-\191]*')do chars[#chars+1]=c end
    local lo,hi=0,#chars
    while lo<hi do local mid=math.ceil((lo+hi)/2);if text_width(table.concat(chars,'',1,mid)..'…',opts)<=width then lo=mid else hi=mid-1 end end
    return text(table.concat(chars,'',1,lo)..'…'),true
end
local function wrap(self,value,width,size)
    width=width*.92
    local lines,line={},'';local opts={font=self.font,size=size}
    for glyph in tostring(value or ''):gmatch('[%z\1-\127\194-\244][\128-\191]*')do
        if glyph=='\n'or text_width(line..glyph,opts)>width then lines[#lines+1]=line;line=glyph=='\n'and ''or glyph else line=line..glyph end
    end
    if line~=''then lines[#lines+1]=line end;return lines
end
function M.locate(self)
    local g=self.guide;local active=g.playback
    if not active or not active.url then return end
    self:search_query_replace('');local selected
    for i,item in ipairs(self.current.items)do if item.value and item.value[4]==active.url and item.iptv_key==active.key then selected=i;break end end
    if selected then self:select_index(selected);self:scroll_to_index(selected,nil,true);g.focus='channels';neutral(self)
    else mp.commandv('script-message-to',self.root.iptv_script,'open-all')end
    request_render()
end
function M.page(self,delta)
    local g=self.guide
    if delta<0 and (g.offset or 0)==0 or delta>0 and not g.more then return end
    g.offset=math.max(0,(g.offset or 0)+delta*40);g.scroll=0;g.detail=nil
    M.request(self,g.mode=='search'and 'search'or 'page',{query=g.query,offset=g.offset})
end
function M.date(self,delta)
    local g=self.guide;local position=1;for i,d in ipairs(g.days)do if d==g.date then position=i;break end end
    local date=g.days[position+delta];if not date then return end
    g.date=date;g.offset=0;g.detail=nil;g.scroll=0;g.dates_open=false;M.request(self,'date')
end
function M.toggle_detail(self,i)
    local g=self.guide;if not g.rows[i]then return end
    g.detail=g.detail==i and nil or i;g.selected=i;g.focus='programmes';request_render()
end
function M.replay(self,i)
    local g=self.guide;local e=g.rows[i]
    if not e or not e.replay or not g.index or g.mode=='search'then return end
    mp.commandv('script-message-to',self.root.iptv_script,'epg-panel-event',self.root.epg_token,
        utils.format_json({source=self.root.epg_source,serial=g.serial,action='replay',index=g.index,rowid=e.rowid}))
end
function M.watch(self)
    local g=self.guide;if not g.index then return end
    local function find()
        for i,item in ipairs(self.current.items)do if item.iptv_index==g.index then return i end end
    end
    local index=find()
    if not index then self:search_query_replace('');index=find()end
    if index then
        neutral(self);self.current.selected_index=index;self:activate_pointer_item(nil,self.current,index)
    end
end
function M.key(self,shortcut,info)
    local g=M.attach(self);local id=shortcut.id;local m=self.current
    if info.event=='up'then return true end
    if g.sources_open then
        local choices=self.root.iptv_sources or {}
        if id=='esc'or id=='mbtn_back'then g.sources_open=false
        elseif id=='up'or id=='down'then
            g.source_choice=math.max(1,math.min(#choices,(g.source_choice or 1)+(id=='up'and -1 or 1)))
        elseif id=='enter'then
            local src=choices[g.source_choice or 1];g.sources_open=false
            if src then mp.commandv('script-message-to',self.root.iptv_script,'select-source',src.id)end
        end
        neutral(self);request_render();return true
    end
    if id=='esc'or id=='mbtn_back'then if M.back(self)then return true end;self:close();return true end
    if g.dates_open and (id=='up'or id=='down'or id=='enter')then
        if id=='enter'then
            local date=g.days[g.date_choice or 1]
            if date then g.date=date;g.offset=0;g.detail=nil;g.dates_open=false;M.request(self,'date')end
        else
            g.date_choice=math.max(1,math.min(#g.days,(g.date_choice or 1)+(id=='up'and -1 or 1)))
            local n=g.date_visible or 7
            g.date_offset=math.max(0,math.min(g.date_offset or 0,g.date_choice-1))
            if g.date_choice>(g.date_offset or 0)+n then g.date_offset=g.date_choice-n end
        end
        request_render();return true
    end
    if id=='ctrl+f'then M.search_mode(self);return true end
    if id=='ctrl+l'then M.locate(self);return true end
    if g.mode=='search'and (id=='alt+left'or id=='alt+right')then M.search_filter(self,id=='alt+right');return true end
    if g.mode=='search'and (id=='enter'or id=='up'or id=='down')then
        if id=='enter'then local e=g.rows[g.selected];local item=e and channel(self,e.index);if item then M.open(self,item)end
        else g.focus='programmes';g.selected=math.max(1,math.min(#g.rows,g.selected+(id=='up'and -1 or 1)));g.reveal=true;neutral(self);request_render()end
        return true
    end
    if id=='tab'then
        g.focus=g.open and g.narrow and 'programmes'or g.focus=='programmes'and 'channels'or g.open and 'programmes'or 'channels'
        neutral(self);request_render();return true
    end
    if id=='mbtn_right'then
        local item=self.pointer_index and m.items[self.pointer_index]
        if item then M.open(self,item)elseif g.open then M.back(self)end;return true
    end
    if id=='ctrl+right'or id=='right'and g.focus=='channels'and not (m.search and m.search.query~=''and not m.selected_index)then
        M.open(self,chosen(self));return true
    end
    if g.open and g.focus=='programmes'then
        if id=='left'then if g.narrow then M.back(self)elseif g.dates_open then g.dates_open=false else g.focus='channels'end;request_render();return true end
        if id=='alt+left'or id=='alt+right'then M.date(self,id=='alt+left'and -1 or 1);return true end
        if id=='up'or id=='down'or id=='pgup'or id=='pgdwn'or id=='home'or id=='end'then
            local delta=id=='up'and -1 or id=='down'and 1 or id=='pgup'and -5 or id=='pgdwn'and 5 or id=='home'and -10000 or 10000
            g.selected=math.max(1,math.min(#g.rows,g.selected+delta));g.reveal=true;neutral(self);request_render();return true
        end
        if id=='enter'then
            if g.mode=='search'then local entry=g.rows[g.selected];local item=entry and channel(self,entry.index);if item then M.open(self,item)end
            elseif g.detail==g.selected and g.rows[g.selected]and g.rows[g.selected].replay then M.replay(self,g.selected)
            else M.toggle_detail(self,g.selected)end
            return true
        end
    end
    if id=='up'or id=='down'then g.focus='channels'end
    return false
end
function M.search_mode(self)
    local g=self.guide;if g.mode~='search'then g.channel_query=self.current.search and self.current.search.query;g.channel_scroll=self.current.scroll_y;g.channel_selection=identity(chosen(self))end
    g.mode='search';g.open=true;g.focus='search';g.rows={};g.query='';g.offset=0;g.detail=nil
    self:search_query_replace('');self:update_dimensions();request_render()
end
function M.focus_search(self)
    local g=self.guide;neutral(self);g.focus='search';self.current.selected_index=nil;self.current.action_index=nil
    self:search_start();self:search_cursor_blink_reset()
    if state.ime_active==false then mp.set_property_bool('input-ime',true)end
    request_render()
end
function M.clear_search(self)
    self:search_query_replace('');M.focus_search(self)
end
function M.search_filter(self,current_only)
    local g=self.guide;if g.mode~='search'or g.search_current==current_only then return end
    if g.search_timer then g.search_timer:kill();g.search_timer=nil end
    g.search_current=current_only;g.offset=0;g.selected=1;g.scroll=0;g.rows={};g.detail=nil;g.reveal=true
    M.request(self,'search',{query=g.query,offset=0})
end
function M.quick(self,action)
    mp.commandv('script-message-to',self.root.iptv_script,'epg-quick-action',self.root.epg_token,utils.format_json({action=action,index=self.guide.index}))
end
function M.search(self)
    local g=self.guide;if not g or g.mode~='search'then return false end
    local m=self.current
    m.items=m.search.source.items or m.items;g.query=m.search.query;g.offset=0
    g.rows={};g.loading=true;M.request(self,'close')
    if g.search_timer then g.search_timer:kill()end
    g.search_timer=mp.add_timeout(.35,function()if self:is_alive()and g.mode=='search'then M.request(self,'search',{query=g.query,offset=0})end end)
    self:update_dimensions();request_render();return true
end
function M.render(self)
    local g=M.attach(self);if not g.outer then M.dimensions(self)end
    local m=self.current;local a=assdraw.ass_new();local s=g.unit;local fs=g.font_size;local small=fs*.84
    if m.fling then
        local elapsed=state.render_last_time-m.fling.time;local progress=m.fling.easing(math.min(elapsed/m.fling.duration,1))
        self:set_scroll_to(round(m.fling.y+m.fling.distance*progress))
        if progress<1 then request_render()else m.fling=nil end
    end
    local o=g.outer;local theme=style.theme();local color,bgc,sel=theme.text,theme.panel,theme.selection
    local accent=theme.active
    local opacity=self.opacity;self.pointer_menu=nil;self.pointer_index=nil;g.controls={};g.scrollbars={}
    local function zone(event,r,fn)if not self.is_closing then cursor:zone(event,r,self:create_action(fn))end end
    local function scrollbar(view,total,offset,set,id)
        local visible=view.by-view.ay;if total<=visible or visible<=20*s then return end
        local rail=rect(view.bx-7*s,view.ay+7*s,view.bx-4*s,view.by-7*s)
        local length=rail.by-rail.ay;local height=math.min(length,math.max(28*s,length*visible/total))
        local maximum=total-visible;local travel=length-height;local top=rail.ay+travel*offset/maximum
        local thumb=rect(rail.ax,top,rail.bx,top+height);local target=rect(view.bx-12*s,rail.ay,view.bx,rail.by)
        g.controls[id]=target;g.scrollbars[id]={rail=rail,thumb=thumb,viewport=view,offset=offset,maximum=maximum}
        local hovered=hit(target);local dragging=self.iptv_scroll_drag and self.iptv_scroll_drag.id==id
        a:rect(rail.ax,rail.ay,rail.bx,rail.by,{color=theme.rim,opacity=opacity*.12,radius=1.5*s})
        a:rect(thumb.ax,thumb.ay,thumb.bx,thumb.by,{color=theme.active,opacity=opacity*((hovered or dragging)and .90 or .54),radius=1.5*s})
        local function change(y,grab)
            set(travel>0 and math.max(0,math.min(1,(y-rail.ay-grab)/travel))*maximum or 0);request_render()
        end
        zone('primary_down',target,function()
            stop_scroll_drag(self);local grab=hit(thumb)and cursor.y-thumb.ay or height/2
            if not hit(thumb)then change(cursor.y,grab)end
            local drag={id=id,guide=g,current=m,width=display.width,height=display.height};self.iptv_scroll_drag=drag
            drag.move=function()
                if not self:is_alive()or self.is_closing or self.guide~=g or self.current~=m or cursor.y==math.huge or display.width~=drag.width or display.height~=drag.height then stop_scroll_drag(self);return end
                change(cursor.y,grab)
            end
            drag.up=function()stop_scroll_drag(self)end
            cursor:on('move',drag.move);cursor:on('primary_up',drag.up)
            if not self.iptv_scroll_disposer then self.iptv_scroll_disposer=true;self:register_disposer(function()stop_scroll_drag(self)end)end
            neutral(self);request_render()
        end)
    end
    zone('primary_down',display,function()if not hit(o)then self:close()end end)
    style.frame(a,o,opacity,g.short and 0 or 44*s+g.source_extra)
    local content_clip;local tooltip;local tooltip_popup=false
    local function hint(r,value)
        if value and value~=''and hit(r)and(not g.sources_open or tooltip_popup)then tooltip={rect=r,value=tostring(value)}end
    end
    local function label(value,x,y,width,size,dim,bold)
        local rendered,shortened=fit(self,value,width,size)
        a:txt(x,y,4,rendered,{font=self.font,size=size,color=dim and theme.secondary or color,opacity=opacity,bold=bold==true,clip=content_clip,wrap=2})
        if shortened then
            local r=rect(x,y-size*.65,x+width,y+size*.65)
            if content_clip then r.ay=math.max(r.ay,g.list.ay);r.by=math.min(r.by,g.list.by)end
            hint(r,value)
        end
    end
    local button_hints={['source-edit']='订阅设置',close='关闭窗口',['search-clear']='清空搜索',
        ['search-mode']=g.mode=='search'and '搜索频道'or '搜索节目',
        ['search-channel']='搜索频道',['search-programme']='搜索节目',['channel-prev']='上一频道',['channel-next']='下一频道',
        locate='定位当前',operations='当前频道',['guide-back']='返回频道列表',['guide-close']='关闭节目栏',
        ['guide-settings']='节目单设置',['date-prev']='前一天',['date-next']='后一天',['page-prev']='上一页',['page-next']='下一页'}
    local function button(value,r,fn,active,icon,disabled,kind,id,label_size)
        label_size=label_size or small
        local hovered=hit(r)
        local date_arrow=id=='date-prev'or id=='date-next'
        if id then g.controls[id]=r end
        style.control(a,r,opacity,active,hovered,disabled,kind=='source'and 'source'or kind=='control'and 'control'or 'icon',content_clip)
        local tx=(r.ax+r.bx)/2;local width=r.bx-r.ax-(id=='guide-date'and 2 or 10)*s
        if icon then
            local ix=value and value~=''and r.ax+17*s or tx
            a:icon(ix,(r.ay+r.by)/2,fs*(date_arrow and .74 or .88),icon,{color=date_arrow and theme.secondary or active and accent or color,
                opacity=opacity*(date_arrow and(disabled and .28 or hovered and .90 or .64)or(disabled and .35 or .88)),clip=content_clip})
            if value and value~=''then tx=tx+10*s;width=width-29*s end
        end
        local shortened
        if value and value~=''then
            local rendered;rendered,shortened=fit(self,value,width,label_size)
            a:txt(tx,(r.ay+r.by)/2,5,rendered,{font=self.font,size=label_size,color=color,opacity=opacity*(disabled and .35 or .94),clip=content_clip,wrap=2})
        end
        local target=r
        if content_clip then
            target=rect(math.max(r.ax,g.list.ax),math.max(r.ay,g.list.ay),math.min(r.bx,g.list.bx),math.min(r.by,g.list.by))
        end
        if not disabled then
            if shortened then hint(target,value)
            elseif button_hints[id]then hint(target,tr(button_hints[id]))
            elseif icon=='event_note'then hint(target,tr('查看节目单'))end
        end
        if not disabled and target.bx>target.ax and target.by>target.ay then zone('primary_down',target,function()neutral(self);fn()end)end
    end
    local function invoke(tool)if tool then self.callback({type='activate',value=tool.value,keep_open=true})end end
    local tools={};for _,tool in ipairs(self.root.epg_tools or {})do if tool.value then tools[tool.value[3]]=tool end end
    local guide_width=math.max(99*s,text_width(tr('节目栏'),{font=self.font,size=small})+54*s,text_width(tr('仅看有节目单'),{font=self.font,size=small})+18*s)
    local x=o.ax+14*s;local y=o.ay+22*s
    if not g.short then
    a:icon(x+10*s,y,fs*.88,'live_tv',{color=accent,opacity=opacity*.82})
    if not g.tight or o.bx-o.ax>=600*s then label(tr('电视直播'),x+29*s,y,130*s,fs,false,true)end
    local source=self.root.iptv_source_name or tr('订阅')
    local count=m.items[1]and m.items[1].iptv_index and #m.items or 0
    local prefix=tr('切换 IPTV');local source_label=source..(g.source_stacked and ' · '..count or '')
    local source_opts={font=self.font,size=small,bold=true}
    -- Reserve the same fit margin as label(), without a large fixed minimum.
    local pw=math.ceil(text_width(prefix,source_opts)/.93)+s
    local source_width=math.ceil(text_width(source_label,source_opts)/.93)+s
    local source_limit=g.source_stacked and o.bx-o.ax-28*s or(o.bx-o.ax)*.56
    local sw=math.min(source_limit,pw+source_width+64*s)
    local source_rect=g.source_stacked and rect(o.bx-14*s-sw,o.ay+47*s,o.bx-14*s,o.ay+81*s)or rect(o.bx-80*s-sw,o.ay+5.5*s,o.bx-80*s,o.ay+38.5*s)
    button('',source_rect,function()
        if #(self.root.iptv_sources or {})==0 then mp.commandv('script-message-to',self.root.iptv_script,'library');return end
        g.sources_open=not g.sources_open;g.source_choice=1
        for i,src in ipairs(self.root.iptv_sources)do if src.active then g.source_choice=i;break end end
        request_render()
    end,g.sources_open,nil,false,'source','source')
    -- Keep both labels on one baseline; a half logical pixel compensates
    -- optical rounding in the theme font without shifting other controls.
    local source_y=(source_rect.ay+source_rect.by)/2+.5*s
    label(prefix,source_rect.ax+12*s,source_y,pw,small,false,true)
    a:rect(source_rect.ax+pw+21*s,source_rect.ay+8*s,source_rect.ax+pw+22*s,source_rect.by-8*s,{color=theme.active,opacity=opacity*.35})
    label(source_label,source_rect.ax+pw+32*s,source_y,source_rect.bx-source_rect.ax-pw-64*s,small,false,true)
    a:icon(source_rect.bx-15*s,(source_rect.ay+source_rect.by)/2,fs*.88,g.sources_open and 'expand_less'or 'expand_more',{color=accent,opacity=opacity})
    button('',rect(o.bx-76*s,o.ay+5.5*s,o.bx-43*s,o.ay+38.5*s),function()mp.commandv('script-message-to',self.root.iptv_script,'source-actions',self.root.epg_source)end,false,'settings',false,nil,'source-edit')
    button('',rect(o.bx-39*s,o.ay+5.5*s,o.bx-6*s,o.ay+38.5*s),function()self:close()end,false,'close',false,nil,'close')
    end
    if not g.compact or g.mode=='search'then
    local favorite_width=math.max(82*s,text_width(tr('收藏'),{font=self.font,size=small})+54*s)
    local reserve=not g.small and not g.compact and favorite_width+guide_width+16*s or 0
    local mode_label=tr(g.mode=='search'and '节目'or '频道')
    local mode_width=math.max(60*s,text_width(mode_label,{font=self.font,size=small})+20*s)
    local search_top=g.short and 2 or g.layout.search
    local search_height=g.short and 34 or g.layout.search_height
    local search=rect(x,o.ay+search_top*s+g.source_extra,o.bx-14*s-reserve,o.ay+(search_top+search_height)*s+g.source_extra)
    local query=m.search and m.search.query or '';local clear_width=query~=''and 30*s or 0
    g.controls.search=rect(search.ax,search.ay,search.bx-mode_width-clear_width-4*s,search.by)
    style.box(a,search,theme.background,opacity,g.focus=='search'and theme.active or theme.rim,opacity*(g.focus=='search'and .85 or .32))
    a:icon(search.ax+16*s,(search.ay+search.by)/2,fs,'search',{color=color,opacity=opacity*.8})
    local sx=search.ax+34*s;local space=search.bx-sx-mode_width-clear_width-9*s
    local shown=query~=''and query or tr(g.mode=='search'and '搜索节目名称'or '搜索频道名称')
    label(shown,sx,(search.ay+search.by)/2,space,small,query=='')
    if m.search and g.focus=='search'and self.search_cursor_visible then
        local left=query:sub(1,m.search.cursor);local cx=math.min(sx+space,sx+text_width(left,{font=self.font,size=small}))
        a:rect(cx,search.ay+8*s,cx+s,search.by-8*s,{color=color,opacity=opacity})
    end
    zone('primary_down',g.controls.search,function()M.focus_search(self)end)
    if clear_width>0 then button('',rect(g.controls.search.bx,search.ay+3*s,search.bx-mode_width-4*s,search.by-3*s),function()M.clear_search(self)end,false,'close',false,nil,'search-clear')end
    local modes=search.bx-mode_width
    a:rect(modes-4*s,search.ay+8*s,modes-3.35*s,search.by-8*s,{color=theme.rim,opacity=opacity*.22})
    button(mode_label,rect(modes,search.ay+3*s,search.bx-4*s,search.by-3*s),function()
        if g.mode=='search'then leave_search(self);g.open=false;M.request(self,'close')else M.search_mode(self)end
        M.focus_search(self)
    end,false,nil,false,nil,'search-mode')
    if reserve>0 then
        button(tr('收藏'),rect(search.bx+8*s,search.ay,search.bx+8*s+favorite_width,search.by),function()invoke(tools.favorites)end,false,'star_border',false,'control','favorites')
        button(tr('节目栏'),rect(search.bx+16*s+favorite_width,search.ay,o.bx-14*s,search.by),function()if g.open then M.back(self)else M.open(self,chosen(self))end end,g.open,'event_note',false,'control','guide')
    end
    end
    if not g.compact then
    local ty=o.ay+g.layout.nav*s+g.source_extra;local tx=x
    local groups_title=tr('选择分组')
    local groups_width=math.max(54*s,text_width(groups_title,{font=self.font,size=small})+22*s)
    local function tab(title,tool,id)
        local width=id=='groups'and groups_width or math.min(126*s,math.max(54*s,text_width(title,{font=self.font,size=small})+22*s))
        if tx+width>o.bx-14*s then return false end
        button(title,rect(tx,ty,tx+width,ty+g.layout.nav_height*s),function()invoke(tool)end,tool and tool.active,nil,not tool,nil,id);tx=tx+width+5*s;return true
    end
    tab(tr('全部'),tools['open-all'],'all')
    local extras=g.small and 248*s or g.has_epg and math.max(190*s,text_width(tr('仅看有节目单'),{font=self.font,size=small})+90*s)or 90*s
    extras=extras+math.max(0,groups_width-90*s)
    for index,group in ipairs(self.root.iptv_groups or {})do
        local width=math.min(126*s,math.max(54*s,text_width(group.title,{font=self.font,size=small})+22*s))
        if tx+width+extras>o.bx-14*s then break end
        tab(group.title,group,'group-'..index)
    end
    tab(groups_title,tools['open-groups'],'groups')
    if g.small then
        tab(tr('收藏'),tools.favorites,'favorites')
        local width=math.max(74*s,text_width(tr('节目栏'),{font=self.font,size=small})+20*s)
        if tx+width<=o.bx-14*s then button(tr('节目栏'),rect(tx,ty,tx+width,ty+g.layout.nav_height*s),function()if g.open then M.back(self)else M.open(self,chosen(self))end end,g.open,nil,false,nil,'guide')end
    elseif tools['epg-tv']and g.has_epg then
        local width=guide_width
        if o.bx-width-14*s>tx then button(tr('仅看有节目单'),rect(o.bx-width-14*s,ty,o.bx-14*s,ty+g.layout.nav_height*s),function()invoke(tools['epg-tv'])end,tools['epg-tv'].active,nil,false,nil,'with-guide')end
    end
    end
    if not g.compact then
        local divider=o.ay+(g.layout.body-12)*s+g.source_extra
        a:rect(x,divider,o.bx-14*s,divider+s*.65,{color=theme.rim,opacity=opacity*.20})
    end
    local epg=self.root.iptv_epg or {}
    local action_labels={['use-source']='使用订阅自带节目单',['choose-source']='选择订阅节目单',settings='设置节目单',refresh='更新节目单',enable='启用节目单',cancel='取消更新',match='匹配此频道'}
    local setup_messages={unconfigured=(epg.candidates or 0)>0 and '订阅含节目单，启用后自动更新'or '此订阅未提供节目单，可另外添加',loading='正在加载节目单…',disabled='节目单已关闭',no_cache='节目单已关联，等待首次加载',error='节目单加载失败，可重试或更换来源'}
    if g.setup then
        local y=o.ay+g.layout.setup*s+g.source_extra;local r=rect(x,y,o.bx-14*s,y+32*s)
        local title=tr(action_labels[epg.action]or '设置节目单');local action_width=math.min(224*s,math.max(164*s,text_width(title,{font=self.font,size=small})+24*s))
        label(tr(setup_messages[epg.state]or '节目单暂不可用'),r.ax+4*s,(r.ay+r.by)/2,r.bx-r.ax-action_width-18*s,small,true)
        button(title,rect(r.bx-action_width,r.ay,r.bx,r.by),function()M.quick(self,epg.action or 'settings')end,false,nil,false,'control','epg-setup')
    end
    local list=g.list;local hide=g.open and g.narrow
    if not hide then
        content_clip=string.format('\\clip(%d,%d,%d,%d)',math.floor(list.ax),math.ceil(list.ay),math.ceil(list.bx),math.floor(list.by))
        local first=math.max(1,math.floor(m.scroll_y/g.row)+1);local last=math.min(#m.items,math.ceil((m.scroll_y+m.height)/g.row))
        m.epg_visible_first,m.epg_visible_last=first,last;m.rendered_rect=o
        for i=first,last do
            local item=m.items[i];local ay=list.ay+(i-1)*g.row-m.scroll_y;local row_right=list.bx-14*s
            local r=rect(list.ax,math.max(ay,list.ay),row_right,math.min(list.by,ay+g.row-1))
            if r.by>r.ay then
                local hover=hit(r);if hover then self.pointer_menu=m;self.pointer_index=i end
                local selected=(m.selected_index==i and g.focus=='channels')or(g.open and item.iptv_index==g.index)
                -- Keep the outline inside the viewport even on the first row.
                style.row(a,rect(list.ax,ay+2*s,row_right,ay+g.row-1-2*s),opacity,item.active,selected,hover,content_clip)
                if item.active then
                    local bar_top,bar_bottom=math.max(list.ay,ay+8*s),math.min(list.by,ay+g.row-8*s)
                    if bar_bottom>bar_top then a:rect(r.ax,bar_top,r.ax+2*s,bar_bottom,{color=accent,opacity=opacity})end
                end
                local marker=tr(g.playback and g.playback.replay and '回看中'or '播放中');local marker_size=small*.82
                local marker_width=item.active and text_width(marker,{font=self.font,size=marker_size})or 0
                local marker_x=r.bx-37*s-8*s-marker_width
                local title_width=(item.active and marker_x-8*s or r.bx-45*s)-(r.ax+42*s)
                local auxiliary=item.hint and item.hint~=''and item.hint or self.root.iptv_source_name or tr('电视直播')
                if self.root.iptv_group and item.hint==self.root.iptv_group then auxiliary=nil end
                local title_y=ay+g.row*((g.has_epg or auxiliary)and .30 or .50)
                local cy=ay+(g.row-1)/2
                if item.active then a:icon(r.ax+17*s,cy,fs*.74,'play_arrow',{color=accent,opacity=opacity,clip=content_clip})
                else label(string.format('%02d',item.iptv_index or i),r.ax+8*s,cy,30*s,small*.86,true)end
                label(item.title,r.ax+42*s,title_y,title_width,fs,false,item.active)
                if g.has_epg then
                    local summary=item.epg_summary or {};local value=summary.title or summary.text or tr('暂无节目单')
                    if summary.start and summary.title then value=os.date('%H:%M',summary.start)..' · '..value end
                    label(value,r.ax+42*s,ay+g.row*.75,title_width,small,not item.active)
                else
                    if auxiliary then label(auxiliary,r.ax+42*s,ay+g.row*.75,title_width,small*.92,true)end
                end
                if item.active then
                    a:txt(marker_x,cy,4,text(marker),{font=self.font,size=marker_size,color=color,opacity=opacity*.86,bold=false,clip=content_clip})
                end
                zone('primary_down',rect(r.ax,r.ay,r.bx-38*s,r.by),function()g.focus='channels';m.selected_index=i;self:activate_pointer_item(nil,m,i)end)
                button('',rect(r.bx-37*s,cy-15*s,r.bx-6*s,cy+15*s),function()m.selected_index=i;M.open(self,item)end,g.open and item.iptv_index==g.index,'event_note',false,nil,'channel-guide-'..item.iptv_index)
            end
        end
        content_clip=nil
        if #m.items==0 and g.mode~='search'and m.search and m.search.query~=''then
            label(tr('没有匹配的结果'),list.ax+14*s,list.ay+g.row/2,list.bx-list.ax-28*s,small,true)
        end
        zone('wheel_down',list,function()g.focus='channels';self:set_scroll_by(g.row*2);request_render()end)
        zone('wheel_up',list,function()g.focus='channels';self:set_scroll_by(-g.row*2);request_render()end)
        scrollbar(list,#m.items*g.row,m.scroll_y,function(value)g.focus='channels';m.fling=nil;self:set_scroll_to(value)end,'channels-scrollbar')
    end
    local panel=g.panel
    if panel then
        if not g.narrow then
            local divider=(g.list.bx+panel.ax)/2
            a:rect(divider,panel.ay+5*s,divider+.65*s,panel.by-5*s,{color=theme.rim,opacity=opacity*.20})
        end
        if g.narrow then button('',rect(panel.ax,panel.ay,panel.ax+29*s,panel.ay+30*s),function()M.back(self)end,false,'chevron_left',false,nil,'guide-back')end
        local title_inset=g.narrow and 33*s or 0
        local title_width=panel.bx-panel.ax-title_inset-85*s
        local title_value=g.mode=='search'and tr('节目搜索')or g.name or tr('节目单')
        local date_label=g.date==os.date('%Y-%m-%d')and tr('今天')..' '..g.date:sub(6)or g.date or tr('今天')
        local date_right=panel.bx-68*s
        local date_width=math.max(100*s,math.ceil(text_width(date_label,{font=self.font,size=small})/.93)+56*s)
        local date_left=date_right-date_width
        if g.mode~='search'and g.has_epg then
            local wanted=math.min(112*s,math.ceil(text_width(title_value,{font=self.font,size=fs,bold=true})/.93)+2*s)
            local center=(panel.ax+panel.bx)/2
            if g.date and center-date_width/2-panel.ax-title_inset-10*s<wanted then
                date_label=g.date:sub(6);date_width=math.max(100*s,math.ceil(text_width(date_label,{font=self.font,size=small})/.93)+56*s)
            end
            date_left=math.min(panel.bx-68*s-date_width,math.max(panel.ax+title_inset+wanted+10*s,center-date_width/2))
            date_right=date_left+date_width;title_width=date_left-panel.ax-title_inset-10*s
        end
        label(title_value,panel.ax+title_inset,panel.ay+15*s,title_width,fs,false,true)
        button('',rect(panel.bx-60*s,panel.ay,panel.bx-31*s,panel.ay+30*s),function()mp.commandv('script-message-to',self.root.iptv_script,'epg-guide',self.root.epg_source)end,false,'settings',false,nil,'guide-settings')
        button('',rect(panel.bx-28*s,panel.ay,panel.bx,panel.ay+30*s),function()g.detail=nil;leave_search(self);g.open=false;g.focus='channels';M.request(self,'close');self:update_dimensions();request_render()end,false,'close',false,nil,'guide-close')
        local dy=panel.ay+34*s
        if g.mode=='search'then
            local half=(panel.bx-panel.ax)/2
            button(tr('全部节目'),rect(panel.ax,dy,panel.ax+half-3*s,dy+28*s),function()M.search_filter(self,false)end,not g.search_current)
            button(tr('正在播'),rect(panel.ax+half+3*s,dy,panel.bx,dy+28*s),function()M.search_filter(self,true)end,g.search_current)
        elseif g.has_epg then
        local dx=date_left
        button('',rect(dx,panel.ay,dx+26*s,panel.ay+30*s),function()M.date(self,-1)end,false,'chevron_left',#g.days==0 or g.days[1]==g.date,nil,'date-prev')
        button(date_label,rect(dx+26*s,panel.ay,date_right-26*s,panel.ay+30*s),function()
            g.dates_open=not g.dates_open;g.date_choice=1
            for i,date in ipairs(g.days)do if date==g.date then g.date_choice=i;break end end
            g.date_offset=math.max(0,g.date_choice-3);request_render()
        end,false,nil,#g.days==0,nil,'guide-date')
        if g.date and date_label==g.date:sub(6)then hint(g.controls['guide-date'],g.date)end
        button('',rect(date_right-26*s,panel.ay,date_right,panel.ay+30*s),function()M.date(self,1)end,false,'chevron_right',#g.days==0 or g.days[#g.days]==g.date,nil,'date-next')
        end
        local area=rect(panel.ax,g.mode=='search'and dy+38*s or panel.ay+38*s,panel.bx,panel.by-44*s);g.area=area
        local card_right=area.bx-14*s;local pad=12*s;local inner=card_right-area.ax-pad*2
        local meta=small*.82;local state_size=small*.78;local title_step=small*1.22;local meta_step=meta*1.20
        local cache=g.measure
        if not cache or cache.rows~=g.rows or cache.detail~=g.detail or cache.width~=inner or cache.font~=fs or cache.search~=g.search then
            local heights,offsets,total={},{},0
            for i,e in ipairs(g.rows)do
                offsets[i]=total;local lines=wrap(self,e.title or '',inner,small)
                local status=tr(e.replay and '回看'or e.state=='current'and '正在播'or e.state=='future'and '待播'or e.state=='past'and '已结束'or e.state=='overlap'and '节目时段重叠'or '结束时间未知')
                local ending=e.stop and os.date(os.date('%Y-%m-%d',e.stop)==os.date('%Y-%m-%d',e.start)and '%H:%M'or '%m-%d %H:%M',e.stop)or tr('未知')
                local time_range=os.date('%H:%M',e.start)..' – '..ending
                local status_width=text_width(status,{font=self.font,size=state_size})
                local inline=text_width(time_range,{font=self.font,size=meta})+status_width+14*s<=inner
                local times=wrap(self,time_range,inner,meta);local title_y=pad+#times*meta_step+4*s
                local after=title_y+#lines*title_step
                local context=g.search and wrap(self,(e.channel_name or '')..' · '..os.date('%m-%d',e.start),inner,meta)or {}
                if #context>0 then after=after+4*s+#context*meta_step end
                local state_y=not inline and after+4*s or nil
                if state_y then after=state_y+meta_step end
                local progress=e.state=='current'and e.stop and e.stop>e.start and after+5*s or nil
                if progress then after=progress+7*s end
                local description=(e.subtitle and e.subtitle~=''and e.subtitle..'\n'or '')..(e.description and e.description~=''and e.description or tr('暂无节目简介'))
                local desc=g.detail==i and wrap(self,description,inner,small*.92)or {}
                local base=after+(#desc>0 and 10*s or 0)
                heights[i]={title=lines,times=times,status=status,status_width=status_width,inline=inline,title_y=title_y,
                    context=context,context_y=title_y+#lines*title_step+4*s,state_y=state_y,progress=progress,
                    desc=desc,base=base,height=base+#desc*small*1.38+pad+8*s}
                total=total+heights[i].height
            end
            cache={rows=g.rows,detail=g.detail,width=inner,font=fs,search=g.search,heights=heights,offsets=offsets,total=total};g.measure=cache
        end
        local heights,offsets,total=cache.heights,cache.offsets,cache.total
        g.total=total;local visible=area.by-area.ay
        if g.reveal and offsets[g.selected]then local top=offsets[g.selected];if g.center then g.scroll=top;g.center=nil elseif top<g.scroll then g.scroll=top elseif top+heights[g.selected].height>g.scroll+visible then g.scroll=top-visible+math.min(heights[g.selected].height,visible)end;g.reveal=false end
        g.scroll=math.max(0,math.min(g.scroll,math.max(0,total-visible)))
        g.card_rows={};g.replay_controls={}
        for i,e in ipairs(g.rows)do
            local h=heights[i];local ay=area.ay+offsets[i]-g.scroll
            if ay+h.height-8*s>area.ay and ay<area.by then
                local clip='\\clip('..area.ax..','..area.ay..','..area.bx..','..area.by..')'
                -- ASS outlines extend outside the path. Preserve the left
                -- outline in the existing gutter while keeping vertical clipping.
                local card_clip='\\clip('..(area.ax-2*s)..','..area.ay..','..area.bx..','..area.by..')'
                local r=rect(area.ax,math.max(area.ay,ay+2*s),card_right,math.min(area.by,ay+h.height-8*s))
                local selected=g.selected==i and g.focus=='programmes'
                local card=rect(r.ax,ay+2*s,r.bx,ay+h.height-8*s);local hovered=hit(r)
                style.box(a,card,e.state=='current'and theme.current or selected and theme.selected or theme.event,opacity,selected and accent or theme.rim,opacity*(selected and .65 or hovered and .40 or e.state=='current'and .36 or .16),card_clip)
                local function txt(v,tx,ty,size,dim,bold,override)a:txt(tx,ty,7,text(v),{font=self.font,size=size,color=override or(dim and theme.secondary or color),opacity=opacity,bold=bold==true,clip=clip,wrap=2})end
                local tx=area.ax+pad;local yy=ay+pad
                for _,line in ipairs(h.times)do txt(line,tx,yy,meta,true);yy=yy+meta_step end
                if h.inline then txt(h.status,card_right-pad-h.status_width,ay+pad,state_size,true,false,(e.state=='current'or e.replay)and accent or nil)end
                yy=ay+h.title_y
                for _,line in ipairs(h.title)do txt(line,tx,yy,small,false,e.state=='current');yy=yy+title_step end
                yy=ay+h.context_y;for _,line in ipairs(h.context)do txt(line,tx,yy,meta,true);yy=yy+meta_step end
                if h.state_y then txt(h.status,tx,ay+h.state_y,state_size,true)end
                if h.progress then
                    local progress=math.max(0,math.min(1,(os.time()-e.start)/(e.stop-e.start)))
                    local py=ay+h.progress
                    a:rect(tx,py,card_right-pad,py+2*s,{color=theme.track,opacity=opacity*.32,clip=clip})
                    a:rect(tx,py,tx+inner*progress,py+2*s,{color=theme.accent,opacity=opacity,clip=clip})
                end
                yy=ay+h.base
                if #h.desc>0 then a:rect(tx,yy-5*s,card_right-pad,yy-4.4*s,{color=theme.rim,opacity=opacity*.20,clip=clip})end
                for _,line in ipairs(h.desc)do txt(line,tx,yy,small*.92,true);yy=yy+small*1.38 end
                g.card_rows[#g.card_rows+1]={index=i,rect=card,clip=r,time_y=ay+pad,title_y=ay+h.title_y,progress_y=h.progress and ay+h.progress or nil}
                zone('primary_down',r,function()
                    if g.mode=='search'then local item=channel(self,e.index);if item then M.open(self,item)end
                    else M.toggle_detail(self,i)end
                end)
                if e.replay and g.mode~='search'then
                    local sy=ay+(h.inline and pad or h.state_y)
                    local rx=h.inline and card_right-pad-h.status_width-8*s or tx-4*s
                    local rr=rect(rx,sy-3*s,h.inline and card_right-pad+5*s or tx+h.status_width+8*s,sy+meta_step+4*s)
                    if rr.ay>=area.ay and rr.by<=area.by then
                        hint(rr,tr('回看此节目')..' · '..tr('展开后再按回车播放'))
                        g.replay_controls[i]=rr
                        if hit(rr)then a:rect(rr.ax+4*s,rr.by-2*s,rr.bx-4*s,rr.by-s,{color=accent,opacity=opacity*.65})end
                        zone('primary_down',rr,function()M.replay(self,i)end)
                    end
                end
            end
        end
        if #g.rows==0 then
            local messages={unconfigured='尚未设置节目单',no_cache='节目单尚未就绪',disabled='节目单已关闭',unmatched='频道未匹配',conflict='频道匹配有歧义',unbound='已取消节目单匹配'}
            local message=g.loading and '正在读取节目单…'or epg.state=='loading'and '正在加载节目单…'or not g.has_epg and g.setup and '启用节目单后可查看播出安排'or messages[g.error]or g.mode=='search'and (#(g.query or '')<2 and '输入至少两个字搜索节目'or '没有匹配的节目')or '此日期没有节目记录'
            label(tr(message),area.ax+8*s,area.ay+20*s,area.bx-area.ax-16*s,small,true)
            if g.mode~='search'and not g.loading and not(g.setup and not g.has_epg)then
                local action=(g.error=='unmatched'or g.error=='conflict'or g.error=='unbound'or g.error=='manual_missing')and 'match'or epg.state~='ready'and epg.action or 'refresh'
                local top=area.ay+40*s;local bottom=math.min(area.by,top+36*s)
                if bottom>top+small then button(tr(action_labels[action]or '设置节目单'),rect(area.ax+8*s,top,area.bx-8*s,bottom),function()M.quick(self,action or 'settings')end,false,nil,false,'control','epg-setup')end
            end
        end
        zone('wheel_down',area,function()g.focus='programmes';g.scroll=math.min(math.max(0,total-visible),g.scroll+70*s);request_render()end)
        zone('wheel_up',area,function()g.focus='programmes';g.scroll=math.max(0,g.scroll-70*s);request_render()end)
        scrollbar(area,total,g.scroll,function(value)g.focus='programmes';g.reveal=false;g.scroll=value end,'programmes-scrollbar')
        local current=channel(self,g.index)
        local same=g.playback and not g.playback.replay and current and current.value and g.playback.active_source==self.root.epg_source and g.playback.phase=='playing'and g.playback.url==current.value[4]
        local watch_label=tr(same and '正在播放'or '观看频道')
        local now_label=tr('当前时段')
        local watch_width=math.max(100*s,math.ceil(math.max(text_width(watch_label,{font=self.font,size=small}),text_width(now_label,{font=self.font,size=small}))/.93)+16*s)
        local by=panel.by-34*s
        local now_width=watch_width
        local page_right=math.min(panel.ax+134*s,g.mode~='search'and g.has_epg and panel.bx-watch_width-16*s-now_width or panel.bx-watch_width-8*s)
        if #g.rows>0 then
        if (g.offset or 0)>0 or g.more then
        button('',rect(panel.ax,by,panel.ax+26*s,panel.by),function()M.page(self,-1)end,false,'chevron_left',(g.offset or 0)==0,nil,'page-prev')
        local page_label=tostring((g.offset or 0)+1)..'–'..tostring((g.offset or 0)+#g.rows)
        local rendered=fit(self,page_label,page_right-panel.ax-60*s,small)
        a:txt((panel.ax+page_right)/2,by+17*s,5,rendered,{font=self.font,size=small,color=theme.secondary,opacity=opacity,wrap=2})
        button('',rect(page_right-26*s,by,page_right,panel.by),function()M.page(self,1)end,false,'chevron_right',not g.more,nil,'page-next')
        else label(tr('共 %d 个节目',#g.rows),panel.ax,by+17*s,page_right-panel.ax,small*.90,true)end
        end
        if g.mode~='search'and g.has_epg then
            button(now_label,rect(panel.bx-watch_width-8*s-now_width,by,panel.bx-watch_width-8*s,panel.by),function()g.offset=0;g.detail=nil;M.request(self,'now');request_render()end,false,nil,g.loading or #g.days==0,'control','guide-now')
        end
        button(watch_label,rect(panel.bx-watch_width,by,panel.bx,panel.by),function()M.watch(self)end,false,nil,g.mode=='search'or not g.index or same,'control','watch')
        if g.dates_open then
            local dh=30*s;local n=math.min(7,#g.days,math.max(1,math.floor((panel.by-area.ay)/dh)));local top=area.ay
            g.date_visible=n;g.date_offset=math.min(g.date_offset or 0,math.max(0,#g.days-n))
            a:rect(area.ax,top,area.bx,top+dh*n,{color=bgc,opacity=1,radius=state.radius})
            for i=1,n do local date=g.days[(g.date_offset or 0)+i];if date then button(date,rect(area.ax,top+(i-1)*dh,area.bx,top+i*dh),function()g.date=date;g.dates_open=false;g.offset=0;g.detail=nil;M.request(self,'date')end,(g.date_offset or 0)+i==g.date_choice)end end
            local box=rect(area.ax,top,area.bx,top+dh*n)
            zone('wheel_down',box,function()g.date_offset=math.min(math.max(0,#g.days-n),(g.date_offset or 0)+1);request_render()end)
            zone('wheel_up',box,function()g.date_offset=math.max(0,(g.date_offset or 0)-1);request_render()end)
        end
    end
    local fy=o.by-g.footer+(g.tight and 8 or g.footer_status and 12 or 6)*s
    a:rect(o.ax+10*s,fy-3*s,o.bx-10*s,fy-2*s,{color=theme.rim,opacity=opacity*.24})
    local nav=g.playback and g.playback.navigation
    local footer=nav and tr('切台范围：%s · %d/%d',nav.label,nav.index or 0,nav.count or 0)or self.root.epg_status or ''
    local playing=g.playback and g.playback.name
    if not g.tight then
    if (self.root.iptv_hidden or 0)>0 then
        local width=math.max(175*s,text_width(tr('恢复隐藏频道 (%d)',self.root.iptv_hidden),{font=self.font,size=small})+18*s)
        label(tr('超时频道已暂时隐藏 · 10 分钟后恢复'),x,fy+10*s,o.bx-x-width-28*s,small,true)
        button(tr('恢复隐藏频道 (%d)',self.root.iptv_hidden),rect(o.bx-width-14*s,fy,o.bx-14*s,fy+22*s),function()
            mp.commandv('script-message-to',self.root.iptv_script,'restore-health',self.root.epg_source)
        end,false,nil,false,'control','restore-health')
    elseif not g.has_epg and not g.setup and not g.compact then
        label(tr(setup_messages[epg.state]or '节目单暂不可用'),x,fy+10*s,(o.bx-x)*.57,small*.92,true)
        button(tr(action_labels[epg.action]or '设置节目单'),rect(x+(o.bx-x)*.59,fy,o.bx-14*s,fy+22*s),function()M.quick(self,epg.action or 'settings')end,false,nil,false,'control','epg-setup')
    elseif playing then
        label(tr(g.playback.replay and '正在回看：%s'or g.playback.phase=='playing'and '正在播放：%s'or '当前频道：%s',g.playback.replay and g.playback.replay.title or playing),x,fy+12*s,(o.bx-x)*.40,small,false)
        label(footer,x+(o.bx-x)*.43,fy+12*s,(o.bx-x)*.55,small,true)
    else
        a:txt(x,fy+9*s,4,text(tr('%d 个频道',#m.items)),{font=self.font,size=small*.82,color=theme.secondary,opacity=opacity*.82,wrap=2})
    end
    end
    local commands={'channel-prev','channel-next','locate'}
    local labels={tr('上一频道'),tr('下一频道'),tr('定位当前')}
    local icons={'skip_previous','skip_next','my_location'}
    local tx=x;local by=g.tight and fy or o.by-(g.small and 46 or 50)*s
    local bottom=o.by-(g.tight and 8 or 10)*s
    local right=o.bx-14*s
    local operation_title=g.tight and ''or tr(g.playback and g.playback.replay and '返回直播'or '频道操作')
    local operation_width=g.tight and (right-x)/4-4*s or math.max(100*s,text_width(operation_title,{font=self.font,size=small})+54*s)
    local count_value=(g.tight or g.footer_status)and not playing and tr('%d 个频道',#m.items)or nil
    local reserved=playing and operation_width or count_value and text_width(count_value,{font=self.font,size=small*.90})/.93+10*s or 0
    local primary_limit=(right-x-reserved-14*s)/3
    local widths={};local footer_size=small
    for i=1,3 do
        local width=math.min(primary_limit,g.tight and (right-x)/4 or math.min((right-x)/3.5,math.max(140*s,text_width(labels[i],{font=self.font,size=small})+64*s)))
        widths[i]=width
        if not g.tight then footer_size=math.min(footer_size,small*(width-43*s)*.92/math.max(1,text_width(labels[i],{font=self.font,size=small})))end
    end
    footer_size=math.max(small*.80,footer_size)
    for i=1,3 do
        local command=commands[i];local label_value=g.tight and ''or labels[i]
        local width=widths[i]
        button(label_value,rect(tx,by,tx+width-4*s,bottom),function()
            if command=='locate'then M.locate(self)
            else mp.commandv('script-message-to',self.root.iptv_script,command)end
        end,false,icons[i],false,'control',command,footer_size)
        tx=tx+width+5*s
    end
    if playing then
        button(operation_title,rect(right-operation_width,by,right,bottom),function()
            if g.playback.replay then mp.commandv('script-message-to',self.root.iptv_script,'return-live')
            elseif tools['current-channel']then invoke(tools['current-channel'])
            else mp.commandv('script-message-to',self.root.iptv_script,'current-channel')end
        end,false,g.playback.replay and 'live_tv'or 'more_horiz',false,'control','operations',footer_size)
        right=right-operation_width-8*s
    elseif count_value then
        local rendered=fit(self,count_value,math.max(0,right-tx-4*s),small*.90)
        a:txt(tx+4*s,(by+bottom)/2,4,rendered,{font=self.font,size=small*.90,color=theme.secondary,opacity=opacity*.82,wrap=2})
    end
    local line_count=tonumber(mp.get_property_native('user-data/iptv/line-count'))or 0
    if not g.short and g.playback and not g.playback.replay and line_count>1 and o.bx-o.ax>760*s then
        local index=tonumber(mp.get_property_native('user-data/iptv/line-index'))or 1
        button(tr('线路 %d / %d',index,line_count),rect(right-126*s,by,right,bottom),function()
            mp.commandv('script-message-to',self.root.iptv_script,'channel-lines')
        end,false,'alt_route',false,'control','lines')
    end
    if g.sources_open and g.controls.source then
        tooltip=nil;tooltip_popup=true
        local choices=self.root.iptv_sources or {};local anchor=g.controls.source
        local width=math.min(o.bx-o.ax-28*s,340*s)
        local rh=49*s;local top=anchor.by+6*s
        local n=math.min(#choices,5,math.max(1,math.floor((o.by-top-55*s)/rh)))
        local selected=math.max(1,math.min(#choices,g.source_choice or 1));g.source_choice=selected
        local offset=math.max(0,math.min(#choices-n,selected-math.ceil(n/2)))
        local popup=rect(anchor.bx-width,top,anchor.bx,top+28*s+n*rh+29*s);g.source_popup=popup
        style.box(a,popup,bgc,1,theme.active,.56)
        -- Capture outside clicks while open; they dismiss without retuning or
        -- activating a control beneath the subscription picker.
        zone('primary_down',display,function()g.sources_open=false;neutral(self);request_render()end)
        label(tr('切换 IPTV'),popup.ax+11*s,popup.ay+15*s,width-22*s,small,true)
        for j=1,n do
            local i=offset+j;local src=choices[i];local ay=popup.ay+28*s+(j-1)*rh
            local r=rect(popup.ax+6*s,ay,popup.bx-6*s,ay+rh-3*s)
            style.row(a,r,1,src.active,i==selected,hit(r))
            local reserved=src.active and math.max(80*s,text_width(tr('当前使用'),{font=self.font,size=small*.82})/.90+36*s)or 20*s
            label(src.title,r.ax+9*s,ay+14*s,width-reserved-30*s,small,false,src.active)
            if src.count then label(tr('%d 个频道',src.count),r.ax+9*s,ay+34*s,width-reserved-30*s,small*.82,true)end
            if src.active then
                a:icon(r.bx-reserved+9*s,ay+rh/2,small*.85,'check_circle',{color=accent,opacity=opacity})
                label(tr('当前使用'),r.bx-reserved+23*s,ay+rh/2,reserved-28*s,small*.82,true)
            end
            zone('primary_down',r,function()g.sources_open=false;mp.commandv('script-message-to',self.root.iptv_script,'select-source',src.id);request_render()end)
        end
        button(tr('订阅与本地列表…'),rect(popup.ax+6*s,popup.by-28*s,popup.bx-6*s,popup.by-3*s),function()
            g.sources_open=false;mp.commandv('script-message-to',self.root.iptv_script,'library')
        end,false,nil,false,'control','source-manage')
        zone('wheel_down',popup,function()g.source_choice=math.min(#choices,selected+1);request_render()end)
        zone('wheel_up',popup,function()g.source_choice=math.max(1,selected-1);request_render()end)
    else g.source_popup=nil end
    -- One bounded visible query, shared by all channel rows.
    if not hide and self.root.on_epg_visible then
        local keys={};for i=math.max(1,(m.epg_visible_first or 1)-1),math.min(#m.items,(m.epg_visible_last or 1)+1)do if m.items[i].epg_key then keys[#keys+1]=m.items[i].epg_key end end
        local signature=self.root.epg_token..'/'..table.concat(keys,'/')
        if g.visible_signature~=signature then
            g.visible_signature=signature;if g.visible_timer then g.visible_timer:kill()end
            g.visible_timer=mp.add_timeout(.08,function()if self:is_alive()and g.visible_signature==signature then self:command_or_event(self.root.on_epg_visible,{utils.format_json({token=self.root.epg_token,source=self.root.epg_source,keys=keys})},{type='epg_visible'})end end)
        end
    end
    style.tooltip(self,a,tooltip)
    return a
end
return M
