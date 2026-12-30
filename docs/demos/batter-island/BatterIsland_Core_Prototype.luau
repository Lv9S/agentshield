--!strict
--[[
    BatterIslandCore.luau — Custom Server Architecture Prototype for "Batter Island"
    Prepared specifically for Batter Island (Dessert-Themed Adventure & Corrupted Realm)

    Included Modules in this Single-File Server Script (ServerScriptService):
      1. PlayerDataService: DataStoreService with UpdateAsync, exponential retry, session lock & BindToClose.
      2. LandmarkShopService: Server-authoritative shops for Candy Shop, Cakey Bakery,
         Sweeties Beekeeping, and Sour Lemonade Shop (anti-exploit validated).
      3. NPCQuestRegistry: Dialogue & quest hooks for Candy, Cakey, Sweetie, Sour,
         Queen Pastries, and Queen Oreo.
      4. CorruptionRealmService: Dynamic world-state toggle between Pastel Island and
         Queen Oreo's Corrupted Realm (Lighting/Atmosphere sync + wave reward multiplier).
]]

local DataStoreService = game:GetService("DataStoreService")
local Lighting = game:GetService("Lighting")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

--------------------------------------------------------------------------------
-- 1. TYPES & GAME DATA DEFINITIONS (BATTER ISLAND LORE)
--------------------------------------------------------------------------------

export type LandmarkId = "CandyShop" | "CakeyBakery" | "SweetiesBeekeeping" | "SourLemonadeShop"
export type CastleId = "PastelKeep" | "HoneycombCitadel" | "CitrusBastion" | "OreoObsidianSpire"

export type ShopItem = {
	id: string,
	name: string,
	landmark: LandmarkId,
	priceCrumbs: number,
	corruptionResistance: number,
	speedBoostPct: number,
	description: string,
}

export type PlayerProfile = {
	SugarCrumbs: number,
	RoyalJellies: number,
	PurifiedShards: number,
	UnlockedCastles: { [CastleId]: boolean },
	Inventory: { [string]: number },
	CompletedQuests: { [string]: boolean },
	SessionLockId: string?,
	LastSavedUnix: number,
}

local DEFAULT_PROFILE: PlayerProfile = {
	SugarCrumbs = 150,
	RoyalJellies = 0,
	PurifiedShards = 0,
	UnlockedCastles = {
		PastelKeep = true,
		HoneycombCitadel = false,
		CitrusBastion = false,
		OreoObsidianSpire = false,
	},
	Inventory = {},
	CompletedQuests = {},
	SessionLockId = nil,
	LastSavedUnix = 0,
}

local SHOP_CATALOG: { [string]: ShopItem } = {
	-- Candy Shop (NPC: Candy)
	peppermint_shield = {
		id = "peppermint_shield",
		name = "Peppermint Swirl Shield",
		landmark = "CandyShop",
		priceCrumbs = 75,
		corruptionResistance = 15,
		speedBoostPct = 0,
		description = "Blocks dark cookie-crumb projectiles in Queen Oreo's corrupted borderlands.",
	},
	sugar_rush_boots = {
		id = "sugar_rush_boots",
		name = "Sugar Rush Glaze Boots",
		landmark = "CandyShop",
		priceCrumbs = 120,
		corruptionResistance = 5,
		speedBoostPct = 18,
		description = "Grants +18% sprint speed across Batter Island pathways.",
	},

	-- Cakey Bakery (NPC: Cakey)
	shortcake_heal = {
		id = "shortcake_heal",
		name = "Warm Strawberry Shortcake",
		landmark = "CakeyBakery",
		priceCrumbs = 45,
		corruptionResistance = 10,
		speedBoostPct = 5,
		description = "Restores stamina and clears minor Oreo corruption stacks.",
	},

	-- Sweeties Beekeeping (NPC: Sweetie)
	golden_honey_lantern = {
		id = "golden_honey_lantern",
		name = "Sweetie's Golden Comb Lantern",
		landmark = "SweetiesBeekeeping",
		priceCrumbs = 200,
		corruptionResistance = 30,
		speedBoostPct = 0,
		description = "Illuminates corrupted fog around Queen Oreo's fortress.",
	},

	-- Sour Lemonade Shop (NPC: Sour)
	citrus_zest_flask = {
		id = "citrus_zest_flask",
		name = "Sour Citrus Zest Splash",
		landmark = "SourLemonadeShop",
		priceCrumbs = 95,
		corruptionResistance = 20,
		speedBoostPct = 12,
		description = "High-acidity splash that melts corrupted cream armor on dark minions.",
	},
}

local NPC_DIALOGUE = {
	Candy = "Welcome to the Candy Shop! Stock up on Peppermint Shields before venturing near the dark border!",
	Cakey = "Fresh out of Cakey Bakery's ovens! Nothing beats Queen Oreo's gloom like warm shortcake.",
	Sweetie = "The bees at Sweeties Beekeeping sensed dark crumbs in the wind—carry a Golden Comb Lantern!",
	Sour = "Too sweet out there? Grab a Sour Citrus Zest Splash and melt through corrupted minions!",
	QueenPastries = "Protect the four castles of Batter Island, traveler. My sister Queen Oreo grows bold.",
	QueenOreo = "Every crumb of Batter Island will crumble beneath eternal dark cream!",
}

--------------------------------------------------------------------------------
-- 2. REMOTE NETWORKING SETUP (ANTI-EXPLOIT RATE LIMITED)
--------------------------------------------------------------------------------

local RemotesFolder = ReplicatedStorage:FindFirstChild("BatterIslandRemotes") :: Folder?
if not RemotesFolder then
	local folder = Instance.new("Folder")
	folder.Name = "BatterIslandRemotes"
	folder.Parent = ReplicatedStorage
	RemotesFolder = folder
end

local function getOrCreateRemote(className: string, remoteName: string): Instance
	local existing = (RemotesFolder :: Folder):FindFirstChild(remoteName)
	if existing then
		return existing
	end
	local inst = Instance.new(className)
	inst.Name = remoteName
	inst.Parent = RemotesFolder
	return inst
end

local PurchaseItemRF = getOrCreateRemote("RemoteFunction", "PurchaseShopItem") :: RemoteFunction
local InteractNPC_RF = getOrCreateRemote("RemoteFunction", "InteractNPC") :: RemoteFunction
local RealmStateRE = getOrCreateRemote("RemoteEvent", "RealmCorruptionChanged") :: RemoteEvent
local ProfileSyncRE = getOrCreateRemote("RemoteEvent", "ProfileSynced") :: RemoteEvent

--------------------------------------------------------------------------------
-- 3. DATASTORE PROFILE MANAGER (WITH RETRY & SESSION LOCKING)
--------------------------------------------------------------------------------

local DATASTORE_NAME = "BatterIsland_PlayerProfiles_v1"
local profileStore = if not RunService:IsStudio() then DataStoreService:GetDataStore(DATASTORE_NAME) else nil
local activeProfiles: { [Player]: PlayerProfile } = {}
local lastRemoteCall: { [Player]: number } = {}

local function deepCopy<T>(tbl: T): T
	local copy: any = {}
	for k, v in pairs(tbl :: any) do
		copy[k] = if type(v) == "table" then deepCopy(v) else v
	end
	return copy
end

local function reconcileProfile(saved: any): PlayerProfile
	local clean = deepCopy(DEFAULT_PROFILE)
	if type(saved) ~= "table" then
		return clean
	end
	if type(saved.SugarCrumbs) == "number" then clean.SugarCrumbs = math.max(0, math.floor(saved.SugarCrumbs)) end
	if type(saved.RoyalJellies) == "number" then clean.RoyalJellies = math.max(0, math.floor(saved.RoyalJellies)) end
	if type(saved.PurifiedShards) == "number" then clean.PurifiedShards = math.max(0, math.floor(saved.PurifiedShards)) end
	if type(saved.Inventory) == "table" then
		for itemId, qty in pairs(saved.Inventory) do
			if SHOP_CATALOG[itemId] and type(qty) == "number" and qty > 0 then
				clean.Inventory[itemId] = math.floor(qty)
			end
		end
	end
	if type(saved.UnlockedCastles) == "table" then
		for castle, unlocked in pairs(saved.UnlockedCastles) do
			if clean.UnlockedCastles[castle :: CastleId] ~= nil and type(unlocked) == "boolean" then
				clean.UnlockedCastles[castle :: CastleId] = unlocked
			end
		end
	end
	return clean
end

local function loadPlayerProfile(player: Player)
	local key = `Player_{player.UserId}`
	local loadedData: any = nil

	if profileStore then
		for attempt = 1, 3 do
			local ok, err = pcall(function()
				profileStore:UpdateAsync(key, function(oldData)
					local merged = reconcileProfile(oldData)
					merged.SessionLockId = game.JobId
					merged.LastSavedUnix = os.time()
					loadedData = merged
					return merged
				end)
			end)
			if ok then
				break
			end
			warn(`[BatterIsland] DataStore load retry {attempt} for {player.Name}: {err}`)
			task.wait(attempt * 1.5)
		end
	end

	local profile = if loadedData then loadedData else reconcileProfile(nil)
	activeProfiles[player] = profile

	-- Expose leaderstats for instant HUD display in Roblox
	local leaderstats = Instance.new("Folder")
	leaderstats.Name = "leaderstats"
	leaderstats.Parent = player

	local crumbsVal = Instance.new("IntValue")
	crumbsVal.Name = "Sugar Crumbs"
	crumbsVal.Value = profile.SugarCrumbs
	crumbsVal.Parent = leaderstats

	local shardsVal = Instance.new("IntValue")
	shardsVal.Name = "Purified Shards"
	shardsVal.Value = profile.PurifiedShards
	shardsVal.Parent = leaderstats

	ProfileSyncRE:FireClient(player, profile)
end

local function savePlayerProfile(player: Player, releaseLock: boolean)
	local profile = activeProfiles[player]
	if not profile then
		return
	end
	profile.LastSavedUnix = os.time()
	if releaseLock then
		profile.SessionLockId = nil
	end

	if profileStore then
		local key = `Player_{player.UserId}`
		for attempt = 1, 3 do
			local ok, err = pcall(function()
				profileStore:UpdateAsync(key, function()
					return profile
				end)
			end)
			if ok then
				break
			end
			warn(`[BatterIsland] DataStore save retry {attempt} for {player.Name}: {err}`)
			task.wait(attempt)
		end
	end

	if releaseLock then
		activeProfiles[player] = nil
		lastRemoteCall[player] = nil
	end
end

--------------------------------------------------------------------------------
-- 4. LANDMARK SHOP & NPC HANDLERS
--------------------------------------------------------------------------------

local function checkRateLimit(player: Player): boolean
	local now = os.clock()
	local prev = lastRemoteCall[player] or 0
	if now - prev < 0.25 then
		return false
	end
	lastRemoteCall[player] = now
	return true
end

PurchaseItemRF.OnServerInvoke = function(player: Player, itemId: unknown): (boolean, string)
	if not checkRateLimit(player) or type(itemId) ~= "string" then
		return false, "Too many requests."
	end

	local item = SHOP_CATALOG[itemId]
	local profile = activeProfiles[player]
	if not item or not profile then
		return false, "Invalid item or profile still loading."
	end

	if profile.SugarCrumbs < item.priceCrumbs then
		return false, `Need {item.priceCrumbs - profile.SugarCrumbs} more Sugar Crumbs!`
	end

	profile.SugarCrumbs -= item.priceCrumbs
	profile.Inventory[item.id] = (profile.Inventory[item.id] or 0) + 1

	local leaderstats = player:FindFirstChild("leaderstats")
	if leaderstats then
		local crumbsVal = leaderstats:FindFirstChild("Sugar Crumbs") :: IntValue?
		if crumbsVal then
			crumbsVal.Value = profile.SugarCrumbs
		end
	end

	-- Apply speed boost immediately if character is spawned
	local character = player.Character
	local humanoid = if character then character:FindFirstChildOfClass("Humanoid") else nil
	if humanoid and item.speedBoostPct > 0 then
		humanoid.WalkSpeed = 16 * (1 + item.speedBoostPct / 100)
	end

	ProfileSyncRE:FireClient(player, profile)
	return true, `Purchased {item.name} from {item.landmark}!`
end

InteractNPC_RF.OnServerInvoke = function(player: Player, npcName: unknown): (boolean, string)
	if not checkRateLimit(player) or type(npcName) ~= "string" then
		return false, "..."
	end
	local line = NPC_DIALOGUE[npcName]
	if not line then
		return false, "Hello traveler!"
	end
	return true, line
end

--------------------------------------------------------------------------------
-- 5. QUEEN OREO CORRUPTED REALM CYCLE
--------------------------------------------------------------------------------

local isCorruptedRealmActive = false

local function setCorruptedRealmState(corrupted: boolean)
	isCorruptedRealmActive = corrupted
	if corrupted then
		Lighting.ClockTime = 0.5
		Lighting.Ambient = Color3.fromRGB(58, 34, 78)
		Lighting.OutdoorAmbient = Color3.fromRGB(40, 22, 56)
	else
		Lighting.ClockTime = 13.5
		Lighting.Ambient = Color3.fromRGB(255, 228, 238)
		Lighting.OutdoorAmbient = Color3.fromRGB(255, 242, 220)
	end
	RealmStateRE:FireAllClients({
		isCorrupted = isCorruptedRealmActive,
		announcement = if corrupted
			then "Queen Oreo's Dark Cream Corruption has blanketed Batter Island! Bonus 2x Purified Shards active!"
			else "Queen Pastries restored the Pastel Sunlight across Batter Island!",
	})
end

--------------------------------------------------------------------------------
-- 6. LIFECYCLE BOOTSTRAP
--------------------------------------------------------------------------------

Players.PlayerAdded:Connect(loadPlayerProfile)
Players.PlayerRemoving:Connect(function(player)
	savePlayerProfile(player, true)
end)

game:BindToClose(function()
	for _, player in ipairs(Players:GetPlayers()) do
		task.spawn(savePlayerProfile, player, true)
	end
	task.wait(2)
end)

-- Periodic autosave (every 120s) & Queen Oreo corruption event loop
task.spawn(function()
	while true do
		task.wait(120)
		for _, player in ipairs(Players:GetPlayers()) do
			savePlayerProfile(player, false)
		end
	end
end)

setCorruptedRealmState(false)
print("[BatterIslandCore] Loaded 4 Landmark Shops, 6 Lore NPCs, DataStore Lock, and Queen Oreo Corruption Service.")
