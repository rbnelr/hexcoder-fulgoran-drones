local const = require("const")
local myutil = require("lib.myutil")
--local common = require("control.common")
local spawning = require("control.spawning") -- spawning must not require this file (it reaches register_new_bot through the vault's BotMovement instance)
local movement = {}

--#region profiling

-- const.PROFILE only: local functions are wrapped at the end of the file (BotMovement methods by profiling.wrap_modules), sections time parts of functions, counters give the sizes behind the times
-- (the report lists counters as sums, divide by the calls of the matching timed line for averages)
local prof = const.PROFILE and require("control.profiling") or nil
local P_CLOSEST     = prof and prof.section("movement/pick_target: get_closest") --[[@as ProfileEntry]]
local C = prof and { ---@type table<string, ProfileCounter>
	capped         = prof.counter("movement/update_list: capped calls (more groups due than MAX_GROUPS_PER_TICK)"),
	group_updates  = prof.counter("movement/update_list: group updates"),
	bots           = prof.counter("movement/update_list: alive bots (per group update, after compaction)"),
	dead_groups    = prof.counter("movement/update_list: dead groups removed"),
	merged         = prof.counter("movement/update_list: groups merged into the previous one"),
	owner_writes   = prof.counter("movement/update_list: owner writes (bots of switched or merged groups)"),
	switches       = prof.counter("movement/update_group: target switches"),
	new_groups     = prof.counter("BotMovement:register_new_bot: new groups"),
	returning      = prof.counter("movement/check_and_start_returning: bots started returning"),
	descended      = prof.counter("movement/update_returning: bots descended"),
	remaining      = prof.counter("movement/pick_target: target_list entries (per pick)"),
	stale          = prof.counter("movement/pick_target: get_closest failed (invalid entry, list rebuilt)"),
	claimed        = prof.counter("movement/pick_target: claimed targets skipped"),
	pick_close     = prof.counter("movement/pick_target: -> closest target"),
	pick_list      = prof.counter("movement/pick_target: -> random target"),
	pick_follow    = prof.counter("movement/choose_next_target: -> follow destroyer"),
	pick_rejected  = prof.counter("movement/choose_next_target: -> waypoint (no target or all claimed)"),
} or nil

--#endregion

local DRAW_TARGET_LINES = false
local DRAW_WAYPOINTS = false

local MAX_GROUPS_PER_TICK = 4 -- per type

---@class BotMovement
---@field ["fulgoran-defender"] BotList
---@field ["fulgoran-distractor"] BotList
---@field ["fulgoran-destroyer"] BotList
---@field ["returning"] BotList
--- target unit_number -> group that claimed it (stale if the group's key differs)
---@field claims table<integer, BotGroupInfo>
--- invisible move targets, only exist while a wave is active
---@field waypoints LuaEntity[]
---@field inner_waypoints LuaEntity[]
---@field waypoints_pos MapPosition[]
---@field inner_waypoints_pos MapPosition[]

---@class BotList
---@field read_group integer
---@field last_written integer -- index of the last bot written in the current pass (the next group starts at the next stride)
---@field update_budget number
---@field count integer -- index of last bot in bots
---@field pass integer? -- completed passes over the list, time_to_live is checked every ttl_check_passes-th pass (not in the returning list)
---@field expiry table<integer, MapTick>? -- returning list only: tick each bot expires, same index as bots
--- list of bots grouped by group_size (array but with nil holes to pad to groups)
---@field bots table<integer, LuaEntity?>
--- per group (0-based group index, same as in bots)
---@field groups? table<integer, BotGroupInfo>

---@alias TargetKind "building"|"waypoint"|"follow"|"vault" -- follow: a destroyer, vault: fallback when nothing else is found

---@class BotGroupInfo
---@field target LuaEntity?
---@field kind TargetKind?
---@field size integer -- max bots in this group, rolled from group_sizes on creation
---@field key integer? -- claim key (unit_number) of the target, nil for waypoints, the vault and dead or merged groups

---@class BotTypeConfig
---@field group_size integer -- stride in bots, >= every entry of group_sizes
---@field group_sizes integer[] -- distribution of group sizes, rolled by random index
---@field group_sizes_count integer
---@field update_period integer -- in ticks
---@field ttl_check_passes integer -- passes between time_to_live checks, from TTL_CHECK_PERIOD
---@field strategy "attack"|"distract"
---@field switch number
---@field switch_wp number
---@field follow_spawn number? -- chance for a new group to follow the last spawned destroyer
---@field follow number? -- chance to pick a destroyer to follow when switching targets
---@field switch_follow number? -- switch chance per update while following a destroyer

---@type table<string, BotTypeConfig>
local CONFIG = {
	["fulgoran-defender"  ] = { group_size=5, group_sizes={ 1,1, 2,2,2,2, 3,3,3,3,3, 4,4, 5 }, group_sizes_count=0,
	                            update_period=35, strategy="attack", ttl_check_passes=0,
								switch=0.12, switch_wp=0.08, 
	                            follow_spawn=0.3, follow=0.1, switch_follow=0.02 },
	
	["fulgoran-distractor"] = { group_size=3, group_sizes={ 1, 2,2, 3,3 }, group_sizes_count=0,
	                            update_period=70, strategy="distract", ttl_check_passes=0,
								switch=0.80, switch_wp=0.80 },
	
	["fulgoran-destroyer" ] = { group_size=2, group_sizes={ 1,1,1,1,1,1, 2 }, group_sizes_count=0,
	                            update_period=50, strategy="attack", ttl_check_passes=0,
								switch=0.05, switch_wp=0.08 },
}
-- only check time_to_live every 2 seconds, to squeeze out a bit more performance (API calls are slow)
local TTL_CHECK_PERIOD = 120 -- in ticks, how often each bot's time_to_live is checked for returning (rounded to whole passes)

for _,config in pairs(CONFIG) do
	config.ttl_check_passes = math.max(1, math.floor(TTL_CHECK_PERIOD / config.update_period + 0.5))
	for _,size in ipairs(config.group_sizes) do
		assert(size >= 1 and size <= config.group_size)
		config.group_sizes_count = #config.group_sizes
	end
end

local RETURN_UPDATE_PERIOD = 6 -- in ticks

local cur_tick = 0 -- tick of the running BotMovement:update

---@class BotMovement
---@field shaft_center MapPosition -- vault shaft center (returning bots descend there), set with the waypoints
local BotMovement = {}
BotMovement.__index = BotMovement

movement.BotMovement = BotMovement

---@return BotMovement
function BotMovement.new()
	local self = setmetatable({
		waypoints={},
		inner_waypoints={},
		waypoints_pos={},
		inner_waypoints_pos={},
	}, BotMovement)
	self:reset_lists()
	return self
end

-- empty bot lists and claims, waypoints stay
function BotMovement:reset_lists()
	for type,_ in pairs(CONFIG) do
		---@type BotList
		self[type] = { read_group=0, last_written=0, update_budget=0, count=0, pass=0, bots={}, groups={} }
	end
	---@type BotList
	self["returning"] = { read_group=0, last_written=0, update_budget=0, count=0, bots={}, expiry={} }
	self.claims = {}
end

---@param list BotList
---@param f fun(bot:LuaEntity)
local function for_each_bot_in_list(list, f)
	local bots = list.bots
	for i=1,list.count do
		local bot = bots[i]
		if bot then
			f(bot)
		end
	end
end

---@param f fun(bot:LuaEntity)
function BotMovement:for_each_bot(f)
	for_each_bot_in_list(self["fulgoran-destroyer"], f)
	for_each_bot_in_list(self["fulgoran-distractor"], f)
	for_each_bot_in_list(self["fulgoran-defender"], f)
	for_each_bot_in_list(self["returning"], f)
end

-- any bot slots in use, dead bots count until their slot is visited (up to one update pass late)
---@return boolean
function BotMovement:bots_active()
	return self["fulgoran-destroyer"].count > 0
		or self["fulgoran-distractor"].count > 0
		or self["fulgoran-defender"].count > 0
		or self["returning"].count > 0
end

-- active bots only, queued and emerging ones: spawning.kill_emerging_bots
---@param drop_loot boolean?
function BotMovement:kill_all_bots(drop_loot)
	self:for_each_bot(function(e)
		if e.valid then
			if drop_loot then
				-- should drop loot
				e.die() -- force=neutral, cause=nothing
			else
				e.destroy()
			end
		end
	end)
	self:reset_lists()
end

--#region claims

-- one group per building or destroyer: claims[unit_number] = the group that last took it as target
-- the claim is stale once that group's key differs (it switched target, died or was merged)
-- waypoints and the vault fallback are not claimed (key nil)

---@param self BotMovement
---@param key integer -- unit_number
---@return boolean
local function is_claimed(self, key)
	local owner = self.claims[key]
	return owner ~= nil and owner.key == key
end

---@param self BotMovement
---@param info BotGroupInfo
---@param key integer? -- unit_number of the new target, nil: not claimable
local function claim(self, info, key)
	info.key = key
	if key then
		self.claims[key] = info
	end
end

--#endregion

--#region target search

-- first choice the closest target, else the closest of 3 random picks, both skip claimed targets
---@param self BotMovement
---@param vault Vault
---@param leader_pos MapPosition
---@param allow_closest boolean
---@return LuaEntity? target
---@return integer? key
local function pick_target(self, vault, leader_pos, allow_closest)
	local list = vault:get_target_list()
	if C then C.remaining.n = C.remaining.n + #list end
	
	if allow_closest then
		if prof then prof.start(P_CLOSEST) end
		local surface = vault.entity.surface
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
			if not is_claimed(self, key) then
				if C then C.pick_close.n = C.pick_close.n + 1 end
				return closest, key
			end
			if C then C.claimed.n = C.claimed.n + 1 end
		end
	end

	local n = #list
	if n == 0 then return nil end
	local best, best_key, best_d2
	for try=1,3 do
		local t = list[math.random(n)]
		local key = t.unit_number ---@cast key -nil
		if not is_claimed(self, key) then
			local p = t.position
			local dx, dy = p.x - leader_pos.x, p.y - leader_pos.y
			local d2 = dx*dx + dy*dy
			if not best_d2 or d2 < best_d2 then
				best, best_key, best_d2 = t, key, d2
			end
		elseif C then
			C.claimed.n = C.claimed.n + 1
		end
	end
	if best and C then C.pick_list.n = C.pick_list.n + 1 end
	return best, best_key
end

-- closest of 3 random waypoints
---@param leader_pos MapPosition
---@param waypoints LuaEntity[]
---@param waypoints_pos MapPosition[]
---@return LuaEntity? waypoint
local function pick_waypoint(leader_pos, waypoints, waypoints_pos)
	local n = #waypoints
	if n == 0 then return nil end

	local best, best_d2
	for try=1,3 do
		local i = math.random(n)
		local w = waypoints[i]
		local p = waypoints_pos[i]
		--if w.valid then -- This should never happen unless other mods mess around
			--local p = w.position
			local dx, dy = p.x - leader_pos.x, p.y - leader_pos.y
			local d2 = dx*dx + dy*dy
			if not best_d2 or d2 < best_d2 then
				best, best_d2 = w, d2
			end
		--end
	end
	return best
end

-- closest of 2 random unclaimed destroyers (slots can be nil during a compaction pass, or dead)
---@param self BotMovement
---@param leader_pos MapPosition
---@return LuaEntity? destroyer
---@return integer? key
local function pick_destroyer(self, leader_pos)
	local list = self["fulgoran-destroyer"]
	local n = list.count
	if n == 0 then return nil end

	local best, best_key, best_d2
	for try=1,2 do
		local d = list.bots[math.random(n)]
		if d and d.valid then
			local key = d.unit_number ---@cast key -nil
			if not is_claimed(self, key) then
				local p = d.position
				local dx, dy = p.x - leader_pos.x, p.y - leader_pos.y
				local d2 = dx*dx + dy*dy
				if not best_d2 or d2 < best_d2 then
					best, best_key, best_d2 = d, key, d2
				end
			end
		end
	end
	return best, best_key
end

-- choose bot target when it wants to switch: targets fall back to waypoints, waypoints to the vault itself
-- types with config.follow sometimes follow a destroyer instead
---@param self BotMovement
---@param vault Vault
---@param config BotTypeConfig
---@param leader_pos MapPosition
---@param allow_closest boolean
---@return LuaEntity target
---@return TargetKind kind
---@return integer? key -- claim key, nil for waypoints and the vault fallback
local function choose_next_target(self, vault, config, leader_pos, allow_closest)
	if config.follow and math.random() < config.follow then
		local destroyer, key = pick_destroyer(self, leader_pos)
		if destroyer then
			if C then C.pick_follow.n = C.pick_follow.n + 1 end
			return destroyer, "follow", key
		end
	end

	local waypoints, waypoints_pos
	if config.strategy == "attack" then
		waypoints, waypoints_pos = self.waypoints, self.waypoints_pos

		local target, key = pick_target(self, vault, leader_pos, allow_closest)
		if target then return target, "building", key end
		-- no target or all claimed: waypoint instead of swarming the remaining targets
		if C then C.pick_rejected.n = C.pick_rejected.n + 1 end
	else
		waypoints, waypoints_pos = self.inner_waypoints, self.inner_waypoints_pos
	end

	-- go to waypoint acts like a random patrol
	local waypoint = pick_waypoint(leader_pos, waypoints, waypoints_pos)
	if waypoint then return waypoint, "waypoint", nil end

	-- no waypoint found?
	--assert(vault.entity.valid)
	return vault.entity, "vault", nil
end

--#endregion

-- always switch from invalid or disabled targets and the vault fallback, else randomly, more likely close to the target
---@param config BotTypeConfig
---@param leader_pos MapPosition
---@param target LuaEntity? -- current target
---@param kind TargetKind?
---@return boolean should_switch
---@return boolean allow_closest -- don't check closest since current target still valid
local function should_switch_target(config, leader_pos, target, kind)
	if not (target ~= nil and target.valid) or kind == "vault" then
		return true, true
	end

	if kind == "follow" then
		return math.random() < config.switch_follow, false
	end

	local is_wp = kind == "waypoint"
	if not (is_wp or target.is_military_target) then
		return true, true
	end

	local chance = is_wp and config.switch_wp or config.switch
	chance = chance * math.max(1 - myutil.get_distance(leader_pos, target.position) / 20, 0.025)
	return math.random() < chance, false
end

---@param vault Vault
---@param bot LuaEntity
function BotMovement:register_new_bot(vault, bot)
	--form_new_group(vault.bot_movement, bot, CONFIG_CODE[bot.name])
	
	local bot_type = bot.name
	local config = CONFIG[bot_type]
	local list = self[bot_type]
	local groups = list.groups ---@cast groups -nil
	local group_size = config.group_size

	-- join the last group if it has not reached its size yet, else start a new group
	local count = list.count
	
	local group_idx = math.floor((count-1) / group_size) -- 0-based, -1 if empty
	local info = count > 0 and groups[group_idx] or nil
	local current_size = count - group_idx*group_size
	local new_group = not (info and current_size < info.size)
	if new_group then
		count = math.ceil(count / group_size) * group_size -- pad to the start of the next group
		group_idx = count / group_size

		info = { target=nil, kind=nil, size=config.group_sizes[math.random(config.group_sizes_count)] }
		groups[group_idx] = info
		if C then C.new_groups.n = C.new_groups.n + 1 end
	end
	---@cast info -nil

	count = count + 1
	list.count = count
	list.bots[count] = bot

	-- set target immediately
	local target = info.target
	if not (target and target.valid) then
		target = nil
		local key
		-- new groups sometimes escort the last spawned destroyer (emerged together)
		if new_group and config.follow_spawn and math.random() < config.follow_spawn then
			local destroyers = self["fulgoran-destroyer"]
			local destroyer = destroyers.bots[destroyers.count]
			if destroyer and destroyer.valid then
				key = destroyer.unit_number ---@cast key -nil
				if not is_claimed(self, key) then
					target = destroyer
					info.kind = "follow"
				end
			end
		end
		if not target then
			target, info.kind, key = choose_next_target(self, vault, config, bot.position, false)
		end
		info.target = target
		claim(self, info, key)
	end
	bot.combat_robot_owner = target
end

-- bots low on time_to_live fly back to the vault: appends the bot to the returning list, the caller drops it from its group
---@param self BotMovement
---@param vault Vault
---@param bot LuaEntity -- valid
---@return boolean started
local function check_and_start_returning(self, vault, bot)
	if not const.DRONES_TRY_TO_RETURN then return false end
	local ttl = bot.time_to_live
	if ttl >= const.RETURN_TIME then
		return false
	end
	local list = self["returning"]
	local count = list.count + 1
	list.count = count
	list.bots[count] = bot
	list.expiry[count] = cur_tick + ttl
	bot.combat_robot_owner = vault.entity
	if C then C.returning.n = C.returning.n + 1 end
	return true
end

-- returning bots already fly to the vault (owner set in check_and_start_returning), descend them once close enough to the shaft center
-- same budget and compaction as update_list, but every bot on its own and no target switching
---@param self BotMovement
---@param vault Vault
local function update_returning(self, vault)
	local list = self["returning"]
	local bots = list.bots
	local count = list.count

	if count == 0 then
		list.read_group = 0
		list.last_written = 0
		list.update_budget = 0
		return
	end

	local vault_center = self.shaft_center
	local expiry = list.expiry ---@cast expiry -nil

	local budget = list.update_budget + count / RETURN_UPDATE_PERIOD

	local read = list.read_group
	local write = list.last_written

	while budget >= 1 do
		read = read + 1
		local bot = bots[read]
		local expire_tick = expiry[read]
		bots[read] = nil
		expiry[read] = nil

		if bot and bot.valid then
			local dist = myutil.get_distance(bot.position, vault_center)
			local radius_fraction = dist / (const.VAULT_SHAFT_RADIUS*1.2) -- 0-1, or higher if outside

			local time_left = expire_tick - cur_tick
			local time_passed_fraction = 1 - time_left / const.RETURN_TIME -- 1: no time left, 0: all time remain

			-- bots get pushed away from each other, sometimes preventing them from moving towards vault
			-- TODO: could try overriding movement via set_movement()?

			-- try to get to center, but vary automatically via time, and accept futher out if out of time
			-- out of time = would expire before the next update
			if time_left <= RETURN_UPDATE_PERIOD + 1 or radius_fraction < time_passed_fraction then
				spawning.descend_bot(vault, bot)
				if C then C.descended.n = C.descended.n + 1 end
			else
				write = write + 1
				bots[write] = bot
				expiry[write] = expire_tick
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
	list.last_written = write
	list.update_budget = budget
	list.count = count
end

---@param self BotMovement
---@param vault Vault
---@param bots LuaEntity[]
---@param read_group integer
---@param write_group integer
---@param group_size integer
---@param check_ttl boolean -- move bots low on time_to_live to the returning list
---@return integer? first -- first alive bot after compaction or nil
---@return integer? last
local function compact_group(self, vault, bots, read_group, write_group, group_size, check_ttl)
	local r_base = read_group*group_size
	local w_base = write_group*group_size
	local w = w_base
	for r=r_base+1,r_base+group_size do
		local bot = bots[r]
		if bot ~= nil then
			bots[r] = nil
			if bot.valid and not (check_ttl and check_and_start_returning(self, vault, bot)) then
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

-- move the bots first..last (just compacted to write_group) into the previous written group if they fit within its size
---@param bots LuaEntity[]
---@param groups table<integer, BotGroupInfo>
---@param write_group integer
---@param group_size integer
---@param last_written integer -- last bot of the previous group
---@param first integer
---@param last integer
---@return integer? last_written -- new last bot of the previous group, nil if not merged
local function merge_into_previous(bots, groups, write_group, group_size, last_written, first, last)
	if write_group == 0 then
		return nil
	end
	local prev = groups[write_group-1]
	local prev_current_size = last_written - (write_group-1)*group_size
	if prev_current_size + (last - first + 1) > prev.size then
		return nil
	end
	local target = prev.target
	if not (target and target.valid) then
		return nil
	end

	for i=first,last do
		local bot = bots[i] ---@cast bot -nil
		bots[i] = nil
		last_written = last_written + 1
		bots[last_written] = bot
		bot.combat_robot_owner = target
	end
	return last_written
end

-- switch the group's target if needed (info.target, info.kind)
---@param self BotMovement
---@param vault Vault
---@param bots LuaEntity[]
---@param config BotTypeConfig
---@param info BotGroupInfo
---@param first integer
---@param last integer
local function update_group(self, vault, bots, config, info, first, last)
	local leader = bots[first] ---@cast leader -nil
	local leader_pos = leader.position

	local target = info.target
	local should_switch, allow_closest = should_switch_target(config, leader_pos, target, info.kind)
	if should_switch then
		local new_target, new_kind, new_key = choose_next_target(self, vault, config, leader_pos, allow_closest)
		info.kind = new_kind
		claim(self, info, new_key)

		if new_target ~= target then
			info.target = new_target
			if C then
				C.switches.n = C.switches.n + 1
				C.owner_writes.n = C.owner_writes.n + (last - first + 1)
			end

			for i=first,last do -- all alive bots
				bots[i].combat_robot_owner = new_target
			end
		end
	end
end

--
---@param self BotMovement
---@param vault Vault
---@param list BotList
---@param config BotTypeConfig
local function update_list(self, vault, list, config)
	local bots = list.bots
	local groups = list.groups ---@cast groups -nil

	local group_size = config.group_size
	local count = list.count
	local num_groups = math.ceil(count / group_size)
	
	if num_groups == 0 then
		list.read_group = 0
		list.last_written = 0
		list.update_budget = 0
		return
	end
	
	local budget = list.update_budget
	budget = budget + math.min(MAX_GROUPS_PER_TICK, num_groups / config.update_period)
	if C and num_groups / config.update_period > MAX_GROUPS_PER_TICK then C.capped.n = C.capped.n + 1 end
	
	local read_group = list.read_group
	local last_written = list.last_written
	local write_group = math.ceil(last_written / group_size)
	local check_ttl = list.pass % config.ttl_check_passes == 0
	
	while budget >= 1 do
		local first, last = compact_group(self, vault, bots, read_group, write_group, group_size, check_ttl)

		local info = groups[read_group]
		groups[read_group] = nil
		read_group = read_group + 1
		if C then C.group_updates.n = C.group_updates.n + 1 end

		if first then ---@cast last -nil
			if C then C.bots.n = C.bots.n + (last - first + 1) end
			local merged_last = merge_into_previous(bots, groups, write_group, group_size, last_written, first, last)
			if merged_last then
				if C then
					C.merged.n = C.merged.n + 1
					C.owner_writes.n = C.owner_writes.n + (last - first + 1)
				end
				last_written = merged_last
				info.key = nil -- releases its claim
			else
				update_group(self, vault, bots, config, info, first, last)
				
				groups[write_group] = info
				write_group = write_group + 1
				
				last_written = last
			end
		else
			if C then C.dead_groups.n = C.dead_groups.n + 1 end
			info.key = nil -- all bots dead or returning, releases its claim
		end
		
		budget = budget - 1
		
		if read_group * group_size >= count then -- this was the last group
			count = last_written
			
			read_group = 0
			write_group = 0
			last_written = 0
			list.pass = list.pass + 1
			check_ttl = list.pass % config.ttl_check_passes == 0
		end
	end
	
	list.read_group = read_group
	list.last_written = last_written
	list.update_budget = budget
	list.count = count
end

-- every list updates a share of its groups per tick, so each group is updated once per update_period
---@param vault Vault
---@param tick MapTick
function BotMovement:update(vault, tick)
	cur_tick = tick
	update_list(self, vault, self["fulgoran-destroyer"], CONFIG["fulgoran-destroyer"])
	update_list(self, vault, self["fulgoran-distractor"], CONFIG["fulgoran-distractor"])
	update_list(self, vault, self["fulgoran-defender"], CONFIG["fulgoran-defender"])
	update_returning(self, vault)

	if const.DEBUG then
		if DRAW_TARGET_LINES then
			self:draw_target_lines()
		end
		if DRAW_WAYPOINTS then
			self:draw_waypoints()
		end
	end
end

local DBG_COL = {
	["fulgoran-defender"] = {0,0,1}, ["fulgoran-distractor"] = {0,1,0}, ["fulgoran-destroyer"] = {1,0,0},
}

function BotMovement:draw_target_lines()
	self:for_each_bot(function(bot)
		if bot.valid then
			local owner = bot.combat_robot_owner
			if owner and owner.valid then
				rendering.draw_line{from=bot, to=owner,
					surface = bot.surface, width = 1, color = DBG_COL[bot.name], time_to_live=1}
			end
		end
	end)
end
function BotMovement:draw_waypoints()
	for _,w in pairs(self.waypoints) do
		if w.valid then
			rendering.draw_circle{surface=w.surface, target=w, radius=1.5, color={0,1,0}, time_to_live=1}
		end
	end
	for _,w in pairs(self.inner_waypoints) do
		if w.valid then
			rendering.draw_circle{surface=w.surface, target=w, radius=1, color={0,1,1}, time_to_live=1}
		end
	end
end

--#region waypoints

-- create random invisible waypoints to act as drone movement targets
-- because drones cannot be instructed to move to arbitrary positions
---@param vault_entity LuaEntity
function BotMovement:create_waypoints(vault_entity)
	self:delete_waypoints()
	
	local surface = vault_entity.surface
	local vault_pos = vault_entity.position
	self.shaft_center = { x = const.VAULT_SHAFT_CENTER.x + vault_pos.x, y = const.VAULT_SHAFT_CENTER.y + vault_pos.y }
	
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
		local waypoint = surface.create_entity{
			name=const.WAYPOINT,
			position = myutil.coords_to_circle(vault_pos, centerR, 0, a, r),
			preserve_ghosts_and_corpses = true, -- ??
		} ---@cast waypoint -nil
		waypoint.destructible = false
		
		table.insert(self.inner_waypoints, waypoint)
		table.insert(self.inner_waypoints_pos, waypoint.position)
	end
	-- waypoints just outside vault (shared for all drones)
	for i=1,inner_count do
		local a = (i + math.random())/inner_count
		local r = math.random()
		local waypoint = surface.create_entity{
			name=const.WAYPOINT,
			--position = myutil.random_in_circle_center_bias(vault_pos, innerR, minR),
			position = myutil.coords_to_circle(vault_pos, innerR, minR, a, r),
			preserve_ghosts_and_corpses = true, -- ??
		} ---@cast waypoint -nil
		waypoint.destructible = false
		
		table.insert(self.inner_waypoints, waypoint)
		table.insert(self.waypoints, waypoint)
		
		table.insert(self.inner_waypoints_pos, waypoint.position)
		table.insert(self.waypoints_pos, waypoint.position)
	end
	-- waypoints over defense area and not over vault
	for i=1,count do
		local waypoint = surface.create_entity{
			name=const.WAYPOINT,
			--position = myutil.random_in_circle(vault_pos, R, innerR),
			position = myutil.random_in_circle_center_bias(vault_pos, R, innerR),
			preserve_ghosts_and_corpses = true, -- ??
		} ---@cast waypoint -nil
		waypoint.destructible = false
		
		table.insert(self.waypoints, waypoint)
		table.insert(self.waypoints_pos, waypoint.position)
	end
end
function BotMovement:delete_waypoints()
	--if self.waypoints then -- never nil right now
		for _,e in pairs(self.waypoints) do
			e.destroy()
		end
		for _,e in pairs(self.inner_waypoints) do
			e.destroy() -- destroy already destroyed shared waypoints ok, make sure to destroy center ones
		end
		
		self.waypoints = {}
		self.inner_waypoints = {}
		self.waypoints_pos={}
		self.inner_waypoints_pos={}
	--end
end

--#endregion

-- after all definitions, the callers above see the wrappers through their upvalues
-- per group or target pick only: per bot helpers (check_and_start_returning, is_claimed, claim) would cost more in the wrapper than they do, see the counters instead
-- also left out, as they run several times per vault and tick and are cheap (update_list and update_returning mostly return early, BotMovement:update covers them):
-- update_list, update_returning, merge_into_previous, should_switch_target
-- BotMovement methods are wrapped by profiling.wrap_modules
if prof then
	compact_group          = prof.wrap("movement/compact_group", compact_group)
	update_group           = prof.wrap("movement/update_group", update_group)
	choose_next_target     = prof.wrap("movement/choose_next_target", choose_next_target)
	pick_target            = prof.wrap("movement/pick_target", pick_target)
	pick_waypoint          = prof.wrap("movement/pick_waypoint", pick_waypoint)
	pick_destroyer         = prof.wrap("movement/pick_destroyer", pick_destroyer)
end

return movement