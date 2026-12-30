-- Runs the picker under plain Lua 5.4 with a stub shell: `lua tests/picker_test.lua` from the plugin directory.
-- tests/test_lwe.py at the top of the repo runs it too. Draws nothing and starts nothing.

local dir = arg[0]:match("^(.*)/tests/[^/]*$") or "."

-- ── Luau on Lua ──────────────────────────────────────────────────────────────

table.find = function(t, v)
	for i, x in ipairs(t) do
		if x == v then
			return i
		end
	end
end

local function source(path)
	local f = assert(io.open(path))
	local text = f:read("a")
	f:close()
	text = text:gsub("([%w_%.%[%]]+)%s*([%+%-])=%s*", "%1 = %1 %2 ")
	return text
end

local modules = {}
local env
local function luauRequire(path)
	if not modules[path] then
		modules[path] = assert(load(source(dir .. path:sub(2)), "@" .. path, "t", env))()
	end
	return modules[path]
end

-- ── A stub shell ─────────────────────────────────────────────────────────────

local files, sent, jobs, watchers, state, tree, ticks, closed = {}, {}, {}, {}, {}, nil, false, false
local screens = { { name = "HDMI-A-1", width = 3840, height = 2160 }, { name = "DP-1", width = 1440, height = 2560 } }
local focused = "HDMI-A-1"
local shellThinks = nil -- what focusedOutputName() says when it lags behind
local function answer(cb) cb({ exitCode = 0, stdout = { { name = "DP-1", focused = focused == "DP-1" }, { name = "HDMI-A-1", focused = focused == "HDMI-A-1" } } }) end
local hyprland = answer -- false: hyprctl cannot be started; nil: it does not answer

-- Props the 5.8.0 reconciler accepts, plus the ones every control takes.
local common = "key width height flexGrow opacity visible translateX translateY scale scaleX scaleY rotation"
local flex = "gap padding paddingH paddingV align justify fill radius border borderWidth minWidth minHeight onClick onHover tooltip clip"
local props = {
	column = flex, row = flex, scroll = "fill radius border borderWidth gap padding paddingH paddingV align justify stickToBottom onScroll scrollToBottomRev revealKey",
	label = "text fontSize color fontWeight maxWidth maxLines textAlign fontFamily baseline shadow", glyph = "name size color",
	image = "path radius fit border borderWidth colorize onClick onHover tooltip", box = "fill radius border borderWidth softness onClick onHover tooltip",
	button = "text glyph fontSize glyphSize variant contentAlign enabled selected onClick onRightClick tooltip controlSize onHover",
	input = "value placeholder fontSize enabled password multiline focus onChange onSubmit controlSize submitOnEnter frameVisible selectAll",
	select = "options selectedIndex enabled placeholder onChange controlSize", segmented = "options selectedIndex enabled onChange",
	slider = "min max step value enabled onChange onDragEnd controlSize", toggle = "checked enabled onChange", separator = "thickness color spacing orientation", spacer = "",
}
local ui = {}
for kind, names in pairs(props) do
	local allowed = {}
	for name in (common .. " " .. names):gmatch("%S+") do
		allowed[name] = true
	end
	ui[kind] = function(p, children)
		for name in pairs(p) do
			assert(allowed[name], "ui." .. kind .. " has no prop " .. name)
		end
		local keys, clean = {}, {}
		for i = 1, 200 do
			local child = children and children[i]
			if child then
				if child.p.key then
					assert(not keys[child.p.key], "duplicate key " .. tostring(child.p.key))
					keys[child.p.key] = true
				end
				table.insert(clean, child)
			end
		end
		return { type = kind, p = p, children = clean }
	end
end

-- ── The shell's scroll view ──────────────────────────────────────────────────
-- What 5.8.0's lib/ui/controls/scroll_view.cpp does to the wall, in screen pixels at a UI scale of 1.4: a new scroll view
-- starts at the top, every layout cuts the offset down to the list without telling the script, a changed revealKey scrolls by
-- the shortest way, and the wheel reports (offset, largest offset).

local SCALE = 1.4
local host = { offset = 0, up = false, reveal = nil, news = false }

local function findIn(node, wanted)
	if node.p.key == wanted then
		return node
	end
	for _, child in ipairs(node.children) do
		local hit = findIn(child, wanted)
		if hit then
			return hit
		end
	end
end

function host.measure()
	local box = findIn(tree, "grid-box")
	if not box then
		return nil
	end
	local grid = box.children[1]
	local pad, y, rows = grid.p.padding * SCALE, 0, {}
	y = pad
	for i, child in ipairs(grid.children) do
		rows[i] = { key = child.p.key, top = y, bottom = y + child.p.height * SCALE, real = child.type == "row" }
		y = rows[i].bottom + (i < #grid.children and grid.p.gap * SCALE or 0)
	end
	local view = box.p.height * SCALE - 16
	return grid, rows, view, math.max(0, y + pad - view)
end

function host.layout()
	local grid, rows, view, largest = host.measure()
	if not grid then
		host.up, host.reveal = false, nil
		return
	end
	if not host.up then
		host.offset, host.up, host.reveal = 0, true, nil
	end
	host.offset = math.min(host.offset, largest)
	local target
	for i, row in ipairs(rows) do -- the row, or one of its tiles
		local child = grid.children[i]
		if grid.p.revealKey and (child.p.key == grid.p.revealKey or child.type == "row" and child.children[1] and findIn(child, grid.p.revealKey)) then
			target = row
		end
	end
	if not target then -- forgotten, so it counts as new when its row is back
		host.reveal = nil
	elseif grid.p.revealKey ~= host.reveal then
		host.reveal = grid.p.revealKey
		local to = target.top < host.offset and target.top or target.bottom > host.offset + view and target.bottom - view or host.offset
		host.news = host.news or to ~= host.offset
		host.offset = to
	end
end

-- The callbacks arrive after the render that caused them.
function host.tell()
	while host.news do
		host.news = false
		local grid, _, _, largest = host.measure()
		if grid then
			grid.p.onScroll(tostring(host.offset), tostring(largest))
		end
	end
end

function host.wheel(pixels)
	local grid, _, _, largest = host.measure()
	local goal = math.max(0, math.min(largest, host.offset + pixels))
	while host.offset ~= goal do -- a turn of the wheel is one row at most
		host.offset = host.offset + math.max(-300, math.min(300, goal - host.offset))
		local to = host.offset
		grid.p.onScroll(tostring(to), tostring(largest))
		host.tell()
		assert(math.abs(host.offset - to) < 0.01, "the panel must not pull the view back while the user scrolls")
		grid = host.measure()
	end
end

-- Every pixel on screen belongs to a row that is built, and the selected tile is on screen as a whole.
function host.check(what, selection)
	host.tell()
	local grid, rows, view, largest = host.measure()
	assert(grid, what .. ": the wall is up")
	local top, bottom = nil, nil
	for i, row in ipairs(rows) do
		if row.real then
			top, bottom = top or (i == 1 and 0 or row.top), i == #rows and math.huge or row.bottom
		end
	end
	assert(top <= host.offset + 0.01 and bottom >= host.offset + view - 0.01,
		string.format("%s: built %.0f to %.0f, on screen %.0f to %.0f", what, top, bottom, host.offset, host.offset + view))
	assert(host.offset <= largest + 0.01)
	if selection ~= false then
		for i, row in ipairs(rows) do
			for _, tile in ipairs(grid.children[i].children) do
				if tile.children[1] and tile.children[1].p.border == "on_surface" then
					assert(row.top >= host.offset - 0.01 and row.bottom <= host.offset + view + 0.01, what .. ": the selected tile is out of view")
					return
				end
			end
		end
		error(what .. ": the selected tile is not built")
	end
end

-- With `lua tests/picker_test.lua slow`, or slow = true, every clock reading is a second later: each slice does the least it can.
local slow, now = arg[1] == "slow", 0
local slices, held = {}, false -- held: the next slices wait for drain(), as on a real slow machine
local function drain()
	while #slices > 0 do
		table.remove(slices, 1)()
	end
end

local json = {} -- tests hand decoded tables around as "json"
env = setmetatable({
	ui = ui, require = luauRequire,
	os = setmetatable({ clock = function() now = now + (slow and 1 or 0) return slow and now or os.clock() end }, { __index = os }),
	panel = {
		render = function(t) tree = t host.layout() end, close = function() closed = true end,
		setNeedsFrameTick = function(on) ticks = on end,
	},
	noctalia = {
		tr = function(key, subst) return key .. (subst and subst.count and (":" .. subst.count) or "") end,
		expandPath = function(path) return (path:gsub("^~", "/home")) end, getenv = function() return "/run" end,
		getSetting = function() return SCALE end, getConfig = function() return nil end,
		outputs = function() return screens end, focusedOutputName = function() return shellThinks or focused end,
		pluginDataDir = function() return "/data" end, readFile = function(p) return type(files[p]) == "string" and files[p] or files[p] and p or nil end,
		writeFile = function(p, v) files[p] = json[v] end, fileExists = function(p) return files[p] ~= nil end,
		fileInfo = function(p) return files[p] and { mtime = 1, size = 1 } or nil end,
		json = {
			decode = function(p) return type(p) == "string" and files[p] or p end,
			encode = function(t) local id = "j" .. #json + 1 json[#json + 1] = id json[id] = t return id end,
		},
		runAsync = function(argv, cb)
			if argv[1] == "hyprctl" then
				if hyprland then
					hyprland(cb)
				end
				return hyprland ~= false
			end
			table.insert(jobs, { argv = argv, cb = cb })
			return true
		end,
		state = {
			set = function(k, v)
				state[k] = v
				if k == "lwe_request" then
					table.insert(sent, v)
				elseif k == "lwe_slice" then
					table.insert(slices, watchers[k])
					if #slices == 1 and not held then
						drain()
					end
				end
			end,
			get = function(k) return state[k] end, watch = function(k, fn) watchers[k] = fn end,
		},
	},
}, { __index = _G })

-- ── Finding things in the tree ───────────────────────────────────────────────

local function walk(node, fn)
	fn(node)
	for _, child in ipairs(node.children) do
		walk(child, fn)
	end
end

local function find(key)
	local hit
	walk(tree, function(n)
		if n.p.key == key then
			hit = hit or n
		end
	end)
	return hit
end

local function all(pattern)
	local hits = {}
	walk(tree, function(n)
		if type(n.p.key) == "string" and n.p.key:find(pattern) then
			table.insert(hits, n)
		end
	end)
	return hits
end

local function search()
	return all("^search%-")[1]
end

local function title()
	return find("title").p.text
end

local function count() -- "12 / 392"
	return tonumber(find("count").p.text:match("/ (%d+)"))
end

local function cards() -- on the strip, without shadows, from left to right
	local list = {}
	for _, layer in ipairs(find("strip").children) do
		local card = layer.children[1]
		if tostring(card.p.key):find("^card%-") then
			table.insert(list, { x = layer.p.translateX, w = card.p.width, card = card, at = card.p.key })
		end
	end
	table.sort(list, function(a, b) return a.x < b.x end)
	return list
end

local function openCard()
	for _, c in ipairs(cards()) do
		if c.card.children[1].p.border == "on_surface" then
			return c
		end
	end
end

local function settle()
	local n = 0
	while ticks do
		env.onFrameTick("16")
		n = n + 1
		assert(n < 300, "the animation never settles")
	end
	return n
end

local function key(chord)
	env.onKey(chord, true, false)
	env.onKey(chord, false, false)
	settle()
end

-- ── Data ─────────────────────────────────────────────────────────────────────

local library = {}
for i = 1, 436 do
	table.insert(library, {
		id = tostring(100000 + i), title = string.format("Item %03d", i), type = i % 3 == 0 and "video" or "scene", dir = "/w/" .. i,
		tags = { i % 2 == 0 and "Nature" or "Game" }, thumb = "/c/" .. i .. ".jpg", cw = i % 2 == 0 and 800 or 600, ch = i % 2 == 0 and 450 or 600,
		hue = i % 5 == 0 and "blue" or "red", nsfw = i % 10 == 0, added = i % 4,
	})
end
local function lines(rows) -- id, name, collection, w, h, added, bytes, thumb, cw, ch, hue, colour, large
	local out = {}
	for _, row in ipairs(rows) do
		table.insert(out, table.concat(row, "\t") .. "\n")
	end
	return table.concat(out)
end
local function live(items) -- id, title, type, dir, thumb, large, cw, ch, hue, colour, nsfw, broken, tags, added
	local rows = {}
	for _, i in ipairs(items) do
		table.insert(rows, { i.id, i.title, i.type, i.dir, i.thumb, i.large and 1 or 0, i.cw, i.ch, i.hue, i.colour or "", i.nsfw and 1 or 0, 0, table.concat(i.tags, ","), i.added })
	end
	return lines(rows)
end
files["/home/.cache/lwe/library.tsv"] = live(library)
files["/home/.cache/lwe/images.tsv"] = lines({
	{ "/p/small.png", "small", "a", 1920, 1080, 6, 100, "/c/s.jpg", "", "", "green", "", 0 },
	{ "/p/tall.png", "tall", "b", 1440, 2560, 7, 100, "/c/t.jpg", 450, 800, "mono", "#808080", 1 },
	{ "not a picture" },
	{ "/p/wide.png", "wide", "a", 3840, 2160, 5, 100, "/c/w.jpg", 800, 450, "green", "#20c040", 1 },
})
files["/home/.local/state/lwe/state.json"] = { used = { ["100202"] = os.time() - 7200, ["100007"] = os.time() - 90000 } }
files["/data/data.json"] = { favorites = { { nb = "100302", name = "x" }, { nb = "100005", name = "y" } }, cycle = "kept", view = { source = "live", page = 3 } }
state.lwe_status = { outputs = { ["HDMI-A-1"] = { current = "100011", size = "3840x2160" }, ["DP-1"] = { current = "100012", size = "1440x2560" } }, nsfw = { ["100001"] = true } }

assert(load(source(dir .. "/panel.luau"), "@panel.luau", "t", env))()
local tests = {}
local function test(name, fn)
	table.insert(tests, { name, fn })
end
local function finish() -- the scans lwe was asked for are done, with nothing new
	local waiting = jobs
	jobs = {}
	for _, job in ipairs(waiting) do
		job.cb({ exitCode = 0, stdout = { pending = 0, changed = false } })
	end
end
local function reopen(context, view)
	if view then
		files["/data/data.json"].view = view
	end
	finish()
	sent, jobs, closed = {}, {}, false
	env.onOpen(context)
end

-- ── Tests ────────────────────────────────────────────────────────────────────

test("opens on the wallpaper in use, hiding what is not rated Everyone", function()
	reopen()
	settle()
	assert(title() == "Item 011", title())
	assert(find("pill-on-HDMI-A-1"), "says where it shows")
	assert(count() == 392, count()) -- 436 less 43 by rating, less 1 by Steam's rating
	assert(jobs[1].argv[2] == "library" and #jobs == 1, "one scan on open")
	finish()
end)

test("typing filters by every word, over names, tags and type", function()
	search().p.onChange("nature 12")
	assert(title() == "Item 012", title())
	search().p.onChange("video 4")
	for _, c in ipairs(cards()) do
		assert((tonumber(c.at:match("(%d+)$")) - 100000) % 3 == 0, "only videos")
	end
	search().p.onChange("no such thing")
	assert(find("empty") and find("clear-filters"))
	key("Return")
	key("Right")
	for _, chord in ipairs({ "End", "ctrl+r", "ctrl+i", "ctrl+f", "ctrl+e", "ctrl+g", "ctrl+g" }) do
		key(chord)
	end
	assert(#sent == 0 and find("empty"), "nothing to apply, nothing breaks")
	find("clear-filters").p.onClick()
	assert(find("cards") and search().p.value == "")
	key("ctrl+g")
	key("ctrl+g")
	key("ctrl+g")
	assert(find("slices"), "back on slices")
end)

test("arrows go round the strip, Enter applies the open card", function()
	key("Home")
	assert(title() == "Item 302", "favorites first: " .. title())
	key("Right")
	assert(title() == "Item 005")
	key("Left")
	key("Left")
	assert(title() == "Item 436", "wraps to the end: " .. title())
	key("Right")
	key("Return")
	assert(#sent == 1 and sent[1].action == "apply" and sent[1].id == "100302" and sent[1].output == "HDMI-A-1")
end)

test("slices: the open card is centred in the picture's shape, the others lie edge to edge", function()
	key("End")
	local list, open = cards(), openCard()
	assert(math.abs(open.x + open.w / 2 - find("root").p.width / 2) < 1, "centred")
	assert(math.abs(open.w - open.card.p.height * 16 / 9) < 1, "16:9 item")
	for i = 2, #list do
		assert(math.abs(list[i - 1].x + list[i - 1].w - list[i].x) < 0.01, "no gap and no overlap")
	end
	assert(list[1].x <= 0 and list[#list].x + list[#list].w >= find("root").p.width, "they reach both edges")
	assert(#list < 30, "only the cards on screen are built: " .. #list)
	local last = find("strip").children[#find("strip").children].children[1]
	assert(last == open.card, "the open card is drawn last, over its neighbours")
end)

test("the slant is a shear: a turn, a stretch and a turn that keep every row level", function()
	local outer = find("slices")
	local inner = outer.children[1]
	local function apply(node, x, y) -- scale, then turn, as the shell does it around the middle
		local a = math.rad(node.p.rotation)
		x, y = x * (node.p.scaleX or 1), y * (node.p.scaleY or 1)
		return x * math.cos(a) - y * math.sin(a), x * math.sin(a) + y * math.cos(a)
	end
	for _, p in ipairs({ { 0, -100 }, { 0, 100 }, { 300, -100 }, { -300, 50 } }) do
		local x, y = apply(outer, apply(inner, p[1], p[2]))
		assert(math.abs(y - p[2]) < 0.001 and math.abs(x - (p[1] - p[2] * 35 / 520)) < 0.001, "x " .. x .. " y " .. y)
	end
end)

test("a side card opens on the first click and applies on the second", function()
	sent = {}
	local list, open = cards(), openCard()
	local side
	for i, c in ipairs(list) do
		if c == open or c.at == open.at then
			side = list[i + 2]
		end
	end
	side.card.p.onClick()
	settle()
	assert(#sent == 0 and openCard().at == side.at, "opened")
	openCard().card.p.onClick()
	assert(#sent == 1 and sent[1].action == "apply")
end)

test("holding an arrow keeps moving and settles, in every strip layout", function()
	for _, name in ipairs({ "slices", "stage", "hand", "depth" }) do
		find("layouts").p.onChange("0", name)
		settle()
		local before = title()
		for _ = 1, 40 do
			env.onKey("Right", true, true)
			env.onFrameTick("8")
			assert(#cards() > 0)
		end
		assert(settle() > 1 and title() ~= before, name)
		local open = openCard()
		assert(math.abs(open.x + open.w / 2 - find("root").p.width / 2) < 1, name .. ": the selection is in the middle")
	end
	find("layouts").p.onChange("0", "slices")
	settle()
end)

test("the wheel steps once per turn and never by itself", function()
	local function wheel()
		return all("^wheel%-")[1]
	end
	find("layouts").p.onChange("0", "hand")
	local before = title()
	wheel().p.onScroll("0", "8.4") -- a new scroll view reports its way to the middle
	wheel().p.onScroll("4", "8.4")
	settle()
	assert(title() == before, "opening a layout does not move")
	local from = tonumber(find("count").p.text:match("^(%d+)"))
	wheel().p.onScroll("6.1", "8.4")
	wheel().p.onScroll("8.4", "8.4")
	settle()
	wheel().p.onScroll("4", "8.4")
	assert(tonumber(find("count").p.text:match("^(%d+)")) == from + 1, "one step forward")
	local reveal = wheel().p.revealKey
	wheel().p.onScroll("0", "8.4")
	assert(wheel().p.revealKey ~= reveal, "asks for the middle again")
	settle()
	assert(title() == before, "one step back")
	find("layouts").p.onChange("0", "slices")
	settle()
end)

test("sorts by name, newest, recently used, colour and size", function()
	find("sort").p.onChange("1")
	key("Home")
	assert(title() == "Item 002", title()) -- 001 is hidden by its Steam rating
	find("sort").p.onChange("2")
	key("Home")
	assert(title() == "Item 435", "newest download, then newest upload: " .. title())
	find("sort").p.onChange("3")
	key("Home")
	local first = title()
	key("Right")
	key("Right")
	assert(first ~= "Item 001" and find("pill-used"), "recent first")
	local m = modules["./model.luau"]
	local paint = {}
	assert(m.readImages(lines({
		{ "d", "d", "", 30, 10, 0, 1, "", "", "", "red", "#600800", 0 }, { "g", "g", "", 10, 10, 0, 1, "", "", "", "green", "#20c040", 0 },
		{ "m", "m", "", 40, 10, 0, 1, "", "", "", "mono", "#808080", 0 }, { "r", "r", "", 20, 10, 0, 1, "", "", "", "red", "#ff1000", 0 },
	}), 1, paint, 99) == nil)
	local function order(by)
		local ids = ""
		for _, item in ipairs(m.select(paint, { kind = "all", sort = by, favorites = {}, fit = "any" })) do
			ids = ids .. item.id
		end
		return ids
	end
	assert(order("colour") == "drgm", order("colour"))
	assert(order("size") == "mdrg", order("size"))
end)

test("types, colours and favorites filter", function()
	find("kinds").p.onChange("2", "video")
	find("sort").p.onChange("1")
	key("Home")
	assert(title() == "Item 003", title())
	find("hue-blue").p.onClick()
	key("Home")
	assert(title() == "Item 015", title())
	find("hue-blue").p.onClick()
	key("ctrl+Down")
	assert(find("hue-red").p.borderWidth == 2, "Ctrl+Down picks the first colour")
	key("ctrl+Up")
	assert(find("hue-red").p.borderWidth == 0)
	assert(title() == "Item 015", "the wallpaper a filter hid is selected again: " .. title())
	find("only-favorites").p.onClick()
	assert(find("empty") and not find("count"))
	find("only-favorites").p.onClick()
	assert(title() == "Item 015", "back on the same item: " .. title())
end)

test("details, keys and a random pick", function()
	key("ctrl+i")
	assert(find("details-sheet") and find("line-added") and find("pill-tag-1"))
	find("pill-tag-1").p.onClick()
	settle()
	assert(not find("details-sheet") and search().p.value == "Game", "a tag searches for itself")
	search().p.onChange("")
	key("F1")
	assert(find("help-sheet"))
	key("F1")
	assert(not find("help-sheet"))
	local before = title()
	key("ctrl+r")
	assert(title() ~= before)
end)

test("a random pick skips the ones shown last", function()
	local model = luauRequire("./model.luau")
	local list, used = {}, {}
	for i = 1, 10 do
		list[i] = { id = tostring(i) }
		used[tostring(i)] = i <= 6 and i or nil
	end
	-- 6 to 2 were shown last (half of ten); 7 is selected.
	local got = {}
	for n = 1, 40 do
		got[model.random(list, 7, used, function(max) return (n - 1) % max + 1 end)] = true
	end
	for i = 1, 10 do
		assert((got[i] or false) == (i == 1 or i >= 8), "card " .. i)
	end
	assert(model.random({ { id = "a" }, { id = "b" } }, 1, { b = 5 }, function() return 1 end) == 2, "two cards always swap")
end)

test("pictures: size filter follows the output", function()
	finish()
	key("ctrl+Right")
	assert(find("kinds").p.selectedIndex == 3 and find("image-bar"))
	assert(jobs[1].argv[2] == "images")
	finish()
	assert(title() == "wide" and count() == 1)
	all("^output%-")[1].p.onChange("1")
	assert(title() == "tall", title())
	assert(not find("configure"), "pictures have no engine settings")
	find("fit").p.onChange("2")
	key("Home")
	assert(title() == "small", title())
	all("^collections%-")[1].p.onChange("2")
	assert(title() == "tall")
	all("^collections%-")[1].p.onChange("1")
	find("fit").p.onChange("0")
	assert(find("empty") and not find("clear-filters"), "nothing of this collection is sharp here")
	find("any-size").p.onClick()
	assert(find("fit").p.selectedIndex == 2 and title() == "small" or title() == "wide")
	all("^collections%-")[1].p.onChange("2")
end)

test("a short list does not repeat cards and stops at its ends", function()
	all("^collections%-")[1].p.onChange("0")
	key("Home")
	assert(#cards() == 3)
	key("Left")
	assert(title() == "small", "stops at the start")
	key("End")
	local last = title()
	key("Right")
	assert(title() == last, "stops at the end")
end)

-- An old bug: after a change of layout the wall was blank until the user scrolled up. The panel took the shell's
-- offset for its own units, and kept it when the shell had started over.
test("wall: rows are built where the shell is and the selection is in view, on every way in", function()
	find("kinds").p.onChange("0", "live")
	find("sort").p.onChange("1")
	key("End")
	key("ctrl+g")
	find("layouts").p.onChange("0", "wall")
	settle()
	host.check("the button")
	assert(#all("^tile%-") < 130, "tiles built: " .. #all("^tile%-"))
	host.wheel(-2500)
	host.check("the wheel, far up", false)
	host.wheel(-90)
	host.check("a little more", false)
	host.wheel(2590)
	assert(host.offset > 0)
	host.check("and all the way back")
	key("ctrl+g")
	key("ctrl+g")
	for _ = 1, 3 do
		key("ctrl+g")
	end
	assert(find("grid"))
	host.check("Ctrl+G all the way round")
	local function press(name, value)
		return function() find(name).p.onClick(value) end
	end
	for _, way in ipairs({
		{ "search", function() search().p.onChange("nature") end, function() search().p.onChange("") end },
		{ "sort", function() key("ctrl+s") end, function() find("sort").p.onChange("1") end },
		{ "colour", press("hue-red"), press("hue-red") },
		{ "type", function() key("ctrl+Right") end, function() key("ctrl+Left") end },
		{ "the eye", press("nsfw"), press("nsfw") },
		{ "monitor", function() all("^output%-")[1].p.onChange("1") end, function() all("^output%-")[1].p.onChange("0") end },
		{ "random", function() key("ctrl+r") end, function() key("ctrl+r") end },
		{ "layout", function() key("ctrl+g") end, function() find("layouts").p.onChange("0", "wall") end },
	}) do
		for _, from in ipairs({ -99999, -3000, 700, 99999 }) do
			for n = 2, 3 do
				if find("grid") then
					host.wheel(from)
					host.check("the wheel before " .. way[1], false)
				end
				way[n]()
				settle()
				if find("grid") then
					host.check(way[1] .. " " .. n)
				end
			end
		end
	end
	key("ctrl+e")
	assert(find("config-scroll"), "a form")
	env.onClose()
	reopen()
	settle()
	host.check("reopened")
	host.wheel(1500)
	local before = title()
	key("ctrl+e")
	env.onClose()
	reopen()
	host.check("reopened before the way in is over")
	assert(title() == before, "on the same wallpaper")
	settle()
end)

test("wall: the keyboard takes the view along", function()
	key("Home")
	host.check("Home")
	for _ = 1, 30 do
		key("Down")
		host.check("Down")
	end
	key("End")
	host.check("End")
	for _, chord in ipairs({ "Right", "Up", "Prior", "Left", "Next" }) do
		key(chord)
		host.check(chord)
	end
	host.wheel(-99999)
	host.check("scrolled away", false)
	key("Left")
	host.check("an arrow after scrolling away comes back to the selection")
end)

test("wall: rows fill the width, keep the shapes and lose nobody", function()
	local m, items = modules["./model.luau"], {}
	for i = 1, 301 do
		items[i] = { cw = ({ 1600, 900, 1080, 5000 })[i % 4 + 1], ch = ({ 900, 1600, 1080, 900 })[i % 4 + 1] }
	end
	local rows, height = m.wallRows(items, 1000, 100, 5)
	local expected = 1
	for r, row in ipairs(rows) do
		assert(row.first == expected)
		expected = row.last + 1
		local tail = row.cells[#row.cells]
		if r < #rows then
			assert(math.abs(tail.x + tail.w - 1000) < 0.01, "row " .. r .. " ends at " .. tail.x + tail.w)
		end
		assert(row.h <= 101 and row.h > 40, row.h)
	end
	assert(expected == 302 and math.abs(rows[#rows].y + rows[#rows].h - height) < 0.01)
	assert(#m.wallRows({}, 1000, 100, 5) == 0)
	for i = 1, 301, 7 do
		local down = m.wallMove(rows, i, "Down", 301, 3)
		assert(m.wallRowOf(rows, down) == math.min(#rows, m.wallRowOf(rows, i) + 1))
	end
end)

test("hover lifts a tile and comes back to rest", function()
	key("Home")
	local tile = all("^tile%-")[2]
	local name = tile.p.key
	tile.p.onHover("true", "")
	settle()
	assert(find(name).p.scale > 1.02)
	tile.p.onHover("false", "")
	settle()
	assert(find(name).p.scale == 1)
end)

test("wall: the first click selects, the second one sets", function()
	sent = {}
	local tile = all("^tile%-")[3]
	tile.p.onClick()
	settle()
	assert(#sent == 0 and find(tile.p.key).children[1].p.border == "on_surface")
	find(tile.p.key).p.onClick()
	assert(#sent == 1 and "tile-" .. sent[1].id == tile.p.key)
	key("Home")
end)

test("favorites are saved without losing the service's data", function()
	find("sort").p.onChange("1")
	key("Home")
	local before = #files["/data/data.json"].favorites
	key("ctrl+f")
	local data = files["/data/data.json"]
	assert(#data.favorites == before + 1 and data.cycle == "kept")
	key("ctrl+f")
	assert(#files["/data/data.json"].favorites == before)
end)

test("multi-select marks, starts a cycle and clears", function()
	sent = {}
	find("multi").p.onClick()
	key("Return")
	key("Right")
	key("Return")
	assert(sent[2].action == "select" and #sent[2].ids == 2 and #all("^number$") == 2)
	find("cycle-minutes").p.onChange("60")
	find("order").p.onChange("1")
	find("cycle-toggle").p.onClick()
	assert(sent[3].action == "cycle" and sent[3].enabled and sent[3].minutes == 60 and sent[3].order == "random")
	find("cycle-clear").p.onClick()
	assert(#sent[4].ids == 0)
	find("multi").p.onClick()
end)

test("a running cycle does not turn Enter into a mark", function()
	local mine = {}
	for name, output in pairs(state.lwe_status.outputs) do
		mine[name] = output
		output.cycle_enabled, output.cycle_minutes, output.selection = true, 60, { "1", "2" }
	end
	reopen()
	assert(#all("^cycle%-bar$") == 0 and find("multi").p.glyph == "repeat")
	sent = {}
	key("Return")
	assert(sent[1].action == "apply")
	find("multi").p.onClick()
	assert(#all("^cycle%-bar$") == 1 and find("cycle-toggle"))
	reopen()
	assert(#all("^cycle%-bar$") == 0, "multi-select is for one opening")
	for _, output in pairs(mine) do
		output.cycle_enabled, output.selection = nil, nil
	end
	reopen()
end)

test("the eye shows everything, for this opening only", function()
	reopen()
	finish()
	find("nsfw").p.onClick()
	assert(count() == 436)
	env.onClose()
	reopen()
	assert(count() == 392)
	watchers.lwe_status({ outputs = state.lwe_status.outputs, nsfw = {}, sfw = true })
	find("nsfw").p.onClick()
	assert(sent[1].action == "sfw" and sent[1].enabled == false)
	watchers.lwe_status(state.lwe_status)
end)

test("large previews are used once they exist", function()
	local before = library[2].large
	library[2].large = 4
	env.onClose()
	local m, items = modules["./model.luau"], {}
	assert(m.readLive(live(library), 1, items, 9999) == nil and #items == 436)
	assert(items[2].large and not items[4].large and items[10].nsfw and items[2].tags[1] == "Nature")
	library[2].large = before
end)

test("settings forms open, apply with Enter and go back", function()
	reopen()
	files["/w/2/project.json"] = { general = { properties = {
		speed = { type = "slider", text = "Speed", value = 1, min = 0, max = 5, order = 1 },
		extra = { type = "bool", text = "Extra", value = true, condition = "speed.value > 3", order = 2 },
	} } }
	key("Home")
	key("ctrl+e")
	assert(find("config-scroll"))
	key("Return")
	assert(sent[#sent].action == "options" and sent[#sent].id == "100002", tostring(sent[#sent].action))
	local sentBefore = #sent
	key("Right")
	assert(#sent == sentBefore and find("config-scroll"), "arrows do not leave the form")
	assert(find("root").p.onClick == nil, "a click beside a form does not throw it away")
	reopen("defaults")
	assert(find("defaults-scroll"))
	key("Return")
	assert(sent[#sent].action == "defaults")
	reopen("config:100007")
	assert(find("config-scroll"))
end)

test("contexts and the remembered view", function()
	reopen("images")
	assert(find("kinds").p.selectedIndex == 3)
	env.onClose()
	local v = files["/data/data.json"].view
	assert(v.kind == "image" and v.layout == "wall" and v.sort == "name" and v.id, "saved")
	reopen("live")
	assert(find("kinds").p.selectedIndex == 0)
	env.onClose()
end)

test("on the narrow monitor everything still fits", function()
	focused = "DP-1"
	reopen()
	assert(find("root").p.width == 989, tostring(find("root").p.width))
	settle()
	host.check("the narrow monitor")
	for _ = 1, 5 do
		key("ctrl+g")
		for _, bar in ipairs({ "toolbar", "filters" }) do
			assert(find(bar).p.width <= 989)
		end
	end
	key("ctrl+g")
	assert(find("strip"))
	assert(find("kinds").p.options[1].label == nil and find("kinds").p.options[1].tooltip)
	env.onClose()
	focused = "HDMI-A-1"
end)

-- One monitor showed the other's layout: after a move to the other monitor the shell still names the first one.
test("the panel is drawn for the monitor it opens on, whatever the shell thinks", function()
	local late
	for _, case in ipairs({ { "DP-1", "HDMI-A-1", 989 }, { "HDMI-A-1", "DP-1", 2500 }, { "DP-1", "HDMI-A-1", 989 } }) do
		focused, shellThinks = case[1], case[2]
		reopen()
		local w = find("root").p.width
		assert(case[3] == 989 and w == 989 or case[3] > 989 and w > 2000, case[1] .. ": " .. w)
		assert(all("^output%-")[1].p.options[all("^output%-")[1].p.selectedIndex + 1] == case[1], "the selector starts on this monitor")
		settle()
		env.onClose()
	end
	focused, shellThinks = "HDMI-A-1", nil
	hyprland, tree = function(cb) late = cb end, nil
	reopen()
	assert(tree == nil, "nothing is drawn for a guess")
	env.onKey("Return", true, false)
	assert(#sent == 0)
	env.onClose()
	answer(late)
	assert(tree == nil, "an answer after closing is ignored")
	for _, silent in ipairs({ function() end, false }) do
		hyprland = silent
		reopen()
		settle()
		assert(find("root").p.width > 2000, "without an answer the shell's own idea is used")
		env.onClose()
	end
	hyprland = answer
end)

test("a first start shows ghost cards, then the empty state", function()
	local kept = files["/home/.cache/lwe/library.tsv"]
	files["/home/.cache/lwe/library.tsv"] = nil
	env.onOpen()
	finish()
	env.onClose()
	env.onOpen()
	assert(find("ghosts") and find("reading") and ticks, "moving while lwe reads")
	finish()
	settle()
	assert(find("empty") and not find("clear-filters"))
	env.onClose()
	files["/home/.cache/lwe/library.tsv"] = kept
end)

-- A laptop on battery needs several callbacks for one search.
test("Enter waits for the search it was typed after", function()
	reopen("live")
	settle()
	key("ctrl+g")
	local was, before = slow, count()
	slow, held = true, true
	search().p.onChange("item 012")
	assert(count() == before, "the old list stays up meanwhile")
	env.onKey("Return", true, false)
	assert(#sent == 0, "nothing is applied for the old list")
	slow, held = was, false
	drain()
	assert(#sent == 1 and sent[1].id == "100012", sent[1] and sent[1].id)
	env.onClose()
end)

test("closing in the middle of a search, then opening again", function()
	reopen("live")
	local was = slow
	slow, held = true, true
	search().p.onChange("item 012")
	env.onClose()
	reopen("live")
	env.onKey("Right", true, false)
	slow, held = was, false
	drain()
	settle()
	assert(count() == 392, count())
	env.onClose()
end)

test("a closed panel does no work", function()
	tree = nil
	watchers.lwe_status(state.lwe_status)
	env.onKey("Right", true, false)
	assert(tree == nil and not ticks)
end)

test("thousands of pictures: read in parts, sorted like a comparing sort, fast", function()
	local m, rows = modules["./model.luau"], {}
	for i = 1, 5000 do
		rows[i] = { "/p/" .. i, string.format("p%05d", i), "c" .. i % 7, 1000 + i * 7919 % 4000, 1000 + i * 104729 % 3000, i * 31 % 900, i, "/t", 800, 450,
			i % 9 == 0 and "mono" or "red", string.format("#%06x", i * 7907 % 16777216), 1 }
	end
	local text, items, at, parts = lines(rows), {}, 1, 0
	while at do
		at = m.readImages(text, at, items, 400)
		parts = parts + 1
	end
	assert(#items == 5000 and parts == 13, #items .. " in " .. parts)
	local few = {}
	m.readLive(live({ library[1], library[2], library[3] }), 1, few, 9)
	assert(#few == 3 and few[1].name == "Item 001")
	local pool = m.merge(few, items)
	assert(#pool == 5003 and pool[1].name == "Item 001" and pool[5003].name == "p05000")
	local value = {
		newest = function(i) return -i.added end, colour = function(i) return math.floor(i.hueKey * 1000) end,
		size = function(i) return i.w and -i.w * i.h or -math.huge end, name = function() return 0 end,
	}
	for by, of in pairs(value) do
		local got = m.select(pool, { kind = "all", sort = by, fit = "any" })
		assert(#got == 5003)
		for n = 2, #got do
			local a, b = got[n - 1], got[n]
			assert(of(a) < of(b) or of(a) == of(b) and (a.key < b.key or a.tie > b.tie), by .. " at " .. n)
		end
	end
end)

local failed = 0
for _, t in ipairs(tests) do
	local ok, err = xpcall(t[2], debug.traceback)
	if not ok then
		failed = failed + 1
	end
	print((ok and "ok   " or "FAIL ") .. t[1] .. (ok and "" or "\n" .. tostring(err)))
end
local start = os.clock()
reopen()
for _ = 1, 100 do
	search().p.onChange("i")
	search().p.onChange("")
end
print(string.format("time %.2f ms per search over 436 items", (os.clock() - start) * 1000 / 200))
os.exit(failed == 0 and 0 or 1)
