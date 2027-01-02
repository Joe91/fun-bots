-- Free movement on the mesh (NavZones.lua). A bot that reaches a junction of the mesh leaves the waypoints and walks the
-- mesh: in the zone of its objective from point to point, waiting a moment at each (longer and in cover when it
-- defends); else over the mesh to that zone, or to the junction of the next navigation path of its route (NavRoutes).
-- When its objective changes it decides anew where to go.

---@type NavZones
local m_NavZones = require('NavZones')
---@type NavRoutes
local m_NavRoutes = require('NavRoutes')
---@type NodeCollection
local m_NodeCollection = require('NodeCollection')
---@type PathSwitcher
local m_PathSwitcher = require('PathSwitcher')
---@type Vehicles
local m_Vehicles = require('Vehicles')
---@type DebugBridge
local m_DebugBridge = require('Debug/DebugBridge')
---@type Logger
local m_Logger = Logger('BotZoneMovement', Debug.Server.BOT)

local ZONE_REACH_POINT = 1.5     -- Horizontal metres to a point of the network (in the open, 5 m apart) that count as
local ZONE_REACH_CORNER = 1.0    -- reached, and to a corner of the way between two points (around a wall).
local ZONE_REACH_SPRINT = 1.3    -- Running, a bot reaches positions this many times as far away.
local ZONE_NARROW = 1.5          -- To a point with less clearance (a ramp, a walkway) the bot walks: running it
                                 -- overshoots the turn there and falls down.
local ZONE_STEEP = 0.8           -- A target this much higher or lower (stairs, a ramp) within ZONE_STEEP_RANGE: the bot
local ZONE_STEEP_RANGE = 6.0     -- walks as well, running it falls off the side of narrow stairs and tries again.
local ZONE_TURN_DISTANCE = 3.0   -- Closer than this to the target and turned away more than ZONE_TURN_ANGLE, the bot
local ZONE_TURN_ANGLE = 1.0      -- slows down until it faces the target: else it runs circles around it.
local ZONE_STAIR_SLOPE = 0.3     -- Stairs as well: this rise per metre between two targets, at least ZONE_STAIR_RISE (a way up a
local ZONE_STAIR_RISE = 0.25     -- staircase with a corner every 0.7 m).
local ZONE_STAIR_ROOM = 1.0      -- Less room than this beside the way up: the bot walks, running it falls off (XP1_003 MCOM 1).
local ZONE_STAIR_FALL = 0.8      -- Metres below its way there: it fell off, back to the foot (ZONE_STAIR_BACK away at most).
local ZONE_STAIR_BACK = 8.0
local ZONE_STAIR_TRIES = 2        -- Back to the foot of the same stairs this often (within ZONE_STAIR_FORGET seconds), then it is
local ZONE_STAIR_FORGET = 30.0    -- stuck there: a step it can't get up looks like a fall as well, it tried for minutes.
local ZONE_STAIR_FOOT = 0.2      -- Above the bot at most: the foot, not the first step.
local ZONE_REACH_HEIGHT = 1.5    -- Same as Registry.BOT.TARGET_HEIGHT_DISTANCE_WAYPOINT.
local ZONE_REACH_SUNKEN = 2.2    -- A point of the network up to this far above the bot: the ground there sank since it was
                                 -- measured (the hole MCOM 1 blows into the floor of MP_Subway, a crater).
local ZONE_REACH_STEEP = 0.5     -- On stairs and at both ends of them, corners and narrow points only count this close and at
local ZONE_REACH_STEEP_UP = 0.7  -- this height: a bot beside the foot of narrow stairs counted the corners above it as reached
local ZONE_REACH_STEEP_TIME = 0.8 -- and ran into their side (XP5_004 MCOM 4). After this long without progress a bit
local ZONE_REACH_STEEP_LATE = 0.7 -- farther (others stand on the landing): from 1 m it cut the corner into the wall again.
local ZONE_MIN_PROGRESS = 0.3    -- Metres closer to the target that count as progress.
local ZONE_JUMP_TIME = 1.5       -- Seconds without progress before a jump.
local ZONE_SIDESTEP_TIME = 1.0   -- Seconds without progress, more than ZONE_SIDESTEP_OFFSET metres beside the way to
local ZONE_SIDESTEP_OFFSET = 0.3 -- the target: the bot steps back onto it sideways.
local ZONE_BACK_MARGIN = 0.4     -- Back onto the way (_ZoneBackOnWay): this many metres beside its free ground,
local ZONE_BACK_AHEAD = 0.7      -- to a spot on its line this far ahead,
local ZONE_BACK_TIME = 2.0       -- not any more after this many seconds without progress.
local ZONE_JUMP_RANGE = 1.5      -- Horizontal metres before a corner where the way was recorded with a jump: jump.
local ZONE_JUMP_OVER = 0.3       -- ...over an obstacle: while it is this far (metres) below it.
local ZONE_STUCK_TIME = 4.0      -- Seconds without progress before the bot gives up this way.
local ZONE_MAX_FAILS = 3         -- Ways given up before the bot leaves the zone.
local ZONE_FORCE_RANGE = 10.0    -- Stuck on the only way between two parts of the mesh that all bots gave up a few times
local ZONE_FORCE_HEIGHT = 3.0    -- already (an obstacle the census missed): put onto its next point, this close.
local ZONE_TRAP_GIVE_UPS = 3     -- Ways given up from within ZONE_TRAP_RANGE metres of each other within ZONE_TRAP_TIME
local ZONE_TRAP_RANGE = 4.0      -- seconds: the soldier is trapped (a pit, between wrecks, stairs the mesh doesn't
local ZONE_TRAP_TIME = 25.0      -- cover) and put out (_ZoneForceAcross), else back onto its point this close:
local ZONE_TRAP_BACK_RANGE = 25.0
local ZONE_TRAP_BACK_HEIGHT = 4.0
local ZONE_MAX_GIVE_UPS = 3      -- Zones left like that in a row (no goal, no exit reached): the bot is stuck in a
                                 -- place it doesn't get out of, it respawns (as on the waypoints, Bot:_ObstacleHandling).
local ZONE_GIVE_UP_PATH = 50.0   -- Leaving after ZONE_MAX_FAILS onto the closest path only this close: farther it walks
                                 -- there straight (MP_017: 350 m, through the water), it tries from another point.
local ZONE_WAIT_ATTACK = { 1.0, 3.0 } -- Seconds at each point while capturing.
local ZONE_WAIT_DEFEND = { 5.0, 12.0 } -- Seconds at each point while defending.
local ZONE_DEFEND_COST_PER_COVER = 10.0 -- Rush defenders: metres over the mesh to the spot to disarm the MCOM that weigh
local ZONE_MATE_COST = 3.0       -- as much as one side of cover; each teammate with a goal within ZONE_MATE_RANGE metres
local ZONE_MATE_RANGE = 3.0      -- (horizontal, ZONE_MATE_HEIGHT up or down) of a point costs this much cover, twice in
local ZONE_MATE_HEIGHT = 2.0     -- narrow places (ZONE_NARROW): who waits there is in the way of the others.
local ZONE_PASSAGE_COST = 6.0    -- On stairs and in doorways as much as two teammates next to it: they have to get past there.
local ZONE_SUBOBJECTIVE_CYCLE = 1.0 -- Seconds between two checks whether the bot shall arm / disarm the MCOM.
local ZONE_WAIT_VEHICLE = { 3.0, 8.0 } -- Seconds a vehicle stands at each point.
local ZONE_WAIT_VEHICLE_HOLD = { 12.0, 30.0 } -- The same at a flag of its own team: tanks turned round there 6 to 8 times a minute.
local ZONE_GOAL_TRIES = 4        -- Random goals tried in a zone...
local ZONE_DETOUR_FACTOR = 2.0   -- ...one whose way is at most this many times the straight distance...
local ZONE_DETOUR_MIN = 40.0     -- ...or this many metres. None of them: the bot waits where it is...
local ZONE_NO_GOAL_MAX = 3       -- ...this many times in a row, then it takes the closest of them anyway (XP4_Quake:
                                 -- attackers on a floor above the MCOM, all goals a long way round, waited there).
local ZONE_FLAG_REACH = 25.0     -- Capture the flag: from the points next to a flag the soldier walks straight onto it,
local ZONE_FLAG_FLOOR = 6.0      -- this far and this much higher or lower at most (else the route to it anew).
local ZONE_FLAG_TOUCH = 0.5      -- On the flag (the game picks it up from about 2 m).
local ZONE_FLAG_SPRINT = 5.0     -- Farther than this the soldier runs.
local ZONE_FLAG_STALL = 6.0      -- Seconds without getting closer to the flag: the bot gives it up for now.
local ZONE_ARM_DISTANCE = 1.3    -- Horizontal metres to the MCOM the soldier walks up to before it interacts.
local ZONE_ARM_APPROACH = 4.0    -- Seconds at most for that, then it interacts from where it is...
local ZONE_ARM_APPROACH_MAX = 15.0 -- ...unless it still gets closer (not ZONE_ARM_STALL seconds without), up to this.
local ZONE_ARM_STALL = 1.5
local ZONE_ARM_STALL_BREACH = 1.0 -- Seconds without getting closer: shoot at what is in the way, if it can be shot away,
local ZONE_ARM_DETOUR_RANGE = 8.0 -- else, this close (horizontal metres) to the spot, walk round it (_ZoneArmDetour):
local ZONE_ARM_DETOUR_OFFSETS = { 1.0, 1.5, 2.0, 2.5, 3.0, 3.5 } -- metres to the side of the way tried,
local ZONE_ARM_DETOURS = 2       -- times at most for one action.
local ZONE_ARM_VIA_REACH = 0.6   -- Horizontal metres to the spot beside that count as reached.
local ZONE_ARM_DIRECT_RANGE = 15.0 -- This close (horizontal metres) and level (ZONE_ARM_DIRECT_HEIGHT) with nothing in
local ZONE_ARM_DIRECT_HEIGHT = 1.5 -- between, the soldier goes straight to the spot to arm or disarm (_ZoneArmDirect):
                                   -- the points next to the spot can be a long way round (MP_007 MCOM 1, 1 m up from
                                   -- where the defenders stand: from 12 m away to 96 m away). A step it jumps up.
local ZONE_ARM_RAY_HEIGHTS = { 0.4, 0.9, 1.4 } -- Rays above the feet for those ways, a hit this close to the MCOM is the
local ZONE_ARM_RAY_TOLERANCE = 0.8 -- MCOM itself.
local ZONE_ARM_TIME = 8.0        -- Seconds of interacting (arming takes about 6): then the bot gives up for now.
local ZONE_ARM_PITCH = -0.6      -- The MCOM stands on the ground (no interaction of the engine known).
local ZONE_ARM_EYE = 1.0         -- Metres above the feet the crouching soldier looks from...
local ZONE_ARM_MIN_FLAT = 0.5    -- ...at the interaction this far away at least (horizontal)...
local ZONE_ARM_PITCH_MIN = -1.2  -- ...not steeper down...
local ZONE_ARM_PITCH_MAX = 0.6   -- ...or up than this.
local ZONE_ARM_STEP_UP = 0.3     -- The spot to arm from this much higher than the soldier (a step it doesn't walk up)...
local ZONE_ARM_JUMP_RANGE = 2.0  -- ...and this close (horizontal metres): it jumps.
local ZONE_ARM_PLACE_TIME = 2.5  -- Not at the spot after this many seconds, but this close (horizontal metres): it is
local ZONE_ARM_PLACE_RANGE = 2.5 -- put there.
local ZONE_VEHICLE_REACH = 10.0  -- Registry.VEHICLES.MIN_DISTANCE_VEHICLE_ENTER: the bot gets in from this close.
local ZONE_VEHICLE_NEAR = 5.5    -- Horizontal metres to the middle of the vehicle (a tank is about 8 m long): on the way
local ZONE_VEHICLE_FLOOR = 3.0   -- to the point next to it the bot gets in from here. The point can be under the hull.
local ZONE_VEHICLE_GOAL_REACH = 17.0 -- At the point next to it: in from this close (NavRoutes ACTION_RANGE_FAR, a boat
                                     -- 14 m off the dock of the MP_017 ship), farther it drove off meanwhile.
local ZONE_OFF_POINT = 3.0       -- Horizontal metres from its point: a new route first leads back to it.
local ZONE_FELL = 1.5            -- Stuck this far below both points of a connection: fell off, not the connection's fault.
local ZONE_SMOOTH_ROOM = 2.5     -- Smoothing: metres before a point the bot turns towards the next one (at most).
local ZONE_INLINE_SHARE = 0.7    -- Look-ahead (Bot:_ZoneInLine): the free radius around a point is its clearance times
local ZONE_INLINE_MARGIN = 0.75  -- this (measured along the grid, more than straight) less this many metres...
local ZONE_INLINE_MIN = 1.5      -- ...at least this much at both points...
local ZONE_INLINE_OVERLAP = 1.0  -- ...and the two circles overlap by this many metres.
local ZONE_REJOIN_RANGE = 30.0   -- No route from the point the bot is at (a piece of the mesh cut off by given-up
                                 -- connections): it goes on from a point of another part this close...
local ZONE_REJOIN_FAR = 120.0    -- Nothing that close: up to this far over open ground (a spawn on an island of the
local ZONE_REJOIN_SLOPE = 0.25   -- mesh, no path to the rest), not steeper than this (height per metre) plus
local ZONE_REJOIN_STEP = 3.0     -- this many metres.
local ZONE_REJOIN_SPEED = 3.0    -- Metres per second the bot is given for the way to the point it rejoins at.
local ZONE_REJOIN_MIN_PART = 10  -- ...with this many points at least (NavZones MIN_PART).
local ZONE_RECENT_EXIT_TIME = 60.0 -- Seconds a bot doesn't leave the mesh again at a junction it left it at.
local ZONE_SEARCH_WAIT = 3.0 -- Seconds a bot waits at most for its way (_ZoneSearched), then it searches itself.
local ZONE_SEARCH_JOIN = 4 -- The bot gets onto the way that was found at one of its first points.
local ZONE_SEARCH_OLD = 5.0 -- Seconds a way that was found counts (a fight in between): then anew.
local ZONE_AVOID_ENTRY_TIME = 30.0 -- Seconds a bot that came onto the mesh from a path takes no exit back to that path.
local ZONE_REENTER_TIME = 5.0    -- Seconds a bot that left the mesh at a junction doesn't go onto it there again.
local ZONE_REENTER_PART_TIME = 20.0 -- Seconds it doesn't go back onto that piece of the mesh mid-path (_BackOntoLeftPart).
local ZONE_FALL = 1.5            -- Metres below the way to the target (and ZONE_FALL_BELOW below both ends of it): the
local ZONE_FALL_BELOW = 1.0      -- bot fell off, the way is given up.
local ZONE_FALL_PAUSE = 3.0      -- Seconds after a fall before the next one counts (landing, getting up).
local ZONE_RESNAP = 8.0          -- Metres from its point a bot may be when it decides anew: else the closest point...
local ZONE_RESNAP_AFTER = 5.0    -- ...not in the first seconds on the mesh (on the way from the junction).
local BORDER_WAIT = 6.0          -- Rush: seconds a bot waits at the border of the combat area before it tries again.
local BORDER_GIVE_UP = 10.0      -- Not back inside this many seconds after it left: it was outside already (the area got
                                 -- smaller when a stage fell), it goes on to its objective.
local BORDER_BACK = 15.0         -- It walks back to a point it passed at least this far behind it (the point it reached
                                 -- last can be outside already)...
local TRAIL_POINTS = 6           -- ...of the last points it reached.
local ZONE_ENTER_RANGE = 6.0     -- Horizontal metres (and ZONE_ENTER_HEIGHT up or down) to the waypoint of a junction
local ZONE_ENTER_HEIGHT = 3.0    -- the bot goes onto the mesh from.

---@class BotZoneState
---@field Zone NavZone
---@field Objective string the objective the bot came for
---@field Point integer the point the bot was at last
---@field Goal integer|nil
---@field Targets { Position: Vec3, Flags: integer, Point: integer|nil }[]
---@field Step integer
---@field Wait number seconds left at the goal
---@field Waiting boolean
---@field Progress number
---@field Stuck number
---@field JumpTimer number
---@field Fails integer
---@field ExitFails integer exits given up (navigation paths): another one is taken
---@field Exit NavZoneJunction|nil
---@field SubObjective string|nil "mcom N interact" of an MCOM-zone
---@field SubTimer number
---@field Vehicle boolean on the vehicle-network, as driver of a land vehicle
---@field Reverse number seconds the vehicle still reverses
---@field Reverses integer reverses on the way to the current target
---@field Straight boolean|nil the vehicle drives straight to a later point (VehicleMovement:_StraightenDrive)
---@field NextStraight number|nil when it looks for the next straight way
---@field Stroll NavStroll|nil a deathmatch: the recorded path it walks along (NavZones:Stroll)
---@field Avoid integer|nil a dead end the bot got stuck at: not the start of the next route
---@field Action table|nil at the goal: get into the vehicle, arm or disarm the MCOM (GameDirector:GetActionTarget)
---@field ActionTime number seconds of the action so far
---@field ActionBest number closest the soldier got to the spot to arm from (horizontal metres)
---@field ActionStall number seconds without getting closer to it
---@field ActionVia Vec3|nil a spot beside the way the soldier walks to first, round something (_ZoneArmDetour)
---@field ActionDetours integer such ways tried for this action
---@field ArmTime number seconds of interacting with the MCOM
---@field Entered number time the bot came onto the mesh (or onto another part of it, _ZoneRejoin)
---@field FallTime number time of the last fall off a way
---@field StairFall { Point: integer|nil, Count: integer, Time: number }|nil falls off the stairs to this point
---@field Trail integer[]|nil the last points it reached (Bot:_ZoneTrail)
---@field EntryJunction NavZoneJunction|nil the junction it came onto the mesh at (from a path)
---@field RejoinUntil number|nil time it may take to the point of _ZoneRejoin: not snapped back before
---@field Lead table|nil its Targets, while they only lead from the junction onto the mesh (_EnterZone)
---@field Search NavSearch|nil its way to the objective, searched in the background (_ZoneSearched)
---@field NoGoals integer|nil times in a row no goal of the zone was close enough over the mesh (_ZoneNewGoal)
---@field Transit integer|nil a vehicle across the network at the end of this path (_VehicleZoneTransit)

---Called when the bot reached a waypoint. Where the routes guide it (NavRoutes:Step, a level with a mesh): at a node of
---the paths it goes onto the mesh, switches over a link or turns to the way on. Else at a junction it walks the mesh
---from now on, unless it walks the way to its objective (a vehicle-path with its name).
---@param p_Point Waypoint (or an offset-point with the fields of its waypoint)
---@return boolean true if the bot is on the mesh now or on another path (the caller doesn't go on)
function Bot:_CheckForZoneEntry(p_Point)
	if self.m_Zone ~= nil then
		return false
	end
	local s_Waypoint = p_Point.Original or p_Point
	-- Only if the bot is there: the obstacle-handling counts a waypoint as reached when it skips it, from far away.
	local s_Soldier = self.m_Player.soldier
	if s_Soldier == nil then
		return false
	end
	local s_Here = s_Soldier.worldTransform.trans
	local s_DeltaX = s_Waypoint.Position.x - s_Here.x
	local s_DeltaZ = s_Waypoint.Position.z - s_Here.z
	local s_There = s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ <= ZONE_ENTER_RANGE * ZONE_ENTER_RANGE
		and math.abs(s_Waypoint.Position.y - s_Here.y) <= ZONE_ENTER_HEIGHT
	-- Just left the mesh here: on along the path (else it goes on and off the mesh at the same junction).
	local s_Left = self.m_LeftZoneAt
	local s_NoEnter = s_Left ~= nil and SharedUtils:GetTime() - s_Left.Time < ZONE_REENTER_TIME and s_Left.Point or nil

	if m_NavRoutes:Guides(s_Waypoint.PathIndex, self._Objective) then
		-- Not onto the mesh from far away (a skipped waypoint): on along the paths then. Back onto the piece it left:
		-- only if clearly shorter, or instead of turning back (NavRoutes:Step).
		local s_Avoid = false
		if not s_There then
			local s_Junction = m_NavZones:GetJunction(s_Waypoint)
			s_NoEnter = s_Junction ~= nil and s_Junction.Junction.Point or s_NoEnter
		else
			s_Avoid = self:_BackOntoLeftPart(s_Waypoint)
		end
		local s_Step, s_Later = m_NavRoutes:Step(s_Waypoint, self._Objective, self.m_RouteSeed, self._NavCame, s_NoEnter, s_Avoid,
			self.m_Player.teamId)
		if s_Step == nil then
			-- Not measured yet: on along the path until then.
			self._HeadLater = self._HeadLater or s_Later == true
			return false
		end
		self._NavCame = s_Step.Node
		if s_Step.Enter ~= nil then
			self:_EnterZone(m_NavZones:ZoneAtPoint(s_Step.Enter.Point, self._Objective) or m_NavZones:GetMesh(),
				s_Step.Enter.Point, false, s_Step.Enter)
			return self.m_Zone ~= nil
		end
		if s_Step.Switch ~= nil then
			self._PathIndex = s_Step.Switch.PathIndex
			self._CurrentWayPoint = s_Step.Switch.PointIndex
			self._TargetPoint = s_Step.Switch
			if s_Step.Direction ~= nil then
				self._InvertPathDirection = s_Step.Direction == 'Previous'
			end
			self._NextTargetPoint = m_NodeCollection:Get(self:_GetWayIndex(self._InvertPathDirection and -1 or 1),
				self._PathIndex)
			return true
		end
		if s_Step.Direction ~= nil then
			self._InvertPathDirection = s_Step.Direction == 'Previous'
		end
		return false
	end

	local s_Entry = m_NavZones:GetJunction(s_Waypoint)
	if s_Entry == nil or not s_There or s_NoEnter == s_Entry.Junction.Point then
		return false
	end
	if self._Objective ~= '' and m_NavZones:GetZone(self._Objective) == nil then
		-- The way to a vehicle, a beacon: the bot walks it to its end.
		local s_First = m_NodeCollection:GetFirst(s_Waypoint.PathIndex)
		local s_Objectives = type(s_First) == 'table' and s_First.Data and s_First.Data.Objectives or {}
		if table.has(s_Objectives, self._Objective) or not m_NavRoutes:Knows(self._Objective) then
			return false
		end
	end

	self:_EnterZone(m_NavZones:ZoneAtPoint(s_Entry.Junction.Point, self._Objective) or s_Entry.Zone,
		s_Entry.Junction.Point, false, s_Entry.Junction)
	return self.m_Zone ~= nil
end

-- A spawn-point of the game this far from a point of the mesh: the bot walks straight to it and starts on the mesh.
local ZONE_SPAWN_RANGE = 30.0
-- Neither the mesh nor a path that close to the spawn: onto the mesh up to this far (nobody saw the bot there yet).
local ZONE_SPAWN_FAR_RANGE = 80.0
-- Onto the mesh (TeleportToMesh): a point this close (horizontal metres) on any floor before one farther on its floor.
local TELEPORT_NEAR = 8.0

-- Out of a vehicle a soldier appears about 2 m above the ground, on or beside the hull, and drops within a second.
local EXIT_ABOVE_MIN = 0.7
local EXIT_ABOVE_MAX = 4.5
local EXIT_RANGE = 6.0
local EXIT_LAND_TIME = 1.5
local EXIT_HOLD_TIME = 30.0

---The ground at a bot that just got out of a vehicle: where the vehicle stood, as long as the bot is still on it or in
---the air. The closest point of the mesh at the height of the bot was up on the slope beside the vehicle, the bot
---dropped down and ran against the slope.
---@param p_Position Vec3 of the soldier
---@return Vec3
---@return boolean false while it may still drop
function Bot:_OnGround(p_Position)
	local s_Exit = self._ExitedAt
	if s_Exit == nil or not Registry.BOT.ZONE_BACK_ON_WAY then
		return p_Position, true
	end
	local s_Since = SharedUtils:GetTime() - s_Exit.Time
	local s_Above = p_Position.y - s_Exit.Position.y
	local s_DeltaX, s_DeltaZ = p_Position.x - s_Exit.Position.x, p_Position.z - s_Exit.Position.z
	if s_Since > EXIT_HOLD_TIME or s_Above < EXIT_ABOVE_MIN or s_Above > EXIT_ABOVE_MAX
		or s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ > EXIT_RANGE * EXIT_RANGE then
		return p_Position, true
	end
	return Vec3(p_Position.x, s_Exit.Position.y, p_Position.z), s_Since > EXIT_LAND_TIME
end

---After a spawn at a spawn-point of the game (BotSpawner:_UseGameSpawn): on the mesh there (a base, a capture
---point) the bot starts on it, and goes where its objective is.
---Only a point the bot can walk to straight (NavZones:ZoneAtVisible). Just spawned and none in sight (the spawn is in
---a corner the mesh doesn't reach): onto the closest point at once, nobody sees it there yet.
---@param p_Position Vec3
---@param p_Spawned boolean|nil
---@return boolean true if the bot is in a zone now
function Bot:TryEnterZoneAt(p_Position, p_Spawned)
	local s_Zone, s_Point, s_Closest = m_NavZones:ZoneAtVisible(p_Position, ZONE_SPAWN_RANGE, self._Objective)
	if s_Zone == nil or s_Point == nil then
		if p_Spawned and s_Closest ~= nil and self.m_Player.soldier ~= nil then
			m_Logger:Write(self.m_Player.name .. ' spawned out of sight of the mesh, put onto point ' .. s_Closest)
			return self:TeleportToMesh(ZONE_SPAWN_RANGE)
		end
		-- Nothing close, no path either (an alternate spawn of a capture point 110 m from the flag, XP1_004: the bot walked
		-- straight to a path 60 m away, got stuck and was killed 50 s later): onto the mesh farther away.
		if p_Spawned and s_Closest == nil and self.m_Player.soldier ~= nil then
			local s_Path = g_GameDirector:FindClosestPath(p_Position, false, true, nil)
			if s_Path == nil or s_Path.Position:Distance(p_Position) > ZONE_SPAWN_RANGE then
				m_Logger:Write(self.m_Player.name .. ' spawned far from the mesh and the paths, put onto the mesh')
				return self:TeleportToMesh(ZONE_SPAWN_FAR_RANGE)
			end
		end
		return false
	end
	self:_EnterZone(s_Zone, s_Point)
	return true
end

---A bot that doesn't get along off the mesh (GameDirector): onto the closest point of the mesh up to p_Range away, it
---goes on from there. One close by first, also on another floor: in a pit (XP4_Quake, 3 m below the mesh 4 m away)
---the closest point on its floor was 31 m away, beyond p_Range, and the bot was killed instead.
---@param p_Range number
---@return boolean true if the bot is on the mesh now
function Bot:TeleportToMesh(p_Range)
	local s_Soldier = self.m_Player.soldier
	local s_Mesh = m_NavZones:GetMesh()
	if s_Soldier == nil or s_Mesh == nil or self.m_Zone ~= nil then
		return false
	end
	local s_Position = s_Soldier.worldTransform.trans
	local s_Point = m_NavZones:Closest(s_Mesh, s_Position, nil, math.min(TELEPORT_NEAR, p_Range))
		or m_NavZones:Closest(s_Mesh, s_Position, nil, p_Range)
	if s_Point == nil or m_NavZones:IsDeadly(s_Point) then
		return false
	end
	local s_Transform = s_Soldier.worldTransform:Clone()
	s_Transform.trans = s_Mesh.Points[s_Point].Position:Clone()
	s_Soldier:SetTransform(s_Transform)
	self._PutOnto = { Point = s_Point, Time = SharedUtils:GetTime() }
	self:_EnterZone(m_NavZones:ZoneAtPoint(s_Point, self._Objective) or s_Mesh, s_Point)
	return self.m_Zone ~= nil
end

---Back onto the piece of the mesh the bot left a moment ago, in the middle of a path: it would go round between two
---pieces close to each other, out over one path and back over the next (MP_018 at spawn 7: three paths 10 m long
---between them, back and forth). It goes on along the path then. At the end of a path it goes onto the mesh anyway.
---@param p_Waypoint Waypoint
---@return boolean
function Bot:_BackOntoLeftPart(p_Waypoint)
	local s_Left = self.m_LeftZoneAt
	local s_Mesh = m_NavZones:GetMesh()
	if s_Left == nil or s_Mesh == nil or SharedUtils:GetTime() - s_Left.Time >= ZONE_REENTER_PART_TIME then
		return false
	end
	local s_Junction = m_NavZones:GetJunction(p_Waypoint)
	if s_Junction == nil or s_Mesh.Part[s_Junction.Junction.Point] ~= s_Mesh.Part[s_Left.Point] then
		return false
	end
	local s_Count = #(m_NodeCollection:Get(nil, p_Waypoint.PathIndex) or {})
	return p_Waypoint.PointIndex > 1 and p_Waypoint.PointIndex < s_Count
end

-- Free driving (_StartFreeDrive): looked for a way over the mesh at every this many waypoints of a road, from a point of
-- it this close. After a vehicle got stuck on the mesh its driver keeps to the roads for FREE_DRIVE_PAUSE seconds.
local FREE_DRIVE_STEP = 5
local FREE_DRIVE_RANGE = 12.0
local FREE_DRIVE_PAUSE = 60.0

---Whether this driver leaves the roads on its way to the objective: decided once per objective, so the vehicles neither
---all follow the roads nor all the same way over the mesh.
---@return boolean
function Bot:_DrivesFree()
	if not m_Vehicles:IsLandVehicle(self.m_ActiveVehicle) then
		return false
	elseif g_GameDirector:DrivesMeshOnly() then
		return true
	elseif SharedUtils:GetTime() < (self._FreeDrivePause or 0.0) then
		return false
	end
	if self._FreeDriveObjective ~= self._Objective then
		self._FreeDriveObjective = self._Objective
		self._FreeDriveRoll = MathUtils:GetRandomInt(1, 100)
	end
	return self._FreeDriveRoll <= Registry.VEHICLES.FREE_DRIVE
end

---The zone of the objective on the vehicle-mesh, if the mesh leads there from the point.
---@param p_Point integer of the vehicle-mesh
---@return NavZone|nil
function Bot:_FreeDriveZone(p_Point)
	-- A flag: over the mesh from its base, wherever it is.
	local s_Flag = g_GameDirector:GetFlag(self._Objective)
	local s_Zone = self._Objective ~= '' and m_NavZones:GetZone(s_Flag ~= nil and s_Flag.Base or self._Objective) or nil
	local s_Vehicle = s_Zone ~= nil and s_Zone.Vehicle or nil
	if s_Vehicle ~= nil and #s_Vehicle.Inside > 0 and s_Vehicle.Part[s_Vehicle.Inside[1]] == s_Vehicle.Part[p_Point] then
		return s_Vehicle
	end
	return nil
end

---Off the road onto the vehicle-mesh, if it leads to the objective.
---@param p_Position Vec3
---@param p_OffRoad boolean|nil it doesn't get back onto the road: on over the mesh on this trip, whatever was decided
---@return boolean
function Bot:_StartFreeDrive(p_Position, p_OffRoad)
	if p_OffRoad and Registry.VEHICLES.FREE_DRIVE > 0 then
		self._FreeDriveObjective = self._Objective
		self._FreeDriveRoll = 0
	end
	if not self:_DrivesFree() then
		return false
	end
	local s_Zone, s_Point = m_NavZones:VehicleZoneAt(p_Position, FREE_DRIVE_RANGE, self._Objective)
	if s_Zone == nil or s_Point == nil or self:_FreeDriveZone(s_Point) == nil then
		return false
	end
	local s_Target, s_Next = self._TargetPoint, self._NextTargetPoint
	self:_EnterZone(s_Zone, s_Point, true)
	if self:_ZoneDriveTo() then
		return true
	end
	-- On along the road.
	self.m_Zone = nil
	self._TargetPoint, self._NextTargetPoint = s_Target, s_Next
	return false
end

---In a vehicle on the mesh: on over it to the objective, not back to a road.
---@return boolean false if the mesh doesn't lead there
function Bot:_ZoneDriveTo()
	local s_State = self.m_Zone
	if s_State == nil or not self:_DrivesFree() then
		return false
	end
	local s_Zone = self:_FreeDriveZone(s_State.Point)
	if s_Zone == nil then
		return false
	end
	s_State.Zone = s_Zone
	local s_Goal = nil
	if g_GameDirector:GetFlag(self._Objective) ~= nil then
		-- There the crew gets out (GameDirector:_CheckVehicleProgress).
		s_Goal = m_NavZones:Closest(s_Zone, g_GameDirector:_GetObjectivePosition(self._Objective))
		if s_Goal ~= nil and s_Zone.Part[s_Goal] ~= s_Zone.Part[s_State.Point] then
			return false
		end
	else
		s_Goal = m_NavZones:RandomPoint(s_Zone, s_State.Point, false, self:_ZoneVehicleGoalScore(s_State))
	end
	local s_Route = s_Goal ~= nil and m_NavZones:Route(s_Zone, s_State.Point, s_Goal, self.m_RouteSeed) or nil
	-- On the road if it doesn't get up there. Not where it slid off the road (_StartFreeDrive), nor in capture the flag: there
	-- is no other way.
	local s_Climb = self.m_ActiveVehicle and self.m_ActiveVehicle.Climb
	if s_Route == nil or (s_Climb ~= nil and not g_GameDirector:DrivesMeshOnly() and self._FreeDriveRoll > 0
		and m_NavZones:SteepestClimb(s_Zone, s_Route) > s_Climb) then
		return false
	end
	s_State.Objective = self._Objective
	s_State.Exit = nil
	s_State.Transit = nil
	s_State.Wait = 0.0
	s_State.Free = true
	self:_ZoneRouteTo(s_Goal, s_Route)
	if m_DebugBridge.m_Enabled then
		m_DebugBridge:Event('free_drive', { bot = self.m_Id, objective = self._Objective, points = #s_Route })
	end
	return true
end

---In a vehicle that left the points of its route: a new one to the same goal from the point closest to it.
---@param p_Position Vec3
function Bot:_ZoneDriveOnFrom(p_Position)
	local s_State = self.m_Zone
	if s_State == nil then
		return
	end
	s_State.Point = m_NavZones:Closest(s_State.Zone, p_Position, nil) or s_State.Point
	local s_Route = s_State.Goal ~= nil and m_NavZones:Route(s_State.Zone, s_State.Point, s_State.Goal, self.m_RouteSeed) or nil
	if s_Route ~= nil then
		self:_ZoneRouteTo(s_State.Goal, s_Route)
		-- First onto the point itself: straight to the second one something may be in the way again.
		local s_Start = s_State.Zone.Points[s_State.Point]
		if s_State.Targets[1] == nil or s_State.Targets[1].Point ~= s_State.Point then
			table.insert(s_State.Targets, 1, { Position = s_Start.Position, Flags = s_Start.Flags, Point = s_State.Point })
		end
	end
end

---Called when the driver of a land vehicle reached a waypoint of its vehicle-path. At a junction of the vehicle-network
---of the capture point of its objective, it drives the network from now on (VehicleMovement).
---@param p_Point Waypoint
---@return boolean true if the vehicle is in the zone now
function Bot:_CheckForVehicleZoneEntry(p_Point)
	if not Registry.BOT.USE_VEHICLE_ZONE_NETWORKS or self._Objective == ''
		or self.m_Zone ~= nil or not m_Vehicles:IsLandVehicle(self.m_ActiveVehicle) then
		return false
	end

	if p_Point.PointIndex % FREE_DRIVE_STEP == 0 and self:_StartFreeDrive(p_Point.Position) then
		return true
	end
	local s_Zone = m_NavZones:GetZone(self._Objective)
	if s_Zone == nil or s_Zone.Kind ~= 'capturepoint' or s_Zone.Vehicle == nil then
		return self:_VehicleZoneTransit(p_Point)
	end
	local s_Junction = m_NavZones:GetJunctionIn(s_Zone.Vehicle, p_Point)
	if s_Junction == nil or s_Zone.Vehicle.Points[s_Junction.Point] == nil
		or s_Zone.Vehicle.Points[s_Junction.Point].Position:Distance(s_Zone.Center) > s_Zone.Radius then
		return self:_VehicleZoneTransit(p_Point)
	end

	-- The zone on the vehicle-mesh (NavZones:_Build).
	self:_EnterZone(s_Zone.Vehicle, s_Junction.Point, true, s_Junction)
	return true
end

-- At the end of its path, the vehicle-network of a zone this close (horizontal metres) is driven across.
local VEHICLE_TRANSIT_RANGE = 20.0

---The vehicle-path ends here, in the zone of another capture point or a base (the roads end at the networks of the
---zones, the old paths of a capture point end at it): across the vehicle-network of that zone, out at the junction
---towards the objective (_ZoneDecide, _ZoneBestExit). Else the driver turned at the end and drove the path back, or
---stood there until everybody got out (MP_018: path 25 of C, a Growler on its way to E; path 24 of A).
---@param p_Point Waypoint reached
---@return boolean true if the vehicle is on the network now
function Bot:_VehicleZoneTransit(p_Point)
	local s_Count = #(m_NodeCollection:Get(nil, p_Point.PathIndex) or {})
	local s_AtEnd = (p_Point.PointIndex >= s_Count and not self._InvertPathDirection)
		or (p_Point.PointIndex <= 1 and self._InvertPathDirection)
	if not s_AtEnd or m_NodeCollection:Loops(p_Point.PathIndex)
		or (p_Point.Data ~= nil and p_Point.Data.Links ~= nil and #p_Point.Data.Links > 0) then
		return false
	end
	local s_Zone, s_Point = m_NavZones:VehicleZoneAt(p_Point.Position, VEHICLE_TRANSIT_RANGE, self._Objective)
	if s_Zone == nil or s_Point == nil then
		return false
	end
	local s_Junction = m_NavZones:GetJunctionIn(s_Zone, p_Point)
	self:_EnterZone(s_Zone, s_Junction ~= nil and s_Junction.Point or s_Point, true, s_Junction)
	if self.m_Zone ~= nil then
		self.m_Zone.Transit = p_Point.PathIndex
	end
	m_Logger:Write(self.m_Player.name .. ' across the vehicle-network of ' .. s_Zone.Name)
	if m_DebugBridge.m_Enabled then
		m_DebugBridge:Event('vehicle_transit', { bot = self.m_Id, zone = s_Zone.Name, path = p_Point.PathIndex,
			pos = DebugBridge.Vec(p_Point.Position) })
	end
	return true
end

---@param p_Zone NavZone
---@param p_Point integer
---@param p_Vehicle? boolean the vehicle-network, as driver
---@param p_Junction? NavZoneJunction entered here: first the way from its waypoint to the network
function Bot:_EnterZone(p_Zone, p_Point, p_Vehicle, p_Junction)
	self._HeadLater = false
	---@type BotZoneState
	self.m_Zone = {
		Zone = p_Zone,
		-- The objective the bot decided for (_ZoneDecide); vehicles: the zone, they leave it for another objective.
		Objective = p_Vehicle and p_Zone.Name or nil,
		Point = p_Point,
		Goal = nil,
		Targets = {},
		Step = 1,
		Wait = 0.0,
		Waiting = false,
		Progress = math.huge,
		Stuck = 0.0,
		JumpTimer = 0.0,
		Fails = 0,
		ExitFails = 0,
		Exit = nil,
		-- The MCOM is armed and disarmed at the action-node of the path "mcom N interact" (a junction of the mesh).
		SubObjective = nil,
		SubTimer = 0.0,
		Vehicle = p_Vehicle == true,
		Reverse = 0.0,
		Reverses = 0,
		Action = nil,
		ActionTime = 0.0,
		ActionBest = math.huge,
		ActionStall = 0.0,
		ActionVia = nil,
		ActionDetours = 0,
		ArmTime = 0.0,
		-- Just entered: on the way from the junction to its point, which may be farther than ZONE_RESNAP.
		Entered = SharedUtils:GetTime(),
		-- The junction it came onto the mesh at (from a path).
		EntryJunction = p_Junction,
		FallTime = 0.0,
	}
	self:_StopObstacleSequence()
	if p_Vehicle then
		self:_ZoneNewGoal()
	elseif not m_NavRoutes:ReachesInCore(p_Point, self._Objective) or self:_ZoneSearched() then
		-- Else UpdateZoneMovement decides once its way is found: until then to its point (below). Only where a way leads for
		-- sure: the caller goes on along the path if the bot didn't stay on the mesh.
		self:_ZoneDecide()
		if self.m_Zone == nil then
			return
		end
	end

	-- From the waypoint of the junction to its point: the corners backwards, then the point itself.
	if p_Junction ~= nil then
		local s_Lead = {}
		for l_Index = #p_Junction.Corners, 1, -1 do
			s_Lead[#s_Lead + 1] = { Position = p_Junction.Corners[l_Index], Flags = 0 }
		end
		local s_Point = p_Zone.Points[p_Point]
		s_Lead[#s_Lead + 1] = { Position = s_Point.Position, Flags = s_Point.Flags, Point = p_Point }
		local s_State = self.m_Zone
		---@cast s_State -nil
		for l_Index = #s_Lead, 1, -1 do
			table.insert(s_State.Targets, 1, s_Lead[l_Index])
		end
		s_State.Lead = s_State.Search ~= nil and s_State.Targets or nil
	end
	m_Logger:Write(self.m_Player.name .. ' on the mesh at ' .. p_Zone.Name)
end

---Whether the bot gets to the objective: on the mesh a route leads there from its point (NavRoutes:Next: not from a
---ship to a boat at the shore), off the mesh the objective has a target on the mesh at all.
---@param p_Objective string
---@param p_Later? boolean nil as long as the answer needs a search (NavRoutes:Reaches)
---@return boolean|nil
function Bot:CanReach(p_Objective, p_Later)
	local s_State = self.m_Zone
	if s_State == nil or s_State.Vehicle then
		return m_NavRoutes:Knows(p_Objective)
	end
	-- As _ZoneDecide: from its point, else from a point of another part close by (_ZoneRejoin).
	local s_Reaches = m_NavRoutes:Reaches(s_State.Point, p_Objective, self.m_RouteSeed, self.m_Player.teamId, p_Later)
	if s_Reaches or self:_ZoneRejoinPoint(p_Objective, p_Later) ~= nil then
		return true
	end
	return s_Reaches
end

---The exits the bot doesn't take: back where it just came onto the mesh from, and the ones it took a short while ago.
---@return integer|nil avoid as NavRoutes:Next
---@return table<NavZoneJunction, boolean>|nil used as NavRoutes:Next
function Bot:_ZoneExitsToAvoid()
	local s_State = self.m_Zone
	---@cast s_State -nil
	local s_Now = SharedUtils:GetTime()
	-- Just came onto the mesh from a path: not back there at once (NavRoutes:Next).
	local s_Avoid = s_State.EntryJunction ~= nil and s_Now - s_State.Entered < ZONE_AVOID_ENTRY_TIME and self._NavCame or nil
	local s_Used = nil
	if self.m_RecentExits ~= nil then
		for l_Junction, l_Time in pairs(self.m_RecentExits) do
			if s_Now - l_Time > ZONE_RECENT_EXIT_TIME then
				self.m_RecentExits[l_Junction] = nil
			else
				s_Used = s_Used or {}
				s_Used[l_Junction] = true
			end
		end
	end
	return s_Avoid, s_Used
end

---The way to the objective, searched in the background (NavRoutes:Search): _ZoneDecide takes it once it is there.
---@return boolean false while the bot waits for it
function Bot:_ZoneSearched()
	local s_State = self.m_Zone
	---@cast s_State -nil
	if self._Objective == '' or self._MeshTour ~= nil or s_State.Vehicle then
		return true
	end
	local s_Search = s_State.Search
	local s_Now = SharedUtils:GetTime()
	if s_Search == nil or s_Search.Objective ~= self._Objective or (s_Search.Done and s_Now - s_Search.Time > ZONE_SEARCH_OLD) then
		self:_ZoneResnap()
		s_State.Search = m_NavRoutes:Search(self, self:_ZoneExitsToAvoid())
		return false
	end
	return s_Search.Done or s_Now - s_Search.Time > ZONE_SEARCH_WAIT
end

---The rest of the way that was searched, from the point the bot is at now. nil: not on it.
---@param p_Search NavSearch|nil
---@return integer[]|nil
function Bot:_ZoneSearchedRoute(p_Search)
	local s_Route = p_Search ~= nil and p_Search.Route or nil
	local s_Point = self.m_Zone.Point
	for l_Index = 1, s_Route ~= nil and #s_Route or 0 do
		if s_Route[l_Index] == s_Point then
			return l_Index == 1 and s_Route or table.move(s_Route, l_Index, #s_Route, 1, {})
		end
	end
	-- One point further meanwhile, beside it: straight onto it.
	local s_Neighbours = s_Route ~= nil and self.m_Zone.Zone.Neighbours[s_Point] or {}
	for l_Index = math.min(ZONE_SEARCH_JOIN, s_Route ~= nil and #s_Route or 0), 1, -1 do
		for l_Edge = 1, #s_Neighbours do
			local l_Neighbour = s_Neighbours[l_Edge]
			if l_Neighbour.To == s_Route[l_Index] and not l_Neighbour.Removed and not l_Neighbour.Against then
				return table.move(s_Route, l_Index, #s_Route, 2, { s_Point })
			end
		end
	end
	return nil
end

---Where to go for the objective: in its zone from point to point, over the mesh to its zone, out over the junction of
---the next navigation path of the route (NavRoutes), else the path that suits the objective best (_ZoneBestExit).
---Without objective the bot walks around in the zone it is in (on the mesh outside of zones it waits).
---@param p_Rejoined boolean|nil the point was just moved to another part of the mesh (_ZoneRejoin): no second time
function Bot:_ZoneDecide(p_Rejoined)
	local s_State = self.m_Zone
	---@cast s_State -nil
	self:_ZoneResnap()
	s_State.Objective = self._Objective
	s_State.Exit = nil
	s_State.SubObjective = nil
	s_State.Action = nil
	s_State.ActionTime = 0.0
	s_State.ActionBest = math.huge
	s_State.ActionStall = 0.0
	s_State.ActionVia = nil
	s_State.ActionDetours = 0
	s_State.ArmTime = 0.0
	-- The way found meanwhile (_ZoneSearched). Not from another part of the mesh (_ZoneRejoin).
	local s_Search = s_State.Search
	s_State.Search = nil
	if s_Search ~= nil and (not s_Search.Done or s_Search.Objective ~= self._Objective or s_State.Vehicle
			or not m_NavZones:SamePart(s_Search.Point, s_State.Point)) then
		s_Search = nil
	end
	if self._Objective == '' or self._MeshTour ~= nil then
		-- A deathmatch: over the whole mesh (Bot:_ZoneRoam), not in the zone it happens to be in.
		s_State.Zone = (self:_ZoneRoams() and m_NavZones:GetMesh()) or m_NavZones:ZoneAtPoint(s_State.Point, nil)
			or s_State.Zone
		self:_ZoneNewGoal()
		return
	end

	-- The routes are over the mesh of the soldiers, a vehicle leaves its network at the junction closest to the objective.
	local s_Next = nil
	if s_Search ~= nil then
		s_Next = s_Search.Next
	elseif not s_State.Vehicle then
		s_Next = m_NavRoutes:Next(s_State.Point, self._Objective, self.m_RouteSeed, self.m_Player.teamId, self:_ZoneExitsToAvoid())
	end
	if s_Next ~= nil and s_Next.Action ~= nil and s_Next.Point ~= nil then
		-- Into the vehicle, arm the MCOM: to the point next to it, then do it there (_ZoneAction).
		s_State.Zone = s_Next.Zone or s_State.Zone
		s_State.Action = s_Next.Action
		-- Next to the MCOM already (a defender beside it when it gets armed): straight to it, not round over the points
		-- next to the spot (MP_017 MCOM 2: from 2 m away round the building, shot on the way).
		if not s_State.Vehicle and s_Next.Action.Kind == 'mcom' and self:_ZoneArmDirect(s_Next.Action) then
			self:_ZoneRouteTo(nil)
			-- Not back to its point of the mesh first either.
			s_State.Targets = {}
		else
			self:_ZoneRouteTo(s_Next.Point, self:_ZoneSearchedRoute(s_Search))
		end
		s_State.Wait = 0.0
		return
	end
	if s_Next ~= nil and s_Next.Zone ~= nil then
		s_State.Zone = s_Next.Zone
		-- The MCOM is armed and disarmed at the action-node of the path "mcom N interact" (a junction of the mesh).
		if s_Next.Zone.Kind == 'mcom' then
			s_State.SubObjective = g_GameDirector:_GetSubObjectiveFromObj(s_Next.Zone.Name)
		end
		if s_Next.Zone.InsideSet[s_State.Point] then
			self:_ZoneNewGoal()
		else
			self:_ZoneRouteTo(s_Next.Point, self:_ZoneSearchedRoute(s_Search))
			s_State.Wait = 0.0
		end
		return
	end
	if s_Next == nil and not s_State.Vehicle and not p_Rejoined and self:_ZoneRejoin() then
		self:_ZoneDecide(true)
		return
	end
	local s_Exit = s_Next ~= nil and s_Next.Exit or self:_ZoneBestExit(self._Objective)
	if s_Exit == nil then
		if self:_ZoneNoWay() then
			return
		end
		self:_LeaveZone(nil)
		return
	end
	self:_ZoneRouteToExit(s_Exit, s_Next ~= nil and self:_ZoneSearchedRoute(s_Search) or nil)
end

-- No way on from the mesh: a path this close is taken (as before the mesh), else the bot waits on the mesh.
local ZONE_LEAVE_RANGE = 30.0

---Neither the mesh nor a navigation path leads to the objective from here (the ship of the attackers, the boats are
---their way). Off the mesh onto a path close by, else the bot stays and drops the objective: the GameDirector gives it
---one it gets to (a boat next to it) as soon as there is one. Not onto a path far away: the bot would walk (swim) there
---straight.
---@return boolean true if the bot waits on the mesh
function Bot:_ZoneNoWay()
	local s_State = self.m_Zone
	local s_Soldier = self.m_Player.soldier
	if s_State == nil or s_State.Vehicle or s_Soldier == nil then
		return false
	end
	local s_Position = s_Soldier.worldTransform.trans
	local s_Path = g_GameDirector:FindClosestPath(s_Position, false, true, nil)
	if s_Path ~= nil and s_Path.Position:Distance(s_Position) <= ZONE_LEAVE_RANGE then
		return false
	end
	m_Logger:Write(self.m_Player.name .. ' no way to ' .. tostring(self._Objective) .. ', waits')
	self:SetObjective('')
	s_State.Objective = ''
	s_State.Zone = m_NavZones:ZoneAtPoint(s_State.Point, nil) or s_State.Zone
	self:_ZoneNewGoal()
	return true
end

---No route from the point of the bot: the closest point of another part of the mesh (ZONE_REJOIN_RANGE) from which one
---leads to the objective becomes its point. The bot walks straight there.
---@return boolean true if the bot has another point now
function Bot:_ZoneRejoin()
	local s_State = self.m_Zone
	---@cast s_State -nil
	local s_Mesh = m_NavZones:GetMesh()
	local l_Point = self:_ZoneRejoinPoint(self._Objective)
	if s_Mesh == nil or l_Point == nil then
		return false
	end
	m_Logger:Write(self.m_Player.name .. ' no route from point ' .. s_State.Point .. ', goes on from ' .. l_Point)
	-- On the way there (up to ZONE_REJOIN_FAR, a few metres per second): not snapped back meanwhile (_ZoneResnap).
	local s_From = s_State.Zone.Points[s_State.Point]
	local s_Way = s_From ~= nil and s_From.Position:Distance(s_Mesh.Points[l_Point].Position) or 0.0
	s_State.RejoinUntil = SharedUtils:GetTime() + s_Way / ZONE_REJOIN_SPEED
	s_State.Point = l_Point
	-- On the way there: not snapped back to the closest point (_ZoneResnap), that one has no route.
	s_State.Entered = SharedUtils:GetTime()
	s_State.Targets = { { Position = s_Mesh.Points[l_Point].Position, Flags = 0, Point = l_Point } }
	return true
end

-- Seconds a result of _ZoneRejoinPoint holds for the same point and objective: the GameDirector asks for every objective
-- it considers, every cycle (Bot:CanReach).
local ZONE_REJOIN_CACHE_TIME = 3.0

---The closest point of another part of the mesh (ZONE_REJOIN_RANGE, at least ZONE_REJOIN_MIN_PART points) from which
---a route leads to the objective (_ZoneRejoin). nil if there is none.
---@param p_Objective string
---@param p_Later? boolean not the ones that need a search (NavRoutes:Reaches)
---@return integer|nil
function Bot:_ZoneRejoinPoint(p_Objective, p_Later)
	local s_State = self.m_Zone
	local s_Mesh = m_NavZones:GetMesh()
	local s_Current = s_State ~= nil and s_State.Zone.Points[s_State.Point] or nil
	if s_State == nil or s_Mesh == nil or s_Current == nil then
		return nil
	end
	local s_Now = SharedUtils:GetTime()
	local s_Cache = self._RejoinCache
	if s_Cache ~= nil and s_Cache.Point == s_State.Point and s_Cache.Objective == p_Objective
		and s_Now - s_Cache.Time < ZONE_REJOIN_CACHE_TIME then
		return s_Cache.Result
	end
	local s_Part = s_Mesh.Part[s_State.Point]
	local s_FromX, s_FromY, s_FromZ = s_Current.X, s_Current.Y, s_Current.Z
	-- The points of the grid around it (not all of the mesh: plain coordinates, an access of a Vec3 is an engine call).
	local s_Around = m_NavZones:PointsAround(s_Mesh, s_Current.Position, ZONE_REJOIN_FAR)
	local s_Candidates = {}
	local s_Far = {}
	for l_Entry = 1, #s_Around do
		local l_Index = s_Around[l_Entry]
		-- Not onto an island of the mesh (a point behind a wall the checks cut off).
		if s_Mesh.Part[l_Index] ~= s_Part and (s_Mesh.PartSize[s_Mesh.Part[l_Index]] or 0) >= ZONE_REJOIN_MIN_PART then
			local l_Point = s_Mesh.Points[l_Index]
			local s_DeltaX, s_DeltaY, s_DeltaZ = l_Point.X - s_FromX, l_Point.Y - s_FromY, l_Point.Z - s_FromZ
			local s_Flat = math.sqrt(s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ)
			local s_Distance = math.sqrt(s_Flat * s_Flat + s_DeltaY * s_DeltaY)
			if s_Distance <= ZONE_REJOIN_RANGE then
				s_Candidates[#s_Candidates + 1] = { l_Index, s_Distance }
			elseif s_Flat <= ZONE_REJOIN_FAR and math.abs(s_DeltaY) <= ZONE_REJOIN_SLOPE * s_Flat + ZONE_REJOIN_STEP then
				s_Far[#s_Far + 1] = { l_Index, s_Flat }
			end
		end
	end
	-- None close by (a spawn on a piece of the mesh the census didn't join to the rest, no path across): farther, over
	-- open ground (not down a cliff or a roof: at most ZONE_REJOIN_SLOPE metres up or down per metre, plus a step).
	-- Not to the shore from a ship or a carrier: those are farther, the boats are the way there.
	if #s_Candidates == 0 then
		s_Candidates = s_Far
	end
	table.sort(s_Candidates, function(p_A, p_B) return p_A[2] < p_B[2] end)
	local s_Result = nil
	local s_Tried = {}
	for l_Index = 1, #s_Candidates do
		local l_Point = s_Candidates[l_Index][1]
		local l_Part = s_Mesh.Part[l_Point]
		if not s_Tried[l_Part] then
			s_Tried[l_Part] = true
			-- A deathmatch has no objective: onto a larger part.
			local s_Leads = p_Objective == '' and s_Mesh.PartSize[l_Part] > (s_Mesh.PartSize[s_Part] or 0)
				or p_Objective ~= ''
				and m_NavRoutes:Reaches(l_Point, p_Objective, self.m_RouteSeed, self.m_Player.teamId, p_Later)
			if s_Leads then
				s_Result = l_Point
				break
			end
		end
	end
	-- Not without the ones that need a search: the bot itself asks for the same objective (_ZoneRejoin).
	if s_Result ~= nil or not p_Later then
		self._RejoinCache = { Point = s_State.Point, Objective = p_Objective, Time = s_Now, Result = s_Result }
	end
	return s_Result
end

---The point of the bot is where it last reached one. It may be far away by now (it fought, pushed forward while
---shooting, walked up to an MCOM): a route from there leads somewhere else, back to where it came from. Then the point
---closest to where it stands.
function Bot:_ZoneResnap()
	local s_State = self.m_Zone
	local s_Soldier = self.m_Player.soldier
	if s_State == nil or s_Soldier == nil or s_State.Vehicle or SharedUtils:GetTime() - s_State.Entered < ZONE_RESNAP_AFTER
		or (s_State.RejoinUntil ~= nil and SharedUtils:GetTime() < s_State.RejoinUntil) then
		return
	end
	local s_Current = s_State.Zone.Points[s_State.Point]
	local s_Position = self:_OnGround(s_Soldier.worldTransform.trans)
	if s_Current ~= nil then
		-- Halfway round a corner to the next point it doesn't get back to its own one straight.
		local s_Distance = s_Current.Position:Distance(s_Position)
		if s_Distance <= ZONE_RESNAP and (s_Distance <= ZONE_OFF_POINT or not Registry.BOT.ZONE_BACK_ON_WAY
			or m_NavZones:IsWayClear(s_Position, s_Current.Position)) then
			return
		end
	end
	local s_Point = m_NavZones:ClosestFree(s_State.Zone, s_Position, s_State.Avoid)
	if s_Point ~= nil then
		s_State.Point = s_Point
	end
end

---Whether the bot holds the zone: waits longer at each point, at the ones with cover crouched. Defending its capture
---point, or in rush a defender at its MCOM (the GameDirector sends the defenders to the MCOMs to attack: they aren't of
---their team).
---@param p_State BotZoneState
---@return boolean
function Bot:_ZoneDefends(p_State)
	return self._ObjectiveMode == BotObjectiveModes.Defend
		or (Globals.IsRush and self.m_Player.teamId == TeamId.Team2 and p_State.Zone.Kind == 'mcom' and not p_State.Vehicle)
end

---Soldiers in a zone: what teammates that wait at a point or next to it, or go there, cost. Only the very same point
---counted before: XP5_002 MCOM 3, seven defenders in a niche behind a doorway, nobody got out past the next ones coming.
---@return fun(p_Point: NavZonePoint): number
function Bot:_ZoneMatesCost()
	local s_Goals = {}
	local s_Mates = g_BotManager:GetBots(self.m_Player.teamId) or {}
	for l_Index = 1, #s_Mates do
		local l_Zone = s_Mates[l_Index] ~= self and s_Mates[l_Index].m_Zone or nil
		local l_Goal = l_Zone ~= nil and not l_Zone.Vehicle and l_Zone.Goal ~= nil and l_Zone.Zone.Points[l_Zone.Goal] or nil
		if l_Goal then
			s_Goals[#s_Goals + 1] = l_Goal.Position
		end
	end
	return function(p_Point)
		local s_Position = p_Point.Position
		local s_Count = 0
		for l_Index = 1, #s_Goals do
			local l_Goal = s_Goals[l_Index]
			if (l_Goal.x - s_Position.x) ^ 2 + (l_Goal.z - s_Position.z) ^ 2 < ZONE_MATE_RANGE ^ 2
				and math.abs(l_Goal.y - s_Position.y) < ZONE_MATE_HEIGHT then
				s_Count = s_Count + 1
			end
		end
		return s_Count * ZONE_MATE_COST * (p_Point.Clearance < ZONE_NARROW and 2.0 or 1.0)
	end
end

---What a point costs a soldier that wants to wait there: the teammates (Bot:_ZoneMatesCost), stairs and doorways.
---@param p_Zone NavZone
---@return fun(p_Point: integer): number
function Bot:_ZoneWaitCost(p_Zone)
	local s_MatesCost = self:_ZoneMatesCost()
	return function(p_Point)
		local s_Passage = m_NavZones:IsOnStairs(p_Zone, p_Point) or m_NavZones:IsDoorway(p_Zone, p_Point)
		return s_MatesCost(p_Zone.Points[p_Point]) + (s_Passage and ZONE_PASSAGE_COST or 0.0)
	end
end

---Where a soldier waits in a zone: not where teammates do already (Bot:_ZoneMatesCost). Rush defenders also close to
---the MCOM over the mesh: cover alone sent them all to the same few points, 20 m from the MCOM behind a wall (MP_007
---MCOM 2: eight defenders on two points, the way to disarm it 60 m round).
---@param p_State BotZoneState
---@param p_Defend boolean
---@return fun(p_Point: integer): number|nil
function Bot:_ZoneSoldierGoalScore(p_State, p_Defend)
	local s_WaitCost = self:_ZoneWaitCost(p_State.Zone)
	local s_Interact = nil
	if p_Defend and Globals.IsRush and p_State.Zone.Kind == 'mcom' then
		s_Interact = g_GameDirector:_GetSubObjectiveFromObj(p_State.Zone.Name)
	end
	if s_Interact == nil or not m_NavRoutes:MeshCostReady(s_Interact) then
		return function(p_Point)
			return -s_WaitCost(p_Point)
		end
	end
	return function(p_Point)
		local s_Cost = m_NavRoutes:MeshCost(p_Point, s_Interact)
		if s_Cost == nil then
			return nil
		end
		return -s_Cost / ZONE_DEFEND_COST_PER_COVER - s_WaitCost(p_Point)
	end
end

-- Vehicles in a zone: a point another vehicle goes to, or one that stands this close (horizontal metres) to it, is
-- taken. XP3_Alborz tank superiority: all tanks of both teams on the 13 points of the flag, over the same few.
local ZONE_VEHICLE_TAKEN_RANGE = 12.0

---Vehicles in a zone: points no other vehicle goes to or stands at score higher (NavZones:RandomPoint).
---@param p_State BotZoneState
---@return fun(p_Point: integer): number
function Bot:_ZoneVehicleGoalScore(p_State)
	local s_Taken = {}
	local s_Vehicles = {}
	local s_Own = self.m_Player.controlledControllable ~= nil and self.m_Player.controlledControllable.transform or nil
	local s_Bots = g_BotManager:GetBots() or {}
	for l_Index = 1, #s_Bots do
		local l_Bot = s_Bots[l_Index]
		local l_Zone = l_Bot ~= self and l_Bot.m_Zone or nil
		if l_Zone ~= nil and l_Zone.Vehicle and l_Zone.Zone == p_State.Zone then
			if l_Zone.Goal ~= nil then
				s_Taken[l_Zone.Goal] = (s_Taken[l_Zone.Goal] or 0) + 1
			end
			local l_Vehicle = l_Bot.m_Player.controlledControllable
			if l_Vehicle ~= nil then
				s_Vehicles[#s_Vehicles + 1] = l_Vehicle.transform.trans:Clone()
			end
		end
	end
	return function(p_Point)
		local s_Position = p_State.Zone.Points[p_Point].Position
		local s_Count = s_Taken[p_Point] or 0
		for l_Index = 1, #s_Vehicles do
			local l_Position = s_Vehicles[l_Index]
			if (l_Position.x - s_Position.x) ^ 2 + (l_Position.z - s_Position.z) ^ 2 < ZONE_VEHICLE_TAKEN_RANGE ^ 2 then
				s_Count = s_Count + 1
			end
		end
		-- Of the free ones rather one in front of the vehicle, 0 to 0.9 for the angle to it.
		if s_Own ~= nil then
			local s_X, s_Z = s_Position.x - s_Own.trans.x, s_Position.z - s_Own.trans.z
			local s_Length = math.sqrt(s_X * s_X + s_Z * s_Z)
			if s_Length > 0.1 then
				s_Count = s_Count + 0.45 * (1.0 - (s_X * s_Own.forward.x + s_Z * s_Own.forward.z) / s_Length)
			end
		end
		return -s_Count
	end
end

---Walks to the next point of the zone (not the one the bot is at).
function Bot:_ZoneNewGoal()
	local s_State = self.m_Zone
	---@cast s_State -nil
	self:_ZoneResnap()
	-- On the mesh outside of the zones there is nothing to walk around in: the bot waits for its objective. In a
	-- deathmatch there is none: it roams the level.
	if s_State.Zone.Kind == 'mesh' then
		if self:_ZoneRoams() then
			self:_ZoneRoam()
			return
		end
		self:_ZoneRouteTo(nil)
		return
	end
	-- The flag was taken somewhere else meanwhile.
	if s_State.Vehicle and g_GameDirector:GetFlag(self._Objective) ~= nil and self:_ZoneDriveTo() then
		s_State.Wait = ZONE_WAIT_VEHICLE[1]
		return
	end
	local s_Defend = self:_ZoneDefends(s_State)
	-- Only goals the mesh leads to directly: two points of a zone can be connected only over a long way round
	-- (another floor, through the area behind), the bot would walk far away from its objective.
	local s_Goal = nil
	local s_Route = nil
	local s_From = s_State.Zone.Points[s_State.Point]
	-- The closest of the goals that are too far, if none is close enough.
	local s_Far = nil
	local s_FarRoute = nil
	local s_FarCost = math.huge
	local s_TooFar = false
	local s_TakesFar = (s_State.NoGoals or 0) + 1 >= ZONE_NO_GOAL_MAX
	local s_Score = s_State.Vehicle and self:_ZoneVehicleGoalScore(s_State)
		or self:_ZoneSoldierGoalScore(s_State, s_Defend)
	for _ = 1, ZONE_GOAL_TRIES do
		local l_Goal = m_NavZones:RandomPoint(s_State.Zone, s_State.Point, s_Defend and not s_State.Vehicle, s_Score)
		if l_Goal == nil or s_From == nil then
			break
		end
		local s_Straight = s_From.Position:Distance(s_State.Zone.Points[l_Goal].Position)
		local s_Limit = math.max(ZONE_DETOUR_MIN, ZONE_DETOUR_FACTOR * s_Straight)
		-- The long ways only when the bot takes one of them (below).
		local l_Route, l_Cost = m_NavZones:Route(s_State.Zone, s_State.Point, l_Goal, self.m_RouteSeed, nil, nil, nil,
			not s_TakesFar and s_Limit or nil)
		s_TooFar = s_TooFar or (l_Route == nil and l_Cost < math.huge)
		if l_Route ~= nil and l_Cost <= s_Limit then
			s_Goal = l_Goal
			s_Route = l_Route
			break
		end
		if l_Route ~= nil and l_Cost < s_FarCost then
			s_Far = l_Goal
			s_FarRoute = l_Route
			s_FarCost = l_Cost
		end
	end
	if s_Goal ~= nil then
		s_State.NoGoals = 0
	elseif s_Far ~= nil or s_TooFar then
		s_State.NoGoals = (s_State.NoGoals or 0) + 1
		if s_State.NoGoals >= ZONE_NO_GOAL_MAX and s_Far ~= nil then
			s_State.NoGoals = 0
			s_Goal = s_Far
			s_Route = s_FarRoute
		end
	end
	self:_ZoneRouteTo(s_Goal, s_Route)
	local s_Wait = s_State.Vehicle and (s_Defend and ZONE_WAIT_VEHICLE_HOLD or ZONE_WAIT_VEHICLE) or (s_Defend and ZONE_WAIT_DEFEND or ZONE_WAIT_ATTACK)
	s_State.Wait = MathUtils:GetRandom(s_Wait[1], s_Wait[2])
end

-- Deathmatch modes on a mesh (Bot:_ZoneRoam): a new goal at least this far away (horizontal metres), found in this many
-- tries. Which goals and ways: Registry.BOT.ROAM_*.
local ZONE_ROAM_MIN = 25.0
local ZONE_ROAM_TRIES = 6
-- Metres of a walk along the recorded paths (NavZones:Stroll).
local ZONE_ROAM_STROLL = { 30.0, 70.0 }

---Whether the bot roams the mesh: no objective in a deathmatch mode (TDM, SDM, GunMaster, Scavenger).
---@return boolean
function Bot:_ZoneRoams()
	return self._MeshTour ~= nil or self._Objective == '' and (Globals.IsTdm or Globals.IsSdm or Globals.IsGm or Globals.IsScavenger)
end

---A deathmatch on a mesh prefers the recorded paths (stairs, passages, jumps): how much longer the other ways seem.
---nil: all the same (no deathmatch, a mesh without them).
---@return number|nil
function Bot:_ZoneOtherWays()
	return self:_ZoneRoams() and self.m_Zone.Zone.Mesh.Recorded and Registry.BOT.ROAM_OTHER_WAYS or nil
end

---A deathmatch on a mesh: the bot walks on along the recorded paths (if the mesh has them), or to a point of the level,
---now and then the one next to an enemy (where the fight is), and waits a moment there. Without objectives it stood where
---it came onto the mesh.
function Bot:_ZoneRoam()
	local s_State = self.m_Zone
	---@cast s_State -nil
	if self._MeshTour ~= nil then
		g_MeshTour:Next(self, s_State)
		return
	end
	local s_Mesh = s_State.Zone
	local s_From = s_Mesh.Points[s_State.Point]
	local s_Goal = nil
	local s_Route = nil
	if s_From ~= nil and #s_Mesh.Points > 0 then
		local s_Part = s_Mesh.Part[s_State.Point]
		-- Spawned on a piece of the mesh the census didn't join to the rest (XP5_002: behind a ledge): on from the rest,
		-- _ZoneRouteTo leads straight to its closest point first.
		if (s_Mesh.PartSize[s_Part] or 0) * 2 < #s_Mesh.Points and self:_ZoneRejoin() then
			s_From = s_Mesh.Points[s_State.Point]
			s_Part = s_Mesh.Part[s_State.Point]
		end
		local s_Enemy = MathUtils:GetRandomInt(1, 100) <= Registry.BOT.ROAM_HUNT and self:_ZoneRoamEnemy() or nil
		if s_Enemy == nil and s_Mesh.Mesh.Recorded and MathUtils:GetRandomInt(1, 100) <= Registry.BOT.ROAM_RECORDED then
			s_State.Stroll = s_State.Stroll or {}
			local s_Length = MathUtils:GetRandom(ZONE_ROAM_STROLL[1], ZONE_ROAM_STROLL[2])
			-- Twice: at a dead end the second walk leads back.
			for _ = 1, 2 do
				s_Route = s_Route or m_NavZones:Stroll(s_Mesh, s_State.Point, s_State.Stroll, s_Length, self.m_RouteSeed,
					Registry.BOT.ROAM_OTHER_WAYS)
			end
			s_Goal = s_Route ~= nil and s_Route[#s_Route] or nil
		end
		for _ = 1, s_Goal == nil and ZONE_ROAM_TRIES or 0 do
			local l_Point = s_Enemy ~= nil and m_NavZones:Closest(s_Mesh, s_Enemy)
				or MathUtils:GetRandomInt(1, #s_Mesh.Points)
			s_Enemy = nil
			local l_Target = l_Point and s_Mesh.Points[l_Point]
			if l_Target ~= nil and s_Mesh.Part[l_Point] == s_Part and not m_NavZones:IsDeadly(l_Point)
				and (l_Target.X - s_From.X) ^ 2 + (l_Target.Z - s_From.Z) ^ 2 >= ZONE_ROAM_MIN * ZONE_ROAM_MIN then
				local l_Route = m_NavZones:Route(s_Mesh, s_State.Point, l_Point, self.m_RouteSeed,
					m_NavRoutes:Danger(self.m_RouteSeed, self.m_Player.teamId), self:_ZoneOtherWays())
				if l_Route ~= nil then
					s_Goal = l_Point
					s_Route = l_Route
					break
				end
			end
		end
	end
	self:_ZoneRouteTo(s_Goal, s_Route)
	s_State.Wait = MathUtils:GetRandom(ZONE_WAIT_ATTACK[1], ZONE_WAIT_ATTACK[2])
end

---The position of a random enemy soldier (alive, on foot or in a vehicle), nil if there is none.
---@return Vec3|nil
function Bot:_ZoneRoamEnemy()
	local s_Enemies = {}
	local s_Players = PlayerManager:GetPlayers()
	for l_Index = 1, #s_Players do
		local l_Player = s_Players[l_Index]
		if l_Player.teamId ~= self.m_Player.teamId and l_Player.teamId ~= TeamId.TeamNeutral and l_Player.soldier ~= nil then
			s_Enemies[#s_Enemies + 1] = l_Player
		end
	end
	if #s_Enemies == 0 then
		return nil
	end
	return s_Enemies[MathUtils:GetRandomInt(1, #s_Enemies)].soldier.worldTransform.trans:Clone()
end

---@param p_Goal integer|nil
---@param p_Route integer[]|nil the route there, if known
function Bot:_ZoneRouteTo(p_Goal, p_Route)
	local s_State = self.m_Zone
	---@cast s_State -nil
	s_State.Goal = p_Goal
	s_State.Targets = {}
	s_State.Step = 1
	s_State.Waiting = false
	s_State.Progress = math.huge
	s_State.Stuck = 0.0
	if p_Goal ~= nil then
		-- Away from where its team was killed lately (not in a vehicle: the danger is on the mesh of the soldiers).
		local s_Danger = not s_State.Vehicle and m_NavRoutes:Danger(self.m_RouteSeed, self.m_Player.teamId) or nil
		local s_Route = p_Route or m_NavZones:Route(s_State.Zone, s_State.Point, p_Goal, self.m_RouteSeed, s_Danger,
			self:_ZoneOtherWays(), not s_State.Vehicle and m_NavZones:GetTrail(self.m_Player.teamId) or nil)
		if s_Route ~= nil then
			if not s_State.Vehicle then
				m_NavZones:MarkTrail(s_State.Zone, s_Route, self.m_Player.teamId, self.m_RouteSeed)
			end
			s_State.Targets = m_NavZones:Positions(s_State.Zone, s_Route,
				not s_State.Vehicle and self.m_RouteSeed or nil)
		end
	end
	-- The route starts at the point of the bot: if it isn't there (spawned up to ZONE_SPAWN_RANGE away, halfway to the
	-- next point), first to it. Straight to the second point the way can lead through a wall. Not where the bot stands in
	-- the open around its point and the first target is in the open as well (_ZoneInLine): it would turn round to a point
	-- it passed already at each new route (after a fight, a new goal).
	local s_Soldier = self.m_Player.soldier
	local s_Start = s_State.Zone.Points[s_State.Point]
	if not s_State.Vehicle and s_Soldier ~= nil and s_Start ~= nil then
		local s_Here = s_Soldier.worldTransform.trans
		local s_DeltaX = s_Start.Position.x - s_Here.x
		local s_DeltaZ = s_Start.Position.z - s_Here.z
		local s_Distance = math.sqrt(s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ)
		if s_Distance > ZONE_OFF_POINT then
			local s_Target = { Position = s_Start.Position, Flags = s_Start.Flags, Point = s_State.Point }
			table.insert(s_State.Targets, 1, s_Target)
			if self:_ZoneInLine(s_State, s_Target, s_Start, s_Here, s_Distance) then
				table.remove(s_State.Targets, 1)
			end
		end
	end
end

---Back on the network from where the bot is now, e.g. after a fight. Keeps the goal unless p_NewGoal.
---@param p_NewGoal boolean
function Bot:_ZoneReplan(p_NewGoal)
	local s_State = self.m_Zone
	if s_State == nil or self.m_Player.soldier == nil then
		return
	end
	self:_ZoneBackOnMesh()

	if s_State.Exit ~= nil then
		self:_ZoneRouteToExit(s_State.Exit)
	elseif p_NewGoal or s_State.Goal == nil then
		self:_ZoneNewGoal()
	else
		self:_ZoneRouteTo(s_State.Goal)
	end
end

---As _ZoneReplan, for a long way (not within the zone of the objective): it is searched in the background
---(_ZoneSearched). At once it took up to 80 ms on a wide mesh.
---@return boolean false: no long way, nothing changed
function Bot:_ZoneSearchAgain()
	local s_State = self.m_Zone
	if s_State == nil or s_State.Vehicle or self._Objective == '' or self._MeshTour ~= nil or self.m_Border ~= nil
		or (s_State.Exit == nil and s_State.Zone.InsideSet[s_State.Point]) then
		return false
	end
	self:_ZoneBackOnMesh()
	s_State.Objective = nil
	s_State.Exit = nil
	s_State.Search = nil
	s_State.Targets = {}
	s_State.Step = 1
	return true
end

---The point of the bot is the one closest to where it is now.
function Bot:_ZoneBackOnMesh()
	local s_State = self.m_Zone
	---@cast s_State -nil
	local s_Soldier = self.m_Player.soldier
	local s_Position = s_State.Vehicle and self.m_Player.controlledControllable ~= nil
		and self.m_Player.controlledControllable.transform.trans or self:_OnGround(s_Soldier.worldTransform.trans)
	local s_Point = s_State.Vehicle and m_NavZones:Closest(s_State.Zone, s_Position, s_State.Avoid)
		or not s_State.Vehicle and m_NavZones:ClosestFree(s_State.Zone, s_Position, s_State.Avoid) or nil
	if s_Point ~= nil then
		s_State.Point = s_Point
	end
	s_State.Avoid = nil
end

---Without a route over the mesh (NavRoutes): the junction of a path of the routes closest to the objective, else of
---any other path the bot can take (not the dead end of another objective).
---@param p_Objective string
---@return NavZoneJunction|nil
function Bot:_ZoneBestExit(p_Objective)
	local s_State = self.m_Zone
	---@cast s_State -nil

	local s_Best = nil
	local s_BestNavigation = false
	local s_BestDistance = math.huge
	local s_Fallback = nil

	for l_Index = 1, #s_State.Zone.Junctions do
		local l_Junction = s_State.Zone.Junctions[l_Index]
		local s_Waypoint = l_Junction.Waypoint
		local s_First = s_Waypoint and m_NodeCollection:GetFirst(s_Waypoint.PathIndex)
		-- Soldiers leave on paths they may walk, vehicles on vehicle-paths for land. Only junctions the bot can reach.
		local s_Usable = false
		if s_Waypoint ~= nil and type(s_First) == 'table'
			and s_State.Zone.Part[l_Junction.Point] == s_State.Zone.Part[s_State.Point] then
			if s_State.Vehicle then
				s_Usable = s_First.Data ~= nil and type(s_First.Data.Vehicles) == 'table' and table.has(s_First.Data.Vehicles, 'land')
			else
				s_Usable = m_PathSwitcher:IsWalkable(s_Waypoint.PathIndex)
			end
		end
		-- Dead ends of other objectives (the way to a vehicle, a beacon) lead nowhere: the bot would walk it to its end,
		-- get onto the mesh there and take it again.
		local s_Route = s_Usable and not s_State.Vehicle and m_NavRoutes:IsRoutePath(s_Waypoint.PathIndex)
		if s_Usable and not s_Route and not s_State.Vehicle then
			local s_Objectives = s_First.Data and s_First.Data.Objectives or {}
			s_Usable = #s_Objectives == 0 or table.has(s_Objectives, p_Objective)
		end
		-- Across a network at the end of a path: not back onto that path (it leads back where the vehicle came from).
		if s_Usable and s_State.Transit ~= nil and s_Waypoint ~= nil and s_Waypoint.PathIndex == s_State.Transit then
			s_Fallback = s_Fallback or l_Junction
			s_Usable = false
		end
		if s_Usable then
			---@cast s_Waypoint Waypoint
			local s_Distance = g_GameDirector:_GetDistanceFromObjective(p_Objective, s_Waypoint.Position)
			if (s_Route and not s_BestNavigation) or (s_Route == s_BestNavigation and s_Distance < s_BestDistance) then
				s_Best = l_Junction
				s_BestNavigation = s_Route
				s_BestDistance = s_Distance
			end
		end
	end
	return s_Best or s_Fallback
end

---@param p_Junction NavZoneJunction
---@param p_Route? integer[] the points of the way there, if known
function Bot:_ZoneRouteToExit(p_Junction, p_Route)
	local s_State = self.m_Zone
	---@cast s_State -nil
	s_State.Exit = p_Junction
	self:_ZoneRouteTo(p_Junction.Point, p_Route)
	-- At last the way to the waypoint of the junction, and the waypoint itself.
	for l_Index = 1, #p_Junction.Corners do
		s_State.Targets[#s_State.Targets + 1] = { Position = p_Junction.Corners[l_Index], Flags = 0 }
	end
	s_State.Targets[#s_State.Targets + 1] = { Position = p_Junction.Waypoint.Position, Flags = 0 }
end

-- Waypoints looked at each way along a vehicle-path for the one closest to the objective (_VehicleDirectionTo).
local VEHICLE_DIRECTION_LOOKAHEAD = 60

---The way along the path of the waypoint that gets closer to the objective: the one with the waypoint closest to it
---within VEHICLE_DIRECTION_LOOKAHEAD. For vehicle-paths without objectives (ObjectiveDirection finds nothing): XP5_003,
---vehicles that left the network of the US base onto path 58 drove it back into the base, out again, round and round.
---@param p_Waypoint Waypoint
---@param p_Objective string
---@return string|nil 'Next' or 'Previous'
function Bot:_VehicleDirectionTo(p_Waypoint, p_Objective)
	local s_Best = { Next = math.huge, Previous = math.huge }
	for l_Direction, _ in pairs(s_Best) do
		local s_Waypoint = p_Waypoint
		for _ = 1, VEHICLE_DIRECTION_LOOKAHEAD do
			s_Waypoint = s_Waypoint[l_Direction]
			if s_Waypoint == nil or s_Waypoint.PathIndex ~= p_Waypoint.PathIndex then
				break
			end
			local s_Distance = g_GameDirector:_GetDistanceFromObjective(p_Objective, s_Waypoint.Position)
			if s_Distance < s_Best[l_Direction] then
				s_Best[l_Direction] = s_Distance
			end
		end
	end
	if s_Best.Next == s_Best.Previous then
		return nil
	end
	return s_Best.Next < s_Best.Previous and 'Next' or 'Previous'
end

---Back to the waypoints: on the path of the junction (or the closest path), heading for the objective.
---@param p_Junction NavZoneJunction|nil
function Bot:_LeaveZone(p_Junction)
	local s_State = self.m_Zone
	if s_State ~= nil and s_State.Vehicle and s_State.Fails > 0 then
		self._FreeDrivePause = SharedUtils:GetTime() + FREE_DRIVE_PAUSE
	end
	self.m_Zone = nil
	self._TargetPoint = nil
	self._NextTargetPoint = nil
	self._ShootWayPoints = {}

	local s_Waypoint = p_Junction and p_Junction.Waypoint
	self.m_LeftZoneAt = p_Junction ~= nil and { Point = p_Junction.Point, Time = SharedUtils:GetTime() } or nil
	-- The exits it took lately: not again for a while (a loop over junctions next to each other, NavRoutes:Next).
	if p_Junction ~= nil then
		self.m_RecentExits = self.m_RecentExits or {}
		self.m_RecentExits[p_Junction] = SharedUtils:GetTime()
	end
	self.m_LeftMeshTime = SharedUtils:GetTime()
	if s_Waypoint == nil and s_State ~= nil and s_State.Vehicle and self.m_Player.controlledControllable ~= nil then
		-- The closest point of all: of the first ones only, the road 20 m beside it wasn't found and it drove straight to the
		-- start of another one 390 m away (MP_012).
		s_Waypoint = g_GameDirector:FindClosestPath(self.m_Player.controlledControllable.transform.trans, true, true,
			VehicleTerrains.Land)
	elseif s_Waypoint == nil and self.m_Player.soldier ~= nil then
		s_Waypoint = g_GameDirector:FindClosestPath(self.m_Player.soldier.worldTransform.trans, false, true, nil)
	end

	self._NavCame = nil
	if s_Waypoint ~= nil then
		-- Onto the waypoint: there the routes decide the way on (_CheckForZoneEntry), until then towards the objective.
		self._PathIndex = s_Waypoint.PathIndex
		self._CurrentWayPoint = s_Waypoint.PointIndex
		if self._Objective ~= '' then
			local s_Direction = nil
			if s_State == nil or not s_State.Vehicle then
				s_Direction = m_NavRoutes:Direction(s_Waypoint, self._Objective, self.m_RouteSeed, self.m_Player.teamId)
			end
			s_Direction = s_Direction
				or m_NodeCollection:ObjectiveDirection(s_Waypoint, self._Objective, s_State ~= nil and s_State.Vehicle)
			if s_Direction == nil and s_State ~= nil and s_State.Vehicle then
				s_Direction = self:_VehicleDirectionTo(s_Waypoint, self._Objective)
			end
			if s_Direction then
				self._InvertPathDirection = (s_Direction == 'Previous')
			end
		end
	end

	self:CenterPathOffset(2.0)
	self._StuckTimer = 0.0
	self._ObstacleRetryCounter = 0
	self:_ResetObstacleSequence()
	self._LastWayDistance = 1000.0
	m_Logger:Write(self.m_Player.name .. ' leaves the zone of ' .. (s_State and s_State.Zone.Name or '?'))
end

---MCOM: the GameDirector sends up to two bots per team to arm (attackers) or disarm (defenders) it. Their objective
---becomes "mcom N interact", they leave the zone at the action-node of that path, and the action is done there. Also
---called while the bot fights (StateAttacking): the MCOM gets armed while the defenders shoot at the attacker.
---@param p_DeltaTime number
function Bot:UpdateZoneSubObjective(p_DeltaTime)
	local s_State = self.m_Zone
	if s_State == nil or s_State.SubObjective == nil or s_State.Exit ~= nil or self._Objective ~= s_State.Zone.Name then
		return
	end
	-- Only in the zone of the MCOM: on the way there the bot would hold one of the two places for a long time.
	if not s_State.Zone.InsideSet[s_State.Point] then
		return
	end
	s_State.SubTimer = s_State.SubTimer + p_DeltaTime
	if s_State.SubTimer >= ZONE_SUBOBJECTIVE_CYCLE then
		s_State.SubTimer = 0.0
		g_GameDirector:UseSubobjective(self.m_Id, self.m_Player.teamId, s_State.SubObjective)
	end
end

---Rush: the bot left the combat area (GameDirector:OnCombatArea). The area of the next stage opens a while after the
---stage before fell, but the objectives are the new MCOMs at once. On the mesh the bot walks back to the point it
---reached last (inside) and waits there, off the mesh it turns around on its path. Then it tries again.
function Bot:OnCombatAreaLeft()
	if self.m_Player.soldier == nil or self._MeshTour ~= nil then
		return
	end
	local s_Border = { Left = SharedUtils:GetTime(), Returned = nil, Inverted = false }
	self.m_Border = s_Border
	local s_State = self.m_Zone
	if s_State ~= nil and not s_State.Vehicle then
		s_State.Exit = nil
		s_State.Action = nil
		s_State.SubObjective = nil
		-- Back to a point it passed a bit behind it (inside), the oldest one it knows if none is that far. It stops as soon
		-- as it is inside again (OnCombatAreaReturned).
		local s_Here = self.m_Player.soldier.worldTransform.trans
		local s_Back = s_State.Point
		local s_Trail = s_State.Trail or {}
		for l_Index = #s_Trail, 1, -1 do
			s_Back = s_Trail[l_Index]
			local s_Point = s_State.Zone.Points[s_Back]
			if s_Point ~= nil and s_Point.Position:Distance(s_Here) >= BORDER_BACK then
				break
			end
		end
		self:_ZoneRouteTo(s_Back)
		local s_Point = s_State.Zone.Points[s_Back]
		if s_Point ~= nil and #s_State.Targets == 0 then
			s_State.Targets = { { Position = s_Point.Position, Flags = s_Point.Flags, Point = s_Back } }
		end
	else
		self._InvertPathDirection = not self._InvertPathDirection
		s_Border.Inverted = true
	end
end

---Rush: back in the combat area: waits there (UpdateBorder), off the mesh it turns around again.
function Bot:OnCombatAreaReturned()
	local s_Border = self.m_Border
	if s_Border == nil then
		return
	end
	s_Border.Returned = SharedUtils:GetTime()
	local s_State = self.m_Zone
	if s_State ~= nil and not s_State.Vehicle then
		-- Inside again: it waits right here.
		s_State.Targets = {}
		s_State.Step = 1
	elseif s_Border.Inverted and s_State == nil then
		self._InvertPathDirection = not self._InvertPathDirection
		s_Border.Inverted = false
	end
end

---Remembers the point the bot reached (the last TRAIL_POINTS), the way back from the border of the combat area.
---@param p_State BotZoneState
function Bot:_ZoneTrail(p_State)
	local s_Trail = p_State.Trail
	if s_Trail == nil then
		s_Trail = {}
		p_State.Trail = s_Trail
	end
	if s_Trail[#s_Trail] ~= p_State.Point then
		s_Trail[#s_Trail + 1] = p_State.Point
		if #s_Trail > TRAIL_POINTS then
			table.remove(s_Trail, 1)
		end
	end
end

---Rush: the end of the wait at the border (GameDirector, about every second).
function Bot:UpdateBorder()
	local s_Border = self.m_Border
	if s_Border == nil then
		return
	end
	local s_Now = SharedUtils:GetTime()
	if self.m_Player.soldier == nil then
		self.m_Border = nil
	elseif s_Border.Returned == nil and s_Now - s_Border.Left > BORDER_GIVE_UP then
		-- Never came back: it was outside already. On to the objective.
		self.m_Border = nil
		if s_Border.Inverted and self.m_Zone == nil then
			self._InvertPathDirection = not self._InvertPathDirection
		end
	elseif s_Border.Returned ~= nil and s_Now - s_Border.Returned > BORDER_WAIT then
		self.m_Border = nil
	else
		return
	end
	-- Decides anew where to go (UpdateZoneMovement). Not here: all bots that wait at the border try again in one frame.
	if self.m_Zone ~= nil and not self.m_Zone.Vehicle then
		self.m_Zone.Objective = nil
		self.m_Zone.Exit = nil
	end
end

---Whether the bot is in the zone it was sent to. Not while it only crosses the spawns or another zone on its way: on small
---levels nearly the whole mesh is in some zone (MP_001 Rush, four of five points), the attackers walked to the first MCOM.
---@param p_State BotZoneState
---@return boolean
function Bot:_ZoneArrived(p_State)
	local s_Zone = p_State.Zone
	if s_Zone.Kind == 'mesh' then
		return true
	end
	if s_Zone.Kind == 'base' and self._Objective ~= '' then
		return false
	end
	return s_Zone.InsideSet[p_State.Point] == true
end

---Movement in the zone, instead of Bot:UpdateNormalMovement.
---@param p_DeltaTime number
---@return boolean true while the bot is in the zone
function Bot:UpdateZoneMovement(p_DeltaTime)
	local s_State = self.m_Zone
	local s_Soldier = self.m_Player.soldier
	if s_State == nil or s_Soldier == nil then
		return false
	end
	-- On foot with the vehicle-network of its vehicle (destroyed under it, _OnFootAgain wasn't called): onto the mesh
	-- where it lands.
	if s_State.Vehicle then
		self.m_Zone = nil
		self._MeshAfterExit = true
		return false
	end

	-- After a fight: back on the network from where the bot is now.
	if #self._ShootWayPoints > 0 then
		self._ShootWayPoints = {}
		if not self:_ZoneSearchAgain() then
			self:_ZoneReplan(false)
		end
	end

	self:UpdateZoneSubObjective(p_DeltaTime)

	-- New objective: decide anew where to go (not while it waits at the border of the combat area, UpdateBorder).
	-- Until its way is found it goes on as before.
	local s_Undecided = self._Objective ~= s_State.Objective and (s_State.Exit == nil or self._Objective ~= '') and self.m_Border == nil
	if s_Undecided and self:_ZoneSearched() then
		-- Still on the way from the waypoint of the junction onto the mesh (_EnterZone): that first.
		local s_Lead = s_State.Lead == s_State.Targets and table.move(s_State.Lead, s_State.Step, #s_State.Lead, 1, {}) or {}
		s_State.Lead = nil
		self:_ZoneDecide()
		if self.m_Zone == nil then
			return false
		end
		for l_Index = #s_Lead, 1, -1 do
			table.insert(s_State.Targets, 1, s_Lead[l_Index])
		end
		s_Undecided = false
	end

	-- The fast update skipped a target that was passed already.
	local s_Following = s_State.Targets[s_State.Step + 1]
	if s_Following ~= nil and self._TargetPoint == s_Following then
		local s_Passed = s_State.Targets[s_State.Step]
		if s_Passed ~= nil and s_Passed.Point ~= nil then
			s_State.Point = s_Passed.Point
			if self._MeshTour ~= nil then
				g_MeshTour:Passed(self, s_Passed.Point)
			end
			self:_ZoneTrail(s_State)
		end
		s_State.Step = s_State.Step + 1
	end

	local s_Target = s_State.Targets[s_State.Step]
	if s_Target == nil and s_Undecided then
		s_State.Waiting = true
		self:LookAround(p_DeltaTime)
		return true
	end
	if s_Target == nil then
		-- At the goal: the ways given up on the way there don't count anymore (not at each point: after giving a way
		-- up the bot walks back over points it reaches and would try the same way again forever).
		s_State.Fails = 0
		self.m_ZoneGiveUps = 0
		if s_State.Exit ~= nil then
			self:_LeaveZone(s_State.Exit)
			return false
		end
		if s_State.Action ~= nil then
			return self:_ZoneAction(p_DeltaTime)
		end

		-- In a base the bot only waits for its objective, on the mesh outside of the zones as well. At the border of the
		-- combat area until it tries again (UpdateBorder).
		if s_State.Zone.Kind == 'base' or (s_State.Zone.Kind == 'mesh' and not self:_ZoneRoams()) or self.m_Border ~= nil then
			s_State.Waiting = true
			self:LookAround(p_DeltaTime)
			return true
		end

		-- At the goal: look around for a while, then the next one.
		if s_State.Wait > 0.0 then
			s_State.Waiting = true
			s_State.Wait = s_State.Wait - p_DeltaTime
			local s_Point = s_State.Goal and s_State.Zone.Points[s_State.Goal]
			if self:_ZoneDefends(s_State) and s_Point ~= nil and s_Point.Cover >= 3
				and s_Soldier.pose ~= CharacterPoseType.CharacterPoseType_Crouch then
				s_Soldier:SetPose(CharacterPoseType.CharacterPoseType_Crouch, true, true)
			end
			self:LookAround(p_DeltaTime)
			return true
		end

		self:_ZoneNewGoal()
		return true
	end

	-- On the way to a vehicle: in as soon as the bot is next to it, or doesn't get closer from where it gets in.
	if s_State.Action ~= nil and s_State.Action.Kind == 'vehicle' and not s_Undecided then
		local s_Ok, s_VehiclePosition = pcall(function() return s_State.Action.Entity.transform.trans end)
		if s_Ok and s_VehiclePosition ~= nil then
			local s_Here = s_Soldier.worldTransform.trans
			local s_DeltaX = s_VehiclePosition.x - s_Here.x
			local s_DeltaZ = s_VehiclePosition.z - s_Here.z
			local s_Near = math.sqrt(s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ)
			if math.abs(s_VehiclePosition.y - s_Here.y) <= ZONE_VEHICLE_FLOOR
				and (s_Near <= ZONE_VEHICLE_NEAR or (s_Near <= ZONE_VEHICLE_REACH and s_State.Stuck > ZONE_JUMP_TIME)) then
				return self:_ZoneAction(p_DeltaTime)
			end
		end
	end

	-- Walking.
	s_State.Waiting = false
	self._DefendTimer = 0.0
	self._WayWaitTimer = 0.0
	local s_TargetPoint = s_Target.Point and s_State.Zone.Points[s_Target.Point]
	local s_Position = s_Soldier.worldTransform.trans
	local s_DeltaX = s_Target.Position.x - s_Position.x
	local s_DeltaZ = s_Target.Position.z - s_Position.z
	local s_Distance = math.sqrt(s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ)
	local s_Narrow = (s_TargetPoint ~= nil and s_TargetPoint.Clearance < ZONE_NARROW)
		or (s_Distance < ZONE_STEEP_RANGE and math.abs(s_Target.Position.y - s_Position.y) > ZONE_STEEP)
	local s_OnStairs = self:_ZoneOnStairs(s_State, s_Target)
	s_Narrow = s_Narrow or (s_OnStairs and not s_State.Vehicle and s_Distance < ZONE_TURN_DISTANCE
		and math.min(s_Target.RoomLeft or 0.0, s_Target.RoomRight or 0.0) < ZONE_STAIR_ROOM)
	-- Rush: a defender still far from its MCOM runs to it (walked the last 50 m in the zone, the attackers were there
	-- first), and while it is armed (walked until it had the job to disarm it; always sprinting in the zone the
	-- defenders held it worse).
	local s_Center = s_State.Zone.Center
	local s_ToMcom = s_State.Zone.Kind == 'mcom' and self:_ZoneDefends(s_State)
		and ((s_Center.x - s_Position.x) ^ 2 + (s_Center.z - s_Position.z) ^ 2 > Registry.BOT.RUSH_DEFEND_SPRINT_DISTANCE ^ 2
			or g_GameDirector:IsMcomArmed(s_State.Zone.Name))
	-- The reason only for the debug-snapshot (DebugSnapshots).
	if s_Target.Flags & NavZoneFlags.Crouch ~= 0 then
		self.m_ActiveSpeedValue = BotMoveSpeeds.SlowCrouch
		self._ZoneSpeedReason = 'crouch'
	elseif s_Narrow or (s_State.Exit == nil and s_State.Action == nil and s_Target.Flags & NavZoneFlags.InZone ~= 0
			and self:_ZoneArrived(s_State) and not s_ToMcom) then
		-- Walking around in the zone. On the way out (to the next objective) and to arm or disarm the bot runs: the fuse is
		-- 25 s (MP_013: 23 m in 18 s walking to disarm).
		self.m_ActiveSpeedValue = BotMoveSpeeds.Normal
		self._ZoneSpeedReason = s_Narrow and ((s_TargetPoint ~= nil and s_TargetPoint.Clearance < ZONE_NARROW)
			and 'narrow' or 'steep') or 'zone'
	else
		self.m_ActiveSpeedValue = BotMoveSpeeds.Sprint
		self._ZoneSpeedReason = 'sprint'
	end
	self:_ApplyReactionAction(p_DeltaTime)
	if Config.OverWriteBotSpeedMode ~= BotMoveSpeeds.NoMovement then
		self.m_ActiveSpeedValue = Config.OverWriteBotSpeedMode
	end

	self._TargetPoint = s_Target
	self._NextTargetPoint = s_State.Targets[s_State.Step + 1]


	-- Close to the target but facing away: slow down while turning (a bot can only turn so fast while it runs).
	if s_Distance < ZONE_TURN_DISTANCE and self.m_Input ~= nil
		and self.m_ActiveSpeedValue ~= BotMoveSpeeds.SlowCrouch and self.m_ActiveSpeedValue ~= BotMoveSpeeds.NoMovement then
		local s_Atan = math.atan(s_DeltaZ, s_DeltaX)
		local s_Yaw = (s_Atan > math.pi / 2) and (s_Atan - math.pi / 2) or (s_Atan + 3 * math.pi / 2)
		local s_Turn = math.abs(self.m_Input.authoritativeAimingYaw - s_Yaw) % (2 * math.pi)
		if s_Turn > math.pi then
			s_Turn = 2 * math.pi - s_Turn
		end
		if s_Turn > ZONE_TURN_ANGLE then
			self.m_ActiveSpeedValue = BotMoveSpeeds.Slow
			self._ZoneSpeedReason = 'turn'
		end
	end

	-- Where the soldier who recorded the way jumped (a step into a train, over a railing): jump as well.
	-- Over an obstacle as long as the bot is still in front of it.
	if s_Target.Flags & NavZoneFlags.Jump ~= 0 and s_Distance < ZONE_JUMP_RANGE
		and (s_Target.Flags & NavZoneFlags.Over == 0 or s_Target.Position.y - s_Position.y > ZONE_JUMP_OVER) then
		self:_SetInput(EntryInputActionEnum.EIAJump, 1)
		self:_SetInput(EntryInputActionEnum.EIAQuicktimeJumpClimb, 1)
	end

	local s_Reach = (s_Target.Point ~= nil and not s_Narrow) and ZONE_REACH_POINT or ZONE_REACH_CORNER
	if self.m_ActiveSpeedValue == BotMoveSpeeds.Sprint then
		s_Reach = s_Reach * ZONE_REACH_SPRINT
	end
	s_Reach = self:_ZoneSmooth(s_State, s_Target, s_TargetPoint, s_Distance, s_Reach, s_Narrow)
	local s_Above = s_Target.Position.y - s_Position.y
	local s_Below, s_Up = ZONE_REACH_HEIGHT, ZONE_REACH_HEIGHT
	if s_TargetPoint ~= nil and s_TargetPoint.Clearance >= ZONE_NARROW then
		s_Up = ZONE_REACH_SUNKEN
	elseif s_OnStairs then
		if s_State.Stuck < ZONE_REACH_STEEP_TIME then
			s_Reach, s_Below, s_Up = math.min(s_Reach, ZONE_REACH_STEEP), ZONE_REACH_STEEP_UP, ZONE_REACH_STEEP_UP
		else
			-- The ground can lie lower than the census measured it (MP_018 at (-415, -463): 1.7 m, the bots circled below
			-- the corner for good): right below it counts.
			s_Reach = math.min(s_Reach, ZONE_REACH_STEEP_LATE)
			s_Up = s_Distance < ZONE_REACH_STEEP and ZONE_REACH_SUNKEN or ZONE_REACH_HEIGHT
		end
	end
	if (s_Distance < s_Reach and s_Above > -s_Below and s_Above < s_Up)
		or self:_ZoneInLine(s_State, s_Target, s_TargetPoint, s_Position, s_Distance) then
		if s_Target.Point ~= nil then
			s_State.Point = s_Target.Point
			if self._MeshTour ~= nil then
				g_MeshTour:Passed(self, s_Target.Point)
			end
			self:_ZoneTrail(s_State)
		end
		s_State.Step = s_State.Step + 1
		s_State.Progress = math.huge
		s_State.Stuck = 0.0
		self._CrowdTime = 0.0
		self._LastWayDistance = 1000.0
		return true
	end

	-- Fallen off (a narrow ramp, stairs without a railing): far below the way from the last target to this one. The bot
	-- walks round and tries again, always with some progress: count it as a way given up at once.
	local s_From = s_State.Targets[s_State.Step - 1]
	local s_FromPosition = s_From ~= nil and s_From.Position
		or (s_State.Zone.Points[s_State.Point] and s_State.Zone.Points[s_State.Point].Position)
	if s_FromPosition ~= nil and s_State.FallTime + ZONE_FALL_PAUSE < SharedUtils:GetTime() then
		local s_LengthX = s_Target.Position.x - s_FromPosition.x
		local s_LengthZ = s_Target.Position.z - s_FromPosition.z
		local s_Length = math.sqrt(s_LengthX * s_LengthX + s_LengthZ * s_LengthZ)
		local s_Share = 0.0
		if s_Length > 0.1 then
			s_Share = math.max(0.0, math.min(1.0, 1.0 - s_Distance / s_Length))
		end
		local s_Expected = s_FromPosition.y + (s_Target.Position.y - s_FromPosition.y) * s_Share
		if s_OnStairs and s_Position.y < s_Expected - ZONE_STAIR_FALL
			and s_Position.y < math.min(s_FromPosition.y, s_Target.Position.y) - ZONE_STAIR_FALL * 0.5
			and self:_ZoneBackToStairs(s_State, s_Position) then
			s_State.FallTime = SharedUtils:GetTime()
			return true
		end
		if s_Position.y < s_Expected - ZONE_FALL
			and s_Position.y < math.min(s_FromPosition.y, s_Target.Position.y) - ZONE_FALL_BELOW then
			s_State.FallTime = SharedUtils:GetTime()
			m_Logger:Write(self.m_Player.name .. ' fell off the way in the zone of ' .. s_State.Zone.Name)
			if self:_ZoneGiveUpConnection(s_Position, s_Target.Position) then
				return false
			end
			return true
		end
	end

	-- Stuck: jump now and then, give the way up after a while, the zone after a few ways.
	if s_Distance < s_State.Progress - ZONE_MIN_PROGRESS then
		s_State.Progress = s_Distance
		s_State.Stuck = 0.0
	else
		s_State.Stuck = s_State.Stuck + p_DeltaTime
	end

	-- Beside the free ground of its way: back onto it first.
	local s_Back = s_State.Stuck < ZONE_BACK_TIME and self:_ZoneBackOnWay(s_State, s_Target, s_FromPosition, s_Position)

	-- Another bot in the way (Bot:_CrowdHandling): step aside. The way is free, it doesn't count as stuck.
	if self:_CrowdHandling(s_Position, s_Target.Position, p_DeltaTime, s_State.Stuck > ZONE_SIDESTEP_TIME) then
		s_State.Stuck = math.max(0.0, s_State.Stuck - p_DeltaTime)
		return true
	end

	-- A wall in the way that can be shot away (Bot:_TryBreach): that first, then on.
	if s_State.Stuck > ZONE_JUMP_TIME and self:_TryBreach(s_Target.Position, s_Target) then
		s_State.Stuck = 0.0
		s_State.Progress = math.huge
		return true
	end

	-- Off the line of the way (pushed aside, cut a corner): back onto it sideways, the way itself is free. Else a pillar
	-- beside the line holds the bot.
	if s_State.Stuck > ZONE_SIDESTEP_TIME and s_FromPosition ~= nil and not s_Back then
		local s_LineX = s_Target.Position.x - s_FromPosition.x
		local s_LineZ = s_Target.Position.z - s_FromPosition.z
		local s_LineLength = math.sqrt(s_LineX * s_LineX + s_LineZ * s_LineZ)
		if s_LineLength > 0.5 then
			-- Right of the way (looking along it) is (-z, x): positive offset = right of it, strafe left.
			local s_Offset = ((s_Position.x - s_FromPosition.x) * -s_LineZ + (s_Position.z - s_FromPosition.z) * s_LineX)
				/ s_LineLength
			if math.abs(s_Offset) > ZONE_SIDESTEP_OFFSET then
				self:_SetInput(EntryInputActionEnum.EIAStrafe, s_Offset > 0 and -1.0 or 1.0)
			end
		end
	end

	s_State.JumpTimer = s_State.JumpTimer + p_DeltaTime
	if s_State.Stuck > ZONE_JUMP_TIME and s_State.JumpTimer > ZONE_JUMP_TIME then
		s_State.JumpTimer = 0.0
		self:_SetInput(EntryInputActionEnum.EIAJump, 1)
		self:_SetInput(EntryInputActionEnum.EIAQuicktimeJumpClimb, 1)
	end

	if s_State.Stuck > ZONE_STUCK_TIME then
		if self:_ZoneGiveUpConnection(s_Position, s_Target.Position) then
			return false
		end
	end

	return true
end

---Back onto the way (Registry.BOT.ZONE_BACK_ON_WAY): a running bot overshoots a turn, counts a point as reached beside
---it, is pushed aside or strafes in a fight. Straight on to its target from there it ran into what the way leads round (a
---pillar, a railing): most bots that got stuck stood beside the free ground of the mesh. Then it steers to the line of
---its way first, a little ahead, and doesn't sprint. On the free ground (NavZones _Lanes) it goes straight on.
---@param p_State BotZoneState
---@param p_Target { Position: Vec3, RoomLeft: number|nil, RoomRight: number|nil, Point: integer|nil }
---@param p_From Vec3|nil where the way to the target starts
---@param p_Position Vec3 of the soldier
---@return boolean true if it steers back
function Bot:_ZoneBackOnWay(p_State, p_Target, p_From, p_Position)
	if not Registry.BOT.ZONE_BACK_ON_WAY or p_State.Vehicle or p_From == nil then
		return false
	end
	local s_FromX, s_FromZ = p_From.x, p_From.z
	local s_LineX, s_LineZ = p_Target.Position.x - s_FromX, p_Target.Position.z - s_FromZ
	local s_Length = math.sqrt(s_LineX * s_LineX + s_LineZ * s_LineZ)
	-- To its own point there is no way of the mesh (NavZones:ClosestFree).
	if s_Length < 0.5 then
		return false
	end
	s_LineX, s_LineZ = s_LineX / s_Length, s_LineZ / s_Length
	local s_DeltaX, s_DeltaZ = p_Position.x - s_FromX, p_Position.z - s_FromZ
	local s_Aside = s_DeltaX * s_LineZ - s_DeltaZ * s_LineX -- metres to the right
	local s_Room = s_Aside > 0.0 and p_Target.RoomRight or s_Aside <= 0.0 and p_Target.RoomLeft or 0.0
	if math.abs(s_Aside) <= s_Room + ZONE_BACK_MARGIN then
		return false
	end
	local s_Along = s_DeltaX * s_LineX + s_DeltaZ * s_LineZ + ZONE_BACK_AHEAD
	s_Along = math.max(0.0, math.min(s_Length, s_Along))
	self._TargetPoint = {
		Position = Vec3(s_FromX + s_LineX * s_Along, p_Position.y, s_FromZ + s_LineZ * s_Along),
	}
	-- The fast update doesn't skip it (UpdateTargetMovement).
	self._NextTargetPoint = nil
	if self.m_ActiveSpeedValue == BotMoveSpeeds.Sprint then
		self.m_ActiveSpeedValue = BotMoveSpeeds.Normal
		self._ZoneSpeedReason = 'back'
	end
	return true
end

---Smoothing (Registry.BOT.ZONE_SMOOTHING): from a point of the mesh on to the next one, the bot turns before it gets
---there instead of walking to it and turning on the spot. Within ZONE_SMOOTH_ROOM of the point it already steers to a
---spot on the way to the next one (further along the closer it gets), and it counts the point as reached as soon as it
---is within ZONE_SMOOTH_ROOM of it. Both only as far as there is room around this and the next point (their clearance),
---not at corners around walls, narrow ways, steps and where the bot has to crouch.
---@param p_State BotZoneState
---@param p_Target { Position: Vec3, Flags: integer, Point: integer|nil }
---@param p_TargetPoint NavZonePoint|nil
---@param p_Distance number horizontal metres to the target
---@param p_Reach number
---@param p_Narrow boolean
---@return number the distance at which the target counts as reached
function Bot:_ZoneSmooth(p_State, p_Target, p_TargetPoint, p_Distance, p_Reach, p_Narrow)
	local s_Next = p_State.Targets[p_State.Step + 1]
	if not Registry.BOT.ZONE_SMOOTHING or p_Narrow or p_TargetPoint == nil or s_Next == nil or s_Next.Point == nil
		or p_Target.Flags & NavZoneFlags.Crouch ~= 0 or s_Next.Flags & NavZoneFlags.Crouch ~= 0
		or math.abs(s_Next.Position.y - p_Target.Position.y) > ZONE_STEEP then
		return p_Reach
	end
	local s_NextPoint = p_State.Zone.Points[s_Next.Point]
	local s_Room = math.min(ZONE_SMOOTH_ROOM, p_TargetPoint.Clearance - (p_Target.Shift or 0.0),
		s_NextPoint and s_NextPoint.Clearance - (s_Next.Shift or 0.0) or 0.0)
	if s_Room <= p_Reach then
		return p_Reach
	end
	if p_Distance < 2.0 * s_Room then
		local s_DeltaX = s_Next.Position.x - p_Target.Position.x
		local s_DeltaZ = s_Next.Position.z - p_Target.Position.z
		local s_Length = math.sqrt(s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ)
		if s_Length > 0.1 then
			-- From 0 (2 * room away) to the room (at the point) along the way to the next point.
			local s_Along = math.min(s_Length, s_Room * (2.0 - p_Distance / s_Room)) / s_Length
			self._TargetPoint = {
				Position = Vec3(p_Target.Position.x + s_DeltaX * s_Along, p_Target.Position.y,
					p_Target.Position.z + s_DeltaZ * s_Along),
			}
		end
	end
	return s_Room
end

---Whether the way climbs or drops steeply right before or after the target (stairs, a ramp).
---@param p_State BotZoneState
---@param p_Target { Position: Vec3 }
---@return boolean
function Bot:_ZoneOnStairs(p_State, p_Target)
	local s_Here = p_Target.Position
	for l_Offset = -1, 1, 2 do
		local s_Other = p_State.Targets[p_State.Step + l_Offset]
		local s_Position = s_Other ~= nil and s_Other.Position
		if not s_Position and l_Offset == -1 and p_State.Zone.Points[p_State.Point] ~= nil then
			s_Position = p_State.Zone.Points[p_State.Point].Position
		end
		if s_Position then
			local s_Rise = math.abs(s_Position.y - s_Here.y)
			local s_Away = math.sqrt((s_Position.x - s_Here.x) ^ 2 + (s_Position.z - s_Here.z) ^ 2)
			if (s_Rise > ZONE_STEEP and s_Away < ZONE_STEEP_RANGE)
				or (s_Rise > ZONE_STAIR_RISE and s_Rise > ZONE_STAIR_SLOPE * s_Away) then
				return true
			end
		end
	end
	return false
end

---Fell off the stairs: back to the last target of this connection at the height it is at now, their foot.
---@param p_State BotZoneState
---@param p_Position Vec3 of the soldier
---@return boolean
function Bot:_ZoneBackToStairs(p_State, p_Position)
	local s_Now = SharedUtils:GetTime()
	local s_To = nil
	for l_Step = p_State.Step, #p_State.Targets do
		s_To = p_State.Targets[l_Step].Point
		if s_To ~= nil then
			break
		end
	end
	local s_Fall = p_State.StairFall
	if s_Fall == nil or s_Fall.Point ~= s_To or s_Now - s_Fall.Time > ZONE_STAIR_FORGET then
		s_Fall = { Point = s_To, Count = 0, Time = s_Now }
		p_State.StairFall = s_Fall
	end
	if s_Fall.Count >= ZONE_STAIR_TRIES then
		return false
	end
	for l_Step = p_State.Step - 1, 1, -1 do
		local s_Target = p_State.Targets[l_Step]
		if (s_Target.Position.x - p_Position.x) ^ 2 + (s_Target.Position.z - p_Position.z) ^ 2 > ZONE_STAIR_BACK ^ 2 then
			return false
		end
		if s_Target.Position.y - p_Position.y < ZONE_STAIR_FOOT then
			s_Fall.Count = s_Fall.Count + 1
			s_Fall.Time = s_Now
			p_State.Step = l_Step
			p_State.Progress = math.huge
			p_State.Stuck = 0.0
			m_Logger:Write(self.m_Player.name .. ' fell off the stairs in the zone of ' .. p_State.Zone.Name)
			return true
		end
		-- The point it passed last: before it the way is another connection.
		if s_Target.Point ~= nil then
			return false
		end
	end
	return false
end

---Look-ahead: the bot goes on to the next target already when the straight way there is free, through the open space
---around its target and around the next point (their clearance). The points of the mesh lie on a grid: a way at an
---angle to it zigzags from point to point, the bot ran it corner by corner. Not for corners (around a wall), jumps,
---crouching or steps, nor in a vehicle. The route stays the same: the passed target counts as reached.
---@param p_State table
---@param p_Target { Position: Vec3, Flags: integer, Point: integer|nil }
---@param p_TargetPoint NavZonePoint|nil
---@param p_Position Vec3 of the soldier
---@param p_Distance number horizontal metres to the target
---@return boolean
function Bot:_ZoneInLine(p_State, p_Target, p_TargetPoint, p_Position, p_Distance)
	local s_Next = p_State.Targets[p_State.Step + 1]
	if not Registry.BOT.ZONE_SMOOTHING or p_State.Vehicle or p_TargetPoint == nil or s_Next == nil
		or s_Next.Point == nil then
		return false
	end
	local s_Special = NavZoneFlags.Jump | NavZoneFlags.Crouch
	if p_Target.Flags & s_Special ~= 0 or s_Next.Flags & s_Special ~= 0 then
		return false
	end
	local s_NextPoint = p_State.Zone.Points[s_Next.Point]
	if s_NextPoint == nil then
		return false
	end
	-- In a lane (NavZones _Lanes) the target lies beside its point.
	local s_Radius = p_TargetPoint.Clearance * ZONE_INLINE_SHARE - ZONE_INLINE_MARGIN - (p_Target.Shift or 0.0)
	local s_NextRadius = s_NextPoint.Clearance * ZONE_INLINE_SHARE - ZONE_INLINE_MARGIN - (s_Next.Shift or 0.0)
	if s_Radius < ZONE_INLINE_MIN or s_NextRadius < ZONE_INLINE_MIN or p_Distance > s_Radius then
		return false
	end
	local s_DeltaX = s_Next.Position.x - p_Target.Position.x
	local s_DeltaZ = s_Next.Position.z - p_Target.Position.z
	if math.sqrt(s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ) > s_Radius + s_NextRadius - ZONE_INLINE_OVERLAP then
		return false
	end
	-- Even ground: the target lies on the way from the soldier to the next one (no step up or down in between).
	local s_ToNextX = s_Next.Position.x - p_Position.x
	local s_ToNextZ = s_Next.Position.z - p_Position.z
	local s_Length = math.sqrt(s_ToNextX * s_ToNextX + s_ToNextZ * s_ToNextZ)
	local s_Share = s_Length > 0.1 and math.max(0.0, math.min(1.0, p_Distance / s_Length)) or 0.0
	local s_Height = p_Position.y + (s_Next.Position.y - p_Position.y) * s_Share
	return math.abs(p_Target.Position.y - s_Height) < ZONE_STEEP
		and math.abs(s_Next.Position.y - p_Target.Position.y) < ZONE_STEEP
end

---At the goal of its action: get into the vehicle, or walk up to the MCOM, look at it and interact (the GameDirector
---gives the bot its MCOM back as objective once it is armed or disarmed, _ZoneDecide then ends this).
---@param p_DeltaTime number
---@return boolean true while the bot is in the zone
function Bot:_ZoneAction(p_DeltaTime)
	local s_State = self.m_Zone
	---@cast s_State -nil
	local s_Action = s_State.Action
	local s_Soldier = self.m_Player.soldier
	s_State.Waiting = false

	if s_Action.Kind == 'vehicle' then
		local s_Entity = s_Action.Entity
		local s_Ok, s_Position = pcall(function() return s_Entity.transform.trans:Clone() end)
		if not s_Ok or s_Position == nil then
			self:SetObjective('')
			return true
		end
		if s_Position:Distance(s_Soldier.worldTransform.trans) > ZONE_VEHICLE_GOAL_REACH then
			-- It drove off meanwhile: the way to where it is now.
			s_State.Action = nil
			self:_ZoneDecide()
			return self.m_Zone ~= nil
		end
		local s_Code = self:_EnterVehicleEntity(s_Entity, false)
		if s_Code == 0 then
			m_Logger:Write(self.m_Player.name .. ' got into ' .. tostring(self._Objective))
			self.m_Zone = nil
			self._ShootWayPoints = {}
			self:FindVehiclePath(s_Position)
			return false
		end
		if m_DebugBridge.m_Enabled then
			m_DebugBridge:Event('vehicle_enter_failed', {
				bot = self.m_Id,
				code = s_Code,
				pos = DebugBridge.Vec(s_Soldier.worldTransform.trans),
			})
		end
		self:SetObjective('')
		return true
	end

	if s_Action.Kind == 'flag' then
		return self:_ZoneFlag(p_DeltaTime, s_Action)
	end

	-- MCOM: up to it (where the soldier stood on the recorded path, else close to the MCOM), then interact.
	s_State.ActionTime = s_State.ActionTime + p_DeltaTime
	local s_Position = s_Soldier.worldTransform.trans
	local s_Goal = s_Action.Stand or s_Action.Position
	local s_DeltaX = s_Goal.x - s_Position.x
	local s_DeltaZ = s_Goal.z - s_Position.z
	local s_Reach = s_Action.Stand ~= nil and 0.5 or ZONE_ARM_DISTANCE
	local s_GoalDistance = math.sqrt(s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ)
	-- On the way round something first (_ZoneArmDetour): to that spot, then on to the goal.
	local s_Via = s_State.ActionVia
	local s_WalkTo = s_Via or s_Goal
	local s_WalkDistance = s_GoalDistance
	if s_Via ~= nil then
		s_WalkDistance = math.sqrt((s_Via.x - s_Position.x) ^ 2 + (s_Via.z - s_Position.z) ^ 2)
		if s_WalkDistance < ZONE_ARM_VIA_REACH then
			s_State.ActionVia = nil
			s_State.ActionBest = math.huge
			s_WalkTo = s_Goal
			s_WalkDistance = s_GoalDistance
		end
	end
	if s_WalkDistance < s_State.ActionBest - ZONE_MIN_PROGRESS then
		s_State.ActionBest = s_WalkDistance
		s_State.ActionStall = 0.0
	else
		s_State.ActionStall = s_State.ActionStall + p_DeltaTime
	end
	-- Longer while it gets closer: the spot can be farther than usual from the mesh (in a room the mesh doesn't reach).
	if s_GoalDistance > s_Reach and s_State.ArmTime == 0.0 and (s_State.ActionTime < ZONE_ARM_APPROACH
			or (s_State.ActionStall < ZONE_ARM_STALL and s_State.ActionTime < ZONE_ARM_APPROACH_MAX)) then
		if s_State.ActionStall > ZONE_ARM_STALL_BREACH and s_Via == nil then
			-- A door of glass, boards in the way (Subway MCOM 7: a ticket office): shoot it away (Bot:_TryBreach).
			if self:_TryBreach(s_Goal, s_Action) then
				s_State.ActionStall = 0.0
				s_State.ActionBest = math.huge
				return true
			end
			-- Something in the way that can't be shot away, the spot close (the selling desk in that ticket office): round
			-- it, to a spot beside the bot with a free way to the goal.
			if s_GoalDistance < ZONE_ARM_DETOUR_RANGE and s_State.ActionDetours < ZONE_ARM_DETOURS then
				s_State.ActionDetours = s_State.ActionDetours + 1
				s_State.ActionVia = self:_ZoneArmDetour(s_Position, s_Goal)
				if s_State.ActionVia ~= nil then
					s_State.ActionStall = 0.0
					s_State.ActionBest = math.huge
					return true
				end
			end
		end
		self.m_ActiveSpeedValue = BotMoveSpeeds.Slow
		self._TargetPoint = { Position = s_WalkTo }
		self._NextTargetPoint = nil
		-- The spot is up a step (XP3_Desert MCOM 2 stands on a platform 0.5 m high the mesh doesn't cover, with an edge
		-- the bot doesn't get over from the mesh; armed from below it doesn't work): jump up, and if that doesn't
		-- get it there, onto the spot (a known one: recorded, or ground found next to the MCOM).
		if s_Goal.y - s_Position.y > ZONE_ARM_STEP_UP and s_GoalDistance < ZONE_ARM_JUMP_RANGE then
			self:_SetInput(EntryInputActionEnum.EIAJump, 1)
			self:_SetInput(EntryInputActionEnum.EIAQuicktimeJumpClimb, 1)
		end
		if (s_State.ActionTime > ZONE_ARM_PLACE_TIME or s_State.ActionStall > ZONE_ARM_STALL_BREACH)
			and s_GoalDistance < ZONE_ARM_PLACE_RANGE then
			local s_Transform = s_Soldier.worldTransform:Clone()
			s_Transform.trans = Vec3(s_Goal.x, s_Goal.y + 0.05, s_Goal.z)
			s_Soldier:SetTransform(s_Transform)
			m_Logger:Write(self.m_Player.name .. ' put onto the spot to arm ' .. tostring(self._Objective))
		end
		return true
	end

	self.m_ActiveSpeedValue = BotMoveSpeeds.NoMovement
	self._TargetPoint = nil
	if s_Action.Yaw ~= nil then
		self._TargetYaw = s_Action.Yaw
	else
		local s_Atan = math.atan(s_Action.Position.z - s_Position.z, s_Action.Position.x - s_Position.x)
		self._TargetYaw = (s_Atan > math.pi / 2) and (s_Atan - math.pi / 2) or (s_Atan + 3 * math.pi / 2)
	end
	-- At the interaction of the engine, from the eyes of the crouching soldier: it can be higher than the ground the bot
	-- stands on (XP3_Desert MCOM 2: 1.2 m, looking down at the ground it never armed it). Else down at the ground.
	local s_Aim = s_Action.Aim
	if s_Aim ~= nil then
		local s_AimX = s_Aim.x - s_Position.x
		local s_AimZ = s_Aim.z - s_Position.z
		local s_Flat = math.max(math.sqrt(s_AimX * s_AimX + s_AimZ * s_AimZ), ZONE_ARM_MIN_FLAT)
		local s_Pitch = math.atan(s_Aim.y - (s_Position.y + ZONE_ARM_EYE), s_Flat)
		self._TargetPitch = math.max(ZONE_ARM_PITCH_MIN, math.min(ZONE_ARM_PITCH_MAX, s_Pitch))
	else
		self._TargetPitch = ZONE_ARM_PITCH
	end
	if s_Soldier.pose ~= CharacterPoseType.CharacterPoseType_Crouch then
		s_Soldier:SetPose(CharacterPoseType.CharacterPoseType_Crouch, true, true)
	end
	self:_SetInput(EntryInputActionEnum.EIAInteract, 1)
	s_State.ArmTime = s_State.ArmTime + p_DeltaTime
	if s_State.ArmTime > ZONE_ARM_TIME then
		-- Doesn't work from here: the MCOM itself again, the GameDirector may send the bot anew.
		m_Logger:Write(self.m_Player.name .. ' could not interact with ' .. tostring(self._Objective))
		local s_Parent = g_GameDirector:_GetObjectiveFromSubObj(self._Objective)
		if s_Parent ~= nil then
			g_GameDirector:McomTryFailed(s_Parent)
		end
		self:SetObjective(s_Parent or '', self._ObjectiveMode)
	end
	return true
end

---Capture the flag, at the points of the mesh next to a flag: onto it. The game picks the flag of the others up for
---the soldier that touches it, scores for the one that brings it to its own flag at its stand, and takes its own flag
---home 80 s after it was dropped. Its own flag the bot guards from where it is; the one that carries the other flag
---walks onto the stand of its own (p_Action.AtStand) and waits there until its flag is back.
---@param p_DeltaTime number
---@param p_Action table
---@return boolean true while the bot is in the zone
function Bot:_ZoneFlag(p_DeltaTime, p_Action)
	local s_State = self.m_Zone
	---@cast s_State -nil
	local s_Flag = p_Action.Flag
	local s_Position = self.m_Player.soldier.worldTransform.trans
	local s_Goal = p_Action.AtStand and s_Flag.Stand or s_Flag.Position
	local s_DeltaX = s_Goal.x - s_Position.x
	local s_DeltaZ = s_Goal.z - s_Position.z
	local s_Distance = math.sqrt(s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ)
	if s_Distance > ZONE_FLAG_REACH or math.abs(s_Goal.y - s_Position.y) > ZONE_FLAG_FLOOR then
		-- It was taken away meanwhile: the way to where it is now.
		s_State.Action = nil
		self:_ZoneDecide()
		return self.m_Zone ~= nil
	end
	local s_OwnFlag = s_Flag.Team == self.m_Player.teamId
	-- Its own flag at home or on the ground (touching it does nothing): it guards it. At the stand of the others while a
	-- mate takes their flag to the own base (GameDirector:_FlagForward): it waits there, the flag comes back.
	local s_Guards = s_OwnFlag and not p_Action.AtStand and s_Flag.State ~= 'carried'
		or not s_OwnFlag and p_Action.AtStand
	if s_Guards then
		s_State.Waiting = true
		self:LookAround(p_DeltaTime)
		return true
	end
	if s_Distance > ZONE_FLAG_TOUCH then
		s_State.ActionTime = s_State.ActionTime + p_DeltaTime
		if s_Distance < s_State.ActionBest - ZONE_MIN_PROGRESS then
			s_State.ActionBest = s_Distance
			s_State.ActionStall = 0.0
		else
			s_State.ActionStall = s_State.ActionStall + p_DeltaTime
		end
		if s_State.ActionStall > ZONE_FLAG_STALL then
			-- Something in the way: from another point next to it.
			m_Logger:Write(self.m_Player.name .. ' does not get to ' .. tostring(self._Objective))
			self:SetObjective('')
			return true
		end
		self.m_ActiveSpeedValue = s_Distance > ZONE_FLAG_SPRINT and BotMoveSpeeds.Sprint or BotMoveSpeeds.Normal
		self._TargetPoint = { Position = s_Goal }
		self._NextTargetPoint = nil
		return true
	end
	-- On it: the game does the rest.
	self.m_ActiveSpeedValue = BotMoveSpeeds.NoMovement
	self._TargetPoint = nil
	s_State.Waiting = true
	self:LookAround(p_DeltaTime)
	return true
end

---Whether nothing is between both positions at ZONE_ARM_RAY_HEIGHTS above them (anything within p_Tolerance of p_To
---doesn't count: the MCOM itself).
---@param p_From Vec3
---@param p_To Vec3
---@param p_Tolerance number
---@return boolean
local function _ArmWayFree(p_From, p_To, p_Tolerance)
	local s_Flags = RayCastFlags.DontCheckCharacter | RayCastFlags.DontCheckRagdoll | RayCastFlags.DontCheckWater
	---@cast s_Flags RayCastFlags
	---@type MaterialFlags|integer
	local s_NoMaterialFlags = 0
	for _, l_Height in ipairs(ZONE_ARM_RAY_HEIGHTS) do
		local s_To = Vec3(p_To.x, p_To.y + l_Height, p_To.z)
		local s_Hit = RaycastManager:CollisionRaycast(Vec3(p_From.x, p_From.y + l_Height, p_From.z), s_To, 1,
			s_NoMaterialFlags, s_Flags)[1]
		if s_Hit ~= nil and s_Hit.position:Distance(s_To) > p_Tolerance then
			return false
		end
	end
	return true
end

---Whether the soldier can walk straight to the spot to arm or disarm the MCOM from where it is: close, about level
---and nothing in between (ZONE_ARM_DIRECT_*).
---@param p_Action table
---@return boolean
function Bot:_ZoneArmDirect(p_Action)
	local s_Soldier = self.m_Player.soldier
	local s_Goal = p_Action.Stand or p_Action.Position
	if s_Soldier == nil or s_Goal == nil then
		return false
	end
	local s_Here = s_Soldier.worldTransform.trans
	local s_DeltaX = s_Goal.x - s_Here.x
	local s_DeltaZ = s_Goal.z - s_Here.z
	return s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ <= ZONE_ARM_DIRECT_RANGE * ZONE_ARM_DIRECT_RANGE
		and math.abs(s_Goal.y - s_Here.y) <= ZONE_ARM_DIRECT_HEIGHT
		and _ArmWayFree(s_Here, s_Goal, ZONE_ARM_RAY_TOLERANCE)
end

---A spot beside the soldier (across the way to the goal, closest first) it can walk to straight and from which the way
---to the goal is free: round a desk, a counter in front of the MCOM.
---@param p_Position Vec3
---@param p_Goal Vec3
---@return Vec3|nil
function Bot:_ZoneArmDetour(p_Position, p_Goal)
	local s_DeltaX = p_Goal.x - p_Position.x
	local s_DeltaZ = p_Goal.z - p_Position.z
	local s_Length = math.sqrt(s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ)
	if s_Length < 0.1 then
		return nil
	end
	local s_SideX = -s_DeltaZ / s_Length
	local s_SideZ = s_DeltaX / s_Length
	for _, l_Offset in ipairs(ZONE_ARM_DETOUR_OFFSETS) do
		for _, l_Side in ipairs({ 1, -1 }) do
			local s_Via = Vec3(p_Position.x + s_SideX * l_Offset * l_Side, p_Position.y,
				p_Position.z + s_SideZ * l_Offset * l_Side)
			if _ArmWayFree(p_Position, s_Via, 0.0) and _ArmWayFree(s_Via, p_Goal, ZONE_ARM_RAY_TOLERANCE) then
				m_Logger:Write(self.m_Player.name .. ' walks round to arm ' .. tostring(self._Objective))
				if m_DebugBridge.m_Enabled then
					m_DebugBridge:Event('arm_detour', { bot = self.m_Id, pos = DebugBridge.Vec(p_Position),
						via = DebugBridge.Vec(s_Via), goal = DebugBridge.Vec(p_Goal) })
				end
				return s_Via
			end
		end
	end
	return nil
end

---Puts the bot onto the point (the next one of its route, behind an obstacle it doesn't get past) if it is close, and
---routes on from there.
---@param p_Position Vec3
---@param p_Point integer
---@param p_Range? number horizontal metres at most (ZONE_FORCE_RANGE)
---@param p_Height? number metres up or down at most (ZONE_FORCE_HEIGHT)
---@return boolean true if the bot was put there
function Bot:_ZoneForceAcross(p_Position, p_Point, p_Range, p_Height)
	local s_State = self.m_Zone
	local s_Soldier = self.m_Player.soldier
	local s_Target = s_State ~= nil and s_State.Zone.Points[p_Point] or nil
	if s_State == nil or s_Soldier == nil or s_Target == nil then
		return false
	end
	local s_DeltaX = s_Target.X - p_Position.x
	local s_DeltaZ = s_Target.Z - p_Position.z
	local s_Range = p_Range or ZONE_FORCE_RANGE
	if s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ > s_Range * s_Range
		or math.abs(s_Target.Y - p_Position.y) > (p_Height or ZONE_FORCE_HEIGHT) or m_NavZones:IsDeadly(p_Point) then
		return false
	end
	m_Logger:Write(self.m_Player.name .. ' put across the blocked way to point ' .. p_Point)
	if m_DebugBridge.m_Enabled then
		m_DebugBridge:Event('zone_force', {
			zone = s_State.Zone.Name,
			to = p_Point - 1,
			pos = DebugBridge.Vec(p_Position),
			target = DebugBridge.Vec(s_Target.Position),
			bot = self.m_Id,
		})
	end
	local s_Transform = s_Soldier.worldTransform:Clone()
	s_Transform.trans = s_Target.Position:Clone()
	s_Soldier:SetTransform(s_Transform)
	self._PutOnto = { Point = p_Point, Time = SharedUtils:GetTime() }
	s_State.Point = p_Point
	s_State.Avoid = nil
	s_State.Fails = 0
	s_State.Stuck = 0.0
	s_State.Progress = math.huge
	self:_ZoneReplan(false)
	return true
end

-- Seconds after the bot was put onto a point in which a death without a killer is the point's (OnDiedAfterPut).
local PUT_DEADLY_TIME = 5.0

---The bot died without a killer: put onto a point of the mesh just before (_ZoneForceAcross, TeleportToMesh), it didn't
---fit there and the game killed it. Nobody is put onto that point again (NavZones:MarkDeadly).
function Bot:OnDiedAfterPut()
	local s_Put = self._PutOnto
	self._PutOnto = nil
	if s_Put == nil or SharedUtils:GetTime() - s_Put.Time > PUT_DEADLY_TIME then
		return
	end
	m_NavZones:MarkDeadly(s_Put.Point)
	if m_DebugBridge.m_Enabled then
		local s_Point = m_NavZones:GetMesh() and m_NavZones:GetMesh().Points[s_Put.Point]
		m_DebugBridge:Event('deadly_point', { bot = self.m_Id, point = s_Put.Point - 1,
			pos = s_Point and DebugBridge.Vec(s_Point.Position) or nil })
	end
end

---Whether the points are connected straight (no corners round something in between).
---@param p_Zone NavZone
---@param p_A integer
---@param p_B integer
---@return boolean
local function _IsStraightConnection(p_Zone, p_A, p_B)
	local s_Neighbours = p_Zone.Neighbours[p_A] or {}
	for l_Index = 1, #s_Neighbours do
		local l_Edge = s_Neighbours[l_Index]
		if l_Edge.To == p_B then
			return l_Edge.Corners == nil or #l_Edge.Corners == 0
		end
	end
	return false
end

---The bot doesn't get along to the next point: all bots avoid this connection from now on, the bot takes another
---way. After ZONE_MAX_FAILS of them in a row it goes back to the waypoints.
---@param p_Position Vec3
---@param p_Target Vec3
---@return boolean true if the bot left the zone
function Bot:_ZoneGiveUpConnection(p_Position, p_Target)
	local s_State = self.m_Zone
	---@cast s_State -nil
	s_State.Fails = s_State.Fails + 1
	m_Logger:Write(self.m_Player.name .. ' stuck in the zone of ' .. s_State.Zone.Name .. ' (' .. s_State.Fails .. ')')

	local s_Next = nil
	for l_Step = s_State.Step, #s_State.Targets do
		if s_State.Targets[l_Step].Point ~= nil then
			s_Next = s_State.Targets[l_Step].Point
			break
		end
	end
	-- The connection is the one of the route: from its last point before the target (the bot may have passed it
	-- without the point being counted).
	for l_Step = s_State.Step - 1, 1, -1 do
		if s_State.Targets[l_Step].Point ~= nil then
			s_State.Point = s_State.Targets[l_Step].Point
			break
		end
	end
	-- Others in the way all the time (Bot:_CrowdHandling, given up after CROWD_MAX_TIME): the way itself may be free,
	-- only this bot takes another one.
	local s_Crowded = not s_State.Vehicle and self:_CrowdStep(p_Position, p_Target) ~= nil
	local s_From = nil
	if s_Crowded then
		m_Logger:Write(self.m_Player.name .. ' crowded in the zone of ' .. s_State.Zone.Name)
	elseif s_Next ~= nil and s_Next ~= s_State.Point then
		s_From = s_State.Point
	elseif s_Next ~= nil then
		-- It didn't get back to its own point (pushed off, came onto the mesh beside it): the way there from the point it
		-- stands at is blocked (a railing, a bench the census and the checks don't see), for all bots. Only a straight
		-- connection: one with corners goes round what the bot walked into straight, its next route takes it
		-- (s_State.Avoid below). MP_Subway conquest: bots back on the other side of a barrier at (-166.6, 65, -431)
		-- blamed the connection that leads through its gap over a corner.
		local s_Near = m_NavZones:Closest(s_State.Zone, p_Position, s_Next)
		if s_Near ~= nil and s_Near ~= s_Next and _IsStraightConnection(s_State.Zone, s_Near, s_Next) then
			s_From = s_Near
		end
	end
	-- Far below both points: it fell off (into the water of the well deck of the MP_017 ship, a pit), the connection is
	-- not to blame. Blocked three times there, the dock of the ship was cut off and nobody got to the boats any more.
	if s_From ~= nil and s_Next ~= nil then
		local s_FromPoint = s_State.Zone.Points[s_From]
		local s_NextPoint = s_State.Zone.Points[s_Next]
		if s_FromPoint ~= nil and s_NextPoint ~= nil
			and p_Position.y < math.min(s_FromPoint.Position.y, s_NextPoint.Position.y) - ZONE_FELL then
			s_From = nil
		end
	end
	if s_From ~= nil and self._MeshTour == nil then
		---@cast s_Next -nil
		m_NavZones:BlockEdge(s_State.Zone, s_From, s_Next)
		-- The only way on, and the bots keep getting stuck there: without it they would wait for good (MP_013 Rush, the
		-- defenders at their spawn of stage 1). Put across it.
		if not s_State.Vehicle and m_NavZones:IsKeptBlocked(s_State.Zone, s_From, s_Next)
			and self:_ZoneForceAcross(p_Position, s_Next) then
			return false
		end
	end
	-- Trapped: the last ways all given up from the same spot (MP_003: in a pit at (-372, -291), 13 ways in 65 s until
	-- it was killed). Out onto the next point, else back onto its own one (XP1_003: on stairs at MCOM 2 the mesh doesn't
	-- cover, 20 m from it).
	if not s_State.Vehicle and self._MeshTour == nil then
		local s_Now = SharedUtils:GetTime()
		local s_Trap = self.m_ZoneTrap or {}
		s_Trap[#s_Trap + 1] = { Position = p_Position:Clone(), Time = s_Now }
		while #s_Trap > ZONE_TRAP_GIVE_UPS do
			table.remove(s_Trap, 1)
		end
		self.m_ZoneTrap = s_Trap
		local s_Trapped = #s_Trap >= ZONE_TRAP_GIVE_UPS and s_Now - s_Trap[1].Time <= ZONE_TRAP_TIME
		for l_Index = 1, s_Trapped and #s_Trap or 0 do
			if s_Trap[l_Index].Position:Distance(p_Position) > ZONE_TRAP_RANGE then
				s_Trapped = false
			end
		end
		if s_Trapped and s_Next == nil and s_State.Exit ~= nil and s_State.ExitFails < ZONE_MAX_FAILS then
			-- At the exit itself, its waypoint out of reach (a vehicle parked on the start of a road, XP3_Desert base ru):
			-- another exit below. Put back onto its point it took the same exit again, until it was killed.
			self.m_ZoneTrap = nil
			s_State.Fails = ZONE_MAX_FAILS
		elseif s_Trapped then
			self.m_ZoneTrap = nil
			if (s_Next ~= nil and self:_ZoneForceAcross(p_Position, s_Next))
				or self:_ZoneForceAcross(p_Position, s_State.Point, ZONE_TRAP_BACK_RANGE, ZONE_TRAP_BACK_HEIGHT) then
				return false
			end
		end
	end
	-- All ways from the last point failed, or the bot didn't get back to it (_ZoneRouteTo, from ZONE_OFF_POINT away):
	-- start the next route at another point.
	if s_Next == s_State.Point or m_NavZones:IsBlockedIn(s_State.Zone, s_State.Point) then
		s_State.Avoid = s_State.Point
	end
	-- Off a path onto the mesh, and the point of that junction can't be reached from its waypoint (a pillar, a corner
	-- the census measured too open): all bots come onto the mesh elsewhere from now on.
	local s_Entry = s_State.EntryJunction
	if s_Entry ~= nil and s_Next == s_State.Point and s_State.Point == s_Entry.Point and not s_State.Vehicle
		and not s_Crowded then
		m_NavRoutes:BlockEntry(s_Entry)
		s_State.EntryJunction = nil
	end
	if m_DebugBridge.m_Enabled then
		-- Points counted from 0, as in the file of the networks.
		m_DebugBridge:Event('zone_stuck', {
			zone = s_State.Vehicle and (s_State.Zone.Name .. ' (vehicles)') or s_State.Zone.Name,
			from = s_State.Point - 1,
			to = s_Next and s_Next - 1,
			pos = DebugBridge.Vec(p_Position),
			target = DebugBridge.Vec(p_Target),
			bot = self.m_Id,
			crowded = s_Crowded or nil,
		})
	end

	if self._MeshTour ~= nil then
		g_MeshTour:GaveUp(self, s_State, s_Crowded)
		return false
	end

	if s_State.Fails >= ZONE_MAX_FAILS then
		-- On the way out: another exit, if there is one (all bots take this one less from now on).
		if s_State.Exit ~= nil and s_State.ExitFails < ZONE_MAX_FAILS and m_NavRoutes:Knows(self._Objective) then
			m_NavRoutes:BlockExit(s_State.Exit)
			s_State.ExitFails = s_State.ExitFails + 1
			s_State.Fails = 0
			if self:_ZoneSearchAgain() then
				return false
			end
			self:_ZoneReplan(false)
			self:_ZoneDecide()
			return self.m_Zone == nil
		end
		self.m_ZoneGiveUps = self.m_ZoneGiveUps + 1
		if self.m_ZoneGiveUps >= ZONE_MAX_GIVE_UPS then
			m_Logger:Write(self.m_Player.name .. ' stuck in the zone of ' .. s_State.Zone.Name .. '. Kill')
			self:_LeaveZone(nil)
			self:KillSoldier('zone_give_up')
			return true
		end
		if not s_State.Vehicle then
			local s_Path = g_GameDirector:FindClosestPath(p_Position, false, true, nil)
			if s_Path == nil or s_Path.Position:Distance(p_Position) > ZONE_GIVE_UP_PATH then
				m_Logger:Write(self.m_Player.name .. ' no path close to ' .. s_State.Zone.Name .. ', stays')
				s_State.Fails = 0
				s_State.Avoid = s_State.Point
				self:_ZoneReplan(true)
				return false
			end
		end
		self:_LeaveZone(nil)
		return true
	end
	if not self:_ZoneSearchAgain() then
		self:_ZoneReplan(true)
	end
	return false
end
