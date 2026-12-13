-- Small synchronous transactions for player-owned settings and history.
-- LockFileEx is non-blocking and the OS releases the lock on process exit.
-- Never remove the destination before replacement; failed writes keep it intact.
-- Several UI modules can load this file in one script's Lua state.
if package.loaded['uperfic.persistence.v1'] then return package.loaded['uperfic.persistence.v1'] end
local M = {}
local utils = require 'mp.utils'
local ffi_ok, ffi = pcall(require, 'ffi')
local is_windows = ffi_ok and ffi.os == 'Windows'
local available, unavailable
local serial = 0
local default_lock_root = require('mp').command_native({'expand-path', '~~/state/locks'})
local lock_root = default_lock_root
local MAX_BYTES = 128 * 1024 * 1024

-- All cooperating writers share state/locks; bootstrap sets this before any
-- other script performs a durable update.
function M.set_lock_root(dir)
    lock_root = type(dir) == 'string' and dir:gsub('[/\\]+$', '') or nil
end

local function lock_path(path)
    if not lock_root then return path .. '.uperfic.lock' end
    local name = path:match('([^/\\]+)$') or 'persistence'
    return lock_root .. '/' .. name .. '.lock'
end
if ffi_ok and ffi.os == 'Windows' then
    available, unavailable = pcall(ffi.cdef, [[
        typedef struct {
            uintptr_t Internal;
            uintptr_t InternalHigh;
            unsigned long Offset;
            unsigned long OffsetHigh;
            void *hEvent;
        } UperficPersistenceOverlapped;
        int __stdcall UperficPersist_MultiByteToWideChar(unsigned int, unsigned long,
            const char *, int, wchar_t *, int) __asm__("MultiByteToWideChar");
        void *__stdcall UperficPersist_CreateFileW(const wchar_t *, unsigned long, unsigned long,
            void *, unsigned long, unsigned long, void *) __asm__("CreateFileW");
        int __stdcall UperficPersist_ReadFile(void *, void *, unsigned long, unsigned long *, void *) __asm__("ReadFile");
        int __stdcall UperficPersist_WriteFile(void *, const void *, unsigned long, unsigned long *, void *) __asm__("WriteFile");
        int __stdcall UperficPersist_FlushFileBuffers(void *) __asm__("FlushFileBuffers");
        int __stdcall UperficPersist_CloseHandle(void *) __asm__("CloseHandle");
        int __stdcall UperficPersist_LockFileEx(void *, unsigned long, unsigned long,
            unsigned long, unsigned long, UperficPersistenceOverlapped *) __asm__("LockFileEx");
        int __stdcall UperficPersist_UnlockFileEx(void *, unsigned long, unsigned long,
            unsigned long, UperficPersistenceOverlapped *) __asm__("UnlockFileEx");
        int __stdcall UperficPersist_MoveFileExW(const wchar_t *, const wchar_t *, unsigned long) __asm__("MoveFileExW");
        int __stdcall UperficPersist_DeleteFileW(const wchar_t *) __asm__("DeleteFileW");
        unsigned long __stdcall UperficPersist_GetLastError(void) __asm__("GetLastError");
        unsigned long __stdcall UperficPersist_GetCurrentProcessId(void) __asm__("GetCurrentProcessId");
    ]])
end

local function error_text(operation, code)
    return operation .. ' failed (Windows error ' .. tostring(code) .. ')'
end

local function wide(path)
    if type(path) ~= 'string' or path == '' or path:find('\0', 1, true) then
        return nil, 'Invalid persistence path'
    end
    local length = ffi.C.UperficPersist_MultiByteToWideChar(65001, 8, path, -1, nil, 0)
    if length == 0 then return nil, 'Persistence path is not valid UTF-8' end
    local value = ffi.new('wchar_t[?]', length)
    if ffi.C.UperficPersist_MultiByteToWideChar(65001, 8, path, -1, value, length) == 0 then
        return nil, 'Could not convert persistence path'
    end
    return value
end

local function ready()
    if available then return true end
    return nil, 'Reliable persistence is unavailable: ' .. tostring(unavailable or 'Windows LuaJIT FFI required'), 'unsupported'
end

local function valid_handle(handle)
    return handle ~= nil and handle ~= ffi.cast('void *', -1)
end

function M.read(path, limit)
    if limit ~= nil and (type(limit) ~= 'number' or limit ~= limit or limit < 1 or limit > MAX_BYTES) then
        return nil, 'Invalid persistence read limit', 'limit'
    end
    local supported, err, code = ready()
    if not supported then return nil, err, code end
    local target, conversion_error = wide(path)
    if not target then return nil, conversion_error, 'path' end
    local handle = ffi.C.UperficPersist_CreateFileW(target, 0x80000000, 7, nil, 3, 0x80, nil)
    if not valid_handle(handle) then
        local failure = tonumber(ffi.C.UperficPersist_GetLastError())
        return nil, error_text('Read open', failure), failure == 2 and 'missing' or 'read'
    end
    local buffer, received = ffi.new('uint8_t[65536]'), ffi.new('unsigned long[1]')
    local chunks, size = {}, 0
    local failure
    while true do
        if ffi.C.UperficPersist_ReadFile(handle, buffer, 65536, received, nil) == 0 then
            failure = error_text('Read', tonumber(ffi.C.UperficPersist_GetLastError()))
            break
        end
        local count = tonumber(received[0])
        if count == 0 then break end
        size = size + count
        if size > (limit or MAX_BYTES) then failure = limit and 'Persistence file exceeds the requested read limit' or 'Persistence file exceeds the 128 MiB safety limit'; break end
        chunks[#chunks + 1] = ffi.string(buffer, count)
    end
    local closed = ffi.C.UperficPersist_CloseHandle(handle)
    if failure then return nil, failure, 'read' end
    if closed == 0 then return nil, error_text('Read close', tonumber(ffi.C.UperficPersist_GetLastError())), 'close' end
    return table.concat(chunks)
end

local function reserve(path)
    local directory = path:match('^(.*[/\\])') or ''
    for _ = 1, 32 do
        serial = serial + 1
        local temporary = directory .. '.mpv-persist-' .. tostring(tonumber(ffi.C.UperficPersist_GetCurrentProcessId()))
            .. '-' .. tostring(serial) .. '.tmp'
        local target = wide(temporary)
        if not target then return nil, nil, nil, 'Invalid temporary persistence path' end
        local handle = ffi.C.UperficPersist_CreateFileW(target, 0x40000000, 0, nil, 1, 0x80, nil)
        if valid_handle(handle) then return handle, target, temporary end
        local failure = tonumber(ffi.C.UperficPersist_GetLastError())
        if failure ~= 80 and failure ~= 183 then return nil, nil, nil, error_text('Temporary open', failure) end
    end
    return nil, nil, nil, 'Could not reserve persistence output'
end

local function replace(path, bytes, expected, missing)
    if type(bytes) ~= 'string' then return nil, 'Persistence update must return bytes', 'transform' end
    if #bytes > MAX_BYTES then return nil, 'Persistence output exceeds the 128 MiB safety limit', 'write' end
    if bytes == expected and not missing then return true end
    local target, conversion_error = wide(path)
    if not target then return nil, conversion_error, 'path' end
    local handle, temporary, _, open_error = reserve(path)
    if not handle then return nil, open_error, 'write' end
    local failure, failure_code
    local offset, written = 0, ffi.new('unsigned long[1]')
    while offset < #bytes do
        local count = math.min(65536, #bytes - offset)
        if ffi.C.UperficPersist_WriteFile(handle, bytes:sub(offset + 1, offset + count), count, written, nil) == 0 then
            failure = error_text('Write', tonumber(ffi.C.UperficPersist_GetLastError())); break
        end
        local completed = tonumber(written[0])
        if completed <= 0 or completed > count then failure = 'Persistence write made no valid progress'; break end
        offset = offset + completed
    end
    if not failure and ffi.C.UperficPersist_FlushFileBuffers(handle) == 0 then
        failure = error_text('Flush', tonumber(ffi.C.UperficPersist_GetLastError()))
    end
    if ffi.C.UperficPersist_CloseHandle(handle) == 0 and not failure then
        failure = error_text('Write close', tonumber(ffi.C.UperficPersist_GetLastError()))
    end
    -- Check for a non-cooperating writer as well as cooperating locked writers.
    if not failure then
        local current, read_error, read_code = M.read(path)
        if current ~= expected or (current == nil and not (missing and read_code == 'missing')) then
            failure = read_error or 'Persistence file changed during the transaction'
            failure_code = 'conflict'
        end
    end
    if not failure and ffi.C.UperficPersist_MoveFileExW(temporary, target, 9) == 0 then
        failure = error_text('Atomic replace', tonumber(ffi.C.UperficPersist_GetLastError()))
        failure_code = 'replace'
    end
    if failure then ffi.C.UperficPersist_DeleteFileW(temporary); return nil, failure, failure_code or 'write' end
    return true
end

function M.update(path, transform)
    local supported, err, code = ready()
    if not supported then return nil, err, code end
    if type(transform) ~= 'function' then return nil, 'Persistence update requires a callback', 'transform' end
    local lock_file, conversion_error = wide(type(path) == 'string' and lock_path(path) or nil)
    if not lock_file then return nil, conversion_error, 'path' end
    local lock = ffi.C.UperficPersist_CreateFileW(lock_file, 0xC0000000, 3, nil, 4, 0x80, nil)
    if not valid_handle(lock) then return nil, error_text('Lock open', tonumber(ffi.C.UperficPersist_GetLastError())), 'lock' end
    local overlapped = ffi.new('UperficPersistenceOverlapped[1]')
    if ffi.C.UperficPersist_LockFileEx(lock, 3, 0, 1, 0, overlapped) == 0 then
        local failure = tonumber(ffi.C.UperficPersist_GetLastError())
        ffi.C.UperficPersist_CloseHandle(lock)
        return nil, error_text('Persistence lock', failure), failure == 33 and 'busy' or 'lock'
    end
    local ok, result, result_error, result_code = pcall(function()
        local previous, read_error, read_code = M.read(path)
        if previous == nil and read_code ~= 'missing' then return nil, read_error, read_code end
        local bytes, transform_error = transform(previous, read_code == 'missing')
        if type(bytes) ~= 'string' then return nil, transform_error or 'Persistence update was cancelled', 'transform' end
        return replace(path, bytes, previous, read_code == 'missing')
    end)
    local unlocked = ffi.C.UperficPersist_UnlockFileEx(lock, 0, 1, 0, overlapped)
    local unlock_error = unlocked == 0 and tonumber(ffi.C.UperficPersist_GetLastError()) or nil
    local closed = ffi.C.UperficPersist_CloseHandle(lock)
    if not ok then return nil, tostring(result), 'transform' end
    if not result then return nil, result_error, result_code end
    -- Replacement is already committed. Cleanup errors must not make callers
    -- report a failed save or leave their in-memory settings at the old value.
    if unlocked == 0 then return true, error_text('Unlock after commit', unlock_error), 'committed-cleanup' end
    if closed == 0 then return true, error_text('Lock close after commit', tonumber(ffi.C.UperficPersist_GetLastError())), 'committed-cleanup' end
    return true
end

function M.atomic_write(path, bytes)
    return M.update(path, function() return bytes end)
end

-- Merge only this user action's keys against the latest file, preserving other
-- instances' changes, comments, unknown keys, and every existing line ending.
function M.update_options(path, changes)
    if type(changes) ~= 'table' then return nil, 'Options update requires a table', 'transform' end
    for name, value in pairs(changes) do
        if type(name) ~= 'string' or not name:match('^[%w_.-]+$')
            or type(value) ~= 'string' or value:find('[%z\r\n]') then
            return nil, 'Invalid option update', 'transform'
        end
    end
    return M.update(path, function(previous, missing)
        if missing then return nil, 'The settings file is missing' end
        if previous:find('%z') then return nil, 'The settings file contains NUL bytes' end
        local found, output, position = {}, {}, 1
        while position <= #previous do
            local start, finish = previous:find('[\r\n]', position)
            local line, ending
            if start then
                line, ending = previous:sub(position, start - 1), previous:sub(start, finish)
                if ending == '\r' and previous:sub(finish + 1, finish + 1) == '\n' then
                    finish, ending = finish + 1, '\r\n'
                end
                position = finish + 1
            else line, ending, position = previous:sub(position), '', #previous + 1 end
            local prefix, key, spacing = line:match('^([ \t]*)([%w_.-]+)([ \t]*)=')
            if key and changes[key] ~= nil then
                line = prefix .. key .. spacing .. '=' .. changes[key]
                found[key] = true
            end
            output[#output + 1] = line .. ending
        end
        local newline = previous:find('\r\n', 1, true) and '\r\n' or '\n'
        local result, keys = table.concat(output), {}
        for key in pairs(changes) do if not found[key] then keys[#keys + 1] = key end end
        table.sort(keys)
        for _, key in ipairs(keys) do
            if result ~= '' and not result:match('[\r\n]$') then result = result .. newline end
            result = result .. key .. '=' .. changes[key] .. newline
        end
        return result
    end)
end

-- Linux/POSIX backend: flock + fsync + atomic rename. The Windows backend above
-- remains untouched for the portable package.
if ffi_ok and not is_windows then
    local posix_ok = pcall(ffi.cdef, [[
        int open(const char *pathname, int flags, int mode);
        long read(int fd, void *buf, unsigned long count);
        long write(int fd, const void *buf, unsigned long count);
        int close(int fd);
        int fsync(int fd);
        int flock(int fd, int operation);
        int rename(const char *oldpath, const char *newpath);
        int unlink(const char *pathname);
    ]])
    if posix_ok then
        local O_RDONLY, O_WRONLY, O_RDWR, O_CREAT, O_EXCL = 0, 1, 2, 0x40, 0x80
        local LOCK_EX, LOCK_NB, LOCK_UN = 2, 4, 8
        local function posix_error(operation, code)
            return operation .. ' failed (errno ' .. tostring(code) .. ')'
        end
        local function read_all(path, limit)
            if type(path) ~= 'string' or path == '' or path:find('\0', 1, true) then
                return nil, 'Invalid persistence path', 'path'
            end
            local fd = ffi.C.open(path, O_RDONLY, 0)
            if fd < 0 then
                local failure = ffi.errno()
                return nil, posix_error('Read open', failure), failure == 2 and 'missing' or 'read'
            end
            local buffer, chunks, size = ffi.new('uint8_t[65536]'), {}, 0
            local failure
            while true do
                local count = tonumber(ffi.C.read(fd, buffer, 65536))
                if count < 0 then
                    failure = posix_error('Read', ffi.errno()); break
                end
                if count == 0 then break end
                size = size + count
                if size > (limit or MAX_BYTES) then
                    failure = limit and 'Persistence file exceeds the requested read limit'
                        or 'Persistence file exceeds the 128 MiB safety limit'
                    break
                end
                chunks[#chunks + 1] = ffi.string(buffer, count)
            end
            ffi.C.close(fd)
            if failure then return nil, failure, 'read' end
            return table.concat(chunks)
        end
        local function lock_for(path)
            local fd = ffi.C.open(lock_path(path), O_RDWR + O_CREAT, 384)
            if fd < 0 then return nil, posix_error('Lock open', ffi.errno()), 'lock' end
            if ffi.C.flock(fd, LOCK_EX + LOCK_NB) ~= 0 then
                local failure = ffi.errno()
                ffi.C.close(fd)
                return nil, posix_error('Persistence lock', failure), failure == 11 and 'busy' or 'lock'
            end
            return fd
        end
        function M.read(path, limit)
            if limit ~= nil and (type(limit) ~= 'number' or limit ~= limit or limit < 1 or limit > MAX_BYTES) then
                return nil, 'Invalid persistence read limit', 'limit'
            end
            return read_all(path, limit)
        end
        function M.update(path, transform)
            if type(transform) ~= 'function' then return nil, 'Persistence update requires a callback', 'transform' end
            if type(path) ~= 'string' or path == '' or path:find('\0', 1, true) then
                return nil, 'Invalid persistence path', 'path'
            end
            local lock, lock_error, lock_code = lock_for(path)
            if not lock then return nil, lock_error, lock_code end
            local ok, result, result_error, result_code = pcall(function()
                local previous, read_error, read_code = read_all(path)
                if previous == nil and read_code ~= 'missing' then return nil, read_error, read_code end
                local bytes, transform_error = transform(previous, read_code == 'missing')
                if type(bytes) ~= 'string' then
                    return nil, transform_error or 'Persistence update was cancelled', 'transform'
                end
                if #bytes > MAX_BYTES then
                    return nil, 'Persistence output exceeds the 128 MiB safety limit', 'write'
                end
                if previous ~= nil and bytes == previous then return true end
                serial = serial + 1
                local temporary = (path:match('^(.*/)') or '')
                    .. '.mpv-persist-' .. tostring(utils.getpid()) .. '-' .. tostring(serial) .. '.tmp'
                local output = ffi.C.open(temporary, O_WRONLY + O_CREAT + O_EXCL, 384)
                if output < 0 then
                    return nil, posix_error('Temporary open', ffi.errno()), 'write'
                end
                local failure, offset = nil, 0
                while offset < #bytes do
                    local count = math.min(65536, #bytes - offset)
                    local written = tonumber(ffi.C.write(output, bytes:sub(offset + 1, offset + count), count))
                    if written <= 0 then
                        failure = posix_error('Write', ffi.errno()); break
                    end
                    offset = offset + written
                end
                if not failure and ffi.C.fsync(output) ~= 0 then
                    failure = posix_error('Flush', ffi.errno())
                end
                if ffi.C.close(output) ~= 0 and not failure then
                    failure = posix_error('Write close', ffi.errno())
                end
                if not failure then
                    local current, current_error, current_code = read_all(path)
                    if current ~= previous or (current == nil and not (previous == nil and current_code == 'missing')) then
                        failure, result_code = current_error or 'Persistence file changed during the transaction', 'conflict'
                    end
                end
                if not failure and ffi.C.rename(temporary, path) ~= 0 then
                    failure, result_code = posix_error('Atomic replace', ffi.errno()), 'replace'
                end
                if failure then
                    ffi.C.unlink(temporary)
                    return nil, failure, result_code or 'write'
                end
                return true
            end)
            ffi.C.flock(lock, LOCK_UN)
            ffi.C.close(lock)
            if not ok then return nil, tostring(result), 'transform' end
            return result, result_error, result_code
        end
    end
end

package.loaded['uperfic.persistence.v1'] = M
return M
