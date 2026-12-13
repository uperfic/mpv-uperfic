local i18n = dofile(require("mp").command_native({"expand-path", "~~/script-modules/uperfic-i18n.lua"}))
-- mpv-Uperfic 官方光盘菜单中文入口。
-- 本地 ISO/光盘可选择自动进入原盘菜单或直达正片；远程 ISO 保持主标题路径。
local mp = require 'mp'
local msg = require 'mp.msg'
local utils = require 'mp.utils'
local options = require 'mp.options'

local MENU_TYPE = 'uperfic_disc_menu'
local runtime = dofile(mp.command_native({
    'expand-path', '~~/script-modules/bluray-runtime.lua'})
)
local o = {
    java_home = '',
    libbluray_cp = '',
}
options.read_options(o, 'disc_menu')
local bdj_runtime_state = {
    ready = false,
    detail = '尚未检测',
    hint = '',
    short_hint = 'BD-J 运行时未就绪 · HDMV 可用',
}
local uosc_top_bar = {
    mode = 'no-border',
    size = 40,
    controls = 'right',
    scale = 1,
    scale_fullscreen = 1,
}
local disc_session_loaded = false
local root_shortcuts_installed = false
local menu_select_shortcuts_installed = false
local menu_navigation_shortcuts_installed = false
local menu_navigation_grace_timer = nil
local menu_navigation_grace = false

local function read_uosc_top_bar_options()
    local path = mp.command_native({'expand-path', '~~/script-opts/uosc.conf'})
    local file = path and io.open(path, 'r') or nil
    if not file then return end
    for line in file:lines() do
        local key, value = line:match('^%s*([%w_%-]+)%s*=%s*([^#;]+)')
        if key and value then
            value = value:match('^%s*(.-)%s*$')
            if key == 'top_bar' then
                uosc_top_bar.mode = value
            elseif key == 'top_bar_size' then
                uosc_top_bar.size = tonumber(value) or uosc_top_bar.size
            elseif key == 'top_bar_controls' then
                uosc_top_bar.controls = value == 'yes' and 'right' or value
            elseif key == 'scale' then
                uosc_top_bar.scale = tonumber(value) or uosc_top_bar.scale
            elseif key == 'scale_fullscreen' then
                uosc_top_bar.scale_fullscreen = tonumber(value)
                    or uosc_top_bar.scale_fullscreen
            end
        end
    end
    file:close()
end

local function refresh_bdj_runtime_state()
    bdj_runtime_state = runtime.configure({
        java_home = o.java_home,
        libbluray_cp = o.libbluray_cp,
    })
    local ready = bdj_runtime_state.ready == true
    mp.set_property_bool('user-data/disc-menu/bdj-runtime-ready', ready)
    mp.set_property('user-data/disc-menu/bdj-runtime-detail',
        bdj_runtime_state.detail or '')
    mp.set_property_bool('user-data/disc-menu/bdj-process-environment-ready',
        bdj_runtime_state.process_environment_ready == true)
    mp.set_property('user-data/disc-menu/bdj-process-environment-detail',
        bdj_runtime_state.process_environment_detail or '')
    return ready
end

local function has_discnav_command()
    local commands = mp.get_property_native('command-list')
    if type(commands) ~= 'table' then return false end
    for _, command in ipairs(commands) do
        if type(command) == 'table' and command.name == 'discnav' then
            return true
        end
    end
    return false
end

local function is_remote_iso()
    return mp.get_property_native('user-data/auto-iso-loader/remote') == true
end

local function auto_menu_enabled()
    return mp.get_property_native(
        'user-data/auto-iso-loader/auto-local-menu') ~= false
end

local function native_menu_session_active()
    return mp.get_property_native(
        'user-data/auto-iso-loader/menu-session') ~= false
end

local function is_disc_source()
    local path = tostring(mp.get_property('stream-open-filename') or '')
    local demuxer = tostring(mp.get_property('demuxer') or '')
    if path:match('^bd://') or path:match('^br://') or path:match('^bluray://') or path:match('^dvd://') then
        return true
    end
    if demuxer == 'disc' then return true end
    if demuxer == 'lavf' or demuxer == 'libavformat' then
        return path:lower():match('%.iso([?#].*)?$') ~= nil
    end
    return false
end

local function close_menu()
    mp.commandv('script-message-to', 'uosc', 'close-menu', MENU_TYPE)
end

local function show_unavailable(message)
    close_menu()
    mp.osd_message(message, 3)
end

local function execute_action(action)
    close_menu()
    if not has_discnav_command() then
        show_unavailable('当前核心未包含光盘菜单支持')
        return
    end
    if not is_disc_source() then
        show_unavailable('请先打开本地光盘、蓝光原盘或 DVD ISO')
        return
    end
    if is_remote_iso() then
        show_unavailable('网盘 ISO 保持主标题播放，暂不进入菜单')
        return
    end
    if action ~= 'prev' and not native_menu_session_active() then
        mp.osd_message(i18n.t('正在重新载入原盘菜单（不会改变默认开关）'), 3)
        mp.commandv('script-message-to', 'auto_iso_loader',
            'open-menu-once', action)
        return
    end
    mp.commandv('discnav', action)
end

local function remove_root_shortcuts()
    if not root_shortcuts_installed then return end
    mp.remove_key_binding('uperfic-disc-root-home')
    mp.remove_key_binding('uperfic-disc-root-kp-home')
    root_shortcuts_installed = false
end

local function remove_menu_select_shortcuts()
    if not menu_select_shortcuts_installed then return end
    mp.remove_key_binding('uperfic-disc-select-enter')
    mp.remove_key_binding('uperfic-disc-select-kp-enter')
    menu_select_shortcuts_installed = false
end

local function remove_menu_navigation_shortcuts()
    if not menu_navigation_shortcuts_installed then return end
    for _, key in ipairs({'UP', 'DOWN', 'LEFT', 'RIGHT',
            'KP_UP', 'KP_DOWN', 'KP_LEFT', 'KP_RIGHT'}) do
        mp.remove_key_binding('uperfic-disc-nav-' .. key)
    end
    menu_navigation_shortcuts_installed = false
end

local function request_menu_navigation(action)
    if not disc_session_loaded or not is_disc_source() or is_remote_iso()
        or mp.get_property_native('user-data/uosc/menu/type') ~= nil
        or (mp.get_property_native('disc-menu-active') ~= true
            and not menu_navigation_grace)
    then
        return
    end
    mp.commandv('discnav', action)
end

local function install_menu_navigation_shortcuts()
    if menu_navigation_shortcuts_installed then return end
    local actions = {
        UP = 'up', DOWN = 'down', LEFT = 'left', RIGHT = 'right',
        KP_UP = 'up', KP_DOWN = 'down', KP_LEFT = 'left', KP_RIGHT = 'right',
    }
    for key, action in pairs(actions) do
        mp.add_forced_key_binding(key, 'uperfic-disc-nav-' .. key,
            function() request_menu_navigation(action) end, 'repeatable')
    end
    menu_navigation_shortcuts_installed = true
end

local function update_menu_navigation_shortcuts(active)
    if menu_navigation_grace_timer then
        menu_navigation_grace_timer:kill()
        menu_navigation_grace_timer = nil
    end
    local local_disc = disc_session_loaded and is_disc_source()
        and not is_remote_iso()
    if not local_disc or mp.get_property_native('user-data/uosc/menu/type') ~= nil then
        menu_navigation_grace = false
        remove_menu_navigation_shortcuts()
    elseif active == true then
        menu_navigation_grace = false
        install_menu_navigation_shortcuts()
    elseif menu_navigation_shortcuts_installed then
        -- A LINK_PI transition can briefly clear menu-active. Keep the
        -- arrows away from the global volume bindings until it settles.
        menu_navigation_grace = true
        menu_navigation_grace_timer = mp.add_timeout(0.8, function()
            menu_navigation_grace_timer = nil
            menu_navigation_grace = false
            if mp.get_property_native('disc-menu-active') ~= true then
                remove_menu_navigation_shortcuts()
            end
        end)
    end
end

local function request_menu_select()
    if not disc_session_loaded
        or not is_disc_source()
        or is_remote_iso()
        or mp.get_property_native('disc-menu-active') ~= true
    then
        return
    end
    mp.commandv('discnav', 'select')
end

local function request_root_menu()
    if not disc_session_loaded or not is_disc_source() or is_remote_iso() then
        return
    end
    if not native_menu_session_active() then
        mp.osd_message(i18n.t('正在重新载入蓝光菜单（仅本次）'), 3)
        mp.commandv('script-message-to', 'auto_iso_loader',
            'open-menu-once', 'menu')
    else
        mp.osd_message(i18n.t('正在返回蓝光菜单根目录'), 2)
        mp.commandv('discnav', 'menu')
    end
end

local function request_popup_menu()
    if not disc_session_loaded or not is_disc_source() or is_remote_iso() then
        return
    end
    if not native_menu_session_active() then
        mp.osd_message(i18n.t('正在重新载入蓝光播放菜单（仅本次）'), 3)
        mp.commandv('script-message-to', 'auto_iso_loader',
            'open-menu-once', 'popup')
    else
        mp.osd_message(i18n.t('切换蓝光弹出菜单'), 2)
        mp.commandv('discnav', 'popup')
    end
end

local function update_root_shortcuts()
    -- The core-owned {discnav} section handles Home while an authored menu is
    -- visible. During title/chapter playback that section is disabled, so keep
    -- Home as a local-disc-only route back to the root menu. Never shadow uosc
    -- menus, ordinary files, or remote ISO title mode.
    local should_install = disc_session_loaded
        and is_disc_source()
        and not is_remote_iso()
        and mp.get_property_native('disc-menu-active') ~= true
        and mp.get_property_native('user-data/uosc/menu/type') == nil
    if should_install and not root_shortcuts_installed then
        mp.add_forced_key_binding('HOME', 'uperfic-disc-root-home',
            request_root_menu)
        mp.add_forced_key_binding('KP_HOME', 'uperfic-disc-root-kp-home',
            request_root_menu)
        root_shortcuts_installed = true
    elseif not should_install then
        remove_root_shortcuts()
    end

    -- A user-level Enter binding can outrank the core's scoped discnav
    -- binding on some authored DVD menus. While a real local-disc highlight
    -- is active, route Enter directly to the VM; remove it immediately when
    -- the highlight/menu disappears so ordinary playback keeps its binding.
    local should_install_select = disc_session_loaded
        and is_disc_source()
        and not is_remote_iso()
        and mp.get_property_native('disc-menu-active') == true
        and mp.get_property_native('user-data/uosc/menu/type') == nil
    if should_install_select and not menu_select_shortcuts_installed then
        mp.add_forced_key_binding('ENTER', 'uperfic-disc-select-enter',
            request_menu_select)
        mp.add_forced_key_binding('KP_ENTER', 'uperfic-disc-select-kp-enter',
            request_menu_select)
        menu_select_shortcuts_installed = true
    elseif not should_install_select then
        remove_menu_select_shortcuts()
    end
end

local function top_bar_click_action()
    local x, y = mp.get_mouse_pos()
    local width = select(1, mp.get_osd_size())
    if not x or not y or not width or width <= 0 then return false end

    local border = mp.get_property_native('border')
    local title_bar = mp.get_property_native('title-bar')
    local fullscreen = mp.get_property_native('fullscreen') == true
    local maximized = mp.get_property_native('window-maximized') == true
    local top_bar_visible = uosc_top_bar.mode == 'always' or
        (uosc_top_bar.mode == 'no-border' and
            (border ~= true or title_bar == false or fullscreen))
    local hidpi_scale = tonumber(
        mp.get_property_native('display-hidpi-scale')) or 1
    local fullormaxed = fullscreen or maximized
    local ui_scale = fullormaxed
        and uosc_top_bar.scale_fullscreen or uosc_top_bar.scale
    local button_size = math.max(1, math.floor(
        uosc_top_bar.size * hidpi_scale * ui_scale + 0.5))
    local controls = uosc_top_bar.controls
    if not top_bar_visible or controls == 'no' or controls == ''
            or y < 0 or y > button_size or x < 0 or x > width then
        return false
    end

    local button
    if controls == 'left' then
        if x > button_size * 4 then return false end
        button = 3 - math.min(3, math.floor(x / button_size))
    else
        if x < width - button_size * 4 then return false end
        button = math.min(3, math.floor(
            (x - (width - button_size * 4)) / button_size))
    end
    if button == 0 then
        mp.commandv('script-message-to', 'ontop_mode', 'cycle')
    elseif button == 1 then
        mp.command('cycle window-minimized')
    elseif button == 2 then
        if fullscreen or maximized then
            mp.command('set fullscreen no; set window-maximized no')
        else
            mp.command('set window-maximized yes')
        end
    else
        mp.command('quit')
    end
    return true
end

local function handle_disc_mouse_click()
    -- The core's {discnav} input section owns left click while a disc menu is
    -- active. Route clicks over uosc's top-right chrome back to the window
    -- controls; all other clicks continue to the authored disc menu.
    if not top_bar_click_action() then
        mp.commandv('discnav', 'mouse-click')
    end
end

local function add_item(items, title, hint, action)
    items[#items + 1] = {
        title = title,
        hint = hint,
        value = action,
    }
end

local function open_menu()
    local supported = has_discnav_command()
    local disc = is_disc_source()
    local remote = is_remote_iso()
    local menu_active = mp.get_property_native('disc-menu-active') == true
    local auto_enabled = auto_menu_enabled()
    local native_session = native_menu_session_active()
    local bdj_ready = refresh_bdj_runtime_state()
    local items = {}
    local selected_index = supported and disc and not remote and 2 or 1

    add_item(items, '自动进入原盘菜单', auto_enabled
        and '● 已开启 · 本地原盘启动时优先进入自带菜单'
        or '○ 已关闭 · 本地原盘启动时直接播放主标题',
        'toggle-auto-menu')

    if not supported then
        add_item(items, '当前核心未启用光盘菜单', '请更新播放器核心', 'unsupported')
    elseif not disc then
        add_item(items, '请先打开本地光盘原盘', '蓝光 / DVD / ISO 会自动尝试进入菜单', 'not-disc')
    elseif remote then
        add_item(items, '网盘 ISO 暂不进入菜单', '继续使用主标题模式，不影响扫描与播放', 'remote')
    else
        local reload_hint = native_session and 'HDMV / BD-J Java 菜单'
            or '正片直达模式 · 选择后仅本次重新载入菜单'
        add_item(items, '回蓝光菜单根目录',
            menu_active and '● 当前菜单正在显示' or reload_hint, 'menu')
        add_item(items, '进入标题菜单', native_session
            and '返回当前光盘的标题选择'
            or '仅本次重新载入，可选择花絮、分集或其他标题',
            'title-menu')
        add_item(items, '打开播放快捷菜单', native_session
            and '正片播放时可用；部分原盘没有此菜单'
            or '仅本次重新载入；是否提供取决于原盘', 'popup')
        if native_session then
            add_item(items, '返回上一层', '关闭当前蓝光菜单', 'prev')
        end
    end

    add_item(items, 'BD-J Java 菜单环境',
        bdj_ready
            and ('● ' .. (bdj_runtime_state.summary or '系统 Java 已就绪'))
            or ('○ ' .. (bdj_runtime_state.short_hint or 'BD-J 运行时未就绪')),
        'runtime-status')

    local menu = {
        type = MENU_TYPE,
        title = '蓝光原盘菜单',
        fixed_columns = true,
        -- Keep the existing root-menu action focused for local discs so an
        -- immediate Enter cannot accidentally flip the new persistent switch.
        selected_index = selected_index,
        callback = {mp.get_script_name(), 'menu-event'},
        footnote = bdj_ready
            and (auto_enabled
                and '菜单内 Esc 返回 · 正片/分段播放时 Home 回蓝光菜单根目录'
                or '正片直达已开启 · 手动进入菜单时会仅本次重新载入原盘')
            or (bdj_runtime_state.short_hint
                or 'BD-J 运行时未就绪 · HDMV 可用'),
        items = items,
    }
    mp.commandv('script-message-to', 'uosc', 'open-menu', utils.format_json(menu))
end

mp.register_script_message('open', open_menu)
mp.add_key_binding(nil, 'open', open_menu)
mp.register_script_message('mouse-click', handle_disc_mouse_click)
mp.register_script_message('root', request_root_menu)
mp.register_script_message('popup', request_popup_menu)

mp.observe_property('disc-menu-active', 'bool', function()
    update_root_shortcuts()
    update_menu_navigation_shortcuts(mp.get_property_native('disc-menu-active'))
end)
mp.observe_property('user-data/uosc/menu/type', 'native', function()
    update_root_shortcuts()
    update_menu_navigation_shortcuts(mp.get_property_native('disc-menu-active'))
end)
mp.register_event('file-loaded', function()
    disc_session_loaded = is_disc_source() and not is_remote_iso()
    update_root_shortcuts()
    update_menu_navigation_shortcuts(mp.get_property_native('disc-menu-active'))
end)
mp.register_event('end-file', function()
    disc_session_loaded = false
    remove_root_shortcuts()
    remove_menu_select_shortcuts()
    if menu_navigation_grace_timer then
        menu_navigation_grace_timer:kill()
        menu_navigation_grace_timer = nil
    end
    menu_navigation_grace = false
    remove_menu_navigation_shortcuts()
end)

mp.register_script_message('menu-event', function(json)
    local event = utils.parse_json(json)
    if type(event) ~= 'table' or event.type ~= 'activate' or event.action then
        return
    end
    local action = tostring(event.value or '')
    if action == 'toggle-auto-menu' then
        close_menu()
        mp.commandv('script-message-to', 'auto_iso_loader',
            'set-auto-menu', 'toggle')
    elseif action == 'menu' or action == 'title-menu' or action == 'popup' or action == 'prev' then
        execute_action(action)
    elseif action == 'runtime-status' then
        close_menu()
        local ready = refresh_bdj_runtime_state()
        local text
        if ready then
            text = 'BD-J 运行时已就绪：' .. tostring(bdj_runtime_state.detail)
        else
            text = 'BD-J 运行时未就绪：' .. tostring(bdj_runtime_state.detail)
            if bdj_runtime_state.hint and bdj_runtime_state.hint ~= '' then
                text = text .. ' · ' .. bdj_runtime_state.hint
            end
        end
        mp.osd_message(text, ready and 5 or 8)
    else
        show_unavailable('当前光盘菜单不可用')
    end
end)

-- Configure the process before any disc stream can be opened. The early hook is
-- an idempotent safeguard for files loaded immediately at startup or by IPC.
read_uosc_top_bar_options()
refresh_bdj_runtime_state()
mp.add_hook('on_load', 5, function()
    refresh_bdj_runtime_state()
end)

local bdj_ready = bdj_runtime_state.ready == true
msg.info('中文光盘菜单入口已加载（本地启动模式可选，BD-J 运行环境'
    .. (bdj_ready and '已就绪'
        or ('未就绪：' .. tostring(bdj_runtime_state.short_hint)))
    .. '，远程 ISO 保持主标题）')
