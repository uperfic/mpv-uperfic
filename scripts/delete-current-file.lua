-- Recycle the exact confirmed local playlist entry. Failed operations leave
-- the queue unchanged; asynchronous completion cannot target a newer file.
-- Based on stax76/mpv-scripts/delete-current-file.lua.
local mp = require 'mp'
local utils = require 'mp.utils'
local i18n = dofile(mp.command_native({'expand-path', '~~/script-modules/uperfic-i18n.lua'}))
local pending, active, confirm_timer
local serial = 0
local bindings = {'delete-file-confirm', 'delete-file-cancel'}

local function notify(text, ...)
    mp.osd_message(i18n.t(text, ...), 4)
end

local function clear_confirmation(clear_osd)
    if confirm_timer then confirm_timer:kill(); confirm_timer = nil end
    for _, name in ipairs(bindings) do mp.remove_key_binding(name) end
    pending = nil
    if clear_osd then mp.osd_message('') end
end

local function base64(value)
    local alphabet, result = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/', {}
    for index = 1, #value, 3 do
        local a, b, c = value:byte(index, index + 2)
        local number = a * 65536 + (b or 0) * 256 + (c or 0)
        local function digit(shift)
            local pos = math.floor(number / shift) % 64 + 1
            return alphabet:sub(pos, pos)
        end
        result[#result + 1] = digit(262144) .. digit(4096) .. (b and digit(64) or '=') .. (c and digit(1) or '=')
    end
    return table.concat(result)
end

local function selected_file()
    local path = mp.get_property('path', '')
    if path == '' then return nil, '没有可删除的本地文件' end
    if not path:match('^%a:[/\\]') and path:match('^%a[%w+.-]*:') then
        return nil, '网络项目请在播放列表中移除，不会删除服务器文件'
    end
    local expanded = mp.command_native({'expand-path', path})
    if type(expanded) ~= 'string' or expanded == '' then return nil, '没有可删除的本地文件' end
    if not expanded:match('^%a:[/\\]') and not expanded:match('^[/\\]') then
        expanded = utils.join_path(mp.get_property('working-directory', ''), expanded)
    end
    local info = utils.file_info(expanded)
    if not info or not info.is_file then return nil, '文件不存在或不是普通文件，播放列表保持不变' end
    local position = mp.get_property_number('playlist-pos', -1)
    local entry = (mp.get_property_native('playlist') or {})[position + 1]
    if not entry or entry.id == nil then return nil, '无法确认播放列表项目，未删除文件' end
    return {path = expanded, id = entry.id, title = expanded:match('[^/\\]+$') or expanded}
end

local function find_entry(id)
    for index, entry in ipairs(mp.get_property_native('playlist') or {}) do
        if entry.id == id then return index - 1 end
    end
end

local function recycle(request)
    if active then return end
    clear_confirmation(false)
    local current = selected_file()
    if not current or current.id ~= request.id or current.path ~= request.path then
        notify('播放项目已变化，已取消删除')
        return
    end
    active = request
    notify('正在移至回收站：%s', request.title)
    local args
    if package.config:sub(1, 1) == '\\' then
        -- Filenames enter the subprocess as base64 data, never PowerShell code.
        local code = "$ErrorActionPreference='Stop'; try { Add-Type -AssemblyName Microsoft.VisualBasic; "
            .. "$p=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('" .. base64(request.path) .. "')); "
            .. "if(([IO.DriveInfo]::new([IO.Path]::GetPathRoot($p))).DriveType -ne 'Fixed'){throw 'This location has no supported local recycle bin'}; "
            .. "[Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($p,'OnlyErrorDialogs','SendToRecycleBin','ThrowException'); "
            .. "if([IO.File]::Exists($p)){throw 'The file is still present'}; exit 0 "
            .. "} catch { [Console]::Error.WriteLine($_.Exception.Message); exit 1 }"
        args = {'powershell.exe', '-NoLogo', '-NoProfile', '-NonInteractive', '-Command', code}
    else
        args = {'gio', 'trash', '--', request.path}
    end
    local ok, error_text = pcall(mp.command_native_async, {
        name = 'subprocess', playback_only = false, capture_stdout = true,
        capture_stderr = true, args = args,
    }, function(success, result, err)
        if active ~= request then return end
        active = nil
        if not success or not result or result.status ~= 0 then
            local reason = result and result.stderr or err
            reason = tostring(reason or ''):gsub('[\r\n]+', ' '):sub(1, 300)
            mp.msg.warn('Recycle failed: ' .. reason)
            notify('未能移至回收站，播放列表保持不变：%s', request.title)
            return
        end
        local position = find_entry(request.id)
        if position ~= nil then
            local count = mp.get_property_number('playlist-count', 0)
            if mp.get_property_number('playlist-pos', -1) == position and position == count - 1 and count > 1 then
                mp.set_property_number('playlist-pos', position - 1)
            end
            mp.commandv('playlist-remove', tostring(position))
        end
        notify('已移至回收站：%s', request.title)
    end)
    if not ok then
        active = nil
        mp.msg.warn('Unable to start recycle operation: ' .. tostring(error_text))
        notify('未能移至回收站，播放列表保持不变：%s', request.title)
    end
end

mp.register_script_message('delete-file', function(confirm_key)
    if active then notify('正在处理上一次删除，请稍候'); return end
    local request, err = selected_file()
    if not request then clear_confirmation(false); notify(err); return end
    clear_confirmation(false)
    if not confirm_key or confirm_key == '' then recycle(request); return end
    if confirm_key:upper() == 'ESC' then notify('确认按键不能使用 Esc'); return end
    serial = serial + 1
    local expected = serial
    pending = request
    mp.add_forced_key_binding(confirm_key, bindings[1], function()
        if pending == request and expected == serial then recycle(request) end
    end)
    mp.add_forced_key_binding('ESC', bindings[2], function()
        clear_confirmation(false)
        notify('已取消删除')
    end)
    confirm_timer = mp.add_timeout(10, function()
        if pending == request and expected == serial then clear_confirmation(true) end
    end)
    mp.osd_message(i18n.t('移至回收站：%s\n按 %s 确认 · Esc 取消', request.title, confirm_key), 10)
end)

mp.register_event('start-file', function() clear_confirmation(false) end)
mp.register_event('end-file', function() clear_confirmation(false) end)
mp.register_event('shutdown', function() clear_confirmation(false) end)
