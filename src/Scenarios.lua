--[[
	Scenarios - DelveClash screens for the Interativo mode.

	Screens: how to open each UI that is not reachable from the HUD (ProximityPrompts,
	modals...). They call the game's own controller functions inside the sandbox, so
	the real UI code runs; editing the UI in Studio needs no change here.

	Stubs: the fake server. Each one answers a <System>Action remote like the real
	service would, building the payload with the same Config functions
	(MerchantConfig.GenerateRotation, StoreConfigs.GenerateDailyStock...), so the
	data is always values that can exist in the game. Purchases are simulated.

	Stub signature: Stubs.<RemoteName>(sb, mode, ...) where mode is "fire" or "invoke".
]]

local Scenarios = {}

local ReplicatedStorage = game:GetService("ReplicatedStorage")

-- helpers ---------------------------------------------------------------------

local function config(sb, name)
	return sb:Require(ReplicatedStorage.Config[name])
end

-- a client module by its path under PlayerScripts.Controllers, e.g. "ClanController.ClanUI"
local function controller(sb, path)
	local node = sb.PlayerScripts:FindFirstChild("Controllers")
	for part in path:gmatch("[^%.]+") do
		node = node and node:FindFirstChild(part)
	end
	assert(node, "módulo não encontrado: " .. path)
	return sb:Require(node)
end

local function reply(sb, remote, ...)
	sb:GetRemote(remote).OnClientEvent:Fire(...)
end

local function alert(sb, text, kind)
	reply(sb, "ShowAlert", text, kind or "POSITIVE", 3)
end

-- per-sandbox state of the fake server (stock bought, quests claimed, daily day...)
local states = setmetatable({}, { __mode = "k" })
local function state(sb)
	states[sb] = states[sb] or { merchant = {}, daily = { day = 5, canClaim = true }, quests = {} }
	return states[sb]
end

-- fake player / clan data
local FAKE_NAMES = { "MinerMax", "Crystal_Queen", "xXDiggerXx", "PickaxePro", "LavaLord", "GemHunter2010", "RockSolid", "Obsidian_Ana" }

local function fakeClan(sb, isLeader)
	local members = {}
	local me = tostring(sb.Player.UserId)
	members[me] = { Rank = isLeader and "Leader" or "Member", JoinedAt = os.time() - 86400 * 20, LastDailyLogin = os.time() }
	for i, _ in FAKE_NAMES do
		members[tostring(1000 + i)] = { Rank = (not isLeader and i == 1) and "Leader" or "Member", JoinedAt = os.time() - 86400 * i, LastDailyLogin = os.time() - 3600 * i }
	end
	return {
		Id = "fake-clan",
		Name = "Diamond Diggers",
		ColorIndex = 3,
		Owner = isLeader and sb.Player.UserId or 1001,
		CreatedAt = os.time() - 86400 * 45,
		Members = members,
		Perks = { ExtraSlots = 5, FasterCrafting = true },
		EventChecks = 2,
		LastEventDay = "",
		LastEventWeek = "",
		LastRename = 0,
		OnlineMembers = {},
	}
end

local function fakeClanList()
	local list = {}
	local names = { "Diamond Diggers", "The Deep Ones", "Lava Lords", "Pickaxe Squad", "A Very Long Clan Name Here", "Gems" }
	for i, name in names do
		table.insert(list, {
			Id = "clan-" .. i,
			Name = name,
			ColorIndex = (i % 6) + 1,
			Owner = 1000 + i,
			MemberCount = 20 - i * 2,
			OnlineCount = 6 - i,
			MaxMembers = 20,
		})
	end
	return list
end

-- fake server -----------------------------------------------------------------

local function merchantData(sb, shopId, offset)
	local MerchantConfig = config(sb, "MerchantConfig")
	local shop = MerchantConfig.GetShopConfig(shopId)
	local st = state(sb).merchant
	local key = tostring(shopId)
	if not st[key] or offset then
		local seed = MerchantConfig.GetRotationSeed(shopId) + (offset or 0)
		st[key] = MerchantConfig.GenerateRotation(seed, shopId)
	end
	return {
		Stock = st[key],
		NextRotation = MerchantConfig.GetNextRotationTime(shopId),
		MerchantId = shopId,
		ShopTitle = shop.Name,
	}
end

local function dailyData(sb)
	local d = state(sb).daily
	local currentDay = ((d.day - 1) % 30) + 1
	local startDay = math.floor((currentDay - 1) / 7) * 7 + 1
	if currentDay > 28 then
		startDay = 24
	end
	return {
		AbsoluteDay = 20000 + d.day,
		CurrentDay = currentDay,
		StartDay = startDay,
		RewardIndex = currentDay - startDay + 1,
		CanClaim = d.canClaim,
		LastClaimDay = 20000 + d.day - 1,
		NextClaimTime = os.time() + (d.canClaim and 0 or 3600 * 5),
	}
end

local function questsData(sb)
	local QuestsConfig = config(sb, "QuestsConfig")
	local claimed = state(sb).quests
	local function build(category, seed, count)
		local list = {}
		for i, q in QuestsConfig.GetQuestsForSeed(category, seed, count, 0) do
			-- a mix of states: done + claimed, done, half way, not started
			local progress = ({ q.Target, q.Target, math.floor(q.Target / 2), 0, math.floor(q.Target / 3) })[i] or 0
			table.insert(list, {
				Id = q.Id,
				Category = q.Category,
				Title = q.Title,
				Description = q.Description,
				Target = q.Target,
				Progress = progress,
				Claimed = claimed[q.Id] or i == 1,
				Rewards = q.Rewards,
			})
		end
		return list
	end
	local now = workspace:GetServerTimeNow()
	return {
		DailyQuests = build("DAILY", QuestsConfig.GetDailySeed(), QuestsConfig.DAILY_QUEST_COUNT),
		WeeklyQuests = build("WEEKLY", QuestsConfig.GetWeeklySeed(), QuestsConfig.WEEKLY_QUEST_COUNT),
		DailyResetTime = now + QuestsConfig.GetSecondsUntilDailyReset(),
		WeeklyResetTime = now + QuestsConfig.GetSecondsUntilWeeklyReset(),
	}
end

Scenarios.Stubs = {
	MerchantAction = function(sb, _, action, shopId, itemName)
		if action == "GetData" then
			reply(sb, "MerchantAction", "UpdateData", merchantData(sb, shopId))
		elseif action == "Restock" then
			reply(sb, "MerchantAction", "MerchantFeedback", "Restocked! (simulado)", "POSITIVE")
			reply(sb, "MerchantAction", "UpdateData", merchantData(sb, shopId, math.random(1, 9999)))
		elseif action == "BuyMerchant" then
			local data = merchantData(sb, shopId)
			local entry = data.Stock[itemName]
			if entry and (entry.Quantity or 0) > 0 then
				entry.Quantity -= 1
				reply(sb, "MerchantAction", "MerchantFeedback", "Comprou " .. tostring(itemName) .. " (simulado)", "POSITIVE")
			else
				reply(sb, "MerchantAction", "MerchantFeedback", "Out of Stock!", "ERROR")
			end
			reply(sb, "MerchantAction", "UpdateData", data)
		end
	end,

	StoreAction = function(sb, _, action, storeId)
		if action == "GetData" then
			local StoreConfigs = config(sb, "StoreConfigs")
			local seed = StoreConfigs.GetDailySeed()
			reply(sb, "StoreAction", "Update", storeId, {
				Tickets = 750,
				DailySeed = seed,
				LastTicketPlayDay = seed,
				PlayDaySeconds = 1200,
				Stock = StoreConfigs.GenerateDailyStock(sb.Player.UserId, seed),
				Reserved = {},
				Has2xTicketsPass = false,
			})
		elseif action ~= nil then
			alert(sb, tostring(action) .. " (simulado)")
		end
	end,

	DailyRewards = function(sb, _, action)
		local d = state(sb).daily
		if action == "Claim" and d.canClaim then
			d.canClaim = false
			alert(sb, "Recompensa do dia " .. d.day .. " resgatada (simulado)")
		end
		reply(sb, "DailyRewards", "UpdateData", dailyData(sb))
	end,

	QuestsAction = function(sb, _, action, questId)
		if action == "Claim" and questId then
			state(sb).quests[questId] = true
			alert(sb, "Quest reward claimed! (simulado)")
		end
		reply(sb, "QuestsAction", "UpdateData", questsData(sb))
	end,

	ClanAction = function(sb, _, action)
		if action == "RequestSync" then
			reply(sb, "ClanAction", "Update", state(sb).clan)
		elseif action ~= nil then
			alert(sb, "Clan: " .. tostring(action) .. " (simulado)")
		end
	end,
}

-- screens ---------------------------------------------------------------------
-- Open(sb) runs inside the sandbox; errors show in the window log.

Scenarios.Screens = {
	{ Name = "Gem Shop", Open = function(sb)
		controller(sb, "GemShopController").Show(true)
	end },
	{ Name = "Merchant", Open = function(sb)
		controller(sb, "MerchantController").Open("General")
	end },
	{ Name = "Ticket Shop", Open = function(sb)
		controller(sb, "StoreController").Open("TicketShop")
	end },
	{ Name = "Starter Pack", Open = function(sb)
		controller(sb, "TutorialController.StarterPackOffer").Show()
	end },
	{ Name = "Plus (boas-vindas)", Open = function(sb)
		controller(sb, "PlusWelcomeModal").Show()
	end },
	{ Name = "Daily Rewards (pode resgatar)", Open = function(sb)
		local d = state(sb).daily
		d.day, d.canClaim = 5, true
		controller(sb, "DailyRewardsController").Open()
		reply(sb, "DailyRewards", "UpdateData", dailyData(sb))
	end },
	{ Name = "Daily Rewards (já resgatou)", Open = function(sb)
		local d = state(sb).daily
		d.day, d.canClaim = 12, false
		controller(sb, "DailyRewardsController").Open()
		reply(sb, "DailyRewards", "UpdateData", dailyData(sb))
	end },
	{ Name = "Quests", Open = function(sb)
		controller(sb, "QuestsController").Open()
	end },
	{ Name = "Roleta (Spin Wheel)", Open = function(sb)
		controller(sb, "SpinWheelController").Open()
	end },
	{ Name = "Leilão", Open = function(sb)
		controller(sb, "AuctionController").Show(true)
	end },
	{ Name = "Clã: sem clã", Open = function(sb)
		state(sb).clan = nil
		local ClanUI = controller(sb, "ClanController.ClanUI")
		ClanUI.OpenHubMenu({
			CurrentClan = nil,
			Candidates = {},
			IsLeader = false,
			onCreate = function()
				ClanUI.OpenCreationMenu(config(sb, "ClanConfig").TeamColors, "Preview's Clan", function() end, function() end)
			end,
			onFindClans = function()
				ClanUI.OpenClanBrowser(fakeClanList(), function() end, function() end)
			end,
		})
	end },
	{ Name = "Clã: líder", Open = function(sb)
		local clan = fakeClan(sb, true)
		state(sb).clan = clan
		reply(sb, "ClanAction", "Update", clan)
		controller(sb, "ClanController.ClanUI").OpenHubMenu({
			CurrentClan = clan,
			Candidates = {},
			IsLeader = true,
			ClanName = clan.Name,
			onKick = function() end,
			onLeave = function() end,
			onDisband = function() end,
			onRename = function() end,
			onInvite = function() end,
		})
	end },
	{ Name = "Clã: membro", Open = function(sb)
		local clan = fakeClan(sb, false)
		state(sb).clan = clan
		reply(sb, "ClanAction", "Update", clan)
		controller(sb, "ClanController.ClanUI").OpenHubMenu({
			CurrentClan = clan,
			Candidates = {},
			IsLeader = false,
			ClanName = clan.Name,
			onLeave = function() end,
			onInvite = function() end,
		})
	end },
	{ Name = "Clã: criar", Open = function(sb)
		controller(sb, "ClanController.ClanUI").OpenCreationMenu(config(sb, "ClanConfig").TeamColors, "Preview's Clan", function() end, function() end)
	end },
	{ Name = "Clã: procurar", Open = function(sb)
		controller(sb, "ClanController.ClanUI").OpenClanBrowser(fakeClanList(), function() end, function() end)
	end },
	{ Name = "Alerta (teste de texto)", Open = function(sb)
		alert(sb, "Este é um alerta de teste bem comprido para ver a quebra de linha no celular", "POSITIVE")
	end },
}

return Scenarios
