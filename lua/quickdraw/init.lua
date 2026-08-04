local api = vim.api
local fn = vim.fn

local M = {}

local ns = api.nvim_create_namespace("quickdraw")
M._ns = ns

local ESC = api.nvim_replace_termcodes("<Esc>", true, true, true)
local CTRL_C = api.nvim_replace_termcodes("<C-c>", true, true, true)
local PLUG = api.nvim_replace_termcodes("<Plug>(quickdraw-op)", true, true, true)

local RANK_GROUPS = { "QuickdrawRank1", "QuickdrawRank2", "QuickdrawRank3" }

---@type { kind: "f"|"t", backward: boolean, char: string }|nil
local last = nil
---@type { kind: "f"|"t", backward: boolean, char: string, repeating: boolean|nil }|nil
local pending_op = nil
local trail_active = false

---@class QuickdrawColors
---@field rank1? string "#rrggbb" for the one-keystroke mark
---@field rank2? string "#rrggbb" for the two-keystroke mark
---@field rank3? string "#rrggbb" for the three-keystroke mark

---@class QuickdrawConfig
---@field colors? QuickdrawColors

local DEFAULT_COLORS = { rank1 = "#a8c080", rank2 = "#e07a5f", rank3 = "#8da9c4" }

local colors = vim.deepcopy(DEFAULT_COLORS)
local custom = { rank1 = false, rank2 = false, rank3 = false }

---@param hex string
---@return integer
local function to_int(hex)
	return tonumber(hex:sub(2), 16) --[[@as integer]]
end

--- The letters themselves are restyled — bold, in quickdraw's own two
--- identity colors — never boxed with a background. Guidance must stand
--- apart from the buffer, so the colors are quickdraw's own rather than
--- theme-derived: matcha for the common one-keystroke mark (the calm
--- one), terracotta for the two-keystroke accent, and stoneware blue for
--- the three-keystroke mark, the sparsest and quietest tier, so
--- prominence mirrors cost. Colors given in setup
--- are authoritative; the defaults stay overridable by highlight groups.
local function ensure_highlights()
	api.nvim_set_hl(0, "QuickdrawRank1", {
		fg = to_int(colors.rank1),
		bold = true,
		default = not custom.rank1,
	})
	api.nvim_set_hl(0, "QuickdrawRank2", {
		fg = to_int(colors.rank2),
		bold = true,
		default = not custom.rank2,
	})
	api.nvim_set_hl(0, "QuickdrawRank3", {
		fg = to_int(colors.rank3),
		bold = true,
		default = not custom.rank3,
	})
	api.nvim_set_hl(0, "QuickdrawDim", { link = "Comment", default = true })
end

local function clear()
	trail_active = false
	api.nvim_buf_clear_namespace(0, ns, 0, -1)
end

---@param l integer
---@return { c: string, col: integer }[]
local function line_chars(l)
	local text = fn.getline(l)
	-- Minified-file guard: nothing past this bound is on screen anyway.
	if #text > 2000 then
		text = text:sub(1, 2000)
	end
	local out = {}
	local off = 0
	for _, c in ipairs(fn.split(text, "\\zs")) do
		out[#out + 1] = { c = c, col = off }
		off = off + #c
	end
	return out
end

--- Every visible, unfolded character ahead of the cursor, in travel order.
---@param backward boolean
---@return { [1]: integer, [2]: { c: string, col: integer } }[]
local function chars_ahead(backward)
	local cursor = api.nvim_win_get_cursor(0)
	local lnum, col = cursor[1], cursor[2]
	local list = {}
	if not backward then
		for l = lnum, fn.line("w$") do
			if fn.foldclosed(l) == -1 then
				for _, ch in ipairs(line_chars(l)) do
					if l > lnum or ch.col > col then
						list[#list + 1] = { l, ch }
					end
				end
			end
		end
	else
		for l = lnum, fn.line("w0"), -1 do
			if fn.foldclosed(l) == -1 then
				local chars = line_chars(l)
				for i = #chars, 1, -1 do
					local ch = chars[i]
					if l < lnum or ch.col < col then
						list[#list + 1] = { l, ch }
					end
				end
			end
		end
	end
	return list
end

local function paint_dim()
	for l = fn.line("w0"), fn.line("w$") do
		local width = #fn.getline(l)
		if width > 0 then
			api.nvim_buf_set_extmark(0, ns, l - 1, 0, {
				end_col = width,
				hl_group = "QuickdrawDim",
				priority = 200,
			})
		end
	end
end

---@class QuickdrawMark
---@field l integer
---@field col integer
---@field len integer
---@field group string
---@field dist integer Line distance from the cursor

---@param backward boolean
---@return QuickdrawMark[]
local function collect_marks(backward)
	local cursor_line = api.nvim_win_get_cursor(0)[1]
	local counts = {}
	local marks = {}
	for _, item in ipairs(chars_ahead(backward)) do
		local l, ch = item[1], item[2]
		if ch.c ~= " " and ch.c ~= "\t" then
			local n = (counts[ch.c] or 0) + 1
			counts[ch.c] = n
			if n <= 3 then
				marks[#marks + 1] = {
					l = l,
					col = ch.col,
					len = #ch.c,
					group = RANK_GROUPS[n],
					dist = math.abs(l - cursor_line),
				}
			end
		end
	end
	return marks
end

---@param mark QuickdrawMark
local function set_mark(mark)
	api.nvim_buf_set_extmark(0, ns, mark.l - 1, mark.col, {
		end_col = mark.col + mark.len,
		hl_group = mark.group,
		priority = 210,
	})
end

--- Color every reachable character by its occurrence rank: rank 1 lands
--- with `fx`, rank 2 with `2fx`, rank 3 with `3fx`. Whitespace is
--- jumpable but never painted. Everything else dims.
---@param backward boolean
function M._paint(backward)
	clear()
	paint_dim()
	for _, mark in ipairs(collect_marks(backward)) do
		set_mark(mark)
	end
end

--- After landing, the nearest occurrences of the character stay lit so
--- `;` and `,` become read decisions instead of blind repeats.
---@param char string
local function paint_trail(char)
	clear()
	for _, backward in ipairs({ false, true }) do
		local n = 0
		for _, item in ipairs(chars_ahead(backward)) do
			local l, ch = item[1], item[2]
			if ch.c == char then
				n = n + 1
				if n > 3 then
					break
				end
				api.nvim_buf_set_extmark(0, ns, l - 1, ch.col, {
					end_col = ch.col + #ch.c,
					hl_group = RANK_GROUPS[n],
					priority = 210,
				})
			end
		end
	end
	trail_active = true
end

---@param char string
---@param backward boolean
---@param count integer
---@return integer|nil lnum, integer|nil col
local function find(char, backward, count)
	local seen = 0
	for _, item in ipairs(chars_ahead(backward)) do
		if item[2].c == char then
			seen = seen + 1
			if seen == count then
				return item[1], item[2].col
			end
		end
	end
end

--- `t` stops beside the character: before it going forward, after it
--- going backward.
---@return integer|nil lnum, integer|nil col
local function adjust_t(l, col, backward, char_len)
	local chars = line_chars(l)
	if not backward then
		local previous = nil
		for _, ch in ipairs(chars) do
			if ch.col == col then
				break
			end
			previous = ch
		end
		if previous then
			return l, previous.col
		end
		return nil
	end
	for _, ch in ipairs(chars) do
		if ch.col == col + char_len then
			return l, ch.col
		end
	end
	return nil
end

--- Where a jump would land, or nil when it cannot move. Free of side
--- effects, so redispatch can ask "will this move?" before committing.
---@param kind "f"|"t"
---@param backward boolean
---@param char string
---@param count integer
---@param repeating? boolean Repeats of t advance past the adjacent target, like native ;
---@return integer|nil lnum, integer|nil col
local function resolve(kind, backward, char, count, repeating)
	local l, col = find(char, backward, count)
	if not l then
		return
	end
	if kind == "t" then
		l, col = adjust_t(l, col, backward, #char)
		if not l then
			return
		end
	end

	local cursor = api.nvim_win_get_cursor(0)
	if l == cursor[1] and col == cursor[2] then
		if not (repeating and kind == "t") then
			return
		end
		l, col = find(char, backward, count + 1)
		if not l then
			return
		end
		l, col = adjust_t(l, col, backward, #char)
		if not l then
			return
		end
	end
	return l, col
end

--- Execute a jump. Cross-line jumps push the jumplist so <C-o> returns;
--- same-line jumps stay native and do not. Forward jumps in
--- operator-pending mode force inclusion, matching native f/t; backward
--- stays exclusive, matching native F/T.
---@param kind "f"|"t"
---@param backward boolean
---@param char string
---@param count integer
---@param repeating? boolean Repeats of t advance past the adjacent target, like native ;
---@return boolean|nil moved
function M.jump(kind, backward, char, count, repeating)
	count = count or 1
	local l, col = resolve(kind, backward, char, count, repeating)
	if not l then
		return
	end

	local cursor = api.nvim_win_get_cursor(0)
	local mode = api.nvim_get_mode().mode
	-- A mapping's motion region is exclusive; native forward f/t are
	-- inclusive. Plain operators get the o_v toggle, but a user's own v
	-- (dvf, dvt) already pins it, so land one character short instead.
	local forced = mode:sub(3)
	if mode:sub(1, 2) == "no" and not backward then
		if forced == "" then
			vim.cmd("normal! v")
		elseif forced == "v" then
			local short_l, short_col = adjust_t(l, col, false, #char)
			if short_l then
				l, col = short_l, short_col
			end
		end
	end
	if l ~= cursor[1] and (mode == "n" or mode:sub(1, 2) == "no") then
		vim.cmd("normal! m'")
	end

	api.nvim_win_set_cursor(0, { l, col })
	last = { kind = kind, backward = backward, char = char }

	if mode == "n" then
		paint_trail(char)
	end
	return true
end

--- Redo does not record characters consumed by getchar, so a jump taken
--- directly inside operator-pending mode cannot dot-repeat. Instead the
--- pending operator is cancelled and the whole change is re-fed as typed
--- keys through a <Plug> mapping that jumps from cache — typed keys land
--- in the redo register, so `.` replays the entire change natively.
---@param kind "f"|"t"
---@param backward boolean
---@param char string
---@param count integer
---@param repeating? boolean
local function op_redispatch(kind, backward, char, count, repeating)
	-- No reachable target: redispatch nothing and let the caller's <Esc>
	-- cancel the operator, like a failed native motion.
	if not resolve(kind, backward, char, count, repeating) then
		return
	end
	pending_op = { kind = kind, backward = backward, char = char, repeating = repeating }
	local mode = api.nvim_get_mode().mode
	local forced = mode:sub(3)
	local keys = tostring(count) .. '"' .. vim.v.register .. vim.v.operator .. forced .. PLUG
	api.nvim_feedkeys(keys, "t", false)
end

--- Paint the targets, read the target character, clear the paint.
--- Cancellation and special keys read as nil.
---@param backward boolean
---@return string|nil
local function read_target(backward)
	M._paint(backward)
	vim.cmd("redraw")

	local ok, char = pcall(fn.getcharstr)
	clear()
	if not ok or char == "" or char == ESC or char == CTRL_C or char:byte(1) == 0x80 then
		return nil
	end
	return char
end

---@param kind "f"|"t"
---@param backward boolean
---@return fun()
local function motion(kind, backward)
	return function()
		local count = vim.v.count1
		local char = read_target(backward)
		if char then
			M.jump(kind, backward, char, count)
		end
	end
end

--- Operator-pending variant, mapped as expr. The <Esc> it returns
--- cancels the operator natively: a callback that returns nothing lets
--- the operator apply over an empty region, and `c` on an empty region
--- opens insert mode — where the redispatched keys become buffer text.
---@param kind "f"|"t"
---@param backward boolean
---@return fun(): string
local function op_motion(kind, backward)
	return function()
		local count = vim.v.count1
		local char = read_target(backward)
		if char then
			op_redispatch(kind, backward, char, count)
		end
		return ESC
	end
end

---@param reverse boolean
---@return fun()
local function repeat_last(reverse)
	return function()
		if not last then
			return
		end
		local backward = last.backward
		if reverse then
			backward = not backward
		end
		M.jump(last.kind, backward, last.char, vim.v.count1, true)
	end
end

--- Operator-pending variant; the <Esc> cancels as in op_motion.
---@param reverse boolean
---@return fun(): string
local function op_repeat_last(reverse)
	return function()
		if last then
			local backward = last.backward
			if reverse then
				backward = not backward
			end
			op_redispatch(last.kind, backward, last.char, vim.v.count1, true)
		end
		return ESC
	end
end

--- The colors are the only options. Validation is strict and runs before
--- anything is applied, so a bad config changes nothing.
---@param opts QuickdrawConfig|nil
function M.setup(opts)
	opts = opts or {}
	for key in pairs(opts) do
		if key ~= "colors" then
			error(("quickdraw.nvim: unknown option `%s` — the colors are the only options"):format(key))
		end
	end
	if opts.colors ~= nil then
		if type(opts.colors) ~= "table" then
			error("quickdraw.nvim: `colors` must be a table")
		end
		for key, value in pairs(opts.colors) do
			if key ~= "rank1" and key ~= "rank2" and key ~= "rank3" then
				error(("quickdraw.nvim: unknown color `%s`"):format(key))
			end
			if type(value) ~= "string" or not value:match("^#%x%x%x%x%x%x$") then
				error(('quickdraw.nvim: `colors.%s` must be "#rrggbb"'):format(key))
			end
		end
		for key, value in pairs(opts.colors) do
			colors[key] = value
			custom[key] = true
		end
	end

	ensure_highlights()
	api.nvim_create_autocmd("ColorScheme", {
		group = api.nvim_create_augroup("Quickdraw", { clear = true }),
		callback = ensure_highlights,
	})

	vim.keymap.set("o", "<Plug>(quickdraw-op)", function()
		-- pending_op is never cleared: `.` replays through this mapping
		-- and needs the cached target again.
		local op = pending_op
		if op and M.jump(op.kind, op.backward, op.char, vim.v.count1, op.repeating) then
			return
		end
		-- Only `.` reaches this branch: redispatch pre-checks targets.
		-- Failing like a native motion means interrupting — the operator
		-- must abort, and the rest of the redo (recorded insert text)
		-- must be discarded, not run as normal-mode commands.
		fn.interrupt()
	end, { desc = "Quickdraw operator target" })

	local modes = { "n", "x" }
	vim.keymap.set(modes, "f", motion("f", false), { desc = "Quickdraw f" })
	vim.keymap.set(modes, "F", motion("f", true), { desc = "Quickdraw F" })
	vim.keymap.set(modes, "t", motion("t", false), { desc = "Quickdraw t" })
	vim.keymap.set(modes, "T", motion("t", true), { desc = "Quickdraw T" })
	vim.keymap.set(modes, ";", repeat_last(false), { desc = "Quickdraw repeat" })
	vim.keymap.set(modes, ",", repeat_last(true), { desc = "Quickdraw repeat reversed" })

	-- The op callbacks return already-replaced key bytes.
	local function op_opts(desc)
		return { expr = true, replace_keycodes = false, desc = desc }
	end
	vim.keymap.set("o", "f", op_motion("f", false), op_opts("Quickdraw f"))
	vim.keymap.set("o", "F", op_motion("f", true), op_opts("Quickdraw F"))
	vim.keymap.set("o", "t", op_motion("t", false), op_opts("Quickdraw t"))
	vim.keymap.set("o", "T", op_motion("t", true), op_opts("Quickdraw T"))
	vim.keymap.set("o", ";", op_repeat_last(false), op_opts("Quickdraw repeat"))
	vim.keymap.set("o", ",", op_repeat_last(true), op_opts("Quickdraw repeat reversed"))

	-- The trail clears on the first key that is not a repeat.
	vim.on_key(function(key, typed)
		if not trail_active then
			return
		end
		local pressed = (typed and typed ~= "") and typed or key
		if pressed ~= "" and pressed ~= ";" and pressed ~= "," then
			trail_active = false
			vim.schedule(clear)
		end
	end, ns)
end

return M
