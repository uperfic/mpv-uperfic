-- Pure UI projection for the playlist. Episode ids are identities, never numbers
-- to display or use as playlist positions. No mp, URL requests, or playback state.
local playlist_search = {}

local function media_reference(filename)
	if type(filename) ~= 'string' then return nil end
	filename = filename:gsub('^ytdl://', '')
	local scheme, authority, path = filename:match('^([%a][%w+%.%-]*)://([^/?#]+)([^?#]*)')
	if not scheme or (scheme:lower() ~= 'http' and scheme:lower() ~= 'https')
		or authority:find('@', 1, true) then return nil end
	local host, port = authority:match('^([^:]+):(%d+)$')
	if not host then
		if authority:find(':', 1, true) then return nil end
		host = authority
	elseif port ~= '80' and port ~= '443' then return nil end
	host = host:lower():gsub('%.$', '')
	if host ~= 'bilibili.com' and host ~= 'www.bilibili.com' and host ~= 'm.bilibili.com' then return nil end
	local kind, id = path:match('^/bangumi/play/(%a%a)(%d+)/?$')
	kind = kind and kind:lower()
	if kind == 'ep' or kind == 'ss' or kind == 'md' then return kind, id end
end

local function episode_number(label)
	if type(label) ~= 'string' then return nil end
	label = label:match('^%s*(.-)%s*$')
	local number = label:match('^第%s*(%d+%.?%d*)%s*话')
		or label:match('^第%s*(%d+%.?%d*)%s*集')
		or label:match('^(%d+)$') or label:match('^(%d+%.%d+)$')
	return tonumber(number)
end

-- Mutates only the optional search hint on newly serialized UI items. The
-- numeric item values and the real playlist are deliberately left unchanged.
-- Returns the actual menu index of the current item, then live menu metadata.
function playlist_search.enrich(items, playlist, episode_list, current_id, season_title, default_title, source_id, aliases)
	local current, selected_index
	for index, item in ipairs(playlist or {}) do
		if item.current then current = {item = item, index = index}; break end
	end
	local keys, occurrences = {}, {}
	for index, entry in ipairs(playlist or {}) do
		local filename = tostring(entry.filename or '')
		occurrences[filename] = (occurrences[filename] or 0) + 1
		keys[index] = entry.id ~= nil and ('id:' .. tostring(entry.id))
			or ('file:' .. filename .. ':occurrence:' .. tostring(occurrences[filename]))
	end
	for index, item in ipairs(items) do
		item.search_episode_number = nil
		item.search_key = type(item.value) == 'number' and keys[item.value] or nil
		if current and item.value == current.index then selected_index = index end
	end
	local identity = current and current.item
	local metadata = {
		title = default_title or 'Playlist',
		search_scope = 'playlist',
		search_button = false,
		search_overflow = true,
		search_placeholder = '搜索播放列表',
		-- Identity remains stable when resolver metadata arrives, disappears, or
		-- gets refreshed. A different current playlist item clears stale queries.
		search_context = identity and (tostring(identity.id or '') .. ':' .. tostring(identity.filename or '')) or '',
	}
	local current_kind, current_reference
	if identity then current_kind, current_reference = media_reference(identity.filename) end
	local current_ep = current_kind == 'ep' and current_reference or nil
	-- A season/media link can stay as the current mpv row after expansion. Only
	-- the publisher's exact source identity may alias that row to its resolved ep;
	-- a delayed response for a different ss/md link must not relabel this menu.
	if (current_kind == 'ss' or current_kind == 'md')
		and source_id == current_kind .. ':' .. current_reference then
		current_ep = tostring(current_id or '')
	end
	if not current_ep or tostring(current_id or '') ~= current_ep or type(episode_list) ~= 'table' then
		return selected_index, metadata
	end
	local episodes, count = {}, 0
	for _, episode in ipairs(episode_list) do
		local id = type(episode) == 'table' and tostring(episode.ep_id or '') or ''
		if id:match('^%d+$') and not episodes[id] then
			episodes[id] = {number = episode_number(episode.label)}
			count = count + 1
		end
	end
	if not episodes[current_ep] then return selected_index, metadata end
	for _, item in ipairs(items) do
		local entry = type(item.value) == 'number' and playlist[item.value]
		local kind, id
		if entry then kind, id = media_reference(entry.filename) end
		if current and item.value == current.index and (current_kind == 'ss' or current_kind == 'md') then
			id = current_ep
		elseif (kind == 'ss' or kind == 'md') and type(aliases) == 'table' then
			local alias = aliases[kind .. ':' .. id]
			id = (type(alias) == 'string' or type(alias) == 'number') and tostring(alias) or ''
			if not id:match('^%d+$') then id = nil end
		elseif kind ~= 'ep' then id = nil end
		local episode = id and episodes[id]
		if episode then item.search_episode_number = episode.number end
	end
	local number = episodes[current_ep].number
	metadata.title = '选集 · ' .. (number and ('第' .. tostring(number) .. '集 / ') or '')
		.. '共' .. tostring(count) .. '集'
	metadata.search_button = true
	metadata.search_placeholder = '输入集数或标题'
	return selected_index, metadata
end

return playlist_search
