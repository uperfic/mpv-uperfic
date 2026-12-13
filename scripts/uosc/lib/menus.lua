-- The adapter is loaded on first use, and state observers live only while the
-- primary command menu is open. Playback and startup need no state polling.
local function ui_osd_message(text, duration)
	mp.osd_message(ui_language.text(text), duration)
end

local current_menu_state
local stop_primary_state_watch
local function get_current_menu_state()
	if not current_menu_state then current_menu_state = require('lib/menu-state') end
	return current_menu_state
end

local function mark_mode_checks(items)
	for _, item in ipairs(items or {}) do
		if item.value and not item.items and type(item.active) == 'boolean' then
			if item.active and not item.icon then item.icon = 'check'
			elseif not item.active and item.icon == 'check' then item.icon = nil end
		end
		if item.items then mark_mode_checks(item.items) end
	end
end

---@alias OpenCommandMenuOptions {submenu?: string; mouse_nav?: boolean; anchor_x?: number; anchor_y?: number; item_height?: number; font_scale?: number; on_close?: string | string[]}
---@param data MenuData
---@param opts? OpenCommandMenuOptions
function open_command_menu(data, opts)
	opts = opts or {}
	-- These are our settings command trees, whose titles/hints are UI text.
	if data.type == 'menu' or tostring(data.type or ''):match('^codex_') then
		data = table_assign({}, data)
		data.ui_language = true
	end
	local menu
	if tostring(data.type or ''):match('^codex_') then mark_mode_checks(data.items) end

	local function run_command(command)
		local args
		if type(command) == 'table' then
			args = {}
			local argument_count = 0
			local max_index = 0
			for index, value in pairs(command) do
				if type(index) ~= 'number' or index < 1 or index % 1 ~= 0 then
					msg.error('Rejected menu command with a non-array key')
					ui_osd_message('菜单数据异常，已保留播放器界面', 3)
					return false
				end
				local value_type = type(value)
				if value_type ~= 'string' and value_type ~= 'number' and value_type ~= 'boolean' then
					msg.error('Rejected unsafe menu command argument at index ' .. tostring(index)
						.. ' (' .. value_type .. ')')
					ui_osd_message('菜单数据异常，已保留播放器界面', 3)
					return false
				end
				args[index] = tostring(value)
				argument_count = argument_count + 1
				max_index = math.max(max_index, index)
			end
			if argument_count == 0 or argument_count ~= max_index or args[1] == '' then
				msg.error('Rejected empty menu command')
				ui_osd_message('菜单数据异常，已保留播放器界面', 3)
				return false
			end
		else
			args = tostring(command or '')
			if args == '' then return false end
		end

		local ok, error = pcall(function()
			if type(args) == 'table' then
				---@diagnostic disable-next-line: deprecated
				mp.commandv(unpack(args))
			else
				mp.command(args)
			end
		end)
		if not ok then
			msg.error('Menu command failed safely: ' .. tostring(error))
			ui_osd_message('菜单操作失败，播放器界面已安全保留', 3)
		end
		return ok
	end

	local function callback(event)
		if event.type == 'close' and stop_primary_state_watch then stop_primary_state_watch(menu) end
		local command_ok = true
		if type(menu.root.callback) == 'table' then
			-- Opt-in IPTV selection context: only opaque producer indices cross
			-- the callback. Search/reordering uses the exact displayed order.
			local context=menu.root.iptv_selection
			if context and event.type=='activate' and type(event.value)=='table' and (event.value[3]=='play'or event.value[3]=='favorite-play')then
				local page=menu:get_menu(event.menu_id) or menu.current
				local indices={}
				for _,item in ipairs(page.items or {})do
					if item.iptv_index and type(item.value)=='table'and item.value[3]==event.value[3]then indices[#indices+1]=item.iptv_index end
					if #indices>10000 then return end
				end
				local selected=event.index and page.items[event.index]
				event.iptv_selection={token=context.token,source=context.source,indices=indices,selected=selected and selected.iptv_index,query=page.search and page.search.query or ''}
			end
			command_ok = run_command(itable_join(
				{'script-message-to'}, menu.root.callback, {utils.format_json(event)}))
		elseif event.type == 'activate' then
			-- Modifiers and actions are not available on basic non-callback mode menus.
			-- `alt` modifier should activate without closing the menu.
			if (event.modifiers == 'alt' or not event.modifiers) and not event.action then
				command_ok = run_command(event.value)
			end
			-- Convention: Only pure item activations should close the menu.
			-- Using modifiers or triggering item actions should not.
			if command_ok and not event.keep_open and not event.modifiers and not event.action then
				menu:close()
			end
		end
	end

	---@type MenuOptions
	local menu_opts = table_assign_props({}, opts,
		{'mouse_nav', 'anchor_x', 'anchor_y', 'item_height', 'font_scale'})
	if data.type == 'cache-manager' then
		-- Keep this utility panel compact and consistent with ordinary menus.
		-- Keep this adjustment local; ordinary menus and user settings are intact.
		menu_opts.item_height = math.min(tonumber(options.menu_item_height) or 44, 40)
		menu_opts.font_scale = 1
	end
	menu = Menu:open(data, callback, menu_opts)
	if opts.submenu then menu:activate_menu(opts.submenu) end
	return menu
end

local function get_image_subtitle_summary()
	local media_loaded = not mp.get_property_bool('idle-active', true)
		and mp.get_property('path', '') ~= ''
	if not media_loaded then return nil, false end

	local labels = {}
	local seen = {}
	for _, track in ipairs(mp.get_property_native('track-list') or {}) do
		if track.type == 'sub' then
			local codec = tostring(track.codec or ''):lower()
			local label
			if codec:find('pgs', 1, true) or codec == 'hdmv_pgs_subtitle' then
				label = 'PGS'
			elseif codec:find('vobsub', 1, true) or codec == 'dvd_subtitle' then
				label = 'VobSub'
			elseif codec:find('dvb', 1, true) then
				label = 'DVB'
			end
			if label and not seen[label] then
				seen[label] = true
				labels[#labels + 1] = label
			end
		end
	end

	return #labels > 0 and table.concat(labels, '/') or nil, true
end

local branding_contract

--- 启动页渲染契约（与 lib/utils.lua 同一份，惰性加载）
local function branding()
	branding_contract = branding_contract
		or dofile(mp.command_native({'expand-path', '~~/script-modules/uperfic-branding.lua'}))
	return branding_contract
end

local function on_off_hint(enabled)
	if type(enabled) ~= 'boolean' then return nil end
	return enabled and '已开启' or nil
end

local function published_boolean(value)
	if value == true or value == 'yes' then return true end
	if value == false or value == 'no' then return false end
end

local script_switches = {
	['script-message-to uosc idle-branding-toggle'] = true,
	['script-message-to cache_maintenance toggle'] = true,
	['script-message-to uosc chapter-display-toggle'] = true,
	['script-message-to startup_format_logos startup-format-logos-toggle'] = true,
	['script-message-to uosc_danmaku toggle-smart-color'] = true,
	['script-message-to auto_fullscreen toggle'] = true,
	['script-message-to minimize_pause_resume toggle'] = true,
	['script-message-to minimize_pause_resume toggle-audio-only'] = true,
}
local custom_state_originals = setmetatable({}, {__mode = 'k'})
local function finish_custom_state_hint(item, shortcut_hint)
	local saved = custom_state_originals[item]
	if not saved then
		saved = {title = item.title, hint = shortcut_hint}
		custom_state_originals[item] = saved
	end
	if script_switches[item.value] and type(saved.title) == 'string' then
		item.title = saved.title:gsub('^开/关%s+', ''):gsub('^切换%s+', '')
	end
	local hint = item.hint
	item.hint = hint and (saved.hint and saved.hint ~= '' and (hint .. ' · ' .. saved.hint) or hint) or saved.hint
end

local cache_maintenance_command = 'script-message-to cache_maintenance open'
local cache_maintenance_legacy_command = 'script-message-to cache_maintenance toggle'

	-- Keep the optical-disc entry understandable on both the current
-- formal core and the c318236 candidate.  The hint is read-only; it never
-- changes the default disc-menu policy.
local function has_command(name)
	for _, command in ipairs(mp.get_property_native('command-list') or {}) do
		if type(command) == 'table' and command.name == name then return true end
	end
	return false
end

---@param items MenuDataChild[]
local function update_menu_state_hints(items, image_subtitle_summary, media_loaded)
	if media_loaded == nil then
		image_subtitle_summary, media_loaded = get_image_subtitle_summary()
	end
	local index = 1
	while index <= #(items or {}) do
		local item = items[index]
		local shortcut_hint, updated = item.hint, true
		if item.value == 'script-message-to uosc idle-branding-toggle' then
			item.hint = on_off_hint(branding().enabled())
		elseif item.value == cache_maintenance_command or item.value == cache_maintenance_legacy_command then
			item.title = '缓存清理'
			item.value = cache_maintenance_command
			local enabled = mp.get_property_native('user-data/cache-maintenance/enabled')
			item.hint = type(enabled) == 'boolean' and (enabled and '自动清理已开启' or '自动清理已关闭') or '未就绪'
			item.selectable = type(enabled) == 'boolean'
		elseif item.value == 'script-message-to uosc chapter-display-toggle' then
			item.hint = on_off_hint(published_boolean(mp.get_property_native('user-data/uosc/chapter-display')))
		elseif item.value == 'script-message-to uosc codex-open-top-bar-text-size-menu' then
			local scale = mp.get_property_native('user-data/uosc/top-bar-text-scale')
			item.hint = type(scale) == 'number' and scale > 0 and scale < math.huge
				and (tostring(round(scale * 100)) .. '%') or nil
		elseif item.value == 'script-message-to idle_branding_image select' then
			local mode = branding().state().mode
			item.hint = ({custom = '自定义图案', default = '默认图案'})[mode]
		elseif item.value == 'script-message-to startup_format_logos startup-format-logos-toggle' then
			item.hint = on_off_hint(published_boolean(mp.get_property_native('user-data/startup-format-logos/enabled')))
		elseif item.value == 'script-message-to startup_format_logos startup-format-logos-set-style color' then
			local style = mp.get_property_native('user-data/startup-format-logos/style')
			item.active = style == 'color'
			item.icon = item.active and 'check' or nil
			if style == 'color' or style == 'white' then item.hint = item.active and '当前' or nil
			else item.hint = nil end
		elseif item.value == 'script-message-to startup_format_logos startup-format-logos-set-style white' then
			local style = mp.get_property_native('user-data/startup-format-logos/style')
			item.active = style == 'white'
			item.icon = item.active and 'check' or nil
			if style == 'color' or style == 'white' then item.hint = item.active and '当前' or nil
			else item.hint = nil end
		elseif item.title == '图标样式' and item.items
			and item.items[1]
			and item.items[1].value == 'script-message-to startup_format_logos startup-format-logos-set-style color' then
			local style = mp.get_property_native('user-data/startup-format-logos/style')
			item.hint = ({white = '透明白图标', color = '彩色徽章'})[style]
		elseif item.value == 'script-message-to uosc_danmaku toggle-smart-color' then
			item.hint = on_off_hint(published_boolean(mp.get_property_native('user-data/uosc_danmaku/smart-color')))
		elseif item.value == 'script-message-to uosc_danmaku open-color-menu' then
			local white = published_boolean(mp.get_property_native('user-data/uosc_danmaku/force-white'))
			local smart = published_boolean(mp.get_property_native('user-data/uosc_danmaku/smart-color'))
			local percent = mp.get_property_native('user-data/uosc_danmaku/smart-color-percent')
			local valid_percent = type(percent) == 'number' and percent >= 0 and percent <= 100
			item.hint = white == true and '全白'
				or white == false and smart == false and '原生弹幕源'
				or white == false and smart == true and valid_percent
					and (percent == 0 and '原生弹幕源' or (tostring(percent) .. '%')) or nil
		elseif item.value == 'script-message-to auto_fullscreen toggle' then
			item.hint = on_off_hint(published_boolean(mp.get_property_native('user-data/auto-fullscreen/enabled')))
		elseif item.value == 'script-message codex-open-music-mode-menu' then
			local active = published_boolean(mp.get_property_native('user-data/music-mode/active'))
			local label = mp.get_property_native('user-data/music-mode/label')
			item.hint = active == true and type(label) == 'string' and label ~= '' and ('已开启 · ' .. label) or nil
		elseif item.value == 'script-message codex-open-audio-passthrough-menu' then
			local enabled = published_boolean(mp.get_property_native('user-data/audio-passthrough/enabled'))
			local label = mp.get_property_native('user-data/audio-passthrough/label')
			item.hint = enabled == true and type(label) == 'string' and label ~= '' and ('已开启 · ' .. label) or nil
		elseif item.value == 'script-message codex-open-video-enhancement-menu' then
			local superres_mode = mp.get_property_native(
				'user-data/video-enhancement/superres-mode'
			)
			local smooth_mode = mp.get_property_native(
				'user-data/video-enhancement/smooth-mode'
			)
			local modes = {off = true, auto = true, performance = true, quality = true}
			if modes[superres_mode] and modes[smooth_mode] then
				item.hint = on_off_hint(superres_mode ~= 'off' or smooth_mode ~= 'off')
			else item.hint = nil end
		elseif item.value == 'script-message codex-open-dock-animation-menu' then
			local mode = mp.get_property_native('user-data/uosc/dock-animation-mode')
			item.hint = ({smooth = '丝滑 Morph', classic = '经典 Morph'})[mode]
		elseif item.value == 'script-message-to minimize_pause_resume toggle' then
			item.hint = on_off_hint(published_boolean(mp.get_property_native('user-data/minimize-pause-resume/pause-on-minimize')))
		elseif item.value == 'script-message-to minimize_pause_resume toggle-audio-only' then
			item.hint = on_off_hint(published_boolean(mp.get_property_native('user-data/minimize-pause-resume/audio-only')))
		elseif item.value == 'script-message codex-open-subtitle-color-menu' then
			local mode = mp.get_property_native('sub-ass-vsfilter-color-compat')
			item.hint = (mode == 'no' or mode == false) and '原色优先'
				or mode == 'basic' and '标准兼容'
				or mode == 'full' and '完整矩阵'
				or mode == 'force-601' and '强制 BT.601' or nil
		elseif item.value == 'script-message codex-open-image-subs-brightness-menu' then
			local requested = mp.get_property_native('user-data/image-subs-brightness/mode')
			local effective = mp.get_property_native('user-data/image-subs-brightness/effective-mode')
			local mode_hint = requested == 'auto' and (({video = '自动→随视频', sdr = '自动→SDR'})[effective] or '自动')
				or requested == 'video' and '随视频' or requested == 'sdr' and 'SDR' or nil
			item.hint = image_subtitle_summary and mode_hint and (image_subtitle_summary .. ' · ' .. mode_hint) or nil
		elseif item.value == 'script-message-to disc_menu open' then
			if not has_command('discnav') then
				item.hint = '需更新核心'
			else
				local disc_path = tostring(mp.get_property('stream-open-filename') or '')
				local demuxer = tostring(mp.get_property('demuxer') or '')
				local remote = mp.get_property_native('user-data/auto-iso-loader/remote') == true
				local loading = mp.get_property_native('user-data/auto-iso-loader/loading') == true
				local loading_phase = tostring(mp.get_property_native('user-data/auto-iso-loader/loading-phase') or '')
				local menu_active = mp.get_property_native('disc-menu-active') == true
				local bdj_ready = mp.get_property_native('user-data/disc-menu/bdj-runtime-ready') == true
				local is_disc = disc_path:match('^bd://') or disc_path:match('^dvd://')
					or demuxer == 'disc'
				if remote then
					item.hint = '网盘 ISO · 主标题'
				elseif menu_active then
					item.hint = '● 蓝光菜单正在显示 · Esc 返回'
				elseif loading and loading_phase == 'menu-unresponsive' then
					item.hint = '菜单暂未响应 · 点击重试'
				elseif loading then
					item.hint = '正在打开 · 点击查看菜单操作'
				elseif is_disc then
					item.hint = '● 本地原盘 · 可唤出菜单'
				elseif bdj_ready then
					item.hint = '自动进入 · BD-J 已就绪'
				else
					item.hint = 'BD-J 未就绪 · HDMV 可用'
				end
			end
		else
			updated = false
		end
		if updated then finish_custom_state_hint(item, shortcut_hint) end
		if item.items then
			update_menu_state_hints(item.items, image_subtitle_summary, media_loaded)
		end
		index = index + 1
	end
end

local function clone_menu_items(items)
	local copy = {}
	for index, item in ipairs(items or {}) do
		local cloned = table_copy(item)
		if item.items then cloned.items = clone_menu_items(item.items) end
		copy[index] = cloned
	end
	return copy
end

local function apply_managed_shortcut_hints(items, commands)
	if not commands then
		local state = mp.get_property_native('user-data/keybinding-manager/applied')
		if type(state) ~= 'table' or state.version ~= 1 or type(state.commands) ~= 'table' then return end
		commands = state.commands
	end
	for _, item in ipairs(items or {}) do
		local keys = type(item.value) == 'string' and commands[item.value]
		if type(keys) == 'table' then
			local hints = {}
			for _, key in ipairs(keys) do
				if type(key) == 'string' then hints[#hints + 1] = keybind_to_human(key) end
			end
			item.hint = #hints > 0 and table.concat(hints, ', ') or nil
		end
		if item.items then apply_managed_shortcut_hints(item.items, commands) end
	end
end

local function ensure_cache_maintenance_menu(items)
	-- Installed upgrades preserve edited input.conf. Keep this preference
	-- reachable through the existing Tools menu without rewriting user keys.
	if type(mp.get_property_native('user-data/cache-maintenance/enabled')) ~= 'boolean' then return end
	local tools
	for _, item in ipairs(items) do
		if item.title == '工具' and item.items then tools = item; break end
	end
	if not tools then
		tools = {title = '工具', items = {}}
		local insert_at = #items + 1
		for index, item in ipairs(items) do
			if item.title == '最小化' or item.title == '退出程序' then
				insert_at = index; break
			end
		end
		table.insert(items, insert_at, tools)
	end
	local found
	for index = #tools.items, 1, -1 do
		local item = tools.items[index]
		if item.value == cache_maintenance_command or item.value == cache_maintenance_legacy_command then
			if found then table.remove(tools.items, index)
			else item.title = '缓存清理'; item.value = cache_maintenance_command; found = true end
		end
	end
	if found then return end
	local insert_at = 1
	for index, item in ipairs(tools.items) do
		if item.value == 'script-message-to uosc open-config-directory' then insert_at = index + 1; break end
	end
	table.insert(tools.items, insert_at, {title = '缓存清理', value = cache_maintenance_command})
end

local function tune_uperfic_menu_dimensions(items)
	-- Keep the new preference reachable when an installed user retains an
	-- edited input.conf from an earlier release.
	local other
	for _, item in ipairs(items or {}) do
		if (item.title == '其它' or item.title == '其他') and item.items then other = item; break end
	end
	if not other then other = {title = '其它', items = {}}; items[#items + 1] = other end
	local command = 'script-message-to uosc codex-open-top-bar-text-size-menu'
	local title_size_item
	for index, item in ipairs(other.items) do
		if item.value == command then title_size_item = table.remove(other.items, index); break end
	end
	table.insert(other.items, 1, title_size_item or {title = '左上角标题大小', value = command})
	for _, item in ipairs(items or {}) do
		if item.title == '杳知' and item.items then
			item.min_width = 320
			return
		end
	end
end

-- Atmos is an opt-in process mode. Inject its entry only after the dedicated
-- launcher has published a verified capability state, instead of caching a
-- hidden input.conf item before the experimental decoder is ready.
local function inject_atmos_menu(items)
	local atmosphere_mode = mp.get_property_native('user-data/uperfic/atmos-mode') or 'no'
	if atmosphere_mode ~= 'yes' then return end

	local uperfic_menu
	for _, item in ipairs(items or {}) do
		if item.title == '杳知' and item.items then
			uperfic_menu = item
			break
		end
	end
	if not uperfic_menu then return end

	for _, item in ipairs(uperfic_menu.items) do
		if item.value == 'script-message codex-open-atmos-menu' then return end
	end

	local atmosphere_item = {
		title = 'Dolby Atmos 实验模式',
		hint = mp.get_property_native('user-data/uperfic/atmos-status-label')
			or '实验播放器已进入',
		value = 'script-message codex-open-atmos-menu',
	}
	local insert_at = #uperfic_menu.items + 1
	for index, item in ipairs(uperfic_menu.items) do
		if item.value == 'script-message codex-open-audio-passthrough-menu' then
			insert_at = index + 1
			break
		end
	end
	table.insert(uperfic_menu.items, insert_at, atmosphere_item)
	msg.verbose('Injected Atmos experiment entry into the Uperfic menu')
end

-- Content IDs and availability come from the active audio decoder.
-- Build this entry on the cloned menu only; do not cache it across tracks.
local function inject_av3a_contents_menu(items)
	local state = mp.get_property_native('user-data/av3a-playback')
	local contents = mp.get_property_native('user-data/av3a-preselections')
	if type(state) ~= 'table' or state.version ~= 2 or state.available ~= true
		or type(contents) ~= 'table' or contents.menu_available ~= true
		or state.track ~= contents.track or state.file_generation ~= contents.file_generation
		or state.track_generation ~= contents.track_generation then return end
	local selected
	for _, track in ipairs(mp.get_property_native('track-list', {}) or {}) do
		if track.type == 'audio' and track.selected and track['main-selection'] == 0 then
			local codec = tostring(track.codec or ''):lower()
			if codec == 'av3a' or codec == 'avs3a' or codec == 'libarcdav3a' then selected = track.id end
			break
		end
	end
	if selected == nil or selected ~= state.track then return end
	local command = 'script-binding av3a_preselections/open'
	for _, item in ipairs(items or {}) do
		if item.title == '音频' and item.items then
			for _, child in ipairs(item.items) do
				if child.value == command then return end
			end
			table.insert(item.items, 1, {
				title = 'AV3A', value = command,
				hint = state.pending and '切换中…'
					or not contents.available and '等待元数据'
					or state.actual_render == 'native' and '原生模式 · 未应用'
					or yt('%s 个预选', tostring(contents.count)),
			})
			return
		end
	end
end

local function inject_core_output_menu(items)
    local state = mp.get_property_native('user-data/uperfic-core-output')
    if type(state) ~= 'table' or state.version ~= 1 then return end
    for _, item in ipairs(items or {}) do
        if item.title == '音频' and item.items and state.routing then
            table.insert(item.items, 1, {title = '设备声道布局', hint = state.profile,
                value = 'script-message-to uperfic_core_output open-audio'})
        end
    end
end

---@param opts? OpenCommandMenuOptions
local function build_primary_menu_items()
	-- Never decorate the cached command tree or change its command values.
	local items = clone_menu_items(get_menu_items())
	apply_managed_shortcut_hints(items)
	tune_uperfic_menu_dimensions(items)
	ensure_cache_maintenance_menu(items)
	inject_atmos_menu(items)
	inject_core_output_menu(items)
	inject_av3a_contents_menu(items)
	update_menu_state_hints(items)
	get_current_menu_state().apply(items, mp)
	local language_entry = {title = '语言 / Language', icon = 'chevron_right', items = {
		{title = '简体中文', value = 'script-message-to uperfic_language set zh-CN'},
		{title = 'English', value = 'script-message-to uperfic_language set en'},
	}}
	local insert_at = #items + 1
	for index, item in ipairs(items) do
		if item.title == '最小化' or item.title == '退出程序' then insert_at = index; break end
	end
	table.insert(items, insert_at, language_entry)
	return items
end

local primary_state_watch
stop_primary_state_watch = function(menu)
	local watch = primary_state_watch
	if not watch or watch.menu ~= menu then return end
	primary_state_watch = nil
	mp.unobserve_property(watch.changed)
	if watch.timer then watch.timer:kill() end
end

local function watch_primary_menu_state(menu)
	if primary_state_watch then stop_primary_state_watch(primary_state_watch.menu) end
	local watch = {menu = menu}
	primary_state_watch = watch
	watch.changed = function()
		if primary_state_watch ~= watch or menu.is_closing or menu.destroyed
			or Menu:is_open('menu') ~= menu or watch.timer then return end
		-- A one-shot groups related property notifications; there is no timer
		-- while the menu is closed and no periodic playback work.
		watch.timer = mp.add_timeout(0, function()
			watch.timer = nil
			if primary_state_watch ~= watch or menu.is_closing or menu.destroyed
				or Menu:is_open('menu') ~= menu then return end
			menu:update_items(build_primary_menu_items())
		end)
	end
	local properties = {}
	for _, name in ipairs(get_current_menu_state().properties) do properties[name] = true end
	for _, name in ipairs({
		'user-data/uosc/idle-branding', 'user-data/uosc/chapter-display',
		'user-data/uosc/top-bar-text-scale', 'user-data/uosc/dock-animation-mode',
		'user-data/cache-maintenance/enabled', 'user-data/idle-branding-image/mode',
		'user-data/startup-format-logos/enabled', 'user-data/startup-format-logos/style',
		'user-data/uosc_danmaku/smart-color', 'user-data/uosc_danmaku/force-white',
		'user-data/uosc_danmaku/smart-color-percent', 'user-data/auto-fullscreen/enabled',
		'user-data/music-mode/active', 'user-data/music-mode/label',
		'user-data/audio-passthrough/enabled', 'user-data/audio-passthrough/label',
		'user-data/minimize-pause-resume/pause-on-minimize',
		'user-data/minimize-pause-resume/audio-only',
		'user-data/video-enhancement/superres-mode', 'user-data/video-enhancement/smooth-mode',
		'user-data/hdr-mode/output-mode', 'video-params/gamma',
		'user-data/image-subs-brightness/mode',
		'user-data/image-subs-brightness/effective-mode', 'idle-active', 'path', 'track-list',
		'user-data/av3a-playback', 'user-data/av3a-preselections',
		'user-data/uperfic-core-output',
		'user-data/keybinding-manager/applied',
	}) do properties[name] = true end
	for name in pairs(properties) do mp.observe_property(name, 'native', watch.changed) end
end

local last_menu_toggle = 0

function toggle_menu_with_items(opts)
	-- A single physical right-click can reach both uosc's cursor forwarder and
	-- the input.conf binding in some event orders. Ignore the immediate second
	-- toggle so the menu does not open and close in the same click.
	local now = mp.get_time()
	if now - last_menu_toggle < 0.2 then return end
	last_menu_toggle = now
	local existing = Menu:is_open('menu')
	if existing then
		stop_primary_state_watch(existing)
		Menu:close()
	else
		opts = table_assign({item_height = 40, font_scale = 1.12}, opts or {})
		local menu = open_command_menu({
			type = 'menu',
			min_width = 250,
			items = build_primary_menu_items(),
			search_submenus = true,
		}, opts)
		watch_primary_menu_state(menu)
	end
end

---@alias TrackEventRemove {type: 'remove' | 'delete', index: number; value: any;}
---@alias TrackEventReload {type: 'reload', index: number; value: any;}
---@param opts {type: string; title: string; min_width?: number; center_root_when_closed?: boolean; list_prop: string; active_prop?: string; footnote?: string; serializer: fun(list: any, active: any): MenuDataItem[]; actions?: MenuAction[]; actions_place?: 'inside'|'outside'; on_paste: fun(event: MenuEventPaste); on_move?: fun(event: MenuEventMove); on_activate?: fun(event: MenuEventActivate); on_remove?: fun(event: TrackEventRemove); on_delete?: fun(event: TrackEventRemove); on_reload?: fun(event: TrackEventReload); on_key?: fun(event: MenuEventKey, close: fun())}
function create_self_updating_menu_opener(opts)
	return function()
		if Menu:is_open(opts.type) then
			Menu:close()
			return
		end
		local list = mp.get_property_native(opts.list_prop)
		local active = opts.active_prop and mp.get_property_native(opts.active_prop) or nil
		local menu

		local refresh_timer
		local function update()
			if Menu:is_open(opts.type) == menu then
				local items, selected_index, metadata = opts.serializer(list, active)
				menu:update_items(items, selected_index, metadata)
			end
		end
		-- Resolver metadata can arrive after the playlist itself stops changing.
		-- Coalesce related fields so labels and selected quality update together.
		local function handle_extra_prop_change()
			if not refresh_timer then
				refresh_timer = mp.add_timeout(0, function()
					refresh_timer = nil
					update()
				end)
			end
		end

		local ignore_initial_list = true
		local function handle_list_prop_change(name, value)
			if ignore_initial_list then
				ignore_initial_list = false
			else
				list = value
				update()
			end
		end

		local ignore_initial_active = true
		local function handle_active_prop_change(name, value)
			if ignore_initial_active then
				ignore_initial_active = false
			else
				active = value
				update()
			end
		end

		local function cleanup_and_close()
			mp.unobserve_property(handle_list_prop_change)
			mp.unobserve_property(handle_active_prop_change)
			mp.unobserve_property(handle_extra_prop_change)
			if refresh_timer then refresh_timer:kill(); refresh_timer = nil end
			menu:close()
		end

		local initial_items, selected_index, metadata = opts.serializer(list, active)

		---@type MenuAction[]
		local actions = opts.actions or {}
		if opts.on_move then
			actions[#actions + 1] = {
				name = 'move_up',
				icon = 'arrow_upward',
				label = t('Move up') .. ' (ctrl+up/pgup/home)',
				filter_hidden = true,
			}
			actions[#actions + 1] = {
				name = 'move_down',
				icon = 'arrow_downward',
				label = t('Move down') .. ' (ctrl+down/pgdwn/end)',
				filter_hidden = true,
			}
		end
		if opts.on_reload then
			actions[#actions + 1] = {name = 'reload', icon = 'refresh', label = t('Reload') .. ' (f5)'}
		end
		if opts.on_remove or opts.on_delete then
			local label = (opts.on_remove and t('Remove') or t('Delete')) .. ' (del)'
			if opts.on_remove and opts.on_delete then
				label = t('Remove') .. ' (' .. t('%s to delete', 'del, ctrl+del') .. ')'
			end
			actions[#actions + 1] = {name = 'remove', icon = 'delete', label = label}
		end

		function remove_or_delete(index, value, menu_id, modifiers)
			if opts.on_remove and opts.on_delete then
				local method = modifiers == 'ctrl' and 'delete' or 'remove'
				local handler = method == 'delete' and opts.on_delete or opts.on_remove
				if handler then
					handler({type = method, value = value, index = index})
				end
			elseif opts.on_remove or opts.on_delete then
				local method = opts.on_delete and 'delete' or 'remove'
				local handler = opts.on_delete or opts.on_remove
				if handler then
					handler({type = method, value = value, index = index})
				end
			end
		end

		-- Items and active_index are set in the handle_prop_change callback, since adding
		-- a property observer triggers its handler immediately, we just let that initialize the items.
		local menu_data = {
			type = opts.type,
			title = opts.title,
			min_width = opts.min_width,
			center_root_when_closed = opts.center_root_when_closed,
			footnote = opts.footnote,
			items = initial_items,
			item_actions = actions,
			item_actions_place = opts.actions_place,
			selected_index = selected_index,
			on_move = opts.on_move and 'callback' or nil,
			on_paste = opts.on_paste and 'callback' or nil,
		}
		if metadata then table_assign(menu_data, metadata) end
		menu = Menu:open(menu_data, function(event)
			if event.type == 'activate' then
				if (event.action == 'move_up' or event.action == 'move_down') and opts.on_move then
					local to_index = event.index + (event.action == 'move_up' and -1 or 1)
					if to_index >= 1 and to_index <= #menu.current.items then
						local moved = opts.on_move({
							type = 'move',
							from_index = event.index,
							to_index = to_index,
							menu_id = menu.current.id,
						})
						if moved ~= false then
							menu:select_index(to_index)
							if not event.is_pointer then
								menu:scroll_to_index(to_index, nil, true)
							end
						end
					end
				elseif event.action == 'reload' and opts.on_reload then
					opts.on_reload({type = 'reload', index = event.index, value = event.value})
				elseif event.action == 'remove' and (opts.on_remove or opts.on_delete) then
					remove_or_delete(event.index, event.value, event.menu_id, event.modifiers)
				else
					opts.on_activate(event --[[@as MenuEventActivate]])
					if not event.modifiers and not event.action then cleanup_and_close() end
				end
			elseif event.type == 'key' then
				local item = event.selected_item
				if event.id == 'enter' then
					-- We get here when there's no selectable item in menu and user presses enter.
					if menu.current.search_scope == 'playlist' and menu.current.search then return end
					cleanup_and_close()
				elseif event.key == 'f5' and opts.on_reload and item then
					opts.on_reload({type = 'reload', index = item.index, value = item.value})
				elseif event.key == 'del' and (opts.on_remove or opts.on_delete) and item then
					if itable_has({nil, 'ctrl'}, event.modifiers) then
						remove_or_delete(item.index, item.value, event.menu_id, event.modifiers)
					end
				elseif opts.on_key then
					opts.on_key(event --[[@as MenuEventKey]], cleanup_and_close)
				end
			elseif event.type == 'paste' and opts.on_paste then
				opts.on_paste(event --[[@as MenuEventPaste]])
			elseif event.type == 'close' then
				cleanup_and_close()
			elseif event.type == 'move' and opts.on_move then
				opts.on_move(event --[[@as MenuEventMove]])
			elseif event.type == 'remove' and opts.on_move then
			end
		end)

		mp.observe_property(opts.list_prop, 'native', handle_list_prop_change)
		if opts.active_prop then
			mp.observe_property(opts.active_prop, 'native', handle_active_prop_change)
		end
		for _, prop in ipairs(opts.extra_props or {}) do
			mp.observe_property(prop, 'native', handle_extra_prop_change)
		end
	end
end

---@param opts {title: string; type: string; prop: string; enable_prop?: string; secondary?: {prop: string; icon: string; enable_prop?: string}; load_command: string; download_command?: string}
function create_select_tracklist_type_menu_opener(opts)
	local snd = opts.secondary
	local function get_props()
		return tonumber(mp.get_property(opts.prop)), snd and tonumber(mp.get_property(snd.prop)) or nil
	end

	local function escape_codec(str)
		if not str or str == '' then return '' end
	
		local codec_map = {
			mpeg2 = "mpeg2",
			dvvideo = "dv",
			pcm = "pcm",
			pgs = "pgs",
			subrip = "srt",
			vtt = "vtt",
			dvd_sub = "vob",
			dvb_sub = "dvb",
			dvb_tele = "teletext",
			arib = "arib"
		}
	
		for key, value in pairs(codec_map) do
			if str:find(key) then
				return value
			end
		end
	
		return str
	end

	local function codec_label(str)
		str = escape_codec(str or ''):lower()
		if str == '' then return '' end

		local codec_map = {
			aac = 'AAC',
			ac3 = 'AC-3',
			eac3 = 'E-AC-3',
			eac3_atmos = 'E-AC-3 Atmos',
			truehd = 'TrueHD',
			truehd_atmos = 'TrueHD Atmos',
			dts = 'DTS',
			dts_hd = 'DTS-HD',
			dts_hd_ma = 'DTS-HD MA',
			flac = 'FLAC',
			mp3 = 'MP3',
			opus = 'Opus',
			vorbis = 'Vorbis',
			pcm = 'PCM',
			ass = 'ASS',
			ssa = 'SSA',
			srt = 'SRT',
			pgs = 'PGS',
			vob = 'VobSub',
			dvb = 'DVB',
			vtt = 'WebVTT',
		}

		if str:find('truehd') and str:find('atmos') then return codec_map.truehd_atmos end
		if str:find('eac3') and str:find('atmos') then return codec_map.eac3_atmos end
		if str:find('dts') and str:find('ma') then return codec_map.dts_hd_ma end
		if str:find('dts') and str:find('hd') then return codec_map.dts_hd end

		return codec_map[str] or str:upper()
	end

	local function language_label(lang)
		lang = trim(lang or '')
		if lang == '' then return '' end

		local normalized = lang:lower():gsub('_', '-')
		local base = normalized:match('^[^-]+') or normalized
		local language_map = {
			chi = '中文', zho = '中文', zh = '中文',
			['zh-cn'] = '简中', ['zh-hans'] = '简中', cmn = '国语',
			['zh-tw'] = '繁中', ['zh-hant'] = '繁中',
			yue = '粤语', jpn = '日语', ja = '日语',
			eng = '英语', en = '英语', kor = '韩语', ko = '韩语',
			fra = '法语', fre = '法语', fr = '法语',
			spa = '西语', es = '西语', deu = '德语', ger = '德语', de = '德语',
			ita = '意语', it = '意语', rus = '俄语', ru = '俄语',
		}

		return language_map[normalized] or language_map[base] or lang
	end

	local function channel_label(channels)
		if not channels then return '' end
		local text = tostring(channels):lower()
		if text == '' then return '' end
		if text == '1' or text == 'mono' then return 'Mono' end
		if text == '2' or text == 'stereo' then return 'Stereo' end
		if text:match('^%d+%.%d+$') then return text end

		local count = tonumber(text)
		if count == 6 then return '5.1' end
		if count == 8 then return '7.1' end
		if count then return tostring(count) .. 'ch' end

		return text:gsub('^%l', string.upper)
	end

	local function join_values(values, separator)
		local result = {}
		for _, value in ipairs(values) do
			value = trim(value or '')
			if value ~= '' then result[#result + 1] = value end
		end
		return table.concat(result, separator or ' / ')
	end

	local function is_plain_track_title(title, lang)
		title = trim(title or '')
		if title == '' then return true end
		local lower = title:lower()
		local lang_lower = trim(lang or ''):lower()
		return lower:match('^track%s*%d+$') ~= nil
			or lower:match('^轨道%s*%d+$') ~= nil
			or (lang_lower ~= '' and lower == lang_lower)
	end

	local function normalize_compare_text(text)
		return trim(text or ''):lower():gsub('%s+', ''):gsub('[%p%c]', '')
	end

	local function title_contains_label(title, label)
		local normalized_title = normalize_compare_text(title)
		local normalized_label = normalize_compare_text(label)
		return normalized_title ~= ''
			and normalized_label ~= ''
			and normalized_title:find(normalized_label, 1, true) ~= nil
	end

	local function append_title_value(values, title, value)
		value = trim(value or '')
		if value ~= '' and not title_contains_label(title, value) then values[#values + 1] = value end
	end

	local function title_implies_language(title, language)
		local normalized_title = normalize_compare_text(title)
		if normalized_title == '' then return false end

		if language == '中文' or language == '简中' or language == '繁中' or language == '国语' or language == '粤语' then
			return normalized_title:find('中文', 1, true) ~= nil
				or normalized_title:find('简', 1, true) ~= nil
				or normalized_title:find('繁', 1, true) ~= nil
				or normalized_title:find('中英', 1, true) ~= nil
				or normalized_title:find('国配', 1, true) ~= nil
				or normalized_title:find('国语', 1, true) ~= nil
				or normalized_title:find('粤配', 1, true) ~= nil
				or normalized_title:find('粤语', 1, true) ~= nil
		end

		if language == '英语' then
			return normalized_title:find('英文', 1, true) ~= nil
				or normalized_title:find('英语', 1, true) ~= nil
				or normalized_title:find('英字', 1, true) ~= nil
		end

		return title_contains_label(title, language)
	end

	local function serialize_tracklist(tracklist)
		local items = {}

		if opts.load_command then
			items[#items + 1] = {
				title = t('Load'),
				bold = true,
				italic = false,
				hint = t('open file'),
				value = '{load}',
				actions = opts.download_command
					and {{name = 'download', icon = 'language', label = t('Search online')}}
					or nil,
			}
		end
		if #items > 0 then
			items[#items].separator = true
		end

		local track_prop_index, snd_prop_index = get_props()
		local filename = mp.get_property_native('filename/no-ext')
		local escaped_filename = filename and regexp_escape(filename)
		local first_item_index = #items + 1
		local active_index = nil
		local disabled_item = nil
		local track_actions = nil
		local track_external_actions = {}

		if snd then
			local action = {
				name = 'as_secondary', icon = snd.icon, label = t('Use as secondary') .. ' (shift+enter/click)',
			}
			track_actions = {action}
			table.insert(track_external_actions, action)
		end
		table.insert(track_external_actions, {name = 'reload', icon = 'refresh', label = t('Reload') .. ' (f5)'})
		table.insert(track_external_actions, {name = 'remove', icon = 'delete', label = t('Remove') .. ' (del)'})

		for _, track in ipairs(tracklist) do
			-- The native high-refresh renderer owns this technical ASS track.
			-- It is controlled from the danmaku menu, not as a movie subtitle.
			local danmaku_track = opts.type == 'sub' and track.type == 'sub'
				and track.external and track.title == 'uosc_danmaku'
			if track.type == opts.type and not danmaku_track then
				local track_selected = track.selected and track.id == track_prop_index
				local snd_selected = snd and track.id == snd_prop_index

				local language = language_label(track.lang)
				local codec = codec_label(track.codec)
				local channels = channel_label(track['audio-channels'] or track['demux-channel-count'])
				local title = not is_plain_track_title(track.title, track.lang) and trim(track.title or '') or ''
				local title_values = {}
				local hint_values = {}

				if track.external then
					local extension = track.title and track.title:match('%.([^%.]+)$')
					if track.title and escaped_filename and extension then
						track.title = trim(track.title:gsub(escaped_filename .. '%.?', ''):gsub('%.?([^%.]+)$', ''))
						title = not is_plain_track_title(track.title, track.lang) and trim(track.title or '') or ''
					end
				end

				if title ~= '' then title_values[#title_values + 1] = title end
				if language ~= '' and not title_implies_language(title, language) then
					title_values[#title_values + 1] = yt(language)
				end

				if opts.type == 'audio' then
					append_title_value(title_values, title, channels)
					append_title_value(title_values, title, codec)
					if track.default then hint_values[#hint_values + 1] = t('default') end
					if track.external then hint_values[#hint_values + 1] = t('external') end
					if track['demux-samplerate'] then hint_values[#hint_values + 1] = string.format('%.3g kHz', track['demux-samplerate'] / 1000) end
					if track['demux-bitrate'] then hint_values[#hint_values + 1] = string.format('%.0f kbps', track['demux-bitrate'] / 1000) end
				else
					append_title_value(title_values, title, codec)
					if track.forced then title_values[#title_values + 1] = t('forced') end
					if track.default then title_values[#title_values + 1] = t('default') end
					if track.external then hint_values[#hint_values + 1] = t('external') end
					if track['demux-h'] then
						hint_values[#hint_values + 1] = track['demux-w']
							and (track['demux-w'] .. 'x' .. track['demux-h'])
							or (track['demux-h'] .. 'p')
					end
					if track['demux-fps'] then hint_values[#hint_values + 1] = string.format('%.5g fps', track['demux-fps']) end
				end

				local display_title = join_values(title_values)
				if display_title == '' then display_title = t('Track %s', track.id) end
				table.insert(hint_values, 1, '#' .. tostring(track.id))

				items[#items + 1] = {
					title = display_title,
					hint = join_values(hint_values, ', '),
					value = track.id,
					active = track_selected or snd_selected,
					italic = snd_selected,
					icon = snd and snd_selected and snd.icon or nil,
					actions = track.external and track_external_actions or track_actions,
				}

				if track_selected then
					if disabled_item then disabled_item.active = false end
					active_index = #items
				end
			end
		end

        if opts.type == 'sub' then
            local status = mp.get_property_native('user-data/online-media/subtitle-status')
            local reasons = {none='平台未提供字幕', login_required='字幕需要登录，请检查B站账号',
                restricted='平台暂时限制字幕访问', network_error='字幕连接失败，请稍后重试',
                unavailable='暂时无法获取字幕', partial='部分字幕未能获取',
                storage_error='字幕临时文件无法写入', attach_error='字幕暂时无法加载',
                account_error='登录文件无法读取，请重新登录', loading='正在重新获取字幕…'}
            if reasons[status] then
                local retry = mp.get_property_bool('user-data/online-media/subtitle-can-retry', false)
                items[#items+1] = {title=yt(status=='loading' and '正在重新获取字幕…' or '重新获取B站字幕'),
                    hint=yt(reasons[status]), value='{bilibili-subtitles-retry}', selectable=retry,
                    muted=not retry, separator=true}
            end
        end
		return items, active_index or first_item_index
	end

	local function reload(id)
        if id == '{bilibili-subtitles-retry}' then mp.commandv('script-message-to', 'online_media', 'online-media-retry-subtitles'); return end
		if type(id)=='number' then mp.commandv(opts.type .. '-reload', id) end
	end
	local function remove(id)
		if type(id)=='number' then mp.commandv(opts.type .. '-remove', id) end
	end

	---@param event MenuEventActivate
	local function handle_activate(event)
        if event.value == '{bilibili-subtitles-retry}' then
            mp.commandv('script-message-to', 'online_media', 'online-media-retry-subtitles')
		elseif event.value == '{load}' then
			mp.command(event.action == 'download' and opts.download_command or opts.load_command)
		else
			if snd and (event.action == 'as_secondary' or event.modifiers == 'shift') then
				local _, snd_track_index = get_props()
				mp.commandv('set', snd.prop, event.value == snd_track_index and 'no' or event.value)
				if snd.enable_prop then
					mp.commandv('set', snd.enable_prop, 'yes')
				end
			elseif event.action == 'reload' then
				reload(event.value)
			elseif event.action == 'remove' then
				remove(event.value)
			elseif not event.modifiers or event.modifiers == 'alt' then
				mp.commandv('set', opts.prop, event.value == get_props() and 'no' or event.value)
				if opts.enable_prop then
					mp.commandv('set', opts.enable_prop, 'yes')
				end
			end
		end
	end

	---@param event MenuEventKey
	local function handle_key(event)
		if event.selected_item then
			if event.id == 'f5' then
				reload(event.selected_item.value)
			elseif event.id == 'del' then
				remove(event.selected_item.value)
			end
		end
	end

	return create_self_updating_menu_opener({
		title = opts.title,
		min_width = 520,
		footnote = t('Toggle to disable.') .. ' ' .. t('Paste path or url to add.'),
		type = opts.type,
		list_prop = 'track-list',
		serializer = serialize_tracklist,
        extra_props = opts.type=='sub' and {'user-data/online-media/subtitle-status', 'user-data/online-media/subtitle-can-retry'} or nil,
		on_activate = handle_activate,
		on_key = handle_key,
		actions_place = 'outside',
		on_paste = function(event) load_track(opts.type, event.value) end,
	})
end

---@alias NavigationMenuOptions {type: string, title?: string, allowed_types?: string[], file_actions?: MenuAction[], directory_actions?: MenuAction[], active_path?: string, selected_path?: string; allow_url_input?: boolean; on_close?: fun()}

-- Sort state management
local sort_state_file = mp.command_native({'expand-path', '~~/state/uosc_sort_state'})
local sort_mode = 1

do
	local f = io.open(sort_state_file, 'r')
	if f then
		local saved = tonumber(f:read('*l'))
		f:close()
		if saved and saved >= 1 and saved <= 4 then sort_mode = saved end
	end
end

local function save_sort_mode()
	local f = io.open(sort_state_file, 'w')
	if f then f:write(tostring(sort_mode)); f:close() end
end

local function uosc_sort_items(files, directories, path)
	local function sort_reverse(arr)
		local i, j = 1, #arr
		while i < j do arr[i], arr[j] = arr[j], arr[i]; i, j = i + 1, j - 1 end
	end

	if sort_mode <= 2 then
		sort_strings(directories)
		sort_strings(files)
		if sort_mode == 2 then sort_reverse(directories); sort_reverse(files) end
	else
		local cache = {}
		local function get_mtime(item)
			if cache[item] then return cache[item] end
			local info = utils.file_info(join_path(path, item))
			local mtime = info and info.mtime or 0
			cache[item] = mtime
			return mtime
		end
		local function date_sort(arr, desc)
			table.sort(arr, function(a, b)
				local at, bt = get_mtime(a), get_mtime(b)
				if at == bt then return a:lower() < b:lower() end
				if desc then return at > bt else return at < bt end
			end)
		end
		local desc = sort_mode == 4
		date_sort(directories, desc)
		date_sort(files, desc)
	end
end

-- Opens a file navigation menu with items inside `directory_path`.
---@param directory_path string
---@param handle_activate fun(event: MenuEventActivate)
---@param opts NavigationMenuOptions
function open_file_navigation_menu(directory_path, handle_activate, opts)
	local url_list = dofile(mp.command_native({
		'expand-path', '~~/script-modules/url-list.lua',
	}))
	local srt = dofile(mp.command_native({
		'expand-path', '~~/script-modules/uperfic-iptv-srt.lua',
	}))
	if directory_path == '{drives}' then
		if state.platform ~= 'windows' then directory_path = '/' end
	else
		directory_path = normalize_path(mp.command_native({'expand-path', directory_path}))
	end

	opts = opts or {}
	---@type string|nil
	local current_directory = nil
	---@type Menu
	local menu
	---@type string | nil
	local back_path
	local url_input_active = false

	local function create_url_input_item()
		return {
			title = yt('打开视频 / 直播链接'),
			hint = yt('B站 · 直播 · HTTP(S) / SRT / RTMP(S)'),
			value = '__open_url__',
			separator = true,
		}
	end

	---@param path string Can be path to a directory, or special string `'{drives}'` to get windows drives items.
	---@param selected_path? string Marks item with this path as active.
	---@return MenuStackChild[] menu_items
	---@return number selected_index
	---@return string|nil error
	local function serialize_items(path, selected_path)
		if path == '{drives}' then
			local process = mp.command_native({
				name = 'subprocess',
				capture_stdout = true,
				playback_only = false,
				args = {'fsutil', 'fsinfo', 'drives'},
			})
			local items, selected_index = {}, 1
			if opts.allow_url_input then items[#items + 1] = create_url_input_item() end

			if process.status == 0 then
				for drive in process.stdout:gmatch('(%a:)\\') do
					if drive then
						local drive_path = normalize_path(drive)
						items[#items + 1] = {
							title = drive, hint = t('drive'), value = drive_path, active = opts.active_path == drive_path,
						}
						if selected_path == drive_path then selected_index = #items end
					end
				end
			else
				return {}, 1, 'Couldn\'t open drives. Error: ' .. utils.to_string(process.stderr)
			end
			return items, selected_index
		end

		local serialized = serialize_path(path)
		if not serialized then
			return {}, 0, 'Couldn\'t serialize path "' .. path .. '.'
		end
		local files, directories, error = read_directory(serialized.path, {
			types = opts.allowed_types,
			hidden = options.show_hidden_files,
		})
		if error then
			return {}, 1, error
		end
		local is_root = not serialized.dirname

		if not files or not directories then return {}, 0 end

		uosc_sort_items(files, directories, path)

		-- Pre-populate items with parent directory selector if not at root
		-- Each item value is a serialized path table it points to.
		local items = {}
		if opts.allow_url_input then items[#items + 1] = create_url_input_item() end

		-- Sort mode selector (compact)
		local sort_labels = {yt('名称 ↑'), yt('名称 ↓'), yt('日期 ↑'), yt('日期 ↓')}
		items[#items + 1] = {
			title = yt('排序: ') .. sort_labels[sort_mode],
			hint = yt('点击切换排序方式'),
			value = '__sort__' .. (sort_mode % 4 + 1),
			keep_open = true,
		}
		if is_root then
			if state.platform == 'windows' then
				items[#items + 1] = {title = '..', hint = t('Drives'), value = '{drives}', separator = true, is_to_parent = true}
			end
		else
			items[#items + 1] = {title = '..', hint = t('parent dir'), value = serialized.dirname, separator = true, is_to_parent = true}
		end

		back_path = items[#items] and items[#items].value
		local selected_index = #items + 1

		for _, dir in ipairs(directories) do
			items[#items + 1] = {
				title = dir,
				value = join_path(path, dir),
				bold = true,
				actions = opts
					.directory_actions,
			}
		end

		for _, file in ipairs(files) do
			items[#items + 1] = {title = file, value = join_path(path, file), actions = opts.file_actions}
		end

		for index, item in ipairs(items) do
			if not item.is_to_parent then
				if opts.active_path == item.value then
					item.active = true
					if not selected_path then selected_index = index end
				end

				if selected_path == item.value then selected_index = index end
			end
		end

		return items, selected_index
	end

	local menu_data = {
		type = opts.type,
		title = opts.title or '',
		footnote = t('%s to go up in tree.', 'alt+up') .. yt(' 支持 B站、抖音、斗鱼、虎牙及 HTTP(S) / SRT / RTMP(S) 媒体直链。'),
		items = {},
		on_paste = 'callback',
	}

	---@param path string
	local function open_directory(path)
		local returning_from_url_input = url_input_active
		url_input_active = false
		if returning_from_url_input and menu and menu.current.search then menu:search_cancel() end
		local items, selected_index, error = serialize_items(path, current_directory)
		if error then
			msg.error(error)
			items = {{title = t('Something went wrong. See console for errors.'), selectable = false, muted = true}}
		end

		local title = opts.title
		if not title then
			if path == '{drives}' then
				title = t('Drives')
			else
				local serialized = serialize_path(path)
				title = serialized and serialized.basename or '??'
			end
		end

		current_directory = path
		menu_data.title = title
		menu_data.items = items
		menu:search_cancel()
		menu:update(menu_data)
		menu:select_index(selected_index)
		menu:scroll_to_index(selected_index, nil, true)
	end

	local function open_url_input()
		url_input_active = true
		menu:update({
			type = opts.type,
			title = yt('粘贴或输入视频 / 直播链接'),
			search_style = 'palette',
			search_debounce = 'submit',
			on_search = 'callback',
			on_search_action = 'callback',
			search_action = {
				name = 'paste_url',
				icon = 'content_paste',
				label = yt('粘贴剪贴板并播放'),
			},
			search_focus_indicator = false,
			search_cursor_blink = true,
			search_icon_margin = 5,
			search_placeholder_left_align = true,
			content_padding_bottom = 5,
			back_on_escape = true,
			footnote = yt('支持 B站视频/直播、抖音/斗鱼/虎牙直播及 HTTP(S) / SRT / RTMP(S) 直链；一行一个；Esc 返回'),
			items = {
				{
					title = yt('视频 / 直播链接 · HTTP(S) / SRT / RTMP(S) · Enter 打开'),
					value = '__url_input_help__',
					selectable = false,
					muted = true,
					opacity = 0.64,
					align = 'center',
					hide_separator = true,
				},
			},
		})
	end

	local function close()
		menu:close()
		if opts.on_close then opts.on_close() end
	end

	local function submit_url_text(text)
		local urls, parse_error = url_list.parse(text, {parse_srt = srt.parse, allow_rtmp = true, t = yt})
		if not urls then
			mp.commandv('show-text', parse_error, 4000)
			return false
		end
		handle_activate({type = 'activate', value = urls[1], urls = urls, action = 'open_url_list'})
		return true
	end

	---@param event MenuEventActivate
	---@param only_if_dir? boolean Activate item only if it's a directory.
	local function activate(event, only_if_dir)
		local path = event.value
		local is_sort = path:match('^__sort__')
		local is_drives = path == '{drives}'
		local is_url_input = path == '__open_url__'
		local is_paste_url = path == '__paste_url__'

		if is_url_input then
			open_url_input()
			return
		end

		if is_paste_url then
			local text = trim(get_clipboard() or '')
			if text == '' then
				mp.commandv('show-text', yt('剪贴板中没有可用的视频链接'), 3000)
			else
				submit_url_text(text)
			end
			return
		end

		if is_sort then
			sort_mode = tonumber(path:match('^__sort__(%d)')) or sort_mode
			save_sort_mode()
			open_directory(current_directory)
			return
		end

		if is_drives then
			open_directory(path)
			return
		end

		local info, error = utils.file_info(path)

		if not info then
			msg.error('Can\'t retrieve path info for "' .. path .. '". Error: ' .. (error or ''))
			return
		end

		if info.is_dir and not event.modifiers and not event.action then
			open_directory(path)
		elseif not only_if_dir then
			handle_activate(event)
		end
	end

	menu = Menu:open(menu_data, function(event)
		if event.type == 'activate' then
			activate(event --[[@as MenuEventActivate]])
		elseif event.type == 'search_action' and url_input_active and event.action == 'paste_url' then
			activate({type = 'activate', value = '__paste_url__'})
		elseif event.type == 'back' then
			if url_input_active then
				open_directory(current_directory)
			elseif back_path then
				open_directory(back_path)
			end
		elseif event.type == 'key' and itable_has({'alt+up', 'left'}, event.id) then
			if back_path then open_directory(back_path) end
		elseif event.type == 'paste' then
			local pasted = trim(event.value or '')
			local lower = pasted:lower()
			if url_input_active or lower:match('^https?://') or lower:match('^srt://') or lower:match('^rtmps?://') or pasted:find('[\r\n]') then
				submit_url_text(pasted)
			else
				handle_activate({type = 'activate', value = pasted})
			end
		elseif event.type == 'search' and url_input_active then
			local text = trim(event.query or '')
			if text ~= '' then submit_url_text(text) end
		elseif event.type == 'key' then
			if event.id == 'right' then
				local selected_item = event.selected_item
				if selected_item then
					activate(table_assign({}, selected_item, {type = 'activate'}), true)
				end
			elseif event.id == 'ctrl+c' and event.selected_item then
				set_clipboard(event.selected_item.value)
			end
		elseif event.type == 'close' then
			close()
		end
	end)

	open_directory(directory_path)

	return menu
end

-- On demand menu items loading
do
	---@type {key: string; cmd: string; comment: string; is_menu_item: boolean}[]|nil
	local all_user_bindings = nil
	---@type MenuStackItem[]|nil
	local menu_items = nil
	local executable_availability = {}

	local function is_uosc_menu_comment(v) return v:match('^!') or v:match('^menu:') end

	local function is_executable_available(executable)
		if executable_availability[executable] ~= nil then
			return executable_availability[executable]
		end

		local is_windows = package.config:sub(1, 1) == '\\'
		local candidates = {executable}
		if is_windows and not executable:lower():match('%.exe$') then
			candidates[#candidates + 1] = executable .. '.exe'
		end

		local function candidate_exists(path)
			local meta = utils.file_info(path)
			return meta and meta.is_file
		end

		local available = false
		for _, candidate in ipairs(candidates) do
			if candidate_exists(candidate) then
				available = true
				break
			end
		end

		if not available then
			local executable_path = mp.get_property_native('executable-path')
			local executable_dir = executable_path and select(1, utils.split_path(executable_path)) or nil
			if executable_dir and executable_dir ~= '' then
				for _, candidate in ipairs(candidates) do
					if candidate_exists(utils.join_path(executable_dir, candidate)) then
						available = true
						break
					end
				end
			end
		end

		if not available then
			local path_separator = is_windows and ';' or ':'
			for directory in (os.getenv('PATH') or ''):gmatch('[^' .. path_separator .. ']+') do
				directory = directory:gsub('^"', ''):gsub('"$', '')
				for _, candidate in ipairs(candidates) do
					if candidate_exists(utils.join_path(directory, candidate)) then
						available = true
						break
					end
				end
				if available then break end
			end
		end

		executable_availability[executable] = available
		return executable_availability[executable]
	end

	local function menu_requirements_met(comments)
		for _, comment in ipairs(comments) do
			local normalized = trim(comment)
			local executable = normalized:match('^requires:%s*(%S+)%s*$')
			if executable and not is_executable_available(executable) then return false end

			local alternatives = normalized:match('^requires%-any:%s*(.-)%s*$')
			if alternatives then
				local available = false
				for candidate in alternatives:gmatch('[^,%s]+') do
					if is_executable_available(candidate) then
						available = true
						break
					end
				end
				if not available then return false end
			end
		end
		return true
	end

	-- Returns all relevant bindings from `input.conf`, even if they are overwritten
	-- (same key bound to something else later) or have no keys (uosc menu items).
	function get_all_user_bindings()
		if all_user_bindings then return all_user_bindings end
		all_user_bindings = {}

		local input_conf_property = mp.get_property_native('input-conf')
		local input_conf_iterator
		if input_conf_property:sub(1, 9) == 'memory://' then
			-- mpv.net v7
			local input_conf_lines = split(input_conf_property:sub(10), '\n')
			local i = 0
			input_conf_iterator = function()
				i = i + 1
				return input_conf_lines[i]
			end
		else
			local input_conf = input_conf_property == '' and '~~/input.conf' or input_conf_property
			local input_conf_path = mp.command_native({'expand-path', input_conf})
			local input_conf_meta, meta_error = utils.file_info(input_conf_path)

			-- File doesn't exist
			if not input_conf_meta or not input_conf_meta.is_file then
				menu_items = create_default_menu_items()
				return menu_items, all_user_bindings
			end

			input_conf_iterator = io.lines(input_conf_path)
		end

		for line in input_conf_iterator do
			local key, command, comment = string.match(line, '%s*([%S]+)%s+([^#]*)%s*(.-)%s*$')
			local is_commented_out = key and key:sub(1, 1) == '#'

			if comment and #comment > 0 then comment = comment:sub(2) end
			if command then command = trim(command) end

			local is_menu_item = comment and is_uosc_menu_comment(comment)

			if key
				-- Filter out stuff like `#F2`, which is clearly intended to be disabled
				and not (is_commented_out and #key > 1)
				-- Filter out comments that are not uosc menu items
				and (not is_commented_out or is_menu_item) then
				all_user_bindings[#all_user_bindings + 1] = {
					key = key,
					cmd = command,
					comment = comment or '',
					is_menu_item = is_menu_item,
				}
			end
		end

		return all_user_bindings
	end

	function get_menu_items()
		if menu_items then return menu_items end

		local all_user_bindings = get_all_user_bindings()
		local main_menu = {items = {}, items_by_command = {}}
		local by_id = {}

		for _, bind in ipairs(all_user_bindings) do
			local key, command, comment = bind.key, bind.cmd, bind.comment
			local title = ''

			if comment then
				local comments = split(comment, '#')
				if menu_requirements_met(comments) then
					local titles = itable_filter(comments, is_uosc_menu_comment)
					if titles and #titles > 0 then
						title = trim(titles[1]:match('^!%s*(.*)') or titles[1]:match('^menu:%s*(.*)') or '')
					end
				end
			end

			if title ~= '' then
				local is_dummy = key:sub(1, 1) == '#'
				local submenu_id = ''
				local target_menu = main_menu
				local title_parts = split(title or '', ' *> *')

				for index, title_part in ipairs(#title_parts > 0 and title_parts or {''}) do
					title_part = trim(title_part)
					if index < #title_parts then
						submenu_id = submenu_id .. title_part

						if not by_id[submenu_id] then
							local items = {}
							by_id[submenu_id] = {items = items, items_by_command = {}}
							target_menu.items[#target_menu.items + 1] = {title = title_part, items = items}
						end

						target_menu = by_id[submenu_id]
					else
						-- If command is already in menu, just append the key to it
						if key ~= '#' and command ~= '' and target_menu.items_by_command[command] then
							local hint = target_menu.items_by_command[command].hint
							local key_human = keybind_to_human(key)
							target_menu.items_by_command[command].hint = hint and hint .. ', ' .. key_human or key_human
						else
							-- Separator
							if title_part:sub(1, 3) == '---' then
								local last_item = target_menu.items[#target_menu.items]
								if last_item then last_item.separator = true end
							elseif command ~= 'ignore' then
								local item = {
									title = title_part,
									hint = not is_dummy and keybind_to_human(key) or nil,
									value = command,
								}
								if command == '' then
									item.selectable = false
									item.muted = true
									item.italic = true
								else
									target_menu.items_by_command[command] = item
								end
								target_menu.items[#target_menu.items + 1] = item
							end
						end
					end
				end
			end
		end

		menu_items = #main_menu.items > 0 and main_menu.items or create_default_menu_items()
		return menu_items
	end
end

-- Adapted from `stats.lua`
function get_keybinds_items()
	local items = {}
	-- uosc and mpv-menu-plugin binds with no keys
	local no_key_menu_binds = itable_filter(
		get_all_user_bindings(),
		function(b) return b.is_menu_item and b.cmd and b.cmd ~= '' and (b.key == '#' or b.key == '_') end
	)
	local binds_dump = itable_join(find_active_keybindings(), no_key_menu_binds)
	local ids = {}

	-- Convert to menu items
	for _, bind in pairs(binds_dump) do
		local id = bind.key .. '<>' .. bind.cmd
		if not ids[id] then
			ids[id] = true
			items[#items + 1] = {title = bind.cmd, hint = keybind_to_human(bind.key) or bind.key, value = bind.cmd}
		end
	end

	-- Sort
	table.sort(items, function(a, b) return a.title < b.title end)

	return #items > 0 and items or {
		{
			title = t('%s are empty', '`input-bindings`'),
			selectable = false,
			align = 'center',
			italic = true,
			muted = true,
		},
	}
end

function open_stream_quality_menu()
	if Menu:is_open('stream-quality') then
		Menu:close()
		return
	end

	local ytdl_format = mp.get_property_native('ytdl-format')
	local items = {}
	---@type Menu
	local menu

	for _, height in ipairs(config.stream_quality_options) do
		local format = 'bestvideo[height<=?' .. height .. ']+bestaudio/best[height<=?' .. height .. ']'
		items[#items + 1] = {title = height .. 'p', value = format, active = format == ytdl_format}
	end

	menu = Menu:open({type = 'stream-quality', title = t('Stream quality'), items = items}, function(event)
		if event.type == 'activate' then
			mp.set_property('ytdl-format', event.value)

			-- Reload the video to apply new format
			-- This is taken from https://github.com/jgreco/mpv-youtube-quality
			-- which is in turn taken from https://github.com/4e6/mpv-reload/
			local duration = mp.get_property_native('duration')
			local time_pos = mp.get_property('time-pos')

			mp.command('playlist-play-index current')

			-- Tries to determine live stream vs. pre-recorded VOD. VOD has non-zero
			-- duration property. When reloading VOD, to keep the current time position
			-- we should provide offset from the start. Stream doesn't have fixed start.
			-- Decent choice would be to reload stream from it's current 'live' position.
			-- That's the reason we don't pass the offset when reloading streams.
			if duration and duration > 0 then
				local function seeker()
					mp.commandv('seek', time_pos, 'absolute')
					mp.unregister_event(seeker)
				end
				mp.register_event('file-loaded', seeker)
			end

			if not event.alt then menu:close() end
		end
	end)
end

function open_open_file_menu()
	if Menu:is_open('open-file') then
		Menu:close()
		return
	end

	---@type Menu | nil
	local menu
	local directory
	local active_file

	if state.path == nil or is_protocol(state.path) then
		directory = options.default_directory
		active_file = nil
	else
		local serialized = serialize_path(state.path)
		if serialized then
			directory = serialized.dirname
			active_file = serialized.path
		end
	end

	if not directory then
		msg.error('Couldn\'t serialize path "' .. state.path .. '".')
		return
	end

	-- Update active file in directory navigation menu
	local function handle_file_loaded()
		if menu and menu:is_alive() then
			menu:activate_one_value(normalize_path(mp.get_property_native('path')))
		end
	end

	menu = open_file_navigation_menu(
		directory,
		function(event)
			if not menu then return end
			if event.action == 'open_url_list' and type(event.urls) == 'table' then
				for index, url in ipairs(event.urls) do
					mp.commandv('loadfile', url, index == 1 and 'replace' or 'append')
				end
				mp.commandv('show-text', yt('已导入 %d 条视频链接', #event.urls), 3000)
				menu:close()
				return
			end
			local command = event.action == 'open_url'
				and 'loadfile'
				or has_any_extension(event.value, config.types.playlist) and 'loadlist' or 'loadfile'
			if event.modifiers == 'shift' or event.action == 'add_to_playlist' then
				mp.commandv(command, event.value, 'append')
				local serialized = serialize_path(event.value)
				local filename = serialized and serialized.basename or event.value
				mp.commandv('show-text', t('Added to playlist') .. ': ' .. filename, 3000)
			elseif itable_has({nil, 'ctrl', 'alt', 'alt+ctrl'}, event.modifiers)
				and itable_has({nil, 'force_open', 'open_url'}, event.action) then
				mp.commandv(command, event.value)
				if not event.alt then menu:close() end
			end
		end,
		{
			type = 'open-file',
			allowed_types = config.types.media,
			allow_url_input = true,
			active_path = active_file,
			directory_actions = {
				{name = 'add_to_playlist', icon = 'playlist_add', label = t('Add to playlist') .. ' (shift+enter/click)'},
				{name = 'force_open', icon = 'play_circle_outline', label = t('Open in mpv') .. ' (ctrl+enter/click)'},
			},
			file_actions = {
				{name = 'add_to_playlist', icon = 'playlist_add', label = t('Add to playlist') .. ' (shift+enter/click)'},
			},
			keep_open = true,
			on_close = function() mp.unregister_event(handle_file_loaded) end,
		}
	)
	if menu then mp.register_event('file-loaded', handle_file_loaded) end
end

---@param opts {prop: 'sub'|'audio'|'video'; title: string; loaded_message: string; allowed_types: string[]}
function create_track_loader_menu_opener(opts)
	local menu_type = 'load-' .. opts.prop
	return function()
		if Menu:is_open(menu_type) then
			Menu:close()
			return
		end

		---@type Menu
		local menu
		local path = state.path
		if path then
			if is_protocol(path) then
				path = false
			else
				local serialized_path = serialize_path(path)
				path = serialized_path ~= nil and serialized_path.dirname or false
			end
		end
		if not path then
			path = options.default_directory
		end

		local function handle_activate(event)
			load_track(opts.prop, event.value)
			local serialized = serialize_path(event.value)
			local filename = serialized and serialized.basename or event.value
			mp.commandv('show-text', opts.loaded_message .. ': ' .. filename, 3000)
			if not event.alt then menu:close() end
		end

		menu = open_file_navigation_menu(path, handle_activate, {
			type = menu_type, title = opts.title, allowed_types = opts.allowed_types,
		})
	end
end

function open_subtitle_downloader()
	local menu_type = 'download-subtitles'
	---@type Menu
	local menu

	if Menu:is_open(menu_type) then
		Menu:close()
		return
	end

	local search_suggestion, destination_directory = '', nil

	if state.path then
		if is_protocol(state.path) then
			local title = mp.get_property_native('title')
			if title and not is_protocol(title) then search_suggestion = title end
		else
			local serialized_path = serialize_path(state.path)
			if serialized_path then
				search_suggestion = serialized_path.filename
				destination_directory = serialized_path.dirname
			end
		end
	end

	local force_destination = options.subtitles_directory:sub(1, 1) == '!'
	if force_destination or not destination_directory then
		local subtitles_directory = options.subtitles_directory:sub(force_destination and 2 or 1)
		destination_directory = mp.command_native({'expand-path', subtitles_directory})
	end

	local handle_download, handle_search
	local url = 'https://api.opensubtitles.com/api/v1'

	-- Checks if there an error, or data is invalid. If true, reports the error,
	-- updates menu to inform about it, and returns true.
	---@param error string|nil
	---@param data any
	---@param check_is_valid? fun(data: any):boolean
	---@return boolean abort Whether the further response handling should be aborted.
	local function should_abort(error, data, check_is_valid)
		if error or not data or (not check_is_valid or not check_is_valid(data)) then
			menu:update_items({
				{
					title = t('Something went wrong.'),
					align = 'center',
					muted = true,
					italic = true,
					selectable = false,
				},
				{
					title = t('See console for details.'),
					align = 'center',
					muted = true,
					italic = true,
					selectable = false,
				},
			})
			msg.error(error or ('Invalid response: ' .. (utils.format_json(data) or tostring(data))))
			return true
		end
		return false
	end

	---@param data {kind: 'file', id: number}|{kind: 'page', query: string, page: number}
	handle_download = function(data)
		if data.kind == 'page' then
			handle_search(data.query, data.page)
			return
		end

		menu = Menu:open({
			type = menu_type .. '-result',
			search_style = 'disabled',
			items = {{icon = 'spinner', align = 'center', selectable = false, muted = true}},
		}, function(event)
			if event.type == 'key' and event.key == 'enter' then
				menu:close()
			end
		end)

		local download_url = url .. '/download'

		local headers = {
			['Accept'] =  'application/json',
 			['Api-Key'] = config.open_subtitles_api_key,
			['Content-Type'] = 'application/json',
			['User-Agent'] = config.open_subtitles_agent,

 		}

		local body = {
			file_id = data.id
		}

		http_request_async('POST', download_url, headers, body, function(error, data)
			if not menu:is_alive() then return end
			if data and data.link then
				local file_path = utils.join_path(destination_directory, data.file_name)
				local arg = {
					'curl',
					'-sL',
					'--user-agent', config.open_subtitles_agent,
					'-o', file_path,
					data.link
				}

				mp.command_native({
					name = 'subprocess',
					capture_stdout = true,
					capture_stderr = true,
					playback_only = false,
					args = arg
				})
			end

			local function check_is_valid(data)
				local path = data and utils.join_path(destination_directory, data.file_name) or nil
				local meta = path and utils.file_info(path) or nil
				return meta and meta.is_file
			end
			if should_abort(error, data, check_is_valid) then return end

			load_track('sub', utils.join_path(destination_directory, data.file_name))

			menu:update_items({
				{
					title = t('Subtitles loaded & enabled'),
					bold = true,
					icon = 'check',
					selectable = false,
				},
				{
					title = t('Remaining downloads today: %s', data.remaining),
					italic = true,
					muted = true,
					icon = 'file_download',
					selectable = false,
				},
				{
					title = t('Resets in: %s', data.reset_time),
					italic = true,
					muted = true,
					icon = 'schedule',
					selectable = false,
				},
			})
		end)
	end

	---@param query string
	---@param page number|nil
	handle_search = function(query, page)
		if not menu:is_alive() then return end
		page = math.max(1, type(page) == 'number' and round(page) or 1)

		menu:update_items({{icon = 'spinner', align = 'center', selectable = false, muted = true}})

		local languages = itable_filter(get_languages(), function(lang) return lang:match('.json$') == nil end)

		local search_url = string.format('%s/subtitles?query=%s&languages=%s&page=%s', url, url_encode(query),
			table.concat(table_keys(create_set(languages)), ','), tostring(page))

		local headers = {
 			['Api-Key'] = config.open_subtitles_api_key,
			['User-Agent'] = config.open_subtitles_agent,
 		}

		http_request_async('GET', search_url, headers, nil, function(error, data)
			if not menu:is_alive() then return end

			local function check_is_valid(data)
				return data and type(data.data) == 'table' and data.page and data.total_pages
			end
			if should_abort(error, data, check_is_valid) then return end

			local subs = itable_filter(data.data, function(sub)
				return sub and sub.attributes and sub.attributes.release and type(sub.attributes.files) == 'table' and
					#sub.attributes.files > 0
			end)
			local items = itable_map(subs, function(sub)
				local hints = {sub.attributes.language}
				if sub.attributes.foreign_parts_only then hints[#hints + 1] = t('foreign parts only') end
				if sub.attributes.hearing_impaired then hints[#hints + 1] = t('hearing impaired') end
				local url = sub.attributes.url
				return {
					title = sub.attributes.release,
					hint = table.concat(hints, ', '),
					value = {kind = 'file', id = sub.attributes.files[1].file_id, url = url},
					keep_open = true,
					actions = url and
						{{name = 'open_in_browser', icon = 'open_in_new', label = t('Open in browser') .. ' (shift)'}},
				}
			end)

			if #items == 0 then
				items = {
					{title = t('no results'), align = 'center', muted = true, italic = true, selectable = false},
				}
			end

			if data.page > 1 then
				items[#items + 1] = {
					title = t('Previous page'),
					align = 'center',
					bold = true,
					italic = true,
					icon = 'navigate_before',
					keep_open = true,
					value = {kind = 'page', query = query, page = data.page - 1},
				}
			end

			if data.page < data.total_pages then
				items[#items + 1] = {
					title = t('Next page'),
					align = 'center',
					bold = true,
					italic = true,
					icon = 'navigate_next',
					keep_open = true,
					value = {kind = 'page', query = query, page = data.page + 1},
				}
			end

			menu:update_items(items)
		end)
	end

	local initial_items = {
		{title = t('%s to search', 'enter'), align = 'center', muted = true, italic = true, selectable = false},
	}

	menu = Menu:open(
		{
			type = menu_type,
			title = t('enter query'),
			items = initial_items,
			search_style = 'palette',
			on_search = 'callback',
			search_debounce = 'submit',
			search_suggestion = search_suggestion,
			search_submit = search_suggestion and #search_suggestion > 0,
		},
		function(event)
			if event.type == 'activate' then
				if event.action == 'open_in_browser' or event.modifiers == 'shift' then
					local command = ({
						windows = 'explorer',
						linux = 'xdg-open',
						darwin = 'open',
					})[state.platform]
					local url = event.value.url
					mp.command_native_async({
						name = 'subprocess',
						capture_stderr = true,
						capture_stdout = true,
						playback_only = false,
						args = {command, url},
					}, function(success, result, error)
						if not success then
							local err_str = utils.to_string(error or result.stderr)
							msg.error('Error trying to open url "' .. url .. '" in browser: ' .. err_str)
						end
					end)
				elseif not event.action then
					handle_download(event.value)
				end
			elseif event.type == 'search' then
				handle_search(event.query)
			end
		end
	)
end

-- 底栏动画可在同一播放器进程内即时切换，并由主脚本持久化到 uosc.conf。
mp.register_script_message('codex-open-top-bar-text-size-menu', function()
	local current = mp.get_property_native('user-data/uosc/top-bar-text-scale') or 1
	local items = {}
	for _, choice in ipairs({
		{1, '100%（默认）'}, {1.1, '110%'}, {1.15, '115%'},
		{1.25, '125%'}, {1.5, '150%'},
	}) do
		items[#items + 1] = {
			title = choice[2], active = current == choice[1],
			value = {'script-message-to', 'uosc', 'top-bar-text-scale-set', tostring(choice[1])},
		}
	end
	open_command_menu({
		type = 'codex_top_bar_text_size', title = '左上角标题大小', min_width = 360,
		items = items, footnote = '标题与播放序号同步调整；立即生效并记住选择',
	})
end)

mp.register_script_message('codex-open-dock-animation-menu', function()
	local current = mp.get_property_native('user-data/uosc/dock-animation-mode') or 'classic'
	local choices = {
		{
			value = 'classic',
			title = '经典 Morph（旧）',
			hint = '默认 · 收起无细线',
		},
		{
			value = 'smooth',
			title = '丝滑 Morph（新）',
			hint = '可选 · 1.2px 已播进度',
		},
	}
	local items = {}
	for _, choice in ipairs(choices) do
		items[#items + 1] = {
			title = choice.title,
			hint = choice.hint,
			active = current == choice.value,
			value = {'script-message-to', 'uosc', 'dock-animation-set', choice.value},
		}
	end
	open_command_menu({
		type = 'codex_dock_animation',
		title = '底栏动画',
		min_width = 400,
		fixed_columns = true,
		items = items,
		footnote = '经典收起无细线；丝滑保留 1.2px 已播进度；不改变鼠标时序',
	})
end)

local video_enhancement_profiles = {
	off = {
		label = '关闭超分与补帧', backend = 'auto', hq = 'native', superres = 'off', smooth = 'off',
	},
	basic = {
		label = '基础增强', backend = 'auto', hq = 'native', superres = 'auto', smooth = 'performance',
	},
	balanced = {
		label = 'AI 自动增强', backend = 'auto', hq = 'native', superres = 'auto', smooth = 'auto',
	},
	ai_smooth = {
		label = '4K 流畅优先', backend = 'nvidia_hq', hq = 'uhd_2k',
		superres = 'off', smooth = 'quality',
	},
	clarity = {
		label = 'AI 清晰优先', backend = 'nvidia_hq', hq = 'ai_superres',
		superres = 'quality', smooth = 'performance',
	},
}

mp.register_script_message('codex-set-video-enhancement-profile', function(name)
	local profile = video_enhancement_profiles[tostring(name or '')]
	if not profile then return end
	mp.commandv('script-message-to', 'ai_interpolation', 'set-backend',
		profile.backend, 'silent')
	mp.commandv('script-message-to', 'ai_interpolation', 'set-hq-mode',
		profile.hq, 'silent')
	mp.commandv('script-message-to', 'adaptive_quality', 'set-profile',
		profile.superres, profile.smooth, 'silent')
	mp.add_timeout(0.12, function()
		local restart = mp.get_property_native(
			'user-data/video-enhancement/ai-backend-restart-required') == 'yes'
		ui_osd_message(restart
			and yt('%s已保存\n重启播放器后切换 VF 后端，当前播放链保持稳定', yt(profile.label))
			or yt('视频增强档位：%s', yt(profile.label)), restart and 4 or 2.5)
	end)
end)

local video_enhancement_pages = {}
local open_video_enhancement_menu
local open_video_enhancement_page

-- 两阶段视频增强：超分使用 gpu-next GLSL；补帧在安全边界内优先便携
-- RIFE Vulkan，其他场景无感回退 mpv 原生时间插值。
open_video_enhancement_menu = function(page_only)
	local superres_mode = mp.get_property_native('user-data/video-enhancement/superres-mode') or 'off'
	local smooth_mode = mp.get_property_native('user-data/video-enhancement/smooth-mode') or 'off'
	local source_is_pq = tostring(mp.get_property('video-params/gamma', '')):lower() == 'pq'
	local superres_detail = mp.get_property_native(
		'user-data/video-enhancement/superres-detail'
	) or '等待视频'
	local protect_4k = mp.get_property_native(
		'user-data/video-enhancement/protect-4k'
	) ~= 'no'
	local gpu = mp.get_property_native('user-data/adaptive-quality/gpu') or '检测中'
	local tier = mp.get_property_native('user-data/adaptive-quality/tier') or 'balanced'
	local tier_labels = {
		low = '入门',
		balanced = '均衡',
		medium = '中档',
		high = '高档',
	}
	local choices = {
		off = {
			title = '关闭', superres_title = '关闭', smooth_title = '关闭',
			superres = '关闭超分，保留常规着色器', smooth = '恢复普通播放',
		},
		auto = {
			title = '自动', superres_title = '自动（推荐）', smooth_title = '自动 AI 补帧',
			superres = '按片源和显卡自动增强', smooth = '性能足够时自动 AI 补帧，否则保持稳定',
		},
		performance = {
			title = '性能优先', superres_title = '省性能', smooth_title = '基础平滑',
			superres = '轻量增强，适合入门显卡', smooth = '不生成 AI 中间帧，资源占用更低',
		},
		quality = {
			title = '画质优先', superres_title = '更清晰', smooth_title = 'AI 补帧优先',
			superres = '优先提高细节，性能不足时自动保护',
			smooth = '优先补帧；重型超分冲突时自动换轻量增强',
		},
	}
	local order = {'off', 'auto', 'performance', 'quality'}
	local superres_items = {}
	local smooth_items = {}
	for _, mode in ipairs(order) do
		local choice = choices[mode]
		superres_items[#superres_items + 1] = {
			title = choice.superres_title,
			hint = choice.superres,
			active = superres_mode == mode,
			selectable = true,
			value = {'script-message-to', 'adaptive_quality', 'set-superres', mode},
		}
		smooth_items[#smooth_items + 1] = {
			title = choice.smooth_title,
			hint = choice.smooth,
			active = smooth_mode == mode,
			selectable = true,
			value = {'script-message-to', 'adaptive_quality', 'set-smooth', mode},
		}
	end
	local hq_pack_installed = mp.get_property_native(
		'user-data/video-enhancement/hq-pack-installed') == 'yes'
	local hq_pack_ready = mp.get_property_native(
		'user-data/video-enhancement/hq-pack-ready') == 'yes'
	local hq_rife_ready = mp.get_property_native(
		'user-data/video-enhancement/hq-rife-ready') == 'yes'
	local hq_gpu_supported = mp.get_property_native(
		'user-data/video-enhancement/hq-gpu-supported') == 'yes'
	local hq_status = mp.get_property_native(
		'user-data/video-enhancement/hq-status') or '正在检测高端扩展'
	local backend_mode = mp.get_property_native(
		'user-data/video-enhancement/ai-backend-mode') or 'auto'
	local backend_mode_label = mp.get_property_native(
		'user-data/video-enhancement/ai-backend-mode-label') or '智能自动（推荐）'
	local hq_processing_mode = mp.get_property_native(
		'user-data/video-enhancement/hq-processing-mode') or 'native'
	local hq_processing_mode_label = mp.get_property_native(
		'user-data/video-enhancement/hq-processing-mode-label') or '原生尺寸安全增强'
	local profile_name = backend_mode == 'auto'
		and hq_processing_mode == 'native'
		and superres_mode == 'off' and smooth_mode == 'off' and 'off'
		or backend_mode == 'nvidia_hq' and hq_processing_mode == 'uhd_2k'
		and superres_mode == 'off' and smooth_mode == 'quality' and 'ai_smooth'
		or backend_mode == 'nvidia_hq' and hq_processing_mode == 'ai_superres'
			and superres_mode == 'quality' and smooth_mode == 'performance' and 'clarity'
		or backend_mode == 'auto'
			and hq_processing_mode == 'native'
			and superres_mode == 'auto' and smooth_mode == 'performance' and 'basic'
		or backend_mode == 'auto'
			and hq_processing_mode == 'native'
			and superres_mode == 'auto' and smooth_mode == 'auto' and 'balanced'
		or 'custom'
	local profile_label = video_enhancement_profiles[profile_name]
		and video_enhancement_profiles[profile_name].label or '自定义组合'
	local backend_display_labels = {
		auto = '自动选择',
		nvidia_hq = 'NVIDIA 高画质补帧',
		vulkan = '通用兼容补帧',
	}
	local backend_display_label = backend_display_labels[backend_mode] or backend_mode_label
	local hq_profile_items = {
		{
			title = '基础增强',
			hint = '画质自动增强，使用基础平滑；不加载 AI 补帧运行库',
			active = profile_name == 'basic',
			selectable = true,
			value = {'script-message', 'codex-set-video-enhancement-profile', 'basic'},
		},
		{
			title = 'AI 自动增强',
			hint = '优先播放流畅；AI 未及时就绪时，本集保持普通播放',
			active = profile_name == 'balanced',
			selectable = true,
			value = {'script-message', 'codex-set-video-enhancement-profile', 'balanced'},
		},
	}
	if hq_pack_ready and hq_gpu_supported then
		hq_profile_items[#hq_profile_items + 1] = {
			title = '4K 流畅优先',
			hint = '4K 显式降至 2K 后增强流畅度；换取实时性能',
			active = profile_name == 'ai_smooth',
			selectable = true,
			value = {'script-message', 'codex-set-video-enhancement-profile', 'ai_smooth'},
		}
		hq_profile_items[#hq_profile_items + 1] = {
			title = 'AI 清晰优先',
			hint = '适合 SDR 低清视频；优先提升画面清晰度',
			active = profile_name == 'clarity',
			selectable = true,
			value = {'script-message', 'codex-set-video-enhancement-profile', 'clarity'},
		}
	end
	hq_profile_items[#hq_profile_items + 1] = {
		title = '关闭超分与补帧（默认）',
		hint = '按显卡性能选择常规着色器，不启用超分和补帧',
		active = profile_name == 'off',
		selectable = true,
		value = {'script-message', 'codex-set-video-enhancement-profile', 'off'},
	}
	local hq_backend_items = {
		{
			title = '自动选择（推荐）',
			hint = '仅选择补帧引擎；需在“流畅增强”中开启 AI 补帧',
			active = backend_mode == 'auto',
			selectable = true,
			value = {'script-message-to', 'ai_interpolation', 'set-backend', 'auto'},
		},
		{
			title = 'NVIDIA 高画质补帧',
			hint = hq_gpu_supported and 'RTX 40/50 · TensorRT FP16；还需开启 AI 补帧'
				or '当前显卡不支持此高端后端',
			active = backend_mode == 'nvidia_hq',
			selectable = hq_rife_ready and hq_gpu_supported,
			muted = not (hq_rife_ready and hq_gpu_supported),
			value = {'script-message-to', 'ai_interpolation', 'set-backend', 'nvidia_hq'},
		},
		{
			title = '通用兼容补帧',
			hint = '跨显卡 RIFE Vulkan；还需开启 AI 补帧',
			active = backend_mode == 'vulkan',
			selectable = true,
			value = {'script-message-to', 'ai_interpolation', 'set-backend', 'vulkan'},
		},
		{
			title = '关闭 AI 补帧',
			hint = '恢复普通平滑，不再生成 AI 中间帧',
			active = smooth_mode == 'performance',
			selectable = true,
			value = {'script-message-to', 'adaptive_quality', 'set-smooth', 'performance'},
		},
	}
	local hq_processing_items = {
		{
			title = '原生尺寸安全增强（推荐）',
			hint = '不降低源分辨率；AI 补帧需另在“流畅增强”开启',
			active = hq_processing_mode == 'native',
			selectable = true,
			value = {'script-message-to', 'ai_interpolation', 'set-hq-mode', 'native'},
		},
		{
			title = '4K→2K 高性能补帧',
			hint = source_is_pq
				and 'HDR 基底：原始帧保持 4K，仅中间帧以 2K 推理后还原'
				or '显式质量取舍：4K 等比降至≤2560×1440，再执行 TensorRT RIFE 2×',
			active = hq_processing_mode == 'uhd_2k',
			selectable = hq_pack_ready and hq_gpu_supported,
			muted = not (hq_pack_ready and hq_gpu_supported),
			value = {'script-message-to', 'ai_interpolation', 'set-hq-mode', 'uhd_2k'},
		},
		{
			title = 'AnimeJaNai TensorRT AI 超分',
			hint = 'SDR ≤1920×1080，模型 x2 后按显示尺寸输出；不冒充普通缩放',
			active = hq_processing_mode == 'ai_superres',
			selectable = hq_pack_ready and hq_gpu_supported,
			muted = not (hq_pack_ready and hq_gpu_supported),
			value = {'script-message-to', 'ai_interpolation', 'set-hq-mode', 'ai_superres'},
		},
	}

	local function status_item(title, hint, options)
		options = options or {}
		return {
			title = title,
			hint = hint,
			selectable = false,
			muted = options.muted ~= false,
			separator = options.separator == true,
			interaction_role = 'status',
		}
	end
	local function action_item(title, hint, value, options)
		options = options or {}
		local enabled = options.enabled ~= false
		return {
			title = title,
			hint = hint,
			value = value,
			active = options.active == true,
			selectable = enabled,
			muted = not enabled,
			separator = options.separator == true,
			interaction_role = 'action',
		}
	end

	local source_width = mp.get_property_number('video-params/w', 0) or 0
	local source_height = mp.get_property_number('video-params/h', 0) or 0
	local source_size = source_width > 0 and source_height > 0
		and string.format('%d×%d', source_width, source_height) or nil
	local superres_active = mp.get_property_native(
		'user-data/video-enhancement/superres-active') == 'yes'
	local spatial_reason = tostring(mp.get_property_native(
		'user-data/video-enhancement/spatial-reason-code') or 'detecting')
	local temporal_reason = tostring(mp.get_property_native(
		'user-data/video-enhancement/temporal-reason-code') or 'detecting')
	local smooth_result_kind = tostring(mp.get_property_native(
		'user-data/video-enhancement/smooth-result-kind') or 'source')
	local ai_source_fps = mp.get_property_number(
		'user-data/video-enhancement/ai-source-fps', 0) or 0
	local ai_result_fps = mp.get_property_number(
		'user-data/video-enhancement/ai-result-fps', 0) or 0
	local ai_reason = tostring(mp.get_property_native(
		'user-data/video-enhancement/ai-reason-code') or 'detecting')
	local prepare_state = mp.get_property_native('user-data/video-enhancement/ai-prepare-state')
	local probe_verdict = mp.get_property_native('user-data/video-enhancement/ai-probe-verdict')
	local ai_state = mp.get_property_native('user-data/video-enhancement/ai-state')
	local auto_status = mp.get_property_native('user-data/video-enhancement/ai-auto-status')
	local startup_format = mp.get_property_native('user-data/video-enhancement/ai-startup-format-state')
	local startup_format_detail = mp.get_property_native('user-data/video-enhancement/ai-startup-format-detail') or ''
	local startup_waiting = startup_format == 'waiting-frame' or startup_format == 'settling' or startup_format == 'replanning'
	local prepare_failure = mp.get_property_native('user-data/video-enhancement/ai-prepare-failure-code')
	local native_guard = mp.get_property_native('user-data/video-enhancement/native-clock-guard')
	local native_compat = mp.get_property_native('user-data/video-enhancement/native-clock-compat')
	local compatible_sync = native_guard == 'preprotected' or native_guard == 'protected'
	local format_status = mp.get_property_native('user-data/video-enhancement/ai-format-status') or 'normal'
	local format_detail = mp.get_property_native('user-data/video-enhancement/ai-format-detail') or ''
	local vivid_mode = mp.get_property_native('user-data/video-enhancement/hdr-vivid-mode') or 'preserve'
	local vivid_source = mp.get_property_bool('video-params/hdr-vivid', false)
	local hdr_compat_active = mp.get_property_native('user-data/video-enhancement/ai-hdr-compat-active') == 'yes'
	local format_blocked = format_status == 'dv-protected' or format_status == 'hlg-protected'
		or format_status == 'vivid-protected' or format_status == 'vivid-unverified'
	local function format_hint()
		if format_status == 'dv-protected' then
			return (tostring(format_detail):match('Dolby Vision P%d+') or 'Dolby Vision')
				.. ' · 当前链路暂不支持 AI 补帧'
		elseif format_status == 'hlg-protected' then return 'HLG · 当前链路暂不支持 AI 补帧'
		elseif format_status == 'vivid-protected' then return 'HDR Vivid · 尚未允许普通 HDR 兼容补帧'
		elseif format_status == 'vivid-unverified' then return 'HDR Vivid · 参数或输出未通过兼容补帧检查' end
		return ''
	end

	local function compact_fps(value)
		value = tonumber(value) or 0
		if value <= 0 then return nil end
		if math.abs(value - math.floor(value + 0.5)) < 0.005 then
			return tostring(math.floor(value + 0.5))
		end
		return string.format('%.3f', value):gsub('0+$', ''):gsub('%.$', '')
	end
	local function size_transition(detail)
		return tostring(detail or ''):match('(%d+×%d+%s*→%s*%d+×%d+)')
	end
	local function friendly_superres_hint()
		if spatial_reason == 'active-ai-superres'
			or spatial_reason == 'active-managed-shader' or superres_active then
			local transition = size_transition(superres_detail)
			return transition and ('已增强 · ' .. transition) or '已启用画质增强'
		elseif spatial_reason == 'manual-owner' then
			return '使用自定义画质处理'
		elseif spatial_reason == 'user-disabled' or superres_mode == 'off' then
			return source_size and (source_size .. ' · 已关闭') or '已关闭'
		elseif spatial_reason == 'not-needed' then
			return source_size and (source_size .. ' · 当前无需增强') or '当前无需增强'
		elseif not source_size or spatial_reason == 'detecting' then
			return '等待播放视频'
		end
		return '兼容模式 · 保持稳定画质'
	end
	local function friendly_smooth_hint()
		if format_blocked and (smooth_mode == 'auto' or smooth_mode == 'quality') then
			return format_hint()
		elseif temporal_reason == 'active-rife' or smooth_result_kind == 'ai-fps' then
			local source_fps = compact_fps(ai_source_fps)
			local result_fps = compact_fps(ai_result_fps)
			local result = source_fps and result_fps
				and string.format('已补帧 · %s → %s FPS', source_fps, result_fps)
				or 'AI 补帧已启用'
			return hdr_compat_active and (result .. ' · 普通 HDR 兼容') or result
		elseif (smooth_mode == 'auto' or smooth_mode == 'quality') and startup_waiting then
			return startup_format_detail ~= '' and startup_format_detail or '确认首帧 HDR 格式中 · 当前普通播放'
		elseif (smooth_mode == 'auto' or smooth_mode == 'quality') and prepare_failure == 'device-contract-mismatch' then
			return 'AI 配套文件版本不一致 · 请成套更新后重启'
		elseif (smooth_mode == 'auto' or smooth_mode == 'quality') and prepare_failure == 'cuda-device-request-invalid' then
			return 'AI 设备参数解析失败 · 请核对配套文件与设备设置'
		elseif (smooth_mode == 'auto' or smooth_mode == 'quality')
			and prepare_state == 'preparing' then
			return 'AI 后台准备中 · 当前普通播放'
		elseif (smooth_mode == 'auto' or smooth_mode == 'quality')
			and prepare_state == 'ready' then
			return probe_verdict == 'insufficient' and '测速低于目标 · 当前普通播放'
				or probe_verdict == 'unknown' and '实时性能未确认 · 当前普通播放'
				or auto_status == 'waiting' and 'AI 已准备 · 稳定后自动试跑一次'
				or auto_status == 'suspended' and 'AI 已准备 · 等待恢复正常播放'
				or 'AI 已准备 · 当前普通播放'
		elseif (smooth_mode == 'auto' or smooth_mode == 'quality')
			and prepare_state == 'canceled' then
			return 'AI 已取消 · 当前普通播放'
		elseif (smooth_mode == 'auto' or smooth_mode == 'quality')
			and (prepare_state == 'failed' or prepare_state == 'timeout'
				or prepare_state == 'busy' or prepare_state == 'interrupted') then
			return 'AI 暂不可用 · 当前普通播放'
		elseif temporal_reason == 'active-display-resample' then
			return '已平滑显示 · 自动适配刷新率'
		elseif temporal_reason == 'user-disabled' or smooth_mode == 'off' then
			return '已关闭'
		elseif temporal_reason == 'detecting' or not source_size then
			return '等待片源与显示器'
		elseif temporal_reason == 'cadence-not-needed' then
			return '当前无需补帧'
		elseif temporal_reason == 'passthrough-guard' then
			return '已自动保护 · 音频直通'
		elseif temporal_reason == 'uhd-guard' then
			return '已自动保护 · 高分辨率视频'
		elseif temporal_reason == 'speed-guard' then
			return '倍速播放 · 暂停补帧'
		elseif temporal_reason == 'runtime-budget' then
			return '性能不足 · 已自动回退'
		end
		return '兼容模式 · 保持稳定播放'
	end
	local function friendly_protection_hint()
		if compatible_sync then return '本机同步兼容 · 保持音频基准' end
		if temporal_reason == 'uhd-guard' then return '高分辨率保护已触发' end
		if temporal_reason == 'passthrough-guard' then return '音频直通保护已触发' end
		if temporal_reason == 'speed-guard' then return '倍速播放保护已触发' end
		if temporal_reason == 'runtime-budget' then return '性能保护已触发' end
		if ai_reason:find('guard', 1, true) then return '兼容性保护已触发' end
		return '自动保护已启用 · 当前未限制'
	end
	local environment_hint = not hq_pack_installed
		and '内置方案可用 · 未安装完整依赖'
		or not hq_pack_ready
			and ('完整依赖不完整 · ' .. hq_status)
		or hq_gpu_supported
			and '完整依赖可用'
		or '完整依赖已安装 · 当前设备使用兼容方案'
	local processing_display_labels = {
		native = '原生画质（推荐）',
		uhd_2k = '4K→2K 流畅增强',
		ai_superres = 'AI 清晰增强',
	}
	local advanced_items = {
		status_item('设备与性能', string.format('%s · %s',
			gpu, tier_labels[tier] or tier), {muted = false}),
		status_item('运行环境', environment_hint,
			{muted = not (hq_pack_ready and hq_gpu_supported)}),
		status_item('保护状态', friendly_protection_hint()),
	}
	if format_status ~= 'normal' then
		advanced_items[#advanced_items + 1] = status_item('格式处理', format_detail, {muted = false})
	end
	advanced_items[#advanced_items + 1] = action_item('HDR Vivid 处理',
		vivid_mode == 'hdr10' and '允许普通 HDR 基底兼容补帧' or '保持原有处理（默认）',
		{'script-message', 'codex-open-video-enhancement-hdr-vivid'})
	if hq_pack_installed then
		advanced_items[#advanced_items + 1] = action_item('高性能处理',
			processing_display_labels[hq_processing_mode] or hq_processing_mode_label,
			{'script-message', 'codex-open-video-enhancement-full'})
	end
	advanced_items[#advanced_items + 1] = action_item('补帧引擎',
		backend_mode == 'auto' and '自动选择（推荐）' or backend_display_label,
		{'script-message', 'codex-open-video-enhancement-backends'})
	advanced_items[#advanced_items + 1] = action_item('诊断详情',
		'查看实际处理、未生效原因与技术信息',
		{'script-message-to', 'ai_interpolation', 'show-diagnostics'})
	advanced_items[#advanced_items + 1] = action_item('重新检测',
		'安装依赖或更换设备后使用',
		{'script-message', 'codex-refresh-video-enhancement'})
	advanced_items[#advanced_items + 1] = action_item('启用本机同步兼容',
		compatible_sync and '当前已启用 · AI 合格后自动尝试接入'
			or '仅此电脑 · 用于原生平滑导致画面快进的情况',
		{'script-message-to', 'adaptive_quality', 'native-clock-compat', 'enable'},
		{enabled = not compatible_sync})
	if compatible_sync or native_compat == 'remembered' or native_compat == 'session' then
		advanced_items[#advanced_items + 1] = action_item('清除本机同步兼容记录',
			'本片继续安全播放 · 后续重新评估',
			{'script-message-to', 'adaptive_quality', 'native-clock-compat', 'clear'})
		advanced_items[#advanced_items + 1] = action_item('重新测试原生平滑',
			'清除兼容记录 · 当前视频可能再次出现快进',
			{'script-message-to', 'adaptive_quality', 'native-clock-compat', 'retry'})
	end
	for _, item in ipairs(advanced_items) do
		if item.interaction_role == 'action' then
			item.separator = true
			break
		end
	end
	video_enhancement_pages = {
		hdr_vivid = {
			title = 'HDR Vivid 处理',
			items = {
				action_item('保持原有处理（默认）', '不为 HDR Vivid 启用 AI 补帧',
					{'script-message-to', 'ai_interpolation', 'set-hdr-vivid-mode', 'preserve'},
					{active = vivid_mode ~= 'hdr10'}),
				action_item('允许普通 HDR 兼容补帧', '保留 10-bit / PQ / BT.2020，不应用 Vivid 专属动态映射',
					{'script-message-to', 'ai_interpolation', 'set-hdr-vivid-mode', 'hdr10'},
					{active = vivid_mode == 'hdr10'}),
				status_item('生效条件', '仅 PQ / 10-bit / gpu-next；还需另行开启 AI 补帧'),
				status_item('最终显示', 'HDR 或 SDR 输出沿现有显示设置；不代表完整 HDR Vivid 效果'),
			},
			footnote = '选择会记住；只授予格式兼容权限，不改变增强方案、分辨率保护或音频时钟；DV / HLG 仍保护',
		},
		profiles = {
			title = '增强方案',
			items = hq_profile_items,
			footnote = '默认关闭超分与补帧；需要增强时主动选择方案',
		},
		full = {
			title = '高性能处理',
			items = hq_processing_items,
			footnote = '仅完整依赖包可用；4K→2K 是用户显式选择，不会由自动档偷偷触发',
		},
		backends = {
			title = '补帧引擎',
			items = hq_backend_items,
			footnote = '普通用户无需修改；播放器始终只启用一种补帧后端',
		},
		superres = {
			title = '画质增强',
			items = superres_items,
			footnote = '默认关闭超分；需要时可主动选择“自动（推荐）”',
		},
		smooth = {
			title = '流畅增强',
			items = smooth_items,
			footnote = '默认关闭补帧；选择“自动 AI 补帧”后首次后台准备',
		},
		advanced = {
			title = '高级设置',
			items = advanced_items,
			footnote = '设备、依赖与技术信息不会改变自动推荐；排查问题时再进入',
		},
	}

	local menu_items = {
		action_item('增强方案', profile_label,
			{'script-message', 'codex-open-video-enhancement-profiles'}),
		action_item('画质增强', friendly_superres_hint(),
			{'script-message', 'codex-open-video-enhancement-superres'}),
		action_item('流畅增强', friendly_smooth_hint(),
			{'script-message', 'codex-open-video-enhancement-smooth'}),
	}
	if vivid_source then
		menu_items[#menu_items + 1] = action_item('HDR Vivid 处理',
			hdr_compat_active and '已接入普通 HDR 兼容补帧 · 不应用 Vivid 动态映射'
				or vivid_mode == 'hdr10' and '已允许普通 HDR 兼容 · 实际接入见流畅增强'
				or '保持原有处理（默认）',
			{'script-message', 'codex-open-video-enhancement-hdr-vivid'})
	elseif format_blocked then
		menu_items[#menu_items + 1] = status_item('格式保护', format_hint(), {muted = false})
	end
	if not format_blocked and startup_waiting and (smooth_mode == 'auto' or smooth_mode == 'quality') then
		table.insert(menu_items, 1, action_item('取消本片 AI 自动接入',
			'本片继续普通播放 · 需要时可重新准备',
			{'script-message-to', 'ai_interpolation', 'cancel-prepare'}))
	elseif not format_blocked and prepare_state == 'ready' and ai_state ~= 'active' and ai_state ~= 'spatial'
		and ai_state ~= 'starting' then
		local auto_safe = mp.get_property_native('user-data/video-enhancement/ai-auto-safe') == 'yes'
		table.insert(menu_items, 1, action_item((ai_state == 'failed' or ai_state == 'protected')
				and '手动重试当前视频 AI' or '当前视频手动试跑 AI',
				probe_verdict == 'insufficient' and '测速低于目标帧率 · 试跑可能卡顿，失败则回退'
				or probe_verdict == 'unknown' and '实时性能未确认 · 试跑可能卡顿，失败则回退'
				or auto_status == 'waiting' and (auto_safe
					and '测速余量充足 · 播放稳定后本片自动接入一次'
					or '测速达到目标 · 播放稳定后本片自动试跑一次')
				or auto_status == 'suspended' and '等待暂停、跳转或缓存结束后再检查自动接入'
				or auto_status == 'off' and '自动启用已关闭 · 可手动试跑当前视频'
				or auto_status == 'blocked' and '当前自动条件未满足 · 手动试跑可能短暂停顿'
				or 'AI 已准备 · 当前可手动试跑',
			{'script-message-to', 'ai_interpolation', 'enable-prepared'}))
	elseif not format_blocked and prepare_state == 'preparing' then
		table.insert(menu_items, 1, action_item('取消 AI 后台准备', auto_status == 'off'
			and '当前正常播放 · 准备完成后等待手动启用'
			or '当前正常播放 · 准备合格后本片自动尝试一次',
			{'script-message-to', 'ai_interpolation', 'cancel-prepare'}))
	elseif not format_blocked and (prepare_state == 'failed' or prepare_state == 'timeout' or prepare_state == 'busy'
		or prepare_state == 'canceled' or prepare_state == 'interrupted') then
		table.insert(menu_items, 1, action_item('重新准备 AI', '当前继续正常播放',
			{'script-message-to', 'ai_interpolation', 'retry-prepare'}))
	end
	if not format_blocked and prepare_state == 'ready' and (auto_status == 'waiting' or auto_status == 'suspended') then
		menu_items[#menu_items + 1] = action_item('取消本片自动接入',
			'本片继续普通播放 · 保留手动试跑入口',
			{'script-message-to', 'ai_interpolation', 'cancel-prepare'})
	end
	menu_items[#menu_items + 1] = action_item('高分辨率保护',
		hq_processing_mode == 'uhd_2k'
			and '由“4K→2K 流畅增强”接管'
			or protect_4k and '● 开启（推荐）' or '○ 关闭 · 将尝试更高负载处理',
		{'script-message-to', 'adaptive_quality', 'set-protect-4k', 'toggle'},
		{active = protect_4k, enabled = hq_processing_mode ~= 'uhd_2k'})
	menu_items[#menu_items + 1] = action_item('高级设置',
		'设备、依赖与诊断',
		{'script-message', 'codex-open-video-enhancement-advanced'})

	if page_only == true then return end
	open_command_menu({
		type = 'codex_video_enhancement',
		title = '超分与补帧',
		min_width = 520,
		selected_index = 1,
		-- Status text carries mixed Latin/CJK model, clock and HDR metadata.
		-- Give that column deliberate room and ellipsize at the readable edge;
		-- a silently clipped first glyph is much harder to understand.
		hint_max_ratio = 0.70,
		hint_fit_ratio = 0.86,
		hint_ellipsis_ratio = 0.78,
		hint_force_ellipsis_when_scaled = true,
		items = menu_items,
		footnote = '默认关闭超分与补帧，常规着色器按显卡性能自动选择',
	}, {mouse_nav = true})
end

local function refresh_open_video_enhancement_menu()
    if Menu:is_open('codex_video_enhancement') then
        mp.add_timeout(0, function()
            if Menu:is_open('codex_video_enhancement') then open_video_enhancement_menu() end
        end)
    end
    for _, page in ipairs({'hdr_vivid', 'advanced'}) do
        if Menu:is_open('codex_video_enhancement_' .. page) then
            mp.add_timeout(0, function()
                if Menu:is_open('codex_video_enhancement_' .. page) then
                    open_video_enhancement_menu(true)
                    open_video_enhancement_page(page)
                end
            end)
        end
    end
end
mp.observe_property('user-data/video-enhancement/ai-prepare-state', 'native', refresh_open_video_enhancement_menu)
mp.observe_property('user-data/video-enhancement/ai-probe-verdict', 'native', refresh_open_video_enhancement_menu)
mp.observe_property('user-data/video-enhancement/ai-state', 'native', refresh_open_video_enhancement_menu)
mp.observe_property('user-data/video-enhancement/ai-auto-status', 'native', refresh_open_video_enhancement_menu)
mp.observe_property('user-data/video-enhancement/native-clock-guard', 'native', refresh_open_video_enhancement_menu)
mp.observe_property('user-data/video-enhancement/native-clock-compat', 'native', refresh_open_video_enhancement_menu)
for _, property in ipairs({'hdr-vivid-mode', 'ai-format-status', 'ai-format-detail', 'ai-hdr-compat-active',
    'ai-startup-format-state', 'ai-startup-format-detail', 'ai-prepare-failure-code'}) do
    mp.observe_property('user-data/video-enhancement/' .. property, 'native', refresh_open_video_enhancement_menu)
end

open_video_enhancement_page = function(page_name)
	local page = video_enhancement_pages[page_name]
	if not page then
		open_video_enhancement_menu()
		return
	end
	local items = {}
	for _, item in ipairs(page.items) do items[#items + 1] = item end
	items[#items + 1] = {
		title = '返回超分与补帧',
		hint = '继续调整其他选项',
		separator = true,
		selectable = true,
		value = {'script-message', 'codex-open-video-enhancement-menu'},
	}
	local selected_index = 1
	for index, item in ipairs(items) do
		if item.selectable ~= false then
			selected_index = index
			break
		end
	end
	open_command_menu({
		type = 'codex_video_enhancement_' .. page_name,
		title = page.title,
		min_width = 520,
		hint_max_ratio = 0.68,
		hint_fit_ratio = 0.84,
		hint_ellipsis_ratio = 0.76,
		hint_force_ellipsis_when_scaled = true,
		selected_index = selected_index,
		items = items,
		footnote = page.footnote,
	}, {mouse_nav = true})
end

local function schedule_video_enhancement_page(page_name)
	mp.add_timeout(0, function() open_video_enhancement_page(page_name) end)
end

mp.register_script_message('codex-open-video-enhancement-menu', function()
	mp.add_timeout(0, open_video_enhancement_menu)
end)
mp.register_script_message('codex-open-video-enhancement-profiles', function()
	schedule_video_enhancement_page('profiles')
end)
mp.register_script_message('codex-open-video-enhancement-full', function()
	schedule_video_enhancement_page('full')
end)
mp.register_script_message('codex-open-video-enhancement-backends', function()
	schedule_video_enhancement_page('backends')
end)
mp.register_script_message('codex-open-video-enhancement-superres', function()
	schedule_video_enhancement_page('superres')
end)
mp.register_script_message('codex-open-video-enhancement-smooth', function()
	schedule_video_enhancement_page('smooth')
end)
mp.register_script_message('codex-open-video-enhancement-advanced', function()
	schedule_video_enhancement_page('advanced')
end)
mp.register_script_message('codex-open-video-enhancement-hdr-vivid', function()
	mp.add_timeout(0, function()
		open_video_enhancement_menu(true)
		open_video_enhancement_page('hdr_vivid')
	end)
end)

mp.register_script_message('codex-refresh-video-enhancement', function()
	mp.commandv('script-message-to', 'adaptive_quality', 'refresh')
	mp.commandv('script-message-to', 'ai_interpolation', 'refresh')
	ui_osd_message('视频增强：正在重新检测', 2)
end)

-- ASS/SSA 特效字幕色彩矩阵。默认优先保持脚本中写明的 RGB 原色；
-- 旧字幕仍可按制作环境临时切换 VSFilter 兼容模式。
mp.register_script_message('codex-open-subtitle-color-menu', function()
	local current = mp.get_property('sub-ass-vsfilter-color-compat', 'no')
	local choices = {
		{
			value = 'no',
			title = '原色优先',
			hint = '推荐 · 修复黄/橙色偏红',
		},
		{
			value = 'basic',
			title = '标准兼容',
			hint = 'mpv 默认 · 兼容常见旧字幕',
		},
		{
			value = 'full',
			title = '完整 YCbCr 矩阵',
			hint = '严格读取 ASS 矩阵标记',
		},
		{
			value = 'force-601',
			title = '强制 BT.601',
			hint = '仅用于缺少/写错标记的旧字幕',
		},
	}
	local items = {}
	for _, choice in ipairs(choices) do
		items[#items + 1] = {
			title = choice.title,
			hint = choice.hint,
			active = current == choice.value,
			value = {
				'set',
				'sub-ass-vsfilter-color-compat',
				choice.value,
			},
		}
	end
	open_command_menu({
		type = 'codex_subtitle_color',
		title = '字幕色彩模式',
		items = items,
		footnote = '只影响 ASS/SSA 颜色转换，不改变视频本身色彩',
	})
end)

-- 仅由 Yaoplayer-Atmos.exe 成功启动的实验播放器发布状态。
-- 普通 Yaoplayer.exe 中入口会在菜单构建时被完全移除。
mp.register_script_message('codex-open-atmos-menu', function()
	if mp.get_property_native('user-data/uperfic/atmos-mode') ~= 'yes' then
		ui_osd_message('当前未进入 Dolby Atmos 实验模式')
		return
	end
	local status = mp.get_property_native('user-data/uperfic/atmos-status-label')
		or '实验播放器已进入'
	local detail = mp.get_property_native('user-data/uperfic/atmos-status-detail')
		or '等待片源'
	open_command_menu({
		type = 'codex_atmos',
		title = 'Dolby Atmos 实验模式',
		items = {
			{
				title = '实验播放器',
				hint = '已进入',
				selectable = false,
				muted = true,
			},
			{
				title = '当前解码状态',
				hint = status,
				selectable = false,
			},
			{
				title = '当前音轨',
				hint = detail,
				selectable = false,
				muted = true,
			},
			{
				title = '失败保护',
				hint = status == '原生回退' and '已接管' or '原生解码自动接管',
				selectable = false,
				muted = true,
			},
			{
				title = '声场对象视图',
				hint = mp.get_property_native('user-data/uperfic/atmos-overlay')
					== 'yes' and '已开启' or '已关闭',
				value = {
					'script-message-to',
					'uperfic_atmos_mode',
					'toggle-overlay',
				},
			},
			{
				title = '打开实验组件目录',
				value = {
					'script-message-to',
					'uperfic_atmos_mode',
					'open-components',
				},
			},
		},
		footnote = '仅此播放器进程启用；普通 Yaoplayer.exe 始终使用原生解码',
	})
end)

-- 音乐播放模式。音乐文件进入后台播放逻辑；视频仍保持最小化自动暂停。
mp.register_script_message('codex-open-music-mode-menu', function()
	local current = mp.get_property_native('user-data/music-mode/mode') or 'loop'
	local active = mp.get_property_native('user-data/music-mode/active') == 'yes'
	local detail = mp.get_property_native('user-data/music-mode/detail') or '等待音乐文件'
	local choices = {
		{value = 'loop', title = '列表循环', hint = '按顺序播放'},
		{value = 'random', title = '随机循环', hint = '防重复播放'},
		{value = 'single', title = '单曲循环', hint = '循环当前歌曲'},
		{value = 'off', title = '退出音乐播放模式'},
	}
	local items = {
		{
			title = active and '已进入音乐播放模式' or '未进入音乐播放模式',
			hint = detail,
			selectable = false,
			muted = true,
			italic = true,
		},
	}

	for _, choice in ipairs(choices) do
		items[#items + 1] = {
			title = choice.title,
			hint = choice.hint,
			active = current == choice.value,
			value = {
				'script-message-to',
				'music_mode',
				'set',
				choice.value,
			},
		}
	end

	open_command_menu({
		type = 'codex_music_mode',
		title = '音乐播放模式',
		items = items,
		footnote = '音乐播放模式下支持后台播放，最小化不暂停',
	})
end)

mp.register_script_message('codex-open-audio-passthrough-menu', function()
	local current = mp.get_property_native('user-data/audio-passthrough/mode') or 'off'
	local enabled = mp.get_property_native('user-data/audio-passthrough/enabled') == 'yes'
	local active = mp.get_property_native('user-data/audio-passthrough/active') == 'yes'
	local fallback = mp.get_property_native('user-data/audio-passthrough/fallback') == 'yes'
	local status = not enabled and '偏好关闭 · 普通输出'
		or active and '偏好开启 · 当前直通'
		or fallback and '偏好开启 · 当前回退 PCM'
		or '偏好开启 · 当前普通音频'
	local device = mp.get_property_native('user-data/audio-passthrough/device')
	local audio = mp.get_property_native('user-data/audio-passthrough/audio')
	local choices = {
		{value = 'off', title = '关闭', hint = '普通输出'},
		{value = 'home', title = '开启直通', hint = '推荐'},
		{value = 'dolby', title = '仅 Dolby', hint = '兼容'},
		{value = 'dts', title = '仅 DTS', hint = '兼容'},
	}
	local items = {
		{
			title = '当前状态',
			hint = status,
			selectable = false,
			muted = true,
			italic = true,
		},
		{
			title = '输出设备',
			hint = device or yt('Windows 默认'),
			ui_language_hint = false,
			selectable = false,
			muted = true,
		},
		{
			title = '音轨',
			hint = audio or yt('未加载音轨'),
			ui_language_hint = false,
			selectable = false,
			muted = true,
		},
	}

	for _, choice in ipairs(choices) do
		items[#items + 1] = {
			title = choice.title,
			hint = choice.hint,
			active = current == choice.value,
			value = {
				'script-message-to',
				'audio_passthrough',
				'set',
				choice.value,
			},
		}
	end

	open_command_menu({
		type = 'codex_audio_passthrough',
		title = '音频直通',
		items = items,
		footnote = '先在 Windows/电视选择 HDMI/eARC 输出',
	})
end)

-- HDR 图形字幕色彩与亮度。PGS 没有可靠的 HDR/SDR 色彩元数据，
-- 默认自动区分 UHD HDR/DV 内封 PGS 与 SDR 图形字幕，并保留手动覆盖。
mp.register_script_message('codex-open-image-subs-brightness-menu', function()
	local supported = mp.get_property_native('user-data/image-subs-brightness/supported') == 'yes'
		or mp.get_property('image-subs-colorspace', '') ~= ''
	local requested = mp.get_property_native('user-data/image-subs-brightness/mode') or 'auto'
	local effective = mp.get_property_native('user-data/image-subs-brightness/effective-mode') or 'video'
	local reason = mp.get_property_native('user-data/image-subs-brightness/reason') or ''
	local current = tonumber(mp.get_property_native('user-data/image-subs-brightness/peak'))
		or tonumber(mp.get_property('image-subs-hdr-peak', ''))
		or 203
	current = math.floor(current + 0.5)
	local effective_peak = mp.get_property_native('user-data/image-subs-brightness/effective-peak')
		or (effective == 'video' and 'video' or tostring(current))

	local presets = {
		{value = 150, title = '柔和', hint = '暗室或高亮屏幕'},
		{value = 203, title = '标准', hint = '推荐 · SDR 参考白'},
		{value = 250, title = '明亮', hint = '适度增强'},
		{value = 300, title = '高亮', hint = '明亮环境'},
		{value = 400, title = '较强', hint = '大面积白字幕可能刺眼'},
	}
	local mode_choices = {
		{value = 'auto', title = '自动判断（推荐）', hint = 'UHD 内封→随视频；其它→SDR'},
		{value = 'video', title = '随视频（HDR 原生）', hint = 'UHD Blu-ray HDR PGS'},
		{value = 'sdr', title = 'SDR / sRGB', hint = '外置 / SDR 图形字幕'},
	}
	local effective_label = effective == 'video' and yt('随视频（HDR 原生）') or 'SDR / sRGB'
	local current_label = requested == 'auto'
		and yt('当前：自动 → %s', effective_label)
		or yt('当前：%s', effective_label)
	local items = {
		{
			title = supported
				and current_label
				or '当前核心不支持独立调节',
			hint = supported and reason or nil,
			selectable = false,
			muted = true,
			italic = true,
		},
	}

	for _, choice in ipairs(mode_choices) do
		items[#items + 1] = {
			title = choice.title,
			hint = choice.hint,
			active = supported and requested == choice.value,
			selectable = supported,
			muted = not supported,
			value = {
				'script-message-to',
				'image_subs_brightness',
				'set-mode',
				choice.value,
			},
		}
	end

	items[#items + 1] = {
		title = 'SDR 参考白亮度',
		hint = effective_peak == 'video' and '当前随视频 HDR 元数据' or (current .. ' nits'),
		selectable = false,
		muted = true,
		italic = true,
	}

	for _, preset in ipairs(presets) do
		items[#items + 1] = {
			title = string.format('%s · %d nits', preset.title, preset.value),
			hint = preset.hint,
			active = supported and current == preset.value,
			selectable = supported,
			muted = not supported,
			value = {
				'script-message-to',
				'image_subs_brightness',
				'set',
				tostring(preset.value),
			},
		}
	end

	open_command_menu({
		type = 'codex_image_subs_brightness',
		title = 'HDR 图形字幕色彩与亮度',
		items = items,
		footnote = supported
			and '随视频模式保留正片 HDR 元数据；选择亮度档位会切换到 SDR 图形字幕，不影响视频、ASS 与 OSD'
			or '需要配套的 Yaoplayer 自编译核心',
	})
end)

