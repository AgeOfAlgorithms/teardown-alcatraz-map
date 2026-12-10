#version 2
-- Alcatraz: the map's own machinery. Every moving part (cell doors, gates, plate doors) is a static body the server
-- moves only while it travels; every control (lever, selector, switch, button) is a small static body tagged
-- plabel (its E prompt is the map's own, by the crosshair ray). What exists comes from prison_data.lua (written by tools/make_level.py): PD.doors, PD.controls,
-- PD.lightgroups, PD.rows.
--
-- For other mods and game modes (host registry): SetString("alcatraz.cmd", "<verb> <arg> [<arg2>]") runs a command on
-- the next tick, several separated by ";":  open <door id | group>, close <...>, toggle <...>, lights <group> on|off,
-- press <control id>, use <player> <door id | control id> (as if that player pressed interact on it: locks apply).
-- GetInt("alcatraz.api") is 1 while the map runs. Every part's state is published when it changes:
-- GetInt("alcatraz.open.<door id>") is 1 while it is open or opening.
--
-- Loose doors (d.phys): every hinged door and sliding gate a player works by hand is a dynamic body on joints, as the
-- game's own doors - grabbed, pushed and pulled. The script only snaps them (open / close commands), holds a row's
-- doors while its locking bar is down, and publishes whether they stand open. The Keys & Locks mod holds the ones
-- tagged lock=<path>.
--
-- Locks: the map has none of its own. Key doors and locked boxes carry a node path (d.lock, c.lock: facility.zone.
-- subzone.room); the nodes are declared to the Keys & Locks mod (locks.node.*), which makes the keys as Inventory
-- items and shows the "Locked" notice. Without that mod (or the Inventory) every lock is open. Commands
-- (alcatraz.cmd) are never locked.
#include "prison_data.lua"

local function v3(t) return Vec(t[1], t[2], t[3]) end

local function smooth(t) return t * t * (3 - 2 * t) end

-- What a player points at: the ray of the crosshair - from the CAMERA along its view (in third person the camera
-- stands behind and beside the head: a ray from the eye ran parallel to the crosshair and hit the box door while the
-- player pointed at a lever, the user's screenshots 2026-12-08), within reach (2.2 m) of the eye. A small margin (the
-- user, 2026-12-10: crosshair-only was too tight, "loosen it up just a little bit"): when the crosshair's own ray finds
-- nothing to use, rays through two rings round its spot (7 and 15 cm there) take the first part with a label.
-- -> a body tagged plabel (a door, gate, switch or lever of the map) or 0
local MARGIN = {0.07, 0.15}
local function usable(b) return b ~= 0 and HasTag(b, "plabel") end
local function aimedBody(p)
	local t = GetPlayerCameraTransform(p)
	local dir = TransformToParentVec(t, Vec(0, 0, -1))
	local eye = GetPlayerEyeTransform(p).pos
	local ahead = math.max(0, VecDot(VecSub(eye, t.pos), dir))       -- (the eye's depth along the view: 0 in first person)
	local function cast(d, m)
		QueryRejectPlayer(p)
		local hit, dist, n, shape = QueryRaycast(t.pos, d, ahead + 2.2)
		if not hit then return 0, nil end
		local at = VecAdd(t.pos, VecScale(d, dist))
		if VecLength(VecSub(at, eye)) > 2.6 then return 0, dist end
		if m then                                  -- a ring ray counts only within m (+3 cm) of the crosshair's line where
			local v = VecSub(at, t.pos)            -- it hit (a near first hit spread the rings wide: a door 0.5 m off the
			if VecLength(VecSub(v, VecScale(dir, VecDot(v, dir)))) > m + 0.03 then return 0, dist end   -- crosshair answered, keys test 2026-12-10)
		end
		return GetShapeBody(shape), dist
	end
	local b, dist = cast(dir)
	if usable(b) then return b end
	local far = dist or (ahead + 2.2)
	local right = TransformToParentVec(t, Vec(1, 0, 0))
	local up = TransformToParentVec(t, Vec(0, 1, 0))
	for _, m in ipairs(MARGIN) do
		for k = 0, 7 do
			local a = k * math.pi / 4
			local off = VecAdd(VecScale(right, math.cos(a) * m), VecScale(up, math.sin(a) * m))
			local c = cast(VecNormalize(VecAdd(VecScale(dir, far), off)), m)
			if usable(c) then return c end
		end
	end
	return 0
end

-------------------------------------------------------------------------------------------------- server
local doors, groups, byBody, ctlBody, ctlId, doorId, lights, lightOn, active, sel, dets

local function pose(d)
	local f = smooth(d.f)
	if d.kind == "swing" then
		local q = QuatEuler(0, d.angle * f, 0)
		local rel = VecSub(d.home.pos, d.pivot)
		return Transform(VecAdd(d.pivot, QuatRotateVec(q, rel)), QuatRotateQuat(q, d.home.rot))
	end
	return Transform(VecAdd(d.home.pos, VecScale(d.move, f)), d.home.rot)
end

local physList = {}

local function physMoved(d)
	local t = GetBodyTransform(d.body)
	if VecLength(VecSub(t.pos, d.home.pos)) > 0.12 then return true end
	return VecDot(TransformToParentVec(t, Vec(0, 0, 1)), TransformToParentVec(d.home, Vec(0, 0, 1))) < 0.985
end

local function physRest(d, t)
	SetBodyTransform(d.body, t)
	SetBodyVelocity(d.body, Vec(0, 0, 0))
	SetBodyAngularVelocity(d.body, Vec(0, 0, 0))
end

local function setDoor(d, open, quiet)
	local t = open and 1 or 0
	if d.locked and open then return false end
	if d.phys then                                         -- a loose door: a command can only snap it
		if not open then
			physRest(d, d.home)
		elseif d.kind == "slide" then
			physRest(d, Transform(VecAdd(d.home.pos, d.move), d.home.rot))
		end
		SetBodyActive(d.body, true)
		return true
	end
	if d.target == t then return false end
	d.target = t
	SetInt("alcatraz.open." .. d.id, t)
	if not d.moving then
		d.moving = true
		active[#active + 1] = d
	end
	d.endq = false
	if not quiet then
		local p = d.home.pos
		ClientCall(0, "client.psound", d.sound or "slide", p[1], p[2], p[3])
	end
	return true
end

local function setGroup(g, open)
	local list = groups[g]
	if not list then return end
	local any, mid = false, list[math.ceil(#list / 2)]
	for _, d in ipairs(list) do
		if setDoor(d, open, true) then any = true end
		d.endq = d ~= mid                                   -- (one closing clang for the row, not one per door)
	end
	if any then
		local p = mid.home.pos
		ClientCall(0, "client.psound", "row", p[1], p[2], p[3])
	end
end

local function groupOpen(g)
	for _, d in ipairs(groups[g] or {}) do
		if d.target == 1 then return true end
	end
	return false
end

local function setLights(g, on)
	-- the group itself and every group under it ("cell.B.1.e.s" also switches "cell.B.1.e.s.138": a row's switch
	-- over the cells' own)
	local pre = g .. "."
	lightOn[g] = on
	for k, list in pairs(lights) do
		if k == g or string.sub(k, 1, #pre) == pre then
			lightOn[k] = on
			for _, l in ipairs(list) do SetLightEnabled(l, on) end
		end
	end
end

-- the Keys & Locks mod's rule (its API.md): the key of the node or of any node above it
local function mayOpen(p, path)
	if not path or not p or p == 0 then return true end
	if GetInt("locks.api") == 0 or GetBool("locks.free") then return true end
	if not GetBool("inventory.ready." .. p) then return true end
	if GetBool("locks.picked." .. string.gsub(path, "%.", "_")) then return true end      -- (somebody picked it)
	local q = path
	while q do
		if GetInt("inventory.count." .. p .. ".lock_key_" .. string.gsub(q, "%.", "_")) > 0 then return true end
		q = string.match(q, "^(.*)%.[^.]+$")
	end
	SetString("locks.deny." .. p, path)
	return false
end

-- A picked lock stays open for everybody until somebody locks it again (the user: "a picked lock should be lockable
-- again if desired"): holding E on the closed door or the box does it. Tapping E still opens / works it.
local HOLD_LOCK = 0.7
local holding = {}                                         -- player -> {b, t, what}

local function pickedLock(path)
	return path ~= nil and GetInt("locks.api") > 0 and not GetBool("locks.free")
		and GetBool("locks.picked." .. string.gsub(path, "%.", "_"))
end

local function relock(p, path)
	SetBool("locks.picked." .. string.gsub(path, "%.", "_"), false)
	SetString("locks.lock." .. p, path)                    -- (the Keys & Locks mod says "Locked"; 1.2+)
end

function AlcatrazNodes()                                   -- (every machine: server.init and client.init)
	for _, k in ipairs(PD.keys or {}) do
		local id = string.gsub(k.path, "%.", "_")
		SetString("locks.node." .. id .. ".path", k.path)
		SetString("locks.node." .. id .. ".name", k.name)
		if k.pick == false then SetString("locks.node." .. id .. ".pickable", "0") end    -- (vaults, the shielded lock)
	end
	-- the key boards as containers of the Storage mod (the user, 2026-12-08: "make it into a keywall furniture where keys
	-- are stored as inventory items"): a box on the wall, its keys the start items. Without the Storage mod nothing
	-- reads these keys and the keys hang on the board as pickups (server.tick takes them down when the mod runs)
	for n, kb in ipairs(PD.keyboards or {}) do
		local k = "storage.box.alcatraz_kb" .. n
		SetString(k .. ".pos", kb.pos)
		SetString(k .. ".size", kb.size)
		SetInt(k .. ".slots", kb.slots)
		SetString(k .. ".name", kb.name)
		SetString(k .. ".items", kb.items)
	end
end

local function selLabel(c)
	local list = groups[c.group] or {}
	local d = list[sel[c.group] or 1]
	return "Selector: cell " .. (d and d.label or "?")
end

local flags, water, loops, nudged, shieldT = {}, {}, {}, {}, {}
for k, v in pairs(PD.flags or {}) do flags[k] = v end

local function setLocked(g, locked)
	for _, d in ipairs(groups[g] or {}) do
		if d.phys then                                      -- (the bar down: shut and held; up: loose again)
			if locked then physRest(d, d.home) end
			SetBodyDynamic(d.body, not locked)
			if not locked then SetBodyActive(d.body, true) end
		end
		d.locked = locked
		if locked then
			d.locked = false
			setDoor(d, false, true)
			d.locked = true
		end
	end
end

local function groupLocked(g)
	local d = (groups[g] or {})[1]
	return d and d.locked
end

-- What a control says under the E (the user, 2026-12-01: "I dunno if I toggled something on or off"): its name and
-- its state NOW. Kept current by server.tick (twice a second, only the labels that changed).
local function controlLabel(c)
	local k, l = c.kind, c.label
	if not l or l == "" then
		l = ({row_all = "Lever: all cells of this row", row_one = "Lever: the selected cell"})[k] or "Use"
	end
	local function st(on, a, b) return l .. " - " .. (on and a or b) end
	if k == "lights" then return st(lightOn[c.group], "ON", "OFF")
	elseif k == "row_all" then return st(groupOpen(c.group), "OPEN", "CLOSED")
	elseif k == "row_one" then
		local d = (groups[c.group] or {})[sel[c.group] or 1]
		return st(d and d.target == 1, "OPEN", "CLOSED")
	elseif k == "row_select" then return selLabel(c)
	elseif k == "door" then
		local d = doorId[c.door]
		return st(d and d.target == 1, "OPEN", "CLOSED")
	elseif k == "group" then return st(groupOpen(c.group), "OPEN", "CLOSED")
	elseif k == "lockrow" or k == "lock" then return st(groupLocked(c.group), "LOCKED", "UNLOCKED")
	elseif k == "enable" then return st(flags[c.flag], "ON", "OFF")
	elseif k == "water" and not c.flush then return st(water[c.id] ~= nil, "RUNNING", "OFF")
	elseif k == "sound" and c.loop then return st(loops[c.id], "ON", "OFF")
	end
	return l
end

-- Metal: what the Inventory publishes (inventory.metal.<player>, when it does); else a tool in the hand.
local function carriesMetal(p)
	if HasKey("inventory.metal." .. p) then return GetInt("inventory.metal." .. p) > 0 end
	local tool = GetPlayerTool(p)
	return tool ~= nil and tool ~= "" and tool ~= "none"
end

local function press(c, p)
	local x = GetBodyTransform(c.body).pos
	local at = c.at and v3(c.at) or x
	if not nudged[c] then                                  -- the handle dips for a moment
		nudged[c] = {t = 0.25, home = GetBodyTransform(c.body)}
		SetBodyTransform(c.body, Transform(VecAdd(nudged[c].home.pos, Vec(0, -0.05, 0)), nudged[c].home.rot))
	end
	local box = c.box and doorId[c.box]
	if box and box.target == 0 then                        -- (its box is shut: the levers can't be reached)
		ClientCall(0, "client.psound", "click", x[1], x[2], x[3])
		return
	end
	if not mayOpen(p, c.lock) then                         -- (a locked box: the Keys & Locks mod says so)
		ClientCall(0, "client.psound", "click", x[1], x[2], x[3])
		return
	end
	if c.needs and not flags[c.needs] then                 -- (D block: the gallery officer has not thrown his switch)
		ClientCall(0, "client.psound", "click", x[1], x[2], x[3])
		return
	end
	if c.kind == "row_all" then
		setGroup(c.group, not groupOpen(c.group))
		ClientCall(0, "client.psound", "lever", x[1], x[2], x[3])
	elseif c.kind == "row_select" then
		local n = #(groups[c.group] or {})
		sel[c.group] = ((sel[c.group] or 1) % math.max(1, n)) + 1
		ClientCall(0, "client.psound", "click", x[1], x[2], x[3])
	elseif c.kind == "row_one" then
		local d = (groups[c.group] or {})[sel[c.group] or 1]
		if d then setDoor(d, d.target == 0) end
		ClientCall(0, "client.psound", "lever", x[1], x[2], x[3])
	elseif c.kind == "lights" then
		setLights(c.group, not lightOn[c.group])
		ClientCall(0, "client.psound", "click", x[1], x[2], x[3])
	elseif c.kind == "door" then
		local d = doorId[c.door]
		if d then
			setDoor(d, d.target == 0)
			if d.group == "sally.shield" and d.target == 1 then shieldT[d.id] = 20 end
		end
		ClientCall(0, "client.psound", "click", x[1], x[2], x[3])
	elseif c.kind == "group" then
		setGroup(c.group, not groupOpen(c.group))
		ClientCall(0, "client.psound", "lever", x[1], x[2], x[3])
	elseif c.kind == "lockrow" or c.kind == "lock" then
		setLocked(c.group, not groupLocked(c.group))
		ClientCall(0, "client.psound", "lever", x[1], x[2], x[3])
	elseif c.kind == "enable" then
		flags[c.flag] = not flags[c.flag]
		ClientCall(0, "client.psound", "click", x[1], x[2], x[3])
	elseif c.kind == "water" then
		local on = not water[c.id]
		if c.flush then on = true end
		water[c.id] = on and (c.flush and 2.5 or 600) or nil
		ClientCall(0, "client.pwater", c.id, on, at[1], at[2], at[3], c.flush and 2.5 or 600)
		ClientCall(0, "client.psound", "click", x[1], x[2], x[3])
	elseif c.kind == "sound" then
		if c.loop then
			loops[c.id] = not loops[c.id]
			ClientCall(0, "client.ploop", c.id, loops[c.id], c.snd, at[1], at[2], at[3], c.range or 60)
		else
			ClientCall(0, "client.pnamed", c.snd, at[1], at[2], at[3], c.range or 30)
		end
		ClientCall(0, "client.psound", "click", x[1], x[2], x[3])
	elseif c.kind == "gas" then
		ClientCall(0, "client.pgas", c.id, lua_points(c.points), 30)
		ClientCall(0, "client.psound", "lever", x[1], x[2], x[3])
	else                                                    -- "toggle": a device that only clicks
		ClientCall(0, "client.psound", "click", x[1], x[2], x[3])
	end
end

function lua_points(pts)
	local t = {}
	for _, q in ipairs(pts or {}) do t[#t + 1] = string.format("%.1f,%.1f,%.1f", q[1], q[2], q[3]) end
	return table.concat(t, ";")
end

local function useDoor(d, p)
	local sh = d.shield and doorId[d.shield]
	if sh and sh.target == 0 and d.target == 0 then
		-- (the keyhole is covered: the armory must slide the shield off it first)
		local x = d.home.pos
		ClientCall(0, "client.psound", "click", x[1], x[2], x[3])
		if p and p ~= 0 then                               -- (told through the Keys & Locks mod, when it runs)
			SetString("locks.note." .. p, "The keyhole is covered: slide the lock shield from the Armory or the Control Center")
		end
	elseif mayOpen(p, d.lock) then
		setDoor(d, d.target == 0)
	end
end

local function command(s)
	for part in string.gmatch(s, "[^;]+") do
		local w = {}
		for x in string.gmatch(part, "%S+") do w[#w + 1] = x end
		local verb, a, b = w[1], w[2], w[3]
		if verb == "open" or verb == "close" or verb == "toggle" then
			if doorId[a] then
				local d = doorId[a]
				setDoor(d, verb == "open" or (verb == "toggle" and d.target == 0))
			elseif groups[a] then
				setGroup(a, verb == "open" or (verb == "toggle" and not groupOpen(a)))
			end
		elseif verb == "lights" and a then
			setLights(a, b ~= "off")
		elseif verb == "press" and ctlId[a] then
			press(ctlId[a], 0)
		elseif verb == "use" and tonumber(a) and b then
			if ctlId[b] then press(ctlId[b], tonumber(a)) elseif doorId[b] then useDoor(doorId[b], tonumber(a)) end
		elseif verb == "relock" and tonumber(a) and b then                -- (the hold of E on a picked lock)
			local x = ctlId[b] or doorId[b]
			if x and pickedLock(x.lock) then relock(tonumber(a), x.lock) end
		end
	end
end

function server.init()
	doors, groups, byBody, ctlBody, ctlId, doorId, lights, lightOn, active, sel = {}, {}, {}, {}, {}, {}, {}, {}, {}, {}
	for _, b in ipairs(FindBodies("pdoor", true)) do
		local d = PD.doors[tonumber(GetTagValue(b, "pdoor"))]
		if d then
			d.body, d.home, d.f, d.target = b, GetBodyTransform(b), 0, 0
			if d.move then d.move = v3(d.move) end
			if d.pivot then d.pivot = v3(d.pivot) end
			byBody[b] = d
			SetTag(b, "pid", d.id)                         -- (its id, for tests and other mods)
			doorId[d.id] = d
			if d.phys then
				physList[#physList + 1] = d
				SetDescription(b, d.label or "Door")
			elseif d.interact then
				SetTag(b, "plabel", d.label or "Door")
			end
		end
	end
	for _, d in ipairs(PD.doors) do                        -- (in the data's order: a row runs south to north)
		if d.body and d.group then
			groups[d.group] = groups[d.group] or {}
			table.insert(groups[d.group], d)
		end
	end
	for _, b in ipairs(FindBodies("pctl", true)) do
		local c = PD.controls[tonumber(GetTagValue(b, "pctl"))]
		if c then
			c.body = b
			ctlBody[b] = c
			SetTag(b, "pid", c.id)
			ctlId[c.id] = c
		end
	end
	for _, c in pairs(ctlId) do
		local label = controlLabel(c)
		c.shown = label
		if c.inert then ctlBody[c.body] = nil end              -- (an object only: no E, no look-at press)
		if not c.inert then SetTag(c.body, "plabel", label or "Use") end
	end
	-- the metal detector frames: a point each (the frame's middle), no body of their own (the user, 2026-12-08: the red
	-- test buttons did nothing - removed); alcatraz.detectors lists them for tests: "<id> x y z;"
	dets = {}
	SetString("alcatraz.detectors", "")
	for _, c in ipairs(PD.controls) do
		if c.detector and c.at then
			dets[#dets + 1] = {id = c.id, x = v3(c.at), snd = c.snd}
			SetString("alcatraz.detectors", GetString("alcatraz.detectors") .. string.format("%s %.2f %.2f %.2f;", c.id, c.at[1], c.at[2], c.at[3]))
		end
	end
	for _, l in ipairs(FindLights("plight", true)) do
		local g = PD.lightgroups[tonumber(GetTagValue(l, "plight"))]
		if g then
			lights[g] = lights[g] or {}
			table.insert(lights[g], l)
			lightOn[g] = true
		end
	end
	for _, g in ipairs(PD.lightsOff or {}) do setLights(g, false) end      -- (lamps that start dark: the projector's beam)
	AlcatrazNodes()
	SetInt("alcatraz.api", 1)
	SetString("alcatraz.cmd", "")
end

local function looked(p)
	-- only what the crosshair is on (the user, 2026-12-10: the game's own interaction took doors the cursor was not
	-- even near; "make all keys and locks interactions tighter"): the camera ray, no engine target
	local b = aimedBody(p)
	if ctlBody[b] or byBody[b] then return b end
	return 0
end

local keysDown = false

function server.tick(dt)
	if not keysDown and GetTime() > 2 then                -- (the Storage mod has had time to start)
		keysDown = true
		if GetInt("storage.api") > 0 then                  -- the keys are in the boards: the hanging ones go
			for _, b in ipairs(FindBodies("kb", true)) do Delete(b) end
		end
	end
	local cmd = GetString("alcatraz.cmd")
	if cmd ~= "" then
		SetString("alcatraz.cmd", "")
		command(cmd)
	end
	for _, p in ipairs(GetAllPlayers()) do
		local h = holding[p]
		if h then                                          -- E held on a picked lock: a tap works it, a hold locks it
			local alive = GetPlayerHealth(p) > 0
			if not alive or looked(p) ~= h.b then
				holding[p] = nil
			elseif not InputDown("interact", p) then
				holding[p] = nil
				if h.c then press(h.c, p) else useDoor(h.d, p) end
			else
				h.t = h.t + dt
				if h.t >= HOLD_LOCK then
					holding[p] = nil
					relock(p, h.c and h.c.lock or h.d.lock)
					local x = GetBodyTransform(h.b).pos
					ClientCall(0, "client.psound", "click", x[1], x[2], x[3])
				end
			end
		elseif InputPressed("interact", p) and GetPlayerHealth(p) > 0 then
			local b = looked(p)
			local c, d = ctlBody[b], byBody[b]
			if d and not (d.interact and not d.phys) then d = nil end
			if c and pickedLock(c.lock) then
				holding[p] = {b = b, t = 0, c = c}
			elseif not c and d and d.target == 0 and not d.moving and pickedLock(d.lock) then
				holding[p] = {b = b, t = 0, d = d}
			elseif c then
				press(c, p)
			elseif d then
				useDoor(d, p)
			end
		end
	end
	labelT = (labelT or 0) - dt
	if labelT <= 0 then
		labelT = 0.5
		for _, d in pairs(doorId) do                       -- (a picked door says how to lock it again)
			if d.lock and d.interact and not d.phys then
				local label = d.label or "Door"
				if d.target == 0 and pickedLock(d.lock) then label = label .. " (picked: hold E to lock)" end
				if label ~= d.shown then
					d.shown = label
					SetTag(d.body, "plabel", label)
				end
			end
		end
		for _, c in pairs(ctlId) do
			if not c.inert then
				local label = controlLabel(c)
				if pickedLock(c.lock) then label = label .. " (picked: hold E to lock)" end
				if label ~= c.shown then
					c.shown = label
					SetTag(c.body, "plabel", label)
				end
			end
		end
	end
	-- the metal detectors (the user: "When I have metal in my inventory, it should go off"): a player within a
	-- step of a detector's frame who carries metal sets it off: its alarm, a red lamp, a line for that player
	-- (again after 3 s). Two speeds (the user: check fast only while someone is crossing): twice a second, which
	-- players are within 8 m of which frame (a runner covers 3.5 m in that time); ten times a second, only those
	-- pairs - walking through a frame takes about 0.4 s, and one 0.5 s look let people slip between two looks.
	detFar = (detFar or 0) - dt
	if detFar <= 0 then
		detFar = 0.5
		detNear = {}
		for _, c in ipairs(dets or {}) do                      -- (every frame: cell house, hall, yard, basement)
			local x = c.x
			for _, p in ipairs(GetAllPlayers()) do
				local q = GetPlayerTransform(p).pos
				if VecLength(VecSub(q, x)) < 8 then detNear[#detNear + 1] = {c = c, x = x, p = p} end
			end
		end
	end
	detLook = (detLook or 0) - dt
	if detLook <= 0 and detNear and #detNear > 0 then
		detLook = 0.1
		detT = detT or {}
		for _, n in ipairs(detNear) do
			local c, x, p = n.c, n.x, n.p
			local q = GetPlayerTransform(p).pos
			local key = c.id .. p
			if (detT[key] or 0) < GetTime() and GetPlayerHealth(p) > 0 and q[2] > x[2] - 2.4 and q[2] < x[2] + 0.6
					and (q[1] - x[1]) ^ 2 + (q[3] - x[3]) ^ 2 < 1.3 ^ 2 and carriesMetal(p) then
				detT[key] = GetTime() + 3
				SetInt("alcatraz.detected." .. c.id, GetInt("alcatraz.detected." .. c.id) + 1)   -- (tests read it)
				ClientCall(0, "client.pdetect", c.snd or "detector", x[1], x[2], x[3])
				ClientCall(p, "client.pnote", "Metal detector: you carry metal")
			end
		end
	end
	physT = (physT or 0) - dt
	if physT <= 0 then                                     -- loose doors: is it open? (published on a change only)
		physT = 0.5
		for _, d in ipairs(physList) do
			local o = physMoved(d) and 1 or 0
			if o ~= d.target then
				d.target = o
				SetInt("alcatraz.open." .. d.id, o)
			end
		end
	end
	for id, t in pairs(shieldT) do                         -- a lock shield slides back by itself
		shieldT[id] = t - dt
		if shieldT[id] <= 0 then
			shieldT[id] = nil
			if doorId[id] then setDoor(doorId[id], false) end
		end
	end
	for c, n in pairs(nudged) do
		n.t = n.t - dt
		if n.t <= 0 then
			SetBodyTransform(c.body, n.home)
			nudged[c] = nil
		end
	end
	if #active > 0 then
		local keep = {}
		for _, d in ipairs(active) do
			local step = dt / (d.time or 1.6)
			if d.f < d.target then d.f = math.min(d.target, d.f + step) else d.f = math.max(d.target, d.f - step) end
			SetBodyTransform(d.body, pose(d))
			if d.f == d.target then
				d.moving = false
				local p = d.home.pos
				if d.sound ~= "none" and not d.endq then ClientCall(0, "client.psound", "clang", p[1], p[2], p[3]) end
			else
				keep[#keep + 1] = d
			end
		end
		active = keep
	end
end

-------------------------------------------------------------------------------------------------- client
local snd, named, cwater, cloops, cgas = nil, {}, {}, {}, {}
local cdetect, cnote = {}, nil

function client.init()
	AlcatrazNodes()
	snd = {
		slide = {LoadSound("metal/hit-s0.ogg"), 0.7},
		row = {LoadSound("metal/hit-l1.ogg"), 1.0},
		clang = {LoadSound("metal/hit-m2.ogg"), 0.6},
		lever = {LoadSound("metal/hit-s3.ogg"), 0.8},
		click = {LoadSound("clickdown.ogg"), 0.8},
		swing = {LoadSound("metal/hit-s1.ogg"), 0.5},
	}
	waterLoop = LoadLoop("firehydrant-loop.ogg")
end

function client.psound(kind, x, y, z)
	local s = snd and snd[kind]
	if s then PlaySound(s[1], Vec(x, y, z), s[2]) end
end

-- named sounds: a file of the map (MOD/snd/<name>.ogg) when it ships one, else a sound of the game
local GAME_SND = {siren = "alarm3-loop.ogg", bell = "elevator-chime.ogg", buzzer = "error.ogg", detector = "error.ogg", alarm = "alarm1.ogg",
	phone = "elevator-chime.ogg", projector = "light/machine0.ogg", radio = "light/computer0.ogg", whistle = "tools/steroid.ogg", flush = "liquid-m0.ogg", clock = "clickup.ogg"}

local function namedFile(name)
	local f = "MOD/snd/" .. name .. ".ogg"
	if HasFile(f) then return f end
	return GAME_SND[name] or "clickdown.ogg"
end

local function heard(pos, range)
	-- sounds that carry (siren, bells): played near the listener toward the source, quieter with distance
	local cam = GetCameraTransform().pos
	local d = VecLength(VecSub(pos, cam))
	local vol = math.max(0.0, 1 - d / range)
	local at = pos
	if d > 8 then at = VecAdd(cam, VecScale(VecNormalize(VecSub(pos, cam)), 8)) end
	return at, vol
end

function client.pnamed(name, x, y, z, range)
	named[name] = named[name] or LoadSound(namedFile(name))
	local at, vol = heard(Vec(x, y, z), range)
	if vol > 0.02 then PlaySound(named[name], at, vol, false) end
end

-- a metal detector going off: its alarm (MOD/snd/detector.ogg: six pulses, tools/make_sounds.py) and a red lamp on
-- the frame for 1.5 s
function client.pdetect(name, x, y, z)
	named[name] = named[name] or LoadSound(namedFile(name))
	cdetect[#cdetect + 1] = {name = name, pos = Vec(x, y, z), t = 0, n = 0}
end

-- a line for this player for a few seconds (the detector's "you carry metal")
function client.pnote(text)
	cnote = {text = text, t = 3.0}
end

-- The E hint for every door, gate, switch and lever of the map (tag plabel, not the game's "interact": the game's prompt
-- took doors the cursor was not even near, 2026-12-10; the lever boxes' 5 cm pieces get none from it anyway): the same
-- look-at ray as the server's looked(), the body's label.
local function fineLook()
	local p = GetLocalPlayer()
	if not p or GetPlayerHealth(p) <= 0 then return nil end
	local b = aimedBody(p)
	if b == 0 then return nil end
	local label = GetTagValue(b, "plabel")
	return label ~= "" and label or nil
end

local hintShown = ""
function client.draw()
	local label = fineLook()
	if (label or "") ~= hintShown then                     -- (what it shows, for tests: written on a change only)
		hintShown = label or ""
		SetString("alcatraz.hint", hintShown)
	end
	if label then
		UiPush()
			UiTranslate(UiCenter(), UiMiddle() + 70)
			UiAlign("center middle")
			UiFont("bold.ttf", 24)
			local w = UiGetTextSize(label)
			UiColor(0, 0, 0, 0.5)
			UiRect(w + 74, 40)
			UiTranslate(-(w + 74) / 2 + 22, 0)
			UiColor(1, 1, 1, 0.95)
			UiRect(28, 28)
			UiColor(0, 0, 0, 1)
			UiText("E")
			UiTranslate(22, 0)
			UiAlign("left middle")
			UiColor(1, 1, 1, 1)
			UiText(label)
		UiPop()
	end
	if cnote and cnote.t > 0 then
		UiPush()
			UiAlign("center middle")
			UiTranslate(UiCenter(), UiHeight() * 0.7)
			UiFont("bold.ttf", 28)
			UiColor(1, 0.35, 0.3, math.min(1, cnote.t))
			UiText(cnote.text)
		UiPop()
	end
end

function client.ploop(id, on, name, x, y, z, range)
	if on then
		cloops[id] = {h = LoadLoop(namedFile(name)), pos = Vec(x, y, z), range = range}
	else
		cloops[id] = nil
	end
end

function client.pwater(id, on, x, y, z, secs)
	cwater[id] = on and {pos = Vec(x, y, z), t = secs} or nil
end

function client.pgas(id, pts, secs)
	local list = {}
	for q in string.gmatch(pts, "[^;]+") do
		local a, b, c = string.match(q, "([^,]+),([^,]+),([^,]+)")
		list[#list + 1] = Vec(tonumber(a), tonumber(b), tonumber(c))
	end
	cgas[id] = {pts = list, t = secs}
end

function client.tick(dt)
	local cam = GetCameraTransform().pos
	if cnote then cnote.t = cnote.t - dt end
	for i = #cdetect, 1, -1 do
		local d = cdetect[i]
		if d.n < 1 then
			d.n = d.n + 1
			local at, vol = heard(d.pos, 30)
			if vol > 0.02 then PlaySound(named[d.name], at, vol, false) end
		end
		if math.floor(d.t * 6) % 2 == 0 then PointLight(VecAdd(d.pos, Vec(0, 0.9, 0)), 1, 0.05, 0.02, 2.5) end
		d.t = d.t + dt
		if d.t > 1.5 then table.remove(cdetect, i) end
	end
	for id, l in pairs(cloops) do
		local at, vol = heard(l.pos, l.range)
		if vol > 0.02 then PlayLoop(l.h, at, vol, false) end
	end
	for id, w in pairs(cwater) do
		w.t = w.t - dt
		if w.t <= 0 then
			cwater[id] = nil
		elseif VecLength(VecSub(w.pos, cam)) < 25 then
			ParticleReset()
			ParticleType("plain")
			ParticleColor(0.75, 0.85, 0.95)
			ParticleRadius(0.03, 0.02)
			ParticleAlpha(0.7, 0.0)
			ParticleGravity(-10)
			ParticleCollide(1)
			for i = 1, 3 do
				SpawnParticle(VecAdd(w.pos, Vec((math.random() - 0.5) * 0.06, 0, (math.random() - 0.5) * 0.06)),
					Vec((math.random() - 0.5) * 0.3, -1.5, (math.random() - 0.5) * 0.3), 0.8)
			end
			PlayLoop(waterLoop, w.pos, 0.25, false)
		end
	end
	for id, g in pairs(cgas) do
		g.t = g.t - dt
		if g.t <= 0 then
			cgas[id] = nil
		else
			ParticleReset()
			ParticleType("smoke")
			ParticleColor(0.85, 0.85, 0.75)
			ParticleRadius(0.4, 1.0)
			ParticleAlpha(0.5, 0.0)
			ParticleGravity(-0.4)
			ParticleDrag(0.5)
			local q = g.pts[math.random(#g.pts)]
			if q and VecLength(VecSub(q, cam)) < 50 then
				SpawnParticle(q, Vec((math.random() - 0.5) * 1.5, -0.6, (math.random() - 0.5) * 1.5), 5)
			end
		end
	end
end
