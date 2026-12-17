--[[
	DevicePreviewLoader - the only file installed in the Studio Plugins folder.
	It loads the preview code (src/DevicePreview.lua + Sandbox.lua) from a local server and runs it,
	so "Recarregar" picks up changes without restarting Studio.

	Edit:  toolbar buttons "Device Preview" (open/close) and "Recarregar" (fetch + restart).
	Play:  runs the last code loaded in Edit (kept in the plugin settings).
	Server: python -m http.server 34875 --bind 127.0.0.1 --directory src
]]

local RunService = game:GetService("RunService")
local HttpService = game:GetService("HttpService")

-- Where the code comes from, in order: local dev server, the public GitHub repo, the embedded copy.
local SOURCES = {
	"http://localhost:34875/", -- serve.ps1 (dev machine)
	"https://raw.githubusercontent.com/devtorael/DevicePreview/main/src/", -- auto-update on any PC
}
local EMBEDDED = nil -- build.py puts every file's source here (works with no server)
local FILES = { "DevicePreview.lua", "Sandbox.lua", "Scenarios.lua" } -- first = entry point
local SETTING = "DevicePreviewSources" -- JSON { [file] = source }

local isRunning = RunService:IsRunning()
if isRunning and not RunService:IsClient() then
	return
end

local widget = plugin:CreateDockWidgetPluginGui(
	isRunning and "DevicePreview_Play" or "DevicePreview_Edit",
	-- Play: docked on the right and forced open, so it never ends up behind Studio.
	DockWidgetPluginGuiInfo.new(
		isRunning and Enum.InitialDockState.Right or Enum.InitialDockState.Float,
		isRunning,
		isRunning,
		1000, 520, 300, 200
	)
)
widget.Title = "Device Preview"
if isRunning then
	widget.Enabled = true
end

local cleanup

local function stop()
	if cleanup then
		pcall(cleanup)
		cleanup = nil
	end
end

local function compile(name, source)
	local module = Instance.new("ModuleScript")
	module.Name = name:gsub("%.lua$", "")
	module.Source = source
	return require(module)
end

local function run(sources)
	stop()
	local modules = {}
	-- other files are required on demand by the entry module: loadModule("Sandbox")
	local function loadModule(name)
		local file = name .. ".lua"
		if modules[file] == nil then
			assert(sources[file], "arquivo não carregado: " .. file)
			modules[file] = compile(file, sources[file])
		end
		return modules[file]
	end
	local ok, start = pcall(compile, FILES[1], sources[FILES[1]] or "")
	if not ok or type(start) ~= "function" then
		warn("[DevicePreview] erro ao carregar: " .. tostring(start))
		return false
	end
	local ok2, result = pcall(start, plugin, widget, loadModule)
	if not ok2 then
		warn("[DevicePreview] erro ao iniciar: " .. tostring(result))
		return false
	end
	cleanup = result
	return true
end

local function savedSources()
	local ok, t = pcall(function()
		return HttpService:JSONDecode(plugin:GetSetting(SETTING))
	end)
	return ok and type(t) == "table" and t or nil
end

local function fetchFrom(base)
	local sources = {}
	for _, file in FILES do
		-- the query string skips GitHub's raw cache, so Recarregar gets the latest push
		local ok, source = pcall(HttpService.GetAsync, HttpService, base .. file .. "?t=" .. os.time(), true)
		if not ok or type(source) ~= "string" or #source == 0 or source:sub(1, 3) == "404" then
			return nil, tostring(source)
		end
		sources[file] = source
	end
	return sources
end

-- Edit: first source that answers wins; then the embedded copy, then the last saved one.
local function fetchAndRun()
	local reasons = {}
	for _, base in SOURCES do
		local sources, err = fetchFrom(base)
		if sources then
			if run(sources) then
				plugin:SetSetting(SETTING, HttpService:JSONEncode(sources))
				print("[DevicePreview] carregado de " .. base)
			end
			return
		end
		table.insert(reasons, base .. ": " .. tostring(err))
	end
	local saved = EMBEDDED or savedSources()
	warn("[DevicePreview] nenhuma fonte respondeu; usando " .. (EMBEDDED and "o código embutido" or "a última versão salva")
		.. "\n" .. table.concat(reasons, "\n"))
	if saved then
		run(saved)
	end
end

plugin.Unloading:Connect(stop)

if isRunning then
	local saved = EMBEDDED or savedSources()
	if saved then
		run(saved)
	else
		warn("[DevicePreview] nenhum código salvo: clique em Recarregar no Edit primeiro")
	end
	return
end

local toolbar = plugin:CreateToolbar("Device Preview")
local openButton = toolbar:CreateButton("DevicePreviewOpen", "Abrir/fechar o preview", "rbxasset://textures/ui/GuiImagePlaceholder.png", "Device Preview")
local reloadButton = toolbar:CreateButton("DevicePreviewReload", "Buscar o código novo e reiniciar o preview", "rbxasset://textures/ui/GuiImagePlaceholder.png", "Recarregar")
openButton.ClickableWhenViewportHidden = true
reloadButton.ClickableWhenViewportHidden = true

openButton.Click:Connect(function()
	widget.Enabled = not widget.Enabled
end)
widget:GetPropertyChangedSignal("Enabled"):Connect(function()
	openButton:SetActive(widget.Enabled)
end)
reloadButton.Click:Connect(function()
	reloadButton:SetActive(false)
	fetchAndRun()
end)

fetchAndRun()
