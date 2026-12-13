-- iptv-playlist.lua
-- IPTV Extended M3U channel list entry.
--
-- Normal URLs are left to mpv native playback. If native loading fails, this
-- script asks resolve_iptv.py once; HLS playlists are left to mpv, while an
-- IPTV channel list opens in the existing uosc menu. Selecting a channel
-- builds a native playlist for the chosen group (or the all-channels view).
-- Stable entry IDs keep live recovery independent of library browsing; an
-- after-end hook prevents EOF/errors from silently advancing to another station.
--
-- Explicit import: Ctrl+Alt+I (script-binding iptv_playlist/import) or
-- script-message-to iptv_playlist import. .m3u URLs are routed here by the
-- copy-paste entry; .m3u8/no-extension URLs are classified by content.

local i18n = dofile(require('mp').command_native({'expand-path', '~~/script-modules/uperfic-i18n.lua'}))
local mp = require 'mp'
local msg = require 'mp.msg'
local utils = require 'mp.utils'
local srt = dofile(mp.command_native({'expand-path','~~/script-modules/uperfic-iptv-srt.lua'}))
local feedback = dofile(mp.command_native({'expand-path','~~/script-modules/uperfic-iptv-status.lua'})).new(mp,i18n)

local input_available, input = pcall(require, 'mp.input')
local show_library
local library_store
local remote
local epg,epg_ui
local index_result
local catchup=dofile(mp.command_native({'expand-path','~~/script-modules/uperfic-iptv-catchup.lua'}))
local play_menu_selection
local import_job, import_serial = nil, 0
local cancel_import
local script_name = mp.get_script_name()
local resolver_path = mp.command_native({'expand-path', '~~/online-media/resolve_iptv.py'})
local platform = dofile(mp.command_native({'expand-path', '~~/script-modules/uperfic-platform.lua'}))
local python_path = platform.python_runtime()
local aliases = dofile(mp.command_native({'expand-path','~~/script-modules/uperfic-iptv-aliases.lua'})).new(mp,utils,python_path)
local health = dofile(mp.command_native({'expand-path','~~/script-modules/uperfic-iptv-health.lua'})).new(mp.get_time)
local router_path = mp.command_native({'expand-path', '~~/script-modules/online-media-router.lua'})
-- 优先 ~~/bin/curl（可随配置分发），否则 PATH（Windows 10+ 自带 System32\curl.exe）
local curl_path = platform.find('curl') or 'curl'

local RECOVERY_MAX_SAME_LINE = 1
local RECOVERY_MAX_TOTAL = 6
local RECOVERY_DELAYS = {1, 2, 4}

local router = nil
do
    local chunk = loadfile(router_path)
    if chunk then
        local ok, result = pcall(chunk)
        if ok and type(result) == 'table' and type(result.classify) == 'function' then
            router = result
        end
    end
end

local state = {
    selected_source_id = '',
    media_serial = 0,
    picker = nil,
    cache = nil,          -- {list_url, base_url, title, channels, groups, stats, index}
    active = nil,         -- current channel {name, group, url, entry_url, path, line_urls, line_index, tvg_id}
    pending = '',         -- URL we just asked mpv to load as a channel
    view = {mode = 'groups'}, -- groups | all | group (virtual view only)
    resolving = false,
    generation = 0,
    play_session = 0,
    queue = nil,         -- immutable playback snapshot, keyed by native entry ID
    last_queue_end = nil, -- owned EOF/error to stop before native auto-advance
    entry_id = nil,       -- native current playlist entry (not a timing guess)
    owned_entries = {},    -- entry -> play_session, including native redirect children
    redirect_entries = {}, -- next entry IDs inserted by an owned redirect
    loading_new = false,  -- suppress end-file of the stream being replaced
    stop_timer = nil,      -- deferred cleanup for a stop before start-file
    resolve_count = 0,
    last_failed_url = '',
    native_fallback = '',
    menu_open = false,
    recovery = {
        token = 0, timer = nil, pending = false, attempts = 0,
        same_line = 0, tried = {}, state = 'idle', class = '', failed = false,
    },
}

local function file_exists(path)
    if not path or path == '' then return false end
    local handle = io.open(path, 'rb')
    if not handle then return false end
    handle:close()
    return true
end

local function is_http_url(url)
    return type(url) == 'string' and url:match('^[Hh][Tt][Tt][Pp][Ss]?://') ~= nil
end

local function is_platform_url(url)
    if not router then return false end
    local ok, route = pcall(router.classify, url)
    return ok and route ~= nil
end

local media_extensions = {
    ts = true, m4s = true, mp4 = true, mkv = true, webm = true,
    mp3 = true, aac = true, flv = true, m4a = true,
}
local function looks_like_media_url(url)
    local path = url:match('^[%a][%w+.-]*://[^/]+([^?#]*)') or ''
    local ext = path:lower():match('%.([%w]+)$')
    return ext ~= nil and media_extensions[ext] == true
end

local function handled_by_other_route()
    if mp.get_property_native('user-data/online-media/matched') == true then return true end
    if mp.get_property_native('user-data/network-connections/playing') == true then return true end
    if mp.get_property_native('user-data/network-connections/playing') == true then return true end
    return false
end

local function set_ud(name, value)
    if type(value) == 'boolean' then
        mp.set_property_bool('user-data/iptv/' .. name, value)
    else
        mp.set_property_native('user-data/iptv/' .. name, tostring(value or ''))
    end
end

local function publish_queue()
    local titles = {}
    for id, channel in pairs(state.queue and state.queue.entries or {}) do
        titles[tostring(id)] = channel.canonical_name or channel.name
    end
    mp.set_property_native('user-data/iptv/playlist-titles', titles)
end

local function public_replay()
    local r=state.active and state.active.replay
    return r and {title=r.title,start=r.start,stop=r.stop,status=r.status}or nil
end
local function publish()
    if remote then remote.publish() end
    set_ud('play-session',state.play_session)
    set_ud('live', state.active ~= nil and not state.active.replay and not state.recovery.failed)
    mp.set_property_native('user-data/iptv/replay',public_replay())
    set_ud('channel-url', state.active and state.active.path or '')
    set_ud('channel-name', state.active and(state.active.canonical_name or state.active.name)or '')
    set_ud('group', state.active and state.active.group or '')
    set_ud('list-url', state.cache and state.cache.list_url or '')
    set_ud('channel-count', state.cache and #state.cache.channels or 0)
    set_ud('group-count', state.cache and #state.cache.group_order or 0)
    set_ud('view', state.view.mode == 'group'
        and ('group:' .. tostring(state.view.group or '')) or state.view.mode)
    set_ud('resolve-count', state.resolve_count)
    set_ud('menu-open', state.menu_open)
    set_ud('line-index', state.active and state.active.line_index or 0)
    set_ud('line-count', state.active and #(state.active.line_urls or {}) or 0)
    set_ud('retry-count', state.recovery.attempts)
    set_ud('recovery-state', state.recovery.state)
    set_ud('last-error-class', state.recovery.class)
    set_ud('kind', state.cache and 'iptv' or '')
    if remote then
        local navigation=remote.navigation_info()
        set_ud('navigation',navigation or {})
        if state.menu_selection and mp.get_property_native('user-data/uosc/menu/type')=='iptv_channels'then
            mp.commandv('script-message-to','uosc','iptv-channel-state',utils.format_json({
                token=state.menu_selection.token,source=state.selected_source_id,active_source=state.active and state.active.source_id,
                url=state.active and(state.active.entry_url or state.active.url),name=state.active and(state.active.canonical_name or state.active.name),key=state.active and remote.key(state.active),phase=feedback.phase,replay=public_replay(),navigation=navigation}))
        end
    end
end

local function cancel_recovery()
    if state.recovery.timer then
        state.recovery.timer:kill()
        state.recovery.timer = nil
    end
    state.recovery.token = state.recovery.token + 1
    state.recovery.pending = false
    state.recovery.state = 'idle'
end

local function reset_recovery()
    cancel_recovery()
    state.recovery.attempts = 0
    state.recovery.same_line = 0
    state.recovery.tried = {}
    state.recovery.failures = {}
    state.recovery.class = ''
    state.recovery.failed = false
end

local function clear_active()
    state.owned_entries = {}
    state.redirect_entries = {}
    if state.active then
        reset_recovery()
        local a=state.active
        local old=state.queue and state.queue.entries[a.queue_entry_id]
        if a.replay and old then old.url,old.path,old.replay=a.replay.live_url,a.replay.live_url,nil end
        state.active = nil
        mp.set_property_native('user-data/iptv/programme',nil)
        feedback.clear()
        publish()
    end
end

local function log(text)
    msg.info(text)
end

local function notify_error(text)
    msg.warn(text)
    mp.osd_message(i18n.t(text), 4)
end

-- Imports own a uosc menu rather than the live connection card. Its normal
-- Esc/close behavior cancels just this request, including its child process.
local function finish_import(abort)
    local job = import_job
    import_job = nil
    state.resolving = false
    if not job then return end
    if job.timer then job.timer:kill() end
    if abort and job.request then pcall(mp.abort_async_command, job.request) end
    if mp.get_property_native('user-data/uosc/menu/type') == 'iptv_import' then
        mp.commandv('script-message-to', 'uosc', 'close-menu', 'iptv_import')
    end
end
cancel_import = function()
    state.generation = state.generation + 1
    finish_import(true)
end
local function render_import(job, opening)
    if import_job ~= job then return end
    local current_menu = mp.get_property_native('user-data/uosc/menu/type')
    if not opening and current_menu ~= 'iptv_import' then return end
    local elapsed = math.max(0, math.floor(mp.get_time() - job.started))
    local command = opening and current_menu ~= 'iptv_import' and 'open-menu' or 'update-menu'
    mp.commandv('script-message-to', 'uosc', command, utils.format_json({
        type='iptv_import', title=i18n.t(job.updating and '正在更新 IPTV 列表…' or '正在导入 IPTV 列表…'),
        min_width=520, search_style='disabled',
        items={{title=i18n.t('已等待 %d 秒',elapsed),selectable=false,muted=true},
            {title=i18n.t('取消读取'),keep_open=true,value={'script-message-to',script_name,'cancel-import',tostring(job.serial)}}},
        selected_index=2, footnote=i18n.t('取消或关闭此页会停止本次读取，保留原列表'),
        on_close='callback',callback={script_name,'import-event',tostring(job.serial)},
    }))
end
mp.register_script_message('cancel-import', function(serial)
    if not import_job or tostring(import_job.serial) ~= serial then return end
    cancel_import()
    mp.osd_message(i18n.t('已取消读取，原列表保持不变'),2)
    if show_library then show_library() end
end)
mp.register_script_message('import-event', function(serial, raw)
    if not import_job or tostring(import_job.serial) ~= serial then return end
    local event = utils.parse_json(raw or '')
    if type(event)=='table' and event.type=='close' then
        cancel_import()
        mp.osd_message(i18n.t('已取消读取，原列表保持不变'),2)
    end
end)

local function channel_item(channel, active_url)
    if health.blocked(channel,state.cache,state.selected_source_id)then
        state.hidden_channels=(state.hidden_channels or 0)+1;return nil
    end
    local supported = channel.supported ~= false
    local hint = tostring(channel.group or '未分组')
    if not supported then
        hint = hint .. ' · ' .. i18n.t('暂不支持') .. ' '
            .. tostring(channel.protocol or ''):upper()
    end
    local item = {
        title = channel.canonical_name or channel.name,
        iptv_alias_search = channel.name..'\n'..(channel.alias_search or ''),
        hint = hint,
        active = channel.url == active_url,
        muted = not supported,
        selectable = supported,
        value = supported and {'script-message-to', script_name, 'play', channel.url} or nil,
    }
    state.menu_channels=state.menu_channels or {};state.menu_channels[#state.menu_channels+1]=channel
    item.iptv_index=#state.menu_channels
    item.iptv_key=remote and remote.key(channel)
    if epg_ui then epg_ui.decorate(channel,item) end
    return item
end

local function build_group_directory()
    local items = {}
    local total = #state.cache.channels
    items[#items + 1] = {
        title = i18n.t('全部频道'),
        hint = string.format('%d %s', total, i18n.t('个频道')),
        active = state.view.mode == 'all',
        value = {'script-message-to', script_name, 'open-all'},
    }
    for index, group in ipairs(state.cache.group_order) do
        local count = state.cache.counts[group] or 0
        local active = state.active ~= nil and state.active.group == group
            and state.active.source_id == state.selected_source_id
        items[#items + 1] = {
            title = group,
            hint = string.format('%d %s%s', count, i18n.t('个频道'),
                active and (' · ' .. i18n.t('当前分组')) or ''),
            active = active,
            value = {'script-message-to', script_name, 'open-group', tostring(index)},
        }
    end
    return items, i18n.t('IPTV 分组') .. ' · ' .. tostring(#state.cache.group_order)
        .. ' ' .. i18n.t('个分组') .. ' / ' .. tostring(total) .. ' ' .. i18n.t('个频道')
end

local function build_group_channels(group)
    local items = {}
    items[#items + 1] = {
        title = i18n.t('← 返回分组目录'),
        hint = '',
        value = {'script-message-to', script_name, 'open-groups'},
    }
    local active_url = state.active and (state.active.entry_url or state.active.url) or ''
    local channels = state.cache.by_group[group] or {}
    for _, channel in ipairs(channels) do
        items[#items + 1] = channel_item(channel, active_url)
    end
    return items, group .. ' · ' .. tostring(#channels) .. ' ' .. i18n.t('个频道')
end

local function build_all_channels()
    local items = {}
    items[#items + 1] = {
        title = i18n.t('← 返回分组目录'),
        hint = '',
        value = {'script-message-to', script_name, 'open-groups'},
    }
    local active_url = state.active and (state.active.entry_url or state.active.url) or ''
    for _, channel in ipairs(state.cache.channels) do
        items[#items + 1] = channel_item(channel, active_url)
    end
    return items, i18n.t('全部频道') .. ' · ' .. tostring(#state.cache.channels)
        .. ' ' .. i18n.t('个频道')
end

local function show_menu(update)
    if remote then remote.sync_browser() end
    if not state.cache or #state.cache.channels == 0 then
        if show_library then show_library() end
        return
    end
    local build_start = mp.get_time()
    health.expire();state.hidden_channels=0
    state.health_menu_revision=health.revision
    state.menu_channels={}
    if epg_ui then epg_ui.prepare(state.selected_source_id) end
    local items, title
    if state.view.mode == 'group' then
        if state.view.group and state.cache.by_group[state.view.group] then
            items, title = build_group_channels(state.view.group)
        else
            state.view = {mode = 'groups'}
            items, title = build_group_directory()
        end
    elseif state.view.mode == 'all' then
        items, title = build_all_channels()
    else
        state.view = {mode = 'groups'}
        items, title = build_group_directory()
    end
    if remote and state.active then table.insert(items,1,{title=i18n.t('当前频道…'),keep_open=true,value={'script-message-to',script_name,'current-channel'}}) end
    if remote then table.insert(items,1,{title=i18n.t('我的收藏…'),keep_open=true,value={'script-message-to',script_name,'favorites'}}) end
    table.insert(items, 1, {title=i18n.t('订阅与本地列表…'),keep_open=true,
        value={'script-message-to', script_name, 'library'}})
    if epg_ui and state.selected_source_id~=''then table.insert(items,2,{title=i18n.t('节目单…'),keep_open=true,value={'script-message-to',script_name,'epg-guide',state.selected_source_id}})end
    if remote then remote.menu_items('iptv_channels',items) end
    if epg_ui and epg_ui.enabled_for_menu then table.insert(items,2,{title=i18n.t('节目搜索…'),keep_open=true,value={'script-message-to',script_name,'epg-search',state.selected_source_id}}) end
    local menu = {
        type = 'iptv_channels',
        title = title,
        min_width = 520,
        search_style = 'palette',
        items = items,
    }
    if epg_ui then epg_ui.menu_fields(menu) end
    if menu.iptv_layout then
        menu.iptv_hidden=state.hidden_channels
        menu.iptv_groups={}
        for position=1,math.min(5,#(state.cache.group_order or {}))do
            local group=state.cache.group_order[position]
            menu.iptv_groups[#menu.iptv_groups+1]={title=group,active=state.view.mode=='group'and state.view.group==group,
                value={'script-message-to',script_name,'open-group',tostring(position)}}
        end
        menu.iptv_group_count=#(state.cache.group_order or {})
    end
    if remote then
        state.menu_serial=(state.menu_serial or 0)+1
        local token=tostring(state.menu_serial)..'-'..tostring(state.generation)
        state.menu_selection={token=token,source=state.selected_source_id,revision=remote.revision(state.selected_source_id),
            channels=state.menu_channels,scope=state.view.mode=='all'and 'all'or 'group:'..tostring(state.view.group or ''),
            label=epg_ui and epg_ui.tv_only and i18n.t('仅看有节目单')or state.view.mode=='all'and i18n.t('全部频道')or state.view.group}
        menu.iptv_selection={token=token,source=state.selected_source_id}
        menu.callback=menu.callback or {script_name,'channel-menu-event',token}
    end
    local json = utils.format_json(menu)
    local build_ms = (mp.get_time() - build_start) * 1000
    set_ud('menu-build-ms', string.format('%.1f', build_ms))
    set_ud('view-count', #items)
    state.menu_open = false
    log(string.format('menu view=%s items=%d build=%.1fms json=%dB',
        state.view.mode, #items, build_ms, #json))
    -- Always open a fresh menu so each group/all view starts with a clean
    -- palette search; uosc replaces the old menu without touching playback.
    local send_start = mp.get_time()
    mp.commandv('script-message-to', 'uosc', update==true and 'update-menu'or 'open-menu', json)
    set_ud('menu-send-ms', string.format('%.1f', (mp.get_time() - send_start) * 1000))
    publish()
end

-- Refresh only an already open channel panel when cooldowns expire. No probe,
-- subscription fetch or media action is scheduled by this timer.
mp.add_periodic_timer(30,function()
    health.expire()
    if health.revision~=state.health_menu_revision and mp.get_property_native('user-data/uosc/menu/type')=='iptv_channels'then show_menu(true)end
end)

local function channel_for_url(url)
    if state.cache and state.view.mode == 'group' and state.cache.by_group then
        for _, channel in ipairs(state.cache.by_group[state.view.group] or {}) do
            if channel.url == url then return channel end
        end
    end
    return state.cache and state.cache.by_url and state.cache.by_url[url] or nil
end

local function active_line_urls()
    if not state.active then return {} end
    local lines = state.active.line_urls
    if type(lines) ~= 'table' or #lines == 0 then return {state.active.url} end
    return lines
end

local function is_channel_url(url)
    if type(url) ~= 'string' or url == '' or not state.active then return false end
    if srt.parse(state.active.url) and url==srt.transport(state.active.url) then return true end
    if url == state.active.url or url == state.active.path or url == state.pending
            or url == (state.active.entry_url or '') then return true end
    for _, line_url in ipairs(state.active.line_urls or {}) do
        if url == line_url then return true end
    end
    return false
end

local function entry_path(event)
    local id = event and event.playlist_entry_id
    for _, entry in ipairs(mp.get_property_native('playlist') or {}) do
        if entry.id == id then return tostring(entry.filename or '') end
    end
    local path = mp.get_property('path', '')
    return path ~= '' and path or mp.get_property('stream-open-filename', '')
end

local function current_channel_context()
    local opening = mp.get_property('path', '')
    if opening == '' then opening = mp.get_property('stream-open-filename', '') end
    return opening == '' or is_channel_url(opening)
end

-- Probe only for failure classification; no M3U re-request and no global
-- header changes. The UA matches mpv's current option.
local function probe_failure(url, callback)
    if srt.parse(url) then
        callback(nil, 'SRT connection interrupted', nil)
        return
    end
    if not file_exists(curl_path) then
        callback(nil, 'curl missing', nil)
        return
    end
    local output_path = os.tmpname()
    local args = {
        curl_path, '--silent', '--show-error', '--location',
        '--connect-timeout', '3', '--max-time', '5',
        '--range', '0-0', '--output', output_path,
        '--write-out', '%{http_code}',
        '--user-agent', tostring(mp.get_property('user-agent', 'libmpv')),
        url,
    }
    mp.command_native_async({
        name = 'subprocess', playback_only = false,
        capture_stdout = true, capture_stderr = true, args = args,
    }, function(success, result)
        local stdout = success and result and tostring(result.stdout or '') or ''
        local stderr = success and result and tostring(result.stderr or '')
            or tostring(result and result.error_string or '')
        pcall(os.remove, output_path)
        local status = tonumber(stdout:match('(%d%d%d)%s*$') or '')
        if status == 0 then status = nil end
        callback(status, stderr, result and result.status)
    end)
end

local function classify_failure(status, err)
    if status == 401 or status == 403 or status == 404 then return 'permanent' end
    if status == 429 then return 'rate_limited' end
    if status == 408 or status == 425 or (status and status >= 500 and status <= 599) then
        return 'transient'
    end
    if status and status >= 200 and status < 400 then return 'transient' end
    local lower = tostring(err or ''):lower()
    if lower:find('certificate') or lower:find('ssl') or lower:find('tls') then
        return 'tls'
    end
    if lower:find('timed out') or lower:find('timeout') or lower:find('resolve')
            or lower:find('connect') or lower:find('reset') or lower:find('refused')
            or lower:find('empty reply') then
        return 'transient'
    end
    return 'unknown'
end

local function schedule_recovery_delay(delay, token, session, fn)
    if state.recovery.timer then state.recovery.timer:kill() end
    state.recovery.state = 'waiting'
    local timer
    timer = mp.add_timeout(delay, function()
        -- A cancelled callback must not erase the replacement timer's handle.
        if state.recovery.timer ~= timer then return end
        state.recovery.timer = nil
        if token ~= state.recovery.token or session ~= state.play_session then return end
        if not state.active or not current_channel_context() then return end
        fn()
    end)
    state.recovery.timer = timer
end

local queue_entry_index
local function start_active_line(index, token, session)
    if token ~= state.recovery.token or session ~= state.play_session then return false end
    if not state.active or state.recovery.failed then return false end
    if not current_channel_context() then return false end
    local lines = active_line_urls()
    local url = lines[index]
    if not url then return false end
    state.active.line_index = index
    state.active.url = url
    state.active.path = url
    state.pending = url
    state.loading_new = true
    state.recovery.state = 'switching'
    set_ud('live', true)
    set_ud('channel-url', url)
    publish()
    log(string.format('loading line %d/%d attempt=%d',
        index, #lines, state.recovery.attempts))
    feedback.opening(state.recovery.attempts,index,#lines)
    local index = state.active.queue_entry_id and queue_entry_index(state.active.queue_entry_id)
    if index ~= nil then
        state.next_transport = {id=state.active.queue_entry_id, url=url, session=session}
        mp.commandv('playlist-play-index', tostring(index))
    else
        mp.commandv('loadfile', url, 'replace')
    end
    return true
end

local function fail_recovery(status, cls)
    -- Only exhausted transient lines enter cooldown. Untried/authorized lines
    -- remain eligible, so a slow or protected backup cannot hide a channel.
    if state.active and cls=='transient'then
        local classes=state.recovery.failures or {}
        classes[state.active.line_index or 1]=cls
        health.mark(state.active.source_id,active_line_urls(),classes)
    end
    cancel_recovery()
    state.recovery.failed = true
    state.recovery.state = 'failed'
    state.recovery.class = tostring(cls or '')
    state.loading_new = false
    state.pending = ''
    publish()
    local message
    if status == 401 then
        message = '直播源需要授权（HTTP 401），已停止重试'
    elseif status == 403 then
        message = '直播源拒绝访问（HTTP 403），已停止重试'
    elseif status == 404 then
        message = '直播源不存在（HTTP 404），已停止重试'
    elseif status == 429 or cls == 'rate_limited' then
        message = '直播源限流（HTTP 429），已停止重试'
    elseif cls == 'tls' then
        message = '直播源 TLS 证书校验失败，已停止重试（未关闭验证）'
    elseif state.active and srt.parse(state.active.url) then
        message = 'SRT 连接失败或未收到音视频，已停止重试'
    else
        message = '直播源多次失败，已停止重试'
    end
    msg.warn(message)
    local reason=status and i18n.t('直播源返回 HTTP %d',status)
        or (cls=='tls' and '直播源的证书校验失败' or '连接失败，或直播源未提供有效音视频')
    feedback.failed(reason)
end

local function next_untried_line()
    local lines = active_line_urls()
    local current = state.active and state.active.line_index or 1
    for offset = 1, #lines do
        local index = ((current + offset - 1) % #lines) + 1
        if not state.recovery.tried[index] then return index end
    end
    return nil
end

local function next_line_or_fail(status, cls)
    local current = state.active and state.active.line_index or 1
    state.recovery.failures=state.recovery.failures or {};state.recovery.failures[current]=cls
    state.recovery.tried[current] = true
    local index = next_untried_line()
    if not index then
        fail_recovery(status, cls)
        return
    end
    if state.recovery.attempts >= RECOVERY_MAX_TOTAL then
        fail_recovery(status, cls)
        return
    end
    state.recovery.attempts = state.recovery.attempts + 1
    state.recovery.same_line = 0
    local lines = active_line_urls()
    local delay = RECOVERY_DELAYS[math.min(#RECOVERY_DELAYS,
        state.recovery.attempts)] or RECOVERY_DELAYS[#RECOVERY_DELAYS]
    log(string.format('line fallback %d/%d class=%s attempt=%d',
        index, #lines, tostring(cls), state.recovery.attempts))
    feedback.retry(state.recovery.attempts,index,#lines)
    local token = state.recovery.token
    local session = state.play_session
    schedule_recovery_delay(delay, token, session, function()
        start_active_line(index, token, session)
    end)
end

local function handle_failure(status, err, cls)
    state.recovery.class = tostring(cls or '')
    publish()
    if cls == 'rate_limited' or cls == 'tls' then
        fail_recovery(status, cls)
        return
    end
    if cls == 'permanent' then
        log(string.format('permanent failure status=%s', tostring(status or 0)))
        next_line_or_fail(status, cls)
        return
    end
    if state.recovery.attempts >= RECOVERY_MAX_TOTAL then
        fail_recovery(status, cls)
        return
    end
    if state.recovery.same_line < RECOVERY_MAX_SAME_LINE then
        state.recovery.same_line = state.recovery.same_line + 1
        state.recovery.attempts = state.recovery.attempts + 1
        local delay = RECOVERY_DELAYS[math.min(#RECOVERY_DELAYS,
            state.recovery.attempts)] or RECOVERY_DELAYS[#RECOVERY_DELAYS]
        local line = state.active and state.active.line_index or 1
        log(string.format('retry same line %d class=%s attempt=%d in %ds',
            line, tostring(cls), state.recovery.attempts, delay))
        feedback.retry(state.recovery.attempts,line,#active_line_urls())
        local token = state.recovery.token
        local session = state.play_session
        schedule_recovery_delay(delay, token, session, function()
            start_active_line(line, token, session)
        end)
        return
    end
    next_line_or_fail(status, cls)
end

local function schedule_recovery(reason)
    if not state.active then return end
    if state.recovery.pending or state.recovery.failed or state.recovery.timer then return end
    local lines = active_line_urls()
    if #lines == 0 then return end
    state.recovery.pending = true
    state.recovery.state = 'probing'
    local token = state.recovery.token
    local session = state.play_session
    local probe_url = state.active.url
    publish()
    probe_failure(probe_url, function(status, err)
        if token ~= state.recovery.token or session ~= state.play_session
                or not state.recovery.pending
                or not state.active or state.active.url ~= probe_url
                or not current_channel_context() then return end
        state.recovery.pending = false
        local cls = classify_failure(status, err)
        state.recovery.state = 'deciding'
        publish()
        log(string.format('failure reason=%s status=%s class=%s attempt=%d',
            tostring(reason), tostring(status or 0), cls, state.recovery.attempts))
        handle_failure(status, err, cls)
    end)
end

local function channel_snapshot(channel, cache, source_id)
    local tvg_id = tostring(channel.tvg_id or '')
    local line_urls = {channel.url}
    local line_index = 1
    local grouped = tvg_id ~= '' and cache.lines_by_tvg_id
        and cache.lines_by_tvg_id[tvg_id] or nil
    -- Providers without tvg-id commonly expose alternate lines as repeated
    -- exact display names. Prefer a tvg-id group; otherwise use the same-name
    -- group as internal fallback candidates. Channel records, order, group and
    -- display stay unchanged; only failure recovery uses this URL list.
    if type(grouped) ~= 'table' or #grouped < 2 then
        local by_name = cache.lines_by_name
            and cache.lines_by_name[channel.name] or nil
        if type(by_name) == 'table' and #by_name > 1 then grouped = by_name end
    end
    if type(grouped) == 'table' and #grouped > 1 then
        line_urls = {}; for _, entry in ipairs(grouped) do line_urls[#line_urls+1] = entry end
        for index, line_url in ipairs(line_urls) do
            if line_url == channel.url then line_index = index; break end
        end
    end
    return {
        name = channel.name, canonical_name=channel.canonical_name, group = channel.group,
        url = channel.url, entry_url = channel.url, path = channel.url,
        line_urls = line_urls, line_index = line_index, tvg_id = tvg_id, tvg_name = channel.tvg_name,
        source_id = source_id, catchup=channel.catchup,resume_on_load=true,
    }
end

local function begin_channel(snapshot, entry_id)
    cancel_import()
    if remote then remote.on_begin() end
    local transport=state.next_transport
    local reload=entry_id~=nil and transport and transport.id==entry_id
        and transport.session==state.play_session
    feedback.begin(reload,snapshot.replay and 'replay'or 'live')
    state.play_session = state.play_session + 1
    state.owned_entries = {}
    state.redirect_entries = {}
    state.last_queue_end = nil
    state.next_transport = nil
    state.generation = state.generation + 1
    state.resolving = false
    if state.stop_timer then state.stop_timer:kill(); state.stop_timer = nil end
    reset_recovery()
    local active = {}
    for key, value in pairs(snapshot) do active[key] = value end
    active.queue_entry_id = entry_id
    state.active = active
    mp.set_property_native('user-data/iptv/programme',nil)
    state.pending = active.url
    if reload then
        state.next_transport={id=entry_id,url=transport.url,session=state.play_session}
        active.url,active.path,state.pending=transport.url,transport.url,transport.url
        for index,url in ipairs(active.line_urls or {}) do if url==transport.url then active.line_index=index;break end end
    end
    state.loading_new = true
    publish()
    if epg_ui and not active.replay then epg_ui.prefetch(active) end
end

queue_entry_index = function(id)
    for index, entry in ipairs(mp.get_property_native('playlist') or {}) do
        if entry.id == id then return index - 1 end
    end
end

local function play_channel(url, context)
    context = type(context)=='table' and context or nil
    local cache=context and context.cache or state.cache
    local source_id=context and context.source_id or state.selected_source_id
    local channel
    if context then
        for _,entry in ipairs(context.channels or {}) do
            if entry.url==url and(not context.selected_channel or entry==context.selected_channel)then channel=entry;break end
        end
    else channel=channel_for_url(url) end
    if not channel then notify_error('频道不在当前列表中'); return end
    if channel.supported == false then notify_error('暂不支持该频道协议'); return end
    local scope = context and context.scope or (state.view.mode == 'all' and 'all' or 'group:' .. channel.group)
    if not(context and context.replay) and state.active and not state.active.replay and state.queue and (state.queue.scope == scope or context and remote.same_navigation(context.channels))
            and state.active.source_id == source_id
            and state.active.entry_url == url and not state.recovery.failed
            and (not context or state.queue.revision==context.revision and remote.same_navigation(context.channels)) then
        if context then state.queue.scope=scope;state.queue.scope_label=context.scope_label;publish()end
        if not context then show_menu() end; return
    end
    local channels = context and context.channels or (state.view.mode == 'all' and cache.channels
        or (cache.by_group and cache.by_group[channel.group]) or {channel})
    local snapshots, selected = {}, nil
    for _, entry in ipairs(channels) do
        if entry.supported ~= false then
            snapshots[#snapshots+1] = channel_snapshot(entry, cache, source_id)
            snapshots[#snapshots].navigation_position=context and context.navigation_positions and context.navigation_positions[#snapshots]or #snapshots
            if entry == channel then selected = #snapshots end
        end
    end
    if not selected then notify_error('频道不在当前列表中'); return end
    if context and context.replay then
        local url,err=catchup.url(channel,context.replay)
        if not url then notify_error(err=='expired'and '此节目已超出回看期限'or '此节目暂不可回看');return end
        local snapshot=snapshots[selected]
        snapshot.replay={title=context.replay.title,start=context.replay.start,stop=context.replay.stop,
            rowid=context.replay.rowid,live_url=snapshot.url,status='opening'}
        snapshot.url,snapshot.path=url,url
    end
    mp.set_property_bool('pause',false)
    begin_channel(snapshots[selected])
    state.queue = {entries={}, source_id=source_id, scope=scope,revision=context and context.revision or (remote and remote.revision(source_id)),
        navigation=context and context.navigation or remote and remote.capture_navigation(channels),scope_label=context and context.scope_label}
    -- Append without auto-play, then select the requested native entry. Use
    -- direct entries: an in-memory M3U embeds the entire list in each entry's
    -- playlist-path, producing quadratic memory growth for large groups.
    mp.commandv('stop')
    for _, snapshot in ipairs(snapshots) do mp.commandv('loadfile', snapshot.entry_url, 'append') end
    local playlist = mp.get_property_native('playlist') or {}
    if #playlist ~= #snapshots then
        state.queue = nil; publish_queue(); state.loading_new = false; state.pending = ''; clear_active()
        notify_error('无法建立 IPTV 播放列表，请重试'); return
    end
    for index, entry in ipairs(playlist) do state.queue.entries[entry.id] = snapshots[index] end
    publish_queue()
    state.active.queue_entry_id = playlist[selected].id
    if not(context and context.keep_menu)then mp.commandv('script-message-to', 'uosc', 'close-menu', 'iptv_channels')end
    log(string.format('playing native channel queue count=%d selected=%d', #snapshots, selected))
    mp.commandv('playlist-play-index', tostring(selected - 1))
end

-- A replay keeps the chosen live queue and its frozen navigation. Only the
-- selected entry's transport changes; no archive failure enters live recovery.
local function play_replay(id,channel,entry)
    local registry=library_store and library_store.read()
    local src=registry and library_store.find(registry,id)
    local result=src and library_store.cached(src)
    local selected
    for _,c in ipairs(result and result.channels or {})do
        if c.url==channel.url and remote.key(c)==remote.key(channel)then selected=c;break end
    end
    if not selected then notify_error('频道列表已更新，请重新选择');return end
    local view=state.menu_selection
    local channels={selected};local label=selected.group;local scope='group:'..selected.group
    if view and view.source==id and view.revision==src.revision then
        channels=view.channels;label=view.label;scope='selection:'..view.token
        for _,c in ipairs(channels)do if c.url==selected.url and remote.key(c)==remote.key(selected)then selected=c;break end end
    end
    -- A single item fallback still carries source identity and a return path.
    play_channel(selected.url,{cache=index_result(result,src.location),source_id=id,revision=src.revision,channels=channels,
        scope=scope,scope_label=label,keep_menu=true,selected_channel=selected,replay=entry})
end
local function return_live()
    local a=state.active;local q=state.queue
    if not a or not a.replay or not q then return end
    local index=queue_entry_index(a.queue_entry_id)
    if index==nil then notify_error('原频道已不在播放列表中');return end
    local live={};for k,v in pairs(q.entries[a.queue_entry_id]or a)do live[k]=v end
    live.url,live.path,live.replay,live.resume_on_load=a.replay.live_url,a.replay.live_url,nil,true
    q.entries[a.queue_entry_id]=live
    mp.set_property_bool('pause',false)
    begin_channel(live,a.queue_entry_id)
    mp.commandv('playlist-play-index',tostring(index))
end
mp.register_script_message('return-live',return_live)

play_menu_selection=function(command,event)
    local view=state.menu_selection;local selection=event and event.iptv_selection
    if not remote or not view or type(selection)~='table'or selection.token~=view.token or selection.source~=view.source
            or view.source~=state.selected_source_id or mp.get_property_native('user-data/uosc/menu/type')~='iptv_channels'
            or type(selection.indices)~='table'or #selection.indices>10000
            or type(command)~='table'or command[3]~='play'then return false end
    if remote.revision(view.source)~=view.revision then notify_error('频道列表已更新，请重新选择');show_menu();return false end
    local channels,seen,selected={},{},nil
    for _,index in ipairs(selection.indices)do
        if type(index)~='number'or index%1~=0 or seen[index]or not view.channels[index]then return false end
        local channel=view.channels[index];seen[index]=true
        channels[#channels+1]=channel
        if index==selection.selected and channel.url==command[4]then selected=channel end
    end
    if not selected then return false end
    local query=type(selection.query)=='string'and selection.query or ''
    play_channel(command[4],{cache=state.cache,source_id=view.source,revision=view.revision,channels=channels,
        scope='selection:'..view.token,scope_label=query~=''and i18n.t('搜索结果')or view.label,keep_menu=true,selected_channel=selected})
    return true
end

mp.register_script_message('channel-menu-event',function(lease,raw)
    if not state.menu_selection or lease~=state.menu_selection.token then return end
    local event=utils.parse_json(raw or '')
    if not event or event.type~='activate'or event.action or(event.modifiers and event.modifiers~='alt')then return end
    local command=event.value
    if type(command)~='table'or command[1]~='script-message-to'or command[2]~=script_name then return end
    if command[3]=='play'then play_menu_selection(command,event);return end
    local allowed={library=true,favorites=true,['current-channel']=true,['open-all']=true,['open-groups']=true,['open-group']=true,['epg-guide']=true,['epg-search']=true,['menu-back']=true}
    if allowed[command[3]]then mp.commandv(unpack(command))end
end)

local resolve_list

local function native_fallback_load(url)
    state.native_fallback = url
    mp.commandv('loadfile', url, 'replace')
end

index_result=function(result, request_url)
    local index_start = mp.get_time()
    local by_group, by_url, counts, lines_by_tvg_id, lines_by_name = {}, {}, {}, {}, {}
    for _, channel in ipairs(result.channels) do
        local group = tostring(channel.group or '未分组')
        by_group[group] = by_group[group] or {}
        by_group[group][#by_group[group] + 1] = channel
        counts[group] = (counts[group] or 0) + 1
        by_url[channel.url] = channel
        local tvg_id = tostring(channel.tvg_id or '')
        if tvg_id ~= '' and channel.supported ~= false then
            lines_by_tvg_id[tvg_id] = lines_by_tvg_id[tvg_id] or {}
            lines_by_tvg_id[tvg_id][#lines_by_tvg_id[tvg_id] + 1] = channel.url
        end
        local name_key = tostring(channel.name or '')
        if name_key ~= '' and channel.supported ~= false then
            lines_by_name[name_key] = lines_by_name[name_key] or {}
            lines_by_name[name_key][#lines_by_name[name_key] + 1] = channel.url
        end
    end
    local group_order, seen_groups = {}, {}
    for _, group in ipairs(type(result.groups) == 'table' and result.groups or {}) do
        group = tostring(group or '未分组')
        if by_group[group] and not seen_groups[group] then
            group_order[#group_order + 1] = group
            seen_groups[group] = true
        end
    end
    for _, channel in ipairs(result.channels) do
        local group = tostring(channel.group or '未分组')
        if not seen_groups[group] then
            group_order[#group_order + 1] = group
            seen_groups[group] = true
        end
    end
    return {
        list_url = request_url or '',
        base_url = tostring(result.base_url or ''),
        title = tostring(result.title or ''),
        channels = result.channels,
        groups = type(result.groups) == 'table' and result.groups or {},
        group_order = group_order,
        by_group = by_group,
        by_url = by_url,
        counts = counts,
        lines_by_tvg_id = lines_by_tvg_id,
        lines_by_name = lines_by_name,
        stats = type(result.stats) == 'table' and result.stats or {},
        epg_candidates = type(result.epg_candidates)=='table' and result.epg_candidates or {},
        index_ms = (mp.get_time() - index_start) * 1000,
    }
end

local function adopt_cache(result, request_url, selected_view)
    state.cache=index_result(result,request_url)
    state.view=selected_view or {mode='groups'}
    local cache=state.cache
    aliases.warm(cache.channels,function()
        if state.cache==cache and mp.get_property_native('user-data/uosc/menu/type')=='iptv_channels'then show_menu(true)end
    end)
end

local function on_resolved(result, source, fallback_url, generation, request_url, request_spec)
    if generation ~= state.generation then return end
    state.resolving = false
    if type(result) ~= 'table' then
        if fallback_url then
            native_fallback_load(fallback_url)
        else
            notify_error('IPTV 列表解析器没有返回结果')
        end
        return
    end
    if result.ok == true and result.kind == 'iptv'
            and type(result.channels) == 'table' and #result.channels > 0 then
        local selected_view = {mode='groups'}
        if library_store then
            local spec = request_spec or {type='url',location=request_url or fallback_url or ''}
            local saved, save_error = library_store.commit(spec, result)
            if not saved then notify_error(save_error or 'IPTV 订阅未保存，原缓存已保留'); return end
            state.selected_source_id = saved.source.id
            selected_view = saved.source.last_view or selected_view
            library_store.collect()
        end
        adopt_cache(result, request_url or fallback_url, selected_view)
        state.last_failed_url = ''
        set_ud('group-index-ms', string.format('%.1f', state.cache.index_ms))
        publish()
        log(string.format('resolved channels=%d groups=%d index=%.1fms supported=%s unsupported=%s',
            #state.cache.channels, #state.cache.group_order, state.cache.index_ms,
            tostring(state.cache.stats.supported or 0),
            tostring(state.cache.stats.unsupported or 0)))
        show_menu()
        if srt.parse(request_url) and source=='direct' then play_channel(request_url) end
        return
    end
    if request_spec then
        notify_error(result.ok == true and '所选列表不是 IPTV 频道订阅，原缓存已保留'
            or tostring(result.user_message or 'IPTV 更新失败，原缓存已保留'))
        return
    end
    if result.ok == true and (result.kind == 'hls' or result.kind == 'audio'
            or result.kind == 'media_playlist') then
        if fallback_url then
            native_fallback_load(fallback_url)
        else
            mp.osd_message(result.kind == 'hls'
                and i18n.t('这是 HLS 播放列表，已交给 mpv 原生处理')
                or i18n.t('这是普通播放列表，已交给 mpv 原生处理'), 3)
        end
        return
    end
    local message = tostring(result.user_message or 'IPTV 列表解析失败')
    if fallback_url then
        log('fallback to native load after: ' .. tostring(result.code or 'error'))
        native_fallback_load(fallback_url)
    else
        notify_error(message)
    end
end

resolve_list = function(url, source, fallback_url, request_spec)
    if import_job then render_import(import_job, true); return end
    local local_file = request_spec and request_spec.type == 'file'
    if not local_file and not is_http_url(url) and not srt.parse(url) then
        if fallback_url then
            mp.commandv('loadfile', fallback_url, 'replace')
        else
            notify_error('请输入 HTTP/HTTPS 列表地址或 SRT 直播地址')
        end
        return
    end
    if not file_exists(python_path) or not file_exists(resolver_path) then
        if fallback_url then
            native_fallback_load(fallback_url)
        else
            notify_error('IPTV 解析组件不完整')
        end
        return
    end
    state.generation = state.generation + 1
    local generation = state.generation
    local request_entry = mp.get_property_number('playlist-entry-id')
    state.resolving = true
    state.resolve_count = state.resolve_count + 1
    publish()
    local user_agent = tostring(mp.get_property('user-agent', 'libmpv'))
    local args = {
        python_path, resolver_path,
        local_file and '--file' or '--url', url,
        '--timeout', '15',
        '--max-bytes', tostring(4 * 1024 * 1024),
        '--user-agent', user_agent,
    }
    import_serial = import_serial + 1
    local job = {serial=import_serial,started=mp.get_time(),updating=request_spec and request_spec.id ~= nil}
    import_job = job
    render_import(job, true)
    job.timer = mp.add_periodic_timer(1, function() render_import(job) end)
    local request = mp.command_native_async({
        name = 'subprocess',
        playback_only = false,
        capture_stdout = true,
        capture_stderr = true,
        args = args,
    }, function(success, result, error)
        if import_job ~= job or generation ~= state.generation then return end
        local current_entry = mp.get_property_number('playlist-entry-id')
        if current_entry ~= nil and current_entry ~= request_entry then
            -- A new core entry may already exist before this script receives
            -- its start-file event. Do not let a resolver race that event.
            finish_import(false)
            publish()
            return
        end
        local data = nil
        if success and result then
            data = utils.parse_json(result.stdout or '')
        end
        if type(data) ~= 'table' then
            finish_import(false)
            if fallback_url then
                log('resolver output invalid; native fallback')
                native_fallback_load(fallback_url)
            else
                notify_error('IPTV 列表解析失败')
            end
            return
        end
        finish_import(false)
        on_resolved(data, source, fallback_url, generation, url, request_spec)
    end)
    if import_job == job then job.request = request end
end

local function import_current()
    if state.cache then
        show_menu()
        return
    end
    -- Prefer the original pasted URL: mpv may already have expanded a plain
    -- #EXTM3U list and path now points at its first channel.
    local url = tostring(mp.get_property_native('user-data/iptv/last-url', '') or '')
    if not is_http_url(url) then
        url = mp.get_property('stream-open-filename', '')
    end
    if url == '' then url = mp.get_property('path', '') end
    if not is_http_url(url) then
        if show_library then show_library() else notify_error('当前没有可导入的 IPTV 地址') end
        return
    end
    resolve_list(url, 'explicit', nil)
end

local function import_url(url, fallback)
    url = tostring(url or '')
    if srt.parse(url) then
        resolve_list(url,'direct',nil)
        return
    end
    if state.cache and state.cache.list_url == url then
        show_menu()
        return
    end
    resolve_list(url, 'explicit', fallback and url or nil)
end

-- Library browsing is separate from the immutable current playback snapshot.
do
    local ok, module = pcall(dofile, mp.command_native({'expand-path','~~/script-modules/uperfic-iptv-store.lua'}))
    if ok and type(module) == 'table' and type(module.new) == 'function' then
        local ready, store = pcall(module.new, {root=mp.command_native({'expand-path','~~/'}),mp=mp,utils=utils})
        if ready then library_store = store end
    end
end

local function library_read()
    if not library_store then return nil, 'IPTV 保存组件不可用' end
    return library_store.read()
end

local function remember_view()
    if library_store and state.selected_source_id ~= '' then
        local saved, err = library_store.select(state.selected_source_id, state.view)
        if not saved then notify_error(err or 'IPTV 浏览位置未保存') end
    end
end

local function restore_library()
    local registry = library_read()
    if not registry then return end
    local source = library_store.find(registry, registry.last_source_id)
    if not source then return end
    state.selected_source_id = source.id
    local result = library_store.cached(source)
    if result then adopt_cache(result, source.location, source.last_view) end
    -- No resolver request, menu opening, live state or loadfile at startup.
end

local function menu(kind, title, items, note, value)
    if remote then remote.menu_items(kind,items,value) end
    mp.commandv('script-message-to','uosc','open-menu',utils.format_json({
        type=kind,title=kind=='iptv_source' and title or i18n.t(title),items=items,min_width=520,search_style='palette',
        footnote=note and i18n.t(note) or nil,
    }))
end

local function action(title, command, value)
    return {title=i18n.t(title),keep_open=true,value={'script-message-to',script_name,command,value or ''}}
end

local function prompt(title, initial, callback)
    if not input_available then notify_error('文本输入组件不可用'); return end
    local generation = state.generation
    local media_serial = state.media_serial
    input.get({prompt=i18n.t(title),default_text=initial or '',submit=function(text)
        input.terminate()
        if state.generation ~= generation or state.media_serial ~= media_serial then return end
        text = tostring(text or ''):match('^%s*(.-)%s*$')
        if text ~= '' then callback(text) end
    end})
end

show_library = function()
    local registry, err = library_read()
    if not registry then notify_error(err or 'IPTV 保存数据格式无效'); return end
    local items = {}
    local controls = {action('添加订阅地址…','add-url'),action('导入本地 M3U…','choose-file'),action('输入本地 M3U 路径…','add-file-path')}
    if remote then table.insert(controls,1,action('IPTV 设置…','remote-settings'));table.insert(controls,1,action('我的收藏…','favorites')) end
    for _, source in ipairs(registry.sources) do
        items[#items+1] = {title=source.name,hint=i18n.t(source.type=='file' and '本地列表' or '订阅地址'),
            active=source.id==state.selected_source_id,keep_open=true,value={'script-message-to',script_name,'select-source',source.id},
            iptv_edit={'script-message-to',script_name,'source-actions',source.id}}
        if srt.parse(source.location) then items[#items].hint=i18n.t('SRT 直播地址') end
    end
    for _,item in ipairs(controls)do items[#items+1]=item end
    menu('iptv_library','IPTV 订阅与本地列表',items,'仅恢复列表和分组，不会自动播放；更新失败保留上次缓存。')
end

local function select_source(id)
    if id==state.selected_source_id and state.cache then show_menu();return end
    cancel_import()
    local registry, err = library_read()
    if not registry then notify_error(err); return end
    local source = library_store.find(registry,id)
    if not source then notify_error('IPTV 订阅不存在'); return end
    local result, cache_error = library_store.cached(source)
    if not result then notify_error(cache_error or 'IPTV 本地缓存不存在，请手动更新'); return end
    local saved, save_error = library_store.select(id)
    if not saved then notify_error(save_error); return end
    state.selected_source_id = id
    adopt_cache(result,source.location,source.last_view)
    publish()
    show_menu()
end

local function source_actions(id)
    local registry, err = library_read()
    if not registry then notify_error(err); return end
    local source = library_store.find(registry,id)
    if not source then notify_error('IPTV 订阅不存在'); return end
    local items={action('打开缓存频道','select-source',id)}
    if not srt.parse(source.location) then items[#items+1]=action('手动更新列表','refresh-source',id) end
    if remote then remote.source_info(source,items) end
    if epg_ui then items[#items+1]={title=i18n.t('节目单（EPG）…'),keep_open=true,value={'script-message-to',script_name,'epg-source',id}} end
    items[#items+1]=action('重命名订阅…','rename-source',id)
    items[#items+1]=action('删除订阅…','confirm-delete',id)
    if not remote then items[#items+1]=action('返回订阅列表','library') end
    menu('iptv_source',source.name,items,nil,id)
end

local function add_file(path)
    path=tostring(path or ''):match('^%s*(.-)%s*$')
    if #path>=2 and path:sub(1,1)=='"' and path:sub(-1)=='"' then path=path:sub(2,-2) end
    if not path:match('^%a:[/\\]') and not path:match('^\\\\') then notify_error('请输入完整的本地 M3U 文件路径'); return end
    resolve_list(path,'file',nil,{type='file',location=path})
end

local function choose_epg_file(callback)
    if state.picker then notify_error('文件选择窗口已打开');return false end
    state.picker={generation=state.generation,media_serial=state.media_serial,epg_callback=callback}
    mp.commandv('script-message-to','open_dialog','select_files',script_name,'XML / GZ|*.xml;*.gz')
    return true
end

mp.register_script_message('library',show_library)
mp.register_script_message('source-actions',source_actions)
mp.register_script_message('select-source',select_source)
mp.register_script_message('add-url',function()
    cancel_import()
    prompt('IPTV 列表或 SRT 直播地址：','',function(url)
        resolve_list(url,'library',nil,{type='url',location=url})
    end)
end)
mp.register_script_message('add-file-path',function()
    cancel_import()
    prompt('本地 M3U 文件路径：','',add_file)
end)
mp.register_script_message('choose-file',function()
    if state.picker then notify_error('文件选择窗口已打开'); return end
    cancel_import()
    state.picker={generation=state.generation,media_serial=state.media_serial}
    mp.commandv('script-message-to','open_dialog','select_files',script_name,'M3U Playlists|*.m3u;*.m3u8')
end)
mp.register_script_message('select_files_reply',function(raw)
    local pending=state.picker
    state.picker=nil
    if not pending or pending.generation~=state.generation or pending.media_serial~=state.media_serial then return end
    local files=utils.parse_json(raw or '')
    if pending.epg_callback then pending.epg_callback(type(files)=='table'and type(files[1])=='string'and files[1]or nil);return end
    if type(files)~='table' or #files==0 then show_library(); return end
    if #files>1 then mp.osd_message(i18n.t('本次仅导入第一个 M3U 文件'),3) end
    if type(files[1])=='string' then add_file(files[1]) end
end)
mp.register_script_message('refresh-source',function(id)
    if remote then remote.cancel_source(id) end
    local registry, err=library_read()
    if not registry then notify_error(err); return end
    local source=library_store.find(registry,id)
    if not source then notify_error('IPTV 订阅不存在'); return end
    resolve_list(source.location,'refresh',nil,{id=id,type=source.type,location=source.location,expected_revision=source.revision})
end)
mp.register_script_message('rename-source',function(id)
    cancel_import()
    local registry, err=library_read()
    if not registry then notify_error(err); return end
    local source=library_store.find(registry,id)
    if not source then notify_error('IPTV 订阅不存在'); return end
    prompt('订阅名称：',source.name,function(name)
        local saved, save_error=library_store.rename(id,name)
        if not saved then notify_error(save_error); return end
        show_library()
    end)
end)
mp.register_script_message('confirm-delete',function(id)
    menu('iptv_delete','删除此订阅？',{
        action('取消','source-actions',id),action('确认删除订阅与缓存','delete-source',id),
    },'不会删除原始 M3U 文件，也不会中断当前播放。',id)
end)
mp.register_script_message('delete-source',function(id)
    cancel_import()
    local saved, err=library_store.delete(id)
    if not saved then notify_error(err); return end
    if epg then epg.remove(id) end
    if state.selected_source_id==id then
        state.selected_source_id=''
        state.cache=nil
        state.view={mode='groups'}
        restore_library()
    end
    library_store.collect()
    if saved.cleanup_pending then notify_error('订阅已删除，部分缓存稍后清理') end
    publish()
    show_library()
end)

-- Native loading failed: try an IPTV list only when this is a plain URL and
-- not one of the platform routes. HLS content is classified by the resolver
-- and left to mpv; unsupported/non-M3U content keeps the original error.
mp.add_hook('on_load_fail', 10, function(hook)
    local url = mp.get_property('stream-open-filename', '')
    if url == '' then url = mp.get_property('path', '') end
    if state.active and state.active.replay then hook:cont();return end
    if state.active and is_channel_url(url) then
        hook:cont()
        schedule_recovery('load_fail')
        return
    end
    if not is_http_url(url) or is_platform_url(url)
            or looks_like_media_url(url) or handled_by_other_route() then
        hook:cont()
        return
    end
    if url == state.native_fallback then
        state.native_fallback = ''
        hook:cont()
        return
    end
    if url == state.last_failed_url then
        hook:cont()
        return
    end
    state.last_failed_url = url
    hook:defer()
    resolve_list(url, 'load_fail', nil)
    hook:cont()
end)

-- Entry-local options restore automatically for ordinary media. No global
-- HTTP options or player preferences are changed by IPTV queue playback.
mp.add_hook('on_load', 20, function(hook)
    local id = state.entry_id
    local snapshot = state.queue and state.queue.entries[id]
    local opening=mp.get_property('stream-open-filename','')
    if not snapshot and id~=nil and srt.parse(opening) then
        -- Direct paste/loadfile also gets live ownership and persistent favorites,
        -- without reloading or changing the original native playlist entry.
        local result=srt.result(opening)
        local source_id=''
        if library_store then
            local saved,err=library_store.commit({type='url',location=opening,name=result.title},result)
            if saved then source_id=saved.source.id else notify_error(err) end
        end
        state.selected_source_id=source_id
        adopt_cache(result,opening,{mode='group',group='SRT'})
        snapshot=channel_snapshot(state.cache.channels[1],state.cache,source_id)
        state.queue={entries={[id]=snapshot},source_id=source_id,scope='group:SRT'}
        begin_channel(snapshot,id);state.owned_entries[id]=state.play_session;publish_queue()
    end
    if snapshot and state.active and state.active.queue_entry_id == id then
        feedback.opening(state.recovery.attempts,state.active.line_index,#active_line_urls())
        mp.set_property('file-local-options/force-media-title', snapshot.replay and (i18n.t('回看')..' · '..snapshot.replay.title..' · '..snapshot.name)or snapshot.name)
        mp.set_property('file-local-options/keep-open', snapshot.replay and 'always'or 'no')
        if snapshot.replay then
            mp.set_property('file-local-options/ytdl','no')
            mp.set_property('file-local-options/start','0')
            mp.set_property('file-local-options/length',tostring(snapshot.replay.stop-snapshot.replay.start))
        end
        mp.set_property('file-local-options/prefetch-playlist', 'no')
        local transport = state.next_transport
        if transport and transport.id == id and transport.session == state.play_session then
            state.next_transport = nil
            mp.set_property('stream-open-filename', transport.url)
        elseif snapshot.url~=snapshot.entry_url and state.active.url~=mp.get_property('stream-open-filename','') then
            mp.set_property('stream-open-filename',state.active.url)
        end
        local target=mp.get_property('stream-open-filename','')
        if srt.parse(target) then
            mp.set_property('file-local-options/ytdl','no')
            mp.set_property('stream-open-filename',assert(srt.transport(target)))
        end
    end
    hook:cont()
end)

mp.add_hook('on_after_end_file', 20, function(hook)
    local ended = state.last_queue_end
    state.last_queue_end = nil
    if ended and state.active and ended.session == state.play_session
            and ended.id == state.entry_id and not state.loading_new then
        local playlist = mp.get_property_native('playlist') or {}
        local position = mp.get_property_number('playlist-current-pos', -1)
        local selected = playlist[position + 1]
        -- A new native selection is user intent and must not be stopped.
        if selected and selected.id == ended.id then
            state.replay_stopping=state.active.replay~=nil
            mp.commandv('stop', 'keep-playlist')
            mp.add_timeout(.2,function()state.replay_stopping=nil end)
        end
    end
    hook:cont()
end)

mp.register_event('start-file', function(event)
    state.media_serial = state.media_serial + 1
    local id = event.playlist_entry_id
    local opening = entry_path(event)
    local queued = state.queue and state.queue.entries[id]
    if state.active and state.active.replay and id~=state.active.queue_entry_id then
        local old=state.queue and state.queue.entries[state.active.queue_entry_id]
        if old then
            old.url,old.path=state.active.replay.live_url,state.active.replay.live_url
            old.replay=nil
        end
    end
    if queued and not queued.replay and remote and (not state.active or state.active.queue_entry_id~=id) then
        queued=remote.fresh(queued);state.queue.entries[id]=queued;publish_queue()
    end
    if state.queue and not queued then
        local retained = false
        for _, entry in ipairs(mp.get_property_native('playlist') or {}) do
            if state.queue.entries[entry.id] then retained = true; break end
        end
        if not retained then state.queue = nil; publish_queue() end
    end
    if queued and (not state.active or state.active.queue_entry_id ~= id or state.recovery.failed) then
        begin_channel(queued, id)
    end
    state.entry_id = id
    -- Resolver completion may open an old fallback URL. A new native load is
    -- a new user intent, so its pending result must no longer affect playback.
    if state.resolving then
        cancel_import()
    end
    local redirected = id ~= nil and state.redirect_entries[id] == state.play_session
    if state.active and (queued or is_channel_url(opening) or redirected) then
        if id ~= nil then state.owned_entries[id] = state.play_session end
        if redirected then state.redirect_entries[id] = nil end
        if redirected then state.active.path = opening end
        publish()
    elseif state.active then
        cancel_recovery()
        state.play_session = state.play_session + 1
        state.pending = ''
        state.loading_new = false
        clear_active()
    end
end)

mp.register_event('file-loaded', function()
    local path = mp.get_property('path', '')
    local opened = mp.get_property('stream-open-filename', '')
    local owned = state.entry_id ~= nil
        and state.owned_entries[state.entry_id] == state.play_session
    if state.active and (owned or (state.pending ~= ''
            and (path == state.pending or opened == state.pending))) then
        local line_url = state.pending ~= '' and state.pending or state.active.url
        local recovered = state.recovery.attempts > 0
        local had_playback=feedback.played
        reset_recovery()
        state.active.url = line_url
        state.active.path = path ~= '' and path or line_url
        for index, url in ipairs(state.active.line_urls or {}) do
            if url == line_url then state.active.line_index = index; break end
        end
        state.pending = ''
        state.loading_new = false
        if state.active.resume_on_load then
            -- keep-open pauses at archive EOF; reset after the new entry's
            -- local options have been restored, not on the old EOF frame.
            mp.set_property_bool('pause',false)
            state.active.resume_on_load=nil
            local snapshot=state.queue and state.queue.entries[state.active.queue_entry_id]
            if snapshot then snapshot.resume_on_load=nil end
        end
        feedback.loaded()
        set_ud('live', not state.active.replay)
        if state.active.replay then state.active.replay.status='playing' end
        set_ud('channel-url', state.active.path)
        set_ud('channel-name', state.active.canonical_name or state.active.name)
        local session,url,source_id=state.play_session,line_url,state.active.source_id
        local first=mp.get_property_number('time-pos',-1)
        mp.add_timeout(2,function()
            if state.active and not state.active.replay and state.play_session==session and state.active.url==url
                and mp.get_property_number('time-pos',-1)>first
                and (mp.get_property_native('video-params')or mp.get_property_native('audio-params'))then health.clear(source_id,url)end
        end)
        set_ud('group', state.active.group)
        if not state.active.replay and remote then remote.started(recovered) end
        if recovered then
            log(string.format('playback recovered on line %d/%d',
                state.active.line_index, #(state.active.line_urls or {})))
            mp.osd_message(i18n.t(had_playback and '直播已恢复' or '直播播放已开始'), 2)
        end
        publish()
    else
        reset_recovery()
        state.pending = ''
        state.loading_new = false
        clear_active()
        if mp.get_property_native('user-data/uosc/menu/type') == 'iptv_channels' then
            mp.commandv('script-message-to', 'uosc', 'close-menu', 'iptv_channels')
        end
        publish()
    end
end)

local function clear_stopped_session()
    state.media_serial = state.media_serial + 1
    cancel_recovery()
    state.loading_new = false
    state.pending = ''
    clear_active()
    publish()
end

-- Explicit exit is shared by the dock, channel operations and connection
-- cancel. Invalidate asynchronous intent before stopping the owned native load.
local function stop_iptv(session)
    if remote then
        if not remote.owns_playback()then return end
    elseif not state.active then return end
    if session and session~=''and tonumber(session)~=state.play_session then return end
    cancel_import()
    if remote then remote.cancel_navigation()end
    state.play_session=state.play_session+1
    state.generation=state.generation+1
    state.resolving=false
    state.picker=nil
    if state.stop_timer then state.stop_timer:kill();state.stop_timer=nil end
    state.last_queue_end=nil
    state.next_transport=nil
    state.replay_stopping=nil
    state.menu_selection=nil
    state.queue=nil
    state.entry_id=nil
    clear_stopped_session()
    feedback.clear()
    publish_queue()
    -- Only close our own surfaces. Ordinary media keeps its existing UI.
    local menu=mp.get_property_native('user-data/uosc/menu/type')
    if type(menu)=='string'and menu:match('^iptv_')then mp.commandv('script-message-to','uosc','close-menu',menu)end
    mp.commandv('stop')
end
mp.register_script_message('stop-iptv',stop_iptv)
feedback.set_cancel_handler(function()
    if not state.active or feedback.phase=='idle'or feedback.phase=='playing'then return end
    stop_iptv()
end)

mp.register_event('end-file', function(event)
    local id = event.playlist_entry_id
    local owned = id ~= nil and state.owned_entries[id] == state.play_session
    local current = id ~= nil and id == state.entry_id
    if event.reason == 'stop' or event.reason == 'quit' then
        if event.reason=='stop'and state.replay_stopping and state.active and state.active.replay and mp.get_property_number('playlist-count',0)>0 then publish();return end
        if state.resolving then cancel_import() end
        if not (owned and current) then
            -- A prior entry's STOP cannot identify the new pending load. Only
            -- an actually empty, idle playlist confirms stop-before-start.
            local session = state.play_session
            if state.stop_timer then state.stop_timer:kill() end
            local timer
            timer = mp.add_timeout(0.2, function()
                if state.stop_timer ~= timer then return end
                state.stop_timer = nil
                if state.play_session ~= session then return end
                if mp.get_property_native('idle-active') ~= true
                        or mp.get_property_number('playlist-count', 0) ~= 0 then return end
                clear_stopped_session()
            end)
            state.stop_timer = timer
            return
        end
        if state.stop_timer then state.stop_timer:kill(); state.stop_timer = nil end
        clear_stopped_session()
        return
    end
    if not owned or not current then return end
    if event.reason == 'redirect' then
        -- mpv assigns stable IDs to entries inserted by playlist expansion.
        -- No unrelated media can inherit this session merely by loading soon.
        local first = tonumber(event.playlist_insert_id)
        local count = tonumber(event.playlist_insert_num_entries) or 0
        if first and count > 0 then
            state.redirect_entries[first] = state.play_session
            if state.queue and state.queue.entries[id] then
                state.queue.entries[first] = state.queue.entries[id]
                state.queue.entries[id] = nil
                state.active.queue_entry_id = first
                publish_queue()
            end
            -- A selected live channel stays a single logical stream. If a
            -- failed demux expands a generic M3U, do not auto-play its other
            -- entries alongside our recovery. Touch only IDs inserted by this
            -- owned redirect, preserving any unrelated user playlist entries.
            local playlist = mp.get_property_native('playlist') or {}
            for index = #playlist, 1, -1 do
                local child = tonumber(playlist[index].id)
                if child and child > first and child < first + count then
                    mp.commandv('playlist-remove', tostring(index - 1))
                end
            end
        end
        publish()
        return
    end
    state.loading_new = false
    if event.reason == 'error' or event.reason == 'eof' then
        if state.queue and state.queue.entries[id] then
            state.last_queue_end = {id=id, session=state.play_session}
        end
        if state.active.replay then
            state.active.replay.status=event.reason=='error'and 'failed'or 'ended'
            feedback.clear()
            mp.osd_message(i18n.t(event.reason=='error'and '回看播放失败，可返回直播'or '回看已结束，可返回直播'),4)
        else schedule_recovery('end_file_' .. tostring(event.reason))end
    end
    publish()
end)

mp.register_event('shutdown', function()
    cancel_import()
    if remote then remote.shutdown() end
    if epg_ui then epg_ui.shutdown() elseif epg then epg.shutdown() end
    reset_recovery()
    feedback.clear()
end)

mp.observe_property('user-data/uosc/menu/type', 'native', function(_, value)
    state.menu_open = value == 'iptv_channels'
    publish()
end)

mp.add_key_binding(nil, 'import', import_current)
mp.register_script_message('import', import_current)
mp.register_script_message('import-url', import_url)
mp.register_script_message('play', play_channel)
mp.register_script_message('restore-health',function(source_id)
    if source_id~=state.selected_source_id or mp.get_property_native('user-data/uosc/menu/type')~='iptv_channels'then return end
    health.clear(source_id);show_menu(true)
    mp.osd_message(i18n.t('已恢复隐藏频道；超时记录将在 10 分钟后自动失效'),3)
end)
mp.register_script_message('menu', function()show_menu()end)
mp.register_script_message('open-groups', function()
    if epg_ui then epg_ui.clear_filter()end
    state.view = {mode = 'groups'}
    remember_view()
    show_menu()
end)
mp.register_script_message('open-all', function()
    if epg_ui then epg_ui.reset_browser=true end
    if epg_ui then epg_ui.clear_filter()end
    state.view = {mode = 'all'}
    remember_view()
    show_menu()
end)
mp.register_script_message('open-group', function(index)
    if epg_ui then epg_ui.clear_filter()end
    local position = tonumber(index)
    local group = position and state.cache
        and state.cache.group_order[position] or nil
    if group then
        state.view = {mode = 'group', index = position, group = group}
    else
        state.view = {mode = 'groups'}
    end
    remember_view()
    show_menu()
end)

if library_store then
    local ok,module=pcall(dofile,mp.command_native({'expand-path','~~/script-modules/uperfic-iptv-remote.lua'}))
    if ok and type(module.new)=='function' then
        remote=module.new({mp=mp,utils=utils,i18n=i18n,store=library_store,state=state,script_name=script_name,
            python=python_path,resolver=resolver_path,index=index_result,snapshot=channel_snapshot,adopt=adopt_cache,health=health,
            play=play_channel,notify=notify_error,prompt=prompt,reset_recovery=reset_recovery,start_line=start_active_line,
            show_menu=show_menu,show_library=show_library,source_actions=source_actions,
            epg_notify=function(a,text)return epg_ui and epg_ui.notify(a,text) end,
            epg_menu=function(a,items)if epg_ui then epg_ui.current_item(a,items) end end})
    else msg.warn('IPTV remote component is unavailable; keeping basic channel playback') end
end
if library_store and remote then
    local ok=pcall(function()
        local data=dofile(mp.command_native({'expand-path','~~/script-modules/uperfic-iptv-epg.lua'}))
        local api_options={mp=mp,utils=utils,store=library_store,root=mp.command_native({'expand-path','~~/'}),python=python_path,language=i18n.language}
        epg=data.new(api_options)
        local panel_options={};for k,v in pairs(api_options)do panel_options[k]=v end;panel_options.query_only=true
        local panel_api=data.new(panel_options)
        local ui=dofile(mp.command_native({'expand-path','~~/script-modules/uperfic-iptv-epg-ui.lua'}))
        epg_ui=ui.new({mp=mp,utils=utils,api=epg,state=state,store=library_store,script_name=script_name,i18n=i18n,
            key=remote.key,prompt=prompt,tune=remote.tune_key,catchup=catchup,replay=play_replay,pick_file=choose_epg_file,play_selection=play_menu_selection,panel_api=panel_api,show_menu=show_menu,
            panel_channels=function()return state.menu_selection and state.menu_selection.channels or {}end,
            show_channels=function(id)
                if id and id~=state.selected_source_id then select_source(id)end
                if id and id~=state.selected_source_id then return end
                state.view={mode='all'};show_menu()
            end})
    end)
    if not ok then
        if epg then epg.shutdown() end;epg,epg_ui=nil,nil
        msg.warn('Optional IPTV programme guide is unavailable; keeping channel playback')
    end
end
mp.register_script_message('playback-guide',function()
    local a=state.active;if not a or not remote then return end
    if a.source_id~=state.selected_source_id then select_source(a.source_id)end
    if a.source_id~=state.selected_source_id then notify_error('IPTV 订阅不存在');return end
    state.view={mode='all'};show_menu()
    mp.commandv('script-message-to','uosc','iptv-focus-guide',a.source_id,remote.key(a),a.entry_url or a.url)
end)
restore_library()
publish()
