--Maybe be related? https://github.com/justarandomgeek/vscode-factoriomod-debug/issues/178
---@diagnostic disable-next-line: duplicate-doc-alias
---@alias LocalisedString {[1]:string, [integer]:LocalisedString} or ---@alias LocalisedString any

local const = {}
const.MOD_NAME = "hexcoder-fulgoran-drones"
const.MOD_DIR = "__"..const.MOD_NAME.."__"
const.PRINT_PREFIX = "[Vault Drones] " -- prefix for all prints and log lines of this mod

---- Startup settings
const.DEBUG = settings.startup[const.MOD_NAME.."-debug"].value --[[@as boolean]]
const.PROFILE = false -- time every mod function and event handler, /vaults-profile writes the report (control/profiling.lua)
const.VAULT_DEFENSE_RADIUS = settings.startup[const.MOD_NAME.."-vault-defense-radius"].value --[[@as number]]
const.INF_SCRAP_ENABLED = settings.startup[const.MOD_NAME.."-inf-scrap"].value --[[@as boolean]]
-- infinite_depletion_amount of infinite-scrap: each depletion removes this much amount, so depth is reached this many times faster
-- example: 20M vault patch, minimum is 20% of initial, so 16M drainable
-- 24 big drills: 2.5 speed / 0.5s scrap mining time = 5 ops/s each = 120 ops/s, * 50% drain = 60 depletion/s = 3600/m = 216k/h
-- 16M / 200k/h = ~80h to minimum
const.INF_DEPLETION_RATE = settings.startup[const.MOD_NAME.."-inf-depletion-rate"].value --[[@as integer]]
const.HARVESTABLE_BOTS = settings.startup[const.MOD_NAME.."-dead-bot-resource"].value --[[@as boolean]]
--const.BUFFED_DRONES = settings.startup[const.MOD_NAME.."-buff-drones"].value --[[@as boolean]]
const.NERF_TURRETS = settings.startup[const.MOD_NAME.."-nerf-turret-turn"].value --[[@as boolean]]
const.ALLOW_DRILLS_WITHOUT_ORE = settings.startup[const.MOD_NAME.."-drills-without-ore"].value --[[@as boolean]]

---- Hardcoded settings, some of these could be made settings

-- expired drones (time_to_live ran out, destroy_action) leave dead-<bot> wrecks like killed ones (dying_trigger_effect)
-- off: expired drones drop the vanilla remnants, wrecks only pile up where drones were actually killed
-- you have to kill them, this avoids bot buildup on vaults without turrets
const.EXPIRED_DRONES_HARVESTABLE = false
-- drones fly back into the vault shaft before their time_to_live runs out, so they don't expire
const.DRONES_TRY_TO_RETURN = true

---- Bot Movement
const.RETURN_TIME = 8*60

---- Polling periods
const.ORE_POLL_PERIOD = 60*10
-- on_nth_tick periods, must differ from each other or event handlers overwrite each other (checked with assert)
const.GUI_UPDATE_PERIOD = 30
const.GUI_FAST_UPDATE_PERIOD = 4
const.DRILL_CONNECTION_UPDATE_PERIOD = 5*60 -- also does fake surface cleanup
const.ALERT_UPDATE_PERIOD = 6*60 -- custom alerts expire after ~600 ticks, refresh within that period
const.REPAIR_POLL_LIMIT = 5 -- max per tick

----

const.BOT_RESOURCE_QUALITY_BADGES = true
-- render layer of the wreck resources' stateless_visualisation (prototypes/combat_robots.lua)
-- "higher-object-under": above all buildings (and players, belts), below the vault front wall and flying drones ("air-object")
-- "object": sorted by y with buildings, like a building, so only covers the drill's upper part
const.BOT_RESOURCE_LAYER = "object"

----
const.SCRAP_TYPES = {"scrap", "infinite-scrap"} -- infinite-scrap always defined, hidden if inf scrap is off
-- inf scrap is a hard toggle and vault islands get converted on load, so ore tracking only looks at this type
-- both types (SCRAP_TYPES) only in the conversion code and when reading fake fulgora
const.ACTIVE_SCRAP = const.INF_SCRAP_ENABLED and "infinite-scrap" or "scrap"

const.VAULT_NAME = "fulgoran-ruin-vault"
const.WAYPOINT = const.MOD_NAME.."-waypoint"
const.WAVE_SIGNAL_CC = const.MOD_NAME.."-wave-signal-cc"

--const.DRONES = {
--	"fulgoran-defender",
--	"fulgoran-distractor",
--	"fulgoran-destroyer",
--}
const.BOT_NAMES = {
	["defender"]="fulgoran-defender",
	["distractor"]="fulgoran-distractor",
	["destroyer"]="fulgoran-destroyer",
}
const.IS_DRONE = {
	["fulgoran-defender"] = true,
	["fulgoran-distractor"] = true,
	["fulgoran-destroyer"] = true,
}

const.DRONE_FORCE = "enemy-fulgoran-drones"

-- restrict buildings being attacked to drills, assemblers and military targets, leave inserters, trains, roboports etc alone,
-- so repair and defense can be safely automated
const.TARGETS = {
	"mining-drill",
	"assembling-machine", "furnace",
	"radar",
	--"roboport" -- dont want to be disabled, but can't be anyway?
	--"lab",
	--"inserter", "pump",
	--"lamp", "arithmetic-combinator", "decider-combinator", "selector-combinator",
	"ammo-turret", "electric-turret",
}
const.IS_TARGET = {}
for _,type in pairs(const.TARGETS) do
	const.IS_TARGET[type] = true
end

----
const.VAULT_SHAFT_CENTER = {x=-0.25, y=0.25} -- shaft visually is an ellipse and not perfectly centered
const.VAULT_SHAFT_RADIUS = 4.1
const.VAULT_SPAWN_RADIUS = 3.75
const.VAULT_SHAFT_ELLIPSE_K = 0.7 -- shaft is an ellipse, due to perspective

const.BOT_FLOAT_HEIGHT = 0.9 -- bots are rendererd higher than their actual y position, need to account for when spawning

const.EMERGE_PROJECTILES = {
	["fulgoran-defender"  ] = "hexcoder-defender-emerge",
	["fulgoran-distractor"] = "hexcoder-distractor-emerge",
	["fulgoran-destroyer" ] = "hexcoder-destroyer-emerge",
}

if const.DRONES_TRY_TO_RETURN then
	const.DESCEND_PROJECTILES = {
		["fulgoran-defender"  ] = "hexcoder-defender-descend",
		["fulgoran-distractor"] = "hexcoder-distractor-descend",
		["fulgoran-destroyer" ] = "hexcoder-destroyer-descend",
	}
end

const.EMERGE_TOP_SPEEDS = {
	["fulgoran-defender"] = 4,
	["fulgoran-distractor"] = 3,
	["fulgoran-destroyer"] = 3.6,
}
const.DESCEND_TOP_SPEEDS = {
	["fulgoran-defender"] = 4*1.5,
	["fulgoran-distractor"] = 3*1.5,
	["fulgoran-destroyer"] = 3.6*1.5,
}

const.DRONE_TINT = {
	["fulgoran-defender"  ] = {0.29, 0.64, 0.82},
	["fulgoran-distractor"] = {0.57, 0.78, 0.21},
	["fulgoran-destroyer" ] = {0.85, 0.25, 0.14},
}
--const.DRONE_CORPSE = {
--	["fulgoran-defender"  ] = "defender-remnant",
--	["fulgoran-distractor"] = "distractor-remnant",
--	["fulgoran-destroyer" ] = "destroyer-remnant",
--}

---- quality LUTs
function const.set_quality_luts() -- require("const") only runs once for all data stages, call this at start of data-updates or final-fixes to get modded qualities created in other mods
	const.QUALITY_IDS = {}
	do -- HACK: quality names in data and control, note that modded qualities may cause us to get different results in data/data-update/data-final-fixes
		local qname = "normal" ---@type string?
		repeat
			table.insert(const.QUALITY_IDS, qname)
			
			local q = prototypes and prototypes.quality[qname] or data.raw["quality"][qname]
			qname = q.next and (prototypes and q.next.name or q.next) or nil
		until qname == nil
	end
	const.MAX_QUALITY_ID = #const.QUALITY_IDS

	local function quality_variants_table(name)
		local tbl = {}
		for _,qn in pairs(const.QUALITY_IDS) do
			tbl[qn] = name.."-"..qn
		end
		return tbl
	end
	const.DRONE_DYING_PARTICLE = {
		["fulgoran-defender"  ] = quality_variants_table("fulgoran-defender-dying-particle"),
		["fulgoran-distractor"] = quality_variants_table("fulgoran-distractor-dying-particle"),
		["fulgoran-destroyer" ] = quality_variants_table("fulgoran-destroyer-dying-particle"),
	}

	local function quality_levels(tbl, name)
		local from_level = {}
		tbl[name] = { level=1, from_level=from_level }
		from_level[1] = name -- normal without suffix
		for i=2,#const.QUALITY_IDS do
			local n = name.."-"..const.QUALITY_IDS[i] -- others get <name>-uncommon and so on
			tbl[n] = { level=i, from_level=from_level }
			from_level[i] = n
		end
	end
	const.DRONE_RES_QUALITY_TABLE = {}
	quality_levels(const.DRONE_RES_QUALITY_TABLE, "dead-defender")
	quality_levels(const.DRONE_RES_QUALITY_TABLE, "dead-distractor")
	quality_levels(const.DRONE_RES_QUALITY_TABLE, "dead-destroyer")

	const.DRONE_RES_ALL_NAMES = {}
	for name,v in pairs(const.DRONE_RES_QUALITY_TABLE) do
		table.insert(const.DRONE_RES_ALL_NAMES, name)
	end
end

return const
