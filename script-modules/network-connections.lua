-- Per-player async RPC client. Passwords stay out of process arguments and logs.
local mp = require 'mp'
local utils = require 'mp.utils'
local M = {}
local platform = dofile(require('mp').command_native({'expand-path', '~~/script-modules/uperfic-platform.lua'}))
-- Python 运行时：POSIX 用 online-media/runtime/python3 启动器，Windows 用 PATH 里的 python.exe
local python = platform.python_runtime()
local service = mp.command_native({'expand-path', '~~/network-media/service.py'})
local config = mp.command_native({'expand-path', '~~/'})
local owner = tostring(mp.get_property_number('pid', 0))
local pending, serial = {}, 0

local function publish(data, action, payload)
    if type(data) ~= 'table' or data.ok == false then return end
    if data.active_id then mp.set_property_native('user-data/network-connections/active-id', data.active_id) end
    if data.default_id then mp.set_property_native('user-data/network-connections/default-id', data.default_id) end
    if data.profiles then mp.set_property_native('user-data/network-connections/profiles', data.profiles) end
end

local function prepare(action, payload, request_id)
    local file = os.tmpname()
    local out = io.open(file, 'wb')
    if not out then return nil, '无法建立网盘请求，请检查临时目录权限' end
    local json = utils.format_json({action=action, payload=payload or {}, request_id=request_id})
    if not json then out:close(); os.remove(file); return nil, '网盘请求数据无效' end
    out:write(json); out:close()
    return {name='subprocess', playback_only=false, capture_stdout=true, capture_stderr=true,
        args={python, '-B', '-X', 'utf8', service, '--config-dir', config,
            '--owner-pid', owner, '--request-file', file}}, file
end

local function decode(result, action, payload)
    if not result or result.status ~= 0 then return nil, '网盘服务暂不可用，请检查运行依赖后重试' end
    local data = utils.parse_json(result.stdout or '')
    if type(data) ~= 'table' then return nil, '网盘服务响应无效' end
    publish(data, action, payload)
    return data, data.ok == false and (data.message or '网盘操作失败') or nil
end

function M.request(action, payload, callback)
    serial = serial + 1
    local request_id = owner .. ':' .. mp.get_script_name() .. ':' .. tostring(mp.get_time()) .. ':' .. serial
    local command, file = prepare(action, payload, request_id)
    if not command then callback(nil, file); return function() end end
    local record = {file=file, done=false}
    pending[request_id] = record
    local ok, id = pcall(mp.command_native_async, command, function(_, result)
        if record.done then return end
        record.done = true; pending[request_id] = nil; os.remove(file)
        callback(decode(result, action, payload))
    end)
    if ok then record.id = id else
        record.done = true; pending[request_id] = nil; os.remove(file)
        callback(nil, '无法启动网盘请求')
    end
    return function()
        if record.done then return end
        record.done = true; pending[request_id] = nil
        if record.id then pcall(mp.abort_async_command, record.id) end
        os.remove(file)
        local cancel, cancel_file = prepare('cancel', {request_id=request_id})
        if cancel then
            mp.command_native_async(cancel, function() os.remove(cancel_file) end)
        end
    end
end

function M.request_sync(action, payload)
    local command, file = prepare(action, payload)
    if not command then return nil, file end
    local ok, result = pcall(mp.command_native, command)
    os.remove(file)
    if not ok then return nil, '无法启动网盘请求' end
    return decode(result, action, payload)
end

mp.register_event('shutdown', function()
    for _, record in pairs(pending) do
        record.done = true
        if record.id then pcall(mp.abort_async_command, record.id) end
        os.remove(record.file)
    end
    pending = {}
end)
return M
