-- Read-only decorations for input.conf menus. Commands remain the source of
-- actions; only native properties are used to describe their current state.
local yt = require('lib/ui-language').t
local M = {}

local bool_properties = {
	'window-maximized', 'window-minimized', 'title-bar', 'fullscreen', 'icc-profile-auto', 'sigmoid-upscaling',
	'interpolation', 'd3d11-flip', 'deinterlace', 'vd-lavc-assume-old-x264',
	'mute', 'audio-normalize-downmix', 'audio-exclusive', 'sub-visibility',
	'secondary-sub-visibility', 'secondary-sub-ass-override', 'sub-fix-timing',
	'sub-vsfilter-bidi-compat', 'sub-ass-force-margins', 'sub-use-margins',
	'stretch-image-subs-to-screen', 'sub-gray', 'deband',
}
local bool_set = {}
for _, name in ipairs(bool_properties) do bool_set[name] = true end

local mode_properties = {
	'video-aspect-override', 'hwdec', 'video-sync', 'audio-channels',
	'sub-ass-override', 'sub-font', 'sub-ass-vsfilter-color-compat',
	'sub-ass-use-video-data', 'sub-ass-style-overrides', 'video-rotate',
	'loop-file', 'panscan', 'sub', 'secondary-sid',
}
local mode_set = {}
for _, name in ipairs(mode_properties) do mode_set[name] = true end

local script_states = {
	['script-message-to pip toggle-pip'] = {'user-data/pip/active', 'bool'},
	['script-message slicing_audio'] = {'user-data/slicing-copy/copy-audio', 'bool'},
	['script-message-to dynamic_crop toggle_crop'] = {'user-data/dynamic-crop/state', 'crop'},
	['script-binding stats/display-stats-toggle'] = {'user-data/stats/toggled', 'bool'},
	['script-message-to uosc_danmaku show_danmaku_keyboard'] = {'user-data/uosc_danmaku/danmaku-switch-on', 'bool'},
	['script-message-to adaptive_quality manual-deband toggle'] = {'deband', 'bool'},
}

M.properties = {}
local property_set = {}
local function add_property(name)
	if not property_set[name] then
		property_set[name] = true
		M.properties[#M.properties + 1] = name
	end
end
for _, name in ipairs(bool_properties) do add_property(name) end
for _, name in ipairs(mode_properties) do add_property(name) end
for _, name in ipairs({'hwdec-current', 'audio-out-params', 'af', 'vf', 'sid', 'ab-loop-a', 'ab-loop-b'}) do add_property(name) end
for _, name in ipairs({
	'user-data/pip/active',
	'user-data/slicing-copy/copy-audio', 'user-data/dynamic-crop/state',
	'user-data/stats/toggled', 'user-data/uosc_danmaku/danmaku-switch-on',
}) do add_property(name) end

-- Explicit input.conf filters, including the two distinct uses of format.
-- Compare the entire parameter map and label, never just the filter name.
local video_filters = {
	['deblock=filter=weak:block=4'] = {name = 'deblock', params = {filter = 'weak', block = '4'}},
	['format=colorlevels=limited'] = {name = 'format', params = {colorlevels = 'limited'}},
	['vflip'] = {name = 'vflip', params = {}},
	['hflip'] = {name = 'hflip', params = {}},
	['rotate=angle=180*PI/180'] = {name = 'rotate', params = {angle = '180*PI/180'}},
	['format:gamma=gamma2.2'] = {name = 'format', params = {gamma = 'gamma2.2'}},
	['fps=fps=60/1.001'] = {name = 'fps', params = {fps = '60/1.001'}},
	['pad=aspect=16/9:x=-1:y=-1'] = {name = 'pad', params = {aspect = '16/9', x = '-1', y = '-1'}},
	['colortemperature=temperature=6500'] = {name = 'colortemperature', params = {temperature = '6500'}},
}
local audio_presets = {
	{
		command = '@dynaudnorm:lavfi=[dynaudnorm=f=500:g=31:p=0.5:m=5:r=0.9]',
		name = 'lavfi', label = 'dynaudnorm',
		params = {graph = 'dynaudnorm=f=500:g=31:p=0.5:m=5:r=0.9'},
		title = '音量均衡',
	},
	{
		command = '@loudnorm:lavfi=[loudnorm=I=-16:TP=-1.5:LRA=11]',
		name = 'lavfi', label = 'loudnorm',
		params = {graph = 'loudnorm=I=-16:TP=-1.5:LRA=11'},
		title = '响度标准化',
	},
}

local originals = setmetatable({}, {__mode = 'k'})
local function original(item)
	local saved = originals[item]
	if not saved then
		saved = {title = item.title, hint = item.hint}
		originals[item] = saved
	end
	return saved
end

local function bool_value(value)
	if value == true or value == 'yes' then return true end
	if value == false or value == 'no' then return false end
end

local function bool_hint(value)
	local enabled = bool_value(value)
	if enabled == nil then return nil end
	return enabled and '已开启' or nil
end

local function scalar(value)
	if type(value) == 'string' or type(value) == 'number' then return tostring(value) end
	if value == true then return 'yes' end
	if value == false then return 'no' end
	if type(value) == 'table' then
		local parts = {}
		for _, part in ipairs(value) do
			if type(part) ~= 'string' then return nil end
			parts[#parts + 1] = part
		end
		if #parts > 0 then return table.concat(parts, ',') end
	end
end

-- Parse only the action plus optional show-text feedback. A reset containing
-- several mutations must never look like a selector for its first command.
local function command_args(value)
	if type(value) == 'table' then
		local args = {}
		for index, part in ipairs(value) do
			if type(part) ~= 'string' and type(part) ~= 'number' then return nil end
			args[index] = tostring(part)
		end
		return #args > 0 and args or nil
	end
	if type(value) ~= 'string' then return nil end
	local commands, args, word = {}, {}, ''
	local quote, started, escaped = nil, false, false
	local function finish_word()
		if started then args[#args + 1] = word; word = ''; started = false end
	end
	for index = 1, #value do
		local char = value:sub(index, index)
		if escaped then
			word = word .. char; escaped = false; started = true
		elseif char == '\\' and quote ~= "'" then
			escaped = true; started = true
		elseif quote then
			if char == quote then quote = nil else word = word .. char end
			started = true
		elseif char == '"' or char == "'" then
			quote = char; started = true
		elseif char == ';' then
			finish_word(); commands[#commands + 1] = args; args = {}
		elseif char:match('%s') then
			finish_word()
		else
			word = word .. char; started = true
		end
	end
	if quote or escaped then return nil end
	finish_word(); commands[#commands + 1] = args
	local prefixes = {['no-osd'] = true, ['osd-auto'] = true, ['osd-bar'] = true,
		['osd-msg'] = true, ['osd-msg-bar'] = true, ['async'] = true, ['sync'] = true}
	for index, command in ipairs(commands) do
		while prefixes[command[1]] do table.remove(command, 1) end
		if index > 1 and #command > 0 and command[1] ~= 'show-text' then return nil end
	end
	return #commands[1] > 0 and commands[1] or nil
end

local function same_params(left, right)
	if type(left) ~= 'table' or type(right) ~= 'table' then return false end
	for name, value in pairs(left) do if right[name] ~= value then return false end end
	for name, value in pairs(right) do if left[name] ~= value then return false end end
	return true
end

local function same_filter(filter, expected)
	return type(filter) == 'table' and filter.name == expected.name
		and (filter.label or '') == (expected.label or '')
		and same_params(filter.params or {}, expected.params)
end

local function filter_hint(filters, expected)
	if type(filters) ~= 'table' then return nil end
	for _, filter in ipairs(filters) do
		if same_filter(filter, expected) and filter.enabled ~= false then return '已开启' end
	end
	return nil
end

local function audio_hint(filters)
	if type(filters) ~= 'table' then return nil end
	local active = {}
	for _, filter in ipairs(filters) do
		if type(filter) == 'table' and filter.enabled ~= false then active[#active + 1] = filter end
	end
	if #active == 0 then return nil end
	if #active == 1 then
		for _, preset in ipairs(audio_presets) do
			if same_filter(active[1], preset) then return preset.title end
		end
	end
	return '自定义'
end

local function loop_time(seconds)
	local total = math.floor(seconds)
	local hours = math.floor(total / 3600)
	local minutes, secs = math.floor(total / 60) % 60, total % 60
	return hours > 0 and string.format('%d:%02d:%02d', hours, minutes, secs)
		or string.format('%02d:%02d', minutes, secs)
end

local function ab_loop_hint(first, last)
	if first == nil or last == nil then return nil end
	local has_first = type(first) == 'number' and first >= 0 and first < math.huge
	local has_last = type(last) == 'number' and last >= 0 and last < math.huge
	local no_first, no_last = first == false or first == 'no', last == false or last == 'no'
	if has_first and has_last then return '已开启 · ' .. loop_time(first) .. ' → ' .. loop_time(last) end
	if has_first and no_last then return yt('A %s · 待设 B', loop_time(first)) end
	if no_first and has_last then return yt('待设 A · B %s', loop_time(last)) end
	if no_first and no_last then return nil end
	return nil
end

local function aspect_value(value)
	if value == 'no' or value == false then return -2 end
	local first, second = tostring(value):match('^([%d.]+):([%d.]+)$')
	if first and tonumber(second) and tonumber(second) ~= 0 then return tonumber(first) / tonumber(second) end
	return tonumber(value)
end

local function matches(property, value, selected)
	if value == nil then return false end
	if property == 'video-aspect-override' then
		local current, expected = aspect_value(value), aspect_value(selected)
		return current ~= nil and expected ~= nil and math.abs(current - expected) < 0.00001
	end
	return scalar(value) == selected
end

local channel_labels = {stereo = '双声道', ['7.1'] = '7.1 声道', ['5.1'] = '5.1 声道',
	['7.1,5.1,stereo'] = '自动（7.1/5.1/双声道）', ['auto-safe'] = '自动（安全）', auto = '自动'}
local function channels_label(value)
	local text = scalar(value)
	return text and (channel_labels[text] or text) or nil
end

local function mode_hint(property, value, get)
	if value == nil then return nil end
	local text = scalar(value)
	if property == 'video-aspect-override' then
		local ratio = aspect_value(value)
		if ratio == -2 then return '默认值' end
		for _, named in ipairs({'16:9', '4:3', '2.35:1'}) do
			if matches(property, value, named) then return named end
		end
		return ratio and ratio >= 0 and string.format('%.4g:1', ratio) or nil
	elseif property == 'hwdec' then
		local label = text and ({no = '软解', ['auto-safe'] = '自动硬解',
			['auto-copy-safe'] = '自动 Copy 硬解', auto = '自动硬解'})[text] or nil
		local actual = scalar(get('hwdec-current'))
		if not text then return nil end
		return (label or text) .. (actual and (' · 实际' .. (actual == 'no' and '软解' or actual)) or '')
	elseif property == 'audio-channels' then
		local output = get('audio-out-params')
		local actual = type(output) == 'table' and channels_label(output.channels) or nil
		if not actual and type(output) == 'table' and type(output['channel-count']) == 'number' then
			actual = tostring(output['channel-count']) .. ' CH'
		end
		local requested = channels_label(value)
		return requested and (requested .. (actual and (' · 实际' .. actual) or '')) or nil
	elseif property == 'sub-ass-override' then
		return ({no = '原生样式', yes = '覆盖样式', force = '强制覆盖', scale = '缩放样式', strip = '移除样式'})[text]
	elseif property == 'sub-ass-vsfilter-color-compat' then
		return ({no = '原色优先', basic = '标准兼容', full = '完整矩阵', ['force-601'] = '强制 BT.601'})[text]
	elseif property == 'sub-ass-use-video-data' then
		return ({none = '不使用', ['aspect-ratio'] = '仅宽高比', all = '全部信息'})[text]
	elseif property == 'sub-ass-style-overrides' then
		if text == 'ScaledBorderAndShadow=yes' then return '已开启' end
		if text == 'ScaledBorderAndShadow=no' then return nil end
		return (type(value) == 'table' and #value > 0 or type(value) == 'string' and value ~= '') and '自定义' or nil
	elseif property == 'video-rotate' then
		return tonumber(text) and (text .. '°') or nil
	elseif property == 'loop-file' then
		if value == false or text == 'no' or tonumber(text) == 0 then return nil end
		if text == 'inf' or value == true then return '已开启' end
		return tonumber(text) and tonumber(text) > 0 and ('已开启（' .. text .. ' 次）') or nil
	elseif property == 'panscan' then
		if tonumber(text) == nil then return nil end
		return tonumber(text) > 0 and '已开启' or nil
	elseif property == 'sub' or property == 'secondary-sid' then
		if value == false or text == 'no' then return nil end
		if text == 'auto' then return '自动' end
		return tonumber(text) and ('轨道 ' .. text) or nil
	elseif property == 'video-sync' then
		return ({audio = true, ['display-resample'] = true, ['display-tempo'] = true,
			['display-vdrop'] = true, ['display-resample-vdrop'] = true,
			['display-adrop'] = true, ['display-desync'] = true, desync = true})[text] and text or nil
	end
	return text ~= '' and text or nil
end

local function rule(args)
	if not args then return nil end
	local action, property = args[1], args[2]
	if (action == 'cycle' or action == 'cycle-values' or action == 'set')
		and (bool_set[property] or mode_set[property]) then
		if action == 'set' and #args ~= 3 then return nil end
		if action == 'cycle' and #args > 3 then return nil end
		return {property = property, selected = action == 'set' and args[3] or nil}
	elseif action == 'vf' and args[2] == 'toggle' and #args == 3 and video_filters[args[3]] then
		return {filter = video_filters[args[3]]}
	elseif action == 'cycle-values' and property == 'af' and #args == 5
		and args[3] == audio_presets[1].command and args[4] == audio_presets[2].command and args[5] == '' then
		return {audio = true}
	elseif action == 'ab-loop' and #args == 1 then
		return {ab_loop = true}
	end
	local script = script_states[table.concat(args, ' ')]
	if script then return {script = script} end
end

-- Commands are static input.conf data. Cache at most 512 string rules (and
-- misses); property values are always fetched again in each apply call.
local rule_cache, rule_cache_count = {}, 0
local function command_rule(value)
	if type(value) ~= 'string' then return rule(command_args(value)) end
	local cached = rule_cache[value]
	if cached ~= nil then return cached or nil end
	local matched = rule(command_args(value))
	if rule_cache_count < 512 then
		rule_cache[value] = matched or false
		rule_cache_count = rule_cache_count + 1
	end
	return matched
end

---Decorate cloned menu items recursively, without changing commands or state.
---@param items table
---@param mp table
---@return boolean changed
function M.apply(items, mp)
	local changed, cache, fetched = false, {}, {}
	local function get(property)
		if not fetched[property] then
			fetched[property] = true
			local ok, value = pcall(mp.get_property_native, property)
			if ok then cache[property] = value end
		end
		return cache[property]
	end
	local function assign(item, key, value)
		if item[key] ~= value then item[key] = value; changed = true end
	end
	local function decorate(item, hint, selected)
		local saved = original(item)
		local title = type(saved.title) == 'string' and saved.title:gsub('^开/关%s+', ''):gsub('^切换%s+', '') or saved.title
		assign(item, 'title', title)
		assign(item, 'hint', hint and (saved.hint and saved.hint ~= '' and (hint .. ' · ' .. saved.hint) or hint) or saved.hint)
		assign(item, 'active', selected == true)
		if selected ~= nil then assign(item, 'icon', selected and 'check' or nil) end
	end
	local function visit(children)
		for _, item in ipairs(children or {}) do
			local matched = command_rule(item.value)
			if matched then
				if matched.property then
					local value = get(matched.property)
					if matched.selected ~= nil then
						local selected = matches(matched.property, value, matched.selected)
						decorate(item, selected and '当前' or nil, selected)
					else
						local hint
						if bool_set[matched.property] then hint = bool_hint(value)
						else hint = mode_hint(matched.property, value, get) end
						decorate(item, hint)
					end
				elseif matched.filter then decorate(item, filter_hint(get('vf'), matched.filter))
				elseif matched.audio then decorate(item, audio_hint(get('af')))
				elseif matched.ab_loop then decorate(item, ab_loop_hint(get('ab-loop-a'), get('ab-loop-b')))
				elseif matched.script then
					local value = get(matched.script[1])
					local hint
					if matched.script[2] == 'crop' then
						if value == 'enabled' then hint = '已开启'
						elseif value == 'keep-crop' then hint = '保留裁切'
						end
					elseif type(value) == 'boolean' then hint = bool_hint(value)
					end
					decorate(item, hint)
				end
			end
			if item.items then
				visit(item.items)
				local property, count, mixed = nil, 0, false
				for _, child in ipairs(item.items) do
					local child_rule = command_rule(child.value)
					if child_rule and child_rule.property and child_rule.selected ~= nil then
						if property and property ~= child_rule.property then mixed = true end
						property = child_rule.property; count = count + 1
					end
				end
				if property and count >= 2 and not mixed then
					local hint
					if bool_set[property] then hint = bool_hint(get(property))
					else hint = mode_hint(property, get(property), get) end
					decorate(item, hint)
				end
			end
		end
	end
	visit(items)
	return changed
end

return M
