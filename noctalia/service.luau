--!nonstrict
-- lwe service: W-Engine's request protocol (panel.luau) carried out by the lwe CLI.
--
-- Derived from W-Engine 1.4.0 start.luau (TadomiKa-Ari, MIT); see LICENSE. The
-- selection, cycle and request handling are W-Engine's. Process handling is not:
-- lwe owns linux-wallpaperengine through lwe@<output>.service (restart on crash,
-- SIGTERM stop, stderr in the journal, hotplug via `lwe reconcile`), so there is
-- no pkill sweep, no setsid and no pid files here.

local TICK_MS = 1000
local REQUEST_KEY = "lwe_request"
local STATUS_KEY = "lwe_status"

local LWE = noctalia.expandPath("~/.local/bin/lwe")

local data = {
	selection = {},       -- output -> { id, ... } in the order the user picked them
	cycle = {},           -- output -> { enabled, minutes, order }
	current = {},         -- output -> id, mirrored from `lwe get` (lwe state is the truth)
	saved_wallpaper = {}, -- output -> the Noctalia wallpaper from before sync_colors replaced it
	options = {},         -- id -> { engine = {...}, properties = {...} }, the panel's forms
	defaults = {},        -- { engine = {...} }
	favorites = {},       -- written by the panel itself
	since = {},           -- output -> os.time() of the last switch; persisted so a reload keeps the countdown
}

local primary = {} -- output -> true for `primary` in config.toml: the theme follows this one
local sizes = {} -- output -> "WxH" as lwe sees it (rotation applied), for the Images fit filter
local sfw = false -- `lwe sfw`: hide Questionable/Mature items
local nsfw = {} -- Workshop id -> true, from `lwe sfw status --json`
local shuffled = {}
local lastNonce = nil
local rngState = 0

local function tr(key, subst)
	return noctalia.tr(key, subst)
end

local function asTable(value)
	return type(value) == "table" and value or {}
end

-- ── Persistence ──────────────────────────────────────────────────────────────

local function dataPath()
	local dir = noctalia.pluginDataDir()
	return dir and (dir .. "/data.json") or nil
end

local function loadData()
	local path = dataPath()
	local raw = path and noctalia.readFile(path)
	local decoded = raw and noctalia.json.decode(raw)
	if type(decoded) ~= "table" then
		return
	end
	for key in pairs(data) do
		data[key] = asTable(decoded[key])
	end
end

local function saveData()
	local path = dataPath()
	if not path then
		return
	end
	-- The panel writes favorites and its view into the same file; keep its copy.
	local raw = noctalia.readFile(path)
	local onDisk = raw and noctalia.json.decode(raw)
	if type(onDisk) == "table" and type(onDisk.favorites) == "table" then
		data.favorites = onDisk.favorites
	end
	data.view = type(onDisk) == "table" and onDisk.view or nil
	local encoded = noctalia.json.encode(data, true)
	if encoded then
		noctalia.writeFile(path, encoded)
	end
end

-- ── lwe ──────────────────────────────────────────────────────────────────────

local publishStatus

-- The host's default exec timeout is 5 s and kills the process group on expiry;
-- `lwe set --wait` alone may take 20 s. 30 s covers it (host max is 60 s).
local LWE_TIMEOUT_MS = 30000

local function lwe(args, cb)
	local argv = { LWE }
	for _, a in ipairs(args) do
		table.insert(argv, tostring(a))
	end
	local started = noctalia.runAsync(argv, function(result)
		if result.exitCode ~= 0 then
			local err = noctalia.string.trim(result.stderr or "")
			if result.timedOut then
				err = "lwe " .. tostring(args[1]) .. " timed out"
			elseif err == "" then
				err = "lwe " .. tostring(args[1]) .. " failed (exit " .. tostring(result.exitCode) .. ")"
			end
			noctalia.notifyError(tr("panel.title"), err)
		end
		if cb then
			cb(result)
		end
	end, LWE_TIMEOUT_MS)
	if not started then
		-- Host refused (in-flight cap): no callback will come, so fail it here.
		noctalia.notifyError(tr("panel.title"), "lwe " .. tostring(args[1]) .. " could not start")
		if cb then
			cb({ exitCode = -1, stdout = "", stderr = "", timedOut = false })
		end
	end
end

local function applySfw(shown)
	if type(shown) ~= "table" then
		return
	end
	sfw = shown.sfw == true
	nsfw = {}
	for _, id in ipairs(asTable(shown.nsfw)) do
		nsfw[tostring(id)] = true
	end
end

function refreshSfw()
	lwe({ "sfw", "status", "--json" }, function(result)
		applySfw(result.exitCode == 0 and noctalia.json.decode(result.stdout or "") or nil)
		publishStatus()
	end)
end

local refreshFromLwe

local function setSfw(action)
	lwe({ "sfw", action, "--json" }, function(result)
		local shown = result.exitCode == 0 and noctalia.json.decode(result.stdout or "") or nil
		applySfw(shown)
		if type(shown) == "table" then
			local n = 0
			for _ in pairs(asTable(shown.switched)) do
				n += 1
			end
			noctalia.notify(tr("panel.title"), sfw and tr("panel.sfw_on", { count = n }) or tr("panel.sfw_off"))
		end
		refreshFromLwe()
	end)
end

-- Pull what lwe is actually running into data.current.
refreshFromLwe = function(after)
	lwe({ "get", "--json" }, function(result)
		local rows = result.exitCode == 0 and noctalia.json.decode(result.stdout or "") or nil
		if type(rows) == "table" then
			local current, span = {}, nil
			sizes, primary = {}, {}
			for _, row in ipairs(rows) do
				if type(row) == "table" and row.primary then
					primary[row.monitor] = true
				end
				if type(row) == "table" and type(row.size) == "string" then
					sizes[row.monitor] = row.size
				end
				if type(row) == "table" and row.live and type(row.id) == "string" then
					current[row.monitor] = row.id
					if row.unit == "lwe@span.service" then
						span = row.id
					end
				end
			end
			data.current = current
			data.span = span
		end
		if after then
			after()
		end
		publishStatus()
	end)
	refreshSfw()
end

-- Pull lwe's settings into the panel's forms: lwe state is the truth, so
-- overrides made with `lwe opt` or config.toml show up here too.
local function refreshOptions()
	lwe({ "opt", "--show" }, function(result)
		local shown = result.exitCode == 0 and noctalia.json.decode(result.stdout or "") or nil
		if type(shown) == "table" then
			data.options = asTable(shown.options)
			data.defaults = { engine = asTable(shown.defaults) }
			data.base = asTable(shown.base)
			data.inherited = asTable(shown.inherited)
			saveData()
		end
		publishStatus()
	end)
end

-- ── Theme: the picker's retint, and Noctalia's own wallpaper when wanted ─────

local function setShellWallpaper(output, path)
	if data.saved_wallpaper[output] ~= nil then
		noctalia.setWallpaper(output, path)
		return
	end
	noctalia.runAsync({ "noctalia", "msg", "wallpaper-get", output }, function(result)
		local previous = noctalia.string.trim(result.stdout or "")
		if result.exitCode == 0 and previous ~= "" then
			data.saved_wallpaper[output] = previous
			saveData()
		end
		noctalia.setWallpaper(output, path)
	end)
end

local function restoreShellWallpaper(output)
	local previous = data.saved_wallpaper[output]
	data.saved_wallpaper[output] = nil
	saveData()
	if type(previous) == "string" and previous ~= "" and noctalia.fileExists(previous) then
		noctalia.setWallpaper(output, previous)
	end
end

-- Only the primary output recolours the desktop, and only through the user's own [hooks] theme command.
local function retint(output, still)
	if not primary[output] or not still or still == "" then
		return
	end
	-- Detached (no callback): a theme change can run well past the host's exec timeout, which would kill it halfway.
	noctalia.runAsync({ LWE, "theme", still })
end

-- ── Applying a wallpaper ─────────────────────────────────────────────────────

local function apply(output, id, manual)
	if type(output) ~= "string" or output == "" or type(id) ~= "string" or id == "" then
		return
	end
	data.current[output] = id
	data.since[output] = os.time()
	saveData()
	publishStatus()
	-- --wait returns the still the new process captured (the preview if it never rendered).
	lwe({ "set", "--wait", "--timeout", 20, "-m", output, id }, function(result)
		local still = noctalia.string.trim(result.stdout or "")
		if result.exitCode ~= 0 then
			refreshFromLwe() -- data.current was set optimistically; take back what lwe really runs
			return
		end
		if still == "" then
			return
		end
		if noctalia.getConfig("sync_colors") == true then
			setShellWallpaper(output, still)
		end
		if manual or noctalia.getConfig("retint_on_cycle") == true then
			retint(output, still)
		end
	end)
end

local function stop(output)
	data.current[output] = nil
	saveData()
	lwe({ "unset", output }, function()
		restoreShellWallpaper(output)
		publishStatus()
	end)
end

-- ── Status published to the panel ────────────────────────────────────────────

local function cycleFor(output)
	local cycle = data.cycle[output]
	if type(cycle) ~= "table" then
		return { enabled = false, minutes = 15, order = "sequential" }
	end
	return {
		enabled = cycle.enabled == true,
		minutes = tonumber(cycle.minutes) or 15,
		order = cycle.order == "random" and "random" or "sequential",
	}
end

local function selectionFor(output)
	local ids = data.selection[output]
	return type(ids) == "table" and ids or {}
end

function publishStatus()
	local outputs = {}
	for _, output in ipairs(noctalia.outputs()) do
		local name = output.name
		local cycle = cycleFor(name)
		local remaining = nil
		if cycle.enabled then
			remaining = math.max(0, cycle.minutes * 60 - (os.time() - (data.since[name] or os.time())))
		end
		outputs[name] = {
			current = data.current[name],
			selection = selectionFor(name),
			cycle_enabled = cycle.enabled,
			cycle_minutes = cycle.minutes,
			cycle_order = cycle.order,
			remaining_seconds = remaining,
			restorable = data.saved_wallpaper[name] ~= nil,
			size = sizes[name],
		}
	end
	noctalia.state.set(STATUS_KEY, {
		outputs = outputs,
		options = data.options,
		defaults = data.defaults,
		base = data.base,
		inherited = data.inherited,
		span = data.span,
		sfw = sfw,
		nsfw = nsfw,
		sync_colors = noctalia.getConfig("sync_colors") == true,
	})
end

-- ── Cycling (W-Engine's logic) ───────────────────────────────────────────────

local function seedRng()
	local seed = (os and os.time) and os.time() or 0
	rngState = seed % 2147483647
	if rngState <= 0 then
		rngState += 2147483646
	end
end

local function randomIndex(n)
	if n <= 1 then
		return 1
	end
	if math.random then
		return math.random(n)
	end
	rngState = (rngState * 16807) % 2147483647
	return (rngState % n) + 1
end

-- A shuffled pass over the whole selection before reshuffling: no repeats within a pass.
local function nextRandom(output, ids)
	local remaining = shuffled[output]
	if type(remaining) ~= "table" or #remaining == 0 then
		remaining = {}
		for _, id in ipairs(ids) do
			table.insert(remaining, id)
		end
		for i = #remaining, 2, -1 do
			local j = randomIndex(i)
			remaining[i], remaining[j] = remaining[j], remaining[i]
		end
		if #remaining > 1 and remaining[1] == data.current[output] then
			remaining[1], remaining[#remaining] = remaining[#remaining], remaining[1]
		end
		shuffled[output] = remaining
	end
	return table.remove(remaining, 1)
end

local function nextSequential(output, ids)
	local current = data.current[output]
	for index, id in ipairs(ids) do
		if id == current then
			return ids[(index % #ids) + 1]
		end
	end
	return ids[1]
end

local function advance(output, manual)
	local ids = {}
	for _, id in ipairs(selectionFor(output)) do
		if not (sfw and nsfw[id]) then
			table.insert(ids, id)
		end
	end
	if #ids == 0 then
		return
	end
	local random = cycleFor(output).order == "random"
	local id = random and nextRandom(output, ids) or nextSequential(output, ids)
	if random and #ids > 1 and id == data.current[output] then
		id = nextRandom(output, ids)
	end
	if id then
		apply(output, id, manual)
	end
end

local function setCycle(output, enabled, minutes, order)
	local cycle = cycleFor(output)
	if enabled ~= nil then
		cycle.enabled = enabled == true
	end
	if tonumber(minutes) then
		cycle.minutes = math.max(1, math.floor(tonumber(minutes)))
	end
	if order == "random" or order == "sequential" then
		cycle.order = order
	end
	data.cycle[output] = cycle
	data.since[output] = os.time()
	shuffled[output] = nil
	saveData()
end

-- ── Requests from the panel ──────────────────────────────────────────────────

local function targets(output)
	if output ~= "All" then
		return { output }
	end
	local all = {}
	for _, o in ipairs(noctalia.outputs()) do
		table.insert(all, o.name)
	end
	return all
end

local function cleanIds(list)
	local ids = {}
	for _, id in ipairs(asTable(list)) do
		if type(id) == "string" and id ~= "" then
			table.insert(ids, id)
		end
	end
	return ids
end

-- "Span" in the panel: one wallpaper stretched across every output, left to right
-- (linux-wallpaperengine --screen-span, run by lwe as lwe@span.service).
local function spanOutputs()
	local list = {}
	for _, o in ipairs(noctalia.outputs()) do
		table.insert(list, o)
	end
	table.sort(list, function(a, b)
		return (tonumber(a.x) or 0) < (tonumber(b.x) or 0)
	end)
	local names = {}
	for _, o in ipairs(list) do
		table.insert(names, o.name)
	end
	return table.concat(names, ",")
end

local function handleSpan(request)
	local action = request.action
	if action == "apply" and type(request.id) == "string" and request.id ~= "" then
		for _, o in ipairs(targets("All")) do
			setCycle(o, false)
		end
		lwe({ "span", request.id, spanOutputs() }, function()
			refreshFromLwe()
		end)
	elseif action == "stop" then
		lwe({ "span", "--off" }, function()
			refreshFromLwe()
		end)
	elseif action == "options" or action == "defaults" then
		return false
	else
		noctalia.notify(tr("panel.title"), tr("panel.span_single_only"))
	end
	return true
end

local function handleRequest(request)
	if type(request) ~= "table" then
		return
	end
	if request.nonce ~= nil and request.nonce == lastNonce then
		return
	end
	lastNonce = request.nonce

	local output = request.output
	if type(output) ~= "string" or output == "" then
		output = noctalia.focusedOutputName()
	end
	if type(output) ~= "string" or output == "" then
		return
	end
	local action = request.action
	if output == "Span" and handleSpan(request) then
		return
	end

	if action == "apply" then
		-- A pick stays for one full interval, then a running cycle goes on.
		for _, o in ipairs(targets(output)) do
			local cycle = cycleFor(o)
			if cycle.enabled then
				noctalia.notify(tr("panel.title"), tr("panel.cycle_goes_on", { minutes = cycle.minutes }))
			end
			apply(o, request.id, true)
		end
	elseif action == "select" then
		for _, o in ipairs(targets(output)) do
			data.selection[o] = cleanIds(request.ids)
			shuffled[o] = nil
		end
		saveData()
		publishStatus()
	elseif action == "cycle" then
		for _, o in ipairs(targets(output)) do
			setCycle(o, request.enabled, request.minutes, request.order)
			local cycle = cycleFor(o)
			if cycle.enabled then
				local ids = selectionFor(o)
				if #ids == 0 then
					setCycle(o, false)
					noctalia.notify(tr("panel.title"), tr("panel.cycle_needs_selection"))
				else
					local first = cycle.order == "random" and nextRandom(o, ids) or ids[1]
					apply(o, first, false)
					noctalia.notify(tr("panel.title"), tr("panel.cycle_started", { count = #ids, minutes = cycle.minutes }))
				end
			end
		end
		publishStatus()
	elseif action == "stop" then
		for _, o in ipairs(targets(output)) do
			setCycle(o, false)
			stop(o)
		end
	elseif action == "options" then
		-- Whole-table replace: the panel sends the complete form. lwe validates it
		-- (LWE itself ignores unknown flags silently) and restarts outputs showing it.
		local id = request.id
		if type(id) == "string" and id ~= "" then
			local entry = { engine = asTable(request.engine), properties = asTable(request.properties) }
			data.options[id] = entry
			saveData()
			lwe({ "opt", id, "--replace-json", noctalia.json.encode(entry) }, function()
				refreshOptions()
			end)
		end
	elseif action == "defaults" then
		-- lwe applies --clear-overrides itself; the forms are refreshed from it.
		local engine = asTable(request.engine)
		data.defaults = { engine = engine }
		local args = { "opt", "--defaults", "--replace-json", noctalia.json.encode({ engine = engine }) }
		if request.clear_overrides == true then
			table.insert(args, "--clear-overrides")
		end
		lwe(args, function()
			refreshOptions()
		end)
	elseif action == "status" then
		refreshFromLwe()
	elseif action == "sfw" then
		setSfw(request.enabled == nil and "toggle" or (request.enabled and "on" or "off"))
	end
end

-- ── Lifecycle ────────────────────────────────────────────────────────────────

function update()
	local switched = false
	for _, output in ipairs(noctalia.outputs()) do
		local name = output.name
		local cycle = cycleFor(name)
		if cycle.enabled and #selectionFor(name) > 1 then
			data.since[name] = data.since[name] or os.time()
			if os.time() - data.since[name] >= cycle.minutes * 60 then
				advance(name, false)
				switched = true
			end
		end
	end
	if switched then
		publishStatus()
	end
end

-- Keybind verbs:
--   noctalia msg plugin suz/lwe:service all next [OUTPUT]
--   noctalia msg plugin suz/lwe:service all apply [OUTPUT=]ID
--   noctalia msg plugin suz/lwe:service all stop|cycle-stop [OUTPUT]
function onIpc(event, payload)
	local output = type(payload) == "string" and payload ~= "" and payload or noctalia.focusedOutputName()
	if event == "cycle-stop" then
		handleRequest({ action = "cycle", enabled = false, output = output })
	elseif event == "stop" then
		handleRequest({ action = "stop", output = output })
	elseif event == "next" then
		if output then
			advance(output, true)
			publishStatus()
		end
	elseif event == "request" and type(payload) == "string" then
		-- Any panel request as JSON, for scripts and tests:
		--   noctalia msg plugin suz/lwe:service all request '{"action":"options","id":"…","engine":{…}}'
		local request = noctalia.json.decode(payload)
		if type(request) == "table" then
			request.nonce = nil
			handleRequest(request)
		end
	elseif event == "sfw" then
		-- noctalia msg plugin suz/lwe:service all sfw [on|off|toggle]
		local action = (payload == "on" or payload == "off") and payload or "toggle"
		setSfw(action)
	elseif event == "apply" and type(payload) == "string" then
		local o, id = payload:match("^([^=]+)=(.+)$")
		handleRequest({ action = "apply", output = o or noctalia.focusedOutputName(), id = id or payload })
	end
end

-- Outputs coming and going are handled by Hyprland's settle watchdog calling
-- `lwe reconcile`; here the panel only needs the fresh list.
function onOutputsChanged()
	refreshFromLwe()
end

function onConfigChanged()
	publishStatus()
end

noctalia.state.watch(REQUEST_KEY, handleRequest)
seedRng()
loadData()
noctalia.setUpdateInterval(TICK_MS)
-- No relaunch here: lwe@<output>.service already runs whatever was playing.
refreshFromLwe()
refreshOptions()
