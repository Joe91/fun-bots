---@class NavRoutes
---@overload fun():NavRoutes
NavRoutes = class('NavRoutes')

-- Routes over the mesh (NavZones.lua) and the paths. The mesh covers the objectives and the spawns of the game, the
-- paths lead between them (trimmed at the mesh by the debug-server, census/navpaths.py, with their links), and the
-- roads (land vehicle paths, they seem ROAD_FACTOR times as long: foot paths first). Where the mesh
-- leads to the target a bot walks the mesh, else it leaves the mesh at a junction (a waypoint with a point of the mesh),
-- walks the paths and goes onto the mesh again at another junction.
--
-- The graph of the paths has the waypoints where something can change as its nodes: the ends of the paths, the
-- waypoints with links and the junctions. Its edges are the stretches of the paths between two of them (both ways), the
-- links and the junctions (into the mesh). Per target one field gives the metres from every point of the mesh and every
-- node to it, over the mesh and the paths (_Field). On the mesh a bot picks the junction to leave at (Next), off the
-- mesh it picks at each node the cheapest way on (Step): along the path, over a link, or onto the mesh. Each bot weighs
-- the ways a little differently (_Spread), and the paths its team crowds seem longer (_Crowd): they spread over the ways.

---@type NodeCollection
local m_NodeCollection = require('NodeCollection')
---@type NavZones
local m_NavZones = require('NavZones')
---@type Logger
local m_Logger = Logger('NavRoutes', Debug.Server.PATH)
---@type MinHeap
local m_Heap = require('__shared/Utils/MinHeap')

-- Metres added for a link (rather stay on a path), longer links are no way to walk.
local LINK_COST = 2.0
local LINK_MAX = 15.0
-- Metres added for leaving the mesh and coming back to it (waiting bots, corners): the mesh wins a tie.
local MESH_CROSSING = 10.0
-- Metres added to an exit a bot didn't get to over the mesh, and to a stretch of a path a bot got stuck on (for all
-- bots).
local EXIT_PENALTY = 100.0
local STRETCH_PENALTY = 100.0
-- Those fade: half of one is gone after PENALTY_HALF_LIFE seconds (in steps of PENALTY_DECAY_STEP), below PENALTY_MIN
-- metres it is dropped. A blocker that stays (a fence) gets new ones from the bots stuck there, one that moves away (a
-- parked tank) is forgotten.
local PENALTY_HALF_LIFE = 300.0
local PENALTY_DECAY_STEP = 30.0
local PENALTY_MIN = 10.0
-- A stretch of a path shorter than this between two junctions whose points the mesh connects with a way at most
-- SHORTCUT_DETOUR times as long (plus SHORTCUT_SLACK metres) is no way for the routes (_DropShortcuts).
local SHORTCUT_LENGTH = 30.0
local SHORTCUT_DETOUR = 1.5
local SHORTCUT_SLACK = 20.0
-- A bot that just left the mesh goes onto it again at a junction this close to where it left (metres), or back onto the
-- piece it left in the middle of a path, only if that is shorter by NO_ENTER_SOFT_COST metres than the way on along the
-- paths (more than the spread of the bots, SPREAD_MAX), or the only way besides turning back.
local NO_ENTER_RANGE = 10.0
local NO_ENTER_SOFT_COST = 30.0
-- A field is measured anew when the mesh or the penalties changed, but at most this often (seconds).
local FIELD_REFRESH = 5.0
-- Steps of a search per frame while a field is built anew in the background (about 1 ms).
local FIELD_PIECE = 150
-- Two pieces per frame while more fields than this wait.
local FIELD_QUEUE = 3
-- The searches of the bots in the background (NavRoutes:Search): steps between two looks at the clock, milliseconds per
-- frame, one more for every SEARCH_QUEUE bots that wait, at most SEARCH_TIME_MAX.
local SEARCH_PIECE = 50
local SEARCH_TIME = 3.0
local SEARCH_QUEUE = 8
local SEARCH_TIME_MAX = 8.0
-- To a target with an action over the mesh alone if the way is at most this many times the straight line and some metres.
local DIRECT_FACTOR = 1.5
local DIRECT_SLACK = 30.0

---@class NavTarget
---@field Zone NavZone|nil the zone of the objective (nil: an objective with paths of its own)
---@field Points integer[] the points of the mesh where the target is
---@field Junctions table<integer, NavZoneJunction>|nil point -> junction of a path of the objective (not a zone)
---@field Action table|nil something to do there, without a path (GameDirector:GetActionTarget): get into a vehicle,
---arm an MCOM. The points are the ones next to it.
---@field Topology integer|nil NavZones:GetTopology when the points next to the action were chosen
---@field Position Vec3|nil where the action was then (a vehicle that moved: chosen anew)
---@field Miss boolean|nil _ActionTarget found no point next to it (kept as well, until it moved)

---@class NavSearch the way of a bot to its objective, searched in the background
---@field Bot Bot
---@field Point integer the point of the mesh it starts at
---@field Objective string
---@field Avoid integer|nil as NavRoutes:Next
---@field Used table<NavZoneJunction, boolean>|nil as NavRoutes:Next
---@field Time number when it was asked for
---@field Done boolean
---@field Next NavStep|nil what NavRoutes:Next found
---@field Route integer[]|nil the points from Point to there

---@class NavEdge
---@field To integer the node
---@field Cost number metres
---@field Path integer|nil along this path (nil: a link)
---@field Direction string|nil 'Next' or 'Previous' along the path
---@field Penalty number|nil metres added: bots got stuck there (BlockStretch)

---@class NavNode
---@field Waypoint Waypoint
---@field Edges NavEdge[]
---@field Junction NavZoneJunction|nil
---@field JunctionCost number metres from the waypoint to the point of the junction

-- Points of the mesh next to a vehicle (horizontal metres, Registry.VEHICLES.MIN_DISTANCE_VEHICLE_ENTER) and on its
-- floor (the vehicle-spawn is the middle of the vehicle): the bot gets in from there. At most ACTION_POINTS of them.
local ACTION_RANGE = 8.0
-- None that close: up to this far, and this much higher or lower (MP_017 Rush: the boats respawn 14 m off the dock of the
-- ship, the AAV 3.1 m below it; nobody walked to them, the drivers spawned into them left alone and the attackers waited
-- on the ship. MP_018 Rush: the boats lie in the water 3.7-5.5 m below the deck). The bot gets in from there (the seat is
-- taken at once, BotZoneMovement ZONE_VEHICLE_GOAL_REACH).
local ACTION_RANGE_FAR = 15.0
local ACTION_FLOOR_FAR = 6.0
-- An MCOM: only points in sight of it (_InSight), up to this far.
local ACTION_RANGE_MCOM = 12.0
local ACTION_RANGE_MCOM_FAR = 25.0
-- An MCOM: points at most this far above its interaction point (the soldier stands a bit lower), this far below. Not
-- less: the ground around an MCOM can be higher than where the level places it (MP_018 MCOM 3: 1.3 m and more, no point
-- next to it was left, nobody armed it); a floor above it is higher than this (XP4_Rubble MCOM 2).
local ACTION_MCOM_ABOVE = 2.0
local ACTION_MCOM_BELOW = 2.5
local ACTION_FLOOR = 3.0
local ACTION_POINTS = 4
-- A vehicle that moved this far: its points anew.
local ACTION_MOVED = 3.0
-- Same as NavZones.lua MIN_PART: points on smaller parts of the mesh are no target (islands, no way leads there).
local ACTION_MIN_PART = 10

-- Points whose ways to the junctions are kept (_JunctionCosts), at most this many (then anew).
local JUNCTION_COST_CACHE = 1500
-- How far over the mesh Next looks for a junction to leave it at: this many times the way to the objective and some
-- metres, in steps (the searches are kept per point).
local EXIT_REACH_FACTOR = 1.3
local EXIT_REACH_SLACK = 40.0
local EXIT_REACH_STEP = 100.0
local JUNCTION_COST_BESIDE = 8.0  -- From a point this close (metres to walk) the costs are taken over.

-- Metres a path seems longer for each bot of the team on it or on the way to it (_Crowd): the bots spread over the ways
-- to their objective (the other staircase, the next street) instead of all taking the shortest one.
local CROWD_COST = 15.0
-- At most this many metres in all: enough to take the next staircase, not a long way round that ends where it began
-- (ten bots on the way north made a loop of 300 m south and back look shorter, MP_018).
local CROWD_MAX = 45.0
-- Seconds the counts of the bots per path are kept.
local CROWD_TIME = 1.0

---How much longer a way seems to the bot (Registry.BOT.NAV_ROUTE_SPREAD): each bot takes its own route, not all of
---them the shortest one. The same for the way during a life of the bot (p_Seed).
---@param p_Seed number|nil
---@param p_Key integer the path (0: the mesh, negative: a link)
---@return number factor 1 .. 1 + NAV_ROUTE_SPREAD
local function _Spread(p_Seed, p_Key)
	if p_Seed == nil then
		return 1.0
	end
	local s_Hash = math.sin(p_Seed * 12.9898 + p_Key * 78.233) * 43758.5453
	return 1.0 + Registry.BOT.NAV_ROUTE_SPREAD * (s_Hash - math.floor(s_Hash))
end

-- Metres the spread adds at most to a stretch: it chooses among similar ways. More made the long way across the mesh
-- (a spread of the whole of it) seem longer than a loop back onto it, whose rest the field gives without any
-- (MP_013: from the spawn over a path to another spawn and back, round and round).
local SPREAD_MAX = 15.0

---Whether a node with p_Rest left to the target is closer to it than the node the bot decides at (p_Here left): the
---spread only chooses among those. A neighbour whose way leads back over this node seemed shorter with the spread on
---the long stretch ahead (MP_013 CQL: from path 124 over a link onto path 129 and back, 75 s until the bot was killed).
---@param p_Rest number
---@param p_Here number|nil
---@return boolean
local function _Downhill(p_Rest, p_Here)
	return p_Here == nil or p_Rest < p_Here
end

---The metres of a stretch as the bot weighs them: with its spread, at most SPREAD_MAX more.
---@param p_Cost number
---@param p_Seed number|nil
---@param p_Key number
---@return number
local function _Spreaded(p_Cost, p_Seed, p_Key)
	return p_Cost + math.min(p_Cost * (_Spread(p_Seed, p_Key) - 1.0), SPREAD_MAX)
end

---What NavRoutes:Next returns: walk the mesh to Point (in Zone), or leave it over Exit. With Action: do it at Point.
---@class NavStep
---@field Zone NavZone|nil
---@field Point integer|nil
---@field Exit NavZoneJunction|nil
---@field Action table|nil

function NavRoutes:__init()
	self:Clear()
end

function NavRoutes:Clear()
	self._Version = -1
	---@type NavNode[]
	self._Nodes = {}
	---waypoint-ID -> node
	---@type table<string, integer>
	self._NodeOf = {}
	---path -> { Before = point -> node, BeforeCost = point -> metres, After, AfterCost }: the nodes around each waypoint
	self._Around = {}
	---point of the mesh -> the nodes with a junction there
	---@type table<integer, integer[]>
	self._JunctionNodes = {}
	---junction -> metres added (BlockExit)
	---@type table<NavZoneJunction, number>
	self._Penalty = {}
	---junction -> metres added for coming onto the mesh there (BlockEntry)
	---@type table<NavZoneJunction, number>
	self._EntryPenalty = {}
	---edges with a penalty (BlockStretch)
	---@type table<NavEdge, boolean>
	self._PenaltyEdges = {}
	self._PenaltyVersion = 0
	self._DecayTime = nil
	---objective -> its target (false: none), see Target
	self._Targets = {}
	---objective -> its target next to a vehicle or an MCOM (Miss: none on the mesh), see _ActionTarget
	self._ActionTargets = {}
	---target -> { Topology, Penalties, MeshPenalties, Time, Mesh = point -> metres, Node = node -> metres }
	self._Fields = {}
	---target -> { Topology, Cost = point -> metres over the mesh alone }
	self._MeshFields = {}
	---the fields built anew in the background (_Rebuild)
	self._Builds = {}
	---the ways the bots wait for (Search)
	---@type { Search: NavSearch, Run: thread }[]
	self._Searches = {}
	---whether the fields of the zones are measured or in the queue (_PrepareZones)
	self._ZonesPrepared = false
	---team -> { Fields = target -> field, MeshFields = target -> field }: the same with the danger of the team (where
	---its soldiers were killed lately, NavZones:GetDanger), for the bots that avoid it (_Cautious)
	self._TeamFields = {}
	---point -> the metres over the mesh to the junction-nodes in its part (_JunctionCosts)
	self._JunctionCostCache = {}
	---the ones searched, not taken from a point next to it
	self._JunctionCostExact = {}
	---how far they were searched (metres)
	self._JunctionCostReach = {}
	self._JunctionCostCount = 0
	self._JunctionCostTopology = -1
	---team -> { Time, Count = path -> bots of the team on it or on the way to it } (_Crowd)
	self._Crowds = {}
end

-- A road (a land vehicle path) seems this many times as long to a soldier: it walks one where no foot path leads.
local ROAD_FACTOR = 1.5

---Whether soldiers walk the path, and how much longer it seems to them: a foot path (1), a road (ROAD_FACTOR, a land
---vehicle path), not the paths of the boats, amphibious vehicles and of the air (nil).
---@param p_First Waypoint|boolean|nil
---@return number|nil
local function _WalkFactor(p_First)
	if p_First == nil or type(p_First) ~= 'table' then
		return nil
	end
	local s_Vehicles = p_First.Data and p_First.Data.Vehicles
	if s_Vehicles == nil or #s_Vehicles == 0 then
		return 1.0
	end
	local s_Land = false
	for l_Index = 1, #s_Vehicles do
		local l_Kind = tostring(s_Vehicles[l_Index]):lower()
		if l_Kind == 'air' or l_Kind == 'water' then
			return nil -- Also amphibious paths: they cross the water.
		end
		s_Land = s_Land or l_Kind == 'land'
	end
	return s_Land and ROAD_FACTOR or nil
end

---Builds the graph anew when the mesh or the waypoints changed (NavZones:GetVersion).
function NavRoutes:_Ensure()
	local s_Version = m_NavZones:GetVersion()
	if s_Version == self._Version then
		return
	end
	self:Clear()
	self._Version = s_Version
	local s_Mesh = m_NavZones:GetMesh()
	if s_Mesh == nil then
		return
	end

	local s_Paths = m_NodeCollection:GetPaths() or {}
	-- The waypoints that are nodes: the ends, the ones with links (and where links end), the junctions.
	local s_Key = {}
	local s_LinkCount = 0
	for _, l_Waypoints in pairs(s_Paths) do
		if _WalkFactor(l_Waypoints[1]) then
			for l_Index = 1, #l_Waypoints do
				local l_Waypoint = l_Waypoints[l_Index]
				if l_Index == 1 or l_Index == #l_Waypoints or m_NavZones:GetJunctionIn(s_Mesh, l_Waypoint) ~= nil then
					s_Key[l_Waypoint.ID] = true
				end
				local s_Links = l_Waypoint.Data and l_Waypoint.Data.Links
				for l_Link = 1, #(s_Links or {}) do
					local s_Target = m_NodeCollection:Get(s_Links[l_Link])
					if s_Target ~= nil and s_Target.PathIndex ~= l_Waypoint.PathIndex
						and _WalkFactor(m_NodeCollection:GetFirst(s_Target.PathIndex)) ~= nil then
						s_Key[l_Waypoint.ID] = true
						s_Key[s_Target.ID] = true
					end
				end
			end
		end
	end

	local function _NodeFor(p_Waypoint)
		local s_Node = self._NodeOf[p_Waypoint.ID]
		if s_Node == nil then
			self._Nodes[#self._Nodes + 1] = { Waypoint = p_Waypoint, Edges = {}, JunctionCost = 0.0 }
			s_Node = #self._Nodes
			self._NodeOf[p_Waypoint.ID] = s_Node
		end
		return s_Node
	end

	-- p_Into, p_BackInto: that way leads into deep water (the road of the amphibious vehicles from the ship, MP_017 and
	-- XP1_004: the bots without a seat swam for minutes). Nobody goes there, one that is in the water gets out.
	local function _Connect(p_A, p_B, p_Cost, p_Path, p_Direction, p_Back, p_Into, p_BackInto)
		local s_Edges = self._Nodes[p_A].Edges
		for l_Index = 1, #s_Edges do
			if s_Edges[l_Index].To == p_B and s_Edges[l_Index].Cost <= p_Cost then
				return
			end
		end
		if not p_Into then
			s_Edges[#s_Edges + 1] = { To = p_B, Cost = p_Cost, Path = p_Path, Direction = p_Direction }
		end
		if not p_BackInto then
			local s_BackEdges = self._Nodes[p_B].Edges
			s_BackEdges[#s_BackEdges + 1] = { To = p_A, Cost = p_Cost, Path = p_Path, Direction = p_Back }
		end
	end

	-- The stretches between the nodes of each path, and around each waypoint the nodes before and after it.
	for l_PathIndex, l_Waypoints in pairs(s_Paths) do
		local s_Count = #l_Waypoints
		local s_Factor = _WalkFactor(l_Waypoints[1])
		if s_Factor ~= nil and s_Count >= 1 then
			local s_Around = { Before = {}, BeforeCost = {}, After = {}, AfterCost = {} }
			self._Around[l_PathIndex] = s_Around
			local s_Last = nil
			local s_Since = 0.0
			-- Since the last node: whether the way from it, or the way back to it, leads into deep water.
			local s_Into, s_BackInto = false, false
			local s_WasDeep = false
			for l_Index = 1, s_Count do
				local l_Waypoint = l_Waypoints[l_Index]
				local s_Deep = m_NavZones:IsDeep(l_Waypoint.Position)
				if l_Index > 1 then
					s_Since = s_Since + l_Waypoints[l_Index - 1].Position:Distance(l_Waypoint.Position) * s_Factor
					if s_Deep and not s_WasDeep then
						s_Into = true
					elseif s_WasDeep and not s_Deep then
						s_BackInto = true
					end
				end
				s_WasDeep = s_Deep
				if s_Key[l_Waypoint.ID] then
					local s_Node = _NodeFor(l_Waypoint)
					if s_Last ~= nil then
						_Connect(s_Last, s_Node, s_Since, l_PathIndex, 'Next', 'Previous', s_Into, s_BackInto)
					end
					s_Last = s_Node
					s_Since = 0.0
					s_Into, s_BackInto = false, false
				end
				s_Around.Before[l_Index] = not s_BackInto and s_Last or nil
				s_Around.BeforeCost[l_Index] = s_Since
			end
			s_Last = nil
			s_Since = 0.0
			s_Into, s_WasDeep = false, false
			for l_Index = s_Count, 1, -1 do
				local l_Waypoint = l_Waypoints[l_Index]
				local s_Deep = m_NavZones:IsDeep(l_Waypoint.Position)
				if l_Index < s_Count then
					s_Since = s_Since + l_Waypoints[l_Index + 1].Position:Distance(l_Waypoint.Position) * s_Factor
					s_Into = s_Into or (s_WasDeep and not s_Deep)
				end
				s_WasDeep = s_Deep
				if s_Key[l_Waypoint.ID] then
					s_Last = self._NodeOf[l_Waypoint.ID]
					s_Since = 0.0
					s_Into = false
				end
				s_Around.After[l_Index] = not s_Into and s_Last or nil
				s_Around.AfterCost[l_Index] = s_Since
			end
			-- A closed loop: from the last waypoint on to the first.
			local s_First = l_Waypoints[1]
			if m_NodeCollection:Loops(l_PathIndex) then
				local s_Gap = l_Waypoints[s_Count].Position:Distance(s_First.Position)
				local s_LastDeep, s_FirstDeep = m_NavZones:IsDeep(l_Waypoints[s_Count].Position), m_NavZones:IsDeep(s_First.Position)
				_Connect(self._NodeOf[l_Waypoints[s_Count].ID], self._NodeOf[s_First.ID], s_Gap * s_Factor, l_PathIndex,
					'Next', 'Previous', s_FirstDeep and not s_LastDeep, s_LastDeep and not s_FirstDeep)
			end
		end
	end

	-- Links.
	for l_Node = 1, #self._Nodes do
		local l_Waypoint = self._Nodes[l_Node].Waypoint
		local s_Links = l_Waypoint.Data and l_Waypoint.Data.Links
		for l_Link = 1, #(s_Links or {}) do
			local s_Target = m_NodeCollection:Get(s_Links[l_Link])
			local s_Other = s_Target ~= nil and self._NodeOf[s_Target.ID] or nil
			if s_Other ~= nil and s_Other ~= l_Node then
				local s_Distance = l_Waypoint.Position:Distance(s_Target.Position)
				if s_Distance <= LINK_MAX then
					s_LinkCount = s_LinkCount + 1
					local s_FromDeep, s_ToDeep = m_NavZones:IsDeep(l_Waypoint.Position), m_NavZones:IsDeep(s_Target.Position)
					_Connect(l_Node, s_Other, s_Distance + LINK_COST, nil, nil, nil, s_ToDeep and not s_FromDeep,
						s_FromDeep and not s_ToDeep)
				end
			end
		end
	end

	-- Junctions.
	local s_Junctions = 0
	for l_Index = 1, #s_Mesh.Junctions do
		local l_Junction = s_Mesh.Junctions[l_Index]
		local s_Node = l_Junction.Waypoint ~= nil and self._NodeOf[l_Junction.Waypoint.ID] or nil
		if s_Node ~= nil and s_Mesh.Points[l_Junction.Point] ~= nil then
			local s_Entry = self._Nodes[s_Node]
			s_Entry.Junction = l_Junction
			s_Entry.JunctionCost = l_Junction.Waypoint.Position:Distance(s_Mesh.Points[l_Junction.Point].Position)
			-- From a waypoint in deep water onto the mesh, not the other way.
			if not m_NavZones:IsDeep(l_Junction.Waypoint.Position) then
				local s_List = self._JunctionNodes[l_Junction.Point] or {}
				s_List[#s_List + 1] = s_Node
				self._JunctionNodes[l_Junction.Point] = s_List
			end
			s_Junctions = s_Junctions + 1
		end
	end
	local s_Shortcuts = self:_DropShortcuts(s_Mesh)
	m_Logger:Write(#self._Nodes .. ' nodes on the paths, ' .. s_LinkCount .. ' links, ' .. s_Junctions .. ' junctions, '
		.. s_Shortcuts .. ' shortcuts dropped')
end

---Without the short stretches of paths between two junctions that the mesh connects about as well (SHORTCUT_*): the
---bots went off the mesh, a few metres along the path and onto it again, at the next such stretch off again (each bot
---weighs them a bit differently, they are all about as long).
---@param p_Mesh NavZone
---@return integer how many
function NavRoutes:_DropShortcuts(p_Mesh)
	local s_Count = 0
	for l_Node = 1, #self._Nodes do
		local s_Entry = self._Nodes[l_Node]
		local s_Junction = s_Entry.Junction
		if s_Junction ~= nil then
			for l_Index = #s_Entry.Edges, 1, -1 do
				local l_Edge = s_Entry.Edges[l_Index]
				local s_Other = self._Nodes[l_Edge.To].Junction
				if l_Edge.Path ~= nil and l_Edge.To > l_Node and s_Other ~= nil and l_Edge.Cost < SHORTCUT_LENGTH
					and p_Mesh.Part[s_Junction.Point] == p_Mesh.Part[s_Other.Point] then
					local s_Limit = SHORTCUT_DETOUR * l_Edge.Cost + SHORTCUT_SLACK
					if self:_MeshDistance(s_Junction.Point, s_Other.Point, s_Limit) <= s_Limit then
						table.remove(s_Entry.Edges, l_Index)
						local s_Back = self._Nodes[l_Edge.To].Edges
						for l_Back = #s_Back, 1, -1 do
							if s_Back[l_Back].To == l_Node and s_Back[l_Back].Path == l_Edge.Path then
								table.remove(s_Back, l_Back)
							end
						end
						s_Count = s_Count + 1
					end
				end
			end
		end
	end
	return s_Count
end

---Metres over the mesh from point to point, math.huge if more than p_Limit.
---@param p_From integer
---@param p_To integer
---@param p_Limit number
---@return number
function NavRoutes:_MeshDistance(p_From, p_To, p_Limit)
	local s_Mesh = m_NavZones:GetMesh()
	---@cast s_Mesh -nil
	local s_Cost = { [p_From] = 0.0 }
	local s_Heap = m_Heap.New()
	m_Heap.Push(s_Heap, 0.0, p_From)
	while s_Heap.Size > 0 do
		local s_Distance, s_Current = m_Heap.Pop(s_Heap)
		if s_Current == p_To then
			return s_Distance
		end
		if s_Distance <= s_Cost[s_Current] and s_Distance <= p_Limit then
			local s_Neighbours = s_Mesh.Neighbours[s_Current]
			for l_Index = 1, #s_Neighbours do
				local l_Edge = s_Neighbours[l_Index]
				local s_Next = s_Distance + l_Edge.Cost
				if not l_Edge.Removed and not l_Edge.Against and s_Next < (s_Cost[l_Edge.To] or math.huge) then
					s_Cost[l_Edge.To] = s_Next
					m_Heap.Push(s_Heap, s_Next, l_Edge.To)
				end
			end
		end
	end
	return math.huge
end

-- =============================================
-- Queries
-- =============================================

---Whether the bots find their way over the mesh and the paths.
---@return boolean
function NavRoutes:IsActive()
	return m_NavZones:GetMesh() ~= nil
end

---Whether the path is part of the routes (a path soldiers walk or a road, on a level with a mesh).
---@param p_PathIndex integer|nil
---@return boolean
function NavRoutes:IsRoutePath(p_PathIndex)
	self:_Ensure()
	return p_PathIndex ~= nil and self._Around[p_PathIndex] ~= nil
end

---Whether the routes guide a bot on the path to the objective (Step, Direction).
---@param p_PathIndex integer|nil
---@param p_Objective string|nil
---@return boolean
function NavRoutes:Guides(p_PathIndex, p_Objective)
	return self:IsRoutePath(p_PathIndex) and self:Knows(p_Objective)
end

---Where the bots with this objective go on the mesh: the points of its zone, else the junctions of its paths (a
---vehicle-path with its name). nil if the mesh has neither.
---@param p_Objective string|nil
---@return NavTarget|nil
function NavRoutes:Target(p_Objective)
	self:_Ensure()
	local s_Mesh = m_NavZones:GetMesh()
	if p_Objective == nil or p_Objective == '' or s_Mesh == nil then
		return nil
	end
	local s_Action = g_GameDirector ~= nil and g_GameDirector:GetActionTarget(p_Objective) or nil
	if s_Action ~= nil then
		local s_ActionTarget = self:_ActionTarget(p_Objective, s_Action)
		if s_ActionTarget ~= nil then
			return s_ActionTarget
		end
		-- A flag away from the mesh (carried, dropped between the bases): the base it is taken or comes back to.
		if s_Action.Kind == 'flag' then
			return self:Target(g_GameDirector:GetFlagBase(p_Objective))
		end
	end
	local s_Known = self._Targets[p_Objective]
	if s_Known == nil then
		s_Known = false
		local s_Zone = m_NavZones:GetZone(p_Objective)
		if s_Zone ~= nil and #s_Zone.Inside > 0 then
			s_Known = { Zone = s_Zone, Points = s_Zone.Inside }
		else
			local s_Points = {}
			local s_Junctions = {}
			for l_Index = 1, #s_Mesh.Junctions do
				local l_Junction = s_Mesh.Junctions[l_Index]
				local s_First = l_Junction.Waypoint and m_NodeCollection:GetFirst(l_Junction.Waypoint.PathIndex)
				local s_Data = type(s_First) == 'table' and s_First.Data or nil
				if s_Data ~= nil and table.has(s_Data.Objectives or {}, p_Objective) and s_Junctions[l_Junction.Point] == nil then
					s_Points[#s_Points + 1] = l_Junction.Point
					s_Junctions[l_Junction.Point] = l_Junction
				end
			end
			if #s_Points > 0 then
				s_Known = { Points = s_Points, Junctions = s_Junctions }
			end
		end
		self._Targets[p_Objective] = s_Known
	end
	return s_Known or nil
end

-- Rays from a point next to an MCOM to where the soldier stands to arm it: at these heights above both. A hit this close
-- to the spot is the MCOM itself.
local SIGHT_HEIGHTS = { 0.6, 1.2 }
local SIGHT_TOLERANCE = 0.8
-- The floor on the way there: looked for every so many metres, this far below the straight line at most.
local GROUND_STEP = 0.75
local GROUND_BELOW = 2.5

---Whether the way from the point straight to the spot is free (rays at knee and chest height).
---@param p_From Vec3
---@param p_To Vec3
---@return boolean
---@return boolean true if blocked, but only by something bullets go through at both heights (a glass door, boards:
---Bot:_TryBreach shoots it away)
local function _InSight(p_From, p_To)
	local s_Flags = RayCastFlags.DontCheckCharacter | RayCastFlags.DontCheckRagdoll | RayCastFlags.DontCheckWater
	---@cast s_Flags RayCastFlags
	---@type MaterialFlags|integer
	local s_NoMaterialFlags = 0
	local s_Free = true
	local s_Breachable = true
	for _, l_Height in ipairs(SIGHT_HEIGHTS) do
		local s_To = Vec3(p_To.x, p_To.y + l_Height, p_To.z)
		local s_Hit = RaycastManager:CollisionRaycast(Vec3(p_From.x, p_From.y + l_Height, p_From.z), s_To, 1,
			s_NoMaterialFlags, s_Flags)[1]
		if s_Hit ~= nil and s_Hit.position:Distance(s_To) > SIGHT_TOLERANCE then
			s_Free = false
			if s_Hit.material == nil or not s_Hit.material:Is('MaterialContainerPair')
				or (MaterialContainerPair(s_Hit.material).flagsAndIndex & MaterialFlags.MfPenetrable) == 0 then
				s_Breachable = false
			end
		end
	end
	return s_Free, not s_Free and s_Breachable
end

---Whether there is a floor all the way straight to the spot. A point can see the MCOM through the windows of two houses
---(XP1_003 Squad Rush: all attackers went up into the wrong one).
---@param p_From Vec3
---@param p_To Vec3
---@return boolean
local function _HasGround(p_From, p_To)
	local s_Flags = RayCastFlags.DontCheckCharacter | RayCastFlags.DontCheckRagdoll | RayCastFlags.DontCheckWater
	---@cast s_Flags RayCastFlags
	---@type MaterialFlags|integer
	local s_NoMaterialFlags = 0
	local s_Count = math.floor(p_From:Distance(p_To) / GROUND_STEP)
	for l_Index = 1, s_Count - 1 do
		local s_Share = l_Index / s_Count
		local s_X, s_Z = p_From.x + (p_To.x - p_From.x) * s_Share, p_From.z + (p_To.z - p_From.z) * s_Share
		local s_Y = p_From.y + (p_To.y - p_From.y) * s_Share
		if RaycastManager:CollisionRaycast(Vec3(s_X, s_Y + SIGHT_HEIGHTS[1], s_Z), Vec3(s_X, s_Y - GROUND_BELOW, s_Z), 1,
				s_NoMaterialFlags, s_Flags)[1] == nil then
			return false
		end
	end
	return true
end

---An objective that is gone for good (a vehicle destroyed or unspawned, "vehicle <id>"): its targets and fields go as
---well. Each vehicle that spawns has a new name, kept they added up over a long round (a field holds every point of
---the mesh).
---@param p_Objective string
function NavRoutes:Forget(p_Objective)
	for _, l_Cache in ipairs({ self._Targets, self._ActionTargets }) do
		local s_Known = l_Cache[p_Objective]
		if s_Known then
			self:_ForgetFields(s_Known)
		end
		l_Cache[p_Objective] = nil
	end
end

---Drops the fields of the target (also those of the teams).
---@param p_Target NavTarget
function NavRoutes:_ForgetFields(p_Target)
	self._Fields[p_Target] = nil
	self._MeshFields[p_Target] = nil
	for _, l_Team in pairs(self._TeamFields) do
		l_Team.Fields[p_Target] = nil
		l_Team.MeshFields[p_Target] = nil
	end
end

---The target of an objective that is done on the mesh: the points next to the vehicle or the MCOM (in the zone of the
---MCOM, closest to where the soldier stands). Again when the vehicle moved.
---@param p_Objective string
---@param p_Action table
---@return NavTarget|nil
function NavRoutes:_ActionTarget(p_Objective, p_Action)
	local s_Known = self._ActionTargets[p_Objective]
	-- Anew when connections were removed as well: a point next to it can be cut off now. Also a search that found
	-- nothing is kept (a vehicle away from the mesh, which only covers the objectives and spawns): before, it ran again
	-- on every call, over all points of the mesh.
	if s_Known and s_Known.Topology == m_NavZones:GetTopology()
		and s_Known.Position:Distance(p_Action.Position) < ACTION_MOVED then
		if s_Known.Miss then
			return nil
		end
		s_Known.Action = p_Action
		return s_Known
	end
	if s_Known then
		self:_ForgetFields(s_Known)
	end

	local s_Mesh = m_NavZones:GetMesh()
	---@cast s_Mesh -nil
	local s_From = p_Action.Stand or p_Action.Position
	local s_FromX, s_FromY, s_FromZ = s_From.x, s_From.y, s_From.z
	local s_Candidates = {}
	-- An MCOM in a room the mesh doesn't reach into (behind walls): the points up to ACTION_RANGE_MCOM_FAR then.
	local s_Ranges = p_Action.Kind == 'mcom' and { ACTION_RANGE_MCOM, ACTION_RANGE_MCOM_FAR }
		or { ACTION_RANGE, ACTION_RANGE_FAR }
	-- The points of the zone of the MCOM, else the ones in the cells of the grid around the vehicle.
	local s_Pool = p_Action.Zone ~= nil and p_Action.Zone.Inside
		or m_NavZones:PointsAround(s_Mesh, s_From, s_Ranges[#s_Ranges])
	for _, l_Range in ipairs(s_Ranges) do
		local s_Floor = l_Range > ACTION_RANGE and ACTION_FLOOR_FAR or ACTION_FLOOR
		for l_Index = 1, #s_Pool do
			local l_Point = s_Pool[l_Index]
			local s_MeshPoint = s_Mesh.Points[l_Point]
			local s_DeltaX = s_MeshPoint.X - s_FromX
			local s_DeltaZ = s_MeshPoint.Z - s_FromZ
			local s_Distance = math.sqrt(s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ)
			-- Not on an island of the mesh (a point in a room the bots can't get into over the mesh).
			-- On the floor of the vehicle or the MCOM: for an MCOM not above it (a floor or rubble over it, the soldier
			-- interacted from up there in vain, XP4_Rubble MCOM 2).
			local s_Height = s_MeshPoint.Y - s_FromY
			local s_OnFloor = p_Action.Kind == 'mcom' and s_Height <= ACTION_MCOM_ABOVE and s_Height >= -ACTION_MCOM_BELOW
				or p_Action.Kind ~= 'mcom' and math.abs(s_Height) <= s_Floor
			if s_Distance <= l_Range and s_OnFloor
				and (s_Mesh.PartSize[s_Mesh.Part[l_Point]] or 0) >= ACTION_MIN_PART then
				s_Candidates[#s_Candidates + 1] = { l_Point, s_Distance }
			end
		end
		if #s_Candidates > 0 then
			break
		end
	end
	table.sort(s_Candidates, function(p_A, p_B) return p_A[2] < p_B[2] end)
	local s_Points = {}
	local s_Breachable = {}
	for l_Index = 1, #s_Candidates do
		if #s_Points >= ACTION_POINTS then
			break
		end
		local l_Point = s_Candidates[l_Index][1]
		-- An MCOM: only points the soldier walks up to it from straight (the closest one can be behind the wall of the
		-- room it stands in, the bot ran against the wall).
		local s_InSight, s_Breach = true, false
		if p_Action.Kind == 'mcom' then
			s_InSight, s_Breach = _InSight(s_Mesh.Points[l_Point].Position, s_From)
			if (s_InSight or s_Breach) and not _HasGround(s_Mesh.Points[l_Point].Position, s_From) then
				s_InSight, s_Breach = false, false
			end
		end
		if s_InSight then
			s_Points[#s_Points + 1] = l_Point
		elseif s_Breach and #s_Breachable < ACTION_POINTS then
			s_Breachable[#s_Breachable + 1] = l_Point
		end
	end
	-- None in sight (an MCOM in a room behind glass doors, Subway MCOM 7): the ones with only something to shoot away in
	-- between (Bot:_ZoneAction breaches it), else the closest ones anyway. A wrong way is better than none.
	if #s_Points == 0 and #s_Breachable > 0 then
		s_Points = s_Breachable
	elseif #s_Points == 0 then
		for l_Index = 1, math.min(ACTION_POINTS, #s_Candidates) do
			s_Points[#s_Points + 1] = s_Candidates[l_Index][1]
		end
	end
	local s_Target = { Miss = true, Topology = m_NavZones:GetTopology(), Position = p_Action.Position:Clone() }
	if #s_Points > 0 then
		s_Target = { Zone = p_Action.Zone, Points = s_Points, Action = p_Action, Topology = s_Target.Topology,
			Position = s_Target.Position }
	end
	self._ActionTargets[p_Objective] = s_Target
	return not s_Target.Miss and s_Target or nil
end

---Metres over the mesh alone from the point to the objective (its target points), nil where the mesh doesn't lead
---there.
---@param p_Point integer
---@param p_Objective string
---@return number|nil
function NavRoutes:MeshCost(p_Point, p_Objective)
	local s_Target = self:Target(p_Objective)
	if s_Target == nil then
		return nil
	end
	return self:_MeshField(s_Target)[p_Point]
end

---Whether MeshCost is known without a search. If not, it is measured in the background.
---@param p_Objective string
---@return boolean
function NavRoutes:MeshCostReady(p_Objective)
	local s_Target = self:Target(p_Objective)
	return s_Target ~= nil and self:_Prepared(self._MeshFields, s_Target, self._SolveMeshField)
end

---Whether bots get to the objective over the mesh and the paths (Target).
---@param p_Objective string|nil
---@return boolean
function NavRoutes:Knows(p_Objective)
	return self:Target(p_Objective) ~= nil
end

-- A search on a part of the mesh with at most this many points (an island, a ship) is quick enough at once.
local SMALL_PART = 1000

---The point of the target in the part of the mesh, closest to the position. nil if none is in it.
---@param p_Target NavTarget
---@param p_Part integer|nil
---@param p_Position Vec3
---@return integer|nil, number
local function _TargetIn(p_Target, p_Part, p_Position)
	local s_Mesh = m_NavZones:GetMesh()
	---@cast s_Mesh -nil
	local s_Best = nil
	local s_BestDistance = math.huge
	for l_Index = 1, #p_Target.Points do
		local l_Point = p_Target.Points[l_Index]
		if s_Mesh.Part[l_Point] == p_Part then
			local s_Distance = p_Position:Distance(s_Mesh.Points[l_Point].Position)
			if s_Distance < s_BestDistance then
				s_Best = l_Point
				s_BestDistance = s_Distance
			end
		end
	end
	return s_Best, s_BestDistance
end

---Whether a way leads from the point of the mesh to the objective (as Next). Without a search if possible (the core of
---the mesh, a field that is there already): the GameDirector asks for many bots and objectives in one frame. When a
---stage of MP_013 rush fell, the searches took 230-380 ms at once.
---@param p_Point integer
---@param p_Objective string
---@param p_Seed? number
---@param p_Team? TeamId|integer
---@param p_Later? boolean never searches at once: nil as long as the field isn't measured
---@return boolean|nil
function NavRoutes:Reaches(p_Point, p_Objective, p_Seed, p_Team, p_Later)
	if self:ReachesInCore(p_Point, p_Objective) then
		return true
	end
	local s_Target = self:Target(p_Objective)
	if s_Target == nil then
		return false
	end
	local s_Field = self:_ReadyField(s_Target, p_Objective)
	if s_Field ~= nil then
		return s_Field.Mesh[p_Point] ~= nil
	end
	if p_Later then
		-- From the ship to the boats next to it: at once.
		local s_Mesh = m_NavZones:GetMesh()
		---@cast s_Mesh -nil
		local s_Part = s_Mesh.Part[p_Point]
		local s_Action = s_Target.Action
		local s_Direct = s_Action ~= nil and (s_Mesh.PartSize[s_Part] or 0) <= SMALL_PART
			and _TargetIn(s_Target, s_Part, s_Action.Stand or s_Action.Position) or nil
		if s_Direct and m_NavZones:Route(s_Mesh, p_Point, s_Direct) ~= nil then
			return true
		end
		return nil
	end
	return self:Next(p_Point, p_Objective, p_Seed, p_Team) ~= nil
end

---The plain field to the target if it is measured already. Until then it is measured in the background, and for
---something to do in a zone (an MCOM) the field to the zone is good enough.
---@param p_Target NavTarget
---@param p_Objective string
---@return { Mesh: table<integer, number>, Node: table<integer, number> }|nil
function NavRoutes:_ReadyField(p_Target, p_Objective)
	if self:_Prepared(self._Fields, p_Target, self._SolveField) then
		return self:_Field(p_Target)
	end
	local s_Zone = p_Target.Action ~= nil and self._Targets[p_Objective] or nil
	if s_Zone ~= nil and s_Zone ~= p_Target and self:_Prepared(self._Fields, s_Zone, self._SolveField) then
		return self:_Field(s_Zone)
	end
	return nil
end

---Whether the point and the objective are in the core of the mesh: a way leads there, without a search.
---@param p_Point integer
---@param p_Objective string
---@return boolean
function NavRoutes:ReachesInCore(p_Point, p_Objective)
	local s_Target = self:Target(p_Objective)
	if s_Target ~= nil and m_NavZones:IsCore(p_Point) then
		for l_Index = 1, #s_Target.Points do
			if m_NavZones:IsCore(s_Target.Points[l_Index]) then
				return true
			end
		end
	end
	return false
end

-- Share of the bots (per life, by their seed) that avoid where their team was killed lately (NavZones:GetDanger): the
-- others still take the shortest way, the attack goes on there as well.
local CAUTIOUS_SHARE = 0.75

---The danger the bot weighs on its way: the metres per point of the mesh where its team was killed lately
---(NavZones:GetDanger), for CAUTIOUS_SHARE of the lives. nil: none, the shortest way.
---@param p_Seed number|nil
---@param p_Team TeamId|integer|nil
---@return table<integer, number>|nil
function NavRoutes:Danger(p_Seed, p_Team)
	if p_Seed == nil or p_Team == nil then
		return nil
	end
	local s_Hash = math.sin(p_Seed * 91.3458 + 17.17) * 47453.5453
	if s_Hash - math.floor(s_Hash) >= CAUTIOUS_SHARE then
		return nil
	end
	return m_NavZones:GetDanger(p_Team)
end

---The caches of the fields: those of the team while its bot weighs the danger (p_Danger), else the plain ones.
---@param p_Team TeamId|integer|nil
---@param p_Danger table<integer, number>|nil
---@return table fields, table mesh fields
function NavRoutes:_Caches(p_Team, p_Danger)
	if p_Danger == nil or p_Team == nil then
		return self._Fields, self._MeshFields
	end
	local s_Team = self._TeamFields[p_Team]
	if s_Team == nil then
		s_Team = { Fields = {}, MeshFields = {} }
		self._TeamFields[p_Team] = s_Team
	end
	return s_Team.Fields, s_Team.MeshFields
end

---The costs of the points as an array: less than half the memory of a table filled in the order of the search.
---@param p_Costs table<integer, number>
---@param p_Count integer the points of the mesh
---@return table<integer, number>
local function _AsArray(p_Costs, p_Count)
	local s_Result = {}
	for l_Point = 1, p_Count do
		s_Result[l_Point] = p_Costs[l_Point]
	end
	return s_Result
end

---The metres over the mesh alone from every point to the target (the closest of its points), nil where the mesh
---doesn't lead there. Anew when connections were removed; with the danger of the team (p_Danger, its points cost more)
---also when that changed, at most every FIELD_REFRESH seconds.
---@param p_Target NavTarget
---@param p_Team? TeamId|integer
---@param p_Danger? table<integer, number> NavRoutes:Danger of the bot
---@return table<integer, number>
function NavRoutes:_MeshField(p_Target, p_Team, p_Danger)
	local s_Topology = m_NavZones:GetTopology()
	local _, s_Cache = self:_Caches(p_Team, p_Danger)
	local s_DangerVersion = p_Danger ~= nil and m_NavZones:GetDangerVersion() or nil
	local s_Now = SharedUtils:GetTime()
	local s_Known = s_Cache[p_Target]
	if s_Known == nil and p_Danger ~= nil then
		-- The first time with the danger: the plain one until it is measured.
		s_Known = { Topology = s_Topology, Danger = -1, Time = -math.huge, Cost = self:_MeshField(p_Target) }
		s_Cache[p_Target] = s_Known
	end
	if s_Known ~= nil and not s_Known.Pending then
		if (s_Known.Topology ~= s_Topology or s_Known.Danger ~= s_DangerVersion) and s_Now - s_Known.Time >= FIELD_REFRESH then
			self:_Rebuild(s_Cache, p_Target, self._SolveMeshField, p_Danger)
		end
		return s_Known.Cost
	end
	s_Known = self:_SolveMeshField(p_Target, p_Danger, m_NavZones.m_InPieces)
	s_Cache[p_Target] = s_Known
	return s_Known.Cost
end

---@param p_Target NavTarget
---@param p_Danger table<integer, number>|nil
---@param p_Pieces boolean in a coroutine (_Rebuild)
---@return table
function NavRoutes:_SolveMeshField(p_Target, p_Danger, p_Pieces)
	local s_Topology = m_NavZones:GetTopology()
	local s_DangerVersion = p_Danger ~= nil and m_NavZones:GetDangerVersion() or nil
	local s_Now = SharedUtils:GetTime()
	local s_Mesh = m_NavZones:GetMesh()
	---@cast s_Mesh -nil
	local s_Cost = {}
	local s_Heap = m_Heap.New()
	for l_Index = 1, #p_Target.Points do
		local l_Point = p_Target.Points[l_Index]
		s_Cost[l_Point] = 0.0
		m_Heap.Push(s_Heap, 0.0, l_Point)
	end
	local s_Steps = 0
	while s_Heap.Size > 0 do
		s_Steps = s_Steps + 1
		if p_Pieces and s_Steps % FIELD_PIECE == 0 then
			coroutine.yield()
		end
		local s_Distance, s_Current = m_Heap.Pop(s_Heap)
		if s_Distance <= s_Cost[s_Current] then
			local s_Neighbours = s_Mesh.Neighbours[s_Current]
			for l_Index = 1, #s_Neighbours do
				local l_Edge = s_Neighbours[l_Index]
				local s_Next = s_Distance + l_Edge.Cost + (p_Danger ~= nil and p_Danger[l_Edge.To] or 0.0)
				if not l_Edge.Removed and not l_Edge.OneWay and s_Next < (s_Cost[l_Edge.To] or math.huge) then
					s_Cost[l_Edge.To] = s_Next
					m_Heap.Push(s_Heap, s_Next, l_Edge.To)
				end
			end
		end
	end
	return { Topology = s_Topology, Danger = s_DangerVersion, Time = s_Now, Cost = _AsArray(s_Cost, #s_Mesh.Points) }
end

---A field is out of date (the danger or a penalty changed): builds it anew in the background, FIELD_PIECE steps per
---frame, the bots use the old one until it is done. All at once it took up to 40 ms on a mesh of 4000 points.
---@param p_Cache table target -> field
---@param p_Target NavTarget
---@param p_Solve function _SolveField or _SolveMeshField
---@param p_Danger table<integer, number>|nil
function NavRoutes:_Rebuild(p_Cache, p_Target, p_Solve, p_Danger)
	local s_Known = p_Cache[p_Target]
	if not s_Known.Building then
		s_Known.Building = true
		self._Builds[#self._Builds + 1] = {
			Cache = p_Cache,
			Target = p_Target,
			Old = s_Known,
			Run = coroutine.create(function() return p_Solve(self, p_Target, p_Danger, true) end),
		}
	end
end

---Measures the field of a target for the first time, in the background. False until it is there.
---@param p_Cache table target -> field
---@param p_Target NavTarget
---@param p_Solve function _SolveField or _SolveMeshField
---@return boolean
function NavRoutes:_Prepared(p_Cache, p_Target, p_Solve)
	if p_Cache[p_Target] == nil then
		p_Cache[p_Target] = { Pending = true }
		self:_Rebuild(p_Cache, p_Target, p_Solve, nil)
	end
	return not p_Cache[p_Target].Pending
end

---The fields of all zones, before the bots ask for them (once the first one asked: the waypoints are loaded then): at the start of a stage it took 100 ms at once.
function NavRoutes:_PrepareZones()
	if self._ZonesPrepared or not self:IsActive() then
		return
	end
	self._ZonesPrepared = true
	for l_Name in pairs(m_NavZones:GetZones()) do
		local s_Zone = m_NavZones:GetZone(l_Name)
		if s_Zone ~= nil and #s_Zone.Inside > 0 then
			-- Not Target(): that is the vehicle or the MCOM itself while there is something to do.
			self._Targets[l_Name] = self._Targets[l_Name] or { Zone = s_Zone, Points = s_Zone.Inside }
			self:_Prepared(self._Fields, self._Targets[l_Name], self._SolveField)
			self:_Prepared(self._MeshFields, self._Targets[l_Name], self._SolveMeshField)
		end
	end
end

---The fields being built (_Rebuild), one piece per frame.
function NavRoutes:OnEngineUpdate()
	m_NavZones:OnEngineUpdate()
	-- Another mesh or none (the level changes): the fields start anew (_Ensure).
	if self._Version ~= m_NavZones:GetVersion() then
		self._Builds = {}
		self._Searches = {}
		return
	end
	self:_RunSearches()
	self:_PrepareZones()
	self:_BuildPiece()
	if #self._Builds > FIELD_QUEUE then
		self:_BuildPiece()
	end
end

---Searches the way of the bot to its objective (Next, then the route there) in the background, a few milliseconds per
---frame for all bots together. At once a search took up to 80 ms on a big mesh, and many bots search in the same frame
---when a stage begins. Used as long as it is the one the bot waits for (BotZoneState.Search).
---@param p_Bot Bot on the mesh
---@param p_Avoid integer|nil as Next
---@param p_Used table<NavZoneJunction, boolean>|nil as Next
---@return NavSearch
function NavRoutes:Search(p_Bot, p_Avoid, p_Used)
	local s_Search = { Bot = p_Bot, Point = p_Bot.m_Zone.Point, Objective = p_Bot._Objective, Avoid = p_Avoid, Used = p_Used,
		Time = SharedUtils:GetTime(), Done = false }
	self._Searches[#self._Searches + 1] = {
		Search = s_Search,
		Run = coroutine.create(function() self:_SearchWay(s_Search) end),
	}
	return s_Search
end

---@param p_Search NavSearch
function NavRoutes:_SearchWay(p_Search)
	local s_Bot = p_Search.Bot
	local s_Seed, s_Team = s_Bot.m_RouteSeed, s_Bot.m_Player.teamId
	local s_Next = self:Next(p_Search.Point, p_Search.Objective, s_Seed, s_Team, p_Search.Avoid, p_Search.Used)
	p_Search.Next = s_Next
	if s_Next == nil then
		return
	end
	local s_Goal = s_Next.Exit ~= nil and s_Next.Exit.Point or s_Next.Point
	-- In the zone already: the bot chooses a goal there (Bot:_ZoneNewGoal).
	if s_Goal == nil or (s_Next.Action == nil and s_Next.Zone ~= nil and s_Next.Zone.InsideSet[p_Search.Point]) then
		return
	end
	local s_Mesh = m_NavZones:GetMesh()
	---@cast s_Mesh -nil
	local s_Route = m_NavZones:Route(s_Mesh, p_Search.Point, s_Goal, s_Seed, self:Danger(s_Seed, s_Team), nil,
		m_NavZones:GetTrail(s_Team))
	p_Search.Route = s_Route
	-- At once, not when the bot sets off: the next one in the queue takes another way.
	if s_Route ~= nil then
		m_NavZones:MarkTrail(s_Mesh, s_Route, s_Team, s_Seed)
	end
end

---The searches of the bots, until the time of this frame is used up.
function NavRoutes:_RunSearches()
	local s_Queue = self._Searches
	if #s_Queue == 0 then
		return
	end
	local s_End = SharedUtils:GetTimeNS()
		+ math.min(SEARCH_TIME + #s_Queue // SEARCH_QUEUE, SEARCH_TIME_MAX) * 1000000
	repeat
		local s_First = s_Queue[1]
		local s_Search = s_First.Search
		local s_State = s_Search.Bot.m_Zone
		-- Not for a bot that is dead, left the mesh or has another objective by now.
		if s_State ~= nil and s_State.Search == s_Search and s_Search.Bot.m_Player ~= nil then
			m_NavZones.m_InPieces = true
			local s_Ok, s_Error = coroutine.resume(s_First.Run)
			m_NavZones.m_InPieces = false
			if not s_Ok then
				m_Logger:Error('search: ' .. tostring(s_Error))
				-- The bot searches itself then.
				s_State.Search = nil
			end
			s_Search.Done = s_Ok and coroutine.status(s_First.Run) == 'dead'
			if s_Ok and not s_Search.Done then
				goto continue
			end
		end
		table.remove(s_Queue, 1)
		::continue::
	until #s_Queue == 0 or SharedUtils:GetTimeNS() >= s_End
end

---One piece of the first field in the queue.
function NavRoutes:_BuildPiece()
	local s_Build = self._Builds[1]
	if s_Build == nil then
		return
	end
	local s_Ok, s_Field = true, nil
	-- Not if the target was dropped or its field solved anew meanwhile.
	if s_Build.Cache[s_Build.Target] == s_Build.Old then
		s_Ok, s_Field = coroutine.resume(s_Build.Run)
		if s_Ok and s_Field == nil then
			return
		end
	end
	table.remove(self._Builds, 1)
	if not s_Ok then
		m_Logger:Error('field: ' .. tostring(s_Field))
		s_Build.Cache[s_Build.Target] = nil
	elseif s_Field ~= nil then
		s_Build.Cache[s_Build.Target] = s_Field
	end
end

---The metres from every point of the mesh and every node of the paths to the target, over both (given-up connections
---and exits cost more, removed connections don't lead on). Anew when that changed, at most every FIELD_REFRESH seconds.
---Mesh: point -> metres, Node: node -> metres. With the danger of the team (p_Danger): its points of the mesh cost more.
---@param p_Target NavTarget
---@param p_Team? TeamId|integer
---@param p_Danger? table<integer, number> NavRoutes:Danger of the bot
---@return { Mesh: table<integer, number>, Node: table<integer, number> }
function NavRoutes:_Field(p_Target, p_Team, p_Danger)
	self:_Decay()
	local s_Topology = m_NavZones:GetTopology()
	local s_Now = SharedUtils:GetTime()
	local s_MeshPenalties = m_NavZones:GetPenalties()
	local s_Cache = self:_Caches(p_Team, p_Danger)
	local s_DangerVersion = p_Danger ~= nil and m_NavZones:GetDangerVersion() or nil
	local s_Known = s_Cache[p_Target]
	if s_Known == nil and p_Danger ~= nil then
		-- The first time with the danger: the plain one until it is measured.
		local s_Plain = self:_Field(p_Target)
		s_Known = { Danger = -1, Time = -math.huge, Mesh = s_Plain.Mesh, Node = s_Plain.Node }
		s_Cache[p_Target] = s_Known
	end
	if s_Known ~= nil and not s_Known.Pending then
		if (s_Known.Topology ~= s_Topology or s_Known.Penalties ~= self._PenaltyVersion
				or s_Known.MeshPenalties ~= s_MeshPenalties or s_Known.Danger ~= s_DangerVersion)
			and s_Now - s_Known.Time >= FIELD_REFRESH then
			self:_Rebuild(s_Cache, p_Target, self._SolveField, p_Danger)
		end
		return s_Known
	end
	s_Known = self:_SolveField(p_Target, p_Danger, m_NavZones.m_InPieces)
	s_Cache[p_Target] = s_Known
	return s_Known
end

---@param p_Target NavTarget
---@param p_Danger table<integer, number>|nil
---@param p_Pieces boolean in a coroutine (_Rebuild)
---@return table
function NavRoutes:_SolveField(p_Target, p_Danger, p_Pieces)
	local s_Topology = m_NavZones:GetTopology()
	local s_Now = SharedUtils:GetTime()
	local s_MeshPenalties = m_NavZones:GetPenalties()
	local s_Penalties = self._PenaltyVersion
	local s_DangerVersion = p_Danger ~= nil and m_NavZones:GetDangerVersion() or nil
	local s_Mesh = m_NavZones:GetMesh()
	---@cast s_Mesh -nil
	local s_MeshCost = {}
	local s_NodeCost = {}
	-- Values: the point for the mesh, -node for the nodes.
	local s_Heap = m_Heap.New()
	for l_Index = 1, #p_Target.Points do
		local l_Point = p_Target.Points[l_Index]
		s_MeshCost[l_Point] = 0.0
		m_Heap.Push(s_Heap, 0.0, l_Point)
	end

	local function _ToNode(p_Node, p_Cost)
		if p_Cost < (s_NodeCost[p_Node] or math.huge) then
			s_NodeCost[p_Node] = p_Cost
			m_Heap.Push(s_Heap, p_Cost, -p_Node)
		end
	end

	local s_Steps = 0
	while s_Heap.Size > 0 do
		s_Steps = s_Steps + 1
		if p_Pieces and s_Steps % FIELD_PIECE == 0 then
			coroutine.yield()
		end
		local s_Cost, s_Id = m_Heap.Pop(s_Heap)
		if s_Id > 0 then
			if s_Cost <= s_MeshCost[s_Id] then
				local s_Neighbours = s_Mesh.Neighbours[s_Id]
				for l_Index = 1, #s_Neighbours do
					local l_Edge = s_Neighbours[l_Index]
					local s_Next = s_Cost + l_Edge.Cost + (l_Edge.Penalty or 0.0) + (p_Danger ~= nil and p_Danger[l_Edge.To] or 0.0)
					-- The costs to get to the target: not up a jump down (OneWay: only from here to there).
					if not l_Edge.Removed and not l_Edge.OneWay and s_Next < (s_MeshCost[l_Edge.To] or math.huge) then
						s_MeshCost[l_Edge.To] = s_Next
						m_Heap.Push(s_Heap, s_Next, l_Edge.To)
					end
				end
				-- From the waypoint of a junction onto the mesh here (entries bots didn't get onto the mesh at cost more).
				local s_Junctions = self._JunctionNodes[s_Id]
				if s_Junctions ~= nil then
					for l_Index = 1, #s_Junctions do
						local l_Node = s_Junctions[l_Index]
						local s_JunctionNode = self._Nodes[l_Node]
						_ToNode(l_Node,
							s_Cost + s_JunctionNode.JunctionCost + (self._EntryPenalty[s_JunctionNode.Junction] or 0.0))
					end
				end
			end
		else
			local s_Node = -s_Id
			if s_Cost <= s_NodeCost[s_Node] then
				local s_NodeEntry = self._Nodes[s_Node]
				for l_Index = 1, #s_NodeEntry.Edges do
					local l_Edge = s_NodeEntry.Edges[l_Index]
					_ToNode(l_Edge.To, s_Cost + l_Edge.Cost + (l_Edge.Penalty or 0.0))
				end
				-- From the mesh off at this junction: leaving costs (MESH_CROSSING, the exits bots didn't get to more).
				local s_Junction = s_NodeEntry.Junction
				if s_Junction ~= nil then
					local s_Next = s_Cost + s_NodeEntry.JunctionCost + MESH_CROSSING + (self._Penalty[s_Junction] or 0.0)
						+ (p_Danger ~= nil and p_Danger[s_Junction.Point] or 0.0)
					if s_Next < (s_MeshCost[s_Junction.Point] or math.huge) then
						s_MeshCost[s_Junction.Point] = s_Next
						m_Heap.Push(s_Heap, s_Next, s_Junction.Point)
					end
				end
			end
		end
	end

	return { Topology = s_Topology, Penalties = s_Penalties, MeshPenalties = s_MeshPenalties,
		Danger = s_DangerVersion, Time = s_Now, Mesh = _AsArray(s_MeshCost, #s_Mesh.Points), Node = s_NodeCost }
end

---The metres over the mesh from the point to the junction-nodes in its part, the way the bots walk there (given-up
---connections cost more, removed ones don't lead on). Kept per point until connections are removed.
---@param p_Point integer
---@param p_Reach number only the ones up to this far (metres), farther ones may be missing
---@param p_Target? NavTarget only the ones on a way to it no longer than p_Reach in all: not the ones behind the bot
---@param p_Left? table<integer, number> point -> metres from there to p_Target (_Field)
---@return table<integer, number> node -> metres
function NavRoutes:_JunctionCosts(p_Point, p_Reach, p_Target, p_Left)
	local s_Topology = m_NavZones:GetTopology()
	local s_Kind = p_Target or 'all'
	if self._JunctionCostTopology ~= s_Topology or self._JunctionCostCount >= JUNCTION_COST_CACHE then
		self._JunctionCostCache = {}
		self._JunctionCostExact = {}
		self._JunctionCostReach = {}
		self._JunctionCostCount = 0
		self._JunctionCostTopology = s_Topology
	end
	if self._JunctionCostCache[s_Kind] == nil then
		self._JunctionCostCache[s_Kind] = {}
		self._JunctionCostExact[s_Kind] = {}
		self._JunctionCostReach[s_Kind] = {}
	end
	local s_Cache = self._JunctionCostCache[s_Kind]
	local s_Exact = self._JunctionCostExact[s_Kind]
	local s_Reaches = self._JunctionCostReach[s_Kind]
	local s_Known = s_Cache[p_Point]
	if s_Known ~= nil and s_Reaches[p_Point] >= p_Reach then
		return s_Known
	end
	local s_Mesh = m_NavZones:GetMesh()
	---@cast s_Mesh -nil
	local s_Result = {}
	-- From a point next to it searched before: that way and the few metres in between. A search over a mesh of 4000 points
	-- takes about 25 ms.
	local s_Beside = s_Mesh.Neighbours[p_Point]
	for l_Index = 1, #s_Beside do
		local l_Edge = s_Beside[l_Index]
		local s_Costs = s_Exact[l_Edge.To]
		if s_Costs ~= nil and s_Reaches[l_Edge.To] >= p_Reach and l_Edge.Cost <= JUNCTION_COST_BESIDE and l_Edge.Penalty == nil
			and not l_Edge.Removed and not l_Edge.Against and not l_Edge.OneWay then
			for l_Node, l_Cost in pairs(s_Costs) do
				s_Result[l_Node] = l_Cost + l_Edge.Cost
			end
			local s_Nodes = self._JunctionNodes[p_Point] or {}
			for l_Own = 1, #s_Nodes do
				s_Result[s_Nodes[l_Own]] = 0.0
			end
			s_Cache[p_Point] = s_Result
			s_Reaches[p_Point] = p_Reach
			self._JunctionCostCount = self._JunctionCostCount + 1
			return s_Result
		end
	end
	local s_Cost = { [p_Point] = 0.0 }
	local s_Heap = m_Heap.New()
	m_Heap.Push(s_Heap, 0.0, p_Point)
	local s_Steps = 0
	while s_Heap.Size > 0 do
		s_Steps = s_Steps + 1
		if m_NavZones.m_InPieces and s_Steps % SEARCH_PIECE == 0 then
			coroutine.yield()
		end
		local s_Distance, s_Current = m_Heap.Pop(s_Heap)
		if s_Distance > p_Reach then
			break
		end
		if s_Distance <= s_Cost[s_Current]
			and (p_Left == nil or s_Distance + (p_Left[s_Current] or math.huge) <= p_Reach) then
			local s_Nodes = self._JunctionNodes[s_Current]
			if s_Nodes ~= nil then
				for l_Index = 1, #s_Nodes do
					s_Result[s_Nodes[l_Index]] = s_Distance
				end
			end
			local s_Neighbours = s_Mesh.Neighbours[s_Current]
			for l_Index = 1, #s_Neighbours do
				local l_Edge = s_Neighbours[l_Index]
				local s_Next = s_Distance + l_Edge.Cost + (l_Edge.Penalty or 0.0)
				if not l_Edge.Removed and not l_Edge.Against and s_Next < (s_Cost[l_Edge.To] or math.huge) then
					s_Cost[l_Edge.To] = s_Next
					m_Heap.Push(s_Heap, s_Next, l_Edge.To)
				end
			end
		end
	end
	s_Cache[p_Point] = s_Result
	s_Exact[p_Point] = s_Result
	s_Reaches[p_Point] = p_Reach
	self._JunctionCostCount = self._JunctionCostCount + 1
	return s_Result
end

---How many bots of the team walk each path or are on the way to it (on the mesh to its junction).
---@param p_Team TeamId|integer
---@return table<integer, integer> path -> bots
function NavRoutes:_Crowd(p_Team)
	local s_Now = SharedUtils:GetTime()
	local s_Known = self._Crowds[p_Team]
	if s_Known ~= nil and s_Now - s_Known.Time < CROWD_TIME then
		return s_Known.Count
	end
	local s_Count = {}
	local s_Bots = g_BotManager ~= nil and g_BotManager:GetBots() or {}
	for l_Index = 1, #s_Bots do
		local l_Bot = s_Bots[l_Index]
		if l_Bot.m_Player ~= nil and l_Bot.m_Player.teamId == p_Team and l_Bot.m_Player.soldier ~= nil then
			local s_State = l_Bot.m_Zone
			local s_Path = nil
			if s_State == nil then
				s_Path = l_Bot._PathIndex
			elseif s_State.Exit ~= nil and s_State.Exit.Waypoint ~= nil then
				s_Path = s_State.Exit.Waypoint.PathIndex
			end
			if s_Path ~= nil and self._Around[s_Path] ~= nil then
				s_Count[s_Path] = (s_Count[s_Path] or 0) + 1
			end
		end
	end
	self._Crowds[p_Team] = { Time = s_Now, Count = s_Count }
	return s_Count
end

---The best junction to leave the mesh at: the way there over the mesh, then on along the paths. Each bot weighs the way
---to the junction and the first stretch of the path its own way (_Spread), the rest is what the field says: a stub that
---only leads back onto the mesh never seems shorter than the way on.
---@param p_Point integer
---@param p_Field { Mesh: table<integer, number>, Node: table<integer, number> }
---@param p_Reach number metres over the mesh to the junction at most
---@param p_Seed number|nil
---@param p_Team TeamId|integer|nil
---@param p_Avoid integer|nil as Next
---@param p_Used table<NavZoneJunction, boolean>|nil as Next
---@param p_Target? NavTarget only junctions towards it, p_Reach is the whole way then (_JunctionCosts)
---@return NavZoneJunction|nil, number cost of the whole way
function NavRoutes:_BestExit(p_Point, p_Field, p_Reach, p_Seed, p_Team, p_Avoid, p_Used, p_Target)
	local s_Crowd = p_Team ~= nil and self:_Crowd(p_Team) or {}
	local s_Exit = nil
	local s_ExitCost = math.huge
	for l_Node, l_Cost in pairs(self:_JunctionCosts(p_Point, p_Reach, p_Target, p_Target ~= nil and p_Field.Mesh or nil)) do
		local s_Entry = self._Nodes[l_Node]
		local s_Path = s_Entry.Waypoint.PathIndex
		local s_Out = math.huge
		-- Only a path that leads closer to the target than the mesh does there: with the real way on crowded, a stub back
		-- onto the same part of the mesh seemed shorter (MP_013 rush, second stage: down the slope, up again and down).
		local s_Junction = p_Field.Mesh[s_Entry.Junction.Point]
		-- Not an exit the bot took a short while ago (a loop), nor back to where it came onto the mesh.
		local s_Usable = l_Node ~= p_Avoid and not (p_Used ~= nil and p_Used[s_Entry.Junction])
		for l_Index = 1, s_Usable and #s_Entry.Edges or 0 do
			local l_Edge = s_Entry.Edges[l_Index]
			local s_Rest = p_Field.Node[l_Edge.To]
			if s_Rest ~= nil and l_Edge.To ~= p_Avoid and (p_Target == nil or _Downhill(s_Rest, s_Junction)) then
				s_Out = math.min(s_Out, _Spreaded(l_Edge.Cost, p_Seed, l_Edge.Path or -l_Edge.To) + (l_Edge.Penalty or 0.0) + s_Rest)
			end
		end
		if s_Out < math.huge then
			local s_Cost = _Spreaded(l_Cost, p_Seed, s_Path) + s_Out + s_Entry.JunctionCost + MESH_CROSSING
				+ (self._Penalty[s_Entry.Junction] or 0.0) + math.min((s_Crowd[s_Path] or 0) * CROWD_COST, CROWD_MAX)
			if s_Cost < s_ExitCost then
				s_Exit = s_Entry.Junction
				s_ExitCost = s_Cost
			end
		end
	end
	return s_Exit, s_ExitCost
end

---Where to go next from the point of the mesh, for the objective: over the mesh to a point of its zone (Zone, Point),
---or to the junction of a path (Exit). nil if the objective has no target on the mesh or no route leads there.
---@param p_Point integer
---@param p_Objective string
---@param p_Seed? number the bot's: its own route among similar ones (_Spread)
---@param p_Team? TeamId|integer the bot's: away from the paths its team crowds (_Crowd)
---@param p_Avoid? integer the node of the paths the bot just came onto the mesh from: no exit back there (it went on and
---off the mesh at two junctions next to each other)
---@param p_Used? table<NavZoneJunction, boolean> exits the bot took a short while ago: not again (a loop)
---@return NavStep|nil
function NavRoutes:Next(p_Point, p_Objective, p_Seed, p_Team, p_Avoid, p_Used)
	local s_Target = self:Target(p_Objective)
	local s_Mesh = m_NavZones:GetMesh()
	if s_Target == nil or s_Mesh == nil or s_Mesh.Points[p_Point] == nil then
		return nil
	end
	local s_Danger = self:Danger(p_Seed, p_Team)
	-- To a vehicle or an MCOM on the same part of the mesh and not far round: straight over the mesh, one search for this
	-- way only. The fields below measure the ways from everywhere, for each new target (a vehicle that moved) up to 100 ms
	-- on a mesh of 5000 points.
	local s_Action = s_Target.Action
	local s_DirectCost = nil
	if s_Action ~= nil then
		local s_Direct = _TargetIn(s_Target, s_Mesh.Part[p_Point], s_Action.Stand or s_Action.Position)
		if s_Direct ~= nil then
			local s_From, s_To = s_Mesh.Points[p_Point], s_Mesh.Points[s_Direct]
			local s_Straight = math.sqrt((s_From.X - s_To.X) ^ 2 + (s_From.Z - s_To.Z) ^ 2)
			local s_Route, s_Cost = m_NavZones:Route(s_Mesh, p_Point, s_Direct, nil, s_Danger)
			s_DirectCost = s_Route ~= nil and s_Cost or nil
			-- Also a longer way, until the fields are measured (in the background): whether it is shorter over the paths.
			if s_Route ~= nil and (s_Cost <= DIRECT_FACTOR * s_Straight + DIRECT_SLACK
					or not self:_Prepared(self._Fields, s_Target, self._SolveField)) then
				return { Zone = s_Target.Zone or m_NavZones:ZoneAtPoint(s_Direct, nil), Point = s_Direct, Action = s_Action }
			end
		end
	end
	local s_Field = self:_Field(s_Target, p_Team, s_Danger)
	if s_Field.Mesh[p_Point] == nil then
		return nil
	end

	-- A junction farther than the whole way (with the spread) is not on a good way. The search over a wide mesh to all of
	-- them took 50 ms.
	local s_Reach = math.ceil((s_Field.Mesh[p_Point] * EXIT_REACH_FACTOR + EXIT_REACH_SLACK) / EXIT_REACH_STEP) * EXIT_REACH_STEP
	local s_Exit, s_ExitCost = self:_BestExit(p_Point, s_Field, s_Reach, p_Seed, p_Team, p_Avoid, p_Used, s_Target)

	-- To a vehicle, an MCOM: the point closest to it (not to the bot, that one may be behind a wall).
	local s_Towards = s_Action ~= nil and (s_Action.Stand or s_Action.Position) or s_Mesh.Points[p_Point].Position
	local s_Found = _TargetIn(s_Target, s_Mesh.Part[p_Point], s_Towards)
	local s_MeshCost = s_DirectCost
	if s_Found ~= nil and s_Action == nil then
		s_MeshCost = self:_MeshField(s_Target, p_Team, s_Danger)[p_Point]
	end
	if s_Found ~= nil and s_MeshCost ~= nil and (s_Exit == nil or _Spreaded(s_MeshCost, p_Seed, 0) <= s_ExitCost) then
		if s_Target.Action ~= nil then
			return { Zone = s_Target.Zone or m_NavZones:ZoneAtPoint(s_Found, nil), Point = s_Found, Action = s_Target.Action }
		end
		if s_Target.Zone ~= nil then
			return { Zone = s_Target.Zone, Point = s_Found }
		end
		local s_Junctions = s_Target.Junctions
		---@cast s_Junctions -nil
		return { Exit = s_Junctions[s_Found] }
	end
	if s_Exit == nil then
		-- All junctions close by are to be avoided: any other one.
		s_Exit = self:_BestExit(p_Point, s_Field, math.huge, p_Seed, p_Team, p_Avoid, p_Used)
	end
	return s_Exit ~= nil and { Exit = s_Exit } or nil
end

---What the bot does at a node of the paths on the way to the objective: Enter the mesh at the junction there, Switch
---over a link to another waypoint, or go on along the path in Direction. Not back the way it came (p_Came, the node
---before), unless there is no other way; not onto the mesh at p_NoEnter (it just left the mesh there). Node: the node of
---the waypoint (the bot keeps it as p_Came for the next one). nil if the waypoint is no node or no route leads on.
---@param p_Waypoint Waypoint
---@param p_Objective string
---@param p_Seed? number
---@param p_Came? integer
---@param p_NoEnter? integer a point of the mesh
---@param p_Avoid? boolean onto the mesh at this node only if clearly shorter, or instead of turning back
---(Bot:_BackOntoLeftPart)
---@param p_Team? TeamId|integer the bot's: away from where its team was killed lately (Danger)
---@return { Node: integer, Enter: NavZoneJunction|nil, Switch: Waypoint|nil, Direction: string|nil }|nil
---@return boolean|nil true as long as the field isn't measured (in the background: at once it took 166 ms on XP3_Desert)
function NavRoutes:Step(p_Waypoint, p_Objective, p_Seed, p_Came, p_NoEnter, p_Avoid, p_Team)
	self:_Ensure()
	local s_Node = p_Waypoint ~= nil and self._NodeOf[p_Waypoint.ID] or nil
	local s_Target = s_Node ~= nil and self:Target(p_Objective) or nil
	if s_Target == nil then
		return nil
	end
	---@cast s_Node -nil
	local s_Field = self:_ReadyField(s_Target, p_Objective)
	if s_Field == nil then
		return nil, true
	elseif self:_Prepared(self._Fields, s_Target, self._SolveField) then
		s_Field = self:_Field(s_Target, p_Team, self:Danger(p_Seed, p_Team))
	end
	local s_Entry = self._Nodes[s_Node]

	local s_Best = nil
	local s_BestCost = math.huge
	-- The way on along the paths without the spread of the bot: against the mesh (which has none). With it the mesh
	-- seemed shorter in the middle of a path the bot had just taken from it (XP3_Alborz: on and off the mesh at the
	-- junctions of parallel paths 20 m apart, back and forth for minutes).
	local s_PathCost = math.huge
	local s_Back = nil
	local s_BackCost = math.huge
	local s_Here = s_Field.Node[s_Node]
	for l_Index = 1, #s_Entry.Edges do
		local l_Edge = s_Entry.Edges[l_Index]
		local s_Rest = s_Field.Node[l_Edge.To]
		if s_Rest ~= nil then
			local s_Plain = l_Edge.Cost + (l_Edge.Penalty or 0.0) + s_Rest
			local s_Cost = _Spreaded(l_Edge.Cost, p_Seed, l_Edge.Path or -l_Edge.To) + (l_Edge.Penalty or 0.0) + s_Rest
			if l_Edge.To == p_Came then
				if s_Cost < s_BackCost then
					s_Back = l_Edge
					s_BackCost = s_Cost
				end
			else
				s_PathCost = math.min(s_PathCost, s_Plain)
				if s_Cost < s_BestCost and _Downhill(s_Rest, s_Here) then
					s_Best = l_Edge
					s_BestCost = s_Cost
				end
			end
		end
	end
	local s_Junction = s_Entry.Junction
	local s_Mesh = m_NavZones:GetMesh()
	-- Not onto the mesh where the bot just left it. Next to that (two junctions of one path end) or back onto the piece
	-- it left (p_Avoid) only if clearly shorter (NO_ENTER_SOFT_COST) or instead of turning back: XP4_Parl path 46 left
	-- the mesh at a junction 10 m from the next one, which the routes meant it to go on at (a wall between them on the
	-- mesh); turned back it walked a loop of 110 m.
	local s_Left = p_NoEnter ~= nil and s_Mesh ~= nil and s_Mesh.Points[p_NoEnter] or nil
	local s_Soft = p_Avoid == true
	if s_Junction ~= nil and s_Left ~= nil and s_Mesh.Points[s_Junction.Point] ~= nil
		and s_Mesh.Points[s_Junction.Point].Position:Distance(s_Left.Position) < NO_ENTER_RANGE then
		s_Soft = true
	end
	if s_Junction ~= nil and s_Junction.Point ~= p_NoEnter then
		local s_Rest = s_Field.Mesh[s_Junction.Point]
		if s_Rest ~= nil and (s_Best == nil or s_Entry.JunctionCost + (self._EntryPenalty[s_Junction] or 0.0) + s_Rest
				+ (s_Soft and NO_ENTER_SOFT_COST or 0.0) <= s_PathCost) then
			return { Node = s_Node, Enter = s_Junction }
		end
	end
	s_Best = s_Best or s_Back
	if s_Best == nil then
		return nil
	end
	if s_Best.Path == nil then
		local s_To = self._Nodes[s_Best.To]
		return { Node = s_Node, Switch = s_To.Waypoint, Direction = self:_NodeDirection(s_Best.To, s_Field, p_Seed, s_Node) }
	end
	return { Node = s_Node, Direction = s_Best.Direction }
end

---The direction along its path to take from a node: the cheaper of the two stretches (not back to p_Came).
---@param p_Node integer
---@param p_Field table
---@param p_Seed number|nil
---@param p_Came integer|nil
---@return string|nil
function NavRoutes:_NodeDirection(p_Node, p_Field, p_Seed, p_Came)
	local s_Entry = self._Nodes[p_Node]
	local s_Best = nil
	local s_BestCost = math.huge
	local s_Here = p_Field.Node[p_Node]
	for l_Index = 1, #s_Entry.Edges do
		local l_Edge = s_Entry.Edges[l_Index]
		local s_Rest = p_Field.Node[l_Edge.To]
		if l_Edge.Path ~= nil and l_Edge.To ~= p_Came and s_Rest ~= nil and _Downhill(s_Rest, s_Here) then
			local s_Cost = _Spreaded(l_Edge.Cost, p_Seed, l_Edge.Path) + (l_Edge.Penalty or 0.0) + s_Rest
			if s_Cost < s_BestCost then
				s_Best = l_Edge.Direction
				s_BestCost = s_Cost
			end
		end
	end
	return s_Best
end

---On a path: which way leads to the objective. 'Next' (towards the last waypoint), 'Previous' or nil if the path
---isn't part of the routes or no route leads there.
---@param p_Waypoint Waypoint
---@param p_Objective string
---@param p_Seed? number
---@param p_Team? TeamId|integer the bot's: away from where its team was killed lately (Danger)
---@param p_Later? boolean never searches at once: nil and true as long as the field isn't measured
---@return string|nil
---@return boolean|nil
function NavRoutes:Direction(p_Waypoint, p_Objective, p_Seed, p_Team, p_Later)
	self:_Ensure()
	local s_Around = p_Waypoint ~= nil and self._Around[p_Waypoint.PathIndex] or nil
	local s_Target = s_Around ~= nil and self:Target(p_Objective) or nil
	if s_Target == nil then
		return nil
	end
	---@cast s_Around -nil
	if p_Later and not self:_Prepared(self._Fields, s_Target, self._SolveField) then
		return nil, true
	end
	local s_Field = self:_Field(s_Target, p_Team, self:Danger(p_Seed, p_Team))
	local s_Index = p_Waypoint.PointIndex
	local s_Node = self._NodeOf[p_Waypoint.ID]
	if s_Node ~= nil then
		return self:_NodeDirection(s_Node, s_Field, p_Seed, nil)
	end
	local s_Key = p_Waypoint.PathIndex
	local s_Before, s_After = s_Around.Before[s_Index], s_Around.After[s_Index]
	local s_Back = s_Before ~= nil and s_Field.Node[s_Before] ~= nil
		and _Spreaded(s_Around.BeforeCost[s_Index], p_Seed, s_Key) + s_Field.Node[s_Before] or math.huge
	local s_Forward = s_After ~= nil and s_Field.Node[s_After] ~= nil
		and _Spreaded(s_Around.AfterCost[s_Index], p_Seed, s_Key) + s_Field.Node[s_After] or math.huge
	if s_Back == math.huge and s_Forward == math.huge then
		return nil
	end
	return s_Forward <= s_Back and 'Next' or 'Previous'
end

---The node the bot walks towards on its path (the next end, link or junction), for the progress-check off the mesh.
---@param p_PathIndex integer|nil
---@param p_PointIndex integer|nil
---@param p_Inverted boolean walking towards the first waypoint
---@return Waypoint|nil
---@return number|nil the way from the waypoint to it along the path (a loop: the nodes at both ends of a long stretch can
---be close to each other)
function NavRoutes:Heading(p_PathIndex, p_PointIndex, p_Inverted)
	self:_Ensure()
	local s_Around = p_PathIndex ~= nil and self._Around[p_PathIndex] or nil
	if s_Around == nil or p_PointIndex == nil then
		return nil
	end
	local s_Node = p_Inverted and s_Around.Before[p_PointIndex] or s_Around.After[p_PointIndex]
	if s_Node == nil then
		return nil
	end
	return self._Nodes[s_Node].Waypoint,
		p_Inverted and s_Around.BeforeCost[p_PointIndex] or s_Around.AfterCost[p_PointIndex]
end

---A bot got stuck on the path there (no progress off the mesh, GameDirector:_CheckProgressOffMesh): the stretch between
---the two nodes around the waypoint costs more for all bots from now on, both ways. The paths have issues no tool finds
---(a door that is closed now, a fence, a gap the recording jumped): the bots learn them during the round.
---@param p_PathIndex integer|nil
---@param p_PointIndex integer|nil
---@return boolean true if there was such a stretch
function NavRoutes:BlockStretch(p_PathIndex, p_PointIndex)
	self:_Ensure()
	local s_Around = p_PathIndex ~= nil and self._Around[p_PathIndex] or nil
	if s_Around == nil or p_PointIndex == nil then
		return false
	end
	local s_Before, s_After = s_Around.Before[p_PointIndex], s_Around.After[p_PointIndex]
	if s_Before == nil or s_After == nil or s_Before == s_After then
		return false
	end
	local s_Found = false
	for _, l_Pair in ipairs({ { s_Before, s_After }, { s_After, s_Before } }) do
		local s_Edges = self._Nodes[l_Pair[1]].Edges
		for l_Index = 1, #s_Edges do
			local l_Edge = s_Edges[l_Index]
			if l_Edge.To == l_Pair[2] and l_Edge.Path == p_PathIndex then
				l_Edge.Penalty = (l_Edge.Penalty or 0.0) + STRETCH_PENALTY
				self._PenaltyEdges[l_Edge] = true
				s_Found = true
			end
		end
	end
	if s_Found then
		self._PenaltyVersion = self._PenaltyVersion + 1
		m_Logger:Write('stretch of path ' .. p_PathIndex .. ' at ' .. p_PointIndex .. ' blocked')
	end
	return s_Found
end

---A bot that came onto the mesh at the junction didn't get from its waypoint to its point: all bots come onto the mesh
---elsewhere from now on, where there is another way.
---@param p_Junction NavZoneJunction
function NavRoutes:BlockEntry(p_Junction)
	self._EntryPenalty[p_Junction] = (self._EntryPenalty[p_Junction] or 0.0) + EXIT_PENALTY
	self._PenaltyVersion = self._PenaltyVersion + 1
	m_Logger:Write('entry at point ' .. p_Junction.Point .. ' blocked')
end

---A bot didn't get to the exit over the mesh: all bots take it less from now on.
---@param p_Junction NavZoneJunction
function NavRoutes:BlockExit(p_Junction)
	self._Penalty[p_Junction] = (self._Penalty[p_Junction] or 0.0) + EXIT_PENALTY
	self._PenaltyVersion = self._PenaltyVersion + 1
end

---Lets the penalties of stretches, entries and exits fade (PENALTY_HALF_LIFE).
function NavRoutes:_Decay()
	local s_Now = SharedUtils:GetTime()
	if self._DecayTime == nil or s_Now < self._DecayTime then
		self._DecayTime = s_Now
		return
	end
	local s_Elapsed = s_Now - self._DecayTime
	if s_Elapsed < PENALTY_DECAY_STEP then
		return
	end
	self._DecayTime = s_Now
	local s_Factor = 0.5 ^ (s_Elapsed / PENALTY_HALF_LIFE)
	local s_Changed = false
	for _, l_Penalties in ipairs({ self._Penalty, self._EntryPenalty }) do
		for l_Junction, l_Penalty in pairs(l_Penalties) do
			local s_Penalty = l_Penalty * s_Factor
			l_Penalties[l_Junction] = s_Penalty >= PENALTY_MIN and s_Penalty or nil
			s_Changed = true
		end
	end
	for l_Edge in pairs(self._PenaltyEdges) do
		local s_Penalty = (l_Edge.Penalty or 0.0) * s_Factor
		if s_Penalty >= PENALTY_MIN then
			l_Edge.Penalty = s_Penalty
		else
			l_Edge.Penalty = nil
			self._PenaltyEdges[l_Edge] = nil
		end
		s_Changed = true
	end
	if s_Changed then
		self._PenaltyVersion = self._PenaltyVersion + 1
	end
end

if g_NavRoutes == nil then
	---@type NavRoutes
	g_NavRoutes = NavRoutes()
end

return g_NavRoutes
