--[[
	DevicePreview - Roblox Studio plugin (module, loaded by DevicePreviewLoader)
	Shows the game's UI as it would look on another device, in a floating window
	(drag it to a second monitor).

	- Edit mode: previews StarterGui.
	- Play mode (client): mirrors the live PlayerGui (same texts, open screens...).
	The UI is cloned (scripts stripped) into a frame with the device's logical
	resolution, so Roblox's own engine redoes the layout for that screen.

	Interativo: instead of mirroring, the game's client UI code runs a second time
	(Sandbox.lua) inside the device screen, with fake data and a fake server, so
	every screen can be opened and clicked (purchases are simulated).

	Read-only: it never changes the game's instances.
]]


-- Called by the loader with the plugin and its widget; returns a cleanup used on reload.
return function(plugin: Plugin, widget: DockWidgetPluginGui, loadModule: (string) -> any)
	local RunService = game:GetService("RunService")
	local Players = game:GetService("Players")
	local UserInputService = game:GetService("UserInputService")

	-- Device profiles. Width/Height = LOGICAL resolution Roblox uses on that device
	-- (landscape). Calibrate them against real screenshots (see README).
	-- TopbarLeft/Right: where the game's topbar starts/ends, around Roblox's own buttons.
	-- Measured on real screenshots: PC 1080p (logo + menu/chat pill end at x=166) and a
	-- Moto G14 (one pill logo/chat/voice from x=52 to 184, 42 px tall; right margin 41).
	-- Core = how Roblox's buttons are drawn: "pc" or "touch". SideInset: notch / Dynamic Island.
	local PC = { TopInset = 58, SideInset = 0, TopbarLeft = 166, TopbarRight = 12, Core = "pc" }
	local TOUCH = { TopInset = 58, SideInset = 0, Core = "touch" }
	-- Touch: Roblox's pill starts 17 px inside the safe area and the game's topbar 150 px inside
	-- (Moto G14: safe inset 35 from the punch-hole camera -> pill at 52, topbar at 185, right end 41).
	local function profile(base, name, w, h, extra)
		local p = table.clone(base)
		p.Name, p.Width, p.Height, p.Touch = name, w, h, base == TOUCH
		for k, v in extra or {} do
			p[k] = v
		end
		if p.Touch then
			p.TopbarLeft = p.SideInset + 150
			p.TopbarRight = p.SideInset + 6
		end
		return p
	end
	local PROFILES = {
		profile(PC, "PC 1080p", 1920, 1080),
		profile(TOUCH, "Moto G9 Power", 800, 360, { SideInset = 35 }), -- punch-hole camera: estimated like the G14
		profile(TOUCH, "Moto G14", 914, 411, { SideInset = 35 }), -- measured: edge UI 33-38 px inside on both sides
		profile(TOUCH, "iPhone 14", 844, 390, { SideInset = 47 }),
		profile(TOUCH, "iPhone 16 Pro Max", 956, 440, { SideInset = 62 }),
		profile(TOUCH, "iPad 10.2 (9ª)", 1080, 810),
		profile(TOUCH, "iPad 10", 1180, 820),
		profile(TOUCH, "iPad mini 6", 1133, 744),
		profile(TOUCH, "iPad Pro 13", 1376, 1032),
		profile(TOUCH, "REDMAGIC Astra 2", 1200, 752),
		profile(TOUCH, "Galaxy Tab A9", 1005, 600),
		profile(TOUCH, "Galaxy Tab S9", 1280, 800),
	}

	local VERSION = "v0.16"
	local REFRESH_SECONDS = 2 -- mirror mode clones the whole PlayerGui: keep it rare

	local isRunning = RunService:IsRunning()
	widget.Title = "Device Preview " .. VERSION .. (isRunning and " (Play)" or "")
	widget.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
	local connections = {}

	-- The chosen profile is saved so the Play window starts with the one picked in Edit.
	local currentProfile = PROFILES[2]
	do
		local ok, saved = pcall(plugin.GetSetting, plugin, "Profile")
		for _, p in PROFILES do
			if ok and p.Name == saved then
				currentProfile = p
			end
		end
	end
	local paused = false

	-- Window layout: top bar + preview area
	local TOPBAR = 28

	local background = Instance.new("Frame")
	background.Size = UDim2.fromScale(1, 1)
	background.BackgroundColor3 = Color3.fromRGB(30, 30, 30)
	background.BorderSizePixel = 0
	background.Parent = widget

	local bar = Instance.new("Frame")
	bar.Size = UDim2.new(1, 0, 0, TOPBAR)
	bar.BackgroundColor3 = Color3.fromRGB(45, 45, 45)
	bar.BorderSizePixel = 0
	bar.ZIndex = 10
	bar.Parent = background

	local barLayout = Instance.new("UIListLayout")
	barLayout.FillDirection = Enum.FillDirection.Horizontal
	barLayout.Padding = UDim.new(0, 4)
	barLayout.VerticalAlignment = Enum.VerticalAlignment.Center
	barLayout.SortOrder = Enum.SortOrder.LayoutOrder
	barLayout.Parent = bar

	local function makeButton(text, order)
		local b = Instance.new("TextButton")
		b.AutomaticSize = Enum.AutomaticSize.X
		b.Size = UDim2.new(0, 0, 1, -6)
		b.BackgroundColor3 = Color3.fromRGB(70, 70, 70)
		b.TextColor3 = Color3.new(1, 1, 1)
		b.Font = Enum.Font.SourceSans
		b.TextSize = 15
		b.Text = "  " .. text .. "  "
		b.LayoutOrder = order
		b.ZIndex = 11
		b.Parent = bar
		return b
	end

	local area = Instance.new("Frame")
	area.Position = UDim2.fromOffset(0, TOPBAR)
	area.Size = UDim2.new(1, 0, 1, -TOPBAR)
	area.BackgroundTransparency = 1
	area.Parent = background

	-- The "device screen": logical size, scaled to fit the window.
	local screen = Instance.new("Frame")
	screen.AnchorPoint = Vector2.new(0.5, 0.5)
	screen.Position = UDim2.fromScale(0.5, 0.5)
	screen.BackgroundColor3 = Color3.new(1, 1, 1)
	screen.BorderSizePixel = 0
	screen.ClipsDescendants = true
	screen.Parent = area

	-- sky: deep blue on top, pale blue at the horizon
	local sky = Instance.new("UIGradient")
	sky.Rotation = 90
	sky.Color = ColorSequence.new(Color3.fromRGB(40, 110, 200), Color3.fromRGB(170, 215, 245))
	sky.Parent = screen

	-- Roblox's own topbar buttons (CoreGui, not in the game): drawn so the game's icons can be
	-- compared with them. PC: logo 44x44 at x=18 + menu/chat pill 96x44 at x=70.
	-- Touch: one pill logo/chat/voice 132x42 at x=52 (measured on a Moto G14).
	local core = Instance.new("Frame")
	core.Name = "RobloxCoreTopbar"
	core.BackgroundTransparency = 1
	core.Size = UDim2.fromOffset(200, 58)
	core.ZIndex = 1000
	core.Parent = screen
	local function corePill(x, y, w, h, text)
		local f = Instance.new("TextLabel")
		f.Position = UDim2.fromOffset(x, y)
		f.Size = UDim2.fromOffset(w, h)
		f.BackgroundColor3 = Color3.fromRGB(18, 18, 21)
		f.BackgroundTransparency = 0.1
		f.TextColor3 = Color3.new(1, 1, 1)
		f.Font = Enum.Font.BuilderSansBold
		f.TextSize = 20
		f.Text = text
		f.ZIndex = 1000
		local c = Instance.new("UICorner")
		c.CornerRadius = UDim.new(1, 0)
		c.Parent = f
		f.Parent = core
	end
	local function placeCore()
		core:ClearAllChildren()
		local p = currentProfile
		-- same row as TopbarPlus icons (top 12, 44 tall in a 58 inset): TopbarPlus aligns itself
		-- with these buttons in the real game, so they must share its row here too
		if p.Core == "touch" then
			corePill(p.SideInset + 17, 12, 132, 44, "R    ✉    ☊")
		else
			corePill(18, 12, 44, 44, "R")
			corePill(70, 12, 96, 44, "≡    ✉")
		end
	end

	-- Warning when the Play viewport is not the device's shape: UIs that place things
	-- from AbsoluteSize/AbsolutePosition (TutorialGuide...) were computed for that viewport.
	local warnLabel = Instance.new("TextLabel")
	warnLabel.AnchorPoint = Vector2.new(0, 1)
	warnLabel.Position = UDim2.fromScale(0, 1)
	warnLabel.Size = UDim2.new(1, -410, 0, 18)
	warnLabel.BackgroundTransparency = 1
	warnLabel.TextColor3 = Color3.fromRGB(255, 170, 60)
	warnLabel.TextXAlignment = Enum.TextXAlignment.Left
	warnLabel.Font = Enum.Font.SourceSansBold
	warnLabel.TextSize = 14
	warnLabel.Text = ""
	warnLabel.ZIndex = 12
	warnLabel.Parent = background

	local function updateViewportWarning()
		local cam = workspace.CurrentCamera
		if not isRunning or not cam then
			warnLabel.Text = ""
			return
		end
		local v = cam.ViewportSize
		local p = currentProfile
		local same = math.abs(v.X / v.Y - p.Width / p.Height) < 0.03
		warnLabel.Text = same and ""
			or string.format("  Studio em %dx%d: telas com AbsoluteSize (tutorial) ficam erradas. Simule %dx%d.", v.X, v.Y, p.Width, p.Height)
	end

	local screenScale = Instance.new("UIScale")
	screenScale.Parent = screen

	local info = Instance.new("TextLabel")
	info.AnchorPoint = Vector2.new(1, 1)
	info.Position = UDim2.fromScale(1, 1)
	info.Size = UDim2.fromOffset(400, 18)
	info.BackgroundTransparency = 1
	info.TextColor3 = Color3.fromRGB(180, 180, 180)
	info.TextXAlignment = Enum.TextXAlignment.Right
	info.Font = Enum.Font.SourceSans
	info.TextSize = 14
	info.ZIndex = 12
	info.Parent = background

	local versionLabel = Instance.new("TextLabel")
	versionLabel.AnchorPoint = Vector2.new(1, 0)
	versionLabel.Position = UDim2.new(1, -6, 0, 0)
	versionLabel.Size = UDim2.fromOffset(60, TOPBAR)
	versionLabel.BackgroundTransparency = 1
	versionLabel.TextColor3 = Color3.fromRGB(255, 200, 60)
	versionLabel.TextXAlignment = Enum.TextXAlignment.Right
	versionLabel.Font = Enum.Font.SourceSansBold
	versionLabel.TextSize = 15
	versionLabel.Text = VERSION
	versionLabel.ZIndex = 20
	versionLabel.Parent = background

	local function fitScreen()
		local p = currentProfile
		screen.Size = UDim2.fromOffset(p.Width, p.Height)
		local avail = area.AbsoluteSize
		screenScale.Scale = math.max(0.05, math.min(avail.X / p.Width, avail.Y / p.Height))
		info.Text = string.format("%s  %dx%d  zoom %.0f%%  ", p.Name, p.Width, p.Height, screenScale.Scale * 100)
	end
	area:GetPropertyChangedSignal("AbsoluteSize"):Connect(fitScreen)

	-- Device rules ------------------------------------------------------------
	-- A LocalScript that does `if <...>TouchEnabled then ... Thickness *= X` is
	-- emulated: on a touch profile the strokes under that script's parent are
	-- multiplied by X in the copy. Skipped if the real client is already touch
	-- (Studio emulation), since then the original already ran.
	local function findStrokeRules(root)
		local rules = {}
		for _, d in root:GetDescendants() do
			if d:IsA("LuaSourceContainer") and d.Parent then
				local ok, src = pcall(function()
					return d.Source
				end)
				if ok and src and src:find("TouchEnabled") then
					local mult = src:match("Thickness%s*%*=%s*([%d%.]+)")
					if mult then
						table.insert(rules, { Parent = d.Parent, Multiplier = tonumber(mult) })
					end
				end
			end
		end
		return rules
	end

	-- Clone one original subtree, keeping a map original -> copy for the rules.
	local function cloneWithMap(original)
		local copy = original:Clone()
		if not copy then
			return nil
		end
		-- Clone preserves descendant order for archivable instances; map by walking both trees.
		local map = {}
		local function walk(o, c)
			map[o] = c
			local oc, cc = o:GetChildren(), c:GetChildren()
			local j = 1
			for _, child in oc do
				local cchild = cc[j]
				if child.Archivable and cchild and cchild.Name == child.Name and cchild.ClassName == child.ClassName then
					walk(child, cchild)
					j += 1
				elseif child.Archivable then
					j += 1
				end
			end
		end
		walk(original, copy)
		return copy, map
	end

	-- Scripts and package links don't belong in the preview copy (PackageLink
	-- can't even be re-parented, which used to abort the whole refresh).
	local function stripScripts(root)
		for _, d in root:GetDescendants() do
			if d:IsA("LuaSourceContainer") or d:IsA("PackageLink") then
				pcall(d.Destroy, d)
			end
		end
	end

	local function sourceRoot()
		-- Always the live PlayerGui (only exists in Play); Edit just picks the profile.
		if isRunning then
			local lp = Players.LocalPlayer
			return lp and lp:FindFirstChildOfClass("PlayerGui")
		end
		return nil
	end

	-- filled by buildCopy: original -> copy, and pixel-placed overlays
	local lastMap, lastOverlays = {}, {}

	local function buildCopy()
		local root = sourceRoot()
		local container = Instance.new("Frame")
		container.Name = "Copy"
		container.Size = UDim2.fromScale(1, 1)
		container.BackgroundTransparency = 1
		if not root then
			local hint = Instance.new("TextLabel")
			hint.Size = UDim2.fromScale(1, 1)
			hint.BackgroundTransparency = 1
			hint.TextColor3 = Color3.new(1, 1, 1)
			hint.Font = Enum.Font.SourceSansBold
			hint.TextSize = 24
			hint.TextWrapped = true
			hint.Text = isRunning and "Aguardando PlayerGui..."
				or "Escolha o aparelho e dê Play: o preview mostra a PlayerGui ao vivo."
			hint.Parent = container
			return container
		end

		lastMap, lastOverlays = {}, {}
		local p = currentProfile
		local applyRules = p.Touch and not (isRunning and UserInputService.TouchEnabled)
		local rules = applyRules and findStrokeRules(root) or {}

		local function copyGui(gui)
				-- ScreenInsets decides the area (IgnoreGuiInset only maps onto it):
				-- None = whole screen, DeviceSafe = minus notch, CoreUISafe = below the
				-- Roblox top bar, TopbarSafe = the top bar strip itself (TopbarPlus icons).
				local insets = gui.ScreenInsets
				local holder = Instance.new("Frame")
				holder.Name = gui.Name
				holder.BackgroundTransparency = 1
				if insets == Enum.ScreenInsets.TopbarSafeInsets then
					holder.Position = UDim2.fromOffset(p.SideInset + p.TopbarLeft, 0)
					holder.Size = UDim2.new(1, -(2 * p.SideInset + p.TopbarLeft + p.TopbarRight), 0, p.TopInset)
				else
					local side = insets ~= Enum.ScreenInsets.None and p.SideInset or 0
					local top = insets == Enum.ScreenInsets.CoreUISafeInsets and p.TopInset or 0
					holder.Position = UDim2.fromOffset(side, top)
					holder.Size = UDim2.new(1, -2 * side, 1, -top)
				end
				holder.ZIndex = gui.DisplayOrder
				holder.Parent = container

				local copy, map = cloneWithMap(gui)
				if copy then
					for o, c in map do
						lastMap[o] = c
					end
					-- top-level elements placed purely in pixels by a script (tutorial highlight/arrow,
					-- tooltips): candidates to be re-anchored on their target after layout
					if insets == Enum.ScreenInsets.CoreUISafeInsets then
						for _, child in gui:GetChildren() do
							if child:IsA("GuiObject") and child.Visible and map[child]
								and child.Position.X.Scale == 0 and child.Position.Y.Scale == 0
								and child.Size.X.Scale == 0 and child.Size.Y.Scale == 0 then
								table.insert(lastOverlays, { Gui = gui, Orig = child, Copy = map[child] })
							end
						end
					end
					for _, rule in rules do
						local target = map[rule.Parent]
						if target and (rule.Parent == gui or rule.Parent:IsDescendantOf(gui)) then
							for _, d in target:GetDescendants() do
								if d:IsA("UIStroke") then
									d.Thickness *= rule.Multiplier
								end
							end
						end
					end
					stripScripts(copy)
					for _, child in copy:GetChildren() do
						pcall(function()
							child.Parent = holder
						end)
					end
					copy:Destroy()
				end
		end

		-- One broken ScreenGui must not stop the others from showing.
		for _, gui in root:GetChildren() do
			if gui:IsA("ScreenGui") and gui.Enabled then
				local ok, err = pcall(copyGui, gui)
				if not ok then
					warn("[DevicePreview] " .. gui.Name .. ": " .. tostring(err))
				end
			end
		end
		return container
	end

	-- Re-anchoring: a pixel-placed overlay whose position sits on the centre of another
	-- element (its target) was computed for the Studio viewport. Find that target, see
	-- where its copy landed on the device layout and move the overlay by the same amount.
	local function findTarget(point, overlayGui)
		local best, bestArea = nil, math.huge
		for orig, copy in lastMap do
			if orig:IsA("GuiObject") and copy:IsA("GuiObject") and orig.Visible
				and not orig:IsDescendantOf(overlayGui) then
				local size = orig.AbsoluteSize
				local center = orig.AbsolutePosition + size / 2
				local area = size.X * size.Y
				if area > 0 and area < bestArea and (center - point).Magnitude < 4 then
					best, bestArea = orig, area
				end
			end
		end
		return best
	end

	local function reanchorOverlays()
		local scale = screenScale.Scale
		local targets = {}
		for _, o in lastOverlays do
			if targets[o.Gui] == nil then
				local pt = Vector2.new(o.Orig.Position.X.Offset, o.Orig.Position.Y.Offset)
				targets[o.Gui] = findTarget(pt, o.Gui) or false
			end
		end
		for _, o in lastOverlays do
			local target = targets[o.Gui]
			local targetCopy = target and lastMap[target]
			local holder = o.Copy.Parent
			if targetCopy and holder and holder:IsA("GuiObject") then
				local origSize = target.AbsoluteSize
				local origCenter = target.AbsolutePosition + origSize / 2
				local newSize = targetCopy.AbsoluteSize / scale
				local newCenter = (targetCopy.AbsolutePosition - holder.AbsolutePosition) / scale + newSize / 2
				local rel = Vector2.new(o.Orig.Position.X.Offset, o.Orig.Position.Y.Offset) - origCenter
				o.Copy.Position = UDim2.fromOffset(newCenter.X + rel.X, newCenter.Y + rel.Y)
				-- a highlight sized like its target follows the target's new size
				local s = Vector2.new(o.Orig.Size.X.Offset, o.Orig.Size.Y.Offset)
				if math.abs(s.X - origSize.X) < 40 and math.abs(s.Y - origSize.Y) < 40 then
					local d = s - origSize
					o.Copy.Size = UDim2.fromOffset(newSize.X + d.X, newSize.Y + d.Y)
				end
			end
		end
	end

	local current
	local interactive = false
	local function refresh()
		if interactive then
			return
		end
		updateViewportWarning()
		local ok, newCopy = pcall(buildCopy)
		if not ok then
			warn("[DevicePreview] " .. tostring(newCopy))
			return
		end
		newCopy.Parent = screen
		if current then
			current:Destroy()
		end
		current = newCopy
		if #lastOverlays > 0 then
			task.wait() -- let the engine lay the copy out at the device size first
			if current == newCopy then
				pcall(reanchorOverlays)
			end
		end
	end

	-- Extra modules: from the loader, or straight from GitHub (older loaders only ship the first two files)
	local function requireExtra(name)
		local ok, m = pcall(loadModule, name)
		if ok then
			return m
		end
		local src = game:GetService("HttpService"):GetAsync(
			"https://raw.githubusercontent.com/devtorael/DevicePreview/main/src/" .. name .. ".lua?t=" .. os.time(), true)
		local module = Instance.new("ModuleScript")
		module.Name = name
		module.Source = src
		return require(module)
	end
	local scenarios
	local function getScenarios()
		if scenarios == nil then
			local ok, m = pcall(requireExtra, "Scenarios")
			scenarios = ok and m or false
			if not ok then
				warn("[DevicePreview] Scenarios.lua: " .. tostring(m))
			end
		end
		return scenarios or nil
	end

	-- Interactive mode (Sandbox) ----------------------------------------------
	local logLabel = Instance.new("TextLabel")
	logLabel.AnchorPoint = Vector2.new(0, 1)
	logLabel.Position = UDim2.new(0, 6, 1, -4)
	logLabel.Size = UDim2.new(1, -12, 0, 52)
	logLabel.BackgroundColor3 = Color3.new(0, 0, 0)
	logLabel.BackgroundTransparency = 0.35
	logLabel.TextColor3 = Color3.fromRGB(220, 255, 220)
	logLabel.TextXAlignment = Enum.TextXAlignment.Left
	logLabel.TextYAlignment = Enum.TextYAlignment.Bottom
	logLabel.Font = Enum.Font.Code
	logLabel.TextSize = 12
	logLabel.TextTruncate = Enum.TextTruncate.AtEnd
	logLabel.Visible = false
	logLabel.ZIndex = 30
	logLabel.Parent = background

	local logLines = {}
	local function pushLog(kind, text)
		if kind == "block" or kind == "wait" then
			return -- noise for the user; visible with the sandbox's own Log if needed
		end
		table.insert(logLines, (kind == "purchase" and "$ " or kind == "error" and "! " or "> ") .. text:gsub("\n.*", ""))
		while #logLines > 3 do
			table.remove(logLines, 1)
		end
		logLabel.Text = table.concat(logLines, "\n")
		if kind == "error" then
			warn("[DevicePreview sandbox] " .. text)
		end
	end

	local sandbox
	local function stopSandbox()
		if sandbox then
			pcall(sandbox.Stop, sandbox)
			sandbox = nil
		end
	end

	-- Real data snapshot: while playing, the local player's replicated data
	-- (ReplicatedStorage.PlayerData.<name>) and attributes are saved in the plugin
	-- settings; Interativo uses them, so the inventory, coins, quests... are real values.
	local HttpService = game:GetService("HttpService")
	local SNAPSHOT_SETTING = "DataSnapshot"
	local function folderToTable(folder)
		local t = {}
		for _, child in folder:GetChildren() do
			if child:IsA("ValueBase") then
				local v = child.Value
				if type(v) == "string" or type(v) == "number" or type(v) == "boolean" then
					t[child.Name] = v
				end
			elseif child:IsA("Folder") or child:IsA("Configuration") then
				t[child.Name] = folderToTable(child)
			end
		end
		return t
	end
	local function captureSnapshot()
		local player = Players.LocalPlayer
		local root = game:GetService("ReplicatedStorage"):FindFirstChild("PlayerData")
		local mine = player and root and root:FindFirstChild(player.Name)
		if not mine then
			return nil
		end
		local attrs = {}
		for k, v in player:GetAttributes() do
			if type(v) == "string" or type(v) == "number" or type(v) == "boolean" then
				attrs[k] = v
			end
		end
		local snap = { Data = folderToTable(mine), Attributes = attrs, Time = os.time() }
		pcall(plugin.SetSetting, plugin, SNAPSHOT_SETTING, HttpService:JSONEncode(snap))
		return snap
	end
	local function loadSnapshot()
		local ok, snap = pcall(function()
			return HttpService:JSONDecode(plugin:GetSetting(SNAPSHOT_SETTING))
		end)
		return ok and type(snap) == "table" and snap.Data and snap or nil
	end
	if isRunning then
		task.spawn(function()
			while background.Parent do
				task.wait(10)
				pcall(captureSnapshot)
			end
		end)
	end

	-- Fake save fallback: the game's ProfileTemplate (empty new player) if it can be read.
	local function profileData()
		local sss = game:GetService("ServerScriptService")
		local tmpl = sss:FindFirstChild("ProfileTemplate", true)
		if tmpl and tmpl:IsA("ModuleScript") then
			local ok, data = pcall(require, tmpl:Clone())
			if ok and type(data) == "table" then
				return data
			end
		end
		return {}
	end

	local function startSandbox()
		stopSandbox()
		if current then
			current:Destroy()
			current = nil
		end
		table.clear(logLines)
		logLabel.Text = "iniciando a UI do jogo..."
		local ok, Sandbox = pcall(loadModule, "Sandbox")
		if not ok then
			pushLog("error", "Sandbox.lua: " .. tostring(Sandbox))
			return
		end
		local p = currentProfile
		local snapshot = isRunning and captureSnapshot() or loadSnapshot()
		-- Interativo always shows a veteran: tutorial done, every screen unlocked
		local data = snapshot and snapshot.Data or profileData()
		local attributes = table.clone(snapshot and snapshot.Attributes or {})
		attributes.TutorialStep = "COMPLETED"
		attributes.IsTutorialActive = false
		local function finishTutorial(t)
			if type(t) ~= "table" then
				return
			end
			if type(t.Tutorial) == "string" then
				t.Tutorial = "id:Tutorial;IsActive:false;Step:5;StonesCollected:0;IsCompleted:true"
			end
			if type(t.Stats) == "string" then
				t.Stats = t.Stats:gsub("FirstSession:true", "FirstSession:false")
			end
			finishTutorial(t.Private)
		end
		finishTutorial(data)
		if snapshot then
			pushLog("info", "dados reais capturados " .. os.date("%d/%m %H:%M", snapshot.Time or 0))
		else
			pushLog("info", "sem captura: dados de jogador novo (dê Play uma vez para capturar os seus)")
		end
		sandbox = Sandbox.new({
			Host = screen,
			Scale = function()
				return screenScale.Scale
			end,
			Width = p.Width,
			Height = p.Height,
			TopInset = p.TopInset,
			SideInset = p.SideInset,
			TopbarLeft = p.TopbarLeft,
			TopbarRight = p.TopbarRight,
			Touch = p.Touch,
			ProfileData = data,
			PlayerAttributes = attributes,
			PlayerName = "Preview",
			Log = pushLog,
			Stubs = getScenarios() and getScenarios().Stubs or nil,
		})
		local ok2, err = pcall(sandbox.Start, sandbox, { SkipScripts = { PlayerModule = true } })
		if not ok2 then
			pushLog("error", tostring(err))
		end
	end

	-- Top bar buttons
	local profileButtons = {}
	-- The game reads Workspace.DebugControlType (Studio only) in Utils.General.GetControlType,
	-- so the next Play builds the UI as that device (e.g. the XP bar's mobile height).
	-- Set in Edit only; it has no effect outside Studio.
	local function applyControlType(p)
		if isRunning then
			return
		end
		-- only while the window is open, so a normal Play stays PC
		local on = widget.Enabled and p.Touch
		workspace:SetAttribute("DebugControlType", on and "MOBILE" or nil)
	end
	if not isRunning then
		table.insert(connections, widget:GetPropertyChangedSignal("Enabled"):Connect(function()
			applyControlType(currentProfile)
		end))
	end

	-- device picker (a dropdown: too many devices for one button each)
	local deviceButton = makeButton("Aparelho ▾", 1)
	deviceButton.BackgroundColor3 = Color3.fromRGB(0, 120, 215)
	local deviceMenu = Instance.new("ScrollingFrame")
	deviceMenu.Position = UDim2.fromOffset(4, TOPBAR + 4)
	deviceMenu.Size = UDim2.new(0, 260, 1, -TOPBAR - 70)
	deviceMenu.BackgroundColor3 = Color3.fromRGB(35, 35, 35)
	deviceMenu.BorderSizePixel = 0
	deviceMenu.ScrollBarThickness = 6
	deviceMenu.AutomaticCanvasSize = Enum.AutomaticSize.Y
	deviceMenu.CanvasSize = UDim2.new()
	deviceMenu.Visible = false
	deviceMenu.ZIndex = 40
	deviceMenu.Parent = background
	local deviceLayout = Instance.new("UIListLayout")
	deviceLayout.Padding = UDim.new(0, 2)
	deviceLayout.SortOrder = Enum.SortOrder.LayoutOrder
	deviceLayout.Parent = deviceMenu

	local function selectProfile(p)
		currentProfile = p
		pcall(plugin.SetSetting, plugin, "Profile", p.Name)
		applyControlType(p)
		deviceButton.Text = "  " .. p.Name .. " ▾  "
		deviceMenu.Visible = false
		fitScreen()
		placeCore()
		if interactive then
			startSandbox()
		else
			refresh()
		end
	end
	for i, p in PROFILES do
		local b = Instance.new("TextButton")
		b.Size = UDim2.new(1, -8, 0, 24)
		b.BackgroundColor3 = Color3.fromRGB(60, 60, 60)
		b.BorderSizePixel = 0
		b.TextColor3 = Color3.new(1, 1, 1)
		b.Font = Enum.Font.SourceSans
		b.TextSize = 15
		b.TextXAlignment = Enum.TextXAlignment.Left
		b.Text = string.format("  %s  (%dx%d)", p.Name, p.Width, p.Height)
		b.LayoutOrder = i
		b.ZIndex = 41
		b.Parent = deviceMenu
		profileButtons[p] = b
		b.MouseButton1Click:Connect(function()
			selectProfile(p)
		end)
	end
	deviceButton.MouseButton1Click:Connect(function()
		deviceMenu.Visible = not deviceMenu.Visible
	end)
	local pauseButton = makeButton("Pausar", 100)
	pauseButton.MouseButton1Click:Connect(function()
		paused = not paused
		pauseButton.Text = paused and "  Continuar  " or "  Pausar  "
	end)
	local refreshButton = makeButton("Atualizar", 101)
	refreshButton.MouseButton1Click:Connect(function()
		if interactive then
			startSandbox()
		else
			refresh()
		end
	end)
	-- "Telas": open any screen of the game in the sandbox (Scenarios.lua + every ScreenGui)
	local screensButton = makeButton("Telas", 103)
	local menu = Instance.new("ScrollingFrame")
	menu.AnchorPoint = Vector2.new(1, 0)
	menu.Position = UDim2.new(1, -4, 0, TOPBAR + 4)
	menu.Size = UDim2.new(0, 230, 1, -TOPBAR - 70)
	menu.BackgroundColor3 = Color3.fromRGB(35, 35, 35)
	menu.BorderSizePixel = 0
	menu.ScrollBarThickness = 6
	menu.AutomaticCanvasSize = Enum.AutomaticSize.Y
	menu.CanvasSize = UDim2.new()
	menu.Visible = false
	menu.ZIndex = 40
	menu.Parent = background
	local menuLayout = Instance.new("UIListLayout")
	menuLayout.Padding = UDim.new(0, 2)
	menuLayout.SortOrder = Enum.SortOrder.LayoutOrder
	menuLayout.Parent = menu

	local function menuItem(text, order, isHeader, onClick)
		local b = Instance.new(isHeader and "TextLabel" or "TextButton")
		b.Size = UDim2.new(1, -8, 0, 24)
		b.BackgroundColor3 = isHeader and Color3.fromRGB(35, 35, 35) or Color3.fromRGB(60, 60, 60)
		b.BorderSizePixel = 0
		b.TextColor3 = isHeader and Color3.fromRGB(255, 200, 80) or Color3.new(1, 1, 1)
		b.Font = isHeader and Enum.Font.SourceSansBold or Enum.Font.SourceSans
		b.TextSize = 15
		b.TextXAlignment = Enum.TextXAlignment.Left
		b.Text = "  " .. text
		b.LayoutOrder = order
		b.ZIndex = 41
		b.Parent = menu
		if onClick then
			b.MouseButton1Click:Connect(function()
				menu.Visible = false
				onClick()
			end)
		end
	end

	local function rebuildMenu()
		for _, c in menu:GetChildren() do
			if c:IsA("GuiObject") then
				c:Destroy()
			end
		end
		if not sandbox then
			menuItem("ligue o Interativo primeiro", 1, true)
			return
		end
		local order = 0
		local function nextOrder()
			order += 1
			return order
		end
		local sc = getScenarios()
		menuItem("Telas do jogo", nextOrder(), true)
		for _, screen in (sc and sc.Screens or {}) do
			menuItem(screen.Name, nextOrder(), false, function()
				local current = sandbox
				pushLog("info", "abrindo " .. screen.Name)
				task.spawn(function()
					local ok, err = pcall(screen.Open, current)
					if not ok then
						pushLog("error", screen.Name .. ": " .. tostring(err))
					end
				end)
			end)
		end
		menuItem("Mostrar/esconder ScreenGui", nextOrder(), true)
		local guis = {}
		for sg, frame in sandbox._mounted do
			table.insert(guis, { sg = sg, frame = frame })
		end
		table.sort(guis, function(a, b)
			return a.sg.Name < b.sg.Name
		end)
		for _, g in guis do
			menuItem(g.sg.Name .. (g.frame.Visible and "  (visível)" or ""), nextOrder(), false, function()
				local proxy = sandbox._wrap(g.sg)
				proxy.Enabled = not g.frame.Visible
				-- many screens keep their main frame hidden: show the first one too
				if g.frame.Visible then
					for _, child in g.frame:GetChildren() do
						if child:IsA("GuiObject") then
							child.Visible = true
							break
						end
					end
				end
			end)
		end
	end
	screensButton.MouseButton1Click:Connect(function()
		menu.Visible = not menu.Visible
		if menu.Visible then
			rebuildMenu()
		end
	end)

	local modeButton = makeButton("Interativo", 102)
	local function setInteractive(on)
		interactive = on
		pcall(plugin.SetSetting, plugin, "Interactive", on)
		modeButton.BackgroundColor3 = interactive and Color3.fromRGB(0, 150, 80) or Color3.fromRGB(70, 70, 70)
		pauseButton.Visible = not interactive
		screensButton.Visible = interactive
		menu.Visible = false
		logLabel.Visible = interactive
		warnLabel.Text = ""
		if interactive then
			startSandbox()
		else
			stopSandbox()
			refresh()
		end
	end
	modeButton.MouseButton1Click:Connect(function()
		setInteractive(not interactive)
	end)

	selectProfile(currentProfile)
	-- Interativo is the default (the mirror only copies the PC layout); the choice is remembered
	local okMode, savedMode = pcall(plugin.GetSetting, plugin, "Interactive")
	if not okMode or savedMode ~= false then
		setInteractive(true)
	end

	-- Live loop (only while the window is open)
	local alive = true
	task.spawn(function()
		while alive do
			task.wait(REFRESH_SECONDS)
			if widget.Enabled and not paused then
				refresh()
			end
		end
	end)

	return function()
		alive = false
		stopSandbox()
		for _, c in connections do
			c:Disconnect()
		end
		background:Destroy()
	end
end
