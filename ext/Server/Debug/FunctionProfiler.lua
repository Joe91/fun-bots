---@class FunctionProfiler
---@overload fun():FunctionProfiler
FunctionProfiler = class('FunctionProfiler')

-- Debug-profiling of single functions, only with Registry.DEBUG.ROUND_STATS_INTERVAL > 0: wraps the functions below
-- and sums their time and allocations into the profile of the BotManager. Printed with the round-stats.
-- The times are inclusive: a function contains the time of the functions it calls.
-- The timer of the server has a resolution of 1 ms, so single calls are not exact, but the sums over many calls are.

-- { class-name, instance-name or nil, { methods } }
local TARGETS = {
	{ 'Bot', nil, {
		'UpdateNormalMovement', 'UpdateShootMovement', 'UpdateMovementSprintToTarget', 'UpdateTargetMovement',
		'UpdateSpeedOfMovement', '_UpdateInputs', 'UpdateWeaponSelection', 'UpdateDeployAndReload', 'UpdateAiming',
		'UpdateAttacking', '_DetectObstacle', '_ObstacleHandling', '_JumpDetection', '_HandleSidwardsMovement',
		'_CheckAndDoPathSwitch', '_CheckForAction', '_CheckForVehicleActions', '_SetActiveVars', '_SetActiveVarsSlow',
		'_GetPathOffsetEntry', 'ApplyPathOffset', 'LookAround', 'UpdateObjective', 'ShootAt',
		'DeployIfPossible', 'UpdateDontAttackFlag', 'FindVehiclePath', '_UpdateRespawn', 'GetAttackDistance',
		'UpdateZoneMovement', '_CheckForZoneEntry', '_CheckForVehicleZoneEntry', 'TryEnterZoneAt', 'CanReach',
		'_ZoneDecide', '_ZoneRejoin', '_ZoneReplan', '_ZoneRouteTo', '_ZoneDriveTo', '_ZoneBestExit', '_ZoneSmooth', '_ZoneAction',
		'UpdateBorder', '_TryBreach',
	} },
	{ 'NavRoutes', 'g_NavRoutes', { '_Ensure', '_MeshField', '_Field', '_JunctionCosts', '_Crowd', 'Next', 'Step', 'OnEngineUpdate' } },
	{ 'NavZones', 'g_NavZones', { 'Closest', 'ZoneAtVisible', 'Route' } },
	{ 'NodeCollection', 'g_NodeCollection', { 'ObjectiveDirection', 'VehicleStep', '_BuildVehicleField', 'UpdateVehicleFields' } },
	{ 'PathSwitcher', 'g_PathSwitcher', { 'GetNewPath' } },
	{ 'VehicleMovement', 'g_VehicleMovement', {
		'UpdateNormalMovementVehicle', 'UpdateShootMovementVehicle', 'UpdateSpeedOfMovementVehicle',
		'UpdateTargetMovementVehicle', 'UpdateYawVehicle', '_DetectObstacle', 'UpdateVehicleLookAround',
		'_StraightenDrive', '_BendSpeed',
	} },
	{ 'VehicleAiming', 'g_VehicleAiming', { 'UpdateAimingVehicle' } },
	{ 'VehicleAttacking', 'g_VehicleAttacking', { 'UpdateAttackingVehicle', 'UpdateAttackStationaryAAVehicle' } },
	{ 'VehicleWeaponHandling', 'g_VehicleWeaponHandling', { 'UpdateWeaponSelectionVehicle', 'UpdateReloadVehicle' } },
	{ 'VehicleJetControl', 'g_VehicleJetControl', { 'UpdateMovementJet', 'UpdateYawJet' } },
	{ 'VehicleChopperControl', 'g_VehicleChopperControl', {
		'UpdateMovementChopper', 'UpdateTargetMovementChopper', 'UpdateYawChopperPilot',
	} },
	{ 'BotManager', 'g_BotManager', {
		'_CheckForBotBotAttack', '_DispatchRaycastsBotBotAttack', '_CheckForBotBotRevive', 'OnSoldierDamage',
		'OnClientRaycastResults', 'RefreshTables', 'CreateBot', 'SpawnBot', 'GetKitCount',
	} },
	{ 'ServerRaycasts', 'g_ServerRaycasts', { 'CheckSight', 'UpdatePlayerChecks' } },
	{ 'GameDirector', 'g_GameDirector', {
		'OnEngineUpdate', 'FindClosestPath', '_CheckProgressOffMesh', '_CheckStranded', '_CheckObjectiveProgress',
		'_CheckVehicleProgress', '_RefreshVehicleEntities', '_RefreshVehicleObjectives', '_UpdateValidObjectives',
		'_CanReach', 'GetMcom',
	} },
	{ 'BotSpawner', 'g_BotSpawner', {
		'OnEngineUpdate', 'UpdateBotAmountAndTeam', '_SpawnSingleWayBot', '_GetSpawnPoint', '_SpawnBot', '_SelectLoadout',
		'_SetBotWeapons', '_SetKitAndAppearance', '_GetCustomization', '_TriggerSpawn', '_ApplyKitLimit',
	} },
	{ 'DebugBridge', 'g_DebugBridge', { 'OnEngineUpdate', '_TakeSnapshot', '_Send' } },
}

---@param p_Name string
---@param p_Start number
---@param p_Mem number
---@return ...
local function _Record(p_Name, p_Start, p_Mem, ...)
	local s_Profile = g_BotManager and g_BotManager._ProfileStats
	if s_Profile then
		local s_Functions = s_Profile.Functions
		if s_Functions == nil then
			s_Functions = {}
			s_Profile.Functions = s_Functions
		end
		local s_Entry = s_Functions[p_Name]
		if s_Entry == nil then
			s_Entry = { Total = 0, Max = 0, Count = 0, AllocKb = 0 }
			s_Functions[p_Name] = s_Entry
		end
		local s_Ms = (SharedUtils:GetTimeNS() - p_Start) / 1000000
		s_Entry.Total = s_Entry.Total + s_Ms
		s_Entry.Max = math.max(s_Entry.Max, s_Ms)
		s_Entry.Count = s_Entry.Count + 1
		-- Only exact while no GC step runs inside, otherwise freed memory is subtracted.
		s_Entry.AllocKb = s_Entry.AllocKb + math.max(0, collectgarbage("count") - p_Mem)
	end
	return ...
end

---@param p_Name string
---@param p_Function function
---@return function
local function _Wrap(p_Name, p_Function)
	return function(...)
		-- The arguments are evaluated in order: start-time and memory before the call.
		return _Record(p_Name, SharedUtils:GetTimeNS(), collectgarbage("count"), p_Function(...))
	end
end

function FunctionProfiler:__init()
	self._Enabled = false
	if Registry.DEBUG.ROUND_STATS_INTERVAL > 0 then
		self:Enable()
	end
end

---Wraps the functions (once, until the mod is loaded again). Also via the debug-bridge command profile_functions.
---@return integer @wrapped functions
function FunctionProfiler:Enable()
	if self._Enabled then
		return 0
	end
	self._Enabled = true

	local s_Count = 0
	for l_Index = 1, #TARGETS do
		local l_Target = TARGETS[l_Index]
		local s_Class = _G[l_Target[1]]
		local s_Instance = l_Target[2] and _G[l_Target[2]] or nil

		for _, l_Method in ipairs(l_Target[3]) do
			local s_Name = l_Target[1] .. ':' .. l_Method
			-- Wrap the class for new instances and the instance for the existing singleton.
			if s_Class ~= nil and type(s_Class[l_Method]) == 'function' then
				s_Class[l_Method] = _Wrap(s_Name, s_Class[l_Method])
				s_Count = s_Count + 1
			end
			if s_Instance ~= nil and type(s_Instance[l_Method]) == 'function' then
				s_Instance[l_Method] = s_Class ~= nil and s_Class[l_Method] or _Wrap(s_Name, s_Instance[l_Method])
			end
		end
	end

	-- The collectors of the debug-bridge are registered as callbacks.
	local s_Bridge = _G['g_DebugBridge']
	if s_Bridge ~= nil then
		for _, l_Collector in ipairs(s_Bridge._Collectors) do
			l_Collector.Callback = _Wrap('Collector:' .. l_Collector.Name, l_Collector.Callback)
			s_Count = s_Count + 1
		end
	end
	if json ~= nil and type(json.encode) == 'function' then
		json.encode = _Wrap('json.encode', json.encode) -- luacheck: ignore 122
		s_Count = s_Count + 1
	end

	print('[FunctionProfiler] ' .. s_Count .. ' functions wrapped')
	return s_Count
end

if g_FunctionProfiler == nil then
	---@type FunctionProfiler
	g_FunctionProfiler = FunctionProfiler()
end

return g_FunctionProfiler
