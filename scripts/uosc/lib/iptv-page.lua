-- One native frame for IPTV groups, sources, channel actions and EPG settings.
-- Commands still go through the existing producer callbacks and ownership checks.
local M={};local anchor
local tr=require('lib/ui-language').t
local style=require('lib/iptv-style')
local function rect(ax,ay,bx,by)return {ax=ax,ay=ay,bx=bx,by=by}end
local function hit(r)return cursor.x>=r.ax and cursor.x<=r.bx and cursor.y>=r.ay and cursor.y<=r.by end
local function neutral(self)self.mouse_nav=false;self.mouse_nav_origin_x,self.mouse_nav_origin_y=cursor.x,cursor.y end
local function fit(self,value,width,size)
    local v=tostring(value or '');local opts={font=self.font,size=size};if text_width(v,opts)<=width*.94 then return ass_escape(v),false end
    local chars={};for c in v:gmatch('[%z\1-\127\194-\244][\128-\191]*')do chars[#chars+1]=c end
    local lo,hi=0,#chars
    while lo<hi do local mid=math.ceil((lo+hi)/2);if text_width(table.concat(chars,'',1,mid)..'…',opts)<=width*.94 then lo=mid else hi=mid-1 end end
    return ass_escape(table.concat(chars,'',1,lo)..'…'),true
end
function M.remember(r)anchor={ax=r.ax,ay=r.ay,bx=r.bx,by=r.by}end
function M.enabled(self)return self.root and not self.root.iptv_layout and tostring(self.type or ''):match('^iptv_')~=nil end
local function back_item(self)
    local items=self.current.search and self.current.search.source.items or self.current.items
    for _,item in ipairs(items or {})do if tostring(item.title):match('^←')then return item end end
    if self.type=='iptv_channels'then
        for _,item in ipairs(items or {})do if type(item.value)=='table'and item.value[3]=='open-all'then return item end end
    end
end
function M.back(self)
    local item=back_item(self)
    if item then self.callback({type='activate',value=item.value,keep_open=true})else self:close()end
end
function M.focus_search(self)
    neutral(self);self.current.selected_index=nil;self.current.action_index=nil;self.page_focus='search'
    self:search_start();self:search_cursor_blink_reset()
    if state.ime_active==false then mp.set_property_bool('input-ime',true)end
    request_render()
end
function M.key(self,shortcut,info)
    if info.event=='up'then return true end
    local id=shortcut.id;local m=self.current
    if id=='esc'or id=='mbtn_back'then
        if m.search and m.search.query~=''then self:search_query_replace('');M.focus_search(self)else M.back(self)end
        return true
    end
    if id=='ctrl+f'or id=='/'then M.focus_search(self);return true end
    if id=='right'and m.selected_index then
        local item=m.items[m.selected_index]
        if item and item.iptv_edit then self.callback({type='activate',value=item.iptv_edit,keep_open=true});return true end
    end
    if id=='up'or id=='down'or id=='pgup'or id=='pgdwn'then self.page_focus='rows'end
    return false
end
function M.dimensions(self)
    self.page_font_size=style.font_size(self)
    local m=self.current;local s=math.max(.5,state.scale);local margin=math.max(10,round(20*s))
    local width=math.min(display.width-margin*2,720*s,anchor and anchor.bx-anchor.ax or display.width*.84)
    local search=m.search_style~='disabled';local header=(search and 92 or 50)*s
    local footer=self.root.footnote and 38*s or 12*s
    m.row_offsets={};m.row_heights={};local total=0
    for i,item in ipairs(m.items)do
        m.row_offsets[i]=total
        local h=tostring(item.title):match('^←')and 0 or(item.hint and item.hint~=''and math.max(54*s,self.page_font_size*2.4)or math.max(40*s,self.page_font_size*1.75))
        m.row_heights[i]=h;total=total+h
    end
    local height=math.min(display.height-margin*2,anchor and anchor.by-anchor.ay or math.min(640*s,display.height*.82),header+total+footer)
    local x=math.max(margin,(display.width-width)/2)
    local y=math.max(margin,math.min(display.height-height-margin,(display.height-height)/2))
    local o=rect(round(x),round(y),round(x+width),round(y+height));self.page_outer=o
    local top=o.ay+header
    self.page_area=rect(o.ax+10*s,top,o.bx-10*s,o.by-footer);self.page_unit=s
    m.width=self.page_area.bx-self.page_area.ax;m.height=math.max(1,self.page_area.by-self.page_area.ay);m.top=top;m.cascade_width=width
    m.scroll_height=math.max(0,total-m.height);self:set_scroll_to(m.scroll_y or 0)
    self:set_coordinates(o.ax,o.ay,o.bx,o.by)
end
function M.render(self)
    local m=self.current;local a=assdraw.ass_new();local o=self.page_outer;local area=self.page_area
    local s=self.page_unit;local fs=self.page_font_size;local small=fs*.84
    local theme=style.theme();local color,bgc,sel=theme.text,theme.panel,theme.selection;local opacity=self.opacity
    self.pointer_menu=nil;self.pointer_index=nil;self.page_controls={};local tooltip
    if m.fling then
        local p=m.fling.easing(math.min((state.render_last_time-m.fling.time)/m.fling.duration,1))
        self:set_scroll_to(round(m.fling.y+m.fling.distance*p));if p<1 then request_render()else m.fling=nil end
    end
    local function zone(event,r,fn)if not self.is_closing then cursor:zone(event,r,self:create_action(fn))end end
    local function hint(r,value)if value and hit(r)then tooltip={rect=r,value=tostring(value)}end end
    local function label(v,x,y,w,size,dim,clip,bold)
        local rendered,shortened=fit(self,v,w,size)
        a:txt(x,y,4,rendered,{font=self.font,size=size,color=dim and theme.secondary or color,opacity=opacity,bold=bold==true,clip=clip,wrap=2})
        if shortened then
            local r=rect(x,y-size*.65,x+w,y+size*.65)
            if clip then r.ay=math.max(r.ay,area.ay);r.by=math.min(r.by,area.by)end
            hint(r,v)
        end
    end
    local function icon(name,r,fn,clip,tip,id)
        if id then self.page_controls[id]=r end
        style.control(a,r,opacity,false,hit(r),false,'icon',clip)
        a:icon((r.ax+r.bx)/2,(r.ay+r.by)/2,fs,name,{color=color,opacity=opacity,clip=clip})
        hint(r,tr(tip or(name=='chevron_left'and '返回'or name=='close'and '关闭窗口'or '编辑订阅')))
        zone('primary_down',r,function()neutral(self);fn()end)
    end
    zone('primary_down',display,function()if not hit(o)then self:close()end end)
    style.frame(a,o,opacity,44*s)
    icon('chevron_left',rect(o.ax+8*s,o.ay+5.5*s,o.ax+41*s,o.ay+38.5*s),function()M.back(self)end)
    label(tr('电视直播')..' / '..tostring(m.title or ''),o.ax+46*s,o.ay+22*s,o.bx-o.ax-92*s,fs,false,nil,true)
    icon('close',rect(o.bx-39*s,o.ay+5.5*s,o.bx-6*s,o.ay+38.5*s),function()self:close()end)
    if m.search_style~='disabled'then
        local r=rect(o.ax+12*s,o.ay+50*s,o.bx-12*s,o.ay+84*s);local focused=self.page_focus=='search'and not m.selected_index
        style.box(a,r,theme.background,opacity,focused and theme.active or theme.rim,opacity*(focused and .85 or .32))
        a:icon(r.ax+17*s,(r.ay+r.by)/2,fs,'search',{color=color,opacity=opacity})
        local query=m.search and m.search.query or '';local x=r.ax+34*s;local reserved=query~=''and 34*s or 0
        label(query~=''and query or tr('点击输入搜索内容'),x,(r.ay+r.by)/2,r.bx-x-12*s-reserved,small,query=='')
        if focused and self.search_cursor_visible then
            local left=query:sub(1,m.search and m.search.cursor or #query);local cx=math.min(r.bx-reserved-8*s,x+text_width(left,{font=self.font,size=small}))
            a:rect(cx,r.ay+6*s,cx+s,r.by-6*s,{color=color,opacity=opacity})
        end
        local input=rect(r.ax,r.ay,r.bx-reserved,r.by);self.page_controls.search=input
        zone('primary_down',input,function()M.focus_search(self)end)
        if reserved>0 then icon('close',rect(r.bx-32*s,r.ay+2*s,r.bx-2*s,r.by-2*s),function()self:search_query_replace('');M.focus_search(self)end,nil,'清空搜索','search-clear')end
    end
    local clip=string.format('\\clip(%d,%d,%d,%d)',math.floor(area.ax),math.ceil(area.ay),math.ceil(area.bx),math.floor(area.by))
    local visible=0
    for i,item in ipairs(m.items)do
        local h=m.row_heights[i];local ay=area.ay+m.row_offsets[i]-m.scroll_y
        if h>0 and ay+h>area.ay and ay<area.by then
            visible=visible+1;local r=rect(area.ax,math.max(area.ay,ay),area.bx,math.min(area.by,ay+h-1))
            if hit(r)then self.pointer_menu=m;self.pointer_index=i end
            style.row(a,rect(area.ax,ay,area.bx,ay+h-1),opacity,item.active,m.selected_index==i,hit(r),clip)
            local edit=item.iptv_edit;local current=item.active and (edit or self.type=='iptv_lines')
            local marker=tr('当前使用');local marker_size=small*.82
            local marker_width=current and text_width(marker,{font=self.font,size=marker_size})/.90+26*s or 0
            local w=r.bx-r.ax-20*s-(edit and 40*s or 0)-marker_width
            local inset=edit and 36*s or 10*s
            if edit then a:icon(r.ax+17*s,ay+h/2,fs*.87,'subscriptions',{color=color,opacity=opacity*.65,clip=clip})end
            label(item.title,r.ax+inset,ay+(item.hint and item.hint~=''and 18*s or h/2),w-inset+10*s,fs,item.muted,clip,item.active)
            if item.hint and item.hint~=''then label(item.hint,r.ax+inset,ay+h-14*s,w-inset+10*s,small,true,clip)end
            if item.selectable~=false then
                zone('primary_down',rect(r.ax,r.ay,r.bx-(edit and 40*s or 0),r.by),function()self.page_focus='rows';m.selected_index=i;self:activate_pointer_item(nil,m,i)end)
            end
            if edit then icon('settings',rect(r.bx-38*s,r.ay,r.bx,r.by),function()self.callback({type='activate',value=edit,keep_open=true})end,clip)end
            if current then
                local x=r.bx-(edit and 42*s or 8*s)-marker_width
                a:icon(x+8*s,ay+h/2,small*.84,'check_circle',{color=theme.active,opacity=opacity,clip=clip})
                label(marker,x+22*s,ay+h/2,marker_width-22*s,marker_size,true,clip)
            end
            if not item.active and m.selected_index~=i then a:rect(r.ax+10*s,r.by,r.bx-10*s,r.by+1,{color=theme.rim,opacity=opacity*.16})end
        end
    end
    if visible==0 then label(tr('没有匹配的结果'),area.ax+10*s,area.ay+25*s,area.bx-area.ax-20*s,small,true)end
    zone('wheel_down',area,function()self:set_scroll_by(96*s);request_render()end)
    zone('wheel_up',area,function()self:set_scroll_by(-96*s);request_render()end)
    if m.scroll_height>0 then
        local total=m.height+m.scroll_height;local h=math.max(16*s,m.height*m.height/total);local y=area.ay+(m.height-h)*m.scroll_y/m.scroll_height
        a:rect(area.bx-2*s,y,area.bx,y+h,{color=theme.rim,opacity=opacity*.5})
    end
    if self.root.footnote then label(self.root.footnote,o.ax+14*s,o.by-20*s,o.bx-o.ax-28*s,small,true)end
    style.tooltip(self,a,tooltip)
    return a
end
return M
