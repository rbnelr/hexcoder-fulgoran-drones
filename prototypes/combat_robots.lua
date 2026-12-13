local const = require("const")
local meld = require("__core__.lualib.meld")
local meld_helper = require("lib.meld_helper")

local combat_robots = {}

--#region Lights and particles

-- Lights go on vanilla player bots too since they are cool
local function cone_light(scale, rotation, intensity, color)
	local dist = 7 * scale
	local a = rotation * 2 * math.pi
	return {
		type = "oriented",
		minimum_darkness = 0.3,
		picture = {
			filename = "__core__/graphics/light-cone.png",
			priority = "extra-high",
			flags = { "light" },
			scale = scale,
			width = 200, height = 200,
		},
		rotation_shift = rotation,
		shift = { dist * math.sin(a), -dist * math.cos(a) },
		size = 2,
		intensity = intensity,
		color = color,
	}
end

local DRONE_LIGHTS = {
	["defender"] = { -- small blue + big search light cone
		{ intensity = 1, size = 3, color = {0.25, 0.45, 1} },
		cone_light(1.25, 0, 0.6, {0.6, 0.8, 1}),
	},
	["distractor"] = { -- big yellow
		{ intensity = 0.6, size = 5, color = {1, 0.80, 0.20} },
	},
	["destroyer"] = { -- small red (+ four short cones)
		{ intensity = 1, size = 2.5, color = {1, 0.2, 0.2} },
	},
}

-- flicker is kinda ugly, the idea was that these ancient drones are a little bit broken, so lights flicker
-- TODO: manually combine 4 cones into a new graphic, maybe then flicker will look better
local DESTROYER_FLICKER = {
	--flicker_interval = 50, -- ticks
	--flicker_min_modifier = 0.8,
	--flicker_max_modifier = 1.0,
	--offset_flicker = true, -- by position hash, flickers too much
}
for i = 0, 3 do
	table.insert(DRONE_LIGHTS["destroyer"], meld(cone_light(0.35, i * 0.25, 0.5, {1, 0.3, 0.3}), DESTROYER_FLICKER))
end

-- projectiles fly straight up/down, cones would point the wrong way
local function circular_lights(lights)
	local res = {}
	for _,light in pairs(lights) do
		if light.type ~= "oriented" then
			table.insert(res, util.table.deepcopy(light))
		end
	end
	return res
end

-- tint the mask layer of a dying particle like the hostile bot
local function tint_particle(particle, tint)
	for _,pictures in pairs(particle.pictures) do
		assert(pictures.layers and pictures.layers[2] and pictures.layers[2].filename:find("-mask"))
		local mask = pictures.layers[2]
		mask.apply_runtime_tint = false
		mask.tint = tint
		mask.tint_as_overlay = true
	end
end
--#endregion

--#region Emerge projectiles and hostile copies

-- I tried to make bot projectiles curve at the last second when ascending so it's less jarring once the actual bots spawn
-- but these numbers were very hard to tune, I think it's mostly disabled now (projectiles spawn at or almost at full speed)
local EMERGE_ACCELL = 0.001
local EMERGE_TURN_SPEED = 0.001
local DESCEND_ACCELL = 0.0025

-- projectile that looks like a drone
---@param name string
---@param hostile_name string
---@param proj_name string
---@param speeds table<string, number>
---@param accell number|table<string, number>
---@param turn_speed number
---@param action table? nil = only visual
local function drone_projectile(name, hostile_name, proj_name, speeds, accell, turn_speed, action)
	local bot = data.raw["combat-robot"][hostile_name]
	local animation = util.table.deepcopy(bot.idle)
	local animation_shadow = util.table.deepcopy(bot.shadow_idle)
	local tint = const.DRONE_TINT[hostile_name]

	assert(animation and animation.layers and animation.layers[2] and animation.layers[2].filename:find("-mask"))
	animation.layers[2].apply_runtime_tint = false
	animation.layers[2].tint = tint
	animation.layers[2].tint_as_overlay = true

	return {
		type = "projectile",
		name = proj_name,
		flags = { "not-on-map" },
		hidden = true,
		
		acceleration = accell,
		max_speed = speeds[hostile_name] / 60,
		turn_speed = turn_speed,
		--turning_speed_increases_exponentially_with_projectile_speed = true,
		
		-- we'd like to render ascend projectiles with different drone rotations (facing direction), which are animation frames
		-- but enabling this just makes the projectile sprite rotate in the movement direction
		-- which for descend projectiles makes them be upside down
		-- TODO: can we actually it render other animation frames?
		rotatable = false,
		action = action,
		light = circular_lights(DRONE_LIGHTS[name]), -- was { intensity = 0.5, size = 4 }
		enable_drawing_with_mask = true,
		animation = animation,
		shadow = animation_shadow,
	}
end

-- projectile that looks like a drone, to create illusion of drones ascending out of hole before they actually become active

-- projectiles are covered up by the vault's front wall (vault_ruin.lua)
-- what was also suggested was rendering manually with LuaRendering (allow for fading in from black etc.)
-- and using smoke-with-trigger (which has features for fade in, but possibly can't actually move in a line?)
--- slow projectiles that look like bots and spawn bots on "hit", used to make it look like bots are ascending before actually being spawned
local function emerge_projectiles()
	for name, hostile_name in pairs(const.BOT_NAMES) do -- was pairs(data.raw["combat-robot"]), which asserts on modded combat robots
		data:extend{ drone_projectile(name, hostile_name, "hexcoder-"..name.."-emerge", const.EMERGE_TOP_SPEEDS, EMERGE_ACCELL, EMERGE_TURN_SPEED, {
			type = "direct",
			action_delivery = {
				type = "instant",
				target_effects = {
					{
						type = "create-entity",
						entity_name = hostile_name,
						trigger_created_entity = true,
					}
				}
			}
		}) }
		
		if const.DRONES_TRY_TO_RETURN then
			-- reverse of emerge: returning bot is destroy()ed by script and replaced by this, ends hidden behind the vault's front wall
			data:extend{ drone_projectile(name, hostile_name, "hexcoder-"..name.."-descend", const.DESCEND_TOP_SPEEDS, DESCEND_ACCELL, 0, nil) } 
		end
	end
end

-- hostile distractor laser in the drone tint (vanilla laser-beam is shared with the laser turret, so copy)
-- the vanilla laser textures are pure red (255,0,0 glow), tint can only multiply, so the color textures are recolored copies
-- (fulgoran-laser-body/end.png, generated from the vanilla ones, tint {0.57, 0.78, 0.21}, white core kept)
-- light layers are white and the ground light is tinted in the prototype, so those just get the tint
local function hostile_laser_beam(hostile_name)
	local tint = const.DRONE_TINT[hostile_name]
	local beam = table.deepcopy(data.raw["beam"]["laser-beam"])
	beam.name = hostile_name.."-laser-beam"
	beam.localised_name = {"entity-name.laser-beam"}
	local recolored = {
		["__base__/graphics/entity/laser-turret/laser-body.png"] = const.MOD_DIR.."/graphics/fulgoran-laser-body.png",
		["__base__/graphics/entity/laser-turret/laser-end.png"] = const.MOD_DIR.."/graphics/fulgoran-laser-end.png",
	}
	local function recolor(anim)
		for _,layer in pairs(anim and anim.layers or {}) do
			if recolored[layer.filename] then
				layer.filename = recolored[layer.filename]
			elseif layer.draw_as_light then
				layer.tint = tint
			end
		end
	end
	local gs = beam.graphics_set.beam ---@cast gs -nil
	recolor(gs.head)
	recolor(gs.tail)
	for _,body in pairs(gs.body or {}) do recolor(body) end
	for _,ground in pairs(beam.graphics_set.ground or {}) do
		ground.tint = { tint[1] * 0.5, tint[2] * 0.5, tint[3] * 0.5 } -- was {0.5, 0.05, 0.05}
	end
	data:extend{beam}
	return beam.name
end

-- Add hostile versions of combat bot entities to be able to color them individually instead of one color per force
-- and to allow hostile ones to spawn resource and player ones not
local function hostile_bot_copies()
	for name, hostile_name in pairs(const.BOT_NAMES) do
		local hostile_bot = table.deepcopy(data.raw["combat-robot"][name])
		hostile_bot.name = hostile_name
		hostile_bot.localised_name = {"", {"entity-name."..name}, " (Fulgoran)"}
		hostile_bot.subgroup = "enemies"
		hostile_bot.icons = {
			{ icon = hostile_bot.icon,
				icon_size = 64, scale = .5 },
			{ icon = "__base__/graphics/icons/signal/signal-skull.png",
				icon_size = 64, scale = .25, shift = {10, 10} },
		}
		hostile_bot.icon = nil
		-- If separate stats, then don't hide?
		-- needs to be visible for circuit signals, but now it's visible for follower robot count, can this be fixed?
		--hostile_bot.hidden = true
		--hostile_bot.hidden_in_factoriopedia = true
		--hostile_bot.factoriopedia_alternative = name

		local mask = hostile_bot.idle.layers[2]
		mask.apply_runtime_tint = false -- I think this means no force based tinting
		mask.tint = const.DRONE_TINT[hostile_bot.name]
		mask.tint_as_overlay = true

		mask = hostile_bot.in_motion.layers[2]
		mask.apply_runtime_tint = false -- I think this means no force based tinting
		mask.tint = const.DRONE_TINT[hostile_bot.name]
		mask.tint_as_overlay = true

		hostile_bot.light = util.table.deepcopy(DRONE_LIGHTS[name])

		if name == "distractor" then
			local delivery = hostile_bot.attack_parameters.ammo_type.action.action_delivery ---@cast delivery -nil
			assert(delivery.type == "beam" and delivery.beam == "laser-beam")
			delivery.beam = hostile_laser_beam(hostile_name)
		end

		data:extend{hostile_bot}
	end
end
--#endregion

--#region Harvestable drones

-- Fits in data-update, but there we don't get automatic recycling recipes!
-- dying particles that trigger the wreck script, dead-<bot> items and resources
local function harvestable_drones()
	data:extend{
		{ type = "custom-event", name = const.MOD_NAME.."-on-create-combat-bot-remnant" },
		{ type = "custom-event", name = const.MOD_NAME.."-on-combat-bot-died-trigger" }
	}

	local order = {
		["defender"]="a[defender]",
		["distractor"]="b[distractor]",
		["destroyer"]="c[destroyer]"
	}
	local robot_resource_sprites = {
		["defender"] = {
			base = { width = 98, height = 94, shift = util.by_pixel(0.5, 0), },
			mask = { width = 98, height = 54, shift = util.by_pixel(0.5, -2.5), },
		},
		["distractor"] = {
			base = { width = 112, height = 110, shift = util.by_pixel(-0.5, 0), },
			mask = { width = 112, height = 60, shift = util.by_pixel(-0.5, -2.5), },
		},
		["destroyer"] = {
			base = { width = 120, height = 108, shift = util.by_pixel(1.5, 0), },
			mask = { width = 120, height =  64, shift = util.by_pixel(1.5, -11), },
		},
	}
	for name, hostile_name in pairs(const.BOT_NAMES) do
		local capsule = data.raw["capsule"][name.."-capsule"]
		local robot = data.raw["combat-robot"][hostile_name]
		local corpse = data.raw["corpse"][name.."-remnants"]
		local tint = const.DRONE_TINT[hostile_name]
		local wreck_icon = corpse.icon
		local resource_name = "dead-"..name
		
	---- Dying particle
		-- expired bots (destroy_action) get a tinted particle that keeps the vanilla (untinted) remnants, no wreck
		-- so wreck resources only pile up where drones are actually killed
		-- does not need quality variants and thus no script trigger
		local hostile_expired_particle = nil
		if not const.EXPIRED_DRONES_HARVESTABLE then
			hostile_expired_particle = table.deepcopy(data.raw["optimized-particle"][name.."-dying-particle"])
			hostile_expired_particle.name = hostile_name.."-expired-particle"
			tint_particle(hostile_expired_particle, tint)
			data:extend{hostile_expired_particle}
		end
		
		local spawn_quality_dying_particle_trigger = {
			type = "script",
			effect_id = hostile_name,
			custom_event = const.MOD_NAME.."-on-combat-bot-died-trigger", -- spawn particle with correct quality manually
		}
		
		-- killed (dying_trigger_effect) and expired (destroy_action) are separate
		--  weird that being destroyed is the natural one, and dying is the violent one
		-- original create-particle:
		--  initial_height=1.8
		--  initial_vertical_speed=0
		--  frame_speed = 1 for dying_trigger_effect,  0.5 for destroy_action
		--  frame_speed_deviation = 0.5
		--  speed_from_center = 0
		--  speed_from_center_deviation = 0.2 for dying_trigger_effect,  0.1 for destroy_action
		--  offset_deviation = {-0.01,-0.01}, {0.01,0.01}
		--  offsets = {0, 0.5}
		do
			local dt = robot.dying_trigger_effect
			assert(dt and dt[1].type == "create-particle")
			dt[1] = spawn_quality_dying_particle_trigger
			--table.insert(dt, spawn_quality_dying_particle_trigger)
		end
		do
			local destroy_action = robot.destroy_action
			assert(destroy_action and destroy_action.action_delivery)
			local se = destroy_action.action_delivery.source_effects
			assert(se and se[1] and se[1].type == "create-particle")
			if hostile_expired_particle then
				se[1].particle_name = hostile_expired_particle.name
			else
				se[1] = spawn_quality_dying_particle_trigger
			end
		end
		
	---- Dead drone item
		--equivalent to the player capsules in terms of recycling results
		--but is drawn on belt as and has icon of the bot itself, as that looks prettier than the lame looking capsules
		local item = table.deepcopy(capsule)
		meld(item, {
			name = resource_name,
			type = "item",
			icon = wreck_icon,
			-- item is not craftable and has no autoplace, so maybe game thinks it's not obtainable, so does not show filter or signals
			-- and shows as red in factoriopedia, this fixes that
			flags = meld.overwrite{ "always-show" },
			--subgroup = corpse.subgroup,
			--order = capsule.order,
			subgroup = "fulgora-processes",
			order = "z[dead-bots]-"..order[name],
			capsule_action = meld.delete(),
			stack_size = 50,
		})

	---- Dead drone resource
		local sprite = robot_resource_sprites[name]
		local resource = table.deepcopy(data.raw["resource"]["scrap"])
		meld(resource, {
			name = resource_name, -- same name as item, shows up as (Entity/item)
			icon = wreck_icon,
			--flags = {"placeable-neutral"},
			
			-- _does_ make signal show up in drill filter
			flags = meld.append{ "always-show" },

			subgroup = corpse.subgroup,
			order = robot.order,

			-- inspectable under buildings (50) and the vault (45), below the drones (54/55)
			selection_priority = 52,
			-- small, so the drill around a wreck can still be selected (scrap is 1x1)
			selection_box = {{-0.3, -0.3}, {0.3, 0.3}},

			cliff_removal_probability = 0, -- do not delete cliffs!
			tree_removal_probability = 0,
			tree_removal_max_distance = 0,

			autoplace = meld.delete(),
			
			minable = meld.overwrite{
				mining_time = 0.2, -- needs to be fast or else drones don't get cleared out fast enough, since we can't force drills to prioritize
				results = {{
					type="item",
					name=item.name,
					amount=1,
					--ignored_by_productivity=1, -- don't do this, weird to spawn drones out of nothing, but we want prod bonus to retain scrap to drone ratio
					-- drill quality should affect scrap only, not bots which get quality from the spawn logic, so need to set this
					--affected_by_quality = false, --not working? use quality_min/max instead
					quality_min = "normal", quality_max = "normal", -- this does work
				}},
			},
			stages = meld.overwrite{ sheets = {
				{
					-- for resources variations (each tile looking different) are frames in animation sheet
					-- mining depletion advances vertically (variation)
					filename = const.MOD_DIR.."/graphics/"..name.."-resource.png",
					priority = "extra-high", flags = {"low-object"},
					width = sprite.base.width, height = sprite.base.height,
					shift = sprite.base.shift,
					scale = 0.5,
					frame_count = 3,
					variation_count = 1,
				},
				{
					filename = const.MOD_DIR.."/graphics/"..name.."-resource-mask.png",
					priority = "extra-high", flags = {"low-object"},
					width = sprite.mask.width, height = sprite.mask.height,
					shift = sprite.mask.shift,
					scale = 0.5,
					frame_count = 3,
					variation_count = 1,
					tint = tint,
					tint_as_overlay = true,
				},
			} },
			stage_counts = meld.overwrite{1},
			map_color = meld.overwrite{ 0.85, 0.4, 0.6 },

			factoriopedia_simulation = meld.overwrite(corpse.factoriopedia_simulation), -- actually just nil, but either way works
			factoriopedia_description = meld.overwrite(corpse.factoriopedia_description),
			--factoriopedia_alternative = item.name,
		})

		-- wrecks drawn as stateless_visualisation (with const.BOT_RESOURCE_LAYER) instead of resource stages, so they stay visible on top of drills
		-- resource stages always draw under buildings, a stateless_visualisation has its own render_layer
		-- stages are an empty sprite then, otherwise the wreck would be drawn twice (stages and visualisation pick their variations independently)
		-- same sheets as stages, one Animation per variation (frames in the sheet are variations)
		local variations = {}
		for i=1,3 do
			local layers = {}
			for _,sheet in ipairs(resource.stages.sheets) do
				local layer = table.deepcopy(sheet)
				layer.flags = nil -- "low-object" is for the resource layer
				layer.frame_count = nil
				layer.variation_count = nil
				layer.x = (i-1) * sheet.width
				table.insert(layers, layer)
			end
			variations[i] = { layers = layers }
		end
		resource.stateless_visualisation = {{
			count = 1,
			render_layer = const.BOT_RESOURCE_LAYER,
			animation = variations,
		}}
		resource.draw_stateless_visualisation_under_building = true -- if false, resources stop rendering if a building is on top of the tile (even if it would be visible!)
		resource.stages = { sheet = {
			filename = "__core__/graphics/empty.png",
			priority = "extra-high",
			size = 1,
			frame_count = 1,
			variation_count = 1,
		} }

		data:extend{resource, item}
	end
end
-- Need to make quality variants for bot resource, because afaik resources can't have quality
local function harvestable_drones_quality_resource()
	for name, hostile_name in pairs(const.BOT_NAMES) do
		local res_name = "dead-"..name
		local tint = const.DRONE_TINT[hostile_name]
		local normal_resource = data.raw["resource"][res_name]
		
		-- The particle is visually flies off spinning in a random direction, landing 2-3 tiles away and normally spawning the remnant (corpse)
		-- this will look nicer than reacting to on_entity_died|on_combat_robot_expired and also avoid spawning it on oil ocean
		-- only apply this to hostile version of bot
		-- player version could also want this for future bot-on-bot fights
		--  (if so only spawn on fulgora?)
		local base_dying_particle = data.raw["optimized-particle"][name.."-dying-particle"]
		
		for i,Qname in ipairs(const.QUALITY_IDS) do
			-- names from the same LUTs control uses (dead_bots), normal is res_name itself
			local Qres_name = const.DRONE_RES_QUALITY_TABLE[res_name].from_level[i]
			if i > 1 then
				local Q = data.raw["quality"][Qname]

				local Qres = meld(table.deepcopy(normal_resource), {
					name = Qres_name,
					localised_name = {"", {"entity-name."..res_name}, " (", {"quality-name."..Qname}, ")"},
					icons = {
						{ icon = normal_resource.icon, icon_size = 64, scale = .5 },
						{ icon = Q.icon, icon_size = 64, scale = .25, shift = {-10, 10} },
					},
					icon = meld.delete(),
					order = normal_resource.order.."-"..Q.order,
					
					hidden_in_factoriopedia = true,
					hidden = false,
					
					minable = {
						results = {{
							quality_min = Qname, quality_max = Qname,
						}},
					},
				})
				if const.BOT_RESOURCE_QUALITY_BADGES then
					-- fake quality badge as a layer of every visualisation variation
					-- this does not disappear in alt mode like normal badges!
					for _,variation in ipairs(Qres.stateless_visualisation[1].animation) do
						table.insert(variation.layers, {
							filename = Q.icon,
							priority = "extra-high", flags = {"icon"},
							width = 64, height = 64,
							scale = 0.125,
							shift = {-0.375, 0.375},
						})
					end
				end
				
				data:extend{Qres}
			end
			
			-- variants of dying particle for each quality, as particle don't seem to track quality
			do
				local dp = table.deepcopy(base_dying_particle)
				dp.name = const.DRONE_DYING_PARTICLE[hostile_name][Qname]
				tint_particle(dp, tint)
				-- render_layer set on the vanilla particle in set_render_layers
				
				local trigger = dp.ended_on_ground_trigger_effect
				assert(trigger and trigger[1].type == "create-entity")
				trigger[1] = {
					type = "script",
					effect_id = Qres_name,
					custom_event = const.MOD_NAME.."-on-create-combat-bot-remnant",
				}
				data:extend{dp}
			end
		end
	end
end
--#endregion

--#region Balance and capsule recipes

-- buff HP and resistances by a lot, otherwise very few turret completely defeat even huge swarms
-- Resistances chosen as rock paper scissors balancing
--  defenders are small and fast, low HP medium DPS, resistant to gun turrets and rockets (simulating them being hard to hit), weak to laser and very weak to electric
--  distractors are tanky, very high HP low DPS, resistant to laser, weak to electric and normal to gun turrets and rockets
--  destroyers are big and a bit tanky, high HP high DPS, resistant to laser and electric and normal to gun turrets and rockets
-- NOTE: give physical resistance despite "normal to gun turrets" due to very strong gun turret scaling
--
-- keep acid/fire resistance from vanilla, it shouldn't matter for enemy bots (flamethrower turrets are trivial with heavy oil ocean on fulgora, but they nuke your own buildings)
-- I think speed only affect logi/construction bots, combat robots spawned by script (without combat_robot_owner) drift slowly to the right, so speed for combat robots seems to be the init speed?
--
-- I believe combat bots move by moving to their owner via a "magnetic" force if follows_player and further away than range_from_player
-- range_from_player because player is normally combat_robot_owner, which we set to the target to get robots to move
--
-- giving a max_speed and higher friction seem to help bots not zip around at crazy speed when moving to a far away combat_robot_owner
-- separation force is to push combat bots away from each other
--
local function balance_hostile_bots()
	meld(data.raw["combat-robot"]["fulgoran-defender"], {
		selection_priority = 55, -- make selectable over buildings, was 35, normal buildings are 50, ore is 40
		
		follows_player = true, -- was true
		speed = 0.01, -- was 0.01
		max_speed = 0.28, -- was <max>
		friction = 0.015, -- was 0.01
		
		separation_range = 1, -- was 1
		range_from_player = 5, -- was 6
		max_separation_force = 0.01*0.75, -- was 0.01
		separation_force_factor = 0.01*0.5, -- was 0.01
		
		time_to_live = 60*60, -- was 45sec
		
		max_health = 500, -- was 60
		resistances = meld.overwrite{
			{ type = "acid",     percent =  80 }, -- was 80
			{ type = "fire",     percent =  95 }, -- was 95
			{ type = "physical", percent =  90, decrease = 4 }, -- was 0     eff HP >5500, gun turrets meant to be ineffective
			{ type = "laser",    percent =  0 }, -- was 0 
			{ type = "electric", percent = -50 }, -- was 0 
			{ type = "explosion", percent = 80  }, -- was 0 -- rockets should "miss" small fast drones
		},
		
		attack_parameters = {
			cooldown = 25, -- was 20
			cooldown_deviation = 0.1,
			range = 14, -- was 15, gun turret is 18
			ammo_type = {
				action = {
					action_delivery = {
						-- {explosion entity, damage, <explosion (bullet trails mod)>}
						target_effects = meld_helper.add_or_assign({
							{
								type = "damage",
								damage = { amount = 4, type = "physical"} -- was 8
							}
						}),
					}
				}
			}
		}
	})
	meld(data.raw["combat-robot"]["fulgoran-distractor"], {
		selection_priority = 54,
		
		follows_player = true, -- was false, make them move too
		speed = 0.01, -- was 0
		max_speed = 0.10, -- was nil
		friction = 0.12, -- was 0.01
		
		separation_range = 1,
		range_from_player = 3, -- was 0
		max_separation_force = 0.01*0.3, -- was 0
		separation_force_factor = 0.01*0.15, -- was 0
		
		time_to_live = 90*60, -- was 90sec
		
		max_health = 2000, -- was 180
		resistances = meld.overwrite{
			{ type = "acid",      percent =  80 }, -- was 80
			{ type = "fire",      percent =  95 }, -- was 95
			{ type = "physical",  percent =  25, decrease = 4 }, -- was 0, balance for strong gun turrets (still meant to be effective)
			{ type = "laser",     percent =  80, decrease = 4 }, -- was 0     eff HP >10000
			{ type = "electric",  percent = -10 }, -- was 0
			{ type = "explosion", percent =  0, decrease = 100 }, -- was 0
		},
		
		attack_parameters = {
			cooldown = 60, -- was 40
			cooldown_deviation = 0.4,
			damage_modifier = 0.3, -- was 0.5
			range = 12, -- was 15
			ammo_type = {
				action = {
					action_delivery = {
						duration = 20, -- was 20 visual only?
					}
				}
			}
		}
	})
	meld(data.raw["combat-robot"]["fulgoran-destroyer"], {
		selection_priority = 55,
		
		follows_player = true, -- was true
		max_speed = 0.14, -- was <max>
		friction = 0.04, -- was 0.01
		
		separation_range = 1.5, -- was 1.5
		range_from_player = 2, -- was 6
		max_separation_force = 0.01*0.25, -- was 0.01
		separation_force_factor = 0.01*0.15, -- was 0.01
		
		time_to_live = 85*60, -- was 120sec
		
		max_health = 1800, -- was 60
		resistances = meld.overwrite{
			{ type = "acid",      percent =  80 }, -- was 80
			{ type = "fire",      percent =  95 }, -- was 95
			--{ type = "physical",  percent =  50, decrease = 5 }, -- was 0, 
			{ type = "physical",  percent =  70 }, -- was 0, balance for strong gun turrets (still meant to be effective)
			{ type = "laser",     percent =  80, decrease = 10 }, -- was 0  eff HP >9000
			{ type = "electric",  percent =  80, decrease = 10 }, -- was 0
			{ type = "explosion", percent =  25, decrease = 100 }, -- was 0
		},
		
		attack_parameters = {
			cooldown = 25, -- was 20
			cooldown_deviation = 0.3, -- was 0.2
			range = 10, -- was 20
			damage_modifier = 2, -- was 2
			ammo_type = {
				action = {
					action_delivery = {
						duration = 20,
					}
				}
			}
		}
	})
	
	-- lights for vanilla bots
	for name, hostile_name in pairs(const.BOT_NAMES) do
		data.raw["combat-robot"][name].light = util.table.deepcopy(DRONE_LIGHTS[name])
	end
end

-- distractor capsule takes 3 defenders, destroyer capsule 4 distractors (wrecks recycle into the lower wreck item)
local function capsule_recipes()
	-- distractor capsule takes 3 defenders, spawns 3 distractors
	meld(data.raw["recipe"]["distractor-capsule"], {
		ingredients = meld.overwrite{
			{ type="item", name="advanced-circuit", amount=3 },
			-- personal battery recycles into ~ 1.25 batteries and steel
			-- battery since it's a laser turret drone, and to give more batteries for science
			-- 1 distractor recycles into 0.9375 batteries
			{ type="item", name="battery-equipment", amount=3 },
			{ type="item", name="defender-capsule", amount=3 },
		}
	})
	meld(data.raw["technology"]["distractor"], {
		prerequisites = meld_helper.add_or_assign{"battery-equipment"}
	})

	-- destroyer capsule takes 4 distractors, spawns 4 destroyers now instead of 5
	data.raw["projectile"]["destroyer-capsule"].action.action_delivery.target_effects.offsets = {
		{ 0, 0 },
		{ 0, 0.7 },
		{ 0.87*0.7, -0.5*0.7 },
		{-0.87*0.7, -0.5*0.7 } -- 0.87 ~= sin(120)   -0.5 ~= cos(120)
	} -- was {{-0.7, -0.7},{-0.7, 0.7},{0.7, -0.7},{0.7, 0.7},{0, 0}} ie. X
	meld(data.raw["recipe"]["destroyer-capsule"], {
		energy_required = 18,
		ingredients = meld.overwrite{
			{ type="item", name="steel-plate", amount=4 },
			{ type="item", name="processing-unit", amount=1 },
			{ type="item", name="supercapacitor", amount=2 }, -- supercapacitor since it has a electric attack, and to help science
			{ type="item", name="distractor-capsule", amount=4 },
		}
	})
	meld(data.raw["technology"]["destroyer"], {
		prerequisites = meld_helper.add_or_assign{"electromagnetic-plant"}
	})
end
--#endregion

--#region Recycling

-- dead-<bot>-recycling: copy of the capsule recycling with capsules swapped for wrecks
-- must run after the recycler generated the recycling recipes (its data-updates)
local function dead_bot_recycling()
	for name, hostile_name in pairs(const.BOT_NAMES) do
		local real_recyc = data.raw["recipe"][name.."-capsule-recycling"]
		local auto_recyc = data.raw["recipe"]["dead-"..name.."-recycling"]

		local dead_recyc = meld(table.deepcopy(real_recyc), {
			name = auto_recyc.name,
			-- item to recycle is not craftable and has no autoplace, so maybe game thinks it's not obtainable, so does not show filter or signals
			-- and shows as red in factoriopedia, this fixes that
			flags = meld.overwrite{ "always-show" },
			ingredients = meld.overwrite{{ type="item", name="dead-"..name, amount=1 }},
			icons = auto_recyc.icons,
			localised_name = auto_recyc.localised_name,
			enabled = true,
		})
		for _,v in pairs(dead_recyc.results) do
			local n = v.name --[[@as string]]
			if v.type == "item" and n:find("-capsule") then
				v.name = "dead-"..n:gsub("-capsule", "")
			end
		end
		data.raw["recipe"]["dead-"..name.."-recycling"] = dead_recyc
	end
end
--#endregion

--#region Final fixes: render layers, bullet trails

-- Render layers around the vault's front wall (vault_ruin.lua, drawn by the vault at "air-object"; "smoke" flickered when zoomed out), which hides emerging drones (projectiles, always "projectile")
-- order: object (buildings) < explosion < projectile < smoke < air-object (drones), possibly sorted by position within a layer (seemingly not for projectiles though)
--  beams (default "projectile"), beam explosions (bullet-trails tracers) and robot gunshots (source_effects) -> "air-object", so attacks draw over the wall like the drones
--  dying particles (default "object", hidden behind buildings) -> "projectile": over buildings and the death explosion, behind the wall like the explosion
-- in place for everything using these prototypes, final_fixes to include other mods; must run before harvestable_drones_quality_resource (copies the dying particles)
local AIR_LAYER = "air-object"
local DYING_PARTICLE_LAYER = "projectile"

local function as_list(t)
	if t == nil then return {} end
	if t.type then return {t} end -- single item, not array
	return t
end

---@param effects table? TriggerEffect
---@param explosion_layer string?
---@param particle_layer string?
local function set_effects_layer(effects, explosion_layer, particle_layer)
	for _,eff in pairs(as_list(effects)) do
		local explosion = (eff.type == "create-explosion" or eff.type == "create-entity") and data.raw["explosion"][eff.entity_name]
		local particle = eff.type == "create-particle" and data.raw["optimized-particle"][eff.particle_name]
		if explosion and explosion_layer then
			explosion.render_layer = explosion_layer
		elseif particle and particle_layer then
			particle.render_layer = particle_layer
		end
	end
end

---@param trigger table? Trigger
---@param explosion_layer string?
---@param particle_layer string?
local function set_trigger_source_layer(trigger, explosion_layer, particle_layer)
	for _,action in pairs(as_list(trigger)) do
		for _,delivery in pairs(as_list(action.action_delivery)) do
			set_effects_layer(delivery.source_effects, explosion_layer, particle_layer)
		end
	end
end

local function set_render_layers()
	for _,b in pairs(data.raw["beam"]) do
		if b.graphics_set and b.graphics_set.beam then b.graphics_set.beam.render_layer = AIR_LAYER end
	end
	for _,e in pairs(data.raw["explosion"]) do
		if e.beam then e.render_layer = AIR_LAYER end
	end
	for _,robot in pairs(data.raw["combat-robot"]) do
		local ammo_type = robot.attack_parameters and robot.attack_parameters.ammo_type
		set_trigger_source_layer(ammo_type and ammo_type.action, AIR_LAYER, AIR_LAYER)
		-- killed / expired
		set_effects_layer(robot.dying_trigger_effect, nil, DYING_PARTICLE_LAYER)
		set_trigger_source_layer(robot.destroy_action, nil, DYING_PARTICLE_LAYER)
	end
end

-- bullet-trails mod only adds tracers to ammo items, combat robots have their own ammo_type, so defenders had none
-- tracer = explosion with beam = true in target_effects (like the mod does for ammo), drawn from shooter to target
-- its explosions are defined in its data.lua, so they exist in final_fixes no matter the load order (no dependency needed)
local BULLET_TRAILS = {
	["fulgoran-defender"] = "bullet-beam-cyan-faint", -- matches the hostile defender tint
	default = "bullet-beam-white-faint", -- what the mod uses for unknown "bullet" ammo
}
local function add_bullet_trails()
	if not mods["bullet-trails"] then return end
	for name,robot in pairs(data.raw["combat-robot"]) do
		local ap = robot.attack_parameters
		local trail = BULLET_TRAILS[name] or BULLET_TRAILS.default
		if ap and ap.ammo_category == "bullet" and ap.ammo_type and data.raw["explosion"][trail] then
			local action = as_list(ap.ammo_type.action)[1]
			local delivery = action and as_list(action.action_delivery)[1]
			if delivery and delivery.type == "instant" then
				local effects = as_list(delivery.target_effects)
				delivery.target_effects = effects
				local has_trail = false
				for _,eff in pairs(effects) do
					if eff.entity_name and eff.entity_name:find("bullet-beam-", 1, true) then has_trail = true end
				end
				if not has_trail then
					table.insert(effects, { type = "create-explosion", entity_name = trail })
				end
			end
		end
	end
end

--#endregion

function combat_robots.data()
	hostile_bot_copies()
	emerge_projectiles()
	--if const.BUFFED_DRONES then
		balance_hostile_bots()
	--end
	if const.HARVESTABLE_BOTS then
		capsule_recipes()
		harvestable_drones()
	end
end

function combat_robots.data_updates()
	if const.HARVESTABLE_BOTS then
		dead_bot_recycling()
	end
end

function combat_robots.final_fixes()
	add_bullet_trails()
	set_render_layers()
	if const.HARVESTABLE_BOTS then
		harvestable_drones_quality_resource()
	end
end

return combat_robots
