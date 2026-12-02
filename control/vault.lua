local const = require("const")
local myutil = require("lib.myutil")
local dmg = require("control.disable_on_damage")
local ore = require("control.ore_tracking")
-- spawning and depth_scaling must not require this file (require cycle)
local spawning = require("control.spawning")
local depth_scaling = require("control.depth_scaling")
local movement = require("control.bot_movement")

---@alias SingleOrMultiplVaults Vault|table<obj_id, Vault>
---@alias TargetVaultLookup table<unit_number, SingleOrMultiplVaults>

---@class Vault
---@field id obj_id
---@field entity LuaEntity
---
---@field scrap_tracker OreTracker
-- target lists are rebuilt by update_targets (every poll), built targets are added (add_target), mined and died ones removed (Vault.remove_target), entities can be in two vaults' lists
---@field targets table<unit_number, LuaEntity> -- all target buildings in radius, incl. disabled ones
---@field target_list LuaEntity[]? -- enabled targets for bot movement (array for get_closest and random picks), rebuilt from targets on demand, nil = changed since (bot_movement get_target_list)
---@field mining_drills table<unit_number, LuaEntity> -- drills in radius, ore is only scanned while there are any
---
--- Waves
---@field cur_rnd number? -- roll the same size/freq variations until wave actually starts, then reset
---@field cur_rnd2 number?
---@field testing boolean? -- set by /vaults-test wave: no automatic waves, waves (counts, durations, size/freq, drone lifetime) without random variation
---@field wave_timer_start MapTick -- vault init or last wave start (we can't default to 0 or first wave never starts), independent of active/prev_wave (wave infos may be nil)
---@field active_wave WaveInfo?
---@field prev_wave WaveInfo?
---
-- TODO: track sorted into buckets by tick or sort list?
-- Bots that are spawning or already active (wave may overlap, mixed from all waves)
---@field emerging_queued Emerging[] -- queued spawns (sorted in reverse order)
---@field emerging_projectiles table<integer, LuaEntity> -- emerging bots (projectiles that appear like bots that rise out of the vault)
--- active bots are in bot_movement's groups (movement.for_each_bot)
--- descending bots (projectiles) are currently not tracked and wave counts as inactive if only descending bots remain
---
---@field waypoints LuaEntity[]
---@field inner_waypoints LuaEntity[]
---@field bot_movement BotMovementData
---@field claims table<integer, integer> -- target unit_number -> groups targeting it (bot_movement set_target)

---@class (exact) WaveInfo
---@field start_tick MapTick
---@field end_tick MapTick?
---@field size number?
---@field freq number?
---@field threat number?
---@field bot_quality_tier number? -- 0-(MAX_BOT_QUALITY-1)
---@field bot_types table<string, integer>
---@field bot_qualities table<string, integer>

---@class (exact) Emerging
--@field id integer
---@field tick integer -- spawn projectile on future tick
---@field name string -- emerging projectile name
---@field quality string
---@field final_pos MapPosition -- position once reached the top

---@class Vault
local Vault = {}
Vault.__index = Vault

---@param entity LuaEntity
---@return Vault?
---@return obj_id on_object_destroyed_id
function get_vault(entity)
	assert(entity and entity.valid and entity.name == const.VAULT_NAME)
	
	-- simple entity has no unit_number! use register on_object_destroyed id
	local id = script.register_on_object_destroyed(entity)
	local vault = storage.vaults[id]
	return vault, id
end

-- global because lua makes circular ref hard, files we require here can't this file
---@param entity LuaEntity
---@param source_event? string -- if not on_chunk_generated, may have been mined before
---@return Vault
function get_or_init_vault(entity, source_event)
	assert(entity.name == const.VAULT_NAME)
	
	local vault, id = get_vault(entity)
	if vault then return vault end
	
	local vault = setmetatable({
		id = id,
		entity = entity,
		
		--scrap_tracker, after update_targets() (needs has_drills)
		
		wave_timer_start = game.tick, -- first wave counts from vault init
		
		--targets={}, targets_remaining={}, mining_drills={}, -- handled by update_targets()
		
		emerging_queued={},
		emerging_projectiles={},

		waypoints={},
		inner_waypoints={},
		bot_movement={},
		claims={},
	}, Vault)
	storage.vaults[id] = vault
	
	-- vault (simple-entity) can't actually have a force?
	--entity.force = const.DRONE_FORCE
	-- enemy structures cannot be mined, but decoratives like ruins can
	entity.destructible = false -- can't damage
	
	-- snap to grid (but manually because engine assumes everything is odd number of tiles????)
	-- so we can comfortably build around it and are guaranteed to get full covereage with big mining drills
	-- (13x13 coverage gives 4 past drill edge, and vault is now exactly 14x8)
	local pos = entity.position
	pos.x = math.floor(pos.x+0.5) -- even width, center on integer (odd would be: math.floor(pos.x)+0.5)
	pos.y = math.floor(pos.y+0.5) -- even height, center on integer
	if pos.x ~= entity.position.x or pos.y ~= entity.position.y then
		entity.teleport(pos,
			nil, -- same surface
			true, -- raise_teleported
			false) -- snap_to_grid
	end
	
	vault:update_targets() -- make sure to fix buildings
	
	-- scanned right away (depth for all vaults)
	vault.scrap_tracker = ore.OreTracker.new(vault, source_event)
	
	if const.DEBUG then
		--rendering.draw_rectangle{left_top=vault.bounding_box.left_top, right_bottom=vault.bounding_box.right_bottom,
		--	surface=vault.surface, filled=true, color={0,1,0}, time_to_live=60}
		local p = entity.position
		log(dbg_print(string.format("Registered vault ruin at [gps=%d,%d,%s] (from %s)", math.floor(p.x), math.floor(p.y), entity.surface.name, source_event or "lazy")))
	end
	
	return vault
end

-- currently only get called by on_object_destroyed
-- so either from editor or script vault entity destroy, or if surface is destroyed
-- we don't need to bother to end_wave or destroy bots as long as either are safe
function Vault:on_destroyed()
	--self:end_wave() -- deletes waypoints too
	
	movement.delete_waypoints(self)
	
	self:update_alert()

	if self.entity and self.entity.valid then
		self.entity.destroy()
	end
	
	-- bots will die on their own, and are safe to orphan
	-- targets are not bound to vault, and can be forgotten as well
	
	-- TODO: reset target military state?
	
	storage.vaults[self.id] = nil
	storage.active_vaults[self.id] = nil
end

---@return boolean
function Vault:bots_active()
	-- ignoring decending projectiles for now
	-- groups whose bots all died stay until their next update (pruned, then removed), so this turns false up to one group period late
	return self.entity.valid and (next(self.bot_movement) or next(self.emerging_queued) or next(self.emerging_projectiles)) and true or false
end
-- offially start wave and spawn it with given parameters
-- either called automatically by update_waves or forced by console command
-- nil parameters default to what update_waves would do now (size/freq from should_spawn_wave with the current rnd, depth from the tracker, quality tier from depth)
---@param size? number -- multiplier on the depth bot counts
---@param freq? number
---@param bot_quality_tier? number -- 0-(MAX_BOT_QUALITY-1)
---@param depth? number -- 0-1, for bot counts and default quality tier
---@return WaveInfo
function Vault:start_wave(size, freq, bot_quality_tier, depth)
	-- end active wave if still active
	self:end_wave()

	-- TODO: update_targets here?

	if depth == nil then
		local _
		_, depth = self:find_current_mining_rate_and_depth()
	end
	if size == nil or freq == nil then
		local _, def_size, def_freq = spawning.should_spawn_wave(self, false) -- uses the real depth, not an overridden one
		size = size or def_size
		freq = freq or def_freq
	end
	---@cast size number
	---@cast freq number
	bot_quality_tier = bot_quality_tier or depth_scaling.bot_tier(depth)
	
	-- mining rate is measured since the last wave start, scans if needed (not again this tick)
	local e = self.entity
	self.scrap_tracker:reset_mined(e.surface, e.position, const.VAULT_DEFENSE_RADIUS, self:has_drills())
	self.wave_timer_start = game.tick

	-- every wave gets new random variation for time and size
	self.cur_rnd = nil
	self.cur_rnd2 = nil

	-- create new waypoints every attack, ends up more random (and previously handled radius changes)
	movement.create_waypoints(self)

	local new_wave = spawning.spawn_wave_bots(self, size, freq, bot_quality_tier, depth)
	
	assert(self.active_wave == nil)
	self.active_wave = new_wave
	
	-- make vault active for bot updating
	storage.active_vaults[self.id] = self
	
	self:update_alert() -- needs self.active_wave
	
	return new_wave
end
-- poll (staggered on_tick in events.lua): targets, ore scan, drill quality, and start the automatic wave when due
function Vault:update_waves()
	self:update_targets()
	
	-- allow waves to overlap
	-- so current or prev wave counts start_tick is counted for mining rate
	-- if mining rate high enough or settings aggressive enough and bots still active waves will overlap
	-- existing bots will remain and eventually die or return while new ones emerge
	-- new wave start will counts as new wave for gui and for should_spawn_wave logic
	--if self:bots_active() then return end
	
	-- scan every poll while mining is possible (drills now or at the last scan, see OreTracker:scan_if_needed), keeps depth current for drill quality
	-- without drills no scans, rare min size waves still happen
	-- TODO: player could be near and mine by hand but well, probably does not matter
	self:find_current_mining_rate_and_depth()
	
	if self:has_drills() then
		depth_scaling.update_quality_for_vault_drills(self) -- drill quality from depth
	end
	
	if self.testing then return end -- the test starts its waves itself

	local trigger_wave, size, freq = spawning.should_spawn_wave(self, true)
	if trigger_wave then
		-- depth and quality tier default to the current depth
		self:start_wave(size, freq)
	end
end

-- offially end wave and optionally kill existing bots
-- does not make the vault inactive if bots are still active (if not on_tick does this)
-- clears prev_wave or makes active_wave the prev_wave
---@param kill_bots boolean?
---@param repair_buildings boolean? -- heal all targets in radius to full HP and enable the ones drones disabled (for testing)
function Vault:end_wave(kill_bots, repair_buildings)
	if self.active_wave then
		self.active_wave.end_tick = game.tick
		
		-- rnd reset in start_wave
	
		-- active_wave becomes prev_wave
		-- never set prev_wave to nil
		self.prev_wave = self.active_wave
		self.active_wave = nil
	end
	
	if kill_bots then
		spawning.kill_emerging_bots(self)
		movement.kill_all_bots(self, false)
		assert(not self:bots_active())
	end
	
	if repair_buildings then
		-- targets are refreshed every poll and on build, entries can be invalid
		for id,b in pairs(self.targets) do
			if b.valid then
				dmg.repair_and_restore_building(id, b)
			end
		end
	end

	if not self:bots_active() then
		-- reduce entity count, waypoints only while wave active
		movement.delete_waypoints(self)

		-- no groups left, so no claims either (safety reset in case a count drifted)
		self.claims = {}

		-- stop updating bots
		storage.active_vaults[self.id] = nil
	end
	
	self:update_alert()
end

-- This is sadly really slow, avoid calling it in hot code
---@param surface LuaSurface
---@param position MapPosition
---@return Vault[] nearby_vaults
function find_nearby_vaults(surface, position)
	local nearby_vaults = {}
	for _,v in pairs(surface.find_entities_filtered{name=const.VAULT_NAME, position=position, radius=const.VAULT_DEFENSE_RADIUS}) do
		local vault = get_or_init_vault(v)
		table.insert(nearby_vaults, vault)
	end

	return nearby_vaults
end

---@return Vault[]
function Vault:find_this_and_overlapping_vaults()
	local e = self.entity
	local overlapping = {}
	-- anything in 2x the radius can overlap
	for _,ve in pairs(e.surface.find_entities_filtered{name=const.VAULT_NAME, position=e.position, radius=const.VAULT_DEFENSE_RADIUS*2}) do
		local vault = get_or_init_vault(ve)
		table.insert(overlapping, vault)
	end
	return overlapping
end

-- emulate next() where table is empty
local function none_next() end
-- emulate next() where table is actually just a single value
---@param single_vault Vault
---@param previous_key integer?
---@return integer? key
---@return Vault? vault
local function single_next(single_vault, previous_key)
	if previous_key == nil then
		return 1, single_vault
	end
	-- returns nil, nil
end

---@param entity LuaEntity
---@return fun(s:any, k:integer?):integer?, Vault?
---@return Vault?
function Vault.get_vaults_for(entity)
	local vaults = storage.target_vaults[entity.unit_number]
	
	if vaults == nil then return none_next end -- iterate nothing
	if vaults.id ~= nil then return single_next, vaults end -- iterate single vault without creating temporary table
	return pairs(vaults) -- iterate array of vaults normally
end

---@param entity LuaEntity
function Vault:register_vault_for(entity)
	local target_vaults = storage.target_vaults
	local un = entity.unit_number ---@cast un -nil
	local vaults = target_vaults[un] ---@type SingleOrMultiplVaults?
	
	if vaults == nil then
		-- not already registered
		vaults = self
	elseif vaults.id ~= nil then
		if vaults == self then
			return -- already registered
		end
		vaults = { [vaults.id]=vaults, [self.id]=self }
	else
		if vaults[self.id] ~= nil then
			return -- already registered
		end
		vaults[self.id] = self
	end
	
	target_vaults[un] = vaults
end

---@param entity LuaEntity
function Vault:unregister_vault_for(entity)
	local target_vaults = storage.target_vaults
	local un = entity.unit_number ---@cast un -nil
	local vaults = target_vaults[un] ---@type SingleOrMultiplVaults?
	
	if vaults == nil then
		-- nothing is registered
	elseif vaults.id ~= nil then
		if vaults ~= self then
			return -- not registered
		end
		vaults = nil
	else
		if vaults[self.id] == nil then
			return -- not registered
		end
		vaults[self.id] = nil
		if #vaults == 1 then
			vaults = next(vaults)
		end
	end
	
	target_vaults[un] = vaults
end

---@return boolean
function Vault:has_targets()
	return next(self.targets) ~= nil
end
---@return boolean
function Vault:has_drills()
	return next(self.mining_drills) ~= nil
end

-- OreTracker:find_current_mining_rate_and_depth with this vault's position, radius and drills (scans if needed)
---@return number mining_rate -- per minute
---@return number depth -- 0-1
function Vault:find_current_mining_rate_and_depth()
	local e = self.entity
	return self.scrap_tracker:find_current_mining_rate_and_depth(e.surface, e.position, const.VAULT_DEFENSE_RADIUS, self:has_drills())
end

function Vault:update_targets()
	-- build new lists, no cleanup needed for old ones
	self.targets = {}
	self.target_list = nil
	self.mining_drills = {}

	-- technically we scan for center of entity, not bounding box, which is probably fine
	-- but for drills that means it you can technically have drill that mines ore inside the radius, while itself being outside
	-- TODO: could handle this, (count it in mining_drills, and potentially even making it a target) but this really shouldn't happen in gameplay
	for _,entity in pairs(self.entity.surface.find_entities_filtered{
			position=self.entity.position, radius=const.VAULT_DEFENSE_RADIUS, type=const.TARGETS }) do
		--game.print(serpent.line(e))
		local id = entity.unit_number ---@cast id -nil

		dmg.fix_building(id, entity)

		self.targets[id] = entity
		
		if not entity.disabled_by_script then
			entity.is_military_target = true
		end

		if entity.type == "mining-drill" then
			self.mining_drills[id] = entity
		end
	end
end

-- newly built target in radius (instead of a full update_targets per build)
---@param entity LuaEntity
function Vault:add_target(entity)
	local id = entity.unit_number ---@cast id -nil
	
	if not entity.disabled_by_script then
		entity.is_military_target = true
	end
	
	self.targets[id] = entity
	
	if entity.type == "mining-drill" then
		self.mining_drills[id] = entity
	end
	
	-- invalidate target_list
	self.target_list = nil
end

-- target mined or died: drop it from every vault that has it (no position check needed)
---@param id unit_number
function Vault.remove_target(id)
	for _,vault in pairs(storage.vaults or {}) do
		local targets = vault.targets
		if targets and targets[id] then
			targets[id] = nil
			
			vault.mining_drills[id] = nil
			
			-- invalidate target_list
			vault.target_list = nil
		end
	end
end

-- do alerts not stay until deleted?
-- if so need to refresh via this
function Vault:update_alert()
	local bots_active = self:bots_active()
	
	local force = game.forces["player"]
	--local radar_visible = force.is_chunk_visible(self.entity.surface, { self.entity.position.x / 32, self.entity.position.y / 32 })
	local built_nearby = self:has_targets()
	
	-- radar_visible or built_nearby ?
	if bots_active and (built_nearby or const.DEBUG) then -- radar_visible and   or const.DEBUG
		-- 2.1 only
		-- since alerts disappear after a time, we need to refresh them
		-- wave can be force-ended while bots are still active, so displaying latest wave should work
		-- displaying prev_wave is correct if there is no active_wave
		-- TODO: display number of remaining bots too?
		local latest_wave = self.active_wave or self.prev_wave
		if latest_wave then
			force.add_custom_alert(self.entity,
				{type="entity", name=const.VAULT_NAME},
				{"alert.active-attack",
				string.format("%.0f", latest_wave.threat or -1),
				--string.format("%.0f", latest_wave.size or -1),
				-- string.format("%.2f", latest_wave.freq or -1)
				}, true)
		end
	else
		if self.entity.valid then
			game.forces["player"].remove_alert{entity=self.entity}
		end
	end
end

return Vault