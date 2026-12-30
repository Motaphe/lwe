--!nonstrict
-- The picker: Workshop items and pictures floating over the desktop, in five layouts. Started from W-Engine 1.4.0
-- (TadomiKa-Ari, MIT); the look follows skwd-wall (liixini, MIT; no code taken). See README.md.
--
-- Owns no processes and no timers: every action is published on noctalia.state for service.luau to carry out. The
-- lists come from two files lwe writes (`lwe library`, `lwe images`), all sorting and layout maths is in model.luau.

local model = require("./model.luau")
local forms = require("./forms.luau")
local slices = require("./slices.luau").new("lwe_slice") -- the lists take longer than one callback may

local REQUEST_KEY = "lwe_request"
local STATUS_KEY = "lwe_status"
local LWE = noctalia.expandPath("~/.local/bin/lwe")
local LIBRARY = noctalia.expandPath("~/.cache/lwe/library.tsv")
local IMAGES = noctalia.expandPath("~/.cache/lwe/images.tsv")
local LWE_STATE = noctalia.expandPath("~/.local/state/lwe/state.json")
local SUSPENDED = (noctalia.getenv("XDG_RUNTIME_DIR") or "/run/user/1000") .. "/lwe/suspended"

-- plugin.toml's size; the host cuts it down to the output, and pads the content. BAR_ROOM is what the bar may take.
local PANEL_W, PANEL_H, PANEL_PAD, OUTPUT_MARGIN, BAR_ROOM = 2740, 1760, 14, 16, 90
local KIND_GLYPH = { live = "movie", scene = "sparkles", video = "video", image = "photo", all = "stack-2", web = "movie" }
local LAYOUT_GLYPH = { slices = "columns-3", stage = "slideshow", hand = "cards", depth = "versions", wall = "layout-board-split" }
local FIT_MODES = { "sharp", "shape", "any" }
local ORDERS = { "sequential", "random" }
local WALL_GAP, WALL_PAD = 5, 8
local LIGHT = "#f4f4f7" -- text straight on the dark veil, whatever the theme

local render, animate, arrive -- forward: controls re-render through these

local isOpen = false
local view = "browse" -- browse | config | defaults
local width, height, narrowPanel = PANEL_W - PANEL_PAD * 2, PANEL_H - PANEL_PAD * 2, false
local inner = width -- what the bars and the wall take of it
local status = {}
local outputName = nil

-- Browsing state. kind, sort, layout, collection, fit and the selected item are remembered.
local kind, sort, layout = "live", "favorites", "slices"
local collection, fit = "", "sharp"
local query, hue, favOnly = "", "", false
local showNsfw = false -- resets on every open; never touches the global SFW mode
local wantedId, standIn = nil, nil -- the item to come back to, and the one selected while a filter hides it

local live, images = nil, nil -- items, cached with the mtime of their file
local liveStamp, imageStamp = nil, nil
local both, reading = nil, {} -- the two lists merged; per file, how far it is read
local collections = {}
local indexing = {} -- "library" / "images" -> true while lwe scans
local list = {}
local used = {}

local index = 1 -- selected item in `list`
local target, pos, speed = 1, 1, 0 -- strip position it moves to, where it is now, and how fast
local hovered = nil -- list index; "w" .. index on the wall
local lift = {} -- hovered key -> 0..1, eased
local shown = { now = nil, before = nil, t = 1 } -- items of the backdrop and the stage's big picture
local enter, veiled = 1, false -- the cards' way in; whether the backdrop is already there
local details, sheet, help = false, 0, false
local waiting, pulse = false, 0 -- nothing to show yet: ghost cards
local wheelRev, wheelRest, wheelReady = 0, 0, nil -- wheelReady: the layout whose scroll view has found its middle
local opening = "" -- the context the panel was opened with
local coming, visit = nil, 0 -- ms left to learn which monitor the panel is on, then math.huge until the first list is there
local uiScale = 1
local ticking = false
local focusRev = 0
local scrollOffset, drawnOffset = 0, 0 -- the wall: where the shell is, and where we last drew
-- Bring the selection into view, once. The shell acts on a key that is new to it, and forgets a key whose tile is not
-- built: so the key alternates, and goes as soon as the user scrolls (else the way back would jump to the selection).
local reveal, revealKey, revealing = false, nil, false
local wallUp = false -- the last tree had the wall, so the shell still has its offset

local multiSelect = false
local selected = {} -- ids in rotation order
local minutesText = "15"
local order = "sequential"

local function tr(key, subst)
	if subst then
		return noctalia.tr(key, subst)
	end
	return noctalia.tr(key)
end

local function asTable(value)
	return type(value) == "table" and value or {}
end

-- ── Service ──────────────────────────────────────────────────────────────────

local seq = 0

local function send(payload)
	seq = seq + 1
	-- The service ignores a repeated nonce, so it must differ across script reloads that reset the counter.
	payload.nonce = tostring(seq) .. ":" .. tostring(os.clock and os.clock() or 0)
	payload.output = outputName
	noctalia.state.set(REQUEST_KEY, payload)
end

local function outputStatus()
	return asTable(asTable(status.outputs)[outputName or ""])
end

local function canStop()
	if outputName == "Span" then
		return status.span ~= nil
	elseif outputName ~= "All" then
		local state = outputStatus()
		return state.current ~= nil or state.restorable == true
	end
	for _, entry in pairs(asTable(status.outputs)) do
		if type(entry) == "table" and (entry.current ~= nil or entry.restorable == true) then
			return true
		end
	end
	return false
end

-- Outputs that show `id` now.
local function showingOn(id)
	local names = {}
	for name, entry in pairs(asTable(status.outputs)) do
		if type(entry) == "table" and entry.current == id then
			table.insert(names, name)
		end
	end
	table.sort(names)
	return names
end

local function sfwMode()
	return status.sfw == true
end

local function hidesNsfw()
	return not showNsfw or sfwMode()
end

-- ── Plugin data: favorites and the remembered view ───────────────────────────

local favorites = {} -- { nb, name, path, kind }, oldest first; the service keeps this key when it saves
local favoriteRank = {}

local function dataPath()
	return noctalia.pluginDataDir() .. "/data.json"
end

local function readJson(path)
	local raw = noctalia.readFile(path)
	local ok, decoded = pcall(function()
		return raw and noctalia.json.decode(raw) or nil
	end)
	return ok and type(decoded) == "table" and decoded or {}
end

local function updateData(change)
	local data = readJson(dataPath())
	change(data)
	noctalia.writeFile(dataPath(), noctalia.json.encode(data))
end

local function rankFavorites()
	favoriteRank = {}
	for i, item in ipairs(favorites) do
		if type(item) == "table" and item.nb ~= nil then
			favoriteRank[tostring(item.nb)] = i
		end
	end
end

local function loadData()
	local data = readJson(dataPath())
	favorites = asTable(data.favorites)
	rankFavorites()
	return data
end

local function restoreView(v)
	if type(v) ~= "table" then
		return
	end
	kind = table.find(model.KINDS, v.kind) and v.kind or v.source == "images" and "image" or "live"
	sort = table.find(model.SORTS, v.sort) and v.sort or "favorites"
	layout = table.find(model.LAYOUTS, v.layout) and v.layout or v.layout == "grid" and "wall" or "slices"
	collection = type(v.collection) == "string" and v.collection or ""
	fit = table.find(FIT_MODES, v.fit) and v.fit or "sharp"
	wantedId = type(v.id) == "string" and v.id or nil
end

local function saveView()
	local item = list[index]
	updateData(function(data)
		data.view = { kind = kind, sort = sort, layout = layout, collection = collection, fit = fit, id = item and item.id or wantedId }
	end)
end

-- ── Library ──────────────────────────────────────────────────────────────────

local function fileStamp(path)
	local info = noctalia.fileInfo(path)
	return info and (tostring(info.mtime) .. ":" .. tostring(info.size)) or nil
end

-- Reads a list lwe wrote if it has changed. A read that is cut off by a new one goes on where it was.
local function readList(path, stamp, old, read, pause)
	local now = fileStamp(path)
	if old and now == stamp then
		return old, stamp
	end
	local r = reading[path]
	if not r or r.stamp ~= now then
		r = { stamp = now, text = noctalia.readFile(path) or "", at = 1, items = {} }
		reading[path] = r
	end
	while r.at do
		pause()
		r.at = read(r.text, r.at, r.items, 20)
	end
	reading[path] = nil
	both = nil
	return r.items, now
end

local function loadLists(pause)
	if kind ~= "image" or opening:sub(1, 6) == "config" then
		live, liveStamp = readList(LIBRARY, liveStamp, live, model.readLive, pause)
	end
	if kind ~= "image" and kind ~= "all" then
		return
	end
	local before = images
	images, imageStamp = readList(IMAGES, imageStamp, images, model.readImages, pause)
	if images ~= before then
		collections = model.collections(images, pause)
		if collection ~= "" and not table.find(collections, collection) then -- a remembered collection that is gone
			collection = ""
		end
	end
end

local function withImages()
	return kind == "image" or kind == "all"
end

local function outputSize()
	local w, h = tostring(outputStatus().size or ""):match("^(%d+)x(%d+)$")
	return tonumber(w), tonumber(h) -- nil for All, Span or a size not known yet
end

local function snap(i)
	index = math.max(1, math.min(#list, i))
	target, pos, speed = index, index, 0
	reveal = true
end

-- Rebuilds `list`, then calls `after`; the selection stays on the same item when it is still there.
-- On a slow machine this takes several callbacks. A newer call takes over, with the `after` of the one it replaces.
local asked = { after = {}, toFirst = false }
local function refilter(keep, after)
	local at = list[index] and list[index].id
	if at and at ~= standIn then
		wantedId = at
	end
	asked.toFirst = asked.toFirst or keep == false
	table.insert(asked.after, after)
	local outW, outH = outputSize()
	slices.run(function(pause)
		loadLists(pause)
		local pool = kind == "image" and images or live
		if kind == "all" then
			both = both or model.merge(live, images, pause)
			pool = both
		end
		return model.select(pool, {
			kind = kind, query = query, hue = hue, sort = sort, favOnly = favOnly, favorites = favoriteRank, used = used,
			hideNsfw = hidesNsfw(), nsfw = asTable(status.nsfw), collection = collection, fit = fit, outW = outW, outH = outH,
		}, pause)
	end, function(found, err)
		local id = not asked.toFirst and wantedId or nil
		local run = asked.after
		asked = { after = {}, toFirst = false }
		if found then
			list = found
			local place = id and model.indexOf(list, id)
			snap(place or 1)
			standIn = not place and list[index] and list[index].id or nil
		end
		for _, f in ipairs(run) do
			f()
		end
		if err then
			error(err, 0)
		end
	end)
end

local function changed(keep)
	local before = list[index]
	refilter(keep, function()
		if list[index] ~= before then
			enter = math.min(enter, 0.35)
		end
		hovered, lift = nil, {}
		animate()
		render()
	end)
end

-- Rescans with lwe and builds missing cards, in 40 s slices (the host kills a job at 60 s).
local function scan(verb, more)
	if indexing[verb] then
		return
	end
	indexing[verb] = true
	local started = noctalia.runAsync({ LWE, verb, "--update", "--budget", "40", more }, function(result)
		indexing[verb] = nil
		local r = result.exitCode == 0 and noctalia.json.decode(result.stdout or "") or nil
		if type(r) ~= "table" then
			local lines = string.split(noctalia.string.trim(result.stderr or ""), "\n")
			if not result.timedOut and lines[#lines] ~= "" then
				noctalia.notifyError(tr("panel.title"), lines[#lines])
			end
			render()
			return
		end
		if r.changed then
			changed()
		else
			render() -- clears the "Building previews" label
		end
		if (tonumber(r.pending) or 0) > 0 and isOpen then
			scan(verb, more)
		end
	end, 58000)
	if not started then
		indexing[verb] = nil
	end
end

-- ── Actions ──────────────────────────────────────────────────────────────────

local function selectionIndex(id)
	return table.find(selected, id)
end

local function toggleSelection(id)
	local at = selectionIndex(id)
	if at then
		table.remove(selected, at)
	else
		table.insert(selected, id)
	end
	send({ action = "select", ids = selected })
end

local function activate(item)
	if not item then
		return
	end
	if multiSelect then
		toggleSelection(item.id)
	else
		used[item.id] = os.time()
		send({ action = "apply", id = item.id })
	end
	render()
end

local function toggleFavorite(item)
	if not item then
		return
	end
	local at = favoriteRank[item.id]
	if at then
		table.remove(favorites, at)
	else
		table.insert(favorites, { nb = item.id, name = item.name, path = item.thumb, kind = item.kind == "image" and "image" or nil })
	end
	rankFavorites()
	updateData(function(data)
		data.favorites = favorites
	end)
	render() -- the order follows on the next filter change, so the card does not jump away
end

local function configure(item)
	if item and item.dir then
		forms.openConfig(item.id, item.name, item.dir)
		view = "config"
		render()
	end
end

local function refocus() -- a click takes the keyboard from the search field; a new key gives it back
	focusRev = focusRev + 1
end

local function setKind(value)
	if value == kind then
		return
	end
	kind = value
	if withImages() then
		scan("images")
	end
	changed()
end

local function step(values, current, by)
	local at = table.find(values, current) or 1
	return values[(at - 1 + by) % #values + 1]
end

-- ── Motion ───────────────────────────────────────────────────────────────────

animate = function()
	if not ticking and isOpen then
		ticking = true
		panel.setNeedsFrameTick(true)
	end
end

local function approach(value, goal, dt, ms) -- a straight line; the drawing rounds it off
	if value < goal then
		return math.min(goal, value + dt / ms)
	end
	return math.max(goal, value - dt / ms)
end

-- The picture behind the cards and the stage's big one: `shown.now` fades in over `shown.before`.
local function follow(item)
	if item and (not shown.now or shown.now.id ~= item.id) then
		shown = { now = item, before = shown.now, t = shown.now and 0 or 1 }
		return true
	end
	return shown.t < 1
end

function onFrameTick(deltaMs)
	local dt, moving = math.min(tonumber(deltaMs) or 16, 64), false
	local arrived
	if coming then
		coming = coming - dt
		if coming <= 0 then
			arrive(nil)
		end
		return
	end
	pos, speed, arrived = model.spring(pos, speed, target, dt, 15)
	moving = moving or not arrived
	if math.abs(target - pos) < 0.6 then
		moving = follow(list[index]) or moving
	end
	shown.t = approach(shown.t, 1, dt, 300)
	enter = approach(enter, 1, dt, 420)
	veiled = veiled or enter == 1
	sheet = approach(sheet, details and 1 or 0, dt, 200)
	wheelRest = math.max(0, wheelRest - dt)
	moving = moving or shown.t < 1 or enter < 1 or wheelRest > 0 or sheet ~= (details and 1 or 0)
	for key, value in pairs(lift) do
		local v, done = model.ease(value, key == hovered and 1 or 0, dt, 60)
		lift[key] = v
		if not done then
			moving = true
		elseif v == 0 then
			lift[key] = nil
		end
	end
	if waiting then -- the ghost cards of a first start
		pulse = pulse + dt / 1000
		moving = true
	end
	if not moving then
		ticking = false
		panel.setNeedsFrameTick(false)
		shown.before = nil
		if #list > 0 and layout ~= "wall" then -- keep the numbers small after going round
			target = model.wrap(target, #list)
			pos = target
		end
	end
	render()
end

local function onHover(key)
	return function(state)
		if state == "true" then
			hovered = key
			lift[key] = lift[key] or 0
		elseif hovered == key then
			hovered = nil
		end
		animate()
	end
end

-- Moves the strip to an unbounded position; a far jump only plays its last few cards.
local function slideTo(position)
	standIn = nil
	local g = 6
	target = position
	if math.abs(target - pos) > g then
		pos = target + (pos > target and g or -g)
	end
	index = model.wrap(target, #list)
	hovered = nil
	animate()
	render()
end

local function wrapsAround()
	return model.wraps(#list, 10)
end

local function stepBy(by)
	if #list == 0 then
		return
	elseif wrapsAround() then
		slideTo(target + by)
	else
		slideTo(math.max(1, math.min(#list, target + by)))
	end
end

-- Selects list entry `i` in whatever layout is up.
local function goTo(i)
	if layout == "wall" then
		index, target, pos, speed, standIn = i, i, i, 0, nil
		reveal = true
		animate()
		render()
	else
		slideTo(i)
	end
end

local function setLayout(name)
	if name ~= layout then
		layout = name
		snap(index)
		enter = 0
		hovered, lift = nil, {}
		animate()
		render()
	end
end

local function randomPick()
	if #list > 1 then
		goTo(model.random(list, index, used, math.random))
	end
end

local function toggleDetails()
	details = not details and list[index] ~= nil
	help = false
	animate()
	render()
end

local function toggleHelp()
	help = not help
	render()
end

local function setHue(value)
	hue = value
	refocus()
	changed()
end

local function setSort(value)
	sort = value
	changed()
end

-- ── Small pieces ─────────────────────────────────────────────────────────────

local function nothing() end -- a click that must not reach the backdrop, which closes the panel

local function dim(text, more)
	local o = { text = text, fontSize = 11, color = "on_surface_variant" }
	for k, v in pairs(more or {}) do
		o[k] = v
	end
	return ui.label(o)
end

-- Things on top of each other: { key, x, y, width, node } from back to front. A layer is a line 1 px high whose child hangs
-- out of it, because the shell has no layered container.
local function layers(list)
	local out = {}
	for _, l in ipairs(list) do
		if l then
			table.insert(out, ui.column({
				key = "at-" .. l[1], width = l[4], height = 1, align = "start", translateX = l[2], translateY = l[3] - #out,
			}, { l[5] }))
		end
	end
	return out
end

-- Leans `child` to the right by model.SLANT. A turn, a stretch and a second turn add up to a shear, which the shell has
-- no property for; clicks follow it.
local SHEAR_X = math.sqrt(1 + model.SLANT ^ 2 / 4) + model.SLANT / 2
local SHEAR_Y = SHEAR_X - model.SLANT
local function slanted(key, w, h, child)
	return ui.column({ key = key, width = w, height = h, rotation = -math.deg(math.atan(1 / SHEAR_X)), scaleX = SHEAR_X, scaleY = SHEAR_Y }, {
		ui.column({ key = "turn", width = w, height = h, rotation = math.deg(math.atan(SHEAR_X)) }, { child }),
	})
end

local function pill(key, glyph, text, role, onClick)
	local children = {}
	if glyph then
		table.insert(children, ui.glyph({ name = glyph, size = 12, color = role or "on_surface_variant" }))
	end
	table.insert(children, ui.label({ text = text, fontSize = 11, color = role or "on_surface", maxLines = 1, maxWidth = 360 }))
	return ui.row({
		key = "pill-" .. key, gap = 5, align = "center", paddingH = 10, paddingV = 4, radius = 11, fill = "surface_container/0.9",
		border = role and (role .. "/0.6") or "outline_variant/0.4", borderWidth = 1, onClick = onClick,
	}, children)
end

local function iconButton(key, glyph, tooltip, onClick, more)
	local o = { key = key, glyph = glyph, variant = "ghost", controlSize = "sm", tooltip = tooltip, onClick = onClick }
	for k, v in pairs(more or {}) do
		o[k] = v
	end
	return ui.button(o)
end

local function choice(key, values, labels, current, onPick, w)
	return ui.select({
		key = key, options = labels, selectedIndex = (table.find(values, current) or 1) - 1, controlSize = "sm", width = w,
		onChange = function(i)
			onPick(values[(math.floor(tonumber(i) or 0)) + 1] or values[1])
		end,
	})
end

-- One floating island of controls.
local function island(key, w, children, more)
	local o = {
		key = key, width = w, align = "center", gap = 8, paddingH = 10, paddingV = 7, radius = 14, fill = "surface/0.92",
		border = "outline_variant/0.5", borderWidth = 1, onClick = nothing,
	}
	for k, v in pairs(more or {}) do
		o[k] = v
	end
	return ui.row(o, children)
end

-- ── Toolbar ──────────────────────────────────────────────────────────────────

local function adoptStatus()
	local state = outputStatus()
	selected = {}
	for _, id in ipairs(asTable(state.selection)) do
		table.insert(selected, id)
	end
	if tonumber(state.cycle_minutes) then
		minutesText = tostring(math.floor(tonumber(state.cycle_minutes)))
	end
	order = state.cycle_order == "random" and "random" or "sequential"
end

local function outputNames()
	local names = {}
	for _, output in ipairs(noctalia.outputs()) do
		table.insert(names, output.name)
	end
	local several = #names > 1
	table.insert(names, "All")
	if several then
		table.insert(names, "Span")
	end
	return names
end

local function searchField(w)
	return ui.input({
		key = "search-" .. focusRev, value = query, placeholder = tr("panel.search"), focus = true, controlSize = "sm", width = w,
		flexGrow = not w and 1 or nil,
		onChange = function(text)
			text = tostring(text or "")
			if text ~= query then
				query = text
				changed(query == "") -- a new search starts at its first hit
			end
		end,
	})
end

local function kindSwitch(labels)
	local options = {}
	for _, k in ipairs(model.KINDS) do
		local label = tr("panel.kind_" .. k)
		table.insert(options, { label = labels and label or nil, value = k, glyph = KIND_GLYPH[k], tooltip = label })
	end
	return ui.segmented({
		key = "kinds", options = options, selectedIndex = (table.find(model.KINDS, kind) or 1) - 1,
		onChange = function(_, value)
			setKind(table.find(model.KINDS, value) and value or kind)
		end,
	})
end

local function layoutSwitch()
	local options = {}
	for _, l in ipairs(model.LAYOUTS) do
		table.insert(options, { value = l, glyph = LAYOUT_GLYPH[l], tooltip = tr("panel.layout_" .. l) })
	end
	return ui.segmented({
		key = "layouts", options = options, selectedIndex = (table.find(model.LAYOUTS, layout) or 1) - 1,
		onChange = function(_, value)
			setLayout(table.find(model.LAYOUTS, value) and value or layout)
		end,
	})
end

local function sortSelect()
	local names = {}
	for _, s in ipairs(model.SORTS) do
		table.insert(names, tr("panel.sort_" .. s))
	end
	return choice("sort", model.SORTS, names, sort, setSort, 148)
end

local function onlyFavorites()
	return iconButton("only-favorites", favOnly and "star-filled" or "star", tr("panel.only_favorites"), function()
		favOnly = not favOnly
		changed()
	end, { selected = favOnly })
end

-- Leaning colour bars, like the cards. The chosen one grows, the others step back.
local function hueBars()
	local bars = {}
	for _, h in ipairs(model.HUES) do
		local on = hue == h[1]
		table.insert(bars, ui.box({
			key = "hue-" .. h[1], width = 15, height = 24, radius = 2, fill = h[2], opacity = (hue == "" or on) and 1 or 0.35,
			border = on and "on_surface" or nil, borderWidth = on and 2 or 0, scaleY = on and 1.2 or 1, tooltip = tr("panel.hue_" .. h[1]),
			onClick = function()
				setHue(on and "" or h[1])
			end,
		}))
	end
	local w = #bars * 19 - 4
	return slanted("hues", w, 24, ui.row({ key = "bars", width = w, height = 24, gap = 4, align = "center" }, bars))
end

local function outputSelect(w)
	local names = outputNames()
	return ui.select({
		key = "output-" .. #names, options = names, selectedIndex = (table.find(names, outputName) or 1) - 1, controlSize = "sm", width = w,
		onChange = function(i)
			outputName = names[(math.floor(tonumber(i) or 0)) + 1] or outputName
			adoptStatus()
			changed() -- the size filter follows the output
		end,
	})
end

local function moreButtons()
	local hidden = hidesNsfw()
	local state = outputStatus()
	local running = state.cycle_enabled == true
	local buttons = {
		-- A running cycle shows here only: with multi-select on by itself, Enter would mark a wallpaper instead of setting it.
		iconButton("multi", running and "repeat" or "checkbox", running and tr("panel.cycle_running", { count = #selected, minutes = tonumber(state.cycle_minutes) or 15 })
			or tr("panel.select_multiple_tooltip"), function()
			multiSelect = not multiSelect
			render()
		end, { selected = multiSelect, variant = running and "outline" or "ghost" }),
		iconButton("nsfw", hidden and "eye-off" or "eye",
			sfwMode() and tr("panel.sfw_tooltip_mode") or hidden and tr("panel.sfw_tooltip_on") or tr("panel.sfw_tooltip_off"), function()
				if sfwMode() then -- the view filter can't override SFW mode, so showing means turning it off
					showNsfw = true
					send({ action = "sfw", enabled = false })
					return
				end
				showNsfw = not showNsfw
				if showNsfw then -- their large previews are only made once they are asked for
					scan("library", "--hidden")
				end
				changed()
			end, { selected = hidden }),
	}
	if canStop() then
		table.insert(buttons, iconButton("stop", "player-stop", tr("panel.stop_tooltip"), function()
			send({ action = "stop" })
		end))
	end
	table.insert(buttons, iconButton("defaults", "tool", tr("panel.defaults_tooltip"), function()
		forms.openDefaults()
		view = "defaults"
		render()
	end))
	table.insert(buttons, iconButton("help", "keyboard", tr("panel.help"), toggleHelp, { selected = help }))
	return buttons
end

local function imageBar()
	local values, labels = { "" }, { tr("panel.collection_all") }
	for _, c in ipairs(collections) do
		table.insert(values, c)
		table.insert(labels, c)
	end
	return island("image-bar", nil, {
		choice("collections-" .. #values, values, labels, collection, function(value)
			collection = value
			changed()
		end, 230),
		choice("fit", FIT_MODES, { tr("panel.fit_sharp"), tr("panel.fit_shape"), tr("panel.fit_any") }, fit, function(value)
			fit = value
			changed()
		end, 210),
		iconButton("rescan", "refresh", tr("panel.rescan"), function()
			scan("images")
			render()
		end),
	})
end

-- Only in multi-select mode: an interval means nothing until there is a list to rotate through.
local function cycleBar()
	local state = outputStatus()
	local running = state.cycle_enabled == true
	local summary = tr("panel.selected_count", { count = #selected })
	if running then
		summary = tr("panel.cycle_running", { count = #selected, minutes = tonumber(state.cycle_minutes) or tonumber(minutesText) or 15 })
	end
	return island("cycle-bar", nil, {
		ui.label({ text = summary, fontSize = 12, color = "on_surface" }),
		dim(tr("panel.every"), { fontSize = 12 }),
		ui.input({
			key = "cycle-minutes", value = minutesText, width = 56, controlSize = "sm",
			onChange = function(value)
				minutesText = tostring(value or "")
			end,
		}),
		dim(tr("panel.minutes"), { fontSize = 12 }),
		choice("order", ORDERS, { tr("panel.order_sequential"), tr("panel.order_random") }, order, function(value)
			order = value
		end, 120),
		ui.button({
			key = "cycle-toggle", text = running and tr("panel.cycle_stop") or tr("panel.cycle_start"), controlSize = "sm",
			variant = running and "ghost" or "primary", enabled = running or #selected > 0,
			onClick = function()
				if running then
					send({ action = "cycle", enabled = false })
				else
					send({ action = "cycle", enabled = true, minutes = tonumber(minutesText) or 15, order = order })
				end
			end,
		}),
		ui.button({
			key = "cycle-clear", text = tr("panel.clear"), variant = "ghost", controlSize = "sm", enabled = #selected > 0,
			onClick = function()
				selected = {}
				send({ action = "select", ids = selected })
				render()
			end,
		}),
	}, { border = running and "primary/0.6" or "outline_variant/0.5" })
end

-- The islands above the cards, and how high they are together.
local function toolbar()
	local rows = {}
	if width >= 1560 then
		local all = { searchField(250), kindSwitch(true), sortSelect(), onlyFavorites(), hueBars(), ui.separator({ orientation = "vertical" }), layoutSwitch(), outputSelect(130) }
		for _, b in ipairs(moreButtons()) do
			table.insert(all, b)
		end
		table.insert(rows, island("toolbar", nil, all))
	else
		table.insert(rows, island("toolbar", math.min(inner, 900), { searchField(), layoutSwitch(), outputSelect(130) }))
		local all = { kindSwitch(false), sortSelect(), onlyFavorites(), hueBars(), ui.spacer({ flexGrow = 1 }) }
		for _, b in ipairs(moreButtons()) do
			table.insert(all, b)
		end
		table.insert(rows, island("filters", math.min(inner, 900), all))
	end
	-- The main bar stays where it is: extra rows go below it on the wall, which hangs from it, and above it elsewhere.
	local at = layout ~= "wall" and 1 or nil
	if withImages() then
		table.insert(rows, at or #rows + 1, imageBar())
	end
	if multiSelect then
		table.insert(rows, at or #rows + 1, cycleBar())
	end
	return ui.column({ key = "bars", width = width, gap = 8, align = "center" }, rows), #rows * 46 + (#rows - 1) * 8
end

-- ── Cards ────────────────────────────────────────────────────────────────────

local function fileOf(item, which) -- "lean" (slanted cards), "big" or "glow"; the small card until `lwe` has made them
	local thumb = type(item.thumb) == "string" and item.thumb or nil
	if thumb and which and item.large then
		return (thumb:gsub("%.jpg$", "." .. which .. (which == "glow" and ".png" or ".jpg")))
	end
	return which ~= "glow" and thumb or nil
end

local function chip(key, glyph, text, role)
	local children = {}
	if glyph then
		table.insert(children, ui.glyph({ name = glyph, size = 10, color = role or "on_surface" }))
	end
	if text then
		table.insert(children, ui.label({ text = text, fontSize = 9, fontWeight = "bold", color = role or "on_surface" }))
	end
	return ui.row({
		key = key, gap = 3, align = "center", paddingH = 5, paddingV = 2, radius = 3, fill = "surface_container/0.88",
		border = "outline_variant/0.6", borderWidth = 1,
	}, children)
end

-- One card. Its badges are laid out below the picture and moved up over it: a layer that starts above a scroll view's
-- edge would not be drawn at all, so the wall cannot use layers(). Marks top left, type bottom right.
local function cardNode(key, item, w, h, o)
	local at = multiSelect and selectionIndex(item.id)
	local onScreen = #showingOn(item.id) > 0
	local border, line = "outline_variant/0.35", 1
	if o.selected then
		border, line = "on_surface", o.line or 2
	elseif at then
		border, line = "primary", 3
	elseif onScreen then
		border, line = "secondary", 2
	elseif (o.glow or 0) > 0 then
		border, line = "on_surface/0.6", 1
	end
	local path = fileOf(item, o.file)
	local face
	if path and (item.hue or noctalia.fileExists(path)) then
		face = ui.image({ key = "picture", path = path, width = w, height = h, radius = o.radius, fit = "cover", border = border, borderWidth = line })
	else -- its card is still being built
		face = ui.column({ key = "picture", width = w, height = h, radius = o.radius, align = "center", justify = "center", border = border, borderWidth = line }, {
			ui.glyph({ name = KIND_GLYPH[item.kind] or "photo", size = 18, color = "on_surface_variant" }),
		})
	end
	local marks = {}
	if at then
		table.insert(marks, chip("number", "check", tostring(at), "primary"))
	end
	if favoriteRank[item.id] then
		table.insert(marks, chip("favorite", "star-filled", nil, "tertiary"))
	end
	if onScreen then
		table.insert(marks, chip("on", "device-tv", nil, "secondary"))
	end
	return ui.column({
		key = key, width = w, height = h, radius = o.radius, fill = item.colour or "surface_container", opacity = o.opacity, scale = o.scale,
		translateY = o.raise and -o.raise or 0, rotation = o.turn, align = "start", onClick = o.onClick, onHover = o.onHover,
	}, {
		face,
		w > 40 and ui.row({ key = "marks", gap = 4, width = w, height = 20, paddingH = 6, align = "center", translateY = 6 - h }, marks) or nil,
		w > 40 and o.badge and ui.row({ key = "type", width = w, height = 20, paddingH = 6, align = "center", justify = "end", translateY = -46 }, {
			chip("badge", o.selected and KIND_GLYPH[item.kind] or nil, tr("panel.badge_" .. item.kind)),
		}) or nil,
	})
end

-- How far card `n` places from the middle has come in, 0 to 1, after the panel opened or the layout changed.
local function arrival(n)
	return model.outCubic(enter * 1.5 - math.min(8, n) * 0.06)
end

local function shadow(key, x, y, w, h, strength)
	return { key, x - w * 0.125, y - h * 0.125 + 6, w * 1.25, ui.image({
		key = key, path = "assets/shadow.png", width = w * 1.25, height = h * 1.25, fit = "stretch", opacity = strength,
	}) }
end

-- Cards on the stage from model.slices, hand or depth, each at its place.
local function strip(cards, o)
	local children = {}
	for _, c in ipairs(cards) do
		local item, at = list[c.index], c.position
		local isTarget, glow = at == target, lift[c.index] or 0
		local e = arrival(math.abs(at - pos))
		local x, y = c.x - c.w / 2, c.y - c.h / 2 + (1 - e) * 40
		local w = c.w
		if o.shadow and c.near > 0 then
			table.insert(children, shadow("shadow-" .. at, x, y, w, c.h, o.shadow * c.near * e))
		end
		-- The layer lies at the card's middle, or the scroll view would drop a card whose top edge it cannot see.
		table.insert(children, { "card-" .. c.index, x, y + c.h / 2, w, cardNode("card-" .. c.index .. "-" .. item.id, item, w, c.h, {
			raise = c.h / 2, file = o.file, radius = o.radius, badge = o.badge, selected = isTarget, glow = glow, opacity = math.min(1, c.opacity + glow * 0.3) * e,
			scale = c.scale * (1 + (o.hoverScale or 0) * glow * (1 - c.near)), turn = c.turn,
			onClick = function()
				refocus()
				if isTarget then
					activate(item)
				else
					slideTo(at)
				end
			end,
			onHover = onHover(c.index),
		}) })
	end
	return layers(children)
end

local function sliceStrip(key, h, card, narrow, maxWidth, gap, o)
	local bump = {}
	for i, value in pairs(lift) do
		if type(i) == "number" then
			bump[i] = narrow * 0.16 * value
		end
	end
	local cards = model.slices(list, pos, { width = width, height = h, card = card, narrow = narrow, maxWidth = maxWidth, gap = gap, bump = bump })
	return slanted(key, width, h, ui.column({ key = "strip", width = width, height = h, align = "start" }, strip(cards, o)))
end

-- Each layout draws into a box `width` wide. Returns its height, the drawing, and how far cards hang out below it.
local STAGE = {}

function STAGE.slices(tall)
	local card = math.floor(math.min(narrowPanel and 500 or 557, tall))
	return card, function()
		return sliceStrip("slices", card, card, card * (narrowPanel and 0.14 or 135 / 520), width * (narrowPanel and 0.56 or 0.62), 0,
			{ file = "lean", radius = 0, badge = true, shadow = 0.55 })
	end
end

function STAGE.stage(tall)
	local film = math.floor(math.min(210, tall * 0.24))
	local hero = math.floor(math.min(tall - film - 44, width * 0.94 * 9 / 16))
	return hero + 44 + film, function()
		local children = {}
		for _, s in ipairs({ { shown.before, 1 - shown.t }, { shown.now, shown.t } }) do
			local item, t = s[1], model.outCubic(s[2])
			if item and t > 0 then
				local w = model.openWidth(item, hero, 60, width * 0.94)
				local x = (width - w) / 2
				table.insert(children, shadow("hero-shadow-" .. item.id, x, 0, w, hero, 0.5 * t * arrival(0)))
				table.insert(children, { "hero-" .. item.id, x, 0, w, cardNode("hero-" .. item.id, item, w, hero, {
					file = "big", radius = 4, selected = item == shown.now, opacity = t * arrival(0), scale = item == shown.now and 1.03 - 0.03 * t or 1,
					onClick = function()
						refocus()
						activate(item)
					end,
				}) })
			end
		end
		table.insert(children, { "film", 0, hero + 44, width, sliceStrip("film", film, film, film * 96 / 180, film * 1.45, film * 26 / 180,
			{ file = "lean", radius = 0, badge = false }) })
		return ui.column({ key = "stage", width = width, height = hero + 44 + film, align = "start" }, layers(children))
	end
end

function STAGE.hand(tall)
	local card = math.floor(math.min(680, tall * 0.86, width * 0.55))
	local h = math.floor(card * 1.17)
	return h, function()
		return ui.column({ key = "strip", width = width, height = h, align = "start" },
			strip(model.hand(list, pos, { width = width, height = h, card = card }), { file = "big", radius = 4, badge = true, shadow = 0.5, hoverScale = 0.03 }))
	end, card * 0.2
end

function STAGE.depth(tall)
	local card = math.floor(math.min(600, tall * 0.7, width * 0.8 * 9 / 16))
	local rise = math.min(46, (tall - card) / 5.2)
	local h = math.floor(card + rise * 5.2)
	return h, function()
		return ui.column({ key = "strip", width = width, height = h, align = "start" },
			strip(model.depth(list, pos, { width = width, card = card, base = h, rise = rise }), { file = "big", radius = 4, badge = false, shadow = 0.5 }))
	end
end

-- Lets the mouse wheel move the selection. Only a scroll view hears the wheel, so the cards lie in one with 3 px to
-- spare on each side: any turn leaves the middle, which counts as a step, and the reveal key puts it back.
local WHEEL_ROOM = 3
local SCROLL_INSET = 16 -- what the shell's scroll view keeps free at top and bottom together, in pixels at every scale
local function wheelArea(key, w, h, child)
	local view = h - SCROLL_INSET / uiScale
	return ui.scroll({
		key = key, width = w, height = h, flexGrow = 1, gap = 0, align = "start", revealKey = wheelRev % 2 == 0 and "middle" or "center",
		onScroll = function(offset, largest)
			local off, max = tonumber(offset) or 0, tonumber(largest) or 0
			if max > 0 and math.abs(off - max / 2) < 1.5 then
				wheelReady = layout
			end
			if max <= 0 or wheelReady ~= layout or math.abs(off - max / 2) < 1.5 then
				return
			end
			if wheelRest <= 0 then
				wheelRest = 60
				stepBy(off > max / 2 and 1 or -1)
			end
			wheelRev = wheelRev + 1
			animate()
			render()
		end,
	}, {
		ui.box({ key = "room-above", width = 1, height = WHEEL_ROOM }),
		ui.column({ key = "middle", width = w, height = view, onClick = function() panel.close() end }, {
			ui.column({ key = "center", width = w, height = view, align = "start" }, { child }),
		}),
		ui.box({ key = "room-below", width = 1, height = WHEEL_ROOM }),
	})
end

-- ── The wall ─────────────────────────────────────────────────────────────────

local wall = { list = nil, width = 0, rows = {}, height = 0 }

local function wallRows()
	local across = inner - WALL_PAD * 2 - 12 -- the scrollbar's lane
	local wanted = math.max(2, math.min(12, math.floor(tonumber(noctalia.getConfig("grid_columns")) or 7)))
	local columns = narrowPanel and math.min(3, wanted) or wanted
	if wall.list ~= list or wall.width ~= across or wall.columns ~= columns then
		local rows, height = model.wallRows(list, across, across / columns * 9 / 16 * 1.12, WALL_GAP)
		wall = { list = list, width = across, columns = columns, rows = rows, height = height }
	end
	return wall.rows, wall.height
end

local function wallView(outer)
	local rows, full = wallRows()
	local view = outer - SCROLL_INSET / uiScale
	local content = full + WALL_PAD * 2
	local r = model.wallRowOf(rows, index)
	if not wallUp then -- the shell starts a new scroll view at the top
		scrollOffset, reveal = 0, true
	end
	if reveal then
		local tile = "tile-" .. list[index].id
		revealKey, revealing = revealKey == tile and "row-" .. r or tile, true
	end
	scrollOffset = model.settle(scrollOffset, content, view, reveal and rows[r].y + WALL_PAD or nil, rows[r].h)
	reveal = false
	local first, last = model.wallWindow(rows, scrollOffset, view)
	local children = {}
	if first > 1 then
		table.insert(children, ui.box({ key = "above", width = 1, height = rows[first].y - WALL_GAP }))
	end
	for n = first, last do
		local row, tiles = rows[n], {}
		for _, c in ipairs(row.cells) do
			local item = list[c.index]
			local glow = lift["w" .. c.index] or 0
			local e = arrival(math.max(0, n - first) + 1)
			table.insert(tiles, cardNode("tile-" .. item.id, item, c.w, row.h, {
				file = c.w > 520 and "big" or nil, radius = 3, badge = glow > 0 or c.index == index, selected = c.index == index, glow = glow, opacity = e,
				scale = (1 + 0.03 * glow) * (0.96 + 0.04 * e) * (c.index == index and 1.02 or 1), line = 3,
				onClick = function()
					refocus()
					local open = c.index == index
					index, target, pos, speed, standIn = c.index, c.index, c.index, 0, nil
					animate()
					if open or multiSelect then
						activate(item)
					else
						render()
					end
				end,
				onHover = onHover("w" .. c.index),
			}))
		end
		table.insert(children, ui.row({ key = "row-" .. n, height = row.h, gap = WALL_GAP, align = "start" }, tiles))
	end
	if last < #rows then
		table.insert(children, ui.box({ key = "below", width = 1, height = full - rows[last].y - rows[last].h - WALL_GAP }))
	end
	return ui.column({ key = "grid-box", width = inner, height = outer }, { ui.scroll({ -- a scroll ignores its own height, a column does not
		key = "grid", flexGrow = 1, gap = WALL_GAP, padding = WALL_PAD, align = "start", revealKey = revealing and revealKey or nil,
		onScroll = function(offset, largest)
			local new = model.hostOffset(tonumber(offset) or 0, tonumber(largest) or 0, content, view)
			local far = math.abs(new - drawnOffset) > view / 4
			if math.abs(new - scrollOffset) > 2 then
				revealing = false
			end
			scrollOffset = new
			if far then
				render()
			end
		end,
	}, children) })
end

-- ── The selected item ────────────────────────────────────────────────────────

local function lastUsed(item)
	local n, unit = model.ago(used[item.id], os.time())
	return n and (n == 0 and tr("panel.used_now") or tr("panel.used_" .. unit, { count = n })) or nil
end

local function facts(item)
	local pills = { pill("kind", KIND_GLYPH[item.kind], tr("panel.one_" .. item.kind)) }
	if item.broken then
		table.insert(pills, pill("broken", "alert-triangle", tr("panel.broken"), "error"))
	end
	for _, name in ipairs(showingOn(item.id)) do
		table.insert(pills, pill("on-" .. name, "device-tv", tr("panel.showing_on", { output = name }), "primary"))
	end
	if item.w and item.w > 0 then
		table.insert(pills, pill("size", nil, string.format("%d × %d", item.w, item.h)))
	end
	if item.collection and item.collection ~= "" then
		table.insert(pills, pill("collection", "folder", item.collection))
	end
	local when = lastUsed(item)
	if when then
		table.insert(pills, pill("used", "clock", when))
	end
	if item.kind ~= "image" and noctalia.fileExists(SUSPENDED) then
		table.insert(pills, pill("suspended", "player-pause", tr(noctalia.fileExists("/sys/class/power_supply/BAT0") and "panel.on_battery" or "panel.suspended"), "secondary"))
	end
	return pills
end

local function itemButtons(item)
	local starred = favoriteRank[item.id] ~= nil
	local at = selectionIndex(item.id)
	local buttons = {
		iconButton("random", "dice-5", tr("panel.random"), randomPick),
		iconButton("star", starred and "star-filled" or "star", tr("panel.favorite"), function()
			toggleFavorite(item)
		end, { selected = starred }),
		iconButton("details", "info-circle", tr("panel.details"), toggleDetails, { selected = details }),
	}
	if item.dir then
		table.insert(buttons, iconButton("configure", "settings", tr("panel.configure"), function()
			configure(item)
		end))
	end
	table.insert(buttons, ui.button({
		key = "apply", glyph = "check", variant = (multiSelect and at) and "secondary" or "primary", controlSize = "sm",
		text = multiSelect and tr(at and "panel.unmark" or "panel.mark") or tr("panel.set"),
		onClick = function()
			refocus()
			activate(item)
		end,
	}))
	return buttons
end

local function counter()
	local text = string.format("%d / %d", index, #list)
	if indexing.library or indexing.images then
		text = text .. "   " .. tr("panel.indexing")
	end
	return ui.label({ key = "count", text = text, fontSize = 12, color = "on_surface_variant", maxLines = 1 })
end

local function scrubber(w)
	return ui.slider({
		key = "scrub-" .. #list, min = 1, max = math.max(2, #list), step = 1, value = index, width = w, controlSize = "sm", enabled = #list > 1,
		onChange = function(value)
			local i = math.max(1, math.min(#list, math.floor((tonumber(value) or index) + 0.5)))
			if i ~= index then
				goTo(i)
			end
		end,
	})
end

-- Under the cards: name, facts, and one island with the buttons.
local function about(item)
	local controls = { counter(), scrubber(narrowPanel and 220 or 320) }
	for _, b in ipairs(itemButtons(item)) do
		table.insert(controls, b)
	end
	return ui.column({ key = "about", width = width, align = "center", gap = 12 }, {
		ui.label({ key = "title", text = item.name, fontSize = 24, fontWeight = "bold", color = LIGHT, maxLines = 1, maxWidth = math.min(width * 0.8, 860) }),
		ui.row({ key = "facts", gap = 6, align = "center" }, facts(item)),
		island("controls", nil, controls),
	})
end

-- The wall has no room for that: one island at the bottom.
local function dock(item)
	local children = { ui.column({ key = "about", gap = 5, flexGrow = 1 }, {
		ui.label({ key = "title", text = item.name, fontSize = 16, fontWeight = "bold", color = "on_surface", maxLines = 1, maxWidth = math.min(inner, 1700) - (narrowPanel and 420 or 620) }),
		ui.row({ key = "facts", gap = 6, align = "center" }, facts(item)),
	}), counter() }
	if not narrowPanel then
		table.insert(children, scrubber(180))
	end
	for _, b in ipairs(itemButtons(item)) do
		table.insert(children, b)
	end
	return island("dock", math.min(inner, 1700), children, { paddingH = 16, paddingV = 10 })
end

-- ── Sheets: details, keys, nothing to show ───────────────────────────────────

local function card(key, w, children, more)
	local o = {
		key = key, width = w, gap = 12, padding = 22, radius = 18, fill = "surface/0.96", border = "outline_variant/0.6", borderWidth = 1, onClick = nothing,
	}
	for k, v in pairs(more or {}) do
		o[k] = v
	end
	return ui.column(o, children)
end

local function line(key, name, value)
	return ui.row({ key = "line-" .. key, gap = 14, align = "center" }, {
		ui.column({ key = "name", width = 110 }, { dim(name, { fontSize = 12 }) }), -- a label ignores its width
		ui.label({ text = value, fontSize = 12, color = "on_surface", maxLines = 2, maxWidth = 380 }),
	})
end

-- The back of a card.
local function detailsSheet(item)
	local rows = {
		ui.label({ text = item.name, fontSize = 17, fontWeight = "bold", color = "on_surface", maxLines = 2, maxWidth = 512 }),
		line("kind", tr("panel.about_kind"), tr("panel.one_" .. item.kind)),
	}
	if item.w and item.w > 0 then
		table.insert(rows, line("size", tr("panel.about_size"), string.format("%d × %d", item.w, item.h)))
	end
	if item.bytes then
		table.insert(rows, line("bytes", tr("panel.about_bytes"), string.format("%.1f MB", item.bytes / 1e6)))
	end
	if item.collection and item.collection ~= "" then
		table.insert(rows, line("collection", tr("panel.about_collection"), item.collection))
	end
	if item.added > 0 then
		table.insert(rows, line("added", tr("panel.about_added"), os.date("%Y-%m-%d", item.added)))
	end
	table.insert(rows, line("used", tr("panel.about_used"), lastUsed(item) or tr("panel.used_never")))
	table.insert(rows, line("id", tr(item.dir and "panel.about_id" or "panel.about_file"), item.dir and item.id or item.id:match("[^/]+$")))
	local tags = {}
	for i, tag in ipairs(item.tags or {}) do
		if i <= 6 then
			table.insert(tags, pill("tag-" .. i, "hash", tostring(tag), nil, function()
				query, details = tostring(tag), false
				refocus()
				changed()
			end))
		end
	end
	if #tags > 0 then
		table.insert(rows, ui.row({ key = "tags", gap = 6 }, tags))
	end
	return card("details-sheet", 556, rows, { scaleX = math.max(0.02, model.outCubic(sheet)), opacity = model.outCubic(sheet) })
end

local HELP = { "move", "set", "type", "kinds", "sort", "colours", "layout", "favorite", "info", "settings", "random", "close" }

local function helpSheet()
	local rows = { ui.label({ text = tr("panel.help"), fontSize = 17, fontWeight = "bold", color = "on_surface" }) }
	for _, k in ipairs(HELP) do
		table.insert(rows, ui.row({ key = "help-" .. k, gap = 14, align = "center" }, {
			ui.column({ key = "keys", width = 170 }, { ui.label({ text = tr("panel.key_" .. k), fontSize = 12, fontWeight = "bold", color = "primary" }) }),
			ui.label({ text = tr("panel.does_" .. k), fontSize = 12, color = "on_surface", maxWidth = 370, maxLines = 2 }),
		}))
	end
	return card("help-sheet", 600, rows, { gap = 9 })
end

-- Slices without pictures while the very first list is being read.
local function ghosts(h)
	local children, narrow = {}, h * 135 / 520
	local open = math.min(width * 0.62, h * 16 / 9)
	for n = -8, 8 do
		local w = n == 0 and open or narrow
		local x = width / 2 + (n == 0 and -open / 2 or n < 0 and -open / 2 + n * narrow or open / 2 + (n - 1) * narrow)
		local wave = 0.5 + 0.5 * math.sin(pulse * 3 - math.abs(n) * 0.6)
		table.insert(children, { "ghost-" .. n, x, 0, w, ui.box({
			key = "ghost-" .. n, width = w, height = h, fill = "surface_container/0.9", border = "outline_variant/0.4", borderWidth = 1,
			opacity = (0.35 + 0.4 * wave) * model.edgeFade(x + w / 2 - width / 2, open, narrow, width / 2),
		}) })
	end
	return slanted("ghosts", width, h, ui.column({ key = "ghost-strip", width = width, height = h, align = "start" }, layers(children)))
end

local function emptySheet()
	local filtered = query ~= "" or hue ~= "" or favOnly
	local sized = kind == "image" and fit ~= "any" and images and #images > 0 -- other sizes may have something
	local children = {
		ui.glyph({ name = filtered and "photo-search" or "photo", size = 40, color = "primary" }),
		ui.label({
			text = filtered and tr("panel.nothing_found") or sized and tr("panel.none_fits") or kind == "image" and tr("panel.no_images") or tr("panel.no_wallpapers"),
			fontSize = 15, color = "on_surface", textAlign = "center", maxWidth = 410, maxLines = 4,
		}),
	}
	if filtered then
		table.insert(children, ui.button({ key = "clear-filters", text = tr("panel.clear_filters"), variant = "outline", onClick = function()
			query, hue, favOnly = "", "", false
			refocus()
			changed()
		end }))
	end
	if sized then
		table.insert(children, ui.button({ key = "any-size", text = tr("panel.any_size"), variant = "outline", onClick = function()
			fit = "any"
			refocus()
			changed()
		end }))
	end
	return card("empty", 460, children, { align = "center", padding = 30 })
end

local function measure()
	local scale = tonumber(noctalia.getSetting("accessibility.ui_scale")) or 1
	uiScale = scale
	local roomW, roomH = PANEL_W, PANEL_H
	for _, output in ipairs(noctalia.outputs()) do
		if output.name == outputName then
			roomW = ((tonumber(output.width) or PANEL_W * scale) - OUTPUT_MARGIN) / scale
			roomH = ((tonumber(output.height) or PANEL_H * scale) - BAR_ROOM) / scale
		end
	end
	width = math.floor(math.min(PANEL_W, roomW)) - PANEL_PAD * 2
	height = math.floor(math.min(PANEL_H, roomH)) - PANEL_PAD * 2
	narrowPanel = width < 1180
	inner = narrowPanel and math.floor(width * 0.9) or width
end

-- ── The whole picture ────────────────────────────────────────────────────────

-- A dark veil and the selection's colours over the desktop, both fading out before the panel's edge.
local function backdrop(out)
	local e = model.outCubic(enter * 1.4)
	if veiled then -- only the way in fades; a new layout keeps it
		e = 1
	end
	local over = narrowPanel and math.floor(width * 0.2) or 0 -- on a narrow screen its sides would show
	table.insert(out, { "veil", -over, 0, width + 2 * over, ui.image({ key = "veil", path = "assets/scrim.png", width = width + 2 * over, height = height, fit = "stretch", opacity = 0.66 * e }) })
	for _, s in ipairs({ { shown.before, 1 - shown.t }, { shown.now, shown.t } }) do
		local path = s[1] and fileOf(s[1], "glow")
		if path and s[2] > 0 then
			table.insert(out, { "glow-" .. s[1].id, -over, 0, width + 2 * over, ui.image({ key = "glow", path = path, width = width + 2 * over, height = height, fit = "stretch", opacity = 0.5 * s[2] * e }) })
		end
	end
end

local function browse()
	local out = {}
	local item = list[index]
	waiting = not item and (kind ~= "image" and indexing.library or withImages() and indexing.images) and query == "" and hue == "" and not favOnly
	backdrop(out)
	local bars, barsHeight = toolbar()
	local isWall = layout == "wall" and item ~= nil
	local wallTall = math.min(height, math.floor(width * 1.35)) -- a portrait screen keeps room above and below
	local head = math.floor((height - wallTall) / 2)
	if isWall then
		local dockHeight = 76
		local top = head + barsHeight + 14
		local _, full = wallRows()
		local bottom = math.min(head + wallTall - dockHeight - 12, top + math.ceil(full + WALL_PAD * 2 + SCROLL_INSET / uiScale) + 1) -- the dock follows a short list
		table.insert(out, { "wall", (width - inner) / 2, top, inner, wallView(bottom - top) })
		table.insert(out, { "bars", 0, head, width, bars })
		table.insert(out, { "dock", (width - math.min(inner, 1700)) / 2, bottom + 12, math.min(inner, 1700), dock(item) })
		drawnOffset = scrollOffset
	else
		local below = 150
		local tall, draw, hang = STAGE[item and layout or "slices"](height - barsHeight - below - 60)
		local top = math.max(barsHeight + 30, math.floor((height - tall) / 2 - 10))
		if item then
			local room = 46 -- shadows and lifted cards; the scroll view cuts at its edge
			local bleed = 40 -- past the panel's sides, so slices leave at the screen's edge; the scrollbar is out there too
			table.insert(out, { "cards", -bleed, top - room, width + bleed * 2, ui.column({ key = "cards", width = width + bleed * 2, height = tall + room * 2 + (hang or 0) }, {
				wheelArea("wheel-" .. layout, width + bleed * 2, tall + room * 2 + (hang or 0),
					ui.column({ key = "inset", width = width, height = tall, translateX = bleed, translateY = room }, { draw() })),
			}) })
			table.insert(out, { "about", 0, top + tall + 30, width, about(item) })
		elseif waiting then
			table.insert(out, { "ghosts", 0, top, width, ghosts(tall) })
			table.insert(out, { "reading", 0, top + tall + 26, width, ui.column({ key = "reading", width = width, align = "center" }, {
				ui.label({ text = tr("panel.reading"), fontSize = 16, color = LIGHT }),
			}) })
			animate()
		else
			table.insert(out, { "empty", (width - 460) / 2, top + tall / 2 - 110, 460, emptySheet() })
		end
		table.insert(out, { "bars", 0, layout == "wall" and head or top - 30 - barsHeight, width, bars })
	end
	wallUp = isWall
	if isWall or not item then
		wheelReady = nil
	end
	if item and (details or sheet > 0) then
		table.insert(out, { "details", (width - 556) / 2, height / 2 - 170, 556, detailsSheet(item) })
	end
	if help then
		table.insert(out, { "help", (width - 600) / 2, height / 2 - 230, 600, helpSheet() })
	end
	return out
end

render = function()
	if not isOpen or coming then
		return
	end
	local out
	if view == "browse" then
		out = browse()
	else
		wallUp, wheelReady = false, nil
		local w, h = math.min(width, 900), math.min(height - 20, view == "defaults" and 700 or 1000)
		out = {}
		backdrop(out)
		table.insert(out, { "form", (width - w) / 2, (height - h) / 2, w, card("form-" .. view, w, {
			view == "config" and forms.config() or forms.defaults(),
		}, { height = h }) })
	end
	panel.render(ui.column({
		key = "root", width = width, height = height, gap = 0, align = "start",
		onClick = view == "browse" and function() -- the desktop around the cards
			panel.close()
		end or nil,
	}, layers(out)))
end

forms.init({
	render = function()
		render()
	end,
	send = send,
	status = function()
		return status
	end,
	back = function()
		view = "browse"
		snap(index)
		refocus()
		render()
	end,
})

-- ── Keyboard ─────────────────────────────────────────────────────────────────

local MOVES = { Left = -1, Right = 1, Up = -1, Down = 1, Prior = -10, Next = 10, Home = 0, End = 0 }

local function moveBy(chord)
	if layout == "wall" then
		goTo(model.wallMove(wallRows(), index, chord, #list, 4))
	elseif chord == "Home" or chord == "End" then
		goTo(chord == "Home" and 1 or #list)
	else
		stepBy(MOVES[chord])
	end
end

local HUE_NAMES = { "" }
for _, h in ipairs(model.HUES) do
	table.insert(HUE_NAMES, h[1])
end

function onKey(chord, pressed, repeated)
	if not pressed or not isOpen or coming then
		return
	end
	if view ~= "browse" then
		if (chord == "Return" or chord == "KP_Enter") and not repeated then
			if view == "config" then
				forms.submitConfig()
			else
				forms.submitDefaults()
			end
		end
		return
	end
	if MOVES[chord] then
		if #list > 0 then
			moveBy(chord)
		end
	elseif repeated then
		return
	elseif chord == "Return" or chord == "KP_Enter" then
		if slices.busy() then -- the list is still the one from before the last letter
			table.insert(asked.after, function()
				activate(list[index])
			end)
		else
			activate(list[index])
		end
	elseif chord == "slash" then
		refocus()
		render()
	elseif chord == "F1" then
		toggleHelp()
	elseif chord == "ctrl+f" then
		toggleFavorite(list[index])
	elseif chord == "ctrl+e" then
		configure(list[index])
	elseif chord == "ctrl+i" then
		toggleDetails()
	elseif chord == "ctrl+r" then
		randomPick()
	elseif chord == "ctrl+g" then
		setLayout(step(model.LAYOUTS, layout, 1))
	elseif chord == "ctrl+s" then
		setSort(step(model.SORTS, sort, 1))
	elseif chord == "ctrl+Down" or chord == "ctrl+Up" then
		setHue(step(HUE_NAMES, hue, chord == "ctrl+Down" and 1 or -1))
	elseif chord == "ctrl+Right" or chord == "ctrl+Left" then
		setKind(step(model.KINDS, kind, chord == "ctrl+Right" and 1 or -1))
	end
end

-- ── Lifecycle ────────────────────────────────────────────────────────────────

local viewLoaded = false

-- Draws the picker for monitor `name`, which is where the shell has put the panel.
arrive = function(name)
	coming = math.huge
	outputName = name or noctalia.focusedOutputName() or outputName
	if not outputName then
		local first = noctalia.outputs()[1]
		outputName = first and first.name or nil
	end
	measure()
	adoptStatus()
	if opening == "images" and not withImages() then
		kind = "image"
	elseif opening == "live" and kind == "image" then
		kind = "live"
	end
	wantedId = wantedId or outputStatus().current
	scan("library")
	if withImages() then
		scan("images")
	end
	local mine = visit
	refilter(nil, function()
		if visit ~= mine then -- closed and opened again meanwhile
			return
		end
		coming = nil
		shown = { now = list[index], before = nil, t = 1 }
		if opening == "defaults" then
			forms.openDefaults()
			view = "defaults"
		elseif opening:sub(1, 6) == "config" then
			local id = opening:match("^config:(%d+)$") or outputStatus().current
			local at = id and model.indexOf(live, id)
			if at then
				forms.openConfig(id, live[at].name, live[at].dir)
				view = "config"
			end
		end
		animate()
		render()
	end)
end

-- Context: `images` or `live` opens on that list, `defaults` and `config[:<workshop id>]` open a form.
function onOpen(context)
	isOpen = true
	ticking = false
	opening = type(context) == "string" and context or ""
	local data = loadData()
	if not viewLoaded then
		viewLoaded = true
		restoreView(data.view)
	end
	used = asTable(readJson(LWE_STATE).used)
	status = asTable(noctalia.state.get(STATUS_KEY))
	view, query, hue, favOnly, showNsfw, multiSelect = "browse", "", "", false, false, false
	hovered, lift = nil, {}
	details, sheet, help = false, 0, false
	enter, veiled, wallUp, wheelReady = 0, false, false, nil
	focusRev = focusRev + 1

	-- noctalia.focusedOutputName() is only refreshed when a workspace changes, so after a plain move to the other monitor it
	-- still names the first one, and the panel was drawn for the wrong screen. Hyprland knows.
	visit = visit + 1
	coming = 200
	local mine = visit
	animate()
	local asked = noctalia.runAsync({ "hyprctl", "-j", "monitors" }, function(result)
		if not isOpen or not coming or coming == math.huge or visit ~= mine then
			return
		end
		local name
		for _, m in ipairs(asTable(result.exitCode == 0 and noctalia.json.decode(result.stdout or "") or nil)) do
			if type(m) == "table" and m.focused then
				name = m.name
			end
		end
		arrive(name)
	end, 2000)
	if not asked then
		arrive(nil)
	end
end

function onClose()
	isOpen, coming = false, nil
	ticking = false
	panel.setNeedsFrameTick(false)
	saveView()
end

-- The entry stays resident after the surface closes, so this keeps firing; isOpen in render() suppresses the work.
local lastHidden = nil
noctalia.state.watch(STATUS_KEY, function(value)
	status = asTable(value)
	local ids = {}
	for id in pairs(asTable(status.nsfw)) do
		table.insert(ids, tostring(id))
	end
	table.sort(ids)
	local hidden = tostring(status.sfw) .. table.concat(ids, ",") .. tostring(outputStatus().size)
	if hidden ~= lastHidden then -- what the lists hide has changed
		lastHidden = hidden
		if isOpen then
			return refilter(nil, render)
		end
	end
	render()
end)

slices.watch()
