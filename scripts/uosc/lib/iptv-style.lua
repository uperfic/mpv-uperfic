-- IPTV-only presentation tokens. Read the active uosc theme; never install a
-- second palette or change the shared Menu/ASS primitives.
local M={};local cached,key
function M.mix(fore,back,fraction)
    local result={}
    for i=1,6,2 do
        local a,b=tonumber(fore:sub(i,i+1),16),tonumber(back:sub(i,i+1),16)
        result[#result+1]=string.format('%02X',math.floor(a*fraction+b*(1-fraction)+.5))
    end
    return table.concat(result)
end
function M.theme()
    local c=config.color
    local panel=c.menu_background or bg;local rim=c.menu_foreground or fg
    local text=c.menu_text or bgt;local secondary=c.time_muted or rim
    local selection=c.menu_selection or rim;local active=c.menu_active or selection
    local background=c.background or bg;local accent=c.match or active;local track=c.timeline_track or rim
    local signature=table.concat({panel,rim,text,secondary,selection,active,background,accent,track},'/')
    if signature~=key then
        key=signature;cached={panel=panel,rim=rim,text=text,secondary=secondary,selection=selection,
            active=active,background=background,accent=accent,track=track,
            title=M.mix(rim,panel,.13),control=M.mix(background,panel,.35),
            selected=M.mix(selection,panel,.12),playing=M.mix(active,panel,.22),
            tab=M.mix(selection,panel,.34),source=M.mix(selection,panel,.24),
            event=M.mix(background,panel,.40),current=M.mix(selection,panel,.18)}
    end
    return cached
end
-- Keep the configured font/DPI scale, with a quieter density in small IPTV windows.
function M.font_size(self)
    local s=math.max(.5,state.scale)
    local density=math.max(.80,math.min(1,display.width/(1280*s),display.height/(800*s)))
    return round(self.font_size*density)
end
function M.box(a,r,color,opacity,border,border_opacity,clip,radius)
    a:rect(r.ax,r.ay,r.bx,r.by,{color=color,radius=radius or state.radius,
        border=border and math.max(.5,state.scale*.65)or 0,border_color=border,
        opacity={primary=opacity,border=border_opacity or opacity},shadow=0,clip=clip})
end
function M.frame(a,r,opacity,header)
    local t=M.theme()
    M.box(a,r,t.panel,opacity,t.rim,opacity*.26)
    if header>0 then
        local clip=string.format('\\clip(%d,%d,%d,%d)',r.ax,r.ay,r.bx,r.by)
        M.box(a,{ax=r.ax,ay=r.ay,bx=r.bx,by=r.ay+header},t.title,opacity,nil,nil,clip)
        a:rect(r.ax,r.ay+header-1,r.bx,r.ay+header,{color=t.rim,opacity=opacity*.26})
    end
end
function M.control(a,r,opacity,active,hovered,disabled,kind,clip)
    local t=M.theme();local fill,border,alpha=t.control,t.rim,.30
    if kind=='source'then fill=t.source;border=t.active;alpha=.56
    elseif active then fill=t.tab;border=t.active;alpha=.60
    elseif hovered then fill=M.mix(t.selection,t.panel,.14);alpha=.45 end
    if kind=='source'and (active or hovered)then fill=M.mix(t.selection,t.panel,.36);alpha=1 end
    if kind=='icon'and not active and not hovered then return end
    if disabled then alpha=alpha*.45 end
    M.box(a,r,fill,opacity*(disabled and .50 or 1),border,opacity*alpha,clip)
end
function M.row(a,r,opacity,playing,selected,hovered,clip)
    local t=M.theme()
    if playing or selected or hovered then
        M.box(a,r,playing and t.playing or selected and t.selected or M.mix(t.selection,t.panel,.10),
            opacity,selected and t.active or nil,opacity*.65,clip)
    end
end
-- Share the player's tooltip renderer and preference; keep state local to the
-- current IPTV menu. Timers never query data or take ownership of playback.
function M.tooltip(self,a,hint)
    local function cancel()
        if self.iptv_hint_timer then self.iptv_hint_timer:kill();self.iptv_hint_timer=nil end
        self.iptv_hint=nil
    end
    if not hint or options.button_tooltips==false or cursor.hidden or self.is_closing then cancel();return end
    if not self.iptv_hint_disposer then
        self.iptv_hint_disposer=true;self:register_disposer(cancel)
    end
    local r=hint.rect;local key=hint.value..'/'..r.ax..'/'..r.ay..'/'..r.bx..'/'..r.by..'/'..state.scale..'/'..self.font..'/'..tostring(self.current)..'/'..display.width..'/'..display.height
    local tip=self.iptv_hint
    if not tip or tip.key~=key then
        cancel();tip={key=key,value=hint.value};self.iptv_hint=tip
        self.iptv_hint_timer=mp.add_timeout(.45,function()
            self.iptv_hint_timer=nil
            if self:is_alive()and not self.is_closing and self.iptv_hint==tip then tip.ready=true;request_render()end
        end)
    end
    if not tip.ready then return end
    if not tip.lines then
        local s=math.max(.5,state.scale);local size=round(16*s);local width=math.min(360*s,display.width-40*s)-size
        local limit=math.max(1,math.min(8,math.floor((display.height-50*s)/(size+2))))
        local opts={font=self.font,size=size,bold=false};local lines,line={},''
        for glyph in hint.value:gmatch('[%z\1-\127\194-\244][\128-\191]*')do
            if glyph=='\n'or text_width(line..glyph,opts)>width then
                lines[#lines+1]=line;line=glyph=='\n'and ''or glyph
                if #lines>=limit then lines[limit]=lines[limit]..'…';line='';break end
            else line=line..glyph end
        end
        if line~=''then lines[#lines+1]=line end
        local widest=0;for _,v in ipairs(lines)do widest=math.max(widest,text_width(v,opts))end
        tip.lines=lines;tip.size=size;tip.width=widest
    end
    -- Values are names and labels, never raw subscription addresses.
    a:tooltip(r,ass_escape(table.concat(tip.lines,'\n')),{font=self.font,size=tip.size,bold=false,
        width_overwrite=tip.width,lines=#tip.lines,offset=4*state.scale})
end
return M
