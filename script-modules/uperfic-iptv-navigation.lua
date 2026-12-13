-- Immutable selection order. URLs are line preferences, never permanent IDs.
local M={}
function M.capture(channels,key)
    local records={}
    for _,c in ipairs(channels or {})do
        if c.supported~=false then
            records[#records+1]={key=key(c),name=c.name,group=c.group,tvg_id=c.tvg_id,url=c.entry_url or c.url}
        end
    end
    return records
end
function M.locate(records,anchor,key)
    if not anchor then return end
    local identity=anchor.key or key(anchor);local fallback
    for i,saved in ipairs(records or {})do
        if saved.key==identity then
            if saved.url==anchor.entry_url or saved.url==anchor.url then return i end
            fallback=fallback or i
        end
    end
    return fallback
end
function M.resolve(records,channels,key,allowed)
    local buckets={};local resolved={}
    for _,c in ipairs(channels or {})do
        if c.supported~=false and (not allowed or allowed(c))then
            local id=key(c);buckets[id]=buckets[id]or {};buckets[id][#buckets[id]+1]=c
        end
    end
    for i,saved in ipairs(records or {})do
        local candidates=buckets[saved.key];local choice
        for _,c in ipairs(candidates or {})do if c.url==saved.url then choice=c;break end end
        if not choice then
            for _,c in ipairs(candidates or {})do
                if c.name==saved.name then choice=c;break end
            end
        end
        if not choice and candidates and #candidates==1 then choice=candidates[1]end
        if choice then resolved[#resolved+1]={position=i,channel=choice}end
    end
    return resolved
end
function M.step(resolved,position,delta,wrap)
    if #resolved==0 then return end
    if delta>0 then
        for _,item in ipairs(resolved)do if not position or item.position>position then return item end end
        if wrap and resolved[1].position~=position then return resolved[1]end
    else
        for i=#resolved,1,-1 do local item=resolved[i];if not position or item.position<position then return item end end
        if wrap and resolved[#resolved].position~=position then return resolved[#resolved]end
    end
end
return M
