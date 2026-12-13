--[[

    Automatically look for a fonts directory to use with `sub-fonts-dir`.

    This mpv Lua script will automatically use the `sub-fonts-dir` option (to
    override the default `~~/fonts` location) if it find a `Fonts` directory
    alongside the currently playing file.  (The name of the directory is
    matched case-insensitively.)


    USAGE:

    Simply drop this script in your scripts configuration directory (usually
    `~/.config/mpv/scripts/`).


    REQUIREMENTS:

    This script requires a version of mpv that includes the `sub-fonts-dir`
    option.


    NOTES:

    - Any `--sub-fonts-dir` option passed on the command-line will override
    this script.

    - When going through a playlist, `sub-fonts-dir` will be dynamically
    updated for each individual file (it is a file-local option, so mpv resets
    it automatically on every load).

    - This script will output some additional information on higher verbosity
    levels (`-v`).  To increase the verbosity for this script only, use
    `--msg-level=sub_fonts_dir_auto=v` (or `=debug` for more output).


    mpv-Uperfic modifications (2026-12):

    - Large `Fonts` directories (anime releases routinely ship 50-300 fonts)
      are no longer handed to libass as-is: libass instantiates one renderer per
      overlay and caches *every* font of `sub-fonts-dir`, which costs tens of
      MB per renderer.  Instead, the families referenced by the sidecar
      `.ass`/`.ssa` styles are matched against the fonts in the directory
      (family names come from `fc-scan`), and only those files are symlinked
      into `~~/cache/fonts/slim-<hash>/` for use as `sub-fonts-dir`.
      Small directories are used directly, and any uncertainty falls back to
      the full directory, so behaviour is never worse than upstream.
      Config: `script-opts/sub_fonts_dir_auto.conf`
      (`slim=yes`, `max_fonts=8`, `max_bytes=16777216`, `cache_dir=~~/cache/fonts`).


    AUTHOR:

    Frédéric Brière (fbriere@fbriere.net)

    Licensed under the GNU General Public License, version 2 or later.

--]]


local utils = require 'mp.utils'
local msg = require 'mp.msg'
local options = require 'mp.options'
-- msg.trace() was added in 0.28.0 -- define it ourselves if it's missing
if msg.trace == nil then
    msg.trace = function(...) return mp.log("trace", ...) end
end

local o = {
    -- Enable slimming of large Fonts directories (see top comment)
    slim = true,
    -- A directory with at most this many font files (and at most max_bytes)
    -- is handed to libass unchanged
    max_fonts = 8,
    max_bytes = 16 * 1024 * 1024,
    -- Where the slim directories are created (rebuildable, safe to delete)
    cache_dir = '~~/cache/fonts',
}
options.read_options(o, 'sub_fonts_dir_auto')

-- 平台契约：slim 目录依赖 fc-scan（按家族筛选字体）+ symlink，
-- 这两样在 Windows 上都没有，因此那边直接把 Fonts/ 交给 sub-fonts-dir。
local platform = dofile(mp.command_native({ 'expand-path', '~~/script-modules/uperfic-platform.lua' }))
local SLIM_SUPPORTED = (not platform.is_windows) and (platform.which('fc-scan') ~= nil)


-- Directory name we are looking for (case-insensitive)
local FONTS_DIR_NAME = "Fonts"
-- Option name that we want to set
local OPTION_NAME = "sub-fonts-dir"
-- Make sure this option is available in this version of mpv
do
    local _, err = mp.get_property(OPTION_NAME)
    if err then
        msg.error(string.format("This version of mpv does not support the %s option", OPTION_NAME))
        return
    end
end

local FONT_EXTS = {ttf = true, otf = true, ttc = true, otc = true, tte = true}
local SUB_EXTS = {ass = true, ssa = true}

-- Whether a path is a directory
local function isdir(path)
    local meta = utils.file_info(path)
    return meta and meta.is_dir or false
end

-- Set an option's value for this file, without overriding the command-line
local function set_option(name, value)
    if not mp.get_property_bool(string.format("option-info/%s/set-from-commandline", name)) then
        msg.verbose(string.format("Setting %s to %q", name, value))
        mp.set_property(string.format("file-local-options/%s", name), value)
    else
        msg.debug(string.format("Option %s was set on command-line -- leaving it as-is", name))
    end
end

-- Find a "Fonts" directory under a single path
local function find_fonts_dir(path)
    for _, name in ipairs({FONTS_DIR_NAME, FONTS_DIR_NAME:lower()}) do
        local candidate = utils.join_path(path, name)
        if isdir(candidate) then
            msg.trace("Match found")
            return candidate
        end
    end
    msg.trace("No match found")
end

-- Collect font files (path/name/size) inside a directory, two levels deep
local function collect_fonts(dir, depth, out)
    out = out or {}
    for _, f in ipairs(utils.readdir(dir, 'files') or {}) do
        local ext = (f:match('%.([%w]+)$') or ''):lower()
        if FONT_EXTS[ext] then
            local path = utils.join_path(dir, f)
            local meta = utils.file_info(path)
            out[#out + 1] = {path = path, name = f, size = meta and meta.size or 0}
        end
    end
    if depth > 1 then
        for _, d in ipairs(utils.readdir(dir, 'dirs') or {}) do
            collect_fonts(utils.join_path(dir, d), depth - 1, out)
        end
    end
    return out
end

-- Read a text file (utils.read_file is not available in every build)
local function read_text(path)
    local file = io.open(path, 'rb')
    if not file then return nil end
    local data = file:read('*a')
    file:close()
    return data
end

-- Normalize a family/style name for loose comparison
local function normalize(name)
    name = name:gsub('^%s+', ''):gsub('%s+$', ''):lower()
    return (name:gsub('[%s%-_]+', ''))
end

-- Collect font names referenced by sidecar .ass/.ssa styles
local function collect_style_names(path, path_dir)
    local base = path:match('([^/\\]+)$') or ''
    local stem = base:gsub('%.[^%.]+$', ''):lower()
    local dirs = {path_dir}
    for _, d in ipairs(mp.get_property_native('sub-file-paths') or {}) do
        dirs[#dirs + 1] = utils.join_path(path_dir, d)
    end

    local same, others = {}, {}
    for _, dir in ipairs(dirs) do
        for _, f in ipairs(utils.readdir(dir, 'files') or {}) do
            local ext = (f:match('%.([%w]+)$') or ''):lower()
            if SUB_EXTS[ext] then
                local p = utils.join_path(dir, f)
                local fstem = f:gsub('%.[^%.]+$', ''):lower()
                if fstem == stem then
                    same[#same + 1] = p
                else
                    others[#others + 1] = p
                end
            end
        end
    end

    -- Prefer subtitles sharing the video basename; otherwise look at a bounded
    -- sample of the other subtitles in the same directory.
    local candidates = #same > 0 and same or others
    local names = {}
    for i = 1, math.min(#candidates, 50) do
        local content = read_text(candidates[i])
        if content then
            for line in content:gmatch('[^\r\n]+') do
                local fontname = line:match('^%s*[Ss][Tt][Yy][Ll][Ee]%s*:%s*[^,]*,%s*([^,]+)')
                if fontname then
                    local n = normalize(fontname)
                    if n ~= '' then names[n] = true end
                end
            end
            for fontname in content:gmatch('\\fn([^\\}]+)') do
                local n = normalize(fontname)
                if n ~= '' then names[n] = true end
            end
        end
    end
    return names
end

-- Ask fontconfig which families each font file in `dir` provides
local function scan_families(dir)
    local res = utils.subprocess({
        args = {'fc-scan', '--format', '%{file}\t%{family}\n', dir},
        cancellable = false,
    })
    if not res or res.status ~= 0 or not res.stdout or res.stdout == '' then
        return nil
    end
    local map = {}
    for line in res.stdout:gmatch('[^\r\n]+') do
        local path, families = line:match('^(.-)\t(.*)$')
        if path and families then
            path = path:gsub('^%./', '')
            local list = map[path]
            if not list then
                list = {}
                map[path] = list
            end
            for family in families:gmatch('[^,]+') do
                local n = normalize(family)
                if n ~= '' then list[n] = true end
            end
        end
    end
    return map
end

local function hash_string(s)
    local h = 5381
    for i = 1, #s do
        h = (h * 33 + s:byte(i)) % 4294967296
    end
    return string.format('%08x%x', h, #s % 65536)
end

-- Build (or reuse) a directory containing only the fonts that `wanted` needs
local function build_slim_dir(fonts_dir, fonts, wanted)
    local families = scan_families(fonts_dir)
    if not families then
        msg.verbose("fc-scan failed -- using the full fonts directory")
        return nil
    end

    local selected = {}
    for _, font in ipairs(fonts) do
        local fam = families[font.path]
        if fam then
            for name in pairs(wanted) do
                if fam[name] then
                    selected[#selected + 1] = font
                    break
                end
            end
        end
    end

    if #selected == 0 then
        msg.verbose("No style font matched inside the fonts directory -- using it in full")
        return nil
    end
    if #selected >= #fonts then
        msg.verbose("All fonts are referenced -- using the full fonts directory")
        return nil
    end

    table.sort(selected, function(a, b) return a.path < b.path end)
    local key = fonts_dir
    for _, font in ipairs(selected) do key = key .. '|' .. font.path end

    local slim_dir = utils.join_path(mp.command_native({'expand-path', o.cache_dir}),
                                     'slim-' .. hash_string(key))
    if isdir(slim_dir) then
        msg.verbose(string.format("Reusing slim fonts directory %s (%d/%d fonts)",
                                  slim_dir, #selected, #fonts))
        return slim_dir
    end

    platform.mkdir_p(slim_dir)
    local used = {}
    for index, font in ipairs(selected) do
        local name = font.name
        if used[name] then
            name = string.format('%03d-%s', index, name)
        end
        used[name] = true
        utils.subprocess({
            args = {'ln', '-sfn', font.path, utils.join_path(slim_dir, name)},
            cancellable = false,
        })
    end
    msg.verbose(string.format("Slimmed fonts directory %s: %d/%d fonts -> %s",
                              fonts_dir, #selected, #fonts, slim_dir))
    return slim_dir
end

-- Decide which value `sub-fonts-dir` should have for this file
local function resolve_fonts_dir(fonts_dir, path, path_dir)
    local fonts = collect_fonts(fonts_dir, 2)
    local total = 0
    for _, font in ipairs(fonts) do total = total + font.size end

    msg.verbose(string.format("Fonts directory has %d font(s), %.1f MiB",
                              #fonts, total / 1048576))
    if #fonts == 0 then return nil end

    if not SLIM_SUPPORTED then
        if o.slim and (#fonts > o.max_fonts or total > o.max_bytes) then
            msg.verbose("fc-scan/symlink unavailable on this platform -- using the full fonts directory")
        end
        return fonts_dir
    end

    if not o.slim or (#fonts <= o.max_fonts and total <= o.max_bytes) then
        return fonts_dir
    end

    local wanted = collect_style_names(path, path_dir)
    if not next(wanted) then
        msg.verbose("No .ass/.ssa style found -- using the full fonts directory")
        return fonts_dir
    end

    return build_slim_dir(fonts_dir, fonts, wanted) or fonts_dir
end

-- "on_load" hook callback for when a file is about to be loaded.
local function on_load()
    local path = mp.get_property("path")
    if not path or path == '' then return end
    if isdir(path) then
        msg.debug("Playing 'file' is actually a directory -- skipping")
        return
    end

    local path_dir = utils.split_path(path)
    -- Cosmetic nitpicking: That trailing "/" just looks annoying to me
    path_dir = path_dir:gsub("(.)/+$", "%1")

    msg.debug(string.format("Searching %q for fonts directory", path_dir))
    local fonts_dir = find_fonts_dir(path_dir)
    if not fonts_dir then return end

    msg.debug("Found fonts directory:", fonts_dir)
    local value = resolve_fonts_dir(fonts_dir, path, path_dir)
    if value then
        set_option(OPTION_NAME, value)
    end
end
mp.add_hook("on_load", 50, on_load)
