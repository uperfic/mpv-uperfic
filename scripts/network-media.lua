local i18n = dofile(require("mp").command_native({"expand-path", "~~/script-modules/uperfic-i18n.lua"}))
local mp = require 'mp'
local utils = require 'mp.utils'
package.path = (mp.command_native({'expand-path','~~/script-modules/?.lua'}) or '') .. ';' .. package.path
local client = require 'network-connections'
local generation, cancel, pending_resume = 0, nil, nil
local current_media = nil
local playback_order = -1
local entry_id = nil
local network_touched = false
local seek_restart_timer = nil
local seek_diagnostic_property = 'user-data/network-connections/seek-diagnostics'
local danmaku_identity_property = 'user-data/network-connections/danmaku-identity'
local function finite_position(value)
    return type(value) == 'number' and value == value and value >= 0 and value <= 1e15 and value or nil
end
local function cancel_seek_restart()
    if seek_restart_timer then seek_restart_timer:kill(); seek_restart_timer = nil end
end
local function publish_seek(target)
    local seek = target and target.seek
    if not seek then return end
    mp.set_property_native(seek_diagnostic_property, {id=target.id, revision=target.revision,
        playback_id=target.playback_id, seek_id=seek.id, state=seek.state, seek_ms=seek.seek_ms,
        event_position=seek.event_position, position=seek.position})
end
local function stop_seek(target)
    cancel_seek_restart()
    if target and target.seek and target.seek.state == 'pending' then
        target.seek.state = 'stopped'; publish_seek(target)
    end
end
local function current_target(target)
    return target and target == current_media and target.generation == generation and target.loaded
        and mp.get_property('path', '') == target.original
        and (not target.entry_id or entry_id == target.entry_id)
end
local function next_order()
    playback_order = math.max(mp.get_time(), playback_order + 0.000001)
    return playback_order
end

mp.register_event('start-file', function(event)
    entry_id = event.playlist_entry_id
end)

local function decode(value)
    if value:find('%%[^%x]') or value:match('%%$') or value:match('%%[%x]$') then return nil end
    return (value:gsub('%%(%x%x)', function(code) return string.char(tonumber(code,16)) end))
end

mp.add_hook('on_load', 18, function(hook)
    stop_seek(current_media)
    generation = generation + 1
    local current = generation
    local load_started = mp.get_time()
    local expected_entry = entry_id
    if cancel then cancel(); cancel = nil end
    if pending_resume then pending_resume(); pending_resume=nil end
    mp.set_property_native('user-data/network-connections/loading', false)
    current_media = nil
    local order = next_order()
    mp.set_property_bool('user-data/network-connections/playing', false)
    mp.set_property_native(danmaku_identity_property, {})
    local original = mp.get_property('path', '')
    local id, revision, encoded = original:match('^network%-media://([%w_-]+)/(%d+)/(.*)$')
    if not id then
        if network_touched then
            client.request('media_event', {event='leave', playback_order=order}, function() end)
            network_touched = false
        end
        return
    end
    network_touched = true
    local path = decode(encoded)
    if not path then
        client.request('media_event', {event='leave', playback_order=order}, function() end)
        network_touched = false
        mp.set_property('stream-open-filename', '')
        mp.osd_message(i18n.t('网盘文件地址无效，请重新打开目录'), 5)
        return
    end
    hook:defer()
    local resumed = false
    local function resume()
        if not resumed then resumed=true; hook:cont() end
    end
    pending_resume = resume
    mp.set_property_native('user-data/network-connections/loading', true)
    cancel = client.request('media', {id=id, revision=tonumber(revision), path='/'..path, playback_order=order}, function(data, err)
        if pending_resume == resume then pending_resume=nil end
        if current ~= generation or mp.get_property('path', '') ~= original then resume(); return end
        cancel = nil
        mp.set_property_native('user-data/network-connections/loading', false)
        if err or not data or not data.ok then
            mp.set_property('stream-open-filename', '')
            mp.osd_message(err or i18n.t('网盘文件暂不可用，请重新打开目录'), 6)
            resume(); return
        end
        if type(data.url) ~= 'string' or not data.url:match('^http://127%.0%.0%.1:%d+/media/[%w_-]+$')
            or type(data.playback_id) ~= 'string' or not data.playback_id:match('^[%w_-]+$') then
            mp.set_property('stream-open-filename', '')
            mp.osd_message(i18n.t('网盘播放地址无效'), 5)
            resume(); return
        end
        mp.set_property('stream-open-filename', data.url)
        current_media = {id=id, revision=tonumber(revision), path='/'..path, original=original,
            playback_id=data.playback_id, entry_id=expected_entry, load_started=load_started,
            generation=current, seek_id=0}
        mp.set_property('file-local-options/force-media-title', data.title or path:match('([^/]+)$') or '网盘媒体')
        mp.set_property('file-local-options/http-header-fields', '')
        mp.set_property_bool('file-local-options/cookies', false)
        mp.set_property_bool('file-local-options/ytdl', false)
        if path:match('^@archive/') then
            mp.set_property('file-local-options/cache', 'yes')
            mp.set_property('file-local-options/demuxer-max-bytes', '512MiB')
            mp.set_property('file-local-options/demuxer-max-back-bytes', '128MiB')
            mp.set_property('file-local-options/demuxer-seekable-cache', 'yes')
        end
        -- Publish one owner-bound snapshot before on_load resumes. Browser fields
        -- are updated separately and may still describe the preceding item.
        mp.set_property_native(danmaku_identity_property, {version=1, uri=original,
            profileId=id, revision=revision, path='/'..path})
        mp.set_property_bool('user-data/network-connections/playing', true)
        mp.set_property_native('user-data/network-connections/profile-id', id)
        mp.set_property_native('user-data/network-connections/directory', '/' .. (path:match('^(.*)/') or ''))
        mp.set_property_native('user-data/network-connections/name', data.title or '')
        resume()
    end)
end)

mp.register_event('file-loaded', function()
    local target = current_media
    if target and mp.get_property('path', '') == target.original then
        target.loaded = true
        client.request('media_event', {id=target.id, revision=target.revision, path=target.path,
            event='loaded', playback_id=target.playback_id, load_ms=math.max(0, mp.get_time()-target.load_started)*1000}, function() end)
    end
end)

-- Keep only the latest observed jump in memory. These events never issue RPCs,
-- change cache/seek settings, or keep a timer running while playback continues.
mp.register_event('seek', function()
    local target = current_media
    if not current_target(target) then return end
    cancel_seek_restart()
    target.seek_id = target.seek_id + 1
    target.seek = {id=target.seek_id, state='pending', started=mp.get_time(),
        event_position=finite_position(mp.get_property_native('time-pos'))}
    publish_seek(target)
end)

mp.register_event('playback-restart', function()
    local target = current_media
    local seek = target and target.seek
    if not current_target(target) or not seek or seek.state ~= 'pending' then return end
    cancel_seek_restart()
    -- Let queued seek/load events invalidate this one-shot observation first.
    -- mpv supplies no seek ID for playback-restart, so this measures observed
    -- player readiness, not an exact network request or physical screen frame.
    local timer
    timer = mp.add_timeout(0, function()
        if seek_restart_timer == timer then seek_restart_timer = nil end
        if not current_target(target) or target.seek ~= seek or seek.state ~= 'pending'
            or mp.get_property_native('seeking') ~= false then return end
        seek.state = 'ready'
        seek.seek_ms = finite_position((mp.get_time() - seek.started) * 1000)
        seek.position = finite_position(mp.get_property_native('time-pos'))
        publish_seek(target)
    end)
    seek_restart_timer = timer
end)

mp.register_event('end-file', function(event)
    local target = current_media
    local expected_entry = target and target.entry_id or entry_id
    if event.playlist_entry_id and expected_entry and event.playlist_entry_id ~= expected_entry then return end
    stop_seek(target)
    generation = generation + 1
    local expected = generation
    if cancel then cancel(); cancel = nil end
    if pending_resume then pending_resume(); pending_resume = nil end
    current_media = nil
    mp.set_property_native('user-data/network-connections/loading', false)
    mp.set_property_bool('user-data/network-connections/playing', false)
    mp.set_property_native(danmaku_identity_property, {})
    if target then
        client.request('media_event', {id=target.id, revision=target.revision, path=target.path,
            event='ended', playback_id=target.playback_id}, function(data)
            if event.reason ~= 'error' or expected ~= generation then return end
            local code = data and data.media and data.media.code
            local errors = {auth_failed='网盘认证失效，请重新登录', permission_denied='网盘拒绝读取，请检查文件权限',
                invalid_range='服务器定位响应异常，请重新打开影片', range_not_supported='服务器不支持此文件的进度跳转',
                file_changed='网盘文件已变化，请重新打开影片', recovery_unavailable='无法确认中断前后的文件版本，请重新打开',
                read_interrupted='网盘读取中断，请检查网络后重试', timeout='网盘读取超时，请稍后重试'}
            mp.osd_message(errors[code] or i18n.t('网盘媒体读取失败，请检查连接、文件权限或服务器状态'), 6)
        end)
    else
        if network_touched then client.request('media_event', {event='leave', playback_order=next_order()}, function() end) end
        if event.reason == 'error' and mp.get_property('path', ''):match('^network%-media://') then
            mp.osd_message(i18n.t('网盘媒体读取失败，请检查连接和文件权限'), 6)
        end
    end
    network_touched = false
end)

mp.register_event('shutdown', function()
    mp.set_property_native(danmaku_identity_property, {})
end)
