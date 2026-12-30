-- Pure list and layout logic for the picker: no noctalia.*, no ui.*, so tests/ runs it under plain Lua.
-- Written in the common subset of Luau and Lua 5.4 (no `+=`, no type annotations).

local M = {}

M.KINDS = { "live", "scene", "video", "image", "all" }
M.SORTS = { "favorites", "name", "newest", "recent", "colour", "size" }
M.LAYOUTS = { "slices", "stage", "hand", "depth", "wall" }
M.HUES = {
	{ "red", "#e5484d" }, { "orange", "#f2803a" }, { "yellow", "#f0c93b" }, { "green", "#4cc26a" }, { "teal", "#35c0c0" },
	{ "blue", "#4a8df0" }, { "purple", "#9a63e6" }, { "pink", "#ea6bb0" }, { "mono", "#9a9a9a" },
}

M.SLANT = 35 / 520 -- how far a slanted card leans, per unit of height; `lwe` bakes the .lean.jpg files with the same number

local function lower(text)
	return string.lower(tostring(text or ""))
end

local function byName(a, b)
	if a.key ~= b.key then
		return a.key < b.key
	end
	return a.id < b.id
end

-- Place on the colour wheel, dark to light within one hue; greys last.
local function hueKey(hue, colour)
	local hex = tostring(colour or "")
	local r, g, b = tonumber(string.sub(hex, 2, 3), 16), tonumber(string.sub(hex, 4, 5), 16), tonumber(string.sub(hex, 6, 7), 16)
	if not (r and g and b) then
		return 9000
	end
	local top, low, h = math.max(r, g, b), math.min(r, g, b), 0
	if top > low then
		if top == r then
			h = ((g - b) / (top - low)) % 6
		elseif top == g then
			h = (b - r) / (top - low) + 2
		else
			h = (r - g) / (top - low) + 4
		end
	end
	return (hue == "mono" and 5000 or math.floor(h * 60 / 12) * 100) + top / 256 * 99
end

-- One Workshop row as the picker sees it.
function M.liveItem(raw)
	return {
		id = raw.id,
		name = tostring(raw.title or raw.id),
		kind = raw.type == "video" and "video" or raw.type == "scene" and "scene" or "web",
		dir = raw.dir,
		thumb = raw.thumb,
		large = (tonumber(raw.large) or 0) > 0,
		cw = raw.cw,
		ch = raw.ch,
		hue = raw.hue,
		colour = raw.colour,
		hueKey = hueKey(raw.hue, raw.colour),
		nsfw = raw.nsfw == true,
		broken = raw.broken == true,
		tags = type(raw.tags) == "table" and raw.tags or {},
		added = tonumber(raw.added) or 0,
		tie = tonumber(raw.id) or 0, -- Workshop ids only go up: newest upload first within one download
		key = lower(raw.title or raw.id),
		text = lower(tostring(raw.title or "") .. " " .. table.concat(type(raw.tags) == "table" and raw.tags or {}, " ") .. " " .. tostring(raw.type or "")),
	}
end

-- ~/.cache/lwe/images.tsv (`images_list` in lwe) holds one picture per line, in name order. Reads up to `count` lines from
-- byte `at` into `items`; returns where to go on, or nil at the end. The shell stops a callback after 25 ms, and
-- thousands of pictures take longer than that.
local LINE = "^" .. string.rep("([^\t\n]*)\t", 12) .. "([^\t\n]*)\n()"
function M.readImages(text, at, items, count)
	for _ = 1, count do
		local id, name, collection, w, h, added, bytes, thumb, cw, ch, hue, colour, large, next = string.match(text, LINE, at)
		if id then
			table.insert(items, {
				id = id, name = name, kind = "image", thumb = thumb, large = large == "1", cw = tonumber(cw), ch = tonumber(ch),
				w = tonumber(w) or 0, h = tonumber(h) or 0, hue = hue ~= "" and hue or nil, colour = colour ~= "" and colour or nil,
				hueKey = hueKey(hue, colour), nsfw = false, collection = collection, bytes = tonumber(bytes), added = tonumber(added) or 0,
				tie = 0, key = lower(name), text = lower(name .. " " .. collection),
			})
			at = next
		else -- a broken line, or the end
			local stop = string.find(text, "\n", at, true)
			if not stop then
				return nil
			end
			at = stop + 1
		end
	end
	return at <= #text and at or nil
end

-- ~/.cache/lwe/library.tsv (`library_list` in lwe), read the same way.
local LIVE_LINE = "^" .. string.rep("([^\t\n]*)\t", 13) .. "([^\t\n]*)\n()"
function M.readLive(text, at, items, count)
	for _ = 1, count do
		local id, title, type, dir, thumb, large, cw, ch, hue, colour, nsfw, broken, tags, added, next = string.match(text, LIVE_LINE, at)
		if id then
			local list = {}
			for tag in string.gmatch(tags, "[^,]+") do
				table.insert(list, tag)
			end
			table.insert(items, M.liveItem({
				id = id, title = title, type = type, dir = dir, thumb = thumb, large = large, cw = tonumber(cw), ch = tonumber(ch),
				hue = hue ~= "" and hue or nil, colour = colour ~= "" and colour or nil, nsfw = nsfw == "1", broken = broken == "1",
				tags = list, added = added,
			}))
			at = next
		else
			local stop = string.find(text, "\n", at, true)
			if not stop then
				return nil
			end
			at = stop + 1
		end
	end
	return at <= #text and at or nil
end

-- Long loops call `pause` (slices.luau) every few items; without one they run through.
local function noPause() end

-- Both lists as one, still in name order.
function M.merge(a, b, pause)
	pause = pause or noPause
	if #a == 0 or #b == 0 then
		return #a == 0 and b or a
	end
	local out, i, j = {}, 1, 1
	while a[i] or b[j] do
		if #out % 32 == 0 then
			pause()
		end
		if not b[j] or a[i] and byName(a[i], b[j]) then
			table.insert(out, a[i])
			i = i + 1
		else
			table.insert(out, b[j])
			j = j + 1
		end
	end
	return out
end

local function words(query)
	local list = {}
	for word in string.gmatch(lower(query), "%S+") do
		table.insert(list, word)
	end
	return list
end

-- "sharp": the output's orientation and at least its native size, so awww never upscales. "shape": orientation only.
local function fits(item, o)
	if item.kind ~= "image" or not o.outW or o.fit == "any" then
		return true
	end
	if (item.h > item.w) ~= (o.outH > o.outW) then
		return false
	end
	return o.fit == "shape" or (item.w >= o.outW and item.h >= o.outH)
end

local function wanted(item, o, terms)
	if o.kind == "live" then
		if item.kind == "image" then
			return false
		end
	elseif o.kind ~= "all" and item.kind ~= o.kind then
		return false
	end
	if o.hideNsfw and (item.nsfw or (o.nsfw and o.nsfw[item.id])) then
		return false
	end
	if o.favOnly and not o.favorites[item.id] then
		return false
	end
	if o.hue and o.hue ~= "" and item.hue ~= o.hue then
		return false
	end
	if item.kind == "image" and o.collection and o.collection ~= "" and item.collection ~= o.collection then
		return false
	end
	if not fits(item, o) then
		return false
	end
	for _, term in ipairs(terms) do
		if not string.find(item.text, term, 1, true) then
			return false
		end
	end
	return true
end

-- What each sort order counts up by; equal items stay in name order. nil for the name order itself.
local COUNT = {
	newest = function(item)
		return -item.added
	end,
	recent = function(item, o)
		return -((o.used or {})[item.id] or 0)
	end,
	colour = function(item)
		return item.hueKey * 1000
	end,
	size = function(item) -- Workshop items carry no size and stay in front
		return item.w and -item.w * item.h or -1e11
	end,
	favorites = function(item, o)
		return (o.favorites or {})[item.id] or 1e6
	end,
}

-- o: kind, query, hue, favOnly, favorites (id -> rank), used (id -> epoch), hideNsfw, nsfw (id set), collection, fit,
-- outW, outH, sort. `items` are in name order. Returns a new sorted array of items.
-- Sorts plain numbers, "what counts" and the name order in one, because a comparing function takes ten times as long.
function M.select(items, o, pause)
	pause = pause or noPause
	local terms, list = words(o.query), {}
	local count, keys, size = COUNT[o.sort], {}, #items + 1
	for i, item in ipairs(items) do
		if i % 32 == 0 then
			pause()
		end
		if wanted(item, o, terms) then
			table.insert(keys, count and math.floor(count(item, o)) * size + i or i)
		end
	end
	pause()
	if count then
		table.sort(keys)
	end
	pause()
	for n, key in ipairs(keys) do
		list[n] = items[key % size]
	end
	if o.sort == "newest" then -- several downloads in one second: by Workshop id
		local first = 1
		for n = 2, #list + 1 do
			if n % 32 == 0 then
				pause()
			end
			if not list[n] or list[n].added ~= list[first].added then
				if n - first > 1 and list[first].tie ~= 0 then
					local run = {}
					for k = first, n - 1 do
						table.insert(run, list[k])
					end
					table.sort(run, function(a, b)
						if a.tie ~= b.tie then
							return a.tie > b.tie
						end
						return byName(a, b)
					end)
					for k, item in ipairs(run) do
						list[first + k - 1] = item
					end
				end
				first = n
			end
		end
	end
	return list
end

function M.indexOf(list, id)
	for i, item in ipairs(list) do
		if item.id == id then
			return i
		end
	end
	return nil
end

function M.collections(items, pause)
	pause = pause or noPause
	local seen, list = {}, {}
	for i, item in ipairs(items) do
		if i % 32 == 0 then
			pause()
		end
		local c = item.collection
		if type(c) == "string" and c ~= "" and not seen[c] then
			seen[c] = true
			table.insert(list, c)
		end
	end
	table.sort(list)
	return list
end

-- { n, unit } for "3 days ago"; nil when never.
function M.ago(when, now)
	if not when or when <= 0 then
		return nil
	end
	local s = math.max(0, now - when)
	if s < 3600 then
		return math.floor(s / 60), "minutes"
	elseif s < 86400 then
		return math.floor(s / 3600), "hours"
	end
	return math.floor(s / 86400), "days"
end

-- ── The strip layouts ─────────────────────────────────────────────────────────
-- Slices, stage, hand and depth all show the list along one line and differ in where they put each card. The
-- proportions follow skwd-wall's defaults (github.com/liixini/skwd-wall, MIT, (c) 2025-2026 liixini); no code taken.
-- Each function returns { position, index, x, y, w, h, scale, turn, opacity, near } per card, x and y being the card's
-- centre on a stage of g.width by g.height, in drawing order: far cards first, the selection last.

function M.wraps(total, side)
	return total >= side * 2 + 1
end

-- List index (1-based) of an unbounded strip position.
function M.wrap(position, total)
	return (position - 1) % total + 1
end

-- Full width of an open card: the picture's own shape at height `h`, 16:9 at most (as `lwe` bakes the .lean.jpg). Never
-- wider than that, so the shell decodes each card once instead of on every frame of the animation.
function M.openWidth(item, h, narrow, maxW)
	local aspect = 16 / 9
	if tonumber(item.cw) and tonumber(item.ch) and item.ch > 0 then
		aspect = item.cw / item.ch
	end
	return math.max(narrow, math.min(maxW, math.floor(h * math.min(aspect, 16 / 9))))
end

-- skwd-wall's edge fade: cards near the middle stay solid, the ones towards the screen edge go out.
function M.edgeFade(x, open, stride, half)
	local d = math.abs(x) / half
	local solid = math.min(0.6, (open / 2 + 2 * stride) / half)
	return math.max(0, math.min(1, 1 - (d - solid) / (1.2 - solid)))
end

-- Runs `place(offset, item)` for each card within `before` and `after` of `pos` and sorts the result for drawing.
local function deal(list, pos, before, after, place)
	local total, cards = #list, {}
	if total == 0 then
		return cards
	end
	local wraps = M.wraps(total, math.max(before, after))
	local middle = math.floor(pos + 0.5)
	for p = middle - before, middle + after do
		if wraps or (p >= 1 and p <= total) then
			local index = M.wrap(p, total)
			local card = place(p - pos, list[index])
			if card and card.opacity > 0.01 then
				card.position, card.index = p, index
				card.near = math.max(0, 1 - math.abs(p - pos))
				table.insert(cards, card)
			end
		end
	end
	table.sort(cards, function(a, b)
		local da, db = math.abs(a.position - pos), math.abs(b.position - pos)
		if da ~= db then
			return da > db
		end
		return a.position < b.position
	end)
	return cards
end

-- Narrow upright slices, edge to edge, that open at the selection. g: width, height, card, narrow, maxWidth, gap, bump
-- (index -> extra width of a hovered slice).
function M.slices(list, pos, g)
	local total = #list
	if total == 0 then
		return {}
	end
	local gap = g.gap or 0
	local side = math.ceil(g.width / 2 / (g.narrow + gap)) + 1
	local wraps, middle = M.wraps(total, side), math.floor(pos + 0.5)
	local mids, widths, x = {}, {}, 0
	for p = middle - side, middle + side do
		if wraps or (p >= 1 and p <= total) then
			local index = M.wrap(p, total)
			local near = math.max(0, 1 - math.abs(p - pos))
			local open = M.openWidth(list[index], g.card, g.narrow, g.maxWidth)
			local w = g.narrow + (open - g.narrow) * near + (g.bump and g.bump[index] or 0) * (1 - near)
			mids[p], widths[p] = x + w / 2, w
			x = x + w + gap
		end
	end
	local floor = math.floor(pos)
	local a, b = mids[floor] or mids[floor + 1], mids[floor + 1] or mids[floor]
	local centre, half = a + (b - a) * (pos - floor), g.width / 2
	return deal(list, pos, side, side, function(o)
		local p = math.floor(o + pos + 0.5)
		local dx = mids[p] - centre
		return {
			x = half + dx, y = g.height / 2, w = widths[p], h = g.card, scale = 1, turn = 0,
			opacity = M.edgeFade(dx, math.min(g.maxWidth, g.card * 16 / 9), g.narrow + gap, half),
		}
	end)
end

-- A fan of tall cards held in a hand; the selected one stands in front, straight and a little higher.
function M.hand(list, pos, g)
	local h = g.card
	local w = h * 168 / 432
	local spread = math.min(w * 0.75, (g.width - w * 1.2) / 2 / 3)
	return deal(list, pos, 5, 5, function(o)
		local d = math.abs(o)
		local lift = math.max(0, 1 - d)
		return {
			x = g.width / 2 + o * spread * (1 - d * 0.03), y = g.height / 2 + (d * d * 0.012 - lift * 0.035) * h + 0.02 * h, w = w, h = h,
			scale = 1 + 0.06 * lift - 0.02 * d, turn = o * 5.5, opacity = math.max(0, math.min(1, 4.4 - d)),
		}
	end)
end

-- Cards behind one another, going away upwards. Moving on drops the front card.
function M.depth(list, pos, g)
	local h = g.card
	local w = math.min(h * 16 / 9, g.width * 0.86)
	h = w * 9 / 16
	return deal(list, pos, 1, 9, function(o)
		if o < 0 then -- leaving, towards the viewer
			return { x = g.width / 2, y = g.base - h / 2 - o * h * 0.2, w = w, h = h, scale = 1 - o * 0.12, turn = 0, opacity = math.max(0, 1 + o * 1.4) }
		end
		local scale = 0.92 ^ o
		return {
			x = g.width / 2, y = g.base - h + h * scale / 2 - g.rise * (1 - 0.86 ^ o) / 0.14, w = w, h = h, scale = scale, turn = 0,
			opacity = math.max(0, math.min(1, (8.6 - o) / 3)),
		}
	end)
end

-- ── The wall ─────────────────────────────────────────────────────────────────
-- Rows of pictures in their own shapes, each row as wide as the wall. All sizes here are UI units; the shell reports a
-- scroll offset in screen pixels, which hostOffset turns back.

-- { first, last, y, h, cells = { { index, x, w } } } per row, and the full height. The cells are made when they are first
-- read: only the rows on screen need them.
function M.wallRows(list, width, target, gap)
	local rows, y, first, sum = {}, 0, 1, 0
	local shapes = {}
	local lazy = { __index = function(row, key)
		if key ~= "cells" then
			return nil
		end
		local cells, x = {}, 0
		for i = row.first, row.last do
			local w = shapes[i] * row.h
			table.insert(cells, { index = i, x = x, w = w })
			x = x + w + gap
		end
		rawset(row, "cells", cells)
		return cells
	end }
	local function close(last, full)
		local room = width - (last - first) * gap
		local h = full and room / sum or math.min(target, room / sum)
		table.insert(rows, setmetatable({ first = first, last = last, y = y, h = h }, lazy))
		y = y + h + gap
		first, sum = last + 1, 0
	end
	for i, item in ipairs(list) do
		local aspect = 16 / 9
		if tonumber(item.cw) and tonumber(item.ch) and item.ch > 0 then
			aspect = item.cw / item.ch
		end
		shapes[i] = math.max(0.56, math.min(2.4, aspect))
		sum = sum + shapes[i]
		if sum * target + (i - first) * gap >= width then
			close(i, true)
		end
	end
	if first <= #list then
		close(#list, false)
	end
	return rows, math.max(0, y - gap)
end

function M.wallRowOf(rows, index)
	for r, row in ipairs(rows) do
		if index <= row.last then
			return r
		end
	end
	return #rows
end

-- The offset the shell really uses, in UI units. It reports pixels, and its own largest offset with it: the ratio of the
-- two needs no knowledge of the screen's scale.
function M.hostOffset(pixels, largest, content, view)
	if not largest or largest <= 0 then
		return 0
	end
	return math.max(0, math.min(1, pixels / largest)) * math.max(0, content - view)
end

-- What the shell does to an offset when it lays a list out: keep it inside the list, then bring the row at y (height h)
-- into view by the shortest way.
function M.settle(offset, content, view, y, h)
	local top = math.max(0, math.min(offset, content - view))
	if y then
		if y < top then
			top = y
		elseif y + h > top + view then
			top = y + h - view
		end
		top = math.max(0, math.min(top, content - view))
	end
	return top
end

-- First and last row to build for an offset, with half a screen to spare on each side.
function M.wallWindow(rows, offset, view)
	local first, last = nil, 0
	for r, row in ipairs(rows) do
		if row.y + row.h >= offset - view / 2 and row.y <= offset + view * 1.5 then
			first = first or r
			last = r
		end
	end
	return first or 1, last
end

-- The next selected index on the wall. Up and Down keep the column by looking for the nearest middle.
function M.wallMove(rows, index, key, total, page)
	if total <= 0 then
		return 1
	elseif key == "Home" then
		return 1
	elseif key == "End" then
		return total
	elseif key == "Left" or key == "Right" then
		return math.max(1, math.min(total, index + (key == "Left" and -1 or 1)))
	end
	local r = M.wallRowOf(rows, index)
	local by = ({ Up = -1, Down = 1, Prior = -page, Next = page })[key] or 0
	local to = math.max(1, math.min(#rows, r + by))
	if to == r then
		return index
	end
	local here = rows[r].cells[index - rows[r].first + 1]
	local x, best, distance = here.x + here.w / 2, index, math.huge
	for _, c in ipairs(rows[to].cells) do
		local d = math.abs(c.x + c.w / 2 - x)
		if d < distance then
			best, distance = c.index, d
		end
	end
	return best
end

-- ── Motion ───────────────────────────────────────────────────────────────────

-- Moves `value` towards `target`; the second result is true once it has arrived.
function M.ease(value, target, deltaMs, time)
	local v = value + (target - value) * (1 - math.exp(-math.min(deltaMs, 64) / time))
	if math.abs(target - v) < 0.004 then
		return target, true
	end
	return v, false
end

-- A critically damped spring: starts softly, never overshoots. Returns value, velocity, arrived.
function M.spring(value, velocity, target, deltaMs, rate)
	local t = math.min(deltaMs, 64) / 1000
	local gap = value - target
	local fade = math.exp(-rate * t)
	local push = velocity + rate * gap
	local v = target + (gap + push * t) * fade
	local speed = (velocity - rate * push * t) * fade
	if math.abs(target - v) < 0.003 and math.abs(speed) < 0.05 then
		return target, 0, true
	end
	return v, speed, false
end

-- 0 to 1 with a soft landing.
function M.outCubic(t)
	local left = 1 - math.max(0, math.min(1, t))
	return 1 - left * left * left
end

-- Index of a random card: not the selected one, nor one of those shown last (at most half of the list).
function M.random(list, index, used, rand)
	local seen = {}
	for _, item in ipairs(list) do
		if used[item.id] then
			table.insert(seen, item.id)
		end
	end
	table.sort(seen, function(a, b)
		return used[a] > used[b]
	end)
	local skip, free, other = {}, {}, {}
	for n = 1, math.min(#seen, math.floor(#list / 2), 50) do
		skip[seen[n]] = true
	end
	for i, item in ipairs(list) do
		if i ~= index then
			table.insert(other, i)
			if not skip[item.id] then
				table.insert(free, i)
			end
		end
	end
	local pool = #free > 0 and free or other
	return pool[rand(#pool)]
end

return M
