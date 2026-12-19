local const = require("const")
local meld = require("__core__.lualib.meld")
local myutil = require("lib.myutil")

local misc = {}

function misc.data()
	-- vault gui threat counter (control/gui.lua ALIVE_FONT), "scenario-message-dialog" family is IBM Plex Mono, no font file needed
	data:extend{
		{type="font", name=const.MOD_NAME.."-counter", from="scenario-message-dialog", size=32},
		-- left click on a vault pins its gui (control/gui.lua on_pin_input), linked controls don't show in the controls settings
		{type="custom-input", name=const.MOD_NAME.."-pin-vault", key_sequence="", linked_game_control="open-gui", consuming="none"},
	}

	-- hidden constant combinator wired to roboports and radars, outputs the wave signal (wave circuit signal setting)
	local cc = meld(table.deepcopy(data.raw["constant-combinator"]["constant-combinator"]), {
		name = const.WAVE_SIGNAL_CC,
		flags = meld.overwrite{"not-on-map", "not-rotatable", "not-flammable", "not-repairable",
			"not-deconstructable", "not-blueprintable", "no-copy-paste", "not-upgradable",
			"not-in-kill-statistics", "not-in-made-in", "hide-alt-info",
			"no-automated-item-removal", "no-automated-item-insertion"},
		hidden = true,
		minable = meld.delete(),
		corpse = meld.delete(),
		dying_explosion = meld.delete(),
		damaged_trigger_effect = meld.delete(),
		fast_replaceable_group = meld.delete(),
		next_upgrade = meld.delete(),
		open_sound = meld.delete(),
		close_sound = meld.delete(),
		impact_category = meld.delete(),
		working_sound = meld.delete(),
		sprites = meld.delete(),
		activity_led_sprites = meld.delete(),
		activity_led_light = meld.delete(),
		water_reflection = meld.delete(),
		collision_box = meld.delete(),
		collision_mask = meld.overwrite{layers = {}},
		selection_box = meld.overwrite{{0,0}, {0,0}},
		selectable_in_game = false,
		draw_circuit_wires = false,
	})
	data:extend{cc}
end

function misc.data_updates()
	-- for disable_on_damage to work
	for _,type in pairs(const.TARGETS) do
		for _,e in pairs(data.raw[type]) do
			e.allow_run_time_change_of_is_military_target = true
		end
	end

	-- allow all drills to be placed on spots without ore so we can actually build mining setups that catch dead bots
	if const.ALLOW_DRILLS_WITHOUT_ORE then
		for _,drill in pairs(data.raw["mining-drill"]) do
			if myutil.list_contains(drill.resource_categories, "basic-solid") then -- not pumpjack
				drill.require_resources_to_place = false
				--drill.filter_count = 5 -- test, could fix our bots not getting mined fast enough problem, but users will see script setting filters and can't automate it themselves via circuits either (no circuit set filter option on drills)
			end
		end
	end

	if const.NERF_TURRETS then
		-- was 0.015   0.0025 -> very slow against biters (esp turret nests that get surrounded)
		data.raw["ammo-turret"]["gun-turret"].rotation_speed = 0.005 -- was 0.015
		data.raw["electric-turret"]["laser-turret"].rotation_speed = 0.007 -- was 0.01   0.004
	end

	-- rocket scorchmarks: with many rocket turrets they turned the whole vault island uniform brown and covered the scrap and wrecks
	-- own copies so only rockets change, other explosions keep the vanilla scorchmarks
	--  final_render_layer below "resource" (vanilla "ground-patch-higher2", resources have a fixed layer above it), "decals" like biter corpse ground patches
	for proj_name, scorchmark_name in pairs{["rocket"]="small-scorchmark-tintable", ["explosive-rocket"]="medium-scorchmark-tintable"} do
		local scorchmark = table.deepcopy(data.raw["corpse"][scorchmark_name])
		scorchmark.name = "rocket-"..scorchmark_name
		scorchmark.final_render_layer = "decals"
		-- the visible mark is the ground_patch, drawn on ground_patch_render_layer (default "ground-patch", above "resource"), not on final_render_layer
		scorchmark.ground_patch_render_layer = "decals"
		scorchmark.time_before_removed = 90*60
		scorchmark.time_before_shading_off = 45*60
		-- rockets create them with check_buildability = true, stops the scorchmark spam
		-- half the vanilla collision box (small 3x3, medium 5x5), so marks can still overlap up to half and don't leave visible gaps
		scorchmark.collision_box = {{scorchmark.collision_box[1][1] / 2, scorchmark.collision_box[1][2] / 2}, {scorchmark.collision_box[2][1] / 2, scorchmark.collision_box[2][2] / 2}}
		scorchmark.collision_mask.not_colliding_with_itself = false
		data:extend{scorchmark}

		local found = false
		for _,effect in pairs(data.raw["projectile"][proj_name].action.action_delivery.target_effects) do
			if effect.type == "create-entity" and effect.entity_name == scorchmark_name then
				effect.entity_name = scorchmark.name
				found = true
			end
		end
		assert(found, "no "..scorchmark_name.." in "..proj_name)
	end
end

return misc
