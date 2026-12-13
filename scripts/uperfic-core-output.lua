local mp = require 'mp'
local i18n=dofile(mp.command_native({'expand-path','~~/script-modules/uperfic-i18n.lua'}))
local utils = require 'mp.utils'
local msg = require 'mp.msg'
local function expand(path) return mp.command_native({'expand-path', path}) end
local persistence = dofile(expand('~~/script-modules/uperfic-persistence.lua'))
local store = expand('~~/state/uperfic-core-output.json')
local script = mp.get_script_name()
local menu_type = 'uperfic-core-output'
local menu_device, applying = nil, false
local state = {version=1, devices={}}
local profiles = {
    {id='714', title='7.1.4 · 12 槽', hint='顶部声道：9、10、11、12',
        map='fl-fr-fc-lfe-bl-br-sl-sr-tfl-tfr-tbl-tbr'},
    {id='714-16', title='7.1.4 · 后补静音至 16 槽', hint='顶部声道：9、10、11、12',
        map='fl-fr-fc-lfe-bl-br-sl-sr-tfl-tfr-tbl-tbr-na-na-na-na'},
    {id='714-24', title='7.1.4 · 后补静音至 24 槽', hint='顶部声道：9、10、11、12',
        map='fl-fr-fc-lfe-bl-br-sl-sr-tfl-tfr-tbl-tbr-na-na-na-na-na-na-na-na-na-na-na-na'},
    {id='916-wave', title='9.1.6 · WAVE 顺序', hint='顶部前/后：11、12 / 13、14',
        map='fl-fr-fc-lfe-bl-br-flc-frc-sl-sr-tfl-tfr-tbl-tbr-tsl-tsr'},
    {id='916-host', title='9.1.6 · Host 顺序', hint='顶部前/后：11、12 / 15、16',
        map='fl-fr-fc-lfe-bl-br-sl-sr-flc-frc-tfl-tfr-tsl-tsr-tbl-tbr'},
    {id='222', title='22.2 · WAVE 顺序', hint='顶部前/后：13、15 / 16、18',
        map='fl-fr-fc-lfe-bl-br-flc-frc-bc-sl-sr-tc-tfl-tfc-tfr-tbl-tbc-tbr-lfe2-tsl-tsr-bfc-bfl-bfr'},
}
local by_id = {}
for _, profile in ipairs(profiles) do by_id[profile.id] = profile end
local supported = mp.get_property_native('option-info/audio-device-channel-map-device') ~= nil
local explicit_map = mp.get_property('audio-device-channel-map', 'auto') ~= 'auto'
    or (mp.get_property_native('option-info/audio-device-channel-map') or {})['set-from-commandline'] == true
local function decode(raw)
    if not raw then return {version=1, devices={}} end
    local value = utils.parse_json(raw)
    if type(value) ~= 'table' or value.version ~= 1 or type(value.devices) ~= 'table' then return nil end
    return value
end
do
    local raw, err, code = persistence.read(store, 65536)
    if raw then
        state = decode(raw) or state
    elseif code ~= 'missing' then msg.warn('读取输出设置失败：' .. tostring(err)) end
end
local function save(device, id)
    local ok, err = persistence.update(store, function(raw)
        local value = decode(raw)
        if not value then return nil, '输出设置文件格式无效，保留原文件' end
        if device then value.devices[device] = id ~= 'auto' and id or nil end
        local encoded = utils.format_json(value)
        if #encoded > 65536 then return nil, '输出设置文件过大' end
        return encoded
    end)
    if not ok then mp.osd_message(i18n.t('保存失败：%s', tostring(err)), 5); return false end
    local raw = persistence.read(store, 65536)
    state = decode(raw) or state
    return true
end
local function device_name()
    local device = mp.get_property('audio-device', 'auto')
    for _, item in ipairs(mp.get_property_native('audio-device-list', {})) do
        if item.name == device then return device, item.description or device end
    end
    return device, device == 'auto' and '系统默认设备（自动）' or device
end
local function explicit_device(device)
    return type(device) == 'string' and (device:match('^wasapi/.+') or device:match('^asio/.+')) ~= nil
end
local function active_profile(device)
    local profile = by_id[state.devices[device]]
    return profile and profile.id or 'auto'
end
local function publish()
    local device = device_name()
    local profile = by_id[active_profile(device)]
    mp.set_property_native('user-data/uperfic-core-output', {
        version=1, routing=supported, device=device,
        profile=profile and profile.title or '自动识别', map_locked=explicit_map,
    })
end
local function apply_device()
    if not supported or explicit_map or applying then publish(); return end
    applying = true
    local device = device_name()
    local profile = explicit_device(device) and by_id[active_profile(device)] or nil
    -- All three writes execute in one Lua callback. The core binding is also
    -- checked before AO init, so no old profile can leak to another endpoint.
    mp.set_property('audio-device-channel-map', 'auto')
    mp.set_property('audio-device-channel-map-device', profile and device or '')
    mp.set_property('audio-device-channel-map', profile and profile.map or 'auto')
    applying = false
    publish()
end
local function open_menu(update)
    local items, title, footnote = {}, '音频设备声道布局', ''
    local device, label = device_name()
    menu_device = device
    local enabled = supported and explicit_device(device) and not explicit_map
    items[#items+1] = {title=label, selectable=false, muted=true}
    items[#items+1] = {title='选择音频设备…', value='devices'}
    if not explicit_device(device) then
        items[#items+1] = {title='请先选择具体的 WASAPI / ASIO 设备', selectable=false, muted=true}
    end
    items[#items+1] = {title='自动识别（默认）', value='map:auto', active=active_profile(device)=='auto', selectable=enabled}
    for _, profile in ipairs(profiles) do
        items[#items+1] = {title=profile.title, hint=profile.hint, value='map:' .. profile.id,
            active=active_profile(device)==profile.id, selectable=enabled}
    end
    if explicit_map then items[#items+1] = {title='由显式声道参数指定', selectable=false, muted=true} end
    footnote = '按具体设备保存 · 仅对已命名的 PCM 生效 · 请按宿主实际端口顺序选择，不能只看声道数'
    mp.commandv('script-message-to', 'uosc', update and 'update-menu' or 'open-menu', utils.format_json({
        type=menu_type, title=title, min_width=520, search_style='disabled',
        callback={script, 'menu-event'}, items=items, footnote=footnote,
    }))
end
mp.register_script_message('open-audio', function() open_menu() end)
mp.register_script_message('menu-event', function(raw)
    local event = utils.parse_json(raw)
    if type(event) ~= 'table' or event.type ~= 'activate' or event.action then return end
    if event.value == 'devices' then mp.commandv('script-binding', 'uosc/audio-device'); return end
    if type(event.value) == 'string' and event.value:sub(1,4) == 'map:' and supported and not explicit_map then
        local device = device_name()
        if device ~= menu_device or not explicit_device(device) then open_menu(true); return end
        local id = event.value:sub(5)
        if id ~= 'auto' and not by_id[id] then return end
        if save(device, id) then apply_device(); open_menu(true) end
    end
end)
mp.observe_property('audio-device', 'string', apply_device)
publish()
