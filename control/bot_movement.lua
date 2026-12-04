local const = require("const")
local myutil = require("lib.myutil")
--local common = require("control.common")
local spawning = require("control.spawning") -- spawning must not require this file (it hands new bots over via the register_new_bot callback)
local movement = {}

--#region profiling

-- const.PROFILE only: local functions are wrapped at the end of the file, sections time parts of functions, counters give the sizes behind the times
-- (the report lists counters as sums, divide by the calls of the matching timed line for averages)
local prof = const.PROFILE and require("control.profiling") or nil
local P_CLOSEST     = prof and prof.section("movement/pick_target: get_closest") --[[@as ProfileEntry]]
local P_SORT        = prof and prof.section("movement.update: sort + pop dead") --[[@as ProfileEntry]]
local C = prof and { ---@type table<string, ProfileCounter>
	groups         = prof.counter("movement.update: groups (per call)"),
	updates        = prof.counter("movement.update: group updates"),
	capped         = prof.counter("movement.update: capped (more groups due than MAX_GROUPS_PER_TICK)"),
	new_groups     = prof.counter("movement.update: group updates of new groups"),
	late           = prof.counter("movement.update: ticks late (per group update minus new groups)"),
	bots           = prof.counter("movement/update_group: bots (per update, before prune)"),
	remaining      = prof.counter("movement/pick_target: target_list entries (per pick)"),
	stale          = prof.counter("movement/pick_target: stale entries dropped (invalid or disabled)"),
	pick_close     = prof.counter("movement/choose_next_target: -> closest target"),
	pick_list      = prof.counter("movement/choose_next_target: -> random target"),
	pick_rejected  = prof.counter("movement/choose_next_target: -> waypoint (no target or all claimed)"),
	pick_break_off = prof.counter("movement/choose_next_target: -> waypoint (break off)"),
	join_calls     = prof.counter("movement/regroup: try_join_other_group calls"),
	joined         = prof.counter("movement/regroup: joined other group"),
	disband        = prof.counter("movement/regroup: disbands"),
} or nil

--#endregion

local DRAW_TARGET_LINES = true
local DRAW_WAYPOINTS = true

local MAX_GROUPS_PER_TICK = 5 -- per type

---@class BotMovement
---@field ["fulgoran-defender"] BotList
---@field ["fulgoran-distractor"] BotList
---@field ["fulgoran-destroyer"] BotList
---@field ["returning"] BotList

---@class BotList
---@field read_group integer
---@field write_group integer
---@field update_budget number
---@field count integer -- index of last bot in bots
--- list of bots grouped by group_size (array but with nil holes to pad to groups)
---@field bots table<integer, LuaEntity?>
--- list of targets per group
---@field targets? table<integer, LuaEntity?>

---@class BotTypeConfig
---@field group_size integer
---@field update_period integer -- in ticks
---@field strategy "attack"|"distract"
---@field switch number
---@field switch_wp number

--local BEHAVIOR = { ---@type table<string, BotGroupBehavior>
--	destroyer  = { strategy="attack",   period=120, var=20, switch=0.05, switch_wp=0.12, disband=0.02, disband_wp=0.05 },
--	distractor = { strategy="distract", period= 80, var=30, switch=0.30, switch_wp=0.30, disband=0.15, disband_wp=0.15 },
--	defender   = { strategy="attack",   period= 40, var=30, switch=0.10, switch_wp=0.15, disband=0.10, disband_wp=0.40 },
--}

---@type table<string, BotTypeConfig>
local CONFIG = {
	["fulgoran-defender"  ] = { group_size=5, update_period=25, strategy="attack"  , switch=0.20, switch_wp=0.15 },
	["fulgoran-distractor"] = { group_size=3, update_period=50, strategy="distract", switch=0.80, switch_wp=0.80 },
	["fulgoran-destroyer" ] = { group_size=1, update_period=40, strategy="attack"  , switch=0.05, switch_wp=0.12 },
}

local RETURN_UPDATE_PERIOD = 6 -- in ticks

---@class BotMovement
local BotMovement = {}
BotMovement.__index = BotMovement

movement.BotMovement = BotMovement

---@return BotMovement
function BotMovement.new()
	local tbl = {}
	for type,_ in pairs(CONFIG) do
		---@type BotList
		tbl[type] = { read_group=0, write_group=0, update_budget=0, count=0, bots={}, targets={} }
	end
	---@type BotList
	tbl["returning"] = { read_group=0, write_group=0, update_budget=0, count=0, bots={} }
	return setmetatable(tbl, BotMovement)
end

---@param list BotList
---@param f fun(bot:LuaEntity)
function movement._for_each_bot(list, f)
	for i=1,list.count do
		local bot = list.bots[i]
		if bot then
			f(bot)
		end
	end
end

---@param vault Vault
---@param f fun(bot:LuaEntity)
function movement.for_each_bot(vault, f)
	local bot_movement = vault.bot_movement
	movement._for_each_bot(bot_movement["fulgoran-destroyer"], f)
	movement._for_each_bot(bot_movement["fulgoran-distractor"], f)
	movement._for_each_bot(bot_movement["fulgoran-defender"], f)
	movement._for_each_bot(bot_movement["returning"], f)
end

-- active bots only, queued and emerging ones: spawning.kill_emerging_bots
---@param vault Vault
---@param drop_loot boolean?
function movement.kill_all_bots(vault, drop_loot)
	movement.for_each_bot(vault, function(e)
		if e.valid then
			if drop_loot then
				-- should drop loot
				e.die() -- force=neutral, cause=nothing
			else
				e.destroy()
			end
		end
	end)
	vault.bot_movement = BotMovement.new()
	--vault.claims = {}
end

--#region claims

-- vault.claims[key] = number of groups targeting it, so groups spread over the targets and waypoints
-- keys: targets by unit_number, waypoints (simple-entities, no unit_number) by -index into their list (WAYPOINT_KEY / INNER_WAYPOINT_KEY base)
-- (waypoint indices are reused when a new wave recreates the waypoints, so their counts can be off by the groups still on old ones, reset when the vault goes inactive)
-- set_target is the only place that changes it (plus resets in movement.kill_all_bots and Vault:end_wave), the vault entity fallback has no key

local CLAIM_ACCEPT = 0.5 -- chance to take a target per group already on it (0.5^n), ~2 groups per target
local WAYPOINT_KEY = 0
local INNER_WAYPOINT_KEY = -1000

---@param vault Vault
---@param group BotGroup
---@param target LuaEntity? -- valid or nil
---@param key integer? -- claim key of the target, nil: not counted
local function set_target(vault, group, target, key)
	local claims = vault.claims
	if not claims then -- vaults from saves before claims existed
		claims = {}
		vault.claims = claims
	end

	local old = group.target_un
	if old then
		local n = (claims[old] or 1) - 1
		claims[old] = n > 0 and n or nil
	end

	if key then
		claims[key] = (claims[key] or 0) + 1
	end
	group.target = target
	group.target_un = key
end

-- release the group's own claim (set_target(nil)) before choosing, or it counts itself
---@param vault Vault
---@param key integer
---@return boolean
local function claim_accepted(vault, key)
	local claims = vault.claims
	local n = claims and claims[key]
	return n == nil or math.random() < CLAIM_ACCEPT ^ n
end

--#endregion

--#region target search

-- first choice the closest target, else the closest of 3 random picks, both subject to claims (claim_accepted)
---@param vault Vault
---@param surface LuaSurface
---@param leader_pos MapPosition
---@param allow_closest boolean
---@return LuaEntity? target
---@return integer? key
local function pick_target(vault, surface, leader_pos, allow_closest)
	local list = vault:get_target_list()
	if C then C.remaining.n = C.remaining.n + #list end
	
	if allow_closest then
		if prof then prof.start(P_CLOSEST) end
		-- pcall: get_closest errors on invalid entities, then rebuild the list and retry once
		-- this does not seem to add any significant perf overhead, and even with all possible handlers, scripts can still delete entities so this could crash
		local ok, closest = pcall(surface.get_closest, leader_pos, list)
		if not ok then
			-- any entity in the target list is invalid, rebuild the entire list to ensure no invalid entries
			-- after this check no targets need to be checked for valid!
			if C then C.stale.n = C.stale.n + 1 end
			vault.target_list = nil
			list = vault:get_target_list()
			closest = surface.get_closest(leader_pos, list)
		end
		if prof then prof.stop(P_CLOSEST) end
		
		-- no targets are checked for valid or for is_military_target
		-- all are valid due to the pcall(get_closest) check
		-- all targets should be military if our code invalidates the target list correctly and no other mods mess with is_military_target
		-- in the worst case drones will fly at a disabled building (and still not actually shoot at it)

		if closest then
			local key = closest.unit_number ---@cast key -nil
			if claim_accepted(vault, key) then
				if C then C.pick_close.n = C.pick_close.n + 1 end
				return closest, key
			end
		end
	end

	local n = #list
	if n == 0 then return nil end
	local best, best_key, best_d2
	for try=1,3 do
		local t = list[math.random(n)]
		local key = t.unit_number ---@cast key -nil
		if claim_accepted(vault, key) then
			local p = t.position
			local dx, dy = p.x - leader_pos.x, p.y - leader_pos.y
			local d2 = dx*dx + dy*dy
			if not best_d2 or d2 < best_d2 then
				best, best_key, best_d2 = t, key, d2
			end
		end
	end
	if best and C then C.pick_list.n = C.pick_list.n + 1 end
	return best, best_key
end

-- closest of 3 random waypoints, subject to claims, if all are claimed the closest one anyway
---@param vault Vault
---@param leader_pos MapPosition
---@param waypoints LuaEntity[]
---@param waypoints_pos MapPosition[]
---@param key_base integer
---@return LuaEntity? waypoint
---@return integer? key
local function pick_waypoint(vault, leader_pos, waypoints, waypoints_pos, key_base)
	local n = #waypoints
	if n == 0 then return nil end

	local best, best_key, best_d2
	local any, any_key, any_d2 -- ignoring claims
	for try=1,3 do
		local i = math.random(n)
		local w = waypoints[i]
		local p = waypoints_pos[i]
		--if w.valid then -- This should never happen unless other mods mess around
			local key = key_base - i
			--local p = w.position
			local dx, dy = p.x - leader_pos.x, p.y - leader_pos.y
			local d2 = dx*dx + dy*dy
			if not any_d2 or d2 < any_d2 then
				any, any_key, any_d2 = w, key, d2
			end
			if claim_accepted(vault, key) and (not best_d2 or d2 < best_d2) then
				best, best_key, best_d2 = w, key, d2
			end
		--end
	end
	if best then return best, best_key end
	return any, any_key
end

-- choose bot target when it wants to switch: targets fall back to waypoints, waypoints to the vault itself
---@param strategy "attack"|"distract"
---@param leader_pos MapPosition
---@param vault Vault
---@param allow_closest boolean
---@return LuaEntity target
---@return integer? key -- claim key, nil for the vault fallback
local function choose_next_target(strategy, leader_pos, vault, allow_closest)
	local waypoints, waypoints_pos, key_base
	if strategy == "attack" then
		waypoints, waypoints_pos, key_base = vault.waypoints, vault.waypoints_pos, WAYPOINT_KEY
		
		local target, key = pick_target(vault, vault.entity.surface, leader_pos, allow_closest)
		if target then return target, key end
		-- no target or all claimed: waypoint instead of swarming the remaining targets
		if C then C.pick_rejected.n = C.pick_rejected.n + 1 end
	else
		waypoints, waypoints_pos, key_base = vault.inner_waypoints, vault.inner_waypoints_pos, INNER_WAYPOINT_KEY
	end

	-- go to waypoint acts like a random patrol
	local waypoint, key = pick_waypoint(vault, leader_pos, waypoints, waypoints_pos, key_base)
	if waypoint then return waypoint, key end

	-- no waypoint found?
	--assert(vault.entity.valid)
	return vault.entity, nil
end

--#endregion

-- always switch from disabled targets, else randomly, more likely close to the target
---@param config BotTypeConfig
---@param leader_pos MapPosition
---@param target LuaEntity? -- current target
---@return boolean should_switch
---@return boolean allow_closest -- don't check closest since current target still valid
local function should_switch_target(config, leader_pos, target)
	if not (target ~= nil and target.valid) then
		return true, true
	end
	
	local is_wp = target.name == const.WAYPOINT
	if not (is_wp or target.is_military_target) then
		return true, true
	end
	
	local chance = is_wp and config.switch_wp or config.switch
	chance = chance * math.max(1 - myutil.get_distance(leader_pos, target.position) / 20, 0.025)
	return math.random() < chance, false
end

---@param vault Vault
---@param bot LuaEntity
function movement.register_new_bot(vault, bot)
	--form_new_group(vault.bot_movement, bot, CONFIG_CODE[bot.name])
	
	local bot_type = bot.name
	local config = CONFIG[bot_type]
	local list = vault.bot_movement[bot_type]
	
	local count = list.count
	local group_idx = math.floor(count / config.group_size) -- 0-based
	count = count + 1
	list.count = count
	list.bots[count] = bot
	
	-- set target immediately
	local target = list.targets[group_idx]
	target = target and target.valid and target or choose_next_target(config.strategy, bot.position, vault, false)
	bot.combat_robot_owner = target
	list.targets[group_idx] = target
end

-- bots low on time_to_live fly back to the vault: appends the bot to the returning list, the caller drops it from its group
---@param vault Vault
---@param bot LuaEntity -- valid
---@return boolean started
local function check_and_start_returning(vault, bot)
	if not const.DRONES_TRY_TO_RETURN or bot.time_to_live >= const.RETURN_TIME then
		return false
	end
	local list = vault.bot_movement["returning"]
	local count = list.count + 1
	list.count = count
	list.bots[count] = bot
	bot.combat_robot_owner = vault.entity
	return true
end

-- returning bots already fly to the vault (owner set in check_and_start_returning), descend them once close enough to the shaft center
-- same budget and compaction as update_list, but every bot on its own and no target switching
---@param vault Vault
---@param list BotList
local function update_returning(vault, list)
	local bots = list.bots
	local count = list.count

	if count == 0 then
		list.read_group = 0
		list.write_group = 0
		list.update_budget = 0
		return
	end

	local vault_e = vault.entity
	local vault_center = { x = const.VAULT_SHAFT_CENTER.x + vault_e.position.x,
	                       y = const.VAULT_SHAFT_CENTER.y + vault_e.position.y }

	local budget = list.update_budget + count / RETURN_UPDATE_PERIOD

	local read = list.read_group
	local write = list.write_group

	while budget >= 1 do
		read = read + 1
		local bot = bots[read]
		bots[read] = nil

		if bot and bot.valid then
			local dist = myutil.get_distance(bot.position, vault_center)
			local radius_fraction = dist / (const.VAULT_SHAFT_RADIUS*1.2) -- 0-1, or higher if outside

			local time_left = bot.time_to_live
			local time_passed_fraction = 1 - time_left / const.RETURN_TIME -- 1: no time left, 0: all time remain

			-- bots get pushed away from each other, sometimes preventing them from moving towards vault
			-- TODO: could try overriding movement via set_movement()?

			-- try to get to center, but vary automatically via time, and accept futher out if out of time
			-- out of time = would expire before the next update
			if time_left <= RETURN_UPDATE_PERIOD + 1 or radius_fraction < time_passed_fraction then
				spawning.descend_bot(vault, bot)
			else
				write = write + 1
				bots[write] = bot
			end
		end

		budget = budget - 1

		if read >= count then -- this was the last bot
			count = write

			read = 0
			write = 0
		end
	end

	list.read_group = read
	list.write_group = write
	list.update_budget = budget
	list.count = count
end

---@param vault Vault
---@param bots LuaEntity[]
---@param read_group integer
---@param write_group integer
---@param group_size integer
---@return integer? first -- first alive bot after compaction or nil
---@return integer? last
local function compact_group(vault, bots, read_group, write_group, group_size)
	local r_base = read_group*group_size
	local w_base = write_group*group_size
	local w = w_base
	for r=r_base+1,r_base+group_size do
		local bot = bots[r]
		if bot ~= nil then
			bots[r] = nil
			if bot.valid and not check_and_start_returning(vault, bot) then
				w = w + 1
				bots[w] = bot
			end
		else
			break
		end
	end
	
	local any_alive = w ~= w_base
	if any_alive then
		return w_base+1, w
	end
end

---@param bots LuaEntity[]
---@param write_group integer
---@param group_size integer
---@return integer last_written -- = new count
local function find_last_written(bots, write_group, group_size)
	if write_group == 0 then
		return 0
	end
	
	local base = (write_group-1)*group_size
	for i = base+1, base+group_size do
		if bots[i] == nil then
			return i-1
		end
	end
	return base+group_size
end

---@param bots LuaEntity[]
---@param config BotTypeConfig
---@param vault Vault
---@param target LuaEntity?
---@param first integer
---@param last integer
---@return LuaEntity? new_target
local function update_group(bots, config, vault, target, first, last)
	local leader = bots[first] ---@cast leader -nil
	local leader_pos = leader.position
	
	local should_switch, allow_closest = should_switch_target(config, leader_pos, target)
	if should_switch then
		local new_target = choose_next_target(config.strategy, leader_pos, vault, allow_closest)
		
		if new_target ~= target then
			target = new_target
			
			for i=first,last do -- all alive bots
				bots[i].combat_robot_owner = new_target
			end
		end
	end
	
	return target
end

--
---@param vault Vault
---@param list BotList
---@param config BotTypeConfig
local function update_list(vault, list, config)
	local bots = list.bots
	local targets = list.targets ---@cast targets -nil
	
	local group_size = config.group_size
	local count = list.count
	local num_groups = math.ceil(count / group_size)
	
	if num_groups == 0 then
		list.read_group = 0
		list.write_group = 0
		list.update_budget = 0
		return
	end
	
	local budget = list.update_budget
	budget = budget + math.min(MAX_GROUPS_PER_TICK, num_groups / config.update_period)
	
	local read_group = list.read_group
	local write_group = list.write_group
	
	while budget >= 1 do
		local first, last = compact_group(vault, bots, read_group, write_group, group_size)
		
		local target = targets[read_group]
		targets[read_group] = nil
		
		if first then ---@cast last -nil
			target = update_group(bots, config, vault, target, first, last)
			targets[write_group] = target
			
			write_group = write_group + 1
		end
		
		budget = budget - 1
		
		read_group = read_group + 1
		
		if read_group * group_size >= count then -- this was the last group
			count = find_last_written(bots, write_group, group_size)
			
			read_group = 0
			write_group = 0
		end
	end
	
	list.read_group = read_group
	list.write_group = write_group
	list.update_budget = budget
	list.count = count
end

-- scheduler: groups sorted by next_tick, update the due ones at the front, then resort
---@param vault Vault
---@param cur_tick MapTick
function movement.update(vault, cur_tick)
	local bot_movement = vault.bot_movement
	
	update_list(vault, bot_movement["fulgoran-destroyer"], CONFIG["fulgoran-destroyer"])
	update_list(vault, bot_movement["fulgoran-distractor"], CONFIG["fulgoran-distractor"])
	update_list(vault, bot_movement["fulgoran-defender"], CONFIG["fulgoran-defender"])
	update_returning(vault, bot_movement["returning"])

	if const.DEBUG then
		if DRAW_TARGET_LINES then
			movement.draw_target_lines(vault)
		end
		if DRAW_WAYPOINTS then
			movement.draw_waypoints(vault)
		end
	end
end

local DBG_COL = {
	["fulgoran-defender"] = {0,0,1}, ["fulgoran-distractor"] = {0,1,0}, ["fulgoran-destroyer"] = {1,0,0},
}

---@param vault Vault
function movement.draw_target_lines(vault)
	movement.for_each_bot(vault, function(bot)
		if bot.valid then
			local owner = bot.combat_robot_owner
			if owner and owner.valid then
				rendering.draw_line{from=bot, to=owner,
					surface = bot.surface, width = 1, color = DBG_COL[bot.name], time_to_live=1}
			end
		end
	end)
end
---@param vault Vault
function movement.draw_waypoints(vault)
	for _,w in pairs(vault.waypoints) do
		if w.valid then
			rendering.draw_circle{surface=w.surface, target=w, radius=1.5, color={0,1,0}, time_to_live=1}
		end
	end
	for _,w in pairs(vault.inner_waypoints) do
		if w.valid then
			rendering.draw_circle{surface=w.surface, target=w, radius=1, color={0,1,1}, time_to_live=1}
		end
	end
end

--#region waypoints

-- create random invisible waypoints to act as drone movement targets
-- because drones cannot be instructed to move to arbitrary positions
---@param vault Vault
function movement.create_waypoints(vault)
	movement.delete_waypoints(vault)
	
	local center_count = 2
	local inner_count = 14
	local count = 36
	local centerR = 2
	local minR   = const.VAULT_SHAFT_RADIUS
	local innerR = const.VAULT_SHAFT_RADIUS + 5
	local R      = const.VAULT_DEFENSE_RADIUS*0.8
	
	-- create waypoints for distractors on and around vault
	-- create waypoints for the other drones around vault and far from it
	
	-- waypoints on vault shaft
	for i=1,center_count do
		local a = (i + math.random()*0.5)/center_count
		local r = math.random()
		local waypoint = vault.entity.surface.create_entity{
			name=const.WAYPOINT,
			position = myutil.coords_to_circle(vault.entity.position, centerR, 0, a, r),
			preserve_ghosts_and_corpses = true, -- ??
		} ---@cast waypoint -nil
		waypoint.destructible = false
		
		table.insert(vault.inner_waypoints, waypoint)
		table.insert(vault.inner_waypoints_pos, waypoint.position)
	end
	-- waypoints just outside vault (shared for all drones)
	for i=1,inner_count do
		local a = (i + math.random())/inner_count
		local r = math.random()
		local waypoint = vault.entity.surface.create_entity{
			name=const.WAYPOINT,
			--position = myutil.random_in_circle_center_bias(vault.entity.position, innerR, minR),
			position = myutil.coords_to_circle(vault.entity.position, innerR, minR, a, r),
			preserve_ghosts_and_corpses = true, -- ??
		} ---@cast waypoint -nil
		waypoint.destructible = false
		
		table.insert(vault.inner_waypoints, waypoint)
		table.insert(vault.waypoints, waypoint)
		
		table.insert(vault.inner_waypoints_pos, waypoint.position)
		table.insert(vault.waypoints_pos, waypoint.position)
	end
	-- waypoints over defense area and not over vault
	for i=1,count do
		local waypoint = vault.entity.surface.create_entity{
			name=const.WAYPOINT,
			--position = myutil.random_in_circle(vault.entity.position, R, innerR),
			position = myutil.random_in_circle_center_bias(vault.entity.position, R, innerR),
			preserve_ghosts_and_corpses = true, -- ??
		} ---@cast waypoint -nil
		waypoint.destructible = false
		
		table.insert(vault.waypoints, waypoint)
		table.insert(vault.waypoints_pos, waypoint.position)
	end
end
---@param vault Vault
function movement.delete_waypoints(vault)
	--if vault.waypoints then -- never nil right now
		for _,e in pairs(vault.waypoints) do
			e.destroy()
		end
		for _,e in pairs(vault.inner_waypoints) do
			e.destroy() -- destroy already destroyed shared waypoints ok, make sure to destroy center ones
		end
		
		vault.waypoints = {}
		vault.inner_waypoints = {}
		vault.waypoints_pos={}
		vault.inner_waypoints_pos={}
	--end
end

--#endregion

-- after all definitions, the callers above see the wrappers through their upvalues
-- per group or per target pick only: per bot helpers (try_join_other_group, add_member, owner_for) would cost more in the wrapper than they do, see the counters instead
if prof then
	update_group           = prof.wrap("movement/update_group", update_group)
	update_returning       = prof.wrap("movement/update_returning", update_returning)
	prune_members          = prof.wrap("movement/prune_members", prune_members)
	regroup                = prof.wrap("movement/regroup", regroup)
	should_switch          = prof.wrap("movement/should_switch", should_switch)
	choose_next_target     = prof.wrap("movement/choose_next_target", choose_next_target)
	pick_target            = prof.wrap("movement/pick_target", pick_target)
	pick_waypoint          = prof.wrap("movement/pick_waypoint", pick_waypoint)
	apply_owners           = prof.wrap("movement/apply_owners", apply_owners)
	set_target             = prof.wrap("movement/set_target", set_target)
end

return movement