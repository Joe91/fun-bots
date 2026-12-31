---@type NodeCollection
local m_NodeCollection = require('NodeCollection')

---@type Vehicles
local m_Vehicles = require('Vehicles')
---@type DebugBridge
local m_DebugBridge = require('Debug/DebugBridge')

-- An engineer who drives a tank or an IFV gets out and repairs it: below this share of its health, when it wasn't hit and
-- the bot saw no target for REPAIR_QUIET seconds, no enemy is within REPAIR_ENEMY_RANGE metres and it stands. Next try
-- after REPAIR_COOLDOWN seconds. REPAIR_DONE: share of the health it is done at. A burning one is lost within half a
-- minute (.._BURNING): sooner after the last hit, and closer to an enemy, also with a target (REPAIR_QUIET_ATTACKING: in
-- a duel of tanks there is always one, the crews burned with their tank).
local REPAIR_BELOW = 0.75
local REPAIR_QUIET = 4.0
local REPAIR_ENEMY_RANGE = 35.0
local REPAIR_QUIET_BURNING = 1.5
local REPAIR_QUIET_ATTACKING = 3.0
local REPAIR_ENEMY_RANGE_BURNING = 20.0
local REPAIR_COOLDOWN = 45.0
local REPAIR_COOLDOWN_BURNING = 15.0
local REPAIR_DONE = 0.97
local REPAIR_MAX_SPEED = 0.5
-- A burning vehicle: the key for the extinguisher again after this many seconds (it may not be ready).
local EXTINGUISHER_INTERVAL = 2.0

---The driver of a damaged vehicle: stops, then gets out to repair it (see REPAIR_BELOW).
---@param p_Vehicle ControllableEntity
---@param p_Attacking boolean
function Bot:_CheckOwnRepair(p_Vehicle, p_Attacking)
	if self.m_Kit ~= BotKits.Engineer or self.m_Player.controlledEntryId ~= 0 or self._ExitVehicleActive
		or not m_Vehicles:IsRepairedByCrew(self.m_ActiveVehicle) then
		return
	end
	local s_Now = SharedUtils:GetTime()
	local s_Physics = PhysicsEntity(p_Vehicle)
	local s_Health = s_Physics.internalHealth
	local s_Known = g_GameDirector:NoteVehicleHealth(p_Vehicle, s_Health)
	local s_Burning = g_GameDirector:IsBurning(p_Vehicle)
	if p_Attacking and not s_Burning then
		return
	end
	local s_Quiet = p_Attacking and REPAIR_QUIET_ATTACKING or (s_Burning and REPAIR_QUIET_BURNING or REPAIR_QUIET)
	local s_EnemyRange = s_Burning and REPAIR_ENEMY_RANGE_BURNING or REPAIR_ENEMY_RANGE
	if s_Health >= s_Known.Full * REPAIR_BELOW or s_Known.Time - s_Known.HitTime < s_Quiet
		or (not p_Attacking and self.m_StateTimer < s_Quiet) or s_Now < (self._NextOwnRepair or 0.0) then
		return
	end
	local s_Position = p_Vehicle.transform.trans
	local s_Players = PlayerManager:GetPlayers()
	for l_Index = 1, #s_Players do
		local l_Player = s_Players[l_Index]
		if l_Player.teamId ~= self.m_Player.teamId and l_Player.soldier ~= nil
			and l_Player.soldier.worldTransform.trans:Distance(s_Position) < s_EnemyRange then
			return
		end
	end
	-- Stop first.
	if s_Physics.velocity.magnitude > REPAIR_MAX_SPEED then
		if p_Attacking then
			-- Shoots standing (StateInVehicleAttacking).
			self._VehicleMoveWhileShooting = false
			self.m_StateTimer = 2.0
		else
			self._VehicleWaitTimer = math.max(self._VehicleWaitTimer, 1.0)
		end
		return
	end
	self._NextOwnRepair = s_Now + (s_Burning and REPAIR_COOLDOWN_BURNING or REPAIR_COOLDOWN)
	self._OwnRepairEntity = p_Vehicle
	g_GameDirector:SetRepairedBy(p_Vehicle, self.m_Id)
	if m_DebugBridge.m_Enabled then
		m_DebugBridge:Event('own_repair', { bot = self.m_Id, health = math.floor(s_Health), full = math.floor(s_Known.Full),
			burning = s_Burning, attacking = p_Attacking,
			pos = DebugBridge.Vec(s_Position) })
	end
	self:ExitVehicle()
end

---Out of its damaged vehicle: repair it. The action for a vehicle of a player, with the bot as its own player.
function Bot:_StartOwnRepair()
	self._ActiveAction = BotActionFlags.RepairActive
	self._RepairVehicleEntity = self._OwnRepairEntity
	self._LastVehicleHealth = 0.0
	self._OwnRepairSoldierHealth = self.m_Player.soldier.health
	self._ShootPlayerId = self.m_Player.id
	self._ShootPlayer = self.m_Player
	self._ShootPlayerVehicleType = VehicleTypes.NoVehicle
	self._ShootModeTimer = Registry.BOT.MAX_TIME_TRY_REPAIR
end

---While it repairs its own vehicle: whether to stop (repaired, or the bot is hit).
---@param p_Health number of the vehicle
---@return boolean
function Bot:_OwnRepairOver(p_Health)
	if self._OwnRepairEntity == nil then
		return false
	end
	return p_Health >= g_GameDirector:NoteVehicleHealth(self._OwnRepairEntity, p_Health).Full * REPAIR_DONE
		or self.m_Player.soldier.health < self._OwnRepairSoldierHealth - 1.0
end

---The repair of its own vehicle ended (done, hit, or no progress): back in.
---@return boolean true if it got in
function Bot:_EndOwnRepair()
	local s_Entity = self._OwnRepairEntity
	self._OwnRepairEntity = nil
	local s_Ok, s_Position = pcall(function() return s_Entity.transform.trans:Clone() end)
	if not s_Ok or s_Position == nil then
		return false
	end
	g_GameDirector:SetRepairedBy(s_Entity, nil)
	local s_Code = self:_EnterVehicleEntity(s_Entity, false)
	if m_DebugBridge.m_Enabled then
		m_DebugBridge:Event('own_repair_done', { bot = self.m_Id, health = math.floor(PhysicsEntity(s_Entity).internalHealth),
			code = s_Code, pos = DebugBridge.Vec(s_Position) })
	end
	if s_Code ~= 0 then
		return false
	end
	-- It stood there for the repair, no waiting for passengers.
	self._VehicleWaitTimer = math.min(self._VehicleWaitTimer, 0.5)
	self.m_Zone = nil
	self._ShootWayPoints = {}
	self:FindVehiclePath(s_Position)
	return true
end

-- For vehicles to block missiles this fires a flare or smoke.
---@param p_TimeDelay number
function Bot:FireFlareSmoke(p_TimeDelay)
	self:_SetDelayedInput(EntryInputActionEnum.EIAFireCountermeasure, 1, p_TimeDelay)
end

---The driver of a burning vehicle uses its extinguisher.
---@param p_Vehicle ControllableEntity
function Bot:_CheckExtinguisher(p_Vehicle)
	if self._HasExtinguisher and self.m_Player.controlledEntryId == 0 and g_GameDirector:IsBurning(p_Vehicle) then
		local s_Now = SharedUtils:GetTime()
		if s_Now - (self._ExtinguisherTime or 0.0) >= EXTINGUISHER_INTERVAL then
			self._ExtinguisherTime = s_Now
			self:_SetInput(EntryInputActionEnum.EIAFireCountermeasure, 1)
		end
	end
end

---@return boolean
function Bot:_DoExitVehicle()
	if self._ExitVehicleActive then
		self:AbortAttack()
		local s_Vehicle = self.m_Player.controlledControllable
		if s_Vehicle ~= nil and s_Vehicle.typeInfo.name == "ServerSoldierEntity" then
			s_Vehicle = self.m_Player.attachedControllable
		end
		if s_Vehicle ~= nil then
			self._LeftVehicle = 'vehicle ' .. tostring(s_Vehicle.instanceId)
			self._LeftVehicleUntil = SharedUtils:GetTime() + Registry.GAME_DIRECTOR.LEFT_VEHICLE_TIME
			self._ExitedAt = { Position = s_Vehicle.transform.trans:Clone(), Time = SharedUtils:GetTime() }
		end
		self.m_Player:ExitVehicle(true, false)
		self:_OnFootAgain()
		if self._OwnRepairEntity ~= nil then
			self:_StartOwnRepair()
		end
		return true
	end

	return false
end

---Out of the vehicle (got out, or the vehicle is gone): on foot again, on the closest path, onto the mesh where it lands.
function Bot:_OnFootAgain()
	self.m_ActiveVehicle = nil
	self._ChopperStartHeight = nil
	self._GroundAhead = nil
	self._ChopperRecoverTime = 0.0
	self._ChopperWedgedTime = 0.0
	self._ChopperBackOffTime = 0.0
	self._VehicleStart = nil
	self._StartTurn = nil
	self._StartWait = nil
	-- The zone it had in the vehicle (the vehicle-network of a zone, or where it got in) is no way on foot: onto the
	-- mesh where it lands (_MeshAfterExit). MP_001: two bots out of a LAV-25 tried for 50 s to get to a point of the
	-- vehicle-network of the base 50 m away.
	self.m_Zone = nil
	self:SetState(g_BotStates.States.Moving)
	local s_Node = g_GameDirector:FindClosestPath(self.m_Player.soldier.worldTransform.trans:Clone(), false, true, nil)

	if s_Node ~= nil then
		-- Switch to foot, towards the objective (as _LeaveZone). Not always forward: XP5_003, out of a vehicle 70 m from A,
		-- the bot walked a road away from it for two minutes.
		self._InvertPathDirection = false
		self._PathIndex = s_Node.PathIndex
		self._CurrentWayPoint = s_Node.PointIndex
		self._LastWayDistance = 1000.0
		if self._Objective ~= '' then
			local s_Direction = g_NavRoutes ~= nil and g_NavRoutes:Direction(s_Node, self._Objective, self.m_RouteSeed) or nil
			s_Direction = s_Direction or m_NodeCollection:ObjectiveDirection(s_Node, self._Objective, false)
			if s_Direction then
				self._InvertPathDirection = (s_Direction == 'Previous')
			end
		end
	end
	self._KillYourselfTimer = 0.0
	-- Onto the mesh where it lands (UpdateNormalMovement): the closest waypoint from the air can be far off.
	self._MeshAfterExit = true
	-- The stuck-handling of the vehicle must not continue on foot.
	self._StuckTimer = 0.0
	self._StuckRerouteCount = 0
	self._ObstacleRetryCounter = 0
	self:_ResetObstacleSequence()
	self._ExitVehicleActive = false
	self._DontAttackPlayers = false
end

function Bot:ExitVehicle()
	self._ExitVehicleActive = true
end
