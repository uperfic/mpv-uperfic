-- Connection feedback and its scoped cancel control. Transport/retry decisions
-- remain with the owner; hiding this card releases all of its input sections.
local M={}
function M.new(mp,i18n)
    local self={phase='idle',played=false,attempt=0,started=0,line=1,lines=1,reason=''}
    local overlay=mp.create_osd_overlay('ass-events')
    overlay.z=2000
    local timer,last,button,pressed,cancel_handler
    local epoch,visible,hover=0,false,false
    local mouse_section='iptv-connection-action'
    local keys_section='iptv-connection-keys'
    local function t(text,...)return i18n.t(text,...)end
    local function esc(text)return tostring(text or ''):gsub('\\','\\e'):gsub('{','\\{'):gsub('}','\\}'):gsub('[\r\n]',' ')end
    local function stop_timer()if timer then timer:kill();timer=nil end end
    local function foreground_open()
        local menu=mp.get_property_native('user-data/uosc/menu/type')
        local stats=mp.get_property_native('user-data/stats/visible')
        return menu and menu~='' or mp.get_property_native('user-data/mpv/console/open')
            or stats==true or stats=='yes'
    end
    local function inside()
        local mouse=mp.get_property_native('mouse-pos')
        return button and mouse and mouse.hover and mouse.x>=button.x and mouse.x<button.x+button.w
            and mouse.y>=button.y and mouse.y<button.y+button.h
    end
    local function activate()
        -- Check again at dispatch time: a menu or a new file can have arrived
        -- since the last paint. Never let a stale action stop normal playback.
        if visible and self.phase~='idle' and self.phase~='playing' and not foreground_open() and cancel_handler then
            cancel_handler()
        end
    end
    function self.set_cancel_handler(handler)cancel_handler=handler end
    mp.set_key_bindings({{'MBTN_LEFT',function()if inside() then activate()end end,
        function()pressed=inside() and epoch or nil end,
        function()
            local armed=pressed;pressed=nil
            if armed==epoch and inside() then activate()end
        end}},mouse_section,'force')
    mp.set_key_bindings({{'ESC',activate}},keys_section,'force')
    local function release_input()
        mp.disable_key_bindings(mouse_section);mp.disable_key_bindings(keys_section)
        visible=false;button=nil;pressed=nil;hover=false
    end
    local function texts()
        local elapsed=math.max(0,math.floor(mp.get_time()-self.started))
        if self.kind=='replay'then
            return t(elapsed>=2 and '等待回看数据…'or '正在连接回看…'),
                t('尚未收到可播放的音视频'),t('已等待 %d 秒',elapsed),t('可取消连接并重新选择节目')
        end
        if self.phase=='failed' then
            return t(self.played and '直播恢复失败' or '暂时无法播放此直播'),
                t(self.reason),t('已停止自动重试'),t('可重新选择频道或切换播放线路')
        end
        local title
        if self.phase=='retrying' then title=t(self.played and '直播已中断，准备重新连接…' or '暂未收到直播数据，准备重试…')
        elseif self.played and self.attempt>0 then title=t('直播已中断，正在重新连接…')
        elseif self.played then title=t('正在切换播放线路…')
        elseif elapsed>=2 then title=t('等待直播数据…')
        else title=t('正在连接直播…') end
        return title,t('尚未收到可播放的音视频'),
            t('第 %d 次连接 · 线路 %d/%d',self.attempt+1,self.line,self.lines),t('已等待 %d 秒',elapsed)
    end
    function self.render()
        if self.phase=='connecting' and not self.played and mp.get_time()-self.started>=2 then self.phase='waiting' end
        local active=self.phase~='idle' and self.phase~='playing'
        local title,detail,progress,hint
        if active then title,detail,progress,hint=texts() end
        mp.set_property_native('user-data/iptv/connection-status',{
            phase=self.phase,had_playback=self.played,title=title or '',detail=detail or '',
            progress=progress or '',hint=hint or '',attempt=self.attempt,line=self.line,lines=self.lines})
        local dims=mp.get_property_native('osd-dimensions') or {}
        local w,h=tonumber(dims.w) or 0,tonumber(dims.h) or 0
        if not active or w<=0 or h<=0 or foreground_open() then
            release_input()
            if last~='' then overlay:remove();last='' end
            return
        end
        -- Use window pixels with a readable small-window floor, just like the
        -- home card. A short window should not shrink body text indefinitely.
        local scale=math.min(math.max(0.9,math.min(w/1400,h/800)),1.25,(w-32)/620,(h-100)/304)
        local cx,cy=w/2,h/2
        local cardw,cardh=620*scale,304*scale
        local x,y=cx-cardw/2,cy-cardh/2
        local data=''
        local function rect(rx,ry,rw,rh,color,radius)
            local r=radius*scale;local k=r*0.55228475
            data=data..string.format('\n{\\an7\\pos(0,0)\\bord0\\shad0\\1c&H%s&\\1a&H00&\\p1}'..
                'm %.2f %.2f l %.2f %.2f b %.2f %.2f %.2f %.2f %.2f %.2f '..
                'l %.2f %.2f b %.2f %.2f %.2f %.2f %.2f %.2f '..
                'l %.2f %.2f b %.2f %.2f %.2f %.2f %.2f %.2f '..
                'l %.2f %.2f b %.2f %.2f %.2f %.2f %.2f %.2f{\\p0}',color,
                rx+r,ry,rx+rw-r,ry,rx+rw-r+k,ry,rx+rw,ry+r-k,rx+rw,ry+r,
                rx+rw,ry+rh-r,rx+rw,ry+rh-r+k,rx+rw-r+k,ry+rh,rx+rw-r,ry+rh,
                rx+r,ry+rh,rx+r-k,ry+rh,rx,ry+rh-r+k,rx,ry+rh-r,
                rx,ry+r,rx,ry+r-k,rx+r-k,ry,rx+r,ry)
        end
        rect(x,y,cardw,cardh,'281B12',10)
        local font=esc(mp.get_property('options/osd-font','sans-serif'))
        local function row(text,offset,size,color,bold)
            data=data..string.format('\n{\\an8\\pos(%.2f,%.2f)\\fn%s\\fs%.2f\\b%d\\bord0\\shad0\\1c&H%s&}%s',cx,y+offset*scale,font,size*scale,bold and 1 or 0,color,esc(text))
        end
        row(title,25,32,'E5D6C9',true)
        row(detail,81,24,'C4B4A4',false)
        row(progress,126,22,'D8C3AC',false)
        row(hint,164,21,'BBAA9A',false)
        button={x=cx-132*scale,y=y+219*scale,w=264*scale,h=54*scale}
        hover=inside() or false
        rect(button.x,button.y,button.w,button.h,hover and '805B40' or '62432D',7)
        local label=t(self.phase=='failed' and '返回启动页' or '取消连接')..'  ·  Esc'
        local bx,by=button.x+button.w/2,button.y+button.h/2
        -- Anchor the complete label at the button center, independent of the
        -- top-anchored status rows and their fixed vertical offsets.
        data=data..string.format('\n{\\an5\\pos(%.2f,%.2f)\\fn%s\\fs%.2f\\b1\\q2\\bord0\\shad0\\1c&HEFE6DC&}%s',
            bx,by,font,24*scale,esc(label))
        if not visible then
            mp.enable_key_bindings(mouse_section,'allow-hide-cursor')
            mp.enable_key_bindings(keys_section,'allow-hide-cursor+allow-vo-dragging')
            visible=true
        end
        -- Only this button owns mouse clicks. The bottom toolbar and window
        -- dragging keep their existing behavior everywhere else.
        mp.set_mouse_area(button.x,button.y,button.x+button.w,button.y+button.h,mouse_section)
        if data~=last then overlay.res_x=w;overlay.res_y=h;overlay.data=data;overlay:update();last=data end
    end
    local function start_timer()
        if not timer then timer=mp.add_periodic_timer(1,self.render) end
    end
    function self.begin(preserve,kind)
        self.kind=kind or 'live'
        epoch=epoch+1;pressed=nil
        if not preserve then self.played=false end
        self.attempt=0;self.line=1;self.lines=1;self.reason='';self.started=mp.get_time()
        self.phase='connecting';start_timer();self.render()
    end
    function self.opening(attempt,line,lines)
        self.attempt=attempt or 0;self.line=line or 1;self.lines=lines or 1
        self.started=mp.get_time();self.phase='connecting';start_timer();self.render()
    end
    function self.retry(attempt,line,lines)
        self.attempt=attempt;self.line=line;self.lines=lines;self.phase='retrying';self.render()
    end
    function self.loaded()
        epoch=epoch+1;self.played=true;self.phase='playing';stop_timer();self.render()
    end
    function self.failed(reason)
        self.phase='failed';self.reason=reason;stop_timer();self.render()
    end
    function self.clear()
        epoch=epoch+1;stop_timer();self.phase='idle';self.played=false;self.render()
    end
    for _,name in ipairs({'osd-dimensions','user-data/uosc/menu/type','user-data/mpv/console/open',
        'user-data/stats/visible'}) do mp.observe_property(name,'native',self.render) end
    mp.observe_property('mouse-pos','native',function()
        if visible and (inside() or false)~=hover then self.render()end
    end)
    return self
end
return M
