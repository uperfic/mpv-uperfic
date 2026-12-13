-- Translate only explicit UI fields. Media names and command identities must
-- never pass through this adapter merely because they contain Chinese text.
local language = dofile(mp.command_native({'expand-path', '~~/script-modules/uperfic-i18n.lua'}))
local M = {t = language.t, is_english = language.is_english}

function M.text(value)
	if type(value) ~= 'string' or not language.is_english() then return value end
	local translated = language.text(value)
	-- This state adapter deliberately retains raw property values until now.
	-- A leading value cannot be matched by the shared conservative templater.
	local requested, actual = value:match('^(.-) · 实际(.*)$')
	if requested then
		translated = language.t('%s · 实际%s', language.text(requested), language.text(actual))
	end
	-- Primary-menu hints compose owned state labels with shortcut/codec values.
	-- Each segment is still an exact catalog match, never a substring rewrite.
	local pieces = {}
	for piece in (translated .. ' · '):gmatch('(.-) · ') do
		local arrows = {}
		for part in (language.text(piece) .. ' → '):gmatch('(.-) → ') do
			arrows[#arrows + 1] = language.text(part)
		end
		pieces[#pieces + 1] = #arrows > 1 and table.concat(arrows, ' → ') or language.text(piece)
	end
	return #pieces > 0 and table.concat(pieces, ' · ') or translated
end

return M
