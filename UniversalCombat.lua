--[[
	UniversalCombat.lua
	Universal ESP + camera aimbot + silent aim for Roblox (executor script).

	Built from the combat code in deobfuscated.lua (BloxStrike script):
	  - target picking, FOV test, visibility raycast, sticky target, smoothing, prediction,
	    hit/head chance, ESP data (health, name, team, distance)
	Everything game-specific (GameId kick, Workspace.Characters, attributes, getgc module hooks)
	was removed or moved into the optional Config.Adapter.

	STATUS: not executed anywhere. Written without a Roblox client or a Luau parser.
	Syntax is plain Lua-compatible Luau (no +=, no continue, no type annotations).

	Hotkeys (change in Config.Keys):  F1 ESP, F2 aimbot, F3 silent aim, End unload.
	Aimbot is active only while Config.Aimbot.Key is held (default: right mouse button).
	Runtime tweaking from the executor console: getgenv().UniversalCombatConfig.Silent.Fov = 300
]]

local genv = (type(getgenv) == "function" and getgenv()) or _G

if type(genv.UniversalCombatUnload) == "function" then
	pcall(genv.UniversalCombatUnload)
end

if not game:IsLoaded() then
	game.Loaded:Wait()
end

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local StarterGui = game:GetService("StarterGui")
local Workspace = game:GetService("Workspace")
local LocalPlayer = Players.LocalPlayer

--------------------------------------------------------------------------------
-- Config
--------------------------------------------------------------------------------
local Config = {
	TeamCheck = true,        -- enemies = different Player.Team; if either side has no team, everyone is an enemy
	CenterMode = "Screen",   -- "Screen" (crosshair at viewport center) or "Mouse" (FOV centered on the cursor)
	Debug = false,           -- logs the first 60 ray/camera calls made by the GAME: use it to learn which silent-aim method the game uses

	Keys = {
		Esp = Enum.KeyCode.F1,
		Aimbot = Enum.KeyCode.F2,
		Silent = Enum.KeyCode.F3,
		Unload = Enum.KeyCode.End,
	},

	Bones = {
		Head = { "Head" },
		Torso = { "UpperTorso", "Torso", "HumanoidRootPart" },
	},

	Esp = {
		Enabled = true,
		Boxes = true,
		Names = true,
		Health = true,
		Distance = true,
		Tracers = false,
		ShowTeam = false,
		MaxDistance = 2500,
		TextSize = 13,
		EnemyColor = Color3.fromRGB(255, 70, 70),
		TeamColor = Color3.fromRGB(70, 200, 120),
		-- Box height is derived from the root part position. Approximate for default R6/R15 rigs, uncalibrated.
		TopOffset = 2.9,
		BottomOffset = 3.1,
	},

	Aimbot = {
		Enabled = false,
		Key = Enum.UserInputType.MouseButton2, -- Enum.UserInputType or Enum.KeyCode; nil = always on while enabled
		Method = "Camera",     -- "Camera" writes Camera.CFrame; "Mouse" uses mousemoverel (needs executor support)
		Bone = "Head",
		Priority = "Crosshair", -- "Crosshair", "Distance" or "Health"
		Fov = 150,             -- pixels
		ShowFov = true,
		VisibleOnly = true,
		Sticky = true,
		MaxDistance = 1500,
		Smooth = 4,            -- 1 = snap, higher = slower. Untuned.
		FovColor = Color3.fromRGB(232, 160, 76),
	},

	Silent = {
		Enabled = false,
		HitChance = 100,       -- percent, rolled about every 0.1 s, not per bullet
		HeadChance = 100,      -- percent of rolls that aim at the head instead of the torso
		Priority = "Crosshair",
		Fov = 220,
		ShowFov = false,
		VisibleOnly = true,
		MaxDistance = 2000,
		Predict = false,
		PredictExtra = 0.02,   -- seconds added to the network ping
		MaxPredictSpeed = 60,  -- studs/s: faster targets are not led (same guard as the original)
		OriginRadius = 25,     -- only redirect rays that start within this many studs of the camera
		FovColor = Color3.fromRGB(110, 170, 255),
		-- Which engine calls get redirected. Which one a given game uses is unknown until you test it (see Debug).
		Methods = {
			Raycast = true,       -- Workspace:Raycast
			FindPartOnRay = true, -- Workspace:FindPartOnRay / WithIgnoreList / WithWhitelist
			Mouse = true,         -- Mouse.Hit / Mouse.Target / Mouse.UnitRay
			CameraRay = false,    -- Camera:ViewportPointToRay / ScreenPointToRay
		},
	},

	-- Optional: for games that do not use Humanoid characters or Player.Team.
	-- Adapter.GetEntities() must return an array of:
	--   { Player = Player|nil, Character = Model, Root = BasePart, Enemy = boolean,
	--     Health = number, MaxHealth = number, Name = string }
	-- Adapter.SelfAlive() must return boolean.
	-- Example shape taken from deobfuscated.lua (BloxStrike), NOT verified here: characters live in
	-- Workspace.Characters, health is the "Health" attribute, death is the "Dead" attribute, team is the
	-- Player attribute "Team".
	Adapter = nil,
}

genv.UniversalCombatConfig = Config

--------------------------------------------------------------------------------
-- Capabilities and state
--------------------------------------------------------------------------------
local Caps = {
	Drawing = (type(Drawing) == "table" or type(Drawing) == "userdata") and type(Drawing.new) == "function",
	Hook = type(hookmetamethod) == "function" and type(getnamecallmethod) == "function" and type(checkcaller) == "function",
	MouseMove = type(mousemoverel) == "function",
}

local wrapC = (type(newcclosure) == "function" and newcclosure) or function(f)
	return f
end

local STICKY_SLACK = 1.5 -- from the original (StickySlack)

local State = {
	Alive = true,
	Connections = {},
	Camera = nil,
	CamPos = Vector3.new(0, 0, 0),
	Mouse = nil,
	SelfAlive = false,
	Entities = {},
	ByChar = {},
	AimChar = nil,
	AimPart = nil,
	SilentChar = nil,
	SilentPart = nil,
	SilentPos = nil,
	SilentCF = nil,
	SilentRay = nil,
	RollAt = 0,
	RollOk = true,
	HeadRoll = true,
	Faults = 0,
	DebugCount = 0,
	HooksInstalled = false,
}

pcall(function()
	State.Mouse = LocalPlayer:GetMouse()
end)

local function track(connection)
	State.Connections[#State.Connections + 1] = connection
	return connection
end

local function notify(text)
	pcall(function()
		StarterGui:SetCore("SendNotification", { Title = "UniversalCombat", Text = text, Duration = 3 })
	end)
end

--------------------------------------------------------------------------------
-- Entities and targeting
--------------------------------------------------------------------------------
local function isEnemy(player)
	if not Config.TeamCheck then
		return true
	end

	local myTeam = LocalPlayer.Team
	local theirTeam = player.Team

	if myTeam == nil or theirTeam == nil then
		return true
	end

	return theirTeam ~= myTeam
end

local function snapshot()
	local list = {}
	local adapter = Config.Adapter

	if adapter and adapter.GetEntities then
		local ok, result = pcall(adapter.GetEntities)

		if ok and type(result) == "table" then
			list = result
		end
	else
		for _, player in ipairs(Players:GetPlayers()) do
			if player ~= LocalPlayer then
				local character = player.Character
				local humanoid = character and character:FindFirstChildOfClass("Humanoid")
				local root = character and character:FindFirstChild("HumanoidRootPart")

				if humanoid and root and root:IsA("BasePart") and humanoid.Health > 0 then
					list[#list + 1] = {
						Player = player,
						Character = character,
						Root = root,
						Health = humanoid.Health,
						MaxHealth = humanoid.MaxHealth,
						Name = player.DisplayName,
						Enemy = isEnemy(player),
					}
				end
			end
		end
	end

	local byChar = {}

	for _, entity in ipairs(list) do
		byChar[entity.Character] = entity
	end

	State.Entities = list
	State.ByChar = byChar
end

local function selfAlive()
	local adapter = Config.Adapter

	if adapter and adapter.SelfAlive then
		local ok, result = pcall(adapter.SelfAlive)

		return ok and result == true
	end

	local character = LocalPlayer.Character
	local humanoid = character and character:FindFirstChildOfClass("Humanoid")

	return humanoid ~= nil and humanoid.Health > 0
end

local function bonePart(character, bone)
	local names = Config.Bones[bone] or Config.Bones.Head

	for _, name in ipairs(names) do
		local part = character:FindFirstChild(name)

		if part and part:IsA("BasePart") then
			return part
		end
	end

	local root = character:FindFirstChild("HumanoidRootPart")

	if root and root:IsA("BasePart") then
		return root
	end

	return nil
end

local rayParams = RaycastParams.new()
rayParams.FilterType = Enum.RaycastFilterType.Exclude
rayParams.IgnoreWater = true

-- Fix vs. original: the local character is always excluded (the original relied on the game's own folder layout).
local function visible(fromPos, part, targetCharacter)
	local filter = { targetCharacter }

	if State.Camera then
		filter[#filter + 1] = State.Camera
	end

	if LocalPlayer.Character then
		filter[#filter + 1] = LocalPlayer.Character
	end

	rayParams.FilterDescendantsInstances = filter

	return Workspace:Raycast(fromPos, part.Position - fromPos, rayParams) == nil
end

local function aimCenter(camera)
	if Config.CenterMode == "Mouse" then
		return UserInputService:GetMouseLocation()
	end

	return camera.ViewportSize / 2
end

-- opts: Bone, Fov (nil = no FOV limit), Visible, MaxDistance, Priority
local function pick(camera, opts)
	local camPos = State.CamPos
	local center = aimCenter(camera)
	local bestEntity, bestPart, bestScore

	for _, entity in ipairs(State.Entities) do
		if entity.Enemy then
			local part = bonePart(entity.Character, opts.Bone)

			if part then
				local distance = (part.Position - camPos).Magnitude

				if distance <= opts.MaxDistance then
					local screen, onScreen = camera:WorldToViewportPoint(part.Position)
					local pixels = (Vector2.new(screen.X, screen.Y) - center).Magnitude
					local inFov = (not opts.Fov) or (onScreen and pixels <= opts.Fov)

					if inFov and ((not opts.Visible) or visible(camPos, part, entity.Character)) then
						local score = distance

						if opts.Priority == "Crosshair" then
							score = onScreen and pixels or (1000000 + distance)
						elseif opts.Priority == "Health" then
							score = (entity.Health or 100) * 10000 + distance
						end

						if bestScore == nil or score < bestScore then
							bestEntity, bestPart, bestScore = entity, part, score
						end
					end
				end
			end
		end
	end

	return bestEntity, bestPart
end

local function stillValid(camera, character, part, opts)
	local entity = State.ByChar[character]

	if not (entity and entity.Enemy and part and part.Parent) then
		return false
	end

	if (part.Position - State.CamPos).Magnitude > opts.MaxDistance then
		return false
	end

	if opts.Fov then
		local screen, onScreen = camera:WorldToViewportPoint(part.Position)

		if not onScreen or (Vector2.new(screen.X, screen.Y) - aimCenter(camera)).Magnitude > opts.Fov * STICKY_SLACK then
			return false
		end
	end

	if opts.Visible and not visible(State.CamPos, part, character) then
		return false
	end

	return true
end

--------------------------------------------------------------------------------
-- Aimbot (camera lock)
--------------------------------------------------------------------------------
local function keyHeld(key)
	if key == nil then
		return true
	end

	if key.EnumType == Enum.UserInputType then
		return UserInputService:IsMouseButtonPressed(key)
	end

	return UserInputService:IsKeyDown(key)
end

-- Fix vs. original: guards against zero-length vectors (NaN CFrame) when the target sits on the camera
-- or when Lerp cancels out to a zero vector.
local function lookToward(camera, aimPos, smooth, dt)
	local cframe = camera.CFrame
	local position = cframe.Position
	local delta = aimPos - position

	if delta.Magnitude < 0.001 then
		return
	end

	local wanted = delta.Unit
	local direction = wanted

	if smooth > 1 then
		local alpha = 1 - (1 - 1 / smooth) ^ (dt * 60)
		local blended = cframe.LookVector:Lerp(wanted, alpha)

		if blended.Magnitude > 0.001 then
			direction = blended.Unit
		end
	end

	camera.CFrame = CFrame.lookAt(position, position + direction)
end

local function updateAimbot(camera, dt)
	local A = Config.Aimbot

	if not A.Enabled or not State.SelfAlive or not keyHeld(A.Key) or UserInputService:GetFocusedTextBox() ~= nil then
		State.AimChar, State.AimPart = nil, nil

		return
	end

	local opts = {
		Bone = A.Bone,
		Fov = A.Fov,
		Visible = A.VisibleOnly,
		MaxDistance = A.MaxDistance,
		Priority = A.Priority,
	}

	local keep = A.Sticky and State.AimChar ~= nil and State.AimPart ~= nil and stillValid(camera, State.AimChar, State.AimPart, opts)

	if not keep then
		local entity, part = pick(camera, opts)

		State.AimChar = entity and entity.Character or nil
		State.AimPart = part
	end

	local part = State.AimPart

	if not part then
		return
	end

	local smooth = math.max(A.Smooth, 1)

	if A.Method == "Mouse" and Caps.MouseMove then
		local screen, onScreen = camera:WorldToViewportPoint(part.Position)

		if onScreen then
			local center = aimCenter(camera)

			mousemoverel((screen.X - center.X) / smooth, (screen.Y - center.Y) / smooth)
		end
	else
		lookToward(camera, part.Position, smooth, dt)
	end
end

--------------------------------------------------------------------------------
-- Silent aim: per-frame target selection + metamethod hooks
--------------------------------------------------------------------------------
local RayMethods = {
	Raycast = true,
	FindPartOnRay = true,
	FindPartOnRayWithIgnoreList = true,
	FindPartOnRayWithWhitelist = true,
	ViewportPointToRay = true,
	ScreenPointToRay = true,
}

local PartRayMethods = {
	FindPartOnRay = true,
	FindPartOnRayWithIgnoreList = true,
	FindPartOnRayWithWhitelist = true,
}

local CameraRayMethods = {
	ViewportPointToRay = true,
	ScreenPointToRay = true,
}

local function chance(percent)
	return percent >= 100 or math.random() * 100 < percent
end

local function clearSilent()
	State.SilentChar, State.SilentPart, State.SilentPos = nil, nil, nil
	State.SilentCF, State.SilentRay = nil, nil
end

local function updateSilent(camera)
	local S = Config.Silent

	clearSilent()

	if not S.Enabled or not Caps.Hook or not State.SelfAlive then
		return
	end

	local now = os.clock()

	if now - State.RollAt > 0.1 then
		State.RollAt = now
		State.RollOk = chance(S.HitChance)
		State.HeadRoll = chance(S.HeadChance)
	end

	local entity, part = pick(camera, {
		Bone = State.HeadRoll and "Head" or "Torso",
		Fov = S.Fov,
		Visible = S.VisibleOnly,
		MaxDistance = S.MaxDistance,
		Priority = S.Priority,
	})

	if not entity then
		return
	end

	local position = part.Position

	if S.Predict then
		local velocity = entity.Root.AssemblyLinearVelocity

		if velocity.Magnitude <= S.MaxPredictSpeed then
			local ok, ping = pcall(LocalPlayer.GetNetworkPing, LocalPlayer)

			position = position + velocity * ((ok and ping or 0.05) + S.PredictExtra)
		end
	end

	State.SilentChar = entity.Character
	State.SilentPart = part
	State.SilentPos = position
	State.SilentCF = CFrame.new(position)

	local toTarget = position - State.CamPos

	if toTarget.Magnitude > 0.001 then
		State.SilentRay = Ray.new(State.CamPos, toTarget.Unit)
	end
end

-- Used inside the hooks: pure arithmetic only, no Instance method calls.
local function canRedirect(origin)
	return State.RollOk and (origin - State.CamPos).Magnitude <= Config.Silent.OriginRadius
end

local function aimDirection(origin, direction)
	local aim = State.SilentPos

	if not aim then
		return nil
	end

	local length = direction.Magnitude
	local toAim = aim - origin
	local distance = toAim.Magnitude

	if length < 0.001 or distance < 0.001 then
		return nil
	end

	return toAim.Unit * math.max(length, distance + 2)
end

local function debugLog(method, origin)
	if Config.Debug and State.DebugCount < 60 then
		State.DebugCount = State.DebugCount + 1

		local ok, caller = pcall(getcallingscript)

		warn(string.format("[UC] game called %s, origin %.1f studs from camera, script=%s",
			method, (origin - State.CamPos).Magnitude, ok and tostring(caller) or "?"))
	end
end

local function installHooks()
	if State.HooksInstalled or not Caps.Hook then
		return Caps.Hook
	end

	State.HooksInstalled = true

	local okNamecall, errNamecall = pcall(function()
		local oldNamecall

		oldNamecall = hookmetamethod(game, "__namecall", wrapC(function(self, ...)
			local method = getnamecallmethod()

			if State.Alive and RayMethods[method] and (self == Workspace or self == State.Camera) and not checkcaller() then
				local M = Config.Silent.Methods

				if self == Workspace then
					if method == "Raycast" then
						local origin, direction = ...

						if typeof(origin) == "Vector3" and typeof(direction) == "Vector3" then
							debugLog(method, origin)

							if State.SilentPos and M.Raycast and canRedirect(origin) then
								local newDirection = aimDirection(origin, direction)

								if newDirection then
									if setnamecallmethod then
										setnamecallmethod(method)
									end

									return oldNamecall(self, origin, newDirection, select(3, ...))
								end
							end
						end
					elseif PartRayMethods[method] then
						local ray = ...

						if typeof(ray) == "Ray" then
							debugLog(method, ray.Origin)

							if State.SilentPos and M.FindPartOnRay and canRedirect(ray.Origin) then
								local newDirection = aimDirection(ray.Origin, ray.Direction)

								if newDirection then
									if setnamecallmethod then
										setnamecallmethod(method)
									end

									return oldNamecall(self, Ray.new(ray.Origin, newDirection), select(2, ...))
								end
							end
						end
					end
				elseif CameraRayMethods[method] then
					if setnamecallmethod then
						setnamecallmethod(method)
					end

					local ray = oldNamecall(self, ...)

					if typeof(ray) == "Ray" then
						debugLog(method, ray.Origin)

						if State.SilentPos and M.CameraRay and canRedirect(ray.Origin) then
							local newDirection = aimDirection(ray.Origin, ray.Direction)

							if newDirection then
								return Ray.new(ray.Origin, newDirection)
							end
						end
					end

					return ray
				end
			end

			return oldNamecall(self, ...)
		end))
	end)

	if not okNamecall then
		warn("[UC] __namecall hook failed:", errNamecall)
	end

	local okIndex, errIndex = pcall(function()
		local oldIndex

		oldIndex = hookmetamethod(game, "__index", wrapC(function(self, key)
			if State.Alive and State.SilentPart and State.RollOk and self == State.Mouse and Config.Silent.Methods.Mouse and not checkcaller() then
				if key == "Hit" then
					return State.SilentCF
				elseif key == "Target" then
					return State.SilentPart
				elseif key == "UnitRay" and State.SilentRay then
					return State.SilentRay
				end
			end

			return oldIndex(self, key)
		end))
	end)

	if not okIndex then
		warn("[UC] __index hook failed:", errIndex)
	end

	return okNamecall or okIndex
end

--------------------------------------------------------------------------------
-- Drawing: ESP and FOV circles
--------------------------------------------------------------------------------
local EspObjects = {}
local Circles = {}

local function removeDrawing(drawing)
	pcall(function()
		drawing:Remove()
	end)
end

local function makeEsp()
	local function square(thickness)
		local d = Drawing.new("Square")

		d.Filled = false
		d.Thickness = thickness
		d.Transparency = 1
		d.Visible = false

		return d
	end

	local function text()
		local d = Drawing.new("Text")

		d.Size = Config.Esp.TextSize
		d.Center = true
		d.Outline = true
		d.Transparency = 1
		d.Visible = false

		return d
	end

	local function line(thickness)
		local d = Drawing.new("Line")

		d.Thickness = thickness
		d.Transparency = 1
		d.Visible = false

		return d
	end

	local o = {
		BoxOutline = square(3),
		Box = square(1),
		Name = text(),
		Dist = text(),
		HpBack = line(3),
		Hp = line(1),
		Tracer = line(1),
	}

	o.BoxOutline.Color = Color3.new(0, 0, 0)
	o.HpBack.Color = Color3.new(0, 0, 0)

	return o
end

local function hideEsp(object)
	for _, drawing in pairs(object) do
		if type(drawing) == "table" or type(drawing) == "userdata" then
			drawing.Visible = false
		end
	end
end

local function destroyEsp(key)
	local object = EspObjects[key]

	if object then
		for _, drawing in pairs(object) do
			if type(drawing) == "table" or type(drawing) == "userdata" then
				removeDrawing(drawing)
			end
		end

		EspObjects[key] = nil
	end
end

local function drawEsp(object, entity, camera)
	local E = Config.Esp
	local rootPos = entity.Root.Position

	if (rootPos - State.CamPos).Magnitude > E.MaxDistance then
		return false
	end

	local top = camera:WorldToViewportPoint(rootPos + Vector3.new(0, E.TopOffset, 0))
	local bottom = camera:WorldToViewportPoint(rootPos - Vector3.new(0, E.BottomOffset, 0))

	if top.Z <= 0 or bottom.Z <= 0 then
		return false
	end

	local height = math.abs(bottom.Y - top.Y)
	local width = height * 0.55
	local centerX = (top.X + bottom.X) / 2
	local x = math.floor(centerX - width / 2)
	local y = math.floor(math.min(top.Y, bottom.Y))
	local color = entity.Enemy and E.EnemyColor or E.TeamColor
	local distance = (rootPos - State.CamPos).Magnitude

	local box, outline = object.Box, object.BoxOutline

	box.Visible = E.Boxes
	outline.Visible = E.Boxes

	if E.Boxes then
		box.Position = Vector2.new(x, y)
		box.Size = Vector2.new(math.floor(width), math.floor(height))
		box.Color = color
		outline.Position = box.Position
		outline.Size = box.Size
	end

	object.Name.Visible = E.Names

	if E.Names then
		object.Name.Text = entity.Name or "?"
		object.Name.Size = E.TextSize
		object.Name.Color = color
		object.Name.Position = Vector2.new(centerX, y - E.TextSize - 2)
	end

	object.Dist.Visible = E.Distance

	if E.Distance then
		object.Dist.Text = string.format("[%d studs]", math.floor(distance))
		object.Dist.Size = E.TextSize
		object.Dist.Color = color
		object.Dist.Position = Vector2.new(centerX, y + height + 2)
	end

	object.Hp.Visible = E.Health
	object.HpBack.Visible = E.Health

	if E.Health then
		local maxHealth = entity.MaxHealth
		local fraction = 1

		if type(maxHealth) == "number" and maxHealth > 0 and type(entity.Health) == "number" then
			fraction = math.clamp(entity.Health / maxHealth, 0, 1)
		end

		local barX = x - 5

		object.HpBack.From = Vector2.new(barX, y + height + 1)
		object.HpBack.To = Vector2.new(barX, y - 1)
		object.Hp.From = Vector2.new(barX, y + height)
		object.Hp.To = Vector2.new(barX, y + height - height * fraction)
		object.Hp.Color = Color3.fromRGB(255 * (1 - fraction), 255 * fraction, 40)
	end

	object.Tracer.Visible = E.Tracers

	if E.Tracers then
		local viewport = camera.ViewportSize

		object.Tracer.From = Vector2.new(viewport.X / 2, viewport.Y)
		object.Tracer.To = Vector2.new(centerX, y + height)
		object.Tracer.Color = color
	end

	return true
end

local function updateEsp(camera)
	local E = Config.Esp
	local now = os.clock()

	if not Caps.Drawing or not E.Enabled then
		for _, object in pairs(EspObjects) do
			hideEsp(object)
		end

		return
	end

	local seen = {}

	for _, entity in ipairs(State.Entities) do
		if entity.Enemy or E.ShowTeam then
			local key = entity.Player or entity.Character
			local object = EspObjects[key]

			if not object then
				object = makeEsp()
				EspObjects[key] = object
			end

			seen[key] = true
			object.LastSeen = now

			if not drawEsp(object, entity, camera) then
				hideEsp(object)
			end
		end
	end

	for key, object in pairs(EspObjects) do
		if not seen[key] then
			hideEsp(object)

			if now - (object.LastSeen or 0) > 5 then
				destroyEsp(key)
			end
		end
	end
end

local function updateCircle(name, show, radius, color, camera)
	local circle = Circles[name]

	if not circle then
		if not (show and Caps.Drawing) then
			return
		end

		circle = Drawing.new("Circle")
		circle.Thickness = 1.5
		circle.NumSides = 64
		circle.Filled = false
		circle.Transparency = 1
		circle.Color = color
		Circles[name] = circle
	end

	circle.Visible = show
	circle.Position = aimCenter(camera)
	circle.Radius = radius
	circle.Color = color
end

--------------------------------------------------------------------------------
-- Main loop, input, unload
--------------------------------------------------------------------------------
local function hideAll()
	for _, object in pairs(EspObjects) do
		hideEsp(object)
	end

	for _, circle in pairs(Circles) do
		circle.Visible = false
	end

	clearSilent()
	State.AimChar, State.AimPart = nil, nil
end

local function step(dt)
	local camera = Workspace.CurrentCamera

	if not camera then
		return
	end

	State.Camera = camera
	State.CamPos = camera.CFrame.Position
	State.SelfAlive = selfAlive()

	snapshot()
	updateEsp(camera)

	updateCircle("Aimbot", Config.Aimbot.Enabled and Config.Aimbot.ShowFov, Config.Aimbot.Fov, Config.Aimbot.FovColor, camera)
	updateCircle("Silent", Config.Silent.Enabled and Config.Silent.ShowFov, Config.Silent.Fov, Config.Silent.FovColor, camera)

	updateAimbot(camera, dt)
	updateSilent(camera)
end

local function unload()
	if not State.Alive then
		return
	end

	State.Alive = false

	pcall(RunService.UnbindFromRenderStep, RunService, "UniversalCombat")

	for _, connection in ipairs(State.Connections) do
		pcall(function()
			connection:Disconnect()
		end)
	end

	for key in pairs(EspObjects) do
		destroyEsp(key)
	end

	for name, circle in pairs(Circles) do
		removeDrawing(circle)
		Circles[name] = nil
	end

	clearSilent()

	-- Metamethod hooks stay installed but become pass-through (State.Alive == false).
	-- They are not removed: another script may have hooked on top of them.
	genv.UniversalCombatUnload = nil
	genv.UniversalCombatConfig = nil
end

genv.UniversalCombatUnload = unload

RunService:BindToRenderStep("UniversalCombat", Enum.RenderPriority.Camera.Value + 1, function(dt)
	local ok, err = pcall(step, dt)

	if ok then
		State.Faults = 0

		return
	end

	State.Faults = State.Faults + 1
	warn("[UC] error:", err)

	if State.Faults >= 5 then
		Config.Esp.Enabled = false
		Config.Aimbot.Enabled = false
		Config.Silent.Enabled = false
		hideAll()
		warn("[UC] 5 errors in a row, all features switched off")
	end
end)

track(UserInputService.InputBegan:Connect(function(input, processed)
	if processed or input.UserInputType ~= Enum.UserInputType.Keyboard then
		return
	end

	local code = input.KeyCode

	if code == Config.Keys.Esp then
		Config.Esp.Enabled = not Config.Esp.Enabled
		notify("ESP: " .. (Config.Esp.Enabled and "on" or "off"))
	elseif code == Config.Keys.Aimbot then
		Config.Aimbot.Enabled = not Config.Aimbot.Enabled
		notify("Aimbot: " .. (Config.Aimbot.Enabled and "on" or "off"))
	elseif code == Config.Keys.Silent then
		Config.Silent.Enabled = not Config.Silent.Enabled

		if Config.Silent.Enabled and not installHooks() then
			Config.Silent.Enabled = false
			notify("Silent aim: executor has no hookmetamethod/getnamecallmethod/checkcaller")
		else
			notify("Silent aim: " .. (Config.Silent.Enabled and "on" or "off"))
		end
	elseif code == Config.Keys.Unload then
		unload()
		notify("Unloaded")
	end
end))

if Config.Silent.Enabled or Config.Debug then
	installHooks()
end

if not Caps.Drawing then
	warn("[UC] Drawing API not available: ESP and FOV circles are disabled")
end

notify(string.format("Loaded. Drawing=%s Hooks=%s MouseMove=%s",
	tostring(Caps.Drawing), tostring(Caps.Hook), tostring(Caps.MouseMove)))
