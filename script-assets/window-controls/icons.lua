-- Breeze (KDE Plasma) window-control glyphs for the uosc top bar.
--
-- Coordinates use the Breeze 22x22 view box. The matching SVG sources live in
-- this folder so the player does not depend on the host icon theme; keep this
-- data in sync if the SVGs are replaced.
--
--   fill   = list of closed polygons, drawn as ASS vector paths
--   stroke = list of polylines (width in 22x22 view-box units)

return {
	view_box = 22,
	-- All stroked glyphs share one width (in view-box units).
	stroke_width = 1.4,

	minimize = {
		stroke = {
			{points = {{3.9, 7.5}, {11, 14.6}, {18.1, 7.5}}, width = 1.4},
		},
	},

	maximize = {
		stroke = {
			{points = {{3.9, 14.5}, {11, 7.4}, {18.1, 14.5}}, width = 1.4},
		},
	},

	-- window-restore: diamond outline
	restore = {
		stroke = {
			{
				points = {{11, 3.293}, {18.707, 11}, {11, 18.707}, {3.293, 11}},
				closed = true,
				width = 1.4,
			},
		},
	},

	-- view-restore: four inward arrows around a frame (exit fullscreen)
	exit_fullscreen = {
		fill = {
			{{9, 3}, {11, 5}, {13, 3}},
			{{3, 9}, {3, 13}, {5, 11}},
			{{19, 9}, {17, 11}, {19, 13}},
			{{11, 17}, {9, 19}, {13, 19}},
		},
		stroke = {
			{
				points = {{6, 6}, {16, 6}, {16, 16}, {6, 16}},
				closed = true,
				width = 1.4,
			},
		},
	},

	close = {
		stroke = {
			{points = {{6, 6}, {16, 16}}, width = 1.4},
			{points = {{6, 16}, {16, 6}}, width = 1.4},
		},
	},
}
