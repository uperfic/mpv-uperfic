local i18n = dofile(require("mp").command_native({"expand-path", "~~/script-modules/uperfic-i18n.lua"}))
local mp = require "mp"
local msg = require "mp.msg"
local utils = require "mp.utils"

local module_path = mp.command_native({"expand-path", "~~/script-modules/?.lua"}) or ""
package.path = module_path .. ";" .. package.path
local client_ok, client = pcall(require, "network-connections")
if not client_ok or type(client.request) ~= "function" then
    msg.warn("Network connection manager is unavailable")
    local function unavailable() mp.osd_message(i18n.t("网盘组件暂不可用，请检查安装是否完整"), 4) end
    mp.register_script_message("open", unavailable)
    mp.register_script_message("edit", unavailable)
    mp.register_script_message("actions", unavailable)
    return
end

local menu_type = "webdav_shortcut"
local binding_prefix = "webdav-shortcut-inline-"
local types = {"alist", "webdav", "smb", "sftp"}
local type_labels = {alist = "AList / OpenList", webdav = "WebDAV", smb = "SMB", sftp = "SFTP"}
local status_labels = {
    saved = i18n.t("已保存"), connecting = i18n.t("正在连接"), available = i18n.t("目录可访问"),
    auth_required = i18n.t("需要认证"), unreachable = i18n.t("暂不可达"), host_key_required = i18n.t("待确认服务器身份"),
    host_key_changed = i18n.t("服务器身份已变更"), credentials_unavailable = i18n.t("凭据无法读取"),
}
local labels = {
    name = i18n.t("名称（选填）"), address = i18n.t("完整地址"), username = i18n.t("账号"), password = i18n.t("密码"),
    root = i18n.t("起始目录"), share = i18n.t("共享名"), domain = i18n.t("域"), port = i18n.t("端口"),
    private_key = i18n.t("私钥文件"), passphrase = i18n.t("私钥口令"),
}
local state = {visible = false, generation = 0, view = "connections", profiles = {},
    busy = false, error = nil, active_id = nil, default_id = nil, browser_open = false,
    browser_view = nil, browser_data = nil, search = nil}
local form = {}
local pending_cancel, picker, busy_timer
local reopen_menu = false
local render, show_connections, show_form, show_manage, submit, activate, dispatch
local remove_inline_bindings, start_inline_edit, stop_inline_edit, switch_inline_field
local browser_menu, browser_search_menu, refresh_browser_menu, run_search

local function trim(value) return tostring(value or ""):gsub("^%s+", ""):gsub("%s+$", "") end
local function command(action, ...)
    return {"script-message-to", mp.get_script_name(), action, ...}
end
local function invalidate()
    state.generation = state.generation + 1
    if pending_cancel then pcall(pending_cancel); pending_cancel = nil end
    if busy_timer then busy_timer:kill(); busy_timer = nil end
    mp.remove_key_binding(binding_prefix .. "opening-escape")
    mp.remove_key_binding(binding_prefix .. "opening-click")
    state.opening = false
    state.busy, state.busy_feedback, state.busy_action = false, false, nil
end
local function hide()
    invalidate()
    state.visible = false
    if state.search and state.search.cancel then pcall(state.search.cancel) end
    state.browser_open, state.browser_view, state.browser_data, state.search = false, nil, nil, nil
    state.browser_id, state.browser_path = nil, nil
    remove_inline_bindings()
    form.edit_field = nil
    -- Do not keep typed secrets after a dismissed form.
    form.password, form.passphrase = "", ""
    state.trust = nil
end
local function begin_view(view)
    invalidate()
    remove_inline_bindings()
    form.edit_field = nil
    state.visible, state.view, state.error = true, view, nil
end
local function error_message(data, err)
    local value = tostring((type(data) == "table" and data.message) or err or i18n.t("请求失败，请稍后重试"))
    for _, field in ipairs({"password", "passphrase"}) do
        local secret = tostring(form[field] or "")
        if secret ~= "" then value = value:gsub(secret:gsub("([^%w])", "%%%1"), i18n.t("[已隐藏]")) end
    end
    return i18n.text(value)
end
local function request(action, payload, callback, quiet_open)
    invalidate()
    local generation = state.generation
    state.busy, state.error, state.busy_action = true, nil, action
    state.opening = quiet_open == true
    if quiet_open then
        mp.add_forced_key_binding("esc", binding_prefix .. "opening-escape", hide)
        mp.add_forced_key_binding("MBTN_LEFT", binding_prefix .. "opening-click", function(info)
            if info.event == "down" or info.event == "press" then hide() end
        end, {complex = true})
    else
        render()
        busy_timer = mp.add_timeout(0.18, function()
            if generation ~= state.generation or not state.visible or not state.busy then return end
            state.busy_feedback = true
            render()
        end)
    end
    local completed = false
    local cancel = client.request(action, payload or {}, function(data, err)
        completed = true
        if generation ~= state.generation or not state.visible then return end
        if busy_timer then busy_timer:kill(); busy_timer = nil end
        mp.remove_key_binding(binding_prefix .. "opening-escape")
        mp.remove_key_binding(binding_prefix .. "opening-click")
        state.opening = false
        pending_cancel, state.busy, state.busy_feedback, state.busy_action = nil, false, false, nil
        callback(data, err)
    end)
    if not completed and generation == state.generation then pending_cancel = cancel end
end
local function set_button()
    mp.commandv("script-message-to", "uosc", "set-button", "webdav_shortcut", utils.format_json({
        icon = "cloud", tooltip = i18n.t("网盘与服务器（右键：切换连接）"),
        command = command("open"), secondary_command = command("actions"),
    }))
end
local function profile_by_id(id)
    for _, profile in ipairs(state.profiles) do if profile.id == id then return profile end end
end
local function profile_title(profile)
    return trim(profile.name) ~= "" and profile.name or (type_labels[profile.type] or i18n.t("服务器"))
end
local browser_type = "webdav_browser"
local browser_media_extensions = {}
for extension in ("mp4 mkv webm avi mov flv wmv ts m2ts mts mpg mpeg m4v 3gp ogv rmvb rm vob iso "
    .. "mp3 flac m4a aac ogg opus wav wma ape alac dts ac3 mka"):gmatch("%S+") do
    browser_media_extensions[extension] = true
end
local browser_subtitle_extensions = {srt = true, ass = true, ssa = true, vtt = true, sup = true, sub = true}
local function browser_extension(name)
    return (tostring(name or ""):match("%.([%w]+)$") or ""):lower()
end
local function browser_parent(path)
    path = tostring(path or "/"):gsub("/+$", "")
    if path == "" then return "/" end
    local parent = path:match("^(.*)/[^/]+$")
    return parent and parent ~= "" and parent or "/"
end
local function browser_title(id, path)
    local profile = profile_by_id(id)
    local name = profile and profile_title(profile) or i18n.t("网盘与服务器")
    return name .. (path == "/" and "/" or path .. "/")
end
local function browser_command(action, ...)
    local value = {"script-message-to", mp.get_script_name(), action}
    for _, argument in ipairs({...}) do value[#value + 1] = tostring(argument) end
    return value
end
local function browser_send(data)
    local json = utils.format_json(data)
    if not json then return end
    if mp.get_property_native("user-data/uosc/menu/type") == browser_type then
        mp.commandv("script-message-to", "uosc", "update-menu", json)
    else
        mp.commandv("script-message-to", "uosc", "open-menu", json)
    end
end
-- 过渡/错误菜单同样需要 callback + on_close：否则 Esc 关闭后状态不清理，
-- 迟到的响应会把菜单重新弹出来，错误菜单里的 item.actions 也会失效。
local function browser_meta()
    return {callback = {mp.get_script_name(), "menu-event", tostring(state.generation)},
        on_close = browser_command("browser-closed")}
end
local function browser_loading(id, path)
    local menu = {type = browser_type, title = browser_title(id, path), items = {
        {title = i18n.t("正在读取目录…"), selectable = false, muted = true, italic = true, align = "center"}}}
    for key, value in pairs(browser_meta()) do menu[key] = value end
    browser_send(menu)
end
local function browser_status(id, path, text)
    local menu = {type = browser_type, title = browser_title(id, path), items = {
        {title = text, selectable = false, muted = true, align = "center"},
        {title = i18n.t("返回目录"), icon = "arrow_back", keep_open = true,
            value = browser_command("browse-path", id, browser_parent(path))}}}
    for key, value in pairs(browser_meta()) do menu[key] = value end
    browser_send(menu)
end
local state_module_ok, state_module = pcall(dofile,
    mp.command_native({"expand-path", "~~/script-modules/uperfic-state.lua"}))
if not state_module_ok or type(state_module) ~= "table" then
    state_module = {read = function(_, default) return default end, update = function() return true end}
end
local prefs = {sorts = {}, favorites = {}}
local function normalize_prefs(value)
    local result = {sorts = {}, favorites = {}}
    if type(value) ~= "table" then return result end
    if type(value.sorts) == "table" then
        for id, sort in pairs(value.sorts) do
            if type(id) == "string" and type(sort) == "table" then
                local key = (sort.key == "size" or sort.key == "modified") and sort.key or "name"
                result.sorts[id] = {key = key, desc = sort.desc == true}
            end
        end
    end
    if type(value.favorites) == "table" then
        for _, favorite in ipairs(value.favorites) do
            if type(favorite) == "table" and type(favorite.id) == "string" and favorite.id ~= ""
                and type(favorite.path) == "string" and favorite.path:sub(1, 1) == "/" then
                result.favorites[#result.favorites + 1] = {id = favorite.id, path = favorite.path,
                    title = type(favorite.title) == "string" and favorite.title or favorite.path}
            end
        end
    end
    return result
end
local function load_prefs()
    local ok, value = pcall(state_module.read, "network_media", {})
    prefs = normalize_prefs(ok and value or {})
end
local function save_prefs()
    pcall(state_module.update, "network_media", function()
        return {sorts = prefs.sorts, favorites = prefs.favorites}
    end)
end
load_prefs()
local function browser_size(value)
    local size = tonumber(value)
    if not size or size < 0 then return nil end
    local units = {"B", "KB", "MB", "GB", "TB"}
    local index = 1
    while size >= 1024 and index < #units do size, index = size / 1024, index + 1 end
    return index == 1 and string.format("%d B", size) or string.format("%.1f %s", size, units[index])
end
local function browser_modified(value)
    if type(value) == "number" then value = os.date("!%Y-%m-%dT%H:%M:%S", value) end
    if type(value) ~= "string" or value == "" then return nil end
    local year, month, day, hour, minute = value:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)[T ](%d%d):(%d%d)")
    if not year then return nil end
    return string.format("%s-%s-%s %s:%s", year, month, day, hour, minute)
end
local function browser_entry_hint(entry)
    local parts = {}
    local size = browser_size(entry.size)
    if size then parts[#parts + 1] = size end
    local modified = browser_modified(entry.modified)
    if modified then parts[#parts + 1] = modified end
    return #parts > 0 and table.concat(parts, " · ") or nil
end
local function sort_pref(id)
    local value = prefs.sorts[id]
    if type(value) ~= "table" then
        value = {key = "name", desc = false}
        prefs.sorts[id] = value
    end
    return value
end
local sort_labels = {name = i18n.t("名称"), size = i18n.t("大小"), modified = i18n.t("修改时间")}
local function sort_label(pref)
    return (sort_labels[pref.key] or sort_labels.name) .. (pref.desc and " ↓" or " ↑")
end
local function entry_sort_key(entry, key)
    if key == "size" then
        local size = tonumber(entry.size)
        return size and size >= 0 and size or -1
    elseif key == "modified" then
        local modified = entry.modified
        if type(modified) == "number" then return os.date("!%Y-%m-%dT%H:%M:%S", modified) end
        return type(modified) == "string" and modified or ""
    end
    return tostring(entry.name or ""):lower()
end
local function browser_partition(entries, id)
    local directories, files = {}, {}
    for _, entry in ipairs(entries or {}) do
        if entry.directory == true then
            directories[#directories + 1] = entry
        elseif browser_media_extensions[browser_extension(entry.name)] and type(entry.url) == "string" then
            files[#files + 1] = entry
        end
    end
    local pref = sort_pref(id)
    local function compare(left, right)
        local a, b = entry_sort_key(left, pref.key), entry_sort_key(right, pref.key)
        if a == b then a, b = tostring(left.name or ""):lower(), tostring(right.name or ""):lower() end
        if pref.desc then return a > b end
        return a < b
    end
    table.sort(directories, compare)
    table.sort(files, compare)
    return directories, files
end
local function favorite_index(id, path)
    for index, favorite in ipairs(prefs.favorites) do
        if favorite.id == id and favorite.path == path then return index end
    end
end
local function favorite_title(id, path)
    if path == "/" then
        local profile = profile_by_id(id)
        return profile and profile_title(profile) or i18n.t("根目录")
    end
    return path:match("([^/]+)$") or path
end
local function save_favorites()
    save_prefs()
end
local function remove_favorite(id, path)
    local index = favorite_index(id, path)
    if not index then return end
    table.remove(prefs.favorites, index)
    save_favorites()
    mp.osd_message(i18n.t("已取消收藏"), 2)
end
local function toggle_favorite(id, path)
    if favorite_index(id, path) then
        remove_favorite(id, path)
    else
        prefs.favorites[#prefs.favorites + 1] = {id = id, path = path, title = favorite_title(id, path)}
        save_favorites()
        mp.osd_message(i18n.t("已加入收藏"), 2)
    end
end
local function favorite_menu_items()
    local items = {}
    for _, favorite in ipairs(prefs.favorites) do
        items[#items + 1] = {title = favorite.title, hint = favorite.path, icon = "folder", keep_open = true,
            value = browser_command("browse-path", favorite.id, favorite.path),
            actions = {{name = "favorite-remove", icon = "delete"}}, actions_place = "inside"}
    end
    if #items > 0 then
        items[#items + 1] = {title = i18n.t("清空收藏"), icon = "delete_sweep", keep_open = true,
            value = browser_command("browser-favorites-clear")}
    end
    return items
end
local function encode_relative_path(path)
    local relative = tostring(path or ""):gsub("^/+", "")
    return (relative:gsub("[^%w%-%._~/]", function(character)
        return string.format("%%%02X", string.byte(character))
    end))
end
local function browser_match_subtitles(name, subtitles)
    local stem = tostring(name or ""):gsub("%.[%w]+$", "")
    local matches = {}
    for _, subtitle in ipairs(subtitles) do
        local other = tostring(subtitle.name or ""):gsub("%.[%w]+$", "")
        if type(subtitle.stream_url) == "string" and (other == stem or other:sub(1, #stem + 1) == stem .. ".") then
            matches[#matches + 1] = subtitle.stream_url
        end
    end
    return matches
end
function browser_menu(data, path)
    local id = data.profile_id
    local subtitles = {}
    for _, entry in ipairs(data.entries or {}) do
        if browser_subtitle_extensions[browser_extension(entry.name)] then subtitles[#subtitles + 1] = entry end
    end
    local items = {}
    if path ~= "/" then
        items[#items + 1] = {title = "..", hint = i18n.t("上级目录"), separator = true, keep_open = true,
            value = browser_command("browse-path", id, browser_parent(path))}
    end
    items[#items + 1] = {title = i18n.t("刷新目录"), icon = "refresh", keep_open = true,
        value = browser_command("browse-path", id, path, "refresh")}
    if path ~= "/" then
        items[#items + 1] = {title = i18n.t("返回根目录"), icon = "home", keep_open = true,
            value = browser_command("browse-path", id, "/")}
    end
    items[#items + 1] = {title = i18n.t("搜索…"), icon = "search", keep_open = true,
        value = browser_command("browser-search-open", id, path)}
    local pref = sort_pref(id)
    items[#items + 1] = {title = i18n.t("排序：") .. sort_label(pref), icon = "sort", keep_open = true, items = {
        {title = i18n.t("名称"), keep_open = true, value = browser_command("browser-sort", id, "name")},
        {title = i18n.t("大小"), keep_open = true, value = browser_command("browser-sort", id, "size")},
        {title = i18n.t("修改时间"), keep_open = true, value = browser_command("browser-sort", id, "modified")},
        {title = pref.desc and i18n.t("切换为升序 ↑") or i18n.t("切换为降序 ↓"),
            icon = pref.desc and "arrow_upward" or "arrow_downward", keep_open = true,
            value = browser_command("browser-sort", id, "toggle")},
    }}
    local favorite = favorite_index(id, path) ~= nil
    items[#items + 1] = {title = favorite and i18n.t("取消收藏此目录") or i18n.t("收藏此目录"),
        icon = favorite and "star" or "star_border", keep_open = true,
        value = browser_command("browser-favorite", id, path)}
    if #prefs.favorites > 0 then
        items[#items + 1] = {title = i18n.t("收藏夹") .. "（" .. tostring(#prefs.favorites) .. "）", icon = "star",
            keep_open = true, items = favorite_menu_items()}
    end
    local directories, files = browser_partition(data.entries, id)
    local function append(entry)
        if entry.directory == true then
            items[#items + 1] = {title = entry.name .. "/", hint = browser_entry_hint(entry), icon = "folder",
                bold = true, keep_open = true, value = browser_command("browse-path", id, entry.path)}
        else
            items[#items + 1] = {title = entry.name, hint = browser_entry_hint(entry), icon = "movie",
                value = browser_command("play-entry", entry.url,
                    table.concat(browser_match_subtitles(entry.name, subtitles), "\n"))}
        end
    end
    for _, entry in ipairs(directories) do append(entry) end
    for _, entry in ipairs(files) do append(entry) end
    if #directories + #files == 0 then
        items[#items + 1] = {title = i18n.t("空目录"), selectable = false, muted = true, italic = true, align = "center"}
    end
    local name = type(data.profile_name) == "string" and data.profile_name ~= "" and data.profile_name
        or i18n.t("网盘与服务器")
    return {type = browser_type, title = name .. (path == "/" and "/" or path .. "/"), items = items,
        on_close = browser_command("browser-closed"),
        callback = {mp.get_script_name(), "menu-event", tostring(state.generation)},
        footnote = i18n.t("Enter 进入目录或播放 · Esc 关闭")}
end
function browser_search_menu()
    local search = state.search
    if not search then return nil end
    local items = {}
    local status = search.error
    if not status and search.query == "" then
        status = i18n.t("输入关键词搜索当前连接中的文件")
    elseif not status and search.busy then
        status = i18n.t("正在搜索…")
    elseif not status then
        status = string.format(i18n.t("已找到 %d 项 · 已扫描 %d 项"),
            search.total or #search.items, search.scanned or 0)
    end
    if status then
        items[#items + 1] = {title = status, selectable = false, muted = true, italic = true}
    end
    local count = 0
    for _, entry in ipairs(search.items or {}) do
        if entry.directory == true then
            items[#items + 1] = {title = entry.name .. "/", hint = entry.path, icon = "folder", bold = true,
                keep_open = true, value = browser_command("browse-path", search.id, entry.path)}
            count = count + 1
        elseif browser_media_extensions[browser_extension(entry.name)] and search.revision then
            local url = "network-media://" .. search.id .. "/" .. tostring(search.revision) .. "/"
                .. encode_relative_path(entry.path)
            items[#items + 1] = {title = entry.name, hint = entry.path, icon = "movie",
                value = browser_command("play-entry", url, "")}
            count = count + 1
        end
    end
    if search.query ~= "" and count == 0 and not search.busy and search.complete then
        items[#items + 1] = {title = i18n.t("未找到匹配项"), selectable = false, muted = true, italic = true, align = "center"}
    end
    if search.has_more or search.partial then
        items[#items + 1] = {title = i18n.t("加载更多结果"), icon = "expand_more", keep_open = true,
            value = browser_command("browser-search-more")}
    end
    if type(search.notice) == "string" and search.notice ~= "" then
        items[#items + 1] = {title = search.notice, selectable = false, muted = true, italic = true}
    end
    items[#items + 1] = {title = i18n.t("返回目录"), icon = "arrow_back", keep_open = true,
        value = browser_command("browse-path", search.id, search.path)}
    return {type = browser_type, title = (i18n.t("搜索"):gsub("%s+$", "")) .. " · " .. browser_title(search.id, search.path),
        min_width = 460, items = items, on_close = browser_command("browser-closed"),
        callback = {mp.get_script_name(), "menu-event", tostring(state.generation)},
        search_style = "palette", search_debounce = 600, search_keep_open_on_empty = true,
        on_search = browser_command("browser-search", search.id),
        footnote = i18n.t("输入关键词实时搜索 · Enter 打开 · Esc 关闭")}
end
function refresh_browser_menu()
    if state.browser_view == "search" then
        local data = browser_search_menu()
        if data then browser_send(data) end
    elseif state.browser_data then
        browser_send(browser_menu(state.browser_data, state.browser_path))
    end
end
function run_search(more)
    local search = state.search
    if not search then return end
    local keyword = trim(search.query)
    if keyword == "" then
        search.items, search.total, search.scanned = {}, 0, 0
        search.complete, search.partial, search.has_more, search.error = false, false, false, nil
        browser_send(browser_search_menu())
        return
    end
    if search.busy then search.queued = {more = more == true}; return end
    search.busy, search.error, search.retries = true, nil, search.retries or 0
    if not more then
        search.items, search.total, search.scanned = {}, 0, 0
        search.complete, search.partial, search.has_more = false, false, false
    end
    local payload = {id = search.id, path = search.path, keyword = keyword, limit = 80}
    if more then
        payload.offset, payload.resume = search.next_offset or 0, true
    else
        payload.offset, payload.refresh = 0, true
    end
    browser_send(browser_search_menu())
    search.cancel = client.request("search", payload, function(data, err)
        search.cancel = nil
        search.busy = false
        if state.search ~= search then return end
        local queued = search.queued
        search.queued = nil
        if not data or not data.ok then
            if data and data.code == "busy" then
                search.retries = search.retries + 1
                if search.retries <= 5 then
                    mp.add_timeout(0.4, function()
                        if state.search == search then run_search(more) end
                    end)
                else
                    search.error = error_message(data, err)
                    browser_send(browser_search_menu())
                end
            elseif not (data and data.code == "cancelled") then
                search.error = error_message(data, err)
                browser_send(browser_search_menu())
            end
        else
            search.retries, search.revision = 0, data.revision
            local incoming = data.items or {}
            if more then
                for _, entry in ipairs(incoming) do search.items[#search.items + 1] = entry end
            else
                search.items = incoming
            end
            search.total = tonumber(data.total) or #search.items
            search.scanned = tonumber(data.scanned) or 0
            search.complete = data.complete == true
            search.partial = data.partial == true
            search.has_more = data.has_more == true
            search.next_offset = tonumber(data.next_offset) or #search.items
            search.notice = type(data.notice) == "string" and data.notice or nil
            browser_send(browser_search_menu())
        end
        if queued and state.search == search then run_search(queued.more) end
    end)
end
local function open_search(id, path)
    if state.search and state.search.cancel then pcall(state.search.cancel) end
    state.search = {id = id, path = path, query = "", items = {}, total = 0, scanned = 0,
        complete = false, partial = false, has_more = false, next_offset = 0}
    state.browser_view, state.browser_open = "search", true
    state.browser_id, state.browser_path = id, path
    browser_send(browser_search_menu())
end
local function start_search(id, query)
    local search = state.search
    if not search or search.id ~= id then return end
    query = tostring(query or "")
    if query == search.query then return end
    search.query = query
    if search.cancel then
        -- network-connections cancels without invoking the callback, so clear the
        -- in-flight flags here or the next query would queue forever.
        pcall(search.cancel)
        search.cancel, search.busy, search.queued = nil, false, nil
    end
    run_search(false)
end
local function set_browser_sort(id, key)
    local pref = sort_pref(id)
    if key == "toggle" then
        pref.desc = not pref.desc
    elseif key == "name" or key == "size" or key == "modified" then
        pref.key = key
    else
        return
    end
    save_prefs()
    refresh_browser_menu()
end
local function browse_path(id, path, refresh)
    path = tostring(path or "/")
    if path:sub(1, 1) ~= "/" then path = "/" .. path end
    if path ~= "/" then path = path:gsub("/+$", "") end
    if state.search then
        if state.search.cancel then pcall(state.search.cancel) end
        state.search = nil
    end
    state.browser_id, state.browser_path, state.browser_open = id, path, true
    state.browser_view = "browse"
    state.browse_rev = (state.browse_rev or 0) + 1
    local rev = state.browse_rev
    browser_loading(id, path)
    client.request("list", {id = id, path = path, refresh = refresh == true}, function(data, err)
        -- 请求序号：慢的旧响应不能覆盖新目录的数据/菜单。
        if rev ~= state.browse_rev or not state.browser_open or state.browser_id ~= id
            or state.browser_path ~= path then return end
        if not data or not data.ok then
            browser_status(id, path, error_message(data, err))
            return
        end
        client.request("remember", {id = id, path = path}, function() end)
        state.browser_data = data
        browser_send(browser_menu(data, path))
    end)
end
local function open_browser(profile)
    hide()
    mp.commandv("script-message-to", "uosc", "close-menu", menu_type)
    local path = tostring(profile.last_dir or "/"):gsub("^Network/[^/]+/", "/")
    if path:sub(1, 1) ~= "/" then path = "/" .. path end
    browse_path(profile.id, path)
end
local function item(title, action, argument, options)
    local result = {title = title, keep_open = true}
    for key, value in pairs(options or {}) do result[key] = value end
    if action then result.value = command(action, argument) end
    return result
end
local function note(title, icon)
    return item(title, nil, nil, {icon = icon or "info", selectable = false, muted = true})
end
local function duration_hint(value)
    if type(value) ~= 'number' or value ~= value or value < 0 or value > 1e15 then return i18n.t('尚未记录') end
    return value < 1000 and string.format(i18n.t('%.0f 毫秒'), value) or string.format(i18n.t('%.2f 秒'), value / 1000)
end
local function position_hint(value)
    if type(value) ~= 'number' or value ~= value or value < 0 or value > 1e15 then return i18n.t('尚未记录') end
    return string.format('%d:%02d:%05.2f', math.floor(value / 3600), math.floor(value / 60) % 60, value % 60)
end
local media_errors = {
    auth_failed = {i18n.t("认证未通过"), i18n.t("请编辑连接并检查登录信息")},
    permission_denied = {i18n.t("访问被拒绝"), i18n.t("请检查文件或目录访问权限")},
    not_found = {i18n.t("文件或目录不存在"), i18n.t("请刷新目录后重新打开")},
    file_changed = {i18n.t("文件内容已变化"), i18n.t("请刷新目录后重新打开")},
    recovery_unavailable = {i18n.t("无法安全恢复读取"), i18n.t("请刷新目录后重新打开")},
    invalid_range = {i18n.t("定位响应异常"), i18n.t("当前定位受限，请重新打开影片")},
    range_not_supported = {i18n.t("服务器不支持定位"), i18n.t("当前定位受限，请尝试从头播放")},
    read_interrupted = {i18n.t("读取中断"), i18n.t("请检查网络后重新打开")},
    timeout = {i18n.t("读取超时"), i18n.t("请稍后重新打开或检查网络")},
    connection_failed = {i18n.t("连接或读取失败"), i18n.t("请检查网络和服务器后重新打开")},
    invalid_response = {i18n.t("服务器响应异常"), i18n.t("请稍后重新打开")},
    cancelled = {i18n.t("本机请求已取消"), i18n.t("可重新打开影片"), true},
}
local function media_error(code)
    return media_errors[code] or {i18n.t("读取异常"), i18n.t("请重新打开影片，仍失败时检查连接")}
end
local function matching_seek(profile, media)
    local seek = mp.get_property_native('user-data/network-connections/seek-diagnostics')
    if type(seek) ~= 'table' or type(media.playback_id) ~= 'string' or media.playback_id == ''
        or type(profile.revision) ~= 'number' or profile.revision < 1 or profile.revision % 1 ~= 0
        or type(seek.seek_id) ~= 'number' or seek.seek_id < 1 or seek.seek_id % 1 ~= 0
        or seek.id ~= profile.id or seek.revision ~= profile.revision or seek.playback_id ~= media.playback_id then return {} end
    return seek
end
local function add_feedback(items)
    if state.error then items[#items + 1] = note(state.error, "warning") end
    if state.busy and state.busy_feedback and state.busy_action ~= "default" then
        local text = ({profiles = i18n.t("正在读取连接列表…"), edit = i18n.t("正在读取连接信息…"), test = i18n.t("正在测试连接…"),
            save = i18n.t("正在保存连接…"), activate = i18n.t("正在连接，请稍候…"), trust = i18n.t("正在确认服务器身份…")})[state.busy_action]
        items[#items + 1] = item(text or i18n.t("正在处理，请稍候…"), nil, nil, {selectable = false, muted = true})
    end
end
local function menu(title, items, selected)
    if not state.visible then return end
    local data = {
        type = menu_type, id = menu_type .. ":" .. state.view, title = title, min_width = 460, search_style = "disabled",
        mouse_nav = state.view == "connections" or state.view == "manage-list" or nil,
        selected_index = selected, items = items, on_close = "callback", on_paste = "callback",
        callback = {mp.get_script_name(), "menu-event", tostring(state.generation)},
        footnote = state.view == "connections" and i18n.t("下次启动播放器后，首次打开网盘时使用默认连接") or nil,
    }
    local current = mp.get_property_native("user-data/uosc/menu/type")
    -- A quiet open may have dismissed the previous panel with a fade. Replace
    -- that closing instance instead of updating a panel about to disappear.
    local action = current == menu_type and not reopen_menu and "update-menu" or "open-menu"
    reopen_menu = false
    mp.commandv("script-message-to", "uosc", action, utils.format_json(data))
end

local function utf8_prev_index(value, cursor)
    if cursor <= 0 then return 0 end
    local index = cursor
    repeat index = index - 1 until index <= 0 or value:byte(index + 1) < 0x80 or value:byte(index + 1) > 0xbf
    return index
end
local function utf8_next_index(value, cursor)
    if cursor >= #value then return #value end
    local index = cursor + 1
    repeat index = index + 1 until index > #value or value:byte(index) < 0x80 or value:byte(index) > 0xbf
    return index - 1
end
local function utf8_len(value)
    local count = 0
    for index = 1, #value do local byte = value:byte(index); if byte < 0x80 or byte > 0xbf then count = count + 1 end end
    return count
end
local function editable_fields(include_hidden)
    local advanced = include_hidden or form.advanced
    local fields = advanced and {"name", "address"} or {"address"}
    if form.type == "smb" then fields[#fields + 1] = "share" end
    if form.auth ~= "anonymous" then fields[#fields + 1] = "username" end
    if form.auth == "key" then
        fields[#fields + 1], fields[#fields + 2] = "private_key", "passphrase"
    elseif form.auth ~= "anonymous" then fields[#fields + 1] = "password" end
    if advanced then
        fields[#fields + 1] = "root"
        if form.type == "smb" then fields[#fields + 1] = "domain" end
        if form.type == "sftp" then fields[#fields + 1] = "port" end
    end
    return fields
end
local function field_display(field)
    local value = tostring(form[field] or "")
    local secret = field == "password" or field == "passphrase"
    if form.edit_field == field then
        local cursor = math.max(0, math.min(form.edit_cursor or #value, #value))
        if secret and not form["show_" .. field] then
            return string.rep("•", utf8_len(value:sub(1, cursor))) .. "│" .. string.rep("•", utf8_len(value:sub(cursor + 1)))
        end
        return value:sub(1, cursor) .. "│" .. value:sub(cursor + 1)
    end
    if secret then
        if value ~= "" then return form["show_" .. field] and value or "••••••" end
        return form[field .. "_set"] and i18n.t("已保存（留空保留）") or i18n.t("未设置")
    end
    if value ~= "" then return value end
    return ({name = i18n.t("便于区分多个连接"), address = ({alist = "https://server.example", webdav = "https://server.example/dav/", smb = "smb://NAS/Media/Movies", sftp = "sftp://server.example/Movies"})[form.type],
        username = i18n.t("服务账号"), root = "/", share = "Media", domain = i18n.t("可选"), port = "22", private_key = i18n.t("选择或填写私钥文件"), passphrase = i18n.t("按需填写")})[field] or i18n.t("未设置")
end
local function auth_label()
    return ({password = i18n.t("账号密码"), anonymous = form.type == "smb" and i18n.t("访客访问") or i18n.t("匿名访问"), key = i18n.t("私钥认证")})[form.auth]
end
local function advanced_summary()
    local parts = {}
    if trim(form.name) ~= "" then parts[#parts + 1] = form.name end
    if form.auth ~= "password" then parts[#parts + 1] = auth_label() end
    if trim(form.root) ~= "" and form.root ~= "/" then parts[#parts + 1] = i18n.t("目录 ") .. form.root end
    if form.type == "smb" and trim(form.domain) ~= "" then parts[#parts + 1] = i18n.t("域 ") .. form.domain end
    if form.type == "sftp" and trim(form.port) ~= "" and tostring(form.port) ~= "22" then parts[#parts + 1] = i18n.t("端口 ") .. tostring(form.port) end
    return #parts > 0 and table.concat(parts, " · ") or (form.type == "alist" and i18n.t("名称与目录") or i18n.t("名称、目录与认证"))
end
local function render_form()
    local items, selected = {}, nil
    add_feedback(items)
    items[#items + 1] = item(i18n.t("连接类型"), "choose-type", nil, {hint = type_labels[form.type], icon = "expand_more", input_field = true})
    local fields = editable_fields()
    for _, field in ipairs(fields) do
        local secret = field == "password" or field == "passphrase"
        local cursor
        if form.edit_field == field then
            cursor = math.max(0, math.min(form.edit_cursor or #tostring(form[field] or ""), #tostring(form[field] or "")))
            if secret and not form["show_" .. field] then cursor = utf8_len(tostring(form[field] or ""):sub(1, cursor)) * #"•" end
        end
        local row = item(labels[field], "set-field", field, {
            hint = field_display(field), input_field = true, placeholder = tostring(form[field] or "") == "" and form.edit_field ~= field,
            editing = form.edit_field == field, edit_cursor = cursor,
        })
        if secret then
            row.actions = {{name = "toggle-" .. field, icon = form["show_" .. field] and "visibility_off" or "visibility"}}
            row.actions_place = "inside"
        elseif field == "private_key" then
            row.actions = {{name = "pick-key", icon = "folder_open"}}
            row.actions_place = "inside"
        end
        items[#items + 1] = row
        if field == "address" and not selected then selected = #items end
        if form.edit_field == field then selected = #items end
        if secret and form[field .. "_set"] then
            items[#items + 1] = item(field == "password" and i18n.t("密码留空保留已有凭据；填写新值替换。") or i18n.t("私钥口令留空保留；填写新值替换。"),
                nil, nil, {selectable = false, muted = true})
        end
        if field == "address" and form.advanced and form.type ~= "alist" then
            items[#items + 1] = item(i18n.t("认证方式"), "choose-auth", nil, {
                hint = auth_label(), icon = "expand_more", input_field = true,
            })
        end
    end
    items[#items + 1] = item(form.advanced and i18n.t("收起更多设置") or i18n.t("更多设置"), "toggle-advanced", nil,
        {hint = not form.advanced and advanced_summary() or nil, icon = form.advanced and "expand_less" or "expand_more", separator = true})
    items[#items + 1] = item(i18n.t("连接并保存"), "save", nil, {selectable = not state.busy, gap_before = 16})
    items[#items + 1] = item(i18n.t("其他操作…"), "more-actions", nil, {selectable = not state.busy})
    items[#items + 1] = item(i18n.t("返回连接列表"), "actions", nil, {gap_before = 8, hide_separator = true})
    menu(form.id and i18n.t("编辑连接") or i18n.t("添加网盘与服务器"), items, selected)
end
render = function()
    if state.view == "opening" then return end
    if state.view == "form" then return render_form() end
    local items = {}
    add_feedback(items)
    if state.view == "connections" or state.view == "manage-list" then
        for _, profile in ipairs(state.profiles) do
            local selected = profile.id == state.active_id
            local status = status_labels[profile.status] or i18n.t("已保存")
            local parts = {}
            if selected then parts[#parts + 1] = i18n.t("当前") end
            if profile_title(profile) ~= type_labels[profile.type] then parts[#parts + 1] = type_labels[profile.type] or i18n.t("服务器") end
            parts[#parts + 1] = status
            if profile.id == state.default_id then parts[#parts + 1] = i18n.t("默认连接") end
            local hint = table.concat(parts, " · ")
            local options = {hint = hint, selectable = not state.busy or state.busy_action == "default"}
            if state.view == "connections" then
                options.actions = {{name = "default", icon = profile.id == state.default_id and "star" or "star_border",
                    label = state.busy_action == "default" and i18n.t("正在保存默认连接…")
                        or profile.id == state.default_id and i18n.t("已是默认连接") or i18n.t("设为默认连接")}}
                options.actions_place, options.actions_always_visible = "inside", true
            end
            items[#items + 1] = item(profile_title(profile), state.view == "connections" and "activate" or "manage", profile.id,
                options)
        end
        if #state.profiles == 0 and not state.busy then items[#items + 1] = note(i18n.t("还没有保存的连接")) end
        items[#items + 1] = item(i18n.t("添加连接…"), "new", nil, {gap_before = 12})
        items[#items + 1] = item(state.view == "connections" and i18n.t("管理连接…") or i18n.t("返回连接列表"), state.view == "connections" and "manage-list" or "actions", nil, {hide_separator = true})
        menu(state.view == "connections" and i18n.t("网盘与服务器") or i18n.t("管理连接"), items)
    elseif state.view == "opening-error" then
        items[#items + 1] = item(i18n.t("重试打开"), "open", nil)
        items[#items + 1] = item(i18n.t("管理连接…"), "actions", nil)
        items[#items + 1] = item(i18n.t("返回"), "dismiss", nil)
        menu(i18n.t("暂时无法打开网盘"), items)
    elseif state.view == "form-actions" then
        items[#items + 1] = item(i18n.t("测试连接"), "test-form", nil, {selectable = not state.busy})
        items[#items + 1] = item(i18n.t("仅保存，不连接"), "save-only", nil, {selectable = not state.busy})
        if form.password_set then items[#items + 1] = item(i18n.t("清除已保存密码"), "clear-secret", "password") end
        if form.passphrase_set then items[#items + 1] = item(i18n.t("清除已保存私钥口令"), "clear-secret", "passphrase") end
        items[#items + 1] = item(i18n.t("返回填写"), "return-form", nil)
        menu(i18n.t("连接操作"), items)
    elseif state.view == "manage" then
        local profile = profile_by_id(state.manage_id)
        if not profile then return show_connections() end
        items[#items + 1] = note((type_labels[profile.type] or i18n.t("服务器")) .. " · " .. (status_labels[profile.status] or i18n.t("已保存")))
        items[#items + 1] = note(tostring(profile.address or ""))
        if type(profile.media) == "table" then
            local failure = profile.media.state == 'error' and media_error(profile.media.code)
            local states = {reading = i18n.t("最近读取已建立"), played = i18n.t("最近播放已确认"), error = i18n.t("最近读取失败")}
            if profile.media.scope == 'current' then
                states = {loading = i18n.t("正在准备播放"), reading = i18n.t("影片读取已建立"), played = i18n.t("影片播放已确认"), error = i18n.t("影片读取失败")}
            else
                states.loading, states.stopped = i18n.t("最近影片准备中"), i18n.t("最近影片已停止")
            end
            if failure and failure[3] then states.error = failure[1] end
            local routes = {raw = i18n.t("原始链接"), signed = i18n.t("签名入口"), webdav = i18n.t("DAV 兼容读取")}
            if (profile.media.scope == 'current' or profile.media.scope == 'recent') and trim(profile.media.title) ~= '' then
                items[#items + 1] = note((profile.media.scope == 'current' and i18n.t("当前影片：") or i18n.t("最近影片：")) .. profile.media.title)
            end
            local summary = states[profile.media.state]
            if summary then
                if routes[profile.media.route] then summary = summary .. " · " .. routes[profile.media.route] end
                if tonumber(profile.media.recoveries) and tonumber(profile.media.recoveries) > 0 then
                    summary = summary .. (profile.media.scope and (i18n.t(" · 已尝试恢复 ") .. tostring(profile.media.recoveries) .. i18n.t(" 次")) or i18n.t(" · 已尝试恢复"))
                end
                items[#items + 1] = note(summary, failure and not failure[3] and 'warning' or nil)
            end
            if failure then items[#items + 1] = note(failure[3] and failure[2] or (failure[1] .. "，" .. failure[2])) end
        end
        if type(profile.media) == 'table' and profile.media.scope then
            items[#items + 1] = item(i18n.t("播放诊断…"), "diagnostics", profile.id, {icon = "query_stats", selectable = not state.busy})
        end
        items[#items + 1] = item(i18n.t("刷新播放状态"), "refresh-state", nil, {icon = "sync", selectable = not state.busy})
        items[#items + 1] = item(i18n.t("切换并打开目录"), "activate", profile.id, {icon = "folder_open", selectable = not state.busy})
        items[#items + 1] = item(i18n.t("编辑连接"), "edit", profile.id, {icon = "edit", selectable = not state.busy})
        items[#items + 1] = item(i18n.t("测试连接"), "test-id", profile.id, {icon = "network_check", selectable = not state.busy})
        items[#items + 1] = item(profile.id == state.default_id and i18n.t("已设为默认连接") or i18n.t("设为默认连接"), "default", profile.id, {icon = "star", selectable = not state.busy})
        items[#items + 1] = item(i18n.t("清除连接会话"), "clear-session", profile.id, {icon = "refresh", selectable = not state.busy})
        items[#items + 1] = item(i18n.t("移除此连接…"), "delete", profile.id, {icon = "delete", selectable = not state.busy})
        items[#items + 1] = item(i18n.t("返回管理列表"), "manage-list", nil, {icon = "arrow_back"})
        menu(profile_title(profile), items)
    elseif state.view == 'diagnostics' then
        local profile = profile_by_id(state.manage_id)
        if not profile then return show_connections() end
        local media = type(profile.media) == 'table' and profile.media or {}
        local diagnostic = type(media.diagnostics) == 'table' and media.diagnostics or {}
        if trim(media.title) ~= '' then items[#items+1] = note((media.scope == 'current' and i18n.t('当前影片：') or i18n.t('最近影片：')) .. media.title) end
        for _, row in ipairs({{i18n.t('打开准备'), 'load_ms'}, {i18n.t('首次读取：文件信息'), 'metadata_ms'},
            {i18n.t('首次读取：建立连接'), 'open_ms'}, {i18n.t('首块数据可用'), 'first_chunk_ms'}}) do
            items[#items+1] = item(row[1], nil, nil, {hint=duration_hint(diagnostic[row[2]]), selectable=false, muted=true})
        end
        local bytes = diagnostic.bytes_sent
        local sent = type(bytes) == 'number' and bytes == bytes and bytes >= 0 and bytes <= 1e15
            and string.format('%.2f MiB', bytes / 1048576) or i18n.t('请求结束后记录')
        items[#items+1] = item(i18n.t('首次请求写出'), nil, nil, {hint=sent, selectable=false, muted=true})
        items[#items+1] = note(i18n.t('打开准备截至文件载入；首块耗时包含前面的取信息和建链。'))
        items[#items+1] = note(i18n.t('这些耗时不代表画面首帧到达屏幕。'))
        items[#items+1] = note(i18n.t('写出量是本机转发数据，不代表网速；后续跳转单独读取。'))
        items[#items+1] = item(i18n.t('最近跳转诊断…'), 'seek-diagnostics', profile.id, {icon='query_stats', selectable=not state.busy})
        items[#items+1] = item(i18n.t('刷新诊断'), 'refresh-state', nil, {icon='sync', selectable=not state.busy})
        items[#items+1] = item(i18n.t('返回连接详情'), 'manage', profile.id, {icon='arrow_back'})
        menu(i18n.t('播放诊断 · ') .. profile_title(profile), items)
    elseif state.view == 'seek-diagnostics' then
        local profile = profile_by_id(state.manage_id)
        if not profile then return show_connections() end
        local media = type(profile.media) == 'table' and profile.media or {}
        local seek = matching_seek(profile, media)
        local read = type(media.recent_read) == 'table' and media.recent_read or {}
        if trim(media.title) ~= '' then items[#items+1] = note((media.scope == 'current' and i18n.t('当前影片：') or i18n.t('最近影片：')) .. media.title) end
        items[#items+1] = note(i18n.t('最近跳转（播放器事件）'))
        local seek_states = {pending=i18n.t('等待播放器就绪'), ready=i18n.t('播放器已就绪'), stopped=i18n.t('等待期间影片已停止')}
        items[#items+1] = item(i18n.t('跳转状态'), nil, nil, {hint=seek_states[seek.state] or i18n.t('尚未记录'), selectable=false, muted=true})
        items[#items+1] = item(i18n.t('播放器就绪耗时'), nil, nil, {hint=seek.state == 'ready' and duration_hint(seek.seek_ms)
            or (seek.state == 'pending' or seek.state == 'stopped') and i18n.t('尚未完成') or i18n.t('尚未记录'), selectable=false, muted=true})
        items[#items+1] = item(i18n.t('就绪位置'), nil, nil, {hint=seek.state == 'ready' and position_hint(seek.position) or i18n.t('尚未记录'), selectable=false, muted=true})
        items[#items+1] = note(i18n.t('本片最近读取（可能含预读）'))
        local failure = read.state == 'error' and media_error(read.code)
        local read_states = {reading=i18n.t('读取进行中'), complete=i18n.t('请求已结束'), client_closed=i18n.t('本机请求已关闭')}
        items[#items+1] = item(i18n.t('读取状态'), nil, nil, {hint=failure and failure[1] or read_states[read.state] or i18n.t('尚未记录'), selectable=false, muted=true})
        for _, row in ipairs({{i18n.t('最近读取：文件信息'), 'metadata_ms'}, {i18n.t('最近读取：建立连接'), 'open_ms'}, {i18n.t('最近首块数据可用'), 'first_chunk_ms'}}) do
            items[#items+1] = item(row[1], nil, nil, {hint=duration_hint(read[row[2]]), selectable=false, muted=true})
        end
        local bytes = read.bytes_sent
        local sent = i18n.t('尚未记录')
        if read.state == 'reading' then sent = i18n.t('请求结束后记录')
        elseif type(bytes) == 'number' and bytes == bytes and bytes >= 0 and bytes <= 1e15 then sent = string.format('%.2f MiB', bytes / 1048576) end
        items[#items+1] = item(i18n.t('最近请求写出'), nil, nil, {hint=sent, selectable=false, muted=true})
        items[#items+1] = note(i18n.t('播放器就绪不代表画面首帧到达屏幕。'))
        items[#items+1] = note(i18n.t('读取可能含预读，不能与跳转逐次对应。'))
        items[#items+1] = note(failure and failure[2] or i18n.t('首块包含取信息和建链；写出量不代表网速。'))
        items[#items+1] = item(i18n.t('刷新诊断'), 'refresh-state', nil, {icon='sync', selectable=not state.busy})
        items[#items+1] = item(i18n.t('返回播放诊断'), 'diagnostics', profile.id, {icon='arrow_back'})
        menu(i18n.t('最近跳转诊断 · ') .. profile_title(profile), items)
    elseif state.view == "types" then
        for _, kind in ipairs(types) do items[#items + 1] = item(type_labels[kind], "set-type", kind, {icon = kind == form.type and "check" or "dns"}) end
        menu(i18n.t("选择连接类型"), items)
    elseif state.view == "auth" then
        items[#items + 1] = item(i18n.t("账号密码"), "set-auth", "password", {icon = form.auth == "password" and "check" or "lock"})
        if form.type == "webdav" or form.type == "smb" then items[#items + 1] = item(form.type == "smb" and i18n.t("访客访问") or i18n.t("匿名访问"), "set-auth", "anonymous", {icon = "person_outline"}) end
        if form.type == "sftp" then items[#items + 1] = item(i18n.t("私钥认证"), "set-auth", "key", {icon = "key"}) end
        menu(i18n.t("选择认证方式"), items)
    elseif state.view == "delete" then
        local profile = profile_by_id(state.manage_id)
        items[#items + 1] = note(i18n.t("仅移除本机保存的连接和凭据，服务器文件不变。"))
        items[#items + 1] = item(i18n.t("确认移除"), "delete-confirm", state.manage_id, {icon = "delete_forever", selectable = not state.busy})
        items[#items + 1] = item(i18n.t("取消"), "manage", state.manage_id, {icon = "arrow_back"})
        menu(i18n.t("移除 ") .. (profile and profile_title(profile) or i18n.t("连接")), items)
    elseif state.view == "trust" then
        local trust = state.trust
        if not trust then return end
        items[#items + 1] = note(trust.changed and i18n.t("警告：服务器主机密钥已变更。请先向管理员核对。") or i18n.t("首次连接，请核对服务器主机密钥指纹。"), "security")
        items[#items + 1] = note(i18n.t("服务器：") .. tostring(trust.profile.address or ""))
        items[#items + 1] = note(i18n.t("密钥类型：") .. tostring(trust.details.key_type or i18n.t("未知")))
        items[#items + 1] = note(tostring(trust.details.fingerprint or i18n.t("无指纹")))
        items[#items + 1] = item(trust.changed and i18n.t("已独立核对，更新信任并继续") or i18n.t("指纹核对无误，信任并继续"), "trust", nil, {icon = "verified_user", selectable = not state.busy})
        items[#items + 1] = item(i18n.t("取消，返回"), "trust-cancel", nil, {icon = "close"})
        menu(trust.changed and i18n.t("服务器身份变更") or i18n.t("确认 SFTP 服务器身份"), items)
    end
end

remove_inline_bindings = function()
    for _, name in ipairs({"any", "kp-dec", "bs", "del", "left", "right", "home", "end", "enter", "kp-enter", "esc", "tab", "up", "down"}) do
        pcall(mp.remove_key_binding, binding_prefix .. name)
    end
    for index = 0, 9 do pcall(mp.remove_key_binding, binding_prefix .. "kp" .. index) end
end
local function normalize_address_type()
    local address = trim(form.address)
    if address:match("^sftp://") then form.type = "sftp"
    elseif address:match("^smb://") or address:match("^\\\\") then form.type = "smb" end
    if form.type ~= "sftp" and form.auth == "key" then form.auth = "password" end
    if form.type == "sftp" and form.auth == "anonymous" then form.auth = "password" end
end
stop_inline_edit = function(cancel)
    local field = form.edit_field
    if cancel and field then form[field] = form.edit_original or "" end
    form.edit_field, form.edit_original, form.edit_cursor = nil, nil, nil
    remove_inline_bindings()
    if not cancel and field == "address" then normalize_address_type() end
    render()
end
switch_inline_field = function(offset)
    if form.edit_field == "address" then normalize_address_type() end
    local fields, current = editable_fields(), 1
    for index, field in ipairs(fields) do if field == form.edit_field then current = index end end
    start_inline_edit(fields[((current - 1 + offset) % #fields) + 1])
end
local function insert_text(text)
    if not state.visible or state.view ~= "form" or not form.edit_field or state.busy then return end
    text = tostring(text or ""):gsub("[\r\n]", "")
    if text == "" then return end
    local field, value = form.edit_field, tostring(form[form.edit_field] or "")
    local cursor = math.max(0, math.min(form.edit_cursor or #value, #value))
    form[field] = value:sub(1, cursor) .. text .. value:sub(cursor + 1)
    form.edit_cursor, state.error = cursor + #text, nil
    form["clear_" .. field] = nil
    render()
end
local function delete_text(backward)
    if not form.edit_field then return end
    local field, value = form.edit_field, tostring(form[form.edit_field] or "")
    local cursor = math.max(0, math.min(form.edit_cursor or #value, #value))
    if backward then
        local before = utf8_prev_index(value, cursor)
        form[field], form.edit_cursor = value:sub(1, before) .. value:sub(cursor + 1), before
    else
        local after = utf8_next_index(value, cursor)
        form[field] = value:sub(1, cursor) .. value:sub(after + 1)
    end
    state.error = nil
    render()
end
start_inline_edit = function(field)
    if state.busy or not labels[field] then return end
    local allowed = false
    for _, name in ipairs(editable_fields(true)) do if name == field then allowed = true end end
    if not allowed then return end
    local visible = false
    for _, name in ipairs(editable_fields()) do if name == field then visible = true end end
    if not visible then form.advanced = true end
    if form.edit_field == field then return end
    remove_inline_bindings()
    form.edit_field, form.edit_original = field, tostring(form[field] or "")
    form.edit_cursor, state.error = #tostring(form[field] or ""), nil
    local function bind(key, name, fn, flags) mp.add_forced_key_binding(key, binding_prefix .. name, fn, flags) end
    bind("any_unicode", "any", function(info) if info.event == "up" then insert_text(info.key_text) end end, {complex = true})
    bind("kp_dec", "kp-dec", function() insert_text(".") end, {repeatable = true})
    for index = 0, 9 do local digit = index; bind("kp" .. digit, "kp" .. digit, function() insert_text(tostring(digit)) end, {repeatable = true}) end
    bind("bs", "bs", function() delete_text(true) end, {repeatable = true})
    bind("del", "del", function() delete_text(false) end, {repeatable = true})
    bind("left", "left", function() form.edit_cursor = utf8_prev_index(tostring(form[form.edit_field] or ""), form.edit_cursor); render() end, {repeatable = true})
    bind("right", "right", function() form.edit_cursor = utf8_next_index(tostring(form[form.edit_field] or ""), form.edit_cursor); render() end, {repeatable = true})
    bind("home", "home", function() form.edit_cursor = 0; render() end)
    bind("end", "end", function() form.edit_cursor = #tostring(form[form.edit_field] or ""); render() end)
    bind("enter", "enter", function() stop_inline_edit(false) end)
    bind("kp_enter", "kp-enter", function() stop_inline_edit(false) end)
    bind("esc", "esc", function() stop_inline_edit(true) end)
    bind("tab", "tab", function() switch_inline_field(1) end)
    bind("down", "down", function() switch_inline_field(1) end)
    bind("up", "up", function() switch_inline_field(-1) end)
    render()
end
local function collect_form()
    if form.edit_field then stop_inline_edit(false) end
    local result = {}
    local fields = {"id", "revision", "name", "type", "address", "auth", "root"}
    if form.auth ~= "anonymous" then fields[#fields + 1] = "username" end
    if form.auth == "password" then fields[#fields + 1], fields[#fields + 2] = "password", "clear_password"
    elseif form.auth == "key" then
        fields[#fields + 1], fields[#fields + 2], fields[#fields + 3] = "private_key", "passphrase", "clear_passphrase"
    end
    if form.type == "smb" then fields[#fields + 1], fields[#fields + 2] = "share", "domain"
    elseif form.type == "sftp" then fields[#fields + 1] = "port" end
    for _, field in ipairs(fields) do
        local value = form[field]
        if value ~= nil and value ~= "" then result[field] = value end
    end
    if trim(result.address) == "" then return nil, i18n.t("请填写服务器地址") end
    return result
end
local function update_profiles(data)
    state.profiles = data.profiles or state.profiles
    state.active_id, state.default_id = data.active_id, data.default_id
end
local function restore_connection_focus(id)
    if not state.visible or state.view ~= "connections" then return end
    for index, profile in ipairs(state.profiles) do
        if profile.id == id then
            -- uosc only applies this to keyboard navigation; pointer focus stays neutral.
            mp.commandv("script-message-to", "uosc", "select-menu-item", menu_type,
                tostring(index + (state.error and 1 or 0)), menu_type .. ":connections")
            return
        end
    end
end
local function trust_error(data, profile, then_action, activate_after)
    if type(data) ~= "table" or (data.code ~= "host_key_required" and data.code ~= "host_key_changed") then return false end
    local details = data.details or {}
    if not details.fingerprint or not details.host_key then return false end
    local return_view = state.view
    begin_view("trust")
    state.trust = {profile = profile, details = details, changed = data.code == "host_key_changed", then_action = then_action, activate = activate_after, return_view = return_view}
    render()
    return true
end
local function saved_result(data, err, profile, connect)
    if not data or not data.ok then
        if trust_error(data, profile, "save", connect ~= false) then return end
        state.error = error_message(data, err); render(); return
    end
    state.active_id = data.active_id or (data.profile and data.profile.id)
    if connect ~= false and data.profile then open_browser(data.profile) else show_connections() end
    mp.osd_message(i18n.t("连接已保存"), 2)
end
submit = function(connect)
    if state.busy then return end
    connect = connect ~= false
    local profile, err = collect_form()
    if not profile then state.error = err; render(); return end
    request("save", {profile = profile, validate = connect, activate = connect}, function(data, error) saved_result(data, error, profile, connect) end)
end
activate = function(id)
    if state.busy then return end
    local profile = profile_by_id(id)
    if not profile then return end
    request("activate", {id = id}, function(data, err)
        if not data or not data.ok then
            if trust_error(data, profile, "save", true) then return end
            state.error = error_message(data, err); render(); return
        end
        state.active_id = data.active_id or id
        open_browser(data.profile or profile)
    end)
end
show_connections = function(manage)
    begin_view(manage and "manage-list" or "connections")
    request("profiles", {}, function(data, err)
        if not data or not data.ok then state.error = error_message(data, err); render(); return end
        update_profiles(data); render()
    end)
end
show_manage = function(id)
    begin_view("manage")
    state.manage_id = id
    render()
end
show_form = function(profile)
    begin_view("form")
    form = {type = "alist", auth = "password", password = "", passphrase = "", root = "", advanced = true, show_password = false, show_passphrase = false}
    for _, field in ipairs({"id", "revision", "name", "type", "address", "username", "auth", "root", "share", "domain", "port", "private_key", "password_set", "passphrase_set"}) do
        if profile and profile[field] ~= nil then form[field] = profile[field] end
    end
    render()
end
local function edit_profile(id)
    if not id or id == "" then id = state.active_id end
    if not id then return show_form() end
    show_form()
    request("edit", {id = id}, function(data, err)
        if not data or not data.ok then state.error = error_message(data, err); render(); return end
        show_form(data.profile or data)
    end)
end
local function open_entry()
    if state.opening then return hide() end
    if mp.get_property_native("user-data/uosc/menu/type") == browser_type then
        hide()
        mp.commandv("script-message-to", "uosc", "close-menu", browser_type)
        return
    end
    begin_view("opening")
    if mp.get_property_native("user-data/uosc/menu/type") == menu_type then
        reopen_menu = true
        mp.commandv("script-message-to", "uosc", "close-menu", menu_type)
    end
    request("profiles", {}, function(data, err)
        if not data or not data.ok then
            state.view, state.error = "opening-error", error_message(data, err)
            render(); return
        end
        update_profiles(data)
        if #state.profiles == 0 then return show_form() end
        local profile = profile_by_id(state.active_id)
        if profile then open_browser(profile)
        else state.view = "connections"; render() end
    end, true)
end
local function test_connection(profile, id)
    request("test", id and {id = id} or {profile = profile}, function(data, err)
        if not data or not data.ok then
            if trust_error(data, profile or profile_by_id(id), "test", false) then return end
            state.error = error_message(data, err); render(); return
        end
        if data.profile and (state.view == 'form' or state.view == 'form-actions') then
            for _, field in ipairs({'address', 'root', 'port', 'share'}) do
                if data.profile[field] ~= nil then form[field] = data.profile[field] end
            end
        end
        state.error = i18n.t("连接成功，目录可读取")
        render()
    end)
end
dispatch = function(action, argument)
    if action == "open" then return open_entry()
    elseif action == "dismiss" then
        hide(); mp.commandv("script-message-to", "uosc", "close-menu", menu_type)
    elseif action == "actions" then return show_connections()
    elseif action == "manage-list" then return show_connections(true)
    elseif action == "new" then return show_form()
    elseif action == "edit" then return edit_profile(argument)
    elseif action == "manage" then return show_manage(argument)
    elseif action == "activate" then return activate(argument)
    elseif action == "set-field" then return start_inline_edit(argument)
    elseif action == "save" then return submit()
    elseif action == "save-only" then return submit(false)
    elseif action == "toggle-advanced" then
        if state.view ~= "form" or state.busy then return end
        stop_inline_edit(false)
        form.advanced = not form.advanced
        render()
    elseif action == "more-actions" or action == "return-form" then
        if state.view ~= "form" and state.view ~= "form-actions" or state.busy then return end
        stop_inline_edit(false)
        begin_view(action == "more-actions" and "form-actions" or "form"); render()
    elseif action == "choose-type" or action == "choose-auth" then
        stop_inline_edit(false); begin_view(action == "choose-type" and "types" or "auth"); render()
    elseif action == "set-type" then
        if not type_labels[argument] then return end
        form.type = argument
        if argument ~= "sftp" and form.auth == "key" or argument == "alist" and form.auth == "anonymous" or argument == "sftp" and form.auth == "anonymous" then form.auth = "password" end
        begin_view("form"); render()
    elseif action == "set-auth" then
        local allowed = argument == "password" or argument == "anonymous" and (form.type == "webdav" or form.type == "smb") or argument == "key" and form.type == "sftp"
        if not allowed then return end
        form.auth = argument; begin_view("form"); render()
    elseif action == "toggle-password" or action == "toggle-passphrase" then
        local field = action:sub(8); form["show_" .. field] = not form["show_" .. field]; render()
    elseif action == "clear-secret" then
        if argument ~= "password" and argument ~= "passphrase" then return end
        form[argument], form[argument .. "_set"], form["clear_" .. argument] = "", false, true; render()
    elseif action == "pick-key" then
        if state.view ~= "form" or form.type ~= "sftp" or form.auth ~= "key" then return end
        if picker then state.error = i18n.t("请先关闭上一个文件选择窗口"); render(); return end
        stop_inline_edit(false)
        picker = {generation = state.generation}
        mp.commandv("script-message-to", "open_dialog", "select_files", mp.get_script_name(), i18n.t("私钥文件|*.*"))
    elseif action == "test-form" then
        local profile, err = collect_form()
        if not profile then state.error = err; render(); return end
        test_connection(profile)
    elseif action == "test-id" then test_connection(nil, argument)
    elseif action == "refresh-state" then
        if state.view ~= "manage" and state.view ~= 'diagnostics' and state.view ~= 'seek-diagnostics' then return end
        request("profiles", {}, function(data, err)
            if not data or not data.ok then state.error = error_message(data, err); render(); return end
            update_profiles(data); render()
        end)
    elseif action == 'diagnostics' then
        begin_view('diagnostics'); state.manage_id = argument; render()
    elseif action == 'seek-diagnostics' then
        begin_view('seek-diagnostics'); state.manage_id = argument; render()
    elseif action == "default" then
        if state.busy or state.view ~= "connections" and state.view ~= "manage" then return end
        local profile = profile_by_id(argument)
        if not profile then return end
        if profile.id == state.default_id then
            mp.osd_message(profile_title(profile) .. i18n.t(" 已是默认连接"), 2)
            return
        end
        request("default", {id = profile.id}, function(data, err)
            if not data or not data.ok then
                state.error = error_message(data, err); render(); restore_connection_focus(profile.id); return
            end
            update_profiles(data)
            render()
            restore_connection_focus(profile.id)
            mp.osd_message(i18n.t("已将 ") .. profile_title(profile) .. i18n.t(" 设为默认连接"), 2)
        end)
        restore_connection_focus(profile.id)
    elseif action == "clear-session" or action == "delete-confirm" then
        local backend = ({["clear-session"] = "clear_session", ["delete-confirm"] = "delete"})[action]
        request(backend, {id = argument}, function(data, err)
            if not data or not data.ok then state.error = error_message(data, err); render(); return end
            mp.osd_message(({["clear-session"] = i18n.t("连接会话已清除"), ["delete-confirm"] = i18n.t("连接已移除")})[action], 2)
            show_connections(action ~= "delete-confirm")
        end)
    elseif action == "delete" then begin_view("delete"); state.manage_id = argument; render()
    elseif action == "trust-cancel" then
        local trust = state.trust
        state.trust = nil
        if trust and trust.return_view == "manage" then return show_manage(trust.profile.id)
        elseif trust and trust.return_view == "form-actions" then
            begin_view("form-actions"); state.error = i18n.t("已取消服务器身份确认"); render()
        elseif trust and trust.return_view ~= "form" then return show_connections()
        elseif trust and trust.profile then
            begin_view("form"); state.error = i18n.t("已取消服务器身份确认"); render()
        else show_connections() end
    elseif action == "trust" then
        local trust = state.trust
        if not trust then return end
        request("trust", {profile = trust.profile, fingerprint = trust.details.fingerprint, host_key = trust.details.host_key,
            then_action = trust.then_action, activate = trust.activate}, function(data, err)
            if trust.then_action == "save" then saved_result(data, err, trust.profile, trust.activate)
            elseif not data or not data.ok then
                if trust_error(data, trust.profile, "test", false) then return end
                state.error = error_message(data, err); render()
            else
                if trust.return_view == "manage" then show_manage(trust.profile.id) else begin_view("form") end
                state.error = i18n.t("服务器身份已确认，目录可读取"); render()
            end
        end)
    end
end

mp.register_script_message("menu-event", function(generation, json)
    if tonumber(generation) ~= state.generation then return end
    local event = utils.parse_json(json)
    if not event then return end
    if not state.visible then
        if not state.browser_view then return end
        -- Browser menus run their own callback so item actions (favorite removal)
        -- can be handled; plain activations keep using their command value.
        if event.type ~= "activate" then return end
        local value = event.value
        if event.action == "favorite-remove" then
            if type(value) == "table" and value[3] == "browse-path" then
                remove_favorite(value[4], value[5])
                refresh_browser_menu()
            end
            return
        end
        if type(value) == "table" and value[1] == "script-message-to" then
            mp.command_native(value)
        end
        return
    end
    if event.type == "close" then return hide() end
    if event.type == "paste" then return insert_text(event.value) end
    if event.type ~= "activate" then return end
    local value = event.value
    if event.action == "default" then
        if state.view ~= "connections" or type(value) ~= "table" or value[1] ~= "script-message-to"
            or value[2] ~= mp.get_script_name() or value[3] ~= "activate" then return end
        return dispatch("default", value[4])
    elseif event.action == "favorite-remove" then
        local value = event.value
        if type(value) == "table" and value[3] == "browse-path" then
            remove_favorite(value[4], value[5])
            refresh_browser_menu()
        end
        return
    elseif event.action then return dispatch(event.action) end
    if type(value) ~= "table" or value[1] ~= "script-message-to" or value[2] ~= mp.get_script_name() then return end
    dispatch(value[3], value[4])
end)
mp.register_script_message("select_files_reply", function(json)
    local pending = picker
    picker = nil
    if not pending or pending.generation ~= state.generation or not state.visible or state.view ~= "form" then return end
    local paths = utils.parse_json(json)
    if type(paths) == "table" and type(paths[1]) == "string" then form.private_key = paths[1]; render() end
end)
for _, name in ipairs({"open", "edit", "actions", "new", "set-field", "toggle-password", "save", "save-only", "delete", "delete-confirm"}) do
    local action = name
    mp.register_script_message(action, function(argument) dispatch(action, argument) end)
end
mp.register_script_message("browse-path", function(id, path, refresh)
    if type(id) ~= "string" or id == "" then return end
    browse_path(id, tostring(path or "/"), refresh == "refresh")
end)
local pending_subtitles
local function add_pending_subtitles()
    local pending = pending_subtitles
    if not pending or mp.get_property("path") ~= pending.path then return end
    pending_subtitles = nil
    for index, subtitle in ipairs(pending.urls) do
        mp.commandv("sub-add", subtitle, index == 1 and "select" or "auto")
    end
end
mp.register_event("file-loaded", add_pending_subtitles)
mp.register_event("end-file", function(event)
    if event.reason == "error" then pending_subtitles = nil end
end)
local function close_browser_state()
    if state.search and state.search.cancel then pcall(state.search.cancel) end
    state.browser_open, state.browser_view, state.browser_data, state.search = false, nil, nil, nil
    state.browser_id, state.browser_path = nil, nil
end
mp.register_script_message("browser-closed", close_browser_state)
mp.register_script_message("browser-sort", function(id, key)
    if type(id) == "string" and id ~= "" then set_browser_sort(id, tostring(key or "")) end
end)
mp.register_script_message("browser-favorite", function(id, path)
    if type(id) ~= "string" or id == "" or type(path) ~= "string" then return end
    toggle_favorite(id, path)
    refresh_browser_menu()
end)
mp.register_script_message("browser-favorites-clear", function()
    prefs.favorites = {}
    save_prefs()
    refresh_browser_menu()
end)
mp.register_script_message("browser-search-open", function(id, path)
    if type(id) == "string" and id ~= "" and type(path) == "string" then open_search(id, path) end
end)
mp.register_script_message("browser-search", function(id, query)
    if type(id) == "string" then start_search(id, query) end
end)
mp.register_script_message("browser-search-more", function() run_search(true) end)
mp.register_script_message("play-entry", function(url, subtitles)
    if type(url) ~= "string" or not url:match("^network%-media://") then return end
    close_browser_state()
    local urls = {}
    if type(subtitles) == "string" and subtitles ~= "" then
        for subtitle in subtitles:gmatch("[^\n]+") do urls[#urls + 1] = subtitle end
    end
    pending_subtitles = #urls > 0 and {path = url, urls = urls} or nil
    mp.commandv("script-message-to", "uosc", "close-menu", browser_type)
    mp.commandv("loadfile", url, "replace")
end)
mp.register_event("shutdown", hide)
mp.add_timeout(0.2, set_button)
mp.add_timeout(1.0, set_button)
mp.register_event("file-loaded", set_button)
