---@class VehicleMovement
---@overload fun():VehicleMovement
VehicleMovement = class('VehicleMovement')

---@type Logger
local m_Logger = Logger('Bot', Debug.Server.BOT)
---@type Utilities
local m_Utilities = require('__shared/Utilities')
---@type Vehicles
local m_Vehicles = require('Vehicles')
---@type PathSwitcher
local m_PathSwitcher = require('PathSwitcher')
---@type NodeCollection
local m_NodeCollection = require('NodeCollection')
---@type DebugBridge
local m_DebugBridge = require('Debug/DebugBridge')

-- Obstacle detection of ground vehicles.
local VEHICLE_OBSTACLE_STANDSTILL_SPEED = 0.8     -- Horizontal m/s below which the vehicle counts as standing.
local VEHICLE_OBSTACLE_STANDSTILL_TIME = 1.5      -- Seconds of standstill before the obstacle-sequence starts.
local VEHICLE_OBSTACLE_RESOLVED_PROGRESS = 3.0    -- Meters closer to the target than at the start of the sequence.

-- Driving the vehicle-network of a zone (NavZones, BotZoneMovement).
local VEHICLE_ZONE_REACH = 4.0         -- Horizontal metres to a position that count as reached.
local VEHICLE_ZONE_REACH_HEIGHT = 3.0
local VEHICLE_ZONE_MIN_PROGRESS = 0.5  -- Metres closer to the target that count as progress.
local VEHICLE_ZONE_STUCK_TIME = 3.0    -- Seconds without progress before the vehicle reverses.
local VEHICLE_ZONE_REVERSE_TIME = 2.0
local VEHICLE_ZONE_REVERSES = 3        -- Reverses before the connection is given up.

-- Other ground vehicles in the way (UpdateTraffic). XP3_Alborz tank superiority: all tanks of a team on one path from
-- the base and over the same points at the flag, nothing looked at other vehicles: 880 seconds of teammates touching
-- each other in a 10-minute round, the obstacle-sequence then gave full throttle into the one ahead.
local TRAFFIC_REFRESH = 0.2        -- Seconds between two snapshots of the vehicles.
local TRAFFIC_LANE = 4.0           -- Metres beside the line ahead (middle to middle; a tank is about 3.6 m wide).
local TRAFFIC_LOOK = 9.0           -- Metres ahead (middle to middle) a vehicle is in the way...
local TRAFFIC_LOOK_PER_SPEED = 1.2 -- ...plus this many per m/s of the own speed...
local TRAFFIC_LOOK_MAX = 22.0      -- ...at most.
local TRAFFIC_HEIGHT = 4.0         -- Metres up or down: on another level (a bridge), not in the way.
local TRAFFIC_STOP = 8.5           -- Behind a vehicle that drives the same way: closer than this the driver stops...
local TRAFFIC_SLOW = 14.0          -- ...closer than this it drives slowly.
local TRAFFIC_MOVING = 2.0         -- Metres per second: a vehicle this fast drives.
local TRAFFIC_SAME_WAY = 1.0       -- Its speed along the own direction: it drives the same way.
local TRAFFIC_WAIT = 4.0           -- Seconds the driver lets one of higher priority cross,...
local TRAFFIC_WAIT_STANDING = 2.0  -- ...waits behind a standing one of higher priority (a queue), then it drives round
local TRAFFIC_DETOUR_SIDE = 7.0    -- it: to this many metres beside its middle...
local TRAFFIC_DETOUR_AHEAD = 2.0   -- ...and this many beyond it...
local TRAFFIC_DETOUR_TIME = 4.0    -- ...for at most this many seconds (or until it passed it).
local TRAFFIC_DETOUR_REACH = 3.0
local TRAFFIC_DETOUR_FREE = 6.0    -- No other vehicle this close to the detour point, else the other side, else none.
local TRAFFIC_OWN_SLOW = 3.0       -- Metres per second: slower, the driver only follows (see UpdateTraffic).

---@class TrafficVehicle
---@field Id integer
---@field X number
---@field Y number
---@field Z number
---@field VelocityX number
---@field VelocityZ number
---@field Speed number
---@field Driven boolean
---@field Bike boolean

---@type TrafficVehicle[]
local m_Traffic = {}
local m_TrafficTime = -math.huge
-- instanceId -> whether the vehicle drives on the ground (not air, not stationary): the name lookup only once.
---@type table<integer, boolean>
local m_TrafficGround = {}
local m_TrafficGroundCount = 0
-- instanceId -> a bike, light enough to be pushed out of the way.
---@type table<integer, boolean>
local m_TrafficBike = {}

-- A point closer than this counts as reached also if the way to the next one cuts the corner (_CutsCorner).
local VEHICLE_CUT_FREE = 3.0
-- The points of the path may be this far beside the straight way to the next one.
local VEHICLE_CUT_MAX = 1.0
-- Cosine between the heading and the direction to the point, below it doesn't count.
local VEHICLE_CUT_HEADING = 0.5
-- A point beside or behind the vehicle, farther away than this: only reached once the vehicle is past it. The points of a
-- bend round an obstacle were all reached at once, the driver steered straight at the obstacle (XP1_004, flag C).
local VEHICLE_CUT_SIDE = 4.0
-- Points checked back towards the vehicle.
local VEHICLE_CUT_POINTS = 8
-- Slower before a bend (_BendSpeed): m/s2 to the side in it and of the braking before it, never below BEND_MIN_SPEED m/s.
-- Looked ahead over BEND_POINTS points at least BEND_SPACING m apart.
local BEND_SIDE = 6.0
local BEND_BRAKING = 5.0
local BEND_MIN_SPEED = 4.0
local BEND_POINTS = 8
local BEND_SPACING = 5.0
-- Turn (radians) from the heading to the first point that counts.
local BEND_HEADING = 0.35

-- A tracked vehicle this far (radians) off its direction stops and turns on the spot until only PIVOT_END are left: at half
-- throttle it took 20 m to turn round, off the road and down the slope (XP3_Alborz). If it doesn't turn by PIVOT_STEP
-- within PIVOT_TIME seconds, something is in the way: on with the throttle for PIVOT_PAUSE seconds.
local PIVOT_START = 1.0
local PIVOT_END = 0.4
local PIVOT_STEP = 0.1
local PIVOT_TIME = 1.5
local PIVOT_PAUSE = 6.0
-- Not on steep ground (the up-vector of the vehicle, 20 degrees), it slides down sideways there.
local PIVOT_LEVEL = 0.94

function VehicleMovement:__init()
	-- Nothing to do.
end

---All vehicles on the ground (also empty ones), at most TRAFFIC_REFRESH seconds old.
---@return TrafficVehicle[]
function VehicleMovement:_GetTraffic()
	local s_Now = SharedUtils:GetTime()
	if s_Now - m_TrafficTime < TRAFFIC_REFRESH then
		return m_Traffic
	end
	m_TrafficTime = s_Now
	if m_TrafficGroundCount > 1000 then
		m_TrafficGround = {}
		m_TrafficBike = {}
		m_TrafficGroundCount = 0
	end
	local s_List = {}
	local s_Iterator = EntityManager:GetIterator('ServerVehicleEntity')
	local s_Entity = s_Iterator:Next()
	while s_Entity ~= nil do
		local s_Vehicle = ControllableEntity(s_Entity)
		local s_Id = s_Vehicle.instanceId
		local s_Ground = m_TrafficGround[s_Id]
		if s_Ground == nil then
			local s_Data = m_Vehicles:GetVehicleByEntity(s_Vehicle)
			s_Ground = s_Data ~= nil and not m_Vehicles:IsAirVehicle(s_Data)
				and not m_Vehicles:IsVehicleType(s_Data, VehicleTypes.StationaryAA)
				and not m_Vehicles:IsVehicleType(s_Data, VehicleTypes.StationaryLauncher)
				and not m_Vehicles:IsVehicleType(s_Data, VehicleTypes.MavBot)
				and not m_Vehicles:IsVehicleType(s_Data, VehicleTypes.Gadgets)
			m_TrafficGround[s_Id] = s_Ground
			m_TrafficBike[s_Id] = s_Ground and s_Data.Bike == true
			m_TrafficGroundCount = m_TrafficGroundCount + 1
		end
		if s_Ground then
			local s_Position = s_Vehicle.transform.trans
			local s_Velocity = PhysicsEntity(s_Vehicle).velocity
			s_List[#s_List + 1] = {
				Id = s_Id,
				X = s_Position.x,
				Y = s_Position.y,
				Z = s_Position.z,
				VelocityX = s_Velocity.x,
				VelocityZ = s_Velocity.z,
				Speed = math.sqrt(s_Velocity.x * s_Velocity.x + s_Velocity.z * s_Velocity.z),
				Driven = s_Vehicle:GetPlayerInEntry(0) ~= nil,
				Bike = m_TrafficBike[s_Id] == true,
			}
		end
		s_Entity = s_Iterator:Next()
	end
	m_Traffic = s_List
	return s_List
end

---Other ground vehicles in the way of the driver: behind one that drives the same way it follows (slower, stops close
---behind it), an oncoming one it passes on the side away from it (the other driver sees it on the same side and goes
---the other way). One that crosses or stands: only a driver of lower priority (higher instance id) waits for it (a
---queue moves on), then or else it drives round it where there is room. An empty one: round it at once. A driver that
---is slow itself only follows.
---Called after the movement decided speed and target.
---@param p_DeltaTime number
---@param p_Bot Bot
function VehicleMovement:UpdateTraffic(p_DeltaTime, p_Bot)
	p_Bot._TrafficBraking = false
	-- What it does about other vehicles (debug-bridge: "traffic" of the bot).
	p_Bot._TrafficState = nil
	local s_Vehicle = p_Bot.m_Player.controlledControllable
	if s_Vehicle == nil or not m_Vehicles:IsLandVehicle(p_Bot.m_ActiveVehicle) then
		p_Bot._TrafficDetour = nil
		return
	end
	local s_Speed = p_Bot.m_ActiveSpeedValue
	local s_Detour = p_Bot._TrafficDetour
	if s_Speed == BotMoveSpeeds.NoMovement then
		-- Stands anyway (waits at a point of a zone, for passengers).
		p_Bot._TrafficDetour = nil
		p_Bot._TrafficWait = 0.0
		return
	end
	if s_Speed == BotMoveSpeeds.Backwards or p_Bot._ObstacleSequenceTimer ~= 0 then
		p_Bot._TrafficWait = 0.0
		return
	end

	local s_Transform = s_Vehicle.transform
	local s_Position = s_Transform.trans
	local s_Forward = s_Transform.forward
	local s_ForwardLength = math.sqrt(s_Forward.x * s_Forward.x + s_Forward.z * s_Forward.z)
	if s_ForwardLength < 0.1 then
		return
	end
	local s_ForwardX = s_Forward.x / s_ForwardLength
	local s_ForwardZ = s_Forward.z / s_ForwardLength
	local s_Own = PhysicsEntity(s_Vehicle).velocity
	local s_OwnSpeed = math.sqrt(s_Own.x * s_Own.x + s_Own.z * s_Own.z)
	local s_Look = math.min(TRAFFIC_LOOK + TRAFFIC_LOOK_PER_SPEED * s_OwnSpeed, TRAFFIC_LOOK_MAX)
	local s_Id = s_Vehicle.instanceId

	-- The closest one in the lane ahead.
	local s_Other = nil
	local s_OtherAlong = 0.0
	local s_OtherSide = 0.0
	-- The one it drives round: how far ahead it still is.
	local s_DetourAlong = nil
	local s_Traffic = self:_GetTraffic()
	local s_OnBike = p_Bot.m_ActiveVehicle.Bike == true
	for l_Index = 1, #s_Traffic do
		local l_Other = s_Traffic[l_Index]
		-- An empty bike: everything bigger pushes it aside. Tanks steered round one at a flag until the crew got out (XP5_002).
		if l_Other.Id ~= s_Id and (l_Other.Driven or not l_Other.Bike or s_OnBike) and math.abs(l_Other.Y - s_Position.y) < TRAFFIC_HEIGHT then
			local s_DeltaX = l_Other.X - s_Position.x
			local s_DeltaZ = l_Other.Z - s_Position.z
			local s_Along = s_DeltaX * s_ForwardX + s_DeltaZ * s_ForwardZ
			if s_Detour ~= nil and l_Other.Id == s_Detour.Other then
				s_DetourAlong = s_Along
			end
			if s_Along > 0.0 and s_Along < s_Look and (s_Other == nil or s_Along < s_OtherAlong) then
				-- Perpendicular to the forward direction, the same for every driver.
				local s_Side = s_DeltaX * s_ForwardZ - s_DeltaZ * s_ForwardX
				if math.abs(s_Side) < TRAFFIC_LANE then
					s_Other = l_Other
					s_OtherAlong = s_Along
					s_OtherSide = s_Side
				end
			end
		end
	end

	-- Driving round one: until it is passed (beside or behind the vehicle, or gone), the detour point reached or the
	-- time is up. Not as soon as it is out of the lane: turned towards the detour point, it is out of the lane at once.
	if s_Detour ~= nil then
		local s_DeltaX = s_Detour.Position.x - s_Position.x
		local s_DeltaZ = s_Detour.Position.z - s_Position.z
		if SharedUtils:GetTime() > s_Detour.Until or s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ < TRAFFIC_DETOUR_REACH ^ 2
			or s_DetourAlong == nil or s_DetourAlong < 0.0 then
			p_Bot._TrafficDetour = nil
		else
			p_Bot._TrafficState = 'detour'
			if p_Bot.m_ActiveSpeedValue > BotMoveSpeeds.Normal then
				p_Bot.m_ActiveSpeedValue = BotMoveSpeeds.Normal
			end
			return
		end
	end

	if s_Other == nil then
		p_Bot._TrafficWait = 0.0
		return
	end

	local s_OtherAlongSpeed = s_Other.VelocityX * s_ForwardX + s_Other.VelocityZ * s_ForwardZ
	local s_Moving = s_Other.Speed >= TRAFFIC_MOVING
	if s_Moving and s_OtherAlongSpeed > TRAFFIC_SAME_WAY then
		-- Drives the same way: follow it.
		p_Bot._TrafficState = 'follow'
		p_Bot._TrafficWait = 0.0
		if s_OtherAlong < TRAFFIC_STOP then
			self:_TrafficBrake(p_Bot)
		elseif s_OtherAlong < TRAFFIC_SLOW and p_Bot.m_ActiveSpeedValue > BotMoveSpeeds.SlowCrouch then
			p_Bot.m_ActiveSpeedValue = BotMoveSpeeds.SlowCrouch
		elseif p_Bot.m_ActiveSpeedValue > BotMoveSpeeds.Normal then
			p_Bot.m_ActiveSpeedValue = BotMoveSpeeds.Normal
		end
		return
	end
	if s_OwnSpeed < TRAFFIC_OWN_SLOW and p_Bot._TrafficWait == 0.0 then
		-- Slow itself, not waiting for one yet: drives on as without others. A crowd at the exit of a base (all tanks of
		-- the team at once, after the wait for passengers) pushes through; waiting and steering round each other there
		-- left them standing until the crews got out (XP3_Alborz: the tanks of US in their base for minutes).
		return
	end
	if s_Moving and s_OtherAlongSpeed < -TRAFFIC_SAME_WAY then
		-- Oncoming: pass it.
		self:_TrafficStartDetour(p_Bot, s_Other, s_OtherSide, s_ForwardX, s_ForwardZ)
		return
	end
	-- Crossing or standing: only the one of higher priority (the lower instance id) waits for the other, else both
	-- waited for each other (XP3_Alborz: ten tanks spawned around the same exit of the base, stuck in a knot until the
	-- crews got out).
	local s_Yields = s_Other.Driven and s_Other.Id < s_Id
	if s_Moving then
		-- Crosses the way: let it pass.
		if s_Yields and p_Bot._TrafficWait < TRAFFIC_WAIT then
			p_Bot._TrafficState = 'yield'
			self:_TrafficBrake(p_Bot)
			p_Bot._TrafficWait = p_Bot._TrafficWait + p_DeltaTime
		elseif s_Yields or s_OtherAlong < TRAFFIC_STOP then
			-- Waited long enough, or it doesn't wait (it has to yield) and is close already.
			self:_TrafficStartDetour(p_Bot, s_Other, s_OtherSide, s_ForwardX, s_ForwardZ)
		end
		return
	end
	-- Stands: one with a driver of higher priority may drive on (a queue), a moment; else round it where there is room,
	-- else on as without others (the obstacle-sequence pushes).
	if s_Yields and p_Bot._TrafficWait < TRAFFIC_WAIT_STANDING then
		p_Bot._TrafficState = 'wait'
		p_Bot._TrafficWait = p_Bot._TrafficWait + p_DeltaTime
		if s_OtherAlong < TRAFFIC_STOP + 2.0 then
			self:_TrafficBrake(p_Bot)
		elseif p_Bot.m_ActiveSpeedValue > BotMoveSpeeds.SlowCrouch then
			p_Bot.m_ActiveSpeedValue = BotMoveSpeeds.SlowCrouch
		end
		return
	end
	self:_TrafficStartDetour(p_Bot, s_Other, s_OtherSide, s_ForwardX, s_ForwardZ)
end

---@param p_Bot Bot
function VehicleMovement:_TrafficBrake(p_Bot)
	p_Bot.m_ActiveSpeedValue = BotMoveSpeeds.NoMovement
	p_Bot._TrafficBraking = true
	-- Waiting for another vehicle is no obstacle (the obstacle-sequence gives full throttle into it).
	p_Bot._LowSpeedTimer = 0.0
end

---Round the other vehicle: to the side away from its middle (straight ahead: the same side for every driver, an
---oncoming driver sees this one on the same side and goes the other way).
---@param p_Bot Bot
---@param p_Other TrafficVehicle
---@param p_Side number its distance beside the line ahead
---@param p_ForwardX number
---@param p_ForwardZ number
---@return boolean true if it drives round it, false if both sides are taken by other vehicles (a knot: it drives on
---as without other vehicles, the obstacle-sequence pushes through)
function VehicleMovement:_TrafficStartDetour(p_Bot, p_Other, p_Side, p_ForwardX, p_ForwardZ)
	local s_Sign = p_Side > 0.0 and -1.0 or 1.0
	-- (p_ForwardZ, -p_ForwardX) is the direction p_Side is measured along.
	local s_X, s_Z = nil, nil
	for _ = 1, 2 do
		local s_TryX = p_Other.X + s_Sign * p_ForwardZ * TRAFFIC_DETOUR_SIDE + p_ForwardX * TRAFFIC_DETOUR_AHEAD
		local s_TryZ = p_Other.Z - s_Sign * p_ForwardX * TRAFFIC_DETOUR_SIDE + p_ForwardZ * TRAFFIC_DETOUR_AHEAD
		if self:_TrafficFree(s_TryX, p_Other.Y, s_TryZ, p_Bot.m_Player.controlledControllable.instanceId, p_Other.Id) then
			s_X, s_Z = s_TryX, s_TryZ
			break
		end
		s_Sign = -s_Sign
	end
	if s_X == nil or s_Z == nil then
		p_Bot._TrafficState = 'push'
		return false
	end
	local s_Now = SharedUtils:GetTime()
	p_Bot._TrafficDetour = { Position = Vec3(s_X, p_Other.Y, s_Z), Other = p_Other.Id, Until = s_Now + TRAFFIC_DETOUR_TIME }
	p_Bot._TrafficWait = 0.0
	p_Bot._TrafficState = 'detour'
	if p_Bot.m_ActiveSpeedValue > BotMoveSpeeds.Normal then
		p_Bot.m_ActiveSpeedValue = BotMoveSpeeds.Normal
	end
	if m_DebugBridge.m_Enabled then
		m_DebugBridge:Event('vehicle_detour', { bot = p_Bot.m_Player.name, other = p_Other.Id,
			pos = { s_X, p_Other.Y, s_Z } })
	end
	return true
end

---Whether no other ground vehicle (but the two given) stands at this position.
---@param p_X number
---@param p_Y number
---@param p_Z number
---@param p_Own integer
---@param p_Other integer
---@return boolean
function VehicleMovement:_TrafficFree(p_X, p_Y, p_Z, p_Own, p_Other)
	for _, l_Vehicle in ipairs(m_Traffic) do
		if l_Vehicle.Id ~= p_Own and l_Vehicle.Id ~= p_Other and math.abs(l_Vehicle.Y - p_Y) < TRAFFIC_HEIGHT
			and (l_Vehicle.X - p_X) ^ 2 + (l_Vehicle.Z - p_Z) ^ 2 < TRAFFIC_DETOUR_FREE ^ 2 then
			return false
		end
	end
	return true
end

-- A point the vehicle drives away from counts as passed only this close (horizontal metres) and at this speed (m/s).
local VEHICLE_PASSED_RANGE = 12.0
local VEHICLE_PASSED_SPEED = 1.0
-- A standing vehicle that rolls faster than this (m/s) is held: throttle or brake, the more the faster it rolls.
local VEHICLE_HOLD_SPEED = 0.15
local VEHICLE_HOLD_MIN = 0.2
local VEHICLE_HOLD_FACTOR = 0.5

---@param p_Vehicle ControllableEntity
---@return number metres per second, horizontal
function VehicleMovement:_HorizontalSpeed(p_Vehicle)
	local s_Velocity = PhysicsEntity(p_Vehicle).velocity
	return math.sqrt(s_Velocity.x * s_Velocity.x + s_Velocity.z * s_Velocity.z)
end

---Keeps a vehicle that shall stand where it is. The brake is the reverse gear as well and nothing holds a vehicle on a
---slope: with the brake for a moment and nothing then, the tanks backed off every time they stopped, and rolled down the hill
---of the flag while they waited or shot (XP3_Valley tank superiority, up to 6 m/s).
---@param p_Bot Bot
---@return boolean true if it is on the brake
function VehicleMovement:_HoldVehicle(p_Bot)
	local s_Vehicle = p_Bot.m_Player.controlledControllable
	if s_Vehicle == nil then
		return false
	end
	local s_Velocity = PhysicsEntity(s_Vehicle).velocity
	local s_Forward = s_Vehicle.transform.forward
	local s_Speed = s_Velocity.x * s_Forward.x + s_Velocity.y * s_Forward.y + s_Velocity.z * s_Forward.z
	if math.abs(s_Speed) > VEHICLE_HOLD_SPEED then
		p_Bot:_SetInput(s_Speed > 0.0 and EntryInputActionEnum.EIABrake or EntryInputActionEnum.EIAThrottle,
			math.min(1.0, VEHICLE_HOLD_MIN + math.abs(s_Speed) * VEHICLE_HOLD_FACTOR))
		return s_Speed > 0.0
	end
	return false
end

---Whether the driver stops to turn on the spot, and holds the vehicle meanwhile.
---@param p_Bot Bot
---@return boolean
function VehicleMovement:_TurnsOnTheSpot(p_Bot)
	local s_Pivot = p_Bot._Pivot
	local s_Off = p_Bot._DrivingTurn
	if p_Bot.m_ActiveVehicle == nil or not p_Bot.m_ActiveVehicle.Tracked or p_Bot._ObstacleSequenceTimer ~= 0
		or s_Off < (s_Pivot ~= nil and s_Pivot.Until == nil and PIVOT_END or PIVOT_START)
		or p_Bot.m_Player.controlledControllable.transform.up.y < PIVOT_LEVEL then
		if s_Pivot ~= nil and s_Pivot.Until == nil then
			p_Bot._Pivot = nil
		end
		return false
	end
	local s_Now = SharedUtils:GetTime()
	if s_Pivot ~= nil and s_Pivot.Until ~= nil then
		if s_Now < s_Pivot.Until then
			return false
		end
		s_Pivot = nil
	end
	if s_Pivot == nil then
		s_Pivot = { Off = s_Off, Time = s_Now, Until = nil }
		p_Bot._Pivot = s_Pivot
	elseif math.abs(s_Pivot.Off - s_Off) > PIVOT_STEP then
		s_Pivot.Off, s_Pivot.Time = s_Off, s_Now
	elseif s_Now - s_Pivot.Time > PIVOT_TIME then
		s_Pivot.Until = s_Now + PIVOT_PAUSE
		return false
	end
	-- Not stuck meanwhile.
	p_Bot._LowSpeedTimer = 0.0
	if p_Bot.m_Zone ~= nil and p_Bot.m_Zone.Vehicle then
		p_Bot.m_Zone.Stuck = 0.0
	end
	p_Bot._PivotBraking = self:_HoldVehicle(p_Bot)
	return true
end

---Detects a standing ground vehicle. A short standstill (starting, turning on the spot) is no obstacle.
---@param p_Bot Bot
---@param p_Vehicle ControllableEntity
---@param p_Distance number distance to the target point
---@param p_DeltaTime number
---@return boolean true if the obstacle-sequence has to start
function VehicleMovement:_DetectObstacle(p_Bot, p_Vehicle, p_Distance, p_DeltaTime)
	local s_Velocity = PhysicsEntity(p_Vehicle).velocity
	local s_Speed = math.sqrt(s_Velocity.x * s_Velocity.x + s_Velocity.z * s_Velocity.z)

	if s_Speed < VEHICLE_OBSTACLE_STANDSTILL_SPEED then
		p_Bot._LowSpeedTimer = p_Bot._LowSpeedTimer + p_DeltaTime
	else
		p_Bot._LowSpeedTimer = 0.0
	end

	if p_Bot._LowSpeedTimer >= VEHICLE_OBSTACLE_STANDSTILL_TIME then
		p_Bot._LowSpeedTimer = 0.0
		p_Bot._ObstacleStartDistance = p_Distance
		return true
	end

	return false
end

-- Attempts to get past an obstacle on the road (forwards, back) before the driver goes on over the mesh.
local VEHICLE_OFF_ROAD_TRIES = 2
-- Metres a vehicle has to be driven before an "exit" on its path counts.
local VEHICLE_EXIT_MIN_DRIVE = 50.0

-- A target point closer than this (horizontally) gives no direction to steer to.
local VEHICLE_STEER_MIN_DISTANCE = 1.5

-- The driver waits for passengers on their way to the vehicle (GameDirector:PassengersComing) at most this many seconds
-- in all, checking again every VEHICLE_WAIT_STEP.
local VEHICLE_WAIT_MAX = 25.0
local VEHICLE_WAIT_STEP = 1.0

---The driver of a helicopter about to take off: a while longer if a real player runs for it (GameDirector:PlayerComing).
---@param p_Bot Bot
function VehicleMovement:WaitForPlayer(p_Bot)
	if p_Bot._VehicleWaitTimer <= 0.0 and p_Bot._VehicleWaited < VEHICLE_WAIT_MAX
		and g_GameDirector:PlayerComing(p_Bot.m_Player.controlledControllable, p_Bot.m_Player.teamId, true) then
		p_Bot._VehicleWaitTimer = VEHICLE_WAIT_STEP
	end
end

---Whether the vehicle is past the point, on its way to the next one. After a turn onto another road it drove too far it
---gets away from all of its points: it went through them one by one and then straight at the fourth, over whatever stood
---there (XP5_003).
---@param p_Position Vec3
---@param p_Point Waypoint
---@param p_Next Waypoint|nil
---@return boolean
local function _IsPast(p_Position, p_Point, p_Next)
	if p_Next == nil then
		return true
	end
	local s_From, s_To = p_Point.Position, p_Next.Position
	return (p_Position.x - s_From.x) * (s_To.x - s_From.x) + (p_Position.z - s_From.z) * (s_To.z - s_From.z) > 0.0
end

---@param p_DeltaTime number
---@param p_Bot Bot
function VehicleMovement:UpdateNormalMovementVehicle(p_DeltaTime, p_Bot)
	p_Bot._BendLimit = nil
	if p_Bot._VehicleWaitTimer > 0.0 then
		p_Bot._VehicleWaitTimer = p_Bot._VehicleWaitTimer - p_DeltaTime
		p_Bot._VehicleWaited = p_Bot._VehicleWaited + p_DeltaTime
		-- Teammates on their way to get in (passengers sent to the vehicle): a while longer.
		if p_Bot._VehicleWaitTimer <= 0.0 and p_Bot._VehicleWaited < VEHICLE_WAIT_MAX
			and g_GameDirector:PassengersComing(p_Bot.m_Player.controlledControllable, p_Bot.m_Player.teamId) then
			p_Bot._VehicleWaitTimer = VEHICLE_WAIT_STEP
		end
		if p_Bot._VehicleWaitTimer <= 0.0 then
			p_Bot._VehicleWaited = 0.0
			g_GameDirector:_SetVehicleObjectiveState(p_Bot.m_Player.controlledControllable.transform.trans:Clone(), false)
		else
			return
		end
	end

	if p_Bot._VehicleTakeoffTimer > 0.0 then
		p_Bot._VehicleTakeoffTimer = p_Bot._VehicleTakeoffTimer - p_DeltaTime
	end

	if p_Bot._RemoteWalk ~= nil then
		self:_UpdateRemoteDrive(p_Bot)
		return
	end

	-- In the zone of the objective the vehicle drives the vehicle-network of the zone.
	if p_Bot.m_Zone ~= nil and p_Bot.m_Zone.Vehicle and self:_UpdateZoneMovementVehicle(p_DeltaTime, p_Bot) then
		return
	end


	-- Move along points.
	if m_NodeCollection:Get(1, p_Bot._PathIndex) ~= nil then -- Check for valid point.
		-- Get next point.
		-- Apply the turnaround at the end of reversing paths, otherwise the vehicle circles around the last node.
		local s_ActivePointIndex, s_InvertPathDirection = p_Bot:_GetWayIndex(0)
		p_Bot._CurrentWayPoint = s_ActivePointIndex
		p_Bot._InvertPathDirection = s_InvertPathDirection

		local s_Point = nil
		local s_NextPoint = nil
		local s_PointIncrement = 1

		s_Point = m_NodeCollection:Get(s_ActivePointIndex, p_Bot._PathIndex)

		if not p_Bot._InvertPathDirection then
			s_NextPoint = m_NodeCollection:Get(p_Bot:_GetWayIndex(1), p_Bot._PathIndex)
		else
			s_NextPoint = m_NodeCollection:Get(p_Bot:_GetWayIndex(-1), p_Bot._PathIndex)
		end

		if s_Point == nil then
			return
		end

		-- Where the bot started driving: a vehicle that spawns at the end of a path with an "exit" there (XP5_003: dirt
		-- bikes at A) is left at once, by one bot after the other.
		local s_VehicleEntity = p_Bot.m_Player.controlledControllable
		local s_Here = s_VehicleEntity ~= nil and s_VehicleEntity.transform.trans or nil
		if p_Bot._VehicleStart == nil and s_Here ~= nil then
			p_Bot._VehicleStart = s_Here:Clone()
		end
		local s_Driven = s_Here ~= nil and p_Bot._VehicleStart ~= nil and s_Here:Distance(p_Bot._VehicleStart) >= VEHICLE_EXIT_MIN_DRIVE

		-- Execute Action if needed.
		if p_Bot._ActiveAction == BotActionFlags.OtherActionActive then
			if s_Point.Data ~= nil and s_Point.Data.Action ~= nil then
				if s_Point.Data.Action.type == 'exit' and not s_Driven then
					-- Not driven anywhere yet: drive on, past the point (at the end of the path it turns round). Else the next
					-- point at the end of a path was this one again, the action came again and again: XP5_003, dirt bikes
					-- taken at A circled the end of their path there until they counted as stuck.
					p_Bot:_ResetActionFlag(BotActionFlags.OtherActionActive)
					p_Bot._CurrentWayPoint = s_ActivePointIndex + (p_Bot._InvertPathDirection and -1 or 1)
					p_Bot._LastWayDistance = 1000.0
					return
				elseif s_Point.Data.Action.type == 'exit' then
					p_Bot:_ResetActionFlag(BotActionFlags.OtherActionActive)
					local s_OnlyPassengers = false
					if s_Point.Data.Action.onlyPassengers ~= nil and s_Point.Data.Action.onlyPassengers == true then
						s_OnlyPassengers = true
					end

					-- Let all other bots exit the vehicle.
					if s_VehicleEntity ~= nil then
						for i = 1, (s_VehicleEntity.entryCount - 1) do
							local s_Player = s_VehicleEntity:GetPlayerInEntry(i)
							local s_IsPassenger = m_Vehicles:IsPassengerSeat(p_Bot.m_ActiveVehicle, i)
							local s_ShouldExit = not s_OnlyPassengers or s_IsPassenger

							if s_ShouldExit and s_Player ~= nil then
								Events:Dispatch('Bot:ExitVehicle', s_Player.id)
							end
						end
					end
					-- Exit Vehicle.
					if not s_OnlyPassengers then
						p_Bot:ExitVehicle()
					end
				elseif p_Bot._ActionTimer <= s_Point.Data.Action.time then
					for l_Index = 1, #s_Point.Data.Action.inputs do
						local l_Input = s_Point.Data.Action.inputs[l_Index]
						p_Bot:_SetInput(l_Input, 1)
					end
				end
			else
				p_Bot:_ResetActionFlag(BotActionFlags.OtherActionActive)
			end

			p_Bot._ActionTimer = p_Bot._ActionTimer - p_DeltaTime

			if p_Bot._ActionTimer <= 0.0 then
				p_Bot:_ResetActionFlag(BotActionFlags.OtherActionActive)
			end

			if p_Bot._ActiveAction == BotActionFlags.OtherActionActive then
				return -- DON'T EXECUTE ANYTHING ELSE.
			else
				if s_NextPoint then
					s_Point = s_NextPoint
				end
			end
		end

		if s_Point.SpeedMode ~= BotMoveSpeeds.NoMovement then -- Movement.
			p_Bot._WayWaitTimer = 0.0
			p_Bot.m_ActiveSpeedValue = s_Point.SpeedMode -- Speed.

			-- To-do: use vehicle transform also for trace?
			local s_Vehicle = p_Bot.m_Player.controlledControllable
			local s_VehiclePos = s_Vehicle.transform.trans
			local s_DifferenceY = s_Point.Position.z - s_VehiclePos.z
			local s_DifferenceX = s_Point.Position.x - s_VehiclePos.x
			local s_DistanceFromTarget = math.sqrt(s_DifferenceX ^ 2 + s_DifferenceY ^ 2)
			local s_HeightDistance = math.abs(s_Point.Position.y - s_VehiclePos.y)
			local s_StuckSkip = false

			-- Detect obstacle and move over or around.
			local s_CurrentWayPointDistance = s_VehiclePos:Distance(s_Point.Position)

			-- Driving away from the point: passed it (a curve cut short). Only close to it and while the vehicle drives: a
			-- standing one (waiting behind another, turning on the spot) jitters a few centimetres, it skipped a point at
			-- every update and steered at a point 100 m on across the terrain (XP3_Alborz: tanks in the base on point 60 to
			-- 100 of their path).
			if s_CurrentWayPointDistance > p_Bot._LastWayDistance + 0.02 and p_Bot._ObstacleSequenceTimer == 0
				and s_CurrentWayPointDistance < VEHICLE_PASSED_RANGE and not p_Bot._TrafficBraking
				and p_Bot._TrafficDetour == nil and self:_HorizontalSpeed(s_Vehicle) > VEHICLE_PASSED_SPEED
				and (m_Vehicles:IsAirVehicle(p_Bot.m_ActiveVehicle) or _IsPast(s_VehiclePos, s_Point, s_NextPoint)) then
				-- Skip one point.
				s_DistanceFromTarget = 0
				s_HeightDistance = 0
			end

			p_Bot._TargetPoint = s_Point
			p_Bot._NextTargetPoint = s_NextPoint
			if not m_Vehicles:IsAirVehicle(p_Bot.m_ActiveVehicle) then
				p_Bot._BendLimit = self:_BendSpeed(s_Vehicle.transform, self:_RouteAhead(p_Bot, s_Point), 1, 1)
			end

			if m_Vehicles:IsAirVehicle(p_Bot.m_ActiveVehicle) then
				if math.abs(s_CurrentWayPointDistance - p_Bot._LastWayDistance) < 0.02 or p_Bot._ObstacleSequenceTimer ~= 0 then
					p_Bot._ObstacleRetryCounter = 0
					p_Bot._ObstacleSequenceTimer = 0
					s_DistanceFromTarget = 0
					s_HeightDistance = 0

					s_PointIncrement = 1
				end
			elseif p_Bot._ObstacleSequenceTimer ~= 0 or self:_DetectObstacle(p_Bot, s_Vehicle, s_CurrentWayPointDistance, p_DeltaTime) then
				if p_Bot._ObstacleRetryCounter % 2 == 0 and
					s_CurrentWayPointDistance < p_Bot._ObstacleStartDistance - VEHICLE_OBSTACLE_RESOLVED_PROGRESS then
					-- Got along again (checked while driving forward, reversing increases the distance).
					-- The retry-counter is kept, so a vehicle that gets stuck at the same spot again still escalates.
					p_Bot._ObstacleSequenceTimer = 0
					p_Bot._LowSpeedTimer = 0.0
				else
					-- Try to get around obstacle.
					if p_Bot._ObstacleRetryCounter % 2 == 0 then
						if p_Bot._ObstacleSequenceTimer < 4.0 then
							p_Bot.m_ActiveSpeedValue = BotMoveSpeeds.Sprint -- Full throttle.
						end
					else
						if p_Bot._ObstacleSequenceTimer < 2.0 then
							p_Bot.m_ActiveSpeedValue = BotMoveSpeeds.Backwards
						end
					end

					if (p_Bot.m_ActiveSpeedValue == BotMoveSpeeds.Backwards and p_Bot._ObstacleSequenceTimer > 3.0) or
						(p_Bot.m_ActiveSpeedValue ~= BotMoveSpeeds.Backwards and p_Bot._ObstacleSequenceTimer > 5.0) then
						p_Bot._ObstacleSequenceTimer = 0
						p_Bot._ObstacleRetryCounter = p_Bot._ObstacleRetryCounter + 1
						-- Forwards and back didn't help: slid off the road mostly, down a bank, and straight to the waypoint
						-- there is no way up. Over the mesh from here, if there is one.
						if p_Bot._ObstacleRetryCounter == VEHICLE_OFF_ROAD_TRIES and p_Bot:_StartFreeDrive(s_VehiclePos, true) then
							p_Bot._ObstacleRetryCounter = 0
							p_Bot._LowSpeedTimer = 0.0
							return
						end
					end

					p_Bot._ObstacleSequenceTimer = p_Bot._ObstacleSequenceTimer + p_DeltaTime
					p_Bot._StuckTimer = p_Bot._StuckTimer + p_DeltaTime

					if p_Bot._StuckTimer > Registry.BOT.VEHICLE_STUCK_EXIT_TIME then
						-- Nothing helped (flipped, stuck in terrain, ...): everybody continues on foot, and the vehicle is
						-- left alone for a while (else the next bot got in at once).
						m_Logger:Write(p_Bot.m_Player.name .. ' got stuck in vehicle. Exit')
						g_GameDirector:VehicleStuck(p_Bot, 'obstacle')
						return
					end

					if p_Bot._ObstacleRetryCounter >= 4 then -- Try next waypoint.
						p_Bot._ObstacleRetryCounter = 0
						s_StuckSkip = true

						s_DistanceFromTarget = 0
						s_HeightDistance = 0

						-- Teleport if stuck.
						if Config.TeleportIfStuck and
							m_Utilities:CheckProbability(Registry.BOT.PROBABILITY_TELEPORT_IF_STUCK_IN_VEHICLE) then
							local s_Transform = s_Vehicle.transform:Clone()
							s_Transform.trans = p_Bot._TargetPoint.Position
							if p_Bot._NextTargetPoint then
								s_Transform:LookAtTransform(p_Bot._TargetPoint.Position, p_Bot._NextTargetPoint.Position)
							end
							s_Vehicle.transform = s_Transform
							m_Logger:Write('teleported in vehicle of ' .. p_Bot.m_Player.name)
						else
							if MathUtils:GetRandomInt(1, 2) == 1 then
								s_PointIncrement = 1
							else
								s_PointIncrement = -1
							end
						end
					end
				end
			end

			p_Bot._LastWayDistance = s_CurrentWayPointDistance

			local s_TargetDistanceSpeed = Registry.BOT.TARGET_DISTANCE_WAYPOINT * 5

			if m_Vehicles:IsAirVehicle(p_Bot.m_ActiveVehicle) then
				s_TargetDistanceSpeed = Registry.BOT.TARGET_DISTANCE_WAYPOINT_AIR
			end

			-- The speed of the point, not the full throttle to get over an obstacle: with that a vehicle that hung somewhere
			-- was at six points in three seconds, and steered straight at one round the corner (XP4_Parl).
			local s_PathSpeed = m_Vehicles:IsAirVehicle(p_Bot.m_ActiveVehicle) and p_Bot.m_ActiveSpeedValue or s_Point.SpeedMode
			if s_PathSpeed == BotMoveSpeeds.Sprint then
				s_TargetDistanceSpeed = s_TargetDistanceSpeed * 6
			elseif s_PathSpeed == BotMoveSpeeds.SlowCrouch then
				s_TargetDistanceSpeed = s_TargetDistanceSpeed * 4
			elseif s_PathSpeed == BotMoveSpeeds.VerySlowProne then
				s_TargetDistanceSpeed = s_TargetDistanceSpeed * 3
			end

			-- Check for reached target.
			if s_DistanceFromTarget <= s_TargetDistanceSpeed and s_HeightDistance <= Registry.BOT.TARGET_HEIGHT_DISTANCE_WAYPOINT
				and (s_DistanceFromTarget <= VEHICLE_CUT_FREE or s_NextPoint == nil or m_Vehicles:IsAirVehicle(p_Bot.m_ActiveVehicle)
					or not self:_CutsCorner(s_Vehicle.transform, s_Point, s_NextPoint)) then
				-- CHECK FOR ACTION.
				if s_Point.Data.Action ~= nil then
					local s_Action = s_Point.Data.Action

					if g_GameDirector:CheckForExecution(s_Point, p_Bot.m_Player.teamId, true) then
						p_Bot._ActiveAction = BotActionFlags.OtherActionActive

						if s_Action.time ~= nil then
							p_Bot._ActionTimer = s_Action.time
						else
							p_Bot._ActionTimer = 0.0
						end

						if s_Action.yaw ~= nil then
							p_Bot._TargetYaw = s_Action.yaw
						end

						if s_Action.pitch ~= nil then
							p_Bot._TargetPitch = s_Action.pitch
						end

						return -- DON'T DO ANYTHING ELSE ANY MORE.
					end
				end

				-- A junction of the vehicle-network of the zone of the objective: drive it from now on.
				if p_Bot:_CheckForVehicleZoneEntry(s_Point) then
					p_Bot._CurrentWayPoint = s_Point.PointIndex
					return
				end

				-- CHECK FOR PATH-SWITCHES.
				---@type Waypoint|nil
				local s_NewWaypoint = nil
				local s_SwitchPath = false
				s_SwitchPath, s_NewWaypoint = m_PathSwitcher:GetNewPath(p_Bot, p_Bot.m_Id, s_Point, p_Bot._Objective, true,
					p_Bot.m_Player.teamId, p_Bot.m_ActiveVehicle)

				if p_Bot.m_Player.soldier == nil then
					return
				end

				if s_SwitchPath == true and not p_Bot._OnSwitch and s_NewWaypoint then
					if p_Bot._Objective ~= '' then
						-- 'Best' direction for objective on switch.
						local s_Direction = m_NodeCollection:ObjectiveDirection(s_NewWaypoint, p_Bot._Objective, true,
							m_NodeCollection:LinkHeading(s_Point, s_NewWaypoint, m_NodeCollection:VehicleHeading(s_Point, p_Bot._InvertPathDirection)))
						if s_Direction then
							p_Bot._InvertPathDirection = (s_Direction == 'Previous')
						end
					else
						-- Random path direction on switch.
						p_Bot._InvertPathDirection = MathUtils:GetRandomInt(1, 2) == 1
					end

					p_Bot._PathIndex = s_NewWaypoint.PathIndex
					p_Bot._CurrentWayPoint = s_NewWaypoint.PointIndex
					p_Bot._OnSwitch = true
				else
					p_Bot._OnSwitch = false
					self:_TurnToObjective(p_Bot, s_Point)

					if p_Bot._InvertPathDirection then
						p_Bot._CurrentWayPoint = s_ActivePointIndex - s_PointIncrement
					else
						p_Bot._CurrentWayPoint = s_ActivePointIndex + s_PointIncrement
					end
				end

				if not s_StuckSkip then
					p_Bot._StuckTimer = 0.0
					p_Bot._ObstacleRetryCounter = 0
				end
				p_Bot._ObstacleSequenceTimer = 0
				p_Bot._LowSpeedTimer = 0.0
				p_Bot._LastWayDistance = 1000.0
			end
		else -- Wait mode.
			p_Bot._WayWaitTimer = p_Bot._WayWaitTimer + p_DeltaTime
			p_Bot._LowSpeedTimer = 0.0

			self:UpdateVehicleLookAround(p_Bot, p_DeltaTime)

			if p_Bot._WayWaitTimer > s_Point.OptValue then
				p_Bot._WayWaitTimer = 0.0

				if p_Bot._InvertPathDirection then
					p_Bot._CurrentWayPoint = s_ActivePointIndex - 1
				else
					p_Bot._CurrentWayPoint = s_ActivePointIndex + 1
				end
			end
		end
	end
end

---Whether the straight way to the next point leaves the path: a point between the vehicle and it is more than
---VEHICLE_CUT_MAX m beside the line. Points count as reached from far away at speed, the vehicle cut every curve:
---XP4_Quake, the Rhino drove 3 m beside its path into the crack of the road the path leads round.
---Not if the vehicle doesn't head for the point: a bike beside it in a yard (XP5_002) can't get onto it, on to the next.
---@param p_Transform LinearTransform of the vehicle
---@param p_Point Waypoint the one it drives to
---@param p_NextPoint Waypoint
---@return boolean
function VehicleMovement:_CutsCorner(p_Transform, p_Point, p_NextPoint)
	local s_X, s_Z = p_Transform.trans.x, p_Transform.trans.z
	local s_ToX, s_ToZ = p_Point.Position.x - s_X, p_Point.Position.z - s_Z
	local s_Forward = p_Transform.forward
	local s_Distance = math.sqrt(s_ToX ^ 2 + s_ToZ ^ 2)
	if s_ToX * s_Forward.x + s_ToZ * s_Forward.z < VEHICLE_CUT_HEADING * s_Distance then
		return s_Distance > VEHICLE_CUT_SIDE and not _IsPast(p_Transform.trans, p_Point, p_NextPoint)
	end
	local s_DirX, s_DirZ = p_NextPoint.Position.x - s_X, p_NextPoint.Position.z - s_Z
	local s_Length = math.sqrt(s_DirX ^ 2 + s_DirZ ^ 2)
	if s_Length < 0.1 then
		return false
	end
	s_DirX, s_DirZ = s_DirX / s_Length, s_DirZ / s_Length
	local s_Back = p_NextPoint.PointIndex < p_Point.PointIndex and 1 or -1
	for l_Step = 0, VEHICLE_CUT_POINTS do
		local s_Point = l_Step == 0 and p_Point
			or m_NodeCollection:Get(p_Point.PointIndex + l_Step * s_Back, p_Point.PathIndex)
		if s_Point == nil then
			return false
		end
		local s_PointX, s_PointZ = s_Point.Position.x - s_X, s_Point.Position.z - s_Z
		-- Behind the vehicle.
		if s_PointX * s_DirX + s_PointZ * s_DirZ <= 0.0 then
			return false
		end
		if math.abs(s_PointX * s_DirZ - s_PointZ * s_DirX) > VEHICLE_CUT_MAX then
			return true
		end
	end
	return false
end

---The points of the roads ahead of the driver, from the one it drives to on: onto the next road where its route turns off,
---and back at the end of a road that leads nowhere else. It braked only for the bends of its own road, and shot past the
---junctions with up to 22 m/s (XP1_004: buggies and DPVs behind the obstacles next to flag B and C).
---@param p_Bot Bot
---@param p_Point Waypoint
---@return Waypoint[]
function VehicleMovement:_RouteAhead(p_Bot, p_Point)
	local s_Ahead = p_Bot._RouteAhead
	if s_Ahead ~= nil and s_Ahead.Point == p_Point and s_Ahead.Invert == p_Bot._InvertPathDirection
		and s_Ahead.Objective == p_Bot._Objective then
		return s_Ahead.Points
	end
	local s_Points = { p_Point }
	local s_Here, s_Step = p_Point, p_Bot._InvertPathDirection and -1 or 1
	local s_Junctions = 0
	while #s_Points < BEND_POINTS * 4 do
		local s_Next = nil
		if s_Here.Data ~= nil and s_Here.Data.Links ~= nil and s_Junctions < 4 then
			local _, s_Target = m_NodeCollection:VehicleStep(s_Here, p_Bot._Objective, m_NodeCollection:VehicleHeading(s_Here, s_Step < 0))
			s_Next = s_Target
		end
		if s_Next ~= nil then
			s_Junctions = s_Junctions + 1
			local s_Direction = m_NodeCollection:VehicleStep(s_Next, p_Bot._Objective,
				m_NodeCollection:LinkHeading(s_Here, s_Next, m_NodeCollection:VehicleHeading(s_Here, s_Step < 0)))
			if s_Direction ~= nil then
				s_Step = s_Direction == 'Previous' and -1 or 1
			end
		else
			s_Next = m_NodeCollection:Get(s_Here.PointIndex + s_Step, s_Here.PathIndex)
			if s_Next == nil then
				if m_NodeCollection:Loops(s_Here.PathIndex) then
					break
				end
				s_Step = -s_Step
				s_Next = m_NodeCollection:Get(s_Here.PointIndex + s_Step, s_Here.PathIndex)
			end
		end
		if s_Next == nil then
			break
		end
		s_Points[#s_Points + 1] = s_Next
		s_Here = s_Next
	end
	p_Bot._RouteAhead = { Point = p_Point, Invert = p_Bot._InvertPathDirection, Objective = p_Bot._Objective, Points = s_Points }
	return s_Points
end

---The speed the bends ahead allow, at the vehicle: at full throttle it was carried 3 m and more off the road there.
---Also with the way behind it: it turned round in a loop of 40 m, into whatever is there.
---@param p_Transform LinearTransform of the vehicle
---@param p_Points { Position: Vec3 }[] the path or the targets on the mesh
---@param p_Index integer the point it drives to
---@param p_Step integer 1 or -1, the direction on the path
---@return number|nil m/s, nil without a bend
function VehicleMovement:_BendSpeed(p_Transform, p_Points, p_Index, p_Step)
	local s_Limit = nil
	local s_X, s_Z = p_Transform.trans.x, p_Transform.trans.z
	local s_DirX, s_DirZ, s_LastLength = p_Transform.forward.x, p_Transform.forward.z, 0.0
	local s_Way = 0.0
	local s_Index, s_Found = p_Index, 0
	-- Recorded points are close together in places.
	for _ = 1, BEND_POINTS * 4 do
		local s_Point = p_Points[s_Index]
		if s_Point == nil then
			break
		end
		s_Index = s_Index + p_Step
		local s_NewX, s_NewZ = s_Point.Position.x, s_Point.Position.z
		local s_LengthX, s_LengthZ = s_NewX - s_X, s_NewZ - s_Z
		local s_Length = math.sqrt(s_LengthX ^ 2 + s_LengthZ ^ 2)
		if s_Length >= BEND_SPACING then
			s_LengthX, s_LengthZ = s_LengthX / s_Length, s_LengthZ / s_Length
			local s_Turn = math.acos(math.max(-1.0, math.min(1.0, s_DirX * s_LengthX + s_DirZ * s_LengthZ)))
			-- The heading swings a little on a straight as well.
			if s_Turn > (s_Found == 0 and BEND_HEADING or 0.15) then
				-- Radius: way per turn. The speed for it at the point, more the farther away it is.
				local s_Arc = s_Found == 0 and s_Length or (s_Length + s_LastLength) * 0.5
				local s_Speed = math.max(BEND_MIN_SPEED, math.sqrt(BEND_SIDE * s_Arc / s_Turn))
				s_Speed = math.sqrt(s_Speed ^ 2 + 2.0 * BEND_BRAKING * math.max(0.0, s_Way - BEND_SPACING))
				s_Limit = s_Limit == nil and s_Speed or math.min(s_Limit, s_Speed)
			end
			s_Way = s_Way + s_Length
			s_X, s_Z, s_DirX, s_DirZ, s_LastLength = s_NewX, s_NewZ, s_LengthX, s_LengthZ, s_Length
			s_Found = s_Found + 1
			if s_Found >= BEND_POINTS then
				break
			end
		end
	end
	return s_Limit
end

-- A land vehicle this many metres past the road at its objective turns round: it stays around there.
local VEHICLE_PATROL = 45.0
-- Checked every this many waypoints.
local VEHICLE_TURN_STEP = 6

-- It turns where there is room for it, looked for this many waypoints ahead, for at most TURN_TRIES waypoints: MP_013, in a gap
-- between rocks 5 m wide, it got stuck there across the road. TURN_ROOM m free to the front and the sides, and TURN_SIDE m to
-- one side for all without tracks, those turn on the spot: the ground every TURN_STEP m with steps up to TURN_RISE m, and nothing
-- TURN_HEIGHT m above it.
local TURN_AHEAD = 2
local TURN_TRIES = 12
local TURN_ROOM = 5.0
local TURN_SIDE = 8.0
local TURN_STEP = 1.5
local TURN_RISE = 0.6
local TURN_HEIGHT = 0.9

---@param p_X number
---@param p_Y number
---@param p_Z number
---@param p_Flags RayCastFlags
---@return number|nil the height of the ground
local function _GroundAt(p_X, p_Y, p_Z, p_Flags)
	local s_Hit = RaycastManager:CollisionRaycast(Vec3(p_X, p_Y + 2.0, p_Z), Vec3(p_X, p_Y - 2.5, p_Z), 1, 0, p_Flags)[1]
	return s_Hit ~= nil and s_Hit.position.y or nil
end

---How far the ground is free from the position on, at most p_Range metres.
---@param p_From Vec3
---@param p_DirX number
---@param p_DirZ number
---@param p_Range number
---@return boolean
local function _IsFree(p_From, p_DirX, p_DirZ, p_Range)
	local s_Flags = RayCastFlags.DontCheckCharacter | RayCastFlags.DontCheckRagdoll | RayCastFlags.DontCheckWater
	---@cast s_Flags RayCastFlags
	local s_LastX, s_LastZ = p_From.x, p_From.z
	local s_Last = _GroundAt(s_LastX, p_From.y, s_LastZ, s_Flags) or p_From.y
	local s_Count = math.ceil(p_Range / TURN_STEP)
	for l_Index = 1, s_Count do
		local s_Way = p_Range * l_Index / s_Count
		local s_X, s_Z = p_From.x + p_DirX * s_Way, p_From.z + p_DirZ * s_Way
		local s_Ground = _GroundAt(s_X, s_Last, s_Z, s_Flags)
		if s_Ground == nil or math.abs(s_Ground - s_Last) > TURN_RISE
			or RaycastManager:CollisionRaycast(Vec3(s_LastX, s_Last + TURN_HEIGHT, s_LastZ),
				Vec3(s_X, s_Ground + TURN_HEIGHT, s_Z), 1, 0, s_Flags)[1] ~= nil then
			return false
		end
		s_Last, s_LastX, s_LastZ = s_Ground, s_X, s_Z
	end
	return true
end

---Whether a vehicle that comes over p_From can turn round at p_At. Not looked at: the way back, the vehicle is there.
---@param p_From Vec3
---@param p_At Vec3
---@param p_OnTheSpot boolean
---@return boolean
local function _HasRoomToTurn(p_From, p_At, p_OnTheSpot)
	local s_X, s_Z = p_At.x - p_From.x, p_At.z - p_From.z
	local s_Length = math.sqrt(s_X * s_X + s_Z * s_Z)
	if s_Length < 0.1 then
		return false
	end
	s_X, s_Z = s_X / s_Length, s_Z / s_Length
	local s_Diagonal = math.sqrt(0.5)
	if not _IsFree(p_At, s_X, s_Z, TURN_ROOM) then
		return false
	end
	local s_Wide = p_OnTheSpot
	for l_Side = -1, 1, 2 do
		local s_SideX, s_SideZ = -s_Z * l_Side, s_X * l_Side
		local s_FrontX, s_FrontZ = (s_X + s_SideX) * s_Diagonal, (s_Z + s_SideZ) * s_Diagonal
		local s_BackX, s_BackZ = (s_SideX - s_X) * s_Diagonal, (s_SideZ - s_Z) * s_Diagonal
		if not (_IsFree(p_At, s_SideX, s_SideZ, TURN_ROOM) and _IsFree(p_At, s_FrontX, s_FrontZ, TURN_ROOM)
				and _IsFree(p_At, s_BackX, s_BackZ, TURN_ROOM)) then
			return false
		end
		s_Wide = s_Wide or _IsFree(p_At, s_SideX, s_SideZ, TURN_SIDE) and _IsFree(p_At, s_FrontX, s_FrontZ, TURN_SIDE)
	end
	return s_Wide
end

---Turns a land vehicle that drives away from its objective (past it, or a new objective behind it), where there is room.
---@param p_Bot Bot
---@param p_Point Waypoint
function VehicleMovement:_TurnToObjective(p_Bot, p_Point)
	local s_Plan = p_Bot._TurnPlan
	if s_Plan ~= nil and s_Plan.PathIndex ~= p_Point.PathIndex then
		s_Plan = nil
		p_Bot._TurnPlan = nil
	end
	if (s_Plan == nil and p_Point.PointIndex % VEHICLE_TURN_STEP ~= 0) or not m_Vehicles:IsLandVehicle(p_Bot.m_ActiveVehicle) then
		return
	end
	local s_Direction, _, s_Rest = m_NodeCollection:VehicleStep(p_Point, p_Bot._Objective,
		m_NodeCollection:VehicleHeading(p_Point, p_Bot._InvertPathDirection))
	if s_Direction == nil or s_Rest < VEHICLE_PATROL or (s_Direction == 'Previous') == (p_Bot._InvertPathDirection == true) then
		p_Bot._TurnPlan = nil
		return
	end
	if s_Plan == nil then
		s_Plan = { PathIndex = p_Point.PathIndex, PointIndex = nil, Tries = 0 }
		p_Bot._TurnPlan = s_Plan
	end
	s_Plan.Tries = s_Plan.Tries + 1
	if s_Plan.PointIndex ~= nil and s_Plan.PointIndex ~= p_Point.PointIndex and s_Plan.Tries <= TURN_TRIES then
		return
	end
	if s_Plan.PointIndex == nil and s_Plan.Tries <= TURN_TRIES then
		local s_Points = m_NodeCollection:Get(nil, p_Point.PathIndex) or {}
		local s_Step = p_Bot._InvertPathDirection and -1 or 1
		local s_Ahead = s_Points[p_Point.PointIndex + TURN_AHEAD * s_Step]
		if s_Ahead ~= nil then
			if _HasRoomToTurn(p_Point.Position, s_Ahead.Position, p_Bot.m_ActiveVehicle.Tracked == true) then
				-- A point counts as reached some metres before it: at the next one the vehicle is there.
				s_Plan.PointIndex = (s_Points[s_Ahead.PointIndex + s_Step] or s_Ahead).PointIndex
			end
			return
		end
	end
	p_Bot._InvertPathDirection = s_Direction == 'Previous'
	p_Bot._TurnPlan = nil
end

-- A point of a remote drive closer than this (horizontally) is reached.
local REMOTE_DRIVE_REACHED = 4.0
-- Points looked ahead for one that is reached already.
local REMOTE_DRIVE_LOOKAHEAD = 4

---Driven by the debug-server (Debug/BotWalker.lua, command drive): along the points it was given, to the last one. No
---obstacle handling: where the vehicle gets stuck is the answer.
---@param p_Bot Bot
function VehicleMovement:_UpdateRemoteDrive(p_Bot)
	local s_Vehicle = p_Bot.m_Player.controlledControllable
	if s_Vehicle == nil then
		return
	end
	local s_Here = s_Vehicle.transform.trans
	local s_Points = p_Bot._FollowWayPoints
	-- The last of the next few points that is reached: the ones before it were passed (a curve cut short; else the
	-- vehicle turned back to them on a slope and stayed there, XP3_Alborz).
	local s_Passed = 0
	for l_Index = 1, math.min(#s_Points, REMOTE_DRIVE_LOOKAHEAD) do
		local s_Position = s_Points[l_Index].Position
		if (s_Position.x - s_Here.x) ^ 2 + (s_Position.z - s_Here.z) ^ 2 <= REMOTE_DRIVE_REACHED ^ 2 then
			s_Passed = l_Index
		end
	end
	for _ = 1, s_Passed do
		table.remove(s_Points, 1)
	end
	if #s_Points == 0 then
		p_Bot._TargetPoint = nil
		p_Bot._NextTargetPoint = nil
		p_Bot.m_ActiveSpeedValue = BotMoveSpeeds.NoMovement
		return
	end
	p_Bot._TargetPoint = s_Points[1]
	p_Bot._NextTargetPoint = s_Points[2]
	p_Bot.m_ActiveSpeedValue = s_Points[1].SpeedMode
end

-- The points of the mesh are 10 m apart in all directions: over them the vehicle zigzags. Straight to a later one where
-- nothing is in between (_StraightenDrive): looked for every DRIVE_CLEAR_INTERVAL seconds, at most DRIVE_CLEAR_RANGE m
-- away. The ground every DRIVE_CLEAR_STEP m under the middle and DRIVE_CLEAR_SIDE m to both sides, steps up to
-- DRIVE_CLEAR_RISE m, nothing DRIVE_CLEAR_HEIGHT m above it, from DRIVE_CLEAR_START m in front (the vehicle itself), there
-- at most DRIVE_CLEAR_START_RISE m higher or lower, nowhere up more than DRIVE_CLEAR_CLIMB m over two steps (steeper than
-- tanks can climb). Stuck on the way: from point to point for DRIVE_CLEAR_PAUSE seconds.
local DRIVE_CLEAR_INTERVAL = 1.0
local DRIVE_CLEAR_RANGE = 45.0
local DRIVE_CLEAR_STEP = 1.5
local DRIVE_CLEAR_SIDE = 1.7
local DRIVE_CLEAR_RISE = 0.6
local DRIVE_CLEAR_HEIGHT = 0.9
local DRIVE_CLEAR_START = 5.0
local DRIVE_CLEAR_START_RISE = 1.5
local DRIVE_CLEAR_CLIMB = 0.9
local DRIVE_CLEAR_PAUSE = 20.0

---Whether a vehicle can drive straight from one position to the other.
---@param p_From Vec3
---@param p_To Vec3
---@return boolean
local function _IsDriveClear(p_From, p_To)
	local s_X, s_Z = p_To.x - p_From.x, p_To.z - p_From.z
	local s_Length = math.sqrt(s_X * s_X + s_Z * s_Z)
	if s_Length <= DRIVE_CLEAR_START then
		return false
	end
	s_X, s_Z = s_X / s_Length, s_Z / s_Length
	local s_Flags = RayCastFlags.DontCheckCharacter | RayCastFlags.DontCheckRagdoll
	---@cast s_Flags RayCastFlags
	local s_NoWater = s_Flags | RayCastFlags.DontCheckWater
	---@cast s_NoWater RayCastFlags
	local s_Count = math.ceil((s_Length - DRIVE_CLEAR_START) / DRIVE_CLEAR_STEP)
	for l_Side = 0, 2 do
		local s_Aside = l_Side == 0 and 0.0 or (l_Side == 1 and DRIVE_CLEAR_SIDE or -DRIVE_CLEAR_SIDE)
		local s_Last, s_LastX, s_LastZ = nil, 0.0, 0.0
		local s_Before = nil
		for l_Index = 0, s_Count do
			local s_Way = math.min(s_Length, DRIVE_CLEAR_START + l_Index * DRIVE_CLEAR_STEP)
			local s_PointX, s_PointZ = p_From.x + s_X * s_Way - s_Z * s_Aside, p_From.z + s_Z * s_Way + s_X * s_Aside
			local s_Ground = _GroundAt(s_PointX, s_Last or (p_From.y + (p_To.y - p_From.y) * s_Way / s_Length), s_PointZ, s_NoWater)
			if s_Ground == nil or math.abs(s_Ground - (s_Last or p_From.y)) > (s_Last ~= nil and DRIVE_CLEAR_RISE or DRIVE_CLEAR_START_RISE) then
				return false
			end
			if s_Before ~= nil and s_Ground - s_Before > DRIVE_CLEAR_CLIMB then
				return false
			end
			-- Water over the ground.
			if l_Side == 0 and (_GroundAt(s_PointX, s_Ground, s_PointZ, s_Flags) or s_Ground) > s_Ground + 0.4 then
				return false
			end
			if s_Last ~= nil and RaycastManager:CollisionRaycast(Vec3(s_LastX, s_Last + DRIVE_CLEAR_HEIGHT, s_LastZ),
				Vec3(s_PointX, s_Ground + DRIVE_CLEAR_HEIGHT, s_PointZ), 1, 0, s_NoWater)[1] ~= nil then
				return false
			end
			s_Before = s_Last
			s_Last, s_LastX, s_LastZ = s_Ground, s_PointX, s_PointZ
		end
		if s_Last ~= nil and math.abs(s_Last - p_To.y) > 1.5 then
			return false
		end
	end
	return true
end

-- The start of a drive (UpdateStartVehicle). The first point of the route is the closest one, often beside or behind the
-- vehicle: it circled (300 of 6000 starts, some at every start of a spawn). It goes for the farthest point of the route it
-- can get to without: at most START_RANGE m away, not closer than START_NEAR, START_HEADING (cosine) ahead, outside its
-- turning circle of START_RADIUS m, the way there free (START_CHECKS looked at). None: back with the nose towards the
-- point, START_BACK_ROOM m free behind START_BACK_CLEAR m (the vehicle itself), at most START_BACK_WAY m and START_TIME
-- seconds, until it is ahead. Tanks turn on the spot.
local START_RANGE = 35.0
local START_NEAR = 6.0
local START_HEADING = 0.6
local START_RADIUS = 9.0
local START_CHECKS = 6
local START_BACK_CLEAR = 5.0
local START_BACK_ROOM = 6.0
local START_BACK_WAY = 11.0
local START_TIME = 6.0
local START_BLOCKED_TIME = 1.5
-- Seconds a driver without an objective waits for one: it set off, and turned round as soon as it had one.
local START_OBJECTIVE_TIME = 3.0
local START_BLOCKED_SPEED = 0.3

---@param p_Transform LinearTransform of the vehicle
---@param p_Position Vec3
---@return number cosine between the heading and the direction to the position
---@return boolean whether it lies inside the turning circle
local function _Bearing(p_Transform, p_Position)
	local s_Forward = p_Transform.forward
	local s_Length = math.sqrt(s_Forward.x ^ 2 + s_Forward.z ^ 2)
	local s_X, s_Z = p_Position.x - p_Transform.trans.x, p_Position.z - p_Transform.trans.z
	local s_Distance = math.sqrt(s_X ^ 2 + s_Z ^ 2)
	if s_Length < 0.01 or s_Distance < 0.1 then
		return 1.0, false
	end
	local s_Side = math.abs(s_X * s_Forward.z - s_Z * s_Forward.x) / s_Length
	return (s_X * s_Forward.x + s_Z * s_Forward.z) / (s_Length * s_Distance), s_Distance ^ 2 < 2.0 * START_RADIUS * s_Side
end

---Which of the points a vehicle that starts drives to first.
---@param p_Transform LinearTransform of the vehicle
---@param p_Points table[] with Position
---@param p_First integer
---@param p_OnTheSpot boolean it turns on the spot
---@return integer|nil
local function _StartPoint(p_Transform, p_Points, p_First, p_OnTheSpot)
	local s_Here = p_Transform.trans
	local s_Checks = 0
	for l_Index = #p_Points, p_First, -1 do
		local s_Position = p_Points[l_Index].Position
		local s_X, s_Z = s_Position.x - s_Here.x, s_Position.z - s_Here.z
		local s_Distance = math.sqrt(s_X ^ 2 + s_Z ^ 2)
		local s_Heading, s_Inside = _Bearing(p_Transform, s_Position)
		if s_Distance >= START_NEAR and s_Distance <= START_RANGE
			and (p_OnTheSpot or (s_Heading >= START_HEADING and not s_Inside)) then
			-- Not one the route comes back from.
			local s_Next = p_Points[l_Index + 1]
			if s_Next == nil or (s_Next.Position.x - s_Position.x) * s_X + (s_Next.Position.z - s_Position.z) * s_Z >= 0.0 then
				if _IsDriveClear(s_Here, s_Position) then
					return l_Index
				end
				s_Checks = s_Checks + 1
				if s_Checks >= START_CHECKS then
					return nil
				end
			end
		end
	end
	return nil
end

---Whether there is room behind the vehicle, on the side its tail goes to when the nose turns towards the position.
---@param p_Transform LinearTransform
---@param p_Position Vec3
---@return boolean
local function _HasRoomBehind(p_Transform, p_Position)
	local s_Here, s_Forward = p_Transform.trans, p_Transform.forward
	local s_Length = math.sqrt(s_Forward.x ^ 2 + s_Forward.z ^ 2)
	if s_Length < 0.01 then
		return false
	end
	local s_X, s_Z = s_Forward.x / s_Length, s_Forward.z / s_Length
	local s_From = Vec3(s_Here.x - s_X * START_BACK_CLEAR, s_Here.y, s_Here.z - s_Z * START_BACK_CLEAR)
	-- To the side of the point, turned round: the tail swings away from it.
	local s_Side = ((p_Position.x - s_Here.x) * -s_Z + (p_Position.z - s_Here.z) * s_X) > 0.0 and -1 or 1
	local s_TailX, s_TailZ = -s_X + -s_Z * s_Side * 0.6, -s_Z + s_X * s_Side * 0.6
	local s_Tail = math.sqrt(s_TailX ^ 2 + s_TailZ ^ 2)
	return _IsFree(s_From, -s_X, -s_Z, START_BACK_ROOM) and _IsFree(s_From, s_TailX / s_Tail, s_TailZ / s_Tail, START_BACK_ROOM)
end

---@param p_Forward Vec3
---@return { x: number, z: number }|nil unit vector
local function _Flat(p_Forward)
	local s_Length = math.sqrt(p_Forward.x ^ 2 + p_Forward.z ^ 2)
	return s_Length > 0.01 and { x = p_Forward.x / s_Length, z = p_Forward.z / s_Length } or nil
end

---The points a vehicle that starts can go for: of its road (first turned towards the objective) or on the mesh.
---@param p_Bot Bot
---@return table[]|nil points
---@return integer first
function VehicleMovement:_StartPoints(p_Bot)
	local s_State = p_Bot.m_Zone
	if s_State ~= nil then
		return s_State.Targets, s_State.Step
	end
	local s_Point = m_NodeCollection:Get(p_Bot._CurrentWayPoint, p_Bot._PathIndex)
	if s_Point == nil then
		return nil, 1
	end
	local s_Direction, _, s_Rest = m_NodeCollection:VehicleStep(s_Point, p_Bot._Objective,
		_Flat(p_Bot.m_Player.controlledControllable.transform.forward))
	if s_Direction ~= nil and s_Rest >= VEHICLE_PATROL then
		p_Bot._InvertPathDirection = s_Direction == 'Previous'
	end
	return self:_RouteAhead(p_Bot, s_Point), 1
end

---Goes for this point of the route, the ones before it are left out.
---@param p_Bot Bot
---@param p_Points table[]
---@param p_First integer
---@param p_Index integer
function VehicleMovement:_StartAt(p_Bot, p_Points, p_First, p_Index)
	local s_State = p_Bot.m_Zone
	if s_State ~= nil then
		for _ = p_First, p_Index - 1 do
			table.remove(s_State.Targets, p_First)
		end
		s_State.Progress = math.huge
		s_State.Straight = p_Index > p_First or s_State.Straight
		p_Bot._TargetPoint = s_State.Targets[p_First]
		p_Bot._NextTargetPoint = s_State.Targets[p_First + 1]
	else
		local s_Point, s_Next = p_Points[p_Index], p_Points[p_Index + 1]
		if s_Point.PathIndex ~= p_Bot._PathIndex then
			-- On a later road of the route.
			p_Bot._PathIndex = s_Point.PathIndex
			local s_Direction = m_NodeCollection:VehicleStep(s_Point, p_Bot._Objective,
				_Flat(p_Bot.m_Player.controlledControllable.transform.forward))
			if s_Next ~= nil and s_Next.PathIndex == s_Point.PathIndex then
				p_Bot._InvertPathDirection = s_Next.PointIndex < s_Point.PointIndex
			elseif s_Direction ~= nil then
				p_Bot._InvertPathDirection = s_Direction == 'Previous'
			end
		end
		p_Bot._CurrentWayPoint = s_Point.PointIndex
		p_Bot._LastWayDistance = 1000.0
		p_Bot._TargetPoint = s_Point
		p_Bot._NextTargetPoint = s_Next
	end
end

---A land vehicle that starts to drive: gets onto its route without a circle.
---@param p_Bot Bot the driver
function VehicleMovement:UpdateStartVehicle(p_Bot)
	local s_Start = p_Bot._StartTurn
	if s_Start ~= nil and s_Start.Done then
		return
	end
	local s_Vehicle = p_Bot.m_Player.controlledControllable
	if s_Vehicle == nil or p_Bot.m_ActiveVehicle == nil or p_Bot._VehicleWaitTimer > 0.0 or p_Bot._TargetPoint == nil
		or p_Bot.m_ActiveSpeedValue == BotMoveSpeeds.NoMovement then
		return
	end
	local s_Transform = s_Vehicle.transform
	local s_Now = SharedUtils:GetTime()
	local s_OnLand = m_Vehicles:IsLandVehicle(p_Bot.m_ActiveVehicle)
	if s_Start == nil and (p_Bot._Objective or '') == '' and s_OnLand then
		p_Bot._StartWait = p_Bot._StartWait or s_Now
		if s_Now - p_Bot._StartWait < START_OBJECTIVE_TIME then
			p_Bot.m_ActiveSpeedValue = BotMoveSpeeds.NoMovement
			p_Bot._LowSpeedTimer = 0.0
			return
		end
	end
	if s_Start == nil then
		s_Start = { Done = false, Time = s_Now, From = s_Transform.trans:Clone(), Action = nil }
		p_Bot._StartTurn = s_Start
		if not s_OnLand or #p_Bot._FollowWayPoints > 0
			or self:_HorizontalSpeed(s_Vehicle) > 2.0 then
			s_Start.Done = true
			return
		end
		local s_OnTheSpot = p_Bot.m_ActiveVehicle.Tracked == true
		local s_Points, s_First = self:_StartPoints(p_Bot)
		if s_Points == nil or s_Points[s_First] == nil then
			s_Start.Done = true
			return
		end
		local s_Index = _StartPoint(s_Transform, s_Points, s_First, s_OnTheSpot)
		if s_Index ~= nil then
			self:_StartAt(p_Bot, s_Points, s_First, s_Index)
		end
		local s_Heading, s_Inside = _Bearing(s_Transform, p_Bot._TargetPoint.Position)
		if s_OnTheSpot then
			s_Start.Action = s_Heading < START_HEADING and 'turn' or nil
		elseif s_Index == nil and (s_Heading < START_HEADING or s_Inside)
			and _HasRoomBehind(s_Transform, p_Bot._TargetPoint.Position) then
			s_Start.Action = 'back'
		end
		if m_DebugBridge.m_Enabled then
			m_DebugBridge:Event('vehicle_start', { bot = p_Bot.m_Player.name, vehicle = p_Bot.m_ActiveVehicle.Name, action = s_Start.Action,
				skipped = s_Index ~= nil and s_Index - s_First or -1, heading = s_Heading, mesh = p_Bot.m_Zone ~= nil,
				pos = DebugBridge.Vec(s_Transform.trans) })
		end
		s_Start.Done = s_Start.Action == nil
		if s_Start.Done then
			return
		end
	end

	local s_Heading, s_Inside = _Bearing(s_Transform, p_Bot._TargetPoint.Position)
	local s_Time = s_Now - s_Start.Time
	if (s_Heading >= START_HEADING and (s_Start.Action == 'turn' or not s_Inside)) or s_Time > START_TIME
		or s_Start.From:Distance(s_Transform.trans) > START_BACK_WAY
		or (s_Start.Action == 'back' and s_Time > START_BLOCKED_TIME and self:_HorizontalSpeed(s_Vehicle) < START_BLOCKED_SPEED) then
		s_Start.Done = true
		if s_Start.Action == 'back' then
			-- From here maybe a later one is ahead.
			local s_Points, s_First = self:_StartPoints(p_Bot)
			local s_Index = s_Points ~= nil and _StartPoint(s_Transform, s_Points, s_First, false) or nil
			if s_Points ~= nil and s_Index ~= nil then
				self:_StartAt(p_Bot, s_Points, s_First, s_Index)
			end
		end
	else
		p_Bot.m_ActiveSpeedValue = s_Start.Action == 'back' and BotMoveSpeeds.Backwards or BotMoveSpeeds.NoMovement
	end
	-- The time for it is no standstill.
	p_Bot._LowSpeedTimer = 0.0
	p_Bot._LastWayDistance = 1000.0
	if p_Bot.m_Zone ~= nil then
		p_Bot.m_Zone.Stuck = 0.0
		p_Bot.m_Zone.Progress = math.huge
	end
end

---On the mesh between the zones: leaves out the points before the farthest one with a free straight way.
---@param p_State BotZoneState
---@param p_Position Vec3 of the vehicle
function VehicleMovement:_StraightenDrive(p_State, p_Position)
	local s_Now = SharedUtils:GetTimeNS() / 1000000000
	if s_Now < (p_State.NextStraight or 0.0) then
		return
	end
	p_State.NextStraight = s_Now + DRIVE_CLEAR_INTERVAL
	local s_Targets = p_State.Targets
	local s_Farthest = p_State.Step
	for l_Index = p_State.Step + 1, #s_Targets do
		local s_Position = s_Targets[l_Index].Position
		if (s_Position.x - p_Position.x) ^ 2 + (s_Position.z - p_Position.z) ^ 2 > DRIVE_CLEAR_RANGE ^ 2 then
			break
		end
		s_Farthest = l_Index
	end
	-- The farthest one, the next time one closer.
	local s_Ahead = math.min(s_Farthest - p_State.Step, p_State.StraightAhead or math.huge)
	if s_Ahead < 1 then
		p_State.StraightAhead = nil
		return
	end
	if _IsDriveClear(p_Position, s_Targets[p_State.Step + s_Ahead].Position) then
		for _ = 1, s_Ahead do
			table.remove(s_Targets, p_State.Step)
		end
		p_State.Progress = math.huge
		p_State.StraightAhead = nil
		p_State.Straight = true
	else
		p_State.StraightAhead = s_Ahead // 2
	end
end

---Driving in the zone of the objective, on its vehicle-network: from point to point, standing a moment at each. A
---vehicle that doesn't get along reverses, after a few times it takes another way (Bot:_ZoneGiveUpConnection).
---@param p_DeltaTime number
---@param p_Bot Bot
---@return boolean true while the vehicle is in the zone
function VehicleMovement:_UpdateZoneMovementVehicle(p_DeltaTime, p_Bot)
	local s_State = p_Bot.m_Zone
	local s_Vehicle = p_Bot.m_Player.controlledControllable
	if s_State == nil or s_Vehicle == nil then
		return false
	end

	-- New objective: out over the vehicle-junction that suits it best. Without objective the vehicle stays.
	if p_Bot._Objective ~= s_State.Objective and s_State.Exit == nil then
		if p_Bot._Objective == '' then
			s_State.Objective = ''
		elseif not p_Bot:_ZoneDriveTo() then
			local s_Exit = p_Bot:_ZoneBestExit(p_Bot._Objective)
			if s_Exit ~= nil then
				p_Bot:_ZoneRouteToExit(s_Exit)
			elseif g_GameDirector:DrivesMeshOnly() then
				-- No road to leave to: it stays until it gets an objective the mesh leads to.
				s_State.Objective = p_Bot._Objective
			else
				p_Bot:_LeaveZone(nil)
				return false
			end
		end
	end

	-- The fast update switched to the next target already.
	local s_Following = s_State.Targets[s_State.Step + 1]
	if s_Following ~= nil and p_Bot._TargetPoint == s_Following then
		s_State.Step = s_State.Step + 1
	end

	local s_Target = s_State.Targets[s_State.Step]
	if s_Target == nil then
		if s_State.Exit ~= nil then
			p_Bot:_LeaveZone(s_State.Exit)
			return false
		end
		if s_State.Wait > 0.0 then
			s_State.Waiting = true
			s_State.Wait = s_State.Wait - p_DeltaTime
			p_Bot.m_ActiveSpeedValue = BotMoveSpeeds.NoMovement
			p_Bot._TargetPoint = nil
			return true
		end
		p_Bot:_ZoneNewGoal()
		return true
	end

	s_State.Waiting = false
	if s_State.Free and s_State.Reverse <= 0.0 then
		self:_StraightenDrive(s_State, s_Vehicle.transform.trans)
		s_Target = s_State.Targets[s_State.Step]
	end
	p_Bot._TargetPoint = s_Target
	p_Bot._NextTargetPoint = s_State.Targets[s_State.Step + 1]
	p_Bot._BendLimit = self:_BendSpeed(s_Vehicle.transform, s_State.Targets, s_State.Step, 1)

	if s_State.Reverse > 0.0 then
		s_State.Reverse = s_State.Reverse - p_DeltaTime
		p_Bot.m_ActiveSpeedValue = BotMoveSpeeds.Backwards
		return true
	end

	if s_Target.Flags & NavZoneFlags.InZone ~= 0 then
		p_Bot.m_ActiveSpeedValue = BotMoveSpeeds.Normal
	else
		p_Bot.m_ActiveSpeedValue = BotMoveSpeeds.Sprint
	end

	local s_Position = s_Vehicle.transform.trans
	local s_DeltaX = s_Target.Position.x - s_Position.x
	local s_DeltaZ = s_Target.Position.z - s_Position.z
	local s_Distance = math.sqrt(s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ)

	if s_Distance < VEHICLE_ZONE_REACH and math.abs(s_Target.Position.y - s_Position.y) < VEHICLE_ZONE_REACH_HEIGHT then
		if s_Target.Point ~= nil then
			s_State.Point = s_Target.Point
		end
		s_State.Step = s_State.Step + 1
		s_State.Progress = math.huge
		s_State.Stuck = 0.0
		s_State.Fails = 0
		s_State.Reverses = 0
		s_State.Straight = nil
		return true
	end

	if s_Distance < s_State.Progress - VEHICLE_ZONE_MIN_PROGRESS then
		s_State.Progress = s_Distance
		s_State.Stuck = 0.0
	elseif p_Bot._TrafficBraking or p_Bot._TrafficDetour ~= nil then
		-- Waits for another vehicle or drives round it (UpdateTraffic): not stuck.
		s_State.Stuck = 0.0
		s_State.Progress = math.huge
	else
		s_State.Stuck = s_State.Stuck + p_DeltaTime
	end

	if s_State.Stuck > VEHICLE_ZONE_STUCK_TIME then
		s_State.Stuck = 0.0
		s_State.Progress = math.huge
		s_State.NextStraight = SharedUtils:GetTimeNS() / 1000000000 + DRIVE_CLEAR_PAUSE
		if s_State.Straight then
			-- Something on the straight way the rays missed: back onto the points of the mesh. It pushed on towards the same
			-- point 40 m away until the crew gave up (half of the vehicles that got stuck on the mesh).
			s_State.Straight = nil
			p_Bot:_ZoneDriveOnFrom(s_Position)
			s_State.Reverse = VEHICLE_ZONE_REVERSE_TIME
			return true
		end
		s_State.Reverses = s_State.Reverses + 1
		if s_State.Reverses >= VEHICLE_ZONE_REVERSES then
			s_State.Reverses = 0
			if p_Bot:_ZoneGiveUpConnection(s_Position, s_Target.Position) then
				return false
			end
		else
			s_State.Reverse = VEHICLE_ZONE_REVERSE_TIME
		end
	end

	return true
end

---@param p_Bot Bot
function VehicleMovement:UpdateShootMovementVehicle(p_Bot)
	p_Bot._BendLimit = nil
	p_Bot.m_ActiveSpeedValue = BotMoveSpeeds.NoMovement -- No movement while attacking in vehicles.
end

---@param p_DeltaTime number
---@param p_Bot Bot
---@param p_Attacking boolean
function VehicleMovement:UpdateSpeedOfMovementVehicle(p_DeltaTime, p_Bot, p_Attacking)
	p_Bot._PivotBraking = false
	if p_Bot._VehicleWaitTimer > 0.0 then
		return
	end
	local s_Soldier = p_Bot.m_Player.soldier
	if s_Soldier == nil then
		return
	end

	if s_Soldier.pose ~= CharacterPoseType.CharacterPoseType_Stand then
		s_Soldier:SetPose(CharacterPoseType.CharacterPoseType_Stand, true, true)
	end

	if m_Vehicles:IsNotVehicleTerrain(p_Bot.m_ActiveVehicle, VehicleTerrains.Air) then -- Air-Vehicles are handled in the yaw-function.
		-- Additional movement.
		local s_SpeedVal = 0

		if p_Bot.m_ActiveMoveMode ~= BotMoveModes.Standstill then
			-- Limit speed if full steering active.
			if p_Bot._FullVehicleSteering and p_Bot.m_ActiveSpeedValue >= BotMoveSpeeds.Normal then
				p_Bot.m_ActiveSpeedValue = BotMoveSpeeds.SlowCrouch
			end

			-- Normal values.
			if p_Bot.m_ActiveSpeedValue == BotMoveSpeeds.VerySlowProne then
				s_SpeedVal = 0.25
			elseif p_Bot.m_ActiveSpeedValue == BotMoveSpeeds.SlowCrouch then
				s_SpeedVal = 0.5
			elseif p_Bot.m_ActiveSpeedValue == BotMoveSpeeds.Normal then
				s_SpeedVal = 0.8
			elseif p_Bot.m_ActiveSpeedValue == BotMoveSpeeds.Sprint then
				s_SpeedVal = 1.0
			elseif p_Bot.m_ActiveSpeedValue == BotMoveSpeeds.Backwards then
				s_SpeedVal = -0.7
			end

			-- Reduce speed while attacking
			if p_Attacking then
				s_SpeedVal = s_SpeedVal * Config.SpeedFactorVehicleAttack
			end
		end

		-- Movent speed.
		if p_Bot.m_ActiveSpeedValue == BotMoveSpeeds.Backwards then
			p_Bot:_SetInput(EntryInputActionEnum.EIABrake, -s_SpeedVal)
		elseif p_Bot.m_ActiveSpeedValue ~= BotMoveSpeeds.NoMovement and self:_TurnsOnTheSpot(p_Bot) then
			return
		elseif p_Bot.m_ActiveSpeedValue ~= BotMoveSpeeds.NoMovement then
			-- Too fast for a bend: off the throttle, or on the brake.
			local s_Vehicle = p_Bot._BendLimit ~= nil and p_Bot.m_Player.controlledControllable or nil
			local s_TooFast = s_Vehicle ~= nil and self:_HorizontalSpeed(s_Vehicle) - p_Bot._BendLimit or 0.0
			if s_TooFast > 1.5 then
				p_Bot:_SetInput(EntryInputActionEnum.EIABrake, 1)
			elseif s_TooFast <= 0.0 then
				p_Bot:_SetInput(EntryInputActionEnum.EIAThrottle, s_SpeedVal)
			end
		else
			self:_HoldVehicle(p_Bot)
		end
	end
end

---@param p_Bot Bot
function VehicleMovement:UpdateTargetMovementVehicle(p_Bot, p_DeltaTime)
	if p_Bot._TargetPoint ~= nil then
		local s_VehiclePos = p_Bot.m_Player.controlledControllable.transform.trans
		local s_Distance = s_VehiclePos:Distance(p_Bot._TargetPoint.Position)

		if s_Distance < 3.0 then
			p_Bot._TargetPoint = p_Bot._NextTargetPoint

			if p_Bot._TargetPoint == nil then
				return
			end
		end

		local s_TargetPos = p_Bot._TargetPoint.Position
		-- Round another vehicle (UpdateTraffic).
		if p_Bot._TrafficDetour ~= nil then
			s_TargetPos = p_Bot._TrafficDetour.Position
		end
		local s_DifferenceY = s_TargetPos.z - s_VehiclePos.z
		local s_DifferenceX = s_TargetPos.x - s_VehiclePos.x
		if p_Bot._VehicleWaitTimer > 0.0 or s_DifferenceX ^ 2 + s_DifferenceY ^ 2 < VEHICLE_STEER_MIN_DISTANCE ^ 2 then
			-- Waiting for passengers, or the point is (nearly) under the vehicle (the first one of a path at its spawn):
			-- its direction is any, a tank turned on the spot towards it. Keep the heading.
			local s_Forward = p_Bot.m_Player.controlledControllable.transform.forward
			s_DifferenceY = s_Forward.z
			s_DifferenceX = s_Forward.x
		end
		local s_AtanDzDx = math.atan(s_DifferenceY, s_DifferenceX)
		local s_Yaw = (s_AtanDzDx > math.pi / 2) and (s_AtanDzDx - math.pi / 2) or (s_AtanDzDx + 3 * math.pi / 2)
		p_Bot._TargetYaw = s_Yaw
		p_Bot._TargetYawMovementVehicle = s_Yaw
	end
end

---@param p_Bot Bot
---@param p_DeltaTime number
function VehicleMovement:UpdateVehicleLookAround(p_Bot, p_DeltaTime)
	-- Move around a little.
	if m_Vehicles:IsVehicleType(p_Bot.m_ActiveVehicle, VehicleTypes.Gunship) then
		p_Bot._VehicleLookAroundTimer = p_Bot._VehicleLookAroundTimer + p_DeltaTime

		local s_TargetPosition = p_Bot.m_Player.controlledControllable.transform.trans:Clone()
		local s_Forward = p_Bot.m_Player.controlledControllable.transform.left:Clone()
		s_TargetPosition = s_TargetPosition + (s_Forward * 100)
		s_TargetPosition.y = s_TargetPosition.y - 50
		local s_Waypoint = {
			Position = s_TargetPosition,
		}

		p_Bot._TargetPoint = s_Waypoint
	else
		if p_Bot._VehicleMovableId >= 0 then
			p_Bot:UpdateLookAroundGlance(p_DeltaTime, 1.9, 0.08)

			local s_Pos = p_Bot.m_Player.controlledControllable.transform.forward
			local s_AtanDzDx = math.atan(s_Pos.z, s_Pos.x)
			local s_Yaw = (s_AtanDzDx > math.pi / 2) and (s_AtanDzDx - math.pi / 2) or (s_AtanDzDx + 3 * math.pi / 2)
			s_Yaw = s_Yaw + p_Bot._LookAroundYawOffset

			if s_Yaw < 0.0 then
				s_Yaw = s_Yaw + (2 * math.pi)
			elseif s_Yaw > (2 * math.pi) then
				s_Yaw = s_Yaw - (2 * math.pi)
			end

			p_Bot._TargetYaw = s_Yaw
			p_Bot._TargetPitch = p_Bot._LookAroundPitch
		end
	end
end

function VehicleMovement:rotate_vector(v, axis, angle)
	local cos_theta = math.cos(angle)
	local sin_theta = math.sin(angle)
	local dot = v:Dot(axis)
	local cross = v:Cross(axis)
	return (v * cos_theta + cross * sin_theta + axis * dot * (1 - cos_theta)):Normalize()
end

---The steering of the driver.
---@param p_Bot Bot
---@param p_DeltaYaw number the heading minus the one it should have
---@param p_Vehicle ControllableEntity
---@param p_DeltaTime number
---@return number
function VehicleMovement:_Steer(p_Bot, p_DeltaYaw, p_Vehicle, p_DeltaTime)
	if p_Bot.m_ActiveVehicle == nil or not p_Bot.m_ActiveVehicle.SwingsWhenSteering then
		return p_Bot._Pid_Drv_Yaw:Update(p_DeltaYaw, p_DeltaTime)
	end
	-- The error is the heading minus the target: the measurement has to be the other way round as well.
	local s_Forward = p_Vehicle.transform.forward
	return p_Bot._Pid_Drv_YawSwinging:Update(p_DeltaYaw, p_DeltaTime, -math.atan(s_Forward.z, s_Forward.x))
end

---@param p_Bot Bot
---@param p_Attacking boolean
---@param p_IsStationary boolean a stationary weapon (AA): the driver seat doesn't drive
---@param p_DeltaTime number
function VehicleMovement:UpdateYawVehicle(p_Bot, p_Attacking, p_IsStationary, p_DeltaTime)
	local s_DeltaYaw = 0
	local s_DeltaPitch = 0
	local s_CorrectGunYaw = false

	local s_Pos = nil

	-- Every access of an engine object (input, controlledControllable, ...) allocates. Read each one once.
	local s_Player = p_Bot.m_Player
	local s_Input = p_Bot.m_Input
	local s_Vehicle = s_Player.controlledControllable
	local s_EntryId = s_Player.controlledEntryId

	if m_Vehicles:IsVehicleType(p_Bot.m_ActiveVehicle, VehicleTypes.Gunship) then
		local s_Transform = s_Vehicle.physicsEntityBase:GetPartTransform(p_Bot._VehicleMovableId):ToLinearTransform()

		-- now rotate corresponding to the gun-alignment
		-- now modify the orientation as needed
		local s_forward = s_Transform.forward
		local s_left = s_Transform.left
		local s_up = s_Transform.up

		local s_Corrections = m_Vehicles:GetRotationOffsets(p_Bot.m_ActiveVehicle, s_EntryId, p_Bot._ActiveVehicleWeaponSlot)
		local s_YawCorr = -s_Corrections.x + Debug.Vars[6]
		local s_PitchCorr = -s_Corrections.y + Debug.Vars[7]

		local s_NewForward = self:rotate_vector(s_forward, s_up, s_YawCorr)
		local s_NewLeft = self:rotate_vector(s_left, s_up, s_YawCorr)

		local s_AdjustedForward = self:rotate_vector(s_NewForward, s_NewLeft, s_PitchCorr)
		local s_AdjustedUp = self:rotate_vector(s_up, s_NewLeft, s_PitchCorr)

		local s_LinearTransformNew = LinearTransform(s_NewLeft, s_AdjustedUp, s_AdjustedForward, s_Transform.trans)

		local s_Direction = Vec3.zero
		if p_Attacking then
			s_DeltaYaw, s_DeltaPitch = m_Utilities:GetDeviationToTarget(s_LinearTransformNew, p_Bot._AttackPosition)
			s_Direction = p_Bot._AttackPosition - s_LinearTransformNew.trans
		elseif p_Bot._TargetPoint then
			s_DeltaYaw, s_DeltaPitch = m_Utilities:GetDeviationToTarget(s_LinearTransformNew, p_Bot._TargetPoint.Position)
			s_Direction = p_Bot._TargetPoint.Position - s_LinearTransformNew.trans
		end

		-- Intentionally NOT the atan - pi/2 convention used elsewhere: the gunship's gunner entries are oriented
		-- differently in the engine, and the raw atan(dz, dx) is what lines up in-game (verified; see B49).
		p_Bot._TargetYaw = math.atan(s_Direction.z, s_Direction.x)
		p_Bot._TargetPitch = 0.0
		p_Bot:CheckTargetAngles()
	else
		p_Bot:CheckTargetAngles()
		if not p_Attacking then
			if s_EntryId == 0 and not p_IsStationary then
				local s_Euler = s_Vehicle.transform:ToQuatTransform(false).rotation:ToEuler()
				local s_Yaw = -s_Euler.x
				local s_Pitch = m_Utilities:GetPitchFromEuler(s_Euler)

				s_DeltaYaw = s_Yaw - p_Bot._TargetYaw
				s_DeltaPitch = s_Pitch - p_Bot._TargetPitch

				if p_Bot._VehicleMovableId >= 0 then
					s_Input:SetLevel(EntryInputActionEnum.EIAPitch, 0)
					local s_EulerGun = s_Vehicle.physicsEntityBase:GetPartTransform(p_Bot._VehicleMovableId).rotation:ToEuler()
					local s_DiffPos = s_Euler.x - s_EulerGun.x
					-- Prepare for moving gun back.
					p_Bot._LastVehicleYaw = s_Yaw

					if math.abs(s_DiffPos) > 0.08 then
						s_CorrectGunYaw = true
					end
				end
			else -- Passenger.
				if p_Bot._VehicleMovableId >= 0 then
					local s_Euler = s_Vehicle.physicsEntityBase:GetPartTransform(p_Bot._VehicleMovableId).rotation:ToEuler()
					local s_Yaw = -s_Euler.x
					local s_Pitch = m_Utilities:GetPitchFromEuler(s_Euler)

					s_DeltaPitch = s_Pitch - p_Bot._TargetPitch
					s_DeltaYaw = s_Yaw - p_Bot._TargetYaw
				end
			end
		else
			if p_Bot._VehicleMovableId >= 0 then
				local s_GunQuatTransform = s_Vehicle.physicsEntityBase:GetPartTransform(p_Bot._VehicleMovableId) --[[@as QuatTransform]]
				local s_Euler = s_GunQuatTransform.rotation:ToEuler()
				local s_Yaw = -s_Euler.x

				-- Compute the deviation in the gun's local frame. Turret/gun inputs rotate around the (tilted) vehicle axes,
				-- so comparing world yaw/pitch fails on slopes. Target direction is rebuilt from the world yaw/pitch
				-- (inverse of atan(dz, dx) - pi/2 used in VehicleAiming), which keeps the aim-error.
				local s_CosPitch = math.cos(p_Bot._TargetPitch)
				local s_GunTransform = s_GunQuatTransform:ToLinearTransform()
				s_DeltaYaw, s_DeltaPitch = m_Utilities:GetDeviationFromTransform(s_GunTransform,
					-math.sin(p_Bot._TargetYaw) * s_CosPitch, math.sin(p_Bot._TargetPitch), math.cos(p_Bot._TargetYaw) * s_CosPitch)
				-- The shot does not leave exactly along the part-forward (AimOffset = shot relative to part).
				local s_AimOffsetYaw, s_AimOffsetPitch = m_Vehicles:GetAimOffsets(p_Bot.m_ActiveVehicle, s_EntryId, p_Bot._ActiveVehicleWeaponSlot)
				s_DeltaYaw = s_DeltaYaw - s_AimOffsetYaw
				s_DeltaPitch = s_DeltaPitch - s_AimOffsetPitch

				-- Detect direction for moving gun back.
				local s_GunDeltaYaw = s_Yaw - p_Bot._LastVehicleYaw

				if s_GunDeltaYaw > math.pi then
					s_GunDeltaYaw = s_GunDeltaYaw - 2 * math.pi
				elseif s_GunDeltaYaw < -math.pi then
					s_GunDeltaYaw = s_GunDeltaYaw + 2 * math.pi
				end

				if s_GunDeltaYaw > 0 then
					p_Bot._VehicleDirBackPositive = false
				else
					p_Bot._VehicleDirBackPositive = true
				end
			elseif m_Vehicles:IsAirVehicle(p_Bot.m_ActiveVehicle) and s_EntryId == 0 then
				local s_Yaw, s_Pitch = m_Utilities:GetYawPitchRoll(s_Vehicle.transform)

				s_DeltaPitch = s_Pitch - p_Bot._TargetPitch
				s_DeltaYaw = s_Yaw - p_Bot._TargetYaw
			end
		end
	end

	if s_DeltaYaw > (math.pi + 0.2) then
		s_DeltaYaw = s_DeltaYaw - 2 * math.pi
	elseif s_DeltaYaw < -(math.pi + 0.2) then
		s_DeltaYaw = s_DeltaYaw + 2 * math.pi
	end

	local s_AbsDeltaYaw = math.abs(s_DeltaYaw)
	local s_AbsDeltaPitch = math.abs(s_DeltaPitch)

	s_Input.authoritativeAimingYaw = p_Bot._TargetYaw -- Always set yaw to let the FOV work.

	local s_TargetRangeForShooting = 0.15
	if s_AbsDeltaYaw < s_TargetRangeForShooting then
		p_Bot._FullVehicleSteering = false
		if p_Attacking and s_AbsDeltaPitch < s_TargetRangeForShooting then
			p_Bot._VehicleReadyToShoot = true
		end
	else
		p_Bot._FullVehicleSteering = true
		p_Bot._VehicleReadyToShoot = false
	end

	if not p_Attacking then
		if s_EntryId == 0 and not p_IsStationary then -- Driver.
			p_Bot._DrivingTurn = s_AbsDeltaYaw
			local s_Output = self:_Steer(p_Bot, s_DeltaYaw, s_Vehicle, p_DeltaTime)

			if p_Bot.m_ActiveSpeedValue == BotMoveSpeeds.Backwards or p_Bot._PivotBraking then
				s_Input:SetLevel(EntryInputActionEnum.EIAYaw, s_Output)
			else
				s_Input:SetLevel(EntryInputActionEnum.EIAYaw, -s_Output)
			end

			if s_CorrectGunYaw then
				if p_Bot._VehicleDirBackPositive then
					s_Input:SetLevel(EntryInputActionEnum.EIARoll, 1)
				else
					s_Input:SetLevel(EntryInputActionEnum.EIARoll, -1)
				end
			else
				s_Input:SetLevel(EntryInputActionEnum.EIARoll, 0)
			end
		else -- Passenger.
			if p_Bot._VehicleMovableId >= 0 then
				local s_Output = p_Bot._Pid_Att_Yaw:Update(s_DeltaYaw, p_DeltaTime)
				s_Input:SetLevel(EntryInputActionEnum.EIARoll, -s_Output)

				s_Output = p_Bot._Pid_Att_Pitch:Update(s_DeltaPitch, p_DeltaTime)
				s_Input:SetLevel(EntryInputActionEnum.EIAPitch, -s_Output)
			end
		end
	else -- Attacking.
		-- Yaw
		local s_Output = p_Bot._Pid_Att_Yaw:Update(s_DeltaYaw, p_DeltaTime)

		if p_Bot._VehicleMoveWhileShooting and s_EntryId == 0 and not p_IsStationary then -- Driver
			s_Pos = s_Vehicle.transform.forward
			local s_AtanDzDx = math.atan(s_Pos.z, s_Pos.x)
			local s_Yaw = (s_AtanDzDx > math.pi / 2) and (s_AtanDzDx - math.pi / 2) or (s_AtanDzDx + 3 * math.pi / 2)
			local s_DeltaYawDriving = s_Yaw - p_Bot._TargetYawMovementVehicle

			if s_DeltaYawDriving > (math.pi + 0.2) then
				s_DeltaYawDriving = s_DeltaYawDriving - 2 * math.pi
			elseif s_DeltaYawDriving < -(math.pi + 0.2) then
				s_DeltaYawDriving = s_DeltaYawDriving + 2 * math.pi
			end

			-- Slower in a turn: that is about the hull, not the gun. A T-90A shot and turned round at full throttle, 8 m off the
			-- road and down the slope (XP3_Alborz).
			p_Bot._DrivingTurn = math.abs(s_DeltaYawDriving)
			p_Bot._FullVehicleSteering = p_Bot._DrivingTurn >= s_TargetRangeForShooting

			local s_OutputDriving = self:_Steer(p_Bot, s_DeltaYawDriving, s_Vehicle, p_DeltaTime)

			if p_Bot.m_ActiveSpeedValue == BotMoveSpeeds.Backwards or p_Bot._PivotBraking then
				s_Input:SetLevel(EntryInputActionEnum.EIAYaw, s_OutputDriving)
			else
				s_Input:SetLevel(EntryInputActionEnum.EIAYaw, -s_OutputDriving)
			end
		else
			if m_Vehicles:IsVehicleType(p_Bot.m_ActiveVehicle, VehicleTypes.StationaryAA) then
				s_Input:SetLevel(EntryInputActionEnum.EIAYaw, -s_Output) -- Doubles the output of stationary AA → faster turret.
			else
				s_Input:SetLevel(EntryInputActionEnum.EIAYaw, 0)
			end
		end

		s_Input:SetLevel(EntryInputActionEnum.EIARoll, -s_Output)

		-- Pitch.
		s_Output = p_Bot._Pid_Att_Pitch:Update(s_DeltaPitch, p_DeltaTime)
		s_Input:SetLevel(EntryInputActionEnum.EIAPitch, -s_Output)
	end
end

if g_VehicleMovement == nil then
	---@type VehicleMovement
	g_VehicleMovement = VehicleMovement()
end

return g_VehicleMovement
