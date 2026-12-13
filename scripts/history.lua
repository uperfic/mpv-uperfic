-- Copyright (c) 2022, Eisa AlAwadhi
-- License: BSD 2-Clause License
-- Creator: Eisa AlAwadhi
-- Project: SimpleHistory
-- Version: 1.1.6

local o = {
---------------------------USER CUSTOMIZATION SETTINGS---------------------------
--These settings are for users to manually change some options.
--Changes are recommended to be made in the script-opts directory.

	-----Script Settings----
	toggle_idlescreen = false, --hides OSC idle screen message when opening and closing menu (could cause unexpected behavior if multiple scripts are triggering osc-idlescreen off)
	resume_offset = -0.65, --change to 0 so item resumes from the exact position, or decrease the value so that it gives you a little preview before loading the resume point
	osd_messages = true, --true is for displaying osd messages when actions occur. Change to false will disable all osd messages generated from this script
	mark_history_as_chapter = false, --true is for marking the time as a chapter. false disables mark as chapter behavior.
	invert_history_blacklist = false, --true so that blacklist becomes a whitelist, resulting in stuff such as paths / websites that are added to history_blacklist to be saved into history
	history_blacklist=[[
	[""]
	]], --Paths / URLs / Websites / Files / Protocols / Extensions, that wont be added to history automatically, e.g.: ["c:\\users\\eisa01\\desktop", "c:\\users\\eisa01\\desktop\\*", "c:\\temp\\naruto-01.mp4", "youtube.com", "https://dailymotion.com/", "avi", "https://www.youtube.com/watch?v=e8YBesRKq_U", ".jpeg", "magnet:", "https://", "ftp"]
	open_list_keybind=[[
	[ ["h", "all"], ["H", "all"], ["r", "recents"], ["R", "recents"] ]
	]], --Keybind that will be used to open the list along with the specified filter. Available filters: 'all', 'recents', 'distinct', 'protocols', 'fileonly', 'titleonly', 'timeonly', 'keywords'.
	list_filter_jump_keybind=[[
	[ ["h", "all"], ["H", "all"], ["r", "recents"], ["R", "recents"], ["d", "distinct"], ["D", "distinct"], ["f", "fileonly"], ["F", "fileonly"] ]
	]], --Keybind that is used while the list is open to jump to the specific filter (it also enables pressing a filter keybind twice to close list). Available fitlers: 'all', 'recents', 'distinct', 'protocols', 'fileonly', 'titleonly', 'timeonly', 'keywords'.
	
	-----Logging Settings-----
	log_path = '/:dir%mpvconf%/state', --Change to '/:dir%script%' for placing it in the same directory of script, OR change to '/:dir%mpvconf%' for mpv portable_config directory. OR write any variable using '/:var' then the variable '/:var%APPDATA%' you can use path also, such as: '/:var%APPDATA%\\mpv' OR '/:var%HOME%/mpv' OR specify the absolute path , e.g.: 'C:\\Users\\Eisa01\\Desktop\\'
	log_file = 'recent.jsonl', --name+extension of the JSONL file that will be used to store playback events
	date_format = '%A/%B %d/%m/%Y %X', --Date format in the log (see lua date formatting), e.g.:'%d/%m/%y %X' or '%d/%b/%y %X'
	file_title_logging = 'protocols', --Change between 'all', 'protocols', 'none'. This option will store the media title in log file, it is useful for websites / protocols because title cannot be parsed from links alone
	logging_protocols=[[
	["://", "magnet:"]
	]], --add above (after a comma) any protocol you want its title to be stored in the log file. This is valid only for (file_title_logging = 'protocols' or file_title_logging = 'all')
	prefer_filename_over_title = 'local', --Prefers to log filename over filetitle. Select between 'local', 'protocols', 'all', and 'none'. 'local' prefer filenames for videos that are not protocols. 'protocols' will prefer filenames for protocols only. 'all' will prefer filename over filetitle for both protocols and not protocols videos. 'none' will always use filetitle instead of filename
	same_entry_limit = 1, --Limit saving entries with same path: -1 for unlimited, 0 will always update entries of same path, e.g. value of 3 will have the limit of 3 then it will start updating old values on the 4th entry.

	-----Resume Settings (merged from auto-save-state / watch_later)-----
	save_interval = 60, --Seconds between periodic resume saves; 0 disables the timer (pause/seek/unload still save)
	percent_pos = 99, --Treat playback as finished at this percentage; next open starts from the beginning
	defer_while_playing = true, --Do not write during active playback; save after pause settles or on unload
	safe_pause_delay = 0.25, --Seconds to wait after pause before saving, avoiding jitter from the pause moment
	save_on_seek = true, --Write the new position shortly after a user seek, even while playing (debounced)
	seek_save_delay = 2, --Seconds to wait after the last seek before saving
	auto_resume = true, --Restore the last position on open; false disables automatic resume

	-----List Settings-----
	loop_through_list = false, --true is for going up on the first item loops towards the last item and vise-versa. false disables this behavior.
	list_middle_loader = true, --false is for more items to show, then u must reach the end. true is for new items to show after reaching the middle of list.
	show_paths = false, --Show file paths instead of media-title
	show_item_number = true, --Show the number of each item before displaying its name and values.
	slice_longfilenames = false, --Change to true or false. Slices long filenames per the amount specified below
	slice_longfilenames_amount = 55, --Amount for slicing long filenames
	list_show_amount = 10, --Change maximum number to show items at once
	quickselect_0to9_keybind = true, --Keybind entries from 0 to 9 for quick selection when list is open (list_show_amount = 10 is maximum for this feature to work)
	main_list_keybind_twice_exits = true, --Will exit the list when double tapping the main list, even if the list was accessed through a different filter.
	search_not_typing_smartly = true, --To smartly set the search as not typing (when search box is open) without needing to press ctrl+enter.
	search_behavior = 'any', --'specific' to find a match of either a date, title, path / url, time. 'any' to find any typed search based on combination of date, title, path / url, and time. 'any-notime' to find any typed search based on combination of date, title, and path / url, but without looking for time (this is to reduce unwanted results).
	
	-----Filter Settings------
	--available filters: "all" to display all the items. Or "recents" to display recently added items to log without duplicate. Or "distinct" to show recent saved entries for files in different paths. Or "fileonly" to display files saved without time. Or "timeonly" to display files that have time only. Or "keywords" to display files with matching keywords specified in the configuration. Or "playing" to show list of current playing file.
	filters_and_sequence=[[
	["all", "recents", "distinct", "protocols", "playing", "fileonly", "titleonly", "keywords"]
	]], --Jump to the following filters and in the shown sequence when navigating via left and right keys. You can change the sequence and delete filters that are not needed.
	next_filter_sequence_keybind=[[
	["RIGHT", "MBTN_FORWARD"]
	]], --Keybind that will be used to go to the next available filter based on the filters_and_sequence
	previous_filter_sequence_keybind=[[
	["LEFT", "MBTN_BACK"]
	]], --Keybind that will be used to go to the previous available filter based on the filters_and_sequence
	loop_through_filters = true, --true is for bypassing the last filter to go to first filter when navigating through filters using arrow keys, and vice-versa. false disables this behavior.
	keywords_filter_list=[[
	[""]
	]], --Create a filter out of your desired 'keywords', e.g.: youtube.com will filter out the videos from youtube. You can also insert a portion of filename or title, or extension or a full path / portion of a path. e.g.: ["youtube.com", "mp4", "naruto", "c:\\users\\eisa01\\desktop"]

	-----Sort Settings------
	--available sort: 'added-asc' is for the newest added item to show first. Or 'added-desc' for the newest added to show last. Or 'alphanum-asc' is for A to Z approach with filename and episode number lower first. Or 'alphanum-desc' is for its Z to A approach. Or 'time-asc', 'time-desc' to sort the list based on time.
	list_default_sort = 'added-asc', --the default sorting method for all the different filters in the list. select between 'added-asc', 'added-desc', 'time-asc', 'time-desc', 'alphanum-asc', 'alphanum-desc'
	list_filters_sort=[[
	[ ]
	]], --Default sort for specific filters, e.g.: [ ["all", "alphanum-asc"], ["playing", "added-desc"] ]
	list_cycle_sort_keybind=[[
	["alt+s", "alt+S"]
	]], --Keybind to cycle through the different available sorts when list is open

	-----List Design Settings-----
	list_alignment = 7, --The alignment for the list, uses numpad positions choose from 1-9 or 0 to disable. e,g.:7 top left alignment, 8 top middle alignment, 9 top right alignment.	
	text_time_type = 'duration', --The time type for items on the list. Select between 'duration', 'length', 'remaining'.
	time_seperator = ' 🕒 ', --Time seperator that will be used before the time
	list_sliced_prefix = '...\\h\\N\\N', --The text that indicates there are more items above. \\N is for new line. \\h is for hard space.
	list_sliced_suffix = '...', --The text that indicates there are more items below.
	quickselect_0to9_pre_text = false, --true enables pre text for showing quickselect keybinds before the list. false to disable
	text_color = 'ffffff', --Text color for list in BGR hexadecimal
	text_scale = 50, --Font size for the text of list
	text_border = 0.7, --Black border size for the text of list
	text_cursor_color = 'ffbf7f', --Text color of current cursor position in BGR hexadecimal
	text_cursor_scale = 50, --Font size for text of current cursor position in list
	text_cursor_border = 0.7, --Black border size for text of current cursor position in list
	text_highlight_pre_text = '✅ ', --Pre text for highlighted multi-select item
	search_color_typing = 'ffffaa', --Search color when in typing mode
	search_color_not_typing = '00bfff', --Search color when not in typing mode and it is active
	header_color = '00bfff', --Header color in BGR hexadecimal
	header_scale = 55, --Header text size for the list
	header_border = 0.8, --Black border size for the Header of list
	header_text = '⌛ History [%cursor%/%total%]%prehighlight%%highlight%%afterhighlight%%prelistduration%%listduration%%afterlistduration%%prefilter%%filter%%afterfilter%%presort%%sort%%aftersort%%presearch%%search%%aftersearch%', --Text to be shown as header for the list
	--Available header variables: %cursor%, %total%, %highlight%, %filter%, %search%, %listduration%, %listlength%, %listremaining%
	--User defined text that only displays if a variable is triggered: %prefilter%, %afterfilter%, %prehighlight%, %afterhighlight% %presearch%, %aftersearch%, %prelistduration%, %afterlistduration%, %prelistlength%, %afterlistlength%, %prelistremaining%, %afterlistremaining%
	--Variables explanation: %cursor: displays the number of cursor position in list. %total: total amount of items in current list. %highlight%: total number of highlighted items.  %filter: shows the filter name, %search: shows the typed search. Example of user defined text that only displays if a variable is triggered of user: %prefilter: user defined text before showing filter, %afterfilter: user defined text after showing filter.
	header_sort_hide_text = 'added-asc',--Sort method that is hidden from header when using %sort% variable
	header_sort_pre_text = ' \\{',--Text to be shown before sort in the header, when using %presort%
	header_sort_after_text = '}',--Text to be shown after sort in the header, when using %aftersort%
	header_filter_pre_text = ' [Filter: ', --Text to be shown before filter in the header, when using %prefilter%
	header_filter_after_text = ']', --Text to be shown after filter in the header, when using %afterfilter%
	header_search_pre_text = '\\h\\N\\N[Search=', --Text to be shown before search in the header, when using %presearch%
	header_search_after_text = '..]', --Text to be shown after search in the header, when using %aftersearch%
	header_highlight_pre_text = '✅', --Text to be shown before total highlighted items of displayed list in the header
	header_highlight_after_text = '', --Text to be shown after total highlighted items of displayed list in the header
	header_list_duration_pre_text = ' 🕒 ', --Text to be shown before playback total duration of displayed list in the header
	header_list_duration_after_text = '', --Text to be shown after playback total duration of displayed list in the header
	header_list_length_pre_text = ' 🕒 ', --Text to be shown before playback total duration of displayed list in the header
	header_list_length_after_text = '', --Text to be shown after playback total duration of displayed list in the header
	header_list_remaining_pre_text = ' 🕒 ', --Text to be shown before playback total duration of displayed list in the header
	header_list_remaining_after_text = '', --Text to be shown after playback total duration of displayed list in the header
	
	-----Time Format Settings-----
	--in the first parameter, you can define from the available styles: default, hms, hms-full, timestamp, timestamp-concise "default" to show in HH:MM:SS.sss format. "hms" to show in 1h 2m 3.4s format. "hms-full" is the same as hms but keeps the hours and minutes persistent when they are 0. "timestamp" to show the total time as timestamp 123456.700 format. "timestamp-concise" shows the total time in 123456.7 format (shows and hides decimals depending on availability).
	--in the second parameter, you can define whether to show milliseconds, round them or truncate them. Available options: 'truncate' to remove the milliseconds and keep the seconds. 0 to remove the milliseconds and round the seconds. 1 or above is the amount of milliseconds to display. The default value is 3 milliseconds.
	--in the third parameter you can define the seperator between hour:minute:second. "default" style is automatically set to ":", "hms", "hms-full" are automatically set to " ". You can define your own. Some examples: ["default", 3, "-"],["hms-full", 5, "."],["hms", "truncate", ":"],["timestamp-concise"],["timestamp", 0],["timestamp", "truncate"],["timestamp", 5]
	osd_time_format=[[
	["default", "truncate"]
	]],
	list_time_format=[[
	["default", "truncate"]
	]],
	header_duration_time_format=[[
	["hms", "truncate", ":"]
	]],
	header_length_time_format=[[
	["hms", "truncate", ":"]
	]],
	header_remaining_time_format=[[
	["hms", "truncate", ":"]
	]],

	-----List Keybind Settings-----
	--Add below (after a comma) any additional keybind you want to bind. Or change the letter inside the quotes to change the keybind
	--Example of changing and adding keybinds: --From ["b", "B"] To ["b"]. --From [""] to ["alt+b"]. --From [""] to ["a" "ctrl+a", "alt+a"]
	list_move_up_keybind=[[
	["UP", "WHEEL_UP"]
	]], --Keybind that will be used to navigate up on the list
	list_move_down_keybind=[[
	["DOWN", "WHEEL_DOWN"]
	]], --Keybind that will be used to navigate down on the list
	list_page_up_keybind=[[
	["PGUP"]
	]], --Keybind that will be used to go to the first item for the page shown on the list
	list_page_down_keybind=[[
	["PGDWN"]
	]], --Keybind that will be used to go to the last item for the page shown on the list
	list_move_first_keybind=[[
	["HOME"]
	]], --Keybind that will be used to navigate to the first item on the list
	list_move_last_keybind=[[
	["END"]
	]], --Keybind that will be used to navigate to the last item on the list
	list_highlight_move_keybind=[[
	["SHIFT"]
	]], --Keybind that will be used to highlight while pressing a navigational keybind, keep holding shift and then press any navigation keybind, such as: up, down, home, pgdwn, etc..
	list_highlight_all_keybind=[[
	["ctrl+a", "ctrl+A"]
	]], --Keybind that will be used to highlight all displayed items on the list
	list_unhighlight_all_keybind=[[
	["ctrl+d", "ctrl+D"]
	]], --Keybind that will be used to remove all currently highlighted items from the list
	list_select_keybind=[[
	["ENTER", "MBTN_MID"]
	]], --Keybind that will be used to load entry based on cursor position
	list_add_playlist_keybind=[[
	["CTRL+ENTER"]
	]], --Keybind that will be used to add entry to playlist based on cursor position
	list_add_playlist_highlighted_keybind=[[
	["SHIFT+ENTER"]
	]], --Keybind that will be used to add all highlighted entries to playlist
	list_close_keybind=[[
	["ESC", "MBTN_RIGHT"]
	]], --Keybind that will be used to close the list (closes search first if it is open)
	list_delete_keybind=[[
	["DEL"]
	]], --Keybind that will be used to delete the entry based on cursor position
	list_delete_highlighted_keybind=[[
	["SHIFT+DEL"]
	]], --Keybind that will be used to delete all highlighted entries from the list
	list_search_activate_keybind=[[
	["ctrl+f", "ctrl+F"]
	]], --Keybind that will be used to trigger search
	list_search_not_typing_mode_keybind=[[
	["ALT+ENTER"]
	]], --Keybind that will be used to exit typing mode of search while keeping search open
	list_ignored_keybind=[[
	["B", "b", "k", "K", "c", "C"]
	]], --Keybind thats are ignored when list is open

---------------------------END OF USER CUSTOMIZATION SETTINGS---------------------------
}

(require 'mp.options').read_options(o)
-- UI-only template; paths, filters and bookmark group identities stay unchanged.
o.header_text = dofile(require("mp").command_native({"expand-path", "~~/script-modules/uperfic-i18n.lua"})).t(o.header_text)
local utils = require 'mp.utils'
local msg = require 'mp.msg'
local i18n = dofile(mp.command_native({'expand-path', '~~/script-modules/uperfic-i18n.lua'}))

o.history_blacklist = utils.parse_json(o.history_blacklist)
o.filters_and_sequence = utils.parse_json(o.filters_and_sequence)
o.keywords_filter_list = utils.parse_json(o.keywords_filter_list)
o.list_filters_sort = utils.parse_json(o.list_filters_sort)
o.logging_protocols = utils.parse_json(o.logging_protocols)
o.osd_time_format = utils.parse_json(o.osd_time_format)
o.list_time_format = utils.parse_json(o.list_time_format)
o.header_duration_time_format = utils.parse_json(o.header_duration_time_format)
o.header_length_time_format = utils.parse_json(o.header_length_time_format)
o.header_remaining_time_format = utils.parse_json(o.header_remaining_time_format)
o.list_move_up_keybind = utils.parse_json(o.list_move_up_keybind)
o.list_move_down_keybind = utils.parse_json(o.list_move_down_keybind)
o.list_page_up_keybind = utils.parse_json(o.list_page_up_keybind)
o.list_page_down_keybind = utils.parse_json(o.list_page_down_keybind)
o.list_move_first_keybind = utils.parse_json(o.list_move_first_keybind)
o.list_move_last_keybind = utils.parse_json(o.list_move_last_keybind)
o.list_highlight_move_keybind = utils.parse_json(o.list_highlight_move_keybind)
o.list_highlight_all_keybind = utils.parse_json(o.list_highlight_all_keybind)
o.list_unhighlight_all_keybind = utils.parse_json(o.list_unhighlight_all_keybind)
o.list_cycle_sort_keybind = utils.parse_json(o.list_cycle_sort_keybind)
o.list_select_keybind = utils.parse_json(o.list_select_keybind)
o.list_add_playlist_keybind = utils.parse_json(o.list_add_playlist_keybind)
o.list_add_playlist_highlighted_keybind = utils.parse_json(o.list_add_playlist_highlighted_keybind)
o.list_close_keybind = utils.parse_json(o.list_close_keybind)
o.list_delete_keybind = utils.parse_json(o.list_delete_keybind)
o.list_delete_highlighted_keybind = utils.parse_json(o.list_delete_highlighted_keybind)
o.list_search_activate_keybind = utils.parse_json(o.list_search_activate_keybind)
o.list_search_not_typing_mode_keybind = utils.parse_json(o.list_search_not_typing_mode_keybind)
o.next_filter_sequence_keybind = utils.parse_json(o.next_filter_sequence_keybind)
o.previous_filter_sequence_keybind = utils.parse_json(o.previous_filter_sequence_keybind)
o.open_list_keybind = utils.parse_json(o.open_list_keybind)
o.list_filter_jump_keybind = utils.parse_json(o.list_filter_jump_keybind)
o.list_ignored_keybind = utils.parse_json(o.list_ignored_keybind)

local is_windows = package.config:sub(1, 1) == "\\" -- detect path separator, windows uses backslashes

if o.log_path:match('^/:dir%%mpvconf%%') then
	o.log_path = o.log_path:gsub('/:dir%%mpvconf%%', mp.find_config_file('.'))
elseif o.log_path:match('^/:dir%%script%%') then
	o.log_path = o.log_path:gsub('/:dir%%script%%', mp.find_config_file('scripts'))
elseif o.log_path:match('^/:var%%(.*)%%') then
	local os_variable = o.log_path:match('/:var%%(.*)%%')
	o.log_path = o.log_path:gsub('/:var%%(.*)%%', os.getenv(os_variable))
end
local log_fullpath = utils.join_path(o.log_path, o.log_file)

--create log_path if it doesn't exist
local log_path = utils.split_path(log_fullpath)
if utils.readdir(log_path) == nil then
	local is_windows = package.config:sub(1, 1) == "\\"
	local windows_args = { 'powershell', '-NoProfile', '-Command', 'mkdir', string.format("\"%s\"", log_path) }
	local unix_args = { 'mkdir', '-p', log_path }
	local args = is_windows and windows_args or unix_args
	local res = mp.command_native({name = "subprocess", capture_stdout = true, playback_only = false, args = args})
	if res.status ~= 0 then
		msg.error("Failed to create log_path save directory "..log_path..". Error: "..(res.error or "unknown"))
		return
	end
end

local protocols = {'https?:', 'magnet:', 'rtmps?:', 'smb:', 'ftps?:', 'sftp:'}

local autosaved_entry = false
local autosaved_line, last_written_line
local filePath, fileTitle, fileLength
local current_iptv_live = false
local history_loading_entry, history_loaded_entry
local history_loading_iptv = false
local history_redirect_entries = {}
local function iptv_user_string(name)
	local value = mp.get_property_native('user-data/iptv/' .. name, '')
	if type(value) ~= 'string' then value = tostring(value or '') end
	if #value >= 2 and value:sub(1, 1) == '"' and value:sub(-1) == '"' then
		value = value:sub(2, -2)
	end
	return value
end
local function is_iptv_live_path(path)
	if mp.get_property_native('user-data/iptv/live') ~= true then return false end
	local channel = iptv_user_string('channel-url')
	return channel ~= '' and path ~= nil and tostring(path) == channel
end
local seekTime = 0
local logTime = 0 --1.3# use logTime since seekTime is used in multiple places
local normalize_path = nil

-- Resume state (owned by this script since watch_later was retired).
local resume = {
	pending = false, -- a local file finished loading and may need a seek
	suppress = false, -- the next load already received an explicit start (history menu)
	finished = false, -- set by the on_unload hook, read by end-file
	pending_save = false,
	timer = nil,
	safe_timer = nil,
}
local track_state = {aid = nil, sid = nil}

-- One lock covers the complete read/modify/write operation, including nested
-- slot/group edits. UI success messages are released only after durable commit.
local persistence = assert(dofile(mp.command_native({'expand-path', '~~/script-modules/uperfic-persistence.lua'})))
local log_format = dofile(mp.command_native({'expand-path', '~~/script-modules/simple-log-format.lua'}))
local bookmark_store = dofile(mp.command_native({'expand-path', '~~/script-modules/bookmark-store.lua'}))
local log_transaction
local count_log_args = select
local original_info = msg.info
local function log_effect(fn, ...)
	if log_transaction then
		local args = {n = count_log_args('#', ...), ...}
		log_transaction.effects[#log_transaction.effects + 1] = function()
			fn(unpack(args, 1, args.n))
		end
	else fn(...) end
end
local function log_info(...) log_effect(original_info, ...) end
local function decode_history_record(line)
	return log_format.decode(line)
end

local function encode_history_record(record)
	return log_format.encode(record)
end

local function history_view(record, raw_line, sequence)
	local name, directory = record.title, nil
	if not name then
		directory, name = record.path:match('^(.-)([^\\/]-)%.([^\\/%.]-)%.?$')
	end
	return {
		found_path = record.path,
		found_time = tostring(record.time),
		found_name = name,
		found_title = record.title,
		found_line = raw_line,
		found_sequence = sequence,
		found_directory = directory,
		found_datetime = record.date,
		found_epoch = tonumber(record.epoch),
		found_length = tostring(record.length),
		found_remaining = record.length - record.time,
	}
end

local function read_log_bytes()
	if log_transaction then return log_transaction.bytes end
	local bytes, err, code = persistence.read(log_fullpath)
	if not bytes and code ~= 'missing' then msg.error('Could not read log: ' .. tostring(err)) end
	return bytes
end
local function replace_log_entries(entries)
	assert(log_transaction, 'Log modification outside a transaction')
	local lines = {}
	for _, entry in ipairs(entries or {}) do lines[#lines + 1] = entry.found_line .. log_transaction.newline end
	log_transaction.bytes = table.concat(lines)
end
local function append_log_line(line)
	assert(log_transaction, 'Log append outside a transaction')
	local bytes = log_transaction.bytes
	if bytes ~= '' and bytes:sub(-1) ~= '\n' then bytes = bytes .. log_transaction.newline end
	log_transaction.bytes = bytes .. line .. log_transaction.newline
end
local function sanitize_log_bytes(bytes)
	if bytes == '' then return bytes, 0 end
	local kept, dropped = {}, 0
	for line in (bytes .. (bytes:sub(-1) == '\n' and '' or '\n')):gmatch('(.-)\n') do
		line = line:gsub('\r$', '')
		if line ~= '' then
			if decode_history_record(line) then
				kept[#kept + 1] = line
			else
				dropped = dropped + 1
			end
		end
	end
	if dropped == 0 then return bytes, 0 end
	return table.concat(kept, '\n') .. (#kept > 0 and '\n' or ''), dropped
end
local function mutate_log(fn, ...)
	if log_transaction then return fn(...) end
	local args = {n = count_log_args('#', ...), ...}
	local state = {filePath = filePath, fileTitle = fileTitle, fileLength = fileLength, seekTime = seekTime, autosaved_entry = autosaved_entry, autosaved_line = autosaved_line, last_written_line = last_written_line}
	local result, effects
	local dropped_rows = 0
	local ok, err = persistence.update(log_fullpath, function(bytes)
		-- A single unparseable line used to abort every later save (the file became
		-- read-only). Strip invalid rows here: the transaction then rewrites the
		-- file without them, and the rest of the history keeps working.
		bytes, dropped_rows = sanitize_log_bytes(bytes or '')
		log_transaction = {bytes = bytes, newline = '\n', effects = {}, identities = {}}
		local worked, failure = pcall(function()
			result = {fn(unpack(args, 1, args.n))}
		end)
		if not worked then return nil, failure end
		effects = log_transaction.effects
		return log_transaction.bytes
	end)
	log_transaction = nil
	if ok and dropped_rows > 0 then
		msg.warn('history: dropped ' .. dropped_rows .. ' malformed row(s)')
	end
	if not ok then
		filePath = state.filePath
		fileTitle = state.fileTitle
		fileLength = state.fileLength
		seekTime = state.seekTime
		autosaved_entry = state.autosaved_entry
		autosaved_line = state.autosaved_line
		last_written_line = state.last_written_line
		msg.error('Could not save log; existing data was kept: ' .. tostring(err))
		if o.osd_messages then original_osd_message('Save failed; existing history/bookmarks were kept', 4) end
		return nil, err
	end
	for _, effect in ipairs(effects or {}) do effect() end
	-- Existing void functions stay usable as callbacks; callers may now check the
	-- first result before setting autosaved state or reporting success.
	if result and result[1] ~= nil then return unpack(result) end
	return true
end
local function log_mutator(fn, requires_file)
	return function(...)
		if requires_file and not filePath then return fn(...) end
		return mutate_log(fn, ...)
	end
end


function starts_protocol(tab, val)
	for index, element in ipairs(tab) do
		if string.find(val, element) then
			 		return true
		end
	end
	return false
end

function contain_value(tab, val)
	if not tab then return msg.error('check value passed') end
	if not val then return msg.error('check value passed') end
	
	for index, value in ipairs(tab) do
		if value.match(string.lower(val), string.lower(value)) then
			return true
		end
	end
	
	return false
end

function has_value(tab, val, array2d)
	if not tab then return msg.error('check value passed') end
	if not val then return msg.error('check value passed') end
	if not array2d then
		for index, value in ipairs(tab) do
			if string.lower(value) == string.lower(val) then
				return true
			end
		end
	end
	if array2d then
		for i=1, #tab do
			if tab[i] and string.lower(tab[i][array2d]) == string.lower(val) then
				return true
			end
		end
	end
	
	return false
end

function file_exists(name)
	if type(name) ~= "string" or name == "" then return false end
	local f = io.open(name, "r")
	if f ~= nil then io.close(f) return true else return false end
end

function format_time(seconds, sep, decimals, style)
	local function divmod (a, b)
		return math.floor(a / b), a % b
	end
	decimals = decimals == nil and 3 or decimals
	
	local s = seconds
	local h, s = divmod(s, 60*60)
	local m, s = divmod(s, 60)

	if decimals == 'truncate' then
		s = math.floor(s)
		decimals = 0
		if style == 'timestamp' then
			seconds = math.floor(seconds)
		end
	end
	
	if not style or style == '' or style == 'default' then
		local second_format = string.format("%%0%d.%df", 2+(decimals > 0 and decimals+1 or 0), decimals)
		sep = sep and sep or ":"
		return string.format("%02d"..sep.."%02d"..sep..second_format, h, m, s)
	elseif style == 'hms' or style == 'hms-full' then
	  sep = sep ~= nil and sep or " "
	  if style == 'hms-full' or h > 0 then
		return string.format("%dh"..sep.."%dm"..sep.."%." .. tostring(decimals) .. "fs", h, m, s)
	  elseif m > 0 then
		return string.format("%dm"..sep.."%." .. tostring(decimals) .. "fs", m, s)
	  else
		return string.format("%." .. tostring(decimals) .. "fs", s)
	  end
	elseif style == 'timestamp' then
		return string.format("%." .. tostring(decimals) .. "f", seconds)
	elseif style == 'timestamp-concise' then
		return seconds
	end
end

function normalize(path)
    if normalize_path ~= nil then
        if normalize_path then
            path = mp.command_native({"normalize-path", path})
        else
            local directory = mp.get_property("working-directory", "")
            path = utils.join_path(directory, path:gsub('^%.[\\/]',''))
            if is_windows then path = path:gsub("\\", "/") end
        end
        return path
    end

    normalize_path = false

    local commands = mp.get_property_native("command-list", {})
    for _, command in ipairs(commands) do
        if command.name == "normalize-path" then
            normalize_path = true
            break
        end
    end
    return normalize(path)
end

local function is_online_live()
	return mp.get_property_native('user-data/online-media/content-type', '') == 'live'
end

function get_file()
	function hex_to_char(x)
		return string.char(tonumber(x, 16))
	end

	local path = mp.get_property('path')

	-- 处理光盘播放模式（bd:// / dvd://）：
	-- 注意：光盘协议下 path 可能为 nil（最常见的情况！）、bd://、dvd:// 或原始路径
	-- 优先通过 auto_iso_loader 暴露的 user-data 获取，兜底通过 bluray-device/dvd-device
	local iso_original_path = mp.get_property_native("user-data/auto-iso-loader/original-path")
	if utils.shared_script_property_get then
		iso_original_path = iso_original_path or utils.shared_script_property_get("auto-iso-loader-original-path")
	end

	local bd_dev = mp.get_property("bluray-device") or ""
	local dvd_dev = mp.get_property("dvd-device") or ""

	if iso_original_path and iso_original_path ~= "" then
		-- 方案 A：auto_iso_loader.lua 传的原始路径（最优先）
		path = iso_original_path
	elseif path and (path:find("bd://") or path:find("dvd://")) then
		-- 方案 B：path 是光盘协议，从设备属性取真实路径
		if path:find("bd://") and bd_dev ~= "" then
			path = bd_dev
		elseif path:find("dvd://") and dvd_dev ~= "" then
			path = dvd_dev
		else
			return
		end
	elseif bd_dev:lower():match("%.iso$") then
		-- 方案 C：path 为 nil（光盘协议常见情况），用蓝光设备路径
		path = bd_dev
	elseif dvd_dev:lower():match("%.iso$") then
		path = dvd_dev
	elseif not path then
		-- path 为 nil 且设备无法确定 → 放弃
		return
	elseif path:find("dvb://") or path:find("cdda://") then
		return
	end

	if not path:match('^%a[%a%d-_]+://') then path = normalize(path) end
	
	local length = is_online_live() and 0 or (mp.get_property_number('duration') or 0)
	
	local title = mp.get_property('media-title'):gsub("\"", "")
	
	
	if starts_protocol(o.logging_protocols, path) and o.prefer_filename_over_title == 'protocols' then
		title = mp.get_property('filename'):gsub("\"", "")
	elseif not starts_protocol(o.logging_protocols, path) and o.prefer_filename_over_title == 'local' then
		title = mp.get_property('filename'):gsub("\"", "")
	elseif o.prefer_filename_over_title == 'all' then
		title = mp.get_property('filename'):gsub("\"", "")
	end
	
	title = title:gsub('%%(%x%x)', hex_to_char)
	return path, title, length
end

---------Start of LogManager---------
--LogManager (Read and Format the List from Log)--
function read_log_table()
	local bytes = read_log_bytes()
	if not bytes then return nil end
	local contents = {}
	if bytes == '' then return contents end
	local sequence, dropped = 0, 0
	for line in (bytes .. (bytes:sub(-1) == '\n' and '' or '\n')):gmatch('(.-)\n') do
		line = line:gsub('\r$', '')
		if line ~= '' then
			local record = decode_history_record(line)
			if record then
				sequence = sequence + 1
				contents[#contents + 1] = history_view(record, line, sequence)
			else
				dropped = dropped + 1
			end
		end
	end
	if dropped > 0 then msg.warn('history: skipped ' .. dropped .. ' invalid history row(s)') end
	return contents
end

function delete_log_entry_specific(target_index, target_path, target_time, target_line)
	local trigger_delete = false
	local entries = read_log_table()
	if not entries or not entries[1] then return end
	if target_line then
		local found
		for i, entry in ipairs(entries) do
			if entry.found_line == target_line then
				if found then error('The automatic history entry is ambiguous; existing data was kept') end
				found = i
			end
		end
		if not found then return end
		target_index = found
	elseif target_index == 'last' then target_index = #entries end
	if not target_index or not entries[target_index] then return end
	
	if target_index and target_path and target_time then
		if entries[target_index].found_path == target_path and tonumber(entries[target_index].found_time) == target_time then
			table.remove(entries, target_index)
			trigger_delete = true
		end
	elseif target_index and target_path and not target_time then
		if entries[target_index].found_path == target_path then
			table.remove(entries, target_index)
			trigger_delete = true
		end
	elseif target_index and target_time and not target_path then
		if tonumber(entries[target_index].found_time) == target_time then
			table.remove(entries, target_index)
			trigger_delete = true
		end
	elseif target_index and not target_path and not target_time then
		table.remove(entries, target_index)
		trigger_delete = true
	end
	
	if not trigger_delete then return end
	replace_log_entries(entries)
end

function delete_log_entry(multiple, round, target_path, target_time, entry_limit)
	if not target_path then target_path = filePath end
	if not target_time then target_time = seekTime end
	local entries = read_log_table()
	if not entries or not entries[1] then return end
	local trigger_delete = false
	
	if not multiple then
		for i = #entries, 1, -1 do
			if not round then
				if entries[i].found_path == target_path and tonumber(entries[i].found_time) == target_time then
					table.remove(entries, i)
					trigger_delete = true
					break
				end
			else
				if entries[i].found_path == target_path and math.floor(tonumber(entries[i].found_time)) == target_time then
					table.remove(entries, i)
					trigger_delete = true
					break
				end
			end
		end
	else
		for i = #entries, 1, -1 do
			if not round then
				if entries[i].found_path == target_path and tonumber(entries[i].found_time) == target_time then
					table.remove(entries, i)
					trigger_delete = true
				end
			else
				if entries[i].found_path == target_path and math.floor(tonumber(entries[i].found_time)) == target_time then
					table.remove(entries, i)
					trigger_delete = true
				end
			end
		end
	end
	
	if entry_limit and entry_limit > -1 then
		local entries_found = 0
		for i = #entries, 1, -1 do
			if entries[i].found_path == target_path and entries_found < entry_limit then
				entries_found = entries_found + 1
			elseif entries[i].found_path == target_path and entries_found >= entry_limit then
				table.remove(entries,i)
				trigger_delete = true
			end
		end
	end
	
	if not trigger_delete then return end
	replace_log_entries(entries)
end

function history_blacklist_check()
	if not o.history_blacklist[1] or #o.history_blacklist == 1 and o.history_blacklist[1] == "" then return false end
	local invertable_return = {true, false}
	local blacklist_msg = 'File was not added to history because of blacklist'
	if o.invert_history_blacklist then 
		invertable_return = {false, true} 
		blacklist_msg = 'File was added to history because of whitelist'
	end
	
	if has_value(o.history_blacklist, filePath, nil) then
		log_info(blacklist_msg)
		return invertable_return[1]
	elseif not starts_protocol(protocols, filePath) then
		if has_value(o.history_blacklist, filePath:match('^(.-)([^\\/]-)%.([^\\/%.]-)%.?$'), nil) or 
		has_value(o.history_blacklist, filePath:match('^(.-)([^\\/]-)%.([^\\/%.]-)%.?$'):gsub('\\$', ''), nil) then
			log_info(blacklist_msg)
			return invertable_return[1]
		elseif has_value(o.history_blacklist, filePath:match('%.([^%.]+)$'), nil) or
		has_value(o.history_blacklist, "."..filePath:match('%.([^%.]+)$'), nil) then
			log_info(blacklist_msg)
			return invertable_return[1]
		else --1.1.2# check to add any subfolder after /* to blacklist. issue #70
			for i=1, #o.history_blacklist do --1.1.2# loop through blacklisted items, if the blacklist ends with * and it is a match after subbing of the current filePath then log it. #and additionally if it is the exact same path then ignore it.
				if string.lower(filePath):match(string.lower(o.history_blacklist[i])) and o.history_blacklist[i]:sub(-1,#o.history_blacklist[i]) == '*' and string.lower(o.history_blacklist[i]:sub(1,-2)) ~= string.lower(filePath):match("(.*[\\/])") then
					log_info(blacklist_msg)
					return invertable_return[1]
				end
			end
		end
	elseif starts_protocol(protocols, filePath) then
		if has_value(o.history_blacklist, filePath:match('(.-)(:)'), nil) or
		has_value(o.history_blacklist, filePath:match('(.-:)'), nil) or
		has_value(o.history_blacklist, filePath:match('(.-:/?/?)'), nil) then
			log_info(blacklist_msg)
			return invertable_return[1]
		elseif filePath:find('https?://') == 1 then
			local difchk_1, difchk_2 = filePath:match("(https?://)w?w?w?%.?([%w%.%:]*)")
			local different_check_temp = difchk_1..difchk_2
			local different_checks = {different_check_temp, filePath:match("https?://w?w?w?%.?([%w%.%:]*)"), filePath:match("https?://([%w%.%:]*)"), filePath:match("(https?://[%w%.%:]*)") }
			for i = 1, #different_checks do
				if different_checks[i] and has_value(o.history_blacklist, different_checks[i], nil)
				or different_checks[i]..'/' and has_value(o.history_blacklist, different_checks[i]..'/', nil) then
					log_info(blacklist_msg)
					return invertable_return[1]
				end
			end
		end
	end
	
	return invertable_return[2]
end

function mark_chapter()
	if not o.mark_history_as_chapter then return end
	
	local all_chapters = mp.get_property_native("chapter-list")
	local chapter_index = 0
	local chapters_time = {}
	
	for _, entry in ipairs(read_log_table() or {}) do
		if entry.found_path == filePath and tonumber(entry.found_time) > 0 then
			table.insert(chapters_time, tonumber(entry.found_time))
		end
	end
	if not chapters_time[1] then return end
	
	table.sort(chapters_time, function(a, b) return a < b end)
	
	for i = 1, #chapters_time do
		chapter_index = chapter_index + 1
		
		all_chapters[chapter_index] = {
			title = 'SimpleHistory ' .. chapter_index,
			time = chapters_time[i]
		}
	end
	
	table.sort(all_chapters, function(a, b) return a['time'] < b['time'] end)
	
	mp.set_property_native("chapter-list", all_chapters)
end

function write_log(target_time, update_seekTime, entry_limit)
	if not filePath then return end
	-- same_entry_limit is the total number of records kept per path: keep
	-- (limit - 1) old rows so the appended row lands exactly on the limit.
	local keep = tonumber(entry_limit) or 0
	if keep > 0 then keep = keep - 1 end
	local prev_seekTime = seekTime
	seekTime = (mp.get_property_number('time-pos') or 0)
	if target_time then
		seekTime = target_time
	end
	-- 直播历史只保存可重新解析的直播间网页地址，不保存短期 CDN
	-- 地址或没有意义的直播时间点。
	if is_online_live() then seekTime = 0 end
	if seekTime < 0 then seekTime = 0 end
	
	delete_log_entry(false, true, filePath, math.floor(seekTime), keep)

	local record = {
		date = os.date(o.date_format),
		epoch = os.time(),
		path = filePath,
		length = fileLength,
		time = seekTime,
	}
	if track_state.aid then record.aid = track_state.aid end
	if track_state.sid then record.sid = track_state.sid end
	if o.file_title_logging == 'all' or (o.file_title_logging == 'protocols' and starts_protocol(o.logging_protocols, filePath)) then
		record.title = fileTitle
	end

	local line = encode_history_record(record)
	append_log_line(line)
	last_written_line = line
	
	if not update_seekTime then
		seekTime = prev_seekTime
	end
end

function history_save(target_time)
	-- Never persist a 0-second entry. Failed/aborted loads can reach end-file
	-- without ever starting playback; those must not overwrite normal history.
	local target_number = tonumber(target_time)
	if target_number == nil or target_number <= 0 then return false end
	if filePath ~= nil then
		if history_blacklist_check() then
			return false
		end
		write_log(target_time, false, o.same_entry_limit)
		log_info('Added the below into history\n' .. fileTitle .. o.time_seperator .. format_time(target_number))
	else
		log_info("Failed to add into history")
	end
end

function history_fileonly_save()
	if filePath ~= nil then
		if history_blacklist_check() then
			return false
		end
		-- Do not downgrade an existing timed record to 0 while a new load is
		-- starting. end-file will replace it with the new position if playback
		-- actually starts; otherwise the previous timestamp stays useful.
		for _, entry in ipairs(read_log_table() or {}) do
			if entry.found_path == filePath and tonumber(entry.found_time) > 0 then
				return false
			end
		end
		write_log(0, false)
		log_info('Added the below into history\n' .. fileTitle .. o.time_seperator .. format_time(seekTime))
	else
		log_info("Failed to add into history, no file found")
	end
end

-- Keep complete user actions within one transaction. Nested helpers reuse it.
delete_log_entry_specific = log_mutator(delete_log_entry_specific)
delete_log_entry = log_mutator(delete_log_entry)
delete_log_entry_highlighted = log_mutator(delete_log_entry_highlighted)
delete_selected = log_mutator(delete_selected)
list_delete = log_mutator(list_delete)
write_log = log_mutator(write_log, true)
history_save = log_mutator(history_save, true)
history_fileonly_save = log_mutator(history_fileonly_save, true)

-- Keep the newest record for each media path. This also cleans duplicates left
-- by older configurations that allowed multiple entries per file.
local function compact_history_paths()
	local entries = read_log_table() or {}
	local seen, kept = {}, {}
	for i = #entries, 1, -1 do
		local path = entries[i].found_path
		if path and not seen[path] then
			seen[path] = true
			table.insert(kept, 1, entries[i])
		end
	end
	if #kept ~= #entries then
		mutate_log(function() replace_log_entries(kept) end)
	end
end
compact_history_paths()

---------Resume (replaces mpv watch_later and scripts/auto-save-state.lua)---------
local function passthrough_active()
	local format = mp.get_property('audio-out-params/format', '')
	return tostring(format):lower():find('spdif-', 1, true) == 1
end

local function safely_paused()
	return filePath ~= nil and mp.get_property_bool('pause', false)
		and not mp.get_property_bool('paused-for-cache', false)
end

-- Same guards as the retired auto-save-state.lua: an early EOF (cut-off file,
-- playback limits, ab-loop, live sources) must keep the saved position.
local function premature_eof(eof)
	if not eof or not filePath then return false end
	if filePath:find('^%a[%w.+-]-://') or filePath:find('^%a[%w.+-]-:%?') then return false end
	if not mp.get_property_bool('seekable', false)
		or not mp.get_property_bool('options/rebase-start-time', true)
		or mp.get_property('play-direction', 'forward') ~= 'forward'
		or mp.get_property('options/end', 'none') ~= 'none'
		or mp.get_property('options/length', 'none') ~= 'none'
		or mp.get_property('options/frames', 'all') ~= 'all'
		or mp.get_property_number('ab-loop-b') ~= nil then return false end
	local duration = mp.get_property_number('duration')
	local position = mp.get_property_number('time-pos')
	if not duration or not position or duration ~= duration or position ~= position
		or duration <= 0 or duration >= math.huge or position <= 0
		or position >= duration then return false end
	return position / duration * 100 < o.percent_pos and duration - position > 2
end

local function finished_playback()
	-- percent-pos ~= 0: at the very start (<1 frame, buffering, seek 0) percent
	-- is 0 and must never count as "finished", otherwise end-file would replace a
	-- valid resume point with time=0.
	local percent = mp.get_property_number('percent-pos')
	if percent and percent > 0 and percent >= o.percent_pos then return true end
	local eof = mp.get_property_bool('eof-reached', false)
	return eof and not premature_eof(eof)
end

local function find_resume_record(path)
	if not path then return nil end
	local newest
	for _, entry in ipairs(read_log_table() or {}) do
		if entry.found_path == path then newest = entry end
	end
	if not newest then return nil end
	local target = tonumber(newest.found_time) or 0
	local length = tonumber(newest.found_length) or 0
	if target <= 0 then return nil end
	if length > 0 and target >= length - 1 then return nil end
	return newest
end

local function apply_resume(path)
	local record = find_resume_record(path)
	if not record then return end
	local target = tonumber(record.found_time) or 0
	local length = tonumber(record.found_length) or 0
	local seek_to = math.max(0, target + (tonumber(o.resume_offset) or 0))
	if seek_to <= 0 then return end
	-- Restore track selection before seeking so the decoder picks them up with
	-- the resume frame instead of reloading afterwards.
	if record.aid then mp.set_property_number('aid', tonumber(record.aid)) end
	if record.sid then mp.set_property_number('sid', tonumber(record.sid)) end
	msg.verbose(string.format('resuming %s at %.2fs (target %.2f, length %.2f)',
		tostring(path), seek_to, target, length))
	mp.commandv('seek', tostring(seek_to), 'absolute', 'exact')
end

-- Persist the current position. Called by the periodic timer, pause observer,
-- playlist switches (script-message flush) and Q (flush-and-quit).
local function flush_position(force)
	if not filePath or current_iptv_live or is_online_live() then return false end
	if history_blacklist_check() then return false end
	if not mp.get_property_bool('seekable', false) then return false end
	local position = mp.get_property_number('time-pos')
	if not position or position <= 0 then return false end
	local length = mp.get_property_number('duration') or fileLength or 0
	if length > 0 and position / length * 100 >= o.percent_pos then return false end
	if not force and (passthrough_active() or o.defer_while_playing) and not safely_paused() then
		resume.pending_save = true
		return false
	end
	resume.pending_save = false
	write_log(position, false, o.same_entry_limit)
	return true
end

local function schedule_safe_save()
	if resume.safe_timer then resume.safe_timer:kill(); resume.safe_timer = nil end
	resume.safe_timer = mp.add_timeout(math.max(0, o.safe_pause_delay), function()
		resume.safe_timer = nil
		if resume.pending_save and safely_paused() then flush_position(true) end
	end)
end

local function handle_pause(_, paused)
	if paused then
		if resume.timer then resume.timer:stop() end
		schedule_safe_save()
	else
		if resume.safe_timer then resume.safe_timer:kill(); resume.safe_timer = nil end
		if resume.timer then resume.timer:resume() end
	end
end

mp.observe_property('aid', 'number', function(_, value) if value then track_state.aid = value end end)
mp.observe_property('sid', 'number', function(_, value) if value then track_state.sid = value end end)
mp.observe_property('pause', 'bool', handle_pause)

-- "seek 时保存": debounce seeks so a scrub doesn't write a row per keypress.
local seek_timer = nil
mp.register_event('seek', function()
	if not o.save_on_seek or not filePath then return end
	if seek_timer then seek_timer:kill() end
	seek_timer = mp.add_timeout(math.max(0.5, tonumber(o.seek_save_delay) or 2), function()
		seek_timer = nil
		flush_position(true)
	end)
end)

if o.save_interval > 0 then
	resume.timer = mp.add_periodic_timer(math.max(1, o.save_interval), function() flush_position(false) end)
end

mp.register_script_message('flush', function() flush_position(true) end)
mp.register_script_message('flush-and-quit', function()
	flush_position(true)
	mp.command('quit')
end)

mp.register_event('start-file', function(event)
    local id = event.playlist_entry_id
    local path = mp.get_property('path', '')
    for _, entry in ipairs(mp.get_property_native('playlist') or {}) do
        if entry.id == id then path = entry.filename; break end
    end
    history_loading_entry = id
    -- A new entry: decide whether history should restore the position (unless
    -- the menu already supplied an explicit start point).
    resume.pending = not resume.suppress
    resume.suppress = false
    if not o.auto_resume then resume.pending = false end
    resume.finished = false
    track_state.aid, track_state.sid = nil, nil
    if resume.pending and is_iptv_live_path(path) then resume.pending = false end
    -- The original channel URL is published before loadfile. Propagate an
    -- owned native redirect here, without waiting for another script worker
    -- to update channel-url for the child.
    local redirected = history_redirect_entries[id] == true
    history_loading_iptv = redirected or is_iptv_live_path(path)
    if redirected then history_redirect_entries[id] = nil else history_redirect_entries = {} end
end)

mp.register_event('file-loaded', function()
	filePath, fileTitle, fileLength = get_file()
	history_loaded_entry = history_loading_entry
	current_iptv_live = history_loading_iptv or is_iptv_live_path(filePath)
	if not current_iptv_live then
		mark_chapter()
		if resume.pending then
			resume.pending = false
			-- --start= / loadfile {start=} wins over the saved point. The option
			-- only exists by file-loaded time, not in start-file.
			local start_opt = mp.get_property('options/start')
			if not start_opt or start_opt == '' or not tonumber(start_opt) then apply_resume(filePath) end
		end
		if history_fileonly_save() then autosaved_entry, autosaved_line = true, last_written_line end
	end
end)

mp.add_hook('on_unload', 9, function()--1.1.3# get the LogTime only when using on_unload because big functions do not run fully in here
	logTime = (mp.get_property_number('time-pos') or 0)
end)
mp.add_hook('on_unload', 20, function()
	-- Decide once, before properties are torn down; end-file consumes this.
	resume.finished = finished_playback()
end)
mp.register_event('end-file', function(event)
    local id = event.playlist_entry_id
    if event.reason == 'redirect' and id == history_loading_entry
            and history_loading_iptv then
        local first = tonumber(event.playlist_insert_id)
        local count = tonumber(event.playlist_insert_num_entries) or 0
        if first and count > 0 then
            for child = first, first + count - 1 do history_redirect_entries[child] = true end
        end
    end
    -- Only the entry that actually reached file-loaded owns filePath/logTime.
    -- Failed loads must never reuse an earlier normal media's history record.
    if id == nil or id ~= history_loaded_entry then return end
    local should_save = not current_iptv_live
    if should_save then
        mutate_log(function()
            if autosaved_entry == true then delete_log_entry_specific('last', filePath, 0, autosaved_line) end
            if resume.finished then
                -- Finished files restart from 0 next time but stay in history.
                write_log(0, false, o.same_entry_limit)
            else
                history_save(logTime)
            end
        end)
    end
    resume.finished = false
    resume.pending_save = false
    history_loaded_entry = nil
    autosaved_entry, autosaved_line = false, nil
    logTime = 0
end)

mp.observe_property("idle-active", "bool", function(_, v)
	if v then --1.1.2# if idle is triggered
		filePath, fileTitle, fileLength = nil --1.1.2# set it back to nil if idle is triggered for better trash collection. issue #69
		-- Do not clear current_iptv_live here: loadfile replace can briefly
		-- report idle before the next file-loaded, which would let the old
		-- IPTV channel be written by end-file. file-loaded/end-file recompute it.
	end
end)

local function history_load_entry(path, start)
	local args = {'loadfile', path, 'replace', -1}
	if start and start > 0 then
		args[5] = {start = tostring(start)}
		-- The menu already supplies the position; skip the automatic resume.
		resume.suppress = true
	end
	mp.command_native(args)
end

local history_datetime_text
local parse_history_epoch
local filter_history_entries
local option_items

local recent_menu_type = 'history-recent'
local recent_filter = 'all'
local recent_sort = 'added-desc'
local recent_filter_labels = {
	all = i18n.t('全部'),
	recents = i18n.t('播放记录'),
	bookmarks = i18n.t('书签'),
	distinct = i18n.t('按目录去重'),
	fileonly = i18n.t('仅文件'),
	timeonly = i18n.t('仅进度'),
	titleonly = i18n.t('有标题'),
	protocols = i18n.t('网络协议'),
	keywords = i18n.t('关键词'),
	playing = i18n.t('当前播放'),
}
local recent_filter_choices = {
	'all', 'recents', 'bookmarks', 'distinct', 'fileonly', 'timeonly',
	'titleonly', 'protocols', 'keywords', 'playing',
}
local recent_sort_labels = {
	['added-asc'] = i18n.t('添加时间↑'),
	['added-desc'] = i18n.t('添加时间↓'),
	['time-asc'] = i18n.t('播放时间↑'),
	['time-desc'] = i18n.t('播放时间↓'),
	['alphanum-asc'] = i18n.t('文件名↑'),
	['alphanum-desc'] = i18n.t('文件名↓'),
}
local recent_sort_choices = {'added-desc', 'added-asc', 'time-desc', 'time-asc', 'alphanum-asc', 'alphanum-desc'}
-- 菜单项 value[4] 是快照的稳定键：uosc 搜索后会替换 menu.items，
-- 回调里的 event.index 变成过滤后的下标，不能再按全量下标查快照。
local recent_menu_snapshots = {}
local recent_remove_action = {name = 'remove', icon = 'delete', label = i18n.t('删除快照')}

local function recent_filter_items(current)
	local items = {}
	for _, choice in ipairs(recent_filter_choices) do
		items[#items + 1] = {
			title = (choice == current and '✓ ' or '') .. recent_filter_labels[choice],
			value = {'menu:recent-filter', choice},
		}
	end
	return items
end

local function recent_snapshot_from_history(entry)
	return {
		id = entry.found_line,
		source = 'recents',
		path = entry.found_path,
		title = entry.found_title or entry.found_name or entry.found_path,
		time = tonumber(entry.found_time) or 0,
		length = tonumber(entry.found_length) or 0,
		epoch = tonumber(entry.found_epoch) or 0,
		datetime = entry.found_datetime,
		line = entry.found_line,
	}
end

local function recent_snapshot_from_bookmark(record)
	-- 目录播放位置（kind='dir'）不是快照，不进播放记录/书签菜单
	if record.kind == 'dir' then return nil end
	local path = record.path
	if type(path) ~= 'string' or path == '' then return nil end
	return {
		id = record.id,
		source = 'bookmarks',
		path = path,
		title = record.title or path:match('([^\\/]+)$') or path,
		time = tonumber(record.time) or 0,
		length = tonumber(record.length) or 0,
		epoch = tonumber(record.epoch) or 0,
		datetime = record.date,
	}
end

local function recent_snapshot_time(item)
	if item.epoch and item.epoch > 0 then return item.epoch end
	local parsed = parse_history_epoch(item.datetime)
	return parsed or 0
end

local function recent_alpha_key(path)
	local function padnum(d)
		local dec, n = string.match(d, '(%.?)0*(.+)')
		return #dec > 0 and ('%.12f'):format(d) or ('%s%03d%s'):format(dec, #n, n)
	end
	return tostring(path or ''):lower():gsub('%d+', padnum)
end

local function sort_recent_snapshots(items, sort)
	local function by_epoch(a, b, asc)
		local at, bt = recent_snapshot_time(a), recent_snapshot_time(b)
		if at == bt then return a.path < b.path end
		if asc then return at < bt end
		return at > bt
	end
	local function by_time(a, b, asc)
		if a.time == b.time then return a.path < b.path end
		if asc then return a.time < b.time end
		return a.time > b.time
	end
	if sort == 'added-asc' then
		table.sort(items, function(a, b) return by_epoch(a, b, true) end)
	elseif sort == 'added-desc' then
		table.sort(items, function(a, b) return by_epoch(a, b, false) end)
	elseif sort == 'time-asc' then
		table.sort(items, function(a, b) return by_time(a, b, true) end)
	elseif sort == 'time-desc' then
		table.sort(items, function(a, b) return by_time(a, b, false) end)
	elseif sort == 'alphanum-desc' then
		table.sort(items, function(a, b) return recent_alpha_key(a.path) > recent_alpha_key(b.path) end)
	else
		table.sort(items, function(a, b) return recent_alpha_key(a.path) < recent_alpha_key(b.path) end)
	end
end

local function build_recent_snapshots(filter, sort)
	local snapshots = {}
	if filter ~= 'bookmarks' then
		local history_filter = (filter == 'all' or filter == 'recents') and 'all' or filter
		for _, entry in ipairs(filter_history_entries(read_log_table() or {}, history_filter)) do
			snapshots[#snapshots + 1] = recent_snapshot_from_history(entry)
		end
	end
	if filter == 'all' or filter == 'bookmarks' then
		for _, record in ipairs(bookmark_store.list()) do
			local snapshot = recent_snapshot_from_bookmark(record)
			if snapshot then snapshots[#snapshots + 1] = snapshot end
		end
	end
	sort_recent_snapshots(snapshots, sort)
	return snapshots
end

local function open_recent_uosc(filter, sort, opts)
	opts = opts or {}
	if not recent_filter_labels[filter] then filter = 'all' end
	if not recent_sort_labels[sort] then sort = 'added-desc' end
	recent_filter, recent_sort = filter, sort
	local snapshots = build_recent_snapshots(filter, sort)
	local items = {
		{
			title = string.format(i18n.t('筛选：%s'), recent_filter_labels[filter]),
			hint = i18n.t('全部 / 播放记录 / 书签 / 按目录去重 / 仅文件 / 仅进度 / 有标题 / 网络协议 / 关键词 / 当前播放'),
			items = recent_filter_items(filter),
		},
		{
			title = string.format(i18n.t('排序：%s'), recent_sort_labels[sort]),
			hint = i18n.t('添加时间 / 播放时间 / 文件名'),
			items = option_items(recent_sort_choices, recent_sort_labels, sort, 'menu:recent-sort'),
		},
		{
			title = i18n.t('历史与书签'),
			hint = i18n.t('保存书签 / 清除'),
			items = {
				{title = i18n.t('保存书签快照'), hint = 'CTRL+n', value = {'script-message-to', mp.get_script_name(), 'snapshot-save'}},
				{title = i18n.t('清除播放历史'), value = {'script-message-to', mp.get_script_name(), 'clear-history'}},
				{title = i18n.t('清除书签'), value = {'script-message-to', mp.get_script_name(), 'recent-clear-bookmarks'}},
			},
		},
	}
	recent_menu_snapshots = {}
	for _, snapshot in ipairs(snapshots) do
		local date = history_datetime_text({
			found_datetime = snapshot.datetime,
			found_epoch = snapshot.epoch,
		})
		local source = snapshot.source == 'bookmarks' and (i18n.t('书签') .. ' · ') or ''
		local index = #items + 1
		local key = snapshot.source .. ':' .. index .. ':' .. tostring(snapshot.id or (snapshot.path .. ':' .. tostring(snapshot.time)))
		recent_menu_snapshots[key] = snapshot
		items[index] = {
			title = snapshot.title,
			hint = source .. (date ~= '' and (date .. '  ') or '') .. format_time(snapshot.time),
			value = {'loadfile', snapshot.path, snapshot.time, key},
			-- 只给快照行挂删除动作：菜单级 item_actions 会让搜索展开的
			-- 筛选/排序/历史与书签子项也长出删除图标。
			actions = {recent_remove_action},
		}
	end
	local menu = {
		type = recent_menu_type,
		title = i18n.t('播放记录') .. ' · ' .. recent_filter_labels[filter],
		hint = string.format(i18n.t('%d 条'), #snapshots),
		min_width_px = true,
		fixed_columns = true,
		search_style = 'palette',
		search_placeholder = i18n.t('搜索播放记录与书签'),
		search_keep_open_on_empty = true,
		search_submenus = true,
		submenu_on_hover_only = true,
		items = items,
		item_actions_place = 'outside',
		callback = {mp.get_script_name(), 'recent-menu-callback'},
	}
	-- 菜单已打开时用 update-menu 原地更新：uosc 会保留 selected_index 与 scroll_y，
	-- 删除条目后选中行留在原位置；重新 open-menu 会走键盘模式的 select_by_offset(0)，
	-- 把光标拽回第一行（筛选行）。
	if opts.update and mp.get_property_native('user-data/uosc/menu/type') == recent_menu_type then
		mp.commandv('script-message-to', 'uosc', 'update-menu', utils.format_json(menu))
	else
		mp.commandv('script-message-to', 'uosc', 'open-menu', utils.format_json(menu))
	end
end

local recent_clear_menu_type = 'history-recent-clear'
local function open_recent_clear_bookmarks_menu()
	local menu = {
		type = recent_clear_menu_type,
		title = i18n.t('清除书签'),
		min_width_px = true,
		items = {
			{title = i18n.t('确认清除全部书签'), hint = i18n.t('不可恢复'), value = {'script-message-to', mp.get_script_name(), 'recent-clear-bookmarks-confirm'}},
			{title = i18n.t('取消'), value = {'script-message-to', 'uosc', 'close-menu', recent_clear_menu_type}},
		},
	}
	mp.commandv('script-message-to', 'uosc', 'open-menu', utils.format_json(menu))
end
mp.register_script_message('recent-clear-bookmarks', open_recent_clear_bookmarks_menu)
mp.register_script_message('recent-clear-bookmarks-confirm', function()
	local ok, err = bookmark_store.clear()
	if not ok then
		msg.error('Could not clear bookmarks: ' .. tostring(err))
		if o.osd_messages then msg.warn(i18n.t('清除书签失败')) end
		return
	end
	if o.osd_messages then msg.info(i18n.t('已清除全部书签')) end
	mp.commandv('script-message-to', 'uosc', 'close-menu', recent_clear_menu_type)
end)

local function save_snapshot_bookmark()
	if not filePath then
		if o.osd_messages then msg.warn(i18n.t('没有正在播放的文件')) end
		return
	end
	local time = tonumber(mp.get_property_number('time-pos')) or seekTime or 0
	local length = tonumber(fileLength) or tonumber(mp.get_property_number('duration')) or 0
	local title = fileTitle or mp.get_property('media-title') or filePath:match('([^\\/]+)$') or filePath
	local record, err = bookmark_store.add({
		path = filePath,
		title = title,
		time = math.max(0, time),
		length = length,
		date = os.date(o.date_format),
		epoch = os.time(),
	})
	if not record then
		msg.error(i18n.t('保存书签失败：%s'):format(tostring(err)))
		return
	end
	if o.osd_messages then msg.info(i18n.t('已保存书签快照：%s'):format(format_time(time, o.osd_time_format[3], o.osd_time_format[2], o.osd_time_format[1]))) end
end
mp.register_script_message('snapshot-save', save_snapshot_bookmark)

local function remove_recent_snapshot(snapshot)
	if not snapshot then return end
	if snapshot.source == 'bookmarks' then
		local ok, err = bookmark_store.remove(snapshot.id)
		if not ok then msg.error('Could not remove bookmark: ' .. tostring(err)) end
	else
		mutate_log(function()
			local kept = {}
			for _, entry in ipairs(read_log_table() or {}) do
				if entry.found_line ~= snapshot.line then kept[#kept + 1] = entry end
			end
			replace_log_entries(kept)
		end)
	end
end

-- 文件已移动/删除导致无法播放时清掉该条记录；协议与网络媒体路径不检查本地文件。
local function recent_snapshot_missing(snapshot)
	local path = type(snapshot) == 'table' and snapshot.path or nil
	if type(path) ~= 'string' or path == '' then return false end
	if path:find('://', 1, true) or starts_protocol(protocols, path) then return false end
	return not file_exists(path)
end

mp.register_script_message('recent-menu-callback', function(json)
	local event = utils.parse_json(json)
	if type(event) ~= 'table' then return end
	if event.type ~= 'activate' then return end
	local value = event.value
	if type(value) == 'table' and value[1] == 'menu:recent-filter' then
		open_recent_uosc(value[2], recent_sort)
		return
	elseif type(value) == 'table' and value[1] == 'menu:recent-sort' then
		open_recent_uosc(recent_filter, value[2])
		return
	end
	if not event.action and type(value) == 'table' and value[1] == 'script-message-to' then
		mp.command_native(value)
		if value[3] == 'snapshot-save' then
			mp.commandv('script-message-to', 'uosc', 'close-menu', recent_menu_type)
		end
		return
	end
	if not event.action then
		if type(value) == 'table' and value[1] == 'loadfile' then
			local snapshot = type(value[4]) == 'string' and recent_menu_snapshots[value[4]] or nil
			if snapshot and recent_snapshot_missing(snapshot) then
				remove_recent_snapshot(snapshot)
				if o.osd_messages then
					msg.warn(i18n.t('文件不存在，已删除记录：%s'):format(snapshot.title or snapshot.path))
				end
				open_recent_uosc(recent_filter, recent_sort, {update = true})
				return
			end
			history_load_entry(value[2], value[3])
			mp.commandv('script-message-to', 'uosc', 'close-menu', recent_menu_type)
		end
	elseif event.action == 'remove' then
		local snapshot = type(value) == 'table' and type(value[4]) == 'string'
			and recent_menu_snapshots[value[4]] or nil
		remove_recent_snapshot(snapshot)
		open_recent_uosc(recent_filter, recent_sort, {update = true})
	end
end)
mp.add_key_binding(nil, 'recent-menu', function() open_recent_uosc(recent_filter, recent_sort) end)
mp.register_script_message('recent-menu', function(filter)
	open_recent_uosc(filter or recent_filter, recent_sort)
end)
-- 兼容旧入口：Ctrl+h 开关合并后的菜单，旧 filter 快捷键直接带筛选打开。
mp.register_script_message('toggle-history-uosc', function()
	local current = mp.get_property_native('user-data/uosc/menu/type')
	if current == recent_menu_type then
		mp.commandv('script-message-to', 'uosc', 'close-menu', recent_menu_type)
	else
		open_recent_uosc(recent_filter, recent_sort)
	end
end)
mp.register_script_message('open-history-uosc', function(filter)
	open_recent_uosc(filter or recent_filter, recent_sort)
end)

local clear_menu_type = 'history-clear'
local function open_clear_history_menu()
	local menu = {
		type = clear_menu_type,
		title = i18n.t('清除播放历史'),
		min_width_px = true,
		items = {
			{title = i18n.t('确认清除全部播放历史'), hint = i18n.t('不可恢复'), value = {'script-message-to', 'history', 'clear-history-confirm'}},
			{title = i18n.t('取消'), value = {'script-message-to', 'uosc', 'close-menu', clear_menu_type}},
		},
		callback = {mp.get_script_name(), 'clear-history-callback'},
	}
	mp.commandv('script-message-to', 'uosc', 'open-menu', utils.format_json(menu))
end
mp.register_script_message('clear-history', open_clear_history_menu)
mp.register_script_message('clear-history-confirm', function()
	local ok, err = persistence.update(log_fullpath, function() return '' end)
	if not ok then msg.error('Could not clear history: ' .. tostring(err)) end
	mp.commandv('script-message-to', 'uosc', 'close-menu', clear_menu_type)
end)
mp.register_script_message('clear-history-callback', function(json)
	local event = utils.parse_json(json)
	if type(event) ~= 'table' then return end
	if event.type == 'activate' and not event.action then
		if type(event.value) == 'table' then mp.command_native(event.value) end
		mp.commandv('script-message-to', 'uosc', 'close-menu', clear_menu_type)
	end
end)

filter_history_entries = function(entries, filter)
	local current_path = mp.get_property('path') or filePath
	if filter == 'recents' or filter == 'distinct' then
		local limit = #entries
		if limit > 0 then
			local last = entries[limit]
			if current_path and last.found_path == current_path and tonumber(last.found_time) == 0 then
				limit = limit - 1
			end
		end
		local seen, result = {}, {}
		for index = limit, 1, -1 do
			local entry = entries[index]
			local key = filter == 'recents' and entry.found_path or entry.found_directory
			if key and (filter ~= 'distinct' or not starts_protocol(o.logging_protocols, entry.found_path)) and not seen[key] then
				seen[key] = true
				result[#result + 1] = entry
			end
		end
		return result
	end

	local result = {}
	for _, entry in ipairs(entries) do
		local include = filter == 'all'
		if filter == 'fileonly' then include = tonumber(entry.found_time) == 0
		elseif filter == 'timeonly' then include = tonumber(entry.found_time) > 0
		elseif filter == 'titleonly' then include = entry.found_title ~= nil
		elseif filter == 'protocols' then include = starts_protocol(o.logging_protocols, entry.found_path)
		elseif filter == 'keywords' then include = contain_value(o.keywords_filter_list, entry.found_line)
		elseif filter == 'playing' then include = entry.found_path == current_path
		end
		if include then result[#result + 1] = entry end
	end
	return result
end

option_items = function(choices, labels, current, command)
	local items = {}
	for _, choice in ipairs(choices) do
		items[#items + 1] = {
			title = (choice == current and '✓ ' or '') .. (labels[choice] or choice),
			value = {command, choice},
		}
	end
	return items
end

local history_weekday_keys = {
	'星期日', '星期一', '星期二', '星期三', '星期四', '星期五', '星期六',
}
local history_month_keys = {
	'一月', '二月', '三月', '四月', '五月', '六月',
	'七月', '八月', '九月', '十月', '十一月', '十二月',
}
local history_month_numbers = {
	January = 1, February = 2, March = 3, April = 4, May = 5, June = 6,
	July = 7, August = 8, September = 9, October = 10, November = 11, December = 12,
}

-- Older rows only have the formatted `date` string. Parse the default
-- `%A/%B %d/%m/%Y %X` shape so their timestamps are localized too.
function parse_history_epoch(datetime)
	if type(datetime) ~= 'string' then return nil end
	local month_name, day, month, year, hour, minute, second =
		datetime:match('^%a+/(%a+) (%d+)/(%d+)/(%d+) (%d+):(%d+):(%d+)$')
	if not month_name then return nil end
	local month_number = history_month_numbers[month_name]
	if not month_number then return nil end
	return os.time({
		year = tonumber(year), month = month_number, day = tonumber(day),
		hour = tonumber(hour), min = tonumber(minute), sec = tonumber(second),
		isdst = false,
	})
end

function history_datetime_text(entry)
	local epoch = tonumber(entry.found_epoch)
	if not epoch or epoch <= 0 then epoch = parse_history_epoch(entry.found_datetime) end
	if not epoch then return tostring(entry.found_datetime or '') end
	local date = os.date('*t', epoch)
	local weekday = i18n.t(history_weekday_keys[date.wday])
	local clock = string.format('%02d:%02d:%02d', date.hour, date.min, date.sec)
	if i18n.is_english() then
		return string.format('%s, %s %02d, %04d %s',
			weekday, i18n.t(history_month_keys[date.month]), date.day, date.year, clock)
	end
	return string.format('%04d年%02d月%02d日 %s %s', date.year, date.month, date.day, weekday, clock)
end

for i = 1, #o.open_list_keybind do
	local filter = o.open_list_keybind[i][2]
	local name = i == 1 and 'open-list' or ('open-list' .. i)
	mp.add_forced_key_binding(o.open_list_keybind[i][1], name, function() open_recent_uosc(filter, recent_sort) end)
end


