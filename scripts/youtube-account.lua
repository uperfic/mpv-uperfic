local i18n = dofile(require("mp").command_native({"expand-path", "~~/script-modules/uperfic-i18n.lua"}))
-- User-triggered local YouTube Cookie login for mpv-Uperfic.

local mp = require 'mp'
local msg = require 'mp.msg'
local utils = require 'mp.utils'

local MENU_TYPE = 'youtube_account'
local LOGIN_WAIT_SECONDS = 180
local platform = dofile(mp.command_native({'expand-path', '~~/script-modules/uperfic-platform.lua'}))
-- Python 运行时：POSIX 用 online-media/runtime/python3 启动器，Windows 用 PATH 里的 python.exe
local python_path = platform.python_runtime()
local helper_path = mp.command_native({'expand-path', '~~/online-media/youtube_cookie_import.py'})
local cookie_path = mp.command_native({'expand-path', '~~/online-media/youtube-cookies.txt'})
local js_path = mp.command_native({'expand-path', '~~/online-media/runtime/deno'})

local function validation_args(args)
    args[#args + 1] = '--js-runtime'
    args[#args + 1] = js_path
    local proxy = mp.get_property('http-proxy', '')
    if proxy ~= '' then
        args[#args + 1] = '--proxy'
        args[#args + 1] = proxy
    end
    return args
end

local state = {
    request = nil,
    ticket = 0,
    account_status = 'checking',
    logged_in = false,
    browser = '',
    login_hint_timer = nil,
    login_started_at = 0,
}

local function file_exists(path)
    local info = path and utils.file_info(path)
    return info and info.is_file == true
end

local function publish_account()
    mp.set_property_bool('user-data/youtube-account/logged-in', state.logged_in)
    mp.set_property_native('user-data/youtube-account/status', state.account_status)
    mp.set_property_native('user-data/youtube-account/browser', state.browser)
end

local function account_status_from_result(data)
    if data and data.ok == true and data.logged_in == true and data.validated == true then
        return 'ready'
    end
    local status = data and data.status
    if status == 'missing' or status == 'invalid' or status == 'expired' then return status end
    return 'unavailable'
end

local function remove_cancel_binding()
    mp.remove_key_binding('youtube-account-cancel')
end

local function stop_login_hint()
    if state.login_hint_timer then
        state.login_hint_timer:kill()
        state.login_hint_timer = nil
    end
end

local function show_login_hint()
    local elapsed = math.max(0, math.floor(mp.get_time() - state.login_started_at))
    local remaining = math.max(0, LOGIN_WAIT_SECONDS - elapsed)
    mp.osd_message(i18n.t('正在读取并验证 YouTube 登录状态…\n')
        .. i18n.t('已有登录会直接复用；如打开专用窗口，完成登录后请关闭它 · 剩余 ')
        .. remaining .. i18n.t('s · Esc 取消'), 4)
end

local function abort_request()
    state.ticket = state.ticket + 1
    if state.request then
        pcall(mp.abort_async_command, state.request)
        state.request = nil
    end
    stop_login_hint()
    remove_cancel_binding()
end

local function run_helper(args, callback)
    if not file_exists(python_path) or not file_exists(helper_path) then
        callback(nil, 'YouTube 登录组件缺失，请重新解压完整播放器')
        return nil
    end
    return mp.command_native_async({
        name = 'subprocess', playback_only = false,
        capture_stdout = true, capture_stderr = true,
        args = args,
    }, function(_success, result)
        local data = result and utils.parse_json(result.stdout or '') or nil
        if type(data) ~= 'table' then
            callback(nil, 'YouTube 登录组件没有返回有效结果')
            return
        end
        callback(data, nil)
    end)
end

local open_menu

local function refresh_account_status(callback)
    if state.request then
        if callback then callback() end
        return
    end
    state.account_status = 'validating'
    state.logged_in = false
    publish_account()
    if not file_exists(cookie_path) then
        state.logged_in = false
        state.account_status = 'missing'
        publish_account()
        if callback then callback() end
        return
    end
    local ticket = state.ticket + 1
    state.ticket = ticket
    state.request = run_helper(validation_args({
        python_path, helper_path, 'status', '--cookie-file', cookie_path,
    }), function(data)
        if ticket ~= state.ticket then return end
        state.request = nil
        state.logged_in = data and data.ok == true and data.logged_in == true and data.validated == true or false
        state.account_status = account_status_from_result(data)
        publish_account()
        if callback then callback() end
    end)
end

open_menu = function(skip_refresh)
    local status_hint = '正在验证 YouTube 账号…'
    if state.account_status ~= 'checking' and state.account_status ~= 'validating' then
        status_hint = state.logged_in and 'YouTube 账号已连接'
            or (state.account_status == 'unavailable' and '暂时无法验证，请检查代理或稍后重试')
            or (file_exists(cookie_path) and '登录状态无效，请重新获取' or '未登录 · 仍可匿名播放')
    end
    local items = {
        {
            title = '账号状态', hint = status_hint,
            selectable = false, interaction_role = 'status',
        },
        {
            title = state.logged_in and '刷新登录状态' or '获取登录',
            hint = '优先复用专用登录 · 必要时才验证',
            icon = 'login',
            value = {'script-message-to', mp.get_script_name(), 'login'},
        },
    }
    if file_exists(cookie_path) then
        items[#items + 1] = {
            title = '清除播放器登录',
            hint = '只删播放器副本，不退出浏览器',
            icon = 'logout',
            value = {'script-message-to', mp.get_script_name(), 'logout'},
        }
    end
    items[#items + 1] = {
        title = '隐私说明',
        hint = '独立于常用浏览器；YouTube Cookie 仅存本机',
        selectable = false, muted = true, interaction_role = 'status',
    }
    local menu = {
        type = MENU_TYPE,
        title = 'YouTube 登录验证',
        min_width = 620,
        search_style = 'disabled',
        -- 打开时不预选任何一行（uosc 的「指针模式打开」，与 douyu-account 一致）：
        -- 菜单里没有任何高亮，直到用户主动把指针挪动一段距离，才由指针接管选中。
        -- 状态检查回来后的那次 `update-menu` 重建也会保留「零高亮」状态。
        mouse_nav = true,
        items = items,
    }
    local current_type = mp.get_property_native('user-data/uosc/menu/type')
    mp.commandv('script-message-to', 'uosc',
        current_type == MENU_TYPE and 'update-menu' or 'open-menu', utils.format_json(menu))
    if not skip_refresh then
        refresh_account_status(function() open_menu(true) end)
    end
end

local function retry_failed_youtube()
    local platform = tostring(mp.get_property_native('user-data/online-media/platform') or '')
    local status = tostring(mp.get_property_native('user-data/online-media/status') or '')
    if platform == 'youtube' and status == 'error' then
        mp.commandv('script-message-to', 'online_media', 'online-media-retry')
        return true
    end
    return false
end

local function start_login()
    if state.request and state.account_status == 'importing' then
        show_login_hint()
        return
    end
    local previous_logged_in = state.logged_in
    local previous_status = state.account_status
    abort_request()
    mp.commandv('script-message-to', 'uosc', 'close-menu', MENU_TYPE)
    local ticket = state.ticket + 1
    state.ticket = ticket
    state.account_status = 'importing'
    state.logged_in = false
    publish_account()
    state.login_started_at = mp.get_time()
    show_login_hint()
    state.login_hint_timer = mp.add_periodic_timer(3, show_login_hint)
    mp.add_forced_key_binding('ESC', 'youtube-account-cancel', function()
        if ticket ~= state.ticket then return end
        abort_request()
        state.account_status = previous_status
        state.logged_in = previous_logged_in
        publish_account()
        mp.osd_message(i18n.t('已取消 YouTube 登录'), 3)
    end)
    state.request = run_helper(validation_args({
        python_path, helper_path, 'login', '--cookie-file', cookie_path,
        '--browser', 'auto', '--timeout', tostring(LOGIN_WAIT_SECONDS),
    }), function(data, error_message)
        if ticket ~= state.ticket then return end
        state.request = nil
        stop_login_hint()
        remove_cancel_binding()
        if not data or data.ok ~= true or data.validated ~= true or data.logged_in ~= true then
            local message = error_message or (data and data.message) or 'YouTube 登录未完成'
            mp.osd_message(message, 7)
            state.logged_in = false
            state.account_status = account_status_from_result(data)
            publish_account()
            open_menu(true)
            return
        end
        state.logged_in = true
        state.account_status = 'ready'
        state.browser = tostring(data.browser or '')
        publish_account()
        local browser_label = state.browser == 'edge' and 'Edge' or 'Chrome'
        local reused = tostring(data.source or '') == 'persistent-profile'
        local prefix = reused and '已复用 YouTube 登录状态（' .. browser_label .. '）'
            or 'YouTube 登录已保存（' .. browser_label .. '）'
        if retry_failed_youtube() then
            mp.osd_message(prefix .. i18n.t('：正在重试视频'), 4)
        else
            mp.osd_message(prefix, 4)
        end
    end)
end

local function logout()
    abort_request()
    local existed = file_exists(cookie_path)
    local removed = not existed or os.remove(cookie_path)
    state.logged_in = false
    state.account_status = removed and 'missing' or 'invalid'
    state.browser = ''
    publish_account()
    if removed then
        mp.osd_message(i18n.t('已删除播放器 Cookie 副本；浏览器账号不受影响'), 3)
    else
        msg.error('Unable to remove YouTube cookie file')
        mp.osd_message(i18n.t('Cookie 文件正在被占用，暂时无法清除'), 4)
    end
    open_menu(true)
end

mp.register_script_message('open', function() open_menu(false) end)
mp.register_script_message('login', start_login)
mp.register_script_message('logout', logout)
mp.register_script_message('validation-result', function(status)
    if status ~= 'ready' and status ~= 'expired' and status ~= 'invalid' and status ~= 'unavailable' then return end
    if state.request then
        if state.account_status == 'importing' then return end
        abort_request()
    end
    state.logged_in = status == 'ready'
    state.account_status = status
    publish_account()
end)
mp.register_event('shutdown', abort_request)

refresh_account_status()
