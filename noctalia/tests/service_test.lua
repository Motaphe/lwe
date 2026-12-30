-- Cycle rules of service.luau under plain Lua 5.4 with a stub shell: `lua tests/service_test.lua`. Starts nothing.
local dir = arg[0]:match("^(.*)/tests/[^/]*$") or "."
local f = assert(io.open(dir .. "/service.luau"))
local text = f:read("a"):gsub("([%w_%.%[%]]+)%s*([%+%-])=%s*", "%1 = %1 %2 ")
f:close()

local clock, sets, retints, notes = 1000, {}, 0, {}
local saved = {
	cycle = { ["HDMI-A-1"] = { enabled = true, minutes = 60, order = "random" } },
	selection = { ["HDMI-A-1"] = { "a", "b", "c" } },
	since = { ["HDMI-A-1"] = 1000 },
	current = { ["HDMI-A-1"] = "a" },
}
local function any()
	return setmetatable({}, { __index = function() return function() end end })
end
local noctalia = any()
local env = setmetatable({
	os = { time = function() return clock end },
	noctalia = setmetatable({
		outputs = function() return { { name = "HDMI-A-1" } } end,
		focusedOutputName = function() return "HDMI-A-1" end,
		getConfig = function() return false end,
		tr = function(k) return k end,
		notify = function(_, body) table.insert(notes, body) end,
		expandPath = function(p) return p end,
		pluginDataDir = function() return "/data" end,
		readFile = function() return "saved" end,
		writeFile = function() return true end,
		json = { decode = function(s)
			return s == "saved" and saved or s == "rows" and { { monitor = "HDMI-A-1", primary = true, live = true, id = "a" } } or {}
		end, encode = function() return "" end },
		string = { trim = function(s) return (s:gsub("^%s+", ""):gsub("%s+$", "")) end },
		state = { set = function() end, get = function() end, watch = function() end },
		runAsync = function(argv, done)
			local line = table.concat(argv, " ")
			local id = line:match(" set .*%-m HDMI%-A%-1 (%w+)$")
			if id then
				table.insert(sets, id)
				done({ exitCode = 0, stdout = "/still.png" })
			elseif line:match(" theme /still.png$") then
				retints = retints + 1
			elseif line:match(" get %-%-json$") then
				done({ exitCode = 0, stdout = "rows" })
			end
			return true -- started
		end,
	}, { __index = noctalia }),
}, { __index = _G })
assert(load(text, "@service.luau", "t", env))()
local function send(t) env.noctalia.json.decode = function() return t end; env.onIpc("request", "x") end

send({ action = "apply", output = "HDMI-A-1", id = "mine" })
assert(sets[#sets] == "mine" and #notes == 1 and notes[1]:find("cycle_goes_on"), "the pick is shown and announced")
clock = clock + 59 * 60
env.update()
assert(sets[#sets] == "mine", "a pick stays for the whole interval")
clock = clock + 60
env.update()
assert(sets[#sets] ~= "mine", "then the cycle goes on")

local seen, last = {}, sets[#sets]
for step = 1, 30 do
	clock = clock + 3600
	env.update()
	assert(sets[#sets] ~= last, "never the same one twice in a row")
	last = sets[#sets]
	seen[last] = true
	if step % 7 == 0 then
		send({ action = "apply", output = "HDMI-A-1", id = "b" })
		last = "b"
	end
end
assert(seen.a and seen.b and seen.c, "every wallpaper has its turn")

assert(retints > 0, "a pick may change the colours")
local colours = retints
send({ action = "cycle", output = "HDMI-A-1", enabled = true, minutes = 60, order = "random" })
clock = clock + 3600
env.update()
assert(retints == colours, "cycle steps leave the colours alone")

send({ action = "cycle", output = "HDMI-A-1", enabled = false })
local count = #sets
clock = clock + 7200
env.update()
assert(#sets == count, "Stop cycle ends it")
print("service: ok")
