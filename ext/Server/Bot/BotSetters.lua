---@type NodeCollection
local m_NodeCollection = require('NodeCollection')

---@param p_State any
function Bot:SetState(p_State)
	self.m_ActiveState = p_State
	self.m_StateTimer = 0.0
end

---@param p_Player Player
function Bot:SetVarsStatic(p_Player)
	self._SpawnMode = BotSpawnModes.NoRespawn
	self._PathIndex = 0
	self._Respawning = false
	self._Shoot = false
	self._TargetPlayer = p_Player
	self:SetState(g_BotStates.States.StaticMovement)
	self.m_ActiveMoveMode = BotMoveModes.Standstill
end

---@param p_Player Player|nil
---@param p_UseRandomWay boolean
---@param p_PathIndex integer
---@param p_CurrentWayPoint any To-do: add emmylua type
---@param p_InverseDirection boolean
function Bot:SetVarsWay(p_Player, p_UseRandomWay, p_PathIndex, p_CurrentWayPoint, p_InverseDirection)
	if p_UseRandomWay then
		self._SpawnMode = BotSpawnModes.RespawnRandomPath
		self._TargetPlayer = nil
		self._Shoot = Globals.AttackWayBots
		self._Respawning = Globals.RespawnWayBots
	else
		self._SpawnMode = BotSpawnModes.RespawnFixedPath
		self._TargetPlayer = p_Player
		self._Shoot = false
		self._Respawning = false
	end

	self.m_ActiveMoveMode = BotMoveModes.Paths
	self._PathIndex = p_PathIndex
	self._CurrentWayPoint = p_CurrentWayPoint
	self._InvertPathDirection = p_InverseDirection
end

---@param p_MoveMode BotMoveModes|integer
function Bot:SetMoveMode(p_MoveMode)
	if not g_BotStates:IsStaticState(self.m_ActiveState) then
		self:SetState(g_BotStates.States.StaticMovement)
	end
	self.m_ActiveMoveMode = p_MoveMode
end

---@param p_Respawn boolean
function Bot:SetRespawn(p_Respawn)
	self._Respawning = p_Respawn
end

---@param p_Shoot boolean
function Bot:SetShoot(p_Shoot)
	self._Shoot = p_Shoot
end

---The direction the bot drives on its road: a new objective behind it counts the turn. Nil: on foot, or not started yet.
---@param p_Point Waypoint
---@return { x: number, z: number }|nil
function Bot:_DrivingDirection(p_Point)
	if self._VehicleStart == nil or self.m_Player.controlledEntryId ~= 0 then
		return nil
	end
	return m_NodeCollection:VehicleHeading(p_Point, self._InvertPathDirection)
end

function Bot:SetObjectiveIfPossible(p_Objective, p_ObjectiveMode)
	if self._Objective ~= p_Objective and p_Objective ~= '' then
		-- On the mesh: if a route leads there (NavRoutes), e.g. to the path of a vehicle.
		if self.m_Zone ~= nil and not self.m_Zone.Vehicle and g_NavRoutes ~= nil and g_NavRoutes:Knows(p_Objective) then
			self._Objective = p_Objective
			self._ObjectiveMode = p_ObjectiveMode
			return true
		end
		local s_Point = m_NodeCollection:Get(self._CurrentWayPoint, self._PathIndex)

		if s_Point ~= nil then
			local s_Direction, s_BestWaypoint, s_Later = m_NodeCollection:ObjectiveDirection(s_Point, p_Objective,
				g_BotStates:IsInVehicleState(self.m_ActiveState), self:_DrivingDirection(s_Point), true)
			-- The way is still searched: it goes there for now, and drops it if there is none (UpdateNormalMovement).
			if s_BestWaypoint or s_Later then
				self._Objective = p_Objective
				self._ObjectiveMode = p_ObjectiveMode
				self._HeadLater = s_Later == true
				if s_Direction then
					self._InvertPathDirection = (s_Direction == 'Previous')
				end
				return true
			end
		end
	end
	return false
end

function Bot:SetObjective(p_Objective, p_ObjectiveMode)
	if self._Objective ~= p_Objective or p_ObjectiveMode ~= self._ObjectiveMode then
		-- Sent to a vehicle (again): its action-node counts, also if the bot failed to get in there before.
		if p_Objective ~= nil and p_Objective ~= '' and g_GameDirector:IsVehicleEnterPath(p_Objective) then
			self._LastActionId = nil
		end
		-- A vehicle given up on foot (no way there from here, gone for a moment, no seat): not that one again at once.
		-- Else the GameDirector gave it back the next cycle, the bot turned to it and away from it every 1.5 s
		-- (MP_013: round and round on a path next to a parked vehicle).
		local s_Old = self._Objective
		if s_Old ~= nil and s_Old:sub(1, 8) == 'vehicle ' and p_Objective ~= s_Old and self.m_ActiveVehicle == nil then
			local s_Until = SharedUtils:GetTime() + Registry.GAME_DIRECTOR.VEHICLE_RETRY_TIME
			if self._LeftVehicle ~= s_Old or self._LeftVehicleUntil < s_Until then
				self._LeftVehicle = s_Old
				self._LeftVehicleUntil = s_Until
			end
		end
		self._Objective = p_Objective or ''
		self._ObjectiveMode = p_ObjectiveMode or BotObjectiveModes.Default
		self:_HeadForObjective()
	end
end

---Turns the bot on its path to where its objective is. On foot it goes on as it did until the way is found (_HeadLater,
---UpdateNormalMovement asks again): the search took 160 ms at once on XP3_Desert. On the mesh the direction on the last
---path doesn't matter, _LeaveZone asks for it.
---@return boolean false if no way leads there from its path
function Bot:_HeadForObjective()
	self._HeadLater = false
	if self.m_Zone ~= nil and not self.m_Zone.Vehicle then
		return true
	end
	local s_Point = m_NodeCollection:Get(self._CurrentWayPoint, self._PathIndex)
	if s_Point == nil then
		return true
	end
	local s_Direction, s_BestWaypoint, s_Later = m_NodeCollection:ObjectiveDirection(s_Point, self._Objective,
		g_BotStates:IsInVehicleState(self.m_ActiveState), self:_DrivingDirection(s_Point), true)
	if s_Direction then
		self._InvertPathDirection = (s_Direction == 'Previous')
	end
	self._HeadLater = s_Later == true
	return s_BestWaypoint ~= nil or self._HeadLater
end

---@param p_Input EntryInputActionEnum|integer
---@param p_Value number
function Bot:_SetInput(p_Input, p_Value)
	-- Update the entry in place: this runs many times per frame, a new table each time only feeds the GC.
	local s_ActiveInput = self.m_ActiveInputs[p_Input]
	if s_ActiveInput then
		s_ActiveInput.value = p_Value
		s_ActiveInput.reset = p_Value == 0
	else
		self.m_ActiveInputs[p_Input] = {
			value = p_Value,
			reset = p_Value == 0,
		}
	end
end

---@param p_Input EntryInputActionEnum|integer
---@param p_Value number
---@param p_Delay number
function Bot:_SetDelayedInput(p_Input, p_Value, p_Delay)
	table.insert(self.m_DelayedInputs, {
		input = p_Input,
		delay = p_Delay,
		value = p_Value,
	})
end

function Bot:_SetActiveVarsSlow()
	if self._ShootPlayer ~= nil then
		-- only needed on change
		local s_PlayerData = g_PlayerData:GetData(self._ShootPlayerId)
		if s_PlayerData then
			self._ShootPlayerVehicleType = s_PlayerData.Vehicle
		else
			self._ShootPlayerVehicleType = VehicleTypes.NoVehicle
		end
	end
end

function Bot:_SetActiveVars()
	if Config.BotWeapon == BotWeapons.Knife then
		self.m_KnifeMode = true
	else
		self.m_KnifeMode = false
	end
end

function Bot:SetActiveDelay(p_Time)
	self._ActiveDelay = p_Time
end

function Bot:ResetVehicleTimer()
	self._VehicleWaitTimer = 0.0
end

function Bot:ResetVars()
	self._SpawnMode = BotSpawnModes.NoRespawn
	self._KitInUse = false
	self._ActiveAction = BotActionFlags.NoActionActive
	self._PathIndex = 0
	self._Respawning = false
	self._Shoot = false
	self._TargetPlayer = nil
	self._ShootPlayer = nil
	self._ShootPlayerId = -1
	self._InvertPathDirection = false
	self._ExitVehicleActive = false
	self._ShotTimer = 0.0
	self._SoundTimer = 30.0
	self._ActiveDelay = 0.0
	self._TargetPoint = nil
	self._NextTargetPoint = nil
	self._KnifeWayPositions = {}
	self._ShootWayPoints = {}
	self._FollowWayPoints = {}
	self._SpawnDelayTimer = 0.0
	self._KillYourselfTimer = 0.0
	self._OffMeshTarget = nil
	self._OffMeshBlocked = nil
	self._RocketCooldownTimer = 0.0
	self._SpawnProtectionTimer = 0.0
	self._Objective = ''
	self._WeaponToUse = BotWeapons.Primary
end

function Bot:ResetSpawnVars()
	-- Spawned (or in a vehicle): on the waypoints again.
	self.m_Zone = nil
	self.m_ZoneGiveUps = 0
	self.m_RouteSeed = math.random() * 1000.0
	self.m_Border = nil
	-- Timers
	self._SpawnDelayTimer = 0.0
	self._WayWaitTimer = 0.0
	self._VehicleWaitTimer = 0.0
	self._VehicleWaited = 0.0
	self._OwnRepairEntity = nil
	self._VehicleLookAroundTimer = 0.0
	self._LookAroundYawOffset = 0.0
	self._LookAroundYawGoal = 0.0
	self._LookAroundPitch = 0.0
	self._LookAroundPitchGoal = 0.0
	self._LookAroundSide = 1
	self._LookAroundBaseYaw = 0.0
	self._LookAroundLastTime = 0.0
	self._VehicleSeatTimer = 0.0
	self._VehicleTakeoffTimer = 0.0
	self._ObstacleSequenceTimer = 0.0
	self._StuckTimer = 0.0
	self._SoundTimer = 30.0
	self._ShotTimer = 0.0
	self._VehicleSecondaryWeaponTimer = 0.0
	self._ShootModeTimer = 0.0
	self._ReloadTimer = 0.0
	self._AttackModeMoveTimer = 0.0
	self._MeleeCooldownTimer = 0.0
	self._ShootTraceTimer = 0.0
	self._ActionTimer = 0.0
	self._DefendTimer = 0.0
	self._SidewardsTimer = 0.0
	self._KillYourselfTimer = 0.0
	self._OffMeshTarget = nil
	self._RocketCooldownTimer = 0.0
	self._SpawnProtectionTimer = 2.0
	self._DeployTimer = MathUtils:GetRandomInt(1, Config.DeployCycle)

	self._ObstacleRetryCounter = 0
	self._StuckRerouteCount = 0
	self._Breach = nil
	self._BreachKey = nil
	self._BreachCount = 0
	self._MeshAfterExit = false
	self._ExitedAt = nil
	self._MeshRetryTimer = 0.0
	-- The node of the paths the bot decided at last (NavRoutes:Step): it doesn't go straight back there.
	self._NavCame = nil
	self.m_RecentExits = nil
	self._ChaseTime = 0.0
	self._ChopperStartHeight = nil
	self._GroundAhead = nil
	self._GroundProbeTime = 0.0
	self._ChopperRecoverTime = 0.0
	self._ChopperWedgedTime = 0.0
	self._ChopperBackOffTime = 0.0
	self._PassengerExitTime = nil
	self._FlagDrive = nil
	self._LeftVehicle = nil
	self._LeftVehicleUntil = 0.0
	self._StrandedTime = 0.0
	self._ProgressObjective = nil
	self._VehicleAnchor = nil
	self._VehicleGoal = nil
	self._VehicleStart = nil
	self._StartTurn = nil
	self._StartWait = nil
	self._TrafficDetour = nil
	self._TrafficWait = 0.0
	self._TrafficBraking = false
	self._TurnPlan = nil
	self._DrivingTurn = 0.0
	self._Pivot = nil
	self._PivotBraking = false
	self._BendLimit = nil
	self._RouteAhead = nil
	self._TrafficState = nil
	self._VehicleGoalBest = 0.0
	self._VehicleGoalTime = 0.0
	self._LowSpeedTimer = 0.0
	self._NoProgressTimer = 0.0
	self._ProgressNode = nil
	self._ObstacleStartDistance = 0.0
	self._CrowdTime = 0.0
	self._CrowdStepTimer = 0.0
	self._CrowdStrafe = nil
	self._LastWayDistance = 1000.0
	self._LastActionId = -1
	self._ShootPlayer = nil
	self._FollowTargetPlayer = nil
	self._RemoteWalk = nil
	self._DontAttackPlayers = false
	self._ShootPlayerId = -1
	self._AttackMode = BotAttackModes.RandomNotSet
	self._ShootWayPoints = {}
	self._FollowWayPoints = {}

	self._TargetPoint = nil
	self._NextTargetPoint = nil
	self._ActiveAction = BotActionFlags.NoActionActive
	self._KnifeWayPositions = {}

	-- New lane for the path-offset every life. Starts centered and fades in.
	self.m_PathLane = nil
	self.m_OffsetDistance = 0.0
	self.m_OffsetFactor = 0.0
	self.m_OffsetCenterTimer = 0.0
	self.m_PathOffsetCache = {}
	self._ActiveDelay = 0.0
	self._TargetPitch = 0.0
	self._Objective = '' -- Reset objective on spawn, as another spawn-point might have chosen...
	self._WeaponToUse = BotWeapons.Primary

	self.m_HasBeacon = false
	self.m_DontRevive = false
	self._JetAbortAttackActive = false
	self._JetTakeoffActive = false
	self._VehicleReadyToShoot = false
	self._FullVehicleSteering = false
	self._VehicleDirBackPositive = false
	self._ExitVehicleActive = false
	self._OnSwitch = false
	self._VehicleMoveWhileShooting = false
	self._FireCycleModifier = 1.0 -- don't init it at all on spawn?

	self.m_AttackPriority = 1
	self.m_DelayedInputs = {}

	self._Pid_Drv_Yaw:Reset()
	self._Pid_Drv_YawSwinging:Reset()
	self._Pid_Drv_Throttle:Reset()
	self._Pid_Drv_YawChopper:Reset()
	self._Pid_Drv_Height:Reset()
	self._Pid_Drv_Tilt:Reset()
	self._Pid_Drv_Roll:Reset()
	self._Pid_Jet_Pitch:Reset()
	self._Pid_Jet_Yaw:Reset()
	self._JetTargetAcceleration.TargetId = nil
	self._Pid_Att_Yaw:Reset()
	self._Pid_Att_Pitch:Reset()

	-- Reset all input-vars.
	---@type EntryInputActionEnum
	for l_EIA = 0, 36 do
		self.m_ActiveInputs[l_EIA] = {
			value = 0,
			reset = false,
		}
		self.m_Input:SetLevel(l_EIA, 0.0)
	end
end

---@param p_FlagValue integer|BotActionFlags|nil
function Bot:_ResetActionFlag(p_FlagValue)
	if p_FlagValue == nil then
		self._ActiveAction = BotActionFlags.NoActionActive
	else
		if self._ActiveAction == p_FlagValue then
			self._ActiveAction = BotActionFlags.NoActionActive
		end
	end
end
