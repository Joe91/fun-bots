---@class NavZones
---@overload fun():NavZones
NavZones = class('NavZones')

-- The walking mesh of the level and the zones on it (capture points, MCOMs, bases, the spawns of the game). Bots walk
-- the mesh freely from point to point (Bot/BotZoneMovement.lua) instead of following waypoints; between areas of the
-- mesh they take the navigation paths (NavRoutes.lua). The mesh is made by the debug-server from a census of the level
-- (tools/debug-server/funbots_debug/census/navzones.py) and saved in the table <map>_navzones of mod.db, in one row
-- (name "@mesh", data: JSON):
--   points  { { x, y, z, clearance, cover, flags } }  flags: 1 = in a zone, 2 = indoors, 4 = crouch
--   edges   { { a, b, length, { corner, ... }, along, { jump, ... }, one way } }  a, b count from 0, corners { x, y, z }
--           between a and b; along waypoints (1): jumps are the corners (from 0) where the soldier who recorded them
--           jumped; one way (a jump down): 1 only from a to b, -1 only from b to a
--           (Neighbours: OneWay on the entry of the way it leads, Against on the other; searches from a point skip Against,
--           the ones out from a target - the costs to get there - skip OneWay)
--   attach  { { path, point, mesh-point, distance, { x, y, z }, { corner, ... } } }  junctions with the waypoints
--   widths  two digits per straight piece of each edge, from corner to corner (base 36, half metres): the free ground to
--           its left and right, seen from a (_Lanes)
--   rooms   { path: [ sum, digits ] }: two digits per waypoint, the metres a soldier can walk to its left and right;
--           sum of x + z of all its waypoints (PathRoom)
--   vehicle { points, edges, attach }                 the mesh of the land vehicles (wide and open ground)
--   zones   { { name, kind, center, radius, inside = { points }, vehicleInside = { vehicle-points } } }
-- Zones overlap (rush: the bases of one stage lie at the MCOMs of another), the mesh doesn't: a zone is a view on the
-- mesh (the same points, connections and junctions) with its own name and points.

---@type NodeCollection
local m_NodeCollection = require('NodeCollection')
---@type Logger
local m_Logger = Logger('NavZones', Debug.Server.PATH)
---@type MinHeap
local m_Heap = require('__shared/Utils/MinHeap')

NavZoneFlags = {
	InZone = 1,
	Indoor = 2,
	Crouch = 4,
	-- A corner of a connection along waypoints where the soldier who recorded them jumped (Bot:UpdateZoneMovement).
	Jump = 8,
	-- With Jump: a corner over the obstacle the soldier jumped over (_JumpFlags). The bot jumps while it is below it.
	Over = 16,
}

-- The row of the table with the mesh.
local MESH_ROW = '@mesh'
-- A junction is only used if its waypoint is still where the mesh was made for (the paths may have been edited).
local JUNCTION_TOLERANCE = 1.0
-- Points this far above or below a position are on another floor.
local FLOOR_HEIGHT = 1.5
-- A jump over an obstacle (_JumpFlags): its corners are this far above the ground in front of it, and at most this many (a
-- longer way up there isn't an obstacle).
local JUMP_OVER_RISE = 0.3
local JUMP_OVER_CORNERS = 4
-- Metres a connection of the mesh counts longer with one, two, three and more corners (Registry.BOT.NAV_CORNERS). In 22
-- rounds of Conquest the bots got stuck on 0.15 of 100 straight ones they walked, on 0.7, 1.1 and 4.6 of those.
local CORNER_COSTS = { 2.0, 5.0, 20.0 }
-- Vehicles hardly get up a slope steeper than CLIMB_SLOPE (metres up per metre): with the nose up by 17 degrees or more tanks
-- drove slower than 1 m/s two thirds of the time. Over 216 rounds they didn't get 6 to 16 m up within 15 seconds 7 % of the
-- time at a slope of 0.2 to 0.3, 13 % at 0.3 to 0.4, 43 % above. Up there a connection of the vehicle-mesh counts as longer:
-- 4 times at 0.3, 16 times at 0.4, 36 times at 0.5: only where there is no other way. Down it is no matter.
local CLIMB_SLOPE = 0.25
local CLIMB_FACTOR = 4.0
-- Extra cost of a connection a bot got stuck on, per time (all bots avoid it then, until the level ends).
local BLOCKED_PENALTY = 50.0
-- Given up this many times, a connection is removed (until the level ends).
local REMOVE_AFTER = 3
-- Metres above or below an MCOM the bots walk around it (RandomPoint).
local MCOM_FLOOR = 3.0
-- A point of the zone of an MCOM whose way over the mesh to the floor of the MCOM is longer than this many times its
-- distance to the MCOM (at least MCOM_DETOUR_MIN metres) is not part of the zone (_TrimMcomZone).
local MCOM_DETOUR_FACTOR = 2.0
local MCOM_DETOUR_MIN = 20.0
-- Metres: a bigger part of the mesh this much farther from the MCOM than the closest one is still the one it stands on.
local MCOM_PART_MARGIN = 5.0
-- Parts of the mesh with fewer points get no junctions (_LinkJunctions).
local MIN_PART = 10
-- The corners of the connections without any. A big level has 80000 connections (each way one): most only have the fields To,
-- Cost, Corners and Width, the others are nil where they don't say anything (a third of the memory).
local NO_CORNERS = {}
-- Metres of a cell of the grid of the points (Closest).
local GRID_CELL = 8.0
-- Closest searches the grid ring by ring up to this many rings for a point on the same floor, then all points.
local GRID_MAX_RINGS = 16

---@class NavZonePoint
---@field Position Vec3
---@field X number the position as plain numbers: the searches read them often, an access of a Vec3 is a call into the
---engine
---@field Y number
---@field Z number
---@field Clearance number
---@field Cover integer
---@field Flags integer
---@field Visits integer how many times recorded paths come by (deathmatch only, else 0)

---@class NavZoneJunction
---@field PathIndex integer
---@field PointIndex integer
---@field Position Vec3 where the waypoint was when the mesh was made
---@field Point integer the point of the mesh
---@field Corners Vec3[] the way from the point to the waypoint (around walls)
---@field Waypoint Waypoint|nil set by _LinkJunctions

---A zone, or the mesh itself (Name "@mesh"): zones share the tables of the mesh, only Name, Kind, Center, Radius and
---Inside are their own.
---@class NavZone
---@field Name string the objective
---@field Kind string capturepoint | mcom | base | mesh
---@field Center Vec3
---@field Radius number
---@field Points NavZonePoint[]
---@field Neighbours table<integer, { To: integer, Cost: number, Corners: Vec3[], Width: integer|nil, Jumps: table<integer, integer>|nil, Penalty: number|nil, Recorded: boolean|nil, Paths: integer[]|nil, Removed: boolean|nil, OneWay: boolean|nil, Against: boolean|nil }[]>
---@field Widths string|nil the free ground beside the connections: Width of a connection is its first digit there, against
---the direction they are saved in minus the last one (_Sides)
---@field Inside integer[] the points in the zone (the mesh itself: none)
---@field InsideSet table<integer, boolean>
---@field Goals integer[]|nil vehicles: those of Inside that aren't a dead end (_DeadEnds)
---@field Junctions NavZoneJunction[]
---@field Vehicle NavZone|nil the zone on the mesh of the land vehicles
---@field Part table<integer, integer> point -> number of its connected part (points of different parts have no way)
---@field PartSize table<integer, integer> part -> its points
---@field PathGround table<integer, boolean>|nil the points close to the recorded foot paths (_PathGround)
---@field PathGroundVersion integer|nil
---@field Marks (number|false)[][]|nil the landmarks, metres to each point (_MeasureMarks)
---@field Core table<integer, boolean>|nil the points of the largest part that all lead to each other (IsCore)
---@field ByWaypoint table<string, NavZoneJunction> waypoint-ID -> junction, set by _LinkJunctions
---@field Mesh NavZone the mesh the zone is on
---@field OnStairs table<integer, boolean>|nil the points asked for so far (IsOnStairs)
---@field Doorways table<integer, boolean>|nil the points asked for so far (IsDoorway)
---@field Recorded boolean|nil the mesh of a deathmatch: it has points right on the recorded paths
---@field Grid NavZoneGrid the points by cells (Closest)

---@class NavZoneGrid
---@field Cells table<integer, integer[]> cell-key -> points
---@field MinX integer
---@field MaxX integer
---@field MinZ integer
---@field MaxZ integer

function NavZones:__init()
	self:Clear()
end

function NavZones:Clear()
	---@type table<string, NavZone>
	self._Zones = {}
	---@type NavZone|nil
	self._Mesh = nil
	-- A search in the background runs (NavRoutes:_RunSearches): it pauses after each SEARCH_PIECE steps.
	self.m_InPieces = false
	---@type NavZone|nil
	self._VehicleMesh = nil
	---point -> the zones it is in
	---@type table<integer, NavZone[]>
	self._PointZones = {}
	self._Count = 0
	-- Where players died in a damage area (electrified rails, fire): { Vec3 } (OnDamageAreaDeath).
	self._HazardDeaths = {}
	-- Points a bot was put onto and died at right after, without a killer (MarkDeadly): point -> true.
	self._DeadlyPoints = {}
	-- Where soldiers of each team were killed lately (OnKilled): team -> point -> metres the ways there cost more.
	self._Danger = {}
	self._DangerTime = nil
	-- path (as a string) -> { sum, digits }, false: of other waypoints (PathRoom).
	self._Rooms = {}
	-- The height of the surface of the sea, on the levels where soldiers could swim (IsDeep).
	---@type number|nil
	self._Water = nil
	---@type table<integer, table<integer, NavTrail>> per team and point (MarkTrail)
	self._Trails = {}
	-- Counts up whenever the danger changed (NavRoutes measures the ways of the team anew then).
	self._DangerVersion = (self._DangerVersion or 0) + 1
	-- Counts up whenever the mesh or its junctions change (NavRoutes builds its graph anew then).
	self._Version = (self._Version or 0) + 1
	-- Counts up whenever connections are removed as well (NavRoutes measures the ways anew then).
	self._Topology = (self._Topology or 0) + 1
	-- Counts up whenever a connection costs more (BlockEdge): the fields of NavRoutes include those costs.
	self._Penalties = (self._Penalties or 0) + 1
end

-- =============================================
-- Loading and saving
-- =============================================

---The mesh in a table of mod.db (SQL is open).
---@param p_Table string
---@return table|nil
local function _ReadMesh(p_Table)
	local s_Rows = SQL:Query('SELECT name, data FROM ' .. p_Table) or {}
	for l_Index = 1, #s_Rows do
		if s_Rows[l_Index].name == MESH_ROW then
			local s_Ok, s_Data = pcall(json.decode, s_Rows[l_Index].data)
			if s_Ok and type(s_Data) == 'table' then
				return s_Data
			end
			m_Logger:Error('invalid mesh in ' .. p_Table)
		end
	end
	return nil
end

---Calls the function with each index of the runs { start, count, start, count... }.
---@param p_Runs integer[]|nil
---@param p_Call fun(p_Index: integer)
local function _EachOf(p_Runs, p_Call)
	p_Runs = p_Runs or {}
	for l_Run = 1, #p_Runs, 2 do
		local s_Start = math.floor(p_Runs[l_Run])
		for l_Index = s_Start, s_Start + math.floor(p_Runs[l_Run + 1]) - 1 do
			p_Call(l_Index)
		end
	end
end

---The points and connections of one network (soldiers or vehicles) of a section, as in a whole mesh. Indices count from 0.
---@param p_Base table the shared network
---@param p_Section table what the mode has of it
---@return table network { points, edges, widths, attach }
---@return table<integer, integer> index in the shared network -> index in this one
local function _ExpandNetwork(p_Base, p_Section)
	local s_Local = {}
	local s_Points = {}
	_EachOf(p_Section.points, function(p_Index)
		local s_Point = p_Base.points[p_Index + 1]
		s_Local[p_Index] = #s_Points
		s_Points[#s_Points + 1] = { s_Point[1], s_Point[2], s_Point[3], s_Point[4], s_Point[5], s_Point[6], 0 }
	end)
	local s_Visits = p_Section.visits or {}
	for l_Index = 1, #s_Visits, 2 do
		s_Points[s_Local[math.floor(s_Visits[l_Index])] + 1][7] = s_Visits[l_Index + 1]
	end

	local s_Without = {}
	_EachOf(p_Section.without, function(p_Index)
		s_Without[p_Index] = true
	end)
	local s_OtherWidths = {}
	local s_Raw = p_Section.otherWidths or {}
	for l_Index = 1, #s_Raw, 2 do
		s_OtherWidths[math.floor(s_Raw[l_Index])] = s_Raw[l_Index + 1]
	end

	local s_Edges = {}
	local s_Widths = {}
	local s_Digit = 0
	for l_Index = 1, #p_Base.edges do
		local l_Edge = p_Base.edges[l_Index]
		local s_Digits = 2 * #(l_Edge[4] or {}) + 2
		local s_A = s_Local[math.floor(l_Edge[1])]
		local s_B = s_Local[math.floor(l_Edge[2])]
		if s_A ~= nil and s_B ~= nil and not s_Without[l_Index - 1] then
			s_Edges[#s_Edges + 1] = { s_A, s_B, l_Edge[3], l_Edge[4] }
			if p_Section.widths ~= nil then
				s_Widths[#s_Widths + 1] = s_OtherWidths[l_Index - 1]
					or p_Base.widths:sub(s_Digit + 1, s_Digit + s_Digits)
			end
		end
		s_Digit = s_Digit + s_Digits
	end
	-- The connections only this mode has: along its recorded paths, or one way only.
	local s_Extra = p_Section.edges or {}
	for l_Index = 1, #s_Extra do
		local l_Edge = s_Extra[l_Index]
		l_Edge[1] = s_Local[math.floor(l_Edge[1])]
		l_Edge[2] = s_Local[math.floor(l_Edge[2])]
		s_Edges[#s_Edges + 1] = l_Edge
	end

	local s_Attach = p_Section.attach or {}
	for l_Index = 1, #s_Attach do
		s_Attach[l_Index][3] = s_Local[math.floor(s_Attach[l_Index][3])]
	end
	return {
		points = s_Points,
		edges = s_Edges,
		widths = p_Section.widths and table.concat(s_Widths) .. p_Section.widths or nil,
		attach = s_Attach,
	}, s_Local
end

---The whole mesh of a mode from the mesh all modes of the level share and the section of the mode (shared.py of the
---debug-server, unpack).
---@param p_Base table
---@param p_Section table
---@return table the mesh as _Build takes it
local function _Expand(p_Base, p_Section)
	local s_Mesh, s_Local = _ExpandNetwork(p_Base, p_Section)
	local s_VehicleLocal = {}
	if type(p_Section.vehicle) == 'table' then
		s_Mesh.vehicle, s_VehicleLocal = _ExpandNetwork(p_Base.vehicle, p_Section.vehicle)
	end
	s_Mesh.rooms = p_Section.rooms
	s_Mesh.water = p_Base.water
	s_Mesh.zones = p_Section.zones or {}
	for l_Index = 1, #s_Mesh.zones do
		local l_Zone = s_Mesh.zones[l_Index]
		local s_Inside, s_VehicleInside = {}, {}
		-- Which points are in a zone is a matter of the mode: the shared mesh doesn't have the flag.
		_EachOf(l_Zone.inside, function(p_Index)
			s_Inside[#s_Inside + 1] = s_Local[p_Index]
			local s_Point = s_Mesh.points[s_Local[p_Index] + 1]
			s_Point[6] = math.floor(s_Point[6]) | NavZoneFlags.InZone
		end)
		_EachOf(l_Zone.vehicleInside, function(p_Index)
			s_VehicleInside[#s_VehicleInside + 1] = s_VehicleLocal[p_Index]
			local s_Point = s_Mesh.vehicle.points[s_VehicleLocal[p_Index] + 1]
			s_Point[6] = math.floor(s_Point[6]) | NavZoneFlags.InZone
		end)
		l_Zone.inside = s_Inside
		l_Zone.vehicleInside = s_VehicleInside
	end
	return s_Mesh
end

---After the waypoints of the level are loaded.
function NavZones:OnLoadFinished()
	self:Clear()

	local s_Started = SharedUtils:GetTimeNS()
	local s_Table = m_NodeCollection:GetMapName() .. '_navzones'
	if not SQL:Open() then
		m_Logger:Error('Failed to open SQL. ' .. SQL:Error())
		return
	end

	local s_Exists = SQL:Query("select name from sqlite_master where type='table' and name='" .. s_Table .. "'")
	-- A deathmatch mode without a mesh of its own: the one of Domination on the level, if any. It covers the whole level
	-- (the close quarters of XP2, where TDM, SDM and GunMaster are played as well); its zones are no objectives there
	-- (GameDirector:_InitObjectives), the bots roam it (Bot:_ZoneRoam). Not the mesh of conquest: it only covers the
	-- areas of the flags.
	if (not s_Exists or #s_Exists == 0) and (Globals.IsTdm or Globals.IsSdm or Globals.IsGm or Globals.IsScavenger) then
		local s_Domination = tostring(Globals.LevelName) .. '_Domination0_navzones'
		local s_Other = SQL:Query("select name from sqlite_master where type='table' and name='" .. s_Domination .. "'")
		if s_Other and #s_Other > 0 then
			s_Table = s_Domination
			s_Exists = s_Other
		end
	end
	if s_Exists and #s_Exists > 0 then
		local s_Data = _ReadMesh(s_Table)
		-- Only the section of the mode: its points and connections are in the mesh all modes of the level share.
		if s_Data ~= nil and s_Data.base ~= nil then
			local s_Base = _ReadMesh(tostring(s_Data.base) .. '_navzones')
			if s_Base ~= nil and s_Base.id == s_Data.id then
				s_Data = _Expand(s_Base, s_Data)
			else
				m_Logger:Error('the shared mesh of ' .. s_Table .. ' is missing or of another version')
				s_Data = nil
			end
		end
		if s_Data ~= nil then
			self:_Build(s_Data)
		end
	end
	SQL:Close()

	local s_Junctions = self:_LinkJunctions()
	print('[NavZones] ' .. self._Count .. ' zones, ' .. (self._Mesh and #self._Mesh.Points or 0) .. ' points, '
		.. s_Junctions .. ' junctions for ' .. m_NodeCollection:GetMapName() .. ', '
		.. math.floor((SharedUtils:GetTimeNS() - s_Started) / 1000000) .. ' ms')
end

---Takes over the mesh of the debug-server (DebugCommands "navzones_apply").
---@param p_Data table the mesh as in the table
---@param p_Save boolean also save it in mod.db
---@return integer zones, integer junctions
function NavZones:Apply(p_Data, p_Save)
	self:Clear()
	self:_Build(p_Data)
	local s_Junctions = self:_LinkJunctions()

	if p_Save then
		self:_Save(p_Data)
	end
	return self._Count, s_Junctions
end

---@param p_Data table
function NavZones:_Save(p_Data)
	local s_Table = m_NodeCollection:GetMapName() .. '_navzones'
	if not SQL:Open() then
		m_Logger:Error('Failed to open SQL. ' .. SQL:Error())
		return
	end

	SQL:Query('DROP TABLE IF EXISTS ' .. s_Table)
	SQL:Query('CREATE TABLE ' .. s_Table .. ' (name TEXT, data TEXT)')
	local s_Data = json.encode(p_Data):gsub("'", "''")
	SQL:Query('INSERT INTO ' .. s_Table .. " (name, data) VALUES ('" .. MESH_ROW .. "', '" .. s_Data .. "')")
	SQL:Close()
end

---The points a bot gets to from the start (p_Back: the ones it gets to the start from), one-way drops only down.
---@param p_Mesh NavZone
---@param p_Start integer
---@param p_Back boolean
---@return table<integer, boolean>
local function _Flood(p_Mesh, p_Start, p_Back)
	local s_Seen = { [p_Start] = true }
	local s_Stack = { p_Start }
	while #s_Stack > 0 do
		local s_Current = table.remove(s_Stack)
		local s_Neighbours = p_Mesh.Neighbours[s_Current]
		for l_Index = 1, #s_Neighbours do
			local l_Edge = s_Neighbours[l_Index]
			local s_Blocked = l_Edge.Removed or l_Edge.Against
			if p_Back then
				s_Blocked = l_Edge.Removed or l_Edge.OneWay
			end
			if not s_Blocked and not s_Seen[l_Edge.To] then
				s_Seen[l_Edge.To] = true
				s_Stack[#s_Stack + 1] = l_Edge.To
			end
		end
	end
	return s_Seen
end

-- Starts tried for the core of the mesh (the first can lie on a ledge bots only jump down from).
local CORE_TRIES = 4

---The core of the mesh: points of its largest part that all lead to each other (Core), measured when it is asked for
---the first time after the parts changed.
---@param p_Mesh NavZone
---@return table<integer, boolean>
local function _GetCore(p_Mesh)
	if p_Mesh.Core ~= nil then
		return p_Mesh.Core
	end
	local s_Largest, s_Size = nil, 0
	for l_Part, l_Size in pairs(p_Mesh.PartSize) do
		if l_Size > s_Size then
			s_Largest, s_Size = l_Part, l_Size
		end
	end
	local s_Best, s_BestCount = {}, 0
	local s_Start = 0
	for _ = 1, CORE_TRIES do
		repeat
			s_Start = s_Start + 1
		until s_Start > #p_Mesh.Points or p_Mesh.Part[s_Start] == s_Largest and not s_Best[s_Start]
		if s_Start > #p_Mesh.Points then
			break
		end
		local s_Core, s_Count = {}, 0
		local s_Back = _Flood(p_Mesh, s_Start, true)
		for l_Point in pairs(_Flood(p_Mesh, s_Start, false)) do
			if s_Back[l_Point] then
				s_Core[l_Point] = true
				s_Count = s_Count + 1
			end
		end
		if s_Count > s_BestCount then
			s_Best, s_BestCount = s_Core, s_Count
		end
		if s_BestCount * 2 > s_Size then
			break
		end
	end
	p_Mesh.Core = s_Best
	return s_Best
end

---Connected parts: a bot only goes where a way leads. Connections given up for good (Removed) don't connect. In place:
---the zones share the table.
---@param p_Mesh NavZone
local function _ComputeParts(p_Mesh)
	p_Mesh.Core = nil
	local s_Part = p_Mesh.Part
	for l_Point in pairs(s_Part) do
		s_Part[l_Point] = nil
	end
	local s_Sizes = p_Mesh.PartSize
	for l_Part in pairs(s_Sizes) do
		s_Sizes[l_Part] = nil
	end
	local s_PartCount = 0
	for l_Start = 1, #p_Mesh.Points do
		if s_Part[l_Start] == nil then
			s_PartCount = s_PartCount + 1
			s_Part[l_Start] = s_PartCount
			local s_Stack = { l_Start }
			while #s_Stack > 0 do
				local s_Current = table.remove(s_Stack)
				local s_Neighbours = p_Mesh.Neighbours[s_Current]
				for l_Index = 1, #s_Neighbours do
					local s_Next = s_Neighbours[l_Index].To
					if s_Part[s_Next] == nil and not s_Neighbours[l_Index].Removed then
						s_Part[s_Next] = s_PartCount
						s_Stack[#s_Stack + 1] = s_Next
					end
				end
			end
		end
	end
	for l_Point = 1, #p_Mesh.Points do
		s_Sizes[s_Part[l_Point]] = (s_Sizes[s_Part[l_Point]] or 0) + 1
	end
end

---@param p_Raw table|nil { x, y, z }
---@return Vec3
local function _Vec(p_Raw)
	p_Raw = p_Raw or {}
	return Vec3(tonumber(p_Raw[1]) or 0, tonumber(p_Raw[2]) or 0, tonumber(p_Raw[3]) or 0)
end

---@param p_X integer
---@param p_Z integer
---@return integer
local function _CellKey(p_X, p_Z)
	return (p_X + 32768) * 65536 + (p_Z + 32768)
end

---The points by cells of GRID_CELL metres (horizontally), for Closest.
---@param p_Points NavZonePoint[]
---@return NavZoneGrid
local function _BuildGrid(p_Points)
	local s_Grid = { Cells = {}, MinX = math.huge, MaxX = -math.huge, MinZ = math.huge, MaxZ = -math.huge }
	for l_Index = 1, #p_Points do
		local s_X = math.floor(p_Points[l_Index].X / GRID_CELL)
		local s_Z = math.floor(p_Points[l_Index].Z / GRID_CELL)
		local s_Key = _CellKey(s_X, s_Z)
		local s_Cell = s_Grid.Cells[s_Key]
		if s_Cell == nil then
			s_Cell = {}
			s_Grid.Cells[s_Key] = s_Cell
		end
		s_Cell[#s_Cell + 1] = l_Index
		s_Grid.MinX = math.min(s_Grid.MinX, s_X)
		s_Grid.MaxX = math.max(s_Grid.MaxX, s_X)
		s_Grid.MinZ = math.min(s_Grid.MinZ, s_Z)
		s_Grid.MaxZ = math.max(s_Grid.MaxZ, s_Z)
	end
	return s_Grid
end

---The points in the cells up to p_Range metres around the position (horizontally; some are farther away).
---@param p_Grid NavZoneGrid
---@param p_Position Vec3
---@param p_Range number
---@return integer[]
local function _PointsAround(p_Grid, p_Position, p_Range)
	local s_Result = {}
	local s_MinX = math.floor((p_Position.x - p_Range) / GRID_CELL)
	local s_MaxX = math.floor((p_Position.x + p_Range) / GRID_CELL)
	local s_MinZ = math.floor((p_Position.z - p_Range) / GRID_CELL)
	local s_MaxZ = math.floor((p_Position.z + p_Range) / GRID_CELL)
	for l_X = s_MinX, s_MaxX do
		for l_Z = s_MinZ, s_MaxZ do
			local s_Cell = p_Grid.Cells[_CellKey(l_X, l_Z)]
			if s_Cell ~= nil then
				for l_Index = 1, #s_Cell do
					s_Result[#s_Result + 1] = s_Cell[l_Index]
				end
			end
		end
	end
	return s_Result
end

---Where to jump on a connection, as flags by corner, in its direction and in the other one. The recording only says where
---the soldier jumped off. Over an obstacle a bot from the other side has to jump in front of that side (it ran into the wall
---and only jumped once it was stuck): there the corners over the obstacle say it.
---@param p_Jumps number[] corners (from 0) where the soldier jumped
---@param p_Corners Vec3[]
---@param p_From number height of the point it starts at
---@param p_To number height of the point it ends at
---@return table<integer, integer> forward
---@return table<integer, integer> back
local function _JumpFlags(p_Jumps, p_Corners, p_From, p_To)
	local s_Forward, s_Back = {}, {}
	local s_Count = #p_Corners
	local s_Over = NavZoneFlags.Jump | NavZoneFlags.Over
	for l_Index = 1, #p_Jumps do
		local s_Jump = math.floor(p_Jumps[l_Index]) + 1
		local s_Ground = (p_Corners[s_Jump - 1] and p_Corners[s_Jump - 1].y or p_From) + JUMP_OVER_RISE
		local s_Last = s_Jump
		while p_Corners[s_Last + 1] ~= nil and p_Corners[s_Last + 1].y > s_Ground do
			s_Last = s_Last + 1
		end
		local s_Land = p_Corners[s_Last + 1] and p_Corners[s_Last + 1].y or p_To
		s_Forward[s_Jump] = NavZoneFlags.Jump
		if s_Last > s_Jump and s_Last - s_Jump <= JUMP_OVER_CORNERS and s_Land <= s_Ground then
			for l_Corner = s_Jump + 1, s_Last do
				s_Forward[l_Corner] = s_Forward[l_Corner] or s_Over
				s_Back[s_Count - l_Corner + 1] = s_Back[s_Count - l_Corner + 1] or s_Over
			end
		else
			s_Back[s_Count - s_Jump + 1] = NavZoneFlags.Jump
		end
	end
	return s_Forward, s_Back
end

---One mesh (points, edges, attach).
---@param p_Data table
---@return NavZone
local function _ParseMesh(p_Data)
	---@type NavZone
	local s_Mesh = {
		Name = MESH_ROW,
		Kind = 'mesh',
		Center = Vec3(0, 0, 0),
		Radius = math.huge,
		Points = {},
		Neighbours = {},
		Inside = {},
		InsideSet = {},
		Junctions = {},
		Part = {},
		PartSize = {},
		ByWaypoint = {},
	}
	s_Mesh.Mesh = s_Mesh

	local s_Points = p_Data.points or {}
	for l_Index = 1, #s_Points do
		local l_Point = s_Points[l_Index]
		local s_X, s_Y, s_Z = tonumber(l_Point[1]) or 0.0, tonumber(l_Point[2]) or 0.0, tonumber(l_Point[3]) or 0.0
		s_Mesh.Points[l_Index] = {
			Position = Vec3(s_X, s_Y, s_Z),
			X = s_X,
			Y = s_Y,
			Z = s_Z,
			Clearance = tonumber(l_Point[4]) or 0,
			Cover = math.floor(tonumber(l_Point[5]) or 0),
			Flags = math.floor(tonumber(l_Point[6]) or 0),
			Visits = math.floor(tonumber(l_Point[7]) or 0),
		}
		s_Mesh.Recorded = s_Mesh.Recorded or s_Mesh.Points[l_Index].Visits > 0 or nil
		s_Mesh.Neighbours[l_Index] = {}
	end
	s_Mesh.Grid = _BuildGrid(s_Mesh.Points)

	local s_Edges = p_Data.edges or {}
	-- Of another version of the edges, or an old mesh: without.
	local s_Pieces = 0
	for l_Index = 1, #s_Edges do
		s_Pieces = s_Pieces + #(s_Edges[l_Index][4] or {}) + 1
	end
	local s_Widths = type(p_Data.widths) == 'string' and #p_Data.widths == 2 * s_Pieces and p_Data.widths or nil
	s_Mesh.Widths = s_Widths
	local s_Digit = 0
	for l_Index = 1, #s_Edges do
		local l_Edge = s_Edges[l_Index]
		local s_A = math.floor(l_Edge[1]) + 1
		local s_B = math.floor(l_Edge[2]) + 1
		local s_FirstDigit = s_Digit
		s_Digit = s_Digit + 2 * #(l_Edge[4] or {}) + 2
		if s_Mesh.Points[s_A] ~= nil and s_Mesh.Points[s_B] ~= nil then
			local s_Corners = NO_CORNERS
			local s_Reversed = NO_CORNERS
			local s_Raw = l_Edge[4] or {}
			if #s_Raw > 0 then
				s_Corners = {}
				s_Reversed = {}
				for l_Corner = 1, #s_Raw do
					s_Corners[l_Corner] = _Vec(s_Raw[l_Corner])
				end
				for l_Corner = #s_Corners, 1, -1 do
					s_Reversed[#s_Reversed + 1] = s_Corners[l_Corner]
				end
			end
			-- Corners to jump at, as indices of the corners in each direction.
			local s_Jumps = nil
			local s_JumpsReversed = nil
			if type(l_Edge[6]) == 'table' and #l_Edge[6] > 0 then
				s_Jumps, s_JumpsReversed = _JumpFlags(l_Edge[6], s_Corners, s_Mesh.Points[s_A].Y, s_Mesh.Points[s_B].Y)
			end
			local s_Cost = tonumber(l_Edge[3]) or s_Mesh.Points[s_A].Position:Distance(s_Mesh.Points[s_B].Position)
			-- A jump down: one way only.
			local s_OneWay = tonumber(l_Edge[7]) or 0
			-- Along the waypoints of a recorded path.
			local s_Recorded = tonumber(l_Edge[5]) == 1
			-- Winds between obstacles: rather a little longer, but straight.
			if not s_Recorded and #s_Corners > 0 then
				s_Cost = s_Cost + Registry.BOT.NAV_CORNERS * CORNER_COSTS[math.min(#s_Corners, #CORNER_COSTS)]
			end
			local s_Paths = type(l_Edge[8]) == 'table' and l_Edge[8] or nil
			local s_Forward = { To = s_B, Cost = s_Cost, Corners = s_Corners }
			local s_Back = { To = s_A, Cost = s_Cost, Corners = s_Reversed }
			if s_Widths ~= nil then
				s_Forward.Width = s_FirstDigit + 1
				s_Back.Width = -(s_FirstDigit + 2 * #s_Corners + 2)
			end
			if s_Recorded then
				s_Forward.Recorded, s_Back.Recorded = true, true
			end
			if s_Jumps ~= nil then
				s_Forward.Jumps, s_Back.Jumps = s_Jumps, s_JumpsReversed
			end
			if s_Paths ~= nil then
				s_Forward.Paths, s_Back.Paths = s_Paths, s_Paths
			end
			if s_OneWay == 1 then
				s_Forward.OneWay, s_Back.Against = true, true
			elseif s_OneWay == -1 then
				s_Forward.Against, s_Back.OneWay = true, true
			end
			table.insert(s_Mesh.Neighbours[s_A], s_Forward)
			table.insert(s_Mesh.Neighbours[s_B], s_Back)
		end
	end

	local s_Attach = p_Data.attach or {}
	for l_Index = 1, #s_Attach do
		local l_Entry = s_Attach[l_Index]
		local s_Corners = {}
		local s_RawCorners = type(l_Entry[6]) == 'table' and l_Entry[6] or {}
		for l_Corner = 1, #s_RawCorners do
			s_Corners[l_Corner] = _Vec(s_RawCorners[l_Corner])
		end
		s_Mesh.Junctions[#s_Mesh.Junctions + 1] = {
			PathIndex = math.floor(l_Entry[1]),
			PointIndex = math.floor(l_Entry[2]),
			Point = math.floor(l_Entry[3]) + 1,
			Position = _Vec(l_Entry[5]),
			Corners = s_Corners,
		}
	end

	_ComputeParts(s_Mesh)
	return s_Mesh
end

---A zone: a view on the mesh with its own name and points.
---@param p_Mesh NavZone
---@param p_Data table one zone as in the mesh
---@param p_Inside table|nil its points, counted from 0
---@return NavZone
local function _ZoneOn(p_Mesh, p_Data, p_Inside)
	---@type NavZone
	local s_Zone = {
		Name = tostring(p_Data.name),
		Kind = tostring(p_Data.kind),
		Center = _Vec(p_Data.center),
		Radius = tonumber(p_Data.radius) or 30.0,
		Points = p_Mesh.Points,
		Neighbours = p_Mesh.Neighbours,
		Inside = {},
		InsideSet = {},
		Junctions = p_Mesh.Junctions,
		Part = p_Mesh.Part,
		PartSize = p_Mesh.PartSize,
		ByWaypoint = p_Mesh.ByWaypoint,
		Grid = p_Mesh.Grid,
		Mesh = p_Mesh,
	}
	for l_Index = 1, #(p_Inside or {}) do
		local s_Point = math.floor(p_Inside[l_Index]) + 1
		if p_Mesh.Points[s_Point] ~= nil then
			s_Zone.Inside[#s_Zone.Inside + 1] = s_Point
			s_Zone.InsideSet[s_Point] = true
		end
	end
	return s_Zone
end

---The points around an MCOM that lead to it without leaving its zone. The others are no way to it: the stairs behind a
---closed door next to MCOM 5 of XP4_Quake Rush, a dead end between crates at the edge of the zone of MCOM 3 of XP5_002
---(the closest point of the zone for all who came from the platform: they went in there and blocked each other on the
---way back out). Of several pieces it is the biggest one with a point about as close to the MCOM as the closest.
---@param p_Zone NavZone
---@return table<integer, boolean>|nil
local function _McomPiece(p_Zone)
	local s_Inside = {}
	for l_Index = 1, #p_Zone.Inside do
		s_Inside[p_Zone.Inside[l_Index]] = true
	end
	local s_Known = {}
	local s_Pieces = {}
	local s_Minimum = math.huge
	for l_Index = 1, #p_Zone.Inside do
		local l_Start = p_Zone.Inside[l_Index]
		if not s_Known[l_Start] and p_Zone.PartSize[p_Zone.Part[l_Start]] >= MIN_PART then
			local s_Piece = { Points = {}, Size = 0, Distance = math.huge }
			local s_Todo = { l_Start }
			s_Known[l_Start] = true
			while #s_Todo > 0 do
				local s_Current = table.remove(s_Todo)
				local s_Point = p_Zone.Points[s_Current]
				s_Piece.Points[s_Current] = true
				s_Piece.Size = s_Piece.Size + 1
				if math.abs(s_Point.Y - p_Zone.Center.y) <= MCOM_FLOOR then
					s_Piece.Distance = math.min(s_Piece.Distance,
						math.sqrt((s_Point.X - p_Zone.Center.x) ^ 2 + (s_Point.Z - p_Zone.Center.z) ^ 2))
				end
				local s_Neighbours = p_Zone.Neighbours[s_Current]
				for l_Neighbour = 1, #s_Neighbours do
					local l_Next = s_Neighbours[l_Neighbour].To
					if s_Inside[l_Next] and not s_Known[l_Next] then
						s_Known[l_Next] = true
						s_Todo[#s_Todo + 1] = l_Next
					end
				end
			end
			s_Pieces[#s_Pieces + 1] = s_Piece
			s_Minimum = math.min(s_Minimum, s_Piece.Distance)
		end
	end
	local s_Best = nil
	for l_Index = 1, #s_Pieces do
		local l_Piece = s_Pieces[l_Index]
		if l_Piece.Distance < math.huge and l_Piece.Distance <= s_Minimum + MCOM_PART_MARGIN
			and (s_Best == nil or l_Piece.Size > s_Best.Size) then
			s_Best = l_Piece
		end
	end
	return s_Best and s_Best.Points
end

---The zone of an MCOM is a circle: it also takes points of a floor far above or below that lead to the MCOM only over a
---long way round (XP4_Quake MCOM 2: an upper floor 10 m above it, 78 m over the mesh). Bots there were in the zone and
---walked around only where the mesh leads straight (_ZoneNewGoal): they stood up there and were sent to arm the MCOM from
---there. Those points are left out: the bots go on to the zone over the mesh. Unchanged if no point is on the floor of
---the MCOM.
---@param p_Zone NavZone
---@return integer points left out
local function _TrimMcomZone(p_Zone)
	local s_Points = p_Zone.Points
	local s_Center = p_Zone.Center
	local s_Costs = {}
	local s_Heap = m_Heap.New()
	local s_Piece = _McomPiece(p_Zone) or {}
	for l_Index = 1, #p_Zone.Inside do
		local l_Point = p_Zone.Inside[l_Index]
		if s_Piece[l_Point] and math.abs(s_Points[l_Point].Y - s_Center.y) <= MCOM_FLOOR then
			s_Costs[l_Point] = 0.0
			m_Heap.Push(s_Heap, 0.0, l_Point)
		end
	end
	if s_Heap.Size == 0 then
		return 0
	end
	-- The longest way a point of the zone may have.
	local s_Limit = math.max(MCOM_DETOUR_MIN, MCOM_DETOUR_FACTOR * p_Zone.Radius)
	local s_Closed = {}
	while s_Heap.Size > 0 do
		local s_Cost, s_Current = m_Heap.Pop(s_Heap)
		if not s_Closed[s_Current] then
			s_Closed[s_Current] = true
			local s_Neighbours = p_Zone.Neighbours[s_Current]
			for l_Index = 1, #s_Neighbours do
				local l_Edge = s_Neighbours[l_Index]
				local s_New = s_Cost + l_Edge.Cost
				if s_New <= s_Limit and s_New < (s_Costs[l_Edge.To] or math.huge) then
					s_Costs[l_Edge.To] = s_New
					m_Heap.Push(s_Heap, s_New, l_Edge.To)
				end
			end
		end
	end
	local s_Inside = {}
	local s_InsideSet = {}
	for l_Index = 1, #p_Zone.Inside do
		local l_Point = p_Zone.Inside[l_Index]
		local s_DeltaX = s_Points[l_Point].X - s_Center.x
		local s_DeltaZ = s_Points[l_Point].Z - s_Center.z
		local s_Allowed = math.max(MCOM_DETOUR_MIN, MCOM_DETOUR_FACTOR * math.sqrt(s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ))
		if s_Piece[l_Point] and (s_Costs[l_Point] or math.huge) <= s_Allowed then
			s_Inside[#s_Inside + 1] = l_Point
			s_InsideSet[l_Point] = true
		end
	end
	local s_Dropped = #p_Zone.Inside - #s_Inside
	p_Zone.Inside = s_Inside
	p_Zone.InsideSet = s_InsideSet
	return s_Dropped
end

---The steep slopes of the vehicle-mesh cost more upwards (CLIMB_SLOPE).
---@param p_Mesh NavZone
local function _AddClimbs(p_Mesh)
	for l_Point = 1, #p_Mesh.Points do
		local s_From = p_Mesh.Points[l_Point].Position
		local s_Neighbours = p_Mesh.Neighbours[l_Point]
		for l_Index = 1, #s_Neighbours do
			local l_Edge = s_Neighbours[l_Index]
			local s_Steepest = 0.0
			local s_Last = s_From
			for l_Corner = 1, #l_Edge.Corners + 1 do
				local s_Next = l_Edge.Corners[l_Corner] or p_Mesh.Points[l_Edge.To].Position
				local s_Length = math.sqrt((s_Next.x - s_Last.x) ^ 2 + (s_Next.z - s_Last.z) ^ 2)
				s_Steepest = math.max(s_Steepest, (s_Next.y - s_Last.y) / math.max(s_Length, 1.0))
				s_Last = s_Next
			end
			if s_Steepest > CLIMB_SLOPE then
				local s_Above = (s_Steepest - CLIMB_SLOPE) / 0.1
				l_Edge.Cost = l_Edge.Cost * (1.0 + CLIMB_FACTOR * s_Above * (1.0 + s_Above))
			end
		end
	end
end

-- A vehicle with less room than this (metres to each side) can't turn round, and needs a way on: connections that are at
-- least this far apart (radians).
local DEAD_END_ROOM = 7.0
local DEAD_END_ANGLE = math.rad(100.0)

---The points of the vehicle-mesh a vehicle doesn't get out of again: into a niche at flag F of XP5_002 they drove
---forward, and stood there until the crew gave up. A quarter of the points in the zones.
---@param p_Mesh NavZone
---@return table<integer, boolean>
local function _DeadEnds(p_Mesh)
	-- Both ways, also where only one is allowed.
	local s_Around = {}
	for l_Point = 1, #p_Mesh.Points do
		s_Around[l_Point] = s_Around[l_Point] or {}
		for l_Index = 1, #p_Mesh.Neighbours[l_Point] do
			local s_To = p_Mesh.Neighbours[l_Point][l_Index].To
			s_Around[s_To] = s_Around[s_To] or {}
			s_Around[l_Point][s_To] = true
			s_Around[s_To][l_Point] = true
		end
	end
	local s_Dead = {}
	---@param p_Point integer
	---@return boolean
	local function _IsDead(p_Point)
		local s_Here = p_Mesh.Points[p_Point]
		if s_Here.Clearance >= DEAD_END_ROOM then
			return false
		end
		local s_Angles = {}
		for l_To, _ in pairs(s_Around[p_Point]) do
			if not s_Dead[l_To] then
				s_Angles[#s_Angles + 1] = math.atan(p_Mesh.Points[l_To].Z - s_Here.Z, p_Mesh.Points[l_To].X - s_Here.X)
			end
		end
		if #s_Angles == 0 then
			return true
		end
		table.sort(s_Angles)
		local s_Gap = s_Angles[1] + 2.0 * math.pi - s_Angles[#s_Angles]
		for l_Index = 2, #s_Angles do
			s_Gap = math.max(s_Gap, s_Angles[l_Index] - s_Angles[l_Index - 1])
		end
		return 2.0 * math.pi - s_Gap < DEAD_END_ANGLE
	end
	-- From the end of a narrow way back to where it begins.
	local s_Todo = {}
	for l_Point = 1, #p_Mesh.Points do
		s_Todo[l_Point] = l_Point
	end
	while #s_Todo > 0 do
		local s_Point = table.remove(s_Todo)
		if not s_Dead[s_Point] and _IsDead(s_Point) then
			s_Dead[s_Point] = true
			for l_To, _ in pairs(s_Around[s_Point]) do
				s_Todo[#s_Todo + 1] = l_To
			end
		end
	end
	return s_Dead
end

-- The steepest climb of a route is measured over at least this many metres: a vehicle gets over a short bump.
local CLIMB_LENGTH = 10.0

---The steepest way up of a route over the vehicle-mesh (CLIMB_LENGTH).
---@param p_Zone NavZone
---@param p_Route integer[]
---@return number metres up per metre
function NavZones:SteepestClimb(p_Zone, p_Route)
	local s_Heights, s_Metres = { p_Zone.Points[p_Route[1]].Position.y }, { 0.0 }
	local s_Last = p_Zone.Points[p_Route[1]].Position
	local function _To(p_Position)
		s_Metres[#s_Metres + 1] = s_Metres[#s_Metres] + math.sqrt((p_Position.x - s_Last.x) ^ 2 + (p_Position.z - s_Last.z) ^ 2)
		s_Heights[#s_Heights + 1] = p_Position.y
		s_Last = p_Position
	end
	for l_Index = 1, #p_Route - 1 do
		local s_Neighbours = p_Zone.Neighbours[p_Route[l_Index]]
		for l_Edge = 1, #s_Neighbours do
			if s_Neighbours[l_Edge].To == p_Route[l_Index + 1] then
				for l_Corner = 1, #s_Neighbours[l_Edge].Corners do
					_To(s_Neighbours[l_Edge].Corners[l_Corner])
				end
				break
			end
		end
		_To(p_Zone.Points[p_Route[l_Index + 1]].Position)
	end
	local s_Steepest = 0.0
	local s_To = 1
	for l_From = 1, #s_Metres do
		while s_To < #s_Metres and s_Metres[s_To] - s_Metres[l_From] < CLIMB_LENGTH do
			s_To = s_To + 1
		end
		s_Steepest = math.max(s_Steepest, (s_Heights[s_To] - s_Heights[l_From])
			/ math.max(s_Metres[s_To] - s_Metres[l_From], CLIMB_LENGTH))
	end
	return s_Steepest
end

---@param p_Data table the mesh as in the table (version 2)
function NavZones:_Build(p_Data)
	self._Mesh = _ParseMesh(p_Data)
	self._Rooms = type(p_Data.rooms) == 'table' and p_Data.rooms or {}
	self._Water = tonumber(p_Data.water)
	if type(p_Data.vehicle) == 'table' then
		local s_Vehicle = _ParseMesh(p_Data.vehicle)
		if #s_Vehicle.Points > 0 then
			_AddClimbs(s_Vehicle)
			self._VehicleMesh = s_Vehicle
		end
	end

	local s_DeadEnds = self._VehicleMesh ~= nil and _DeadEnds(self._VehicleMesh) or {}
	local s_Zones = p_Data.zones or {}
	for l_Index = 1, #s_Zones do
		local l_Data = s_Zones[l_Index]
		local s_Zone = _ZoneOn(self._Mesh, l_Data, l_Data.inside)
		if s_Zone.Kind == 'mcom' then
			local s_Dropped = _TrimMcomZone(s_Zone)
			if s_Dropped > 0 then
				m_Logger:Write(s_Zone.Name .. ': ' .. s_Dropped .. ' points of another floor or a dead end left out')
			end
		end
		if self._VehicleMesh ~= nil then
			s_Zone.Vehicle = _ZoneOn(self._VehicleMesh, l_Data, l_Data.vehicleInside)
			s_Zone.Vehicle.Goals = {}
			for l_Point = 1, #s_Zone.Vehicle.Inside do
				if not s_DeadEnds[s_Zone.Vehicle.Inside[l_Point]] then
					table.insert(s_Zone.Vehicle.Goals, s_Zone.Vehicle.Inside[l_Point])
				end
			end
		end
		if self._Zones[s_Zone.Name] == nil then
			self._Zones[s_Zone.Name] = s_Zone
			self._Count = self._Count + 1
			for l_Point = 1, #s_Zone.Inside do
				local s_List = self._PointZones[s_Zone.Inside[l_Point]] or {}
				s_List[#s_List + 1] = s_Zone
				self._PointZones[s_Zone.Inside[l_Point]] = s_List
			end
		else
			m_Logger:Warning('two zones named ' .. s_Zone.Name)
		end
	end
end

---Finds the waypoints of the junctions. Junctions whose waypoint moved or is gone are dropped.
---@return integer junctions
function NavZones:_LinkJunctions()
	local s_Paths = m_NodeCollection:GetPaths()
	local s_Count = 0

	local function _Link(p_Mesh)
		-- Not onto an island of the mesh (a few points the census measured apart): no route leads on from there, the
		-- bots went back and forth between it and their path.
		local s_PartSize = p_Mesh.PartSize
		local s_Valid = {}
		for l_Index = 1, #p_Mesh.Junctions do
			local l_Junction = p_Mesh.Junctions[l_Index]
			local s_Waypoints = s_Paths[l_Junction.PathIndex]
			local s_Waypoint = s_Waypoints and s_Waypoints[l_Junction.PointIndex]
			if s_Waypoint ~= nil and p_Mesh.Points[l_Junction.Point] ~= nil
				and (s_PartSize[p_Mesh.Part[l_Junction.Point]] or 0) >= MIN_PART
				and s_Waypoint.Position:Distance(l_Junction.Position) <= JUNCTION_TOLERANCE then
				l_Junction.Waypoint = s_Waypoint
				s_Valid[#s_Valid + 1] = l_Junction
				p_Mesh.ByWaypoint[s_Waypoint.ID] = l_Junction
				s_Count = s_Count + 1
			end
		end
		-- In place: the zones share the list.
		for l_Index = #p_Mesh.Junctions, 1, -1 do
			p_Mesh.Junctions[l_Index] = nil
		end
		for l_Index = 1, #s_Valid do
			p_Mesh.Junctions[l_Index] = s_Valid[l_Index]
		end
	end

	if self._Mesh ~= nil then
		_Link(self._Mesh)
	end
	if self._VehicleMesh ~= nil then
		_Link(self._VehicleMesh)
	end
	self._Version = self._Version + 1
	return s_Count
end

-- =============================================
-- Queries
-- =============================================

---@param p_Name string the objective
---@return NavZone|nil
function NavZones:GetZone(p_Name)
	return self._Zones[p_Name]
end

---@return integer changes whenever the networks or their junctions change
function NavZones:GetVersion()
	return self._Version
end

---@return integer counts up when the mesh changes or a connection is removed (BlockEdge)
function NavZones:GetTopology()
	return self._Topology
end

---@return integer counts up when a connection was given up (BlockEdge)
function NavZones:GetPenalties()
	return self._Penalties
end

---Whether the point is in the core of the mesh: from there bots get to all other points of the core and back.
---@param p_Point integer
---@return boolean
function NavZones:IsCore(p_Point)
	return self._Mesh ~= nil and _GetCore(self._Mesh)[p_Point] == true
end

---Whether both points are in the same part of the mesh: connected, at least in one direction.
---@param p_A integer
---@param p_B integer
---@return boolean
function NavZones:SamePart(p_A, p_B)
	return self._Mesh ~= nil and self._Mesh.Part[p_A] ~= nil and self._Mesh.Part[p_A] == self._Mesh.Part[p_B]
end

-- Water deeper than this: the soldier swims (report.py SWIM_DEPTH). One that swims is 1.45 m below the surface.
local SWIM_DEPTH = 1.3

---Whether a soldier at the position swims (the ground there, or where somebody swam along).
---@param p_Position Vec3
---@return boolean
function NavZones:IsDeep(p_Position)
	return self._Water ~= nil and p_Position.y < self._Water - SWIM_DEPTH
end

---The mesh (a zone without name and points of its own). nil without mesh.
---@return NavZone|nil
function NavZones:GetMesh()
	return self._Mesh
end

---The zones the point of the mesh is in (zones overlap).
---@param p_Point integer|nil
---@return NavZone[]
function NavZones:ZonesOf(p_Point)
	return p_Point and self._PointZones[p_Point] or {}
end

---The zone to walk around in at the point: the one of the objective if the point is in it, else the first zone of the
---point (not a hub: only where paths meet, nothing to walk around in), else the mesh.
---@param p_Point integer
---@param p_Objective string|nil
---@return NavZone|nil
function NavZones:ZoneAtPoint(p_Point, p_Objective)
	local s_Zones = self:ZonesOf(p_Point)
	for l_Index = 1, #s_Zones do
		if s_Zones[l_Index].Name == p_Objective then
			return s_Zones[l_Index]
		end
	end
	for l_Index = 1, #s_Zones do
		if s_Zones[l_Index].Kind ~= 'hub' then
			return s_Zones[l_Index]
		end
	end
	return self._Mesh
end

---The junction of the mesh at the waypoint, with the zone it leads into.
---@param p_Waypoint Waypoint
---@return { Zone: NavZone, Junction: NavZoneJunction }|nil
function NavZones:GetJunction(p_Waypoint)
	if self._Mesh == nil or p_Waypoint == nil or p_Waypoint.ID == nil then
		return nil
	end
	local s_Junction = self._Mesh.ByWaypoint[p_Waypoint.ID]
	if s_Junction == nil then
		return nil
	end
	return { Zone = self:ZoneAtPoint(s_Junction.Point, nil), Junction = s_Junction }
end

---The junction of the mesh (of this zone) at the waypoint.
---@param p_Zone NavZone
---@param p_Waypoint Waypoint
---@return NavZoneJunction|nil
function NavZones:GetJunctionIn(p_Zone, p_Waypoint)
	if p_Zone.ByWaypoint == nil or p_Waypoint == nil or p_Waypoint.ID == nil then
		return nil
	end
	return p_Zone.ByWaypoint[p_Waypoint.ID]
end

---@return boolean
function NavZones:HasVehicleMesh()
	return self._VehicleMesh ~= nil
end

---The vehicle-network of the zone a land vehicle stands in (a capture point, a base: where vehicles spawn), and its
---point closest to p_Position up to p_Range (horizontal metres) away. The zone of p_Objective first. nil if none.
---@param p_Position Vec3
---@param p_Range number
---@param p_Objective string|nil
---@return NavZone|nil the vehicle-view of the zone
---@return integer|nil
function NavZones:VehicleZoneAt(p_Position, p_Range, p_Objective)
	if self._VehicleMesh == nil then
		return nil, nil
	end
	local s_Point = self:Closest(self._VehicleMesh, p_Position, nil, p_Range)
	if s_Point == nil then
		return nil, nil
	end
	local s_Found = nil
	-- Else the zone closest to it whose network the point is on (a vehicle spawn at the edge of a capture point, the
	-- point not in its area: MP_018 A).
	local s_Near = nil
	local s_NearDistance = math.huge
	local s_Part = self._VehicleMesh.Part[s_Point]
	for _, l_Zone in pairs(self._Zones) do
		if l_Zone.Vehicle ~= nil and l_Zone.Vehicle.InsideSet[s_Point] then
			if l_Zone.Name == p_Objective then
				return l_Zone.Vehicle, s_Point
			end
			s_Found = s_Found or l_Zone.Vehicle
		elseif l_Zone.Vehicle ~= nil and #l_Zone.Vehicle.Inside > 0
			and self._VehicleMesh.Part[l_Zone.Vehicle.Inside[1]] == s_Part then
			local s_Distance = l_Zone.Center:Distance(p_Position)
			if s_Distance < s_NearDistance then
				s_Near = l_Zone.Vehicle
				s_NearDistance = s_Distance
			end
		end
	end
	s_Found = s_Found or s_Near
	if s_Found == nil then
		return nil, nil
	end
	return s_Found, s_Point
end

---The points of the zone's mesh up to about p_Range metres around the position (horizontally; the cells of the grid,
---some are farther away): the searches near a position don't go over all points.
---@param p_Zone NavZone
---@param p_Position Vec3
---@param p_Range number
---@return integer[]
function NavZones:PointsAround(p_Zone, p_Position, p_Range)
	return _PointsAround(p_Zone.Grid, p_Position, p_Range)
end

---Whether the mesh (a part of it with MIN_PART points at least) has a point up to p_Range metres around the position
---(horizontally), from p_Below metres below it up to its floor, that p_Accept is true for.
---@param p_Position Vec3
---@param p_Range number
---@param p_Below number
---@param p_Accept fun(p_Point: integer): boolean
---@return boolean
function NavZones:HasPointBelow(p_Position, p_Range, p_Below, p_Accept)
	local s_Mesh = self._Mesh
	if s_Mesh == nil then
		return false
	end
	local s_X, s_Y, s_Z = p_Position.x, p_Position.y, p_Position.z
	local s_Around = _PointsAround(s_Mesh.Grid, p_Position, p_Range)
	for l_Entry = 1, #s_Around do
		local l_Index = s_Around[l_Entry]
		local s_Point = s_Mesh.Points[l_Index]
		local s_DeltaX = s_Point.X - s_X
		local s_DeltaZ = s_Point.Z - s_Z
		if s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ <= p_Range * p_Range
			and s_Point.Y <= s_Y + FLOOR_HEIGHT and s_Point.Y >= s_Y - p_Below
			and (s_Mesh.PartSize[s_Mesh.Part[l_Index]] or 0) >= MIN_PART and p_Accept(l_Index) then
			return true
		end
	end
	return false
end

---@return table<string, NavZone>
function NavZones:GetZones()
	return self._Zones
end

---Scores the points p_Indices (nil: all points of the zone) for Closest, returns the best so far.
---@return integer|nil, boolean, number
local function _ScanClosest(p_Zone, p_Indices, p_Position, p_Avoid, p_RangeSq, p_Best, p_BestOtherFloor, p_BestDistance)
	local s_Points = p_Zone.Points
	local s_Part = p_Zone.Part
	local s_PartSize = p_Zone.PartSize
	local s_X, s_Y, s_Z = p_Position.x, p_Position.y, p_Position.z
	for l_Entry = 1, p_Indices ~= nil and #p_Indices or #s_Points do
		local l_Index = p_Indices ~= nil and p_Indices[l_Entry] or l_Entry
		if l_Index ~= p_Avoid and (s_PartSize[s_Part[l_Index]] or 0) >= MIN_PART then
			local s_Point = s_Points[l_Index]
			local s_DeltaX = s_Point.X - s_X
			local s_DeltaY = s_Point.Y - s_Y
			local s_DeltaZ = s_Point.Z - s_Z
			local s_Horizontal = s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ
			if p_RangeSq == nil or s_Horizontal <= p_RangeSq then
				local s_Distance = s_Horizontal + 4 * s_DeltaY * s_DeltaY
				local s_OtherFloor = math.abs(s_DeltaY) > FLOOR_HEIGHT
				if (p_BestOtherFloor and not s_OtherFloor) or (s_OtherFloor == p_BestOtherFloor and s_Distance < p_BestDistance) then
					p_BestDistance = s_Distance
					p_BestOtherFloor = s_OtherFloor
					p_Best = l_Index
				end
			end
		end
	end
	return p_Best, p_BestOtherFloor, p_BestDistance
end

---The point of the network closest to the position. Points on the same floor (FLOOR_HEIGHT) come first: a soldier
---can't reach the point above it. Not on an island of the mesh (fewer than MIN_PART points, e.g. a point behind a wall
---the checks of the game cut off): the bot can't get there, no route leads on from there.
---Searches the grid ring by ring outwards (the same result as all points, the zones share the whole mesh).
---@param p_Zone NavZone
---@param p_Position Vec3
---@param p_Avoid? integer a point not to take (a dead end the bot got stuck at)
---@param p_Range? number only points up to this many metres away horizontally (nil: any)
---@return integer|nil point, number distance
function NavZones:Closest(p_Zone, p_Position, p_Avoid, p_Range)
	local s_Best = nil
	local s_BestOtherFloor = true
	local s_BestDistance = math.huge
	local s_Grid = p_Zone.Grid
	local s_RangeSq = p_Range ~= nil and p_Range * p_Range or nil
	local s_CellX = math.floor(p_Position.x / GRID_CELL)
	local s_CellZ = math.floor(p_Position.z / GRID_CELL)
	-- Beyond this ring there are no cells with points.
	local s_Extent = math.max(s_CellX - s_Grid.MinX, s_Grid.MaxX - s_CellX, s_CellZ - s_Grid.MinZ, s_Grid.MaxZ - s_CellZ)
	local s_MaxRings = p_Range ~= nil and math.ceil(p_Range / GRID_CELL) or GRID_MAX_RINGS
	local s_Cells = s_Grid.Cells
	for l_Ring = 0, math.min(s_MaxRings, s_Extent) do
		for l_X = -l_Ring, l_Ring do
			-- The rows at the top and bottom of the ring whole, of the others only both ends.
			local s_Step = (l_X == -l_Ring or l_X == l_Ring) and 1 or math.max(2 * l_Ring, 1)
			for l_Z = -l_Ring, l_Ring, s_Step do
				local s_Cell = s_Cells[_CellKey(s_CellX + l_X, s_CellZ + l_Z)]
				if s_Cell ~= nil then
					s_Best, s_BestOtherFloor, s_BestDistance = _ScanClosest(p_Zone, s_Cell, p_Position, p_Avoid, s_RangeSq,
						s_Best, s_BestOtherFloor, s_BestDistance)
				end
			end
		end
		-- The points of the next rings are at least this far away horizontally (and the height only adds).
		if s_Best ~= nil and not s_BestOtherFloor and s_BestDistance <= (l_Ring * GRID_CELL) ^ 2 then
			return s_Best, math.sqrt(s_BestDistance)
		end
	end
	-- Nothing at all close by: all points. Not for a point on the same floor far away while one on another floor is close
	-- (MP_017: bots out of a boat in the water at the beach, the mesh 3 m higher 14 m away; they were sent to a point at
	-- the height of the water 500 m away and stood there).
	if p_Range == nil and s_Extent > s_MaxRings and s_Best == nil then
		s_Best, s_BestOtherFloor, s_BestDistance = _ScanClosest(p_Zone, nil, p_Position, p_Avoid, nil, nil, true, math.huge)
	end
	return s_Best, math.sqrt(s_BestDistance)
end

-- A spawn of the game can lie outside of the mesh (the alternate spawns of a capture point, 70 m from the flag): the
-- closest points may be behind a wall. ZoneAtVisible casts rays to the closest ones, at most this many, at these heights.
local VISIBLE_CANDIDATES = 8
local VISIBLE_HEIGHTS = { 0.5, 1.2 }
local VISIBLE_SIDE = 0.38         -- Metres beside the middle: what a soldier needs.

---Whether nothing stands between two positions on the ground (rays at knee and chest height).
---@param p_From Vec3
---@param p_To Vec3
---@param p_Wide boolean|nil as wide as a soldier
---@return boolean
local function _IsWayClear(p_From, p_To, p_Wide)
	local s_Flags = RayCastFlags.DontCheckCharacter | RayCastFlags.DontCheckRagdoll | RayCastFlags.DontCheckWater
	---@cast s_Flags RayCastFlags
	---@type MaterialFlags|integer
	local s_NoMaterialFlags = 0
	local s_X, s_Z = p_To.x - p_From.x, p_To.z - p_From.z
	local s_Length = math.sqrt(s_X * s_X + s_Z * s_Z)
	local s_Side = p_Wide and s_Length > 0.5 and VISIBLE_SIDE / s_Length or 0.0
	for _, l_Height in ipairs(VISIBLE_HEIGHTS) do
		for l_Side = -1, 1 do
			if l_Side == 0 or s_Side > 0.0 then
				local s_Offset = Vec3(-s_Z * s_Side * l_Side, l_Height, s_X * s_Side * l_Side)
				if RaycastManager:CollisionRaycast(p_From + s_Offset, p_To + s_Offset, 1, s_NoMaterialFlags, s_Flags)[1] ~= nil then
					return false
				end
			end
		end
	end
	return true
end

---The first point of the candidates with a free way to it, as wide as a soldier (through a door the ray in the middle
---fits and the bot ran against the pane beside it: XP2_Skybar), else with only the middle free.
---@param p_Position Vec3
---@param p_Points NavZonePoint[]
---@param p_Candidates integer[][] sorted
---@return integer|nil
local function _FirstClear(p_Position, p_Points, p_Candidates)
	local s_Middle = nil
	for l_Index = 1, math.min(VISIBLE_CANDIDATES, #p_Candidates) do
		local l_Point = p_Candidates[l_Index][1]
		if _IsWayClear(p_Position, p_Points[l_Point].Position) then
			if _IsWayClear(p_Position, p_Points[l_Point].Position, true) then
				return l_Point
			end
			s_Middle = s_Middle or l_Point
		end
	end
	return s_Middle
end

---@param p_From Vec3
---@param p_To Vec3
---@return boolean
function NavZones:IsWayClear(p_From, p_To)
	return _IsWayClear(p_From, p_To)
end

-- Back onto the mesh after a fight: another point than the closest one only this close (metres).
local FREE_RANGE = 12.0

---The closest point of the zone the soldier can walk to straight (NavZones:Closest takes one behind a wall as well: a
---third of the bots that got stuck on Conquest were on their way back to such a point). The closest one if there is
---none within FREE_RANGE.
---@param p_Zone NavZone
---@param p_Position Vec3
---@param p_Avoid integer|nil
---@return integer|nil
function NavZones:ClosestFree(p_Zone, p_Position, p_Avoid)
	local s_Closest = self:Closest(p_Zone, p_Position, p_Avoid)
	if s_Closest == nil or not Registry.BOT.ZONE_BACK_ON_WAY then
		return s_Closest
	end
	local s_Points = p_Zone.Points
	if _IsWayClear(p_Position, s_Points[s_Closest].Position, true) then
		return s_Closest
	end
	local s_X, s_Y, s_Z = p_Position.x, p_Position.y, p_Position.z
	local s_Candidates = {}
	local s_Around = _PointsAround(p_Zone.Grid, p_Position, FREE_RANGE)
	for l_Entry = 1, #s_Around do
		local l_Index = s_Around[l_Entry]
		local s_Point = s_Points[l_Index]
		local s_DeltaX, s_DeltaZ = s_Point.X - s_X, s_Point.Z - s_Z
		local s_Distance = s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ
		if l_Index ~= p_Avoid and s_Distance <= FREE_RANGE * FREE_RANGE
			and math.abs(s_Point.Y - s_Y) <= FLOOR_HEIGHT and #(p_Zone.Neighbours[l_Index] or {}) > 0 then
			s_Candidates[#s_Candidates + 1] = { l_Index, s_Distance }
		end
	end
	table.sort(s_Candidates, function(p_A, p_B) return p_A[2] < p_B[2] end)
	return _FirstClear(p_Position, s_Points, s_Candidates) or s_Closest
end

---The mesh at the position: a point within p_Range on the same floor the soldier can walk to straight (no wall between,
---rays at knee and chest height), and the zone there (ZoneAtPoint). Used for bots that spawn at the spawn-points of the
---game. nil, nil if there is no such point; the closest point on the floor then as third value.
---@param p_Position Vec3
---@param p_Range number
---@param p_Objective string|nil
---@return NavZone|nil, integer|nil, integer|nil
function NavZones:ZoneAtVisible(p_Position, p_Range, p_Objective)
	if self._Mesh == nil then
		return nil, nil, nil
	end
	local s_Points = self._Mesh.Points
	local s_Part = self._Mesh.Part
	local s_PartSize = self._Mesh.PartSize
	local s_Candidates = {}
	local s_X, s_Y, s_Z = p_Position.x, p_Position.y, p_Position.z
	local s_Around = _PointsAround(self._Mesh.Grid, p_Position, p_Range)
	for l_Entry = 1, #s_Around do
		local l_Index = s_Around[l_Entry]
		local s_Point = s_Points[l_Index]
		local s_DeltaX = s_Point.X - s_X
		local s_DeltaZ = s_Point.Z - s_Z
		local s_Distance = s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ
		-- Not on an island of the mesh (a nook next to a spawn the checks cut off): no way leads on from there.
		if s_Distance <= p_Range * p_Range and math.abs(s_Point.Y - s_Y) <= FLOOR_HEIGHT
			and (s_PartSize[s_Part[l_Index]] or 0) >= MIN_PART then
			s_Candidates[#s_Candidates + 1] = { l_Index, s_Distance }
		end
	end
	if #s_Candidates == 0 then
		return nil, nil, nil
	end
	table.sort(s_Candidates, function(p_A, p_B) return p_A[2] < p_B[2] end)
	local s_Clear = _FirstClear(p_Position, s_Points, s_Candidates)
	if s_Clear ~= nil then
		return self:ZoneAtPoint(s_Clear, p_Objective), s_Clear, s_Candidates[1][1]
	end
	return nil, nil, s_Candidates[1][1]
end

---Whether every connection of the point was given up already (a dead end for the bot standing there).
---@param p_Zone NavZone
---@param p_Point integer
---@return boolean
function NavZones:IsBlockedIn(p_Zone, p_Point)
	local s_Neighbours = p_Zone.Neighbours[p_Point] or {}
	for l_Index = 1, #s_Neighbours do
		if s_Neighbours[l_Index].Penalty == nil and not s_Neighbours[l_Index].Against then
			return false
		end
	end
	return true
end

---Whether the two points stay connected without the connection between them (it isn't the only way between two parts
---of the mesh).
---@param p_Mesh NavZone
---@param p_A integer
---@param p_B integer
---@return boolean
local function _ConnectedWithout(p_Mesh, p_A, p_B)
	local s_Seen = { [p_A] = true }
	local s_Stack = { p_A }
	while #s_Stack > 0 do
		local s_Current = table.remove(s_Stack)
		local s_Neighbours = p_Mesh.Neighbours[s_Current]
		for l_Index = 1, #s_Neighbours do
			local l_Edge = s_Neighbours[l_Index]
			local s_Next = l_Edge.To
			if not l_Edge.Removed and not s_Seen[s_Next] and not (s_Current == p_A and s_Next == p_B) then
				if s_Next == p_B then
					return true
				end
				s_Seen[s_Next] = true
				s_Stack[#s_Stack + 1] = s_Next
			end
		end
	end
	return false
end

---How many points can be reached from p_Start without the connection p_A - p_B, counted up to p_Limit.
---@param p_Mesh NavZone
---@param p_Start integer
---@param p_A integer
---@param p_B integer
---@param p_Limit integer
---@return integer
local function _SizeWithout(p_Mesh, p_Start, p_A, p_B, p_Limit)
	local s_Seen = { [p_Start] = true }
	local s_Count = 1
	local s_Stack = { p_Start }
	while #s_Stack > 0 and s_Count < p_Limit do
		local s_Current = table.remove(s_Stack)
		local s_Neighbours = p_Mesh.Neighbours[s_Current]
		for l_Index = 1, #s_Neighbours do
			local l_Edge = s_Neighbours[l_Index]
			local s_Next = l_Edge.To
			if not l_Edge.Removed and not s_Seen[s_Next] and not (s_Current == p_A and s_Next == p_B)
				and not (s_Current == p_B and s_Next == p_A) then
				s_Seen[s_Next] = true
				s_Count = s_Count + 1
				s_Stack[#s_Stack + 1] = s_Next
			end
		end
	end
	return s_Count
end

---A bot got stuck between the two points: all bots avoid the connection from now on (until the level ends).
---@param p_Zone NavZone
---@param p_A integer
---@param p_B integer
function NavZones:BlockEdge(p_Zone, p_A, p_B)
	local s_Remove = nil
	for _, l_Pair in ipairs({ { p_A, p_B }, { p_B, p_A } }) do
		local s_Neighbours = p_Zone.Neighbours[l_Pair[1]] or {}
		for l_Index = 1, #s_Neighbours do
			local l_Edge = s_Neighbours[l_Index]
			if l_Edge.To == l_Pair[2] then
				l_Edge.Penalty = (l_Edge.Penalty or 0.0) + BLOCKED_PENALTY
				-- Given up too often: no way at all, also not for goals and exits behind it (the parts change). Not
				-- the only way between two parts of the mesh: bots crowding on stairs get stuck as well, and without
				-- it no route would lead on (it stays expensive). Unless it only cuts off a few points (MIN_PART, no
				-- junctions there either): a junction on a ramp the mesh reaches over its side, the bots fell off
				-- and tried again for minutes.
				if not l_Edge.Removed and l_Edge.Penalty >= BLOCKED_PENALTY * REMOVE_AFTER then
					if s_Remove == nil then
						local s_Mesh = p_Zone.Mesh
						s_Remove = _ConnectedWithout(s_Mesh, p_A, p_B)
							or _SizeWithout(s_Mesh, p_A, p_A, p_B, MIN_PART) < MIN_PART
							or _SizeWithout(s_Mesh, p_B, p_A, p_B, MIN_PART) < MIN_PART
					end
					l_Edge.Removed = s_Remove
				end
			end
		end
	end
	self._Penalties = self._Penalties + 1
	local s_Removed = s_Remove == true
	if s_Removed then
		self._Topology = self._Topology + 1
		_ComputeParts(p_Zone.Mesh)
		m_Logger:Write('zone ' .. p_Zone.Name .. ': connection ' .. p_A .. '-' .. p_B .. ' removed')
	end
end

---Whether the connection was given up REMOVE_AFTER times but kept: it is the only way between two parts of the mesh
---(BlockEdge). A bot stuck there again is put across it (Bot:_ZoneGiveUpConnection).
---@param p_Zone NavZone
---@param p_A integer
---@param p_B integer
---@return boolean
function NavZones:IsKeptBlocked(p_Zone, p_A, p_B)
	local s_Neighbours = p_Zone.Neighbours[p_A] or {}
	for l_Index = 1, #s_Neighbours do
		local l_Edge = s_Neighbours[l_Index]
		if l_Edge.To == p_B then
			return not l_Edge.Removed and (l_Edge.Penalty or 0.0) >= BLOCKED_PENALTY * REMOVE_AFTER
		end
	end
	return false
end

-- A second death in a damage area this close to an earlier one: a hazard on the mesh (the rails in a metro), not the
-- border of the combat area (those deaths are spread out). The points this close to it are left out until the level ends.
local HAZARD_DEATHS_RANGE = 3.0
local HAZARD_POINT_RANGE = 2.5

---A player died in a damage area (weapon "DamageArea"): at the second death at the same place the mesh there is left
---out (its connections are removed): the census sees the ground, not that it kills.
---@param p_Position Vec3
function NavZones:OnDamageAreaDeath(p_Position)
	local s_Mesh = self._Mesh
	if s_Mesh == nil or p_Position == nil then
		return
	end
	local s_Repeated = false
	for l_Index = 1, #self._HazardDeaths do
		if self._HazardDeaths[l_Index]:Distance(p_Position) <= HAZARD_DEATHS_RANGE then
			s_Repeated = true
			break
		end
	end
	self._HazardDeaths[#self._HazardDeaths + 1] = p_Position:Clone()
	if not s_Repeated then
		return
	end
	local s_Removed = 0
	for l_Point = 1, #s_Mesh.Points do
		local s_Position = s_Mesh.Points[l_Point].Position
		local s_DeltaX = s_Position.x - p_Position.x
		local s_DeltaZ = s_Position.z - p_Position.z
		if s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ <= HAZARD_POINT_RANGE * HAZARD_POINT_RANGE
			and math.abs(s_Position.y - p_Position.y) <= FLOOR_HEIGHT then
			for _, l_Edge in ipairs(s_Mesh.Neighbours[l_Point]) do
				if not l_Edge.Removed then
					l_Edge.Removed = true
					s_Removed = s_Removed + 1
					for _, l_Back in ipairs(s_Mesh.Neighbours[l_Edge.To]) do
						if l_Back.To == l_Point then
							l_Back.Removed = true
						end
					end
				end
			end
		end
	end
	if s_Removed > 0 then
		self._Topology = self._Topology + 1
		_ComputeParts(s_Mesh)
		m_Logger:Write('hazard at ' .. tostring(p_Position) .. ': ' .. s_Removed .. ' connections removed')
	end
end

---A bot put onto the point (Bot:_ZoneForceAcross, TeleportToMesh) died there right after, without a killer: the soldier
---doesn't fit there, the game kills it (XP2_Factory Domination: 22 deaths at one point in 600 s). Nobody is put there
---again until the level ends; walking over it is fine.
---@param p_Point integer
function NavZones:MarkDeadly(p_Point)
	if not self._DeadlyPoints[p_Point] then
		self._DeadlyPoints[p_Point] = true
		m_Logger:Write('point ' .. p_Point .. ': bots put there die, nobody is put there again')
	end
end

---@param p_Point integer|nil
---@return boolean
function NavZones:IsDeadly(p_Point)
	return p_Point ~= nil and self._DeadlyPoints[p_Point] == true
end

-- Where soldiers of a team were killed lately the ways cost the team more (GetDanger): it takes the other staircase, the
-- other street, also a longer one (Subway MCOM 8: all attackers came down over one landing, 150 per round died there,
-- the ways round over paths 34-36 were 3-30 % longer and nobody took them). Each kill adds DANGER_PER_DEATH metres to
-- the points up to DANGER_RANGE around it on its floor (DANGER_FLOOR up or down: stairs), at most DANGER_MAX per point.
-- Half of it is gone after DANGER_HALF_LIFE seconds (in steps of DANGER_DECAY_STEP), below DANGER_MIN it is dropped.
local DANGER_RANGE = 6.0
local DANGER_FLOOR = 2.5
local DANGER_PER_DEATH = 15.0
local DANGER_MAX = 50.0
local DANGER_HALF_LIFE = 60.0
local DANGER_DECAY_STEP = 5.0
local DANGER_MIN = 2.0

---A soldier of the team was killed there by the enemy (on foot): the ways there cost the team more for a while.
---@param p_Team TeamId|integer
---@param p_Position Vec3
function NavZones:OnKilled(p_Team, p_Position)
	local s_Mesh = self._Mesh
	if s_Mesh == nil or p_Position == nil then
		return
	end
	self:_DecayDanger()
	local s_Danger = self._Danger[p_Team]
	if s_Danger == nil then
		s_Danger = {}
		self._Danger[p_Team] = s_Danger
	end
	local s_Around = _PointsAround(s_Mesh.Grid, p_Position, DANGER_RANGE)
	for l_Index = 1, #s_Around do
		local l_Point = s_Around[l_Index]
		local s_Position = s_Mesh.Points[l_Point].Position
		local s_DeltaX = s_Position.x - p_Position.x
		local s_DeltaZ = s_Position.z - p_Position.z
		if s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ <= DANGER_RANGE * DANGER_RANGE
			and math.abs(s_Position.y - p_Position.y) <= DANGER_FLOOR then
			s_Danger[l_Point] = math.min((s_Danger[l_Point] or 0.0) + DANGER_PER_DEATH, DANGER_MAX)
		end
	end
	self._DangerVersion = self._DangerVersion + 1
end

---The metres the ways over each point cost the team more: its soldiers were killed there lately (OnKilled). nil: none.
---@param p_Team TeamId|integer|nil
---@return table<integer, number>|nil
function NavZones:GetDanger(p_Team)
	self:_DecayDanger()
	local s_Danger = p_Team ~= nil and self._Danger[p_Team] or nil
	if s_Danger == nil or next(s_Danger) == nil then
		return nil
	end
	return s_Danger
end

---@return integer
function NavZones:GetDangerVersion()
	return self._DangerVersion
end

---Lets the danger fade (DANGER_HALF_LIFE).
function NavZones:_DecayDanger()
	local s_Now = SharedUtils:GetTime()
	if self._DangerTime == nil or s_Now < self._DangerTime then
		self._DangerTime = s_Now
		return
	end
	local s_Elapsed = s_Now - self._DangerTime
	if s_Elapsed < DANGER_DECAY_STEP then
		return
	end
	self._DangerTime = s_Now
	local s_Factor = 0.5 ^ (s_Elapsed / DANGER_HALF_LIFE)
	local s_Changed = false
	for _, l_Danger in pairs(self._Danger) do
		for l_Point, l_Metres in pairs(l_Danger) do
			local s_Metres = l_Metres * s_Factor
			l_Danger[l_Point] = s_Metres >= DANGER_MIN and s_Metres or nil
			s_Changed = true
		end
	end
	if s_Changed then
		self._DangerVersion = self._DangerVersion + 1
	end
end

-- Metres of the regions a bot avoids more or less (NavZones:Route with a seed).
local SPREAD_REGION = 30.0

---How much longer the ways in the region of the position seem to the bot (Registry.BOT.NAV_ROUTE_SPREAD): the bots
---take different streets and corridors, not all the shortest one. The same for a life of the bot (p_Seed).
---@param p_Seed number
---@param p_X number
---@param p_Z number
---@return number factor 1 .. 1 + NAV_ROUTE_SPREAD
local function _RegionSpread(p_Seed, p_X, p_Z)
	local s_Hash = math.sin(p_Seed * 12.9898 + math.floor(p_X / SPREAD_REGION) * 78.233
		+ math.floor(p_Z / SPREAD_REGION) * 37.719) * 43758.5453
	return 1.0 + Registry.BOT.NAV_ROUTE_SPREAD * (s_Hash - math.floor(s_Hash))
end

-- Trails (Registry.BOT.NAV_TRAIL): a point a mate goes over makes the ways of the others there longer, for this many
-- seconds (less and less), for this many mates at most: they come next to each other, not in the tracks of the first.
local TRAIL_TIME = 25.0
-- Steps of a search in the background between two pauses (m_InPieces).
local SEARCH_PIECE = 50
local TRAIL_MATES = 2

---@class NavTrail
---@field Time number seconds, of the last mate
---@field Seed number of that mate
---@field Mates number

---A bot goes this way now.
---@param p_Zone NavZone
---@param p_Route integer[]
---@param p_Team integer
---@param p_Seed number the bot's
function NavZones:MarkTrail(p_Zone, p_Route, p_Team, p_Seed)
	if Registry.BOT.NAV_TRAIL <= 0.0 or p_Zone.Mesh ~= self._Mesh then
		return
	end
	local s_Trail = self._Trails[p_Team]
	if s_Trail == nil then
		s_Trail = {}
		self._Trails[p_Team] = s_Trail
	end
	local s_Now = SharedUtils:GetTime()
	for l_Index = 2, #p_Route - 1 do
		local s_Entry = s_Trail[p_Route[l_Index]]
		if s_Entry == nil then
			s_Trail[p_Route[l_Index]] = { Time = s_Now, Seed = p_Seed, Mates = 1.0 }
		else
			if s_Entry.Seed ~= p_Seed then
				local s_Left = math.max(0.0, 1.0 - (s_Now - s_Entry.Time) / TRAIL_TIME)
				s_Entry.Mates = math.min(TRAIL_MATES, s_Entry.Mates * s_Left + 1.0)
				s_Entry.Seed = p_Seed
			end
			s_Entry.Time = s_Now
		end
	end
end

---@param p_Team integer
---@return table<integer, NavTrail>|nil the points mates went over (MarkTrail)
function NavZones:GetTrail(p_Team)
	return Registry.BOT.NAV_TRAIL > 0.0 and self._Trails[p_Team] or nil
end

-- How much longer than the straight line a way over the mesh is at least taken to be (NavZones:Route of a bot).
local ROUTE_ESTIMATE = 0.25
-- The same for a goal far away, more and more from the first to the second distance (metres).
local ROUTE_ESTIMATE_FAR = 0.35
local ROUTE_FAR = { 200.0, 600.0 }

-- Landmarks: points at the rim of the mesh, the metres from them to all points are measured once in the background, MARK_PIECE
-- steps per frame. Their difference between two points is at least the way from one to the other: round a building or a lake
-- a better estimate than the straight line (_Marks). A way of 900 m took up to 110 ms at once before. Each search uses the
-- MARKS_USED best ones.
local MARKS = 8
local MARKS_USED = 3
local MARK_PIECE = 300

---Measures the landmarks (in a coroutine).
---@param p_Mesh NavZone
local function _MeasureMarks(p_Mesh)
	local s_Largest = 0
	local s_Mark = nil
	for l_Point = 1, #p_Mesh.Points do
		local s_Size = p_Mesh.PartSize[p_Mesh.Part[l_Point]] or 0
		if s_Size > s_Largest then
			s_Largest = s_Size
			s_Mark = l_Point
		end
	end
	---point -> metres to the closest landmark
	local s_Closest = {}
	local s_Marks = {}
	local s_Steps = 0
	-- The first search only finds the point farthest away.
	for l_Mark = 0, s_Mark ~= nil and MARKS or -1 do
		local s_Cost = { [s_Mark] = 0.0 }
		local s_Heap = m_Heap.New()
		m_Heap.Push(s_Heap, 0.0, s_Mark)
		local s_Next, s_Farthest = s_Mark, 0.0
		while s_Heap.Size > 0 do
			s_Steps = s_Steps + 1
			if s_Steps % MARK_PIECE == 0 then
				coroutine.yield()
			end
			local s_Distance, s_Current = m_Heap.Pop(s_Heap)
			if s_Distance <= s_Cost[s_Current] then
				local s_Rim = math.min(s_Closest[s_Current] or math.huge, s_Distance)
				if l_Mark > 0 then
					s_Closest[s_Current] = s_Rim
				end
				if s_Rim > s_Farthest then
					s_Next, s_Farthest = s_Current, s_Rim
				end
				local s_Neighbours = p_Mesh.Neighbours[s_Current]
				-- Also the removed connections and against the ones of one way: never more than the way really is.
				for l_Index = 1, #s_Neighbours do
					local s_To = s_Neighbours[l_Index].To
					local s_There = s_Distance + s_Neighbours[l_Index].Cost
					if s_There < (s_Cost[s_To] or math.huge) then
						s_Cost[s_To] = s_There
						m_Heap.Push(s_Heap, s_There, s_To)
					end
				end
			end
		end
		if l_Mark > 0 then
			-- As an array, a quarter of the memory.
			local s_Metres = {}
			for l_Point = 1, #p_Mesh.Points do
				s_Metres[l_Point] = s_Cost[l_Point] or false
			end
			s_Marks[l_Mark] = s_Metres
		end
		s_Mark = s_Next
	end
	p_Mesh.Marks = s_Marks
end

---What the searches need to know about the mesh of the soldiers: the ground of the paths while the level loads, not when
---the first bots spawn (80 ms), the landmarks one piece per frame until they are measured.
function NavZones:OnEngineUpdate()
	local s_Mesh = self._Mesh
	if s_Mesh == nil then
		return
	end
	if s_Mesh.PathGroundVersion ~= self._Version then
		self:_PathGround(s_Mesh)
	end
	if s_Mesh.Marks ~= nil then
		return
	end
	if self._MarkMesh ~= s_Mesh then
		self._MarkMesh = s_Mesh
		self._MarkRun = coroutine.create(_MeasureMarks)
	end
	if self._MarkRun ~= nil then
		local s_Ok, s_Error = coroutine.resume(self._MarkRun, s_Mesh)
		if not s_Ok then
			m_Logger:Error('landmarks: ' .. tostring(s_Error))
		end
		if coroutine.status(self._MarkRun) == 'dead' then
			self._MarkRun = nil
		end
	end
end

---The landmarks that say most about the way between the two points.
---@param p_Mesh NavZone
---@param p_From integer
---@param p_To integer
---@return (number|false)[][] point -> metres, per landmark
local function _Marks(p_Mesh, p_From, p_To)
	local s_Best, s_Values = {}, {}
	local s_Marks = p_Mesh.Marks or {}
	for l_Mark = 1, #s_Marks do
		local s_Cost = s_Marks[l_Mark]
		if s_Cost[p_From] and s_Cost[p_To] then
			local s_Value = math.abs(s_Cost[p_From] - s_Cost[p_To])
			local s_Place = #s_Best + 1
			while s_Place > 1 and s_Values[s_Place - 1] < s_Value do
				s_Place = s_Place - 1
			end
			if s_Place <= MARKS_USED then
				table.insert(s_Best, s_Place, s_Cost)
				table.insert(s_Values, s_Place, s_Value)
				s_Best[MARKS_USED + 1] = nil
				s_Values[MARKS_USED + 1] = nil
			end
		end
	end
	return s_Best
end

-- Metres beside a recorded foot path that count as its ground (Registry.BOT.NAV_OFF_PATH), and up or down.
local PATH_GROUND = 15.0
local PATH_GROUND_HEIGHT = 4.0

---The points of the mesh close to the recorded foot paths, found once per mesh and its waypoints.
---@param p_Mesh NavZone
---@return table<integer, boolean>
function NavZones:_PathGround(p_Mesh)
	if p_Mesh.PathGround ~= nil and p_Mesh.PathGroundVersion == self._Version then
		return p_Mesh.PathGround
	end
	local s_Near = {}
	-- Where a recorded path was cut at the mesh its points hold it (Visits).
	for l_Index = 1, #p_Mesh.Points do
		if p_Mesh.Points[l_Index].Visits > 0 then
			s_Near[l_Index] = true
		end
	end
	for _, l_Waypoints in pairs(m_NodeCollection:GetPaths() or {}) do
		local s_First = l_Waypoints[1]
		local s_Vehicles = s_First ~= nil and type(s_First.Data) == 'table' and s_First.Data.Vehicles or nil
		if s_Vehicles == nil or #s_Vehicles == 0 then
			for l_Index = 1, #l_Waypoints do
				local s_Position = l_Waypoints[l_Index].Position
				local s_X, s_Y, s_Z = s_Position.x, s_Position.y, s_Position.z
				local s_Around = _PointsAround(p_Mesh.Grid, s_Position, PATH_GROUND)
				for l_Entry = 1, #s_Around do
					local s_Point = p_Mesh.Points[s_Around[l_Entry]]
					if (s_Point.X - s_X) ^ 2 + (s_Point.Z - s_Z) ^ 2 <= PATH_GROUND * PATH_GROUND
						and math.abs(s_Point.Y - s_Y) <= PATH_GROUND_HEIGHT then
						s_Near[s_Around[l_Entry]] = true
					end
				end
			end
		end
	end
	p_Mesh.PathGround = s_Near
	p_Mesh.PathGroundVersion = self._Version
	return s_Near
end

---Whether the bot keeps to the ground of the recorded paths (Registry.BOT.NAV_OFF_PATH): every second one, by its seed.
---@param p_Seed number
---@return boolean
local function _KeepsToPaths(p_Seed)
	local s_Hash = math.sin(p_Seed * 57.1291 + 3.71) * 43758.5453
	return s_Hash - math.floor(s_Hash) < 0.5
end

---Shortest way through the network (A*).
---@param p_Zone NavZone
---@param p_From integer
---@param p_To integer
---@param p_Seed? number the bot's: its own way among similar ones (_RegionSpread), nil: the shortest
---@param p_Danger? table<integer, number> metres added per point (GetDanger: where its team was killed lately)
---@param p_OtherWays? number how many times as long the connections off the recorded paths seem (at least 1)
---@param p_Trail? table<integer, NavTrail> where mates went lately (GetTrail)
---@return integer[]|nil points from p_From to p_To
---@return number cost of the way (with the spread)
---@param p_Limit? number no way longer than this: nil, and math.huge only if there is none at all
function NavZones:Route(p_Zone, p_From, p_To, p_Seed, p_Danger, p_OtherWays, p_Trail, p_Limit)
	if p_From == p_To then
		return { p_From }, 0.0
	end

	local s_Points = p_Zone.Points
	local s_GoalX, s_GoalY, s_GoalZ = s_Points[p_To].X, s_Points[p_To].Y, s_Points[p_To].Z
	local s_Now = p_Trail ~= nil and SharedUtils:GetTime() or 0.0
	local s_TrailCost = Registry.BOT.NAV_TRAIL
	-- With the spread the ways are longer than the straight line by half of it on average: the estimate says so. Without,
	-- a way of 500 m went over nearly all points of a wide mesh (50 ms).
	local s_Weight = 1.0
	if p_Seed ~= nil then
		local s_Far = math.sqrt((s_Points[p_From].X - s_GoalX) ^ 2 + (s_Points[p_From].Z - s_GoalZ) ^ 2)
		s_Weight = 1.0 + Registry.BOT.NAV_ROUTE_SPREAD / 2.0 + ROUTE_ESTIMATE
			+ (ROUTE_ESTIMATE_FAR - ROUTE_ESTIMATE) * math.max(0.0, math.min(1.0, (s_Far - ROUTE_FAR[1]) / (ROUTE_FAR[2] - ROUTE_FAR[1])))
	end
	-- Every second bot keeps to the ground of the recorded paths. Not in a deathmatch (p_OtherWays), nor a vehicle.
	local s_OffPath = Registry.BOT.NAV_OFF_PATH
	local s_PathGround = nil
	if p_Seed ~= nil and s_OffPath > 1.0 and p_OtherWays == nil and self._Mesh ~= nil and s_Points == self._Mesh.Points
		and _KeepsToPaths(p_Seed) then
		s_PathGround = self:_PathGround(self._Mesh)
	end
	local s_Costs = { [p_From] = 0.0 }
	local s_Came = {}
	local s_Closed = {}
	-- Kept for this search: the spread per region, the estimate per point.
	local s_Spreads = {}
	local s_Rest = {}
	-- The mesh of a vehicle costs more uphill, there the landmarks don't hold.
	local s_Marks = _Marks(p_Zone.Mesh, p_From, p_To)
	-- Points by their estimate (the straight way to the goal, or the one by the landmarks).
	local s_Heap = m_Heap.New()
	m_Heap.Push(s_Heap, 0.0, p_From)

	local s_Steps = 0
	local s_TooFar = false
	while s_Heap.Size > 0 do
		s_Steps = s_Steps + 1
		if self.m_InPieces and s_Steps % SEARCH_PIECE == 0 then
			coroutine.yield()
		end
		local _, s_Current = m_Heap.Pop(s_Heap)
		if s_Current == p_To then
			-- Back from the goal, then reversed.
			local s_Route = { p_To }
			while s_Came[s_Route[#s_Route]] ~= nil do
				s_Route[#s_Route + 1] = s_Came[s_Route[#s_Route]]
			end
			for l_Index = 1, #s_Route // 2 do
				local s_Other = #s_Route - l_Index + 1
				s_Route[l_Index], s_Route[s_Other] = s_Route[s_Other], s_Route[l_Index]
			end
			return s_Route, s_Costs[p_To]
		end

		if not s_Closed[s_Current] then
			s_Closed[s_Current] = true
			local s_Neighbours = p_Zone.Neighbours[s_Current]
			local s_CurrentCost = s_Costs[s_Current]
			for l_Index = 1, #s_Neighbours do
				local l_Edge = s_Neighbours[l_Index]
				local s_To = l_Edge.To
				if not l_Edge.Removed and not l_Edge.Against and not s_Closed[s_To] then
					local s_Point = s_Points[s_To]
					local s_Step = l_Edge.Cost
					if p_OtherWays ~= nil and not l_Edge.Recorded then
						s_Step = s_Step * p_OtherWays
					end
					if p_Seed ~= nil then
						local s_Region = s_Point.X // SPREAD_REGION * 4096.0 + s_Point.Z // SPREAD_REGION
						local s_Factor = s_Spreads[s_Region]
						if s_Factor == nil then
							s_Factor = _RegionSpread(p_Seed, s_Point.X, s_Point.Z)
							s_Spreads[s_Region] = s_Factor
						end
						s_Step = s_Step * s_Factor
						if s_PathGround ~= nil and not s_PathGround[s_To] then
							s_Step = s_Step * s_OffPath
						end
					end
					local s_Cost = s_CurrentCost + s_Step + (l_Edge.Penalty or 0.0)
					if p_Danger ~= nil then
						s_Cost = s_Cost + (p_Danger[s_To] or 0.0)
					end
					local s_Entry = p_Trail ~= nil and p_Trail[s_To] or nil
					if s_Entry ~= nil and s_Entry.Seed ~= p_Seed and s_Now - s_Entry.Time < TRAIL_TIME then
						s_Cost = s_Cost + s_TrailCost * s_Entry.Mates * (1.0 - (s_Now - s_Entry.Time) / TRAIL_TIME)
					end
					if s_Cost < (s_Costs[s_To] or math.huge) then
						local s_Left = s_Rest[s_To]
						if s_Left == nil then
							local s_DeltaX, s_DeltaY, s_DeltaZ = s_Point.X - s_GoalX, s_Point.Y - s_GoalY, s_Point.Z - s_GoalZ
							s_Left = math.sqrt(s_DeltaX * s_DeltaX + s_DeltaY * s_DeltaY + s_DeltaZ * s_DeltaZ)
							for l_Mark = 1, #s_Marks do
								s_Left = math.max(s_Left, math.abs((s_Marks[l_Mark][s_To] or 0.0) - s_Marks[l_Mark][p_To]))
							end
							s_Left = s_Weight * s_Left
							s_Rest[s_To] = s_Left
						end
						-- The way over this point is too long, even if it leads straight on from there.
						if p_Limit ~= nil and s_Cost + s_Left / s_Weight > p_Limit then
							s_TooFar = true
						else
							s_Costs[s_To] = s_Cost
							s_Came[s_To] = s_Current
							m_Heap.Push(s_Heap, s_Cost + s_Left, s_To)
						end
					end
				end
			end
		end
	end

	return nil, s_TooFar and p_Limit or math.huge
end

-- NavZones:Stroll: how far it looks for a recorded path, and how likely (%) a bot changes to another path at a point where
-- they part.
local STROLL_RANGE = 20.0
local STROLL_SWITCH = 15

---@class NavStroll
---@field Path integer|nil the recorded path the bot walks along
---@field Came integer|nil the point before the last one: on, not back

---The closest point of the mesh on a recorded path, up to STROLL_RANGE away.
---@param p_Zone NavZone
---@param p_From integer
---@return integer|nil
local function _ClosestRecorded(p_Zone, p_From)
	local s_Points = p_Zone.Points
	local s_From = s_Points[p_From]
	local s_Best = STROLL_RANGE * STROLL_RANGE
	local s_Closest = nil
	for l_Index = 1, #s_Points do
		local l_Point = s_Points[l_Index]
		if l_Point.Visits > 0 and p_Zone.Part[l_Index] == p_Zone.Part[p_From] then
			local s_DeltaX, s_DeltaY, s_DeltaZ = l_Point.X - s_From.X, l_Point.Y - s_From.Y, l_Point.Z - s_From.Z
			-- Another floor is further than it looks.
			local s_Distance = s_DeltaX * s_DeltaX + 9.0 * s_DeltaY * s_DeltaY + s_DeltaZ * s_DeltaZ
			if s_Distance < s_Best then
				s_Best = s_Distance
				s_Closest = l_Index
			end
		end
	end
	return s_Closest
end

---A walk along the recorded paths, as the bots walk them without a mesh: on along the path of the bot (p_Stroll, kept
---from walk to walk), now and then over to another one where they part. First to the closest path if the point is on
---none. As far as p_Length metres, or to a dead end.
---@param p_Zone NavZone
---@param p_From integer
---@param p_Stroll NavStroll in place
---@param p_Length number
---@param p_Seed number
---@param p_OtherWays number (Route)
---@return integer[]|nil points from p_From on
function NavZones:Stroll(p_Zone, p_From, p_Stroll, p_Length, p_Seed, p_OtherWays)
	local s_Points = p_Zone.Points
	local s_Route = { p_From }
	if s_Points[p_From].Visits == 0 then
		local s_Start = _ClosestRecorded(p_Zone, p_From)
		local s_Way = s_Start ~= nil and self:Route(p_Zone, p_From, s_Start, p_Seed, nil, p_OtherWays) or nil
		if s_Way == nil then
			return nil
		end
		s_Route = s_Way
		p_Stroll.Came = s_Route[#s_Route - 1]
	end

	local s_Seen = {}
	for l_Index = 1, #s_Route do
		s_Seen[s_Route[l_Index]] = true
	end
	local s_Length = 0.0
	local s_Current = s_Route[#s_Route]
	while s_Length < p_Length do
		-- The ways on: every path that runs over a connection from here counts, not the connection (a street all paths
		-- share is no more likely than the stairs of one).
		local s_Neighbours = p_Zone.Neighbours[s_Current]
		local s_Next, s_NextPath = nil, nil
		local s_Own = nil
		local s_Edges, s_Count, s_OwnCount = 0, 0, 0
		for l_Index = 1, #s_Neighbours do
			local l_Edge = s_Neighbours[l_Index]
			if l_Edge.Paths ~= nil and not l_Edge.Removed and not l_Edge.Against and l_Edge.Penalty == nil
				and l_Edge.To ~= p_Stroll.Came and not s_Seen[l_Edge.To] and not self:IsDeadly(l_Edge.To) then
				s_Edges = s_Edges + 1
				for l_Path = 1, #l_Edge.Paths do
					s_Count = s_Count + 1
					if MathUtils:GetRandomInt(1, s_Count) == 1 then
						s_Next, s_NextPath = l_Edge, l_Edge.Paths[l_Path]
					end
					if l_Edge.Paths[l_Path] == p_Stroll.Path then
						s_OwnCount = s_OwnCount + 1
						if MathUtils:GetRandomInt(1, s_OwnCount) == 1 then
							s_Own = l_Edge
						end
					end
				end
			end
		end
		if s_Own ~= nil and (s_Edges == s_OwnCount or MathUtils:GetRandomInt(1, 100) > STROLL_SWITCH) then
			s_Next, s_NextPath = s_Own, p_Stroll.Path
		end
		if s_Next == nil then
			break
		end
		s_Length = s_Length + s_Next.Cost
		p_Stroll.Path = s_NextPath
		p_Stroll.Came = s_Current
		s_Current = s_Next.To
		s_Seen[s_Current] = true
		s_Route[#s_Route + 1] = s_Current
	end
	if #s_Route < 2 then
		-- A dead end: back the way it came.
		p_Stroll.Came = nil
		return nil
	end
	return s_Route
end

-- Lanes (Registry.BOT.ZONE_LANES): the points of the mesh lie about 5 m apart, all bots walked over the same ones, one in
-- the tracks of the other. Each bot walks to one side of them, as far as there is free ground beside the connections
-- (widths of the mesh). In a mesh without them: the free radius around a point is its clearance times this (measured along
-- the grid, more than straight) less this many metres.
local LANE_SHARE = 0.7
local LANE_MARGIN = 0.75
-- Not where the ground between two points rises or falls more than this (metres): stairs, ramps.
local LANE_STEP = 0.8
-- How much of its lane a bot sways to and fro along the way.
local LANE_SWAY = 0.35
local LANE_SWAY_LENGTH = 0.4
-- With the free ground beside a connection known (widths): not where it rises or falls more than this (metres).
-- Narrow stairs: from this rise (metres, and per metre) on, with less free ground than this. All walk the same line there, its
-- first and last point stay where they are: rounded, the way met them from the side and the bots ran past beside them.
local LANE_STAIR_RISE = 0.2
local LANE_STAIR_SLOPE = 0.3
local LANE_STAIR_WIDTH = 2.0
local LANE_STEP_MAX = 2.0
-- Who waits on stairs with less room than this (metres) is in the way, at their ends with less than this (IsOnStairs).
local STAIRS_ROOM = 3.0
local STAIRS_END_ROOM = 1.5
-- A doorway has at most this much room, and who stands there (this wide, metres) parts the mesh within DOORWAY_RANGE around
-- it, with at least DOORWAY_SIDE points on each side (IsDoorway).
local DOORWAY_ROOM = 1.2
local DOORWAY_BODY = 0.7
local DOORWAY_RANGE = 10.0
local DOORWAY_HEIGHT = 2.0
local DOORWAY_SIDE = 2
-- Straight ways: over at most this many points at once, moved this share of the room next to them at most.
local STRAIGHT_POINTS = 14
local STRAIGHT_SHARE = 0.8
-- Metres the lane goes aside per metre along the way at most, and how often the way is rounded.
local LANE_SLANT = 0.5
local ROUND_PASSES = 2
-- Metres around a waypoint the points of the mesh are looked up for the room beside it (FreeRadius).
local LANE_SEARCH = 6.0

---The lane of a bot, from its seed: -1 (left) to 1 (right).
---@param p_Seed number
---@return number
function NavZones:Lane(p_Seed)
	local s_Hash = math.sin(p_Seed * 33.7719 + 5.13) * 43758.5453
	return 2.0 * (s_Hash - math.floor(s_Hash)) - 1.0
end

---How far beside a waypoint a soldier can walk along the path (census part "rooms"). nil: not measured, or the path was
---changed since.
---@param p_Waypoint Waypoint
---@return number|nil left metres
---@return number|nil right metres
function NavZones:PathRoom(p_Waypoint)
	local s_Key = tostring(p_Waypoint.PathIndex)
	local s_Room = self._Rooms[s_Key]
	if type(s_Room) ~= 'table' then
		return nil, nil
	end
	if not s_Room.Checked then
		local s_Waypoints = g_NodeCollection:Get(nil, p_Waypoint.PathIndex)
		local s_Sum = 0.0
		for l_Index = 1, #s_Waypoints do
			s_Sum = s_Sum + s_Waypoints[l_Index].Position.x + s_Waypoints[l_Index].Position.z
		end
		if type(s_Room[2]) ~= 'string' or #s_Room[2] ~= 2 * #s_Waypoints
			or math.abs(s_Sum - (tonumber(s_Room[1]) or math.huge)) > 1.0 + 0.02 * #s_Waypoints then
			self._Rooms[s_Key] = false
			return nil, nil
		end
		s_Room.Checked = true
	end
	local s_Digit = 2 * p_Waypoint.PointIndex
	return tonumber(s_Room[2]:sub(s_Digit - 1, s_Digit - 1)), tonumber(s_Room[2]:sub(s_Digit, s_Digit))
end

---The free radius around a waypoint of a recorded path, from the points of the mesh around it.
---@param p_Position Vec3
---@return number metres, 0.0: no mesh there or no room
function NavZones:FreeRadius(p_Position)
	local s_Best = 0.0
	if self._Mesh == nil then
		return s_Best
	end
	local s_X, s_Y, s_Z = p_Position.x, p_Position.y, p_Position.z
	local s_Around = _PointsAround(self._Mesh.Grid, p_Position, LANE_SEARCH)
	for l_Entry = 1, #s_Around do
		local s_Point = self._Mesh.Points[s_Around[l_Entry]]
		if math.abs(s_Point.Y - s_Y) <= LANE_STEP then
			local s_DeltaX, s_DeltaZ = s_Point.X - s_X, s_Point.Z - s_Z
			s_Best = math.max(s_Best, s_Point.Clearance * LANE_SHARE - LANE_MARGIN
				- math.sqrt(s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ))
		end
	end
	return s_Best
end

---The height of the ground beside a point of the mesh, from its neighbour closest to that direction.
---@param p_Zone NavZone
---@param p_Point integer
---@param p_X number metres from the point
---@param p_Z number
---@return number
local function _HeightBeside(p_Zone, p_Point, p_X, p_Z)
	local s_Here = p_Zone.Points[p_Point]
	local s_Length = math.sqrt(p_X * p_X + p_Z * p_Z)
	local s_Neighbours = p_Zone.Neighbours[p_Point]
	local s_Best, s_Height = 0.7, s_Here.Y
	for l_Edge = 1, #s_Neighbours do
		local s_Point = p_Zone.Points[s_Neighbours[l_Edge].To]
		local s_X, s_Z = s_Point.X - s_Here.X, s_Point.Z - s_Here.Z
		local s_Distance = math.sqrt(s_X * s_X + s_Z * s_Z)
		local s_Along = s_Distance > 0.1 and (s_X * p_X + s_Z * p_Z) / (s_Distance * s_Length) or 0.0
		if s_Along > s_Best then
			s_Best = s_Along
			s_Height = s_Here.Y + (s_Point.Y - s_Here.Y) * math.min(1.0, s_Length / s_Distance)
		end
	end
	return s_Height
end

---How far aside of the straight connection two points leave room: the circles of free ground around both cover it.
---@param p_From NavZonePoint
---@param p_To NavZonePoint
---@return number metres
local function _LaneRoom(p_From, p_To)
	if math.abs(p_From.Y - p_To.Y) > LANE_STEP then
		return 0.0
	end
	local s_Radius = math.min(p_From.Clearance, p_To.Clearance) * LANE_SHARE - LANE_MARGIN
	local s_DeltaX, s_DeltaZ = p_From.X - p_To.X, p_From.Z - p_To.Z
	local s_Square = s_Radius * s_Radius - (s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ) / 4.0
	return s_Radius > 0.0 and s_Square > 0.0 and math.sqrt(s_Square) or 0.0
end

-- Digit (base 36, half metres) of the widths -> metres.
local WIDTH_DIGITS = {}
for l_Digit = 0, 35 do
	WIDTH_DIGITS[(l_Digit < 10 and 48 or 87) + l_Digit] = l_Digit / 2.0
end

---The free ground beside the straight pieces of the connection between two points: left, right, left, right, ... in
---metres. nil: not known (a mesh without the widths).
---@param p_Zone NavZone
---@param p_From integer
---@param p_To integer
---@return number[]|nil
local function _Sides(p_Zone, p_From, p_To)
	local s_Neighbours = p_Zone.Neighbours[p_From]
	for l_Edge = 1, #s_Neighbours do
		local l_Neighbour = s_Neighbours[l_Edge]
		if l_Neighbour.To == p_To then
			local s_Width = l_Neighbour.Width
			if s_Width ~= nil then
				local s_Widths = p_Zone.Mesh.Widths
				local s_Result = {}
				for l_Side = 1, 2 * #l_Neighbour.Corners + 2 do
					s_Result[l_Side] = WIDTH_DIGITS[s_Widths:byte(math.abs(s_Width + l_Side - 1))] or 0.0
				end
				return s_Result
			elseif #l_Neighbour.Corners == 0 then
				local s_Room = _LaneRoom(p_Zone.Points[p_From], p_Zone.Points[p_To])
				return { s_Room, s_Room }
			end
			return nil
		end
	end
	return nil
end

---Whether a point of a route can be moved by this much: within the free ground beside both connections.
---@param p_Leg table { X, Z, Left, Right }: direction and free ground of the connection
---@param p_X number
---@param p_Z number
---@param p_Share number of the free ground
---@return boolean
local function _FitsLeg(p_Leg, p_X, p_Z, p_Share)
	-- Metres to the right.
	local s_Aside = p_X * p_Leg.Z - p_Z * p_Leg.X
	return s_Aside <= p_Leg.Right * p_Share + 0.05 and -s_Aside <= p_Leg.Left * p_Share + 0.05
end

---Straight ways over open ground and the lane of the bot. The points lie about 5 m apart: a way over them turned a little
---at each one, and all bots walked the same. A run of points with free ground beside their connections is laid on the
---straight line between its ends, then moved to the lane of the bot, corners too (away from their wall). Not the ends of
---the route, jumps and crouching. The route itself stays the same.
---@param p_Zone NavZone
---@param p_Targets { Position: Vec3, Flags: integer, Point: integer|nil, Shift: number|nil, RoomLeft: number|nil, RoomRight: number|nil }[]
---@param p_First integer the point the route starts at
---@param p_Seed number the bot's
local function _Lanes(p_Zone, p_Targets, p_First, p_Seed)
	local s_Special = NavZoneFlags.Jump | NavZoneFlags.Crouch
	local s_Count = #p_Targets
	-- The points and corners, where they are walked over (0: the start), and the free ground beside the way to each from the
	-- one before (nil: stays as it is).
	local s_Start0 = p_Zone.Points[p_First]
	local s_Homes, s_X, s_Z, s_Legs = { [0] = s_Start0 }, { [0] = s_Start0.X }, { [0] = s_Start0.Z }, {}
	local s_LastPoint, s_LastTarget = p_First, 0
	local s_Stairs = {}
	for l_Index = 1, s_Count do
		local l_Target = p_Targets[l_Index]
		local s_Point = l_Target.Point ~= nil and p_Zone.Points[l_Target.Point] or nil
		s_Homes[l_Index] = s_Point or { X = l_Target.Position.x, Y = l_Target.Position.y, Z = l_Target.Position.z }
		s_X[l_Index], s_Z[l_Index] = s_Homes[l_Index].X, s_Homes[l_Index].Z
		if s_Point ~= nil then
			local s_Sides = _Sides(p_Zone, s_LastPoint, l_Target.Point)
			for l_Piece = s_LastTarget + 1, s_Sides ~= nil and l_Index or 0 do
				---@cast s_Sides -nil
				local s_From, s_To = s_Homes[l_Piece - 1], s_Homes[l_Piece]
				local s_LegX, s_LegZ = s_To.X - s_From.X, s_To.Z - s_From.Z
				local s_Length = math.sqrt(s_LegX * s_LegX + s_LegZ * s_LegZ)
				local s_Side = 2 * (l_Piece - s_LastTarget) - 1
				local s_Rise = math.abs(s_To.Y - s_From.Y)
				if s_Rise > LANE_STAIR_RISE and s_Rise > LANE_STAIR_SLOPE * s_Length then
					s_Stairs[l_Piece] = (s_Sides[s_Side] or 0.0) + (s_Sides[s_Side + 1] or 0.0)
				end
				if s_Length > 0.3 and s_Rise <= LANE_STEP_MAX and p_Targets[l_Piece].Flags & s_Special == 0
					and (l_Piece == 1 or p_Targets[l_Piece - 1].Flags & s_Special == 0) then
					s_Legs[l_Piece] = { X = s_LegX / s_Length, Z = s_LegZ / s_Length,
						Left = s_Sides[s_Side] or 0.0, Right = s_Sides[s_Side + 1] or 0.0 }
				end
			end
			s_LastPoint, s_LastTarget = l_Target.Point, l_Index
		end
	end

	-- Stairs: as wide as their narrowest piece (the first step still has the open ground beside it).
	for l_Step = 2, 2 * s_Count do
		local s_Index = l_Step <= s_Count and l_Step or 2 * s_Count + 1 - l_Step
		local s_Before = s_Stairs[l_Step <= s_Count and s_Index - 1 or s_Index + 1]
		if s_Stairs[s_Index] ~= nil and s_Before ~= nil then
			s_Stairs[s_Index] = math.min(s_Stairs[s_Index], s_Before)
		end
	end
	for l_Piece, l_Width in pairs(s_Stairs) do
		if l_Width < LANE_STAIR_WIDTH then
			s_Legs[l_Piece] = nil
		end
	end

	-- Straight: from each end of a run as far on as the points in between can be moved onto the line.
	local s_Start = 0
	while s_Start < s_Count do
		local s_End = s_Start + 1
		local s_BestX, s_BestZ, s_BestSquare = 0.0, 0.0, 0.0
		for l_End = s_Start + 2, math.min(s_Count, s_Start + STRAIGHT_POINTS) do
			if s_Legs[l_End - 1] == nil or s_Legs[l_End] == nil then
				break
			end
			local s_LineX, s_LineZ = s_X[l_End] - s_X[s_Start], s_Z[l_End] - s_Z[s_Start]
			local s_Square = s_LineX * s_LineX + s_LineZ * s_LineZ
			local s_Fits = s_Square > 1.0
			for l_Index = s_Start + 1, l_End - 1 do
				if not s_Fits then
					break
				end
				local s_FromX, s_FromZ = s_X[l_Index] - s_X[s_Start], s_Z[l_Index] - s_Z[s_Start]
				local s_Along = (s_FromX * s_LineX + s_FromZ * s_LineZ) / s_Square
				local s_MoveX, s_MoveZ = s_LineX * s_Along - s_FromX, s_LineZ * s_Along - s_FromZ
				s_Fits = s_Along > 0.0 and s_Along < 1.0 and _FitsLeg(s_Legs[l_Index], s_MoveX, s_MoveZ, STRAIGHT_SHARE)
					and _FitsLeg(s_Legs[l_Index + 1], s_MoveX, s_MoveZ, STRAIGHT_SHARE)
			end
			if s_Fits then
				s_End, s_BestX, s_BestZ, s_BestSquare = l_End, s_LineX, s_LineZ, s_Square
			end
		end
		for l_Index = s_Start + 1, s_End - 1 do
			local s_Along = ((s_X[l_Index] - s_X[s_Start]) * s_BestX + (s_Z[l_Index] - s_Z[s_Start]) * s_BestZ) / s_BestSquare
			s_X[l_Index] = s_X[s_Start] + s_BestX * s_Along
			s_Z[l_Index] = s_Z[s_Start] + s_BestZ * s_Along
		end
		s_Start = s_End
	end

	-- The lane beside the straight line, on the free ground beside both connections...
	local s_Lane = g_NavZones:Lane(p_Seed)
	local s_Asides, s_RightX, s_RightZ, s_Lengths = { [0] = 0.0, [s_Count] = 0.0 }, {}, {}, {}
	for l_Index = 1, s_Count do
		s_Asides[l_Index] = 0.0
		local s_Leg, s_NextLeg = s_Legs[l_Index], s_Legs[l_Index + 1]
		if s_X[l_Index] ~= nil and s_X[l_Index - 1] ~= nil then
			local s_StepX, s_StepZ = s_X[l_Index] - s_X[l_Index - 1], s_Z[l_Index] - s_Z[l_Index - 1]
			s_Lengths[l_Index] = math.sqrt(s_StepX * s_StepX + s_StepZ * s_StepZ)
		end
		if s_Leg ~= nil and s_NextLeg ~= nil then
			local s_AlongX, s_AlongZ = s_X[l_Index + 1] - s_X[l_Index - 1], s_Z[l_Index + 1] - s_Z[l_Index - 1]
			local s_Length = math.sqrt(s_AlongX * s_AlongX + s_AlongZ * s_AlongZ)
			if s_Length > 1.0 then
				s_RightX[l_Index], s_RightZ[l_Index] = s_AlongZ / s_Length, -s_AlongX / s_Length
				local s_Wanted = math.max(-1.0, math.min(1.0, s_Lane + LANE_SWAY * math.sin(l_Index * LANE_SWAY_LENGTH + p_Seed)))
				local s_MoveX, s_MoveZ = s_X[l_Index] - s_Homes[l_Index].X, s_Z[l_Index] - s_Homes[l_Index].Z
				-- Spread over the free ground: along a wall on the left all of them to the right of it.
				local s_Moved = s_MoveX * s_RightX[l_Index] + s_MoveZ * s_RightZ[l_Index]
				local s_ToLeft = math.min(Registry.BOT.ZONE_LANES, math.max(0.0, math.min(s_Leg.Left, s_NextLeg.Left) + s_Moved))
				local s_ToRight = math.min(Registry.BOT.ZONE_LANES, math.max(0.0, math.min(s_Leg.Right, s_NextLeg.Right) - s_Moved))
				local s_Aside = (s_ToLeft + s_ToRight) * (s_Wanted + 1.0) / 2.0 - s_ToLeft
				for _ = 1, 8 do
					local s_NewX, s_NewZ = s_MoveX + s_RightX[l_Index] * s_Aside, s_MoveZ + s_RightZ[l_Index] * s_Aside
					if math.abs(s_Aside) < 0.25 then
						break
					end
					if _FitsLeg(s_Leg, s_NewX, s_NewZ, 1.0) and _FitsLeg(s_NextLeg, s_NewX, s_NewZ, 1.0) then
						s_Asides[l_Index] = s_Aside
						break
					end
					s_Aside = s_Aside * 0.75
				end
			end
		end
	end
	-- ...and in a slant where that changes (LANE_SLANT), from both sides.
	for l_Step = 1, 2 * s_Count do
		local s_Index = l_Step <= s_Count and l_Step or 2 * s_Count - l_Step
		local s_Before = l_Step <= s_Count and s_Index - 1 or s_Index + 1
		local s_Most = math.abs(s_Asides[s_Before] or 0.0) + LANE_SLANT * (s_Lengths[math.max(s_Index, s_Before)] or 0.0)
		s_Asides[s_Index] = math.max(-s_Most, math.min(s_Most, s_Asides[s_Index] or 0.0))
	end
	for l_Index = 1, s_Count - 1 do
		if s_RightX[l_Index] ~= nil then
			s_X[l_Index] = s_X[l_Index] + s_RightX[l_Index] * s_Asides[l_Index]
			s_Z[l_Index] = s_Z[l_Index] + s_RightZ[l_Index] * s_Asides[l_Index]
		end
	end

	-- Rounded: each point towards the line between its neighbours, within the free ground.
	for _ = 1, ROUND_PASSES do
		for l_Index = 1, s_Count - 1 do
			local s_Leg, s_NextLeg = s_Legs[l_Index], s_Legs[l_Index + 1]
			if s_Leg ~= nil and s_NextLeg ~= nil then
				local s_FromX, s_FromZ = s_X[l_Index - 1], s_Z[l_Index - 1]
				local s_LineX, s_LineZ = s_X[l_Index + 1] - s_FromX, s_Z[l_Index + 1] - s_FromZ
				local s_Square = s_LineX * s_LineX + s_LineZ * s_LineZ
				if s_Square > 1.0 then
					local s_Along = ((s_X[l_Index] - s_FromX) * s_LineX + (s_Z[l_Index] - s_FromZ) * s_LineZ) / s_Square
					s_Along = math.max(0.2, math.min(0.8, s_Along))
					local s_NewX = (s_X[l_Index] + s_FromX + s_LineX * s_Along) / 2.0
					local s_NewZ = (s_Z[l_Index] + s_FromZ + s_LineZ * s_Along) / 2.0
					local s_MoveX, s_MoveZ = s_NewX - s_Homes[l_Index].X, s_NewZ - s_Homes[l_Index].Z
					if _FitsLeg(s_Leg, s_MoveX, s_MoveZ, 1.0) and _FitsLeg(s_NextLeg, s_MoveX, s_MoveZ, 1.0) then
						s_X[l_Index], s_Z[l_Index] = s_NewX, s_NewZ
					end
				end
			end
		end
	end

	-- The free ground beside the line the bot walks, for the way back onto it (Bot:_ZoneBackOnWay).
	for l_Index = 1, s_Count do
		local s_Leg = s_Legs[l_Index]
		if s_Leg ~= nil then
			local s_From, s_To = s_Homes[l_Index - 1], s_Homes[l_Index]
			local s_AsideFrom = (s_X[l_Index - 1] - s_From.X) * s_Leg.Z - (s_Z[l_Index - 1] - s_From.Z) * s_Leg.X
			local s_AsideTo = (s_X[l_Index] - s_To.X) * s_Leg.Z - (s_Z[l_Index] - s_To.Z) * s_Leg.X
			p_Targets[l_Index].RoomLeft = math.max(0.0, s_Leg.Left + math.min(s_AsideFrom, s_AsideTo))
			p_Targets[l_Index].RoomRight = math.max(0.0, s_Leg.Right - math.max(s_AsideFrom, s_AsideTo))
		end
	end

	for l_Index = 1, s_Count - 1 do
		if s_Legs[l_Index] ~= nil and s_Legs[l_Index + 1] ~= nil then
			local s_Here = s_Homes[l_Index]
			local s_MoveX, s_MoveZ = s_X[l_Index] - s_Here.X, s_Z[l_Index] - s_Here.Z
			local s_Shift = math.sqrt(s_MoveX * s_MoveX + s_MoveZ * s_MoveZ)
			if s_Shift > 0.1 then
				p_Targets[l_Index].Position = Vec3(s_X[l_Index],
					p_Targets[l_Index].Point ~= nil and _HeightBeside(p_Zone, p_Targets[l_Index].Point, s_MoveX, s_MoveZ)
						or s_Here.Y, s_Z[l_Index])
				p_Targets[l_Index].Shift = s_Shift
			end
		end
	end
end

---The positions to walk along a route: the corners of each connection and the points, without the first point.
---@param p_Zone NavZone
---@param p_Route integer[]
---@param p_Seed? number the bot's: its lane next to the points (_Lanes), nil: over the points
---@return { Position: Vec3, Flags: integer, Point: integer|nil, Shift: number|nil }[]
function NavZones:Positions(p_Zone, p_Route, p_Seed)
	local s_Result = {}
	for l_Index = 2, #p_Route do
		local s_From = p_Route[l_Index - 1]
		local s_To = p_Route[l_Index]
		local s_Neighbours = p_Zone.Neighbours[s_From]
		for l_Edge = 1, #s_Neighbours do
			if s_Neighbours[l_Edge].To == s_To then
				local s_Corners = s_Neighbours[l_Edge].Corners
				local s_Jumps = s_Neighbours[l_Edge].Jumps
				for l_Corner = 1, #s_Corners do
					s_Result[#s_Result + 1] = {
						Position = s_Corners[l_Corner],
						Flags = s_Jumps ~= nil and s_Jumps[l_Corner] or 0,
					}
				end
				break
			end
		end
		local s_Point = p_Zone.Points[s_To]
		s_Result[#s_Result + 1] = { Position = s_Point.Position, Flags = s_Point.Flags, Point = s_To }
	end
	if p_Seed ~= nil and Registry.BOT.ZONE_LANES > 0.0 and #s_Result > 1 then
		_Lanes(p_Zone, s_Result, p_Route[1], p_Seed)
	end
	return s_Result
end

---Whether a point is in the way of others on stairs: between two flights or steps (up on one side, down on the other), or
---at the end of them with little room.
---@param p_Zone NavZone
---@param p_Point integer
---@return boolean
function NavZones:IsOnStairs(p_Zone, p_Point)
	local s_Known = p_Zone.Mesh.OnStairs
	if s_Known == nil then
		s_Known = {}
		p_Zone.Mesh.OnStairs = s_Known
	end
	if s_Known[p_Point] == nil then
		local s_Here = p_Zone.Points[p_Point]
		local s_Up, s_Down = false, false
		local s_Neighbours = p_Zone.Neighbours[p_Point]
		for l_Index = 1, #s_Neighbours do
			local l_Next = s_Neighbours[l_Index].Corners[1] or p_Zone.Points[s_Neighbours[l_Index].To].Position
			local s_Rise = l_Next.y - s_Here.Y
			local s_Length = math.sqrt((l_Next.x - s_Here.X) ^ 2 + (l_Next.z - s_Here.Z) ^ 2)
			if math.abs(s_Rise) > LANE_STAIR_RISE and math.abs(s_Rise) > LANE_STAIR_SLOPE * s_Length then
				s_Up, s_Down = s_Up or s_Rise > 0.0, s_Down or s_Rise < 0.0
			end
		end
		s_Known[p_Point] = s_Here.Clearance < STAIRS_ROOM and s_Up and s_Down
			or s_Here.Clearance < STAIRS_END_ROOM and (s_Up or s_Down)
	end
	return s_Known[p_Point]
end

---Whether a connection leads past a point closer than DOORWAY_BODY.
---@param p_Point NavZonePoint
---@param p_From Vec3
---@param p_Edge { Corners: Vec3[] }
---@param p_To Vec3
---@return boolean
local function _LeadsPast(p_Point, p_From, p_Edge, p_To)
	local s_From = p_From
	for l_Index = 1, #p_Edge.Corners + 1 do
		local l_To = p_Edge.Corners[l_Index] or p_To
		local s_DeltaX, s_DeltaZ = l_To.x - s_From.x, l_To.z - s_From.z
		local s_LengthSq = s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ
		local s_Share = s_LengthSq > 0.0
			and math.max(0.0, math.min(1.0, ((p_Point.X - s_From.x) * s_DeltaX + (p_Point.Z - s_From.z) * s_DeltaZ) / s_LengthSq)) or 0.0
		if (s_From.x + s_Share * s_DeltaX - p_Point.X) ^ 2 + (s_From.z + s_Share * s_DeltaZ - p_Point.Z) ^ 2 < DOORWAY_BODY ^ 2 then
			return true
		end
		s_From = l_To
	end
	return false
end

---Whether who stands at a point blocks a doorway or another narrow place: the others have no way past within DOORWAY_RANGE.
---@param p_Zone NavZone
---@param p_Point integer
---@return boolean
function NavZones:IsDoorway(p_Zone, p_Point)
	local s_Known = p_Zone.Mesh.Doorways
	if s_Known == nil then
		s_Known = {}
		p_Zone.Mesh.Doorways = s_Known
	end
	if s_Known[p_Point] ~= nil then
		return s_Known[p_Point]
	end
	local s_Points, s_Neighbours = p_Zone.Points, p_Zone.Neighbours
	local s_Here = s_Points[p_Point]
	s_Known[p_Point] = false
	if s_Here.Clearance > DOORWAY_ROOM then
		return false
	end
	-- The points around it.
	local s_Around, s_Open = { p_Point }, { [p_Point] = true }
	local s_Index = 1
	while s_Index <= #s_Around do
		local s_Edges = s_Neighbours[s_Around[s_Index]]
		for l_Edge = 1, #s_Edges do
			local l_Next = s_Edges[l_Edge].To
			local l_Point = s_Points[l_Next]
			if not s_Open[l_Next] and not s_Edges[l_Edge].Removed and math.abs(l_Point.Y - s_Here.Y) < DOORWAY_HEIGHT
				and (l_Point.X - s_Here.X) ^ 2 + (l_Point.Z - s_Here.Z) ^ 2 < DOORWAY_RANGE ^ 2 then
				s_Open[l_Next] = true
				s_Around[#s_Around + 1] = l_Next
			end
		end
		s_Index = s_Index + 1
	end
	-- The parts they fall into without the ways past it.
	local s_Sides = 0
	s_Open[p_Point] = nil
	for l_Start = 2, #s_Around do
		if s_Open[s_Around[l_Start]] then
			local s_Part = { s_Around[l_Start] }
			s_Open[s_Around[l_Start]] = nil
			s_Index = 1
			while s_Index <= #s_Part do
				local s_From = s_Part[s_Index]
				local s_Edges = s_Neighbours[s_From]
				for l_Edge = 1, #s_Edges do
					local l_Next = s_Edges[l_Edge].To
					if s_Open[l_Next] and not s_Edges[l_Edge].Removed
						and not _LeadsPast(s_Here, s_Points[s_From].Position, s_Edges[l_Edge], s_Points[l_Next].Position) then
						s_Open[l_Next] = nil
						s_Part[#s_Part + 1] = l_Next
					end
				end
				s_Index = s_Index + 1
			end
			if #s_Part >= DOORWAY_SIDE then
				s_Sides = s_Sides + 1
			end
		end
	end
	s_Known[p_Point] = s_Sides >= 2
	return s_Known[p_Point]
end

---A random point in the zone that can be reached from p_From, other than p_From. With p_Cover the ones with more cover
---are taken more often; p_Score adds to that (nil: not that point, unless no try finds another).
---@param p_Zone NavZone
---@param p_From integer|nil
---@param p_Cover boolean
---@param p_Score? fun(p_Point: integer): number|nil
---@return integer|nil
function NavZones:RandomPoint(p_Zone, p_From, p_Cover, p_Score)
	local s_Part = p_From and p_Zone.Part[p_From]
	local s_Candidates = {}
	-- An MCOM: on its floor (the zone reaches to floors far below or above, a long way round).
	local s_Floor = p_Zone.Kind == 'mcom' and p_Zone.Center.y or nil
	for l_Try = 1, 3 do
		-- First on its floor and no dead end, then with the dead ends, then on all floors.
		local l_SameFloor = s_Floor ~= nil and l_Try < 3
		local s_Points = l_Try == 1 and p_Zone.Goals or p_Zone.Inside
		for l_Index = 1, #s_Points do
			local l_Point = s_Points[l_Index]
			if (s_Part == nil or p_Zone.Part[l_Point] == s_Part)
				and (not l_SameFloor or math.abs(p_Zone.Points[l_Point].Position.y - s_Floor) <= MCOM_FLOOR) then
				s_Candidates[#s_Candidates + 1] = l_Point
			end
		end
		-- One alone is where the vehicle already is.
		if #s_Candidates > (l_Try == 1 and p_Zone.Goals ~= nil and 1 or 0) then
			break
		end
		s_Candidates = {}
	end
	if #s_Candidates == 0 then
		for l_Index = 1, #p_Zone.Points do
			if s_Part == nil or p_Zone.Part[l_Index] == s_Part then
				s_Candidates[#s_Candidates + 1] = l_Index
			end
		end
	end
	if #s_Candidates == 0 then
		return nil
	end
	local s_Not = p_From

	local s_Best = nil
	local s_BestScore = -1
	-- Best of a few random tries: cover wins when defending, the score where there is one (vehicles: points no other
	-- vehicle goes to).
	local s_Fallback = nil
	for _ = 1, (p_Cover or p_Score ~= nil) and 6 or 1 do
		local s_Index = s_Candidates[MathUtils:GetRandomInt(1, #s_Candidates)]
		---@type number|nil
		local s_Extra = 0.0
		if p_Score ~= nil and s_Index ~= s_Not then
			s_Extra = p_Score(s_Index)
			if s_Extra == nil then
				s_Fallback = s_Fallback or s_Index
			end
		end
		if s_Index ~= s_Not and s_Extra ~= nil then
			local s_Score = (p_Cover and p_Zone.Points[s_Index].Cover or 0) + s_Extra
			if s_Best == nil or s_Score > s_BestScore then
				s_BestScore = s_Score
				s_Best = s_Index
			end
		end
	end
	return s_Best or s_Fallback
end

if g_NavZones == nil then
	---@type NavZones
	g_NavZones = NavZones()
end

return g_NavZones
