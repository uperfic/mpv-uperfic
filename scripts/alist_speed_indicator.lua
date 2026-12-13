local mp = require 'mp'
local options = require 'mp.options'

local opts = {
    show_mounted_drive_speed = true,
    mounted_drive_prefixes = 'X:,Y:,Z:',
}
options.read_options(opts, 'alist_speed_indicator')

local timer = nil
local last_cache_used = 0
local last_cache_time = 0
local last_speed_text = nil

local function set_speed_text(text)
    text = text or ''
    if text == last_speed_text then return end
    last_speed_text = text
    mp.set_property_native('user-data/network-connections/speed-text', text)
end

local function is_alist_playing()
    return mp.get_property_bool('user-data/network-connections/playing', false)
end

local function is_remote_path(path)
    if type(path) ~= 'string' or path == '' then return false end
    local lower = path:lower()
    return lower:match('^https?://') ~= nil
        or lower:match('^webdav[s]?://') ~= nil
        or lower:match('^dav[s]?://') ~= nil
        or lower:match('^s?ftp://') ~= nil
        or lower:match('^rtmp[s]?://') ~= nil
        or lower:match('^mms[t]?://') ~= nil
end

local function is_mounted_drive_path(path)
    if not opts.show_mounted_drive_speed then return false end
    if type(path) ~= 'string' or path == '' then return false end

    local normalized = path:gsub('/', '\\')
    if normalized:match('^\\\\') then return true end

    for prefix in tostring(opts.mounted_drive_prefixes or ''):gmatch('[^,;]+') do
        prefix = prefix:gsub('^%s+', ''):gsub('%s+$', '')
        if prefix ~= '' then
            local drive = prefix:match('^([A-Za-z]):?$')
            if drive and normalized:lower():match('^' .. drive:lower() .. ':[\\/]') then
                return true
            end
        end
    end

    return false
end

-- CloudDrive2 / rclone / sshfs etc. expose remote media as a local FUSE
-- mount. mpv then reports demuxer-via-network=false and a plain path, so
-- detect the mount point and treat reads as network traffic.
local fuse_mounts = nil
local fuse_mounts_updated = 0

local platform = dofile(mp.command_native({ 'expand-path', '~~/script-modules/uperfic-platform.lua' }))
-- Windows 没有 /proc/mounts，也就没有 FUSE 挂载：悬浮网盘网关时无需做本地路径判定
local HAS_PROC_MOUNTS = platform.is_posix

local function read_fuse_mounts()
    local now = mp.get_time()
    if not HAS_PROC_MOUNTS then return {} end
    if fuse_mounts and now - fuse_mounts_updated < 5 then return fuse_mounts end
    fuse_mounts_updated = now
    fuse_mounts = {}
    local file = io.open('/proc/mounts', 'r')
    if not file then return fuse_mounts end
    for line in file:lines() do
        local mountpoint, fstype = line:match('^%S+%s+(%S+)%s+(%S+)')
        if mountpoint and fstype and fstype:match('^fuse') then
            mountpoint = mountpoint:gsub('\\040', ' ')
                :gsub('\\011', '\t'):gsub('\\012', '\n'):gsub('\\134', '\\')
            fuse_mounts[#fuse_mounts + 1] = mountpoint
        end
    end
    file:close()
    return fuse_mounts
end

local function is_fuse_mount_path(path)
    if type(path) ~= 'string' or path == '' then return false end
    for _, mountpoint in ipairs(read_fuse_mounts()) do
        if path == mountpoint or path:sub(1, #mountpoint + 1) == mountpoint .. '/' then
            return true
        end
    end
    return false
end

local function should_show_speed()
    if is_alist_playing() then return true end
    if mp.get_property_bool('demuxer-via-network', false) then return true end
    local path = mp.get_property('path', '')
    return is_remote_path(path) or is_mounted_drive_path(path)
        or is_fuse_mount_path(path)
end

local function format_speed(bytes_per_second)
    bytes_per_second = math.max(0, bytes_per_second or 0)
    local kb = bytes_per_second / 1024
    if kb >= 1024 then
        return string.format('%.1fMB/s', kb / 1024)
    end
    return string.format('%dKB/s', math.floor(kb + 0.5))
end

local function read_raw_input_rate()
    local cache_state = mp.get_property_native('demuxer-cache-state', {})
    if type(cache_state) ~= 'table' then return 0 end
    return tonumber(cache_state['raw-input-rate'] or cache_state.raw_input_rate) or 0
end

local function read_cache_delta_rate()
    local now = mp.get_time()
    local used = mp.get_property_number('cache-used', 0) or 0
    local rate = 0

    if last_cache_time > 0 and now > last_cache_time and used >= last_cache_used then
        rate = (used - last_cache_used) / (now - last_cache_time)
    end

    last_cache_used = used
    last_cache_time = now
    return rate
end

local function read_speed()
    local rate = read_raw_input_rate()
    if rate > 0 then return rate end

    rate = mp.get_property_number('cache-speed', 0) or 0
    if rate > 0 then return rate end

    return read_cache_delta_rate()
end

local function refresh()
    if not should_show_speed() then
        set_speed_text('')
        return
    end
    local speed = read_speed()
    if speed <= 0 then
        set_speed_text('0KB/s')
        return
    end
    set_speed_text(format_speed(speed))
end

local function stop_timer()
    if timer then
        timer:kill()
        timer = nil
    end
end

local function start_timer()
    if timer then return end
    last_cache_used = 0
    last_cache_time = 0
    refresh()
    timer = mp.add_periodic_timer(1, refresh)
end

local function update_active()
    if should_show_speed() then
        start_timer()
    else
        stop_timer()
        set_speed_text('')
    end
end

mp.observe_property('user-data/network-connections/playing', 'bool', update_active)
mp.observe_property('demuxer-via-network', 'bool', update_active)
mp.register_event('file-loaded', update_active)
mp.register_event('end-file', function()
    stop_timer()
    set_speed_text('')
end)

mp.add_timeout(0.2, update_active)
