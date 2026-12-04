if file.Exists("includes/modules/niknaks.lua", "LUA") and not NikNaks then
	require("niknaks")
end
if not NikNaks then return end
if file.Exists("includes/modules/picktext.lua", "LUA") and not picktext then
	require("picktext")
end
if not picktext then return end

local ANGLE_ZERO = Angle()
local VECTOR_ZERO = Vector()

-- hack for triggers cause i dont feel like making a pr
local function getupvalues(f)
	local i, t = 0, {}

	while true do
		i = i + 1
		local key, val = debug.getupvalue(f, i)
		if not key then break end
		t[key] = val
	end

	return t
end

local parseEntityData = getupvalues(NikNaks.__metatables.BSP.GetEntities).parseEntityData
local ParseEntity = getupvalues(parseEntityData).ParseEntity
local _tableTypes = getupvalues(ParseEntity)._tableTypes
_tableTypes.OnEndTouch = true
NikNaks.CurrentMap._entities = nil

local MAP = NikNaks.CurrentMap

local function dedupe(verts)
	local dedupedVerts = {}
	for _, v1 in ipairs(verts) do
		local exists = false
		for _, v2 in ipairs(dedupedVerts) do
			local sub = v1.pos - v2.pos
			if sub:LengthSqr() < 0.001 then
				exists = true
				break
			end
		end

		if not exists then
			dedupedVerts[#dedupedVerts + 1] = v1
		end
	end

	return dedupedVerts
end

local function vertsFromBrush(brush, pos, ang)
	if pos == nil then pos = VECTOR_ZERO end
	if ang == nil then ang = ANGLE_ZERO end

	local verts = brush:GenerateVertexData()

	local brush_verts = {}
	for _, side in ipairs(brush.sides) do
		if side.bevel then continue end
		local plane = side.plane
		local norm = plane.normal

		local points = {}

		for _, v in ipairs(verts) do
			if v.normal ~= norm then continue end

			local newPos = v.pos * 1
			newPos:Rotate(ang)
			newPos:Add(pos)

			points[#points + 1] = { pos = newPos, normal = v.normal }
		end

		local sidePoints = {}
		for i = 1, #points - 2 do
			sidePoints[#sidePoints + 1] = points[1]
			sidePoints[#sidePoints + 1] = points[i + 1]
			sidePoints[#sidePoints + 1] = points[i + 2]
		end

		-- somehow ended up with empty sides
		if #sidePoints > 0 then
			brush_verts[#brush_verts + 1] = sidePoints
		end
	end

	return brush_verts
end

-- https://github.com/ata4/bspsrc/blob/master/bspsrc-decompiler/src/main/java/info/ata4/bspsrc/decompiler/util/BspTreeStats.java
local function TreeStats()
	local mt = {
		reset = function(self)
			self.bmin = math.huge
			self.bmax = -1
			self.fmin = math.huge
			self.fmax = -1
			self.nmax = -1
		end,
		walk = function(self, node)
			if node < 0 then
				local leaf = math.abs(-1 - node)
				local l = MAP:GetLeafs()[leaf]

				for i = 0, l.numleaffaces - 1 do
					local f = MAP:GetLeafFaces()[l.firstleafface + i + 1]
					self.fmax = math.max(self.fmax, f)
					self.fmin = math.min(self.fmin, f)
				end

				for i = 0, l.numleafbrushes - 1 do
					local b = MAP:GetLeafBrushes()[l.firstleafbrush + i + 1]
					if b ~= nil then
						self.bmax = math.max(self.bmax, b.__id)
						self.bmin = math.min(self.bmin, b.__id)
					else
						print(node, leaf, "missing leaf brush", l.firstleafbrush + i + 1)
					end
				end
			else
				self.nmax = math.max(self.nmax, node)
				local n = MAP:GetNodes()[node]

				self:walk(n.children[1])
				self:walk(n.children[2])
			end
		end,
	}
	mt.__index = mt

	return setmetatable({
		bmin = math.huge,
		bmax = -1,
		fmin = math.huge,
		fmax = -1,
		nmax = -1,
	}, mt)
end

local bmodelsFixed = false
local function fixBrushModels()
	if bmodelsFixed then return end

	local brushes = MAP:GetBrushes()
	local bsides = MAP:GetBrushSides()
	local bmodels = MAP:GetBModels()

	local tl = TreeStats()

	-- process brush sides a second time to get planenum
	local lump = MAP:GetLump(19)
	for i = 1, math.min(lump:Size() / 64, 163840) do
		local planenum = lump:ReadUShort()
		lump:Skip(48)
		bsides[i - 1].__planenum = planenum
	end
	MAP:ClearLump(19)

	for i, model in ipairs(bmodels) do
		tl:reset()
		tl:walk(model.headnode)

		if tl.fmin < math.huge then
			model.firstface = tl.fmin
			model.numfaces = tl.fmax - tl.fmin + 1
		elseif tl.bmin < math.huge then
			for bi = 1, (tl.bmax - tl.bmin + 1) do
				local numbrush = tl.bmin + bi
				local brush = brushes[numbrush - 1]
				if brush then
					brush.bmodel = i
				else
					print("missing brush", i)
				end
			end
		end
	end

	bmodelsFixed = true
end

local function collectClipBrushes()
	fixBrushModels()

	local mapBrushes = MAP:GetBrushes()

	local brushes = {}
	for bi, brush in ipairs(mapBrushes) do
		if brush.bmodel ~= nil then continue end

		local invis = true
		local sky = false
		local nodraw = true
		for i = 1, brush.numsides do
			local side = brush:GetSide(i)
			if side.texinfo == -1 then continue end

			local tex = brush:GetTexture(i):lower()
			if tex ~= "tools/toolsinvisible" then
				invis = false
			end
			if tex ~= "tools/toolsnodraw" then
				nodraw = false
			end
			if tex == "tools/toolsskybox" or tex == "tools/toolsskybox2d" then
				sky = true
			end
		end

		local clip = brush:HasContents(CONTENTS_PLAYERCLIP) or brush:HasContents(CONTENTS_MONSTERCLIP)
		if invis == false and sky == false and nodraw == false and not clip then continue end
		if nodraw and not brush:HasContents(CONTENTS_SOLID) and not clip then continue end

		if sky then
			local skySides = {}
			for i = 1, brush.numsides do
				local tex = brush:GetTexture(i):lower()
				if tex == "tools/toolsskybox" or tex == "tools/toolsskybox2d" then
					skySides[i] = true
				end
			end
			brush.skySides = skySides
		end

		brush.invis = invis
		brush.sky = sky
		brush.nodraw = nodraw
		brush.id = bi
		brushes[#brushes + 1] = brush
	end

	-- this implementation is not perfect but it at least works
	local clipBrushes = {}
	for _, brush in ipairs(brushes) do
		local brush_verts = vertsFromBrush(brush)
		brush_verts.contents = brush.contents
		brush_verts.invis = brush.invis
		brush_verts.sky = brush.sky
		brush_verts.nodraw = brush.nodraw
		brush_verts.skySides = brush.skySides
		brush_verts.id = brush.id

		local origin = Vector()
		local x, y, z = 0, 0, 0
		local total = 0
		for _, v in ipairs(brush_verts) do
			for _, _p in ipairs(v) do
				local p = _p.pos
				x = x + p.x
				y = y + p.y
				z = z + p.z
				total = total + 1
			end
		end
		origin.x = x / total
		origin.y = y / total
		origin.z = z / total

		if origin.x == 0 and origin.y == 0 and origin.z == 0 then continue end

		brush_verts.origin = origin
		clipBrushes[#clipBrushes + 1] = brush_verts
	end

	return clipBrushes
end

local trigger_info = {}
local point_triggers = {}

local POINT_CLASSES = {
	point_trigger = true,
	point_vehiclespawn = true,
	point_hurt = true,
	point_teleport = true,
	point_weapon_eater = true,
	point_push = true,
	npc_heli_avoidsphere = true,
}

local NONSTANDARD_CLASSES = {
	asw_trigger_fall = true,
	func_croc = true,
	func_portalled = true,
	game_zone_player = true,
	lua_trigger = true,
}

local FUNCTIONAL_CLASSES = {
	asw_snow_volume = true,
	color_correction_volume = true,
	dispenser_touch_trigger = true,
	dod_bomb_dispenser = true,
	dod_capture_area = true,
	env_bubbles = true,
	env_embers = true,
	fog_volume = true,
	func_achievement = true,
	func_block_charge = true,   -- TODO?: move to clips?
	func_block_dm_spawns = true, -- TODO?: move to clips?
	func_bomb_target = true,
	func_bulletshield = true,
	func_buyzone = true,
	func_capturezone = true,
	func_changeclass = true,
	func_clip_vphysics = true, -- TODO?: move to clips?
	func_combine_ball_spawner = true,
	func_detail_blocker = true, -- TOOD?: move to clips?
	func_dustcloud = true,
	func_dustmotes = true,
	func_extinguisher = true,
	func_ff_blocker = true,
	func_fire_extinguisher = true,
	func_flag_alert = true,
	func_flagdetectionzone = true,
	func_footstep_control = true,
	func_friction = true,
	func_hostage_rescue = true,
	func_minefield = true,
	func_nav_attribute_region = true,
	func_nav_avoid = true,             -- TODO?: move to clips?
	func_nav_avoidance_obstacle = true, -- TODO?: move to clips?
	func_nav_blocker = true,           --TODO?: move to clips?
	func_nav_connection_blocker = true, -- TODO?: move to clips?
	func_nav_prefer = true,
	func_nav_prerequisite = true,
	func_nav_stairs_toggle = true,
	func_nmrih_extractionzone = true,
	func_no_defuse = true,
	func_no_zombie_spawn = true, -- TODO?: move to clips?
	func_nobuild = true,        -- TODO?: move to clips?
	func_nogrenades = true,     -- TODO?: move to clips?
	func_noportal_volume = true,
	func_passtime_goal = true,
	func_passtime_goalie_zone = true,
	func_passtime_no_ball_zone = true,
	func_placement_clip = true,          -- TODO?: move to clips?
	func_playerghostinfected_clip = true, -- TODO?: move to clips?
	func_playerinfected_clip = true,     -- TODO?: move to clips?
	func_portal_bumper = true,
	func_portal_detector = true,
	func_portal_orientation = true,
	func_powerupvolume = true,
	func_precipitation = true,
	func_precipitation_blocker = true,
	func_proprrespawnzone = true,
	func_ragdoll_fader = true,
	func_regenerate = true,
	func_respawnflag = true,
	func_respawnroom = true,
	func_respawnroomvisualizer = true, -- TODO: move to clips
	func_safe_zone = true,
	func_safe_zone_extension = true,
	func_simpleladder = true,
	func_smokevolume = true,
	func_spawn_volume = true,
	func_suggested_build = true,
	func_tablet_blocker = true,
	func_tankcontrols = true,
	func_team_wall = true,  -- TODO: move to clips
	func_teamblocker = true, -- TODO: move to clips
	func_tfbot_hint = true,
	func_upgradestation = true,
	func_vehicleclip = true, -- TODO: move to clips
	func_viscluster = true,
	func_zombie_spawn = true,
	info_apc_missile_hint = true,
	nav_area_3d = true,
	newxog_volume = true,
	npc_heli_avoidbox = true,
	npc_heli_nobomb = true,
}

local KNOWN_KVS = {
	classname = true,
	targetname = true,
	filtername = true,
	origin = true,
	angles = true,
	model = true,
	target = true,
	landmark = true,
	speed = true,
	magnitude = true,
	enabled = true,
	startdisabled = true,
	StartDisabled = true,
	pushdir = true,
	radius = true,
	TriggerRadius = true,
	DamageRadius = true,
	EatRadius = true,
	mins = true,
	maxs = true,
	hammerId = true, -- duplicated mapCreationId
}

local NONSTANDARD_OUTPUTS = {
	PlayersInCount = true,
	PlayersOutCount = true,
}

local function processPoint(trigger)
	local radius = trigger.radius or trigger.TriggerRadius or trigger.DamageRadius or trigger.EatRadius
	if not radius then return end

	local point = {
		classname = trigger.classname,
		pos = trigger.origin,
		radius = radius,
		once = tobool(trigger.TriggerOnce),
		outputs = {},
		kvs = {},
	}
	point_triggers[#point_triggers + 1] = point

	local info = {
		class = trigger.classname,
		name = trigger.targetname,
		filter = trigger.filtername,
		target = trigger.target or trigger.landmark,
		origin = trigger.origin,
		angles = trigger.angles or ANGLE_ZERO,
		mins = Vector(-1, -1, -1) * radius,
		maxs = Vector(1, 1, 1) * radius,
		radius = radius,
		once = tobool(trigger.TriggerOnce),
		speed = trigger.speed or trigger.magnitude,
		disabled = tobool(trigger.startdisabled ~= nil and trigger.startdisabled or trigger.StartDisabled),
		outputs = {},
		kvs = {},
	}

	if trigger.enabled ~= nil and not tobool(trigger.enabled) then
		info.disabled = true
	end

	for k, v in next, trigger do
		if not string.match(k, "^On") and not NONSTANDARD_OUTPUTS[k] then
			if not KNOWN_KVS[k] then
				info.kvs[k] = tostring(v)
				point.kvs[k] = tostring(v)
			end
			continue
		end
		info.outputs[k] = v
		point.outputs[k] = v
	end

	if trigger.target then
		local target = MAP:FindByName(trigger.target)[1]

		local landmark
		if trigger.landmark then
			landmark = MAP:FindByName(trigger.landmark)[1]
		end

		if target then
			info.target_pos = landmark and target.origin - landmark.origin or target.origin
		else
			info.target_invalid = true
		end
	end

	trigger_info[#trigger_info + 1] = info
end

local function collectTriggerBrushes()
	fixBrushModels()

	local bmodels = MAP:GetBModels()
	local mapBrushes = MAP:GetBrushes()

	local triggerBrushes = {}
	for _, trigger in ipairs(MAP:GetEntities()) do
		local class = trigger.classname
		if POINT_CLASSES[class] then
			processPoint(trigger)
			continue
		end
		if not class:find("^trigger_") and not FUNCTIONAL_CLASSES[class] and not NONSTANDARD_CLASSES[class] then continue end

		if not trigger.model then
			print("trigger with bad model")
			PrintTable(trigger)
			continue
		end
		local model = tonumber(trigger.model:sub(2))
		if not model then
			print("trigger with bad model", trigger.model)
			continue
		end
		local bmodel = bmodels[model]

		if not bmodel then continue end

		local faces = bmodel:GetFaces()

		if #faces > 0 then
			local brush_verts = {}

			for _, face in ipairs(faces) do
				local verts = face:GenerateVertexTriangleData()
				brush_verts[#brush_verts + 1] = verts
			end

			brush_verts.classname = trigger.classname
			brush_verts.outputs = {
				OnStartTouch = trigger.OnStartTouch,
				OnEndTouch = trigger.OnEndTouch,
			}

			triggerBrushes[#triggerBrushes + 1] = brush_verts
		else
			for _, brush in ipairs(mapBrushes) do
				if brush.bmodel ~= model then continue end

				local brush_verts = vertsFromBrush(brush, trigger.origin, trigger.angles)
				brush_verts.classname = trigger.classname
				brush_verts.outputs = {
					OnStartTouch = trigger.OnStartTouch,
					OnEndTouch = trigger.OnEndTouch,
				}

				triggerBrushes[#triggerBrushes + 1] = brush_verts
			end
		end

		local info = {
			class = trigger.classname,
			model = trigger.model,
			name = trigger.targetname,
			filter = trigger.filtername,
			target = trigger.target or trigger.landmark,
			origin = trigger.origin,
			angles = trigger.angles or ANGLE_ZERO,
			mins = bmodel.mins,
			maxs = bmodel.maxs,
			speed = trigger.speed or trigger.magnitude,
			disabled = tobool(trigger.startdisabled ~= nil and trigger.startdisabled or trigger.StartDisabled),
			outputs = {},
			kvs = {},
		}
		for k, v in next, trigger do
			if not string.match(k, "^On") and not NONSTANDARD_OUTPUTS[k] then
				if not KNOWN_KVS[k] then
					info.kvs[k] = tostring(v)
				end
				continue
			end
			if string.lower(k) == "onlyfallingplayers" then
				info.kvs[k] = tostring(v)
				continue
			end
			info.outputs[k] = v
		end

		if trigger.target then
			local target = MAP:FindByName(trigger.target)[1]

			local landmark
			if trigger.landmark then
				landmark = MAP:FindByName(trigger.landmark)[1]
			end

			if target then
				info.target_pos = landmark and target.origin - landmark.origin or target.origin
			else
				info.target_invalid = true
			end
		end

		if trigger.pushdir then
			info.dir = Vector(trigger.pushdir)
		end

		trigger_info[#trigger_info + 1] = info
	end

	return triggerBrushes
end

-- hotreload
showclips_clipMeshes = showclips_clipMeshes or {}

for _, obj in ipairs(showclips_clipMeshes) do
	if obj:IsValid() then obj:Destroy() end
end

table.Empty(showclips_clipMeshes)

showclips_brushes = nil
local function generateClipMeshes()
	local clipBrushes = collectClipBrushes()
	showclips_brushes = clipBrushes

	for i, brush in ipairs(clipBrushes) do
		local contents = brush.contents
		local r = 231
		local g = 16
		local b = 148
		if brush.invis then
			r = 255
			g = 255
			b = 255
		elseif brush.nodraw then
			r = 251
			g = 218
			b = 36
		elseif brush.sky then
			r = 178
			g = 225
			b = 255
		end

		if bit.band(contents, CONTENTS_MONSTERCLIP) ~= 0 then
			if bit.band(contents, CONTENTS_PLAYERCLIP) == 0 then
				r = 140
				g = 32
				b = 211
			else
				r = 211
				g = 57
				b = 32
			end
		elseif bit.band(contents, CONTENTS_PLAYERCLIP) ~= 0 then
			r = 231
			g = 16
			b = 148
		end

		-- face
		local vertCount = 0
		for _, side in ipairs(brush) do
			vertCount = vertCount + #side
		end

		if vertCount > 32768 then
			print("[showclips] BRUSH TOO BIG TO MAKE SIDE", i, vertCount .. " > 32768")
			continue
		end

		if vertCount < 1 then
			print("[showclips] brush too small", i, vertCount .. " < 1")
			continue
		end

		local obj = Mesh()
		mesh.Begin(obj, MATERIAL_TRIANGLES, vertCount / 3)
		for si, side in ipairs(brush) do
			local skySide = true
			if brush.sky and not brush.skySides[si] then
				skySide = false
			end

			for _, vert in ipairs(side) do
				mesh.Color(r, g, b, skySide and 32 or 0)
				mesh.Position(vert.pos)
				mesh.Normal(vert.normal)
				mesh.AdvanceVertex()
			end
		end
		mesh.End()

		showclips_clipMeshes[#showclips_clipMeshes + 1] = obj

		-- outline
		local newBrush = {}
		for _, side in ipairs(brush) do
			newBrush[#newBrush + 1] = dedupe(side)
		end

		local count = vertCount * 2
		if count > 32768 then
			print("[showclips] BRUSH TOO BIG TO OUTLINE", i, count .. " > 32768")
			continue
		end

		if count < 1 then
			print("[showclips] brush too small", i, count .. " < 1")
			continue
		end

		obj = Mesh()
		mesh.Begin(obj, MATERIAL_LINES, vertCount)
		for _, side in ipairs(newBrush) do
			for j, vert in ipairs(side) do
				mesh.Color(r, g, b, 255)
				mesh.Position(vert.pos)
				mesh.Normal(vert.normal)
				mesh.AdvanceVertex()

				-- spent hours doing complicated math and then upon giving up i went "what does valve do?"
				-- this.
				local nextVert = side[j + 1 % #side]
				if not nextVert then nextVert = side[1] end
				mesh.Color(r, g, b, 255)
				mesh.Position(nextVert.pos)
				mesh.Normal(nextVert.normal)
				mesh.AdvanceVertex()
			end
		end
		mesh.End()

		showclips_clipMeshes[#showclips_clipMeshes + 1] = obj
	end
end

-- triggers
showtriggers_triggerMeshes = showtriggers_triggerMeshes or {}

for _, obj in ipairs(showtriggers_triggerMeshes) do
	if obj:IsValid() then obj:Destroy() end
end

table.Empty(showtriggers_triggerMeshes)

local TYPE_UNKNOWN = -1
local TYPE_MULTIPLE = 0
local TYPE_ANTIPRE = 1
local TYPE_SPEED = 2
local TYPE_TELEPORT = 3
local TYPE_ONCE = 4
local TYPE_OC = 5
local TYPE_HURT = 6
local TYPE_FUNC = 7

local TRIGGER_COLORS = {
	[TYPE_UNKNOWN] = Color(255, 156, 0),
	[TYPE_MULTIPLE] = Color(0, 255, 0),
	[TYPE_ANTIPRE] = Color(128, 192, 0),
	[TYPE_SPEED] = Color(192, 255, 0),
	[TYPE_TELEPORT] = Color(0, 128, 255),
	[TYPE_ONCE] = Color(164, 100, 0),
	[TYPE_OC] = Color(0, 255, 255),
	[TYPE_HURT] = Color(164, 0, 0),
	[TYPE_FUNC] = Color(164, 164, 164),
}

local OC_TRIGGERS = {
	trigger_once_oc = true,
	trigger_multiple_oc = true,
	trigger_auto_crouch = true,
	trigger_nocollide = true,
	trigger_player_count = true,
	trigger_vehiclespawn = true,
	point_vehiclespawn = true,
	point_weapon_eater = true,
}

local HURT_TRIGGERS = {
	func_croc = true,
	point_hurt = true,
	trigger_hurt = true,
	trigger_waterydeath = true,
}

local function classify_trigger(brush)
	local classname = brush.classname
	local type = TYPE_UNKNOWN

	if classname == "trigger_multiple" or classname == "point_trigger" then
		type = TYPE_MULTIPLE

		if brush.outputs.OnStartTouch then
			for _, data in ipairs(brush.outputs.OnStartTouch) do
				local output = data:lower()
				if output:find("gravity 40") then -- Gravity anti-prespeed https://gamebanana.com/prefabs/6760.
					type = TYPE_ANTIPRE
					break
				elseif
						output:find("basevelocity") -- some surf map boosters (e.g. surf_quirky)
						or
						output:find("modifyspeed") -- player_speedmod
				then
					type = TYPE_SPEED
					break
				end
			end
		end

		if brush.outputs.OnEndTouch then
			for _, data in ipairs(brush.outputs.OnEndTouch) do
				local output = data:lower()
				if
						output:find("gravity -") -- Gravity booster https://gamebanana.com/prefabs/6677.
						or
						output:find("basevelocity") -- Basevelocity booster https://gamebanana.com/prefabs/7118.
						or
						output:find("modifyspeed") -- player_speedmod
				then
					type = TYPE_SPEED
					break
				end
			end
		end
	elseif classname == "trigger_push" or classname == "point_push" then
		type = TYPE_SPEED
	elseif classname == "trigger_teleport" or classname == "point_teleport" then
		type = TYPE_TELEPORT
	elseif classname == "trigger_once" then
		type = TYPE_ONCE
	elseif HURT_TRIGGERS[classname] then
		type = TYPE_HURT
	elseif OC_TRIGGERS[classname] then
		type = TYPE_OC
	elseif FUNCTIONAL_CLASSES[classname] then
		type = TYPE_FUNC
	end

	if classname == "point_trigger" and brush.once then
		type = TYPE_ONCE
	end

	return TRIGGER_COLORS[type]
end

local function generateTriggerMeshes()
	local triggerBrushes = collectTriggerBrushes()

	for i, brush in ipairs(triggerBrushes) do
		local col = classify_trigger(brush)

		-- face
		local vertCount = 0
		for _, side in ipairs(brush) do
			vertCount = vertCount + #side
		end

		if vertCount > 32768 then
			print("[showtriggers] TRIGGER TOO BIG TO MAKE SIDE", i, brush.classname,
				vertCount .. " > 32768")
			continue
		end

		if vertCount < 1 then
			print("[showtriggers] trigger too small", i, brush.classname, vertCount .. " < 1")
			continue
		end

		local obj = Mesh()
		mesh.Begin(obj, MATERIAL_TRIANGLES, vertCount / 3)
		for _, side in ipairs(brush) do
			for _, vert in ipairs(side) do
				mesh.Color(col.r, col.g, col.b, 32)
				mesh.Position(vert.pos)
				mesh.Normal(vert.normal)
				mesh.AdvanceVertex()
			end
		end
		mesh.End()

		showtriggers_triggerMeshes[#showtriggers_triggerMeshes + 1] = obj

		-- outline
		local newBrush = {}
		for _, side in ipairs(brush) do
			newBrush[#newBrush + 1] = dedupe(side)
		end

		local count = vertCount * 2
		if count > 32768 then
			print("[showtriggers] TRIGGER TOO BIG TO OUTLINE", i, brush.classname, count .. " > 32768")
			continue
		end

		if count < 1 then
			print("[showtriggers] trigger too small", i, brush.classname, count .. " < 1")
			continue
		end

		local r, g, b = col:Unpack()
		obj = Mesh()
		mesh.Begin(obj, MATERIAL_LINES, vertCount)
		for _, side in ipairs(newBrush) do
			for j, vert in ipairs(side) do
				mesh.Color(r, g, b, 255)
				mesh.Position(vert.pos)
				mesh.Normal(vert.normal)
				mesh.AdvanceVertex()

				local nextVert = side[j + 1 % #side]
				if not nextVert then nextVert = side[1] end
				mesh.Color(r, g, b, 255)
				mesh.Position(nextVert.pos)
				mesh.Normal(nextVert.normal)
				mesh.AdvanceVertex()
			end
		end
		mesh.End()

		showtriggers_triggerMeshes[#showtriggers_triggerMeshes + 1] = obj
	end
end

-- these cvars are for the menu bar items
local cvar_c = CreateConVar("_mapinspect_showclips", "0", 2)
local cvar_t = CreateConVar("_mapinspect_showtriggers", "0", 2)

local showclips = false
local showtriggers = false

local clip_commands = {
	"sm_showbrushes",
	"sm_showclips",
	"sm_showclipbrushes",
	"sm_showplayerclips",
	"sm_scb",
	"sm_spc",
	"r_drawclipbrushes_lua",
}

local function toggleclips()
	if #showclips_clipMeshes == 0 then
		LocalPlayer():ChatPrint("Generating clip brush meshes, please wait...")
		generateClipMeshes()
	end
	if #showclips_clipMeshes == 0 then
		LocalPlayer():ChatPrint("Map does not have any clip brushes.")
		return
	end

	if showclips then
		showclips = false
		LocalPlayer():ChatPrint("No longer showing clip brushes.")
	else
		showclips = true
		LocalPlayer():ChatPrint("Showing clip brushes.")
	end

	cvar_c:SetBool(showclips)
end

for _, cmd in ipairs(clip_commands) do
	concommand.Add(cmd, toggleclips)
end

local trigger_commands = {
	"sm_showtriggers",
	"sm_triggers",
	"sm_st",
	"showtriggers_lua",
}

local function toggletriggers()
	if #showtriggers_triggerMeshes == 0 then
		LocalPlayer():ChatPrint("Generating trigger meshes, please wait...")
		generateTriggerMeshes()
	end
	if #showtriggers_triggerMeshes == 0 then
		LocalPlayer():ChatPrint("Map does not have any triggers.")
		return
	end

	if showtriggers then
		showtriggers = false
		LocalPlayer():ChatPrint("No longer showing triggers.")
	else
		showtriggers = true
		LocalPlayer():ChatPrint("Showing triggers.")
	end

	cvar_t:SetBool(showtriggers)
end

for _, cmd in ipairs(trigger_commands) do
	concommand.Add(cmd, toggletriggers)
end


-- draw the meshes
local NO_HDR = Vector(0.8, 0, 0)
hook.Add("PostDrawTranslucentRenderables", "showclips", function(depth, skybox, skybox3d)
	if skybox then return end

	if showclips or showtriggers then
		local tone = render.GetToneMappingScaleLinear()
		render.SetToneMappingScaleLinear(NO_HDR)
		render.SetColorMaterial()

		if showclips then
			render.CullMode(MATERIAL_CULLMODE_CW)
			for _, obj in ipairs(showclips_clipMeshes) do
				if not obj:IsValid() then continue end
				obj:Draw()
			end
			render.CullMode(MATERIAL_CULLMODE_CCW)
		end

		if showtriggers then
			for _, obj in ipairs(showtriggers_triggerMeshes) do
				if not obj:IsValid() then continue end
				obj:Draw()
			end

			for _, point in ipairs(point_triggers) do
				local col = classify_trigger(point)
				render.DrawSphere(point.pos, point.radius, 32, 16, ColorAlpha(col, 32))
				render.DrawWireframeSphere(point.pos, point.radius, 32, 16, col, true)
			end
		end

		render.SetToneMappingScaleLinear(tone)
	end
end)

local FORMAT_3 = "%.2f, %.2f, %.2f"
local VEC_ZERO = Vector()

local developer = GetConVar("developer")

local filter_cache = {}

local function isVisible(scrpos)
	if not scrpos.visible then return false end

	local x, y = scrpos.x, scrpos.y
	if x < 0 or x > ScrW() then return false end
	if y < 0 or y > ScrH() then return false end

	return true
end

hook.Add("HUDPaint", "showtriggers", function()
	local dev = developer:GetBool()

	if showclips and dev and input.IsKeyDown(KEY_LALT) then
		for _, c in ipairs(showclips_brushes) do
			local center = c.origin:ToScreen()
			if not isVisible(center) then continue end

			local lines = {}
			picktext.AddLine(lines, c.id, "", picktext.Colors.Text, picktext.Colors.Text)
			picktext.AddBlock(lines, center.x, center.y)
		end
	end

	if showtriggers and dev then
		local to_render = {}

		local params = picktext.PlayerParams
		local eyepos = params.ViewPos
		local forward = params.Forward

		for _, trigger in ipairs(trigger_info) do
			local hitpos = util.IntersectRayWithOBB(eyepos, forward, trigger.origin, trigger.angles, trigger.mins, trigger
				.maxs)
			if hitpos ~= nil then
				to_render[#to_render + 1] = trigger
			end
			trigger.distance = eyepos:Distance(trigger.origin)
		end

		table.sort(to_render, function(a, b)
			return a.distance < b.distance
		end)

		for _, trigger in ipairs(to_render) do
			local pos = trigger.origin
			local textPos = Vector(pos)
			if pos == VEC_ZERO and trigger.mins then
				textPos:Set(trigger.mins)
				textPos:Add(trigger.maxs)
				textPos:Div(2)
			end
			local center = textPos:ToScreen()

			surface.SetFont("BudgetLabel")

			if trigger.target_pos then
				local r, g, b = picktext.Colors.Target:Unpack()
				local targetScr = trigger.target_pos:ToScreen()
				surface.SetDrawColor(r, g, b, 255)
				surface.DrawLine(center.x, center.y, targetScr.x, targetScr.y)

				if isVisible(targetScr) then
					local tw = surface.GetTextSize(trigger.target)
					surface.SetTextColor(r, g, b, 255)
					surface.SetTextPos(targetScr.x - (tw / 2), targetScr.y)
					surface.DrawText(trigger.target)
				end
			end

			local lines = {}
			picktext.AddLine(lines, trigger.class, "", picktext.Colors.Text, picktext.Colors.Text)
			if trigger.disabled then
				picktext.AddLine(lines, "Starts Disabled", "", picktext.Colors.Invalid, picktext.Colors.Invalid)
			end
			picktext.AddLine(lines, trigger.name, "Name: ", picktext.Colors.Name, picktext.Colors.Text)
			if trigger.filter then
				local filter = filter_cache[trigger.filter]
				if not filter then
					local ent = MAP:FindByName(trigger.filter)[1]
					if ent then
						filter = trigger.filter
						local badFilter = string.format("<bad filter: %s>", trigger.filter)
						if ent.classname == "filter_activator_class" then
							filter = "By class: " .. (ent.filterclass or badFilter)
						elseif ent.classname == "filter_activator_name" then
							filter = "By name: " .. (ent.filtername or badFilter)
						elseif ent.classname == "filter_activator_team" then
							filter = "By team: " .. ent.filterteam and team.GetName(ent.filterteam) or badFilter
						end
						filter_cache[trigger.filter] = filter
					else
						filter_cache[trigger.filter] = false
						filter = false
					end
				end
				if filter == false then
					picktext.AddLine(lines, trigger.filter, "Filter: ", picktext.Colors.Filter, picktext.Colors.Invalid)
				else
					picktext.AddLine(lines, filter, "Filter: ", picktext.Colors.Filter, picktext.Colors.Text)
				end
			end

			picktext.AddLine(lines, trigger.model, "Model: ", picktext.Colors.Field, picktext.Colors.Text)
			picktext.AddLine(lines, trigger.speed, "Speed: ", picktext.Colors.Field, picktext.Colors.Text)

			local posStr = Format(FORMAT_3, pos:Unpack())
			local posColor = picktext.Colors.Text
			if pos == VEC_ZERO and trigger.mins then
				posColor = picktext.Colors.Invalid
			end
			picktext.AddLine(lines, posStr, "Position: ", picktext.Colors.Field, posColor)
			if trigger.angles ~= ANGLE_ZERO then
				picktext.AddLine(lines, Format(FORMAT_3, trigger.angles:Unpack()), "Angle: ", picktext.Colors.Field,
					picktext.Colors.Text)
			end

			picktext.AddLine(lines, trigger.target, "Destination: ", picktext.Colors.Target,
				trigger.target_invalid and picktext.Colors.Invalid or picktext.Colors.Text)

			if next(trigger.outputs) ~= nil then
				for on, outputs in next, trigger.outputs do
					if not istable(outputs) then
						picktext.AddLine(lines, tostring(outputs):gsub("\x1b", ":"), on .. ": ", picktext.Colors.Output,
							picktext.Colors.Text)
					else
						for _, output in ipairs(outputs) do
							picktext.AddLine(lines, output:gsub("\x1b", ":"), on .. ": ", picktext.Colors.Output, picktext.Colors.Text)
						end
					end
				end
			end

			if input.IsKeyDown(KEY_LALT) and next(trigger.kvs) ~= nil then
				picktext.AddLine(lines, "", "", picktext.Colors.Text, picktext.Colors.Text)
				for k, v in SortedPairs(trigger.kvs) do
					picktext.AddLine(lines, v, k .. ": ", picktext.Colors.Field, picktext.Colors.Text)
				end
			end

			picktext.AddBlock(lines, center.x, center.y)
		end
	end
end)
