-- A single local batch warms old caches. Original name/URL/key stays immutable.
local M={}
function M.new(mp,utils,python)
    local self={};local serial=0;local job
    local worker=mp.command_native({'expand-path','~~/online-media/iptv_aliases.py'})
    local function finish(j)
        if j.timer then j.timer:kill();j.timer=nil end
        if j.path then os.remove(j.path);j.path=nil end
        if job==j then job=nil end
    end
    function self.cancel()
        local j=job;if not j then return end;job=nil
        if j.id then mp.abort_async_command(j.id)end;finish(j)
    end
    function self.warm(channels,on_done)
        self.cancel();local names={};local pending=false
        for _,c in ipairs(channels or {})do
            if #names>=10000 then break end
            names[#names+1]=c.name or '';if c.alias_version~=1 then pending=true end
        end
        if not pending or #names==0 then return end
        local temp=os.getenv('TEMP')or os.getenv('TMP');if not temp then return end
        serial=serial+1
        local path=utils.join_path(temp,string.format('yaoplayer-iptv-alias-p%d-t%d-n%d.json',mp.get_property_number('pid',0),math.floor(mp.get_time()*1000000),serial))
        local raw=utils.format_json(names);if #raw>2*1024*1024 then return end
        local file=io.open(path,'wb');if not file then return end
        local ok=file:write(raw);file:close();if not ok then os.remove(path);return end
        local j={path=path};job=j
        j.timer=mp.add_timeout(8,function()if job==j then self.cancel()end end)
        j.id=mp.command_native_async({name='subprocess',playback_only=false,capture_stdout=true,capture_stderr=true,
            args={python,'-B','-X','utf8',worker,'--request-file',path}},function(success,result)
            local current=job==j;finish(j)
            if not current or not success or not result or result.status~=0 or #(result.stdout or '')>8*1024*1024 then return end
            local data=utils.parse_json(result.stdout);if type(data)~='table'then return end
            for _,c in ipairs(channels)do local value=data[c.name]
                if type(value)=='table'and value.alias_version==1 then
                    c.alias_version=1
                    c.canonical_name=type(value.canonical_name)=='string'and #value.canonical_name<=512 and value.canonical_name or nil
                    c.alias_search=type(value.alias_search)=='string'and value.alias_search:sub(1,8192)or nil
                end
            end
            if on_done then on_done()end
        end)
    end
    mp.register_event('shutdown',self.cancel)
    return self
end
return M
