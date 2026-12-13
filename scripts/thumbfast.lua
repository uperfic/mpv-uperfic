-- thumbfast.lua
--
-- High-performance on-the-fly thumbnailer
--
-- Built for easy integration in third-party UIs.

--[[
This Source Code Form is subject to the terms of the Mozilla Public
License, v. 2.0. If a copy of the MPL was not distributed with this
file, You can obtain one at https://mozilla.org/MPL/2.0/.
]]

local options = {
    -- Socket path (leave empty for auto)
    socket = "",

    -- Thumbnail path (leave empty for auto)
    thumbnail = "",

    -- Maximum thumbnail size in pixels (scaled down to fit)
    -- Values are scaled when hidpi is enabled
    max_height = 200,
    max_width = 200,

    -- Overlay id
    overlay_id = 42,

    -- Spawn thumbnailer on file load for faster initial thumbnails
    spawn_first = false,

    -- Close thumbnailer process after an inactivity period in seconds, 0 to disable
    quit_after_inactivity = 0,

    -- Enable on network playback
    network = false,

    -- Enable thumbnails for media opened through the built-in AList browser.
    -- no: disabled; yes: always enabled; auto: try on first hover and stop the
    -- second remote reader when the first valid frame takes too long.
    alist = "auto",

    -- AList/WebDAV auto mode timeout for the first valid frame. The main video
    -- always wins: a slow server or link disables previews for this file only.
    remote_timeout = 2.5,

    -- AList/WebDAV child connect timeout (seconds). AList never auto-retries,
    -- so this only bounds how long a dead connection can hang.
    remote_connect_timeout = 8,

    -- Adaptive network VOD (Bilibili/YouTube/HLS-DASH): first frame watchdog,
    -- auto respawn budget and connect timeout. These sources use an independent
    -- connection, so retrying does not hurt main playback.
    network_watchdog = 5,
    network_retries = 2,
    network_connect_timeout = 6,

    -- Hardware decoding for adaptive network thumbnails. Off by default: the
    -- decode cost is tiny and skipping GPU init saves ~150-300ms per spawn.
    network_hwdec = false,

    -- Local files get a short watchdog too (hangs on stale SMB/NFS mounts);
    -- 0 disables. Local spawns are never retried: failures are deterministic.
    local_watchdog = 4,

    -- Remote exact seeks are deliberately delayed longer while scrubbing so
    -- rapid pointer movement only keeps the latest inexpensive keyframe seek.
    remote_exact_seek_delay = 0.35,

    -- Bilibili videos: use the pre-tiled sprite sheet (videoshot) instead of
    -- seeking/decoding.  One HTTP fetch, then previews are a single pread.
    storyboard = "yes",

    -- Enable on audio playback
    audio = false,

    -- Enable hardware decoding
    hwdec = false,

    -- Use fast keyframe seek before exact seek. Faster, but can flash two different frames.
    fast_seek = true,

    -- Refine to the exact frame only after the pointer has stayed still for
    -- this long.  Fast previews continue while moving, avoiding exact-decode
    -- backlogs during timeline scrubbing.
    exact_seek_delay = 0.16,

    -- Tone-map PQ/HLG thumbnails to SDR after downscaling.  This keeps HDR
    -- previews readable without copying the main playback shader chain.
    hdr_tone_mapping = true,

    -- HDR preview initializes a tiny GPU renderer. Delay only that prewarm so
    -- main playback can settle first; an immediate hover still spawns on demand.
    hdr_prewarm_delay = 1.2,

    -- Windows only: use native Windows API to write to pipe (requires LuaJIT)
    direct_io = false,

    -- Custom path to the mpv executable
    mpv_path = "mpv",

    -- Specifies a blacklist of video extensions to ignore
    blacklist_ext = "bdmv,ifo",

    -- excluded directories for shared, #windows: ["X:", "Z:", "F:/Download/", "Download"]
    excluded_dir = [[
        []
    ]],
}

mp.utils = require "mp.utils"
mp.options = require "mp.options"
mp.options.read_options(options, "thumbfast")

local properties = {}
local pre_0_30_0 = mp.command_native_async == nil
local pre_0_33_0 = true

local is_windows = package.config:sub(1, 1) == "\\" -- detect path separator, windows uses backslashes

local function split(input)
    local ret = {}
    for str in string.gmatch(input, "([^,]+)") do
        ret[#ret + 1] = str
    end
    return ret
end

local function exclude(extension, tab)
    if #tab > 0 then
        for _, ext in pairs(tab) do
            if extension == ext then
                return true
            end
        end
    else
        return
    end
end

local function need_ignore(tab, val)
    for index, element in ipairs(tab) do
        if string.find(val, element) then
            return true
        end
    end
    return false
end

local function is_protocol(path)
    return type(path) == 'string' and (path:find('^%a[%w.+-]-://') ~= nil or path:find('^%a[%w.+-]-:%?') ~= nil)
end

function subprocess(args, async, callback, discard_stderr)
    callback = callback or function() end

    if not pre_0_30_0 then
        if async then
            local command = {name = "subprocess", playback_only = true, args = args}
            if discard_stderr then
                -- Some decoders (notably libdavs2) write ANSI-coloured diagnostics
                -- directly to stderr, bypassing mpv's --really-quiet/--no-terminal.
                -- Drain that child-only stream without retaining it so the main
                -- console stays clean and long thumbnail sessions do not grow RAM.
                command.capture_stderr = true
                command.capture_size = 0
            end
            return mp.command_native_async(command, callback)
        else
            return mp.command_native({name = "subprocess", playback_only = false, capture_stdout = true, args = args})
        end
    else
        if async then
            return mp.utils.subprocess_detached({args = args}, callback)
        else
            return mp.utils.subprocess({args = args})
        end
    end
end

local winapi = {}
if options.direct_io then
    local ffi_loaded, ffi = pcall(require, "ffi")
    if ffi_loaded then
        winapi = {
            ffi = ffi,
            C = ffi.C,
            bit = require("bit"),
            socket_wc = "",

            -- WinAPI constants
            CP_UTF8 = 65001,
            GENERIC_WRITE = 0x40000000,
            OPEN_EXISTING = 3,
            FILE_FLAG_WRITE_THROUGH = 0x80000000,
            FILE_FLAG_NO_BUFFERING = 0x20000000,
            PIPE_NOWAIT = ffi.new("unsigned long[1]", 0x00000001),

            INVALID_HANDLE_VALUE = ffi.cast("void*", -1),

            -- don't care about how many bytes WriteFile wrote, so allocate something to store the result once
            _lpNumberOfBytesWritten = ffi.new("unsigned long[1]"),
        }
        -- cache flags used in run() to avoid bor() call
        winapi._createfile_pipe_flags = winapi.bit.bor(winapi.FILE_FLAG_WRITE_THROUGH, winapi.FILE_FLAG_NO_BUFFERING)

        ffi.cdef[[
            void* __stdcall CreateFileW(const wchar_t *lpFileName, unsigned long dwDesiredAccess, unsigned long dwShareMode, void *lpSecurityAttributes, unsigned long dwCreationDisposition, unsigned long dwFlagsAndAttributes, void *hTemplateFile);
            bool __stdcall WriteFile(void *hFile, const void *lpBuffer, unsigned long nNumberOfBytesToWrite, unsigned long *lpNumberOfBytesWritten, void *lpOverlapped);
            bool __stdcall CloseHandle(void *hObject);
            bool __stdcall SetNamedPipeHandleState(void *hNamedPipe, unsigned long *lpMode, unsigned long *lpMaxCollectionCount, unsigned long *lpCollectDataTimeout);
            int __stdcall MultiByteToWideChar(unsigned int CodePage, unsigned long dwFlags, const char *lpMultiByteStr, int cbMultiByte, wchar_t *lpWideCharStr, int cchWideChar);
        ]]

        winapi.MultiByteToWideChar = function(MultiByteStr)
            if MultiByteStr then
                local utf16_len = winapi.C.MultiByteToWideChar(winapi.CP_UTF8, 0, MultiByteStr, -1, nil, 0)
                if utf16_len > 0 then
                    local utf16_str = winapi.ffi.new("wchar_t[?]", utf16_len)
                    if winapi.C.MultiByteToWideChar(winapi.CP_UTF8, 0, MultiByteStr, -1, utf16_str, utf16_len) > 0 then
                        return utf16_str
                    end
                end
            end
            return ""
        end

    else
        options.direct_io = false
    end
end

local file = nil
local file_bytes = 0
local inherited_options_path = nil
local inherited_options_generation = 0
local spawned = false
local worker_request_id = nil
local worker_generation = 0
local prewarm_started = false
local prewarm_timer = nil
local disabled = false
local force_disabled = false
local spawn_waiting = false
local spawn_working = false
local script_written = false

-- 网络片源（如 B 站 CDN）偶发 503/403、连接后无响应：子进程要么直接退出，
-- 要么永远等不到首帧，状态就停在 available。这里做有限次自动重启，成功或
-- 换文件后清零；重试不弹错误提示，只有额度耗尽才报错。
local spawn_retry_count = 0
local spawn_retry_timer = nil
local spawn_retry_delay = 0.4
local spawn_watchdog = nil
-- 每个文件首次成功出图后置位：AList 的 2.5s 熔断只守首帧，后续 seek 卡顿
-- 不该整片禁用预览。
local first_frame_ok = false
local last_profile_name = nil

local dirty = false

local x = nil
local y = nil
local last_x = x
local last_y = y

local last_seek_time = nil

local effective_w = options.max_width
local effective_h = options.max_height
local real_w = nil
local real_h = nil
local last_real_w = nil
local last_real_h = nil

local script_name = nil

local show_thumbnail = false
local preview_ready = false
local remote_auto_disabled = false
local disable_reason = ""

local filters_reset = {["lavfi-crop"]=true, ["crop"]=true}
local filters_runtime = {["hflip"]=true, ["vflip"]=true}
local filters_all = {["hflip"]=true, ["vflip"]=true, ["lavfi-crop"]=true, ["crop"]=true}

local last_vf_reset = ""
local last_vf_runtime = ""

local last_rotate = 0

local par = ""
local last_par = ""

local last_has_vid = 0
local has_vid = 0
local last_is_dolby_vision = false
local last_hdr_preview = false
local last_vout_gamma = nil

local file_timer = nil
local file_check_period = 1/60

local allow_fast_seek = true

local client_script = [=[
#!/usr/bin/env bash
MPV_IPC_FD=0; MPV_IPC_PATH="%s"
trap "kill 0" EXIT
while [[ $# -ne 0 ]]; do case $1 in --mpv-ipc-fd=*) MPV_IPC_FD=${1/--mpv-ipc-fd=/} ;; esac; shift; done
if echo "print-text thumbfast" >&"$MPV_IPC_FD"; then echo -n > "$MPV_IPC_PATH"; tail -f "$MPV_IPC_PATH" >&"$MPV_IPC_FD" & while read -r -u "$MPV_IPC_FD" 2>/dev/null; do :; done; fi
]=]

local cached_ranges = {}
local ext_blacklist = split(options.blacklist_ext)
local excluded_dir = mp.utils.parse_json(options.excluded_dir)

local function get_os()
    local raw_os_name = ""

    if jit and jit.os and jit.arch then
        raw_os_name = jit.os
    else
        if package.config:sub(1,1) == "\\" then
            -- Windows
            local env_OS = os.getenv("OS")
            if env_OS then
                raw_os_name = env_OS
            end
        else
            raw_os_name = subprocess({"uname", "-s"}).stdout
        end
    end

    raw_os_name = (raw_os_name):lower()

    local os_patterns = {
        ["windows"] = "windows",
        ["linux"]   = "linux",

        ["osx"]     = "darwin",
        ["mac"]     = "darwin",
        ["darwin"]  = "darwin",

        ["^mingw"]  = "windows",
        ["^cygwin"] = "windows",

        ["bsd$"]    = "darwin",
        ["sunos"]   = "darwin"
    }

    -- Default to linux
    local str_os_name = "linux"

    for pattern, name in pairs(os_patterns) do
        if raw_os_name:match(pattern) then
            str_os_name = name
            break
        end
    end

    return str_os_name
end

local os_name = mp.get_property("platform") or get_os()

local path_separator = os_name == "windows" and "\\" or "/"

if options.socket == "" then
    if os_name == "windows" then
        options.socket = "thumbfast"
    else
        options.socket = "/tmp/thumbfast"
    end
end

if options.thumbnail == "" then
    if os_name == "windows" then
        options.thumbnail = os.getenv("TEMP").."\\thumbfast.out"
    else
        options.thumbnail = "/tmp/thumbfast.out"
    end
end

local unique = mp.utils.getpid()

options.socket = options.socket .. unique
options.thumbnail = options.thumbnail .. unique

if options.direct_io then
    if os_name == "windows" then
        winapi.socket_wc = winapi.MultiByteToWideChar("\\\\.\\pipe\\" .. options.socket)
    end

    if winapi.socket_wc == "" then
        options.direct_io = false
    end
end

local mpv_path = options.mpv_path

if mpv_path == "mpv" then
    local frontend_name = mp.get_property_native("user-data/frontend/name")
    if frontend_name == "mpv.net" then
        mpv_path = mp.get_property_native("user-data/frontend/process-path")
    end
end

if mpv_path == "mpv" and os_name == "darwin" and unique then
    -- TODO: look into ~~osxbundle/
    mpv_path = string.gsub(subprocess({"ps", "-o", "comm=", "-p", tostring(unique)}).stdout, "[\n\r]", "")
    if mpv_path ~= "mpv" then
        mpv_path = string.gsub(mpv_path, "/mpv%-bundle$", "/mpv")
        local mpv_bin = mp.utils.file_info("/usr/local/mpv")
        if mpv_bin and mpv_bin.is_file then
            mpv_path = "/usr/local/mpv"
        else
            local mpv_app = mp.utils.file_info("/Applications/mpv.app/Contents/MacOS/mpv")
            if mpv_app and mpv_app.is_file then
                mp.msg.warn("symlink mpv to fix Dock icons: `sudo ln -s /Applications/mpv.app/Contents/MacOS/mpv /usr/local/mpv`")
            else
                mp.msg.warn("drag to your Applications folder and symlink mpv to fix Dock icons: `sudo ln -s /Applications/mpv.app/Contents/MacOS/mpv /usr/local/mpv`")
            end
        end
    end
end

-- Both player entries use the packaged main core for thumbnails. Launch it
-- directly: aborting the public EXE's launcher would leave its idle decoder
-- alive. Older flat packages still fall back to their native root executable.
local function resolve_spawn_mpv_path()
    if os_name == "windows" then
        local requested = mpv_path
        if requested == "mpv"
            or requested == "~~/../Yaoplayer.exe"
            or mp.get_property_native("user-data/uperfic/atmos-mode") == "yes"
        then
            local native = mp.command_native({"expand-path", "~~/../core-builds/current/Yaoplayer.exe"})
            local executable = native and mp.utils.file_info(native)
            if executable and executable.is_file then
                return native
            end
            requested = "~~/../Yaoplayer.exe"
        end
        local resolved = mp.command_native({"expand-path", requested})
        local executable = resolved and mp.utils.file_info(resolved)
        if executable and executable.is_file then
            return resolved
        end
        mp.msg.warn("thumbfast cannot locate Yaoplayer.exe: " .. tostring(resolved or requested))
    end
    return mpv_path
end

local function current_video_track()
    local track = properties["current-tracks/video"]
    return type(track) == "table" and track or nil
end

local function is_dolby_vision()
    local track = current_video_track()
    return track and track["dolby-vision-profile"] ~= nil or false
end

local function is_hdr_thumbnail()
    local params = properties["video-params"]
    local gamma = type(params) == "table"
        and tostring(params["gamma"] or ""):lower() or ""
    return options.hdr_tone_mapping and (gamma == "pq" or gamma == "hlg")
end

local function is_nonseekable_alist_archive()
    local path = tostring(properties["path"] or "")
    local open_filename = tostring(properties["stream-open-filename"] or "")
    return path:match("^alist%-archive://") ~= nil or
        open_filename:match("^https?://.+/ae/") ~= nil
end

local function alist_mode()
    local mode = tostring(options.alist or "auto"):lower()
    if mode == "true" or mode == "1" or mode == "on" then return "yes" end
    if mode == "false" or mode == "0" or mode == "off" then return "no" end
    if mode ~= "yes" and mode ~= "no" and mode ~= "auto" then return "auto" end
    return mode
end

local function is_alist_playback()
    return properties["user-data/network-connections/playing"] == true
end

local function is_online_live()
    return tostring(properties["user-data/online-media/content-type"] or "") == "live"
end

local function is_online_vod()
    return tostring(properties["user-data/online-media/content-type"] or "") == "video"
end

local function is_loopback_http(path)
    local authority = tostring(path or ""):lower():match("^https?://([^/]+)")
    if not authority then return false end
    authority = authority:match("([^@]+)$") or authority
    local host = authority:match("^%[([^%]]+)%]") or authority:match("^([^:?#]+)")
    return host == "localhost" or host == "localhost." or host == "::1"
        or (host and host:match("^127%.%d+%.%d+%.%d+$") ~= nil)
end

local function is_external_player_proxy()
    -- Ainan/CatPaw's external-player URLs represent a shared proxy session,
    -- not an independent media reader. Even one thumbnail request can disrupt
    -- its main stream; a timeout after opening that request is too late.
    local ipc = tostring(mp.get_property("input-ipc-server", "") or ""):lower()
    if not ipc:find("catpaw_mpv_ext_", 1, true) then return false end
    return is_loopback_http(mp.get_property("path", "") or properties["path"])
        or is_loopback_http(mp.get_property("stream-open-filename", "")
            or properties["stream-open-filename"])
end

local function is_adaptive_remote()
    return properties["demuxer-via-network"] == true
        or is_protocol(properties["path"])
        or is_protocol(properties["stream-open-filename"])
        or (is_alist_playback() and alist_mode() == "auto")
        or is_online_vod()
end

-- 熔断只针对“第二路读取会伤害主播放”的会话：AList/WebDAV 等共享远程会话。
-- B 站/YouTube 等网络点播的缩略图子进程是独立连接，首帧慢（CDN/seek 需数秒）
-- 但最终能出图，不能按 2.5 秒直接判死，否则整部片子都不再有预览。
local function remote_guard_active()
    return is_alist_playback()
end

-- 按片源分档的缩略图策略，所有与来源相关的差异都从这里取，避免各处散落
-- is_adaptive_remote() 判断。
--   local   本地/MTP 等直读文件：可预热；出图极快，不重试（失败是确定的，
--           重试只是白跑一遍解码）；仍留一个短 watchdog，防 SMB/NFS 挂载点
--           卡死；允许硬解。
--   alist   AList/OpenList/WebDAV：子进程与主播放共用远程会话，绝不预热、
--           绝不重试（第二次读取会抢占主播放的带宽/连接池）；首帧超时即对
--           当前文件熔断；拖动时先关键帧、精确定位额外去抖。
--   network B 站/YouTube/HLS-DASH 等自适应点播：独立连接，允许 2 次重试 +
--           首帧 watchdog，连接超时缩短；默认不硬解（省一次 GPU 初始化）。
local function source_profile()
    if is_alist_playback() then
        return {
            name = "alist",
            prewarm = false,
            watchdog = math.max(0.8, tonumber(options.remote_timeout) or 2.5),
            retries = 0,
            disable_on_timeout = true,
            connect_timeout = math.max(1, tonumber(options.remote_connect_timeout) or 8),
            exact_seek_delay = math.max(0, tonumber(options.remote_exact_seek_delay) or 0.35),
            hwdec = options.hwdec == true,
        }
    end
    if is_adaptive_remote() then
        return {
            name = "network",
            prewarm = false,
            watchdog = math.max(1, tonumber(options.network_watchdog) or 5),
            retries = math.max(0, tonumber(options.network_retries) or 2),
            disable_on_timeout = false,
            connect_timeout = math.max(1, tonumber(options.network_connect_timeout) or 6),
            exact_seek_delay = math.max(0, tonumber(options.remote_exact_seek_delay) or 0.35),
            hwdec = options.network_hwdec == true,
        }
    end
    return {
        name = "local",
        prewarm = options.spawn_first == true,
        watchdog = math.max(0, tonumber(options.local_watchdog) or 4),
        retries = 0,
        disable_on_timeout = false,
        connect_timeout = 0,
        exact_seek_delay = math.max(0, tonumber(options.exact_seek_delay) or 0.16),
        hwdec = options.hwdec == true,
    }
end

local function vf_string(filters, full)
    local vf = ""
    local vf_table = properties["vf"]

    if vf_table and #vf_table > 0 then
        for i = #vf_table, 1, -1 do
            if filters[vf_table[i].name] then
                local args = ""
                for key, value in pairs(vf_table[i].params) do
                    if args ~= "" then
                        args = args .. ":"
                    end
                    args = args .. key .. "=" .. value
                end
                vf = vf .. vf_table[i].name .. "=" .. args .. ","
            end
        end
    end

    if full then
        if is_hdr_thumbnail() then
            -- The mpv GPU filter performs the same color-managed tone mapping
            -- as the renderer, directly at thumbnail resolution.  Unlike the
            -- CPU lavfi tonemap chain, it does not buffer the first paused
            -- frame, so hover/seek behavior stays deterministic.
            vf = vf.."gpu=w="..effective_w..":h="..effective_h..",format=bgra"
        else
            -- Scale straight to the (even) target size.  Keeping the original
            -- aspect ratio via force_original_aspect_ratio+pad can round the
            -- scaled frame to a slightly larger or odd size; the pad filter
            -- then fails (it cannot shrink its input) and the written file no
            -- longer matches the size passed to overlay-add, so mpv walks the
            -- rows with the wrong stride and the preview looks corrupted
            -- ("花屏").  A direct scale makes the file size exactly
            -- effective_w*effective_h*4; the aspect error is <1px.
            vf = vf.."scale=w="..effective_w..":h="..effective_h..",format=bgra"
        end
    end

    return vf
end

local function calc_dimensions()
    local width = properties["video-out-params"] and properties["video-out-params"]["dw"]
    local height = properties["video-out-params"] and properties["video-out-params"]["dh"]
    if not width or not height then return end

    local scale = properties["display-hidpi-scale"] or 1

    if width / height > options.max_width / options.max_height then
        effective_w = math.floor(options.max_width * scale + 0.5)
        effective_h = math.floor(height / width * effective_w + 0.5)
    else
        effective_h = math.floor(options.max_height * scale + 0.5)
        effective_w = math.floor(width / height * effective_h + 0.5)
    end

    -- overlay-add reads BGRA rows with a stride of 4*w.  Odd widths make the
    -- stride fall out of the alignment the renderer assumes, which shows up as
    -- horizontal tearing/garbage in the preview.  Portrait videos hit this
    -- easily (e.g. 720x960 at 1.25x hidpi -> 113px wide), so always keep the
    -- requested thumbnail dimensions even.
    effective_w = math.max(2, effective_w - effective_w % 2)
    effective_h = math.max(2, effective_h - effective_h % 2)

    local v_par = properties["video-out-params"] and properties["video-out-params"]["par"] or 1
    if v_par == 1 then
        par = ":force_original_aspect_ratio=decrease"
    else
        par = ""
    end
end

local info_timer = nil

local function info(w, h)
    local rotate = properties["video-params"] and properties["video-params"]["rotate"]
    local rtx_hdr = properties["video-params"] and properties["video-params"]["gamma"] == "bt.1886" and properties["video-out-params"] and properties["video-out-params"]["gamma"] ~= "bt.1886"
    local image = properties["current-tracks/video"] and properties["current-tracks/video"]["image"]
    local albumart = image and properties["current-tracks/video"]["albumart"]
    local cache_state = properties["demuxer-cache-state"]
    local dir = properties["path"] and mp.utils.split_path(properties["path"])
    local file_ext = properties["path"] and properties["path"]:match("%.([^%.]+)$")

    if is_windows and dir then dir = dir:gsub("\\", "/") end
    if cache_state then cached_ranges = cache_state["seekable-ranges"] end

    local network_playback = properties["demuxer-via-network"]
        or is_protocol(properties["path"])
        or (properties["cache"] == "auto" and #cached_ranges > 0)
    local mode = alist_mode()
    disable_reason = ""
    if is_external_player_proxy() then
        disable_reason = "external-player-proxy-protected"
    elseif (w or 0) == 0 or (h or 0) == 0 then
        disable_reason = "missing-video-size"
    elseif has_vid == 0 or not current_video_track() then
        disable_reason = "missing-video-track"
    elseif is_dolby_vision() then
        disable_reason = "dolby-vision-protected"
    elseif is_online_live() then
        disable_reason = "live-stream-protected"
    elseif is_nonseekable_alist_archive() then
        disable_reason = "remote-archive-protected"
    elseif is_alist_playback() and mode == "no" then
        disable_reason = "remote-disabled"
    elseif is_adaptive_remote() and properties["seekable"] ~= true then
        disable_reason = "remote-not-seekable"
    elseif remote_guard_active() and remote_auto_disabled then
        disable_reason = "remote-first-frame-timeout"
    elseif dir and need_ignore(excluded_dir, dir) then
        disable_reason = "excluded-directory"
    elseif file_ext and exclude(file_ext:lower(), ext_blacklist) then
        disable_reason = "excluded-extension"
    elseif network_playback and not options.network then
        disable_reason = "network-disabled"
    elseif rtx_hdr then
        disable_reason = "rtx-video-hdr-protected"
    elseif albumart and not options.audio then
        disable_reason = "audio-disabled"
    elseif image and not albumart then
        disable_reason = "still-image"
    elseif force_disabled then
        disable_reason = "runtime-failure"
    end
    disabled = disable_reason ~= ""

    mp.set_property_native("user-data/thumbnail-preview/status",
        disabled and "disabled" or (preview_ready and "ready" or "available"))
    mp.set_property_native("user-data/thumbnail-preview/reason", disable_reason)
    local profile_name = source_profile().name
    mp.set_property_native("user-data/thumbnail-preview/source",
        profile_name == "alist" and "alist-webdav"
            or (network_playback and "network" or "local"))
    mp.set_property_native("user-data/thumbnail-preview/profile", profile_name)

    if info_timer then
        info_timer:kill()
        info_timer = nil
    elseif has_vid == 0 or rotate == nil then
        info_timer = mp.add_timeout(0.05, function() info(w, h) end)
    end

    local json, err = mp.utils.format_json({
        width=w, height=h, disabled=disabled, available=true,
        ready=preview_ready, tone_mapped=is_hdr_thumbnail(),
        socket=options.socket, thumbnail=options.thumbnail,
        overlay_id=options.overlay_id,
    })
    if pre_0_30_0 then
        mp.command_native({"script-message", "thumbfast-info", json})
    else
        mp.command_native_async({"script-message", "thumbfast-info", json}, function() end)
    end
end

local function remove_thumbnail_files()
    if file then
        pcall(function() file:close() end)
        file = nil
        file_bytes = 0
    end
    os.remove(options.thumbnail)
    os.remove(options.thumbnail..".bgra")
end

local function remove_inherited_options()
    inherited_options_generation = inherited_options_generation + 1
    if inherited_options_path then
        os.remove(inherited_options_path)
        inherited_options_path = nil
    end
end

local function write_inherited_options()
    remove_inherited_options()

    -- The thumbnailer runs with --no-config, so file-local HTTP options used
    -- by AList/WebDAV would otherwise be lost. Keep credentials out of the
    -- child command line and pass them through a short-lived include file.
    if not properties["demuxer-via-network"] then
        return nil
    end

    local inherited = {
        {"http-header-fields", mp.get_property("http-header-fields", "")},
        {"user-agent", mp.get_property("user-agent", "")},
        {"referrer", mp.get_property("referrer", "")},
        {"http-proxy", mp.get_property("http-proxy", "")},
        {"cookies-file", mp.get_property("cookies-file", "")},
        {"tls-verify", mp.get_property("tls-verify", "")},
    }
    local cookies = mp.get_property_native("cookies")
    local has_inherited = cookies == true
    for _, entry in ipairs(inherited) do
        if entry[2] ~= "" then has_inherited = true; break end
    end
    if not has_inherited then return nil end

    inherited_options_path = options.thumbnail..".conf"
    local config = io.open(inherited_options_path, "w")
    if not config then
        inherited_options_path = nil
        mp.msg.warn("could not create temporary thumbnail network options")
        return nil
    end
    for _, entry in ipairs(inherited) do
        if entry[2] ~= "" then
            config:write(entry[1], "=", string.format("%q", entry[2]), "\n")
        end
    end
    if cookies == true then config:write("cookies=yes\n") end
    config:close()
    inherited_options_generation = inherited_options_generation + 1
    local current_generation = inherited_options_generation
    local current_options_path = inherited_options_path
    mp.add_timeout(120, function()
        if inherited_options_generation == current_generation and
            inherited_options_path == current_options_path
        then
            remove_inherited_options()
        end
    end)
    return inherited_options_path
end

local activity_timer

local spawn
local stop_worker
local clear

local function retry_spawn(reason)
    if not show_thumbnail or disabled then return false end
    local budget = source_profile().retries
    if budget <= 0 then
        -- 本地文件与 AList 会话不做自动重启：前者失败是确定的，后者重连
        -- 只会和主播放抢同一路远程会话。
        return false
    end
    if spawn_retry_count >= budget then
        mp.msg.warn("thumbnail " .. reason .. ", retry budget exhausted")
        return false
    end
    spawn_retry_count = spawn_retry_count + 1
    local retry_time = last_seek_time or 0
    mp.msg.warn(string.format("thumbnail %s, retry %d/%d",
        reason, spawn_retry_count, budget))
    if spawn_retry_timer then spawn_retry_timer:kill() end
    spawn_retry_timer = mp.add_timeout(spawn_retry_delay, function()
        spawn_retry_timer = nil
        if not spawned and not disabled and show_thumbnail then
            spawn(retry_time)
        end
    end)
    return true
end

local function stop_spawn_watchdog()
    if spawn_watchdog then spawn_watchdog:kill(); spawn_watchdog = nil end
end

spawn = function(time)
    if disabled or is_external_player_proxy() then return end

    if prewarm_timer then
        prewarm_timer:kill()
        prewarm_timer = nil
    end

    local path = properties["path"]
    if path == nil then return end

    if options.quit_after_inactivity > 0 then
        if show_thumbnail or activity_timer:is_enabled() then
            activity_timer:kill()
        end
        activity_timer:resume()
    end

    local open_filename = properties["stream-open-filename"]
    local ytdl = open_filename and properties["demuxer-via-network"] and path ~= open_filename
    if ytdl then
        path = open_filename
    end

    remove_thumbnail_files()
    -- 子进程启动尾部会 truncate 这个 socket 文件；先删掉，避免父进程抢先写入的
    -- seek 命令被截断丢失（run() 会失败重试，直到子进程重新创建文件）。
    if os_name ~= "windows" and not pre_0_33_0 then
        os.remove(options.socket)
    end

    local vid = properties["vid"]
    has_vid = vid or 0
    local profile = source_profile()
    local args = {
        resolve_spawn_mpv_path(), "--no-config", "--msg-level=all=no", "--idle", "--ao=null", "--pause", "--keep-open=always", "--really-quiet", "--no-terminal",
        "--load-scripts=no", "--osc=no", "--ytdl=no", "--load-stats-overlay=no", "--load-auto-profiles=no", "--autoload-files=no",
        "--edition="..(properties["edition"] or "auto"), "--vid="..(vid or "auto"), "--no-sub", "--no-audio",
        "--start="..time, allow_fast_seek and "--hr-seek=no" or "--hr-seek=yes",
        is_hdr_thumbnail() and "--gpu-dumb-mode=no" or "--gpu-dumb-mode=yes",
        "--dither-depth=no", "--hdr-compute-peak=no", "--target-colorspace-hint=no", "--profile=fast",
        "--ytdl-format=worst", "--demuxer-readahead-secs=0", "--demuxer-max-bytes=128KiB",
        "--vd-lavc-skiploopfilter=all", "--vd-lavc-skipidct=all", "--vd-lavc-software-fallback=1", "--vd-lavc-fast", "--vd-lavc-threads=2",
        "--hwdec="..(profile.hwdec and "auto" or "no"),
        "--vf="..vf_string(filters_all, true), "--audio-pitch-correction=no", "--deinterlace=no",
        "--zimg-scaler=bilinear", "--zimg-fast=yes",
        "--video-rotate="..last_rotate,
        "--ovc=rawvideo", "--of=image2", "--ofopts=update=1", "--ocopy-metadata=no", "--o="..options.thumbnail
    }

    if is_hdr_thumbnail() then
        -- The thumbnail overlay is SDR UI content.  Keep this child on a
        -- standard BT.709/gamma2.2 target regardless of the main display HDR
        -- state; no main GLSL, RIFE or super-resolution chain is inherited.
        table.insert(args, "--target-prim=bt.709")
        table.insert(args, "--target-trc=gamma2.2")
        table.insert(args, "--target-peak=203")
        table.insert(args, "--target-contrast=1000")
    end

    local inherited_options = write_inherited_options()
    if inherited_options then
        table.insert(args, 3, "--include="..inherited_options)
    end

    if mp.get_property_native("load-console") ~= nil then
        table.insert(args, "--load-console=no")
    elseif mp.get_property_native("load-osd-console") ~= nil then
        table.insert(args, "--load-osd-console=no")
    end

    if mp.get_property_native("load-select") ~= nil then
        table.insert(args, "--load-select=no")
    end

    if mp.get_property_native("load-context-menu") ~= nil then
        table.insert(args, "--load-context-menu=no")
    end

    if mp.get_property_native("load-positioning") ~= nil then
        table.insert(args, "--load-positioning=no")
    end

    if mp.get_property_native("load-commands") ~= nil then
        table.insert(args, "--load-commands=no")
    end

    if mp.get_property_native("clipboard-backends") ~= nil then
        table.insert(args, "--clipboard-backends-clr")
    elseif mp.get_property_native("clipboard-enable") ~= nil then
        table.insert(args, "--clipboard-enable=no")
    end

    if os_name == "darwin" and properties["macos-app-activation-policy"] then
        table.insert(args, "--macos-app-activation-policy=accessory")
    end

    if os_name == "windows" or pre_0_33_0 then
        table.insert(args, "--input-ipc-server="..options.socket)
        local media_controls = mp.get_property_native("media-controls")
        if media_controls ~= nil then
            table.insert(args, "--media-controls=no")
        end
    elseif not script_written then
        local client_script_path = options.socket..".run"
        local script = io.open(client_script_path, "w+")
        if script == nil then
            mp.msg.error("client script write failed")
            return
        else
            script:write(string.format(client_script, options.socket))
            script:close()
            -- 必须同步等 chmod 完成再启动子进程：mpv 的外部脚本依赖可执行位，
            -- chmod 异步时子进程偶尔会在 +x 生效前启动，脚本静默不运行，缩略图
            -- 从此不出现（表现为“有时能出图有时不能”）。
            mp.command_native({"subprocess", {"chmod", "+x", client_script_path}})
            script_written = true
            table.insert(args, "--scripts="..client_script_path)
        end
    else
        local client_script_path = options.socket..".run"
        table.insert(args, "--scripts="..client_script_path)
    end

    if mp.get_property_native("option-info/priority") ~= nil then
        table.insert(args, "--priority=belownormal")
    end

    -- CDN 连上后不响应时快点认输，交给重试逻辑换一次连接，
    -- 不用默认 60s 等到缩略图早就该消失的时候。AList 给得宽一点：它不会
    -- 重试，超时后只报错，不该因为慢一点就整个禁用。
    if profile.connect_timeout > 0 then
        table.insert(args, "--network-timeout="..profile.connect_timeout)
    end
    table.insert(args, "--")
    table.insert(args, path)

    spawned = true
    prewarm_started = true
    spawn_waiting = true

    -- 连接建立后服务端不响应时子进程会无限期挂着（B 站 CDN / 慢速 WebDAV
    -- 都会），只用退出回调抓不到。首帧超时按片源策略处理：
    -- network 重启 worker 重试；alist 对当前文件熔断；local 只放弃本次。
    stop_spawn_watchdog()
    local watchdog_timeout = profile.watchdog or 0
    if watchdog_timeout > 0 then
        spawn_watchdog = mp.add_timeout(watchdog_timeout, function()
            spawn_watchdog = nil
            if preview_ready or disabled or not spawned then return end
            if not show_thumbnail then
                -- 预热（本地 spawn_first）卡住时用户还没悬停：直接回收，让
                -- 下一次悬停重新 spawn，而不是留下一个永远不说话的 socket。
                if not first_frame_ok then stop_worker() end
                return
            end
            -- AList 熔断只守首帧；已经出过图的慢 seek 不该整片禁用预览。
            if profile.disable_on_timeout and first_frame_ok then return end
            mp.msg.warn(string.format("thumbnail worker produced no frame in %.1fs", watchdog_timeout))
            stop_worker()
            if profile.disable_on_timeout then
                remote_auto_disabled = true
                remove_thumbnail_files()
                if clear then clear() end
                info(real_w or effective_w, real_h or effective_h)
                mp.msg.warn(string.format(
                    "Remote thumbnail disabled after %.1fs first-frame timeout", watchdog_timeout))
                return
            end
            if profile.retries > 0 then
                retry_spawn("no first frame")
            end
        end)
    end

    worker_generation = worker_generation + 1
    local generation = worker_generation
    worker_request_id = subprocess(args, true,
        function(success, result)
            if generation ~= worker_generation then return end
            worker_request_id = nil
            if spawn_waiting and (success == false or (result.status ~= 0 and result.status ~= -2)) then
                spawned = false
                spawn_waiting = false
                stop_spawn_watchdog()
                -- 子进程秒退通常就是 CDN 503/403，重启一次往往就能拿到别的节点。
                if retry_spawn("worker exited (status=" .. tostring(result and result.status) .. ")") then
                    return
                end
                mp.msg.error("mpv subprocess create failed")
                if not spawn_working then -- notify users of required configuration
                    if options.mpv_path == "mpv" then
                        if properties["current-vo"] == "libmpv" then
                            if options.mpv_path == mpv_path then -- attempt to locate ImPlay
                                mpv_path = "ImPlay"
                                spawn(time)
                            else -- ImPlay not in path
                                if os_name ~= "darwin" then
                                    force_disabled = true
                                    info(real_w or effective_w, real_h or effective_h)
                                end
                                mp.commandv("show-text", "thumbfast: ERROR! cannot create mpv subprocess", 5000)
                                mp.commandv("script-message-to", "implay", "show-message", "thumbfast initial setup", "Set mpv_path=PATH_TO_ImPlay in thumbfast config:\n" .. string.gsub(mp.command_native({"expand-path", "~~/script-opts/thumbfast.conf"}), "[/\\]", path_separator).."\nand restart ImPlay")
                            end
                        else
                            mp.commandv("show-text", "thumbfast: ERROR! cannot create mpv subprocess", 5000)
                        end
                    else
                        mp.commandv("show-text", "thumbfast: ERROR! cannot create mpv subprocess", 5000)
                        -- found ImPlay but not defined in config
                        mp.commandv("script-message-to", "implay", "show-message", "thumbfast", "Set mpv_path=PATH_TO_ImPlay in thumbfast config:\n" .. string.gsub(mp.command_native({"expand-path", "~~/script-opts/thumbfast.conf"}), "[/\\]", path_separator).."\nand restart ImPlay")
                    end
                end
            elseif success == true and (result.status == 0 or result.status == -2) then
                if not spawn_working and properties["current-vo"] == "libmpv" and options.mpv_path ~= mpv_path then
                    mp.commandv("script-message-to", "implay", "show-message", "thumbfast initial setup", "Set mpv_path=ImPlay in thumbfast config:\n" .. string.gsub(mp.command_native({"expand-path", "~~/script-opts/thumbfast.conf"}), "[/\\]", path_separator).."\nand restart ImPlay")
                end
                spawn_working = true
                spawn_waiting = false
                spawn_retry_count = 0
            else
                -- Worker died after it had already served frames (crash, OOM,
                -- server closed the connection). Without clearing `spawned`
                -- every later hover would keep writing into a dead socket and
                -- silently never produce another thumbnail.
                spawned = false
                spawn_waiting = false
                stop_spawn_watchdog()
                if show_thumbnail and not disabled then
                    retry_spawn("worker exited (status=" ..
                        tostring(result and result.status) .. ")")
                end
            end
        end,
        true
    )
end

local function run(command)
    if not spawned then return false end

    if options.direct_io then
        local hPipe = winapi.C.CreateFileW(winapi.socket_wc, winapi.GENERIC_WRITE, 0, nil, winapi.OPEN_EXISTING, winapi._createfile_pipe_flags, nil)
        if hPipe ~= winapi.INVALID_HANDLE_VALUE then
            local buf = command .. "\n"
            winapi.C.SetNamedPipeHandleState(hPipe, winapi.PIPE_NOWAIT, nil, nil)
            local success = winapi.C.WriteFile(hPipe, buf, #buf + 1, winapi._lpNumberOfBytesWritten, nil)
            winapi.C.CloseHandle(hPipe)
            return success
        end

        return false
    end

    local command_n = command.."\n"

    if os_name == "windows" then
        if file and file_bytes + #command_n >= 4096 then
            file:close()
            file = nil
            file_bytes = 0
        end
        if not file then
            file = io.open("\\\\.\\pipe\\"..options.socket, "r+b")
        end
    elseif pre_0_33_0 then
        subprocess({"/usr/bin/env", "sh", "-c", "echo '" .. command .. "' | socat - " .. options.socket})
        return true
    elseif not file then
        file = io.open(options.socket, "r+")
    end
    if file then
        local success, result = pcall(function()
            local position = file:seek("end")
            if position then file_bytes = position end
            if not file:write(command_n) then return false end
            return file:flush()
        end)
        if success and result then
            file_bytes = file_bytes + #command_n
            return true
        end

        pcall(function() file:close() end)
        file = nil
        file_bytes = 0
    end
    return false
end

stop_worker = function()
    -- Invalidate callbacks before aborting, so an old file's exit cannot reset
    -- the new worker. Abort also works when the child's IPC is not ready.
    worker_generation = worker_generation + 1
    if worker_request_id and mp.abort_async_command then
        mp.abort_async_command(worker_request_id)
    elseif spawned then
        run("quit")
    end
    worker_request_id = nil
    spawned = false
    spawn_waiting = false
    stop_spawn_watchdog()
    if spawn_retry_timer then spawn_retry_timer:kill(); spawn_retry_timer = nil end
    if file then pcall(function() file:close() end); file = nil end
    file_bytes = 0
end

---------------------------------------------------------------------------
-- Bilibili storyboard (videoshot) previews
--
-- The web player never decodes anything for its timeline preview: it fetches
-- `x/player/videoshot` (a 10x10 sprite of 480x270 tiles, ~333KB for 8 minutes)
-- and simply changes a background offset.  Doing the same here turns "seek +
-- HTTP range + keyframe decode" into "one pread", so no worker process and no
-- network round trip is needed per hover.
--
-- Pipeline: view API -> videoshot JSON -> sprite JPEG (cached forever) ->
-- raw BGRA sprite scaled to the current preview size (converted lazily, one
-- file per sprite, dropped when the file changes) -> overlay-add with a byte
-- offset and the sprite's row stride.
---------------------------------------------------------------------------
local SB_UA = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36"
local SB_REFERER = "https://www.bilibili.com/"
local SB_JSON_LIMIT = 1024 * 1024
local SB_SPRITE_LIMIT = 16 * 1024 * 1024

local sb = {
    state = "off", -- off | loading | ready | failed
    gen = 0,
    cid = nil,
    dir = nil,
    cols = 0,
    rows = 0,
    tile_w = 0,
    tile_h = 0,
    raw_w = 0,
    raw_h = 0,
    times = nil,
    urls = nil,
    raws = nil,
    converting = nil,
    current = nil,
}
local sb_published = nil
local sb_attach_timer = nil
local sb_fail

local function sb_root()
    local path = mp.command_native({"expand-path", "~~/cache/storyboard"})
    return type(path) == "string" and path or ""
end

local function sb_mkdir(dir)
    local info = mp.utils.file_info(dir)
    if info and info.is_dir then return true end
    if os_name == "windows" then return false end
    local result = mp.command_native({
        name = "subprocess", playback_only = false, capture_stdout = true,
        capture_size = 0, args = {"mkdir", "-p", dir},
    })
    return result and result.status == 0
end

local function sb_publish()
    mp.set_property_native("user-data/thumbnail-preview/storyboard",
        string.format("%s:%d", sb.state, sb.times and #sb.times or 0))
end

-- Only accept the CDN hosts Bilibili actually uses for storyboards.  The URL
-- comes from a remote JSON payload, so it must never be able to point curl at
-- an arbitrary host (nor at a file:// path).
local function sb_url_ok(url)
    if type(url) ~= "string" or #url > 2048 then return nil end
    local full = url:match("^//") and ("https:" .. url) or url
    if not full:match("^https://") then return nil end
    local host = full:match("^https://([^/]+)/")
    if not host then return nil end
    host = host:lower():gsub(":%d+$", "")
    if host:match("^[%w%.%-]+%.hdslb%.com$")
        or host:match("^[%w%.%-]+%.bilibili%.com$")
        or host:match("^[%w%.%-]+%.bilivideo%.com$") then
        return full
    end
    return nil
end

local function sb_read_json(path)
    local handle = io.open(path, "r")
    if not handle then return nil end
    local data = handle:read("*a")
    handle:close()
    if type(data) ~= "string" or #data == 0 or #data > SB_JSON_LIMIT then return nil end
    local ok, parsed = pcall(mp.utils.parse_json, data)
    return ok and type(parsed) == "table" and parsed or nil
end

local function sb_fresh(path, days)
    local info = mp.utils.file_info(path)
    if not info or not info.is_file then return false end
    return (os.time() - (info.mtime or 0)) < days * 86400
end

local function sb_fetch_json(url, callback)
    return mp.command_native_async({
        name = "subprocess", playback_only = true,
        args = {
            "curl", "-fsSL", "--compressed", "--max-time", "12",
            "--max-filesize", tostring(SB_JSON_LIMIT),
            "-A", SB_UA, "-e", SB_REFERER, url,
        },
        capture_stdout = true, capture_size = SB_JSON_LIMIT,
    }, function(success, result)
        if not success or not result or result.status ~= 0 then return callback(nil) end
        local ok, parsed = pcall(mp.utils.parse_json, result.stdout or "")
        callback(ok and type(parsed) == "table" and parsed or nil)
    end)
end

local function sb_fetch_file(url, path, callback)
    local tmp = path .. ".part"
    os.remove(tmp)
    return mp.command_native_async({
        name = "subprocess", playback_only = true,
        args = {
            "curl", "-fsSL", "--compressed", "--max-time", "20",
            "--max-filesize", tostring(SB_SPRITE_LIMIT),
            "-A", SB_UA, "-e", SB_REFERER, "-o", tmp, url,
        },
        capture_stdout = true, capture_size = 0,
    }, function(success, result)
        local info = mp.utils.file_info(tmp)
        if not success or not result or result.status ~= 0 or not info or not info.is_file
            or (info.size or 0) <= 0 then
            os.remove(tmp)
            return callback(false)
        end
        os.remove(path)
        callback(os.rename(tmp, path) ~= nil)
    end)
end

local function sb_sprite_path(sp)
    return string.format("%s/sp-%04d.jpg", sb.dir, sp)
end

local function sb_raw_path(sp)
    return string.format("%s/sp-%04d.bgra", sb.dir, sp)
end

local function sb_abort()
    sb.gen = sb.gen + 1
    sb.current = nil
    sb.converting = nil
end

local function sb_reset()
    if sb_attach_timer then sb_attach_timer:kill(); sb_attach_timer = nil end
    sb_abort()
    if sb.dir then
        -- Sprite JPEGs are small and worth keeping; the raw BGRA copies are
        -- 10-50MB each, so they never survive the file they belong to.
        for sp = 1, 64 do
            local path = sb_raw_path(sp)
            if (mp.utils.file_info(path) or {}).is_file then os.remove(path) end
        end
    end
    sb.state = "off"
    sb.cid, sb.dir = nil, nil
    sb.times, sb.urls, sb.raws, sb.converting = nil, nil, nil, nil
    sb_published = nil
    sb_publish()
end

local function sb_tile_size()
    local w, h = effective_w, effective_h
    if not w or not h or w < 32 or h < 32 then w, h = 320, 180 end
    w, h = math.floor(w + 0.5), math.floor(h + 0.5)
    w, h = math.max(2, w - w % 2), math.max(2, h - h % 2)
    return w, h
end

local function sb_apply_dims()
    local w, h = sb_tile_size()
    if sb.tile_w == w and sb.tile_h == h then return false end
    sb.tile_w, sb.tile_h = w, h
    sb.raw_w, sb.raw_h = sb.cols * w, sb.rows * h
    -- A different preview size changes the stride, so converted sprites are
    -- stale; they are deleted and rebuilt on the next hover.
    for sp = 1, 64 do
        local path = sb_raw_path(sp)
        if (mp.utils.file_info(path) or {}).is_file then os.remove(path) end
    end
    sb.raws = {}
    sb_published = nil
    return true
end

local function sb_convert_sprite(sp, gen, callback)
    local tmp = sb_raw_path(sp) .. ".tmp"
    os.remove(tmp)
    mp.command_native_async({
        name = "subprocess", playback_only = true,
        args = {
            "ffmpeg", "-v", "error", "-y", "-i", sb_sprite_path(sp),
            "-vf", string.format("scale=%d:%d:flags=bicubic", sb.raw_w, sb.raw_h),
            "-pix_fmt", "bgra", "-f", "rawvideo", tmp,
        },
        capture_stdout = true, capture_size = 0,
    }, function(success, result)
        if gen ~= sb.gen then os.remove(tmp); return end
        local info = mp.utils.file_info(tmp)
        local expected = sb.raw_w * sb.raw_h * 4
        if not success or not result or result.status ~= 0 or not info or not info.is_file
            or (info.size or 0) ~= expected then
            os.remove(tmp)
            return callback(false)
        end
        -- rename() replaces the old sprite atomically: the previous preview
        -- keeps reading either the old or the new file, never a missing one.
        callback(os.rename(tmp, sb_raw_path(sp)) ~= nil)
    end)
end

local function sb_mark_ready()
    -- uosc only draws the timeline card while `ready` is true (thumbfast-info),
    -- so the storyboard has to publish readiness like the decoder path does.
    if preview_ready then return end
    preview_ready = true
    info(real_w or sb.tile_w, real_h or sb.tile_h)
end

local function sb_draw(sp, col, row, w, h)
    if not show_thumbnail or x == nil then return end
    local path = sb.raws and sb.raws[sp]
    if not path then return end
    local offset = (row * sb.tile_h * sb.raw_w + col * sb.tile_w) * 4
    local command = {"overlay-add", options.overlay_id, x, y, path, offset, "bgra", w, h, sb.raw_w * 4}
    if pre_0_30_0 then
        mp.command_native(command)
    else
        mp.command_native_async(command, function() end)
    end
end

local sb_request_sprite

local function sb_sprite_ready(sp, gen)
    if sb.converting then sb.converting[sp] = nil end
    if gen ~= sb.gen or sb.state ~= "ready" then return end
    local info = mp.utils.file_info(sb_raw_path(sp))
    if not info or not info.is_file or (info.size or 0) ~= sb.raw_w * sb.raw_h * 4 then return end
    sb.raws = sb.raws or {}
    sb.raws[sp] = sb_raw_path(sp)

    -- Keep the current sprite plus one neighbour on disk at most.
    local count = 0
    local drop = {}
    for other in pairs(sb.raws) do
        count = count + 1
        if other ~= sp then drop[#drop + 1] = other end
    end
    if count > 2 then
        table.sort(drop)
        for i = 1, #drop - 1 do
            os.remove(sb_raw_path(drop[i]))
            sb.raws[drop[i]] = nil
        end
    end

    local current = sb.current
    if current and current.sp == sp and show_thumbnail and x ~= nil then
        sb_mark_ready()
        sb_draw(sp, current.col, current.row, sb.tile_w, sb.tile_h)
    end
end

sb_request_sprite = function(sp)
    local gen = sb.gen
    if sb.converting and sb.converting[sp] then return end
    sb.converting = sb.converting or {}
    sb.converting[sp] = true

    local function convert()
        sb_convert_sprite(sp, gen, function() sb_sprite_ready(sp, gen) end)
    end
    local info = mp.utils.file_info(sb_sprite_path(sp))
    if info and info.is_file and (info.size or 0) > 0 then return convert() end

    local url = sb_url_ok(sb.urls and sb.urls[sp])
    if not url then
        sb.converting[sp] = nil
        return
    end
    sb_fetch_file(url, sb_sprite_path(sp), function(ok)
        if gen ~= sb.gen then return end
        if not ok then
            if sb.converting then sb.converting[sp] = nil end
            return
        end
        convert()
    end)
end

local function sb_tile_at(time)
    local times = sb.times
    if not times then return nil end
    if #times == 0 or time < times[1] then return 1 end
    local low, high = 1, #times
    while low < high do
        local mid = math.floor((low + high + 1) / 2)
        if times[mid] <= time then low = mid else high = mid - 1 end
    end
    return low
end

local function sb_use(time, script)
    if sb.state ~= "ready" or not sb.times or #sb.times == 0 or x == nil then return false end
    local index = sb_tile_at(time)
    if not index then return false end

    sb_apply_dims()
    local w, h = sb.tile_w, sb.tile_h
    real_w, real_h = w, h
    local signature = w .. "x" .. h
    if sb_published ~= signature then
        sb_published = signature
        info(w, h)
    end

    local per = sb.cols * sb.rows
    local sp = math.floor((index - 1) / per) + 1
    local within = (index - 1) % per
    sb.current = {sp = sp, col = within % sb.cols, row = math.floor(within / sb.cols), index = index}

    local path = sb.raws and sb.raws[sp]
    local file_info = path and mp.utils.file_info(path)
    if file_info and file_info.is_file and (file_info.size or 0) == sb.raw_w * sb.raw_h * 4 then
        sb_mark_ready()
    else
        -- Keep the previous preview and the card on screen while the next
        -- sprite is being fetched/converted; sb_sprite_ready redraws it.
        sb_request_sprite(sp)
    end
    sb_draw(sp, sb.current.col, sb.current.row, w, h)
    return true
end

local function sb_start(meta, gen)
    if gen ~= sb.gen then return end
    sb.dir = string.format("%s/%d", sb_root(), meta.cid)
    if not sb_mkdir(sb.dir) then return sb_fail("cannot create cache dir", gen) end
    sb.cid = meta.cid
    sb.state = "loading"
    sb_publish()

    sb_fetch_json(string.format(
        "https://api.bilibili.com/x/player/videoshot?aid=%d&cid=%d&index=1", meta.aid, meta.cid),
    function(data)
        if gen ~= sb.gen then return end
        local body = data and data.code == 0 and type(data.data) == "table" and data.data or nil
        local cols = body and tonumber(body.img_x_len)
        local rows = body and tonumber(body.img_y_len)
        local tw = body and tonumber(body.img_x_size)
        local th = body and tonumber(body.img_y_size)
        local images = body and type(body.image) == "table" and body.image or nil
        if not (cols and rows and tw and th and images and #images > 0 and #images <= 64) then
            return sb_fail("videoshot unavailable", gen)
        end
        local urls = {}
        for i = 1, #images do
            urls[i] = sb_url_ok(images[i])
            if not urls[i] then return sb_fail("unexpected sprite host", gen) end
        end

        -- The API repeats the first timestamp as a leading filler entry: for a
        -- 208s video it returns [0,0,5,...,205] for 42 tiles.  Drop that one
        -- entry so tile N maps to times[N]; verified against decoded frames at
        -- 0/5/.../35s (MAE 3-5, next best tile >= 28).
        local capacity = #images * cols * rows
        local times = {}
        local raw_index = type(body.index) == "table" and body.index or {}
        for i = 2, math.min(#raw_index, capacity + 1) do
            local value = tonumber(raw_index[i])
            if not value then break end
            times[#times + 1] = value
        end
        local valid = #times > 0 and times[1] == 0
        for i = 2, #times do
            if times[i] < times[i - 1] then valid = false break end
        end
        if not valid then
            -- Fall back to the uniform 5s grid the encoder uses for most videos.
            local duration = mp.get_property_number("duration", 0)
            local count = math.min(capacity, math.max(1, math.floor(duration / 5) + 1))
            times = {}
            for i = 1, count do times[i] = (i - 1) * 5 end
        end

        sb.cols, sb.rows = cols, rows
        sb.times, sb.urls = times, urls
        sb.raws, sb.converting = {}, nil
        sb.tile_w, sb.tile_h = 0, 0
        sb_apply_dims()
        sb.state = "ready"
        sb_publish()
        mp.msg.info(string.format("storyboard: cid=%d %dx%d tiles, %d entries, tile %dx%d",
            sb.cid, cols, rows, #times, sb.tile_w, sb.tile_h))
        -- The decode worker is no longer needed for this file.
        if spawned then stop_worker() end
        -- Warm the sprite under the current playback position.
        local position = mp.get_property_number("time-pos", 0)
        local index = sb_tile_at(position) or 1
        sb_request_sprite(math.floor((index - 1) / (cols * rows)) + 1)
    end)
end

sb_fail = function(reason, gen)
    if gen and gen ~= sb.gen then return end
    sb.state = "failed"
    sb_publish()
    mp.msg.info("storyboard: " .. tostring(reason))
end

local function sb_meta_ready(meta, gen)
    if gen ~= sb.gen then return end
    if type(meta) ~= "table" or not tonumber(meta.aid) or not tonumber(meta.cid) then
        return sb_fail("missing aid/cid", gen)
    end
    sb_start({aid = math.floor(tonumber(meta.aid)), cid = math.floor(tonumber(meta.cid))}, gen)
end

local function sb_attach()
    local cache_root = sb_root()
    if not sb_mkdir(cache_root) then return sb_fail("cannot create cache root", sb.gen) end

    local canonical = mp.get_property_native("user-data/online-media/canonical-url") or ""
    local path = mp.get_property("path") or ""
    local bvid = canonical:match("/video/(BV%w+)") or path:match("(BV%w%w%w%w%w%w%w%w%w%w)")
    if not bvid or #bvid ~= 12 then return sb_fail("no bvid", sb.gen) end
    local part = tonumber(canonical:match("[?&]p=(%d+)")) or tonumber(path:match("[?&]p=(%d+)")) or 1

    local gen = sb.gen
    local meta_path = string.format("%s/%s-p%d.json", cache_root, bvid, part)
    local cached = sb_read_json(meta_path)
    if cached and cached.aid and cached.cid and sb_fresh(meta_path, 7) then
        return sb_meta_ready(cached, gen)
    end

    sb_fetch_json("https://api.bilibili.com/x/web-interface/view?bvid=" .. bvid, function(data)
        if gen ~= sb.gen then return end
        local body = data and data.code == 0 and type(data.data) == "table" and data.data or nil
        if not body then return sb_fail("view api failed", gen) end
        local pages = type(body.pages) == "table" and body.pages or {}
        local page = pages[part] or pages[1]
        local cid = page and tonumber(page.cid)
        if not cid then return sb_fail("no cid for part " .. tostring(part), gen) end
        local meta = {aid = math.floor(tonumber(body.aid)), cid = math.floor(cid)}
        local handle = io.open(meta_path, "w")
        if handle then
            handle:write(mp.utils.format_json(meta, {indent = ""}))
            handle:close()
        end
        sb_meta_ready(meta, gen)
    end)
end

local function sb_schedule_attach()
    if options.storyboard ~= "yes" or os_name == "windows" then return end
    if sb_attach_timer then sb_attach_timer:kill() end
    sb_attach_timer = mp.add_timeout(0.8, function()
        sb_attach_timer = nil
        if disabled or sb.state == "ready" then return end
        local content_type = mp.get_property_native("user-data/online-media/content-type") or ""
        if content_type == "live" then return end
        local canonical = mp.get_property_native("user-data/online-media/canonical-url") or ""
        local path = mp.get_property("path") or ""
        local platform = mp.get_property_native("user-data/online-media/platform") or ""
        if not (canonical:find("bilibili.com", 1, true) or path:find("bilibili.com", 1, true)
            or platform:match("^bilibili")) then
            return
        end
        sb.gen = sb.gen + 1
        sb_attach()
    end)
end

local function draw(w, h, script)
    if sb.state == "ready" then return end
    if not w or not show_thumbnail or not preview_ready then return end
    if x ~= nil then
        if pre_0_30_0 then
            mp.command_native({"overlay-add", options.overlay_id, x, y, options.thumbnail..".bgra", 0, "bgra", w, h, (4*w)})
        else
            mp.command_native_async({"overlay-add", options.overlay_id, x, y, options.thumbnail..".bgra", 0, "bgra", w, h, (4*w)}, function() end)
        end
    elseif script then
        local json, err = mp.utils.format_json({width=w, height=h, x=x, y=y, socket=options.socket, thumbnail=options.thumbnail, overlay_id=options.overlay_id})
        mp.commandv("script-message-to", script, "thumbfast-render", json)
    end
end

local function remove_overlay()
    if script_name then return end
    if pre_0_30_0 then
        mp.command_native({"overlay-remove", options.overlay_id})
    else
        mp.command_native_async({"overlay-remove", options.overlay_id}, function() end)
    end
end

local function real_res(req_w, req_h, filesize)
    local count = filesize / 4
    local diff = (req_w * req_h) - count

    if (properties["video-params"] and properties["video-params"]["rotate"] or 0) % 180 == 90 then
        req_w, req_h = req_h, req_w
    end

    local w, h
    if diff == 0 then
        w, h = req_w, req_h
    else
        local threshold = 5 -- throw out results that change too much
        local long_side, short_side = req_w, req_h
        if req_h > req_w then
            long_side, short_side = req_h, req_w
        end
        for a = short_side, short_side - threshold, -1 do
            if count % a == 0 then
                local b = count / a
                -- b must stay close to the long side in both directions;
                -- otherwise a row-stride mismatch can masquerade as a valid
                -- geometry and the overlay is read with the wrong width.
                if math.abs(long_side - b) < threshold then
                    if req_h < req_w then w, h = b, a else w, h = a, b end
                    break
                end
            end
        end
    end

    -- Never display an odd-sized BGRA buffer: its 4*w stride is misaligned
    -- for the overlay renderer and produces horizontal corruption.
    if not w or not h or w % 2 ~= 0 or h % 2 ~= 0 then return nil end
    return w, h
end

local function move_file(from, to)
    if os_name == "windows" then
        os.remove(to)
    end
    -- move the file because it can get overwritten while overlay-add is reading it, and crash the player
    os.rename(from, to)
end

local function seek(fast)
    if last_seek_time then
        return run("async seek " .. last_seek_time
            .. (fast and " absolute+keyframes" or " absolute+exact"))
    end
    return false
end

local seek_period = 3/60
local seek_retry_timeout = 10
local seek_retry_deadline = 0
local latest_request_at = 0
local pending_fast_seek = false
local pending_exact_seek = false
local seek_timer

local function seek_retry_expired()
    if not spawned or disabled then
        seek_timer:kill()
        return true
    end
    if seek_retry_deadline > 0 and mp.get_time() >= seek_retry_deadline then
        seek_timer:kill()
        mp.msg.warn("thumbnail seek IPC was not ready after " .. seek_retry_timeout .. " seconds")
        return true
    end
    return false
end

seek_timer = mp.add_periodic_timer(seek_period, function()
    if pending_fast_seek then
        if seek(true) then
            pending_fast_seek = false
        else
            seek_retry_expired()
        end
        return
    end

    local stable_for = mp.get_time() - latest_request_at
    local exact_seek_delay = source_profile().exact_seek_delay
    if pending_exact_seek and (not allow_fast_seek
        or stable_for >= exact_seek_delay) then
        if seek(false) then
            pending_exact_seek = false
            seek_timer:kill()
        else
            seek_retry_expired()
        end
    end
end)
seek_timer:kill()

local function request_seek()
    latest_request_at = mp.get_time()
    seek_retry_deadline = mp.get_time() + seek_retry_timeout
    pending_fast_seek = allow_fast_seek
    pending_exact_seek = true
    if seek_timer:is_enabled() then
        -- The periodic timer coalesces rapid pointer movement into one latest
        -- seek per tick.  `seek()` reads last_seek_time at dispatch time.
        return
    end

    seek_timer:resume()
    if pending_fast_seek then
        if seek(true) then pending_fast_seek = false end
    else
        if seek(false) then
            pending_exact_seek = false
            seek_timer:kill()
        end
    end
end

local function check_new_thumb()
    -- the slave might start writing to the file after checking existance and
    -- validity but before actually moving the file, so move to a temporary
    -- location before validity check to make sure everything stays consistant
    -- and valid thumbnails don't get overwritten by invalid ones
    local tmp = options.thumbnail..".tmp"
    move_file(options.thumbnail, tmp)
    local finfo = mp.utils.file_info(tmp)
    if not finfo then return false end
    spawn_waiting = false
    stop_spawn_watchdog()
    local w, h = real_res(effective_w, effective_h, finfo.size)
    if w then -- only accept valid thumbnails
        move_file(tmp, options.thumbnail..".bgra")
        stop_spawn_watchdog()
        spawn_retry_count = 0
        first_frame_ok = true

        real_w, real_h = w, h
        local became_ready = show_thumbnail and not preview_ready
        if became_ready then preview_ready = true end
        if real_w and (real_w ~= last_real_w or real_h ~= last_real_h) then
            last_real_w, last_real_h = real_w, real_h
            info(real_w, real_h)
        elseif became_ready then
            info(real_w, real_h)
        end
        if not show_thumbnail then
            file_timer:kill()
        end
        return true
    end

    return false
end

file_timer = mp.add_periodic_timer(file_check_period, function()
    if check_new_thumb() then
        draw(real_w, real_h, script_name)
    end
end)
file_timer:kill()

clear = function()
    file_timer:kill()
    seek_timer:kill()
    if options.quit_after_inactivity > 0 then
        if show_thumbnail or activity_timer:is_enabled() then
            activity_timer:kill()
        end
        activity_timer:resume()
    end
    last_seek_time = nil
    show_thumbnail = false
    pending_fast_seek = false
    pending_exact_seek = false
    if preview_ready then
        preview_ready = false
        info(real_w or effective_w, real_h or effective_h)
    end
    last_x = nil
    last_y = nil
    remove_overlay()
end

local function quit()
    activity_timer:kill()
    if show_thumbnail then
        activity_timer:resume()
        return
    end
    stop_worker()
    real_w, real_h = nil, nil
    clear()
end

activity_timer = mp.add_timeout(options.quit_after_inactivity, quit)
activity_timer:kill()

local function thumb(time, r_x, r_y, script)
    if is_external_player_proxy() then
        if disable_reason ~= "external-player-proxy-protected" then
            stop_worker()
            info(real_w or effective_w, real_h or effective_h)
        end
        return
    end
    if disabled then return end

    time = tonumber(time)
    if time == nil then return end

    if r_x == "" or r_y == "" then
        x, y = nil, nil
    else
        x, y = math.floor(r_x + 0.5), math.floor(r_y + 0.5)
    end

    script_name = script
    local first_show = not show_thumbnail
    if last_x ~= x or last_y ~= y or not show_thumbnail then
        show_thumbnail = true
        last_x = x
        last_y = y
        if first_show then
            -- A prewarmed thumbnail belongs to the current playback position,
            -- not necessarily the newly requested timeline position. Keep it
            -- hidden until the thumbnailer has produced the requested frame.
            preview_ready = false
            info(real_w or effective_w, real_h or effective_h)
        else
            draw(real_w, real_h, script)
        end
    end

    if sb.state == "ready" then
        if x == nil then
            -- uosc hides the card with `clear`; a bare hide must not fall
            -- through to the decoder path and spawn a worker instead.
            show_thumbnail = false
            remove_overlay()
            return
        end
        show_thumbnail = true
        if sb_use(time, script) then return end
    end

    if options.quit_after_inactivity > 0 then
        if show_thumbnail or activity_timer:is_enabled() then
            activity_timer:kill()
        end
        activity_timer:resume()
    end

    local same_time = time == last_seek_time
    if not file_timer:is_enabled() then file_timer:resume() end
    if same_time then return end
    last_seek_time = time
    if not spawned then spawn(time) end
    request_seek()
end

local function watch_changes()
    if not dirty or not properties["video-out-params"] then return end
    dirty = false

    local old_w = effective_w
    local old_h = effective_h
    local vout_gamma = properties["video-out-params"] and properties["video-out-params"]["gamma"] or nil
    calc_dimensions()

    local vf_reset = vf_string(filters_reset)
    local rotate = properties["video-rotate"] or 0
    local dovi = is_dolby_vision()
    local hdr_preview = is_hdr_thumbnail()

    local resized = old_w ~= effective_w or
        old_h ~= effective_h or
        last_vf_reset ~= vf_reset or
        (last_rotate % 180) ~= (rotate % 180) or
        par ~= last_par or
        dovi ~= last_is_dolby_vision or
        hdr_preview ~= last_hdr_preview

    if resized then
        last_rotate = rotate
        info(effective_w, effective_h)
    elseif last_has_vid ~= has_vid and has_vid ~= 0 then
        info(effective_w, effective_h)
    elseif vout_gamma ~= last_vout_gamma then
        info(effective_w, effective_h)
    end

    if spawned then
        if resized then
            -- mpv doesn't allow us to change output size
            local seek_time = last_seek_time
            local remote_first_frame_pending = show_thumbnail
                and source_profile().name ~= "local" and not preview_ready
            stop_worker()
            if remote_first_frame_pending then
                -- Some network streams report their final dimensions only after
                -- the first probe.  Keep the user's request and its watchdog
                -- alive while rebuilding the worker; otherwise this internal
                -- resize looks like a manual close and can leave the helper
                -- running forever without ever drawing a thumbnail.
                remove_thumbnail_files()
            else
                clear()
            end
            spawn(seek_time or mp.get_property_number("time-pos", 0))
            file_timer:resume()
            if remote_first_frame_pending and seek_time ~= nil then
                request_seek()
            end
        else
            if rotate ~= last_rotate then
                run("set video-rotate "..rotate)
            end
            local vf_runtime = vf_string(filters_runtime)
            if vf_runtime ~= last_vf_runtime then
                run("vf set "..vf_string(filters_all, true))
                last_vf_runtime = vf_runtime
            end
        end
    else
        last_vf_runtime = vf_string(filters_runtime)
    end

    local profile_name = source_profile().name
    if profile_name ~= last_profile_name then
        -- 片源身份会中途变化（本地打开后再走 AList 连接池），状态栏与
        -- source/profile 需要跟着换，否则按旧档位显示。
        last_profile_name = profile_name
        info(effective_w, effective_h)
    end

    last_vf_reset = vf_reset
    last_rotate = rotate
    last_par = par
    last_is_dolby_vision = dovi
    last_hdr_preview = hdr_preview
    last_vout_gamma = vout_gamma
    last_has_vid = has_vid

    if not spawned and not disabled and not prewarm_started
        and source_profile().prewarm
        -- Bilibili attaches its storyboard within a second; spawning a decode
        -- worker first would open an extra connection and then be killed.
        and sb.state ~= "loading" and sb.state ~= "ready" then
        local params = properties["video-params"]
        local gamma = type(params) == "table" and tostring(params["gamma"] or "") or ""
        if gamma == "" then return end

        local delay = is_hdr_thumbnail()
            and math.max(0, tonumber(options.hdr_prewarm_delay) or 1.2) or 0
        if delay > 0 then
            if not prewarm_timer then
                prewarm_timer = mp.add_timeout(delay, function()
                    prewarm_timer = nil
                    if not spawned and not disabled
                        and source_profile().prewarm and not prewarm_started then
                        spawn(mp.get_property_number("time-pos", 0))
                        file_timer:resume()
                    end
                end)
            end
        else
            spawn(mp.get_property_number("time-pos", 0))
            file_timer:resume()
        end
    end
end

local function update_property(name, value)
    properties[name] = value
end

local function update_property_dirty(name, value)
    properties[name] = value
    dirty = true
end

local function update_tracklist(name, value)
    -- current-tracks shim
    for _, track in ipairs(value) do
        if track.type == "video" and track.selected then
            properties["current-tracks/video"] = track
            dirty = true
            return
        end
    end
end

local function sync_changes(prop, val)
    update_property(prop, val)
    if val == nil then return end

    if type(val) == "boolean" then
        if prop == "vid" then
            has_vid = 0
            last_has_vid = 0
            info(effective_w, effective_h)
            clear()
            return
        end
        val = val and "yes" or "no"
    end

    if prop == "vid" then
        has_vid = 1
    end

    if not spawned then return end

    run("set "..prop.." "..val)
    dirty = true
end

local function file_load()
    sb_reset()
    stop_worker()
    dirty = true
    if prewarm_timer then
        prewarm_timer:kill()
        prewarm_timer = nil
    end
    remove_inherited_options()
    clear()
    spawned = false
    prewarm_started = false
    spawn_retry_count = 0
    real_w, real_h = nil, nil
    last_real_w, last_real_h = nil, nil
    last_seek_time = nil
    preview_ready = false
    first_frame_ok = false
    remote_auto_disabled = false
    disable_reason = ""
    if info_timer then
        info_timer:kill()
        info_timer = nil
    end

    calc_dimensions()
    info(effective_w, effective_h)
    sb_schedule_attach()
end

local function shutdown()
    if prewarm_timer then
        prewarm_timer:kill()
        prewarm_timer = nil
    end
    sb_reset()
    stop_worker()
    remove_thumbnail_files()
    remove_inherited_options()
    if os_name ~= "windows" then
        os.remove(options.socket)
        os.remove(options.socket..".run")
    end
end

local function on_duration(prop, val)
    allow_fast_seek = options.fast_seek and (val or 30) >= 30
end

mp.observe_property("current-tracks/video", "native", function(name, value)
    if pre_0_33_0 then
        mp.unobserve_property(update_tracklist)
        pre_0_33_0 = false
    end
    update_property_dirty(name, value)
end)

mp.observe_property("track-list", "native", update_tracklist)
mp.observe_property("display-hidpi-scale", "native", update_property_dirty)
mp.observe_property("video-out-params", "native", update_property_dirty)
mp.observe_property("video-params", "native", update_property_dirty)
mp.observe_property("vf", "native", update_property_dirty)
mp.observe_property("tone-mapping", "native", update_property_dirty)
mp.observe_property("cache", "native", update_property)
mp.observe_property("demuxer-via-network", "native", update_property)
mp.observe_property('demuxer-cache-state', 'native', update_property)
mp.observe_property("stream-open-filename", "native", update_property)
mp.observe_property("user-data/network-connections/playing", "native", update_property_dirty)
mp.observe_property("user-data/online-media/content-type", "native", update_property_dirty)
mp.observe_property("seekable", "native", update_property_dirty)
mp.observe_property("macos-app-activation-policy", "native", update_property)
mp.observe_property("current-vo", "native", update_property)
mp.observe_property("video-rotate", "native", update_property)
mp.observe_property("path", "native", update_property)
mp.observe_property("vid", "native", sync_changes)
mp.observe_property("edition", "native", sync_changes)
mp.observe_property("duration", "native", on_duration)

mp.register_script_message("thumb", thumb)
mp.register_script_message("clear", clear)

mp.register_event("file-loaded", file_load)
mp.register_event("start-file", function()
    sb_reset()
    stop_worker()
    if prewarm_timer then prewarm_timer:kill(); prewarm_timer = nil end
    clear()
    disabled = true
end)
mp.register_event("end-file", function()
    sb_reset()
    stop_worker()
    if prewarm_timer then prewarm_timer:kill(); prewarm_timer = nil end
    clear()
    disabled = true
end)
mp.register_event("shutdown", shutdown)

mp.register_idle(watch_changes)
