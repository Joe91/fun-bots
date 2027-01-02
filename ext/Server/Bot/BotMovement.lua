---@type Logger
local m_Logger = Logger('Bot', Debug.Server.BOT)
---@type Utilities
local m_Utilities = require('__shared/Utilities')
---@type PathSwitcher
local m_PathSwitcher = require('PathSwitcher')
---@type NodeCollection
local m_NodeCollection = require('NodeCollection')
---@type DebugBridge
local m_DebugBridge = require('Debug/DebugBridge')
local m_NavRoutes = require('NavRoutes')


-- >>> SMART PATH OFFSET
-- Every bot walks with a lateral offset next to the recorded path: in its lane, as on the mesh (NavZones:Lane), about a
-- metre aside or, where the census or the mesh around the path shows more room, up to Registry.BOT.ZONE_LANES metres.
-- - The lane is chosen once per life, not per path: a new side on every path-switch made the bots cross the path.
-- - The offset direction comes from the path tangent over a few meters: recorded paths are noisy, and the normal of a
--   single segment swung the offset points from one side to the other.
-- - The offset fades in and out instead of switching on and off, so the target point never jumps sideways.
local OFFSET_TANGENT_DISTANCE = 3.0  -- Meters of path before and after a node used for its tangent.
local OFFSET_TANGENT_MAX_NODES = 5   -- Max nodes walked to each side for the tangent.
local OFFSET_STEP_HEIGHT = 0.35      -- Height difference between two nodes that counts as stairs / step...
local OFFSET_STEP_SLOPE = 0.35       -- ...as steep as this at least (metres per metre): on roads the nodes are 5 m apart.
local OFFSET_FADE_IN_SPEED = 0.8     -- Offset-factor per second.
local OFFSET_FADE_OUT_SPEED = 3.0    -- Offset-factor per second. Fast: the path ahead needs the center soon.
local OFFSET_CENTER_TIME_STEEP = 2.0 -- Seconds to stay centered after stairs, so landings are not offset.
local OFFSET_CENTER_TIME_OBSTACLE = 3.0
local OFFSET_CACHE_SIZE = 4
local OFFSET_BASE = 1.2              -- Metres aside at most where nothing is known about the room...
local OFFSET_BASE_ROAD = 2.5         -- ...and on a road for land vehicles.
local OFFSET_SPEED_OUT = 0.8         -- Metres per second the offset grows...
local OFFSET_SPEED_IN = 2.5          -- ...and shrinks where the room gets less.
local OFFSET_SWAY = 0.3              -- Share of the room a bot sways to and fro along the path...
local OFFSET_SWAY_LENGTH = 0.25      -- ...radians per waypoint.

-- waypoint -> { left, right }: the room beside it (_GetRoom), by all bots, for the mesh of this version.
local s_Rooms = setmetatable({}, { __mode = 'k' })
local s_RoomsVersion = nil

-- Obstacle detection.
local OBSTACLE_STANDSTILL_SPEED = 0.3  -- Horizontal m/s below which the bot counts as standing.
local OBSTACLE_STANDSTILL_TIME = 0.4   -- Seconds of standstill before the obstacle-sequence starts.
local OBSTACLE_START_GRACE = 1.2       -- Seconds without standstill-check when the movement (re)starts: getting up, accelerating.
local OBSTACLE_NO_PROGRESS_TIME = 5.0  -- Seconds without getting closer to the target before the obstacle-sequence starts.
local OBSTACLE_MIN_PROGRESS = 0.5      -- Meters the bot has to get closer to count as progress.
local OBSTACLE_RESOLVED_PROGRESS = 1.0 -- Meters closer to the target than at the start of the sequence: obstacle overcome.
local OBSTACLE_TELEPORT_RANGE = 10.0   -- Meters to the target at most for a teleport onto it.
local ZONE_SKIP_RANGE = 2.0            -- On the mesh a target counts as passed only this close (UpdateTargetMovement).
-- On stairs (this much height from the target to the next one or from the bot to the target) only this close to it: where
-- they turn back at a landing, the next target lies back beside the bot and it is "beyond" the landing before it gets
-- there. It turned too early and ran into the wall between the flights, the others waited behind it (XP5_004 MCOM 4).
local ZONE_SKIP_STEEP = 0.8
local ZONE_SKIP_STEEP_BELOW = 0.3
local ZONE_SKIP_RANGE_STEEP = 0.5
local MESH_RETRY_TIME = 2.0            -- Seconds between tries onto the mesh in sight, off it and off a navigation path.
local MESH_LEFT_TIME = 15.0            -- Not within this many seconds after the bot left the mesh (on purpose).
-- Obstacles on a path some bots didn't get past (the waypoint skipped or teleported to after all tries): the next bots
-- stuck there skip the tries (jump, strafe, knife) and go on like that at once (XP4_Parl path 5: debris across it).
local OBSTACLE_SPOT_KNOWN = 2          -- Bots that needed all tries at a waypoint: it is a known obstacle.
local OBSTACLE_TOWARDS_SPEED = 2.5     -- Horizontal m/s towards the target: the bot got along again. Pushed around by
                                       -- others (any direction) it isn't.

-- Waypoints with an obstacle on the way to them in this level, by all bots: waypoint -> bots that needed all tries
-- (weak: the waypoints of a level loaded again are new tables).
local s_ObstacleSpots = setmetatable({}, { __mode = 'k' })
local s_ObstacleLevel = nil

-- Crowding: another bot right ahead of one that doesn't get along (a door, narrow stairs, the same waypoint) is no
-- obstacle of the level. The bot doesn't jump, knife or shoot at it, and doesn't give the way up for all bots
-- (BotZoneMovement): it steps aside. Coming towards each other both step to their right and pass; one behind the
-- other, the one behind steps away from the one ahead (which has nobody ahead and walks on).
local CROWD_RANGE = 1.8        -- Horizontal metres to the other bot...
local CROWD_HEIGHT = 1.5       -- ...up or down...
local CROWD_AHEAD = 0.3        -- ...and ahead: the cosine of the angle off the way to the target (about 70 degrees).
local CROWD_HEAD_ON = -0.5     -- The cosine between both ways below this: they come towards each other.
local CROWD_CHECK_TIME = 0.25  -- Seconds a check holds.
local CROWD_STEP_TIME = 0.8    -- Seconds of one step aside.
local CROWD_MAX_TIME = 4.0     -- Seconds of stepping aside for one target at most: then the usual obstacle-handling
                               -- (the other one is stuck at a wall itself).

-- Breaching: a wall of the level right in front of a bot that doesn't get along, on the way to its target (boards over
-- the doors of a train, a wooden fence: the paths were recorded after they were shot away, the census saw them whole).
-- The bot gets it out of the way before it tries anything else. Something made to break (panes, glass doors, railings: a
-- BreakablePhysicsEntity) with the knife, part by part, the gun if that fails. Walls bullets go through (MfPenetrable:
-- wood, thin walls) with the gun. Not concrete or rock, nothing happens there.
local BREACH_RANGE = 3.0          -- Metres towards the target that are checked.
local BREACH_HEIGHTS = { 0.9, 1.5, 0.4 } -- Heights of the rays: the first two blocked, a wall (not a step).
-- Metres beside the middle: a soldier needs 0.4 to each side (stuck bots stand 0.39 to 0.42 from what holds them), a pane
-- breaks in parts.
local BREACH_SIDES = { 0.0, -0.2, 0.2, -0.38, 0.38 }
local BREACH_TIME = 10.0          -- Seconds of shooting at most, it goes on once the way is open.
local BREACH_PART_TIME = 2.0      -- Seconds at one part of it: then it doesn't break.
local BREACH_CHECK = 0.25         -- Seconds between two looks whether it is open.
local BREACH_MAX = 4              -- Breaches on the way to one target...
local BREACH_SPOT_MAX = 3         -- ...and at one spot of a wall by all bots: it doesn't break (a fence of a
local BREACH_SPOT_SIZE = 1.5      -- GroupPhysicsEntity, MP_013), nobody shoots at it again. Metres around a spot.
local BREACH_KNIFE_RANGE = 1.0    -- Metres (flat) to something made to break: every part of it first with the knife, as a
                                  -- player does (one swing opens a pane, 15 bullets often didn't), it steps up to it.
local BREACH_KNIFE_TIME = 1.2     -- Seconds of one swing...
local BREACH_SWINGS = 2           -- ...this often at one part, then it shoots.
local BREACH_GUN_RANGE = 1.4      -- Metres (flat) to shoot from: closer the muzzle is in it, the bullets start behind it...
local BREACH_BACK_TIME = 1.0      -- ...seconds to step back at most.
local BREACH_PART_SIZE = 0.2      -- Metres the hit moves: another part of it.
local BREACH_STILL_THERE = 1.6    -- After a breach, from where the bot shot (this close), the way is still blocked: it
                                  -- doesn't break, nobody shoots there again (XP3_Shield: one bot 7 times at a fence).

-- Breaches at the spots of walls in this level, by all bots (_TryBreach): { Position, Count }.
local s_BreachSpots = {}
-- What was still there after the tries at it (the frame of a pane): positions (Bot.StaysAt).
local s_BreachLeft = {}
local BREACH_LEFT_SIZE = 0.3        -- Metres (flat) around one.
local BREACH_AIM = 0.15           -- Radians off the wall at most: then it fires.
local BREACH_EYE = 1.5            -- Metres above the feet the bot shoots from.

---@param p_Node Waypoint
---@param p_Step integer
---@return Waypoint|nil
local function _GetPathNeighbour(p_Node, p_Step)
	local s_Nodes = m_NodeCollection:Get(nil, p_Node.PathIndex)
	local s_Count = #s_Nodes
	local s_Index = p_Node.PointIndex + p_Step

	if s_Index < 1 or s_Index > s_Count then
		-- Only looping paths continue at the other end (see Bot:_GetWayIndex).
		if s_Count == 0 or not m_NodeCollection:Loops(p_Node.PathIndex) then
			return nil
		end
		s_Index = ((s_Index - 1) % s_Count) + 1
	end

	return s_Nodes[s_Index]
end

---Stairs or a step between two points of a path.
---@param p_From Vec3
---@param p_To Vec3
---@return boolean
local function _IsStep(p_From, p_To)
	local s_Height = math.abs(p_To.y - p_From.y)
	if s_Height <= OFFSET_STEP_HEIGHT then
		return false
	end
	local s_X, s_Z = p_To.x - p_From.x, p_To.z - p_From.z
	return s_Height > OFFSET_STEP_SLOPE * math.sqrt(s_X * s_X + s_Z * s_Z)
end

---Walks the path from p_Node until OFFSET_TANGENT_DISTANCE is reached.
---@return number x, number z of the last position
---@return boolean true if a step / stairs was found next to the node
local function _WalkPath(p_Node, p_Step)
	local s_LastPos = p_Node.Position
	local s_EndX = s_LastPos.x
	local s_EndZ = s_LastPos.z
	local s_Travelled = 0.0
	local s_Steep = false

	for i = 1, OFFSET_TANGENT_MAX_NODES do
		local s_Neighbour = _GetPathNeighbour(p_Node, i * p_Step)
		if s_Neighbour == nil then
			break
		end

		local s_Pos = s_Neighbour.Position
		if i == 1 and _IsStep(s_LastPos, s_Pos) then
			s_Steep = true
		end

		local s_DeltaX = s_Pos.x - s_EndX
		local s_DeltaZ = s_Pos.z - s_EndZ
		s_Travelled = s_Travelled + math.sqrt(s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ)
		s_EndX = s_Pos.x
		s_EndZ = s_Pos.z
		s_LastPos = s_Pos

		if s_Travelled >= OFFSET_TANGENT_DISTANCE then
			break
		end
	end

	return s_EndX, s_EndZ, s_Steep
end

---Offset data of a node: the unit right-vector of the (smoothed) path and if the node must stay centered.
---Cached, the tangent only changes when the target node changes.
---@param p_Node table Waypoint or follow-point
---@param p_Direction integer 1 = forward along the path, -1 = inverted
---@param p_FallbackNext table|nil used for nodes without path (follow-points)
function Bot:_GetPathOffsetEntry(p_Node, p_Direction, p_FallbackNext)
	local s_Cache = self.m_PathOffsetCache
	for i = 1, #s_Cache do
		local l_Entry = s_Cache[i]
		if l_Entry.Node == p_Node and l_Entry.Direction == p_Direction then
			return l_Entry
		end
	end

	local s_Pos = p_Node.Position
	local s_TangentX = 0.0
	local s_TangentZ = 0.0
	local s_Steep = p_Node.ExtraMode == 1 -- jump-node

	if p_Node.PathIndex ~= nil and p_Node.PointIndex ~= nil then
		local s_AheadX, s_AheadZ, s_SteepAhead = _WalkPath(p_Node, p_Direction)
		local s_BehindX, s_BehindZ, s_SteepBehind = _WalkPath(p_Node, -p_Direction)
		s_TangentX = s_AheadX - s_BehindX
		s_TangentZ = s_AheadZ - s_BehindZ
		s_Steep = s_Steep or s_SteepAhead or s_SteepBehind
	elseif p_FallbackNext ~= nil then
		local s_NextPos = p_FallbackNext.Position
		s_TangentX = s_NextPos.x - s_Pos.x
		s_TangentZ = s_NextPos.z - s_Pos.z
		s_Steep = s_Steep or _IsStep(s_Pos, s_NextPos)
	end

	local s_Length = math.sqrt(s_TangentX * s_TangentX + s_TangentZ * s_TangentZ)
	local s_Entry = {
		Node = p_Node,
		Direction = p_Direction,
		-- right = (dir.z, 0, -dir.x)
		RightX = s_Length > 0.01 and (s_TangentZ / s_Length) or 0.0,
		RightZ = s_Length > 0.01 and (-s_TangentX / s_Length) or 0.0,
		Steep = s_Steep or s_Length <= 0.01,
		-- Action-nodes have to be reached exactly.
		Center = s_Steep or s_Length <= 0.01 or (p_Node.Data ~= nil and p_Node.Data.Action ~= nil),
		Offset = nil,
		Result = nil,
	}

	table.insert(s_Cache, 1, s_Entry)
	if #s_Cache > OFFSET_CACHE_SIZE then
		table.remove(s_Cache)
	end

	return s_Entry
end

---How far to the left and right of a waypoint (seen along the path) there is room to walk: as the census measured it, else
---from the mesh around it, at least OFFSET_BASE.
---@param p_Node table
---@return number left, number right
local function _GetRoom(p_Node)
	local s_Version = g_NavZones:GetVersion()
	if s_RoomsVersion ~= s_Version then
		s_RoomsVersion = s_Version
		s_Rooms = setmetatable({}, { __mode = 'k' })
	end
	local s_Room = s_Rooms[p_Node]
	if s_Room == nil then
		local s_Left, s_Right = g_NavZones:PathRoom(p_Node)
		if s_Left == nil or s_Right == nil then
			local s_Free = math.max(g_NavZones:FreeRadius(p_Node.Position),
				m_NodeCollection:IsLandRoad(p_Node.PathIndex) and OFFSET_BASE_ROAD or OFFSET_BASE)
			s_Left, s_Right = s_Free, s_Free
		end
		s_Room = { s_Left, s_Right }
		s_Rooms[p_Node] = s_Room
	end
	return s_Room[1], s_Room[2]
end

---Metres to the right (negative: left) the bot wants to walk at between two waypoints: its lane, spread over the room there
---is at both.
---@param p_Entry table from _GetPathOffsetEntry
---@param p_NextEntry table
---@param p_Lane number -1 .. 1
---@param p_Seed number
---@param p_Direction integer 1 = forward along the path, -1 = inverted
---@return number
local function _GetLaneOffset(p_Entry, p_NextEntry, p_Lane, p_Seed, p_Direction)
	local s_Left, s_Right = OFFSET_BASE, OFFSET_BASE
	local s_Node, s_NextNode = p_Entry.Node, p_NextEntry.Node
	if Registry.BOT.ZONE_LANES > OFFSET_BASE and s_Node.PathIndex ~= nil and s_NextNode.PathIndex ~= nil then
		s_Left, s_Right = _GetRoom(s_Node)
		local s_NextLeft, s_NextRight = _GetRoom(s_NextNode)
		s_Left = math.min(s_Left, s_NextLeft, Registry.BOT.ZONE_LANES)
		s_Right = math.min(s_Right, s_NextRight, Registry.BOT.ZONE_LANES)
		if p_Direction < 0 then
			s_Left, s_Right = s_Right, s_Left
		end
	end
	local s_Sway = OFFSET_SWAY * math.sin((s_Node.PointIndex or 0) * OFFSET_SWAY_LENGTH + p_Seed)
	return (s_Left + s_Right) * (math.max(-1.0, math.min(1.0, p_Lane + s_Sway)) + 1.0) / 2.0 - s_Left
end

---@param p_Entry table from _GetPathOffsetEntry
---@param p_Offset number meters to the right
local function _GetOffsetPoint(p_Entry, p_Offset)
	if p_Entry.Center or p_Offset == 0.0 then
		return p_Entry.Node
	end

	if p_Entry.Offset ~= p_Offset then
		-- All other fields (PathIndex, Data, ...) are read from the original node. Path-switches and actions need them.
		local s_Pos = p_Entry.Node.Position
		p_Entry.Result = setmetatable({
			Position = Vec3(s_Pos.x + p_Entry.RightX * p_Offset, s_Pos.y, s_Pos.z + p_Entry.RightZ * p_Offset),
			Original = p_Entry.Node,
		}, { __index = p_Entry.Node })
		p_Entry.Offset = p_Offset
	end

	return p_Entry.Result
end

---Holds the path-offset centered for the given time. The offset fades in again afterwards.
---@param p_Time number
function Bot:CenterPathOffset(p_Time)
	self.m_OffsetFactor = 0.0
	if p_Time > self.m_OffsetCenterTimer then
		self.m_OffsetCenterTimer = p_Time
	end
end

---@param p_OriginalPoint table
---@param p_NextPoint table
---@param p_NextToNextPoint table
---@param p_DeltaTime number
function Bot:ApplyPathOffset(p_OriginalPoint, p_NextPoint, p_NextToNextPoint, p_DeltaTime)
	-- The lane once per life.
	if self.m_PathLane == nil then
		self.m_PathLane = g_NavZones:Lane(self.m_RouteSeed)
	end

	-- Action-nodes are reached exactly.
	if p_OriginalPoint.Data and p_OriginalPoint.Data.Action then
		return p_OriginalPoint, p_NextPoint
	end

	local s_Direction = self._InvertPathDirection and -1 or 1
	local s_Entry = self:_GetPathOffsetEntry(p_OriginalPoint, s_Direction, p_NextPoint)
	local s_NextEntry = self:_GetPathOffsetEntry(p_NextPoint, s_Direction, p_NextToNextPoint)

	-- Stairs / steps ahead: center until a while after them.
	if s_Entry.Steep or s_NextEntry.Steep then
		self.m_OffsetCenterTimer = math.max(self.m_OffsetCenterTimer, OFFSET_CENTER_TIME_STEEP)
	end

	if self._ObstacleSequenceTimer ~= 0 then
		-- The offset might have moved the bot into the obstacle.
		self:CenterPathOffset(OFFSET_CENTER_TIME_OBSTACLE)
	end

	-- Fade the offset towards its target, never switch it.
	local s_TargetFactor = 1.0
	if self.m_OffsetCenterTimer > 0.0 then
		self.m_OffsetCenterTimer = self.m_OffsetCenterTimer - p_DeltaTime
		s_TargetFactor = 0.0
	end

	if self.m_OffsetFactor < s_TargetFactor then
		self.m_OffsetFactor = math.min(s_TargetFactor, self.m_OffsetFactor + OFFSET_FADE_IN_SPEED * p_DeltaTime)
	elseif self.m_OffsetFactor > s_TargetFactor then
		self.m_OffsetFactor = math.max(s_TargetFactor, self.m_OffsetFactor - OFFSET_FADE_OUT_SPEED * p_DeltaTime)
	end

	-- As far aside as there is room at both points, there and back in a slant.
	local s_Wanted = _GetLaneOffset(s_Entry, s_NextEntry, self.m_PathLane, self.m_RouteSeed, s_Direction)
	local s_Change = s_Wanted - self.m_OffsetDistance
	local s_Speed = math.abs(s_Wanted) > math.abs(self.m_OffsetDistance) and OFFSET_SPEED_OUT or OFFSET_SPEED_IN
	self.m_OffsetDistance = self.m_OffsetDistance + math.max(-s_Speed * p_DeltaTime, math.min(s_Speed * p_DeltaTime, s_Change))

	-- In steps of 5 cm: the offset points are only rebuilt when the offset changes.
	local s_Offset = math.floor(self.m_OffsetDistance * self.m_OffsetFactor * 20 + 0.5) / 20

	return _GetOffsetPoint(s_Entry, s_Offset), _GetOffsetPoint(s_NextEntry, s_Offset)
end

---@return boolean true if the bot entered a vehicle
function Bot:_ExecuteActionIfNeeded(p_Point, p_DeltaTime)
	if self._ActiveAction == BotActionFlags.OtherActionActive then
		if p_Point.Data ~= nil and p_Point.Data.Action ~= nil then
			if p_Point.Data.Action.type == 'vehicle' then
				if Config.UseVehicles then
					local s_RetCode, s_Position = self:_EnterVehicle(false)
					if s_RetCode == 0 then
						---@cast s_Position -nil
						self:_ResetActionFlag(BotActionFlags.OtherActionActive)
						local s_Node = g_GameDirector:FindClosestPath(s_Position, true, false, self.m_ActiveVehicle.Terrain)

						if s_Node ~= nil then
							-- Switch to the vehicle path. The next update picks up the new point.
							self._InvertPathDirection = false
							self._PathIndex = s_Node.PathIndex
							self._CurrentWayPoint = s_Node.PointIndex
							self._LastWayDistance = 1000.0
						end
						self._LastActionId = p_Point.Index
						return true
					end
					if m_DebugBridge.m_Enabled then
						m_DebugBridge:Event('vehicle_enter_failed', {
							bot = self.m_Id,
							code = s_RetCode,
							path = p_Point.PathIndex,
							pos = DebugBridge.Vec(self.m_Player.soldier.worldTransform.trans),
						})
					end
					-- No vehicle (anymore) or no seat: something else to do, else the bot walks the way to the vehicle
					-- back and forth (the action-node counts as done).
					if g_GameDirector:IsVehicleEnterPath(self._Objective) then
						self:SetObjective('')
					end
				end
				self:_ResetActionFlag(BotActionFlags.OtherActionActive)
			elseif p_Point.Data.Action.type == "beacon"
				and self.m_SecondaryGadget ~= nil and self.m_SecondaryGadget.type == WeaponTypes.Beacon
				and not self.m_HasBeacon
			then
				self._WeaponToUse = BotWeapons.Gadget2

				if self.m_Player.soldier.weaponsComponent.currentWeaponSlot == WeaponSlot.WeaponSlot_5 then
					if self.m_Player.soldier.weaponsComponent.weapons[6] and self.m_Player.soldier.weaponsComponent.weapons[6].primaryAmmo > 0 then
						self:_SetInput(EntryInputActionEnum.EIAFire, 1)
					else
						self:_SetInput(EntryInputActionEnum.EIAFire, 0)
						self:_ResetActionFlag(BotActionFlags.OtherActionActive)
					end
				end
			elseif p_Point.Data.Action.type == "beacon" then
				self:_ResetActionFlag(BotActionFlags.OtherActionActive)
			elseif self._ActionTimer <= p_Point.Data.Action.time then
				for l_Index = 1, #p_Point.Data.Action.inputs do
					local l_Input = p_Point.Data.Action.inputs[l_Index]
					self:_SetInput(l_Input, 1)
				end
			end
		else
			self:_ResetActionFlag(BotActionFlags.OtherActionActive)
		end

		self._ActionTimer = self._ActionTimer - p_DeltaTime

		if self._ActionTimer <= 0.0 then
			self:_ResetActionFlag(BotActionFlags.OtherActionActive)
		end

		if self._ActiveAction ~= BotActionFlags.OtherActionActive then -- action finished
			self._LastActionId = p_Point.Index                   -- remember last action node to continue from here
		end
	end

	return false
end

function Bot:_ApplyReactionAction(p_DeltaTime)
	if self._ActiveAction == BotActionFlags.RunAway and self._ActionTimer > 0.0 then
		self._ActionTimer = self._ActionTimer - p_DeltaTime

		self.m_ActiveSpeedValue = BotMoveSpeeds.Sprint
		if self._ActionTimer <= 0.0 then
			self:_ResetActionFlag(BotActionFlags.RunAway)
		end
	end

	if self._ActiveAction == BotActionFlags.HideOnAttack and self._ActionTimer > 0.0 then
		self._ActionTimer = self._ActionTimer - p_DeltaTime

		self.m_ActiveSpeedValue = BotMoveSpeeds.VerySlowProne
		if self._ActionTimer <= 0.0 then
			self:_ResetActionFlag(BotActionFlags.HideOnAttack)
		end
	end
end

function Bot:_HandleSidwardsMovement(p_DeltaTime)
	if Config.MoveSidewards then
		if self._ObstacleSequenceTimer ~= 0 then
			self.m_YawOffset = 0.0
		else
			if self._SidewardsTimer <= 0.0 then
				if self.m_StrafeValue ~= 0 then
					self._SidewardsTimer = MathUtils:GetRandom(Registry.BOT.MIN_MOVE_CYCLE, Registry.BOT.MAX_STRAIGHT_CYCLE)
					self.m_StrafeValue = 0.0
					self.m_YawOffset = 0.0
				else
					self._SidewardsTimer = MathUtils:GetRandom(Registry.BOT.MIN_MOVE_CYCLE, Registry.BOT.MAX_SIDE_CYCLE)
					if MathUtils:GetRandomInt(0, 1) > 0 then -- Random direction.
						self.m_StrafeValue = 1.0
					else
						self.m_StrafeValue = -1.0
					end
					if self.m_ActiveSpeedValue == BotMoveSpeeds.Sprint then
						self.m_YawOffset = 0.3927 * -self.m_StrafeValue
					else
						self.m_YawOffset = 0.7854 * -self.m_StrafeValue
					end
				end
			end
			self:_SetInput(EntryInputActionEnum.EIAStrafe, self.m_StrafeValue)
			self._SidewardsTimer = self._SidewardsTimer - p_DeltaTime
		end
	end
end

---Detects if the bot does not get along: standing still for a moment, or no progress towards the target for longer
---(running against a wall while strafing, circling around a node, ...).
---@return boolean true if the obstacle-sequence has to start
function Bot:_DetectObstacle(p_Velocity, p_DeltaTime, p_PlayerPos)
	local s_TargetPos = self._TargetPoint.Position
	local s_DeltaX = s_TargetPos.x - p_PlayerPos.x
	local s_DeltaZ = s_TargetPos.z - p_PlayerPos.z
	local s_Distance = math.sqrt(s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ)
	local s_Node = self._TargetPoint.Original or self._TargetPoint
	local s_Now = m_Utilities:GetTime()

	-- The movement (re)starts after a pause (spawn, attack, defending, action, ...): the bot might have to stand up
	-- from prone first and has to accelerate, so no standstill-check for a moment.
	if s_Now - self._ProgressLastTime > 1.0 then
		self._ProgressNode = nil
		self._LowSpeedTimer = -OBSTACLE_START_GRACE
	end

	-- Restart the progress-check for a new target.
	if s_Node ~= self._ProgressNode then
		self._ProgressNode = s_Node
		self._ProgressBestDistance = s_Distance
		self._NoProgressTimer = 0.0
	elseif s_Distance < self._ProgressBestDistance - OBSTACLE_MIN_PROGRESS then
		self._ProgressBestDistance = s_Distance
		self._NoProgressTimer = 0.0
	else
		self._NoProgressTimer = self._NoProgressTimer + p_DeltaTime
	end
	self._ProgressLastTime = s_Now

	-- Horizontal speed only: jumping in front of a wall is no movement.
	local s_Speed = math.sqrt(p_Velocity.x * p_Velocity.x + p_Velocity.z * p_Velocity.z)
	if s_Speed < OBSTACLE_STANDSTILL_SPEED then
		self._LowSpeedTimer = self._LowSpeedTimer + p_DeltaTime
	else
		self._LowSpeedTimer = 0.0 -- Moving again, this also ends the start-grace.
	end

	-- A short standstill (spawn, landing, turning) is no obstacle.
	if self._LowSpeedTimer >= OBSTACLE_STANDSTILL_TIME or self._NoProgressTimer >= OBSTACLE_NO_PROGRESS_TIME then
		self._ObstacleStartDistance = s_Distance
		return true
	end

	return false
end

---Stops a running obstacle-sequence when something else takes over the movement (defending, action, waiting).
function Bot:_StopObstacleSequence()
	if self._ObstacleSequenceTimer ~= 0 then
		self:_ResetObstacleSequence()
	end
end

---Resets the obstacle-sequence, e.g. when the bot got along again.
function Bot:_ResetObstacleSequence()
	self._ObstacleSequenceTimer = 0
	self._LowSpeedTimer = 0.0
	self._NoProgressTimer = 0.0
	self._ProgressNode = nil
	self._CrowdTime = 0.0
	self._CrowdStepTimer = 0.0
	self:_ResetActionFlag(BotActionFlags.MeleeActive)
end

---Another bot close ahead on the way from p_Position towards p_Target (CROWD_*), checked every CROWD_CHECK_TIME.
---@param p_Position Vec3
---@param p_Target Vec3
---@return number|nil the strafe to step aside (1 right, -1 left), nil if nobody is in the way
function Bot:_CrowdStep(p_Position, p_Target)
	local s_Now = SharedUtils:GetTime()
	if s_Now - self._CrowdCheckTime < CROWD_CHECK_TIME then
		return self._CrowdStrafe
	end
	self._CrowdCheckTime = s_Now
	self._CrowdStrafe = nil
	local s_DirX = p_Target.x - p_Position.x
	local s_DirZ = p_Target.z - p_Position.z
	local s_Length = math.sqrt(s_DirX * s_DirX + s_DirZ * s_DirZ)
	if s_Length < 0.1 then
		return nil
	end
	s_DirX = s_DirX / s_Length
	s_DirZ = s_DirZ / s_Length
	local s_Closest = CROWD_RANGE
	local s_Bots = g_BotManager:GetBots()
	for l_Index = 1, #s_Bots do
		local l_Bot = s_Bots[l_Index]
		local l_Soldier = l_Bot ~= self and l_Bot.m_Player.soldier or nil
		if l_Soldier ~= nil and not g_BotStates:IsInVehicleState(l_Bot.m_ActiveState) then
			local l_Position = l_Soldier.worldTransform.trans
			local l_DeltaX = l_Position.x - p_Position.x
			local l_DeltaZ = l_Position.z - p_Position.z
			local l_Distance = math.sqrt(l_DeltaX * l_DeltaX + l_DeltaZ * l_DeltaZ)
			if l_Distance < s_Closest and math.abs(l_Position.y - p_Position.y) < CROWD_HEIGHT
				and l_DeltaX * s_DirX + l_DeltaZ * s_DirZ > CROWD_AHEAD * l_Distance then
				s_Closest = l_Distance
				local l_Target = l_Bot._TargetPoint
				local l_HeadOn = false
				if type(l_Target) == 'table' and l_Target.Position ~= nil then
					local l_WayX = l_Target.Position.x - l_Position.x
					local l_WayZ = l_Target.Position.z - l_Position.z
					local l_WayLength = math.sqrt(l_WayX * l_WayX + l_WayZ * l_WayZ)
					l_HeadOn = l_WayLength > 0.1 and (l_WayX * s_DirX + l_WayZ * s_DirZ) / l_WayLength < CROWD_HEAD_ON
				end
				if l_HeadOn then
					-- Both to their right: they pass each other.
					self._CrowdStrafe = 1.0
				else
					-- Right of the way (looking along it) is (-z, x), as in BotZoneMovement: away from the other one.
					self._CrowdStrafe = (l_DeltaX * -s_DirZ + l_DeltaZ * s_DirX) > 0 and -1.0 or 1.0
				end
			end
		end
	end
	return self._CrowdStrafe
end

---Steps aside while another bot is in the way (CROWD_*): one step of CROWD_STEP_TIME once p_Stuck, CROWD_MAX_TIME per
---target at most.
---@param p_Position Vec3
---@param p_Target Vec3
---@param p_DeltaTime number
---@param p_Stuck boolean the bot doesn't get along
---@return boolean true while it steps aside (nothing else to do)
function Bot:_CrowdHandling(p_Position, p_Target, p_DeltaTime, p_Stuck)
	if self._CrowdStepTimer <= 0.0 then
		if not p_Stuck or self._CrowdTime >= CROWD_MAX_TIME then
			return false
		end
		local s_Strafe = self:_CrowdStep(p_Position, p_Target)
		if s_Strafe == nil then
			return false
		end
		self._CrowdStepTimer = CROWD_STEP_TIME
		self._CrowdStepStrafe = s_Strafe
		self._LowSpeedTimer = 0.0
		self._NoProgressTimer = 0.0
	end
	self._CrowdStepTimer = self._CrowdStepTimer - p_DeltaTime
	self._CrowdTime = self._CrowdTime + p_DeltaTime
	self.m_ActiveSpeedValue = BotMoveSpeeds.Slow
	self.m_YawOffset = 0.0
	self:_SetInput(EntryInputActionEnum.EIAStrafe, self._CrowdStepStrafe)
	return true
end

---The path the bot walks is the way to its objective (a vehicle, a beacon): it stays on it.
---@return boolean
function Bot:_PathLeadsToObjective()
	if self._Objective == '' then
		return false
	end
	local s_First = m_NodeCollection:GetFirst(self._PathIndex)
	local s_Objectives = type(s_First) == 'table' and s_First.Data and s_First.Data.Objectives or {}
	return table.has(s_Objectives, self._Objective)
end

---What a bot holds, for the recording of a breach: { slot, ammo in it }.
---@param p_Soldier SoldierEntity
---@return table
local function _Held(p_Soldier)
	local s_Weapons = p_Soldier.weaponsComponent
	local s_Weapon = s_Weapons and s_Weapons.currentWeapon
	return { s_Weapons and s_Weapons.currentWeaponSlot or -1, s_Weapon and s_Weapon.primaryAmmo or -1 }
end

---Something that may be shot away: made to break (doors of glass, panes, crates), or bullets go through it.
---@param p_Hit RayCastHit
---@return boolean
---@return boolean made to break
local function _Breaks(p_Hit)
	if p_Hit.rigidBody ~= nil and p_Hit.rigidBody.typeInfo.name == 'BreakablePhysicsEntity' then
		return true, true
	end
	return p_Hit.material ~= nil and p_Hit.material:Is('MaterialContainerPair')
		and (MaterialContainerPair(p_Hit.material).flagsAndIndex & MaterialFlags.MfPenetrable) ~= 0, false
end

---What blocks the way from p_From towards p_Target within BREACH_RANGE, as wide as a soldier: the spot to shoot at if
---it can be shot away (something made to break anywhere, or a wall bullets go through at the first two BREACH_HEIGHTS),
---else nil; and whether anything is in the way in the middle.
---@param p_From Vec3
---@param p_Target Vec3
---@return Vec3|nil
---@return boolean
---@return boolean made to break
local function _BreachWall(p_From, p_Target)
	local s_DeltaX = p_Target.x - p_From.x
	local s_DeltaZ = p_Target.z - p_From.z
	local s_Length = math.sqrt(s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ)
	if s_Length < 0.5 then
		return nil, false, false
	end
	s_DeltaX, s_DeltaZ = s_DeltaX / s_Length, s_DeltaZ / s_Length
	local s_Range = math.min(BREACH_RANGE, s_Length)
	local s_Flags = RayCastFlags.DontCheckCharacter | RayCastFlags.DontCheckRagdoll | RayCastFlags.DontCheckWater
	---@cast s_Flags RayCastFlags
	---@type MaterialFlags|integer
	local s_NoMaterialFlags = 0
	local s_Aim = nil
	local s_Made = false
	local s_Wall = 0
	local s_Middle = false
	for l_Index, l_Height in ipairs(BREACH_HEIGHTS) do
		for _, l_Side in ipairs(BREACH_SIDES) do
			local s_X, s_Z = p_From.x - s_DeltaZ * l_Side, p_From.z + s_DeltaX * l_Side
			local s_Hit = RaycastManager:CollisionRaycast(Vec3(s_X, p_From.y + l_Height, s_Z),
				Vec3(s_X + s_DeltaX * s_Range, p_From.y + l_Height, s_Z + s_DeltaZ * s_Range),
				1, s_NoMaterialFlags, s_Flags)[1]
			if s_Hit ~= nil then
				local s_Breaks, s_MadeTo = _Breaks(s_Hit)
				s_Middle = s_Middle or l_Side == 0.0
				if s_Breaks and (s_Aim == nil or s_MadeTo and not s_Made) then
					s_Aim = s_Hit.position:Clone()
					s_Made = s_MadeTo
				end
				if l_Side == 0.0 and l_Index <= 2 then
					if not s_Breaks then
						return nil, true, false
					end
					s_Wall = s_Wall + 1
				end
			end
		end
	end
	if s_Made or s_Wall == 2 then
		return s_Aim, s_Middle, s_Made
	end
	return nil, s_Middle, false
end

---What is in the way, for the recording of a breach: per height { metres, type of the entity, flags of the material }.
---@param p_From Vec3
---@param p_Target Vec3
---@return table
local function _InTheWay(p_From, p_Target)
	local s_Result = {}
	local s_Flags = RayCastFlags.DontCheckCharacter | RayCastFlags.DontCheckRagdoll | RayCastFlags.DontCheckWater
	---@cast s_Flags RayCastFlags
	---@type MaterialFlags|integer
	local s_NoMaterialFlags = 0
	for l_Height = 0.2, 1.8, 0.4 do
		local s_Start = Vec3(p_From.x, p_From.y + l_Height, p_From.z)
		local s_Hit = RaycastManager:CollisionRaycast(s_Start, Vec3(p_Target.x, p_From.y + l_Height, p_Target.z), 1,
			s_NoMaterialFlags, s_Flags)[1]
		s_Result[#s_Result + 1] = s_Hit ~= nil and { math.floor(s_Hit.position:Distance(s_Start) * 100) / 100,
			s_Hit.rigidBody ~= nil and s_Hit.rigidBody.typeInfo.name or '', s_Hit.part,
			s_Hit.material ~= nil and s_Hit.material:Is('MaterialContainerPair')
				and MaterialContainerPair(s_Hit.material).flagsAndIndex or 0 } or false
	end
	return s_Result
end

---Whether something made to break at the position does: false once a bot tried and nothing of it broke (walking test).
---@param p_Position Vec3
---@return boolean
function Bot.BreaksAt(p_Position)
	for _, l_Spot in ipairs(s_BreachSpots) do
		if l_Spot.Whole and l_Spot.Position:Distance(p_Position) <= BREACH_SPOT_SIZE then
			return false
		end
	end
	return true
end

---Whether bots tried to break the part of something at the position and it stayed (walking test).
---@param p_Position Vec3
---@return boolean
function Bot.StaysAt(p_Position)
	for _, l_Left in ipairs(s_BreachLeft) do
		local s_DeltaX, s_DeltaZ = l_Left.x - p_Position.x, l_Left.z - p_Position.z
		if s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ <= BREACH_LEFT_SIZE * BREACH_LEFT_SIZE
			and math.abs(l_Left.y - p_Position.y) <= 2.0 then
			return true
		end
	end
	return false
end

---The level starts again, everything is whole: forget what didn't break.
function Bot.ForgetBreaches()
	s_BreachSpots = {}
	s_BreachLeft = {}
end

---Starts a breach if something that can be shot away blocks the way towards the target, right in front of the bot.
---At most BREACH_MAX times per target (p_Key: the waypoint, the step on the mesh), and BREACH_SPOT_MAX times at one spot
---by all bots (the way isn't open after that: the bots give up the way instead, BotZoneMovement).
---@param p_Target Vec3
---@param p_Key any
---@return boolean true if the bot breaches now
function Bot:_TryBreach(p_Target, p_Key)
	local s_Soldier = self.m_Player.soldier
	-- Not while it fights (pushing on to the MCOM while shooting).
	if s_Soldier == nil or self.m_KnifeMode or self.m_Primary == nil or self._ShootPlayer ~= nil then
		return false
	end
	if self._BreachKey ~= p_Key then
		self._BreachKey = p_Key
		self._BreachCount = 0
	end
	if self._BreachCount >= BREACH_MAX then
		return false
	end
	local s_From = s_Soldier.worldTransform.trans
	local s_Aim, _, s_Made = _BreachWall(s_From, p_Target)
	if s_Aim == nil then
		return false
	end
	local s_Spot = nil
	for _, l_Spot in ipairs(s_BreachSpots) do
		if l_Spot.Position:Distance(s_Aim) <= BREACH_SPOT_SIZE then
			s_Spot = l_Spot
			break
		end
	end
	if s_Spot == nil then
		s_Spot = { Position = s_Aim, Count = 0 }
		s_BreachSpots[#s_BreachSpots + 1] = s_Spot
	end
	if s_Spot.Count >= BREACH_SPOT_MAX then
		return false
	end
	s_Spot.Count = s_Spot.Count + 1
	self._BreachCount = self._BreachCount + 1
	self._Breach = { Position = s_Aim, Time = BREACH_TIME, Fire = false, Target = p_Target:Clone(), Spot = s_Spot,
		Check = BREACH_CHECK, PartTime = BREACH_PART_TIME,
		Knife = s_Made and BREACH_KNIFE_TIME or 0.0, Swing = true, Swings = s_Made and BREACH_SWINGS or 0, Step = BREACH_BACK_TIME, By = '',
		From = s_Soldier.worldTransform.trans:Clone() }
	m_Logger:Write(self.m_Player.name .. ' breaches at ' .. tostring(s_Aim))
	if m_DebugBridge.m_Enabled then
		m_DebugBridge:Event('breach', { bot = self.m_Id, pos = DebugBridge.Vec(s_Aim),
			data = { held = _Held(s_Soldier), way = _InTheWay(s_From, p_Target) } })
	end
	return true
end

---While breaching the bot stands, turns to the wall and shoots at it (the trigger pulled and released: also the
---weapons that fire single shots).
---@param p_DeltaTime number
---@return boolean true while it breaches (it does nothing else)
function Bot:_UpdateBreach(p_DeltaTime)
	local s_Breach = self._Breach
	local s_Soldier = self.m_Player.soldier
	if s_Breach == nil or self._ShootPlayer ~= nil then
		return false
	end
	s_Breach.Time = s_Breach.Time - p_DeltaTime
	s_Breach.PartTime = s_Breach.PartTime - p_DeltaTime
	s_Breach.Check = s_Breach.Check - p_DeltaTime
	local s_Done = s_Soldier == nil or s_Breach.Time <= 0.0
	if s_Soldier ~= nil and (s_Done or s_Breach.Check <= 0.0) then
		s_Breach.Check = BREACH_CHECK
		-- Shot away a part of it: the next one that is in the way (a pane breaks in parts).
		local s_Aim, s_Middle, s_Made = _BreachWall(s_Soldier.worldTransform.trans, s_Breach.Target)
		if s_Aim == nil then
			s_Done = true
		elseif s_Aim:Distance(s_Breach.Position) > BREACH_PART_SIZE then
			s_Breach.Opened = true
			s_Breach.Position = s_Aim
			s_Breach.PartTime = BREACH_PART_TIME + BREACH_BACK_TIME
			s_Breach.Knife = s_Made and BREACH_KNIFE_TIME or 0.0
			s_Breach.Swing = true
			s_Breach.Swings = s_Made and BREACH_SWINGS or 0
			s_Breach.Step = BREACH_BACK_TIME
		elseif s_Breach.PartTime <= 0.0 and s_Breach.Knife <= 0.0 then
			s_Done = true
		end
		-- Not open now (still there, only holes shot into it): it doesn't break, nobody tries it again. XP5_004: three
		-- breaches at the same spot of a wall. A wall further on isn't it, the way turns.
		if s_Done and s_Aim ~= nil and (s_Middle or not s_Breach.Opened)
			and s_Soldier.worldTransform.trans:Distance(s_Breach.From) <= BREACH_STILL_THERE then
			s_Breach.Spot.Count = BREACH_SPOT_MAX
		end
		-- Nothing of it broke (BreaksAt).
		if s_Done then
			s_Breach.Spot.Whole = not s_Breach.Opened and s_Aim ~= nil and s_Breach.Spot.Whole ~= false
			if s_Aim ~= nil and s_Aim:Distance(s_Breach.Position) <= BREACH_PART_SIZE and not Bot.StaysAt(s_Aim) then
				s_BreachLeft[#s_BreachLeft + 1] = s_Aim
			end
		end
	end
	if s_Done then
		if m_DebugBridge.m_Enabled then
			m_DebugBridge:Event('breached', { bot = self.m_Id, pos = DebugBridge.Vec(s_Breach.Position),
				data = { held = s_Soldier and _Held(s_Soldier) or nil,
					way = s_Soldier and _InTheWay(s_Soldier.worldTransform.trans, s_Breach.Target) or nil,
					by = s_Breach.By, left = s_Breach.Time, failed = s_Breach.Spot.Count >= BREACH_SPOT_MAX } })
		end
		self._Breach = nil
		self:_ResetActionFlag(BotActionFlags.MeleeActive)
		self:_ResetObstacleSequence()
		return false
	end
	self.m_ActiveSpeedValue = BotMoveSpeeds.NoMovement
	self._TargetPoint = { Position = s_Breach.Position }
	self._NextTargetPoint = nil
	-- Left from a step aside: it looked past the wall (45 degrees) and never shot.
	self.m_YawOffset = 0.0
	self._WeaponToUse = BotWeapons.Primary
	local s_From = s_Soldier.worldTransform.trans
	local s_DeltaX = s_Breach.Position.x - s_From.x
	local s_DeltaZ = s_Breach.Position.z - s_From.z
	local s_Range = math.sqrt(s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ)
	self._TargetPitch = math.atan(s_Breach.Position.y - (s_From.y + BREACH_EYE), math.max(0.3, s_Range))
	local s_Atan = math.atan(s_DeltaZ, s_DeltaX)
	local s_Yaw = (s_Atan > math.pi / 2) and (s_Atan - math.pi / 2) or (s_Atan + 3 * math.pi / 2)
	local s_Off = math.abs(self.m_Input.authoritativeAimingYaw - s_Yaw) % (2 * math.pi)
	if s_Off > math.pi then
		s_Off = 2 * math.pi - s_Off
	end
	if s_Off >= BREACH_AIM then
		return true
	end
	if s_Breach.Knife > 0.0 then
		-- Up to it, one swing.
		if s_Breach.Swing and s_Range > BREACH_KNIFE_RANGE and s_Breach.Step > 0.0 then
			s_Breach.Step = s_Breach.Step - p_DeltaTime
			self.m_ActiveSpeedValue = BotMoveSpeeds.Slow
			return true
		end
		if s_Breach.Swing then
			s_Breach.Swing = false
			s_Breach.By = 'knife'
			self._ActiveAction = BotActionFlags.MeleeActive
			self.m_ActiveWeapon = self.m_Knife
			self:_SetInput(EntryInputActionEnum.EIASelectWeapon7, 1)
			self:_SetInput(EntryInputActionEnum.EIAQuicktimeFastMelee, 1)
			self:_SetInput(EntryInputActionEnum.EIAMeleeAttack, 1)
		else
			self:_SetInput(EntryInputActionEnum.EIAFire, 1)
		end
		s_Breach.Knife = s_Breach.Knife - p_DeltaTime
		if s_Breach.Knife <= 0.0 and s_Breach.Swings > 1 then
			s_Breach.Swings = s_Breach.Swings - 1
			s_Breach.Knife = BREACH_KNIFE_TIME
			s_Breach.Swing = true
		end
		s_Breach.PartTime = BREACH_PART_TIME + BREACH_BACK_TIME
		return true
	end
	if self._ActiveAction == BotActionFlags.MeleeActive then
		-- Still there: the gun, a step back.
		self:_ResetActionFlag(BotActionFlags.MeleeActive)
		s_Breach.Step = BREACH_BACK_TIME
	end
	if s_Breach.Step > 0.0 and s_Range < BREACH_GUN_RANGE then
		s_Breach.Step = s_Breach.Step - p_DeltaTime
		self.m_ActiveSpeedValue = BotMoveSpeeds.Backwards
		return true
	end
	s_Breach.By = 'gun'
	s_Breach.Step = 0.0
	s_Breach.Fire = not s_Breach.Fire
	self:_SetInput(EntryInputActionEnum.EIAFire, s_Breach.Fire and 1 or 0)
	return true
end

function Bot:_ObstacleHandling(p_Velocity, p_DistanceSquared, p_HeightDistance, p_DeltaTime, p_PlayerPos)
	local s_SetTargetReached = false
	local s_IncrementNodes = 0

	if self._LastWayDistance == 1024 then
		s_SetTargetReached = true -- skip came from target-movement
		return { s_SetTargetReached, s_IncrementNodes }
	end

	-- In the sequence: got along again? Check the progress towards the target, the strafing alone moves the bot.
	if self._ObstacleSequenceTimer ~= 0 then
		local s_TargetPos = self._TargetPoint.Position
		local s_DeltaX = s_TargetPos.x - p_PlayerPos.x
		local s_DeltaZ = s_TargetPos.z - p_PlayerPos.z
		if math.sqrt(s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ) < self._ObstacleStartDistance - OBSTACLE_RESOLVED_PROGRESS then
			self:_ResetObstacleSequence()
			return { s_SetTargetReached, s_IncrementNodes }
		end
	end

	-- handling on standstill
	local s_Obstacle = self._ObstacleSequenceTimer ~= 0 or self:_DetectObstacle(p_Velocity, p_DeltaTime, p_PlayerPos)
	-- Another bot in the way: step aside, that's all.
	if self._ObstacleSequenceTimer == 0
		and self:_CrowdHandling(p_PlayerPos, self._TargetPoint.Position, p_DeltaTime, s_Obstacle) then
		return { s_SetTargetReached, s_IncrementNodes }
	end
	if s_Obstacle then
		local s_Node = self._TargetPoint.Original or self._TargetPoint
		---@cast s_Node -nil
		local s_Known = false
		if self._ObstacleSequenceTimer == 0 then
			-- A wall that can be shot away: that first.
			if self:_TryBreach(self._TargetPoint.Position, s_Node) then
				return { s_SetTargetReached, s_IncrementNodes }
			end
			-- Others needed all tries here already: on at once.
			if s_ObstacleLevel == SharedUtils:GetLevelName() and (s_ObstacleSpots[s_Node] or 0) >= OBSTACLE_SPOT_KNOWN then
				self._ObstacleRetryCounter = 2
				s_Known = true
			end
		end
		-- Try to get around obstacle.
		self.m_ActiveSpeedValue = BotMoveSpeeds.Normal                  -- Always try to stand.
		if p_HeightDistance > 1.5 then                                  -- no change to get there, so skip the obstacle-stuff
			self._ObstacleRetryCounter = 10
			goto skip
		end

		if self._ObstacleSequenceTimer == 0 then -- Step 0
			local s_P = Vec2(p_PlayerPos.x, p_PlayerPos.z)
			local s_A = Vec2(self._TargetPoint.Position.x, self._TargetPoint.Position.z)
			-- The last point of a way has no next one (a walk of the debug-server, the spot at an MCOM): to its right.
			local s_Next = self._NextTargetPoint or self._TargetPoint
			local s_B = Vec2(s_Next.Position.x, s_Next.Position.z)
			local s_Cross = (s_B.x - s_A.x) * (s_P.y - s_A.y) - (s_B.y - s_A.y) * (s_P.x - s_A.x)
			if s_Cross > 0 then
				-- target on left side
				self.m_StrafeValue = -1.0
			else
				-- target on right side
				self.m_StrafeValue = 1.0
			end
			self._TargetPitch = 0.0
			self.m_YawOffset = 0.0
		end

		if self._ObstacleSequenceTimer > 2.6 then -- Step 4 - repeat afterwards.
			self._ObstacleSequenceTimer = 0
			self:_ResetActionFlag(BotActionFlags.MeleeActive)
			self._ObstacleRetryCounter = self._ObstacleRetryCounter + 1
		elseif self._ObstacleSequenceTimer > 1.6 then -- Step 3
			if self._ObstacleRetryCounter == 0 then
				if self._ActiveAction ~= BotActionFlags.MeleeActive then
					self._ActiveAction = BotActionFlags.MeleeActive
					self:_SetInput(EntryInputActionEnum.EIASelectWeapon7, 1)
					self:_SetInput(EntryInputActionEnum.EIAQuicktimeFastMelee, 1)
					self:_SetInput(EntryInputActionEnum.EIAMeleeAttack, 1)
					self.m_ActiveWeapon = self.m_Knife
					self._MeleeCooldownTimer = Registry.BOT.MELEE_ATTACK_COOLDOWN -- Set time to ensure bot exit knife-mode when attack starts.
				else
					self:_SetInput(EntryInputActionEnum.EIAFire, 1)
				end
			else
				self:_SetInput(EntryInputActionEnum.EIAFire, 1)
			end
		elseif self._ObstacleSequenceTimer > 1.3 then -- Step 2
			if self._ObstacleSequenceTimer <= 1.3 + p_DeltaTime then
				self.m_StrafeValue = self.m_StrafeValue * -1.0
			end
			self:_SetInput(EntryInputActionEnum.EIAStrafe, self.m_StrafeValue)
		elseif self._ObstacleSequenceTimer > 1.0 then -- Step 2
			self:_SetInput(EntryInputActionEnum.EIAStrafe, self.m_StrafeValue)
		elseif self._ObstacleSequenceTimer > 0.7 then -- Step 2
			self:_SetInput(EntryInputActionEnum.EIAQuicktimeJumpClimb, 1)
			self:_SetInput(EntryInputActionEnum.EIAJump, 1)
			self.m_ActiveSpeedValue = BotMoveSpeeds.Sprint -- Always try to stand.
		elseif self._ObstacleSequenceTimer >= 0.0 then -- Step 0
			self:_SetInput(EntryInputActionEnum.EIAStrafe, self.m_StrafeValue)
			self.m_ActiveSpeedValue = BotMoveSpeeds.Slow
		end

		::skip::
		self._ObstacleSequenceTimer = self._ObstacleSequenceTimer + p_DeltaTime
		self._StuckTimer = self._StuckTimer + p_DeltaTime

		-- Running towards the target again (more than a full strafe): got along. Not when only pushed around by others: it
		-- counted the waypoint as reached, and the bots in a crowd skipped through their paths without moving.
		local s_ToTargetX = self._TargetPoint.Position.x - p_PlayerPos.x
		local s_ToTargetZ = self._TargetPoint.Position.z - p_PlayerPos.z
		local s_ToTarget = math.sqrt(s_ToTargetX * s_ToTargetX + s_ToTargetZ * s_ToTargetZ)
		if s_ToTarget > 0.1 and math.abs(p_Velocity.y) < 0.5
			and (p_Velocity.x * s_ToTargetX + p_Velocity.z * s_ToTargetZ) / s_ToTarget > OBSTACLE_TOWARDS_SPEED then
			self:_ResetObstacleSequence()
			self._StuckTimer = 0.0
			self._ObstacleRetryCounter = 0
			return { s_SetTargetReached, s_IncrementNodes }
		end

		if self._ObstacleRetryCounter >= 2 then -- Try next waypoint.
			-- All tries failed (not too high up, then nothing was tried): a known obstacle for the next bots.
			if not s_Known and self._ObstacleRetryCounter == 2 and s_Node.PathIndex ~= nil then
				local s_Level = SharedUtils:GetLevelName()
				if s_ObstacleLevel ~= s_Level then
					s_ObstacleLevel = s_Level
					s_ObstacleSpots = setmetatable({}, { __mode = 'k' })
				end
				s_ObstacleSpots[s_Node] = (s_ObstacleSpots[s_Node] or 0) + 1
				if s_ObstacleSpots[s_Node] == OBSTACLE_SPOT_KNOWN and m_DebugBridge.m_Enabled then
					m_DebugBridge:Event('obstacle_known', { bot = self.m_Id, path = s_Node.PathIndex, point = s_Node.PointIndex,
						pos = DebugBridge.Vec(s_Node.Position) })
				end
			end
			self._ObstacleRetryCounter = 0
			-- Fresh start for the next target. The stuck-timer keeps running, it resets only on a reached waypoint.
			self:_ResetObstacleSequence()
			s_SetTargetReached = true

			-- Only onto a waypoint close by: else the bot was sent straight to a path far away and would cross water or
			-- walls in one go.
			if Config.TeleportIfStuck and m_Utilities:CheckProbability(Registry.BOT.PROBABILITY_TELEPORT_IF_STUCK)
				and (self._TargetPoint.Original or self._TargetPoint).Position:Distance(p_PlayerPos) <= OBSTACLE_TELEPORT_RANGE then
				-- Teleport onto the path itself, the offset-point might be inside a wall.
				local s_TargetPosition = (self._TargetPoint.Original or self._TargetPoint).Position
				local s_NextPosition = self._NextTargetPoint and (self._NextTargetPoint.Original or self._NextTargetPoint).Position
				local s_Transform = self.m_Player.soldier.worldTransform:Clone()
				s_Transform.trans = s_TargetPosition
				if s_NextPosition then
					s_Transform:LookAtTransform(s_TargetPosition, s_NextPosition)
				end
				self.m_Player.soldier:SetTransform(s_Transform)
				m_Logger:Write('teleported ' .. self.m_Player.name)
			else
				s_IncrementNodes = MathUtils:GetRandomInt(0, 4) -- Go up to 4 points further.
				if s_IncrementNodes == 0 then
					s_IncrementNodes = -2           -- Go backwards and try again.
				end
			end
		end

		if self._StuckTimer > 15.0 then
			return nil
		end

		return { s_SetTargetReached, s_IncrementNodes }
	else
		self:_ResetActionFlag(BotActionFlags.MeleeActive)
		return { s_SetTargetReached, s_IncrementNodes }
	end
end

function Bot:_JumpDetection(p_Point, p_ActivePointIndex)
	if self._ObstacleSequenceTimer == 0 then
		if (p_Point.Position.y - self.m_Player.soldier.worldTransform.trans.y) > 0.3 and Config.JumpWhileMoving then
			-- Detect, if a jump was recorded or not.
			local s_JumpValid = false
			if p_Point.ExtraMode == 1 then
				s_JumpValid = true
			else
				for i = 1, 2 do
					local s_PointBefore = m_NodeCollection:Get(p_ActivePointIndex - i, self._PathIndex)
					local s_PointAfter = m_NodeCollection:Get(p_ActivePointIndex + i, self._PathIndex)

					if
						(s_PointBefore ~= nil and s_PointBefore.ExtraMode == 1) or
						(s_PointAfter ~= nil and s_PointAfter.ExtraMode == 1) then
						s_JumpValid = true
						break
					end
				end
			end

			if s_JumpValid then
				self:_SetInput(EntryInputActionEnum.EIAJump, 1)
				self:_SetInput(EntryInputActionEnum.EIAQuicktimeJumpClimb, 1)
			end
		end
	end
end

function Bot:_IsTargetDistanceReached(p_DistanceFromTargetSquared, p_HeightDistance)
	-- apply speed values
	local s_TargetDistanceSpeed = Registry.BOT.TARGET_DISTANCE_WAYPOINT
	if self.m_ActiveSpeedValue == BotMoveSpeeds.Sprint then
		s_TargetDistanceSpeed = s_TargetDistanceSpeed * 1.5
	elseif self.m_ActiveSpeedValue == BotMoveSpeeds.SlowCrouch or self.m_ActiveSpeedValue == BotMoveSpeeds.Slow then
		s_TargetDistanceSpeed = s_TargetDistanceSpeed * 0.7
	elseif self.m_ActiveSpeedValue == BotMoveSpeeds.VerySlowProne then
		s_TargetDistanceSpeed = s_TargetDistanceSpeed * 0.5
	end
	local s_TargetDistanceSpeedSquared = s_TargetDistanceSpeed * s_TargetDistanceSpeed -- use squared values to avoid sqrt

	-- Target-Reached handling
	if p_DistanceFromTargetSquared <= s_TargetDistanceSpeedSquared and p_HeightDistance <= Registry.BOT.TARGET_HEIGHT_DISTANCE_WAYPOINT then
		return true
	else
		return false
	end
end

function Bot:_CheckForAction(p_Point)
	-- CHECK FOR ACTION.
	if p_Point.Data and p_Point.Data.Action ~= nil then
		local s_Action = p_Point.Data.Action

		if g_GameDirector:CheckForExecution(p_Point, self.m_Player.teamId, false) then
			self._ActiveAction = BotActionFlags.OtherActionActive

			if s_Action.time ~= nil then
				self._ActionTimer = s_Action.time
			else
				self._ActionTimer = 0.0
			end

			if s_Action.yaw ~= nil then
				self._TargetYaw = s_Action.yaw
			end

			if s_Action.pitch ~= nil then
				self._TargetPitch = s_Action.pitch
			end

			return true
		end
	end
	return false
end

function Bot:_CheckAndDoPathSwitch(p_Point)
	-- CHECK FOR PATH-SWITCHES (PathSwitcher: on a navigation path only onto the way to the objective or a beacon).
	local s_SwitchPath, s_NewWaypoint, s_Direction = m_PathSwitcher:GetNewPath(self, self.m_Id, p_Point, self._Objective,
		false, self.m_Player.teamId, nil)

	if s_SwitchPath and not self._OnSwitch and s_NewWaypoint then
		if s_Direction == nil and self._Objective ~= '' then
			-- 'Best' direction for objective on switch (the route over the mesh, the action-node of its path).
			s_Direction = m_NodeCollection:ObjectiveDirection(s_NewWaypoint, self._Objective, false)
		end
		if s_Direction ~= nil then
			self._InvertPathDirection = (s_Direction == 'Previous')
		else
			-- Random path direction on switch.
			self._InvertPathDirection = MathUtils:GetRandomInt(1, 2) == 1
		end

		self._PathIndex = s_NewWaypoint.PathIndex
		self._CurrentWayPoint = s_NewWaypoint.PointIndex
		self._TargetPoint = s_NewWaypoint
		if self._InvertPathDirection then
			self._NextTargetPoint = m_NodeCollection:Get(self:_GetWayIndex(-1), self._PathIndex)
		else
			self._NextTargetPoint = m_NodeCollection:Get(self:_GetWayIndex(1), self._PathIndex)
		end
		self._OnSwitch = true
	else
		self._OnSwitch = false
	end
end

---@param p_DeltaTime number
function Bot:UpdateNormalMovement(p_DeltaTime)
	-- Move along points.
	self._AttackModeMoveTimer = 0.0


	-- Back into the vehicle it repaired (the attack-state ended the repair).
	if self._OwnRepairEntity ~= nil and self:_EndOwnRepair() then
		return
	end

	-- Shooting a wall in its way away (on the paths, on the mesh, following a player, walked by the debug-server: it was
	-- started there, but never done, and the tries at that spot were gone for all bots).
	if self:_UpdateBreach(p_DeltaTime) then
		return
	end

	if self._FollowTargetPlayer == nil and self._RemoteWalk == nil then -- default movement
		-- In the zone of the objective the bot walks the network of the zone (BotZoneMovement).
		if self.m_Zone ~= nil and self:UpdateZoneMovement(p_DeltaTime) then
			return
		end
		-- Killed there (stuck for good).
		if self.m_Player.soldier == nil then
			return
		end

		if self._HeadLater and not self:_HeadForObjective() and g_GameDirector:IsVehicleEnterPath(self._Objective) then
			self:SetObjective('')
		end

		local s_ActivePointIndex, s_InvertPathDirection = self:_GetWayIndex(0)
		self._CurrentWayPoint = s_ActivePointIndex
		self._InvertPathDirection = s_InvertPathDirection

		local s_Point = nil
		local s_NextPoint = nil
		local s_NextToNextPoint = nil
		local s_PointIncrement = 1
		local s_NoStuckReset = false

		if #self._ShootWayPoints > 0 then -- We need to go back to the path first.		
			s_Point = m_NodeCollection:Get(s_ActivePointIndex, self._PathIndex)
			---@cast s_Point -nil
			if s_Point == nil then
				return
			end
			local s_SoldierPos = self.m_Player.soldier.worldTransform.trans
			local s_ClosestDistance = s_SoldierPos:Distance(s_Point.Position)
			local s_ClosestNode = s_ActivePointIndex
			for i = 1, Registry.BOT.NUMBER_NODES_TO_SCAN_AFTER_ATTACK do
				for _, l_Index in ipairs({ s_ActivePointIndex - i, s_ActivePointIndex + i }) do
					s_Point = m_NodeCollection:Get(l_Index, self._PathIndex)
					if s_Point then
						local s_Distance = s_SoldierPos:Distance(s_Point.Position)
						if s_Distance < s_ClosestDistance then
							s_ClosestDistance = s_Distance
							s_ClosestNode = l_Index
						end
					end
				end
			end
			if s_ClosestDistance < 5.0 then
				self._CurrentWayPoint = s_ClosestNode
				s_ActivePointIndex = s_ClosestNode
			end
			self._ShootWayPoints = {}
		end

		-- get all nodes
		s_Point = m_NodeCollection:Get(s_ActivePointIndex, self._PathIndex)
		if s_Point == nil then
			-- No path (a level the mesh covers whole has none): onto the mesh, now and then.
			if self.m_Zone == nil and m_NavRoutes:IsActive() then
				self._MeshRetryTimer = self._MeshRetryTimer + p_DeltaTime
				if self._MeshRetryTimer >= MESH_RETRY_TIME then
					self._MeshRetryTimer = 0.0
					self:TryEnterZoneAt(self.m_Player.soldier.worldTransform.trans:Clone(), true)
				end
			end
			return
		end
		if not self._InvertPathDirection then
			s_NextPoint = m_NodeCollection:Get(self:_GetWayIndex(1), self._PathIndex)
			if s_NextPoint then
				s_NextToNextPoint = m_NodeCollection:Get(self:_GetWayIndex(2), self._PathIndex)
			end
		else
			s_NextPoint = m_NodeCollection:Get(self:_GetWayIndex(-1), self._PathIndex)
			if s_NextPoint then
				s_NextToNextPoint = m_NodeCollection:Get(self:_GetWayIndex(-2), self._PathIndex)
			end
		end

		if Registry.BOT.USE_PATH_OFFSETS and s_Point and s_NextPoint and s_NextToNextPoint then
			s_Point, s_NextPoint = self:ApplyPathOffset(s_Point, s_NextPoint, s_NextToNextPoint, p_DeltaTime)
		end

		if self:_ExecuteActionIfNeeded(s_Point, p_DeltaTime) then
			-- In a vehicle now: the point belongs to the foot path. Reaching it would switch to a linked foot path
			-- or overwrite the point on the vehicle path, and the vehicle can't leave a foot path any more.
			return
		end
		-- return if action executed
		if self._ActiveAction == BotActionFlags.OtherActionActive then
			self:_StopObstacleSequence()
			local s_Soldier = self.m_Player.soldier
			local s_SoldierPos = s_Soldier.worldTransform.trans
			local s_DifferenceY = s_Point.Position.z - s_SoldierPos.z
			local s_DifferenceX = s_Point.Position.x - s_SoldierPos.x
			local s_DistanceFromTargetSquared = s_DifferenceX ^ 2 + s_DifferenceY ^ 2

			if s_Point.Data and s_Point.Data.Action and s_Point.Data.Action.type == 'mcom' and s_DistanceFromTargetSquared < (1.7 * 1.7) then
				if s_Soldier.pose ~= CharacterPoseType.CharacterPoseType_Crouch then
					s_Soldier:SetPose(CharacterPoseType.CharacterPoseType_Crouch, true, true)
				end
			else
				if s_Soldier.pose ~= CharacterPoseType.CharacterPoseType_Stand then
					s_Soldier:SetPose(CharacterPoseType.CharacterPoseType_Stand, true, true)
				end
			end

			if s_DistanceFromTargetSquared > (0.3 * 0.3) then
				self:_SetInput(EntryInputActionEnum.EIAThrottle, 1)
			end
			return -- DON'T DO ANYTHING ELSE.
		end

		-- A path of a single waypoint is no place to wait: there is no next one, the bots stood there for good (XP5_002 TDM).
		local s_SpeedMode = s_Point.SpeedMode
		if s_SpeedMode == BotMoveSpeeds.NoMovement and #m_NodeCollection:Get(nil, self._PathIndex) <= 1 then
			s_SpeedMode = BotMoveSpeeds.Normal
		end

		if s_SpeedMode ~= BotMoveSpeeds.NoMovement then -- Movement.
			self._WayWaitTimer = 0.0
			self.m_ActiveSpeedValue = s_SpeedMode -- Speed.

			self:_ApplyReactionAction(p_DeltaTime)

			if Config.OverWriteBotSpeedMode ~= BotMoveSpeeds.NoMovement then
				self.m_ActiveSpeedValue = Config.OverWriteBotSpeedMode
			end

			-- Sidewards movement.
			self:_HandleSidwardsMovement(p_DeltaTime)

			-- Use parachute if needed.
			-- Every access of an engine object allocates. Read soldier and position once.
			local s_Soldier = self.m_Player.soldier
			local s_SoldierPos = s_Soldier.worldTransform.trans
			local s_Velocity = PhysicsEntity(s_Soldier).velocity
			local s_VelocityFalling = s_Velocity.y
			if s_VelocityFalling < -25.0 then
				self:_SetInput(EntryInputActionEnum.EIAToggleParachute, 1)
			end

			-- Out of a vehicle (bailed out, a passenger at the objective): onto the mesh once on the ground.
			local s_Ground, s_Landed = self:_OnGround(s_SoldierPos)
			if self._MeshAfterExit and s_Landed and math.abs(s_VelocityFalling) < 1.0 then
				self._MeshAfterExit = false
				if self:TryEnterZoneAt(s_Ground) then
					return
				end
			end
			-- Off the mesh where the routes don't guide it (no route to its objective, a path that isn't part of them):
			-- onto the mesh as soon as it is in sight, else the bot walks that path to wherever it leads.
			self._MeshRetryTimer = self._MeshRetryTimer + p_DeltaTime
			if self._MeshRetryTimer >= MESH_RETRY_TIME then
				self._MeshRetryTimer = 0.0
				if self.m_Zone == nil and math.abs(s_VelocityFalling) < 1.0 and not m_NavRoutes:Guides(self._PathIndex, self._Objective)
					and SharedUtils:GetTime() - (self.m_LeftMeshTime or -math.huge) > MESH_LEFT_TIME
					and not self:_PathLeadsToObjective() and self:TryEnterZoneAt(s_SoldierPos) then
					return
				end
			end

			local s_DifferenceY = s_Point.Position.z - s_SoldierPos.z
			local s_DifferenceX = s_Point.Position.x - s_SoldierPos.x
			local s_DistanceFromTargetSquared = s_DifferenceX ^ 2 + s_DifferenceY ^ 2
			local s_HeightDistance = math.abs(s_Point.Position.y - s_SoldierPos.y)

			-- Hard reroute when stuck for long (skipping nodes did not help): onto the mesh close by, else to the closest
			-- path. Only a limited number of times: after that the stuck timer keeps running,
			-- so _ObstacleHandling kills the bot at 15 s.
			if self._StuckTimer > 6.0 and self._StuckRerouteCount < Registry.BOT.MAX_STUCK_REROUTES then
				if s_Soldier ~= nil then
					local s_Node = nil
					if not self:TryEnterZoneAt(s_SoldierPos) then
						s_Node = g_GameDirector:FindClosestPath(s_SoldierPos, false, true, nil)
					end
					if s_Node ~= nil then
						self._PathIndex = s_Node.PathIndex
						self._CurrentWayPoint = s_Node.PointIndex

						-- Keep heading for the objective on the new path.
						if self._Objective ~= '' then
							local s_Direction = m_NodeCollection:ObjectiveDirection(s_Node, self._Objective, false)
							if s_Direction then
								self._InvertPathDirection = (s_Direction == 'Previous')
							end
						end
					end

					self._StuckRerouteCount = self._StuckRerouteCount + 1
					self:CenterPathOffset(4.0)
					self._StuckTimer = 0.0
					self._ObstacleRetryCounter = 0
					self:_ResetObstacleSequence()
					self._LastWayDistance = 1000.0
					return
				end
			end

			self._TargetPoint = s_Point
			self._NextTargetPoint = s_NextPoint

			-- do the obstacle-handling
			local s_Result = self:_ObstacleHandling(s_Velocity, s_DistanceFromTargetSquared, s_HeightDistance, p_DeltaTime, s_SoldierPos)
			if s_Result == nil then
				-- Not the same spawn again (GameDirector off_mesh): at a mate away from here.
				self._RespawnAway = s_SoldierPos:Clone()
				self:KillSoldier('path_obstacle')
				m_Logger:Write(self.m_Player.name .. ' got stuck. Kill')
				return
			else
				if s_Result[1] == true then
					s_DistanceFromTargetSquared = 0
					s_HeightDistance = 0
					if s_Result[2] ~= 0 then
						s_NoStuckReset = true
						s_PointIncrement = s_Result[2]
					end
				end
			end

			self:_JumpDetection(s_Point, s_ActivePointIndex)

			-- Target-Reached handling
			if self:_IsTargetDistanceReached(s_DistanceFromTargetSquared, s_HeightDistance) then
				if not s_NoStuckReset then
					self._StuckTimer = 0.0
					self._StuckRerouteCount = 0
				end

				if s_PointIncrement > 0 then
					for i = 1, s_PointIncrement do
						if i > 1 then
							if self._InvertPathDirection then
								s_Point = m_NodeCollection:Get(self:_GetWayIndex(-i), self._PathIndex)
							else
								s_Point = m_NodeCollection:Get(self:_GetWayIndex(i), self._PathIndex)
							end
							if s_Point == nil then
								break
							end
						end
						if s_Point.Index ~= self._LastActionId and self:_CheckForAction(s_Point) then
							self._CurrentWayPoint = s_Point.PointIndex
							return -- DON'T DO ANYTHING ELSE ANY MORE.
						end

						if self:_CheckForZoneEntry(s_Point) then
							-- On the mesh now; or switched over a link (the waypoint of the other path is set then).
							if self.m_Zone ~= nil then
								self._CurrentWayPoint = s_Point.PointIndex
							else
								self._ObstacleRetryCounter = 0
								self:_ResetObstacleSequence()
								self._LastWayDistance = 1000.0
							end
							return
						end

						self:_CheckAndDoPathSwitch(s_Point)
						if self._OnSwitch then
							self._ObstacleSequenceTimer = 0
							self._ObstacleRetryCounter = 0
							self._LastActionId = -1
							self:_ResetActionFlag(BotActionFlags.MeleeActive)
							self._LastWayDistance = 1000.0
							return
						end
					end
				end

				if self._InvertPathDirection then
					self._CurrentWayPoint = s_ActivePointIndex - s_PointIncrement
				else
					self._CurrentWayPoint = s_ActivePointIndex + s_PointIncrement
				end

				self._ObstacleRetryCounter = 0
				self:_ResetObstacleSequence()
				self._LastWayDistance = 1000.0

				-- Head for the next point right away. Otherwise the fast target-update steers back to the reached
				-- point until the next movement-update.
				if s_PointIncrement == 1 and s_NextPoint ~= nil then
					self._TargetPoint = s_NextPoint
					self._NextTargetPoint = nil
				end
			end
		else -- Wait mode.
			self._WayWaitTimer = self._WayWaitTimer + p_DeltaTime
			self:_StopObstacleSequence()

			self:LookAround(p_DeltaTime)

			if self._WayWaitTimer > s_Point.OptValue then
				self._WayWaitTimer = 0.0

				if self._InvertPathDirection then
					self._CurrentWayPoint = s_ActivePointIndex - 1
				else
					self._CurrentWayPoint = s_ActivePointIndex + 1
				end
			end
		end
	else -- following movement
		local s_Point = nil
		local s_NextPoint = nil
		local s_NextToNextPoint = nil
		local s_PointIncrement = 1
		local s_NoStuckReset = false

		if self._FollowTargetPlayer and self._FollowTargetPlayer.soldier then
			local s_TracePlayer = self._FollowTargetPlayer
			self._FollowingTraceTimer = self._FollowingTraceTimer + p_DeltaTime
			local s_PlayerPos = s_TracePlayer.soldier.worldTransform.trans:Clone()
			if self._FollowingTraceTimer > Config.TraceDelta then
				if #self._FollowWayPoints == 0 or self._FollowWayPoints[#self._FollowWayPoints].Position:Distance(s_PlayerPos) > 0.2 then
					self._FollowingTraceTimer = 0.0
					local s_SpeedInput = math.abs(s_TracePlayer.input:GetLevel(EntryInputActionEnum.EIAThrottle))
					local s_Speed = BotMoveSpeeds.Normal
					if s_SpeedInput > 0 then
						if s_TracePlayer.input:GetLevel(EntryInputActionEnum.EIASprint) == 1 then
							s_Speed = BotMoveSpeeds.Sprint
						end
					elseif s_SpeedInput == 0 then
						s_Speed = BotMoveSpeeds.SlowCrouch
					end

					self._FollowWayPoints[#self._FollowWayPoints + 1] = {
						SpeedMode = s_Speed,
						Position = s_PlayerPos:Clone(),
					}

					local s_IndexToRemoveTo = 0
					local s_NumberOfNodes = #self._FollowWayPoints
					for l_Index = s_NumberOfNodes - 1, 1, -1 do
						local l_Node = self._FollowWayPoints[l_Index]
						if s_PlayerPos:Distance(l_Node.Position) < 0.5 then
							s_IndexToRemoveTo = l_Index
						end
					end

					if s_IndexToRemoveTo > 0 then
						for _ = 1, s_IndexToRemoveTo do
							table.remove(self._FollowWayPoints, 1)
						end
					end
				end
			end
			local s_NodeCount = #self._FollowWayPoints
			if s_NodeCount > 1 then
				s_Point = self._FollowWayPoints[1]
				s_NextPoint = self._FollowWayPoints[2]
				if s_NodeCount > 2 then
					s_NextToNextPoint = self._FollowWayPoints[3]
				end
			else
				-- just wait
				s_Point = {
					SpeedMode = BotMoveSpeeds.NoMovement,
					OptValue = 0x128,
					Position = s_PlayerPos:Clone(),
				}
			end
		elseif self._RemoteWalk ~= nil then
			-- Walked by the debug-server (Debug/BotWalker.lua): along the points it was given, to the last one.
			if #self._FollowWayPoints == 0 then
				s_Point = {
					SpeedMode = BotMoveSpeeds.NoMovement,
					OptValue = 0x128,
					Position = self.m_Player.soldier.worldTransform.trans:Clone(),
				}
			else
				s_Point = self._FollowWayPoints[1]
				s_NextPoint = self._FollowWayPoints[2]
				s_NextToNextPoint = self._FollowWayPoints[3]
			end
		else
			self._FollowTargetPlayer = nil
			self._FollowWayPoints = {}

			local s_Node = g_GameDirector:FindClosestPath(self.m_Player.soldier.worldTransform.trans:Clone(), false, true, nil)
			if s_Node ~= nil then
				self._InvertPathDirection = false
				self._PathIndex = s_Node.PathIndex
				self._CurrentWayPoint = s_Node.PointIndex
			end
			return
		end

		-- Not when walked by the debug-server: it records the way exactly as given.
		if Registry.BOT.USE_PATH_OFFSETS and s_Point and s_NextPoint and s_NextToNextPoint and self._RemoteWalk == nil then
			s_Point, s_NextPoint = self:ApplyPathOffset(s_Point, s_NextPoint, s_NextToNextPoint, p_DeltaTime)
		end

		if s_Point.SpeedMode ~= BotMoveSpeeds.NoMovement then -- Movement.
			self._WayWaitTimer = 0.0
			self.m_ActiveSpeedValue = s_Point.SpeedMode -- Speed.

			self:_ApplyReactionAction(p_DeltaTime)

			if Config.OverWriteBotSpeedMode ~= BotMoveSpeeds.NoMovement then
				self.m_ActiveSpeedValue = Config.OverWriteBotSpeedMode
			end

			-- Sidewards movement.
			self:_HandleSidwardsMovement(p_DeltaTime)

			-- Use parachute if needed.
			-- Every access of an engine object allocates. Read soldier and position once.
			local s_Soldier = self.m_Player.soldier
			local s_SoldierPos = s_Soldier.worldTransform.trans
			local s_Velocity = PhysicsEntity(s_Soldier).velocity
			local s_VelocityFalling = s_Velocity.y
			if s_VelocityFalling < -25.0 then
				self:_SetInput(EntryInputActionEnum.EIAToggleParachute, 1)
			end

			local s_DifferenceY = s_Point.Position.z - s_SoldierPos.z
			local s_DifferenceX = s_Point.Position.x - s_SoldierPos.x
			local s_DistanceFromTargetSquared = s_DifferenceX ^ 2 + s_DifferenceY ^ 2
			local s_HeightDistance = math.abs(s_Point.Position.y - s_SoldierPos.y)

			self._TargetPoint = s_Point
			self._NextTargetPoint = s_NextPoint

			local s_Result = self:_ObstacleHandling(s_Velocity, 0, s_HeightDistance, p_DeltaTime, s_SoldierPos)
			if s_Result == nil then
				self._StuckTimer = 0.0
				return
			else
				if s_Result[1] == true then
					s_DistanceFromTargetSquared = 0
					s_HeightDistance = 0
					if s_Result[2] ~= 0 then
						s_NoStuckReset = true
						s_PointIncrement = s_Result[2]
					end
				end
			end

			if self:_IsTargetDistanceReached(s_DistanceFromTargetSquared, s_HeightDistance) then
				if not s_NoStuckReset then
					self._StuckTimer = 0.0
					self._StuckRerouteCount = 0
				end

				self._OnSwitch = false

				for _ = 1, math.abs(s_PointIncrement) do
					-- Following a player the last point stays (the player goes on), walked the last one is the goal.
					if #self._FollowWayPoints > 1 or (self._RemoteWalk ~= nil and #self._FollowWayPoints > 0) then
						table.remove(self._FollowWayPoints, 1)
					end
				end

				self._ObstacleRetryCounter = 0
				self:_ResetObstacleSequence()
				self._LastWayDistance = 1000.0

				if s_PointIncrement == 1 and s_NextPoint ~= nil then
					self._TargetPoint = s_NextPoint
					self._NextTargetPoint = nil
				end
			end
		else
			self:LookAround(p_DeltaTime)
		end
	end
end

---@param p_DeltaTime number
function Bot:UpdateMovementSprintToTarget(p_DeltaTime)
	self.m_ActiveSpeedValue = BotMoveSpeeds.Sprint -- Run to target.

	if self.m_Player.soldier.pose ~= CharacterPoseType.CharacterPoseType_Stand then
		self.m_Player.soldier:SetPose(CharacterPoseType.CharacterPoseType_Stand, true, true)
	end

	local s_Jump = true

	if self._ShootPlayer ~= nil and self._ShootPlayer.corpse ~= nil then
		if self.m_Player.soldier.worldTransform.trans:Distance(self._ShootPlayer.corpse.worldTransform.trans) < 2 then
			self.m_ActiveSpeedValue = BotMoveSpeeds.SlowCrouch
			s_Jump = false
		end
	end

	-- To-do: obstacle detection.
	if s_Jump == true then
		self._AttackModeMoveTimer = self._AttackModeMoveTimer + p_DeltaTime

		if self._AttackModeMoveTimer > 3.0 then
			self._AttackModeMoveTimer = 0.0
		elseif self._AttackModeMoveTimer > 2.5 then
			self:_SetInput(EntryInputActionEnum.EIAJump, 1)
			self:_SetInput(EntryInputActionEnum.EIAQuicktimeJumpClimb, 1)
		end
	end
end

---@param p_DeltaTime number
function Bot:UpdateShootMovement(p_DeltaTime)
	self._DefendTimer = 0.0
	-- Shoot MoveMode.
	if self._AttackMode == BotAttackModes.RandomNotSet then
		if Config.BotAttackMode ~= BotAttackModes.RandomNotSet then
			self._AttackMode = Config.BotAttackMode
		else -- Random.
			if MathUtils:GetRandomInt(0, 1) == 1 then
				self._AttackMode = BotAttackModes.Stand
			else
				self._AttackMode = BotAttackModes.Crouch
			end
		end
	end

	if (self.m_ActiveWeapon and (self.m_ActiveWeapon.type == WeaponTypes.Sniper or
				self.m_ActiveWeapon.type == WeaponTypes.MissileAir or
				self.m_ActiveWeapon.type == WeaponTypes.MissileLand or not self._MoveWhileShooting) and
			not self.m_KnifeMode) then -- Don't move while shooting some weapons.
		local s_Soldier = self.m_Player.soldier
		if self._AttackMode == BotAttackModes.Crouch then
			if s_Soldier.pose ~= CharacterPoseType.CharacterPoseType_Crouch then
				s_Soldier:SetPose(CharacterPoseType.CharacterPoseType_Crouch, true, true)
			end
		else
			if s_Soldier.pose ~= CharacterPoseType.CharacterPoseType_Stand then
				s_Soldier:SetPose(CharacterPoseType.CharacterPoseType_Stand, true, true)
			end
		end

		self.m_ActiveSpeedValue = BotMoveSpeeds.NoMovement
	else
		local s_TargetTime = 5.0
		local s_TargetCycles = math.floor(s_TargetTime / Registry.BOT.TRACE_DELTA_SHOOTING)

		if self.m_KnifeMode then                  -- Knife Only Mode.
			s_TargetCycles = 1
			self.m_ActiveSpeedValue = BotMoveSpeeds.Sprint -- Run towards player.
		else
			if self._AttackMode == BotAttackModes.Crouch then
				self.m_ActiveSpeedValue = BotMoveSpeeds.SlowCrouch
			else
				self.m_ActiveSpeedValue = BotMoveSpeeds.Normal
			end
		end

		if Config.OverWriteBotAttackMode ~= BotMoveSpeeds.NoMovement then
			self.m_ActiveSpeedValue = Config.OverWriteBotAttackMode
		end

		if #self._ShootWayPoints > s_TargetCycles and Config.JumpWhileShooting then
			local s_DistanceDone = self._ShootWayPoints[#self._ShootWayPoints].Position:Distance(self._ShootWayPoints[
			#self._ShootWayPoints - s_TargetCycles].Position)
			if s_DistanceDone < 0.5 and self._DistanceToPlayer > 1.0 then -- No movement was possible. Try to jump over an obstacle.
				table.remove(self._ShootWayPoints)
				self.m_ActiveSpeedValue = BotMoveSpeeds.Normal
				self:_SetInput(EntryInputActionEnum.EIAJump, 1)
				self:_SetInput(EntryInputActionEnum.EIAQuicktimeJumpClimb, 1)
			end
		end

		-- Do some sidewards movement from time to time.
		local movementIntensity = Config.SpeedFactorAttack

		-- wrap timer every 15 s (keeps the old behaviour)
		if self._AttackModeMoveTimer >= 15.0 then
			self._AttackModeMoveTimer = self._AttackModeMoveTimer - 15.0
		end

		-- which 2.5-second sub-cycle are we in?  (0-2.499, 2.5-4.999 …)
		local cycle  = self._AttackModeMoveTimer % 2.5
		local inMove = (cycle <= 1.0) -- we move for the first 1 s

		-- store the direction for the whole 1-second window
		if self._MoveDirection == nil then
			self._MoveDirection = 1 -- init once
		end

		-- entering a new 1-second window?  pick a new random direction
		local justEntered = (cycle - p_DeltaTime <= 0.0)
		if justEntered then
			self._MoveDirection = (math.random() < 0.5) and 1 or -1
		end

		-- apply movement
		if inMove then
			self:_SetInput(EntryInputActionEnum.EIAStrafe,
				self._MoveDirection * movementIntensity)
		end
		self._AttackModeMoveTimer = self._AttackModeMoveTimer + p_DeltaTime
	end
end

---Rush: whether the bot keeps going to its MCOM while shooting: by chance (decided now and then in StateAttacking),
---and always close to the MCOM unless the enemy is close as well. Attackers to arm it. Defenders while it is armed (to
---disarm it), then always unless the enemy is close: the fuse is 25 s, they stopped to fight on the way and hardly ever
---got there. Else defenders by chance on the way to it, unless the enemy is close; at the MCOM they fight where they
---are (the one far from their spawn had hardly a defender: they stopped at each attacker on the way).
---@return boolean
function Bot:ShouldPushWhileShooting()
	if not Globals.IsRush or self.m_KnifeMode or self.m_Player.soldier == nil
		or self._Objective:lower():sub(1, 4) ~= 'mcom' then
		return false
	end
	if self.m_Player.teamId ~= TeamId.Team1 and self.m_Player.teamId ~= TeamId.Team2 then
		return false
	end
	local s_Weapon = self.m_ActiveWeapon
	if s_Weapon == nil or s_Weapon.type == WeaponTypes.Sniper or s_Weapon.type == WeaponTypes.MissileAir or
		s_Weapon.type == WeaponTypes.MissileLand then
		return false
	end
	if self.m_Player.teamId == TeamId.Team2
		and not g_GameDirector:IsMcomArmed(g_GameDirector:_GetObjectiveFromSubObj(self._Objective) or self._Objective) then
		return self._PushWhileShooting and self._DistanceToPlayer > Registry.BOT.RUSH_PUSH_MIN_ENEMY_DISTANCE and
			g_GameDirector:_GetDistanceFromObjective(self._Objective, self.m_Player.soldier.worldTransform.trans) >
			Registry.BOT.RUSH_DEFEND_PUSH_DISTANCE
	end
	if self._PushWhileShooting then
		return true
	end
	if self.m_Player.teamId == TeamId.Team2 then
		return self._DistanceToPlayer > Registry.BOT.RUSH_PUSH_MIN_ENEMY_DISTANCE
	end
	return self._DistanceToPlayer > Registry.BOT.RUSH_PUSH_MIN_ENEMY_DISTANCE and
		g_GameDirector:_GetDistanceFromObjective(self._Objective, self.m_Player.soldier.worldTransform.trans) <
		Registry.BOT.RUSH_PUSH_OBJECTIVE_DISTANCE
end

---While shooting: on along the path or the mesh (as Bot:UpdateNormalMovement), aiming at the enemy. Walks towards the
---next target with throttle and strafe, relative to where the bot aims.
---@param p_DeltaTime number
function Bot:UpdatePushMovement(p_DeltaTime)
	-- The bot stays on its way: no way back to it after the fight (only after shooting without pushing).
	if self._Pushing then
		self._ShootWayPoints = {}
	end
	-- The normal movement turns the bot to the target (looking around in a zone, obstacles): it aims at the enemy.
	local s_Yaw = self._TargetYaw
	local s_Pitch = self._TargetPitch
	self:UpdateNormalMovement(p_DeltaTime)
	self._TargetYaw = s_Yaw
	self._TargetPitch = s_Pitch

	local s_Soldier = self.m_Player.soldier
	local s_Target = self._TargetPoint
	self:_SetInput(EntryInputActionEnum.EIASprint, 0)
	if s_Soldier == nil or s_Target == nil or self.m_ActiveSpeedValue == BotMoveSpeeds.NoMovement or
		self._ActiveAction == BotActionFlags.OtherActionActive then
		self:_SetInput(EntryInputActionEnum.EIAThrottle, 0)
		self:_SetInput(EntryInputActionEnum.EIAStrafe, 0)
		return
	end

	local s_Pose = CharacterPoseType.CharacterPoseType_Stand
	if self.m_ActiveSpeedValue == BotMoveSpeeds.SlowCrouch or self.m_ActiveSpeedValue == BotMoveSpeeds.VerySlowProne then
		s_Pose = CharacterPoseType.CharacterPoseType_Crouch
	end
	if s_Soldier.pose ~= s_Pose then
		s_Soldier:SetPose(s_Pose, true, true)
	end

	-- Yaw grows clockwise (seen from above), strafe is positive to the right.
	local s_Position = s_Soldier.worldTransform.trans
	local s_Atan = math.atan(s_Target.Position.z - s_Position.z, s_Target.Position.x - s_Position.x)
	local s_MoveYaw = (s_Atan > math.pi / 2) and (s_Atan - math.pi / 2) or (s_Atan + 3 * math.pi / 2)
	local s_Delta = s_MoveYaw - self.m_Input.authoritativeAimingYaw
	local s_Speed = Config.SpeedFactor * Config.SpeedFactorAttack
	self:_SetInput(EntryInputActionEnum.EIAThrottle, math.cos(s_Delta) * s_Speed)
	self:_SetInput(EntryInputActionEnum.EIAStrafe, math.sin(s_Delta) * s_Speed)
end

function Bot:UpdateSpeedOfMovement(p_InAttackMode)
	-- Additional movement.
	local s_Soldier = self.m_Player.soldier
	if s_Soldier == nil then
		return
	end

	if self._ActiveAction == BotActionFlags.OtherActionActive then
		return
	end

	local s_SpeedVal = 0
	local s_StopForShooting = p_InAttackMode and not self._MoveWhileShooting

	if self.m_ActiveMoveMode ~= BotMoveModes.Standstill and not s_StopForShooting then
		if self.m_ActiveSpeedValue == BotMoveSpeeds.Backwards then
			-- A step back (Bot:_UpdateBreach).
			s_SpeedVal = -1.0
		elseif self.m_ActiveSpeedValue == BotMoveSpeeds.VerySlowProne then
			s_SpeedVal = 1.0

			if s_Soldier.pose ~= CharacterPoseType.CharacterPoseType_Prone then
				s_Soldier:SetPose(CharacterPoseType.CharacterPoseType_Prone, true, true)
			end
		elseif self.m_ActiveSpeedValue == BotMoveSpeeds.SlowCrouch then
			s_SpeedVal = 1.0

			if s_Soldier.pose ~= CharacterPoseType.CharacterPoseType_Crouch then
				s_Soldier:SetPose(CharacterPoseType.CharacterPoseType_Crouch, true, true)
			end
		elseif self.m_ActiveSpeedValue == BotMoveSpeeds.Slow then
			s_SpeedVal = 0.7

			if s_Soldier.pose ~= CharacterPoseType.CharacterPoseType_Stand then
				s_Soldier:SetPose(CharacterPoseType.CharacterPoseType_Stand, true, true)
			end
		elseif self.m_ActiveSpeedValue >= BotMoveSpeeds.Normal then
			s_SpeedVal = 1.0

			if s_Soldier.pose ~= CharacterPoseType.CharacterPoseType_Stand then
				s_Soldier:SetPose(CharacterPoseType.CharacterPoseType_Stand, true, true)
			end
		end
	end

	-- Do not reduce speed if sprinting.
	if s_SpeedVal > 0 and self._ShootPlayer ~= nil and self._ShootPlayer.soldier ~= nil and
		self.m_ActiveSpeedValue <= BotMoveSpeeds.Normal then
		s_SpeedVal = s_SpeedVal * Config.SpeedFactorAttack
	end

	-- Movement speed.
	if self.m_ActiveSpeedValue ~= BotMoveSpeeds.Sprint then
		self:_SetInput(EntryInputActionEnum.EIAThrottle, s_SpeedVal * Config.SpeedFactor)
	else
		self:_SetInput(EntryInputActionEnum.EIAThrottle, 1)
		self:_SetInput(EntryInputActionEnum.EIASprint, s_SpeedVal * Config.SpeedFactor)
	end
end

function Bot:UpdateTargetMovement()
	local s_Soldier = self._TargetPoint and self.m_Player.soldier
	if s_Soldier then
		local s_SoldierPos = s_Soldier.worldTransform.trans
		local s_Distance = s_SoldierPos:Distance(self._TargetPoint.Position)

		local s_NextTargetPoint = self._NextTargetPoint
		if s_NextTargetPoint then
			local s_Skip = s_Distance < 0.2

			-- Skip the node, if it was passed: the distance grows and the bot is already beyond the node, seen in the
			-- direction of the next node. The distance alone also grows while turning or strafing far from the node.
			-- On the mesh only close to the target: the points and corners lie far apart, the next one can be beside
			-- the target (around a wall), "beyond" it is then everything on the side the bot comes from.
			if not s_Skip and s_Distance > (self._LastWayDistance + 0.001) and self._ObstacleSequenceTimer == 0
				and (self.m_Zone == nil or s_Distance < ZONE_SKIP_RANGE) then
				local s_TargetPos = self._TargetPoint.Position
				local s_NextPos = s_NextTargetPoint.Position
				local s_OnStairs = self.m_Zone ~= nil and (math.abs(s_NextPos.y - s_TargetPos.y) > ZONE_SKIP_STEEP
					or math.abs(s_TargetPos.y - s_SoldierPos.y) > ZONE_SKIP_STEEP_BELOW)
				s_Skip = (not s_OnStairs or s_Distance < ZONE_SKIP_RANGE_STEEP)
					and (s_SoldierPos.x - s_TargetPos.x) * (s_NextPos.x - s_TargetPos.x) +
					(s_SoldierPos.z - s_TargetPos.z) * (s_NextPos.z - s_TargetPos.z) > 0
			end

			if s_Skip then
				self._TargetPoint = s_NextTargetPoint
				-- Only one skip per movement-update. It sets the following node.
				self._NextTargetPoint = nil
				self._LastWayDistance = 1024 -- value to signal skip of one node
			else
				self._LastWayDistance = s_Distance
			end
		end

		local s_TargetPos = self._TargetPoint.Position
		local s_DifferenceY = s_TargetPos.z - s_SoldierPos.z
		local s_DifferenceX = s_TargetPos.x - s_SoldierPos.x
		local s_AtanDzDx = math.atan(s_DifferenceY, s_DifferenceX)
		local s_Yaw = (s_AtanDzDx > math.pi / 2) and (s_AtanDzDx - math.pi / 2) or (s_AtanDzDx + 3 * math.pi / 2)
		self._TargetYaw = s_Yaw
		self._TargetYaw = self._TargetYaw + self.m_YawOffset
	end
end

---@param p_DeltaTime number
function Bot:LookAround(p_DeltaTime)
	self.m_ActiveSpeedValue = BotMoveSpeeds.NoMovement
	self._TargetPoint = nil

	-- A new look-around phase: scan around the direction the bot was facing when it stopped.
	local s_Now = m_Utilities:GetTime()

	if s_Now - self._LookAroundLastTime > 0.5 then
		self._LookAroundBaseYaw = self._TargetYaw
		self._LookAroundYawOffset = 0.0
		self._LookAroundYawGoal = 0.0
		self._LookAroundPitchGoal = 0.0
		self._VehicleLookAroundTimer = MathUtils:GetRandom(0.3, 1.2) -- short settle before the first glance
	end

	self._LookAroundLastTime = s_Now

	self:UpdateLookAroundGlance(p_DeltaTime, 2.2, 0.15)

	local s_Yaw = self._LookAroundBaseYaw + self._LookAroundYawOffset

	if s_Yaw < 0.0 then
		s_Yaw = s_Yaw + (2 * math.pi)
	elseif s_Yaw >= (2 * math.pi) then
		s_Yaw = s_Yaw - (2 * math.pi)
	end

	self._TargetYaw = s_Yaw
	self._TargetPitch = self._LookAroundPitch
end

---Keep looking where the bot looks when the aim can't be solved (NaN or infinite).
function Bot:CheckTargetAngles()
	local s_Input = self.m_Input
	if not m_Utilities:IsFinite(s_Input.authoritativeAimingYaw) then
		s_Input.authoritativeAimingYaw = 0.0
	end
	if not m_Utilities:IsFinite(self._TargetYaw) then
		self._TargetYaw = s_Input.authoritativeAimingYaw
	end
	if not m_Utilities:IsFinite(self._TargetPitch) then
		self._TargetPitch = 0.0
	end
end

function Bot:UpdateYaw()
	-- Runs every tick for every bot: use the stored input, every access of player.input allocates.
	local s_Input = self.m_Input
	---@cast s_Input -nil
	self:CheckTargetAngles()
	local s_CurrentYaw = s_Input.authoritativeAimingYaw
	local s_TargetYaw = self._TargetYaw
	if s_TargetYaw >= 2 * math.pi or s_TargetYaw < 0.0 then
		s_TargetYaw = s_TargetYaw % (2 * math.pi)
	end
	local s_DeltaYaw = s_CurrentYaw - s_TargetYaw

	if s_DeltaYaw > math.pi then
		s_DeltaYaw = s_DeltaYaw - 2 * math.pi
	elseif s_DeltaYaw < -math.pi then
		s_DeltaYaw = s_DeltaYaw + 2 * math.pi
	end

	local s_Increment = Globals.YawPerFrame

	-- Pitch turns with the same max speed as yaw, humans don't snap vertically either.
	local s_TargetPitch = self._TargetPitch
	local s_DeltaPitch = s_TargetPitch - s_Input.authoritativeAimingPitch

	if s_DeltaPitch > s_Increment then
		s_TargetPitch = s_Input.authoritativeAimingPitch + s_Increment
	elseif s_DeltaPitch < -s_Increment then
		s_TargetPitch = s_Input.authoritativeAimingPitch - s_Increment
	end

	s_Input.authoritativeAimingPitch = s_TargetPitch

	if math.abs(s_DeltaYaw) < s_Increment then
		s_Input.authoritativeAimingYaw = s_TargetYaw
		return
	end

	if s_DeltaYaw > 0 then
		s_Increment = -s_Increment
	end

	local s_TempYaw = s_CurrentYaw + s_Increment

	if s_TempYaw >= (math.pi * 2) then
		s_TempYaw = s_TempYaw - (math.pi * 2)
	elseif s_TempYaw < 0.0 then
		s_TempYaw = s_TempYaw + (math.pi * 2)
	end

	s_Input.authoritativeAimingYaw = s_TempYaw
end

function Bot:UpdateStaticMovement()
	-- Mimicking.
	if self.m_ActiveMoveMode == BotMoveModes.Mimic and self._TargetPlayer ~= nil then
		---@type EntryInputActionEnum|integer
		for i = 0, 36 do
			self:_SetInput(i, self._TargetPlayer.input:GetLevel(i))
		end

		self._TargetYaw = self._TargetPlayer.input.authoritativeAimingYaw
		self._TargetPitch = self._TargetPlayer.input.authoritativeAimingPitch

		-- Mirroring.
	elseif self.m_ActiveMoveMode == BotMoveModes.Mirror and self._TargetPlayer ~= nil then
		---@type EntryInputActionEnum|integer
		for i = 0, 36 do
			self:_SetInput(i, self._TargetPlayer.input:GetLevel(i))
		end

		self._TargetYaw = self._TargetPlayer.input.authoritativeAimingYaw +
			(
				(self._TargetPlayer.input.authoritativeAimingYaw > math.pi) and
				-math.pi or
				math.pi
			)
		self._TargetPitch = self._TargetPlayer.input.authoritativeAimingPitch
	end
end
