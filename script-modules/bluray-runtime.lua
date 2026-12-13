-- Locate and inject a JVM + libbluray BD-J classpath for the current mpv
-- process. libbluray reads both variables when the disc is opened, so this
-- module must run before the first on_load hook (disc-menu does that).
--
-- Search order: explicit config > environment > portable bundle > system.
-- Wayland does not need an AWT window: mpv 0.42 renders BD-J through the ARGB
-- overlay callback, but libbluray still needs a JVM and the matching J2SE jar.

local mp = require 'mp'
local utils = require 'mp.utils'

local M = {}
local IS_WINDOWS = package.config:sub(1, 1) == '\\'
local PATH_SEPARATOR = IS_WINDOWS and ';' or ':'

local function expand(path)
    if not path or path == '' then return nil end
    local ok, result = pcall(function()
        return mp.command_native({'expand-path', path})
    end)
    return ok and result or nil
end

local function file_info(path)
    if not path or path == '' then return nil end
    local ok, info = pcall(utils.file_info, path)
    return ok and info or nil
end

local function is_file(path)
    local info = file_info(path)
    return info ~= nil and info.is_file == true
end

local function is_dir(path)
    local info = file_info(path)
    return info ~= nil and info.is_dir == true
end

local function join(a, b)
    return utils.join_path(a, b)
end

local function entry_name(entry)
    if type(entry) == 'string' then return entry end
    if type(entry) == 'table' then return entry.name end
end

local function list_dir(path)
    local ok, entries = pcall(utils.readdir, path)
    if not ok or type(entries) ~= 'table' then return {} end
    return entries
end

local function add_unique(list, seen, value)
    if value and value ~= '' and not seen[value] then
        seen[value] = true
        list[#list + 1] = value
    end
end

local function split_list(value)
    local result = {}
    for part in tostring(value or ''):gmatch('[^' .. PATH_SEPARATOR .. ']+') do
        if part ~= '' then result[#result + 1] = part end
    end
    return result
end

local function version_gt(a, b)
    local a1, a2, a3 = tostring(a):match('^(%d+)%.(%d+)%.(%d+)')
    local b1, b2, b3 = tostring(b):match('^(%d+)%.(%d+)%.(%d+)')
    if not (a1 and b1) then return tostring(a) > tostring(b) end
    a1, a2, a3 = tonumber(a1), tonumber(a2), tonumber(a3)
    b1, b2, b3 = tonumber(b1), tonumber(b2), tonumber(b3)
    if a1 ~= b1 then return a1 > b1 end
    if a2 ~= b2 then return a2 > b2 end
    return a3 > b3
end

local function linked_libbluray_version()
    local ok_ffi, ffi = pcall(require, 'ffi')
    if not ok_ffi then return nil end
    -- bd_get_version() writes three ints; do not model it as a string.
    pcall(ffi.cdef, 'void bd_get_version(int *major, int *minor, int *micro);')
    local names = IS_WINDOWS and {'bluray', 'libbluray'} or {'bluray'}
    for _, name in ipairs(names) do
        local ok_load, lib = pcall(ffi.load, name)
        if ok_load then
            local ok_version, version = pcall(function()
                local major = ffi.new('int[1]')
                local minor = ffi.new('int[1]')
                local micro = ffi.new('int[1]')
                lib.bd_get_version(major, minor, micro)
                return string.format('%d.%d.%d', major[0], minor[0], micro[0])
            end)
            if ok_version and version then return version end
        end
    end
    return nil
end

local function jvm_in_home(home)
    if not home then return nil end
    local candidates = IS_WINDOWS and {
        'bin/server/jvm.dll',
        'jre/bin/server/jvm.dll',
    } or {
        'lib/server/libjvm.so',
        'lib/amd64/server/libjvm.so',
        'lib/server/libjvm.dylib',
        'jre/lib/amd64/server/libjvm.so',
        'jre/lib/server/libjvm.so',
    }
    for _, relative in ipairs(candidates) do
        local path = join(home, relative)
        if is_file(path) then return path end
    end
    return nil
end

local function first_java_home(candidates)
    local seen = {}
    for _, candidate in ipairs(candidates) do
        local home = expand(candidate)
        if home and not seen[home] then
            seen[home] = true
            local jvm = jvm_in_home(home)
            if jvm then return home, jvm end
        end
    end
    return nil, nil
end

local function portable_java_homes()
    return {
        '~~/../jre',
        '~~/../jre-linux',
        '~~/../runtime/jre',
        '~~/jre',
    }
end

local function system_java_homes()
    local homes = {
        '/usr/lib/jvm/default-java',
        '/usr/lib/jvm/default',
        '/etc/alternatives/java_sdk',
        '/etc/alternatives/java_sdk_openjdk',
        '/usr/lib/jvm/java-21-openjdk-amd64',
        '/usr/lib/jvm/java-17-openjdk-amd64',
        '/usr/lib/jvm/java-11-openjdk-amd64',
        '/usr/lib/jvm/java-8-openjdk-amd64',
    }
    for _, entry in ipairs(list_dir('/usr/lib/jvm')) do
        local name = entry_name(entry)
        if name and (name:match('^java%-') or name == 'default-java') then
            homes[#homes + 1] = join('/usr/lib/jvm', name)
        end
    end
    return homes
end

local function make_jar(path, version)
    local directory = path:match('^(.*)[/\\][^/\\]+$') or '.'
    local awt = join(directory, 'libbluray-awt-j2se-' .. version .. '.jar')
    return {
        path = path,
        version = version,
        awt = awt,
        has_awt = is_file(awt),
    }
end

local function jar_in_dir(directory, preferred)
    if not directory or not is_dir(directory) then return nil end
    if preferred then
        local exact = join(directory, 'libbluray-j2se-' .. preferred .. '.jar')
        if is_file(exact) then return make_jar(exact, preferred) end
    end
    local best
    for _, entry in ipairs(list_dir(directory)) do
        local name = entry_name(entry)
        local version = name and name:match(
            '^libbluray%-j2se%-(%d+%.%d+%.%d+)%.jar$')
        if version then
            local path = join(directory, name)
            if is_file(path) and (not best or version_gt(version, best.version)) then
                best = make_jar(path, version)
            end
        end
    end
    return best
end

local function jar_from_spec(spec, preferred)
    local path = expand(spec)
    if not path then return nil end
    if is_dir(path) then return jar_in_dir(path, preferred) end
    if not is_file(path) then return nil end
    local name = path:match('[^/\\]+$') or path
    local version = name:match('^libbluray%-j2se%-(%d+%.%d+%.%d+)%.jar$')
    if version then return make_jar(path, version) end
    return nil
end

local function jar_from_classpath(value, preferred)
    for _, part in ipairs(split_list(value)) do
        local jar = jar_from_spec(part, preferred)
        if jar then return jar end
    end
    return nil
end

local function jar_candidates()
    return {
        '~~/../',
        '~~/../lib',
        '~~/../libbluray/lib',
        '~~/../runtime',
        '/usr/share/java',
        '/usr/share/libbluray/lib',
        '/usr/local/share/java',
        '/usr/lib/java',
    }
end

local function find_jar(opts, preferred)
    if opts.libbluray_cp and opts.libbluray_cp ~= '' then
        local jar = jar_from_classpath(opts.libbluray_cp, preferred)
        if jar then return jar end
    end
    local env_cp = os.getenv('LIBBLURAY_CP')
    if env_cp and env_cp ~= '' then
        local jar = jar_from_classpath(env_cp, preferred)
        if jar then return jar end
    end
    local seen = {}
    for _, candidate in ipairs(jar_candidates()) do
        local directory = expand(candidate)
        if directory and not seen[directory] then
            seen[directory] = true
            local jar = jar_in_dir(directory, preferred)
            if jar then return jar end
        end
    end
    return nil
end

local function set_process_env_windows(name, value)
    local ok_ffi, ffi = pcall(require, 'ffi')
    if not ok_ffi then return false, 'LuaJIT FFI 不可用' end
    pcall(ffi.cdef, [[
        typedef unsigned long DWORD;
        typedef int BOOL;
        int __stdcall MultiByteToWideChar(unsigned int CodePage, DWORD dwFlags,
            const char *lpMultiByteStr, int cbMultiByte,
            uint16_t *lpWideCharStr, int cchWideChar);
        BOOL __stdcall SetEnvironmentVariableW(const uint16_t *lpName,
            const uint16_t *lpValue);
        int __cdecl _wputenv_s(const uint16_t *varname,
            const uint16_t *value);
        char *getenv(const char *name);
    ]])

    local ok, detail = pcall(function()
        local kernel32 = ffi.load('kernel32')
        local ucrt = ffi.load('ucrtbase')

        local function utf8_to_utf16(text)
            local count = kernel32.MultiByteToWideChar(65001, 0, text, -1, nil, 0)
            assert(count > 0, 'UTF-16 size conversion failed')
            local buffer = ffi.new('uint16_t[?]', count)
            assert(kernel32.MultiByteToWideChar(
                65001, 0, text, -1, buffer, count) == count,
                'UTF-16 conversion failed')
            return buffer
        end

        local wide_name = utf8_to_utf16(name)
        local wide_value = utf8_to_utf16(value)
        assert(ucrt._wputenv_s(wide_name, wide_value) == 0,
            name .. ' CRT update failed')
        assert(kernel32.SetEnvironmentVariableW(wide_name, wide_value) ~= 0,
            name .. ' process update failed')
        local actual = ffi.C.getenv(name)
        assert(actual ~= nil and ffi.string(actual) ~= '',
            name .. ' verification failed')
    end)
    return ok, ok and '' or tostring(detail)
end

local function set_process_env_posix(name, value)
    local ok_ffi, ffi = pcall(require, 'ffi')
    if not ok_ffi then return false, 'LuaJIT FFI 不可用' end
    pcall(ffi.cdef, [[
        int setenv(const char *name, const char *value, int overwrite);
        char *getenv(const char *name);
    ]])
    local ok_set, rc = pcall(function() return ffi.C.setenv(name, value, 1) end)
    if not ok_set or rc ~= 0 then
        return false, name .. ' 设置失败：' .. tostring(rc)
    end
    local ok_get, actual = pcall(function() return ffi.C.getenv(name) end)
    if not ok_get or actual == nil or ffi.string(actual) ~= value then
        return false, name .. ' 校验失败'
    end
    return true, ''
end

local function set_process_env(name, value)
    if IS_WINDOWS then
        return set_process_env_windows(name, value)
    end
    return set_process_env_posix(name, value)
end

local function install_hint(missing)
    local need_java = missing.java == true
    local need_jar = missing.jar == true or missing.awt == true
        or missing.version == true
    if IS_WINDOWS then
        if need_java and need_jar then
            return '将 JRE 与 libbluray-j2se-*.jar 放到 ~~/../'
        elseif need_java then
            return '将 JRE 放到 ~~/../jre'
        else
            return '将 libbluray-j2se-*.jar 放到 ~~/../'
        end
    end
    if need_java and need_jar then
        return 'Debian: sudo apt install default-jre libbluray-bdj'
    elseif need_java then
        return '安装 JRE：sudo apt install default-jre'
    elseif need_jar then
        return '安装匹配版本的 BD-J 包：sudo apt install libbluray-bdj'
    end
    return ''
end

-- Keep the previous status fields for the uosc menu and external probes.
function M.configure(opts)
    opts = opts or {}
    local state = {
        platform = IS_WINDOWS and 'windows' or 'linux',
        ready = false,
        missing = {},
        detail = '',
        hint = '',
        short_hint = '',
        summary = 'BD-J 运行时未就绪',
        process_environment_ready = false,
        process_environment_detail = '',
        libbluray_version = linked_libbluray_version(),
    }
    local preferred = state.libbluray_version

    local homes = {}
    local seen_homes = {}
    add_unique(homes, seen_homes, opts.java_home)
    add_unique(homes, seen_homes, os.getenv('JAVA_HOME'))
    for _, candidate in ipairs(portable_java_homes()) do
        add_unique(homes, seen_homes, candidate)
    end
    for _, candidate in ipairs(system_java_homes()) do
        add_unique(homes, seen_homes, candidate)
    end
    state.java_home, state.jvm = first_java_home(homes)
    state.package = find_jar(opts, preferred)
    state.classpath = state.package and state.package.path or nil
    state.awt_classpath = state.package and state.package.awt or nil
    state.jar_version = state.package and state.package.version or nil

    if not state.java_home then state.missing.java = true end
    if not state.package then
        state.missing.jar = true
    else
        if not state.package.has_awt then state.missing.awt = true end
        if preferred and state.package.version ~= preferred then
            state.missing.version = true
            state.version_mismatch = true
        end
    end

    -- 版本不匹配时不注入，避免 libbluray 加载错误版本的 JAR。
    local can_inject = state.java_home ~= nil and state.package ~= nil
        and state.package.has_awt == true and state.version_mismatch ~= true
    local environment_ok = false
    local environment_detail = '缺少 Java 或 BD-J JAR'
    if state.version_mismatch then
        environment_detail = 'BD-J JAR 版本不匹配，未注入'
    elseif can_inject then
        local java_ok, java_detail = set_process_env(
            'JAVA_HOME', state.java_home)
        local cp_ok, cp_detail = set_process_env(
            'LIBBLURAY_CP', state.package.path)
        environment_ok = java_ok and cp_ok
        if not environment_ok then
            environment_detail = java_ok and cp_detail or java_detail
        else
            environment_detail = 'JAVA_HOME / LIBBLURAY_CP 已注入当前 mpv 进程'
        end
    end
    state.process_environment_ready = environment_ok and can_inject
    state.process_environment_detail = environment_detail
    state.ready = can_inject and environment_ok

    if state.ready then
        state.detail = string.format('JAVA_HOME=%s · LIBBLURAY_CP=%s',
            state.java_home, state.classpath)
        local version = state.libbluray_version or state.jar_version or ''
        state.summary = 'Java + libbluray ' .. version
        state.short_hint = state.summary
        state.hint = ''
        return state
    end

    local reasons = {}
    if state.missing.java then
        reasons[#reasons + 1] = '未找到 Java 运行时（JAVA_HOME）'
    end
    if state.missing.jar then
        reasons[#reasons + 1] = '未找到 libbluray BD-J JAR'
    elseif state.missing.awt then
        reasons[#reasons + 1] = '缺少 AWT JAR：' .. tostring(state.awt_classpath)
    elseif state.missing.version then
        reasons[#reasons + 1] = string.format(
            'BD-J JAR 版本 %s 与 libbluray %s 不匹配',
            tostring(state.jar_version), tostring(state.libbluray_version))
    end
    if can_inject and not environment_ok then
        reasons[#reasons + 1] = '环境注入失败：' .. tostring(environment_detail)
    end
    state.detail = table.concat(reasons, ' · ')
    state.hint = install_hint(state.missing)
    if state.missing.java and state.missing.jar then
        state.short_hint = '未找到 JRE 与 BD-J JAR · HDMV 可用'
    elseif state.missing.java then
        state.short_hint = '未找到 JRE · HDMV 可用'
    elseif state.missing.jar then
        state.short_hint = '未找到 BD-J JAR · HDMV 可用'
    elseif state.missing.awt then
        state.short_hint = 'BD-J AWT JAR 缺失 · HDMV 可用'
    elseif state.missing.version then
        state.short_hint = 'BD-J JAR 版本不匹配 · HDMV 可用'
    else
        state.short_hint = 'BD-J 运行时未就绪 · HDMV 可用'
    end
    return state
end

return M
