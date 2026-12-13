-- Original by Scheliux, Dragoner7 which was ported from Ruin0x11
-- Adapted to webp by DonCanjas
-- Modify_: https://github.com/dyphire/mpv-scripts
--
-- Create animated webps or gifs with mpv
-- Requires ffmpeg.
-- Adapted from https://github.com/Scheliux/mpv-gif-generator
--
-- 用法：
--   w        循环标记：第 1 次设开始，第 2 次设结束并生成一个区间，
--            第 3 次设下一个区间的开始，依此类推（可连续标记多个区间）
--   Ctrl+w   依次导出全部已标记区间（GIF/WebP）
--   Ctrl+W   同上，并把当前字幕烧录进动图
--
-- WebP/GIF 会根据目标文件大小，结合区间时长、分辨率、帧率动态调整
-- 输出尺寸、帧率与编码质量（GIF 另调调色板颜色数和抖动方式）；
-- 编码后若仍超出目标，会按实测大小继续压缩重试（最多 max_attempts 次）。
-- 将 target_size_kb 设为 0 可关闭大小限制，退回固定分辨率/帧率行为。

require 'mp.options'
local msg = require 'mp.msg'
local utils = require "mp.utils"

local options = {
    type = "webp",            -- webp 或 gif
    ffmpeg_path = "ffmpeg",
    dir = "~~desktop/",
    rez = 600,                -- 最大输出宽度（竖屏视频按最大高度处理）
    fps = 15,
    lossless = 0,             -- 仅 webp
    quality = 90,             -- 仅 webp
    compression_level = 6,    -- 仅 webp
    loop = 0,
    -- 动图大小控制（target_size_kb=0 表示不限制）
    target_size_kb = 8000,
    max_attempts = 3,         -- 最多编码次数（含首次）
    min_fps = 8,              -- 压缩时允许的最低帧率
    min_dimension = 160,      -- 压缩时允许的最小宽/高
    gif_max_colors = 256,     -- 初始调色板颜色数（2-256）
    gif_dither = "sierra2_4a",
}

read_options(options)

local ext, text
if options.type == "webp" then
    ext = "webp"
    text = "WebP"
else
    ext = "gif"
    text = "GIF"
end

-- fps 合法性
local base_fps = options.fps
if not base_fps or base_fps < 1 or base_fps >= 30 then
    base_fps = 15
end

local is_gif = options.type ~= "webp"
local target_bytes = math.max(0, (options.target_size_kb or 0)) * 1024
local min_dim = math.max(16, options.min_dimension or 160)
local min_fps = math.max(1, options.min_fps or 8)
local max_attempts = math.max(1, options.max_attempts or 3)

local is_windows = package.config:sub(1, 1) == "\\"

-- 输出目录
local output_directory = mp.command_native({ "expand-path", options.dir })
if output_directory ~= '' then
    local meta = utils.file_info(output_directory)
    if not meta or not meta.is_dir then
        local args = is_windows
            and { 'powershell', '-NoProfile', '-Command',
                  '[IO.Directory]::CreateDirectory($args[0]) | Out-Null', output_directory }
            or { 'mkdir', '-p', output_directory }
        local res = mp.command_native({ name = "subprocess", capture_stdout = true,
                                        playback_only = false, args = args })
        if res.status ~= 0 then
            msg.error("Failed to create animated save directory " .. output_directory ..
                      ". Error: " .. (res.error or "unknown"))
            return
        end
    end
end

-- 已完成的区间 { start = 秒, finish = 秒 }
local marks = {}
-- 已按下第一次 w、尚未设置结束的开始时间
local pending_start = nil

local export_queue = nil
local export_index = 0
local export_total = 0
local export_failed = 0
local export_burn_subtitles = false

local function is_protocol(path)
    return type(path) == 'string' and
        (path:find('^%a[%w.+-]-://') ~= nil or path:find('^%a[%w.+-]-:%?') ~= nil)
end

local function file_exists(name)
    local f = io.open(name, "r")
    if f ~= nil then io.close(f) return true end
    return false
end

local function even(n)
    n = math.floor(n / 2) * 2
    if n < 2 then n = 2 end
    return n
end

local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function clock(t)
    t = math.max(0, t or 0)
    local m = math.floor(t / 60)
    local s = t - m * 60
    if m > 0 then
        return string.format("%d:%05.2f", m, s)
    end
    return string.format("%.2f", s)
end

local function esc_for_sub(s)
    s = string.gsub(s, "\\", "/")
    s = string.gsub(s, '"', '\\"')
    s = string.gsub(s, ":", "\\:")
    s = string.gsub(s, "'", "\\'")
    s = string.gsub(s, "%[", "\\%[")
    s = string.gsub(s, "%]", "\\%]")
    return s
end

-- 视频显示尺寸：优先使用 video-params 的 DAR
local function video_geometry()
    local vp = mp.get_property_native("video-params")
    local w = vp and vp.w or mp.get_property_number("width")
    local h = vp and vp.h or mp.get_property_number("height")
    local aspect = vp and vp.aspect or mp.get_property_number("video-params/aspect")
    if not w or not h or w <= 0 or h <= 0 then
        return nil
    end
    if not aspect or aspect <= 0 then
        aspect = w / h
    end
    return { w = w, h = h, aspect = aspect }
end

local function source_fps()
    local f = mp.get_property_number("container-fps")
        or mp.get_property_number("video-params/fps")
    if f and f > 0 then
        return f
    end
    return nil
end

-- 依据 DAR 与 rez 得到未压缩的基准尺寸
local function base_dimensions(geom)
    local rez = tonumber(options.rez) or 600
    local w, h
    if rez > 0 then
        if geom.aspect >= 1 then
            -- 横屏：限制宽度
            w = rez
            h = rez / geom.aspect
        else
            -- 竖屏：限制高度，避免宽度被拉得过大
            h = rez
            w = rez * geom.aspect
        end
    else
        w = geom.w
        h = w / geom.aspect
    end
    return even(w), even(h)
end

-- 为某个区间计算初始压缩参数
local function plan_initial(geom, duration)
    local fps = base_fps
    local sfps = source_fps()
    if sfps then
        fps = math.min(fps, sfps)
    end
    fps = math.max(1, math.floor(fps + 0.5))

    local bw, bh = base_dimensions(geom)
    local w, h = bw, bh
    local colors = clamp(math.floor(options.gif_max_colors or 256), 2, 256)
    local dither = options.gif_dither or "sierra2_4a"
    local quality = tonumber(options.quality) or 85

    if target_bytes <= 0 or duration <= 0 then
        return { w = w, h = h, fps = fps, colors = colors, dither = dither,
                 quality = quality }
    end

    -- 初始保守估计（字节/像素/帧）：
    -- GIF 开启抖动约 0.12；WebP 有损约 0.08，无损约 0.15
    local bpp
    if is_gif then
        bpp = 0.12
    elseif tonumber(options.lossless) == 1 then
        bpp = 0.15
    else
        bpp = 0.08
    end
    while true do
        local frames = math.max(1, duration * fps)
        local area_budget = target_bytes / (frames * bpp)
        local area = w * h
        local scale = area > area_budget and math.sqrt(area_budget / area) or 1
        local nw = even(w * scale)
        local nh = even(h * scale)
        if math.min(nw, nh) >= min_dim or fps <= min_fps then
            w, h = nw, nh
            break
        end
        -- 分辨率已到下限仍放不下，用降低帧率换取空间
        fps = math.max(min_fps, math.floor(fps * 0.75))
    end

    -- 预算特别紧时改用 bayer 抖动，减少噪声带来的码率
    if is_gif and w * h < bw * bh * 0.35 then
        dither = "bayer:bayer_scale=5"
        colors = math.min(colors, 128)
    end

    return { w = w, h = h, fps = fps, colors = colors, dither = dither,
             quality = quality }
end

-- 编码超限后按实测大小调整
local function plan_shrink(job, actual_size)
    local ratio = target_bytes / math.max(1, actual_size)
    local fps = job.fps
    local scale = math.sqrt(ratio) * 0.93

    local nw = even(job.w * scale)
    local nh = even(job.h * scale)

    -- 已经缩到下限：优先降帧率（大小近似与帧率成正比）
    if nw < min_dim or nh < min_dim then
        if fps > min_fps then
            local new_fps = math.max(min_fps, math.floor(fps * ratio + 0.5))
            if new_fps >= fps then new_fps = fps - 1 end
            local frames_ratio = new_fps / fps
            fps = math.max(min_fps, new_fps)
            local rest = ratio / frames_ratio
            local s2 = math.sqrt(rest) * 0.93
            nw = even(job.w * s2)
            nh = even(job.h * s2)
        end
        -- 不再缩小，保持宽高比；由最终提示说明仍超出目标
        if nw < min_dim or nh < min_dim then
            nw, nh = job.w, job.h
        end
    end

    job.w, job.h = nw, nh
    job.fps = fps
    if is_gif then
        -- 降低颜色数/切换低噪声抖动，帮助进一步压缩
        job.colors = math.max(64, math.floor(job.colors / 2))
        if job.colors <= 128 then
            job.dither = "bayer:bayer_scale=5"
        end
    elseif tonumber(options.lossless) ~= 1 then
        -- WebP 有损：同步降低质量；无损时质量参数无效，仅靠尺寸/帧率
        job.quality = math.max(30, math.floor((job.quality or 85) * 0.82))
    end
end

local function build_filter(job, burn_subtitles, pathname)
    local chain = string.format(
        "fps=%g,scale=%d:%d:flags=lanczos,setsar=1",
        job.fps, job.w, job.h)

    if burn_subtitles and pathname then
        chain = chain .. string.format(",subtitles='%s':si=%s",
                                       esc_for_sub(pathname), job.sub_index or 0)
    end

    if is_gif then
        chain = chain .. string.format(
            ",split[s0][s1];[s0]palettegen=max_colors=%d:stats_mode=diff[p];" ..
            "[s1][p]paletteuse=dither=%s:diff_mode=rectangle",
            job.colors, job.dither)
    end
    return chain
end

-- 找到当前选中的字幕流在字幕流中的序号（供 subtitles 滤镜 si= 使用）
local function selected_sub_index()
    local count = mp.get_property_number("track-list/count", 0)
    local sub_index = 0
    for i = 0, count - 1 do
        if mp.get_property(string.format("track-list/%d/type", i)) == "sub" then
            if mp.get_property_bool(string.format("track-list/%d/selected", i), false) then
                if mp.get_property_bool(string.format("track-list/%d/external", i), false) then
                    return nil, "external subtitles are selected"
                end
                return sub_index
            end
            sub_index = sub_index + 1
        end
    end
    return nil, "no selected subtitle track"
end

local function next_output_name(base)
    for i = 0, 999 do
        local fn = string.format('%s_%03d.%s', base, i, ext)
        if not file_exists(fn) then
            return fn
        end
    end
    return nil
end

-- 开始处理队列中的下一个区间
local function process_next()
    if not export_queue or #export_queue == 0 then
        local done = export_total - export_failed
        export_queue = nil
        if export_failed > 0 then
            -- 失败时保留标记，方便用户重试
            mp.osd_message(string.format("%s 导出完成 %d 个，失败 %d 个（标记已保留）",
                text, done, export_failed), 4)
        else
            marks = {}
            pending_start = nil
            mp.osd_message(string.format("%s 导出完成，共 %d 个", text, done), 3)
        end
        return
    end

    local job = table.remove(export_queue, 1)
    export_index = export_index + 1
    job.w, job.h = job.initial.w, job.initial.h
    job.fps = job.initial.fps
    job.colors = job.initial.colors
    job.dither = job.initial.dither
    job.quality = job.initial.quality or tonumber(options.quality) or 85
    job.attempts = 0
    job.burn = export_burn_subtitles

    local filename = mp.get_property("filename/no-ext") or "animated"
    local pathname = mp.get_property("path", "")
    local path = mp.get_property_native("path")
    local cache = mp.get_property_native("cache")
    local cache_state = mp.get_property_native("demuxer-cache-state")
    local cache_ranges = cache_state and cache_state["seekable-ranges"] or {}
    local position = job.start
    local duration = job.finish - job.start
    job.duration = duration

    if path and (is_protocol(path) or (cache == "auto" and #cache_ranges > 0)) then
        local pid = mp.get_property_native('pid')
        local temp_path = os.getenv("TEMP") or "/tmp/"
        local temp_video_file = utils.join_path(
            temp_path, string.format("mpv_dump_%s_%d_%d.mkv",
                                     tostring(pid), os.time(), export_index))
        mp.commandv("dump-cache", job.start, job.finish, temp_video_file)
        position = 0
        duration = job.finish - job.start
        filename = mp.get_property("media-title") or filename
        pathname = temp_video_file
        job.temp_file = temp_video_file
        job.duration = duration
    end

    if job.burn then
        local si, err = selected_sub_index()
        if not si then
            msg.warn("Skipping subtitles: " .. tostring(err))
            mp.osd_message("未烧录字幕：" .. tostring(err), 2)
            job.burn = false
        else
            job.sub_index = si
        end
    end

    job.pathname_for_sub = pathname
    job.output = next_output_name(utils.join_path(output_directory, filename))
    if not job.output then
        mp.osd_message("没有可用的输出文件名", 3)
        process_next()
        return
    end

    local args = {
        options.ffmpeg_path,
        '-y', '-hide_banner', '-loglevel', 'error',
        '-ss', tostring(position),
    }
    if job.burn then args[#args + 1] = '-copyts' end
    args[#args + 1] = '-t'
    args[#args + 1] = tostring(duration)
    args[#args + 1] = '-i'
    args[#args + 1] = pathname
    args[#args + 1] = '-lavfi'
    args[#args + 1] = build_filter(job, job.burn, pathname)

    if not is_gif then
        args[#args + 1] = '-lossless'
        args[#args + 1] = tostring(options.lossless)
        args[#args + 1] = '-q:v'
        args[#args + 1] = tostring(job.quality)
        args[#args + 1] = '-compression_level'
        args[#args + 1] = tostring(options.compression_level)
    end

    args[#args + 1] = '-loop'
    args[#args + 1] = tostring(options.loop)
    args[#args + 1] = job.output
    job.args = args

    mp.osd_message(string.format("导出%s %d/%d：%s - %s（%d×%d @%gfps）",
        text, export_index, export_total,
        clock(job.start), clock(job.finish),
        job.w, job.h, job.fps), 3)
    encode_job(job)
end

function encode_job(job)
    job.attempts = job.attempts + 1
    -- 重新生成滤镜参数（重试时尺寸/帧率可能已改变）
    for i, v in ipairs(job.args) do
        if v == '-lavfi' then
            job.args[i + 1] = build_filter(job, job.burn, job.pathname_for_sub)
            break
        end
    end

    local screenx, screeny = mp.get_osd_size()
    mp.set_osd_ass(screenx, screeny, "{\\an9}● ")
    mp.command_native_async({
        name = "subprocess",
        capture_stdout = true,
        capture_stderr = true,
        playback_only = false,
        args = job.args,
    }, function(success, res, err)
        mp.set_osd_ass(screenx, screeny, "")
        if not success or not res or res.status ~= 0 then
            local detail = res and (res.stderr or res.error) or err or "unknown error"
            msg.error("Failed to create " .. tostring(job.output) .. ": " .. tostring(detail))
            mp.osd_message("创建 " .. text .. " 失败，详情见控制台", 3)
            export_failed = export_failed + 1
            if job.temp_file then os.remove(job.temp_file) end
            process_next()
            return
        end

        local info = utils.file_info(job.output)
        local size = info and info.size or 0

        if target_bytes > 0 and size > target_bytes
                and job.attempts < max_attempts then
            plan_shrink(job, size)
            msg.info(string.format("%s %.1f KB > %.1f KB, retry %d/%d at %dx%d @%gfps",
                text, size / 1024, target_bytes / 1024,
                job.attempts + 1, max_attempts, job.w, job.h, job.fps))
            encode_job(job)
            return
        end

        if target_bytes > 0 and size > target_bytes then
            msg.warn(string.format("%s still above target: %.1f KB > %.1f KB",
                text, size / 1024, target_bytes / 1024))
            mp.osd_message(string.format("%s 已生成（%.1f MB，仍超目标 %.1f MB）",
                text, size / 1048576, target_bytes / 1048576), 3)
        else
            mp.osd_message(string.format("%s 已生成：%.1f MB", text, size / 1048576), 3)
        end
        msg.info(job.output .. " created (" .. tostring(size) .. " bytes).")
        if job.temp_file then os.remove(job.temp_file) end
        process_next()
    end)
end

-- 把路径等信息补进 job，供重试时重建滤镜
local function prepare_job(job)
    -- pathname 在 process_next 中确定；这里仅占位
    job.pathname_for_sub = nil
    return job
end

function set_animated_mark()
    if export_queue then
        mp.osd_message("正在导出" .. text .. "，请稍候", 2)
        return
    end
    local pos = mp.get_property_number("time-pos")
    if not pos then
        mp.osd_message("无法获取当前播放时间", 2)
        return
    end

    if pending_start == nil then
        pending_start = pos
        mp.osd_message(string.format("%s 标记 #%d 开始：%s（再按 w 设置结束）",
            text, #marks + 1, clock(pos)), 3)
    else
        if pos <= pending_start then
            mp.osd_message(string.format("结束时间必须晚于开始时间（%s ≤ %s）",
                clock(pos), clock(pending_start)), 3)
            return
        end
        marks[#marks + 1] = { start = pending_start, finish = pos }
        mp.osd_message(string.format("%s 标记 #%d：%s - %s（%.2f 秒）",
            text, #marks, clock(pending_start), clock(pos), pos - pending_start), 3)
        pending_start = nil
    end
end

local function start_export(burn_subtitles)
    if export_queue then
        mp.osd_message("已有导出任务在进行中", 2)
        return
    end
    if pending_start ~= nil then
        mp.osd_message("还有未设置结束的标记，请先按 w 完成", 3)
        return
    end
    if #marks == 0 then
        mp.osd_message("没有已完成的动图区间，请先按 w 标记开始和结束", 3)
        return
    end

    local geom = video_geometry()
    if not geom then
        mp.osd_message("无法获取视频分辨率", 3)
        return
    end

    local queue = {}
    for i, seg in ipairs(marks) do
        local duration = seg.finish - seg.start
        local initial = plan_initial(geom, duration)
        queue[i] = {
            start = seg.start,
            finish = seg.finish,
            initial = initial,
        }
    end

    export_queue = queue
    export_index = 0
    export_total = #queue
    export_failed = 0
    export_burn_subtitles = burn_subtitles
    process_next()
end

function make_animated()
    start_export(false)
end

function make_animated_with_subtitles()
    start_export(true)
end

function clear_animated_marks()
    marks = {}
    pending_start = nil
    mp.osd_message(text .. " 标记已清除", 2)
end


mp.add_key_binding("w", "set_animated_mark", set_animated_mark)
mp.add_key_binding("Ctrl+w", "make_animated", make_animated)
mp.add_key_binding("Ctrl+W", "make_animated_with_subtitles", make_animated_with_subtitles)
