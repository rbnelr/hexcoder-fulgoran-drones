-- Only with const.PROFILE (independent of const.DEBUG, whose expensive code would skew the timings): times every function of the mod modules and every event handler, without touching them
-- FMTK's profiler is gone since FMTK 2.1.2 (native debug adapter), and line hooks would need --enable-unsafe-lua-debug-api
-- control.lua calls wrap_script() before control.events registers its handlers, and wrap_modules() after all requires
-- each wrapped function gets one LuaProfiler (restarted and stopped around each call): inclusive time (callees included, so the column doesn't sum up), only the outermost call of recursion is timed
-- not covered: local functions (show up inside their callers), functions captured as locals before wrapping (e.g. per tile helpers in ore_tracking); a module can time those itself with wrap/section/counter (see the sections region, used by bot_movement)
-- LuaProfiler values can only be printed, not read as numbers, so the report is unsorted (sorted by name)
-- /vaults-profile [reset]: writes script-output/vaults-profile.txt (name, calls, total), reset clears all timers
-- an error inside a wrapped function (only matters where it is caught by pcall) leaves its clock running and depth up until the next reset

local const = require("const")

local profiling = {}

---@class ProfileEntry
---@field total LuaProfiler -- stopped between calls, restart() continues without resetting
---@field calls integer
---@field depth integer

local entries = {} ---@type table<string, ProfileEntry>
local wrappers = {} ---@type table<function, true> -- never wrap a wrapper again (tests.lua re-registers handlers it got from get_event_handler)
local reset_tick = nil ---@type MapTick? -- nil: since load

local event_names = {} ---@type table<defines.events, string>
for name,id in pairs(defines.events) do
	event_names[id] = name
end

local paused = false -- profiling.pause: wrappers and sections only call through

---@param e ProfileEntry
local function finish(e, ...)
	e.depth = e.depth - 1
	if e.depth == 0 then
		e.total.stop()
	end
	return ...
end

---@param name string
---@return ProfileEntry
local function get_entry(name)
	local e = entries[name]
	if not e then
		e = { total=helpers.create_profiler(true), calls=0, depth=0 }
		entries[name] = e
	end
	return e
end

---@param e ProfileEntry
---@param func function
---@return function
local function make_wrapper(e, func)
	return function(...)
		if paused then return func(...) end
		e.calls = e.calls + 1
		if e.depth == 0 then e.total.restart() end
		e.depth = e.depth + 1
		return finish(e, func(...))
	end
end

-- calls with the same name share one entry
---@param name string
---@param func function
---@return function
function profiling.wrap(name, func)
	if wrappers[func] then return func end
	local wrapper = make_wrapper(get_entry(name), func)
	wrappers[wrapper] = true
	return wrapper
end

--#region sections and counters

-- for parts of a function and for local functions (both invisible to wrap_modules), used by the module itself behind const.PROFILE:
-- a local function can be wrapped after its definition (`f = profiling.wrap("module/f", f)`, callers see the wrapper through the upvalue),
-- a section times the code between start and stop like a wrapped function (same report line),
-- a counter sums numbers (counts, list sizes), divide by the calls of a timed line for averages
-- each timed call costs about the "wrapper overhead" report line, which is included in the callers' times

---@class ProfileCounter
---@field n number

local counters = {} ---@type table<string, ProfileCounter>

---@param name string
---@return ProfileEntry
function profiling.section(name)
	return get_entry(name)
end

---@param e ProfileEntry
function profiling.start(e)
	if paused then return end
	e.calls = e.calls + 1
	if e.depth == 0 then e.total.restart() end
	e.depth = e.depth + 1
end

---@param e ProfileEntry
function profiling.stop(e)
	if paused then return end
	finish(e)
end

-- excludes a stretch of work (e.g. test setup) from the report: running timers stop and calls in between aren't counted
-- (a section must not be open across pause or resume)
function profiling.pause()
	if paused then return end
	paused = true
	for _,e in pairs(entries) do
		if e.depth > 0 then e.total.stop() end
	end
end

function profiling.resume()
	if not paused then return end
	paused = false
	for _,e in pairs(entries) do
		if e.depth > 0 then e.total.restart() end
	end
end

---@param name string
---@return ProfileCounter
function profiling.counter(name)
	local c = counters[name]
	if not c then
		c = { n=0 }
		counters[name] = c
	end
	return c
end

--#endregion

-- replaces every function field of tbl (methods too, instances look them up through __index)
---@param name string
---@param tbl table
---@param sep string? -- "." (default) or ":" for classes
---@param skip table<string, true>? -- keys left unwrapped
function profiling.wrap_table(name, tbl, sep, skip)
	sep = sep or "."
	for key,v in pairs(tbl) do
		if type(v) == "function" and not (skip and skip[key]) then
			tbl[key] = profiling.wrap(name..sep..key, v)
		end
	end
end

-- replaces the global script with a proxy whose on_event/on_nth_tick wrap the handlers, everything else goes to the real LuaBootstrap
function profiling.wrap_script()
	local real = script
	local proxy = setmetatable({}, {__index = real})

	function proxy.on_event(event, handler, filters)
		if type(event) == "table" then
			for _,id in pairs(event) do
				proxy.on_event(id, handler, filters)
			end
			return
		end
		if handler then
			handler = profiling.wrap(event_names[event] or tostring(event), handler)
		end
		real.on_event(event, handler, filters)
	end
	function proxy.on_nth_tick(tick, handler)
		if type(tick) == "table" then
			for _,t in pairs(tick) do
				proxy.on_nth_tick(t, handler)
			end
			return
		end
		if tick and handler then
			handler = profiling.wrap("on_nth_tick_"..tick, handler)
		end
		real.on_nth_tick(tick, handler)
	end

	script = proxy
end

-- after all control files are required (modules are shared through the require cache)
-- skipped: called about once per tick or more and cheaper than ~2 wrapper costs (measured 2026-12-05), the wrapper would mostly time itself
function profiling.wrap_modules()
	profiling.wrap_table("Vault", require("control.vault"), ":", { bots_active=true, register_target=true })
	local ore = require("control.ore_tracking")
	profiling.wrap_table("OreTracker", ore.OreTracker, ":", { scanned_depth=true })
	profiling.wrap_table("ore", ore)
	profiling.wrap_table("dmg", require("control.disable_on_damage"), nil, { fix_building=true })
	profiling.wrap_table("BotMovement", require("control.bot_movement").BotMovement, ":", { bots_active=true })
	profiling.wrap_table("gui", require("control.gui"))
	profiling.wrap_table("spawning", require("control.spawning"))
	profiling.wrap_table("depth_scaling", require("control.depth_scaling"), nil, { scrap_tier=true, roll_bot_quality_from_tier=true })
	profiling.wrap_table("dead_bots", require("control.dead_bots"))
	profiling.wrap_table("original_mapgen", require("control.original_mapgen"))
	profiling.wrap_table("drills_without_ore", require("control.drills_without_ore"))
	profiling.wrap_table("common", require("control.common"))
	-- lib/myutil left out: small helpers called per bot/drill, the wrapper would cost more than they do
	--profiling.wrap_table("myutil", require("lib.myutil"))

	-- globals are looked up at call time
	for _,name in pairs{"init", "reset", "migrate", "get_vault", "get_or_init_vault", "find_nearby_vaults"} do
		if type(_G[name]) == "function" then
			_G[name] = profiling.wrap(name, _G[name])
		end
	end
end

---@param player LuaPlayer?
function profiling.write_report(player)
	local file = "vaults-profile.txt"
	local since = reset_tick and string.format("since reset at tick %d", reset_tick) or "since load"
	local ticks = game.tick - (reset_tick or 0)
	helpers.write_file(file, string.format("tick %d, %s (%s ticks)\nname\tcalls\ttotal (inclusive)\n",
		game.tick, since, reset_tick and tostring(ticks) or "?"), false)

	local names = {}
	for name,e in pairs(entries) do
		if e.calls > 0 then
			table.insert(names, name)
		end
	end
	table.sort(names)
	for _,name in ipairs(names) do
		local e = entries[name]
		helpers.write_file(file, {"", name, "\t", tostring(e.calls), "\t", e.total, "\n"}, true)
	end

	-- cost of one timed call (wrapper or section) as its caller sees it, measured now on an empty function
	local N = 10000
	local tmp = { total=helpers.create_profiler(true), calls=0, depth=0 } ---@type ProfileEntry
	local wrapped = make_wrapper(tmp, function() end)
	local overhead = helpers.create_profiler()
	for _=1,N do wrapped() end
	overhead.stop()
	overhead.divide(N)
	helpers.write_file(file, {"", "wrapper overhead (per call)\t", tostring(N), "\t", overhead, "\n"}, true)

	local cnames = {}
	for name,c in pairs(counters) do
		if c.n ~= 0 then
			table.insert(cnames, name)
		end
	end
	if #cnames > 0 then
		table.sort(cnames)
		helpers.write_file(file, "\ncounter\tsum\tper tick\n", true)
		for _,name in ipairs(cnames) do
			local n = counters[name].n
			helpers.write_file(file, string.format("%s\t%s\t%s\n", name, tostring(n),
				reset_tick and string.format("%.3f", n / math.max(ticks, 1)) or "?"), true)
		end
	end
	dbg_print(string.format("profile of %d functions, %d counters (%s) written to script-output/%s", #names, #cnames, since, file), true, nil, player)
end

function profiling.reset()
	for _,e in pairs(entries) do
		e.total.reset()
		e.total.stop()
		e.calls = 0
		e.depth = 0
	end
	for _,c in pairs(counters) do
		c.n = 0
	end
	reset_tick = game.tick
end

-- set by control/tests.lua (debug only): runs the wave test in profile mode
---@type fun(player: LuaPlayer, args: string[])?
profiling.wave_command = nil

commands.add_command("vaults-profile", "[reset | wave [all] [key=value...]]\nwrite the function timings to script-output/vaults-profile.txt, reset: clear them, wave: profile a wave test run (needs const.PROFILE)", function(command)
	local player = command.player_index and game.get_player(command.player_index) or nil
	local args = {}
	for arg in string.gmatch(command.parameter or "", "%S+") do table.insert(args, arg) end
	if args[1] == "reset" then
		profiling.reset()
		dbg_print("profile timers reset", true, nil, player)
	elseif args[1] == "wave" then
		if not (player and profiling.wave_command) then
			dbg_print("wave needs the debug setting (tests) and a player", true, nil, player)
			return
		end
		table.remove(args, 1)
		profiling.wave_command(player, args)
	else
		profiling.write_report(player)
	end
end)

return profiling
