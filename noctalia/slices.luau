--!nonstrict
-- Long work a few ms at a time: Noctalia stops a callback at 25 ms of CPU, soon reached by a laptop on battery.

local M = {}
local SLICE = 0.006

-- `key` must be unique in the plugin: every entry sees the state changes of the others.
function M.new(key)
	local q = {}
	local began, turn, waiting, job = 0, 0, false, nil

	-- Asks for a new callback, which has a fresh budget.
	local function again()
		if not waiting then
			waiting = true
			turn += 1
			noctalia.state.set(key, turn)
		end
	end
	q.again = again

	function q.begin()
		began = os.clock()
	end
	function q.spent()
		return os.clock() - began > SLICE
	end
	local function pause()
		if q.spent() then
			coroutine.yield()
		end
	end

	local function step()
		q.begin()
		local now = job
		local ok, value = coroutine.resume(now.co, pause)
		if ok and coroutine.status(now.co) ~= "dead" then
			return again()
		end
		job = nil
		now.done(ok and value or nil, not ok and value or nil)
	end

	-- work(pause) runs in slices, the first one now, then done(value, err) gets what it returned.
	-- A new run replaces an unfinished one, whose `done` never comes.
	function q.run(work, done)
		job = { co = coroutine.create(work), done = done }
		step()
	end
	function q.busy()
		return job ~= nil
	end

	-- `idle` runs when no work is left.
	function q.watch(idle)
		noctalia.state.watch(key, function()
			waiting = false
			if job then
				return step()
			end
			q.begin()
			if idle then
				idle()
			end
		end)
	end
	return q
end

return M
