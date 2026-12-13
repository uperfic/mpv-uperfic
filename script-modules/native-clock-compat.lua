-- Local technical compatibility records. No media paths or GPU model blacklist.
local utils = require 'mp.utils'
local M = {}
local MAX_BYTES, MAX_RECORDS = 65536, 16
local temporary_id = 0
local signature_fields = {identity=true, driver=true, gpu_api=true, core=true, policy=true}

local function finite(value)
    return type(value)=='number' and value==value and math.abs(value)<math.huge
end
local function token(value, maximum)
    if type(value)~='string' or #value==0 or #value>maximum
        or value:find('[%z\1-\31\127]') then return nil end
    value=value:match('^%s*(.-)%s*$')
    local lower=value:lower()
    if value=='' or lower=='unknown' or lower=='unavailable' or lower=='none'
        or lower=='auto' then return nil end
    return value
end
local function machine_token(value)
    value=token(value,128)
    if not value or value:find('[/\\:]') then return nil end
    return value:lower()
end
local function normalize_signature(value)
    if type(value)~='table' then return nil end
    for key in pairs(value) do if not signature_fields[key] then return nil end end
    local identity=token(value.identity,512)
    local driver=token(value.driver,96)
    local api=token(value.gpu_api,16)
    local core=token(value.core,256)
    if not identity or not driver or not api or not core
        or not finite(value.policy) or value.policy~=1 then return nil end
    identity=identity:upper();api=api:lower()
    -- A full PNP instance path has a device description and a separate unique
    -- instance component. A vendor/device pair or a marketing name is not one.
    local pnp=identity:match('^PCI\\VEN_%x%x%x%x&DEV_%x%x%x%x[^\\]*\\[^\\]+$')
    local uuid=identity:match('^GPU%-%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$')
    if not (pnp or uuid) or identity:find('[^%w_&\\{}%.%-%+:]')
        or driver:find('[^%w_.%+%-]')
        or core:find('[^%w_.%+%-%(%) |]')
        or not core:match('^mpv v%d+%.%d+')
        or (api~='d3d11' and api~='vulkan' and api~='opengl') then return nil end
    return {identity=identity,driver=driver,gpu_api=api,core=core,policy=1}
end
local function key_for(signature)
    local parts={}
    for _,name in ipairs({'identity','driver','gpu_api','core'}) do
        local value=signature[name];parts[#parts+1]=#value..':'..value
    end
    return table.concat(parts,'|')..'|1'
end
local function default_read(path,limit)
    local file=io.open(path,'rb')
    if not file then return nil,'unavailable' end
    local ok,data=pcall(file.read,file,limit)
    local closed=pcall(file.close,file)
    if not ok or not closed then return nil,'read-failed' end
    return data
end
local function default_write(path,data)
    local file=io.open(path,'wb')
    if not file then return nil,'write-failed' end
    local ok,written=pcall(file.write,file,data)
    local close_ok,closed=pcall(file.close,file)
    return ok and written~=nil and close_ok and closed~=nil or nil
end
local function default_exists(path)
    if utils.file_info then return utils.file_info(path)~=nil end
    local file=io.open(path,'rb')
    if file then file:close();return true end
    return false
end
local function default_replace(temporary,path)
    local ok= os.rename(temporary,path)
    if ok then return true end
    if package.config:sub(1,1)~='\\' then return nil end
    -- Same UTF-8/Win32 replacement contract as subtitle-output.lua. Never
    -- delete the original first; failure leaves the previous cache intact.
    local ffi_ok,ffi=pcall(require,'ffi')
    if not ffi_ok then return nil end
    local declared=pcall(ffi.cdef,[[
        int __stdcall MultiByteToWideChar(unsigned int, unsigned long,
            const char *, int, wchar_t *, int);
        int __stdcall MoveFileExW(const wchar_t *, const wchar_t *, unsigned long);
    ]])
    if not declared then return nil end
    local function wide(value)
        local count=ffi.C.MultiByteToWideChar(65001,8,value,-1,nil,0)
        if count<=0 then return nil end
        local buffer=ffi.new('wchar_t[?]',count)
        if ffi.C.MultiByteToWideChar(65001,8,value,-1,buffer,count)<=0 then return nil end
        return buffer
    end
    local source,target=wide(temporary),wide(path)
    return source and target and ffi.C.MoveFileExW(source,target,1)~=0 or nil
end

function M.new(settings)
    settings=settings or {}
    local path=token(settings.path,4096)
    local machine=machine_token(settings.machine or os.getenv('COMPUTERNAME'))
    -- Copy callbacks so unrelated caller mutation cannot change live IO policy.
    local read=settings.read or default_read
    local write=settings.write or default_write
    local replace=settings.replace or default_replace
    local remove=settings.remove or os.remove
    local exists=settings.exists or default_exists
    local encode=settings.encode or utils.format_json
    local decode=settings.decode or utils.parse_json
    local pid=settings.pid or (utils.getpid and utils.getpid()) or 0
    if not finite(pid) or pid<0 then pid=0 end
    pid=math.floor(pid)
    local records,persisted,warnings={}, {}, {}
    local loaded,load_ok,load_reason=false,false,'not-loaded'
    local self={}
    local function warn(reason)
        if warnings[reason] then return end
        warnings[reason]=true
        if type(settings.log)=='function' then
            pcall(settings.log,'本机同步兼容记录未持久保存（'..reason..'）；当前会话保护不受影响')
        end
    end
    local function ready()
        return machine~=nil
    end
    local function index_of(key)
        for index,item in ipairs(records) do
            if key_for(item.signature)==key then return index end
        end
    end
    function self:load()
        if loaded then return load_ok,load_reason end
        loaded=true
        if not ready() then load_reason='identity-unavailable';return false,load_reason end
        if not path then load_reason='path-unavailable';return false,load_reason end
        local ok,data=pcall(read,path,MAX_BYTES+1)
        if not ok or (data~=nil and type(data)~='string') then
            load_reason='read-failed';return false,load_reason
        end
        if data==nil then load_reason='unavailable';return false,load_reason end
        if #data==0 or #data>MAX_BYTES then load_reason='invalid-size';return false,load_reason end
        local parsed,value=pcall(decode,data)
        if not parsed or type(value)~='table' then load_reason='invalid-json';return false,load_reason end
        for field in pairs(value) do
            if field~='schema' and field~='machine' and field~='records' then
                load_reason='invalid-schema';return false,load_reason
            end
        end
        if value.schema~=1 or machine_token(value.machine)~=machine or type(value.records)~='table' then
            load_reason='identity-mismatch';return false,load_reason
        end
        local count=0
        for key in pairs(value.records) do
            if not finite(key) or key~=math.floor(key) or key<1 or key>MAX_RECORDS then
                load_reason='invalid-records';return false,load_reason
            end
            count=count+1
        end
        local candidate,seen={},{}
        for index=1,count do
            local item=value.records[index]
            if type(item)~='table' then load_reason='invalid-records';return false,load_reason end
            for field in pairs(item) do
                if field~='signature' then load_reason='invalid-records';return false,load_reason end
            end
            local signature=normalize_signature(item.signature)
            if not signature then load_reason='invalid-signature';return false,load_reason end
            local key=key_for(signature)
            if seen[key] then load_reason='duplicate-record';return false,load_reason end
            seen[key]=true;candidate[#candidate+1]={signature=signature}
        end
        records,persisted=candidate,seen
        load_ok,load_reason=true,'loaded'
        return true,load_reason
    end
    local function persist()
        if not path then warn('path-unavailable');return false,'path-unavailable' end
        local ok,data=pcall(encode,{schema=1,machine=machine,records=records})
        if not ok or type(data)~='string' or #data==0 or #data>MAX_BYTES then
            warn('encode-failed');return false,'encode-failed'
        end
        local temporary
        for _=1,32 do
            temporary_id=temporary_id+1
            local candidate=path..'.tmp-'..pid..'-'..temporary_id
            local checked,present=pcall(exists,candidate)
            if not checked then warn('temporary-failed');return false,'temporary-failed' end
            if not present then temporary=candidate;break end
        end
        if not temporary then warn('temporary-failed');return false,'temporary-failed' end
        local written,success=pcall(write,temporary,data)
        if not written or not success then
            pcall(remove,temporary);warn('write-failed');return false,'write-failed'
        end
        local replaced,committed=pcall(replace,temporary,path)
        if not replaced or not committed then
            pcall(remove,temporary);warn('replace-failed');return false,'replace-failed'
        end
        persisted={}
        for _,item in ipairs(records) do persisted[key_for(item.signature)]=true end
        return true,'persisted'
    end
    function self:matches(value)
        self:load()
        local signature=normalize_signature(value)
        return ready() and signature~=nil and index_of(key_for(signature))~=nil or false
    end
    function self:remember(value)
        self:load()
        local signature=normalize_signature(value)
        if not ready() or not signature then return false,false,'invalid-signature' end
        local key=key_for(signature)
        if index_of(key) then
            if persisted[key] then return true,true,'unchanged' end
        else
            records[#records+1]={signature=signature}
            if #records>MAX_RECORDS then table.remove(records,1) end
        end
        local saved,reason=persist()
        return true,saved,reason
    end
    function self:clear(value)
        self:load()
        local signature=normalize_signature(value)
        if not ready() or not signature then return false,false,'invalid-signature' end
        local key=key_for(signature)
        local index=index_of(key)
        if not index and not persisted[key] then return true,true,'unchanged' end
        if index then table.remove(records,index) end
        local saved,reason=persist()
        return true,saved,reason
    end
    return self
end
return M
