-- Task-owned workspace and non-replacing publication of synchronized subtitles.
local utils = require 'mp.utils'
local ffi = require 'ffi'
local M = {}
local windows = ffi.os == 'Windows'
local counter = 0
if windows then
    ffi.cdef[[
        int __stdcall UperficSync_MultiByteToWideChar(unsigned int, unsigned long, const char *, int, wchar_t *, int) __asm__("MultiByteToWideChar");
        int __stdcall UperficSync_CreateDirectoryW(const wchar_t *, void *) __asm__("CreateDirectoryW");
        int __stdcall UperficSync_RemoveDirectoryW(const wchar_t *) __asm__("RemoveDirectoryW");
        int __stdcall UperficSync_MoveFileExW(const wchar_t *, const wchar_t *, unsigned long) __asm__("MoveFileExW");
        unsigned long __stdcall UperficSync_GetLastError(void) __asm__("GetLastError");
    ]]
else
    ffi.cdef[[int mkdir(const char *, unsigned int); int rmdir(const char *); int link(const char *, const char *);]]
end

local function wide(value)
    local size = ffi.C.UperficSync_MultiByteToWideChar(65001, 8, value, -1, nil, 0)
    if size <= 0 then return nil end
    local result = ffi.new('wchar_t[?]', size)
    if ffi.C.UperficSync_MultiByteToWideChar(65001, 8, value, -1, result, size) <= 0 then return nil end
    return result
end

function M.create()
    local root = os.getenv('TEMP') or os.getenv('TMPDIR') or '/tmp'
    for _ = 1, 100 do
        counter = counter + 1
        local path = utils.join_path(root, 'mpv-autosubsync-' .. utils.getpid() .. '-' .. os.time() .. '-' .. counter)
        local ok
        if windows then
            local target = wide(path)
            ok = target and ffi.C.UperficSync_CreateDirectoryW(target, nil) ~= 0
        else
            ok = ffi.C.mkdir(path, 448) == 0 -- mode 0700
        end
        if ok then return {path = path, files = {}} end
    end
    return nil, 'Could not create a private subtitle workspace'
end

function M.file(workspace, name)
    local path = utils.join_path(workspace.path, name)
    workspace.files[path] = true
    return path
end

function M.cleanup(workspace)
    if not workspace then return end
    for path in pairs(workspace.files) do os.remove(path) end
    if windows then
        local path = wide(workspace.path)
        if path then ffi.C.UperficSync_RemoveDirectoryW(path) end
    else
        ffi.C.rmdir(workspace.path)
    end
end

function M.publish(source, desired)
    local stem, extension = desired:match('^(.*)(%.[^./\\]+)$')
    if not stem then return nil, 'Invalid subtitle output name' end
    for index = 1, 1000 do
        local target = index == 1 and desired or stem .. '_' .. index .. extension
        if windows then
            local from, to = wide(source), wide(target)
            -- No REPLACE_EXISTING: a pre-existing user file is never overwritten.
            -- COPY_ALLOWED also handles TEMP and the media living on different drives.
            if from and to and ffi.C.UperficSync_MoveFileExW(from, to, 10) ~= 0 then return target end
            local code = tonumber(ffi.C.UperficSync_GetLastError())
            if code ~= 80 and code ~= 183 then return nil, 'Windows error ' .. code end
        else
            if ffi.C.link(source, target) == 0 then os.remove(source); return target end
            if not utils.file_info(target) then return nil, 'Could not save synchronized subtitle' end
        end
    end
    return nil, 'Too many existing synchronized subtitle files'
end

return M
