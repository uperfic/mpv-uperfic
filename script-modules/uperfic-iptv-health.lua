-- Session-local cooldown after exhausted transient failures, never a blacklist.
local M={}
function M.new(clock)
    local self={revision=0};local rows={};local TTL=600;local count=0
    local function entry(source,url)return rows[tostring(source)..'\n'..tostring(url)]end
    function self.expire()
        local now=clock()
        for key,until_time in pairs(rows)do if until_time<=now then rows[key]=nil;count=count-1;self.revision=self.revision+1 end end
    end
    function self.mark(source,urls,classes)
        self.expire()
        for i,url in ipairs(urls or {})do if classes[i]=='transient'and type(url)=='string'and #url<=16384 then
            local key=tostring(source)..'\n'..url
            if rows[key]or count<10000 then
                if not rows[key]then count=count+1 end
                rows[key]=clock()+TTL;self.revision=self.revision+1
            end
        end end
    end
    function self.clear(source,url)
        local prefix=tostring(source)..'\n'
        for key in pairs(rows)do if key==prefix..tostring(url)or not url and key:sub(1,#prefix)==prefix then
            rows[key]=nil;count=count-1;self.revision=self.revision+1
        end end
    end
    function self.blocked(channel,cache,source)
        local id=tostring(channel.tvg_id or '')
        local urls=id~=''and cache.lines_by_tvg_id and cache.lines_by_tvg_id[id]
        if not urls or #urls<2 then
            local by_name=cache.lines_by_name and cache.lines_by_name[tostring(channel.name or '')]
            if by_name and #by_name>1 then urls=by_name end
        end
        urls=urls or {channel.url}
        local now=clock();local n=0
        for _,url in ipairs(urls)do n=n+1;if (entry(source,url)or 0)<=now then return false end end
        return n>0
    end
    return self
end
return M
