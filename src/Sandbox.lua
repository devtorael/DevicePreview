--[[
	DevicePreview Sandbox
	Runs a SECOND copy of the game's client UI code inside Studio, at a fake device size,
	with fake data and fake server. The game itself is never changed:

	- Every module/LocalScript is re-run from a copy of its Source with `game`, `workspace`,
	  `script`, `require`, `Instance`, `typeof`, `task`... replaced by sandbox versions.
	- Instances are seen through proxies (a membrane). Writes to anything the sandbox did not
	  create are ignored, and new instances parented to the real world go to a detached folder,
	  so the place is never modified.
	- ScreenGuis parented to the fake PlayerGui become Frames inside the device host, so
	  AbsoluteSize/AbsolutePosition/ViewportSize are those of the device.
	- RemoteEvents/Functions are fake: FireServer/InvokeServer are logged and answered by
	  optional stubs; purchases are simulated.
]]

local Sandbox = {}
Sandbox.__index = Sandbox

local RealHttp = game:GetService("HttpService")

local SCREENGUI_PROPS = {
	Enabled = true, DisplayOrder = true, IgnoreGuiInset = true, ScreenInsets = true, ResetOnSpawn = true,
	ZIndexBehavior = true, SafeAreaCompatibility = true, ClipToDeviceSafeArea = true, AutoLocalize = true,
}
local MUTATING_METHODS = {
	Destroy = true, Remove = true, ClearAllChildren = true, SetAttribute = true, AddTag = true, RemoveTag = true,
	PivotTo = true, SetPrimaryPartCFrame = true, MoveTo = true, BreakJoints = true, SetCore = true,
	SetCoreGuiEnabled = true, TranslateBy = true, Kick = true, LoadCharacter = true, Interpolate = true,
	ApplyDescription = true, SetNetworkOwner = true, EquipTool = true, UnequipTools = true, LoadAnimation = true,
}
local NIL = table.freeze({}) -- override value meaning "read as nil" (plain nil falls through to the real instance)
local WAIT_CAP = 4 -- seconds: a WaitForChild on something only the live server creates gives up instead of hanging

local function FakeSignal(kind)
	local s = { _c = {} }
	function s:Connect(fn)
		local c = { Connected = true }
		function c:Disconnect()
			c.Connected = false
			s._c[c] = nil
		end
		s._c[c] = fn
		return c
	end
	s.ConnectParallel = s.Connect
	function s:Once(fn)
		local c
		c = s:Connect(function(...)
			c:Disconnect()
			fn(...)
		end)
		return c
	end
	function s:Wait()
		local th = coroutine.running()
		s:Once(function(...)
			task.spawn(th, ...)
		end)
		return coroutine.yield()
	end
	function s:Fire(...)
		for _, fn in s._c do
			task.spawn(fn, ...)
		end
	end
	s._kind = kind or "RBXScriptSignal"
	return s
end

-- opts: Host (real Frame, device logical size), Scale (number fn), Width, Height, TopInset, Touch,
--       Log (fn(kind, text)), Stubs (table remoteName -> fn(sandbox, ...) -> ...), PlayerName
function Sandbox.new(opts)
	local self = setmetatable({}, Sandbox)
	self.Opts = opts
	self.Stopped = false
	self.Threads = {}
	self.Connections = {}
	self.Log = opts.Log or function(_, t) print("[Sandbox] " .. t) end

	local proxyOf = setmetatable({}, { __mode = "k" }) -- real -> proxy
	local realOf = setmetatable({}, { __mode = "k" }) -- proxy -> real
	local backingOf = setmetatable({}, { __mode = "k" }) -- proxy -> real used as Parent target (mounted ScreenGui -> Frame)
	local overrides = setmetatable({}, { __mode = "k" }) -- real -> { key -> value }
	local fakeKind = setmetatable({}, { __mode = "k" }) -- fake object -> typeof name
	local owned = setmetatable({}, { __mode = "k" })
	local mounted = setmetatable({}, { __mode = "k" }) -- real ScreenGui -> Frame
	local logged = {}

	local world = Instance.new("Folder")
	world.Name = "SandboxWorld"
	owned[world] = true
	self.World = world

	local function logOnce(key, kind, text)
		if logged[key] then
			return
		end
		logged[key] = true
		self.Log(kind, text)
	end

	local function isOwned(real)
		if owned[real] then
			return true
		end
		if typeof(real) ~= "Instance" then
			return false
		end
		-- owned if any ancestor is (clones made by modules are only marked at their root)
		local a = real.Parent
		while a do
			if owned[a] or a == opts.Host then
				return true
			end
			a = a.Parent
		end
		return false
	end

	local wrap, unwrap, wrapAll, unwrapAll

	-- coordinates: real widget pixels -> device logical pixels (below the top bar inset)
	local function toLogical(v2)
		local s = opts.Scale()
		return (v2 - opts.Host.AbsolutePosition) / s - Vector2.new(0, opts.TopInset)
	end

	local function wrapSignal(sig)
		local p = {}
		fakeKind[p] = "RBXScriptSignal"
		local function track(conn)
			table.insert(self.Connections, conn)
			return conn
		end
		function p:Connect(fn)
			return track(sig:Connect(function(...)
				if not self.Stopped then
					fn(wrapAll(...))
				end
			end))
		end
		p.ConnectParallel = p.Connect
		function p:Once(fn)
			return track(sig:Once(function(...)
				if not self.Stopped then
					fn(wrapAll(...))
				end
			end))
		end
		function p:Wait()
			return wrapAll(sig:Wait())
		end
		return p
	end

	function wrap(v)
		local t = typeof(v)
		if t == "Instance" then
			local p = proxyOf[v]
			if p then
				return p
			end
			return self:_proxy(v)
		elseif t == "RBXScriptSignal" then
			return wrapSignal(v)
		elseif t == "table" and getmetatable(v) == nil and not fakeKind[v] and not realOf[v] then
			local n = {}
			for k, x in v do
				n[k] = wrap(x)
			end
			return n
		end
		return v
	end

	function unwrap(v)
		if type(v) == "table" then
			local b = backingOf[v] or realOf[v]
			if b then
				return b
			end
			if getmetatable(v) == nil and not fakeKind[v] then
				local n = {}
				for k, x in v do
					n[k] = unwrap(x)
				end
				return n
			end
		end
		return v
	end

	function wrapAll(...)
		local n = select("#", ...)
		local t = table.pack(...)
		for i = 1, n do
			t[i] = wrap(t[i])
		end
		return table.unpack(t, 1, n)
	end

	function unwrapAll(...)
		local n = select("#", ...)
		local t = table.pack(...)
		for i = 1, n do
			t[i] = unwrap(t[i])
		end
		return table.unpack(t, 1, n)
	end

	self._wrap, self._unwrap = wrap, unwrap
	self._overrides, self._owned, self._fakeKind = overrides, owned, fakeKind
	self._proxyOf, self._realOf, self._backingOf, self._mounted = proxyOf, realOf, backingOf, mounted
	self._isOwned, self._toLogical, self._logOnce = isOwned, toLogical, logOnce
	self._wrapAll, self._unwrapAll = wrapAll, unwrapAll
	return self
end

-- Proxy of one real instance -------------------------------------------------
function Sandbox:_proxy(real)
	local wrap, unwrap, wrapAll, unwrapAll = self._wrap, self._unwrap, self._wrapAll, self._unwrapAll
	local overrides, isOwned, mounted = self._overrides, self._isOwned, self._mounted
	local sb = self
	local p = {}
	local methods = {}
	self._methodCache = self._methodCache or setmetatable({}, { __mode = "k" })
	self._methodCache[real] = methods
	self._proxyOf[real] = p
	self._realOf[p] = real

	-- for a mounted ScreenGui most things go to its Frame
	local function target(k)
		local f = mounted[real]
		if f and not SCREENGUI_PROPS[k] and k ~= "Name" and k ~= "Parent" and k ~= "ClassName"
			and k ~= "IsA" and k ~= "Destroy" and k ~= "Clone" then
			return f
		end
		return real
	end

	setmetatable(p, {
		__index = function(_, k)
			local ov = overrides[real]
			if ov and ov[k] ~= nil then
				if ov[k] == NIL then
					return nil
				end
				return ov[k]
			end
			local hook = sb:_readHook(real, p, k)
			if hook ~= nil then
				return hook
			end
			local obj = target(k)
			local v = obj[k]
			if type(v) == "function" then
				local m = methods[k]
				if not m then
					m = function(_, ...)
						return sb:_call(obj, k, v, ...)
					end
					methods[k] = m
				end
				return m
			end
			return wrap(v)
		end,
		__newindex = function(_, k, v)
			local ov = overrides[real]
			if ov and ov.__set and ov.__set(k, v) then
				return
			end
			if not isOwned(real) then
				sb._logOnce("w:" .. real:GetFullName() .. "." .. k, "block",
					"escrita ignorada em " .. real:GetFullName() .. "." .. tostring(k))
				return
			end
			if k == "Parent" then
				sb:_setParent(real, unwrap(v))
				return
			end
			if mounted[real] then
				sb:_setScreenGuiProp(real, k, unwrap(v))
				return
			end
			real[k] = unwrap(v)
		end,
		__tostring = function()
			return tostring(real)
		end,
	})
	return p
end

-- property reads that must lie about the screen
function Sandbox:_readHook(real, p, k)
	local opts = self.Opts
	-- sizes the engine reports in window pixels (scaled by the preview zoom): back to device pixels.
	-- TopbarPlus sizes its buttons from TextBounds; layouts and scrollers use the content sizes.
	if k == "TextBounds" or k == "AbsoluteContentSize" or k == "AbsoluteCanvasSize" or k == "AbsoluteWindowSize" then
		local ok, v = pcall(function()
			return real[k]
		end)
		if ok and typeof(v) == "Vector2" then
			return v / self.Opts.Scale()
		end
	end
	if (k == "AbsoluteSize" or k == "AbsolutePosition") and (real:IsA("GuiBase2d")) then
		local obj = self._mounted[real] or real
		if k == "AbsoluteSize" then
			return obj.AbsoluteSize / opts.Scale()
		end
		return self._toLogical(obj.AbsolutePosition)
	end
	if real:IsA("InputObject") and k == "Position" then
		local pos = real.Position
		local l = self._toLogical(Vector2.new(pos.X, pos.Y))
		return Vector3.new(l.X, l.Y, pos.Z)
	end
	if k == "Parent" then
		local par = real.Parent
		if par == self.World then
			return nil
		end
		return self._wrap(par)
	end
	return nil
end

function Sandbox:_call(obj, k, fn, ...)
	local unwrapAll, wrapAll = self._unwrapAll, self._wrapAll
	if MUTATING_METHODS[k] and not self._isOwned(obj) then
		self._logOnce("m:" .. obj:GetFullName() .. ":" .. k, "block", "chamada ignorada: " .. obj:GetFullName() .. ":" .. k)
		return nil
	end
	if k == "WaitForChild" then
		local name, timeout = ...
		local found = obj:FindFirstChild(name)
		if found then
			return self._wrap(found)
		end
		local cap = timeout and math.min(timeout, WAIT_CAP) or WAIT_CAP
		found = obj:WaitForChild(name, cap)
		if not found then
			self._logOnce("wfc:" .. obj:GetFullName() .. "." .. tostring(name), "wait",
				"WaitForChild sem resposta: " .. obj:GetFullName() .. "." .. tostring(name))
		end
		return self._wrap(found)
	end
	if k == "Clone" then
		local c = self:_clone(obj)
		return self._wrap(c)
	end
	if k == "Destroy" and self._mounted[obj] then
		self._mounted[obj]:Destroy()
	end
	if k == "IsA" and self._mounted[obj] then
		return obj:IsA(...)
	end
	return wrapAll(fn(obj, unwrapAll(...)))
end

function Sandbox:_clone(real)
	local f = self._mounted[real]
	local c = real:Clone()
	if c and f then
		for _, child in f:GetChildren() do
			local cc = child:Clone()
			if cc then
				cc.Parent = c
			end
		end
	end
	if c then
		self._owned[c] = true
	end
	return c
end

-- ScreenGui -> Frame in the device host ----------------------------------------
function Sandbox:_layoutMount(sg, f)
	local o = self.Opts
	local insets = sg.ScreenInsets
	if insets == Enum.ScreenInsets.TopbarSafeInsets then
		f.Position = UDim2.fromOffset(o.TopbarLeft, 0) -- TopbarLeft/Right are screen positions (safe area included)
		f.Size = UDim2.new(1, -(o.TopbarLeft + o.TopbarRight), 0, o.TopInset)
	else
		local side = insets ~= Enum.ScreenInsets.None and o.SideInset or 0
		local top = insets == Enum.ScreenInsets.CoreUISafeInsets and o.TopInset or 0
		f.Position = UDim2.fromOffset(side, top)
		f.Size = UDim2.new(1, -2 * side, 1, -top)
	end
	f.ZIndex = sg.DisplayOrder
	f.Visible = sg.Enabled
end

function Sandbox:_mount(sg)
	if self._mounted[sg] then
		self._mounted[sg].Parent = self.Opts.Host
		return
	end
	local f = Instance.new("Frame")
	f.Name = sg.Name
	f.BackgroundTransparency = 1
	f.BorderSizePixel = 0
	self:_layoutMount(sg, f)
	for _, child in sg:GetChildren() do
		child.Parent = f
	end
	self._mounted[sg] = f
	self._owned[f] = true
	if self._methodCache and self._methodCache[sg] then
		table.clear(self._methodCache[sg]) -- methods now go to the Frame
	end
	local p = self._wrap(sg)
	self._backingOf[p] = f
	self._proxyOf[f] = p
	-- children added to the ScreenGui directly (outside the proxy) still land in the Frame
	table.insert(self.Connections, sg.ChildAdded:Connect(function(child)
		task.defer(function()
			if child.Parent == sg then
				child.Parent = f
			end
		end)
	end))
	f.Parent = self.Opts.Host
end

function Sandbox:_setScreenGuiProp(sg, k, v)
	sg[k] = v
	if k == "Name" then
		self._mounted[sg].Name = v
	elseif SCREENGUI_PROPS[k] then
		self:_layoutMount(sg, self._mounted[sg])
	else
		self._mounted[sg][k] = v
	end
end

function Sandbox:_setParent(real, newParent)
	if newParent == nil then
		real.Parent = nil
		if self._mounted[real] then
			self._mounted[real].Parent = nil
		end
		return
	end
	if typeof(newParent) ~= "Instance" then
		real.Parent = self.World
		return
	end
	if not self._isOwned(newParent) then
		-- never parent into the real place: keep it detached
		real.Parent = self.World
		return
	end
	real.Parent = newParent
	if real:IsA("ScreenGui") and newParent == self.PlayerGui then
		self:_mount(real)
	elseif self._mounted[real] then
		self._mounted[real].Parent = nil
	end
end

-- Fake services ------------------------------------------------------------
function Sandbox:_fake(kind, props)
	local f = props or {}
	self._fakeKind[f] = kind
	return f
end

function Sandbox:_buildEnvironment()
	local sb = self
	local o = self.Opts
	local wrap, unwrap = self._wrap, self._unwrap
	local log = self.Log

	-- player
	local playerFolder = Instance.new("Folder")
	playerFolder.Name = o.PlayerName or "DevicePreview"
	self._owned[playerFolder] = true
	playerFolder.Parent = self.World
	local playerGui = Instance.new("Folder")
	playerGui.Name = "PlayerGui"
	playerGui.Parent = playerFolder
	self.PlayerGui = playerGui
	local backpack = Instance.new("Folder")
	backpack.Name = "Backpack"
	backpack.Parent = playerFolder
	local playerScripts = Instance.new("Folder")
	playerScripts.Name = "PlayerScripts"
	playerScripts.Parent = playerFolder
	self.PlayerScripts = playerScripts

	-- PlayerGui's descendants include what moved into the mounted Frames
	self._overrides[playerGui] = {
		GetDescendants = function()
			local t = {}
			for _, d in playerGui:GetDescendants() do
				table.insert(t, wrap(d))
				local f = sb._mounted[d]
				if f then
					for _, fd in f:GetDescendants() do
						table.insert(t, wrap(fd))
					end
				end
			end
			return t
		end,
	}

	local characterAdded = FakeSignal()
	local character = self:_makeCharacter(playerFolder.Name)
	local mouse = { X = 0, Y = 0, Hit = CFrame.new(), Target = nil, Icon = "" }
	mouse.Button1Down, mouse.Button1Up, mouse.Move = FakeSignal(), FakeSignal(), FakeSignal()
	mouse.Button2Down, mouse.Button2Up, mouse.WheelForward, mouse.WheelBackward = FakeSignal(), FakeSignal(), FakeSignal(), FakeSignal()

	local playerProxy = wrap(playerFolder)
	self.Player = playerProxy
	self._overrides[playerFolder] = {
		ClassName = "Player", UserId = o.UserId or 1, DisplayName = playerFolder.Name, AccountAge = 365,
		MembershipType = Enum.MembershipType.None, Team = nil, Neutral = true, LocaleId = "en-us",
		CharacterAdded = characterAdded, CharacterRemoving = FakeSignal(), CharacterAppearanceLoaded = FakeSignal(),
		Idled = FakeSignal(), Chatted = FakeSignal(),
		PlayerGui = wrap(playerGui), Backpack = wrap(backpack), PlayerScripts = wrap(playerScripts),
		IsA = function(_, c)
			return c == "Player" or c == "Instance"
		end,
		GetMouse = function()
			return mouse
		end,
		IsInGroup = function()
			return false
		end,
		GetRankInGroup = function()
			return 0
		end,
		GetRoleInGroup = function()
			return "Guest"
		end,
		IsFriendsWith = function()
			return false
		end,
		Kick = function() end,
		LoadCharacter = function() end,
		GetFriendsOnline = function()
			return {}
		end,
		HasAppearanceLoaded = function()
			return true
		end,
		GetJoinData = function()
			return {}
		end,
		RequestStreamAroundAsync = function() end,
		GetPropertyChangedSignal = function(_, prop)
			if pcall(function()
				return playerFolder[prop]
			end) then
				return wrap(playerFolder:GetPropertyChangedSignal(prop))
			end
			return FakeSignal()
		end,
		__set = function(k, v)
			if k == "Character" then
				return true
			end
			return false
		end,
	}
	-- Player members a Folder lacks: methods answer nil, properties (Team, ReplicationFocus...) read nil
	setmetatable(self._overrides[playerFolder], {
		__index = function(_, k)
			if type(k) ~= "string" or pcall(function()
				return playerFolder[k]
			end) then
				return nil
			end
			if k:match("Async$") or k:match("^Get") or k:match("^Is") or k:match("^Has") or k:match("^Set") or k:match("^Request") then
				return function()
					return nil
				end
			end
			return NIL
		end,
	})
	task.delay(0.2, function()
		self._overrides[playerFolder].Character = wrap(character)
		characterAdded:Fire(wrap(character))
	end)

	-- fake PlayerData (ReplicatedStorage.PlayerData.<Name>) from the profile template
	local playerDataRoot = Instance.new("Folder")
	playerDataRoot.Name = "PlayerData"
	playerDataRoot.Parent = self.World
	local myData = Instance.new("Folder")
	myData.Name = playerFolder.Name
	local profile = o.ProfileData or {}
	local privateData = profile.Private
	if profile.Public or profile.Private then
		self:_fillData(myData, profile.Public or {})
		self:_fillData(myData, profile.Private or {})
	else
		self:_fillData(myData, profile)
		privateData = profile
	end
	myData.Parent = playerDataRoot
	self.DataFolder = myData

	-- fake remotes
	local remotes = {}
	local remotesFolder = Instance.new("Folder")
	remotesFolder.Name = "Remotes"
	remotesFolder.Parent = self.World
	local function getRemote(name)
		local r = remotes[name]
		if r then
			return r
		end
		r = sb:_fake("Instance", { Name = name, ClassName = "RemoteEvent", Parent = nil })
		r.OnClientEvent = FakeSignal()
		r.OnClientInvoke = nil
		r.IsA = function(_, c)
			return c == "RemoteEvent" or c == "RemoteFunction" or c == "UnreliableRemoteEvent" or c == "Instance"
		end
		r.GetFullName = function()
			return "Remotes." .. name
		end
		r.FireServer = function(_, ...)
			log("remote", name .. ":FireServer(" .. sb:_describe(...) .. ")")
			local stub = o.Stubs and o.Stubs[name]
			if stub then
				task.spawn(stub, sb, "fire", ...)
			end
		end
		r.InvokeServer = function(_, ...)
			log("remote", name .. ":InvokeServer(" .. sb:_describe(...) .. ")")
			local stub = o.Stubs and o.Stubs[name]
			if stub then
				return stub(sb, "invoke", ...)
			end
			return nil
		end
		r.Destroy = function() end
		r.GetAttribute = function()
			return nil
		end
		remotes[name] = r
		return r
	end
	self.GetRemote = function(_, name)
		return getRemote(name)
	end
	-- fake server: data loaded + private data sync, like DataService does on join
	local function serverSync()
		if sb.Stopped then
			return
		end
		playerFolder:SetAttribute("DataLoaded", true)
		local ok, json = pcall(RealHttp.JSONEncode, RealHttp, privateData or {})
		if ok then
			getRemote("PrivateDataSync").OnClientEvent:Fire(json)
		end
		playerFolder:SetAttribute("PrivateDataLoaded", true)
		-- default: a player who finished the tutorial, so every screen is unlocked
		for k, v in o.PlayerAttributes or { TutorialStep = "COMPLETED" } do
			playerFolder:SetAttribute(k, v)
		end
	end
	-- twice: controllers that connect late still get the data (the real server resends on RequestFullSync)
	task.delay(0.5, serverSync)
	task.delay(3, serverSync)
	local remotesProxyOverrides = {
		WaitForChild = function(_, name)
			return getRemote(name)
		end,
		FindFirstChild = function(_, name)
			return getRemote(name)
		end,
		GetChildren = function()
			local t = {}
			for _, r in remotes do
				table.insert(t, r)
			end
			return t
		end,
		__set = function()
			return true
		end,
	}
	self._overrides[remotesFolder] = setmetatable(remotesProxyOverrides, {
		__index = function(_, k)
			if type(k) ~= "string" or not k:match("^%u") then
				return nil
			end
			-- a real Folder member (Name, ChildAdded, GetChildren...) is not a remote
			if pcall(function()
				return remotesFolder[k]
			end) then
				return nil
			end
			return getRemote(k)
		end,
	})

	-- ReplicatedStorage: real, but Remotes / PlayerData are the fake ones
	local RS = game:GetService("ReplicatedStorage")
	local function rsChild(name)
		if name == "Remotes" then
			return wrap(remotesFolder)
		elseif name == "PlayerData" then
			return wrap(playerDataRoot)
		end
		return nil
	end
	self._overrides[RS] = setmetatable({
		WaitForChild = function(_, name, t)
			return rsChild(name) or sb:_call(RS, "WaitForChild", RS.WaitForChild, name, t)
		end,
		FindFirstChild = function(_, name, r)
			return rsChild(name) or wrap(RS:FindFirstChild(name, r))
		end,
	}, {
		__index = function(_, k)
			return rsChild(k)
		end,
	})

	-- workspace + camera
	local cam = workspace.CurrentCamera
	local camSignals = {}
	self._overrides[cam] = {
		ViewportSize = Vector2.new(o.Width, o.Height),
		GetPropertyChangedSignal = function(_, prop)
			if prop == "ViewportSize" then
				camSignals[prop] = camSignals[prop] or FakeSignal()
				return camSignals[prop]
			end
			return wrap(cam:GetPropertyChangedSignal(prop))
		end,
	}
	self._overrides[workspace] = {
		CurrentCamera = wrap(cam),
	}

	-- services
	local fakeServices = {}
	local UIS = game:GetService("UserInputService")
	local touch = o.Touch
	fakeServices.UserInputService = self:_fake("Instance", {
		Name = "UserInputService", ClassName = "UserInputService",
		TouchEnabled = touch, KeyboardEnabled = not touch, MouseEnabled = not touch, GamepadEnabled = false,
		AccelerometerEnabled = touch, GyroscopeEnabled = touch, VREnabled = false,
		MouseBehavior = Enum.MouseBehavior.Default, MouseIconEnabled = true, ModalEnabled = false,
		PreferredInput = touch and Enum.PreferredInput.Touch or Enum.PreferredInput.KeyboardAndMouse,
		InputBegan = FakeSignal(), InputEnded = FakeSignal(), InputChanged = FakeSignal(),
		TouchStarted = FakeSignal(), TouchEnded = FakeSignal(), TouchMoved = FakeSignal(), TouchTap = FakeSignal(),
		TouchSwipe = FakeSignal(), TouchPinch = FakeSignal(), TouchLongPress = FakeSignal(), JumpRequest = FakeSignal(),
		LastInputTypeChanged = FakeSignal(), GamepadConnected = FakeSignal(), GamepadDisconnected = FakeSignal(),
		WindowFocused = FakeSignal(), WindowFocusReleased = FakeSignal(), TextBoxFocused = FakeSignal(),
		TextBoxFocusReleased = FakeSignal(),
		GetLastInputType = function()
			return touch and Enum.UserInputType.Touch or Enum.UserInputType.MouseButton1
		end,
		GetMouseLocation = function()
			return Vector2.zero
		end,
		IsKeyDown = function()
			return false
		end,
		IsMouseButtonPressed = function()
			return false
		end,
		GetConnectedGamepads = function()
			return {}
		end,
		GetNavigationGamepads = function()
			return {}
		end,
		GetFocusedTextBox = function()
			return wrap(UIS:GetFocusedTextBox())
		end,
		GetStringForKeyCode = function(_, k)
			return UIS:GetStringForKeyCode(k)
		end,
		GetPropertyChangedSignal = function()
			return FakeSignal()
		end,
		GetKeysPressed = function()
			return {}
		end,
		GetGamepadConnected = function()
			return false
		end,
		GamepadSupports = function()
			return false
		end,
		GetImageForKeyCode = function(_, k)
			return UIS:GetImageForKeyCode(k)
		end,
	})
	fakeServices.ContextActionService = self:_fake("Instance", {
		Name = "ContextActionService",
		BindAction = function() end, BindActionAtPriority = function() end, UnbindAction = function() end,
		BindActivate = function() end, UnbindActivate = function() end, UnbindAllActions = function() end,
		GetButton = function() return nil end, SetTitle = function() end, SetImage = function() end,
		SetPosition = function() end, SetDescription = function() end, GetAllBoundActionInfo = function() return {} end,
		LocalToolEquipped = FakeSignal(), LocalToolUnequipped = FakeSignal(),
	})
	local purchaseFinished, gamepassFinished, promptFinished = FakeSignal(), FakeSignal(), FakeSignal()
	local MPS = game:GetService("MarketplaceService")
	fakeServices.MarketplaceService = self:_fake("Instance", {
		Name = "MarketplaceService",
		PromptProductPurchaseFinished = purchaseFinished, PromptGamePassPurchaseFinished = gamepassFinished,
		PromptPurchaseFinished = promptFinished, PromptBundlePurchaseFinished = FakeSignal(),
		PromptSubscriptionPurchaseFinished = FakeSignal(), PromptPremiumPurchaseFinished = FakeSignal(),
		PromptProductPurchase = function(_, _, id)
			log("purchase", "compra simulada: produto " .. tostring(id))
			task.delay(0.3, function()
				purchaseFinished:Fire(sb.Player.UserId, id, true)
			end)
		end,
		PromptGamePassPurchase = function(_, _, id)
			log("purchase", "compra simulada: gamepass " .. tostring(id))
			task.delay(0.3, function()
				gamepassFinished:Fire(sb.Player, id, true)
			end)
		end,
		PromptPurchase = function(_, _, id)
			log("purchase", "compra simulada: item " .. tostring(id))
			task.delay(0.3, function()
				promptFinished:Fire(sb.Player, id, true)
			end)
		end,
		PromptSubscriptionPurchase = function(_, _, id)
			log("purchase", "compra simulada: assinatura " .. tostring(id))
		end,
		PromptPremiumPurchase = function() end,
		PromptBundlePurchase = function() end,
		UserOwnsGamePassAsync = function()
			return false
		end,
		PlayerOwnsAsset = function()
			return false
		end,
		PlayerOwnsBundle = function()
			return false
		end,
		GetProductInfo = function(_, ...)
			local ok, r = pcall(MPS.GetProductInfo, MPS, ...)
			return ok and r or { Name = "Produto", PriceInRobux = 99, Description = "" }
		end,
		GetProductInfoAsync = function(_, ...)
			local ok, r = pcall(MPS.GetProductInfo, MPS, ...)
			return ok and r or { Name = "Produto", PriceInRobux = 99, Description = "" }
		end,
		GetDeveloperProductsAsync = function()
			return { IsFinished = true, GetCurrentPage = function() return {} end, AdvanceToNextPageAsync = function() end }
		end,
		GetUserSubscriptionStatusAsync = function()
			return { IsSubscribed = false, IsRenewing = false }
		end,
	})
	fakeServices.GuiService = self:_fake("Instance", {
		Name = "GuiService",
		GetGuiInset = function()
			return Vector2.new(0, o.TopInset), Vector2.zero
		end,
		TopbarInset = Rect.new(o.TopbarLeft, 0, o.Width - o.TopbarRight, o.TopInset),
		IsTenFootInterface = function()
			return false
		end,
		MenuIsOpen = false, AutoSelectGuiEnabled = false, GuiNavigationEnabled = false, SelectedObject = nil,
		PreferredTransparency = 1, ReducedMotionEnabled = false, TouchControlsEnabled = touch,
		MenuOpened = FakeSignal(), MenuClosed = FakeSignal(),
		GetPropertyChangedSignal = function()
			return FakeSignal()
		end,
		Select = function() end, AddSelectionParent = function() end, RemoveSelectionGroup = function() end,
		CloseInspectMenu = function() end, InspectPlayerFromUserId = function() end,
		SetEmotesMenuOpen = function() end, GetEmotesMenuOpen = function() return false end,
		GetInspectMenuEnabled = function() return false end, SetInspectMenuEnabled = function() end,
	})
	local Players = game:GetService("Players")
	local playerAdded = FakeSignal()
	fakeServices.Players = self:_fake("Instance", {
		Name = "Players", ClassName = "Players",
		LocalPlayer = playerProxy, MaxPlayers = 12, RespawnTime = 5,
		PlayerAdded = playerAdded, PlayerRemoving = FakeSignal(), PlayerMembershipChanged = FakeSignal(),
		GetPlayers = function()
			return { playerProxy }
		end,
		GetPlayerFromCharacter = function(_, c)
			if c == wrap(character) then
				return playerProxy
			end
			return nil
		end,
		GetPlayerByUserId = function(_, id)
			if id == playerProxy.UserId then
				return playerProxy
			end
			return nil
		end,
		FindFirstChild = function(_, name)
			if name == playerFolder.Name then
				return playerProxy
			end
			return nil
		end,
		WaitForChild = function(_, name)
			if name == playerFolder.Name then
				return playerProxy
			end
			return nil
		end,
		GetChildren = function()
			return { playerProxy }
		end,
		GetUserThumbnailAsync = function(_, ...)
			local ok, a, b = pcall(Players.GetUserThumbnailAsync, Players, ...)
			if ok then
				return a, b
			end
			return "rbxasset://textures/ui/GuiImagePlaceholder.png", true
		end,
		GetNameFromUserIdAsync = function()
			return playerFolder.Name
		end,
		GetUserIdFromNameAsync = function()
			return 1
		end,
		GetFriendsAsync = function()
			return { IsFinished = true, GetCurrentPage = function() return {} end, AdvanceToNextPageAsync = function() end }
		end,
		GetHumanoidDescriptionFromUserId = function() return Instance.new("HumanoidDescription") end,
		GetPropertyChangedSignal = function()
			return FakeSignal()
		end,
	})
	local function noopService(name, extra)
		local t = extra or {}
		t.Name = name
		return sb:_fake("Instance", setmetatable(t, {
			__index = function(_, k)
				if type(k) == "string" and k:match("^%u") then
					return function()
						return nil
					end
				end
				return nil
			end,
		}))
	end
	fakeServices.TeleportService = noopService("TeleportService", { LocalPlayerArrivedFromTeleport = FakeSignal(), TeleportInitFailed = FakeSignal() })
	fakeServices.AnalyticsService = noopService("AnalyticsService")
	fakeServices.BadgeService = noopService("BadgeService", {
		UserHasBadgeAsync = function()
			return false
		end,
	})
	fakeServices.PolicyService = noopService("PolicyService", {
		GetPolicyInfoForPlayerAsync = function()
			return {
				AreAdsAllowed = true, ArePaidRandomItemsRestricted = false, AllowedExternalLinkReferences = {},
				IsPaidItemTradingAllowed = true, IsSubjectToChinaPolicies = false, IsContentSharingAllowed = true,
			}
		end,
	})
	fakeServices.SocialService = noopService("SocialService", {
		CanSendGameInviteAsync = function() return false end,
		GameInvitePromptClosed = FakeSignal(), CallInviteStateChanged = FakeSignal(),
	})
	fakeServices.TextChatService = noopService("TextChatService", { MessageReceived = FakeSignal(), SendingMessage = FakeSignal() })
	fakeServices.AdService = noopService("AdService")
	fakeServices.ExperienceNotificationService = noopService("ExperienceNotificationService")
	fakeServices.VoiceChatService = noopService("VoiceChatService", {
		IsVoiceEnabledForUserIdAsync = function() return false end,
	})
	fakeServices.StarterGui = noopService("StarterGui", {
		GetCore = function() return nil end,
		GetCoreGuiEnabled = function() return true end,
		ScreenOrientation = Enum.ScreenOrientation.LandscapeSensor,
	})
	fakeServices.ReplicatedFirst = wrap(game:GetService("ReplicatedFirst"))

	local RunService = game:GetService("RunService")
	local rsOverrides = {
		IsClient = function() return true end,
		IsServer = function() return false end,
		IsStudio = function() return true end,
		IsRunning = function() return true end,
		IsEdit = function() return false end,
		IsRunMode = function() return false end,
		BindToRenderStep = function(_, name, _, fn)
			sb._renderBinds = sb._renderBinds or {}
			local c = RunService.Heartbeat:Connect(function(dt)
				if not sb.Stopped then
					fn(dt)
				end
			end)
			sb._renderBinds[name] = c
			table.insert(sb.Connections, c)
		end,
		UnbindFromRenderStep = function(_, name)
			local c = sb._renderBinds and sb._renderBinds[name]
			if c then
				c:Disconnect()
			end
		end,
		RenderStepped = wrap(RunService.Heartbeat),
		PreRender = wrap(RunService.Heartbeat),
	}
	self._overrides[RunService] = rsOverrides

	local TweenService = game:GetService("TweenService")
	self._overrides[TweenService] = {
		Create = function(_, inst, info, goal)
			local real = unwrap(inst)
			if not sb._isOwned(real) then
				local dummy = sb:_fake("Instance", { PlaybackState = Enum.PlaybackState.Completed, Completed = FakeSignal() })
				dummy.Play = function()
					dummy.Completed:Fire(Enum.PlaybackState.Completed)
				end
				dummy.Cancel, dummy.Pause, dummy.Destroy = function() end, function() end, function() end
				return dummy
			end
			return wrap(TweenService:Create(real, info, unwrap(goal)))
		end,
	}

	local CollectionService = game:GetService("CollectionService")
	self._overrides[CollectionService] = {
		GetTagged = function(_, tag)
			local t = {}
			for _, inst in CollectionService:GetTagged(tag) do
				if sb._isOwned(inst) then
					table.insert(t, wrap(inst))
				end
			end
			return t
		end,
		GetInstanceAddedSignal = function(_, tag)
			local s = FakeSignal()
			table.insert(sb.Connections, CollectionService:GetInstanceAddedSignal(tag):Connect(function(inst)
				if sb._isOwned(inst) and not sb.Stopped then
					s:Fire(wrap(inst))
				end
			end))
			return s
		end,
		GetInstanceRemovedSignal = function(_, tag)
			local s = FakeSignal()
			table.insert(sb.Connections, CollectionService:GetInstanceRemovedSignal(tag):Connect(function(inst)
				if sb._isOwned(inst) and not sb.Stopped then
					s:Fire(wrap(inst))
				end
			end))
			return s
		end,
	}

	local function getService(name)
		if fakeServices[name] then
			return fakeServices[name]
		end
		if name == "Workspace" then
			return wrap(workspace)
		end
		local ok, svc = pcall(game.GetService, game, name)
		if ok and svc then
			return wrap(svc)
		end
		return nil
	end
	self.GetService = getService

	local gameProxyOverrides = setmetatable({
		GetService = function(_, name)
			return getService(name)
		end,
		FindService = function(_, name)
			return getService(name)
		end,
		IsLoaded = function()
			return true
		end,
		Loaded = FakeSignal(),
		Workspace = wrap(workspace),
		BindToClose = function() end,
	}, {
		__index = function(_, k)
			if type(k) == "string" and fakeServices[k] then
				return fakeServices[k]
			end
			return nil
		end,
	})
	self._overrides[game] = gameProxyOverrides
	self.Game = wrap(game)
	self.Workspace = wrap(workspace)
	-- `game.Players` etc: services reached by indexing also go through getService
	local realGameIndex = self._overrides[game]
	setmetatable(realGameIndex, {
		__index = function(_, k)
			if type(k) == "string" then
				if fakeServices[k] then
					return fakeServices[k]
				end
				local ok, svc = pcall(game.FindService, game, k)
				if ok and svc then
					return getService(k)
				end
			end
			return nil
		end,
	})
end

function Sandbox:_makeCharacter(name)
	local model = Instance.new("Model")
	model.Name = name
	local root = Instance.new("Part")
	root.Name = "HumanoidRootPart"
	root.Size = Vector3.new(2, 2, 1)
	root.Anchored = true
	root.Parent = model
	local head = Instance.new("Part")
	head.Name = "Head"
	head.Size = Vector3.new(1, 1, 1)
	head.Anchored = true
	head.Parent = model
	local hum = Instance.new("Humanoid")
	hum.Parent = model
	local animator = Instance.new("Animator")
	animator.Parent = hum
	model.PrimaryPart = root
	model.Parent = self.World
	return model
end

-- profile template -> value objects, like the live server/replicator do
function Sandbox:_fillData(folder, data)
	for k, v in data do
		if type(v) == "table" then
			local sub = Instance.new("Folder")
			sub.Name = k
			sub.Parent = folder
			self:_fillData(sub, v)
		else
			local class = type(v) == "boolean" and "BoolValue" or type(v) == "number" and "NumberValue" or "StringValue"
			local val = Instance.new(class)
			val.Name = k
			val.Value = v
			val.Parent = folder
		end
	end
end

function Sandbox:_describe(...)
	local parts = {}
	for i = 1, select("#", ...) do
		local v = select(i, ...)
		local s
		if type(v) == "table" then
			local ok, j = pcall(RealHttp.JSONEncode, RealHttp, self._unwrap(v))
			s = ok and j or "{...}"
		else
			s = tostring(v)
		end
		if #s > 60 then
			s = s:sub(1, 57) .. "..."
		end
		table.insert(parts, s)
	end
	return table.concat(parts, ", ")
end

-- Running code ------------------------------------------------------------
local registryKey = "__DevicePreviewSandbox"

function Sandbox:_env(scriptReal)
	local sb = self
	local fakeG, fakeShared = {}, {}
	local trackedTask = setmetatable({
		spawn = function(f, ...)
			local th = task.spawn(f, ...)
			table.insert(sb.Threads, th)
			return th
		end,
		defer = function(f, ...)
			local th = task.defer(f, ...)
			table.insert(sb.Threads, th)
			return th
		end,
		delay = function(t, f, ...)
			local th = task.delay(t, f, ...)
			table.insert(sb.Threads, th)
			return th
		end,
		wait = function(t)
			if sb.Stopped then
				coroutine.yield()
			end
			return task.wait(t)
		end,
	}, { __index = task })
	local env = {
		game = self.Game,
		workspace = self.Workspace,
		Workspace = self.Workspace,
		script = self._wrap(scriptReal),
		require = function(m)
			return sb:Require(m)
		end,
		Instance = setmetatable({
			new = function(class, parent)
				local inst = Instance.new(class)
				sb._owned[inst] = true
				local p = sb._wrap(inst)
				if parent ~= nil then
					p.Parent = parent
				end
				return p
			end,
			fromExisting = function(x)
				local inst = Instance.fromExisting(sb._unwrap(x))
				sb._owned[inst] = true
				return sb._wrap(inst)
			end,
		}, { __index = Instance }),
		typeof = function(v)
			if type(v) == "table" then
				if sb._realOf[v] then
					return "Instance"
				end
				local k = sb._fakeKind[v]
				if k then
					return k
				end
			end
			return typeof(v)
		end,
		task = trackedTask,
		wait = function(t)
			return trackedTask.wait(t)
		end,
		spawn = function(f)
			return trackedTask.spawn(f)
		end,
		delay = function(t, f)
			return trackedTask.delay(t, f)
		end,
		_G = fakeG,
		shared = fakeShared,
		plugin = nil,
		settings = settings,
		UserSettings = UserSettings,
		__dpErr = function(name, err)
			sb.Log("error", name .. ": " .. tostring(err))
		end,
	}
	self._sharedG = self._sharedG or fakeG
	self._sharedShared = self._sharedShared or fakeShared
	env._G, env.shared = self._sharedG, self._sharedShared
	return env
end

local HEADER_NAMES = { "game", "workspace", "Workspace", "script", "require", "Instance", "typeof", "task", "wait",
	"spawn", "delay", "_G", "shared", "plugin", "settings", "UserSettings", "__dpErr" }
local HEADER = "local " .. table.concat(HEADER_NAMES, ",") .. " = shared." .. registryKey .. "(%q);"

function Sandbox:_compile(scriptReal, asFunction)
	local ok, src = pcall(function()
		return scriptReal.Source
	end)
	if not ok or type(src) ~= "string" then
		error("sem acesso ao código de " .. scriptReal:GetFullName())
	end
	local id = RealHttp:GenerateGUID(false)
	self._envs = self._envs or {}
	self._envs[id] = self:_env(scriptReal)
	-- one resolver shared by every sandbox: id -> env values
	if not rawget(_G, "__DevicePreviewEnvs") then
		rawset(_G, "__DevicePreviewEnvs", {})
	end
	_G.__DevicePreviewEnvs[id] = self._envs[id]
	shared[registryKey] = function(key)
		local env = _G.__DevicePreviewEnvs[key]
		local out = {}
		for i, n in HEADER_NAMES do
			out[i] = env[n]
		end
		return table.unpack(out, 1, #HEADER_NAMES)
	end
	-- "export type" is only valid at top level; the body is wrapped in a function
	local body = src:gsub("export type", "type")
	if asFunction then
		body = "return function(...) " .. body .. "\nend"
	else
		-- keep the module's original error (require only reports a generic one)
		body = "local __ok, __r = xpcall(function(...) " .. body .. "\nend, function(e) return tostring(e) .. '\\n' .. debug.traceback() end) "
			.. "if not __ok then __dpErr(" .. string.format("%q", scriptReal:GetFullName())
			.. ", __r) error(__r, 0) end return __r"
	end
	local module = Instance.new("ModuleScript")
	module.Name = scriptReal.Name
	module.Source = string.format(HEADER, id) .. body
	return module
end

function Sandbox:Require(m)
	local real = self._unwrap(m)
	if type(real) == "number" then
		self._logOnce("req:" .. real, "error", "require por id ignorado: " .. real)
		return nil
	end
	self._modules = self._modules or {}
	local cached = self._modules[real]
	if cached then
		if cached.loading then
			while cached.loading do
				task.wait()
			end
		end
		if cached.err then
			error(cached.err, 2)
		end
		return cached.value
	end
	local entry = { loading = true }
	self._modules[real] = entry
	local ok, result = pcall(function()
		return require(self:_compile(real, false))
	end)
	entry.loading = false
	if not ok then
		entry.err = tostring(result)
		self.Log("error", "require " .. real:GetFullName() .. ": " .. entry.err)
		error(entry.err, 2)
	end
	entry.value = result
	return result
end

function Sandbox:RunScript(scriptReal)
	local ok, fnOrErr = pcall(function()
		return require(self:_compile(scriptReal, true))
	end)
	if not ok then
		self.Log("error", "script " .. scriptReal:GetFullName() .. ": " .. tostring(fnOrErr))
		return
	end
	local th = task.spawn(function()
		local ok2, err = pcall(fnOrErr)
		if not ok2 then
			self.Log("error", scriptReal:GetFullName() .. ": " .. tostring(err))
		end
	end)
	table.insert(self.Threads, th)
end

-- Boot like a client: StarterGui -> PlayerGui (+ its LocalScripts), then StarterPlayerScripts
function Sandbox:Start(options)
	options = options or {}
	self:_buildEnvironment()
	local StarterGui = game:GetService("StarterGui")
	local guiScripts = {}
	for _, child in StarterGui:GetChildren() do
		if child.Archivable and not (options.SkipGui and options.SkipGui[child.Name]) then
			local c = child:Clone()
			if c then
				self._owned[c] = true
				self:_setParent(c, self.PlayerGui)
				for _, d in (self._mounted[c] or c):GetDescendants() do
					if d:IsA("LocalScript") and d.Enabled then
						table.insert(guiScripts, d)
					end
				end
				if c:IsA("LocalScript") and c.Enabled then
					table.insert(guiScripts, c)
				end
			end
		end
	end
	for _, s in guiScripts do
		self:RunScript(s)
	end
	-- like Roblox: StarterPlayerScripts are copied into PlayerScripts and run from there
	local sps = game:GetService("StarterPlayer"):FindFirstChild("StarterPlayerScripts")
	if sps then
		for _, original in sps:GetChildren() do
			if original.Archivable and not (options.SkipScripts and options.SkipScripts[original.Name]) then
				local c = original:Clone()
				if c then
					self._owned[c] = true
					c.Parent = self.PlayerScripts
				end
			end
		end
		for _, child in self.PlayerScripts:GetChildren() do
			if child:IsA("LocalScript") and child.Enabled and not (options.SkipScripts and options.SkipScripts[child.Name]) then
				self:RunScript(child)
			elseif child:IsA("Folder") and not (options.SkipScripts and options.SkipScripts[child.Name]) then
				for _, d in child:GetDescendants() do
					if d:IsA("LocalScript") and d.Enabled then
						self:RunScript(d)
					end
				end
			end
		end
	end
end

function Sandbox:Stop()
	self.Stopped = true
	for _, c in self.Connections do
		pcall(function()
			c:Disconnect()
		end)
	end
	for _, th in self.Threads do
		pcall(task.cancel, th)
	end
	for _, f in self._mounted do
		pcall(function()
			f:Destroy()
		end)
	end
	if self._envs and _G.__DevicePreviewEnvs then
		for id in self._envs do
			_G.__DevicePreviewEnvs[id] = nil
		end
	end
	pcall(function()
		self.World:Destroy()
	end)
end

return Sandbox
