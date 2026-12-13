-- SRT input addresses. Keep stored URLs intact; normalize only the transport.
local M={}
function M.parse(url)
    if type(url)~='string' or #url>16384 or url:find('[%z\1-\32\127]') then return end
    local scheme,authority,tail=url:match('^([%a]+)://([^/?#]+)(.*)$')
    if not scheme or scheme:lower()~='srt' or authority:find('@',1,true) then return end
    local host,port=authority:match('^(%[[%x:%.]+%]):(%d+)$')
    if not host then host,port=authority:match('^([%w%.%-]+):(%d+)$') end
    port=tonumber(port)
    if not host or not port or port<1 or port>65535 then return end
    if tail~='' and tail:sub(1,1)~='?' and tail:sub(1,2)~='/?' and tail~='/' then return end
    return {host=host,port=port,authority=authority,tail=tail}
end
function M.transport(url)
    local parsed=M.parse(url);if not parsed then return nil,'SRT 地址无效，请检查主机和端口' end
    local query=parsed.tail:match('%?(.*)') or ''
    local fields,present={},{}
    local vzan=parsed.host:lower():match('%.vzan%.com$')~=nil
    for field in query:gmatch('[^&]+') do
        local key=field:match('^([^=]+)') or ''
        key=key:gsub('%%(%x%x)',function(hex)return string.char(tonumber(hex,16))end):gsub('+',' ')
        -- FFmpeg's strict query parser rejects these Vzan page identifiers.
        -- Never strip unknown fields from unrelated services or streamid values.
        if not (vzan and (key=='zbid' or key=='tpid')) then
            fields[#fields+1]=field;present[key]=true
        end
    end
    if not present.connect_timeout then fields[#fields+1]='connect_timeout=5000' end
    if not present.timeout then fields[#fields+1]='timeout=10000000' end
    return 'srt://'..parsed.authority..'?'..table.concat(fields,'&')
end
function M.result(url)
    local parsed=M.parse(url);if not parsed then return end
    return {ok=true,kind='iptv',base_url=url,title=parsed.host,groups={'SRT'},
        channels={{name=parsed.host,group='SRT',url=url,protocol='srt',supported=true,
            tvg_id='',tvg_name='',tvg_logo=''}},
        stats={total=1,supported=1,unsupported=0,invalid=0,duplicates=0}}
end
return M
