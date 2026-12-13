local i18n = dofile(require("mp").command_native({"expand-path", "~~/script-modules/uperfic-i18n.lua"}))
local mp = require 'mp'
local msg = require 'mp.msg'
local options = require 'mp.options'
local utils = require 'mp.utils'
-- 启动页渲染契约（资产清单、几何策略、状态键名）都收敛在 script-modules 里，
-- 本脚本只负责「画」。
local branding = dofile(mp.command_native({
    'expand-path',
    '~~/script-modules/uperfic-branding.lua',
}))

local o = {
    custom_enabled = false,
    custom_width = 0,
    custom_height = 0,
    custom_stride = 0,
    display_size = 168,
}
options.read_options(o, 'idle_branding')

-- mpv overlay IDs are limited to 0..63. Keep clear of thumbfast (42) and
-- startup-format-logos (50..52).
local overlay_id = 49
local custom_raw_path = mp.command_native({
    'expand-path',
    '~~/state/idle-branding-custom.bgra',
})
-- 启动页图必须按 1:1 绘制才保得住抗锯齿：mpv 的 overlay 位图缩放只有 2×2
-- 双线性采样、没有 mipmap，512px 资产缩到 ~168px 时圆角边缘会塌成台阶。
-- 分级资产（tiers/icon-<边长>.bgra）由 tools/icons/render-icons.sh 生成、
-- render-icons.sh 写入 manifest.json；这里取清单里最接近的一档按原尺寸绘制，
-- 清单缺失或目标超范围时才回退 512px 的基图（会缩放）。
local base_raw_path, base_px = branding.base_path()
local default_image = {
    path = base_raw_path,
    width = base_px,
    height = base_px,
    stride = base_px * 4,
}
local tier_images = {}
local picker_path = mp.command_native({
    'expand-path',
    '~~/script-assets/idle-branding/select-image.ps1',
})
local picker_pending = false
local overlay_visible = false
local overlay_render_key = nil
local refresh_timer = nil
local published = {}

local function clamp(minimum, value, maximum)
    return math.max(minimum, math.min(value, maximum))
end

local function round(value)
    return math.floor(value + 0.5)
end

local function set_published(name, value)
    value = tostring(value)
    if published[name] == value then return end
    published[name] = value
    local key = branding.KEYS[name] or ('user-data/idle-branding-image/' .. name)
    mp.set_property(key, value)
end

local function request_uosc_render()
    if refresh_timer then return end
    refresh_timer = mp.add_timeout(0, function()
        refresh_timer = nil
        mp.commandv('script-message-to', 'uosc', 'idle-branding-refresh')
    end)
end

local function valid_raw_image(path, width, height, stride)
    local info = path and utils.file_info(path)
    return width > 0 and height > 0 and stride == width * 4
        and info and info.is_file
        and (not info.size or info.size == stride * height)
end

local function custom_image()
    local image = {
        path = custom_raw_path,
        width = tonumber(o.custom_width) or 0,
        height = tonumber(o.custom_height) or 0,
        stride = tonumber(o.custom_stride) or 0,
    }
    if o.custom_enabled
        and valid_raw_image(image.path, image.width, image.height, image.stride) then
        return image
    end
end

local function tier_image(size)
    local cached = tier_images[size]
    if cached == false then return nil end
    if cached then return cached end
    local image = {
        path = branding.tier_path(size),
        width = size,
        height = size,
        stride = size * 4,
        exact = true,
    }
    if valid_raw_image(image.path, size, size, image.stride) then
        tier_images[size] = image
        return image
    end
    tier_images[size] = false
    return nil
end

local function branding_tier(target_size)
    local size = branding.closest_tier(target_size)
    return size and tier_image(size) or nil
end

local function current_image(target_size)
    local image = custom_image()
    if image then return image, 'custom' end
    image = target_size and branding_tier(target_size)
    if image then return image, 'default' end
    if valid_raw_image(
        default_image.path,
        default_image.width,
        default_image.height,
        default_image.stride
    ) then
        return default_image, 'default'
    end
end

local function publish_mode()
    set_published('mode', custom_image() and 'custom' or 'default')
    -- 启动页图（含「有没有图」这件事）已经表态，startup-window 可以放行窗口
    mp.set_property_native('user-data/startup/ready/branding', 'yes')
end

local function persist_options()
    local config_path = mp.command_native({
        'expand-path',
        '~~/script-opts/idle_branding.conf',
    })
    local file = config_path and io.open(config_path, 'wb')
    if not file then
        msg.error('Could not persist idle branding image options')
        return false
    end
    file:write(string.format(
        '# mpv-Uperfic 空闲启动页自定义图案\n'
            .. '# 通过“杳知 > 界面 > 选择启动页图片…”维护，请勿手工填写尺寸。\n'
            .. 'custom_enabled=%s\n'
            .. 'custom_width=%d\n'
            .. 'custom_height=%d\n'
            .. 'custom_stride=%d\n'
            .. '# 启动页图案在窗口中的最大逻辑尺寸；实际尺寸仍会随窗口自适应。\n'
            .. 'display_size=%d\n',
        o.custom_enabled and 'yes' or 'no',
        tonumber(o.custom_width) or 0,
        tonumber(o.custom_height) or 0,
        tonumber(o.custom_stride) or 0,
        tonumber(o.display_size) or 168
    ))
    file:close()
    return true
end

local function remove_overlay()
    if overlay_visible then
        pcall(mp.command_native, {'overlay-remove', overlay_id})
        overlay_visible = false
    end
    overlay_render_key = nil
    set_published('active', 'no')
    set_published('display-height', '0')
    set_published('center-y', '0')
end


local function render_overlay()
    if not mp.get_property_bool('idle-active', false)
        or not branding.enabled()
        or branding.foreground_overlay_open() then
        remove_overlay()
        publish_mode()
        request_uosc_render()
        return
    end

    local dimensions = mp.get_property_native('osd-dimensions')
    local display_width = dimensions and tonumber(dimensions.w) or 0
    local display_height = dimensions and tonumber(dimensions.h) or 0
    if display_width <= 0 or display_height <= 0 then
        remove_overlay()
        return
    end

    local target_size = branding.target_size(
        display_width,
        display_height,
        o.display_size
    )

    local image, mode = current_image(target_size)
    if not image then
        remove_overlay()
        publish_mode()
        request_uosc_render()
        return
    end

    local source_width = image.width
    local source_height = image.height
    local width, height
    if image.exact then
        -- 分级资产：尺寸就是绘制尺寸，不做任何缩放
        width, height = source_width, source_height
    else
        local scale = target_size / math.max(source_width, source_height)
        width = math.max(1, round(source_width * scale))
        height = math.max(1, round(source_height * scale))
    end
    local center_x = display_width / 2
    local center_y = display_height / 2 + height * branding.LAYOUT.center_offset
    local x = round(center_x - width / 2)
    local y = round(center_y - height / 2)
    local render_key = table.concat({
        image.path, x, y, source_width, source_height, image.stride, width, height,
    }, ':')

    if not overlay_visible or overlay_render_key ~= render_key then
        local ok, err = pcall(mp.command_native, {
            'overlay-add',
            overlay_id,
            x,
            y,
            image.path,
            0,
            'bgra',
            source_width,
            source_height,
            image.stride,
            width,
            height,
        })
        if not ok then
            remove_overlay()
            msg.error('Unable to render idle branding image: ' .. tostring(err))
            request_uosc_render()
            return
        end
        overlay_visible = true
        overlay_render_key = render_key
    end

    set_published('active', 'yes')
    set_published('display-height', tostring(height))
    set_published('center-y', tostring(center_y))
    set_published('mode', mode)
    request_uosc_render()
end

-- 开关状态只认 branding.KEYS.enabled（属性），脚本消息为旧调用点保留。
-- 观察用 'native'：'string' 会把原生字符串再 JSON 编码一次（值变成 ""no""）。
local function on_branding_state_change(_, value)
    if value ~= nil then
        local text = tostring(value)
        mp.set_property_native(branding.KEYS.enabled, text == 'no' and 'no' or 'yes')
    end
    render_overlay()
end

local platform = dofile(mp.command_native({ 'expand-path', '~~/script-modules/uperfic-platform.lua' }))

-- 探测可执行文件：不经过 sh，Windows 上同样可用
local function command_exists(name)
    return platform.which(name) ~= nil
end

local function select_image_linux()
    local home = os.getenv('HOME') or '.'
    local output
    if command_exists('kdialog') then
        output = mp.command_native({ name = 'subprocess', playback_only = false,
            capture_stdout = true, capture_stderr = true,
            args = { 'kdialog', '--getopenfilename', home,
                'Images (*.png *.jpg *.jpeg *.webp *.bmp *.gif *.avif)' } })
    elseif command_exists('zenity') then
        output = mp.command_native({ name = 'subprocess', playback_only = false,
            capture_stdout = true, capture_stderr = true,
            args = { 'zenity', '--file-selection',
                '--file-filter=Images (*.png *.jpg *.jpeg *.webp *.bmp *.gif *.avif)' } })
    else
        mp.osd_message(i18n.t('未找到 kdialog 或 zenity，无法打开图片选择器'), 3)
        return
    end
    if not output or output.status ~= 0 then return end
    local input = tostring(output.stdout or ''):match('^%s*(.-)%s*$')
    if input == '' then return end

    local probe = mp.command_native({ name = 'subprocess', playback_only = false,
        capture_stdout = true, capture_stderr = true,
        args = { 'ffprobe', '-v', 'error', '-select_streams', 'v:0',
            '-show_entries', 'stream=width,height', '-of', 'csv=p=0:s=x', input } })
    local width, height
    if probe and probe.status == 0 then
        width, height = tostring(probe.stdout or ''):match('^(%d+)x(%d+)')
        width, height = tonumber(width), tonumber(height)
    end
    if not width or not height then
        mp.osd_message(i18n.t('无法读取图片尺寸'), 3)
        return
    end
    local convert = mp.command_native({ name = 'subprocess', playback_only = false,
        capture_stdout = true, capture_stderr = true,
        args = { 'ffmpeg', '-y', '-v', 'error', '-i', input,
            '-frames:v', '1', '-pix_fmt', 'bgra', '-f', 'rawvideo', custom_raw_path } })
    if not convert or convert.status ~= 0 then
        msg.error('Idle branding image conversion failed: '
            .. tostring(convert and convert.stderr or 'ffmpeg missing'))
        mp.osd_message(i18n.t('启动页图片读取失败'), 3)
        render_overlay()
        return
    end
    o.custom_enabled = true
    o.custom_width = width
    o.custom_height = height
    o.custom_stride = width * 4
    persist_options()
    publish_mode()
    render_overlay()
    mp.osd_message(i18n.t('启动页图片：已使用自定义图案'), 2)
end

local function select_image()
    if picker_pending then
        mp.osd_message(i18n.t('启动页图片选择窗口已打开'), 2)
        return
    end
    if package.config:sub(1, 1) ~= '\\' then
        remove_overlay()
        select_image_linux()
        return
    end
    local picker_info = picker_path and utils.file_info(picker_path)
    if package.config:sub(1, 1) ~= '\\' or not picker_info or not picker_info.is_file then
        mp.osd_message(i18n.t('当前系统无法打开图片选择器'), 3)
        return
    end

    picker_pending = true
    remove_overlay()
    mp.command_native_async({
        name = 'subprocess',
        playback_only = false,
        capture_stdout = true,
        capture_stderr = true,
        args = {
            'powershell',
            '-NoLogo',
            '-NoProfile',
            '-STA',
            '-ExecutionPolicy',
            'Bypass',
            '-File',
            picker_path,
            '-OutputRaw',
            custom_raw_path,
        },
    }, function(success, result, error)
        picker_pending = false
        if not success or not result or result.status ~= 0 then
            msg.error('Idle branding image conversion failed: '
                .. tostring(result and result.stderr or error or 'unknown error'))
            mp.osd_message(i18n.t('启动页图片读取失败'), 3)
            render_overlay()
            return
        end

        local data = utils.parse_json(result.stdout or '')
        if not data then
            msg.error('Idle branding image picker returned invalid data')
            mp.osd_message(i18n.t('启动页图片读取失败'), 3)
            render_overlay()
            return
        end
        if data.cancelled then
            render_overlay()
            return
        end

        o.custom_enabled = true
        o.custom_width = tonumber(data.width) or 0
        o.custom_height = tonumber(data.height) or 0
        o.custom_stride = tonumber(data.stride) or o.custom_width * 4
        persist_options()
        publish_mode()
        render_overlay()
        mp.osd_message(i18n.t('启动页图片：已使用自定义图案'), 2)
    end)
end

local function reset_image()
    o.custom_enabled = false
    persist_options()
    remove_overlay()
    publish_mode()
    render_overlay()
    mp.osd_message(i18n.t('启动页图片：已恢复默认图案'), 2)
end

mp.register_script_message('select', select_image)
mp.register_script_message('reset', reset_image)
mp.register_script_message('refresh', render_overlay)
mp.register_script_message('branding-state', function(value)
    on_branding_state_change(nil, value)
end)

mp.observe_property('idle-active', 'bool', render_overlay)
mp.observe_property('osd-dimensions', 'native', render_overlay)
mp.observe_property(branding.KEYS.enabled, 'native', on_branding_state_change)
mp.observe_property('user-data/stats/visible', 'native', render_overlay)
mp.observe_property('user-data/uosc/menu/type', 'native', render_overlay)
mp.observe_property('user-data/iptv/connection-status/phase', 'native', render_overlay)
mp.register_event('shutdown', remove_overlay)

publish_mode()
render_overlay()
