local mp = require 'mp'
local utils = require 'mp.utils'
local i18n = dofile(mp.command_native({'expand-path', '~~/script-modules/uperfic-i18n.lua'}))
local selected = i18n.language()
local generation = 0
-- Keep the configured startup defaults, rather than hard-coding a font size
-- or reading a runtime value which may already have been adjusted.
local subtitle_defaults = {}
for _, name in ipairs({'sub-pos', 'secondary-sub-pos', 'sub-scale', 'secondary-sub-scale', 'sub-delay', 'secondary-sub-delay'}) do
    subtitle_defaults[name] = mp.get_property_number(name,
        name:find('scale', 1, true) and 1 or name:find('pos', 1, true) and 100 or 0)
end
local function open()
    generation = generation + 1
    mp.commandv('script-message-to', 'uosc', 'open-menu', utils.format_json({
        type = 'uperfic-language', title = '语言 / Language',
        footnote = i18n.is_english() and 'Takes effect the next time you start the player.' or '下次启动播放器生效。',
        items = {
            {title = '简体中文', value = 'zh-CN', active = selected == 'zh-CN'},
            {title = 'English', value = 'en', active = selected == 'en'},
        },
        callback = {mp.get_script_name(), 'select', tostring(generation)},
    }))
end
mp.register_script_message('open', open)
-- 一级菜单的语言项直接展开二级菜单，选择后不再打开独立菜单。
mp.register_script_message('set', function(lang)
    if lang ~= 'en' and lang ~= 'zh-CN' then return end
    local ok, saved = pcall(i18n.remember, lang)
    if not ok or not saved then
        mp.osd_message(i18n.t('语言设置未保存，请稍后重试'), 4)
        return
    end
    selected = lang
    mp.osd_message(lang == 'en' and 'English selected. Restart the player to apply.'
        or '已选择简体中文，下次启动播放器生效。', 4)
end)
mp.register_script_message('select', function(expected, raw)
    if tostring(generation) ~= expected then return end
    local event = utils.parse_json(raw or '')
    if type(event) ~= 'table' or event.type ~= 'activate' then return end
    if event.value ~= 'en' and event.value ~= 'zh-CN' then return end
    local ok, saved = pcall(i18n.remember, event.value)
    if not ok or not saved then
        mp.osd_message(i18n.t('语言设置未保存，请稍后重试'), 4)
        return
    end
    selected = event.value
    generation = generation + 1
    mp.commandv('script-message-to', 'uosc', 'close-menu', 'uperfic-language')
    mp.osd_message(selected == 'en' and 'English selected. Restart the player to apply.'
        or '已选择简体中文，下次启动播放器生效。', 4)
end)
-- input.conf feedback templates append a raw mpv property value
-- ("循环播放:inf", "静音:yes", "去交错:auto" ...). Translate those enumerated
-- values here so the OSD never mixes a Chinese label with an English setting
-- (or the reverse). Commands and property expansions in input.conf stay as-is.
local VALUE_WORDS = {
    on = {zh = '开', en = 'On'},
    off = {zh = '关', en = 'Off'},
    auto = {zh = '自动', en = 'Auto'},
    default = {zh = '默认', en = 'Default'},
}
-- label -> raw property value -> word key or {zh = ..., en = ...}
local FEEDBACK_VALUES = {
    ['置顶'] = {yes = 'on', no = 'off'},
    ['循环播放'] = {['inf'] = 'on', yes = 'on', no = 'off'},
    ['宽高比'] = {['Original'] = 'default', no = 'default'},
    ['视频画面缩放'] = {['0'] = 'off', ['1'] = 'on'},
    ['ICC 自动校色'] = {yes = 'on', no = 'off'},
    ['去交错'] = {yes = 'on', no = 'off', auto = 'auto'},
    ['静音'] = {yes = 'on', no = 'off'},
    ['音频独占模式'] = {yes = 'on', no = 'off'},
    ['音频通道输出方式'] = {
        ['7.1,5.1,stereo'] = {zh = '自动选择', en = 'Auto (select above)'},
        ['7.1'] = {zh = '7.1 声道', en = '7.1 channels'},
        ['5.1'] = {zh = '5.1 声道', en = '5.1 channels'},
        ['stereo'] = {zh = '立体声', en = 'Stereo'},
        ['auto-safe'] = {zh = '自动（安全）', en = 'Auto (safe)'},
        ['auto'] = 'auto',
    },
    ['字幕切换为'] = {auto = 'auto', no = 'off'},
    ['切换次字幕'] = {auto = 'auto', no = 'off'},
    ['字幕可见性'] = {yes = 'on', no = 'off'},
    ['次字幕可见性'] = {yes = 'on', no = 'off'},
    ['字幕渲染样式'] = {no = 'off', yes = 'on', scale = {zh = '缩放', en = 'Scale'},
        force = {zh = '强制', en = 'Force'}, strip = {zh = '去除', en = 'Strip'}},
    ['次字幕样式覆盖'] = {no = 'off', yes = 'on', scale = {zh = '缩放', en = 'Scale'},
        force = {zh = '强制', en = 'Force'}, strip = {zh = '去除', en = 'Strip'}},
    ['字幕时序修复'] = {yes = 'on', no = 'off', auto = 'auto'},
    ['字幕颜色转换方式'] = {no = 'off', basic = {zh = '基础', en = 'Basic'},
        full = {zh = '完整', en = 'Full'}, ['force-601'] = {zh = '强制 601', en = 'Force 601'}},
    ['使用视频信息'] = {none = {zh = '不使用', en = 'None'},
        ['aspect-ratio'] = {zh = '仅宽高比', en = 'Aspect ratio only'},
        all = {zh = '全部', en = 'All'}},
    ['bidi 双向检测兼容性'] = {yes = 'on', no = 'off', auto = 'auto'},
    ['强制替换 ass 样式'] = {
        ['ScaledBorderAndShadow=no'] = {zh = '不缩放边框阴影', en = 'Border/shadow scaling off'},
        ['ScaledBorderAndShadow=yes'] = {zh = '缩放边框阴影', en = 'Border/shadow scaling on'},
    },
    ['ass 字幕输出黑边'] = {yes = 'on', no = 'off'},
    ['srt 字幕输出黑边'] = {yes = 'on', no = 'off'},
    ['pgs 字幕输出黑边'] = {yes = 'on', no = 'off'},
    ['pgs 字幕灰度转换'] = {yes = 'on', no = 'off'},
    ['显示标题栏'] = {yes = 'on', no = 'off'},
}
local function localized_value(label, value)
    local mapping = FEEDBACK_VALUES[label]
    local word = mapping and mapping[value]
    if not word then return value end
    local language = i18n.language()
    if type(word) == 'table' then return word[language] or word.zh end
    local entry = VALUE_WORDS[word]
    return entry and (entry[language] or entry.zh) or value
end
local function localize_feedback(text)
    if type(text) ~= 'string' or text == '' then return text end
    local label, separator, value = text:match('^(.-)(:)(.+)$')
    if not label then
        label, separator, value = text:match('^(.-)(：)(.+)$')
    end
    if not label then return text end
    local localized = localized_value(label, value)
    local display_label = i18n.text(label)
    if localized == value and display_label == label then return text end
    return display_label .. separator .. localized
end

-- Explicit UI feedback only. Used by known input.conf actions; their commands
-- and native property expansions are unchanged.
mp.register_script_message('feedback', function(text, seconds)
    local name = type(text) == 'string' and text:match('^([^:]+):')
    local subtitle_property = ({['字幕上移'] = 'sub-pos', ['字幕下移'] = 'sub-pos',
        ['次字幕上移'] = 'secondary-sub-pos', ['次字幕下移'] = 'secondary-sub-pos',
        ['字幕提前'] = 'sub-delay', ['字幕延后'] = 'sub-delay',
        ['次字幕提前'] = 'secondary-sub-delay', ['次字幕延后'] = 'secondary-sub-delay',
        ['字幕缩小'] = 'sub-scale', ['字幕放大'] = 'sub-scale',
        ['次字幕缩小'] = 'secondary-sub-scale', ['次字幕放大'] = 'secondary-sub-scale'})[name]
    if subtitle_property then
        mp.commandv('script-message-to', mp.get_script_name(), 'subtitle-feedback', subtitle_property)
        return
    elseif name == '音频延迟' or name == '重置音频延迟' then
        mp.commandv('script-message-to', mp.get_script_name(), 'audio-delay-feedback')
        return
    end
    local duration = tonumber(seconds)
        or mp.get_property_number('osd-duration', 2000) / 1000
    mp.osd_message(i18n.text(localize_feedback(text or '')), duration)
end)

mp.register_script_message('subtitle-feedback', function(property)
    if subtitle_defaults[property] == nil then return end
    local secondary = property:find('secondary-', 1, true) == 1
    local label = secondary and i18n.t('副字幕') or i18n.t('主字幕')
    local value = mp.get_property_number(property, subtitle_defaults[property])
    local scope = property == 'sub-pos' and i18n.t('连播时保持') or i18n.t('仅本片')
    local detail
    if property:find('delay', 1, true) then
        detail = i18n.t('延迟 %+d 毫秒', math.floor(value * 1000 + 0.5))
    elseif property:find('scale', 1, true) then
        detail = i18n.t('字号 %.2f 倍', value)
    else
        detail = i18n.t('位置 %.0f%%', value)
    end
    mp.osd_message(label .. ' · ' .. detail .. ' · ' .. scope, 2.5)
end)

mp.register_script_message('reset-subtitle', function(which)
    if which ~= 'primary' and which ~= 'secondary' then return end
    local prefix = which == 'secondary' and 'secondary-sub-' or 'sub-'
    for _, suffix in ipairs({'pos', 'scale', 'delay'}) do
        local property = prefix .. suffix
        mp.set_property_number(property, subtitle_defaults[property])
    end
    if which == 'primary' then
        local position = mp.get_property_number('playlist-pos', -1)
        local entry = (mp.get_property_native('playlist') or {})[position + 1]
        if entry and entry.id ~= nil then
            mp.commandv('script-message-to', 'episode_preferences', 'reset-subtitle-position',
                mp.get_property('path', ''), tostring(entry.id), tostring(subtitle_defaults['sub-pos']))
        end
    end
    mp.osd_message(which == 'secondary' and i18n.t('已恢复副字幕位置、字号与延迟')
        or i18n.t('已恢复主字幕位置、字号与延迟；连播位置同步恢复'), 3)
end)

mp.register_script_message('audio-delay-feedback', function()
    local value = mp.get_property_number('audio-delay', 0)
    local milliseconds = math.floor(math.abs(value) * 1000 + 0.5)
    mp.osd_message(milliseconds == 0 and i18n.t('音频同步：无偏移')
        or value > 0 and i18n.t('音频同步：声音延后 %d 毫秒 · 仅本片', milliseconds)
        or i18n.t('音频同步：声音提前 %d 毫秒 · 仅本片', milliseconds), 2.5)
end)
