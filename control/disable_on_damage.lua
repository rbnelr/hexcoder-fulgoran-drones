-- Drones never destroy buildings instead disabling them
-- Only entity types in const.TARGETS are attacked and ever take damage from drones
-- needs allow_run_time_change_of_is_military_target, set in prototypes/misc.lua
-- is_military_target get set to true only around vaults, and currently lazily in Vault:update_targets and when buildings are built
-- fix_building/fix_all_icons were meant to clean up stuck states, but shouldn't really be needed in regular play
-- entities take damage up to 1 HP on_entity_damaged set it back to 1 so it can't die
-- then building_fully_damaged sets disabled_by_script, a custom status, alt-mode icon, stops attack via is_military_target=false,
--   and the entity is added to storage.poll_repaired
-- drones keep shooting a target after it stops being military, so the drone force has cease fire with "player" for 2 ticks
--   at most one window per CEASE_FIRE_COOLDOWN, disables in between get one window when it ends (each window pauses all drones)
--   shots at an already disabled building only reset its HP to 1
--   A horrible HACK, but seems to be working perfectly against all expectations, (it's not even visible?)
-- Repair has no event, so on_tick polls REPAIR_POLL_LIMIT entries of poll_repaired per tick:
--   HP > 1: military again (attackable while still disabled)
--   HP >= RESTORED_HP (2/3): restore_building(true) (enabled again)
--   Died (player or non-drone damage, drones can't kill) -> on_entity_event: restore_building(false), to avoid revivied building keeping disabled state
--   fix_building (at init and vault polling): disabled but HP >= RESTORED_HP (stuck, seen during development) -> restore_building(false).
-- if uninstalled without reverting things:
--   is_military_target=true should mostly revert since allow_run_time_change_of_is_military_target would revert to false for drills etc.
--   builds will be left damaged, but afaik can be left disabled_by_script, which would be bad

---@class Damaged
---@field entity LuaEntity
---@field icon LuaRenderObject

local const = require("const")
local dmg = {}

-- const.PROFILE only: sections inside building_fully_damaged
local prof = const.PROFILE and require("control.profiling") or nil
local P_FLAGS  = prof and prof.section("dmg.building_fully_damaged: is_military_target + disabled_by_script") --[[@as ProfileEntry]]
local P_STATUS = prof and prof.section("dmg.building_fully_damaged: custom_status") --[[@as ProfileEntry]]
local P_FRIEND = prof and prof.section("dmg.start_cease_fire: set_cease_fire") --[[@as ProfileEntry]]
local P_SPRITE = prof and prof.section("dmg.building_fully_damaged: draw_sprite") --[[@as ProfileEntry]]

---@type fun(id:unit_number)
dmg.invalidate_target_lists = nil -- HACK: actually in vault

local RESTORED_HP = 2.0/3 -- 2/3 is where HP bar becomes green
local CEASE_FIRE_COOLDOWN = 30 -- ticks from the start of one cease fire window to the next

-- workaround to stop drones getting stuck attacking a disabled target: drone force stops attacking "player" for 2 ticks
-- (cease fire toggles cost about half of set_friend, measured 2026-12-05)
---@param force LuaForce
---@param tick MapTick
local function start_cease_fire(force, tick)
	--if prof then prof.start(P_FRIEND) end
	--force.set_friend("player", true) -- set_cease_fire instead?
	force.set_cease_fire("player", true)
	--if prof then prof.stop(P_FRIEND) end
	storage.friend_end_tick = tick + 2 -- 1 tick not enough
	storage.cease_fire_next_tick = tick + CEASE_FIRE_COOLDOWN
end
dmg.STATUS_LABEL = "damaged by drones" -- custom_status label, tells our disabled buildings apart (reset() checks it too)

-- LuaEntity.protected "Automated weapons won't target protected entities." (new sometime in 2.1)
-- currently setting is_military_target=false to avoid drones from keeping to shoot things
-- sadly setting protected does not change AI to stop shooting either, so still have to do cease fire HACK
-- if so set is_military_target around vaults, then do protected when things are disabled
-- if we are lucky that may also stop drones from shooting, unlike is_military_target=false, which needs the cease fire hack

-- fully damaged -> disable, show status and make non military to stop attacks
---@param id unit_number
---@param e LuaEntity
---@param force LuaForce
function dmg.building_fully_damaged(id, e, force)
	
	--if prof then prof.start(P_FLAGS) end
	e.is_military_target = false
	--storage.marked_military[id] = nil

	e.disabled_by_script = true
	--if prof then prof.stop(P_FLAGS) prof.start(P_STATUS) end
	e.custom_status = {
		diode=defines.entity_status_diode.red,
		label=dmg.STATUS_LABEL
	}
	--if prof then prof.stop(P_STATUS) end
	
	-- a running window also releases drones locked onto this building
	if not storage.friend_end_tick then
		local tick = game.tick
		if tick >= (storage.cease_fire_next_tick or 0) then
			start_cease_fire(force, tick)
		else
			storage.cease_fire_pending = true
		end
	end
	
	-- start polling disabled building for repairs due to lack of on_entity_repaired API
	local poll = storage.poll_repaired
	
	local data = poll[id]
	if not data then
		--if prof then prof.start(P_SPRITE) end
		local status_icon = rendering.draw_sprite{
			sprite = "virtual-signal/signal-explosion",
			tint = {1.0,0.85,0,1.0},
			x_scale = 1.7, y_scale = 1.7,
			render_layer = "entity-info-icon-above",
			blink_interval = 30,
			target = e,
			surface = e.surface,
			render_mode = "game",
			only_in_alt_mode = true,
		}
		--if prof then prof.stop(P_SPRITE) end
		
		poll[id] = { entity = e, icon = status_icon }
		dmg.invalidate_target_lists(id) -- target lists exclude buildings in poll_repaired
	end
end
-- repairing makes building a valid target again
---@param id unit_number
---@param e LuaEntity
function dmg.building_partially_repaired(id, e)
	e.is_military_target = true
	--storage.marked_military[id] = e
end

-- TODO: check if is_military_target can be changed for construction and logi bots, and if setting to false prevents them from being killed
-- if so, or if <protected> works, could add a setting where player bots are safe, but would be weird if they could repair while attack is active
-- TODO: see if there is any way to prevent repairs temporarily

-- reset building
-- either because building was restored by sufficient repair
-- or building was destroyed or we otherwise want to reset it
-- this may get called with buildings we didn't actually touch (built, died, reset() scans all targets)
---@param id unit_number
---@param e LuaEntity?
---@param data Damaged?
---@param is_military_target boolean? true: attackable (repaired near a vault), false/nil: prototype default (turrets military, drills etc. not)
function dmg.restore_building(id, e, data, is_military_target)
	if e and e.valid then
		assert(e.surface.name == "fulgora")
		
		-- was `is_military_target or false`, which made turrets and radars non-military everywhere outside vaults
		-- the prototype default is also the state without the mod (reset/uninstall), Vault:update_targets makes buildings near vaults military
		-- TODO: maybe test new protected variable
		e.is_military_target = is_military_target or e.prototype.is_military_target or false
		--storage.marked_military[id] = is_military_target and e or nil

		if e.custom_status and e.custom_status.label == dmg.STATUS_LABEL then
			e.disabled_by_script = false
			e.custom_status = nil
		end
	end
	-- remove draw_sprite
	if data and data.icon then
		data.icon.destroy()
	end

	if storage.poll_repaired then -- nil if reset() runs before any init()
		if storage.poll_repaired[id] then
			dmg.invalidate_target_lists(id) -- enabled again, back into the target lists
		end
		storage.poll_repaired[id] = nil
	end
end

-- heal to full HP and restore it if drones disabled it, stays military (it is near a vault), for testing (Vault:end_wave repair_buildings)
---@param id unit_number
---@param e LuaEntity
function dmg.repair_and_restore_building(id, e)
	e.health = e.max_health
	local data = storage.poll_repaired[id]
	if data or e.disabled_by_script then -- restore_building only enables buildings with our status label
		dmg.restore_building(id, e, data, true)
	end
end

-- fix stuck disabled_by_script or icons
-- Probably only needed temporarily during development
-- TODO: should probably stop calling this
---@param id unit_number
---@param e LuaEntity
function dmg.fix_building(id, e)
	if e.disabled_by_script and e.health >= e.max_health*RESTORED_HP then -- somehow got stuck disabled despite enough HP
		local data = storage.poll_repaired[id]
		dmg.restore_building(id, e, data, false) -- TODO: Should this be true, not false?
	end
end
-- Probably only needed temporarily during development, this was super slow
--function dmg.fix_all_icons()
--	for _,r in pairs(rendering.get_all_objects(const.MOD_NAME)) do
--		if r.type == "sprite" and r.sprite == "virtual-signal/signal-explosion" then
--			local e = r.target.type == "entity" and r.target.entity ---@cast e LuaEntity
--			if not (e.valid and e.disabled_by_script) then
--				r.destroy()
--			end
--		end
--	end
--end

dmg.filter_targets = {}
dmg.filter_targets_on_dmg = {}
for _,type in pairs(const.TARGETS) do
	table.insert(dmg.filter_targets, {filter="type", type=type})
	
	table.insert(dmg.filter_targets_on_dmg, {filter="type", type=type})
	table.insert(dmg.filter_targets_on_dmg, {filter="final-health", value=1, comparison="<=", mode="and"})
end

---@param event EventData.on_entity_damaged
function dmg.on_entity_damaged(event)
	--game.print("on_entity_damaged: ".. serpent.line(event))
	
	local force = event.force
	local e = event.entity
	if not (e and e.valid) then return end
	local id = e.unit_number ---@cast id -nil
	if force and force.name == const.DRONE_FORCE then
		-- already disabled and not attackable: a drone still locked onto it, released by the next cease fire window
		if storage.poll_repaired[id] and not e.is_military_target then
			e.health = 1
			return
		end
		dmg.building_fully_damaged(id, e, force)
		e.health = 1 -- hp was <=1, setting it to 1 cancels building being killed
		-- if we want buildings to be disabled at >0 HP already, should use individual thresholds in on_entity_damaged filter
		--e.health = math.max(1, e.max_health * 0.1)
	else
		-- likely player killed the building
	end
end

---@param e LuaEntity
function dmg.on_entity_event(e)
	dmg.restore_building(e.unit_number, e, nil, false) -- false: prototype default, Vault:update_targets makes it military near vaults
end

---@param event EventData.on_tick
function dmg.on_tick(event)
	-- reset drone hostility (workaround)
	if storage.friend_end_tick ~= nil and event.tick >= storage.friend_end_tick then
		game.forces[const.DRONE_FORCE].set_cease_fire("player", false)
		storage.friend_end_tick = nil
	elseif storage.cease_fire_pending and event.tick >= storage.cease_fire_next_tick then
		storage.cease_fire_pending = nil
		start_cease_fire(game.forces[const.DRONE_FORCE], event.tick)
	end
	
	local poll = storage.poll_repaired
	local id = storage.poll_prev
	for i = 1,const.REPAIR_POLL_LIMIT do
		local ok, data
		ok, id, data = pcall(next, poll, id) -- key not found (!ok) or end of list reached (key==nil), restart iteration
		if not ok then
			id, data = next(poll)
		end
		if id == nil then break end
		
		---@cast data -nil
		local e = data.entity
		
		if e.valid then
			--if e.health >= e.max_health*RESTORED_HP then
			if e.get_health_ratio() >= RESTORED_HP then
				-- apparently deleting is safe with next() iteration, not sure if also if inserting in between
				-- but worst case next returns nil, which restarts iteration(?)
				dmg.restore_building(id, e, data, true) -- this has to be the actual LuaEntity, not a new one!
			elseif e.health > 1 then -- TODO: could use 1% or 5% HP instead of 1, would remove an API call (use get_health_ratio)
				dmg.building_partially_repaired(id, e)
			end
		else
			storage.poll_repaired[id] = nil -- apparently safe to do (?)
		end
	end
	storage.poll_prev = id
end

return dmg