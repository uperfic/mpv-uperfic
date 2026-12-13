local mp = require "mp"
local msg = require "mp.msg"
-- 平台契约（curl 解析等），见 script-modules/uperfic-platform.lua
local platform = dofile(mp.command_native({ 'expand-path', '~~/script-modules/uperfic-platform.lua' }))
local M = {
    available = false,
    backend = nil,
    reason = nil,
}

local TIMEOUT = 8

local function create_socket_backend()
    local http_ok, http = pcall(require, "socket.http")
    local ltn12_ok, ltn12 = pcall(require, "ltn12")
    if not http_ok or not ltn12_ok then
        return nil, tostring(not http_ok and http or ltn12)
    end

    http.TIMEOUT = TIMEOUT
    local https_ok, https = pcall(require, "ssl.https")
    local supports_https = https_ok and type(https) == "table" and type(https.tcp) == "function"

    local function request_socket(url, method, headers, body)
        if tostring(url):lower():match("^https:") and not supports_https then
            return nil, "HTTPS requires LuaSec or the system curl backend"
        end
        local response_body = {}
        local request = {
            url = url,
            method = method or "GET",
            headers = headers or {},
            sink = ltn12.sink.table(response_body),
        }
        if body then
            request.source = ltn12.source.string(body)
            request.headers["Content-Length"] = #body
        end

        local call_ok, ok, status = pcall(http.request, request)
        if not call_ok then return nil, "LuaSocket HTTP transport failed" end
        if not ok then return nil, status or "HTTP request failed" end
        if tonumber(status) ~= 200 then return nil, "HTTP status " .. tostring(status), tonumber(status) end
        return table.concat(response_body), nil, 200
    end
    return request_socket, nil, supports_https
end

local function create_curl_backend()
    -- curl 可能是 ~~/bin/curl、PATH 里的 curl，或 Windows 自带的 System32\curl.exe
    local curl_path = platform.find('curl') or "curl"
    local marker = "__MPV_ALIST_HTTP_STATUS__:"
    local function prepare(url, method, headers, body, timeout)
        local body_path = nil
        local args = {
            curl_path,
            "--silent",
            "--show-error",
            "--location",
            "--connect-timeout", tostring(TIMEOUT),
            "--max-time", tostring(math.min(TIMEOUT + 2, timeout or TIMEOUT + 2)),
            "--request", method or "GET",
            "--output", "-",
            "--write-out", "\\n" .. marker .. "%{http_code}",
        }

        for name, value in pairs(headers or {}) do
            args[#args + 1] = "--header"
            args[#args + 1] = tostring(name) .. ": " .. tostring(value)
        end

        if body then
            body_path = os.tmpname()
            local body_file, file_error = io.open(body_path, "wb")
            if not body_file then
                return nil, "could not create temporary request body: " .. tostring(file_error)
            end
            body_file:write(body)
            body_file:close()
            args[#args + 1] = "--data-binary"
            args[#args + 1] = "@" .. body_path
        end
        args[#args + 1] = url

        local command = {
            name = "subprocess",
            playback_only = false,
            capture_stdout = true,
            capture_stderr = true,
            args = args,
        }

        return command, nil, function()
            if body_path and os.remove(body_path) then body_path = nil end
        end
    end

    local function decode(result)
        if not result or result.status ~= 0 then
            local reason = result and (result.stderr or result.error_string) or "curl subprocess failed"
            reason = tostring(reason or ""):gsub("%s+$", "")
            return nil, reason ~= "" and reason or "curl subprocess failed"
        end

        local output = result.stdout or ""
        local status = output:match("\n" .. marker .. "(%d%d%d)%s*$")
        if not status then return nil, "curl response did not include an HTTP status" end
        local response = output:gsub("\n" .. marker .. "%d%d%d%s*$", "")
        if tonumber(status) ~= 200 then return nil, "HTTP status " .. status, tonumber(status) end
        return response, nil, 200
    end
    local function request_sync(url, method, headers, body)
        local command, err, cleanup = prepare(url, method, headers, body)
        if not command then return nil, err end
        local command_ok, result = pcall(mp.command_native, command)
        cleanup()
        if not command_ok then return nil, tostring(result) end
        return decode(result)
    end
    local function request_async(url, method, headers, body, callback, timeout)
        local command, err, cleanup = prepare(url, method, headers, body, timeout)
        if not command then callback(nil, err); return function() end end
        local finished, request = false, nil
        local function complete(result)
            if finished then cleanup(); return end
            finished = true
            cleanup()
            callback(decode(result))
        end
        local ok, id = pcall(mp.command_native_async, command, function(_, result) complete(result) end)
        if ok then request = id
        else
            finished = true; cleanup(); callback(nil, "curl subprocess could not start")
        end
        return function()
            if finished then return end
            finished = true
            if request then pcall(mp.abort_async_command, request) end
            cleanup()
        end
    end
    return request_sync, nil, request_async
end

local request, socket_error, supports_https = create_socket_backend()
local curl_request, curl_error, curl_async = create_curl_backend()
M.request_async = curl_async
-- HTTP origins may redirect to HTTPS. Choose a complete transport before
-- dispatch rather than replaying a POST after LuaSocket encounters missing TLS.
if not request or not supports_https then
    if curl_request then
        request = curl_request
        M.backend = "curl"
        msg.verbose("AList HTTP backend: curl subprocess (LuaSocket TLS unavailable)")
    end
end
if request then
    M.available = true
    M.backend = M.backend or "luasocket"
    M.request = request
else
    M.reason = "LuaSocket: " .. tostring(socket_error) .. "; curl: " .. tostring(curl_error)
end

return M
