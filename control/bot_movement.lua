local const = require("const")
local myutil = require("lib.myutil")
local spawning = require("control.spawning") -- spawning must not require this file (it hands new bots over via the register_new_bot callback)
local movement = {}

local MAX_GROUPS_PER_TICK = 3

local DRAW_TARGET_LINES = false
local DRAW_WAYPOINTS = false

---@alias BotMovementData BotGroup[]
-- TODO:
---@alias BotTargetLookup table<unit_number, { expire_tick:MapTick, targetted_count:integer }>

---@class BotGroup
---@field [integer] LuaEntity -- bots, sparse: at code + j per type (see group membership), returning groups: plain array
---@field next_tick MapTick -- tick the group is updated next
---@field config integer -- RETURNING_CONFIG for returning groups (bots fly to the vault and descend, never joined by others)
---@field target LuaEntity? -- target the group is moving to
---@field target_un integer? -- target's unit_number while it counts in vault.claims (nil for waypoints), only set_target changes it

-- config codes:
-- #destroyer, #distractor, #defenders
-- for example 203 is 3 defenders + 2 destroyers

local CONFIG_CODE = {
	["fulgoran-defender"]   = 001,
	["fulgoran-distractor"] = 010,
	["fulgoran-destroyer"]  = 100,
}
local DEFENDER   = CONFIG_CODE["fulgoran-defender"]
local DISTRACTOR = CONFIG_CODE["fulgoran-distractor"]
local DESTROYER  = CONFIG_CODE["fulgoran-destroyer"]
local CODES = { DESTROYER, DISTRACTOR, DEFENDER } -- destroyers first, so the leader slot is settled before its followers

local CONFIG_VALUE = {
	-- lone bot group
	[001] = 0,
	[010] = 0,
	[100] = 0,
	-- only defenders
	[002] =  1, -- +1
	[003] =  3, -- +2
	[004] =  6, -- +3
	--[005] = 10, -- +4
	-- only distractors
	[020] = 1,
	[030] = 3,
	-- only destroyers
	[200] = 10, -- +10
	
	-- defenders+destroyers
	[101] = 2, -- +2
	[102] = 5, -- +3
	[103] = 9, -- +4
	--[104] = 14, -- +5
	
	[201] = 12,
	[202] = 15,
	--[203] = 19,
}

---@class BotGroupBehavior
---@field strategy "attack"|"distract"
---@field period integer -- ticks between group updates
---@field var integer -- plus random 1..var ticks
---@field switch number -- chance per update to switch target (scaled by distance to it, see should_switch)
---@field switch_wp number -- same while flying to a waypoint
---@field disband number -- chance per update to disband into lone bots (break off)
---@field disband_wp number -- same while flying to a waypoint

local BEHAVIOR = { ---@type table<string, BotGroupBehavior>
	destroyer  = { strategy="attack",   period=120, var=20, switch=0.05, switch_wp=0.12, disband=0.02, disband_wp=0.05 },
	distractor = { strategy="distract", period= 80, var=30, switch=0.30, switch_wp=0.30, disband=0.15, disband_wp=0.15 },
	defender   = { strategy="attack",   period= 40, var=30, switch=0.10, switch_wp=0.15, disband=0.10, disband_wp=0.40 },
}

-- returning groups update more often than the others, see update_returning_group
local RETURNING_CONFIG = -1 -- no CONFIG_VALUE entry, so no bot can join
local RETURN_PERIOD = 6
local RETURN_VAR = 1

-- groups with a destroyer act as destroyer groups, distractors never mix with other types
---@param config integer
---@return BotGroupBehavior
local function behavior_of(config)
	if     config >= 100 then return BEHAVIOR.destroyer
	elseif config >= 010 then return BEHAVIOR.distractor
	else                      return BEHAVIOR.defender
	end
end

--#region group membership

-- members of a type are stored at group[code + j], j = 0..count-1, count = that type's config digit:
-- defenders at 1..9, distractors at 10..18, destroyers at 100..108, so the type is known from the slot (no name reads)
-- and the leader is group[DESTROYER]
-- config always counts the stored members (including ones that died since the last prune)
-- groups are sparse: no #, ipairs or table.insert on them, only add_member / remove_member change members and config
-- (returning groups are a plain array with RETURNING_CONFIG, see form_returning_group)

---@param config integer
---@param code integer
---@return integer count -- members of that type
local function type_count(config, code)
	return math.floor(config / code) % 10
end

---@param group BotGroup
---@param bot LuaEntity
---@param code integer -- CONFIG_CODE of the bot
local function add_member(group, bot, code)
	local config = group.config
	group[code + type_count(config, code)] = bot
	group.config = config + code
end

-- moves the type's last member into the slot, so loop over a type backwards (the moved member was already visited)
---@param group BotGroup
---@param code integer
---@param j integer -- slot offset within the type
local function remove_member(group, code, j)
	local config = group.config
	local last = code + type_count(config, code) - 1
	group[code + j] = group[last]
	group[last] = nil
	group.config = config - code
end

---@param groups BotMovementData
---@param bot LuaEntity
---@param code integer -- CONFIG_CODE of the bot
---@return BotGroup group
local function form_new_group(groups, bot, code)
	local group = { ---@type BotGroup
		next_tick = 0,
		config = 0,
		target = nil, -- TODO:
	}
	add_member(group, bot, code)
	table.insert(groups, group)
	return group
end

--#region claims

-- vault.claims[unit_number] = number of groups targeting it, so groups spread over the targets
-- set_target is the only place that changes it (plus movement.kill_all_bots resetting it), waypoints and the vault have no unit_number and aren't counted

local CLAIM_ACCEPT = 0.5 -- chance to take a target per group already on it (0.5^n), ~2 groups per target

---@param vault Vault
---@param group BotGroup
---@param target LuaEntity? -- valid or nil
local function set_target(vault, group, target)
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

	local un = target and target.unit_number
	if un then
		claims[un] = (claims[un] or 0) + 1
	end
	group.target = target
	group.target_un = un
end

-- release the group's own claim (set_target(nil)) before choosing, or it counts itself
---@param vault Vault
---@param target LuaEntity
---@return boolean
local function claim_accepted(vault, target)
	local claims = vault.claims
	local n = claims and claims[target.unit_number]
	return n == nil or math.random() < CLAIM_ACCEPT ^ n
end

--#endregion

-- dead groups sort to the end (next_tick = huge) and are popped there in movement.update
---@param vault Vault
---@param group BotGroup
local function kill_group(vault, group)
	group.next_tick = math.huge
	set_target(vault, group, nil)
end

---@param group BotGroup
---@return boolean
local function is_dead(group)
	return group.next_tick == math.huge
end

-- created on demand by prune_members, one per pruned group (small groups, no per-vault lookup needed)
---@param vault Vault
---@param cur_tick MapTick
---@return BotGroup group
local function form_returning_group(vault, cur_tick)
	local group = { ---@type BotGroup
		next_tick = cur_tick + math.random(RETURN_PERIOD),
		config = RETURNING_CONFIG,
		target = nil,
	}
	table.insert(vault.bot_movement, group)
	return group
end

-- drop invalid bots, bots low on time_to_live move to a returning group and fly to the vault
---@param vault Vault
---@param group BotGroup
---@param cur_tick MapTick
---@return boolean leader_changed
local function prune_members(vault, group, cur_tick)
	local returning
	local leader_changed = false
	for t=1,#CODES do
		local code = CODES[t]
		for j=type_count(group.config, code)-1, 0, -1 do
			local bot = group[code + j]
			if not bot.valid then
				remove_member(group, code, j)
				leader_changed = leader_changed or (code == DESTROYER and j == 0)
			elseif const.DRONES_TRY_TO_RETURN and bot.time_to_live < const.RETURN_TIME then
				returning = returning or form_returning_group(vault, cur_tick)
				table.insert(returning, bot) -- not add_member: returning groups are a plain array
				bot.combat_robot_owner = vault.entity
				remove_member(group, code, j)
				leader_changed = leader_changed or (code == DESTROYER and j == 0)
			end
		end
	end
	return leader_changed
end

--#endregion

-- choose bot target when it wants to switch
-- TODO: track how many bots are targeting which target and bias against it, so attacks are more spread out
---@param strategy "attack"|"distract"
---@param bot LuaEntity
---@param vault Vault
---@return LuaEntity
local function choose_next_target(strategy, bot, vault)
	local R = const.VAULT_DEFENSE_RADIUS
	
	-- break off = got to waypoint
	local break_off = math.random() < 0.08
	local rnd = math.random()
	
	local waypoints
	if strategy == "distract" then
		waypoints = vault.inner_waypoints
		break_off = true
	else
		waypoints = vault.waypoints
	end
	
	if not break_off then
		-- to consider: LuaSurface.find_nearest_enemy
		-- to consider: LuaSurface.get_closest
		
		-- check for close targets (TODO: may be the main cost of this code?)
		local close = vault.entity.surface.find_entities_filtered{position=bot.position, radius=const.RETARGET_DIST,
			type = const.TARGETS, is_military_target=true}
		-- up to 3 random picks, targets other groups already have are skipped by chance (claim_accepted)
		local close_count = #close
		if close_count > 0 then
			for try=1,3 do
				local targ = close[math.random(close_count)]
				if claim_accepted(vault, targ) then return targ end
			end
		end
		--local count = #close
		--if count > 0 then
		--	for i=1,3 do
		--		local idx = math.floor(rnd * (count-0.001))+1
		--		local targ = close[idx]
		--		-- TODO: distance check is not actually needed since radius is already circular?
		--		-- technically it's circle-touches-bounding-box vs distance to center, but we don't care about that...
		--		-- and if this can't fail this weird retry loop is not even needed!
		--		if common.check_distance(targ.position, vault.entity.position, R) then
		--			return targ
		--		end
		--		rnd = math.random() -- new random to pick other target
		--	end
		--end
		
		-- no close target found, pick random target
		-- reuse rnd
		
		-- TODO: avoid building temp list by keeping it around?
		-- how to cull dead or disabled targets from vault.targets?
		-- lazily swap with last?
		-- like: pick random, check if valid, if not swap with last and pick that?
		local list = {}
		for _,targ in pairs(vault.targets_remaining) do
			if targ and targ.valid and targ.is_military_target then
				table.insert(list, targ)
			end
		end
		local count = #list
		if count > 0 then
			for try=1,3 do
				local targ = list[math.random(count)]
				if claim_accepted(vault, targ) then return targ end
			end
		end
		-- all rejected: waypoint instead of swarming the remaining targets
	end
	-- reuse rnd
	
	-- no actual target found or wanting to break off, go to waypoint
	-- go to waypoint acts like a random patrol
	local count = #waypoints
	local idx = math.floor(rnd * (count-0.001))+1
	local targ = waypoints[idx]
	if targ and targ.valid then return targ end

	-- no waypoint found?
	--assert(vault.entity.valid)
	return vault.entity
end

-- returning bots already fly to the vault (owner set in prune_members), descend them once close enough to the shaft center
---@param vault Vault
---@param group BotGroup
---@param cur_tick MapTick
local function update_returning_group(vault, group, cur_tick)
	local vault_e = vault.entity
	local vault_center = { x = const.VAULT_SHAFT_CENTER.x + vault_e.position.x,
	                       y = const.VAULT_SHAFT_CENTER.y + vault_e.position.y }

	local count = 0
	for i=1,#group do
		local bot = group[i]
		local keep = false
		if bot.valid then
			local dist = myutil.get_distance(bot.position, vault_center)
			local radius_fraction = dist / (const.VAULT_SHAFT_RADIUS*1.2) -- 0-1, or higher if outside

			local time_left = bot.time_to_live
			local time_passed_fraction = 1 - time_left / const.RETURN_TIME -- 1: no time left, 0: all time remain

			-- bots get pushed away from each other, sometimes preventing them from moving towards vault
			-- TODO: could try overriding movement via set_movement()?

			-- try to get to center, but vary automatically via time, and accept futher out if out of time
			-- out of time = would expire before the next update
			if time_left <= RETURN_PERIOD + RETURN_VAR or radius_fraction < time_passed_fraction then
				spawning.descend_bot(vault, bot)
			else
				keep = true
			end
		end

		if keep then
			count = count + 1
			if i ~= count then
				group[count] = group[i]
				group[i] = nil
			end
		else
			group[i] = nil
		end
	end

	if group[1] == nil then
		kill_group(vault, group)
		return
	end
	group.next_tick = cur_tick + RETURN_PERIOD + math.random(RETURN_VAR)
end

--#region group update phases

-- bots of another type than the leader (destroyer) follow it, the others fly to the target
---@param group BotGroup
---@param code integer -- CONFIG_CODE of the bot
---@param target LuaEntity?
---@return LuaEntity?
local function owner_for(group, code, target)
	return (code ~= DESTROYER and group[DESTROYER]) or target
end

-- try up to 3 random groups, join the first where the sum of both groups' CONFIG_VALUE increases
-- (only increases, so bots can't move back and forth)
---@param groups BotMovementData
---@param groups_count integer
---@param group BotGroup -- current group of the bot
---@param config integer -- current group's config for scoring (0 when disbanding)
---@param bot LuaEntity
---@param code integer -- CONFIG_CODE of the bot
---@return boolean joined
local function try_join_other_group(groups, groups_count, group, config, bot, code)
	local valA_before = CONFIG_VALUE[config] or 0
	local valA_after = CONFIG_VALUE[config - code] or 0

	for try=1,math.min(groups_count, 3) do
		local groupB = groups[math.random(groups_count)]
		local configB = groupB.config
		-- configB > 0 skips dead (0) and returning (RETURNING_CONFIG) groups
		local valB_after = groupB ~= group and configB > 0 and CONFIG_VALUE[configB + code] or nil
		if valB_after then
			local valB_before = CONFIG_VALUE[configB] or 0
			local before = valA_before + valB_before
			local after = valA_after + valB_after
			if after > before then
				add_member(groupB, bot, code)
				-- groupB's leader or target can have died (or its waypoint got replaced) since its last update,
				-- then no owner (like groupB's own bots) until groupB's next update (invalid target -> retarget, dead leader -> leader_changed)
				local owner = owner_for(groupB, code, groupB.target)
				bot.combat_robot_owner = owner and owner.valid and owner or nil
				return true
			end
		end
	end
	return false
end

-- bots leave for better groups, or the whole group disbands into lone bots (break off)
---@param vault Vault
---@param group BotGroup
---@param b BotGroupBehavior
---@param is_wp boolean
---@return boolean leader_changed
local function regroup(vault, group, b, is_wp)
	local groups = vault.bot_movement
	local groups_count = #groups
	local disband = math.random() < (is_wp and b.disband_wp or b.disband)

	local leader_changed = false
	for t=1,#CODES do
		local code = CODES[t]
		for j=type_count(group.config, code)-1, 0, -1 do
			local bot = group[code + j]
			if try_join_other_group(groups, groups_count, group, disband and 0 or group.config, bot, code) then
				remove_member(group, code, j)
				leader_changed = leader_changed or (code == DESTROYER and j == 0)
			elseif disband then
				remove_member(group, code, j)
				form_new_group(groups, bot, code)
				groups_count = groups_count + 1
			end
		end
	end
	return leader_changed
end

---@param group BotGroup
---@return LuaEntity? target -- nil if gone
---@return boolean is_wp
local function current_target(group)
	local target = group.target
	if target and target.valid then
		return target, target.name == const.WAYPOINT
	end
	return nil, false
end

-- always switch from disabled targets, else randomly, more likely close to the target
---@param b BotGroupBehavior
---@param center_bot LuaEntity
---@param target LuaEntity
---@param is_wp boolean
---@return boolean
local function should_switch(b, center_bot, target, is_wp)
	if not (is_wp or target.is_military_target) then
		return true
	end
	local chance = is_wp and b.switch_wp or b.switch
	chance = chance * math.max(1 - myutil.get_distance(center_bot.position, target.position) / 24, 0.03)
	return math.random() < chance
end

---@param group BotGroup
---@param target LuaEntity
local function apply_owners(group, target)
	for t=1,#CODES do
		local code = CODES[t]
		local owner = owner_for(group, code, target)
		for j=0, type_count(group.config, code)-1 do
			group[code + j].combat_robot_owner = owner
		end
	end
end

---@param vault Vault
---@param group BotGroup
---@param cur_tick MapTick
local function update_group(vault, group, cur_tick)
	if group.config == RETURNING_CONFIG then
		update_returning_group(vault, group, cur_tick)
		return
	end

	local leader_changed = prune_members(vault, group, cur_tick)
	if group.config == 0 then
		kill_group(vault, group)
		return
	end

	local b = behavior_of(group.config)
	local target, is_wp = current_target(group)

	if regroup(vault, group, b, is_wp) then
		leader_changed = true
	end
	if group.config == 0 then
		kill_group(vault, group)
		return
	end

	-- leader, else the first member of any type
	local center_bot = group[DESTROYER] or group[DISTRACTOR] or group[DEFENDER]
	if target and should_switch(b, center_bot, target, is_wp) then
		target = nil
	end
	if target == nil then
		set_target(vault, group, nil) -- release the own claim first, see claim_accepted
		target = choose_next_target(b.strategy, center_bot, vault)
		apply_owners(group, target)
		set_target(vault, group, target)
	elseif leader_changed then
		-- the leader left (died, returning, joined another group), followers would still follow it
		apply_owners(group, target)
	end

	group.next_tick = cur_tick + b.period + math.random(b.var)
end

--#endregion

-- all bots of the vault (all waves, returning ones too), can include invalid ones until their group's next prune
-- not for hot paths (callback per bot)
---@param vault Vault
---@param func fun(bot:LuaEntity)
function movement.for_each_bot(vault, func)
	local groups = vault.bot_movement
	for g=1,#groups do
		local group = groups[g]
		local config = group.config
		if config == RETURNING_CONFIG then
			for i=1,#group do
				func(group[i])
			end
		else
			for t=1,#CODES do
				local code = CODES[t]
				for j=0, type_count(config, code)-1 do
					func(group[code + j])
				end
			end
		end
	end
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
	vault.bot_movement = {}
	vault.claims = {}
end

---@param vault Vault
---@param bot LuaEntity
function movement.register_new_bot(vault, bot)
	form_new_group(vault.bot_movement, bot, CONFIG_CODE[bot.name])
end

local DBG_COL = {
	["fulgoran-defender"] = {0,0,1}, ["fulgoran-distractor"] = {0,1,0}, ["fulgoran-destroyer"] = {1,0,0},
}

---@param vault Vault
local function draw_target_lines(vault)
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

---@param l BotGroup
---@param r BotGroup
local function group_tick_comp(l, r)
	return l.next_tick < r.next_tick
end

-- scheduler: groups sorted by next_tick, update the due ones at the front, then resort
---@param vault Vault
---@param cur_tick MapTick
function movement.update(vault, cur_tick)
	local groups = vault.bot_movement

	local any_changed = false
	for i=1,MAX_GROUPS_PER_TICK do
		local group = groups[i]
		if group == nil or cur_tick < group.next_tick then
			break
		end

		update_group(vault, group, cur_tick)

		any_changed = true
	end

	if any_changed then
		table.sort(groups, group_tick_comp)

		local groups_count = #groups
		while groups_count > 0 and is_dead(groups[groups_count]) do
			groups[groups_count] = nil
			groups_count = groups_count - 1
		end
	end

	if const.DEBUG then
		if DRAW_TARGET_LINES then
			draw_target_lines(vault)
		end
		if DRAW_WAYPOINTS then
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
		}
		waypoint.destructible = false
		
		table.insert(vault.inner_waypoints, waypoint)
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
		}
		waypoint.destructible = false
		
		table.insert(vault.inner_waypoints, waypoint)
		table.insert(vault.waypoints, waypoint)
	end
	-- waypoints over defense area and not over vault
	for i=1,count do
		local waypoint = vault.entity.surface.create_entity{
			name=const.WAYPOINT,
			--position = myutil.random_in_circle(vault.entity.position, R, innerR),
			position = myutil.random_in_circle_center_bias(vault.entity.position, R, innerR),
			preserve_ghosts_and_corpses = true, -- ??
		}
		waypoint.destructible = false
		
		table.insert(vault.waypoints, waypoint)
	end
end
---@param vault Vault
function movement.delete_waypoints(vault)
	if vault.waypoints then
		for _,e in pairs(vault.waypoints) do
			e.destroy()
		end
	end
	vault.waypoints = {}
	vault.inner_waypoints = {}
end

--#endregion

return movement