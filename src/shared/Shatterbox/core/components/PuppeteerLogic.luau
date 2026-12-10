--!native
--!optimize 2

--#selene: allow(incorrect_standard_library_use)

--[=[
	@interface PuppetDataType

	An array that holds information about a given Puppet.

	On the client side, only [1] the Puppet Part exists. On the server side, I highly suggest you do not touch [2], [3], or [4].

	.1 Part -- The puppet voxel part.
	.2 (doNotSignal : boolean?) -> () -- Function that properly destroys the voxel. I will be changing this in the future, don't worry.
	.3 RBXScriptSignal -- Connection that listens for the Destroying event on the voxel. Doesn't exist if ObjectCache is enabled.
	.4 number -- Timeout until this voxel becomes anchored

	@within Shatterbox
]=]

local RunService = game:GetService("RunService")

local isServer = RunService:IsServer()

local components = script.Parent
local core = components.Parent
local src = core.Parent
local lib = core:WaitForChild("lib")

local Settings = require(src:WaitForChild("Settings"))

local PartOperations = require(lib:WaitForChild("PartOperations"))

local DirtyGroupLogic = require(components:WaitForChild("DirtyGroupLogic"))

local State = require(components.Parent:WaitForChild("State"))
local Net = State.Net
local Scythe = require(src.Parent:WaitForChild("Branch"):WaitForChild("Util"):WaitForChild("Scythe"))


local TAU = 2*math.pi
local RAD2U16 = 65536 / TAU
local U162RAD = TAU / 65536
local PUPPET_BYTES = 43
local STATES_PER_PACKET = 50
local PACKETS_PER_TICK = 2

local function WriteQuat(b, bitOff, cframe, bits)
	local axis, angle = cframe:ToAxisAngle()
	local s = math.sin(angle * 0.5)
	local x, y, z, w = axis.X * s, axis.Y * s, axis.Z * s, math.cos(angle * 0.5)
	local ax, ay, az, aw = math.abs(x), math.abs(y), math.abs(z), math.abs(w)
	local largest, sign, a, c, d = 3, w, x, y, z
	if ax >= ay and ax >= az and ax >= aw then
		largest, sign, a, c, d = 0, x, y, z, w
	elseif ay >= az and ay >= aw then
		largest, sign, a, c, d = 1, y, x, z, w
	elseif az >= aw then
		largest, sign, a, c, d = 2, z, x, y, w
	end
	if sign < 0 then
		a, c, d = -a, -c, -d
	end
	local m = 2 ^ bits - 1
	buffer.writebits(b, bitOff, 2, largest)
	buffer.writebits(b, bitOff + 2, bits, math.clamp(math.round((a * 0.70710678 + 0.5) * m), 0, m))
	buffer.writebits(b, bitOff + 2 + bits, bits, math.clamp(math.round((c * 0.70710678 + 0.5) * m), 0, m))
	buffer.writebits(b, bitOff + 2 + bits * 2, bits, math.clamp(math.round((d * 0.70710678 + 0.5) * m), 0, m))
end

local function ReadQuat(b, bitOff, bits)
	local m = 2 ^ bits - 1
	local largest = buffer.readbits(b, bitOff, 2)
	local a = (buffer.readbits(b, bitOff + 2, bits) / m - 0.5) * 1.41421356
	local c = (buffer.readbits(b, bitOff + 2 + bits, bits) / m - 0.5) * 1.41421356
	local d = (buffer.readbits(b, bitOff + 2 + bits * 2, bits) / m - 0.5) * 1.41421356
	local l = math.sqrt(math.max(0, 1 - a * a - c * c - d * d))
	if largest == 0 then
		return l, a, c, d
	elseif largest == 1 then
		return a, l, c, d
	elseif largest == 2 then
		return a, c, l, d
	end
	return a, c, d, l
end

local function WriteState(b, bitOff, index, cframe, ox, oy, oz, step)
	buffer.writebits(b, bitOff, 16, math.clamp(math.round((cframe.X - ox) / step), 0, 65535))
	buffer.writebits(b, bitOff + 16, 16, math.clamp(math.round((cframe.Y - oy) / step), 0, 65535))
	buffer.writebits(b, bitOff + 32, 16, math.clamp(math.round((cframe.Z - oz) / step), 0, 65535))
	WriteQuat(b, bitOff + 48, cframe, 10)
	buffer.writebits(b, bitOff + 80, 13, index)
end

local function ReadState(b, bitOff, ox, oy, oz, step)
	local qx, qy, qz, qw = ReadQuat(b, bitOff + 48, 10)
	return buffer.readbits(b, bitOff + 80, 13), CFrame.new(
		ox + buffer.readbits(b, bitOff, 16) * step,
		oy + buffer.readbits(b, bitOff + 16, 16) * step,
		oz + buffer.readbits(b, bitOff + 32, 16) * step,
		qx, qy, qz, qw
	)
end

local function WriteRest(b, o, index, cframe)
	buffer.writeu16(b, o, index)
	buffer.writef32(b, o + 2, cframe.X)
	buffer.writef32(b, o + 6, cframe.Y)
	buffer.writef32(b, o + 10, cframe.Z)
	WriteQuat(b, (o + 14) * 8, cframe, 20)
end

local function ReadRest(b, o)
	local qx, qy, qz, qw = ReadQuat(b, (o + 14) * 8, 20)
	return buffer.readu16(b, o), CFrame.new(buffer.readf32(b, o + 2), buffer.readf32(b, o + 6), buffer.readf32(b, o + 10), qx, qy, qz, qw)
end

local PUPPET_GROUP = "ShatterboxPuppet"

if isServer then
	local PhysicsService = game:GetService("PhysicsService")
	for _, group in ipairs({ PUPPET_GROUP, "Characters", "Ragdoll" }) do
		if not PhysicsService:IsCollisionGroupRegistered(group) then
			pcall(PhysicsService.RegisterCollisionGroup, PhysicsService, group)
		end
	end
	pcall(PhysicsService.CollisionGroupSetCollidable, PhysicsService, PUPPET_GROUP, "Characters", false)
	pcall(PhysicsService.CollisionGroupSetCollidable, PhysicsService, PUPPET_GROUP, "Ragdoll", false)
	pcall(PhysicsService.CollisionGroupSetCollidable, PhysicsService, PUPPET_GROUP, PUPPET_GROUP, Settings.PuppetSelfCollision)
end

local function HasExtras(part : BasePart)
	local group = part.CollisionGroup
	return part.MaterialVariant ~= "" or (group ~= "Default" and group ~= PUPPET_GROUP) or part:FindFirstChildWhichIsA("FaceInstance") ~= nil or part:FindFirstChildWhichIsA("Light") ~= nil
end

local function WritePuppet(b, o, index, part : BasePart)
	local cframe = part.CFrame
	buffer.writeu16(b, o, index)
	buffer.writef32(b, o + 2, cframe.X)
	buffer.writef32(b, o + 6, cframe.Y)
	buffer.writef32(b, o + 10, cframe.Z)
	local rX, rY, rZ = cframe:ToEulerAnglesXYZ()
	buffer.writeu16(b, o + 14, math.round((rX % TAU) * RAD2U16) % 65536)
	buffer.writeu16(b, o + 16, math.round((rY % TAU) * RAD2U16) % 65536)
	buffer.writeu16(b, o + 18, math.round((rZ % TAU) * RAD2U16) % 65536)
	local size = part.Size
	buffer.writef32(b, o + 20, size.X)
	buffer.writef32(b, o + 24, size.Y)
	buffer.writef32(b, o + 28, size.Z)
	local color = part.Color
	buffer.writeu8(b, o + 32, math.round(color.R * 255))
	buffer.writeu8(b, o + 33, math.round(color.G * 255))
	buffer.writeu8(b, o + 34, math.round(color.B * 255))
	buffer.writeu16(b, o + 35, part.Material.Value)
	buffer.writeu8(b, o + 37, math.round(math.clamp(part.Transparency, 0, 1) * 255))
	buffer.writeu8(b, o + 38, math.round(math.clamp(part.Reflectance, 0, 1) * 255))
	buffer.writebits(b, (o + 39) * 8, 24,
		part.TopSurface.Value % 16
		+ (part.BottomSurface.Value % 16) * 16
		+ (part.LeftSurface.Value % 16) * 256
		+ (part.RightSurface.Value % 16) * 4096
		+ (part.FrontSurface.Value % 16) * 65536
		+ (part.BackSurface.Value % 16) * 1048576
	)
	buffer.writeu8(b, o + 42, (part.CanCollide and 1 or 0) + (part.CastShadow and 2 or 0))
end

local Surfaces = { "TopSurface", "BottomSurface", "LeftSurface", "RightSurface", "FrontSurface", "BackSurface" }

local function ReadPuppet(b, o, CachedParts)
	local cframe = CFrame.new(buffer.readf32(b, o + 2), buffer.readf32(b, o + 6), buffer.readf32(b, o + 10))
		* CFrame.fromEulerAnglesXYZ(buffer.readu16(b, o + 14) * U162RAD, buffer.readu16(b, o + 16) * U162RAD, buffer.readu16(b, o + 18) * U162RAD)

	local part
	if CachedParts then
		part = CachedParts:GetPart(cframe)
	else
		part = Instance.new("Part")
		part.CFrame = cframe
	end

	local size = Vector3.new(buffer.readf32(b, o + 20), buffer.readf32(b, o + 24), buffer.readf32(b, o + 28))
	if part.Size ~= size then part.Size = size end
	local color = Color3.fromRGB(buffer.readu8(b, o + 32), buffer.readu8(b, o + 33), buffer.readu8(b, o + 34))
	if part.Color ~= color then part.Color = color end
	local material = buffer.readu16(b, o + 35)
	if part.Material.Value ~= material then part.Material = Enum.Material:FromValue(material) end
	local transparency = buffer.readu8(b, o + 37) / 255
	if part.Transparency ~= transparency then part.Transparency = transparency end
	local reflectance = buffer.readu8(b, o + 38) / 255
	if part.Reflectance ~= reflectance then part.Reflectance = reflectance end
	if part.MaterialVariant ~= "" then part.MaterialVariant = "" end
	if part.CollisionGroup ~= "Default" then part.CollisionGroup = "Default" end

	local surfaces = buffer.readbits(b, (o + 39) * 8, 24)
	for i, name in ipairs(Surfaces) do
		local value = surfaces // (16 ^ (i - 1)) % 16
		if (part :: any)[name].Value ~= value then
			(part :: any)[name] = Enum.SurfaceType:FromValue(value)
		end
	end

	local flags = buffer.readu8(b, o + 42)
	local canCollide, castShadow = flags % 2 == 1, flags // 2 % 2 == 1
	if part.CanCollide ~= canCollide then part.CanCollide = canCollide end
	if part.CastShadow ~= castShadow then part.CastShadow = castShadow end

	return part, cframe
end



local PuppeteerLogic = {}


local WorldAnchor
if Settings.PUPPET_TWEEN_MODE == "TRANSFORM" then
	WorldAnchor = Instance.new("Part")
	WorldAnchor.Anchored = true
	WorldAnchor.CanCollide = false
	WorldAnchor.CanTouch = false
	WorldAnchor.CanQuery = false
	WorldAnchor.Transparency = 1
	WorldAnchor.CFrame = CFrame.identity
	WorldAnchor.Parent = workspace
end
PuppeteerLogic.WorldAnchor = WorldAnchor


local CreatePending = {} :: { [number] : BasePart }
local Cells = {} :: { [Vector3] : { [number] : boolean } }

local function CellOf(position : Vector3) : Vector3
	return Vector3.new(position.X // 8, position.Y // 8, position.Z // 8)
end

local function Unhash(index : number, data : { any })
	local key = data[6]
	if not key then return end
	data[6] = nil
	local cell = Cells[key]
	if cell then
		cell[index] = nil
		if not next(cell) then
			Cells[key] = nil
		end
	end
end

local function Sleep(index : number, data : { any })
	local part = data[1]
	part.Anchored = true
	data[4] = 0
	data[7] = nil
	State.PuppetActive[index] = nil
	State.PuppetPending[index] = nil
	State.PuppetRest[index] = part.CFrame
	local key = CellOf(part.Position)
	data[6] = key
	local cell = Cells[key]
	if not cell then
		cell = {}
		Cells[key] = cell
	end
	cell[index] = true
end

local function WakeNear(position : Vector3, radius : number, velocity : Vector3?, minY : number?) : (number, Vector3)
	local mass, center = 0, Vector3.zero
	local lo, hi = CellOf(position - Vector3.one * radius), CellOf(position + Vector3.one * radius)
	local r2 = radius * radius
	for x = lo.X, hi.X do
		for y = lo.Y, hi.Y do
			for z = lo.Z, hi.Z do
				local cell = Cells[Vector3.new(x, y, z)]
				if not cell then continue end
				for index in cell do
					local data = State.Puppets[index]
					if not data then
						cell[index] = nil
						continue
					end
					local part = data[1]
					local offset = part.Position - position
					if offset.X * offset.X + offset.Y * offset.Y + offset.Z * offset.Z > r2 or (minY and part.Position.Y <= minY) then continue end
					Unhash(index, data)
					if not part.Parent then continue end
					part.Anchored = false
					if velocity then
						part.AssemblyLinearVelocity += velocity
					end
					local size = part.Size
					local m = size.X * size.Y * size.Z
					mass += m
					center += part.Position * m
					data[4] = 0
					data[5] = os.clock()
					State.PuppetActive[index] = data
				end
			end
		end
	end
	return mass, if mass > 0 then center / mass else position
end
PuppeteerLogic.WakeNear = WakeNear

local function Release(index : number, signal : boolean?)
	local data = State.Puppets[index]
	if not data then return end

	local sleeping = data[6] ~= nil
	Unhash(index, data)
	if sleeping and signal and data[1].Parent then
		local part = data[1]
		WakeNear(part.Position, part.Size.Magnitude, nil, part.Position.Y)
	end

	State.Puppets[index] = nil
	State.PuppetIndex[data[1]] = nil
	if data[3] then
		data[3]:Disconnect()
	end
	State.PuppetPending[index] = nil
	State.PuppetRest[index] = nil
	State.PuppetsLerpData[index] = nil
	State.PuppetActive[index] = nil

	if CreatePending[index] then
		CreatePending[index] = nil
	elseif signal then
		table.insert(State.DestroyPuppetQueue, index)
	end
end
PuppeteerLogic.Release = Release

function PuppeteerLogic.ClearPending()
	table.clear(CreatePending)
	table.clear(Cells)
end


function PuppeteerLogic.Puppeteer(voxel : Part) : number
	assert(isServer, "This function can only be called from the server")

	voxel.Anchored = false

	local existing = State.PuppetIndex[voxel]
	if existing then
		local data = State.Puppets[existing]
		Unhash(existing, data)
		data[4] = 0
		data[5] = os.clock()
		State.PuppetActive[existing] = data
		return existing
	end

	if voxel.Parent ~= State.MapContainer then
		voxel.Parent = State.MapContainer
	end

	voxel.CollisionGroup = PUPPET_GROUP
	voxel.CanTouch = false
	voxel.CustomPhysicalProperties = PhysicalProperties.new(2.4, 0.9, 0, 1, 100)

	local s, e = pcall(voxel.SetNetworkOwner, voxel, nil)
	if not s then
		warn("Failed to set the network owner of the Puppet, is it welded to an anchored part?\n" .. e)
	end

	local index = State.PuppetNextIndex

	local OldPuppetData = State.Puppets[index]
	if OldPuppetData then
		Release(index, false)
		DirtyGroupLogic.DestroyPart(OldPuppetData[1])
	end

	local PuppetData = {
		voxel,
		function(doNotSignal)
			if State.Puppets[index] and State.Puppets[index][1] == voxel then
				Release(index, not doNotSignal)
			end
		end,
	}

	PuppetData[3] = voxel.Destroying:Once(PuppetData[2])

	PuppetData[4] = 0
	PuppetData[5] = os.clock()

	State.Puppets[index] = PuppetData
	State.PuppetIndex[voxel] = index
	State.PuppetActive[index] = PuppetData
	CreatePending[index] = voxel

	State.PuppetNextIndex = index % Settings.PuppetMaxCount + 1

	return index
end



function PuppeteerLogic.DestroyPuppet(index)
	if not State.Puppets[index] then return end
	DirtyGroupLogic.Recycle(State.Puppets[index][1])
	State.Puppets[index] = nil
	State.PuppetsLerpData[index] = nil
end



function PuppeteerLogic.GetPuppetAsync(puppetID : number|string, waitCount : number?) : Part?
	puppetID = tonumber(puppetID)
	waitCount = waitCount or 20
	local PuppetPart : Part = State.Puppets[puppetID] and State.Puppets[puppetID][1]
	if not PuppetPart then
		local i = 1
		repeat
			RunService.Heartbeat:Wait()
			PuppetPart = State.Puppets[puppetID] and State.Puppets[puppetID][1]
			i += 1
		until PuppetPart or i > waitCount
	end

	return PuppetPart
end



local Created = {} :: { BasePart }

function PuppeteerLogic.CreatePuppetsFromServer(puppets : buffer, extras : { [number] : any }?)
	for o = 0, buffer.len(puppets) - PUPPET_BYTES, PUPPET_BYTES do
		local index = buffer.readu16(puppets, o)

		local OldPuppetData = State.Puppets[index]
		if OldPuppetData then
			DirtyGroupLogic.Recycle(OldPuppetData[1])
			State.PuppetsLerpData[index] = nil
		end

		local extra = extras and extras[index]
		local Part, cframe
		if extra then
			Part = PartOperations.DeserializedPartInstance(extra, State.CachedParts)
			cframe = extra.CFrame
		else
			Part, cframe = ReadPuppet(puppets, o, State.CachedParts)
		end

		if not Part.Anchored then Part.Anchored = true end
		if Part.CollisionGroup == PUPPET_GROUP then Part.CollisionGroup = "Default" end
		local collide = Part.CanCollide
		Part.CanCollide = false
		Part.CanTouch = false
		Part:AddTag(Settings.INDESTRUCTIBLE_TAG)
		Part.Parent = State.MapContainer

		if Settings.PUPPET_TWEEN_MODE == "TRANSFORM" then
			local Motor6D = Instance.new("Motor6D")
			Motor6D.Enabled = false
			Motor6D.Transform = cframe
			Motor6D.Part0 = WorldAnchor
			Motor6D.Part1 = Part
			Motor6D.Parent = Part
		end

		State.Puppets[index] = { Part, collide, 0 }
		table.insert(Created, Part)
	end

	if Settings.USE_OBJECT_CACHE then
		State.ScheduledUpdate = false
		State.CachedParts:Update()
	end

	local callback = State.OnClientPuppetsCreated
	if callback then
		callback(Created)
	end
	table.clear(Created)
end



local UpdatedPuppets, UpdatedStates = {}, {}

local function Settle(puppetData)
	local part = puppetData[1]
	if puppetData[2] and Settings.ClientPuppetPhysics and not part.CanCollide then
		part.CanCollide = true
		part.CanTouch = true
	end
end

local function Unsettle(puppetData)
	local part = puppetData[1]
	if part.CanCollide then
		part.CanCollide = false
		part.CanTouch = false
	end
end

function PuppeteerLogic.ReplicatePuppetStatesFromServer(puppetStatesBuffer : buffer, stepDelta : number, rest : boolean?)
	if not rest then
		State.ClientPuppetStepDelta = stepDelta
	end
	local now = os.clock()

	local bitLength = buffer.len(puppetStatesBuffer) * 8
	local bitOffset = rest and 0 or 128
	local i = 1
	local stride = rest and 176 or 93
	local ox, oy, oz, step = 0, 0, 0, 0
	if not rest and bitLength >= 128 then
		ox, oy, oz, step = buffer.readf32(puppetStatesBuffer, 0), buffer.readf32(puppetStatesBuffer, 4), buffer.readf32(puppetStatesBuffer, 8), buffer.readf32(puppetStatesBuffer, 12)
	end

	local clientCamPos = workspace.CurrentCamera.CFrame.Position

	local sqLimit = Settings.ClientTweenDistanceLimit ^ 2
	local doNotTweenPuppets = not Settings.ClientTweenPuppets
	while bitOffset + stride <= bitLength do
		local index, cframe
		if rest then
			index, cframe = ReadRest(puppetStatesBuffer, bitOffset // 8)
		else
			index, cframe = ReadState(puppetStatesBuffer, bitOffset, ox, oy, oz, step)
		end
		local puppetData = State.Puppets[index]
		if puppetData and not rest and now - puppetData[3] < 0.3 then
			puppetData = nil
		end
		if puppetData then
			if rest then
				puppetData[3] = now
			else
				puppetData[3] = 0
				Unsettle(puppetData)
			end

			local toPlr = clientCamPos - cframe.Position
			if doNotTweenPuppets or (toPlr.X^2 + toPlr.Y^2 + toPlr.Z^2 >= sqLimit) then
				State.PuppetsLerpData[index] = nil
				if rest then
					Settle(puppetData)
				end
				if Settings.PUPPET_TWEEN_MODE == "TRANSFORM" then
					local Motor6D = puppetData[1]:FindFirstChildWhichIsA("Motor6D")
					if not Motor6D.Enabled then
						Motor6D.Enabled = true
						puppetData[1].Anchored = false
					end
					Motor6D.Transform = cframe
				else
					UpdatedPuppets[i] = puppetData[1]
					UpdatedStates[i] = cframe
					i += 1
				end
			else
				local lerpData = State.PuppetsLerpData[index]
				if lerpData then
					lerpData[1] = puppetData[1].CFrame
					lerpData[2] = cframe
					lerpData[3] = 0
					lerpData[4] = rest
				else
					State.PuppetsLerpData[index] = { puppetData[1].CFrame, cframe, 0, rest }
				end
			end
		end

		bitOffset += stride
	end

	if i > 1 then
		workspace:BulkMoveTo(UpdatedPuppets, UpdatedStates, Enum.BulkMoveMode.FireCFrameChanged)
		table.clear(UpdatedPuppets)
		table.clear(UpdatedStates)
	end
end



local function FlushCreates()
	if not next(CreatePending) then return end

	local count = 0
	for _ in pairs(CreatePending) do
		count += 1
	end

	local b = buffer.create(count * PUPPET_BYTES)
	local extras
	local o = 0
	for index, part in pairs(CreatePending) do
		WritePuppet(b, o, index, part)
		if HasExtras(part) then
			extras = extras or {}
			extras[index] = PartOperations.SerializedPartInstance(part)
		end
		o += PUPPET_BYTES
	end
	table.clear(CreatePending)

	Net.PuppetCreate.FireAll(b, extras)
end

local function FlushDestroys()
	local queue = State.DestroyPuppetQueue
	if #queue == 0 then return end
	Net.PuppetDestroy.FireAll(table.clone(queue))
	table.clear(queue)
end

local function FlushRest()
	local rest = State.PuppetRest
	if not next(rest) then return end

	local count = 0
	for _ in pairs(rest) do
		count += 1
	end

	local b = buffer.create(count * 22)
	local o = 0
	for index, cframe in pairs(rest) do
		WriteRest(b, o, index, cframe)
		o += 22
	end
	table.clear(rest)

	Net.PuppetRest.FireAll(b)
end

local SendIndices, SendFrames = {}, {}

local function SendStates(count, stepDelta)
	local minX, minY, minZ, maxX, maxY, maxZ = math.huge, math.huge, math.huge, -math.huge, -math.huge, -math.huge
	for n = 1, count do
		local p = SendFrames[n].Position
		minX, minY, minZ = math.min(minX, p.X), math.min(minY, p.Y), math.min(minZ, p.Z)
		maxX, maxY, maxZ = math.max(maxX, p.X), math.max(maxY, p.Y), math.max(maxZ, p.Z)
	end
	local b = buffer.create(16 + math.ceil(count * 93 / 8))
	buffer.writef32(b, 0, minX)
	buffer.writef32(b, 4, minY)
	buffer.writef32(b, 8, minZ)
	buffer.writef32(b, 12, math.max(math.max(maxX - minX, maxY - minY, maxZ - minZ) / 65535, 1 / 1024))
	local ox, oy, oz, step = buffer.readf32(b, 0), buffer.readf32(b, 4), buffer.readf32(b, 8), buffer.readf32(b, 12)
	for n = 1, count do
		WriteState(b, 128 + (n - 1) * 93, SendIndices[n], SendFrames[n], ox, oy, oz, step)
	end
	Net.PuppetStates.FireAll(b, stepDelta)
end

local function ReplicateStates()
	local pending = State.PuppetPending
	if not next(pending) then return end

	local pendingCount = 0
	for _ in pairs(pending) do
		pendingCount += 1
	end

	local budget = STATES_PER_PACKET * PACKETS_PER_TICK
	local stepDelta = math.clamp(math.ceil(pendingCount / budget), 1, 255)

	local maxCount = Settings.PuppetMaxCount
	local cursor = State.PuppetNextReplicationIndex
	local inPacket = 0

	for _ = 1, maxCount do
		local cframe = pending[cursor]
		if cframe then
			pending[cursor] = nil
			inPacket += 1
			SendIndices[inPacket], SendFrames[inPacket] = cursor, cframe
			budget -= 1
			if inPacket == STATES_PER_PACKET then
				SendStates(inPacket, stepDelta)
				inPacket = 0
			end
		end
		cursor = cursor % maxCount + 1
		if budget == 0 then break end
	end

	State.PuppetNextReplicationIndex = cursor

	if inPacket > 0 then
		SendStates(inPacket, stepDelta)
	end
	table.clear(SendFrames)
end




function PuppeteerLogic.Snapshot(player : Player)
	local indices, sleeping = {}, {}
	for index, data in pairs(State.Puppets) do
		if not CreatePending[index] and data[1].Parent then
			table.insert(indices, index)
			if data[1].Anchored then
				table.insert(sleeping, index)
			end
		end
	end

	for first = 1, #indices, 256 do
		local last = math.min(first + 255, #indices)
		local b = buffer.create((last - first + 1) * PUPPET_BYTES)
		local extras
		for n = first, last do
			local index = indices[n]
			local part = State.Puppets[index][1]
			WritePuppet(b, (n - first) * PUPPET_BYTES, index, part)
			if HasExtras(part) then
				extras = extras or {}
				extras[index] = PartOperations.SerializedPartInstance(part)
			end
		end
		Net.PuppetCreate.Fire(player, b, extras)
	end

	if #sleeping == 0 then return end
	local b = buffer.create(#sleeping * 22)
	for n, index in ipairs(sleeping) do
		WriteRest(b, (n - 1) * 22, index, State.Puppets[index][1].CFrame)
	end
	Net.PuppetRest.Fire(player, b)
end

local SendTick = 0

function PuppeteerLogic.Heartbeat(deltaTime)
	FlushDestroys()
	FlushCreates()

	State.PuppetTimeAccumulation += deltaTime
	local P = 1 / Settings.PuppetReplicationFrequency
	if State.PuppetTimeAccumulation < P then return end
	State.PuppetTimeAccumulation %= P

	local sleepVelocity, anchorTimeout = Settings.PuppetSleepVelocity, Settings.PuppetAnchorTimeout
	local pending, rest, active = State.PuppetPending, State.PuppetRest, State.PuppetActive
	local expired = os.clock() - Settings.PuppetMaxAwakeTime
	local awake = 0
	local roots = {}
	for _, player in game:GetService("Players"):GetPlayers() do
		local root = player.Character and player.Character.PrimaryPart
		if root then
			table.insert(roots, root.Position)
		end
	end
	SendTick = (SendTick + 1) % 3

	for index, puppetData in pairs(active) do
		local puppetVoxel = puppetData[1]

		if puppetVoxel.Anchored then
			active[index] = nil
			continue
		end

		if not puppetVoxel.Parent then
			puppetData[2]()
			DirtyGroupLogic.DestroyPart(puppetVoxel)
			continue
		end

		if puppetData[5] <= expired or (puppetVoxel.AssemblyLinearVelocity.Magnitude <= sleepVelocity and puppetVoxel.AssemblyAngularVelocity.Magnitude <= sleepVelocity * 5) then
			local d = puppetData[4] + P
			if d >= anchorTimeout or puppetData[5] <= expired then
				Sleep(index, puppetData)
			else
				puppetData[4] = d
			end
			continue
		end

		puppetData[4] = 0
		awake += 1
		local cframe = puppetVoxel.CFrame
		local position = cframe.Position
		local near = math.huge
		for _, root in roots do
			local offset = root - position
			near = math.min(near, offset.X * offset.X + offset.Y * offset.Y + offset.Z * offset.Z)
		end
		local last = puppetData[7]
		if near < 360000 and (near < 25600 or (index + SendTick) % 3 == 0) and not (last and last:FuzzyEq(cframe, 0.001)) then
			puppetData[7] = cframe
			pending[index] = cframe
		end
	end

	if awake > 400 then
		local order = {}
		for index in active do
			table.insert(order, index)
		end
		table.sort(order, function(x, y)
			return active[x][5] < active[y][5]
		end)
		for n = 1, awake - 400 do
			Sleep(order[n], active[order[n]])
		end
	end

	FlushRest()
	ReplicateStates()
end


if isServer then return PuppeteerLogic end


local LerpPuppets, LerpPositions, FinishedLerps = {}, {}, {}

Scythe.add(State.Scope, RunService.PreRender:Connect(function(deltaTime)
	if not next(State.PuppetsLerpData) then return end

	local P = State.ClientPuppetStepDelta / Settings.PuppetReplicationFrequency

	local i = 1
	for index, lerpData in pairs(State.PuppetsLerpData) do
		local d = lerpData[3] + deltaTime
		if d >= P then
			d = P
			table.insert(FinishedLerps, index)
		else
			lerpData[3] = d
		end

		local newPos = d < P and lerpData[1]:Lerp(lerpData[2], d / P) or lerpData[2]

		if Settings.PUPPET_TWEEN_MODE == "TRANSFORM" then
			local Motor6D = State.Puppets[index][1]:FindFirstChildWhichIsA("Motor6D")
			if not Motor6D.Enabled then
				Motor6D.Enabled = true
				State.Puppets[index][1].Anchored = false
			end
			Motor6D.Transform = newPos
		else
			LerpPositions[i] = newPos
			LerpPuppets[i] = State.Puppets[index][1]
			i += 1
		end
	end

	for _, index in ipairs(FinishedLerps) do
		local lerpData = State.PuppetsLerpData[index]
		State.PuppetsLerpData[index] = nil
		local puppetData = State.Puppets[index]
		if lerpData[4] and puppetData then
			Settle(puppetData)
		end
	end
	table.clear(FinishedLerps)

	if i > 1 then
		workspace:BulkMoveTo(LerpPuppets, LerpPositions, Enum.BulkMoveMode.FireCFrameChanged)
		table.clear(LerpPuppets)
		table.clear(LerpPositions)
	end
end))



return PuppeteerLogic
