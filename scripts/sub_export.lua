local i18n = dofile(require("mp").command_native({"expand-path", "~~/script-modules/uperfic-i18n.lua"}))
-- SOURCE: https://github.com/kelciour/mpv-scripts/blob/master/sub-export.lua
-- COMMIT: 29 Aug 2018 5039d8b
--
-- Usage:
-- add bindings to input.conf:
-- key   script-message-to sub_export export-selected-subtitles
--
--  Note:
--     Requires FFmpeg in PATH environment variable or edit ffmpeg_path in the script options,
--     for example, by replacing "ffmpeg" with "C:\Programs\ffmpeg\bin\ffmpeg.exe"
--  Note:
--     The script support subtitles in srt, ass, and sup formats.
--  Note:
--     A small circle at the top-right corner is a sign that export is happenning now.
--  Note:
--     The exported subtitles will be automatically selected with visibility set to true.
--  Note:
--     It could take ~1-5 minutes to export subtitles.

local msg = require 'mp.msg'
local utils = require 'mp.utils'
local options = require "mp.options"
local script_source = debug.getinfo(1, 'S').source:gsub('^@', '')
local script_directory = script_source:match('^(.*)[/\\][^/\\]+$') or '.'
local subtitle_output = dofile(utils.join_path(
    script_directory, '../script-modules/subtitle-output.lua'))

---- Script Options ----
local o = {
    ffmpeg_path = "ffmpeg",
    -- eng=English, chs=Chinese
    language = "eng",
}

options.read_options(o)
------------------------

local TEMP_DIR = os.getenv("TEMP") or os.getenv("TMP") or "/tmp"

-- ffmpeg 解析：script-opts 显式路径 > ~~/bin/ffmpeg[.exe] > PATH
do
    local platform = dofile(mp.command_native({ 'expand-path', '~~/script-modules/uperfic-platform.lua' }))
    if o.ffmpeg_path == '' then o.ffmpeg_path = 'ffmpeg' end
    o.ffmpeg_path = platform.find('ffmpeg', o.ffmpeg_path) or o.ffmpeg_path
end

local process
local function export_selected_subtitles()
    local i = 0
    local tracks_count = mp.get_property_number("track-list/count")
    while i < tracks_count do
        local track_type = mp.get_property(string.format("track-list/%d/type", i))
        local track_index = mp.get_property_number(string.format("track-list/%d/ff-index", i))
        local track_selected = mp.get_property(string.format("track-list/%d/selected", i))
        local track_title = mp.get_property(string.format("track-list/%d/title", i))
        local track_lang = mp.get_property(string.format("track-list/%d/lang", i))
        local track_external = mp.get_property(string.format("track-list/%d/external", i))
        local track_codec = mp.get_property(string.format("track-list/%d/codec", i))
        local path = mp.get_property('path')
        local dir, filename = utils.split_path(path)
        local fname = mp.get_property("filename/no-ext")
        local index = string.format("0:%d", track_index)

        if track_type == "sub" and track_selected == "yes" then
            if track_external == "yes" then
                if o.language == 'chs' then
                    msg.info("错误:已选择外部字幕")
                    mp.osd_message(i18n.t("错误:已选择外部字幕"), 2)
                else
                    msg.info("Error: external subtitles have been selected")
                    mp.osd_message("Error: external subtitles have been selected", 2)
                end
                return
            end

            local video_file = utils.join_path(dir, filename)

            local subtitles_ext = ".srt"
            if string.find(track_codec, "ass") ~= nil then
                subtitles_ext = ".ass"
            elseif string.find(track_codec, "pgs") ~= nil then
                subtitles_ext = ".sup"
            end

            if track_lang ~= nil then
                if track_title ~= nil then
                    subtitles_ext = "." .. track_title .. "." .. track_lang .. subtitles_ext
                else
                    subtitles_ext = "." .. track_lang .. subtitles_ext
                end
            end

            local subtitles_file = utils.join_path(dir, fname .. subtitles_ext)
            local temporary, output_error = subtitle_output.reserve(subtitles_file, subtitles_ext:match('%.[^.]+$'), 'export')

            if not temporary then
                subtitles_file = utils.join_path(TEMP_DIR, fname .. subtitles_ext)
                temporary, output_error = subtitle_output.reserve(subtitles_file, subtitles_ext:match('%.[^.]+$'), 'export')
            end
            if not temporary then
                msg.error('Could not prepare subtitle output: ' .. tostring(output_error))
                mp.osd_message(o.language == 'chs' and i18n.t('无法创建字幕导出文件') or 'Could not prepare subtitle output', 3)
                return
            end

            if o.language == 'chs' then
                msg.info("正在导出当前字幕")
                mp.osd_message(i18n.t("正在导出当前字幕"))
            else
                msg.info("Exporting selected subtitles")
                mp.osd_message("Exporting selected subtitles")
            end

            local args = {
                o.ffmpeg_path,
                '-y', '-hide_banner', '-loglevel', 'error',
                '-i', video_file,
                '-map', index,
                '-vn', '-an', '-c:s', 'copy',
                temporary,
            }

            mp.add_timeout(mp.get_property_number("osd-duration") * 0.001, function()
                process(args, temporary, subtitles_file, path)
            end)

            break
        end

        i = i + 1
    end
end

process = function(args, temporary, subtitles_file, media_path)
    local screenx, screeny, aspect = mp.get_osd_size()

    mp.set_osd_ass(screenx, screeny, "{\\an9}● ")
    local res = mp.command_native({
        name = "subprocess",
        capture_stdout = true,
        capture_stderr = true,
        playback_only = false,
        args = args,
    })
    mp.set_osd_ass(screenx, screeny, "")
    if res and res.status == 0 then
        local info = utils.file_info(temporary)
        local committed, commit_error
        if info and info.is_file and info.size > 0 then
            committed, commit_error = subtitle_output.commit(temporary, subtitles_file)
        else
            commit_error = 'Exported subtitle is empty or missing'
        end
        if not committed then
            res = {status = -1, error = commit_error}
        end
    end
    subtitle_output.discard(temporary)
    res = res or {status = -1, error = 'No subprocess result'}
    if res.status == 0 then
        if o.language == 'chs' then
            msg.info("当前字幕已导出")
            mp.osd_message(i18n.t("当前字幕已导出"))
        else
            msg.info("Finished exporting subtitles")
            mp.osd_message("Finished exporting subtitles")
        end
        if mp.get_property('path') == media_path then
            mp.commandv("sub-add", subtitles_file)
            mp.set_property("sub-visibility", "yes")
        end
    else
        if o.language == 'chs' then
            msg.error("当前字幕导出失败: " .. tostring(res.stderr or res.error or "未知错误"))
            mp.osd_message(i18n.t("当前字幕导出失败, 查看控制台获取更多信息."))
        else
            msg.error("Failed to export subtitles: " .. tostring(res.stderr or res.error or "unknown error"))
            mp.osd_message("Failed to export subtitles, check console for more info.")
        end
    end
end

mp.register_script_message("export-selected-subtitles", export_selected_subtitles)
