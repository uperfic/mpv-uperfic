local i18n = dofile(require("mp").command_native({"expand-path", "~~/script-modules/uperfic-i18n.lua"}))
-- User-triggered local Douyin Cookie login for mpv-Uperfic.
--
-- 抖音没有能纯本地生成二维码的扫码接口（`sso.douyin.com/passport/web/get_qrcode`
-- 对非浏览器请求回「路由已封禁」，`login.douyin.com` 的同名路由回 4031 安全风险），
-- 所以登录走「浏览器扫码 → 本机读 Cookie」：helper 复用浏览器里已有的抖音登录，
-- 没有就打开浏览器让用户用手机扫码，检测到登录 Cookie 后立刻存本机副本。
-- 与 douyu-account.lua 同一套流程，差别只在浏览器是 Firefox 系列、且会主动打开登录页。

local mp = require 'mp'
local msg = require 'mp.msg'
local utils = require 'mp.utils'

local MENU_TYPE = 'douyin_account'
local LOGIN_WAIT_SECONDS = 180
local platform = dofile(mp.command_native({'expand-path', '~~/script-modules/uperfic-platform.lua'}))
-- Python 运行时：POSIX 用 online-media/runtime/python3 启动器，Windows 用 PATH 里的 python.exe
local python_path = platform.python_runtime()
local helper_path = mp.command_native({'expand-path', '~~/online-media/douyin_login.py'})
local cookie_path = mp.command_native({'expand-path', '~~/online-media/douyin-cookies.txt'})

local state = {
    request = nil,
    ticket = 0,
    account_status = 'checking',
    logged_in = false,
    expires_in_days = -1,
    login_hint_timer = nil,
    login_started_at = 0,
}

local function file_exists(path)
    local info = path and utils.file_info(path)
    return info and info.is_file == true
end

local function publish_account()
    mp.set_property_bool('user-data/douyin-account/logged-in', state.logged_in)
    mp.set_property_native('user-data/douyin-account/status', state.account_status)
end

local function account_status_from_result(data)
    if data and data.ok == true and data.logged_in == true then
        return 'ready'
    end
    local status = data and data.status
    if status == 'missing' or status == 'invalid' or status == 'expired' then return status end
    return 'unavailable'
end

local function remove_cancel_binding()
    mp.remove_key_binding('douyin-account-cancel')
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
    mp.osd_message(i18n.t('正在读取抖音登录…\n')
        .. i18n.t('在浏览器里扫码登录抖音，登录完成后会自动保存 · 剩余 ')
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
        callback(nil, '抖音登录组件缺失，请重新解压完整播放器')
        return nil
    end
    return mp.command_native_async({
        name = 'subprocess', playback_only = false,
        capture_stdout = true, capture_stderr = true,
        args = args,
    }, function(_success, result)
        local data = result and utils.parse_json(result.stdout or '') or nil
        if type(data) ~= 'table' then
            callback(nil, '抖音登录组件没有返回有效结果')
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
        state.account_status = 'missing'
        publish_account()
        if callback then callback() end
        return
    end
    local ticket = state.ticket + 1
    state.ticket = ticket
    state.request = run_helper({
        python_path, helper_path, 'status', '--cookie-file', cookie_path,
    }, function(data)
        if ticket ~= state.ticket then return end
        state.request = nil
        state.logged_in = data and data.ok == true and data.logged_in == true or false
        state.account_status = account_status_from_result(data)
        state.expires_in_days = state.logged_in and (tonumber(data and data.expires_in_days) or -1) or -1
        publish_account()
        if callback then callback() end
    end)
end

local function status_hint()
    if state.account_status == 'checking' or state.account_status == 'validating' then
        return '正在检查本机登录凭据…'
    end
    if state.logged_in then
        if state.expires_in_days >= 0 then
            return '已登录 · 凭据约 ' .. state.expires_in_days .. ' 天后过期'
        end
        return '已登录 · 解析时自动使用'
    end
    if state.account_status == 'expired' then return '凭据已过期，请重新登录' end
    if file_exists(cookie_path) then return '凭据无效，请重新登录' end
    return '未登录 · 部分直播清晰度可能受限'
end

-- 与 douyu_account 一致：打开菜单不重跑状态检查，避免异步回来的 update-menu 把刚打开
-- 的菜单重建一遍（中文提示与首行会跟着跳）。要复核点「登录抖音 / 刷新登录状态」。
open_menu = function()
    local items = {
        {
            title = '账号状态', hint = status_hint(),
            selectable = false, interaction_role = 'status',
        },
        {
            title = state.logged_in and '刷新登录状态' or '登录抖音',
            hint = '打开浏览器用手机扫码登录；已有登录会直接复用',
            icon = 'login',
            value = {'script-message-to', mp.get_script_name(), 'login'},
        },
    }
    if file_exists(cookie_path) then
        items[#items + 1] = {
            title = '退出登录',
            hint = '只删播放器本机副本，不退出浏览器账号',
            icon = 'logout',
            value = {'script-message-to', mp.get_script_name(), 'logout'},
        }
    end
    items[#items + 1] = {
        title = '隐私说明',
        hint = '只在需要时打开抖音登录页；Cookie 仅存本机，不上传',
        selectable = false, muted = true, interaction_role = 'status',
    }
    local menu = {
        type = MENU_TYPE,
        title = '抖音账号登录',
        min_width = 620,
        search_style = 'disabled',
        mouse_nav = true,
        items = items,
    }
    local current_type = mp.get_property_native('user-data/uosc/menu/type')
    mp.commandv('script-message-to', 'uosc',
        current_type == MENU_TYPE and 'update-menu' or 'open-menu', utils.format_json(menu))
end

local function retry_failed_douyin()
    local platform = tostring(mp.get_property_native('user-data/online-media/platform') or '')
    local status = tostring(mp.get_property_native('user-data/online-media/status') or '')
    if platform == 'douyin' and status == 'error' then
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
    mp.add_forced_key_binding('ESC', 'douyin-account-cancel', function()
        if ticket ~= state.ticket then return end
        abort_request()
        state.account_status = previous_status
        state.logged_in = previous_logged_in
        publish_account()
        mp.osd_message(i18n.t('已取消抖音登录'), 3)
    end)
    state.request = run_helper({
        python_path, helper_path, 'login', '--cookie-file', cookie_path,
        '--browser', 'auto', '--timeout', tostring(LOGIN_WAIT_SECONDS), '--open',
    }, function(data, error_message)
        if ticket ~= state.ticket then return end
        state.request = nil
        stop_login_hint()
        remove_cancel_binding()
        if not data or data.ok ~= true or data.logged_in ~= true then
            local message = error_message or (data and data.message) or '抖音登录未完成'
            mp.osd_message(message, 7)
            state.account_status = account_status_from_result(data)
            state.logged_in = false
            publish_account()
            open_menu()
            return
        end
        state.logged_in = true
        state.account_status = 'ready'
        state.expires_in_days = tonumber(data.expires_in_days) or -1
        publish_account()
        local reused = tostring(data.source or '') == 'existing-session'
        local prefix = reused and '已复用浏览器里的抖音登录' or '抖音登录已保存'
        if retry_failed_douyin() then
            mp.osd_message(prefix .. i18n.t('：正在重试直播'), 4)
        elseif previous_status == 'ready' then
            mp.osd_message(prefix, 3)
        else
            mp.osd_message(prefix .. i18n.t('：直播解析会自动带上登录态'), 4)
        end
    end)
end

local function logout()
    abort_request()
    local existed = file_exists(cookie_path)
    local removed = not existed or os.remove(cookie_path)
    state.logged_in = false
    state.account_status = removed and 'missing' or 'invalid'
    state.expires_in_days = -1
    publish_account()
    if removed then
        mp.osd_message(i18n.t('已删除播放器本机的抖音登录凭据；浏览器账号不受影响'), 3)
    else
        msg.error('Unable to remove Douyin cookie file')
        mp.osd_message(i18n.t('Cookie 文件正在被占用，暂时无法清除'), 4)
    end
    open_menu()
end

mp.register_script_message('open', open_menu)
mp.register_script_message('login', start_login)
mp.register_script_message('logout', logout)
mp.register_event('shutdown', abort_request)

refresh_account_status(function()
    if mp.get_property_native('user-data/uosc/menu/type') == MENU_TYPE then open_menu() end
end)
