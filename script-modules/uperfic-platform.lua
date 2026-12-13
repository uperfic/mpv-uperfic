-- 平台契约：一套配置同时跑 Linux / Windows 时，所有「平台差异」都从这里取。
--
-- 设计约束：
--   * 只做探测与薄封装，不持有业务状态；任何脚本都可以 dofile 一次（package.loaded 缓存）。
--   * 外部命令解析顺序统一为「显式配置 > ~~/bin/<name> > PATH」，见 M.find()。
--   * 不依赖 shell 完成目录创建/探测（os.execute 只在 ffi 不可用时兜底），便于在
--     Windows 上没有 sh/sed/mkdir 也能工作。
--   * UPERFIC_PLATFORM 环境变量可强制覆盖探测结果，用于在 Linux 上验证 Windows 分支。
if package.loaded['uperfic.platform.v1'] then return package.loaded['uperfic.platform.v1'] end

local mp = require 'mp'
local M = {}

local ffi_ok, ffi = pcall(require, 'ffi')
local utils_ok, utils = pcall(require, 'mp.utils')

-- ── 平台识别 ────────────────────────────────────────────────────────────────
local function detect_platform()
    local forced = os.getenv('UPERFIC_PLATFORM')
    if forced and forced ~= '' then return forced:lower() end
    local ok, value = pcall(mp.get_property, 'platform')
    if ok and type(value) == 'string' and value ~= '' then return value end
    -- mpv 太旧没有 platform 属性时按路径分隔符兜底
    return package.config:sub(1, 1) == '\\' and 'windows' or 'linux'
end

M.name = detect_platform()
M.is_windows = M.name == 'windows'
M.is_linux = M.name == 'linux'
M.is_macos = M.name == 'darwin' or M.name == 'macos'
M.is_posix = not M.is_windows

-- 路径分隔符（拼路径用）与选项列表分隔符（glsl-shaders、sub-file-paths 等）
M.sep = M.is_windows and '\\' or '/'
M.path_list_sep = M.is_windows and ';' or ':'

-- ── 路径 ───────────────────────────────────────────────────────────────────
function M.expand(path)
    if type(path) ~= 'string' or path == '' then return path end
    return mp.command_native({ 'expand-path', path })
end

function M.bin_dir()
    return (M.expand('~~/bin')):gsub('[/\\]+$', '')
end

function M.join(...)
    local parts = { ... }
    local out = ''
    for _, part in ipairs(parts) do
        if type(part) == 'string' and part ~= '' then
            if out == '' then
                out = part
            else
                out = out:gsub('[/\\]+$', '') .. M.sep .. part:gsub('^[/\\]+', '')
            end
        end
    end
    return out
end

function M.is_absolute(path)
    if type(path) ~= 'string' or path == '' then return false end
    if M.is_windows then
        return path:match('^%a:[/\\]') ~= nil or path:match('^\\\\') ~= nil
    end
    return path:sub(1, 1) == '/'
end

function M.tmpdir()
    if M.is_windows then
        return os.getenv('TEMP') or os.getenv('TMP') or (os.getenv('USERPROFILE') or 'C:') .. '\\AppData\\Local\\Temp'
    end
    local dir = os.getenv('TMPDIR')
    if dir and dir ~= '' then return (dir:gsub('/+$', '')) end
    return '/tmp'
end

function M.home()
    if M.is_windows then
        local profile = os.getenv('USERPROFILE')
        if profile and profile ~= '' then return profile end
        local drive, rest = os.getenv('HOMEDRIVE'), os.getenv('HOMEPATH')
        if drive and rest then return drive .. rest end
        return nil
    end
    local home = os.getenv('HOME')
    if home and home ~= '' then return home end
    return nil
end

-- ── 文件系统（不依赖 shell）─────────────────────────────────────────────────
local fs = {}
if ffi_ok then
    if M.is_windows then
        pcall(ffi.cdef, [[
            typedef struct { uintptr_t Internal; uintptr_t InternalHigh; unsigned long Offset;
                unsigned long OffsetHigh; void *hEvent; } UperficPlatformOverlapped;
            int __stdcall UperficPlatform_MultiByteToWideChar(unsigned int, unsigned long,
                const char *, int, wchar_t *, int) __asm__("MultiByteToWideChar");
            int __stdcall UperficPlatform_CreateDirectoryW(const wchar_t *, void *) __asm__("CreateDirectoryW");
            unsigned long __stdcall UperficPlatform_GetLastError(void) __asm__("GetLastError");
        ]])
        local ERROR_ALREADY_EXISTS = 183
        local function wide(path)
            local len = ffi.C.UperficPlatform_MultiByteToWideChar(65001, 0, path, -1, nil, 0)
            if len <= 0 then return nil end
            local buf = ffi.new('wchar_t[?]', len)
            if ffi.C.UperficPlatform_MultiByteToWideChar(65001, 0, path, -1, buf, len) <= 0 then return nil end
            return buf
        end
        fs.mkdir = function(path)
            local w = wide(path)
            if not w then return false, 'convert failed' end
            if ffi.C.UperficPlatform_CreateDirectoryW(w, nil) ~= 0 then return true end
            if ffi.C.UperficPlatform_GetLastError() == ERROR_ALREADY_EXISTS then return true end
            return false
        end
    else
        pcall(ffi.cdef, [[ int mkdir(const char *path, unsigned int mode); ]])
        fs.mkdir = function(path)
            if ffi.C.mkdir(path, 0x1FF) == 0 then return true end
            return true -- EEXIST 也算成功；其它错误由后续写入暴露
        end
    end
else
    fs.mkdir = function() return false, 'ffi unavailable' end
end

-- 逐级创建目录；已存在视为成功。返回 true / nil, err。
function M.mkdir_p(dir)
    if type(dir) ~= 'string' or dir == '' then return nil, 'empty path' end
    dir = dir:gsub('[/\\]+$', '')
    if dir == '' then return true end

    local accum, rest
    if M.is_windows then
        if dir:match('^\\\\') then
            -- UNC 路径整体交给系统，不逐级猜
            local ok = fs.mkdir(dir)
            return ok or nil, ok and nil or ('mkdir failed: ' .. dir)
        end
        local drive = dir:match('^(%a:)')
        if not drive then return nil, 'relative path: ' .. dir end
        accum, rest = drive .. M.sep, dir:sub(#drive + 1)
    else
        accum = dir:sub(1, 1) == '/' and '/' or ''
        rest = dir:sub(#accum + 1)
    end

    for part in rest:gmatch('[^/\\]+') do
        if accum == '' or accum:sub(-1) == M.sep then
            accum = accum .. part
        else
            accum = accum .. M.sep .. part
        end
        local ok = fs.mkdir(accum)
        if not ok and not ffi_ok then
            -- 兜底：系统自带命令（两边都能建多级）
            if M.is_windows then
                os.execute('mkdir "' .. accum .. '" >nul 2>nul')
            else
                os.execute("mkdir -p '" .. accum:gsub("'", "'\\''") .. "'")
            end
        end
    end
    return true
end

function M.exists(path)
    if type(path) ~= 'string' or path == '' then return false end
    if utils_ok then
        local ok, info = pcall(utils.file_info, path)
        if ok then return info ~= nil end
    end
    local f = io.open(path, 'rb')
    if f then f:close(); return true end
    return false
end

-- ── 外部命令 ───────────────────────────────────────────────────────────────
-- 不经过 shell 解析可执行文件：POSIX 用 access(X_OK)，Windows 按 PATHEXT 逐个试。
local which_cache = {}

if ffi_ok and not M.is_windows then
    pcall(ffi.cdef, [[ int access(const char *path, int mode); ]])
end

local X_OK = 1
local function is_executable(path)
    if M.is_windows then return M.exists(path) end
    if ffi_ok then
        local ok, rc = pcall(ffi.C.access, path, X_OK)
        if ok then return rc == 0 end
    end
    return M.exists(path)
end

local function path_entries()
    local raw = os.getenv('PATH') or ''
    local out = {}
    local sep_pattern = M.is_windows and '[^;]+' or '[^:]+'
    for entry in raw:gmatch(sep_pattern) do
        entry = entry:gsub('^"(.*)"$', '%1')
        if entry ~= '' then out[#out + 1] = (entry:gsub('[/\\]+$', '')) end
    end
    return out
end

function M.which(cmd)
    if type(cmd) ~= 'string' or cmd == '' then return nil end
    local cached = which_cache[cmd]
    if cached ~= nil then return cached or nil end

    local exts = { '' }
    if M.is_windows and not cmd:lower():match('%.%a+$') then
        exts = { '.exe', '.cmd', '.bat', '.com' }
    else
        exts = { '' }
    end

    local found
    for _, dir in ipairs(path_entries()) do
        for _, ext in ipairs(exts) do
            local candidate = (dir == '' and '' or dir .. M.sep) .. cmd .. ext
            if is_executable(candidate) then found = candidate break end
        end
        if found then break end
    end
    which_cache[cmd] = found or false
    return found
end

function M.exe(name)
    if type(name) ~= 'string' or name == '' then return name end
    if M.is_windows and not name:lower():match('%.exe$') then return name .. '.exe' end
    return name
end

-- 「显式配置 > ~~/bin/<exe> > PATH」统一解析入口。
function M.find(name, explicit)
    if type(explicit) == 'string' and explicit ~= '' then
        if M.is_absolute(explicit) then
            if is_executable(explicit) then return explicit end
        else
            local hit = M.which(explicit)
            if hit then return hit end
        end
    end
    local bundled = M.join(M.bin_dir(), M.exe(name))
    if is_executable(bundled) then return bundled end
    return M.which(M.exe(name)) or M.which(name)
end

-- ── 平台能力 ───────────────────────────────────────────────────────────────
-- fontconfig 只能靠尝试验证：Windows 版 mpv 有的带、有的不带。
local function has_fontconfig()
    -- Linux 上 fontconfig 是既有默认（subtitles.conf 明确写死过），无需试探，
    -- 试探会临时改一次全局选项，属于多余副作用。
    if M.is_linux then return true end
    local ok, current = pcall(mp.get_property, 'sub-font-provider')
    if not ok then return false end
    local ok2, err = pcall(mp.set_property, 'sub-font-provider', 'fontconfig')
    if ok2 then
        pcall(mp.set_property, 'sub-font-provider', current or 'auto')
        return true
    end
    return false, err
end

M.caps = {
    fontconfig = false,
    symlink = not M.is_windows,
    kde = false,
    wayland = false,
    named_pipe = M.is_windows,
    python = nil, -- 惰性探测，见 M.has_python()
}
M.caps.fontconfig = has_fontconfig()
if M.is_linux then
    M.caps.kde = (os.getenv('KDE_FULL_SESSION') ~= nil)
        or (os.getenv('XDG_CURRENT_DESKTOP') or ''):lower():find('kde', 1, true) ~= nil
    M.caps.wayland = (os.getenv('WAYLAND_DISPLAY') or '') ~= ''
end

function M.has_python()
    if M.caps.python == nil then
        M.caps.python = (M.which(M.exe('python')) ~= nil)
            or (M.which(M.exe('python3')) ~= nil)
            or (M.which(M.exe('py')) ~= nil)
    end
    return M.caps.python
end

function M.python()
    if not M.has_python() then return nil end
    return M.which(M.exe('python')) or M.which(M.exe('python3')) or M.which(M.exe('py'))
end

-- 在线媒体（online-media/）的 Python 运行时。
-- POSIX 用仓库自带的 sh 启动器（设置 PYTHONPATH 指向 linux-pkgs），
-- Windows 上没有 sh，也无需该启动器：直接用 PATH 里的 python.exe，
-- 依赖由用户 pip 安装；缺失时后续调用会失败，由调用方给出提示。
function M.python_runtime(launcher)
    launcher = launcher or M.expand('~~/online-media/runtime/python3')
    if not M.is_windows and M.exists(launcher) then return launcher end
    return M.python() or (M.is_windows and M.exe('python') or launcher)
end

-- 默认 IPC 地址：Windows 用命名管道，POSIX 用 unix socket。
function M.ipc_default()
    if M.is_windows then return '\\\\.\\pipe\\mpvsocket' end
    return M.join(M.tmpdir(), 'mpvsocket')
end

-- 在文件管理器里显示路径（uosc「打开所在目录」等）。
function M.reveal(path)
    if type(path) ~= 'string' or path == '' then return false end
    local args
    if M.is_windows then
        args = { 'explorer.exe', '/select,', path }
    elseif M.is_macos then
        args = { 'open', '-R', path }
    else
        args = { 'xdg-open', (path:gsub('[/\\][^/\\]*$', '')) }
    end
    local res = mp.command_native({ name = 'subprocess', args = args, playback_only = false })
    return type(res) == 'table' and res.status == 0
end

-- 轻量指纹（缓存键用，不做安全用途）：djb2，稳定且跨平台一致。
function M.hash(text)
    local h = 5381
    for i = 1, #text do
        h = (h * 33 + text:byte(i)) % 4294967296
    end
    return string.format('%08x', h)
end

function M.publish()
    mp.set_property_native('user-data/uperfic/platform', M.name)
    for key, value in pairs(M.caps) do
        if value ~= nil then
            mp.set_property_native('user-data/uperfic/caps/' .. key, value and 'yes' or 'no')
        end
    end
end

package.loaded['uperfic.platform.v1'] = M
return M
