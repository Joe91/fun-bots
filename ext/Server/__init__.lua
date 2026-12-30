---@class FunBotServer
---@overload fun():FunBotServer
FunBotServer = class('FunBotServer')

-- The registry should be loaded first before loading anything else.
require('__shared/Registry/Registry')

require('__shared/Debug')
require('__shared/Config')
require('__shared/Constants/BotBehavior')
require('__shared/Constants/BotColors')
require('__shared/Constants/BotNames')
require('__shared/Constants/BotKits')
require('__shared/Constants/BotWeapons')
require('__shared/Constants/BotAttributes')
require('__shared/Constants/GmSpecialWeapons')
require('__shared/Constants/WeaponSets')
require('__shared/Constants/WeaponTypes')
require('__shared/Constants/BotAttackModes')
require('__shared/Constants/BotMoveSpeeds')
require('__shared/Constants/SpawnModes')
require('__shared/Constants/TeamSwitchModes')
require('__shared/Languages/Languages')
require('__shared/Settings/Type')
require('__shared/Settings/UpdateFlag')
require('__shared/Settings/BotEnums')
require('__shared/Settings/Range')
require('__shared/Settings/SettingsDefinition')
require('__shared/WeaponList')
require('__shared/EbxEditUtils')
require('__shared/Utils/Logger')
---@type GarbageCollector
local m_GarbageCollector = require('__shared/Utils/GarbageCollector')
require('Vehicles')
require('UIServer')
require('BotStates/BotStates')
require('UIPathMenu')
require('Model/Globals')
require('Constants/Permissions')

---@type Logger
local m_Logger = Logger("FunBotServer", Debug.Server.INFO)

require('__shared/Utilities')

---@type NodeEditor
local m_NodeEditor = require('NodeEditor')
---@type Language
local m_Language = require('__shared/Language')
---@type SettingsManager
local m_SettingsManager = require('SettingsManager')
---@type BotManager
local m_BotManager = require('BotManager')
---@type PlayerData
local m_PlayerData = require('PlayerData')
---@type BotCreator
local m_BotCreator = require('BotCreator')
---@type BotSpawner
local m_BotSpawner = require('BotSpawner')
---@type WeaponList
local m_WeaponList = require('__shared/WeaponList')
---@type ChatCommands
local m_ChatCommands = require('Commands/Chat')
---@type Console
local m_Console = require('Commands/Console')
---@type RCONCommands
require('Commands/RCON')
---@type AirTargets
local m_AirTargets = require('AirTargets')
---@type GameDirector
local m_GameDirector = require('GameDirector')
---@type NavZones
local m_NavZones = require('NavZones')
-- Routes over the navigation paths, from zone to zone (sets g_NavRoutes, used by NodeCollection and GameDirector).
require('NavRoutes')
---@type AimEvaluation
local m_AimEvaluation = require('AimEvaluation')
---@type AimProbe
local m_AimProbe = require('Debug/AimProbe')
---@type ServerRaycasts
local m_ServerRaycasts = require('ServerRaycasts')
---@type DebugBridge
local m_DebugBridge = require('Debug/DebugBridge')
---@type DebugSnapshots
local m_DebugSnapshots = require('Debug/DebugSnapshots')
require('Debug/DebugCommands')
-- Last: wraps functions of the modules above (only with Registry.DEBUG.ROUND_STATS_INTERVAL > 0).
require('Debug/FunctionProfiler')
require('Debug/SpikeTracer')
---@type PermissionManager
PermissionManager = require('PermissionManager')


function FunBotServer:__init()
	-- Used to calculate the respawn delay.
	self.m_PlayerKilledDelay = 0
	-- Players outside of the combat area (CombatArea events): player id -> true.
	self.m_OutsideCombatArea = {}
	Events:Subscribe('Engine:Init', self, self.OnEngineInit)
	Events:Subscribe('Extension:Loaded', self, self.OnExtensionLoaded)
end

---VEXT Server Engine:Init Event
function FunBotServer:OnEngineInit()
	require('UpdateCheck')
end

---VEXT Shared Extension:Loaded Event
function FunBotServer:OnExtensionLoaded()
	-- destroy all still existing bot-players first
	m_BotManager:DestroyAllOldBotPlayers()
	m_SettingsManager:OnExtensionLoaded()
	m_Language:loadLanguage(Config.Language)
	m_WeaponList:UpdateWeaponList()
	self:RegisterEvents()
	self:RegisterHooks()
	self:RegisterCustomEvents()
	self:RegisterCallbacks()
	self:CreateBotAttributes()
	self:OnModReloaded()
end

-- Register all events
function FunBotServer:RegisterEvents()
	Events:Subscribe('Extension:Unloading', self, self.OnExtensionUnloading)

	Events:Subscribe('Engine:Update', self, self.OnEngineUpdate)
	Events:Subscribe('UpdateManager:Update', self, self.OnUpdateManagerUpdate)

	Events:Subscribe('Level:Loaded', self, self.OnLevelLoaded)
	Events:Subscribe('Level:Destroy', self, self.OnLevelDestroy)
	Events:Subscribe('Server:RoundOver', self, self.OnRoundOver)
	Events:Subscribe('Server:RoundReset', self, self.OnRoundReset)

	Events:Subscribe('Player:Authenticated', self, self.OnPlayerAuthenticated)
	Events:Subscribe('Player:Joining', self, self.OnPlayerJoining)
	Events:Subscribe('Player:TeamChange', self, self.OnTeamChange)
	Events:Subscribe('Player:Respawn', self, self.OnPlayerRespawn)
	Events:Subscribe('Player:Killed', self, self.OnPlayerKilled)
	Events:Subscribe('Player:Chat', self, self.OnPlayerChat)
	Events:Subscribe('Player:Left', self, self.OnPlayerLeft)
	Events:Subscribe('Player:Destroyed', self, self.OnPlayerDestroyed)
	Events:Subscribe('Soldier:HealthAction', self, self.OnSoldierHealthAction)

	Events:Subscribe('CapturePoint:Lost', self, self.OnCapturePointLost)
	Events:Subscribe('CapturePoint:Captured', self, self.OnCapturePointCaptured)
	Events:Subscribe('Player:EnteredCapturePoint', self, self.OnPlayerEnteredCapturePoint)
	Events:Subscribe('Player:ExitedCapturePoint', self, self.OnPlayerExitedCapturePoint)
	Events:Subscribe('Vehicle:SpawnDone', self, self.OnVehicleSpawnDone)
	Events:Subscribe('Vehicle:Unspawn', self, self.OnVehicleUnspawn)
	Events:Subscribe('Vehicle:Damage', self, self.OnVehicleDamage)
	Events:Subscribe('Vehicle:Enter', self, self.OnVehicleEnter)
	Events:Subscribe('Vehicle:Exit', self, self.OnVehicleExit)
	Events:Subscribe('ScoringSystem:StatEvent', self, self.OnScoringStatEvent)

	Events:Subscribe('CombatArea:PlayerDeserting', self, self.OnCombatAreaDeserting)
	Events:Subscribe('CombatArea:PlayerReturning', self, self.OnCombatAreaReturning)
	Events:Subscribe('LifeCounter:BaseDestroyed', self, self.OnLifeCounterBaseDestoyed)
end

-- Register all hooks.
function FunBotServer:RegisterHooks()
	Hooks:Install('Soldier:Damage', 100, self, self.OnSoldierDamage)
	Hooks:Install('EntityFactory:Create', 100, self, self.OnEntityFactoryCreate)
	Hooks:Install('BulletEntity:Collision', 1, self, self.OnBulletEntityCollision)
end

-- Register all custom events.
function FunBotServer:RegisterCustomEvents()
	Events:Subscribe('NodeCollection:FinishedLoading', self, self.OnFinishedLoading)
	NetEvents:Subscribe("Botmanager:RaycastResults", self, self.OnClientRaycastResults)
	NetEvents:Subscribe('Debug:ClientRayStats', self, self.OnClientRayStats)
	Events:Subscribe('Bot:AbortWait', self, self.OnBotAbortWait)
	Events:Subscribe('Bot:ExitVehicle', self, self.OnBotExitVehicle)
	NetEvents:Subscribe('Client:RequestSettings', self, self.OnRequestClientSettings)
	NetEvents:Subscribe('Client:RequestEnterVehicle', self, self.OnRequestEnterVehicle)
	NetEvents:Subscribe('Client:RequestChangeVehicleSeat', self, self.OnRequestChangeSeatVehicle)
	NetEvents:Subscribe('ConsoleCommands:SetConfig', self, self.OnConsoleCommandSetConfig)
	NetEvents:Subscribe('ConsoleCommands:SaveAll', self, self.OnConsoleCommandSaveAll)
	NetEvents:Subscribe('ConsoleCommands:Restore', self, self.OnConsoleCommandRestore)
	-- The client only offers these to permitted players, but the server must check as well.
	PermissionManager:SubscribeNetEvent('ConsoleCommands:SpawnGrenade', 'UserInterface.Settings', self, self.OnSpawnGrenade)
	PermissionManager:SubscribeNetEvent('ConsoleCommands:DestroyObstaclesTest', 'UserInterface.Settings', self,
		self.OnDestroyObstaclesTest)
	PermissionManager:SubscribeNetEvent('SpawnPointHelper:TeleportTo', 'UserInterface.WaypointEditor', self, self.OnTeleportTo)
	m_NodeEditor:RegisterCustomEvents()
end

-- Register instance callbacks.
function FunBotServer:RegisterCallbacks()
	-- Use server-sided bullet damage.
	ResourceManager:RegisterInstanceLoadHandler(Guid('C4DCACFF-ED8F-BC87-F647-0BC8ACE0D9B4'),
		Guid('818334B3-CEA6-FC3F-B524-4A0FED28CA35'), self, self.OnServerSettingsCallback)
	ResourceManager:RegisterInstanceLoadHandler(Guid('C4DCACFF-ED8F-BC87-F647-0BC8ACE0D9B4'),
		Guid('B983148D-4B2B-1CDA-D8A0-407789610202'), self, self.OnSyncedGameSettingsCallback)
	-- Modify stationary AA.
	ResourceManager:RegisterInstanceLoadHandler(Guid('15A6F4C7-1700-432B-95A7-D5DE8A058ED2'),
		Guid('465DA0A5-F57D-44CF-8383-7F7DC105973A'), self, self.OnStationaryAACallback)
	-- Conquest.
	ResourceManager:RegisterInstanceLoadHandler(Guid('0C342A8C-BCDE-11E0-8467-9159D6ACA94C'),
		Guid('0093213A-2BA5-4B27-979C-8C0B6DBE38CE'), self, self.OnAutoTeamEntityDataCallback)
	ResourceManager:RegisterInstanceLoadHandler(Guid('0C342A8C-BCDE-11E0-8467-9159D6ACA94C'),
		Guid('4CD461D1-A9D5-4A1B-A88D-D72AF01FB82D'), self, self.OnHumanPlayerEntityDataCallback)
	-- Domination.
	ResourceManager:RegisterInstanceLoadHandler(Guid('9E2ED50A-C01C-49BA-B3BE-9940BD4C5A08'),
		Guid('D9F43E4E-CDB1-4BE5-8C28-80CC6F860090'), self, self.OnAutoTeamEntityDataCallback)
	ResourceManager:RegisterInstanceLoadHandler(Guid('9E2ED50A-C01C-49BA-B3BE-9940BD4C5A08'),
		Guid('D90027CC-5A84-4BEB-8622-497E3DAEFA37'), self, self.OnHumanPlayerEntityDataCallback)
	-- Rush.
	ResourceManager:RegisterInstanceLoadHandler(Guid('56364B35-5D80-4874-9D74-CCF829D579D9'),
		Guid('015C301E-D440-4A25-9F2A-5AA59F6CDDCD'), self, self.OnAutoTeamEntityDataCallback)
	ResourceManager:RegisterInstanceLoadHandler(Guid('56364B35-5D80-4874-9D74-CCF829D579D9'),
		Guid('896A2B3B-DC2B-46C6-A288-1A4149C2790C'), self, self.OnHumanPlayerEntityDataCallback)
	-- Full CTF Prototype.
	ResourceManager:RegisterInstanceLoadHandler(Guid('DF2A507F-0CB2-4430-B854-26589870B52C'),
		Guid('C2A37490-3663-4633-B9AD-7FB04B898A34'), self, self.OnAutoTeamEntityDataCallback)
	ResourceManager:RegisterInstanceLoadHandler(Guid('DF2A507F-0CB2-4430-B854-26589870B52C'),
		Guid('0DB61706-1F91-43F4-8898-13DA716E3E9E'), self, self.OnHumanPlayerEntityDataCallback)
	-- Full GunMaster.
	ResourceManager:RegisterInstanceLoadHandler(Guid('F71EE45B-1BB0-4442-A46D-5B079A722230'),
		Guid('9C396851-78ED-49B9-8F24-FC6A8E2AF7A9'), self, self.OnAutoTeamEntityDataCallback)
	ResourceManager:RegisterInstanceLoadHandler(Guid('F71EE45B-1BB0-4442-A46D-5B079A722230'),
		Guid('4F65C8D9-EE5F-4CAB-BC97-A4DB3D7B528A'), self, self.OnHumanPlayerEntityDataCallback)
	-- Full GunMaster XP4.
	ResourceManager:RegisterInstanceLoadHandler(Guid('F58C83A7-C753-4360-A9C0-4E44C79836F8'),
		Guid('58019F0F-3CDA-48EA-BAAE-A776D4395BCF'), self, self.OnAutoTeamEntityDataCallback)
	ResourceManager:RegisterInstanceLoadHandler(Guid('F58C83A7-C753-4360-A9C0-4E44C79836F8'),
		Guid('BF4E6675-DC22-4156-A978-C504C6A0B342'), self, self.OnHumanPlayerEntityDataCallback)
	-- Full SquadDeathmatch.
	ResourceManager:RegisterInstanceLoadHandler(Guid('A2074F27-7D1F-11E0-B283-C22E2A7B7393'),
		Guid('5C01FD39-C10C-4D4B-ABDB-724B1EA54815'), self, self.OnAutoTeamEntityDataCallback)
	ResourceManager:RegisterInstanceLoadHandler(Guid('A2074F27-7D1F-11E0-B283-C22E2A7B7393'),
		Guid('99CFF247-8F58-489E-BB66-1FAEC6FDA8A9'), self, self.OnHumanPlayerEntityDataCallback)
	-- Full SquadDeathmatch NoVehicles.
	ResourceManager:RegisterInstanceLoadHandler(Guid('1341E76F-293C-4091-AF99-05DFA3B73CF3'),
		Guid('C94EC3CF-FCCB-462C-83E1-8CA70A3A525A'), self, self.OnAutoTeamEntityDataCallback)
	ResourceManager:RegisterInstanceLoadHandler(Guid('1341E76F-293C-4091-AF99-05DFA3B73CF3'),
		Guid('43C71D6D-9972-4A8C-BD74-677972E49F4E'), self, self.OnHumanPlayerEntityDataCallback)
	-- Full SquadDeathmatch XP4.
	ResourceManager:RegisterInstanceLoadHandler(Guid('7B941CFA-9955-461B-8390-0789AD9AA1A5'),
		Guid('FA2B2A7D-25C0-4B9B-BF2E-AF363F853F68'), self, self.OnAutoTeamEntityDataCallback)
	ResourceManager:RegisterInstanceLoadHandler(Guid('7B941CFA-9955-461B-8390-0789AD9AA1A5'),
		Guid('FF4D8BD7-7D79-499D-AA2B-18865FB01200'), self, self.OnHumanPlayerEntityDataCallback)
	-- Full TeamDeathmatch.
	ResourceManager:RegisterInstanceLoadHandler(Guid('FAD987C1-7D2A-11E0-B283-C22E2A7B7393'),
		Guid('6E2D7A9F-67A8-4827-B261-0025C6559F7B'), self, self.OnAutoTeamEntityDataCallback)
	ResourceManager:RegisterInstanceLoadHandler(Guid('FAD987C1-7D2A-11E0-B283-C22E2A7B7393'),
		Guid('742EAB4B-FFCB-4201-ADAC-1D4BC20E6831'), self, self.OnHumanPlayerEntityDataCallback)
	-- Full TeamDeathmatch XP4.
	ResourceManager:RegisterInstanceLoadHandler(Guid('676C0FD7-EA75-4F5D-8764-BB076F6F3E11'),
		Guid('CC76229D-95EE-4B52-822B-BE222EED803B'), self, self.OnAutoTeamEntityDataCallback)
	ResourceManager:RegisterInstanceLoadHandler(Guid('676C0FD7-EA75-4F5D-8764-BB076F6F3E11'),
		Guid('4B797B64-6CDC-41F3-963D-DE22517EC4B5'), self, self.OnHumanPlayerEntityDataCallback)
	-- Coop.
	-- ResourceManager:RegisterInstanceLoadHandler(Guid('945CAF0E-B0F2-11DF-91B7-DD34EE95ED77'), Guid('77B694D1-046A-4A33-A5F2-4C667DB51D27'), self, self.OnHumanPlayerEntityDataCallback)
	-- SP.
	-- ResourceManager:RegisterInstanceLoadHandler(Guid('9C2FFA19-B419-11DF-A7E7-B3A3B68B4D14'), Guid('7B7F0014-13B6-4387-AE94-1E61548AB6D3'), self, self.OnHumanPlayerEntityDataCallback)
	-- FrontEnd.
	-- ResourceManager:RegisterInstanceLoadHandler(Guid('6EA4B5DA-DE3A-4808-A85C-FCA07B2AFB04'), Guid('8BD2E753-9B37-426A-8AA8-1685C8E2744D'), self, self.OnHumanPlayerEntityDataCallback)
	-- TutorialMP Sandbox.
	-- ResourceManager:RegisterInstanceLoadHandler(Guid('CC083805-FAC2-4940-9D8E-45C232C005E3'), Guid('592D94FC-68F7-413E-8B61-0ACEC4FD7D0D'), self, self.OnHumanPlayerEntityDataCallback)
	-- TutorialMP.
	-- ResourceManager:RegisterInstanceLoadHandler(Guid('8517D561-0AED-4C58-A634-5D069A8E1BA2'), Guid('502DA681-116F-494C-AFBD-DC02522A14B4'), self, self.OnHumanPlayerEntityDataCallback)
	-- TutorialMP ShootHouse.
	-- ResourceManager:RegisterInstanceLoadHandler(Guid('53C55F5E-C5CF-4B60-A455-445739D99501'), Guid('F4B49F70-BE94-4792-95E6-09A5F3F932F4'), self, self.OnHumanPlayerEntityDataCallback)
end

-- =============================================
-- Events.
-- =============================================

---VEXT Shared Extension:Unloading Event
function FunBotServer:OnExtensionUnloading()
	m_BotManager:DestroyAll(nil, nil, true)
end

---VEXT Shared Engine:Update Event
---@param p_DeltaTime number
---@param p_SimulationDeltaTime number
function FunBotServer:OnEngineUpdate(p_DeltaTime, p_SimulationDeltaTime)
	if Registry.COMMON.GC_IN_STEPS then
		m_GarbageCollector:Update(p_DeltaTime)
	end
	g_NavRoutes:OnEngineUpdate()
	m_GameDirector:OnEngineUpdate(p_DeltaTime)
	m_BotSpawner:OnEngineUpdate(p_DeltaTime, p_SimulationDeltaTime)
	m_NodeEditor:OnEngineUpdate(p_DeltaTime, p_SimulationDeltaTime)
	m_AimEvaluation:OnEngineUpdate(p_DeltaTime)
	m_DebugBridge:OnEngineUpdate(p_DeltaTime)

	if Registry.DEBUG.ROUND_STATS_INTERVAL > 0 then
		self:_UpdateRoundStats(p_DeltaTime)
	end
end

---VEXT Shared UpdateManager:Update Event
---@param p_DeltaTime number
---@param p_UpdatePass UpdatePass|integer
function FunBotServer:OnUpdateManagerUpdate(p_DeltaTime, p_UpdatePass)
	if Registry.DEBUG.ROUND_STATS_INTERVAL > 0 and p_UpdatePass == UpdatePass.UpdatePass_PostFrame then
		local s_StartTime = SharedUtils:GetTimeNS()
		m_BotManager:OnUpdateManagerUpdate(p_DeltaTime, p_UpdatePass)
		local s_ElapsedMs = (SharedUtils:GetTimeNS() - s_StartTime) / 1000000
		self._StatsBotUpdateCount = (self._StatsBotUpdateCount or 0) + 1
		self._StatsBotUpdateTotalMs = (self._StatsBotUpdateTotalMs or 0) + s_ElapsedMs
		self._StatsBotUpdateMaxMs = math.max(self._StatsBotUpdateMaxMs or 0, s_ElapsedMs)
		-- Sum of the bot updates since the last frame-start, to see whether slow frames come from Lua.
		self._StatsBotUpdateInFrameMs = (self._StatsBotUpdateInFrameMs or 0) + s_ElapsedMs
		self._StatsDeltaMax = math.max(self._StatsDeltaMax or 0, p_DeltaTime)
		return
	end

	m_BotManager:OnUpdateManagerUpdate(p_DeltaTime, p_UpdatePass)
end

---Debug: measures once how many bytes common engine accesses allocate, using the first bot with a soldier.
function FunBotServer:_BenchmarkAllocations()
	local s_Player = nil
	local s_Bots = m_BotManager._Bots
	for l_Index = 1, #s_Bots do
		if s_Bots[l_Index].m_Player.soldier ~= nil then
			s_Player = s_Bots[l_Index].m_Player
			break
		end
	end
	if s_Player == nil then
		return
	end
	self._StatsAllocBenchDone = true

	local s_Soldier = s_Player.soldier
	local s_Transform = s_Soldier.worldTransform
	local s_Trans = s_Transform.trans
	local s_Other = s_Trans:Clone()
	local s_Runs = 5000
	-- Keeps results alive. Slot 1 is reused, so the sink itself does not allocate.
	local s_Sink = { false } -- luacheck: ignore 241

	local s_Tests = {
		{ "player.soldier", function() s_Sink[1] = s_Player.soldier end },
		{ "soldier.worldTransform", function() s_Sink[1] = s_Soldier.worldTransform end },
		{ "transform.trans", function() s_Sink[1] = s_Transform.trans end },
		{ "soldier.worldTransform.trans", function() s_Sink[1] = s_Soldier.worldTransform.trans end },
		{ "vec:Clone()", function() s_Sink[1] = s_Trans:Clone() end },
		{ "vec - vec", function() s_Sink[1] = s_Trans - s_Other end },
		{ "vec:Distance(vec)", function() s_Sink[1] = s_Trans:Distance(s_Other) end },
		{ "vec.x", function() s_Sink[1] = s_Trans.x end },
		{ "player.input", function() s_Sink[1] = s_Player.input end },
		{ "player.teamId", function() s_Sink[1] = s_Player.teamId end },
		{ "player.controlledControllable", function() s_Sink[1] = s_Player.controlledControllable end },
		{ "{ a, b }", function() s_Sink[1] = { value = 1, reset = false } end },
		{ "soldier.velocity", function() s_Sink[1] = s_Soldier.velocity end },
		{ "soldier.pose", function() s_Sink[1] = s_Soldier.pose end },
		{ "soldier.weaponsComponent.currentWeapon", function() s_Sink[1] = s_Soldier.weaponsComponent.currentWeapon end },
		{ "SharedUtils:GetTimeNS()", function() s_Sink[1] = SharedUtils:GetTimeNS() end },
		{ "collectgarbage('count')", function() s_Sink[1] = collectgarbage("count") end },
	}

	local s_WasRunning = collectgarbage("isrunning")
	collectgarbage("stop")
	local s_Parts = {}
	for l_Index = 1, #s_Tests do
		local l_Test = s_Tests[l_Index]
		local s_Func = l_Test[2]
		local s_MemBefore = collectgarbage("count")
		local s_TimeBefore = SharedUtils:GetTimeNS()
		for _ = 1, s_Runs do
			s_Func()
		end
		local s_Us = (SharedUtils:GetTimeNS() - s_TimeBefore) / 1000 / s_Runs
		local s_Bytes = (collectgarbage("count") - s_MemBefore) * 1024 / s_Runs
		s_Parts[#s_Parts + 1] = string.format("%s %.0f B %.2f us", l_Test[1], s_Bytes, s_Us)
	end
	-- Iterating entities is much more expensive: fewer runs.
	local s_IterRuns = 50
	local s_IterStart = SharedUtils:GetTimeNS()
	local s_IterCount = 0
	for _ = 1, s_IterRuns do
		local s_Iterator = EntityManager:GetIterator('ServerVehicleEntity')
		local s_Entity = s_Iterator:Next()
		while s_Entity ~= nil do
			s_IterCount = s_IterCount + 1
			s_Sink[1] = VehicleEntityData(s_Entity.data).controllableType
			s_Entity = s_Iterator:Next()
		end
	end
	s_Parts[#s_Parts + 1] = string.format("iterate ServerVehicleEntity + data-cast (%d entities) %.1f us",
		s_IterCount / s_IterRuns, (SharedUtils:GetTimeNS() - s_IterStart) / 1000 / s_IterRuns)

	s_IterStart = SharedUtils:GetTimeNS()
	local s_FirstVehicle = nil
	for _ = 1, s_IterRuns do
		local s_Iterator = EntityManager:GetIterator('ServerVehicleEntity')
		local s_Entity = s_Iterator:Next()
		s_FirstVehicle = s_FirstVehicle or s_Entity
		while s_Entity ~= nil do
			s_Entity = s_Iterator:Next()
		end
	end
	s_Parts[#s_Parts + 1] = string.format("iterate ServerVehicleEntity only %.1f us",
		(SharedUtils:GetTimeNS() - s_IterStart) / 1000 / s_IterRuns)

	if s_FirstVehicle ~= nil then
		local s_Data = s_FirstVehicle.data
		local s_CastTests = {
			{ "entity.data", function() s_Sink[1] = s_FirstVehicle.data end },
			{ "VehicleEntityData(data)", function() s_Sink[1] = VehicleEntityData(s_Data) end },
			{ "VehicleEntityData(data).controllableType", function() s_Sink[1] = VehicleEntityData(s_Data).controllableType end },
			{ "controllableType:gsub", function() s_Sink[1] = ("Vehicles/XP1/Something/SomeVehicle"):gsub(".+/.+/", "") end },
			{ "ControllableEntity(entity).transform", function() s_Sink[1] = ControllableEntity(s_FirstVehicle).transform end },
			{ "PhysicsEntity(entity).velocity", function() s_Sink[1] = PhysicsEntity(s_FirstVehicle).velocity end },
		}
		for l_Index = 1, #s_CastTests do
			local l_Test = s_CastTests[l_Index]
			local s_Start = SharedUtils:GetTimeNS()
			for _ = 1, s_IterRuns * 20 do
				l_Test[2]()
			end
			s_Parts[#s_Parts + 1] = string.format("%s %.2f us", l_Test[1],
				(SharedUtils:GetTimeNS() - s_Start) / 1000 / (s_IterRuns * 20))
		end
	end

	if s_WasRunning then
		collectgarbage("restart")
	end

	print("[RoundStats] Bytes per access: " .. table.concat(s_Parts, " | "))
end

---Debug: periodically print values that could grow during a round (Registry.DEBUG.ROUND_STATS_INTERVAL).
---@param p_DeltaTime number
function FunBotServer:_UpdateRoundStats(p_DeltaTime)
	-- Real frames of the server: Engine:Update runs once per frame. p_DeltaTime is the fixed step, so the real
	-- frame time comes from the clock (1 ms resolution).
	local s_Now = SharedUtils:GetTimeNS()
	if self._StatsLastFrameNs then
		local s_FrameMs = (s_Now - self._StatsLastFrameNs) / 1000000
		self._StatsFrameMax = math.max(self._StatsFrameMax or 0, s_FrameMs)
		if s_FrameMs > 20.0 then
			self._StatsSlowFrames = (self._StatsSlowFrames or 0) + 1
			if (self._StatsBotUpdateInFrameMs or 0) > 5.0 then
				self._StatsSlowFramesLua = (self._StatsSlowFramesLua or 0) + 1
			end
		end
	end
	self._StatsBotUpdateInFrameMs = 0
	self._StatsLastFrameNs = s_Now
	self._StatsFrames = (self._StatsFrames or 0) + 1
	self._StatsWallStartNs = self._StatsWallStartNs or s_Now
	self._StatsTimer = (self._StatsTimer or 0) + p_DeltaTime
	if self._StatsTimer < Registry.DEBUG.ROUND_STATS_INTERVAL then
		return
	end
	local s_StatsElapsed = self._StatsTimer
	self._StatsTimer = 0

	-- Lua memory change since the last print.
	local s_Mem = collectgarbage("count")
	if self._StatsLastMem then
		print(string.format("[RoundStats] Lua memory change since last print: %.0f KB", s_Mem - self._StatsLastMem))
	end
	self._StatsLastMem = s_Mem

	local function _CountEntities(p_Type)
		local s_Count = 0
		local s_Iterator = EntityManager:GetIterator(p_Type)
		local s_Entity = s_Iterator:Next()
		while s_Entity ~= nil do
			s_Count = s_Count + 1
			s_Entity = s_Iterator:Next()
		end
		return s_Count
	end

	local function _CountCollection(p_Collection)
		local s_Count = 0
		for _, l_List in pairs(p_Collection or {}) do
			s_Count = s_Count + #l_List
		end
		return s_Count
	end

	-- Rounds over all bot-bot pairs: every pair gets one sight-check per round (far pairs every second round).
	local s_BotBotRounds = m_BotManager._BotBotRound - (self._StatsLastBotBotRound or m_BotManager._BotBotRound)
	self._StatsLastBotBotRound = m_BotManager._BotBotRound
	local s_BotBotRays = m_BotManager._StatsBotBotRays or 0
	m_BotManager._StatsBotBotRays = 0
	print(string.format("[RoundStats] BotBot: %d rounds over all pairs (%.2f s/round), %.1f sight-checks/s",
		s_BotBotRounds, s_BotBotRounds > 0 and s_StatsElapsed / s_BotBotRounds or -1,
		s_BotBotRays / math.max(s_StatsElapsed, 0.001)))

	local s_ConnectionChecks = m_BotManager._BotBotPairsChecked

	local s_Beacons = 0
	for _ in pairs(m_GameDirector.m_Beacons) do
		s_Beacons = s_Beacons + 1
	end

	-- Real frames in this interval: fewer than interval * tickrate when the server can't keep up.
	local s_FrameCount = math.max(self._StatsFrames or 0, 1)
	local s_UpdateCount = math.max(self._StatsBotUpdateCount or 0, 1)
	local s_WallSeconds = math.max((SharedUtils:GetTimeNS() - (self._StatsWallStartNs or 0)) / 1000000000, s_StatsElapsed)
	print(string.format("[RoundStats] Server: %.1f fps, longest frame %.1f ms, frames > 20 ms: %d (bot update > 5 ms in %d of them), tickrate %d",
		(self._StatsFrames or 0) / s_WallSeconds, self._StatsFrameMax or 0, self._StatsSlowFrames or 0,
		self._StatsSlowFramesLua or 0, SharedUtils:GetTickrate()))
	self._StatsSlowFramesLua = 0
	self._StatsFrames = 0
	self._StatsFrameMax = 0
	self._StatsSlowFrames = 0
	self._StatsWallStartNs = nil

	print(string.format(
		"[RoundStats] LuaMem: %.1f MB | BotUpdate avg %.3f ms max %.2f ms | maxDelta %.1f ms | Bots %d | SpawnSets %d | ToDestroy %d | BotBotList %d | ConnChecks %d | AirTargets %d | Beacons %d | VehSpawnable %d | VehAvailable %d | VehMobile %d | VehAA %d | EngineVehicles %d | Players %d",
		collectgarbage("count") / 1024,
		(self._StatsBotUpdateTotalMs or 0) / s_UpdateCount, self._StatsBotUpdateMaxMs or 0,
		(self._StatsDeltaMax or 0) * 1000,
		#m_BotManager._Bots, #m_BotSpawner._SpawnSets, #m_BotManager._BotsToDestroy,
		#m_BotManager._BotBotAttackList, s_ConnectionChecks,
		m_AirTargets:GetTargetCount(), s_Beacons,
		_CountCollection(m_GameDirector.m_SpawnableVehicles), _CountCollection(m_GameDirector.m_AvailableVehicles),
		_CountCollection(m_GameDirector.m_MobileRespawnVehicles), _CountCollection(m_GameDirector.m_SpawnableStationaryAas),
		_CountEntities("ServerVehicleEntity"), PlayerManager:GetPlayerCount()
	))

	self._StatsBotUpdateCount = 0
	self._StatsBotUpdateTotalMs = 0
	self._StatsBotUpdateMaxMs = 0
	self._StatsDeltaMax = 0

	if not self._StatsAllocBenchDone then
		self:_BenchmarkAllocations()
	end

	-- Breakdown of the bot update. The first call only starts the collection.
	local s_Profile = m_BotManager:TakeProfileStats()
	if s_Profile == nil then
		return
	end

	local s_Parts = {}
	for l_Name, l_Entry in pairs(s_Profile.Sections) do
		s_Parts[#s_Parts + 1] = string.format("%s sum %.0f max %.1f alloc %.0f KB", l_Name, l_Entry.Total, l_Entry.Max, l_Entry.AllocKb)
	end
	table.sort(s_Parts)
	print("[RoundStats] Sections (ms): " .. table.concat(s_Parts, " | "))

	-- Frames in this interval, to show the costs per frame. The timer has a resolution of 1 ms: only sums are exact.
	local s_Frames = s_FrameCount

	-- The bot calls with the highest total time.
	local s_Calls = {}
	for l_Key, l_Entry in pairs(s_Profile.WorstBotCalls) do
		s_Calls[#s_Calls + 1] = { Key = l_Key, Entry = l_Entry }
	end
	table.sort(s_Calls, function(a, b) return a.Entry.Total > b.Entry.Total end)
	s_Parts = {}
	for l_Index = 1, math.min(8, #s_Calls) do
		local l_Call = s_Calls[l_Index]
		s_Parts[#s_Parts + 1] = string.format("%s %.2f ms/frame (max %.0f, n %d)",
			l_Call.Key, l_Call.Entry.Total / s_Frames, l_Call.Entry.Max, l_Call.Entry.Count)
	end
	print("[RoundStats] Bot calls by time: " .. table.concat(s_Parts, " | "))

	-- Single functions (Debug/FunctionProfiler), inclusive: callers contain the time of the functions they call.
	if s_Profile.Functions ~= nil then
		local s_Functions = {}
		for l_Key, l_Entry in pairs(s_Profile.Functions) do
			s_Functions[#s_Functions + 1] = { Key = l_Key, Entry = l_Entry }
		end
		table.sort(s_Functions, function(a, b) return a.Entry.Total > b.Entry.Total end)
		s_Parts = {}
		for l_Index = 1, math.min(25, #s_Functions) do
			local l_Function = s_Functions[l_Index]
			s_Parts[#s_Parts + 1] = string.format("%s %.2f ms/frame (max %.0f) %.0f/s %.2f KB/call", l_Function.Key,
				l_Function.Entry.Total / s_Frames, l_Function.Entry.Max,
				l_Function.Entry.Count / Registry.DEBUG.ROUND_STATS_INTERVAL,
				l_Function.Entry.AllocKb / math.max(l_Function.Entry.Count, 1))
		end
		print("[RoundStats] Functions: " .. table.concat(s_Parts, " | "))

		-- The single calls that took longest (the spikes).
		table.sort(s_Functions, function(a, b) return a.Entry.Max > b.Entry.Max end)
		s_Parts = {}
		for l_Index = 1, math.min(12, #s_Functions) do
			local l_Function = s_Functions[l_Index]
			s_Parts[#s_Parts + 1] = string.format("%s %.0f ms", l_Function.Key, l_Function.Entry.Max)
		end
		print("[RoundStats] Longest function calls: " .. table.concat(s_Parts, " | "))
	end

	-- The bot calls that allocate the most memory (exact only while no GC step runs inside).
	table.sort(s_Calls, function(a, b) return a.Entry.AllocKb > b.Entry.AllocKb end)
	s_Parts = {}
	for l_Index = 1, math.min(8, #s_Calls) do
		local l_Call = s_Calls[l_Index]
		s_Parts[#s_Parts + 1] = string.format("%s %.0f KB (%.2f KB/call)",
			l_Call.Key, l_Call.Entry.AllocKb, l_Call.Entry.AllocKb / math.max(l_Call.Entry.Count, 1))
	end
	print("[RoundStats] Top allocating bot calls: " .. table.concat(s_Parts, " | "))
	print(string.format("[RoundStats] Bot calls >= 5 ms: %d, with GC running inside: %d (%s)",
		s_Profile.Spikes, s_Profile.SpikesWithGc, _VERSION))
end

function FunBotServer:OnScoringStatEvent(p_Player, p_ObjectPlayer, p_StatEvent, p_ParamX, p_ParamY, p_Value)
	if p_StatEvent == StatEvent.StatEvent_CrateArmed then
		m_GameDirector:OnMcomArmed(p_Player)
	end
	if p_StatEvent == StatEvent.StatEvent_CrateDisarmed then
		m_GameDirector:OnMcomDisarmed(p_Player)
	end
	-- The player who armed it, anywhere by now: the GameDirector knows which MCOM that was.
	if p_StatEvent == StatEvent.StatEvent_CrateDestroyed then
		m_GameDirector:OnMcomDestroyedBy(p_Player)
	end
end

function FunBotServer:OnCombatAreaDeserting(p_Entity, p_Player)
	-- Outside of the combat area: a death in a damage area now is the border, no hazard of the mesh (OnPlayerKilled).
	if p_Player ~= nil then
		self.m_OutsideCombatArea[p_Player.id] = true
	end
	m_GameDirector:OnCombatArea(p_Player, true)
end

function FunBotServer:OnCombatAreaReturning(p_Entity, p_Player)
	if p_Player ~= nil then
		self.m_OutsideCombatArea[p_Player.id] = nil
	end
	m_GameDirector:OnCombatArea(p_Player, false)
end

function FunBotServer:OnLifeCounterBaseDestoyed(p_LifeCounterEntity, p_FinalBase)
	m_GameDirector:OnLifeCounterBaseDestoyed(p_LifeCounterEntity, p_FinalBase)
end

-- =============================================
-- Level Events.
-- =============================================

---VEXT Server Level:Loaded Event
---@param p_LevelName string
---@param p_GameMode string
---@param p_Round integer
---@param p_RoundsPerMap integer
function FunBotServer:OnLevelLoaded(p_LevelName, p_GameMode, p_Round, p_RoundsPerMap)
	Globals.GameMode = p_GameMode
	local s_CustomGameMode = ServerUtils:GetCustomGameModeName()

	m_WeaponList:OnLevelLoaded()
	m_PlayerData:Clear()

	-- Only use name of Level.
	p_LevelName = p_LevelName:gsub(".+/.+/", "")
	Globals.LevelName = p_LevelName
	Globals.Round = p_Round
	m_Logger:Write('OnLevelLoaded: ' .. p_LevelName .. ' ' .. p_GameMode)

	self:SetRespawnDelay()

	-- Don't reset list of Ignore-Bot-Names, if those are allowed to use.
	if not Registry.COMMON.ALLOW_PLAYER_BOT_NAMES then
		Globals.IgnoreBotNames = {}
	end

	self:DetectSpecialMods()
	self:RegisterInputRestrictionEventCallbacks()
	self:SetGameMode(p_GameMode, p_LevelName)
	-- Spawns of the game in these modes (conquest and rush as well, BotSpawner:_UseGameSpawn),
	-- else on the waypoints. Domination: on the waypoints half of the bots spawned next to an enemy (XP2_Office).
	Globals.UseGameSpawn = Registry.BOT_SPAWN.GAME_SPAWNS_EVERYWHERE or Globals.IsTdm or Globals.IsSdm or Globals.IsGm
		or Globals.IsAirSuperiority or Globals.IsDomination
	self:SetMaxBotsPerTeam(p_GameMode)
	if Registry.COMMON.DESTROY_OBSTACLES_ON_START then
		self:DestroyObstacles(p_LevelName, p_GameMode)
	end

	m_GameDirector:OnLevelLoaded()
	m_AirTargets:OnLevelLoaded()
	m_BotSpawner:OnLevelLoaded(Globals.Round)
	m_NodeEditor:OnLevelLoaded(p_LevelName, p_GameMode, s_CustomGameMode)
	m_DebugSnapshots:OnLevelLoaded(p_LevelName, p_GameMode)
end

function FunBotServer:OnFinishedLoading()
	m_NodeEditor:EndOfLoad()
	-- The zones first: the GameDirector takes the MCOMs from them.
	m_NavZones:OnLoadFinished()
	m_GameDirector:OnLoadFinished()
	m_GarbageCollector:CollectAll()
end

function FunBotServer:DestroyObstacles(p_LevelName, p_GameMode)
	local s_Positions = {}

	if p_LevelName == "XP4_Quake" and p_GameMode == "ConquestLarge0" then
		s_Positions[#s_Positions + 1] = Vec3(-172.89, 182.11, 96.32)
		s_Positions[#s_Positions + 1] = Vec3(-159.28, 173.89, 99.74)
		s_Positions[#s_Positions + 1] = Vec3(-74.64, 178.01, 42.61)
		s_Positions[#s_Positions + 1] = Vec3(-85.23, 178.01, 44.08)
		s_Positions[#s_Positions + 1] = Vec3(-89.42, 178.40, 50.82)
		s_Positions[#s_Positions + 1] = Vec3(-64.84, 179.04, -36.78)
		s_Positions[#s_Positions + 1] = Vec3(-77.92, 174.98, 4.35)
		s_Positions[#s_Positions + 1] = Vec3(-93.82, 174.97, -11.36)
	end

	for l_Index = 1, #s_Positions do
		local l_Position = s_Positions[l_Index]
		self:SpawnGrenade(l_Position)
	end
end

---VEXT Shared Level:Destroy Event
function FunBotServer:OnLevelDestroy()
	self.m_OutsideCombatArea = {}
	m_BotManager:OnLevelDestroy()
	m_BotSpawner:OnLevelDestroy()
	m_NodeEditor:OnLevelDestroy()
	m_AirTargets:OnLevelDestroy()
	m_GameDirector:OnLevelDestroy()
	m_NavZones:Clear()
	m_AimEvaluation:OnLevelDestroy()
	m_ServerRaycasts:OnLevelDestroy()
	m_DebugBridge:OnLevelDestroy()
	local s_OldMemory = math.floor(collectgarbage("count") / 1024)
	m_GarbageCollector:CollectAll()
	m_Logger:Write("*Collecting Garbage on Level Destroy: " ..
		math.floor(collectgarbage("count") / 1024) .. " MB | Old Memory: " .. s_OldMemory .. " MB")
end

---VEXT Server Server:RoundOver Event
---@param p_RoundTime number
---@param p_WinningTeam TeamId|integer
function FunBotServer:OnRoundOver(p_RoundTime, p_WinningTeam)
	m_GameDirector:OnRoundOver(p_RoundTime, p_WinningTeam)
	Globals.IsInputAllowed = false
end

---VEXT Server Server:RoundReset Event
function FunBotServer:OnRoundReset()
	m_GameDirector:OnRoundReset()
end

-- =============================================
-- Player Events.
-- =============================================

---VEXT Server Player:Authenticated Event
---@param p_Player Player
function FunBotServer:OnPlayerAuthenticated(p_Player)
	m_BotSpawner:OnPlayerAuthenticated(p_Player)
end

---VEXT Server Player:Joining Event
---@param p_Name string
---@param p_PlayerGuid Guid
---@param p_IpAddress string
---@param p_AccountGuid Guid
function FunBotServer:OnPlayerJoining(p_Name, p_PlayerGuid, p_IpAddress, p_AccountGuid)
	m_BotSpawner:OnPlayerJoining(p_Name)
end

---VEXT Server Player:TeamChange Event
---@param p_Player Player
---@param p_TeamId TeamId|integer
---@param p_SquadId SquadId|integer
function FunBotServer:OnTeamChange(p_Player, p_TeamId, p_SquadId)
	m_BotSpawner:OnTeamChange(p_Player, p_TeamId, p_SquadId)
end

---VEXT Server Player:Respawn Event
---@param p_Player Player
function FunBotServer:OnPlayerRespawn(p_Player)
	m_NodeEditor:OnPlayerRespawn(p_Player)
end

---VEXT Server Player:Killed Event
---@param p_Player Player
---@param p_Inflictor Player|nil
---@param p_Position Vec3
---@param p_Weapon string
---@param p_IsRoadKill boolean
---@param p_IsHeadShot boolean
---@param p_WasVictimInReviveState boolean
---@param p_Info DamageGiverInfo
function FunBotServer:OnPlayerKilled(p_Player, p_Inflictor, p_Position, p_Weapon, p_IsRoadKill, p_IsHeadShot, p_WasVictimInReviveState, p_Info)
	m_NodeEditor:OnPlayerKilled(p_Player)
	m_AirTargets:OnPlayerKilled(p_Player)
	m_DebugSnapshots:OnPlayerKilled(p_Player, p_Inflictor, p_Position, p_Weapon, p_IsRoadKill, p_IsHeadShot)
	local s_Victim = m_BotManager:GetBotById(p_Player.id)
	if s_Victim ~= nil then
		s_Victim:NoteDeath()
		m_BotSpawner:SettleLastTicket(s_Victim)
	end
	-- Killed for leaving the combat area (rush: the defenders in the area of the stage that fell) is no hazard.
	if p_Weapon == 'DamageArea' and not self.m_OutsideCombatArea[p_Player.id] then
		m_NavZones:OnDamageAreaDeath(p_Position)
	end
	self.m_OutsideCombatArea[p_Player.id] = nil
	-- Killed by the enemy on foot: the ways there cost its team more for a while, the bots take other ways.
	local s_Controllable = p_Player.controlledControllable
	if p_Inflictor ~= nil and p_Inflictor.teamId ~= p_Player.teamId and p_Player.attachedControllable == nil
		and (s_Controllable == nil or s_Controllable:Is('ServerSoldierEntity')) then
		m_NavZones:OnKilled(p_Player.teamId, p_Position)
	end
	-- Without a killer right after the mod put the bot onto a point of the mesh: nobody is put there again.
	if p_Inflictor == nil and s_Victim ~= nil then
		s_Victim:OnDiedAfterPut()
	end
end

---VEXT Server Player:Chat Event
---@param p_Player Player
---@param p_RecipientMask integer
---@param p_Message string
function FunBotServer:OnPlayerChat(p_Player, p_RecipientMask, p_Message)
	local s_MessageParts = string.lower(p_Message):split(' ')
	m_ChatCommands:Execute(s_MessageParts, p_Player)
end

---VEXT Server Player:Left Event
---@param p_Player Player
function FunBotServer:OnPlayerLeft(p_Player)
	m_BotManager:OnPlayerLeft(p_Player)
	m_NodeEditor:OnPlayerLeft(p_Player)
end

---VEXT Server Player:Destroyed Event
---@param p_Player Player
function FunBotServer:OnPlayerDestroyed(p_Player)
	m_NodeEditor:OnPlayerDestroyed(p_Player)
	m_AirTargets:OnPlayerDestroyed(p_Player)
end

---VEXT Server Soldier:HealthAction Event
---@param p_Soldier SoldierEntity
---@param p_Action HealthStateAction|integer
function FunBotServer:OnSoldierHealthAction(p_Soldier, p_Action)
	m_BotManager:OnSoldierHealthAction(p_Soldier, p_Action)
end

-- =============================================
-- CapturePoint Events.
-- =============================================

---VEXT Server CapturePoint:Lost Event
---@param p_CapturePoint Entity @`CapturePointEntity`
function FunBotServer:OnCapturePointLost(p_CapturePoint)
	m_GameDirector:OnCapturePointLost(p_CapturePoint)
end

---VEXT Server CapturePoint:Captured Event
---@param p_CapturePoint Entity @`CapturePointEntity`
function FunBotServer:OnCapturePointCaptured(p_CapturePoint)
	m_GameDirector:OnCapturePointCaptured(p_CapturePoint)
end

---VEXT Server Player:EnteredCapturePoint Event
---@param p_Player Player
---@param p_CapturePoint Entity @`CapturePointEntity`
function FunBotServer:OnPlayerEnteredCapturePoint(p_Player, p_CapturePoint)
	m_GameDirector:OnPlayerEnterExitCapturePoint(p_Player, p_CapturePoint)
end

---VEXT Server Player:EnteredCapturePoint Event
---@param p_Player Player
---@param p_CapturePoint Entity @`CapturePointEntity`
function FunBotServer:OnPlayerExitedCapturePoint(p_Player, p_CapturePoint)
	m_GameDirector:OnPlayerEnterExitCapturePoint(p_Player, p_CapturePoint)
end

-- =============================================
-- Vehicle Events.
-- =============================================

---VEXT Server Vehicle:SpawnDone Event
---@param p_VehicleEntity Entity @`ControllableEntity`
function FunBotServer:OnVehicleSpawnDone(p_VehicleEntity)
	m_GameDirector:OnVehicleSpawnDone(p_VehicleEntity)
end

function FunBotServer:OnVehicleUnspawn(p_VehicleEntity, p_VehiclePoints, p_HotTeam)
	m_GameDirector:OnVehicleUnspawn(p_VehicleEntity, p_VehiclePoints, p_HotTeam)
end

---VEXT Server Vehicle:Damage Event
---@param p_VehicleEntity Entity @`ControllableEntity`
---@param p_Damage number
---@param p_DamageGiverInfo DamageGiverInfo|nil
function FunBotServer:OnVehicleDamage(p_VehicleEntity, p_Damage, p_DamageGiverInfo)
	m_BotManager:OnVehicleDamage(p_VehicleEntity, p_Damage, p_DamageGiverInfo)
end

---VEXT Server Vehicle:Enter Event
---@param p_VehicleEntity Entity @`ControllableEntity`
---@param p_Player Player
function FunBotServer:OnVehicleEnter(p_VehicleEntity, p_Player)
	m_GameDirector:OnVehicleEnter(p_VehicleEntity, p_Player)
	m_PlayerData:OnVehicleEnter(p_VehicleEntity, p_Player)
	m_AirTargets:OnVehicleEnter(p_VehicleEntity, p_Player)
end

---VEXT Server Vehicle:Exit Event
---@param p_VehicleEntity Entity @`ControllableEntity`
---@param p_Player Player
function FunBotServer:OnVehicleExit(p_VehicleEntity, p_Player)
	m_GameDirector:OnVehicleExit(p_VehicleEntity, p_Player)
	m_PlayerData:OnVehicleExit(p_VehicleEntity, p_Player)
	m_AirTargets:OnVehicleExit(p_VehicleEntity, p_Player)
end

-- =============================================
-- Hooks.
-- =============================================

---VEXT Server Soldier:Damage Hook
---@param p_HookCtx HookContext
---@param p_Soldier SoldierEntity
---@param p_Info DamageInfo
---@param p_GiverInfo DamageGiverInfo
function FunBotServer:OnSoldierDamage(p_HookCtx, p_Soldier, p_Info, p_GiverInfo)
	m_BotManager:OnSoldierDamage(p_HookCtx, p_Soldier, p_Info, p_GiverInfo)
end

function FunBotServer:OnEntityFactoryCreate(p_HookCtx, p_EntityData, p_Transform)
	local s_TypeName = p_EntityData.typeInfo.name
	-- The original may only be called once, keep the created entity for all users.
	local s_CreatedEntity = nil
	local s_Called = false

	if s_TypeName == "MissileEntityData" then
		local s_MissileEntityData = MissileEntityData(p_EntityData)
		if s_MissileEntityData.lockingController then
			s_CreatedEntity = p_HookCtx:Call()
			s_Called = true
			if s_CreatedEntity then
				local s_TimeDelay = s_MissileEntityData.engineTimeToIgnition + s_MissileEntityData.timeToActivateGuidingSystem
				local s_MaxSpeed = s_MissileEntityData.maxSpeed

				m_BotManager:CheckForFlareOrSmoke(s_CreatedEntity, s_MaxSpeed, s_TimeDelay)
			end
		end
	end

	if (Registry.DEBUG.VEHICLE_PROJECTILE_TRACE or m_AimEvaluation:IsEnabled()) and
		(s_TypeName == "ProjectileEntityData" or s_TypeName == "BulletEntityData" or s_TypeName == "MissileEntityData") then
		if not s_Called then
			s_CreatedEntity = p_HookCtx:Call()
		end
		if m_AimEvaluation:IsEnabled() then
			m_AimEvaluation:OnProjectileCreated(p_Transform, s_CreatedEntity, s_TypeName)
		end
	end
end

---@param p_HookCtx HookContext
---@param p_Entity Entity
---@param p_Hit RayCastHit
---@param p_GiverInfo DamageGiverInfo
function FunBotServer:OnBulletEntityCollision(p_HookCtx, p_Entity, p_Hit, p_GiverInfo)
	if m_AimEvaluation:IsEnabled() then
		m_AimEvaluation:OnBulletCollision(p_Entity, p_Hit, p_GiverInfo)
	end
	if m_AimProbe.m_Enabled then
		m_AimProbe:OnBulletCollision(p_Hit, p_GiverInfo)
	end

	if Registry.COMMON.USE_BUGGED_HITBOXES then
		return
	end

	if Registry.DEBUG.VEHICLE_PROJECTILE_TRACE then
		Globals.LastProjectile = SpatialEntity(p_Entity).transform
	end

	if p_GiverInfo.giver and p_GiverInfo.giver.onlineId == 0 then
		local s_SyncedGameSettings = ResourceManager:GetSettings("SyncedGameSettings")

		if not s_SyncedGameSettings then return end

		s_SyncedGameSettings = SyncedGameSettings(s_SyncedGameSettings)
		s_SyncedGameSettings:MakeWritable()
		s_SyncedGameSettings.allowClientSideDamageArbitration = false
		p_HookCtx:Call()
		s_SyncedGameSettings.allowClientSideDamageArbitration = true
	end
end

-- =============================================
-- Custom Events.
-- =============================================

function FunBotServer:OnClientRaycastResults(p_Player, p_RaycastResults)
	m_BotManager:OnClientRaycastResults(p_Player, p_RaycastResults)
end

---Debug: the raycast-costs of a client (ClientBotManager:_UpdateRayStats).
---@param p_Player Player
---@param p_Stats table
function FunBotServer:OnClientRayStats(p_Player, p_Stats)
	if Registry.DEBUG.ROUND_STATS_INTERVAL <= 0 or type(p_Stats) ~= 'table' then
		return
	end
	local s_Seconds = math.max(tonumber(p_Stats.Seconds) or 1, 0.001)
	local s_Rays = math.max(tonumber(p_Stats.Rays) or 0, 1)
	print(string.format("[RoundStats] Client %s: %.1f frames/s | rays %.1f/s, %.3f ms/ray avg, max %.2f ms, max %.2f ms in one frame, %.3f ms/frame | bot-bot received %.1f/s done %.1f/s visible %d dropped %d queue max %d | enemy-check rays %.1f/s | tick-scale %.2f",
		p_Player.name, (p_Stats.Frames or 0) / s_Seconds, (p_Stats.Rays or 0) / s_Seconds,
		(p_Stats.RayMs or 0) / s_Rays, p_Stats.RayMaxMs or 0, p_Stats.FrameRayMaxMs or 0,
		(p_Stats.RayMs or 0) / math.max(p_Stats.Frames or 1, 1),
		(p_Stats.BotBotReceived or 0) / s_Seconds, (p_Stats.BotBotDone or 0) / s_Seconds, p_Stats.BotBotVisible or 0,
		p_Stats.Dropped or 0, p_Stats.QueueMax or 0, (p_Stats.EnemyRays or 0) / s_Seconds,
		tonumber(p_Stats.TickScale) or 0))
	print(string.format("[RoundStats] Client %s: render %.1f fps, longest frame %.1f ms, %d frames > 25 ms | update %.3f ms avg, max %.2f ms (with GC %d, max %.2f ms, without max %.2f ms) | rays > 2 ms: %d (GC inside %d) | player list max %.2f ms, send max %.2f ms, %.1f sends/s %.3f ms avg | pair lookup max %.2f ms, rest of the update max %.2f ms",
		p_Player.name, (p_Stats.RenderFrames or 0) / s_Seconds, p_Stats.RenderMaxMs or 0, p_Stats.Hitches or 0,
		(p_Stats.UpdateMs or 0) / math.max(p_Stats.Frames or 1, 1), p_Stats.UpdateMaxMs or 0, p_Stats.GcUpdates or 0,
		p_Stats.GcMaxMs or 0, p_Stats.NoGcMaxMs or 0, p_Stats.SlowRays or 0, p_Stats.SlowRaysGc or 0,
		p_Stats.PlayersMaxMs or 0, p_Stats.SendMaxMs or 0, (p_Stats.Sends or 0) / s_Seconds,
		(p_Stats.SendMs or 0) / math.max(p_Stats.Sends or 1, 1), p_Stats.PairMaxMs or 0, p_Stats.OtherMaxMs or 0))
end

function FunBotServer:OnBotAbortWait(p_BotId)
	m_BotManager:OnBotAbortWait(p_BotId)
end

function FunBotServer:OnBotExitVehicle(p_BotId)
	m_BotManager:OnBotExitVehicle(p_BotId)
end

function FunBotServer:OnRequestClientSettings(p_Player)
	NetEvents:SendToLocal('WriteClientSettings', p_Player, Config, true)
	m_Console:RegisterConsoleCommands(p_Player)
	m_BotManager:RegisterActivePlayer(p_Player)
	m_NodeEditor:RegisterActivePlayer(p_Player)
	m_ServerRaycasts:SendStateToPlayer(p_Player)
end

function FunBotServer:OnRequestEnterVehicle(p_Player, p_BotId)
	m_BotManager:OnRequestEnterVehicle(p_Player, p_BotId)
end

function FunBotServer:OnRequestChangeSeatVehicle(p_Player, p_SeatNumber)
	m_BotManager:OnRequestChangeSeatVehicle(p_Player, p_SeatNumber)
end

function FunBotServer:OnConsoleCommandSetConfig(p_Player, p_Name, p_Value)
	m_Console:OnConsoleCommandSetConfig(p_Player, p_Name, p_Value)
end

function FunBotServer:OnConsoleCommandSaveAll(p_Player, p_Args)
	m_Console:OnConsoleCommandSaveAll(p_Player, p_Args)
end

function FunBotServer:OnConsoleCommandRestore(p_Player, p_Args)
	m_Console:OnConsoleCommandRestore(p_Player, p_Args)
end

function FunBotServer:OnSpawnGrenade(p_Player, p_Args)
	if p_Player.soldier == nil then
		return
	end

	local position = p_Player.soldier.worldTransform.trans:Clone()
	position.y = position.y + 0.1

	m_Logger:Write("Grenade spawn at " .. tostring(position))
	self:SpawnGrenade(position)
end

function FunBotServer:OnDestroyObstaclesTest(p_Player, p_Args)
	if type(p_Args) ~= 'table' then
		return
	end
	self:DestroyObstacles(p_Args[1], p_Args[2])
end

function FunBotServer:SpawnGrenade(p_Position)
	local resource = ResourceManager:SearchForDataContainer('Weapons/M67/M67_Projectile')
	if not resource then
		return
	end

	local creationParams = EntityCreationParams()
	creationParams.transform = LinearTransform()
	creationParams.networked = true
	creationParams.transform.trans = p_Position

	local createdBus = EntityManager:CreateEntitiesFromBlueprint(resource, creationParams)

	if createdBus == nil then
		return
	end

	for _, entity in pairs(createdBus.entities) do
		entity:Init(Realm.Realm_ClientAndServer, true)
	end
end

function FunBotServer:OnTeleportTo(p_Player, p_Transform)
	-- The transform comes from the client.
	if p_Player == nil or p_Player.soldier == nil or type(p_Transform) ~= 'userdata' then
		return
	end

	p_Player.soldier:SetTransform(p_Transform)
end

-- =============================================
-- Register Callbacks.
-- =============================================

-- TODO: what is this doing? add a comment.
---@param p_ServerSettings ServerSettings|DataContainer
function FunBotServer:OnServerSettingsCallback(p_ServerSettings)
	p_ServerSettings = ServerSettings(p_ServerSettings)
	p_ServerSettings:MakeWritable()
	p_ServerSettings.isRenderDamageEvents = true
	m_Logger:Write("Changed ServerSettings")
end

-- Set up if the game should use server sided bullet damage for all players or just for bots.
---@param p_SyncedGameSettings SyncedGameSettings|DataContainer
function FunBotServer:OnSyncedGameSettingsCallback(p_SyncedGameSettings)
	p_SyncedGameSettings = SyncedGameSettings(p_SyncedGameSettings)
	p_SyncedGameSettings:MakeWritable()
	if Registry.COMMON.USE_BUGGED_HITBOXES then
		p_SyncedGameSettings.allowClientSideDamageArbitration = false
	else
		p_SyncedGameSettings.allowClientSideDamageArbitration = true
	end
end

---@param p_FiringFunctionData FiringFunctionData|DataContainer
function FunBotServer:OnStationaryAACallback(p_FiringFunctionData)
	p_FiringFunctionData = FiringFunctionData(p_FiringFunctionData)
	p_FiringFunctionData:MakeWritable()
	p_FiringFunctionData.overHeat.heatPerBullet = 0.0001
	p_FiringFunctionData.dispersion[1].minAngle = 0.2
	p_FiringFunctionData.dispersion[1].maxAngle = 0.6
end

-- Tweak team setup.
-- TODO: this will require some tweaks once the runtime branch releases.
---@param p_AutoTeamEntityData AutoTeamEntityData|DataContainer
function FunBotServer:OnAutoTeamEntityDataCallback(p_AutoTeamEntityData)
	p_AutoTeamEntityData = AutoTeamEntityData(p_AutoTeamEntityData)
	p_AutoTeamEntityData:MakeWritable()
	p_AutoTeamEntityData.rotateTeamOnNewRound = false
	p_AutoTeamEntityData.teamAssignMode = TeamAssignMode.TamOneTeam
	p_AutoTeamEntityData.playerCountNeededToAutoBalance = 127
	p_AutoTeamEntityData.teamDifferenceToAutoBalance = 127
	p_AutoTeamEntityData.autoBalance = false
	p_AutoTeamEntityData.forceIntoSquad = true
end

-- Store the respawn delay.
---@param p_HumanPlayerEntityData HumanPlayerEntityData|DataContainer
function FunBotServer:OnHumanPlayerEntityDataCallback(p_HumanPlayerEntityData)
	p_HumanPlayerEntityData = HumanPlayerEntityData(p_HumanPlayerEntityData)
	self.m_PlayerKilledDelay = p_HumanPlayerEntityData.playerKilledDelay
end

-- =============================================
-- Functions.
-- =============================================

-- Support loading the mod mid game.
function FunBotServer:OnModReloaded()
	local s_FullLevelPath = SharedUtils:GetLevelName()

	if s_FullLevelPath == nil then
		return
	end

	local s_FullLevelPathTable = s_FullLevelPath:split('/')
	local s_Level = s_FullLevelPathTable[#s_FullLevelPathTable]
	local s_GameMode = SharedUtils:GetCurrentGameMode()

	if s_Level ~= nil and s_GameMode ~= nil then
		m_Logger:Write(s_Level .. '_' .. s_GameMode .. ' reloaded')
		self:OnLevelLoaded(s_Level, s_GameMode, TicketManager:GetCurrentRound(), TicketManager:GetRoundCount())
	end
end

-- Set up the used respawn time, which gets calculated by value * rcon multiplier.
function FunBotServer:SetRespawnDelay()
	local s_RconResponseTable = RCON:SendCommand('vars.playerRespawnTime')
	local s_RespawnTimeModifier = s_RconResponseTable and tonumber(s_RconResponseTable[2])

	if self.m_PlayerKilledDelay > 0 and s_RespawnTimeModifier ~= nil then
		Globals.RespawnDelay = self.m_PlayerKilledDelay * s_RespawnTimeModifier / 100
	else
		Globals.RespawnDelay = 10.0
	end
end

-- Give each bot a persona through generated attributes.
function FunBotServer:CreateBotAttributes()
	m_BotCreator:CreateBotAttributes()
end

-- Compatibility with other mods.
function FunBotServer:DetectSpecialMods()
	local s_RconResponseTable = RCON:SendCommand('modlist.ListRunning')
	Globals.IsInputRestrictionDisabled = false
	Globals.RemoveKitVisuals = false

	for i = 2, #s_RconResponseTable do
		local s_ModName = s_RconResponseTable[i]

		if string.find(s_ModName:lower(), "preround") ~= nil then
			Globals.IsInputRestrictionDisabled = true
		end

		if string.find(s_ModName:lower(), "civilianizer") ~= nil then
			Globals.RemoveKitVisuals = true
		end
	end
end

-- Handle engine input restrictions by subscribing to relevant entity events.
function FunBotServer:RegisterInputRestrictionEventCallbacks()
	-- Disable inputs on start of round.
	Globals.IsInputAllowed = true

	if Globals.IsInputRestrictionDisabled then
		return
	end

	local s_EntityIterator = EntityManager:GetIterator("ServerInputRestrictionEntity")
	local s_Entity = s_EntityIterator:Next()

	while s_Entity do
		s_Entity = Entity(s_Entity)

		if s_Entity.data.instanceGuid == Guid('E8C37E6A-0C8B-4F97-ABDD-28715376BD2D') or
			-- Cq / CD assault / tank- / air superiority.
			s_Entity.data.instanceGuid == Guid('593710B7-EDC4-4EDB-BE20-323E7B0CE023') or -- Tdm XP4.
			s_Entity.data.instanceGuid == Guid('6F42FBE3-428A-463A-9014-AA0C6E09DA64') or -- Tdm.
			s_Entity.data.instanceGuid == Guid('9EDC59FB-5821-4A37-A739-FE867F251000') or -- Rush / sq rush.
			s_Entity.data.instanceGuid == Guid('BF4003AC-4B85-46DC-8975-E6682815204D') or -- Domination / scavenger.
			s_Entity.data.instanceGuid == Guid('A0158B87-FA34-4ED2-B752-EBFC1A34B081') or -- Gunmaster XP4.
			s_Entity.data.instanceGuid == Guid('AAF90FE3-D1CA-4CFE-84F3-66C6146AD96F') or -- Gunmaster.
			s_Entity.data.instanceGuid == Guid('753BD81F-07AC-4140-B05C-24210E1DF3FA') or -- Sqdm XP4.
			s_Entity.data.instanceGuid == Guid('CBFB0D7E-8561-4216-9AB2-99E14E9D18D0') or -- Sqdm noVehicles.
			s_Entity.data.instanceGuid == Guid('A40B08B7-D781-487A-8D0C-2E1B911C1949') then -- Sqdm.
			-- Rip CTF.
			s_Entity:RegisterEventCallback(function(p_Entity, p_Event)
				if p_Event.eventId == MathUtils:FNVHash("Activate") and Globals.IsInputAllowed then
					Globals.IsInputAllowed = false
				elseif p_Event.eventId == MathUtils:FNVHash("Deactivate") and not Globals.IsInputAllowed then
					Globals.IsInputAllowed = true
				end
			end)
		end

		s_Entity = s_EntityIterator:Next()
	end
end

-- Set up the amount of bots per team to create based on the settings for the current gamemode.
---@param p_GameMode string
function FunBotServer:SetMaxBotsPerTeam(p_GameMode)
	if p_GameMode == 'TeamDeathMatchC0' then
		Globals.MaxBotsPerTeam = Config.MaxBotsPerTeamTdmc
	elseif p_GameMode == 'TeamDeathMatch0' then
		Globals.MaxBotsPerTeam = Config.MaxBotsPerTeamTdm
	elseif p_GameMode == 'SquadDeathMatch0' then
		Globals.MaxBotsPerTeam = Config.MaxBotsPerTeamSdm
	elseif p_GameMode == 'GunMaster0' then
		Globals.MaxBotsPerTeam = Config.MaxBotsPerTeamGm
	elseif p_GameMode == 'Scavenger0' then
		Globals.MaxBotsPerTeam = Config.MaxBotsPerTeamS
	elseif p_GameMode == 'ConquestLarge0' then
		Globals.MaxBotsPerTeam = Config.MaxBotsPerTeamCl
	elseif p_GameMode == 'ConquestSmall0' or p_GameMode == 'TankSuperiority0' or p_GameMode == 'BFLAG' or p_GameMode == 'BFLAG0' then
		Globals.MaxBotsPerTeam = Config.MaxBotsPerTeamCs
	elseif p_GameMode == 'ConquestAssaultLarge0' then
		Globals.MaxBotsPerTeam = Config.MaxBotsPerTeamCal
	elseif p_GameMode == 'ConquestAssaultSmall0' or p_GameMode == 'ConquestAssaultSmall1' then
		Globals.MaxBotsPerTeam = Config.MaxBotsPerTeamCas
	elseif p_GameMode == 'RushLarge0' then
		Globals.MaxBotsPerTeam = Config.MaxBotsPerTeamRl
	elseif p_GameMode == 'Domination0' then
		Globals.MaxBotsPerTeam = Config.MaxBotsPerTeamD
	elseif p_GameMode == 'CaptureTheFlag0' then
		Globals.MaxBotsPerTeam = Config.MaxBotsPerTeamCtf
	else
		Globals.MaxBotsPerTeam = Config.MaxBotsPerTeamDefault
	end
end

-- Update number of teams and current gamemode.
function FunBotServer:SetGameMode(p_GameMode, p_LevelName)
	Globals.NrOfTeams = 2
	if p_GameMode == 'TeamDeathMatchC0' or p_GameMode == 'TeamDeathMatch0' then
		Globals.IsTdm = true
	else
		Globals.IsTdm = false
	end

	if p_GameMode == 'SquadDeathMatch0' then
		Globals.NrOfTeams = 4
		Globals.IsSdm = true
	else
		Globals.IsSdm = false
	end

	if p_GameMode == 'GunMaster0' then
		Globals.IsGm = true
	else
		Globals.IsGm = false
	end

	if p_GameMode == 'Scavenger0' then
		Globals.IsScavenger = true
	else
		Globals.IsScavenger = false
	end

	if p_GameMode == 'ConquestLarge0' or
		p_GameMode == 'ConquestSmall0' or
		p_GameMode == 'ConquestAssaultLarge0' or
		p_GameMode == 'ConquestAssaultSmall0' or
		p_GameMode == 'ConquestAssaultSmall1' or
		p_GameMode == 'TankSuperiority0' or
		p_GameMode == 'CaptureTheFlag0' or
		p_GameMode == 'BFLAG0' or
		p_GameMode == 'BFLAG' or
		p_GameMode == 'AirSuperiority0' or
		-- Capture points as in conquest (A, B, C), the spawns of the game as in deathmatch (BotSpawner:_TriggerSpawn).
		p_GameMode == 'Domination0' then
		Globals.IsConquest = true
	else
		Globals.IsConquest = false
	end

	-- A mod: conquest small of MP_001 around B, with its own waypoint-file (MP_001_BFLAG, NodeEditor:OnLevelLoaded).
	Globals.IsBflag = p_GameMode == 'BFLAG0' or p_GameMode == 'BFLAG'

	-- Counts as conquest (the stands of the flags are HQs). With a mesh the flags are the objectives
	-- (GameDirector:_InitFlags), without one the bots walk the paths as in deathmatch.
	Globals.IsCtf = p_GameMode == 'CaptureTheFlag0'

	if p_GameMode == 'AirSuperiority0' then
		Globals.IsAirSuperiority = true
	else
		Globals.IsAirSuperiority = false
	end

	if p_GameMode == 'ConquestAssaultLarge0' or
		p_GameMode == 'ConquestAssaultSmall0' or
		p_GameMode == 'ConquestAssaultSmall1' then
		Globals.IsAssault = true
	else
		Globals.IsAssault = false
	end

	if p_GameMode == 'Domination0' then
		Globals.IsDomination = true
	else
		Globals.IsDomination = false
	end

	if p_GameMode == 'RushLarge0' or
		p_GameMode == 'SquadRush0' then
		Globals.IsRush = true
		if p_LevelName == "MP_Subway" or p_LevelName == "XP4_Rubble" then
			Globals.IsRushWithoutVehicles = true
		else
			Globals.IsRushWithoutVehicles = false
		end
	else
		Globals.IsRush = false
		Globals.IsRushWithoutVehicles = false
	end

	if p_GameMode == 'SquadRush0' then
		Globals.IsSquadRush = true
	else
		Globals.IsSquadRush = false
	end
end

if g_FunBotServer == nil then
	---@type FunBotServer
	g_FunBotServer = FunBotServer()
end

return g_FunBotServer
