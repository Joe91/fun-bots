---@class GameDirector
---@overload fun():GameDirector
GameDirector = class('GameDirector')

---@type NodeCollection
local m_NodeCollection = require('NodeCollection')
---@type Utilities
local m_Utilities = require('__shared/Utilities')
---@type Vehicles
local m_Vehicles = require("Vehicles")
---@type NavZones
local m_NavZones = require('NavZones')
---@type SpawnPoints
local m_SpawnPoints = require('SpawnPoints')
---@type DebugBridge
local m_DebugBridge = require('Debug/DebugBridge')
---@type Logger
local m_Logger = Logger("GameDirector", Debug.Server.GAMEDIRECTOR)

-- Coordinates of the nodes as plain numbers, per path: { Position, x, y, z, Position, x, y, z, ... }.
-- Reading x, y and z of a Vec3 costs ~0.4 µs each, too much for searches over all nodes of a map (50000 on big maps).
-- A node is re-read when its Position is another object than the cached one (positions are replaced, never changed).
local s_NodeCoords = {}

-- An amphibious vehicle takes a path of the boats (water only) only if no path it can go ashore on is this many metres
-- closer. MP_017 rush: the AAV took the RHIB path next to its spawn, drove to the beach where the path ends, back to
-- the ship over it and got stuck between the boats; its own path ashore starts 2 m farther away.
local AMPHIBIOUS_WATER_PATH_PENALTY = 30.0
-- Boats within LANDING_RADIUS m of the end of a water-path stay there (HasVehicleWay), unless a water-path starts within
-- LANDING_START_DISTANCE m of it.
local LANDING_RADIUS = 25.0
local LANDING_START_DISTANCE = 45.0

local function _AccessEntity(p_Entity)
	return p_Entity.data ~= nil
end

-- Accessing a destroyed entity raises an error, so probe it in protected mode.
local function _IsEntityValid(p_Entity)
	if p_Entity == nil then
		return false
	end
	local s_Ok, s_HasData = pcall(_AccessEntity, p_Entity)
	return s_Ok and s_HasData
end

---Whether the spawn of the game is on (a spawn of a capture point only while its team holds it).
---@param p_Entity Entity
---@return boolean
local function _SpawnOn(p_Entity)
	local s_Ok, s_On = pcall(function() return SpawnEntity(p_Entity).enabled end)
	return s_Ok and s_On == true
end

---The team a soldier spawn of the game puts its soldiers into: the team of its data (HQs, bases), else the one the
---spawn has now (a capture point: whoever holds it).
---@param p_Entity Entity
---@return TeamId|integer|nil
local function _SpawnTeam(p_Entity)
	local s_Ok, s_Team = pcall(function()
		if p_Entity.data ~= nil and p_Entity.data:Is('CharacterSpawnReferenceObjectData') then
			local s_DataTeam = CharacterSpawnReferenceObjectData(p_Entity.data).team
			if s_DataTeam == TeamId.Team1 or s_DataTeam == TeamId.Team2 then
				return s_DataTeam
			end
		end
		return SpawnEntity(p_Entity).teamId
	end)
	return s_Ok and s_Team or nil
end

-- Removes destroyed entities from a list in place and returns it.
local function _PruneInvalidEntities(p_List)
	if p_List == nil then
		return p_List
	end
	for l_Index = #p_List, 1, -1 do
		if not _IsEntityValid(p_List[l_Index]) then
			table.remove(p_List, l_Index)
		end
	end
	return p_List
end

-- Levels with a mesh: a vehicle is in a base (spawned into directly) if an HQ of its team is this close, without HQs
-- (rush) a spawn of the game of its team.
local VEHICLE_HQ_RANGE = 120.0
local VEHICLE_SPAWN_POINT_RANGE = 60.0
-- Metres a capture point to defend seems farther to a driver than one to attack: it attacks if it can.
local DRIVER_DEFEND_PENALTY = 1000.0
-- A spawn without a way to any objective (the ship of the attackers): a squad-mate at least this far away is spawned on.
local STRANDED_MATE_DISTANCE = 60.0
-- Seconds a bot without an objective waits where no way leads on before it respawns at a mate (_CheckStranded).
local STRANDED_TIME = 30.0
-- No spawn on a squad mate with an enemy this close (as for players: a mate in a fight): squad rush, 2026-10-18, 42 of
-- the 45 spawns next to an enemy on XP3_Valley were on a mate.
local MATE_SPAWN_ENEMY_DISTANCE = 25.0
-- Rush: defenders that go to an armed MCOM, the closest ones (_ArmedDefenders).
local ARMED_DEFENDERS = 5

function GameDirector:__init()
	self:RegisterVars()
end

function GameDirector:RegisterVars()
	self.m_UpdateTimer = -1

	self.m_AllObjectives = {}
	self.m_Translations = {}
	self.m_ArmedMcoms = {}
	-- Who armed which MCOM ("mcom N" -> player id): the game names that player when it goes off (OnMcomDestroyedBy).
	self.m_ArmedBy = {}
	-- Rush: the first destroyed MCOM of the stage and the one that is left (_FallenHolders).
	---@type { Name: string, Left: string }|nil
	self.m_FallenMcom = nil
	-- MCOMs that are gone for certain: the game named the player who armed them (OnMcomDestroyedBy).
	---@type table<string, boolean>
	self.m_ConfirmedMcoms = {}
	-- Since when all MCOMs of the stage count as destroyed (_UpdateTimersOfMcoms).
	self.m_StageDoneSince = nil
	self.m_ObjectivePositions = {}

	self.m_RushStageCounter = 0

	-- Vehicles a bot spawns for (ReserveVehicle): objective name -> { Bot = player id, Time = seconds }.
	self.m_VehicleReservations = {}
	-- Levels with a mesh: the objectives of the vehicles themselves, by name (_RefreshVehicleEntities).
	self.m_VehicleObjectives = {}
	-- MCOMs of the level: "mcom N" -> { Position, Stand, Yaw } or false (GetMcom), the positions of the engine.
	self.m_Mcoms = {}
	self.m_McomTries = {}
	-- Vehicles that got stuck with a bot driving ("vehicle <id>" -> { Position, Time }): no objective for a while.
	self.m_StuckVehicles = {}
	-- Health of the vehicles bots drove, and which ones their driver repairs (NoteVehicleHealth, SetRepairedBy).
	self.m_VehicleHealth = {}
	self.m_RepairedVehicles = {}
	-- Whether there is a vehicle-path for a terrain (HasVehicleWay), with the paths it was found for.
	self.m_VehicleWays = nil
	self.m_EngineMcoms = nil
	-- Rush: the team of each soldier-spawn of the level (false: none), by instanceId, and where each team can spawn
	-- (_TeamSpawnPositions).
	---@type table<integer, integer|false>
	self.m_SpawnTeams = {}
	---@type table<integer, { Time: number, Positions: Vec3[] }>
	self.m_TeamSpawns = {}

	self.m_SpawnableStationaryAas = {}
	-- Owning team of each stationary AA, by instanceId.
	self.m_StationaryAaTeams = {}
	-- Levels with a mesh: team of the vehicle-spawn of the engine each vehicle spawned at, by instanceId.
	self.m_VehicleSpawnTeams = {}
	-- Vehicles of the base away from the HQ: the spawn of the game that puts soldiers into it, by instanceId.
	self.m_SpawnInVehicle = {}
	self.m_SpawnableVehicles = {}
	self.m_MobileRespawnVehicles = {}
	self.m_AvailableVehicles = {}
	self.m_Beacons = {}
	self.m_Gunship = nil
	self.m_GunshipObjectiveName = nil
	self.m_GunshipObjectiveTeam = nil
	-- Gunship seat kept free for a player (comm-action), until the time runs out.
	self.m_GunshipReservedEntry = nil
	self.m_GunshipReservedUntil = 0.0

	self.m_MapCompletelyLoaded = false
	self.m_SpawnedEntitiesToProcess = {}

	-- Vehicles outside of the combat-area (OnCombatArea), by the name of their objective ("vehicle <instanceId>"): no
	-- bot spawns into them or goes there.
	self.m_OutsideVehicles = {}
	-- Capture the flag: the flag of each team (_InitFlags), by TeamId.
	self.m_Flags = {}
	self.m_FlagTimer = 0.0
	-- Since when both carriers wait at their stands (_UpdateFlagStandoff).
	---@type number|nil
	self.m_FlagStandoff = nil
	self.m_FlagFindTime = 0.0

	self._AllCapturePoints = {}
	self._McomPositions = {}
	self._AllBases = {}
end

-- =============================================
-- Events.
-- =============================================

-- =============================================
-- Level Events.
-- =============================================

function GameDirector:OnLevelLoaded()
	self:_RegisterRushEventCallbacks()
	-- To-do: assign weights to each objective.
	self.m_UpdateTimer = 0
	if Globals.GameMode == "RushLarge0" then
		self.m_GunshipObjectiveTeam = TeamId.Team1 -- only attacking team has the gunship in rush
		self.m_GunshipObjectiveName = nil
	else
		self.m_GunshipObjectiveTeam = nil
		self.m_GunshipObjectiveName = self:GetGunshipObjectiveName(Globals.LevelName, Globals.GameMode)
	end



	for i = 0, Globals.NrOfTeams do
		self.m_SpawnableVehicles[i] = {}
		self.m_MobileRespawnVehicles[i] = {}
		self.m_SpawnableStationaryAas[i] = {}
		self.m_AvailableVehicles[i] = {}
	end
end

function GameDirector:OnLoadFinished()
	if self.m_MapCompletelyLoaded then
		-- The waypoints again during the round (command paths_reload): the rush stage and what is known stay, else
		-- each load counted the stage up (_InitObjectives).
		self:ReloadObjectives()
		return
	end
	self.m_MapCompletelyLoaded = true
	-- parse all objectives
	self:_InitObjectives()
	-- update all already spawned vehicles (before the paths and objectives were ready)
	for l_Index = 1, #self.m_SpawnedEntitiesToProcess do
		local l_VehicleEntity = self.m_SpawnedEntitiesToProcess[l_Index]
		self:OnVehicleSpawnDone(l_VehicleEntity)
	end
	self.m_SpawnedEntitiesToProcess = {}
end

function GameDirector:OnLevelDestroy()
	self:RegisterVars()
	s_NodeCoords = {}
end

---VEXT Server Server:RoundOver Event
---@param p_RoundTime number
---@param p_WinningTeam TeamId|integer
function GameDirector:OnRoundOver(p_RoundTime, p_WinningTeam)
	if m_DebugBridge.m_Enabled then
		local s_Tickets = {}
		for l_Team = 1, Globals.NrOfTeams do
			s_Tickets[l_Team] = TicketManager:GetTicketCount(l_Team)
		end
		m_DebugBridge:Event('round_over', { winner = p_WinningTeam, roundTime = p_RoundTime, tickets = s_Tickets })
	end
	self.m_UpdateTimer = -1
	self.m_Beacons = {}
	-- Vehicles of this round get destroyed, and their unspawn is ignored from now on.
	-- Not cleared on RoundReset, as vehicles of the next round might already be registered then.
	for l_Team = 0, Globals.NrOfTeams do
		self.m_SpawnableVehicles[l_Team] = {}
		self.m_MobileRespawnVehicles[l_Team] = {}
		self.m_SpawnableStationaryAas[l_Team] = {}
		self.m_AvailableVehicles[l_Team] = {}
	end
	self.m_StationaryAaTeams = {}
	self.m_SpawnInVehicle = {}
	self.m_Gunship = nil
	self.m_GunshipReservedEntry = nil
end

---VEXT Server Server:RoundReset Event
function GameDirector:OnRoundReset()
	self.m_AllObjectives = {}
	self.m_VehicleObjectives = {}
	self.m_Beacons = {}
	self.m_VehicleReservations = {}
	self.m_UpdateTimer = 0
end

-- =============================================
-- CapturePoint Events.
-- =============================================

---VEXT Server Player:EnteredCapturePoint Event
---@param p_Player Player
---@param p_CapturePoint CapturePointEntity|Entity
function GameDirector:OnPlayerEnterExitCapturePoint(p_Player, p_CapturePoint)
	p_CapturePoint = CapturePointEntity(p_CapturePoint)
	local s_ObjectiveName = self:_TranslateObjective(p_CapturePoint.transform.trans:Clone(), p_CapturePoint.name)
	self:_UpdateObjective(s_ObjectiveName, {
		isAttacked = p_CapturePoint.isAttacked
	})
end

---VEXT Server CapturePoint:Captured Event
---@param p_CapturePoint CapturePointEntity|Entity
function GameDirector:OnCapturePointCaptured(p_CapturePoint)
	p_CapturePoint = CapturePointEntity(p_CapturePoint)
	local s_ObjectiveName = self:_TranslateObjective(p_CapturePoint.transform.trans:Clone(), p_CapturePoint.name)
	self:_UpdateObjective(s_ObjectiveName, {
		team = p_CapturePoint.team,
		isAttacked = p_CapturePoint.isAttacked
	})

	if self.m_GunshipObjectiveName ~= nil
		and p_CapturePoint.name == self.m_GunshipObjectiveName
	then
		self.m_GunshipObjectiveTeam = p_CapturePoint.team;
		m_Logger:Write("Gunship capture point captured: " .. p_CapturePoint.name)
	end

	m_Logger:Write('GameDirector:_onCapture: ' .. s_ObjectiveName)
end

---VEXT Server CapturePoint:Lost Event
---@param p_CapturePoint CapturePointEntity|Entity
function GameDirector:OnCapturePointLost(p_CapturePoint)
	p_CapturePoint = CapturePointEntity(p_CapturePoint)
	local s_ObjectiveName = self:_TranslateObjective(p_CapturePoint.transform.trans:Clone(), p_CapturePoint.name)
	local s_IsAttacked = p_CapturePoint.flagLocation < 100.0 and p_CapturePoint.isControlled
	self:_UpdateObjective(s_ObjectiveName, {
		team = TeamId.TeamNeutral, -- p_CapturePoint.team
		isAttacked = s_IsAttacked
	})

	m_Logger:Write('GameDirector:_onLost: ' .. s_ObjectiveName)
end

---The bots in the order they get their objectives: the drivers that have one before all others.
---@param p_Bots Bot[]
---@return Bot[]
local function _DriversFirst(p_Bots)
	local s_Ordered, s_Others = {}, {}
	for l_Index = 1, #p_Bots do
		local l_Bot = p_Bots[l_Index]
		if (l_Bot:GetObjective() or '') ~= '' and l_Bot.m_ActiveVehicle ~= nil and l_Bot.m_Player.controlledEntryId == 0 then
			s_Ordered[#s_Ordered + 1] = l_Bot
		else
			s_Others[#s_Others + 1] = l_Bot
		end
	end
	for l_Index = 1, #s_Others do
		s_Ordered[#s_Ordered + 1] = s_Others[l_Index]
	end
	return s_Ordered
end

---VEXT Shared Engine:Update Event
---@param p_DeltaTime number
function GameDirector:OnEngineUpdate(p_DeltaTime)
	if self.m_UpdateTimer >= 0 then
		self.m_UpdateTimer = self.m_UpdateTimer + p_DeltaTime
		if next(self.m_Flags) ~= nil then
			self:_UpdateFlags(p_DeltaTime)
		end
	end

	if self.m_UpdateTimer < Registry.GAME_DIRECTOR.UPDATE_OBJECTIVES_CYCLE then
		return
	end

	if Globals.IsRush then
		self:_UpdateTimersOfMcoms(self.m_UpdateTimer)
	end
	self:_RefreshVehicleObjectives()

	self.m_UpdateTimer = 0

	-- Update bot → team list.
	local s_BotList = g_BotManager:GetBots()
	local s_BotsByTeam = {}

	local s_BotStates = g_BotStates
	for i = 1, #s_BotList do
		local l_Bot = s_BotList[i]
		if not l_Bot:IsInactive() and l_Bot.m_Player ~= nil then
			if s_BotsByTeam[l_Bot.m_Player.teamId] == nil then
				s_BotsByTeam[l_Bot.m_Player.teamId] = {}
			end

			s_BotsByTeam[l_Bot.m_Player.teamId][#s_BotsByTeam[l_Bot.m_Player.teamId] + 1] = l_Bot
			l_Bot:UpdateBorder()
			self:_CheckProgressOffMesh(l_Bot)
			self:_CheckObjectiveProgress(l_Bot)
			self:_CheckStranded(l_Bot)
			self:_CheckVehicleProgress(l_Bot)
		end
	end

	local s_MaxAssignsAttack = {}
	local s_MaxAssignsDefend = {}
	-- Evaluate how many bots are max- and min-assigned per objective.

	local s_AvailableObjectivesAttack = {}
	local s_AvailableObjectivesDefend = {}

	for l_Index = 1, #self.m_AllObjectives do
		local l_Objective = self.m_AllObjectives[l_Index]
		if not l_Objective.subObjective and not l_Objective.isBase and l_Objective.active and not l_Objective.destroyed and
			not l_Objective.isEnterVehiclePath then
			for i = 1, Globals.NrOfTeams do
				if s_AvailableObjectivesAttack[i] == nil or s_AvailableObjectivesDefend[i] == nil then
					s_AvailableObjectivesAttack[i] = 0
					s_AvailableObjectivesDefend[i] = 0
				end

				if l_Objective.team ~= i then
					s_AvailableObjectivesAttack[i] = s_AvailableObjectivesAttack[i] + 1
				end
				if l_Objective.team == i then
					s_AvailableObjectivesDefend[i] = s_AvailableObjectivesDefend[i] + 1
				end
			end
		end
	end

	for i = 1, Globals.NrOfTeams do
		s_MaxAssignsAttack[i] = 0
		s_MaxAssignsDefend[i] = 0

		if s_AvailableObjectivesAttack[i] == nil then
			s_AvailableObjectivesAttack[i] = 0
		end

		if s_AvailableObjectivesDefend[i] == nil then
			s_AvailableObjectivesDefend[i] = 0
		end

		-- apply weight to attack-objectives
		local s_TotalObjectivesBalanced = s_AvailableObjectivesAttack[i] * Registry.GAME_DIRECTOR.WEIGHT_ATTACK_OBJECTIVE +
			s_AvailableObjectivesDefend[i] * Registry.GAME_DIRECTOR.WEIGHT_DEFEND_OBJECTIVE

		-- assign bots to the objectives
		-- number of bots / weighted objective-count = bots per weight-unit
		if s_BotsByTeam[i] ~= nil then
			if s_TotalObjectivesBalanced > 0 then
				local s_BotsPerWeightObjective = #s_BotsByTeam[i] / s_TotalObjectivesBalanced
				s_MaxAssignsAttack[i] = math.floor((s_BotsPerWeightObjective * Registry.GAME_DIRECTOR.WEIGHT_ATTACK_OBJECTIVE) + 0.999)
				s_MaxAssignsDefend[i] = math.floor((s_BotsPerWeightObjective * Registry.GAME_DIRECTOR.WEIGHT_DEFEND_OBJECTIVE) + 0.999)
				if s_MaxAssignsDefend[i] == 0 then
					s_MaxAssignsDefend[i] = 1
				end
				if s_MaxAssignsAttack[i] == 0 then
					s_MaxAssignsAttack[i] = 1
				end
			else
				-- No objectives available -> assign nothing
				s_MaxAssignsAttack[i] = 0
				s_MaxAssignsDefend[i] = 0
			end

			if s_AvailableObjectivesAttack[i] == 0 then
				s_MaxAssignsAttack[i] = 0
			end
			if s_AvailableObjectivesDefend[i] == 0 then
				s_MaxAssignsDefend[i] = 0
			end
			local s_Escort, s_Hunters = self:_FlagAssigns(i, #s_BotsByTeam[i])
			if s_Escort ~= nil then
				s_MaxAssignsAttack[i], s_MaxAssignsDefend[i] = s_Escort, s_Hunters
			end
			-- DEBUG
			m_Logger:Write("maxBots Team " .. i .. ": " .. tostring(s_MaxAssignsAttack[i]) .. " - " .. tostring(s_MaxAssignsDefend[i]))
		end
	end

	-- Check objective statuses.
	-- Clear assigned-count on every cycle first
	-- s_BotsByTeam is keyed by team ID and has holes for teams without bots,
	-- so iterate over all teams instead of using #s_BotsByTeam.
	for l_BotTeam = 1, Globals.NrOfTeams do
		for l_Index = 1, #self.m_AllObjectives do
			local l_Objective = self.m_AllObjectives[l_Index]
			l_Objective.assigned[l_BotTeam] = 0
		end
		-- The drivers with an objective come first: a bot without one took the place of a driver further down the list, who
		-- turned round on the way there. Two of three changes of drivers were that.
		if s_BotsByTeam[l_BotTeam] ~= nil then
			s_BotsByTeam[l_BotTeam] = _DriversFirst(s_BotsByTeam[l_BotTeam])
		end
		-- Vehicles first: one bot per free seat, also if it comes later in the list than the bot that gets a new one.
		local l_Bots = s_BotsByTeam[l_BotTeam] or {}
		for l_Index = 1, #l_Bots do
			local s_Objective = self:_GetObjectiveObject(l_Bots[l_Index]:GetObjective())
			if s_Objective ~= nil and s_Objective.isEnterVehiclePath then
				s_Objective.assigned[l_BotTeam] = s_Objective.assigned[l_BotTeam] + 1
			end
		end
	end
	-- Reserved vehicles are taken as well, by the bot that spawns for them.
	-- For the team of that bot: a vehicle of no team (neutral) can be reserved as well.
	for l_Name, l_Reservation in pairs(self:_GetVehicleReservations()) do
		local s_Objective = self:_GetObjectiveObject(l_Name)
		local s_Player = PlayerManager:GetPlayerById(l_Reservation.Bot)
		local s_Team = s_Player ~= nil and s_Player.teamId or (s_Objective ~= nil and s_Objective.team) or 0
		if s_Objective ~= nil and s_Team >= 1 and s_Team <= Globals.NrOfTeams then
			s_Objective.assigned[s_Team] = s_Objective.assigned[s_Team] + 1
		end
	end

	-- Rush: the armed MCOMs. They blow up after 25 s: the defenders close enough go there, also the ones of the other
	-- MCOM (they stayed there, and an armed MCOM was disarmed once in 15 times, mostly nobody arrived).
	local s_ArmedMcoms = nil
	if Globals.IsRush then
		for l_Index = 1, #self.m_AllObjectives do
			local l_Objective = self.m_AllObjectives[l_Index]
			if l_Objective.isAttacked and l_Objective.active and not l_Objective.destroyed and not l_Objective.subObjective
				and self.m_ArmedMcoms[l_Objective.name] ~= nil then
				s_ArmedMcoms = s_ArmedMcoms or {}
				s_ArmedMcoms[#s_ArmedMcoms + 1] = l_Objective.name
			end
		end
	end

	local s_ArmedDefenders, s_ArmedDistances = nil, {}
	if s_ArmedMcoms ~= nil then
		s_ArmedDefenders, s_ArmedDistances = self:_ArmedDefenders(s_BotsByTeam[TeamId.Team2] or {}, s_ArmedMcoms)
	end

	local s_ArmedGuards = self:_ArmedGuards(s_BotsByTeam[TeamId.Team1] or {}, s_ArmedMcoms)
	local s_FallenHolders = self:_FallenHolders(s_BotsByTeam[TeamId.Team2] or {}, s_ArmedDefenders)

	for l_BotTeam = 1, Globals.NrOfTeams do
		local l_Bots = s_BotsByTeam[l_BotTeam] or {}
		local s_FlagForward = self:_FlagForward(l_BotTeam, l_Bots)
		for l_Index0 = 1, #l_Bots do
			local l_Bot = l_Bots[l_Index0]
			local s_BotObjective = l_Bot:GetObjective()
			-- Capture the flag: the bot with the flag of the others takes it to the stand of its own one.
			local s_OwnFlag = self:_CarrierObjective(l_Bot)
			if s_OwnFlag ~= nil then
				if s_BotObjective ~= s_OwnFlag then
					l_Bot:SetObjective(s_OwnFlag, BotObjectiveModes.Attack)
				end
				goto continue_with_next_bot
			end
			local s_Forward = s_FlagForward[l_Bot]
			if s_Forward ~= nil then
				if s_BotObjective ~= s_Forward then
					l_Bot:SetObjective(s_Forward, BotObjectiveModes.Attack)
				end
				goto continue_with_next_bot
			end
			if s_ArmedGuards[l_Bot] ~= nil then
				l_Bot:SetObjective(s_ArmedGuards[l_Bot], BotObjectiveModes.Defend)
				goto continue_with_next_bot
			end
			if s_FallenHolders[l_Bot] ~= nil then
				if s_BotObjective ~= s_FallenHolders[l_Bot] then
					l_Bot:SetObjective(s_FallenHolders[l_Bot], BotObjectiveModes.Attack)
				end
				goto continue_with_next_bot
			end
			if s_ArmedDefenders ~= nil and l_BotTeam == TeamId.Team2 then
				---@type string|nil
				local s_Armed = s_ArmedDefenders[l_Bot]
				-- Close enough: the job to disarm it at once (else only inside the zone of the MCOM, BotZoneMovement).
				if s_Armed ~= nil and (s_ArmedDistances[l_Bot] or math.huge) < Registry.BOT.RUSH_DISARM_JOB_DISTANCE
					and (s_BotObjective or ''):sub(-9) ~= ' interact' then
					local s_Interact = self:_GetSubObjectiveFromObj(s_Armed)
					if s_Interact ~= nil and self:UseSubobjective(l_Bot.m_Id, TeamId.Team2, s_Interact) then
						s_BotObjective = s_Interact
					end
				end
				local s_Current = s_BotObjective ~= nil and s_BotObjective ~= ''
					and (self:_GetObjectiveFromSubObj(s_BotObjective) or s_BotObjective) or nil
				if s_Armed == s_Current then
					s_Armed = nil
				end
				if s_Armed ~= nil then
					l_Bot:SetObjective(s_Armed, BotObjectiveModes.Attack)
					s_BotObjective = s_Armed
				end
			end
			if s_BotObjective == '' or s_BotObjective == nil then -- no active objective of bot
				if l_Bot.m_Player.soldier == nil then
					goto continue_with_next_bot
				end

				-- Spawned for a vehicle (ReserveVehicle): that one, once the bot is on the mesh.
				local s_Reserved = self:GetReservedVehicle(l_Bot)
				if s_Reserved ~= nil then
					local s_Reaches = s_Reserved.active and not s_Reserved.destroyed
						and (l_Bot.m_Zone == nil or l_Bot:CanReach(s_Reserved.name, true))
					if s_Reaches == nil then
						goto continue_with_next_bot -- Not known yet, asked again in the next cycle.
					end
					if not s_Reaches then
						-- Taken by someone else meanwhile, or no way leads there from the spawn (a boat at the shore, the
						-- bot spawned on the ship).
						self.m_VehicleReservations[s_Reserved.name] = nil
					else
						if l_Bot:SetObjectiveIfPossible(s_Reserved.name, BotObjectiveModes.Attack) then
							self.m_VehicleReservations[s_Reserved.name] = nil
							m_Logger:Write(l_Bot.m_Player.name .. " spawned for " .. s_Reserved.name .. " and goes there")
						end
						goto continue_with_next_bot
					end
				end

				-- Find the closest objective for bot. A driver attacks: defending its own capture point it would stand
				-- there (XP5_003: dirt bikes spawned at A, their drivers got A to defend and sat on them for minutes).
				local s_Driving = l_Bot.m_ActiveVehicle ~= nil and l_Bot.m_Player.controlledEntryId == 0
					and s_BotStates:IsInVehicleState(l_Bot.m_ActiveState)
				local s_ClosestDistance = nil
				local s_ClosestObjective = nil
				local s_ClosestObjectiveMode = BotObjectiveModes.Default

				-- loop through all objectives
				for l_Index1 = 1, #self.m_AllObjectives do
					local l_Objective = self.m_AllObjectives[l_Index1]
					if l_Objective.subObjective then
						goto continue_with_next_objective
					end

					if l_Objective.isBase or not l_Objective.active or l_Objective.destroyed then
						goto continue_with_next_objective
					end

					-- Assign vehicle-objectives if possible. Only close ones: with the navigation paths (NavRoutes) a bot gets
					-- to any vehicle, also to one at a spawn far behind the front.
					if Config.UseVehicles and
						l_Objective.isEnterVehiclePath and
						not self.m_OutsideVehicles[l_Objective.name] and
						(l_Objective.team == l_BotTeam or (l_Objective.isVehicleEntity and l_Objective.team == TeamId.TeamNeutral)) and
						l_Objective.assigned[l_BotTeam] < (l_Objective.seats or 1) and
						-- Not back into the vehicle it just got out of (passenger near an objective, stuck vehicle): parked
						-- with a free seat, it would be its objective again at once, in and out in a loop.
						not (l_Bot._LeftVehicle == l_Objective.name and SharedUtils:GetTime() < l_Bot._LeftVehicleUntil) and
						-- Also idle: just spawned, it gets its first objective before it may move.
						(s_BotStates:IsSoldierState(l_Bot.m_ActiveState) or l_Bot.m_ActiveState == s_BotStates.States.Idle) and
						self:_GetDistanceFromObjective(l_Objective.name, l_Bot.m_Player.soldier.worldTransform.trans)
						<= Registry.GAME_DIRECTOR.MAX_VEHICLE_OBJECTIVE_DISTANCE and
						-- A way leads there (last: the route costs most).
						(m_NavZones:GetMesh() == nil or l_Bot:CanReach(l_Objective.name, true)) then
						if l_Bot:SetObjectiveIfPossible(l_Objective.name, BotObjectiveModes.Attack) then
							l_Objective.assigned[l_BotTeam] = l_Objective.assigned[l_BotTeam] + 1
							m_Logger:Write("assigned bot to " .. l_Objective.name)
							goto continue_with_next_bot
						end
					end
					if l_Objective.isEnterVehiclePath then
						goto continue_with_next_objective
					end

					-- defend can also be a valid objective
					if l_Objective.team == l_BotTeam and Config.DefendObjectives then
						if l_Objective.assigned[l_BotTeam] < s_MaxAssignsDefend[l_BotTeam] then
							local s_Distance = self:_GetDistanceFromObjective(l_Objective.name, l_Bot.m_Player.soldier.worldTransform.trans:Clone())
							if s_Driving then
								s_Distance = s_Distance + DRIVER_DEFEND_PENALTY
							end

							if (s_ClosestDistance == nil or s_ClosestDistance > s_Distance) and self:_CanReach(l_Bot, l_Objective.name) then
								s_ClosestDistance = s_Distance
								s_ClosestObjective = l_Objective.name
								s_ClosestObjectiveMode = BotObjectiveModes.Defend
							end
						end
					elseif l_Objective.team ~= l_BotTeam then -- objective of enemy-team
						if l_Objective.assigned[l_BotTeam] < s_MaxAssignsAttack[l_BotTeam] then
							local s_Distance = self:_GetDistanceFromObjective(l_Objective.name, l_Bot.m_Player.soldier.worldTransform.trans:Clone())

							if (s_ClosestDistance == nil or s_ClosestDistance > s_Distance) and self:_CanReach(l_Bot, l_Objective.name) then
								s_ClosestDistance = s_Distance
								s_ClosestObjective = l_Objective.name
								s_ClosestObjectiveMode = BotObjectiveModes.Attack
							end
						end
					end

					::continue_with_next_objective::
				end

				if s_ClosestObjective ~= nil then
					local s_Objective = self:_GetObjectiveObject(s_ClosestObjective)
					l_Bot:SetObjective(s_ClosestObjective, s_ClosestObjectiveMode)
					m_Logger:Write("Team " ..
						tostring(l_BotTeam) .. " with " .. l_Bot.m_Player.name .. " gets this objective: " .. s_ClosestObjective)
					---@diagnostic disable-next-line: need-check-nil
					s_Objective.assigned[l_BotTeam] = s_Objective.assigned[l_BotTeam] + 1
				end
			else          -- bot already has an objective
				if not l_Bot.m_Player.soldier then
					l_Bot:SetObjective() -- Reset objective on death.
					goto continue_with_next_bot
				end

				local s_Objective = self:_GetObjectiveObject(l_Bot:GetObjective())
				local s_ObjectiveMode = l_Bot:GetObjectiveMode()

				if s_Objective == nil then
					goto continue_with_next_bot
				end

				if s_Objective.isEnterVehiclePath then
					if not s_Objective.active or s_Objective.destroyed or s_BotStates:IsInVehicleState(l_Bot.m_ActiveState) then
						l_Bot:SetObjective()
					end

					goto continue_with_next_bot
				end


				local s_ParentObjective = self:_GetObjectiveFromSubObj(s_Objective.name)
				s_Objective.assigned[l_BotTeam] = s_Objective.assigned[l_BotTeam] + 1

				if s_ParentObjective ~= nil then
					local s_TempObjective = self:_GetObjectiveObject(s_ParentObjective)
					if s_TempObjective then
						if s_TempObjective.active and not s_TempObjective.destroyed then
							s_TempObjective.assigned[l_BotTeam] = s_TempObjective.assigned[l_BotTeam] + 1

							-- Check for leave of subObjective.
							if not self:_UseSubobjective(l_BotTeam, s_Objective.name) then
								l_Bot:SetObjective(s_ParentObjective)
							end
						end
					end
				end

				-- remove bots, if too many defenders
				if s_ObjectiveMode == BotObjectiveModes.Defend then
					if s_Objective.team == l_BotTeam then
						if s_Objective.assigned[l_BotTeam] > s_MaxAssignsDefend[l_BotTeam] then
							s_Objective.assigned[l_BotTeam] = s_Objective.assigned[l_BotTeam] - 1
							l_Bot:SetObjective()
						end
					else
						s_Objective.assigned[l_BotTeam] = s_Objective.assigned[l_BotTeam] - 1
						l_Bot:SetObjective()
					end
				end

				if s_ObjectiveMode ~= BotObjectiveModes.Defend then
					if s_Objective.team ~= l_BotTeam then
						-- Not from an armed MCOM of the defenders (_ArmedDefenders sends them there): back and forth.
						if s_Objective.assigned[l_BotTeam] > s_MaxAssignsAttack[l_BotTeam]
							and not (l_BotTeam == TeamId.Team2 and s_Objective.isAttacked and Globals.IsRush) then
							s_Objective.assigned[l_BotTeam] = s_Objective.assigned[l_BotTeam] - 1
							l_Bot:SetObjective()
						end
					else
						s_Objective.assigned[l_BotTeam] = s_Objective.assigned[l_BotTeam] - 1
						l_Bot:SetObjective()
					end
				end

				-- remove from invalid objectives
				if (s_Objective.isBase or not s_Objective.active or s_Objective.destroyed) and l_Bot:GetObjective() ~= '' then
					s_Objective.assigned[l_BotTeam] = s_Objective.assigned[l_BotTeam] - 1
					l_Bot:SetObjective()
				end
				-- remove from enter vehicle, when enter is done
				if s_Objective.team == l_BotTeam and s_Objective.isEnterVehiclePath and s_BotStates:IsInVehicleState(l_Bot.m_ActiveState) then
					l_Bot:SetObjective()
				end
			end

			::continue_with_next_bot::
		end
	end
end

-- =============================================
-- Capture the flag.
-- =============================================

-- The game picks a flag up for a soldier of the other team that comes within about 2 m of it (no interaction), and
-- scores when that soldier touches the stand of its own flag while that one is at home. A flag on the ground goes back
-- to its stand by itself. The map-markers of a flag (ServerMapMarkerEntity, two per flag) are at the top of the pole
-- while it is at home (2.45 m above the stand). They only move when something happens: to where the soldier was that
-- picked it up, to where it was dropped, back to the pole. They don't follow the carrier: the mod does that.
local FLAG_POLL = 0.25          -- Seconds between two looks at the markers.
local FLAG_FIND_INTERVAL = 5.0  -- Seconds between two searches for the markers, while a flag has none.
local FLAG_MARKER_RANGE = 3.0   -- A marker this close to a stand (horizontally) is the one of its flag.
local FLAG_HOME_RANGE = 0.5     -- At home: the marker this close to the stand (horizontally) ...
local FLAG_HOME_HEIGHT = 1.5    -- ... and at least this high above it.
local FLAG_MOVED = 0.05         -- The marker moved this far: something happened.
local FLAG_CARRIER_RANGE = 3.0  -- The soldier of the other team this close to the marker when it moved carries the flag.
local FLAG_STAND_RANGE = 1.5    -- A carrier this close to its own stand (own flag at home) scores ...
local FLAG_SCORE_TIME = 3.0     -- ... within this time, else it doesn't carry the flag (taken for the carrier wrongly).
local FLAG_ESCORT_SHARE = 0.25  -- Both flags are away: this share of the team stays with its carrier (_FlagAssigns).
local FLAG_GUARD_SHARE = 0.25   -- This share of the team guards its own flag while it lies on the ground (_FlagAssigns).
local FLAG_ESCORT_END = 40.0    -- The carrier this close to its own stand needs nobody with it any more (_FlagForward).
local FLAG_STANDOFF_RANGE = 25.0 -- Both carriers this close to their stands, nobody can score: after this many seconds
local FLAG_STANDOFF_TIME = 45.0  -- their mates leave them alone and all go for their own flag.
local FLAG_REVIVE_RANGE = 5.0   -- A carrier that is alive again this close to where it was shot was revived.

---@class CtfFlag
---@field Team TeamId|integer whose flag it is
---@field Name string its objective: "flag us", "flag ru"
---@field StandName string its stand, "stand us", "stand ru": the objective of the bot that carries the other flag, and of
---the others while their carrier takes this one home (_FlagForward)
---@field Base string the zone of its stand: "base us", "base ru"
---@field Stand Vec3
---@field Position Vec3 where it is now (the stand, the carrier, where it lies)
---@field State string 'home'|'carried'|'dropped'
---@field CarrierId integer|nil the player that carries it
---@field FallenId integer|nil the carrier that was shot, as long as the marker didn't move: revived it still has the flag
---@field Markers Entity[]
---@field Marker Vec3|nil where its marker was at the last look
---@field AtStandSince number|nil since when its carrier is at its own stand

---The flags of capture the flag, on a level with a mesh: one per HQ of the engine (the stand).
function GameDirector:_InitFlags()
	self.m_Flags = {}
	if not Globals.IsCtf or m_NavZones:GetMesh() == nil then
		return
	end
	local s_Iterator = EntityManager:GetIterator('ServerCapturePointEntity')
	local s_Entity = s_Iterator:Next()
	while s_Entity ~= nil do
		local s_CapturePoint = CapturePointEntity(s_Entity)
		local s_Team = s_CapturePoint.team
		if m_Utilities:IsHq(s_CapturePoint) and (s_Team == TeamId.Team1 or s_Team == TeamId.Team2)
			and self.m_Flags[s_Team] == nil then
			local s_Us = s_Team == TeamId.Team1
			self.m_Flags[s_Team] = {
				Team = s_Team,
				Name = s_Us and 'flag us' or 'flag ru',
				StandName = s_Us and 'stand us' or 'stand ru',
				Base = s_Us and 'base us' or 'base ru',
				Stand = s_CapturePoint.transform.trans:Clone(),
				Position = s_CapturePoint.transform.trans:Clone(),
				State = 'home',
				CarrierId = nil,
				Markers = {},
				Marker = nil,
			}
		end
		s_Entity = s_Iterator:Next()
	end
	if self.m_Flags[TeamId.Team1] == nil or self.m_Flags[TeamId.Team2] == nil then
		self.m_Flags = {}
		return
	end
	self:_FindFlagMarkers()
end

---@param p_Entity Entity
---@return Vec3|nil
local function _MarkerPosition(p_Entity)
	local s_Ok, s_Position = pcall(function() return SpatialEntity(p_Entity).transform.trans end)
	return s_Ok and s_Position or nil
end

---The markers of the flags: the ones at a stand belong to its flag. During a round (the waypoints loaded again) a flag
---can be away: the markers at no stand are the ones of the only flag without any.
function GameDirector:_FindFlagMarkers()
	self.m_FlagFindTime = m_Utilities:GetTime()
	for _, l_Flag in pairs(self.m_Flags) do
		l_Flag.Markers = {}
	end
	local s_Away = {}
	local s_Iterator = EntityManager:GetIterator('ServerMapMarkerEntity')
	local s_Entity = s_Iterator:Next()
	while s_Entity ~= nil do
		local s_Position = _MarkerPosition(s_Entity)
		if s_Position ~= nil then
			local s_Owner = nil
			for _, l_Flag in pairs(self.m_Flags) do
				local s_DeltaX = s_Position.x - l_Flag.Stand.x
				local s_DeltaZ = s_Position.z - l_Flag.Stand.z
				if s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ < FLAG_MARKER_RANGE * FLAG_MARKER_RANGE then
					s_Owner = l_Flag
				end
			end
			if s_Owner ~= nil then
				s_Owner.Markers[#s_Owner.Markers + 1] = s_Entity
			else
				s_Away[#s_Away + 1] = s_Entity
			end
		end
		s_Entity = s_Iterator:Next()
	end
	local s_Without = {}
	for _, l_Flag in pairs(self.m_Flags) do
		if #l_Flag.Markers == 0 then
			s_Without[#s_Without + 1] = l_Flag
		end
	end
	if #s_Without == 1 then
		s_Without[1].Markers = s_Away
	end
end

---The flag of the objective ("flag us", "flag ru": the flag where it is; "stand us", "stand ru": its stand), nil for
---other objectives and outside of capture the flag.
---@param p_Objective string|nil
---@return CtfFlag|nil
---@return boolean|nil whether the objective is its stand
function GameDirector:GetFlag(p_Objective)
	for _, l_Flag in pairs(self.m_Flags) do
		if l_Flag.Name == p_Objective then
			return l_Flag, false
		elseif l_Flag.StandName == p_Objective then
			return l_Flag, true
		end
	end
	return nil
end

---Where the bots go for a flag the mesh doesn't lead to (carried or dropped between the bases, the mesh only covers
---the bases and spawns): the base its carrier takes it to, else its own base (it comes back there).
---@param p_Objective string|nil
---@return string|nil the zone
function GameDirector:GetFlagBase(p_Objective)
	local s_Flag, s_Stand = self:GetFlag(p_Objective)
	if s_Flag == nil then
		return nil
	end
	if s_Flag.State == 'carried' and not s_Stand then
		local s_Other = self.m_Flags[s_Flag.Team == TeamId.Team1 and TeamId.Team2 or TeamId.Team1]
		return s_Other ~= nil and s_Other.Base or s_Flag.Base
	end
	return s_Flag.Base
end

---The objective of the bot that carries the flag of the other team: the stand of its own flag. There it scores, once
---its own flag is at home (the others of its team get it back meanwhile; two carriers that went for each other's flag
---stood next to each other).
---@param p_Bot Bot
---@return string|nil
function GameDirector:_CarrierObjective(p_Bot)
	if p_Bot.m_Player == nil then
		return nil
	end
	for _, l_Flag in pairs(self.m_Flags) do
		if l_Flag.State == 'carried' and l_Flag.CarrierId == p_Bot.m_Player.id then
			local s_Own = self.m_Flags[p_Bot.m_Player.teamId]
			return s_Own ~= nil and s_Own.StandName or nil
		end
	end
	return nil
end

---How many bots of the team go for the flag of the others and how many for their own, while a flag is away. A bot of the
---team has the flag of the others: a few go with it, the others get their own flag back, else the carrier can't score
---(both teams stood around the carriers at their stands until the end of the round).
---Both carriers wait at their stands (XP5_004: for six minutes, five mates around each): nobody stays with them.
---Its own flag lies on the ground: it is back after 80 s, touching it does nothing. A few guard it, 15 stood around it.
---@param p_Team TeamId|integer
---@param p_Bots integer bots of the team
---@return integer|nil escort nil: as usual
---@return integer|nil hunters
function GameDirector:_FlagAssigns(p_Team, p_Bots)
	local s_Own = self.m_Flags[p_Team]
	local s_Other = self.m_Flags[p_Team == TeamId.Team1 and TeamId.Team2 or TeamId.Team1]
	if s_Own ~= nil and s_Own.State == 'dropped' then
		local s_Guards = math.max(1, math.floor(p_Bots * FLAG_GUARD_SHARE))
		return math.max(1, p_Bots - s_Guards), s_Guards
	end
	if s_Own == nil or s_Other == nil or s_Own.State == 'home' or s_Other.State ~= 'carried' then
		return nil, nil
	end
	if self.m_FlagStandoff ~= nil and m_Utilities:GetTime() - self.m_FlagStandoff > FLAG_STANDOFF_TIME then
		return 0, p_Bots
	end
	local s_Escort = math.max(1, math.floor(p_Bots * FLAG_ESCORT_SHARE))
	return s_Escort, math.max(1, p_Bots - s_Escort)
end

---A bot of the team carries the flag of the others, its own flag is at home or on its way back there (it lies on the
---ground): a few go with it until it is close to its stand, the others on to the other base, the flag is back there once it scores. Before, all of them went after it and
---stood around the stand: the carrier didn't get onto it for minutes and nobody attacked (XP5_002).
---@param p_Team TeamId|integer
---@param p_Bots Bot[]
---@return table<Bot, string> bot -> its objective: the stand of the others, or their flag again once it isn't carried
function GameDirector:_FlagForward(p_Team, p_Bots)
	local s_Result = {}
	local s_Own = self.m_Flags[p_Team]
	local s_Other = self.m_Flags[p_Team == TeamId.Team1 and TeamId.Team2 or TeamId.Team1]
	if s_Own == nil or s_Other == nil then
		return s_Result
	end
	if s_Own.State == 'carried' or s_Other.State ~= 'carried' then
		for l_Index = 1, #p_Bots do
			if p_Bots[l_Index]:GetObjective() == s_Other.StandName then
				s_Result[p_Bots[l_Index]] = s_Other.Name
			end
		end
		return s_Result
	end

	local s_Followers = {}
	local s_Distances = {}
	for l_Index = 1, #p_Bots do
		local l_Bot = p_Bots[l_Index]
		local s_Objective = l_Bot:GetObjective()
		if (s_Objective == s_Other.Name or s_Objective == s_Other.StandName) and l_Bot.m_Player.soldier ~= nil
			and l_Bot.m_Player.id ~= s_Other.CarrierId then
			s_Followers[#s_Followers + 1] = l_Bot
			-- The ones that go with it already stay with it.
			s_Distances[l_Bot] = l_Bot.m_Player.soldier.worldTransform.trans:Distance(s_Other.Position)
				+ (s_Objective == s_Other.StandName and 1000.0 or 0.0)
		end
	end
	table.sort(s_Followers, function(p_A, p_B)
		if s_Distances[p_A] ~= s_Distances[p_B] then
			return s_Distances[p_A] < s_Distances[p_B]
		end
		return p_A.m_Id < p_B.m_Id
	end)
	local s_Escort = s_Other.Position:Distance(s_Own.Stand) > FLAG_ESCORT_END
		and math.max(1, math.floor(#p_Bots * FLAG_ESCORT_SHARE)) or 0
	for l_Index = 1, #s_Followers do
		s_Result[s_Followers[l_Index]] = l_Index <= s_Escort and s_Other.Name or s_Other.StandName
	end
	return s_Result
end

---The soldier of the other team closest to where the marker of the flag went: it picked the flag up.
---@param p_Flag CtfFlag
---@param p_Position Vec3
---@return Player|nil
function GameDirector:_FlagCarrierAt(p_Flag, p_Position)
	local s_Closest = nil
	local s_ClosestDistance = FLAG_CARRIER_RANGE
	local s_Players = PlayerManager:GetPlayers()
	for l_Index = 1, #s_Players do
		local l_Player = s_Players[l_Index]
		if l_Player.teamId ~= p_Flag.Team and l_Player.soldier ~= nil and l_Player.soldier.isAlive then
			local s_Distance = l_Player.soldier.worldTransform.trans:Distance(p_Position)
			if s_Distance < s_ClosestDistance then
				s_Closest = l_Player
				s_ClosestDistance = s_Distance
			end
		end
	end
	return s_Closest
end

---@param p_Flag CtfFlag
---@param p_State string
---@param p_CarrierId integer|nil
function GameDirector:_SetFlagState(p_Flag, p_State, p_CarrierId)
	if p_Flag.State == p_State and p_Flag.CarrierId == p_CarrierId then
		return
	end
	p_Flag.State = p_State
	p_Flag.CarrierId = p_CarrierId
	p_Flag.AtStandSince = nil
	m_Logger:Write(p_Flag.Name .. ': ' .. p_State .. (p_CarrierId ~= nil and (' by player ' .. p_CarrierId) or ''))
	if m_DebugBridge.m_Enabled then
		m_DebugBridge:Event('flag', {
			flag = p_Flag.Name,
			state = p_State,
			carrier = p_CarrierId,
			pos = DebugBridge.Vec(p_Flag.Position),
		})
	end
end

---Since when both carriers are at their stands with the flag of the others (m_FlagStandoff), nil if not.
---@param p_Now number
function GameDirector:_UpdateFlagStandoff(p_Now)
	for _, l_Team in pairs({ TeamId.Team1, TeamId.Team2 }) do
		local s_Own = self.m_Flags[l_Team]
		local s_Other = self.m_Flags[l_Team == TeamId.Team1 and TeamId.Team2 or TeamId.Team1]
		if s_Own == nil or s_Other == nil or s_Other.State ~= 'carried'
			or s_Other.Position:Distance(s_Own.Stand) > FLAG_STANDOFF_RANGE then
			self.m_FlagStandoff = nil
			return
		end
	end
	self.m_FlagStandoff = self.m_FlagStandoff or p_Now
end

---Where the flags are and who carries them, from their markers (they move when a flag is picked up, dropped or back).
---@param p_DeltaTime number
function GameDirector:_UpdateFlags(p_DeltaTime)
	self.m_FlagTimer = self.m_FlagTimer + p_DeltaTime
	if self.m_FlagTimer < FLAG_POLL then
		return
	end
	self.m_FlagTimer = 0.0
	local s_Now = m_Utilities:GetTime()
	self:_UpdateFlagStandoff(s_Now)

	for _, l_Flag in pairs(self.m_Flags) do
		local s_Position = nil
		for l_Index = 1, #l_Flag.Markers do
			s_Position = _MarkerPosition(l_Flag.Markers[l_Index])
			if s_Position ~= nil then
				break
			end
		end
		if s_Position == nil then
			-- The entities of the round before: the ones of this round.
			if s_Now - self.m_FlagFindTime > FLAG_FIND_INTERVAL then
				self:_FindFlagMarkers()
			end
			goto continue_with_next_flag
		end

		do
			local s_DeltaX = s_Position.x - l_Flag.Stand.x
			local s_DeltaZ = s_Position.z - l_Flag.Stand.z
			local s_Home = s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ < FLAG_HOME_RANGE * FLAG_HOME_RANGE
				and s_Position.y - l_Flag.Stand.y > FLAG_HOME_HEIGHT
			if s_Home then
				l_Flag.Position = l_Flag.Stand:Clone()
				l_Flag.FallenId = nil
				self:_SetFlagState(l_Flag, 'home', nil)
			elseif l_Flag.Marker == nil or l_Flag.State == 'home' or s_Position:Distance(l_Flag.Marker) > FLAG_MOVED then
				local s_Carrier = self:_FlagCarrierAt(l_Flag, s_Position)
				l_Flag.Position = s_Position:Clone()
				l_Flag.FallenId = nil
				if s_Carrier ~= nil then
					self:_SetFlagState(l_Flag, 'carried', s_Carrier.id)
				else
					self:_SetFlagState(l_Flag, 'dropped', nil)
				end
			end
			l_Flag.Marker = s_Position:Clone()
		end

		-- The game leaves the flag with a carrier that is down until it is dead for good (its team stood on a flag that
		-- wasn't there, the revived carrier with it).
		if l_Flag.State == 'dropped' and l_Flag.FallenId ~= nil then
			local s_Fallen = PlayerManager:GetPlayerById(l_Flag.FallenId)
			if s_Fallen ~= nil and s_Fallen.soldier ~= nil and s_Fallen.soldier.isAlive then
				local s_FallenId = l_Flag.FallenId
				l_Flag.FallenId = nil
				if s_Fallen.soldier.worldTransform.trans:Distance(l_Flag.Position) < FLAG_REVIVE_RANGE then
					self:_SetFlagState(l_Flag, 'carried', s_FallenId)
				end
			end
		end

		if l_Flag.State == 'carried' then
			local s_Carrier = PlayerManager:GetPlayerById(l_Flag.CarrierId)
			if s_Carrier == nil or s_Carrier.soldier == nil or not s_Carrier.soldier.isAlive or s_Carrier.teamId == l_Flag.Team then
				-- It lies where the carrier died (the marker goes there), or the carrier still has it (FallenId).
				l_Flag.FallenId = l_Flag.CarrierId
				self:_SetFlagState(l_Flag, 'dropped', nil)
			else
				l_Flag.Position = s_Carrier.soldier.worldTransform.trans:Clone()
				-- At its own stand with its own flag at home, and no score: it doesn't carry the flag.
				local s_Own = self.m_Flags[s_Carrier.teamId]
				if s_Own ~= nil and s_Own.State == 'home' and l_Flag.Position:Distance(s_Own.Stand) < FLAG_STAND_RANGE then
					l_Flag.AtStandSince = l_Flag.AtStandSince or s_Now
					if s_Now - l_Flag.AtStandSince > FLAG_SCORE_TIME then
						l_Flag.Position = l_Flag.Marker:Clone()
						self:_SetFlagState(l_Flag, 'dropped', nil)
					end
				else
					l_Flag.AtStandSince = nil
				end
			end
		end

		::continue_with_next_flag::
	end
end

-- Seconds a vehicle stays reserved for the bot that spawns for it, until the bot is on the mesh and takes it.
local VEHICLE_RESERVATION_TIME = 15.0

---The reservations that are not timed out (ReserveVehicle).
---@return table<string, { Bot: integer, Time: number }>
function GameDirector:_GetVehicleReservations()
	local s_Now = m_Utilities:GetTime()
	for l_Name, l_Reservation in pairs(self.m_VehicleReservations) do
		if s_Now - l_Reservation.Time > VEHICLE_RESERVATION_TIME then
			self.m_VehicleReservations[l_Name] = nil
		end
	end
	return self.m_VehicleReservations
end

---Whether the bot gets to the objective. On the mesh only if a route leads there from where it is (a soldier on the ship
---of the attackers only gets to the boats), else it waits there for one it gets to. Also not as long as the ways aren't
---measured (a moment at the start of the round, for bots on an island of the mesh): that took up to 226 ms at once.
---@param p_Bot Bot
---@param p_Objective string
---@return boolean
function GameDirector:_CanReach(p_Bot, p_Objective)
	return p_Bot.m_Zone == nil or m_NavZones:GetMesh() == nil or p_Bot:CanReach(p_Objective, true) == true
end

---@param p_Bot Bot
---@return table|nil the vehicle-objective reserved for the bot
function GameDirector:GetReservedVehicle(p_Bot)
	for l_Name, l_Reservation in pairs(self:_GetVehicleReservations()) do
		if l_Reservation.Bot == p_Bot.m_Player.id then
			return self:_GetObjectiveObject(l_Name)
		end
	end
	return nil
end

---A free vehicle of the team (its objective is active, no bot has it or spawns for it), reserved for the bot: it spawns
---at the spawn of the game next to it (BotSpawner) and gets it as objective once it is on the mesh (OnEngineUpdate).
---@param p_Bot Bot
---@return Vec3|nil the start of the way to the vehicle
function GameDirector:ReserveVehicle(p_Bot)
	if not Config.UseVehicles or p_Bot.m_Player == nil or g_NavRoutes == nil then
		return nil
	end
	local s_TeamId = p_Bot.m_Player.teamId
	local s_Taken = {}
	for l_Name, _ in pairs(self:_GetVehicleReservations()) do
		s_Taken[l_Name] = true
	end
	local s_Bots = g_BotManager:GetBots()
	for l_Index = 1, #s_Bots do
		s_Taken[s_Bots[l_Index]:GetObjective()] = true
	end
	local s_Spawns = self:_TeamSpawnPositions(s_TeamId)

	for l_Index = 1, #self.m_AllObjectives do
		local l_Objective = self.m_AllObjectives[l_Index]
		-- Not the vehicles bots spawn in directly ("spawn vehicle ...").
		-- Not the vehicles in a base either: every bot that spawns gets into those directly (BotSpawner), the one that
		-- spawned for it in the base would find it taken.
		if l_Objective.isEnterVehiclePath and not l_Objective.isSpawnPath
			and (l_Objective.team == s_TeamId or (l_Objective.isVehicleEntity and l_Objective.team == TeamId.TeamNeutral))
			and l_Objective.active and not l_Objective.destroyed and not s_Taken[l_Objective.name]
			and (l_Objective.entity == nil or _IsEntityValid(l_Objective.entity))
			and not (l_Objective.entity ~= nil and self.m_SpawnableVehicles[s_TeamId] ~= nil
				and self:IsEntityInVehicleCollection(self.m_SpawnableVehicles, s_TeamId, l_Objective.entity))
			and g_NavRoutes:Knows(l_Objective.name) then
			local s_Position = self:_GetObjectivePosition(l_Objective.name)
			-- Only next to a spawn of the team: the bot spawns at the one closest to it (a boat the attackers left at the
			-- shore is far from their ship).
			local s_Near = false
			if s_Position ~= nil then
				for l_Spawn = 1, #s_Spawns do
					if s_Spawns[l_Spawn]:Distance(s_Position) <= Registry.GAME_DIRECTOR.MAX_VEHICLE_OBJECTIVE_DISTANCE then
						s_Near = true
						break
					end
				end
			end
			if s_Near and s_Position ~= nil then
				self.m_VehicleReservations[l_Objective.name] = { Bot = p_Bot.m_Player.id, Time = m_Utilities:GetTime() }
				return s_Position
			end
		end
	end
	return nil
end

-- Passengers this far from the vehicle (on the mesh to it) are waited for.
local PASSENGER_WAIT_RANGE = 80.0

-- Seconds a vehicle is kept for the bot that got out to repair it.
local REPAIR_RESERVED = 40.0

-- Below about half of its health a vehicle burns down, by 1 to 2.5 % of its full health per second (recorded: tanks from
-- 50 %, IFVs 55 %, jets and helicopters 30 %), above it repairs itself. Losing no more than this is the fire, not a hit.
local BURN_RATE = 0.035
local BURN_STEP = 0.012 -- ...and this share more, whatever the time (the game takes it in steps).
local BURN_BELOW = 0.6
-- Tanks and IFVs below this share will burn down: the fire starts some seconds after the hit.
local BURNS_BELOW = 0.5

---Remembers the health of a vehicle with bots in it.
---@param p_Entity ControllableEntity
---@param p_Health number
---@return { Full: number, Last: number, Time: number, HitTime: number } the most it had, what it has and had when, and when it was hit
function GameDirector:NoteVehicleHealth(p_Entity, p_Health)
	local s_Id = p_Entity.instanceId
	local s_Known = self.m_VehicleHealth[s_Id]
	local s_Now = SharedUtils:GetTimeNS() / 1000000000 -- GetTime has whole seconds only.
	if s_Known == nil then
		s_Known = { Full = p_Health, Last = p_Health, Time = s_Now, HitTime = 0.0 }
		self.m_VehicleHealth[s_Id] = s_Known
		return s_Known
	end
	if p_Health < s_Known.Last and (p_Health >= s_Known.Full * BURN_BELOW
			or s_Known.Last - p_Health > s_Known.Full * (BURN_RATE * (s_Now - s_Known.Time) + BURN_STEP)) then
		s_Known.HitTime = s_Now
	end
	s_Known.Full = math.max(s_Known.Full, p_Health)
	s_Known.Last = p_Health
	s_Known.Time = s_Now
	return s_Known
end

---Whether a tank or an IFV burns down (see BURN_RATE), or will: lost soon if nobody repairs it.
---@param p_Entity ControllableEntity
---@return boolean
function GameDirector:IsBurning(p_Entity)
	local s_Known = self.m_VehicleHealth[p_Entity.instanceId]
	return s_Known ~= nil and s_Known.Last < s_Known.Full * BURNS_BELOW
end

---The bot got out to repair its vehicle (nil: it is done), no other bot takes its seat.
---@param p_Entity ControllableEntity
---@param p_BotId integer|nil
function GameDirector:SetRepairedBy(p_Entity, p_BotId)
	self.m_RepairedVehicles[p_Entity.instanceId] = p_BotId ~= nil
		and { Bot = p_BotId, Until = SharedUtils:GetTime() + REPAIR_RESERVED } or nil
end

---@param p_Entity ControllableEntity
---@param p_BotId integer
---@return boolean
function GameDirector:IsRepairedByOther(p_Entity, p_BotId)
	local s_Repair = self.m_RepairedVehicles[p_Entity.instanceId]
	return s_Repair ~= nil and s_Repair.Bot ~= p_BotId and s_Repair.Until > SharedUtils:GetTime()
end

-- A real player on foot this close to a vehicle, at least this fast (m/s) and at most this far off the direction to it
-- (cosine) runs for it. The driver waits for them, a bot leaves them an empty vehicle.
local PLAYER_COMING_RANGE = 30.0
local PLAYER_COMING_SPEED = 2.0
local PLAYER_COMING_DIRECTION = 0.8
-- The driver also waits for one this close who stopped already (at the door).
local PLAYER_COMING_CLOSE = 5.0

---Whether a real player of the team runs for the vehicle.
---@param p_Entity ControllableEntity|nil
---@param p_TeamId TeamId|integer
---@param p_OrClose? boolean also one who stands next to it (PLAYER_COMING_CLOSE)
---@return boolean
function GameDirector:PlayerComing(p_Entity, p_TeamId, p_OrClose)
	if p_Entity == nil then
		return false
	end
	local s_Position = p_Entity.transform.trans
	local s_Players = PlayerManager:GetPlayersByTeam(p_TeamId)
	for l_Index = 1, #s_Players do
		local l_Player = s_Players[l_Index]
		if not m_Utilities:isBot(l_Player) and l_Player.soldier ~= nil and l_Player.attachedControllable == nil then
			local s_Delta = s_Position - l_Player.soldier.worldTransform.trans
			local s_Distance = s_Delta.magnitude
			if p_OrClose and s_Distance <= PLAYER_COMING_CLOSE then
				return true
			end
			if s_Distance <= PLAYER_COMING_RANGE then
				local s_Velocity = PhysicsEntity(l_Player.soldier).velocity
				local s_Speed = s_Velocity.magnitude
				if s_Speed >= PLAYER_COMING_SPEED
					and s_Velocity:Dot(s_Delta) >= PLAYER_COMING_DIRECTION * s_Speed * s_Distance then
					return true
				end
			end
		end
	end
	return false
end

---Whether someone of the team is on the way to get into the vehicle: a real player (PlayerComing), or bots on foot with
---its objective "vehicle <id>".
---@param p_Entity ControllableEntity|nil
---@param p_TeamId TeamId|integer
---@return boolean
function GameDirector:PassengersComing(p_Entity, p_TeamId)
	if p_Entity == nil then
		return false
	end
	if self:PlayerComing(p_Entity, p_TeamId, true) then
		return true
	end
	local s_Name = 'vehicle ' .. tostring(p_Entity.instanceId)
	local s_Position = p_Entity.transform.trans
	local s_Bots = g_BotManager:GetBots()
	for l_Index = 1, #s_Bots do
		local l_Bot = s_Bots[l_Index]
		local s_Soldier = l_Bot.m_Player.soldier
		if l_Bot.m_Player.teamId == p_TeamId and l_Bot:GetObjective() == s_Name and s_Soldier ~= nil
			and l_Bot.m_ActiveVehicle == nil and s_Soldier.worldTransform.trans:Distance(s_Position) <= PASSENGER_WAIT_RANGE then
			return true
		end
	end
	return false
end

-- Rush: where a team can spawn is looked up at most this often (seconds). Every bot that spawns asks for it several times,
-- and going through all spawns of the level took 12 to 19 ms: the server stood still when a wave of bots spawned.
local TEAM_SPAWNS_TIME = 1.0

---Where the team can spawn now (ReserveVehicle): in rush the soldier-spawns of the team that are on (the stage), else
---the capture points and HQs the team holds.
---@param p_TeamId TeamId|integer
---@return Vec3[] not to be changed
function GameDirector:_TeamSpawnPositions(p_TeamId)
	if Globals.IsRush then
		local s_Now = SharedUtils:GetTimeNS() / 1000000000
		local s_Known = self.m_TeamSpawns[p_TeamId]
		if s_Known ~= nil and s_Now - s_Known.Time < TEAM_SPAWNS_TIME then
			return s_Known.Positions
		end
		local s_Positions = {}
		local s_Iterator = EntityManager:GetIterator('ServerCharacterSpawnEntity')
		local s_Entity = s_Iterator:Next()
		while s_Entity ~= nil do
			-- Its team doesn't change, and reading it is the slow part.
			local s_Team = self.m_SpawnTeams[s_Entity.instanceId]
			if s_Team == nil then
				s_Team = s_Entity.data:Is('CharacterSpawnReferenceObjectData')
					and CharacterSpawnReferenceObjectData(s_Entity.data).team or false
				self.m_SpawnTeams[s_Entity.instanceId] = s_Team
			end
			if s_Team == p_TeamId and SpawnEntity(s_Entity).enabled then
				s_Positions[#s_Positions + 1] = SpawnEntity(s_Entity).transform.trans:Clone()
			end
			s_Entity = s_Iterator:Next()
		end
		self.m_TeamSpawns[p_TeamId] = { Time = s_Now, Positions = s_Positions }
		return s_Positions
	end
	local s_Result = {}
	for _, l_List in ipairs({ self._AllBases or {}, self._AllCapturePoints or {} }) do
		for l_Index = 1, #l_List do
			local l_CapturePoint = l_List[l_Index]
			local s_Ok, s_Position = pcall(function()
				return l_CapturePoint.team == p_TeamId and l_CapturePoint.isControlled
					and l_CapturePoint.transform.trans:Clone() or nil
			end)
			if s_Ok and s_Position ~= nil then
				s_Result[#s_Result + 1] = s_Position
			end
		end
	end
	return s_Result
end

-- Rush: a spawn this many metres farther from the MCOMs than the most forward spawn of the team is behind (the base of a
-- stage that fell: the game still offers it). The bot is moved to a forward spawn (ForwardSpawn).
local FORWARD_SPAWN_MARGIN = 100.0
-- Among the forward spawns: the ones up to this much farther than the best one.
local FORWARD_SPAWN_CHOICE = 30.0

---Rush: where a bot that spawned at p_Position starts instead, if the game spawned it far behind the front (players
---can choose the base of the first stage as long as it is on, the engine picks it for bots now and then): one of the
---most forward spawns of the team, on the ground. nil if p_Position is fine.
---@param p_TeamId TeamId|integer
---@param p_Position Vec3
---@return Vec3|nil
function GameDirector:ForwardSpawn(p_TeamId, p_Position)
	if not Globals.IsRush then
		return nil
	end
	local s_Targets = self:GetActiveMcomPositions()
	if #s_Targets == 0 then
		return nil
	end
	local function _Distance(p_Pos)
		local s_Best = math.huge
		for l_Index = 1, #s_Targets do
			local s_DeltaX = s_Targets[l_Index].x - p_Pos.x
			local s_DeltaZ = s_Targets[l_Index].z - p_Pos.z
			s_Best = math.min(s_Best, math.sqrt(s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ))
		end
		return s_Best
	end
	local s_Spawns = self:_TeamSpawnPositions(p_TeamId)
	local s_Best = math.huge
	for l_Index = 1, #s_Spawns do
		s_Best = math.min(s_Best, _Distance(s_Spawns[l_Index]))
	end
	if s_Best == math.huge or _Distance(p_Position) <= s_Best + FORWARD_SPAWN_MARGIN then
		return nil
	end
	local s_Choice = {}
	for l_Index = 1, #s_Spawns do
		if _Distance(s_Spawns[l_Index]) <= s_Best + FORWARD_SPAWN_CHOICE then
			s_Choice[#s_Choice + 1] = s_Spawns[l_Index]
		end
	end
	local s_Spawn = s_Choice[MathUtils:GetRandomInt(1, #s_Choice)]
	-- Spawn-entities may float above the ground (40 m on XP5_004): the soldier stands on the ground below.
	local s_Flags = RayCastFlags.DontCheckCharacter | RayCastFlags.DontCheckRagdoll | RayCastFlags.DontCheckWater
	---@cast s_Flags RayCastFlags
	local s_Hit = RaycastManager:CollisionRaycast(s_Spawn + Vec3(0, 1.0, 0), s_Spawn - Vec3(0, 60.0, 0), 1, 0, s_Flags)[1]
	return s_Hit ~= nil and s_Hit.position + Vec3(0, 0.1, 0) or s_Spawn:Clone()
end

---Off the mesh a soldier walks a navigation path to its end, or the way to its objective (a vehicle, an MCOM to arm). If
---it doesn't get closer to where it walks to for a while, it is stuck there (walks a dead end back and forth, can't get
---past something): onto the mesh close by, later it respawns. Not while it fights, waits or does an action.
---@param p_Bot Bot
function GameDirector:_CheckProgressOffMesh(p_Bot)
	local s_Soldier = p_Bot.m_Player.soldier
	if m_NavZones:GetMesh() == nil then
		self:_CheckStandingStill(p_Bot)
		return
	end
	if s_Soldier == nil or p_Bot.m_Zone ~= nil or g_NavRoutes == nil
		or p_Bot.m_Border ~= nil -- Waits at the border of the combat area.
		or g_BotStates:IsInVehicleState(p_Bot.m_ActiveState) or g_BotStates:IsStaticState(p_Bot.m_ActiveState)
		-- A passenger on an outside seat (XP3_Shield: on a jeep, the driver takes another way than its path).
		or g_BotStates:IsOnVehicleState(p_Bot.m_ActiveState)
		or p_Bot._FollowTargetPlayer ~= nil or p_Bot._RemoteWalk ~= nil
		or p_Bot._ActiveAction == BotActionFlags.OtherActionActive then
		p_Bot._KillYourselfTimer = 0.0
		p_Bot._OffMeshTarget = nil
		return
	end

	-- Where it walks to: the next node of the routes on its path (an end, a link, a junction), else its objective. The
	-- time counts per path (or objective): a bot that turns around on it again and again (skipping waypoints it can't
	-- reach) doesn't start anew.
	local s_End, s_Along = g_NavRoutes:Heading(p_Bot._PathIndex, p_Bot._CurrentWayPoint, p_Bot._InvertPathDirection)
	local s_Key = nil
	local s_Target = nil
	-- On a path the way left to its node counts, not the straight distance: around a loop (a vehicle-path round a
	-- block, XP4_Parl path 46) the node is close at first and the bot gets away from it while it walks on.
	local s_Waypoint = s_End ~= nil and m_NodeCollection:Get(p_Bot._CurrentWayPoint, p_Bot._PathIndex) or nil
	if s_End ~= nil then
		s_Key = 'path ' .. p_Bot._PathIndex
		s_Target = s_End.Position
	else
		s_Key = p_Bot:GetObjective()
		s_Target = self:_GetObjectivePosition(s_Key)
	end
	if s_Target == nil then
		p_Bot._KillYourselfTimer = 0.0
		p_Bot._OffMeshTarget = nil
		return
	end
	local s_Here = s_Soldier.worldTransform.trans
	if s_Key ~= p_Bot._OffMeshTarget then
		p_Bot._OffMeshTarget = s_Key
		p_Bot._OffMeshEnd = s_End
		p_Bot._OffMeshBestDistance = math.huge
		-- Anew only if the soldier got somewhere since: skipping the waypoints it can't get to on the spot, onto the
		-- linked path and back, the time went on never (MP_017: in the canal below the quay, the paths 7 m higher).
		if p_Bot._OffMeshMoved == nil or s_Here:Distance(p_Bot._OffMeshMoved) >= Registry.GAME_DIRECTOR.OFF_MESH_MIN_PROGRESS then
			p_Bot._OffMeshMoved = s_Here:Clone()
			p_Bot._KillYourselfTimer = 0.0
		end
	end

	local s_Distance = s_Target:Distance(s_Here)
	if s_Waypoint ~= nil and s_Along ~= nil then
		s_Distance = s_Waypoint.Position:Distance(s_Here) + s_Along
	end
	if s_End ~= p_Bot._OffMeshEnd then
		-- Turned around on the path, or on to the next node: closer to that from now on, the time goes on.
		p_Bot._OffMeshEnd = s_End
		p_Bot._OffMeshBestDistance = s_Distance
	end
	if s_Distance < p_Bot._OffMeshBestDistance - Registry.GAME_DIRECTOR.OFF_MESH_MIN_PROGRESS then
		p_Bot._OffMeshBestDistance = s_Distance
		-- Only if the soldier got somewhere as well: skipping waypoints it can't get to moves its waypoint along the
		-- path, not itself (XP1_003: upstairs at MCOM 2, a path 7 m below, 170 s on the spot).
		if p_Bot._OffMeshMoved == nil or s_Here:Distance(p_Bot._OffMeshMoved) >= Registry.GAME_DIRECTOR.OFF_MESH_MIN_PROGRESS then
			p_Bot._OffMeshMoved = s_Here:Clone()
			p_Bot._KillYourselfTimer = 0.0
			return
		end
	end
	if p_Bot._ShootPlayer ~= nil or p_Bot._WayWaitTimer > 0.0 then
		return
	end
	p_Bot._KillYourselfTimer = p_Bot._KillYourselfTimer + Registry.GAME_DIRECTOR.UPDATE_OBJECTIVES_CYCLE

	-- The stretch of the path it got stuck on costs more for all bots from now on (once per bot and path).
	if p_Bot._KillYourselfTimer > Registry.GAME_DIRECTOR.OFF_MESH_TELEPORT_TIME and s_End ~= nil
		and p_Bot._OffMeshBlocked ~= s_Key and g_NavRoutes:BlockStretch(p_Bot._PathIndex, p_Bot._CurrentWayPoint) then
		p_Bot._OffMeshBlocked = s_Key
		if m_DebugBridge.m_Enabled then
			m_DebugBridge:Event('path_stuck', { bot = p_Bot.m_Player.name, path = p_Bot._PathIndex,
				point = p_Bot._CurrentWayPoint, pos = { s_Here.x, s_Here.y, s_Here.z } })
		end
	end
	if Config.TeleportIfStuck and p_Bot._KillYourselfTimer > Registry.GAME_DIRECTOR.OFF_MESH_TELEPORT_TIME
		and p_Bot:TeleportToMesh(Registry.GAME_DIRECTOR.OFF_MESH_TELEPORT_RANGE) then
		p_Bot._KillYourselfTimer = 0.0
		m_Logger:Write("teleport " .. p_Bot.m_Player.name .. " onto the mesh, it got stuck off the mesh")
	elseif p_Bot._KillYourselfTimer > Registry.GAME_DIRECTOR.OFF_MESH_KILL_TIME then
		p_Bot.m_DontRevive = true
		-- Not the same spawn again (XP1_004 CAL: in the hangar of the carrier, 14 bots one after the other): at a mate.
		p_Bot._RespawnAway = s_Here:Clone()
		p_Bot:KillSoldier('off_mesh')
		p_Bot._KillYourselfTimer = 0.0
		m_Logger:Write("kill " .. p_Bot.m_Player.name .. ", it got stuck off the mesh")
	end
end

---A bot on the mesh without an objective, where no way leads to any objective nor to a vehicle (a beach of MP_018 the
---mesh of the spawn doesn't connect to the rest, all its mates spawned there at the start): after STRANDED_TIME it
---respawns at a squad mate away from there (BotSpawner, _RespawnAway). Only with ways that are measured already, asked
---again in the next cycle: the searches took up to 95 ms at once on a mesh of 11000 points (XP1_004).
---@param p_Bot Bot
function GameDirector:_CheckStranded(p_Bot)
	local s_Soldier = p_Bot.m_Player.soldier
	local s_Objective = p_Bot:GetObjective()
	if s_Soldier == nil or (s_Objective ~= nil and s_Objective ~= '') or p_Bot.m_Zone == nil
		or not g_BotStates:IsSoldierState(p_Bot.m_ActiveState) or p_Bot._ShootPlayer ~= nil then
		p_Bot._StrandedTime = 0.0
		return
	end
	local s_Here = s_Soldier.worldTransform.trans
	if not self:IsStranded(s_Here, p_Bot.m_Player.teamId, p_Bot.m_Zone.Point, true) then
		p_Bot._StrandedTime = 0.0
		return
	end
	-- A vehicle it can get to (a boat at the beach): it gets that one as objective.
	local s_TeamId = p_Bot.m_Player.teamId
	for l_Index = 1, #self.m_AllObjectives do
		local l_Objective = self.m_AllObjectives[l_Index]
		if l_Objective.isVehicleEntity and l_Objective.active
			and (l_Objective.team == s_TeamId or l_Objective.team == TeamId.TeamNeutral) then
			local s_Reaches = p_Bot:CanReach(l_Objective.name, true)
			if s_Reaches then
				p_Bot._StrandedTime = 0.0
			end
			if s_Reaches ~= false then
				return
			end
		end
	end
	p_Bot._StrandedTime = (p_Bot._StrandedTime or 0.0) + Registry.GAME_DIRECTOR.UPDATE_OBJECTIVES_CYCLE
	-- Debug: once per stranded spell, the vehicles of the team close by and why the bot doesn't get to them.
	if m_DebugBridge.m_Enabled and p_Bot._StrandedTime >= 3.0
		and p_Bot._StrandedTime < 3.0 + Registry.GAME_DIRECTOR.UPDATE_OBJECTIVES_CYCLE then
		local s_Vehicles = {}
		for l_Index = 1, #self.m_AllObjectives do
			local l_Objective = self.m_AllObjectives[l_Index]
			if l_Objective.isVehicleEntity and l_Objective.position ~= nil
				and l_Objective.position:Distance(s_Here) <= Registry.GAME_DIRECTOR.MAX_VEHICLE_OBJECTIVE_DISTANCE then
				s_Vehicles[#s_Vehicles + 1] = { name = l_Objective.name, active = l_Objective.active, team = l_Objective.team,
					seats = l_Objective.seats, assigned = l_Objective.assigned[s_TeamId],
					reach = p_Bot:CanReach(l_Objective.name, true), known = g_NavRoutes ~= nil and g_NavRoutes:Knows(l_Objective.name),
					pos = DebugBridge.Vec(l_Objective.position) }
			end
		end
		m_DebugBridge:Event('stranded_vehicles', { bot = p_Bot.m_Id, point = p_Bot.m_Zone.Point,
			pos = DebugBridge.Vec(s_Here), vehicles = s_Vehicles })
	end
	if p_Bot._StrandedTime < STRANDED_TIME then
		return
	end
	p_Bot._StrandedTime = 0.0
	-- Only with a mate away from here to spawn at (BotSpawner): else it would spawn right here again.
	local s_Mates = PlayerManager:GetPlayersBySquad(s_TeamId, p_Bot.m_Player.squadId)
	s_Mates[#s_Mates + 1] = self:_TeamMateAway(s_TeamId, function(p_Position)
		return p_Position:Distance(s_Here) > STRANDED_MATE_DISTANCE
	end)
	for l_Index = 1, #s_Mates do
		local l_Mate = s_Mates[l_Index]
		if l_Mate ~= p_Bot.m_Player and l_Mate.soldier ~= nil and l_Mate.isAllowedToSpawnOn
			and l_Mate.soldier.worldTransform.trans:Distance(s_Here) > STRANDED_MATE_DISTANCE then
			m_Logger:Write(p_Bot.m_Player.name .. " is stranded, respawn at a mate")
			if m_DebugBridge.m_Enabled then
				m_DebugBridge:Event('stranded', { bot = p_Bot.m_Player.name, pos = { s_Here.x, s_Here.y, s_Here.z } })
			end
			p_Bot._RespawnAway = s_Here:Clone()
			p_Bot.m_DontRevive = true
			p_Bot:KillSoldier('stranded')
			return
		end
	end
end

---Levels without a mesh (the deathmatch modes): a bot on foot that doesn't get OFF_MESH_MIN_PROGRESS metres away from
---where it was for OFF_MESH_TELEPORT_TIME seconds (not while it fights or waits) is put onto the waypoint it walks to,
---if that is close (TeleportIfStuck); after OFF_MESH_KILL_TIME it respawns. XP4_Parl SDM: a bot 20 m beside its path
---behind a wall skipped back and forth over its waypoints for 198 s: sliding along the wall towards each next one counted
---as progress for the obstacle handling, its stuck-timer never ran out.
---@param p_Bot Bot
function GameDirector:_CheckStandingStill(p_Bot)
	local s_Soldier = p_Bot.m_Player.soldier
	if s_Soldier == nil or g_BotStates:IsInVehicleState(p_Bot.m_ActiveState) or g_BotStates:IsStaticState(p_Bot.m_ActiveState)
		or g_BotStates:IsOnVehicleState(p_Bot.m_ActiveState) or p_Bot._FollowTargetPlayer ~= nil or p_Bot._RemoteWalk ~= nil
		or p_Bot._ActiveAction == BotActionFlags.OtherActionActive then
		p_Bot._KillYourselfTimer = 0.0
		p_Bot._OffMeshMoved = nil
		return
	end
	local s_Here = s_Soldier.worldTransform.trans
	local s_Registry = Registry.GAME_DIRECTOR
	if p_Bot._OffMeshMoved == nil or s_Here:Distance(p_Bot._OffMeshMoved) >= s_Registry.OFF_MESH_MIN_PROGRESS then
		p_Bot._OffMeshMoved = s_Here:Clone()
		p_Bot._KillYourselfTimer = 0.0
		p_Bot._StillTeleported = false
		return
	end
	if p_Bot._ShootPlayer ~= nil or p_Bot._WayWaitTimer > 0.0 then
		return
	end
	p_Bot._KillYourselfTimer = p_Bot._KillYourselfTimer + s_Registry.UPDATE_OBJECTIVES_CYCLE
	if p_Bot._KillYourselfTimer > s_Registry.OFF_MESH_KILL_TIME then
		m_Logger:Write("respawn " .. p_Bot.m_Player.name .. ", it didn't get away from one spot")
		p_Bot._RespawnAway = s_Here:Clone()
		p_Bot.m_DontRevive = true
		p_Bot:KillSoldier('standing_still')
		p_Bot._KillYourselfTimer = 0.0
		p_Bot._OffMeshMoved = nil
		return
	end
	if Config.TeleportIfStuck and p_Bot._KillYourselfTimer > s_Registry.OFF_MESH_TELEPORT_TIME
		and not p_Bot._StillTeleported then
		local s_Waypoint = m_NodeCollection:Get(p_Bot._CurrentWayPoint, p_Bot._PathIndex)
		if s_Waypoint ~= nil and s_Waypoint.Position:Distance(s_Here) <= s_Registry.OFF_MESH_TELEPORT_RANGE then
			-- Once per spot: put there and still not getting along, it respawns.
			p_Bot._StillTeleported = true
			local s_Transform = s_Soldier.worldTransform:Clone()
			s_Transform.trans = s_Waypoint.Position:Clone()
			s_Soldier:SetTransform(s_Transform)
			m_Logger:Write("put " .. p_Bot.m_Player.name .. " onto its waypoint, it didn't get away from one spot")
			if m_DebugBridge.m_Enabled then
				m_DebugBridge:Event('standing_still', { bot = p_Bot.m_Player.name, path = p_Bot._PathIndex,
					point = p_Bot._CurrentWayPoint, pos = { s_Here.x, s_Here.y, s_Here.z } })
			end
		end
	end
end

---The last resort for anything the mesh, the paths and the other checks don't catch (a way that leads out of the
---combat area again and again, a loop, an area the bot can't leave): a bot on foot that doesn't get
---OBJECTIVE_PROGRESS_MIN metres closer to its objective for OBJECTIVE_PROGRESS_TIME seconds respawns. Not close to the
---objective (it holds it, walks around in its zone), not while it fights, waits, sits in a vehicle or does an action.
---@param p_Bot Bot
function GameDirector:_CheckObjectiveProgress(p_Bot)
	local s_Soldier = p_Bot.m_Player.soldier
	local s_Objective = p_Bot:GetObjective()
	local s_Registry = Registry.GAME_DIRECTOR
	if s_Soldier == nil or s_Objective == nil or s_Objective == ''
		or g_BotStates:IsInVehicleState(p_Bot.m_ActiveState) or g_BotStates:IsStaticState(p_Bot.m_ActiveState)
		-- A passenger on an outside seat: _CheckVehicleProgress gets it out.
		or g_BotStates:IsOnVehicleState(p_Bot.m_ActiveState)
		or p_Bot._ActiveAction == BotActionFlags.OtherActionActive or p_Bot._FollowTargetPlayer ~= nil
		or p_Bot._RemoteWalk ~= nil or p_Bot._MeshTour ~= nil then
		p_Bot._ProgressObjective = nil
		return
	end
	-- Capture the flag: a flag that is away moves, and the bots wait for it in a base (GetFlagBase).
	local s_Flag, s_FlagStand = self:GetFlag(s_Objective)
	if s_Flag ~= nil and not s_FlagStand and s_Flag.State ~= 'home' then
		p_Bot._ProgressObjective = nil
		return
	end
	local s_Distance = self:_GetDistanceFromObjective(s_Objective, s_Soldier.worldTransform.trans)
	-- On the way to a vehicle: until it can get in (a boat in the water, MP_018: the bot stood on the shore 20 m away).
	local s_ToVehicle = s_Objective:sub(1, 8) == 'vehicle '
	if s_Distance == math.huge
		or s_Distance < (s_ToVehicle and s_Registry.VEHICLE_OBJECTIVE_NEAR or s_Registry.OBJECTIVE_PROGRESS_NEAR) then
		p_Bot._ProgressObjective = nil
		return
	end
	-- In the zone of its objective (a big capture point: it holds it at the edge).
	local s_Parent = s_Objective:find('interact', 1, true) and self:_GetObjectiveFromSubObj(s_Objective) or nil
	local s_Zone = m_NavZones:GetZone(s_Parent or s_Objective)
	if s_Zone ~= nil and p_Bot.m_Zone ~= nil and s_Zone.InsideSet[p_Bot.m_Zone.Point] then
		p_Bot._ProgressObjective = nil
		return
	end
	if p_Bot._ProgressObjective ~= s_Objective or s_Distance < p_Bot._ProgressBest - s_Registry.OBJECTIVE_PROGRESS_MIN then
		p_Bot._ProgressObjective = s_Objective
		p_Bot._ProgressBest = s_Distance
		p_Bot._ProgressTime = 0.0
		return
	end
	if p_Bot._ShootPlayer ~= nil or p_Bot._WayWaitTimer > 0.0 then
		return
	end
	p_Bot._ProgressTime = p_Bot._ProgressTime + s_Registry.UPDATE_OBJECTIVES_CYCLE
	if p_Bot._ProgressTime < (s_ToVehicle and s_Registry.VEHICLE_OBJECTIVE_TIME or s_Registry.OBJECTIVE_PROGRESS_TIME) then
		return
	end
	p_Bot._ProgressObjective = nil
	if s_ToVehicle then
		-- Not that vehicle for a while: something else to do, no respawn.
		p_Bot._LeftVehicle = s_Objective
		p_Bot._LeftVehicleUntil = SharedUtils:GetTime() + s_Registry.VEHICLE_UNREACHABLE_TIME
		p_Bot:SetObjective('')
		if m_DebugBridge.m_Enabled then
			local s_Here = s_Soldier.worldTransform.trans
			m_DebugBridge:Event('vehicle_unreachable', { bot = p_Bot.m_Player.name, objective = s_Objective,
				pos = { s_Here.x, s_Here.y, s_Here.z } })
		end
		return
	end
	-- The way it was on costs more for all bots (off the mesh: the stretch of its path).
	if p_Bot.m_Zone == nil and g_NavRoutes ~= nil then
		g_NavRoutes:BlockStretch(p_Bot._PathIndex, p_Bot._CurrentWayPoint)
	end
	m_Logger:Write("respawn " .. p_Bot.m_Player.name .. ", no progress towards " .. s_Objective)
	if m_DebugBridge.m_Enabled then
		local s_Here = s_Soldier.worldTransform.trans
		m_DebugBridge:Event('no_progress', { bot = p_Bot.m_Player.name, objective = s_Objective,
			pos = { s_Here.x, s_Here.y, s_Here.z }, zone = p_Bot.m_Zone ~= nil and p_Bot.m_Zone.Zone.Name or nil })
	end
	p_Bot._RespawnAway = s_Soldier.worldTransform.trans:Clone()
	p_Bot.m_DontRevive = true
	p_Bot:KillSoldier('no_progress')
end

-- An aircraft this close (height, horizontally) to a point of the mesh stands on the ground: a helicopter the pilot
-- doesn't get off the ground (MP_013). The mesh is only on the ground, a flying or hovering one is far above it.
local AIRCRAFT_GROUND_HEIGHT = 3.0
local AIRCRAFT_GROUND_RANGE = 6.0

---Whether the vehicle stands on the ground (for aircraft: not flying, not hovering).
---@param p_Vehicle ControllableEntity
---@return boolean
local function _OnTheGround(p_Vehicle)
	local s_Mesh = m_NavZones:GetMesh()
	if s_Mesh == nil then
		return false
	end
	local s_Position = p_Vehicle.transform.trans
	local s_Point = m_NavZones:Closest(s_Mesh, s_Position, nil, AIRCRAFT_GROUND_RANGE)
	return s_Point ~= nil and math.abs(s_Mesh.Points[s_Point].Position.y - s_Position.y) <= AIRCRAFT_GROUND_HEIGHT
end

-- A passenger waits this many times as long as a driver before it gets out of a vehicle that doesn't move.
local VEHICLE_PASSENGER_FACTOR = 1.5
-- Seconds after it was told to get out: still on the seat, it respawns.
local PASSENGER_EXIT_GRACE = 5.0
-- A ground vehicle whose up vector points less upwards than this lies on its side or roof.
local VEHICLE_FLIPPED_UP = 0.4
-- Seconds the bots stay in a flipped vehicle (it may roll back).
local VEHICLE_FLIPPED_TIME = 5.0
-- A driver that doesn't get this many metres closer to its objective in VEHICLE_GOAL_TIME seconds is stuck as well.
local VEHICLE_GOAL_PROGRESS = 10.0
local VEHICLE_GOAL_TIME = 90.0
-- It was this close to its objective (metres): there, not stuck. The crew gets out, the vehicle stays for the next one, who
-- gets in after LEFT_VEHICLE_TIME seconds at the earliest. A buggy that drove up and down at its flag counted as stuck
-- before and was burnt down (XP1_004).
local VEHICLE_ARRIVED = 60.0
local LEFT_VEHICLE_TIME = 60.0
-- The driver of a ground vehicle stands still to shoot: the time in a fight counts this much (a quarter of the vehicles that
-- "got stuck" were tanks in the middle of a fight, their crews got out).
local VEHICLE_FIGHT_FACTOR = 0.25
-- A vehicle that got stuck is no objective for this many seconds, unless it moved this many metres meanwhile.
local STUCK_VEHICLE_TIME = 300.0
local STUCK_VEHICLE_MOVED = 10.0
-- Nobody gets it going again: empty for this many seconds, it is damaged to this share of its health, as the game does it
-- with abandoned ones after a while (with bots around it stood for minutes, one of five had the next driver stuck beside
-- it). Tanks and IFVs burn down from there, whatever still stands as many seconds later is destroyed. Not with a real
-- player this close.
local STUCK_VEHICLE_EMPTY_TIME = 15.0
local STUCK_VEHICLE_BURNS_FROM = 0.25
local STUCK_VEHICLE_PLAYER_RANGE = 60.0

-- Capture the flag, a land vehicle within OBJECTIVE_PROGRESS_NEAR of the flag (_StaysAtFlag). The whole crew got out there at
-- once before: 96 of 100 were shot, half of them within 4 seconds, 21 got to the flag.
local FLAG_OUT_RANGE = 10.0     -- It drives this close to the flag (the mesh ends 5 to 7 m from it), then a soldier gets out ...
local FLAG_OUT_CLOSER = 3.0     -- ... or where it didn't get closer for this many seconds.
local FLAG_CLEAR_TIME = 20.0    -- Not while one of the crew shoots at somebody, for at most this many seconds.
local FLAG_COVER_TIME = 5.0     -- The driver stays and covers them. Nobody on the way to the flag for this long: it goes itself.
local FLAG_COVER_RANGE = 40.0   -- On the way: on foot, this close to the flag.

---Whether a soldier in a land vehicle close to a flag stays in it for now.
---@param p_Bot Bot
---@param p_Flag CtfFlag
---@param p_Position Vec3
---@param p_Driver boolean
---@return boolean
function GameDirector:_StaysAtFlag(p_Bot, p_Flag, p_Position, p_Driver)
	local s_Now = SharedUtils:GetTime()
	local s_Distance = p_Flag.Position:Distance(p_Position)
	local s_State = p_Bot._FlagDrive
	-- Again there after a while: from the start.
	if s_State == nil or s_State.Flag ~= p_Flag.Name or s_Now - s_State.Seen > FLAG_CLEAR_TIME then
		s_State = { Flag = p_Flag.Name, Since = s_Now, Best = s_Distance, Closer = s_Now, Cover = s_Now }
		p_Bot._FlagDrive = s_State
	end
	s_State.Seen = s_Now
	if s_Distance < s_State.Best - 0.5 then
		s_State.Best = s_Distance
		s_State.Closer = s_Now
	end

	local s_Vehicle = p_Bot.m_Player.controlledControllable or p_Bot.m_Player.attachedControllable
	local s_Fights, s_Crew, s_OnTheWay = false, false, false
	local s_Bots = g_BotManager:GetBots(p_Bot.m_Player.teamId)
	for l_Index = 1, #s_Bots do
		local l_Bot = s_Bots[l_Index]
		local s_Soldier = l_Bot.m_Player ~= nil and l_Bot.m_Player.soldier or nil
		if s_Soldier ~= nil then
			local s_Other = l_Bot.m_Player.controlledControllable or l_Bot.m_Player.attachedControllable
			if s_Other ~= nil then
				if s_Vehicle ~= nil and s_Other.instanceId == s_Vehicle.instanceId then
					s_Fights = s_Fights or l_Bot._ShootPlayer ~= nil
					s_Crew = s_Crew or l_Bot ~= p_Bot
				end
			elseif l_Bot:GetObjective() == p_Flag.Name
				and s_Soldier.worldTransform.trans:Distance(p_Flag.Position) < FLAG_COVER_RANGE then
				s_OnTheWay = true
			end
		end
	end
	if s_Fights and s_Now - s_State.Since < FLAG_CLEAR_TIME then
		s_State.Closer = s_Now
		s_State.Cover = s_Now
		return true
	end
	if s_Distance > FLAG_OUT_RANGE and s_Now - s_State.Closer < FLAG_OUT_CLOSER then
		s_State.Cover = s_Now
		return true
	end
	if not p_Driver then
		return false
	end
	if s_Crew or s_OnTheWay then
		s_State.Cover = s_Now
	end
	return s_Now - s_State.Cover < FLAG_COVER_TIME
end

---A soldier in a land vehicle close to its objective: at a flag it gets out once it is time (_StaysAtFlag).
---@param p_Bot Bot
---@param p_Objective string|nil
---@param p_Position Vec3
---@param p_Driver boolean
---@return boolean false if the objective is no flag
function GameDirector:_CheckAtFlag(p_Bot, p_Objective, p_Position, p_Driver)
	local s_Flag, s_Stand = self:GetFlag(p_Objective)
	if s_Flag == nil then
		return false
	end
	-- Somebody carries it: nothing to pick up, the vehicle stays with it or after it.
	if not s_Stand and (s_Flag.State == 'carried' or self:_StaysAtFlag(p_Bot, s_Flag, p_Position, p_Driver)) then
		return true
	end
	p_Bot:ExitVehicle()
	if m_DebugBridge.m_Enabled then
		m_DebugBridge:Event('flag_out', { bot = p_Bot.m_Player.name, driver = p_Driver,
			distance = s_Flag.Position:Distance(p_Position) })
	end
	return true
end

---A ground vehicle whose driver doesn't get VEHICLE_PROGRESS_MIN metres away from where it was for
---VEHICLE_PROGRESS_TIME seconds is stuck (in terrain, on a rock, flipped, against a wall the obstacle handling doesn't
---get past): all bots in it get out and go on foot. Not while the driver waits for passengers, nor close to its
---objective (it holds the capture point).
---@param p_Bot Bot
function GameDirector:_CheckVehicleProgress(p_Bot)
	local s_Vehicle = p_Bot.m_Player.controlledControllable
	local s_Registry = Registry.GAME_DIRECTOR
	-- Told to get out (below) a moment ago and still on it (a seat the exit doesn't free, the state flips back to the
	-- passenger at once): it respawns.
	if p_Bot._PassengerExitTime ~= nil and SharedUtils:GetTime() - p_Bot._PassengerExitTime > PASSENGER_EXIT_GRACE then
		p_Bot._PassengerExitTime = nil
		local s_Soldier = p_Bot.m_Player.soldier
		if s_Soldier ~= nil and p_Bot.m_Player.attachedControllable ~= nil then
			local s_Here = s_Soldier.worldTransform.trans
			m_Logger:Write(p_Bot.m_Player.name .. " still sits there, respawn")
			if m_DebugBridge.m_Enabled then
				m_DebugBridge:Event('passenger_respawn', { bot = p_Bot.m_Player.name, pos = { s_Here.x, s_Here.y, s_Here.z } })
			end
			p_Bot.m_DontRevive = true
			p_Bot:KillSoldier('passenger_stuck')
			return
		end
	end
	-- A passenger (also on a seat outside of a vehicle or on a mounted weapon the mod doesn't know as a vehicle): the
	-- vehicle may have no driver at all (got out, killed; a helicopter parked at the base nobody flies, MP_013), it gets
	-- out a while later than a driver, not while it fights. A flying aircraft moves more than VEHICLE_PROGRESS_MIN.
	local s_Passenger = g_BotStates:IsOnVehicleState(p_Bot.m_ActiveState)
	local s_Driver = not s_Passenger and p_Bot.m_Player.controlledEntryId == 0
		and g_BotStates:IsInVehicleState(p_Bot.m_ActiveState) and p_Bot.m_ActiveVehicle ~= nil
		and (not m_Vehicles:IsAirVehicle(p_Bot.m_ActiveVehicle) or (s_Vehicle ~= nil and _OnTheGround(s_Vehicle)))
		and not m_Vehicles:IsVehicleType(p_Bot.m_ActiveVehicle, VehicleTypes.StationaryAA)
		and not m_Vehicles:IsVehicleType(p_Bot.m_ActiveVehicle, VehicleTypes.Gadgets)
	-- Capture the flag: on the other seats inside (the gunner) as well, they are nobody's business below.
	if not s_Passenger and s_Vehicle ~= nil and p_Bot.m_Player.soldier ~= nil and p_Bot.m_Player.controlledEntryId ~= 0
		and p_Bot.m_ActiveVehicle ~= nil and not m_Vehicles:IsAirVehicle(p_Bot.m_ActiveVehicle)
		and next(self.m_Flags) ~= nil and self:_GetDistanceFromObjective(p_Bot:GetObjective(), s_Vehicle.transform.trans)
		< s_Registry.OBJECTIVE_PROGRESS_NEAR then
		self:_CheckAtFlag(p_Bot, p_Bot:GetObjective(), s_Vehicle.transform.trans, false)
		return
	end
	if p_Bot.m_Player.soldier == nil or not (s_Passenger or (s_Driver and s_Vehicle ~= nil)) or p_Bot._RemoteWalk ~= nil
		or (s_Driver and p_Bot._VehicleWaitTimer > 0.0) or (s_Passenger and p_Bot._ShootPlayer ~= nil) then
		p_Bot._VehicleAnchor = nil
		return
	end
	local s_Position = s_Passenger and p_Bot.m_Player.soldier.worldTransform.trans or s_Vehicle.transform.trans
	-- On its side or roof: nobody gets it back on its wheels, out after VEHICLE_FLIPPED_TIME, also at the objective
	-- (XP5_003: a BMP2 on its side held B with its driver for 20 minutes).
	local s_Body = s_Passenger and p_Bot.m_Player.attachedControllable or s_Vehicle
	local s_Flipped = s_Body ~= nil and s_Body.transform.up.y < VEHICLE_FLIPPED_UP
		and (p_Bot.m_ActiveVehicle == nil or not m_Vehicles:IsAirVehicle(p_Bot.m_ActiveVehicle))
	-- Close to its objective it holds the capture point: while it takes it (not of its team yet), at an own one only
	-- with a weapon (a tank, a jeep with a gun; on a dirt bike it is no use there for minutes, XP5_003). Not in an
	-- aircraft standing on the ground (XP5_003: a Mi28 parked on B with its pilot for 18 minutes): out, on foot.
	local s_Objective = p_Bot:GetObjective()
	if not s_Flipped and s_Objective ~= nil and s_Objective ~= ''
		and (p_Bot.m_ActiveVehicle == nil or not m_Vehicles:IsAirVehicle(p_Bot.m_ActiveVehicle))
		and self:_GetDistanceFromObjective(s_Objective, s_Position) < s_Registry.OBJECTIVE_PROGRESS_NEAR then
		-- Capture the flag: only a soldier on foot picks a flag up or scores at the stand. In the vehicle it stood next
		-- to the flag (XP5_004: drivers within 30 m of the flag, never a flag taken).
		if self:_CheckAtFlag(p_Bot, s_Objective, s_Position, s_Driver and s_Vehicle ~= nil) then
			p_Bot._VehicleAnchor = nil
			p_Bot._VehicleGoal = nil
			return
		end
		local s_Target = self:_GetObjectiveObject(s_Objective)
		if s_Target == nil or s_Target.team ~= p_Bot.m_Player.teamId or p_Bot.m_ActiveVehicle == nil
			or not m_Vehicles:IsVehicleType(p_Bot.m_ActiveVehicle, VehicleTypes.NoArmorVehicle) then
			p_Bot._VehicleAnchor = nil
			-- Drives up and down there: from now on again.
			p_Bot._VehicleGoal = nil
			return
		end
	end
	-- A driver that goes back and forth (between two waypoints 20 m apart, MP_013) moves, but doesn't get closer to its
	-- objective: VEHICLE_GOAL_TIME without VEHICLE_GOAL_PROGRESS metres closer counts as stuck as well. Not while it
	-- fights.
	local s_Wandering = false
	if s_Driver and p_Bot.m_ActiveVehicle ~= nil and not m_Vehicles:IsAirVehicle(p_Bot.m_ActiveVehicle)
		and s_Objective ~= nil and s_Objective ~= '' and p_Bot._ShootPlayer == nil then
		local s_Distance = self:_GetDistanceFromObjective(s_Objective, s_Position)
		if s_Distance ~= math.huge then
			if p_Bot._VehicleGoal ~= s_Objective or s_Distance < p_Bot._VehicleGoalBest - VEHICLE_GOAL_PROGRESS then
				p_Bot._VehicleGoal = s_Objective
				p_Bot._VehicleGoalBest = s_Distance
				p_Bot._VehicleGoalTime = 0.0
			else
				p_Bot._VehicleGoalTime = p_Bot._VehicleGoalTime + s_Registry.UPDATE_OBJECTIVES_CYCLE
				s_Wandering = p_Bot._VehicleGoalTime >= VEHICLE_GOAL_TIME
			end
		end
	elseif not s_Driver or p_Bot._ShootPlayer ~= nil then
		p_Bot._VehicleGoal = nil
	end
	if not s_Wandering then
		if p_Bot._VehicleAnchor == nil or p_Bot._VehicleAnchor:Distance(s_Position) > s_Registry.VEHICLE_PROGRESS_MIN then
			p_Bot._VehicleAnchor = s_Position:Clone()
			p_Bot._VehicleStuckTime = 0.0
			return
		end
		p_Bot._VehicleStuckTime = p_Bot._VehicleStuckTime + s_Registry.UPDATE_OBJECTIVES_CYCLE
			* (not s_Flipped and p_Bot._ShootPlayer ~= nil and VEHICLE_FIGHT_FACTOR or 1.0)
		local s_Limit = s_Registry.VEHICLE_PROGRESS_TIME * (s_Passenger and VEHICLE_PASSENGER_FACTOR or 1.0)
		if p_Bot._VehicleStuckTime < (s_Flipped and VEHICLE_FLIPPED_TIME or s_Limit) then
			return
		end
	end
	local s_Arrived = s_Driver and not s_Flipped and p_Bot._VehicleGoal ~= nil and p_Bot._VehicleGoal == s_Objective
		and p_Bot._VehicleGoalBest <= VEHICLE_ARRIVED
		and (s_Wandering or self:_GetDistanceFromObjective(s_Objective, s_Position) < s_Registry.OBJECTIVE_PROGRESS_NEAR)
	p_Bot._VehicleGoal = nil
	p_Bot._VehicleAnchor = nil
	if s_Passenger then
		-- Only this one: the driver (if any) is checked on its own. Getting out doesn't always work (checked a moment
		-- later, above).
		local s_Here = p_Bot.m_Player.soldier.worldTransform.trans
		p_Bot._PassengerExitTime = SharedUtils:GetTime()
		m_Logger:Write("vehicle of " .. p_Bot.m_Player.name .. " doesn't move, the passenger gets out")
		if m_DebugBridge.m_Enabled then
			m_DebugBridge:Event('passenger_out', { bot = p_Bot.m_Player.name, pos = { s_Here.x, s_Here.y, s_Here.z } })
		end
		p_Bot:ExitVehicle()
		return
	end
	self:VehicleStuck(p_Bot, 'progress', s_Arrived)
end

---The vehicle of the bot (its driver) is stuck: all bots get out, and none gets in again for a while (IsStuckVehicle).
---@param p_Bot Bot
---@param p_Source string what found it (debug-bridge): "progress" (_CheckVehicleProgress), "obstacle" (VehicleMovement)
---@param p_Arrived boolean|nil not stuck, at its objective: the vehicle is left there
function GameDirector:VehicleStuck(p_Bot, p_Source, p_Arrived)
	local s_Vehicle = p_Bot.m_Player.controlledControllable
	if s_Vehicle == nil then
		p_Bot:ExitVehicle()
		return
	end
	local s_Position = s_Vehicle.transform.trans
	-- Called every frame until the driver is out (VehicleMovement): once.
	local s_Known = self.m_StuckVehicles['vehicle ' .. tostring(s_Vehicle.instanceId)]
	if s_Known ~= nil and SharedUtils:GetTime() - s_Known.Time < 3.0 then
		p_Bot:ExitVehicle()
		return
	end
	m_Logger:Write("vehicle of " .. p_Bot.m_Player.name .. (p_Arrived and " is there" or " stuck") .. ", everybody out")
	if m_DebugBridge.m_Enabled then
		m_DebugBridge:Event(p_Arrived and 'vehicle_arrived' or 'vehicle_stuck', { bot = p_Bot.m_Player.name, source = p_Source,
			vehicle = p_Bot.m_ActiveVehicle ~= nil and p_Bot.m_ActiveVehicle.Name or nil,
			pos = { s_Position.x, s_Position.y, s_Position.z } })
	end
	local s_Id = s_Vehicle.instanceId
	-- Not the next bot into it right away (XP5_003: dirt bikes left at A got stuck there with one bot after the other).
	self.m_StuckVehicles['vehicle ' .. tostring(s_Id)] = { Position = s_Position:Clone(), Time = SharedUtils:GetTime(),
		Arrived = p_Arrived == true }
	local s_Bots = g_BotManager:GetBots()
	for l_Index = 1, #s_Bots do
		local l_Bot = s_Bots[l_Index]
		local s_Other = l_Bot.m_Player ~= nil and l_Bot.m_Player.controlledControllable or nil
		if s_Other ~= nil and s_Other.instanceId == s_Id and l_Bot.m_Player.soldier ~= nil then
			l_Bot:ExitVehicle()
		end
	end
end

-- =============================================
-- RUSH Events.
-- =============================================

-- Seconds a jet that left the combat area flies back without looking for targets (OnCombatArea).
local JET_RETURN_TIME = 10.0

---A bot left the combat area (p_Left) or came back into it. Rush: the area of the next stage opens only a while after
---the last one fell, the bots already go there: they turn back and wait at the border (Bot:OnCombatAreaLeft).
---@param p_Player Player
---@param p_Left boolean
function GameDirector:OnCombatArea(p_Player, p_Left)
	if not m_Utilities:isBot(p_Player) then
		return
	end
	local s_Bot = g_BotManager:GetBotById(p_Player.id)
	if s_Bot == nil then
		return
	end
	-- A jet chasing a target or extending after an attack: straight back to its patrol-point, no new target for a
	-- while (the timer of the takeoff). Out there they died (XP5_001 air superiority: 7-9 jets per round).
	if p_Left and s_Bot.m_Player.controlledEntryId == 0
		and m_Vehicles:IsVehicleType(s_Bot.m_ActiveVehicle, VehicleTypes.Plane) then
		s_Bot:AbortAttack()
		s_Bot._JetAbortAttackActive = false
		s_Bot._VehicleTakeoffTimer = JET_RETURN_TIME
		return
	end
	-- A bot of the debug-server that walks or drives a way (BotWalker): it tells where the way left the combat-area, in
	-- all modes (tank superiority: the roads of conquest lead out of it).
	if s_Bot._RemoteWalk ~= nil then
		if p_Left then
			s_Bot.m_Border = { Left = SharedUtils:GetTime(), Returned = nil, Inverted = false }
		end
		return
	end
	-- In a stationary AA outside of the combat-area (a mode on a part of a level, as BFLAG, leaves the bases out): the
	-- game kills its gunner after 10 s, the next bot spawned into it. No bot spawns into it anymore, this one gets out.
	if p_Left and s_Bot.m_ActiveVehicle ~= nil and s_Bot.m_Player.controlledControllable ~= nil
		and m_Vehicles:IsVehicleType(s_Bot.m_ActiveVehicle, VehicleTypes.StationaryAA) then
		self.m_OutsideVehicles['vehicle ' .. s_Bot.m_Player.controlledControllable.instanceId] = true
		s_Bot:ExitVehicle()
		return
	end
	-- On foot on its way to a vehicle, out of the combat-area: that vehicle stands outside (the others parked there
	-- as well: each costs one bot its way).
	if p_Left and s_Bot.m_ActiveVehicle == nil and (s_Bot:GetObjective() or ''):sub(1, 8) == 'vehicle ' then
		self.m_OutsideVehicles[s_Bot:GetObjective()] = true
		s_Bot:SetObjective('')
		return
	end
	if not Globals.IsRush then
		return
	end
	if p_Left then
		s_Bot:OnCombatAreaLeft()
	else
		s_Bot:OnCombatAreaReturned()
	end
end

function GameDirector:OnMcomArmed(p_Player)
	local s_PlayerPos = nil
	if p_Player and p_Player.soldier then
		s_PlayerPos = p_Player.soldier.worldTransform.trans:Clone()
	elseif p_Player and p_Player.corpse then
		s_PlayerPos = p_Player.corpse.worldTransform.trans:Clone()
	end

	if s_PlayerPos then
		local s_Objective = self:_TranslateMcom(s_PlayerPos)
		if not s_Objective then
			return
		end
		m_Logger:Write(s_Objective .. " armed")
		if m_DebugBridge.m_Enabled then
			m_DebugBridge:Event('mcom_armed', { objective = s_Objective, player = p_Player.id })
		end

		self:_UpdateObjective(s_Objective, {
			team = TeamId.Team1,
			isAttacked = true
		})
		self.m_ArmedMcoms[s_Objective] = -self.m_UpdateTimer
		self.m_ArmedBy[s_Objective] = p_Player.id
	end
end

---An MCOM went off (scoring event "crate destroyed" of the player who armed it). The position of the player tells
---nothing (anywhere by now): the MCOM it armed, else the one armed the longest.
---@param p_Player Player|nil
function GameDirector:OnMcomDestroyedBy(p_Player)
	local s_Objective = nil
	local s_Longest = -math.huge
	for l_Objective, l_Timer in pairs(self.m_ArmedMcoms) do
		if p_Player ~= nil and self.m_ArmedBy[l_Objective] == p_Player.id then
			s_Objective = l_Objective
			self.m_ConfirmedMcoms[l_Objective] = true
			break
		end
		if l_Timer > s_Longest then
			s_Objective = l_Objective
			s_Longest = l_Timer
		end
	end
	if s_Objective ~= nil then
		self:OnMcomDestroyed(s_Objective, 'event')
	end
end

---Rush: which defenders go to an armed MCOM (bot -> "mcom N"): per armed MCOM the ARMED_DEFENDERS closest ones on
---foot within RUSH_DEFEND_ARMED_DISTANCE that a way leads there from, each to the closest armed MCOM it is one of them
---for; the others keep their MCOM. All of them went (MP_007: the nine at MCOM 2 left for MCOM 1, 55 m away, and MCOM 2
---was armed two seconds later with nobody there), and one with an armed MCOM as objective kept it while the other one
---was closer.
---@param p_Bots Bot[] the defenders
---@param p_ArmedMcoms string[]
---@return table<Bot, string>
---@return table<Bot, number> their distance to it
function GameDirector:_ArmedDefenders(p_Bots, p_ArmedMcoms)
	local s_Choices = {}
	for l_Index = 1, #p_Bots do
		local l_Bot = p_Bots[l_Index]
		local s_Soldier = l_Bot.m_Player.soldier
		if s_Soldier ~= nil and g_BotStates:IsSoldierState(l_Bot.m_ActiveState) then
			local s_Position = s_Soldier.worldTransform.trans
			for l_Mcom = 1, #p_ArmedMcoms do
				local s_Distance = self:_GetDistanceFromObjective(p_ArmedMcoms[l_Mcom], s_Position)
				if s_Distance < Registry.BOT.RUSH_DEFEND_ARMED_DISTANCE then
					s_Choices[#s_Choices + 1] = { Bot = l_Bot, Mcom = p_ArmedMcoms[l_Mcom], Distance = s_Distance }
				end
			end
		end
	end
	table.sort(s_Choices, function(p_A, p_B) return p_A.Distance < p_B.Distance end)
	local s_Result = {}
	local s_Distances = {}
	local s_Count = {}
	for l_Index = 1, #s_Choices do
		local l_Choice = s_Choices[l_Index]
		if s_Result[l_Choice.Bot] == nil and (s_Count[l_Choice.Mcom] or 0) < ARMED_DEFENDERS
			and self:_CanReach(l_Choice.Bot, l_Choice.Mcom) then
			s_Result[l_Choice.Bot] = l_Choice.Mcom
			s_Distances[l_Choice.Bot] = l_Choice.Distance
			s_Count[l_Choice.Mcom] = (s_Count[l_Choice.Mcom] or 0) + 1
		end
	end
	return s_Result, s_Distances
end

---Rush: the attackers at an armed MCOM guard it until it blows up. An armed MCOM is of their team: they lost it as their
---objective, the ones next to it went off to vehicles, and the defenders disarmed it.
---@param p_Bots Bot[] the attackers
---@param p_ArmedMcoms string[]|nil
---@return table<Bot, string> bot -> the armed MCOM
function GameDirector:_ArmedGuards(p_Bots, p_ArmedMcoms)
	local s_Result = {}
	if p_ArmedMcoms == nil then
		return s_Result
	end
	for l_Index = 1, #p_Bots do
		local l_Bot = p_Bots[l_Index]
		local s_Soldier = l_Bot.m_Player.soldier
		if s_Soldier ~= nil and g_BotStates:IsSoldierState(l_Bot.m_ActiveState) then
			local s_Objective = l_Bot:GetObjective() or ''
			s_Objective = self:_GetObjectiveFromSubObj(s_Objective) or s_Objective
			for l_Mcom = 1, #p_ArmedMcoms do
				local l_Name = p_ArmedMcoms[l_Mcom]
				if (s_Objective == '' or s_Objective == l_Name)
					and self:_GetDistanceFromObjective(l_Name, s_Soldier.worldTransform.trans) < Registry.BOT.RUSH_GUARD_ARMED_DISTANCE
					and self:_CanReach(l_Bot, l_Name) then
					s_Result[l_Bot] = l_Name
					break
				end
			end
		end
	end
	return s_Result
end

---Rush: one MCOM of the stage is destroyed. A part of the defenders holds the ground there, as before. All of them around
---the MCOM that is left (15 within 40 m, one attacker gets that close) held it to the end of the round: it fell within
---half a minute after the first one or not at all.
---@param p_Bots Bot[] the defenders
---@param p_ArmedDefenders table<Bot, string>|nil the ones on the way to an armed MCOM
---@return table<Bot, string> bot -> the destroyed MCOM
function GameDirector:_FallenHolders(p_Bots, p_ArmedDefenders)
	local s_Result = {}
	local s_Fallen = self.m_FallenMcom
	if s_Fallen == nil or not Globals.IsRush then
		return s_Result
	end
	local s_Left = self:_GetObjectiveObject(s_Fallen.Left)
	local s_Object = self:_GetObjectiveObject(s_Fallen.Name)
	if s_Left == nil or not s_Left.active or s_Left.destroyed or s_Object == nil or not s_Object.destroyed then
		self.m_FallenMcom = nil
		return s_Result
	end
	local s_Free = {}
	local s_Distances = {}
	for l_Index = 1, #p_Bots do
		local l_Bot = p_Bots[l_Index]
		local s_Objective = l_Bot:GetObjective() or ''
		if l_Bot.m_Player.soldier ~= nil and g_BotStates:IsSoldierState(l_Bot.m_ActiveState)
			and (p_ArmedDefenders == nil or p_ArmedDefenders[l_Bot] == nil)
			and (s_Objective == '' or s_Objective == s_Fallen.Name or s_Objective == s_Fallen.Left) then
			s_Free[#s_Free + 1] = l_Bot
			-- The ones that hold it already stay there.
			s_Distances[l_Bot] = self:_GetDistanceFromObjective(s_Fallen.Name, l_Bot.m_Player.soldier.worldTransform.trans)
				- (s_Objective == s_Fallen.Name and 1000.0 or 0.0)
		end
	end
	table.sort(s_Free, function(p_A, p_B)
		if s_Distances[p_A] ~= s_Distances[p_B] then
			return s_Distances[p_A] < s_Distances[p_B]
		end
		return p_A.m_Id < p_B.m_Id
	end)
	-- Of the living ones: counted with the dead, after a clash 16 of 17 stood there and nobody at the MCOM that is left
	-- (MP_013 stage 1: it fell with 0 defenders and 20 attackers around it).
	for l_Index = 1, math.floor(#s_Free * Registry.GAME_DIRECTOR.RUSH_FALLEN_MCOM_SHARE) do
		if self:_CanReach(s_Free[l_Index], s_Fallen.Name) then
			s_Result[s_Free[l_Index]] = s_Fallen.Name
		end
	end
	return s_Result
end

---@param p_Objective string|nil "mcom N"
---@return boolean
function GameDirector:IsMcomArmed(p_Objective)
	return p_Objective ~= nil and self.m_ArmedMcoms[p_Objective] ~= nil
end

function GameDirector:OnMcomDisarmed(p_Player)
	local s_PlayerPos = nil
	if p_Player and p_Player.soldier then
		s_PlayerPos = p_Player.soldier.worldTransform.trans:Clone()
	elseif p_Player and p_Player.corpse then
		s_PlayerPos = p_Player.corpse.worldTransform.trans:Clone()
	end

	if s_PlayerPos then
		local s_Objective = self:_TranslateMcom(s_PlayerPos)
		if not s_Objective then
			return
		end
		m_Logger:Write(s_Objective .. " disarmed")
		if m_DebugBridge.m_Enabled then
			m_DebugBridge:Event('mcom_disarmed', { objective = s_Objective, player = p_Player.id })
		end

		self:_UpdateObjective(s_Objective, {
			team = TeamId.TeamNeutral,
			isAttacked = false
		})
		self.m_ArmedMcoms[s_Objective] = nil
		self.m_ArmedBy[s_Objective] = nil
	end
end

function GameDirector:OnLifeCounterBaseDestoyed(p_LifeCounterEntity, p_FinalBase)
	self.m_StageDoneSince = nil
	self:_UpdateValidObjectives()
end

---@param p_Objective string
---@param p_Source string|nil 'event' (the game said so) or 'timer' (armed long enough)
function GameDirector:OnMcomDestroyed(p_Objective, p_Source)
	m_Logger:Write(p_Objective .. " destroyed after " .. tostring(self.m_ArmedMcoms[p_Objective]) .. " s")
	if m_DebugBridge.m_Enabled then
		m_DebugBridge:Event('mcom_destroyed', { objective = p_Objective, source = p_Source,
			armed = self.m_ArmedMcoms[p_Objective] })
	end
	self.m_ArmedMcoms[p_Objective] = nil
	self.m_ArmedBy[p_Objective] = nil

	local s_SubObjective = nil
	local s_TopObjective = nil

	if p_Objective ~= '' then
		self:_UpdateObjective(p_Objective, {
			team = TeamId.TeamNeutral, -- p_Player.teamId,
			isAttacked = false,
			destroyed = true
		})
		s_SubObjective = self:_GetSubObjectiveFromObj(p_Objective)
		s_TopObjective = self:_GetObjectiveFromSubObj(p_Objective)
	end

	if s_TopObjective ~= nil then
		self:_UpdateObjective(s_TopObjective, {
			destroyed = true
		})
	end

	if s_SubObjective ~= nil then
		self:_UpdateObjective(s_SubObjective, {
			destroyed = true
		})
	end

	-- The ones of the stage that are left.
	local s_Left = {}
	for l_Index = 1, #self.m_AllObjectives do
		local l_Objective = self.m_AllObjectives[l_Index]
		if l_Objective.active and not l_Objective.destroyed and l_Objective.name:lower():match('^mcom %d+$') then
			s_Left[#s_Left + 1] = l_Objective.name
		end
	end
	local s_Name = s_TopObjective or p_Objective
	self.m_FallenMcom = #s_Left == 1 and { Name = s_Name, Left = s_Left[1] } or nil
end

---@param p_EntityId integer
function GameDirector:OnRushZoneDisabled(p_EntityId)
	m_Logger:Write("Zone " .. tostring(p_EntityId) .. " disabled")
end

-- =============================================
-- Vehicle Events.
-- =============================================

-- Rush: a vehicle is spawned into directly only this close to a spawn of the team that is on (the stage).
local VEHICLE_STAGE_RANGE = 120.0

function GameDirector:GetSpawnableVehicle(p_TeamId)
	local spawnableVehiclesForTeamID = {}
	if self.m_SpawnableVehicles[p_TeamId] then
		spawnableVehiclesForTeamID = _PruneInvalidEntities(self.m_SpawnableVehicles[p_TeamId])
	end
	-- Rush: the vehicles at the bases of the other stages can't be entered (the bot was killed to spawn again, over and
	-- over): only the ones of the stage.
	if Globals.IsRush and #spawnableVehiclesForTeamID > 0 then
		local s_Spawns = self:_TeamSpawnPositions(p_TeamId)
		local s_Stage = {}
		for l_Index = 1, #spawnableVehiclesForTeamID do
			local l_Vehicle = spawnableVehiclesForTeamID[l_Index]
			local s_Ok, s_Position = pcall(function() return l_Vehicle.transform.trans end)
			if s_Ok and s_Position ~= nil then
				for l_Spawn = 1, #s_Spawns do
					if s_Spawns[l_Spawn]:Distance(s_Position) <= VEHICLE_STAGE_RANGE then
						s_Stage[#s_Stage + 1] = l_Vehicle
						break
					end
				end
			end
		end
		spawnableVehiclesForTeamID = s_Stage
	end
	-- Only the ones a bot can get into (a seat it may take, aircraft only if allowed) and drive somewhere
	-- (HasVehicleWay): spawned for the others it stood next to them (XP1_004: in the hangar of the carrier).
	local s_Usable = {}
	for l_Index = 1, #spawnableVehiclesForTeamID do
		local l_Vehicle = spawnableVehiclesForTeamID[l_Index]
		local s_Data = m_Vehicles:GetVehicleByEntity(l_Vehicle)
		local s_Spawn = self.m_SpawnInVehicle[l_Vehicle.instanceId]
		-- Its spawn on, and still of this team (a capture point the enemy took meanwhile: its vehicles stay in this list).
		if (s_Spawn == nil or (_SpawnOn(s_Spawn) and _SpawnTeam(s_Spawn) == p_TeamId))
			and not self.m_OutsideVehicles['vehicle ' .. l_Vehicle.instanceId]
			and (s_Data == nil or (m_Vehicles:HasFreeBotSeat(l_Vehicle, s_Data) and self:HasVehicleWay(s_Data, l_Vehicle)))
			-- Not the empty one a real player runs for (Bot:_EnterVehicleEntity).
			and (l_Vehicle:GetPlayerInEntry(0) ~= nil or not self:PlayerComing(l_Vehicle, p_TeamId)) then
			s_Usable[#s_Usable + 1] = l_Vehicle
		end
	end
	return s_Usable
end

function GameDirector:GetMobileRespawnVehicles(p_TeamId)
	local s_Vehicles = {}

	_PruneInvalidEntities(self.m_MobileRespawnVehicles[p_TeamId])
	for l_Index = 1, #self.m_MobileRespawnVehicles[p_TeamId] do
		local l_Vehicle = self.m_MobileRespawnVehicles[p_TeamId][l_Index]
		if l_Vehicle ~= nil and #m_Vehicles:FreePassengerSeats(l_Vehicle, m_Vehicles:GetVehicleByEntity(l_Vehicle)) > 0 then
			s_Vehicles[#s_Vehicles + 1] = l_Vehicle
		end
	end

	return s_Vehicles
end

function GameDirector:GetStationaryAas(p_TeamId)
	local s_Usable = {}
	for _, l_Entity in ipairs(_PruneInvalidEntities(self.m_SpawnableStationaryAas[p_TeamId])) do
		if not self.m_OutsideVehicles['vehicle ' .. l_Entity.instanceId] then
			s_Usable[#s_Usable + 1] = l_Entity
		end
	end
	return s_Usable
end

---Team that owns a stationary AA. Uses the team of the vehicle-spawn, as the faction
---does not tell the team (e.g. in Rush the attackers are always Team1, whatever faction they are).
---@param p_Entity ControllableEntity
---@param p_VehicleData table
---@return TeamId|integer
function GameDirector:_GetStationaryAaTeam(p_Entity, p_VehicleData)
	-- Rush: the team of the entity is not reliable there (e.g. final base on Operation Firestorm).
	-- Use the team of the closest base instead (defenders as fallback).
	if Globals.IsRush then
		return self:_VehicleSpawnTeam(p_Entity.transform.trans)
			or self:_GetTeamOfClosestBasePath(p_Entity.transform.trans) or TeamId.Team2
	end

	local s_Team = p_Entity.defaultTeamId

	if s_Team == nil or s_Team == TeamId.TeamNeutral then
		s_Team = p_Entity.teamId
	end

	if s_Team == nil or s_Team == TeamId.TeamNeutral or s_Team > Globals.NrOfTeams then
		s_Team = p_VehicleData.Team -- Fallback: faction of the AA.
	end

	return s_Team
end

---Team of the base (e.g. "base us 2", "base ru 1": its zone, or its path) closest to the position. Used where no capture
---points exist (Rush). Attackers and defenders spawn far apart there.
---@param p_Position Vec3
---@return TeamId|integer|nil
function GameDirector:_GetTeamOfClosestBasePath(p_Position)
	local s_ClosestDistance = nil
	local s_ClosestTeam = nil

	for l_Index = 1, #self.m_AllObjectives do
		local l_Objective = self.m_AllObjectives[l_Index]
		if l_Objective.isBase and l_Objective.team ~= TeamId.TeamNeutral then
			local s_Position = self:_GetObjectivePosition(l_Objective.name)
			local s_Distance = s_Position ~= nil and s_Position:Distance(p_Position) or nil
			if s_Distance ~= nil and (s_ClosestDistance == nil or s_Distance < s_ClosestDistance) then
				s_ClosestDistance = s_Distance
				s_ClosestTeam = l_Objective.team
			end
		end
	end

	return s_ClosestTeam
end

---@param p_ControllableEntity ControllableEntity
---@param p_TeamId TeamId
function GameDirector:ReturnStationaryAaEntity(p_ControllableEntity, p_TeamId)
	p_ControllableEntity = ControllableEntity(p_ControllableEntity)
	-- Always return it to the owning team, not to the team of the last user.
	p_TeamId = self.m_StationaryAaTeams[p_ControllableEntity.instanceId] or p_TeamId
	_PruneInvalidEntities(self.m_SpawnableStationaryAas[p_TeamId])
	for l_Index = 1, #self.m_SpawnableStationaryAas[p_TeamId] do
		local l_Entity = self.m_SpawnableStationaryAas[p_TeamId][l_Index]
		if (l_Entity.uniqueId == p_ControllableEntity.uniqueId) and (l_Entity.instanceId == p_ControllableEntity.instanceId) then
			-- already in list, return
			return
		end
	end
	self:AddEntityToVehicleCollection(self.m_SpawnableStationaryAas, p_TeamId, p_ControllableEntity)
end

function GameDirector:GetGadgetOwner(p_Entity)
	local s_GadgetPosition = p_Entity.transform.trans:Clone()

	local s_MinDistance = nil
	local s_ClosestPlayer = nil
	local s_Players = PlayerManager:GetPlayers()

	for l_Index = 1, #s_Players do
		local l_Player = s_Players[l_Index]
		if l_Player.soldier ~= nil then
			local s_CurrentDistance = s_GadgetPosition:Distance(l_Player.soldier.worldTransform.trans)

			if s_MinDistance == nil or s_MinDistance > s_CurrentDistance then
				s_MinDistance = s_CurrentDistance
				s_ClosestPlayer = l_Player
			end
		end
	end

	return s_ClosestPlayer
end

---VEXT Server Vehicle:SpawnDone Event
---@param p_Entity ControllableEntity|Entity
function GameDirector:OnVehicleSpawnDone(p_Entity)
	p_Entity = ControllableEntity(p_Entity)
	local s_VehicleData = m_Vehicles:GetVehicleByEntity(p_Entity)
	if s_VehicleData == nil then
		return -- No vehicle found.
	end

	if m_Vehicles:IsVehicleType(s_VehicleData, VehicleTypes.Gadgets) then
		local s_Owner = self:GetGadgetOwner(p_Entity)

		if s_Owner ~= nil then
			m_Logger:Write("Gadget spawn: " .. s_VehicleData.Name .. "; Owner: " .. s_Owner.name)

			if s_VehicleData.Name == "[RadioBeacon]" then
				if m_Utilities:isBot(s_Owner) then
					local s_Bot = g_BotManager:GetBotById(s_Owner.id)

					if s_Bot ~= nil then
						s_Bot.m_HasBeacon = true
					end
				end

				local s_Beacon = {}
				local s_Pos = p_Entity.transform.trans:Clone()
				local s_Node = self:FindClosestPath(s_Pos, false, true, nil, 1)

				if s_Node and s_Node.Position:Distance(s_Pos) < 6.0 then
					s_Beacon.Path = s_Node.PathIndex
					s_Beacon.Point = s_Node.PointIndex
					s_Beacon.Entity = p_Entity

					self.m_Beacons[s_Owner.name] = s_Beacon
				end
			end
		end
	end

	if not Config.UseAirVehicles and m_Vehicles:IsAirVehicle(s_VehicleData) then
		return -- Not allowed to use.
	end

	if not Config.UseJets and m_Vehicles:IsVehicleType(s_VehicleData, VehicleTypes.Plane) then
		return
	end

	-- Launchers (TOW, Kornet) are not for the bots: no bot spawns into one or goes there.
	if m_Vehicles:IsVehicleType(s_VehicleData, VehicleTypes.StationaryLauncher) then
		return
	end

	-- if map not completely loaded yet, insert them for later and return
	if not self.m_MapCompletelyLoaded then
		self.m_SpawnedEntitiesToProcess[#self.m_SpawnedEntitiesToProcess + 1] = p_Entity
		return
	end

	-- spawn directly into jets
	if m_Vehicles:IsVehicleType(s_VehicleData, VehicleTypes.Plane) then
		-- The team of the vehicle-spawn of the engine, else of the closest base or capture point.
		local s_SpawnTeam = self:_VehicleSpawnTeam(p_Entity.transform.trans)
		if s_SpawnTeam ~= nil then
			m_Logger:Write("Jet spawned: " .. s_VehicleData.Name .. ", team of its spawn: " .. tostring(s_SpawnTeam))
			self:AddEntityToVehicleCollection(self.m_SpawnableVehicles, s_SpawnTeam, p_Entity)
			return
		end
		-- find closest base or caputre-point --> team of jet
		if self._AllBases then
			local s_ClosestDistance = nil
			local s_ClosestTeam = nil

			-- try bases first
			for l_Index = 1, #self._AllBases do
				local l_BaseCapturePoint = self._AllBases[l_Index]
				if l_BaseCapturePoint.team ~= TeamId.TeamNeutral then
					local s_Distance = l_BaseCapturePoint.transform.trans:Distance(p_Entity.transform.trans)
					if s_ClosestDistance == nil or s_ClosestDistance > s_Distance then
						s_ClosestDistance = s_Distance
						s_ClosestTeam = l_BaseCapturePoint.team
					end
				end
			end

			-- then also consider other capture points
			if self._AllCapturePoints then
				for l_Index = 1, #self._AllCapturePoints do
					local l_CapturePoint = self._AllCapturePoints[l_Index]
					if l_CapturePoint.team ~= TeamId.TeamNeutral then
						local s_Distance = l_CapturePoint.transform.trans:Distance(p_Entity.transform.trans)
						if s_ClosestDistance == nil or s_ClosestDistance > s_Distance then
							s_ClosestDistance = s_Distance
							s_ClosestTeam = l_CapturePoint.team
						end
					end
				end
			end
			-- no capture points (e.g. Rush): use the team of the closest base
			if s_ClosestTeam == nil then
				s_ClosestTeam = self:_GetTeamOfClosestBasePath(p_Entity.transform.trans)
			end

			if s_ClosestTeam then
				m_Logger:Write("Jet spawned: " .. s_VehicleData.Name .. ", team: " .. tostring(s_ClosestTeam))
				self:AddEntityToVehicleCollection(self.m_SpawnableVehicles, s_ClosestTeam, p_Entity)
			end
		end
		return
	end

	-- now check the other vehicles
	local s_Objective = nil
	if m_NavZones:GetMesh() ~= nil then
		-- Levels with a mesh: no paths or labels. The engine tells the team (the vehicle-spawn it stands at); in a base
		-- (an HQ, a spawn area of the game) the bots spawn right into it, elsewhere they walk to it over the mesh (vehicle
		-- objectives, _RefreshVehicleEntities).
		local s_Position = p_Entity.transform.trans
		local s_Team = self:_VehicleSpawnTeam(s_Position)
		self.m_VehicleSpawnTeams[p_Entity.instanceId] = s_Team
		-- New, at its full health (the id may be the one of a destroyed vehicle).
		self.m_VehicleHealth[p_Entity.instanceId] = nil
		self:NoteVehicleHealth(p_Entity, PhysicsEntity(p_Entity).internalHealth)
		if s_Team ~= nil and not m_Vehicles:IsVehicleType(s_VehicleData, VehicleTypes.StationaryAA)
			and not m_Vehicles:IsVehicleType(s_VehicleData, VehicleTypes.MavBot)
			and not m_Vehicles:IsGunship(s_VehicleData) then
			local s_InBase = self:_IsInBase(s_Position, s_Team)
			if not s_InBase then
				local s_Spawn = self:_SpawnInVehicle(s_Position, s_Team)
				self.m_SpawnInVehicle[p_Entity.instanceId] = s_Spawn
				s_InBase = s_Spawn ~= nil
			end
			if m_DebugBridge.m_Enabled then
				m_DebugBridge:Event('vehicle_registered', { vehicle = s_VehicleData.Name, id = p_Entity.instanceId, team = s_Team,
					inBase = s_InBase, spawnIn = self.m_SpawnInVehicle[p_Entity.instanceId] ~= nil,
					pos = { s_Position.x, s_Position.y, s_Position.z } })
			end
			m_Logger:Write("Vehicle spawned: " .. s_VehicleData.Name .. ", team " .. tostring(s_Team) .. ", in base: "
				.. tostring(s_InBase))
			self:AddEntityToVehicleCollection(s_InBase and self.m_SpawnableVehicles or self.m_AvailableVehicles,
				s_Team, p_Entity)
		end
	else
		s_Objective = self:_SetVehicleObjectiveState(p_Entity.transform.trans:Clone(), true)
	end
	if s_Objective ~= nil then
		-- don't make this dependant of the nodes
		if s_Objective.isSpawnPath then
			self:AddEntityToVehicleCollection(self.m_SpawnableVehicles, s_Objective.team, p_Entity)
		else
			self:AddEntityToVehicleCollection(self.m_AvailableVehicles, s_Objective.team, p_Entity)
		end
	elseif m_NavZones:GetMesh() == nil then
		if Config.EnableParadrop and self.m_Gunship ~= nil and m_Vehicles:IsVehicleType(self.m_Gunship.Data, VehicleTypes.UnarmedGunship) then
			if p_Entity.transform.trans.y > self.m_Gunship.Entity.transform.trans.y then
				m_Logger:Write("Add spawnable vehicle at gunship: " .. s_VehicleData.Name)
				self:AddEntityToVehicleCollection(self.m_SpawnableVehicles, self.m_Gunship.Team, p_Entity)
			end
		end
	end

	if m_Vehicles:IsVehicleType(s_VehicleData, VehicleTypes.StationaryAA) then
		local s_AaTeam = self:_GetStationaryAaTeam(p_Entity, s_VehicleData)
		m_Logger:Write("Stationary AA spawned: " .. s_VehicleData.Name .. ", team: " .. tostring(s_AaTeam))
		self.m_StationaryAaTeams[p_Entity.instanceId] = s_AaTeam
		self:AddEntityToVehicleCollection(self.m_SpawnableStationaryAas, s_AaTeam, p_Entity)
	end

	if m_Vehicles:IsGunship(s_VehicleData)
		and self.m_GunshipObjectiveTeam ~= nil
	then
		m_Logger:Write("Spawned gunship, team: " .. self.m_GunshipObjectiveTeam)

		local s_Gunship = {}
		s_Gunship.Entity = p_Entity
		s_Gunship.Team = self.m_GunshipObjectiveTeam
		s_Gunship.Data = s_VehicleData

		self.m_Gunship = s_Gunship
	end
end

---@param p_TeamId TeamId|nil
---@return ControllableEntity|nil
function GameDirector:GetGunship(p_TeamId)
	if self.m_Gunship ~= nil and not _IsEntityValid(self.m_Gunship.Entity) then
		self.m_Gunship = nil
	end
	if self.m_Gunship ~= nil and m_Vehicles:IsVehicleType(self.m_Gunship.Data, VehicleTypes.Gunship) then
		if p_TeamId == nil or p_TeamId == self.m_Gunship.Team then
			return self.m_Gunship.Entity
		end
	end
	return nil
end

---Keep a gunship seat free for a player for some time.
---@param p_EntryId integer
function GameDirector:ReserveGunshipEntry(p_EntryId)
	self.m_GunshipReservedEntry = p_EntryId
	self.m_GunshipReservedUntil = SharedUtils:GetTime() + Registry.COMMON.GUNSHIP_SEAT_RESERVE_TIME
end

---@param p_EntryId integer
---@return boolean
function GameDirector:IsGunshipEntryReserved(p_EntryId)
	if self.m_GunshipReservedEntry == nil then
		return false
	end

	if SharedUtils:GetTime() > self.m_GunshipReservedUntil then
		self.m_GunshipReservedEntry = nil
		return false
	end

	return self.m_GunshipReservedEntry == p_EntryId
end

---Checks if the gunship has a seat left bots are allowed to take.
---@param p_Gunship ControllableEntity
---@return boolean
function GameDirector:GunshipHasFreeBotSeat(p_Gunship)
	for l_EntryId = 1, p_Gunship.entryCount - 1 do
		if p_Gunship:GetPlayerInEntry(l_EntryId) == nil and not self:IsGunshipEntryReserved(l_EntryId) then
			return true
		end
	end

	return false
end

---@param p_Entity ControllableEntity|Entity
---@param p_VehiclePoints any
---@param p_HotTeam any
function GameDirector:OnVehicleUnspawn(p_Entity, p_VehiclePoints, p_HotTeam)
	p_Entity = ControllableEntity(p_Entity)
	local s_VehicleData = m_Vehicles:GetVehicleByEntity(p_Entity)

	if s_VehicleData == nil then
		return
	end

	-- Always drop beacons, also during a round switch. Otherwise a destroyed entity stays referenced.
	if m_Vehicles:IsVehicleType(s_VehicleData, VehicleTypes.Gadgets) then
		m_Logger:Write("Gadget unspawn: " .. s_VehicleData.Name)
		for l_Owner, l_Beacon in pairs(self.m_Beacons) do
			local l_Entity = l_Beacon.Entity
			if not _IsEntityValid(l_Entity)
				or ((l_Entity.uniqueId == p_Entity.uniqueId) and (l_Entity.instanceId == p_Entity.instanceId)) then
				self.m_Beacons[l_Owner] = nil
			end
		end
	end

	-- Added the timer check since this could have been called right while we are switching rounds, causing issues while this tries to access variables
	-- or tables that might be already wipedout
	if self.m_UpdateTimer == -1 then -- updateTimer being -1 means all vars where wipedout due to next round triggered.
		return
	end

	if m_Vehicles:IsGunship(s_VehicleData) then
		m_Logger:Write("Gunship unspawn")
		self.m_Gunship = nil
		self.m_GunshipReservedEntry = nil
	end

	if m_Vehicles:IsVehicleType(s_VehicleData, VehicleTypes.StationaryAA) then
		self.m_StationaryAaTeams[p_Entity.instanceId] = nil
	end

	for l_Team = TeamId.Team1, Globals.NrOfTeams do
		if m_Vehicles:IsVehicleType(s_VehicleData, VehicleTypes.StationaryAA) then
			self:RemoveEntityFromVehicleCollection(self.m_SpawnableStationaryAas, l_Team, p_Entity)
		else
			self:RemoveEntityFromVehicleCollection(self.m_SpawnableVehicles, l_Team, p_Entity)
			self:RemoveEntityFromVehicleCollection(self.m_AvailableVehicles, l_Team, p_Entity)
			self:RemoveEntityFromVehicleCollection(self.m_MobileRespawnVehicles, l_Team, p_Entity)
		end
	end
end

---VEXT Server Vehicle:Exit Event
---@param p_VehicleEntity ControllableEntity|Entity
---@param p_Player Player
function GameDirector:OnVehicleExit(p_VehicleEntity, p_Player)
	if (p_VehicleEntity == nil) or (p_VehicleEntity:Is("ServerSoldierEntity")) then -- or (p_VehicleEntity:Is("SoldierEntityData"))
		return
	end
	p_VehicleEntity = ControllableEntity(p_VehicleEntity)
	local s_VehicleData = m_Vehicles:GetVehicleByEntity(p_VehicleEntity)
	if s_VehicleData ~= nil then
		if m_Vehicles:IsVehicleType(s_VehicleData, VehicleTypes.StationaryAA) then
			self:ReturnStationaryAaEntity(p_VehicleEntity, p_Player.teamId)
		end

		if m_Vehicles:IsMobileRespawnVehicle(s_VehicleData)
			and m_Vehicles:IsEmpty(p_VehicleEntity)
		then
			self:RemoveEntityFromVehicleCollection(self.m_MobileRespawnVehicles, p_Player.teamId, p_VehicleEntity)
		end
	end
end

---VEXT Server Vehicle:Enter Event
---@param p_Entity ControllableEntity|Entity
---@param p_Player Player
function GameDirector:OnVehicleEnter(p_Entity, p_Player)
	p_Entity = ControllableEntity(p_Entity)
	local s_VehicleData = m_Vehicles:GetVehicleByEntity(p_Entity)

	if s_VehicleData ~= nil then
		local l_Team = p_Player.teamId

		if m_Vehicles:IsVehicleType(s_VehicleData, VehicleTypes.StationaryAA) then
			-- Also an enemy can enter it: remove it from the list of every team.
			for l_AaTeam = TeamId.Team1, Globals.NrOfTeams do
				self:RemoveEntityFromVehicleCollection(self.m_SpawnableStationaryAas, l_AaTeam, p_Entity)
			end
		elseif m_Vehicles:IsMobileRespawnVehicle(s_VehicleData) then
			self:RemoveEntityFromVehicleCollection(self.m_SpawnableVehicles, l_Team, p_Entity)
			self:RemoveEntityFromVehicleCollection(self.m_AvailableVehicles, l_Team, p_Entity)

			if not self:IsEntityInVehicleCollection(self.m_MobileRespawnVehicles, l_Team, p_Entity) then
				self:AddEntityToVehicleCollection(self.m_MobileRespawnVehicles, l_Team, p_Entity)
			end
		else
			self:RemoveEntityFromVehicleCollection(self.m_SpawnableVehicles, l_Team, p_Entity)
			self:RemoveEntityFromVehicleCollection(self.m_AvailableVehicles, l_Team, p_Entity)
		end
	end

	if not m_Utilities:isBot(p_Player) then
		p_Entity = ControllableEntity(p_Entity)

		-- The player took the gunship seat: no need to keep it free anymore.
		if self.m_GunshipReservedEntry ~= nil and s_VehicleData ~= nil and m_Vehicles:IsGunship(s_VehicleData) then
			self.m_GunshipReservedEntry = nil
		end

		self:_SetVehicleObjectiveState(p_Entity.transform.trans:Clone(), false)

		if p_Player.controlledEntryId ~= 0 and p_Player.controlledControllable then
			local s_Driver = p_Player.controlledControllable:GetPlayerInEntry(0)
			if s_Driver ~= nil then
				Events:Dispatch("Bot:AbortWait", s_Driver.id)
			end
		end

		self:_SetVehicleObjectiveState(p_Entity.transform.trans:Clone(), false)
	end
end

-- =============================================
-- Functions.
-- =============================================

-- =============================================
-- Public Functions.
-- =============================================

---@param p_LevelName string
---@param p_GameMode string
---@return string|nil
function GameDirector:GetGunshipObjectiveName(p_LevelName, p_GameMode)
	if p_GameMode == "ConquestLarge0" then
		if p_LevelName == "XP3_Desert" then
			return "ID_H_US_G"
		elseif p_LevelName == "XP3_Alborz" then
			return "ID_H_US_E"
		elseif p_LevelName == "XP3_Shield" then
			return "ID_H_US_B"
		elseif p_LevelName == "XP3_Valley" then
			return "ID_H_US_D"
		elseif p_LevelName == "XP5_001" then
			return "ID_H_US_C"
		elseif p_LevelName == "XP5_002" then
			return "ID_H_US_D"
		elseif p_LevelName == "XP5_003" then
			return "ID_H_US_D"
		elseif p_LevelName == "XP5_004" then
			return "ID_H_US_D"
		end
	elseif p_GameMode == "ConquestSmall0" then
		if p_LevelName == "XP3_Desert" then
			return "ID_H_US_E"
		elseif p_LevelName == "XP3_Alborz" then
			return "ID_H_US_C"
		elseif p_LevelName == "XP3_Shield" then
			return "ID_H_US_B"
		elseif p_LevelName == "XP3_Valley" then
			return "ID_H_US_C"
		elseif p_LevelName == "XP5_001" then
			return "ID_H_US_C"
		elseif p_LevelName == "XP5_002" then
			return "ID_H_US_C"
		elseif p_LevelName == "XP5_003" then
			return "ID_H_US_C"
		elseif p_LevelName == "XP5_004" then
			return "ID_H_US_C"
		end
	end

	return nil
end

function GameDirector:GetAllCapturePoints()
	return self._AllCapturePoints
end

function GameDirector:CapturePointStats()
	local s_Stats = {}
	s_Stats["captured"] = {}
	s_Stats["neutral"] = {}
	s_Stats["all"] = self._AllCapturePoints

	s_Stats.captured[TeamId.Team1] = {}
	s_Stats.captured[TeamId.Team2] = {}

	for l_Index = 1, #self._AllCapturePoints do
		local l_CapturePoint = self._AllCapturePoints[l_Index]

		if l_CapturePoint.team == TeamId.TeamNeutral then
			s_Stats.neutral[#s_Stats.neutral + 1] = l_CapturePoint
		else
			local s_TeamCaptured = s_Stats.captured[l_CapturePoint.team]
			s_TeamCaptured[#s_TeamCaptured + 1] = l_CapturePoint
		end
	end

	return s_Stats
end

function GameDirector:GetActiveMcomPositions()
	local s_Positions = {}

	-- Build a proper array (starting at 1, no holes), so callers can use #.
	-- MCOMs without a trace path have no known position and are skipped.
	if Globals.IsRush then
		if Globals.IsSquadRush then
			s_Positions[#s_Positions + 1] = self._McomPositions[self.m_RushStageCounter]
		else
			s_Positions[#s_Positions + 1] = self._McomPositions[self.m_RushStageCounter * 2]
			s_Positions[#s_Positions + 1] = self._McomPositions[self.m_RushStageCounter * 2 - 1]
		end
	end

	return s_Positions
end

---@param p_Collection table
---@param p_Team integer
---@param p_Entity ControllableEntity|Entity
function GameDirector:AddEntityToVehicleCollection(p_Collection, p_Team, p_Entity)
	p_Collection[p_Team][#p_Collection[p_Team] + 1] = p_Entity
end

---@param p_Collection table
---@param p_Team integer
---@param p_Entity ControllableEntity|Entity
function GameDirector:RemoveEntityFromVehicleCollection(p_Collection, p_Team, p_Entity)
	-- Destroyed entries would error on the id comparison below.
	_PruneInvalidEntities(p_Collection[p_Team])

	for l_Index = 1, #p_Collection[p_Team] do
		local l_Entity = p_Collection[p_Team][l_Index]

		if (l_Entity.uniqueId == p_Entity.uniqueId) and (l_Entity.instanceId == p_Entity.instanceId) then
			table.remove(p_Collection[p_Team], l_Index)
			break -- should only happen once
		end
	end
end

---@param p_Collection table
---@param p_Team integer
---@param p_Entity ControllableEntity|Entity
function GameDirector:IsEntityInVehicleCollection(p_Collection, p_Team, p_Entity)
	_PruneInvalidEntities(p_Collection[p_Team])
	-- A vehicle that is gone, its memory already used by something else, passes _IsEntityValid but has no ids.
	local s_Ok, s_UniqueId, s_InstanceId = pcall(function() return p_Entity.uniqueId, p_Entity.instanceId end)
	if not s_Ok then
		return false
	end

	for l_Index = 1, #p_Collection[p_Team] do
		local l_Entity = p_Collection[p_Team][l_Index]

		if l_Entity.uniqueId == s_UniqueId and l_Entity.instanceId == s_InstanceId then
			return true
		end
	end

	return false
end

---@param p_Point table
---@param p_TeamId TeamId|integer
---@param p_InVehicle boolean
---@return boolean
function GameDirector:CheckForExecution(p_Point, p_TeamId, p_InVehicle)
	if p_Point.Data.Action == nil then
		return false
	end

	local s_Action = p_Point.Data.Action

	if s_Action.type == "mcom" then
		local s_Mcom = self:_TranslateObjective(p_Point.Position)

		if s_Mcom == nil then
			return false
		end

		local s_Objective = self:_GetObjectiveObject(s_Mcom)

		if s_Objective == nil then
			return false
		end

		-- The action-node is the start of "mcom N interact": armed or not is stored at "mcom N" (OnMcomArmed).
		if s_Objective.subObjective then
			local s_ParentName = self:_GetObjectiveFromSubObj(s_Objective.name)
			local s_Parent = s_ParentName and self:_GetObjectiveObject(s_ParentName)
			if s_Parent ~= nil then
				s_Objective = s_Parent
			end
		end

		if s_Objective.active and not s_Objective.destroyed then
			if p_TeamId == TeamId.Team1 and s_Objective.team == TeamId.TeamNeutral then
				return true -- Attacking Team.
			elseif p_TeamId == TeamId.Team2 and s_Objective.isAttacked then
				return true -- Defending Team.
			end
		end

		return false
	elseif s_Action.type == "vehicle" then
		if p_InVehicle then
			return false
		end

		local s_CurrentPathFirst = m_NodeCollection:GetFirst(p_Point.PathIndex)

		if s_CurrentPathFirst.Data.Objectives ~= nil and #s_CurrentPathFirst.Data.Objectives == 1 then
			local s_TempObjective = self:_GetObjectiveObject(s_CurrentPathFirst.Data.Objectives[1])

			if s_TempObjective ~= nil and s_TempObjective.active and s_TempObjective.isEnterVehiclePath then
				return true
			end
		end
		return false
	elseif s_Action.type == "exit" then
		if p_InVehicle then
			return true
		else
			return false
		end
	else -- Execute ACTION.
		return true
	end
end

---@param p_PathIndex integer
---@param p_Nodes Waypoint[]
---@param p_Index integer
---@param p_X number
---@param p_Y number
---@param p_Z number
---@return number squared distance
local function _NodeDistanceSquared(p_PathIndex, p_Nodes, p_Index, p_X, p_Y, p_Z)
	local s_Coords = s_NodeCoords[p_PathIndex]
	if s_Coords == nil then
		s_Coords = {}
		s_NodeCoords[p_PathIndex] = s_Coords
	end

	local s_Offset = p_Index * 4 - 3
	local s_Position = p_Nodes[p_Index].Position
	if not rawequal(s_Coords[s_Offset], s_Position) then
		s_Coords[s_Offset] = s_Position
		s_Coords[s_Offset + 1] = s_Position.x
		s_Coords[s_Offset + 2] = s_Position.y
		s_Coords[s_Offset + 3] = s_Position.z
	end

	local s_DiffX = s_Coords[s_Offset + 1] - p_X
	local s_DiffY = s_Coords[s_Offset + 2] - p_Y
	local s_DiffZ = s_Coords[s_Offset + 3] - p_Z
	return s_DiffX * s_DiffX + s_DiffY * s_DiffY + s_DiffZ * s_DiffZ
end

---@param p_Trans Vec3
---@param p_VehiclePath boolean
---@param p_DetailedSearch boolean
---@param p_VehicleTerrain VehicleTerrains|nil
---@param p_Increment integer|nil
---@return Waypoint|nil
function GameDirector:FindClosestPath(p_Trans, p_VehiclePath, p_DetailedSearch, p_VehicleTerrain, p_Increment)
	local s_Paths = m_NodeCollection:GetPaths()

	if s_Paths == nil then
		return nil
	end

	p_Increment = p_Increment or Registry.GAME_DIRECTOR.NODE_SEARCH_INCREMENTS

	local s_X, s_Y, s_Z = p_Trans.x, p_Trans.y, p_Trans.z
	local s_ClosestPathNode = nil
	local s_ClosestIndex = 1
	local s_ClosestDistance = math.huge
	-- With a mesh the actions (arming an MCOM) are done from the mesh: their paths lead nowhere for a soldier off it
	-- (the loop around a destroyed MCOM behind a wall).
	local s_SkipActions = not p_VehiclePath and m_NavZones:GetMesh() ~= nil

	for l_PathIndex, l_Waypoints in pairs(s_Paths) do
		local s_FirstNode = l_Waypoints[1]
		if s_FirstNode ~= nil then
			local s_isVehiclePath = false
			local s_isAirPath = false
			local s_isWaterPath = false
			local s_isLandPath = false
			local s_isSpawnVehiclePath = false

			if s_FirstNode.Data ~= nil then
				if s_FirstNode.Data.Vehicles ~= nil then
					s_isVehiclePath = true

					for l_Index = 1, #s_FirstNode.Data.Vehicles do
						local l_PathType = s_FirstNode.Data.Vehicles[l_Index]:lower()
						if l_PathType == "air" then
							s_isAirPath = true
						end

						if l_PathType == "water" then
							s_isWaterPath = true
						end

						if l_PathType == "land" then
							s_isLandPath = true
						end
					end
				end
				if s_FirstNode.Data.Objectives and s_FirstNode.Data.Objectives[1] then
					local s_Objective = self:_GetObjectiveObject(s_FirstNode.Data.Objectives[1])
					if s_Objective and s_Objective.isSpawnPath and s_Objective.isEnterVehiclePath then
						s_isSpawnVehiclePath = true
					end
				end
			end
			local s_Action = s_SkipActions and s_FirstNode.Data ~= nil and s_FirstNode.Data.Action ~= nil
				and s_FirstNode.Data.Action.type ~= 'exit'

			local s_Search = false
			if p_VehiclePath then
				s_Search = s_isVehiclePath and ((p_VehicleTerrain == VehicleTerrains.Air and s_isAirPath) or
					(p_VehicleTerrain == VehicleTerrains.Water and s_isWaterPath) or
					(p_VehicleTerrain == VehicleTerrains.Land and not s_isWaterPath and not s_isAirPath) or
					(p_VehicleTerrain == VehicleTerrains.Amphibious and not s_isAirPath))
			elseif s_SkipActions and g_NavRoutes ~= nil then
				-- On foot with a mesh: the paths the routes lead over, roads (land vehicle paths) as well. A spawn on the
				-- beach of MP_018 has only roads around it: the closest foot path was 500 m away, the bot walked straight
				-- at it over the terrain and got stuck.
				s_Search = g_NavRoutes:IsRoutePath(l_PathIndex) and not s_isSpawnVehiclePath and not s_Action
			else -- Not in vehicle. Only use infantery-paths
				s_Search = not s_isVehiclePath and not s_isSpawnVehiclePath and not s_Action
			end

			if s_Search then
				local s_LastIndex = p_DetailedSearch and #l_Waypoints or 1
				local s_WaterOnly = p_VehicleTerrain == VehicleTerrains.Amphibious and s_isWaterPath and not s_isLandPath
				for i = 1, s_LastIndex, p_Increment do
					local s_NewDistance = _NodeDistanceSquared(l_PathIndex, l_Waypoints, i, s_X, s_Y, s_Z)
					if s_WaterOnly then
						s_NewDistance = (math.sqrt(s_NewDistance) + AMPHIBIOUS_WATER_PATH_PENALTY) ^ 2
					end

					if s_NewDistance < s_ClosestDistance then
						s_ClosestDistance = s_NewDistance
						s_ClosestPathNode = l_Waypoints[i]
						s_ClosestIndex = i
					end
				end
			end
		end
	end

	-- Only every p_Increment-th point was looked at: the ones between as well. A road 6 m beside the vehicle was 14 m away,
	-- its driver went over the mesh instead and got stuck (XP3_Alborz, the second tank at the RU base).
	if s_ClosestPathNode ~= nil and p_DetailedSearch and p_Increment > 1 then
		local s_PathIndex = s_ClosestPathNode.PathIndex
		local s_Waypoints = s_Paths[s_PathIndex]
		s_ClosestDistance = _NodeDistanceSquared(s_PathIndex, s_Waypoints, s_ClosestIndex, s_X, s_Y, s_Z)
		for i = math.max(1, s_ClosestIndex - p_Increment + 1), math.min(#s_Waypoints, s_ClosestIndex + p_Increment - 1) do
			local s_NewDistance = _NodeDistanceSquared(s_PathIndex, s_Waypoints, i, s_X, s_Y, s_Z)
			if s_NewDistance < s_ClosestDistance then
				s_ClosestDistance = s_NewDistance
				s_ClosestPathNode = s_Waypoints[i]
			end
		end
	end

	return s_ClosestPathNode
end

---Where the boats land: the ends of the water-paths with an "exit" there, but not where another one starts.
---@param p_Paths table<integer, Waypoint[]>
---@return Vec3[]
local function _Landings(p_Paths)
	local s_Ends, s_Starts, s_Landings = {}, {}, {}
	for _, l_Waypoints in pairs(p_Paths) do
		local s_First, s_Last = l_Waypoints[1], l_Waypoints[#l_Waypoints]
		local s_Vehicles = s_First ~= nil and s_First.Data ~= nil and s_First.Data.Vehicles or nil
		if s_Vehicles ~= nil and #s_Vehicles == 1 and s_Vehicles[1]:lower() == "water" then
			s_Starts[#s_Starts + 1] = s_First.Position
			if s_Last.Data ~= nil and s_Last.Data.Action ~= nil and s_Last.Data.Action.type == "exit" then
				s_Ends[#s_Ends + 1] = s_Last.Position
			end
		end
	end
	for l_Index = 1, #s_Ends do
		local s_Start = false
		for l_Other = 1, #s_Starts do
			s_Start = s_Start or s_Starts[l_Other]:Distance(s_Ends[l_Index]) < LANDING_START_DISTANCE
		end
		if not s_Start then
			s_Landings[#s_Landings + 1] = s_Ends[l_Index]
		end
	end
	return s_Landings
end

---Capture the flag has no roads: the drivers of land vehicles go over the vehicle-mesh to the flags all the time.
---@return boolean
function GameDirector:DrivesMeshOnly()
	return next(self.m_Flags) ~= nil and m_NavZones:HasVehicleMesh()
end

---Whether a driver has anything to drive the vehicle on: a vehicle-path of its terrain (as Bot:FindVehiclePath looks for
---one). Without (MP_007 rush has no vehicle-path at all) the bots sat in the tanks at their spawn until
---_CheckVehicleProgress got them out, the next ones got in, again and again. Aircraft fly without, the stationary
---weapons don't move, a player that drives it (p_Entity) needs none.
---A boat at the end of its way (_Landings) has none either: at MP_017 bots got into the boats on the beach again and
---sat there for up to two minutes.
---@param p_VehicleData VehicleDataInner
---@param p_Entity ControllableEntity|nil
---@return boolean
function GameDirector:HasVehicleWay(p_VehicleData, p_Entity)
	local s_Driver = p_Entity ~= nil and p_Entity:GetPlayerInEntry(0) or nil
	local s_Terrain = p_VehicleData.Terrain
	if (s_Driver ~= nil and not m_Utilities:isBot(s_Driver))
		or s_Terrain == nil or s_Terrain == VehicleTerrains.Air or m_Vehicles:IsAirVehicle(p_VehicleData)
		or m_Vehicles:IsVehicleType(p_VehicleData, VehicleTypes.StationaryAA)
		or m_Vehicles:IsVehicleType(p_VehicleData, VehicleTypes.StationaryLauncher)
		or m_Vehicles:IsVehicleType(p_VehicleData, VehicleTypes.Gadgets)
		or m_Vehicles:IsVehicleType(p_VehicleData, VehicleTypes.MavBot) then
		return true
	end
	-- Per terrain, anew when the paths are loaded anew.
	local s_Paths = m_NodeCollection:GetPaths()
	if self.m_VehicleWays == nil or self.m_VehicleWays.Paths ~= s_Paths then
		self.m_VehicleWays = { Paths = s_Paths }
	end
	local s_Has = self.m_VehicleWays[s_Terrain]
	if s_Has == nil then
		s_Has = self:FindClosestPath(Vec3(0, 0, 0), true, false, s_Terrain) ~= nil
		self.m_VehicleWays[s_Terrain] = s_Has
	end
	if s_Has and s_Terrain == VehicleTerrains.Water and p_Entity ~= nil then
		self.m_VehicleWays.Landings = self.m_VehicleWays.Landings or _Landings(s_Paths)
		local s_Position = p_Entity.transform.trans
		for l_Index = 1, #self.m_VehicleWays.Landings do
			if self.m_VehicleWays.Landings[l_Index]:Distance(s_Position) < LANDING_RADIUS then
				return false
			end
		end
	end
	-- Capture the flag: not on dirt bikes and other unarmed ones, most of the riders got shot half way to the flag, and were
	-- missing on foot.
	return s_Has or (s_Terrain ~= VehicleTerrains.Water and self:DrivesMeshOnly()
		and not m_Vehicles:IsVehicleType(p_VehicleData, VehicleTypes.NoArmorVehicle))
end

function GameDirector:GetPlayerBeacon(p_PlayerName)
	local s_Beacon = self.m_Beacons[p_PlayerName]

	if s_Beacon ~= nil and not _IsEntityValid(s_Beacon.Entity) then
		m_Logger:Write("removing destroyed beacon of " .. p_PlayerName)
		self.m_Beacons[p_PlayerName] = nil
		return nil
	end

	return s_Beacon
end

---The players sorted by their distance to the position, the ones without a soldier last.
---@param p_Players Player[]
---@param p_Position Vec3
---@return Player[]
local function _ClosestFirst(p_Players, p_Position)
	local s_Distances = {}
	local s_Sorted = {}
	for l_Index = 1, #p_Players do
		local l_Player = p_Players[l_Index]
		s_Sorted[l_Index] = l_Player
		s_Distances[l_Player.id] = l_Player.soldier ~= nil and l_Player.soldier.worldTransform.trans:Distance(p_Position)
			or math.huge
	end
	table.sort(s_Sorted, function(p_A, p_B)
		if s_Distances[p_A.id] ~= s_Distances[p_B.id] then
			return s_Distances[p_A.id] < s_Distances[p_B.id]
		end
		return p_A.id < p_B.id
	end)
	return s_Sorted
end

---A team mate of another squad to spawn at in Rush, for a bot where no way leads on (the ship of the attackers at
---MP_017: with 32 attackers up to 18 waited there for a boat, nobody of their squads ashore): a bot on foot on the mesh.
---@param p_TeamId TeamId|integer
---@param p_IsGood fun(p_Position: Vec3): boolean
---@return Player|nil
function GameDirector:_TeamMateAway(p_TeamId, p_IsGood)
	if not Globals.IsRush then
		return nil
	end
	local s_Players = PlayerManager:GetPlayersByTeam(p_TeamId)
	local s_Mates = {}
	for l_Index = 1, #s_Players do
		local l_Player = s_Players[l_Index]
		local l_Bot = l_Player.soldier ~= nil and l_Player.isAllowedToSpawnOn and g_BotManager:GetBotByName(l_Player.name)
		if l_Bot and l_Bot.m_Zone ~= nil and not l_Bot:IsSeated() and not l_Bot:IsStuck()
			and p_IsGood(l_Player.soldier.worldTransform.trans) then
			s_Mates[#s_Mates + 1] = l_Player
		end
	end
	return #s_Mates > 0 and s_Mates[MathUtils:GetRandomInt(1, #s_Mates)] or nil
end

---Spawn at a beacon or on a squad-mate (now and then). p_Stranded: the spawn of the game the bot is at leads nowhere
---(IsStranded), it spawns on a mate (or its beacon) away from there whenever there is one.
---@param p_TeamId TeamId|integer
---@param p_SquadId SquadId|integer
---@param p_Stranded Vec3|nil
---@param p_Avoid Vec3|nil where the bot got nowhere before it was respawned (_RespawnAway): no mate close to there
function GameDirector:GetSpawnableBeaconOrMate(p_TeamId, p_SquadId, p_Stranded, p_Avoid)
	local s_SquadMates = PlayerManager:GetPlayersBySquad(p_TeamId, p_SquadId)
	local s_Probability = p_Stranded ~= nil and 100 or Registry.BOT_SPAWN.PROBABILITY_SQUADMATE_SPAWN
	local s_Flag = self.m_Flags[p_TeamId == TeamId.Team1 and TeamId.Team2 or TeamId.Team1]
	if s_Flag ~= nil and Registry.BOT_SPAWN.PROBABILITY_SQUADMATE_SPAWN_CTF > 0 then
		s_Probability = math.max(s_Probability, Registry.BOT_SPAWN.PROBABILITY_SQUADMATE_SPAWN_CTF)
		s_SquadMates = _ClosestFirst(s_SquadMates, s_Flag.Position)
	end

	---@param p_Position Vec3
	---@return boolean
	local function _Away(p_Position)
		return (p_Stranded == nil or p_Position:Distance(p_Stranded) > STRANDED_MATE_DISTANCE)
			and (p_Avoid == nil or p_Position:Distance(p_Avoid) > STRANDED_MATE_DISTANCE)
	end

	local s_Enemies = {}
	local s_Players = PlayerManager:GetPlayers()
	for l_Index = 1, #s_Players do
		local l_Player = s_Players[l_Index]
		if l_Player.soldier ~= nil and l_Player.teamId ~= p_TeamId and l_Player.teamId ~= TeamId.TeamNeutral then
			s_Enemies[#s_Enemies + 1] = l_Player.soldier.worldTransform.trans
		end
	end

	---@param p_Position Vec3
	---@return boolean
	local function _InFight(p_Position)
		for l_Index = 1, #s_Enemies do
			if s_Enemies[l_Index]:Distance(p_Position) < MATE_SPAWN_ENEMY_DISTANCE then
				return true
			end
		end
		return false
	end

	for l_Index = 1, #s_SquadMates do
		local l_Player = s_SquadMates[l_Index]
		local s_Beacon = self:GetPlayerBeacon(l_Player.name)

		if s_Beacon ~= nil and _Away(s_Beacon.Entity.transform.trans) then
			if m_Utilities:CheckProbability(s_Probability) then
				m_Logger:Write("spawn at beacon, owned by " .. l_Player.name)
				return s_Beacon.Path, s_Beacon.Point, true, nil, s_Beacon.Entity.transform.trans:Clone()
			end
		end

		-- Not at a bot that is stuck (the next one gets stuck with it).
		local l_Bot = l_Player.soldier and g_BotManager:GetBotByName(l_Player.name)
		if l_Player.soldier and l_Player.isAllowedToSpawnOn and _Away(l_Player.soldier.worldTransform.trans)
			and not (l_Bot and l_Bot:IsStuck()) and not _InFight(l_Player.soldier.worldTransform.trans) then
			-- check for vehicle and spawn either on player or vehicle
			if m_Utilities:CheckProbability(s_Probability) then
				m_Logger:Write("spawn at squad-mate " .. l_Player.name)
				if l_Player.controlledControllable ~= nil and not l_Player.controlledControllable:Is("ServerSoldierEntity") then
					---@type ControllableEntity
					local s_Vehicle = l_Player.controlledControllable

					-- Check for free seats: one a bot may take (Bot:_EnterVehicleEntity). Any free seat let the bot spawn
					-- here, fail to get in and be killed again (a ticket lost).
					local s_VehicleData = m_Vehicles:GetVehicleByEntity(s_Vehicle)
					if s_VehicleData ~= nil and m_Vehicles:HasFreeBotSeat(s_Vehicle, s_VehicleData)
						and self:HasVehicleWay(s_VehicleData, s_Vehicle) then
						return 1, 1, false, s_Vehicle, nil
					end
				else
					local s_Node = self:FindClosestPath(l_Player.soldier.worldTransform.trans:Clone(), false, true)
					if s_Node then
						return s_Node.PathIndex, s_Node.PointIndex, false, nil, l_Player.soldier.worldTransform.trans:Clone()
					end
				end
			end
		end
	end

	if p_Stranded ~= nil then
		local s_Mate = self:_TeamMateAway(p_TeamId, function(p_Position)
			return _Away(p_Position) and not _InFight(p_Position)
		end)
		local s_Position = s_Mate and s_Mate.soldier.worldTransform.trans:Clone()
		local s_Node = s_Position and self:FindClosestPath(s_Position, false, true)
		if s_Node then
			m_Logger:Write("spawn at team-mate " .. s_Mate.name)
			return s_Node.PathIndex, s_Node.PointIndex, false, nil, s_Position
		end
	end
end

---Whether no way leads from the position (a spawn of the game) to any objective of the team over the mesh and the
---navigation paths: the ship of the attackers, the boats are their way (GetSpawnableBeaconOrMate).
---@param p_Position Vec3
---@param p_TeamId TeamId|integer
---@param p_Point integer|nil the point of the mesh the bot is at, if known (else the one in sight of the position)
---@param p_Later boolean|nil false as long as the answer needs a search (NavRoutes:Reaches)
---@return boolean
function GameDirector:IsStranded(p_Position, p_TeamId, p_Point, p_Later)
	-- A deathmatch has no objectives to get to: its bots roam the mesh (Bot:_ZoneRoam).
	if m_NavZones:GetMesh() == nil or g_NavRoutes == nil or not (Globals.IsConquest or Globals.IsRush) then
		return false
	end
	local s_Point = p_Point
	if s_Point == nil then
		local _, s_Visible, s_Closest = m_NavZones:ZoneAtVisible(p_Position, 30.0, nil)
		s_Point = s_Visible or s_Closest
	end
	if s_Point == nil then
		return false
	end
	return not self:_AnyObjective(p_TeamId, function(p_Name)
		return g_NavRoutes:Reaches(s_Point, p_Name, nil, nil, p_Later) ~= false
	end)
end

---Whether the team has an objective to go to (no base, no vehicle) the function is true for.
---@param p_TeamId TeamId|integer
---@param p_Reaches fun(p_Name: string): boolean
---@return boolean
function GameDirector:_AnyObjective(p_TeamId, p_Reaches)
	for l_Index = 1, #self.m_AllObjectives do
		local l_Objective = self.m_AllObjectives[l_Index]
		if not l_Objective.subObjective and not l_Objective.isBase and not l_Objective.isEnterVehiclePath
			and l_Objective.active and not l_Objective.destroyed
			and (l_Objective.team ~= p_TeamId or Config.DefendObjectives)
			and p_Reaches(l_Objective.name) then
			return true
		end
	end
	return false
end

-- A spawn of the game with no point of the mesh this close and no path either leads nowhere (the hangar of a carrier).
local DEAD_END_MESH_RANGE = 30.0
local DEAD_END_PATH_RANGE = 50.0
-- A spawn up to this many metres above the mesh this far around it leads on there (IsDeadEndSpawn). Tried from this many
-- points of each part of the mesh.
local DEAD_END_BELOW = 35.0
local DEAD_END_BELOW_RANGE = 70.0
local DEAD_END_BELOW_POINTS = 3

---No way leads on from here on foot: stranded (IsStranded), or neither the mesh nor a path close by (the hangar of the
---carrier of XP1_004 conquest assault, the closest path 400 m away over the water; IsStranded needs a point of the mesh).
---@param p_Position Vec3
---@param p_TeamId TeamId|integer
---@return boolean
function GameDirector:LeadsNowhere(p_Position, p_TeamId)
	if m_NavZones:GetMesh() == nil then
		return false
	end
	if self:IsStranded(p_Position, p_TeamId) then
		return true
	end
	local _, s_Visible, s_Closest = m_NavZones:ZoneAtVisible(p_Position, DEAD_END_MESH_RANGE, nil)
	if s_Visible ~= nil or s_Closest ~= nil then
		return false
	end
	local s_Node = self:FindClosestPath(p_Position, false, true, nil)
	if s_Node == nil or s_Node.Position:Distance(p_Position) > DEAD_END_PATH_RANGE then
		return true
	end
	-- Only the road of the amphibious vehicles into the water: no way on foot.
	return g_NavRoutes ~= nil and (Globals.IsConquest or Globals.IsRush) and g_NavRoutes:IsRoutePath(s_Node.PathIndex)
		and not self:_AnyObjective(p_TeamId, function(p_Name)
			return g_NavRoutes:Direction(s_Node, p_Name) ~= nil
		end)
end

---A spawn the bot would get nowhere from on foot: stranded (IsStranded), or neither the mesh nor a path close by (the
---hangar of the carrier of XP1_004 conquest assault, the closest path 400 m away over the water) - and no squad mate
---away from it to spawn at instead.
---@param p_Position Vec3
---@param p_TeamId TeamId|integer
---@param p_SquadId SquadId|integer
---@return boolean
function GameDirector:IsDeadEndSpawn(p_Position, p_TeamId, p_SquadId)
	if not self:LeadsNowhere(p_Position, p_TeamId) then
		return false
	end
	-- The spawn of the game can be high above where the soldiers appear (XP4_FD conquest: the HQ of RU 14 m above the
	-- square, they appear on the ground up to 45 m around it): the mesh below it leads on. Else the team waited at the
	-- start of every round (DEAD_END_WAIT_TIME, 180 s) with 6 of its 20 bots. XP3_Desert conquest large: the HQs 24 and
	-- 29 m above the ground, they appear 50 m beside them, 28 of 64 bots waited for 90 s. Not the hangar of a carrier: no
	-- mesh near, nor an island: no way leads on from the mesh there (XP1_004 conquest assault, they swam 300 m).
	local s_Part = m_NavZones:GetMesh().Part
	local s_Tried = {}
	if m_NavZones:HasPointBelow(p_Position, DEAD_END_BELOW_RANGE, DEAD_END_BELOW, function(p_Point)
			local s_Count = s_Tried[s_Part[p_Point]] or 0
			s_Tried[s_Part[p_Point]] = s_Count + 1
			return s_Count < DEAD_END_BELOW_POINTS and not self:IsStranded(p_Position, p_TeamId, p_Point)
		end) then
		return false
	end
	local s_Mates = PlayerManager:GetPlayersBySquad(p_TeamId, p_SquadId)
	for l_Index = 1, #s_Mates do
		local l_Mate = s_Mates[l_Index]
		if l_Mate.soldier ~= nil and l_Mate.isAllowedToSpawnOn
			and l_Mate.soldier.worldTransform.trans:Distance(p_Position) > STRANDED_MATE_DISTANCE then
			return false
		end
	end
	return true
end

---@param p_ObjectiveNames string[]
---@return boolean
function GameDirector:IsBasePath(p_ObjectiveNames)
	if #p_ObjectiveNames < 1 then
		return false
	end
	for l_Index = 1, #p_ObjectiveNames do
		local l_ObjectiveName = p_ObjectiveNames[l_Index]
		local s_Objective = self:_GetObjectiveObject(l_ObjectiveName)
		if s_Objective ~= nil and s_Objective.isBase then
			return true
		end
	end

	return false
end

---Whether the objective of a path of one objective is destroyed (an MCOM or the way to it): nothing to do there.
---@param p_ObjectiveNames string[]
---@return boolean
function GameDirector:IsDestroyedPath(p_ObjectiveNames)
	if #p_ObjectiveNames ~= 1 then
		return false
	end

	local s_Objective = self:_GetObjectiveObject(p_ObjectiveNames[1])
	return s_Objective ~= nil and s_Objective.destroyed == true
end

-- -1 = destroyed objective.
-- 0 = all inactive.
-- 1 = partly inactive.
-- 2 = all active.
---@param p_ObjectiveNamesOfPath string[]
---@return integer
function GameDirector:GetEnableStateOfPath(p_ObjectiveNamesOfPath)
	local s_ActiveCount = 0

	for _, l_ObjectiveName in pairs(p_ObjectiveNamesOfPath) do
		local s_Objective = self:_GetObjectiveObject(l_ObjectiveName)

		if s_Objective ~= nil then
			if s_Objective.destroyed and #p_ObjectiveNamesOfPath == 1 and s_Objective.subObjective then
				return -1 -- Path of a destroyed MCOM
			elseif s_Objective.active then
				s_ActiveCount = s_ActiveCount + 1
			end
		end
	end

	if s_ActiveCount == 0 then
		return 0
	elseif s_ActiveCount < #p_ObjectiveNamesOfPath then
		return 1
	else
		return 2
	end
end

---@param p_BotTeam TeamId|integer
---@param p_Objective string
---@return boolean
function GameDirector:UseVehicle(p_BotTeam, p_Objective)
	local s_TempObjective = self:_GetObjectiveObject(p_Objective)

	if s_TempObjective ~= nil and s_TempObjective.active and s_TempObjective.isEnterVehiclePath then
		-- Not the vehicle of the other team.
		if s_TempObjective.team ~= TeamId.TeamNeutral and s_TempObjective.team ~= p_BotTeam then
			return false
		end

		if s_TempObjective.isEnterAirVehiclePath then
			return Config.UseVehicles and Config.UseAirVehicles
		elseif s_TempObjective.isEnterJetPath then
			return Config.UseJets
		else
			return Config.UseVehicles
		end
	end

	return false
end

---@param p_Objective string
---@return boolean
function GameDirector:IsVehicleEnterPath(p_Objective)
	local s_TempObjective = self:_GetObjectiveObject(p_Objective)

	if s_TempObjective ~= nil and s_TempObjective.isEnterVehiclePath then
		return true
	end

	return false
end

---@param p_Objective string
---@return boolean
function GameDirector:IsBeaconPath(p_Objective)
	local s_TempObjective = self:_GetObjectiveObject(p_Objective)

	if s_TempObjective ~= nil and s_TempObjective.isBeaconPath then
		return true
	end

	return false
end

---@param p_BotId integer
---@param p_BotTeam TeamId
---@param p_Objective string
function GameDirector:UseSubobjective(p_BotId, p_BotTeam, p_Objective)
	local s_TempObjective = self:_GetObjectiveObject(p_Objective)

	if s_TempObjective ~= nil and s_TempObjective.subObjective then -- Is valid getSubObjective.
		if s_TempObjective.active and not s_TempObjective.destroyed then
			if self:_UseSubobjective(p_BotTeam, p_Objective) then
				if s_TempObjective.assigned[p_BotTeam] < 2 then
					s_TempObjective.assigned[p_BotTeam] = s_TempObjective.assigned[p_BotTeam] + 1
					local s_Bot = g_BotManager:GetBotById(p_BotId)

					if s_Bot ~= nil then
						s_Bot:SetObjective(p_Objective)
						return true
					end
				end
			end
		end
	end

	return false
end

---@param p_TeamId TeamId
---@param p_Position? Vec3 position of the asking vehicle; picks the closest point of each kind
---@return Vec3
function GameDirector:GetActiveTargetPointPosition(p_TeamId, p_Position)
	local s_TargetPos = Vec3.zero

	if self.m_UpdateTimer < 0 then -- round over or not started yet
		return s_TargetPos
	end

	if Globals.IsConquest then
		local s_Closest = {}  -- kind → position
		local s_Distance = {} -- kind → distance to p_Position
		for l_Index = 1, #self._AllCapturePoints do
			local l_CapturePoint = self._AllCapturePoints[l_Index]

			local s_Kind = 'enemy'
			if l_CapturePoint.team == p_TeamId then
				s_Kind = 'friendly'
			elseif l_CapturePoint.team == TeamId.TeamNeutral then
				s_Kind = 'neutral'
			end

			local s_Pos = l_CapturePoint.transform.trans
			local l_Distance = p_Position and p_Position:Distance(s_Pos) or 0.0
			if s_Closest[s_Kind] == nil or l_Distance < s_Distance[s_Kind] then
				s_Closest[s_Kind] = s_Pos
				s_Distance[s_Kind] = l_Distance
			end
		end
		-- first use enemy-nodes, then neutral, then friendly
		local s_Pos = s_Closest['enemy'] or s_Closest['neutral'] or s_Closest['friendly']
		if s_Pos then
			s_TargetPos = s_Pos:Clone()
		end
	elseif Globals.IsRush then
		-- An MCOM without a trace path has no known position.
		if Globals.IsSquadRush then
			s_TargetPos = self._McomPositions[self.m_RushStageCounter] or s_TargetPos
		else -- Rush-Large, use middle between positions
			local s_McomA = self._McomPositions[self.m_RushStageCounter * 2]
			local s_McomB = self._McomPositions[self.m_RushStageCounter * 2 - 1]
			if s_McomA and s_McomB then
				s_TargetPos = (s_McomA + s_McomB) / 2
			else
				s_TargetPos = s_McomA or s_McomB or s_TargetPos
			end
		end
	end

	return s_TargetPos
end

-- =============================================
-- Private Functions.
-- =============================================

function GameDirector:_RegisterRushEventCallbacks()
	if not Globals.IsRush then
		return
	end

	self.m_RushStageCounter = 0

	-- Register Event for Zone.
	local s_Iterator = EntityManager:GetIterator("ServerSyncedBoolEntity")
	local s_Entity = s_Iterator:Next()

	while s_Entity do
		s_Entity = Entity(s_Entity)

		if s_Entity.data.instanceGuid == Guid("F8D564AC-9235-4141-B320-297BEA370FD8") then
			s_Entity:RegisterEventCallback(function(p_Entity, p_EntityEvent)
				if p_EntityEvent.eventId == MathUtils:FNVHash("SetTrue") then
					self:OnRushZoneDisabled(p_Entity.instanceId)
				end
			end)
		end

		s_Entity = s_Iterator:Next()
	end
end

-- Seconds the game gets to open the next stage once all MCOMs of the stage count as destroyed. Not by then: one of them
-- still stands (a disarm that didn't count, the timer took it for destroyed): those the game didn't name (OnMcomDestroyedBy)
-- are objectives again.
local STAGE_ADVANCE_TIMEOUT = 20.0

---@param p_DeltaTime number
function GameDirector:_UpdateTimersOfMcoms(p_DeltaTime)
	for l_Objective, l_Timer in pairs(self.m_ArmedMcoms) do
		self.m_ArmedMcoms[l_Objective] = l_Timer + p_DeltaTime

		if self.m_ArmedMcoms[l_Objective] >= Registry.GAME_DIRECTOR.MCOMS_CHECK_CYCLE then
			self:OnMcomDestroyed(l_Objective, 'timer')
		end
	end

	-- All MCOMs of the stage destroyed, but no next stage.
	local s_Stage = {}
	local s_AllDestroyed = true
	for l_Index = 1, #self.m_AllObjectives do
		local l_Objective = self.m_AllObjectives[l_Index]
		if l_Objective.active and not l_Objective.subObjective and l_Objective.name:lower():match('^mcom %d+$') then
			s_Stage[#s_Stage + 1] = l_Objective
			s_AllDestroyed = s_AllDestroyed and l_Objective.destroyed
		end
	end
	if #s_Stage == 0 or not s_AllDestroyed then
		self.m_StageDoneSince = nil
		return
	end
	local s_Now = m_Utilities:GetTime()
	self.m_StageDoneSince = self.m_StageDoneSince or s_Now
	if s_Now - self.m_StageDoneSince < STAGE_ADVANCE_TIMEOUT then
		return
	end
	self.m_StageDoneSince = nil
	m_Logger:Write("stage " .. tostring(self.m_RushStageCounter) .. " not over: its MCOMs are objectives again")
	-- Not the ones the game said are gone: the bots went on trying to arm them.
	local s_Standing = {}
	for l_Index = 1, #s_Stage do
		if not self.m_ConfirmedMcoms[s_Stage[l_Index].name] then
			s_Standing[#s_Standing + 1] = s_Stage[l_Index]
		end
	end
	if #s_Standing == 0 then
		s_Standing = s_Stage
	end
	for l_Index = 1, #s_Standing do
		local l_Objective = s_Standing[l_Index]
		self:_UpdateObjective(l_Objective.name, { team = TeamId.TeamNeutral, isAttacked = false, destroyed = false })
		local s_SubObjective = self:_GetSubObjectiveFromObj(l_Objective.name)
		if s_SubObjective ~= nil then
			self:_UpdateObjective(s_SubObjective, { destroyed = false })
		end
		if m_DebugBridge.m_Enabled then
			m_DebugBridge:Event('mcom_restored', { objective = l_Objective.name })
		end
	end
end

-- BFLAG: the capture points that are the bases of the teams.
local BFLAG_BASES = { a = true, c = true }

function GameDirector:_InitObjectives()
	self.m_AllObjectives = {}
	self._McomPositions = {}
	self.m_ConfirmedMcoms = {}

	-- Every capture point of the engine is an objective, also without paths of its own ("ID_H_US_A" -> "a").
	for _, l_Objective in pairs(self:_EngineCapturePoints()) do
		m_NodeCollection:AddKnownObjective(l_Objective)
	end
	-- Every zone of the mesh (capture points, MCOMs, bases): the paths are trimmed at them and have no names. Not the
	-- spawns of the game (the bots only start there) and not the hubs (where paths meet). An MCOM also gets its
	-- "mcom N interact" (arm or disarm it): the bots do that on the mesh, no path needed (BotZoneMovement).
	-- Only in the modes with objectives: a deathmatch on the mesh of another mode of the level (TDM on the one of
	-- Domination) would send its bots to the capture points of that mode, they roam the mesh instead (Bot:_ZoneRoam).
	local s_ZoneObjectives = Globals.IsConquest or Globals.IsRush
	for l_Name, l_Zone in pairs(m_NavZones:GetZones()) do
		if s_ZoneObjectives and l_Name:lower():sub(1, 6) ~= 'spawn ' and l_Zone.Kind ~= 'hub' then
			m_NodeCollection:AddKnownObjective(l_Name)
			if l_Zone.Kind == 'mcom' then
				m_NodeCollection:AddKnownObjective(l_Name .. ' interact')
			end
		end
	end
	local s_Engine = {}
	for _, l_CapturePoint in pairs(self:_EngineCapturePoints()) do
		s_Engine[l_CapturePoint] = true
	end
	-- Capture the flag: the flags are the objectives ("flag us", "flag ru"), wherever they are.
	self:_InitFlags()
	for _, l_Flag in pairs(self.m_Flags) do
		m_NodeCollection:AddKnownObjective(l_Flag.Name)
		m_NodeCollection:AddKnownObjective(l_Flag.StandName)
	end

	for l_ObjectiveName, _ in pairs(m_NodeCollection:GetKnownObjectives()) do
		local s_Objective = {
			name = l_ObjectiveName,
			team = TeamId.TeamNeutral,
			position = nil,
			isAttacked = false,
			isBase = false,
			isSpawnPath = false,
			isEnterVehiclePath = false,
			isEnterAirVehiclePath = false,
			isEnterJetPath = false,
			isBeaconPath = false,
			canBeCaptured = true,
			destroyed = false,
			active = true,
			subObjective = false,
			assigned = {}
		}

		local s_Flag, s_FlagStand = self:GetFlag(l_ObjectiveName)
		if s_Flag ~= nil then
			s_Objective.isFlag = true
			s_Objective.team = s_Flag.Team
			-- The stand is only the objective of the bot with the other flag (_CarrierObjective).
			if s_FlagStand then
				s_Objective.active = false
				s_Objective.canBeCaptured = false
			end
		end

		if string.find(l_ObjectiveName:lower(), "base") ~= nil then
			s_Objective.isBase = true

			if string.find(l_ObjectiveName:lower(), "us") ~= nil then
				s_Objective.team = TeamId.Team1
			else
				s_Objective.team = TeamId.Team2
			end
		end

		if string.find(l_ObjectiveName:lower(), "spawn") ~= nil then
			s_Objective.isSpawnPath = true
			s_Objective.active = false
			s_Objective.canBeCaptured = false
		end

		if string.find(l_ObjectiveName:lower(), "beacon") ~= nil then
			s_Objective.isBeaconPath = true
			s_Objective.active = false
			s_Objective.canBeCaptured = false
		end

		if string.find(l_ObjectiveName:lower(), "explore") ~= nil then
			s_Objective.active = false
			s_Objective.canBeCaptured = false
		end

		-- With a mesh the bots go to the vehicles themselves (_RefreshVehicleObjectives): the ways to them are only
		-- objectives where bots spawn into the vehicle ("spawn vehicle ...").
		if string.find(l_ObjectiveName:lower(), "vehicle") ~= nil and m_NavZones:GetMesh() ~= nil
			and not s_Objective.isSpawnPath then
			goto continue_with_next_name
		end

		if string.find(l_ObjectiveName:lower(), "vehicle") ~= nil then
			s_Objective.isEnterVehiclePath = true
			s_Objective.active = false
			s_Objective.canBeCaptured = false

			if string.find(l_ObjectiveName:lower(), "chopper") ~= nil
				or string.find(l_ObjectiveName:lower(), "plane") ~= nil
			then
				s_Objective.isEnterAirVehiclePath = true
			end

			if string.find(l_ObjectiveName:lower(), "plane") ~= nil then
				s_Objective.isEnterJetPath = true
			end

			-- As a word: "vehicle truck2" (of no team) has an "ru" in it.
			if string.find(l_ObjectiveName:lower(), "%f[%a]us%f[%A]") ~= nil then
				s_Objective.team = TeamId.Team1
			elseif string.find(l_ObjectiveName:lower(), "%f[%a]ru%f[%A]") ~= nil then
				s_Objective.team = TeamId.Team2
			end
		end

		-- Other names on paths ("explore", "sniper") are nothing to capture. In conquest only the capture points of the
		-- engine and the zones are (rush: the MCOMs, by their numbers, see _UpdateValidObjectives). With a mesh only the
		-- zones: a capture point of the engine without one is of another mode (CQS of XP3_Desert, XP5_003: the "G" of the
		-- large layout, nobody can take it, the census found it inactive).
		if Globals.IsConquest and not s_Objective.isBase and not s_Objective.isFlag and s_Objective.canBeCaptured
			and m_NavZones:GetZone(l_ObjectiveName) == nil
			and (m_NavZones:GetMesh() ~= nil or not s_Engine[l_ObjectiveName]) then
			s_Objective.active = false
			s_Objective.canBeCaptured = false
		end
		-- BFLAG (a mod: conquest small of MP_001 around B): A and C belong to a team for good, the teams spawn there.
		-- Going for them the bots left the combat-area of their team.
		if Globals.IsBflag and BFLAG_BASES[l_ObjectiveName] then
			s_Objective.active = false
			s_Objective.canBeCaptured = false
		end

		self.m_AllObjectives[#self.m_AllObjectives + 1] = s_Objective
		-- The drivers ask for the way there, and at once it took up to 300 ms.
		if Config.UseVehicles and s_Objective.active and not s_Objective.isBase and l_ObjectiveName:sub(-9) ~= ' interact' then
			m_NodeCollection:PrepareVehicleField(l_ObjectiveName)
		end
		::continue_with_next_name::
	end
	self.m_VehicleObjectives = {}

	if Globals.IsRush then
		for l_PathIndex, _ in pairs(m_NodeCollection:GetPaths()) do
			local s_PathWaypoint = m_NodeCollection:GetFirst(l_PathIndex)

			-- Only insert objectives that are objectives (on at least one path alone). Only the path with the action to arm
			-- it (the cut keeps paths named like it that only lead there, NavRoutes:Target).
			if type(s_PathWaypoint) == "table" and s_PathWaypoint.Data.Objectives ~= nil and #s_PathWaypoint.Data.Objectives == 1
				and self:_HasMcomAction(l_PathIndex) then
				local s_ObjectiveName = s_PathWaypoint.Data.Objectives[1]

				if string.find(s_ObjectiveName:lower(), "interact") ~= nil and string.find(s_ObjectiveName:lower(), "mcom") ~= nil then
					local s_Fields = s_ObjectiveName:split(" ")
					local s_Index = nil
					if #s_Fields > 1 then
						s_Index = tonumber(s_Fields[2])
					end
					-- add to list of mcoms
					if s_Index then
						self._McomPositions[s_Index] = s_PathWaypoint.Position
					end
				end
			end
		end
		-- No paths to the MCOMs and no MCOM-zones (a new level): the MCOMs of the engine, numbered by their order.
		local s_McomZones = false
		for _, l_Zone in pairs(m_NavZones:GetZones()) do
			s_McomZones = s_McomZones or l_Zone.Kind == 'mcom'
		end
		if next(self._McomPositions) == nil and not s_McomZones then
			self:_NumberEngineMcoms()
		end
		-- Without the path to arm it: the middle of its zone.
		for l_Name, l_Zone in pairs(m_NavZones:GetZones()) do
			local s_Index = l_Zone.Kind == 'mcom' and tonumber(l_Name:match('^mcom (%d+)$')) or nil
			if s_Index ~= nil and self._McomPositions[s_Index] == nil then
				self._McomPositions[s_Index] = l_Zone.Center
			end
		end
	end

	self:_InitFlagTeams()
	self:_UpdateValidObjectives()
end

---Whether a waypoint of the path is the action to arm an MCOM.
---@param p_PathIndex integer
---@return boolean
function GameDirector:_HasMcomAction(p_PathIndex)
	local s_Waypoints = m_NodeCollection:Get(nil, p_PathIndex) or {}
	for l_Index = 1, #s_Waypoints do
		local l_Action = s_Waypoints[l_Index].Data and s_Waypoints[l_Index].Data.Action
		if type(l_Action) == 'table' and l_Action.type == 'mcom' then
			return true
		end
	end
	return false
end

---Builds the objectives anew after their paths changed during the round (e.g. by the debug-server). Keeps the rush
---stage and what is known about the objectives that still exist.
function GameDirector:ReloadObjectives()
	local s_Known = {}
	for l_Index = 1, #self.m_AllObjectives do
		local l_Objective = self.m_AllObjectives[l_Index]
		s_Known[l_Objective.name] = {
			team = l_Objective.team,
			isAttacked = l_Objective.isAttacked,
			destroyed = l_Objective.destroyed,
			position = l_Objective.position,
			-- Vehicle-objectives are switched on while their vehicle is there (_SetVehicleObjectiveState).
			active = l_Objective.isEnterVehiclePath and l_Objective.active or nil,
		}
	end

	self.m_Translations = {}
	self.m_ObjectivePositions = {}
	self.m_Mcoms = {}
	self.m_McomTries = {}
	-- Vehicles that got stuck with a bot driving ("vehicle <id>" -> { Position, Time }): no objective for a while.
	self.m_StuckVehicles = {}
	-- Health of the vehicles bots drove, and which ones their driver repairs (NoteVehicleHealth, SetRepairedBy).
	self.m_VehicleHealth = {}
	self.m_RepairedVehicles = {}
	-- _InitObjectives counts the stage up outside of conquest (_UpdateValidObjectives), as at the start of the round.
	if not Globals.IsConquest then
		self.m_RushStageCounter = self.m_RushStageCounter - 1
	end
	self:_InitObjectives()

	for l_Index = 1, #self.m_AllObjectives do
		local l_Objective = self.m_AllObjectives[l_Index]
		local s_Old = s_Known[l_Objective.name]
		if s_Old ~= nil then
			for l_Key, l_Value in pairs(s_Old) do
				l_Objective[l_Key] = l_Value
			end
		end
	end
end

function GameDirector:_InitFlagTeams()
	self._AllCapturePoints = {}
	self._AllBases = {}
	if not Globals.IsConquest then -- Valid for all Conquest-types. Rush has no capture points.
		return
	end

	local s_Iterator = EntityManager:GetIterator('ServerCapturePointEntity')
	local s_Entity = s_Iterator:Next()

	while s_Entity ~= nil do
		s_Entity = CapturePointEntity(s_Entity)

		if not m_Utilities:IsHq(s_Entity) then
			self._AllCapturePoints[#self._AllCapturePoints + 1] = s_Entity
		else
			self._AllBases[#self._AllBases + 1] = s_Entity
		end

		s_Entity = s_Iterator:Next()
	end

	-- Some levels have the capture points of several modes in one layer, with the same names (XP3_Alborz: two "C").
	-- An owned one is of the running mode: those first, they give the objective its position and team. Else the
	-- first one of the engine.
	local s_Owned = {}
	local s_Neutral = {}
	for l_Index = 1, #self._AllCapturePoints do
		local l_CapturePoint = self._AllCapturePoints[l_Index]
		local s_List = l_CapturePoint.team ~= TeamId.TeamNeutral and s_Owned or s_Neutral
		s_List[#s_List + 1] = l_CapturePoint
	end
	for l_Index = 1, #s_Neutral do
		s_Owned[#s_Owned + 1] = s_Neutral[l_Index]
	end
	self._AllCapturePoints = s_Owned
	local s_Done = {}

	for l_Index = 1, #self._AllCapturePoints do
		local s_CapturePoint = self._AllCapturePoints[l_Index]

		local s_ObjectiveName = self:_TranslateObjective(s_CapturePoint.transform.trans:Clone(), s_CapturePoint.name)
		if s_ObjectiveName ~= "" and not s_Done[s_ObjectiveName] then
			s_Done[s_ObjectiveName] = true
			local s_Objective = self:_GetObjectiveObject(s_ObjectiveName)

			---@diagnostic disable-next-line: need-check-nil
			if not s_Objective.isBase then
				self:_UpdateObjective(s_ObjectiveName, {
					team = s_CapturePoint.team,
					isAttacked = s_CapturePoint.isAttacked
				})
			end
		end
	end
end

function GameDirector:_UpdateValidObjectives()
	if Globals.IsConquest then -- Nothing to do in conquest.
		return
	end

	self.m_RushStageCounter = self.m_RushStageCounter + 1

	if Globals.IsRush then
		local s_McomIndexA = -1
		local s_McomIndexB = -1
		if Globals.IsSquadRush then
			s_McomIndexA = self.m_RushStageCounter
		else -- Rush-Large.
			s_McomIndexA = (self.m_RushStageCounter * 2) - 1
			s_McomIndexB = self.m_RushStageCounter * 2
		end

		for l_Index = 1, #self.m_AllObjectives do
			local l_Objective = self.m_AllObjectives[l_Index]
			local s_Fields = l_Objective.name:split(" ")
			local s_Active = false
			local s_SubObjective = false

			if l_Objective.isSpawnPath or l_Objective.isEnterVehiclePath then
				goto continue_objective_loop
			end

			if not l_Objective.isBase then
				if #s_Fields > 1 then
					local s_Index = tonumber(s_Fields[2])
					if s_Index == s_McomIndexA or s_Index == s_McomIndexB then
						s_Active = true
					end

					if #s_Fields > 2 then -- "MCOM N interact".
						s_SubObjective = true
					end
				end
			else
				if #s_Fields > 2 then
					local s_Index = tonumber(s_Fields[3])

					if s_Index == self.m_RushStageCounter then
						s_Active = true
					end
				end
			end

			l_Objective.active = s_Active
			l_Objective.subObjective = s_SubObjective
			::continue_objective_loop::
		end
	end
end

---@param p_Position Vec3
---@param p_Value boolean
---@return table|nil
function GameDirector:_SetVehicleObjectiveState(p_Position, p_Value)
	local s_Paths = m_NodeCollection:GetPaths()

	if s_Paths == nil then
		return
	end

	local s_ClosestDistance = 10
	local s_ClosestVehicleEnterObjective = nil

	for _, l_Waypoints in pairs(s_Paths) do
		if l_Waypoints[1] ~= nil and l_Waypoints[1].Data ~= nil and l_Waypoints[1].Data.Objectives ~= nil and
			#l_Waypoints[1].Data.Objectives == 1 then
			local s_ObjectiveObject = self:_GetObjectiveObject(l_Waypoints[1].Data.Objectives[1])

			if s_ObjectiveObject ~= nil and s_ObjectiveObject.active ~= p_Value and s_ObjectiveObject.isEnterVehiclePath then -- Only check disabled objectives.
				-- Check position of first and last node.
				local s_FirstNode = l_Waypoints[1]
				local s_LastNode = l_Waypoints[#l_Waypoints]
				local s_TempDistanceFirst = s_FirstNode.Position:Distance(p_Position)
				local s_TempDistanceLast = s_LastNode.Position:Distance(p_Position)
				local s_CloserDistance = s_TempDistanceFirst

				if s_TempDistanceLast < s_TempDistanceFirst then
					s_CloserDistance = s_TempDistanceLast
				end

				if s_CloserDistance < s_ClosestDistance then
					s_ClosestDistance = s_CloserDistance
					s_ClosestVehicleEnterObjective = s_ObjectiveObject
				end
			end
		end
	end

	if s_ClosestVehicleEnterObjective ~= nil then
		s_ClosestVehicleEnterObjective.active = p_Value
	end

	return s_ClosestVehicleEnterObjective
end

---The ways to vehicles lead somewhere only while a vehicle with a free seat stands at their action-node, where the bot
---gets in (Bot:_EnterVehicle, also while its driver waits for passengers). Switched on and off by the events as well
---(_SetVehicleObjectiveState), but a vehicle also leaves without one (driven off after the wait for passengers was
---aborted, taken by the enemy, abandoned): bots got sent to empty places, failed to enter and walked back and forth.
function GameDirector:_RefreshVehicleObjectives()
	if m_NavZones:GetMesh() ~= nil then
		self:_RefreshVehicleEntities()
		return
	end
	local s_Free = {}
	local s_Iterator = EntityManager:GetIterator('ServerVehicleEntity')
	local s_Entity = s_Iterator:Next()
	while s_Entity ~= nil do
		local s_Vehicle = ControllableEntity(s_Entity)
		for l_Seat = 0, s_Vehicle.entryCount - 1 do
			if s_Vehicle:GetPlayerInEntry(l_Seat) == nil then
				s_Free[#s_Free + 1] = s_Vehicle.transform.trans
				break
			end
		end
		s_Entity = s_Iterator:Next()
	end

	local s_Known = m_NodeCollection:GetKnownObjectives()
	for l_Index = 1, #self.m_AllObjectives do
		local l_Objective = self.m_AllObjectives[l_Index]
		if l_Objective.isEnterVehiclePath and not l_Objective.isSpawnPath and not l_Objective.destroyed then
			local s_There = false
			local s_Paths = s_Known[l_Objective.name] or {}
			for l_PathIndex = 1, #s_Paths do
				local s_Node = self:_VehicleActionNode(s_Paths[l_PathIndex])
				for l_Free = 1, #s_Free do
					if s_Node ~= nil and s_Node.Position:Distance(s_Free[l_Free]) < Registry.VEHICLES.MIN_DISTANCE_VEHICLE_ENTER then
						s_There = true
						break
					end
				end
				if s_There then
					break
				end
			end
			l_Objective.active = s_There
		end
	end

	-- Bots on foot sent to a vehicle that is gone: something else to do (else they walk its way back and forth).
	local s_Bots = g_BotManager:GetBots()
	for l_Index = 1, #s_Bots do
		local l_Bot = s_Bots[l_Index]
		if l_Bot.m_Player.soldier ~= nil and l_Bot.m_ActiveVehicle == nil then
			local s_Objective = self:_GetObjectiveObject(l_Bot:GetObjective())
			if s_Objective ~= nil and s_Objective.isEnterVehiclePath and not s_Objective.isSpawnPath
				and not s_Objective.active and self:GetReservedVehicle(l_Bot) == nil then
				l_Bot:SetObjective('')
			end
		end
	end
end

-- A vehicle faster than this (m/s) is driven: no objective for bots on foot.
local VEHICLE_PARKED_SPEED = 2.0

---The team that may take the vehicle: the one of its passengers, else its own (the team of its spawn), else both.
---@param p_Entity ControllableEntity
---@return TeamId|integer
local function _VehicleTeam(p_Entity)
	for l_Seat = 0, p_Entity.entryCount - 1 do
		local s_Player = p_Entity:GetPlayerInEntry(l_Seat)
		if s_Player ~= nil then
			return s_Player.teamId
		end
	end
	if p_Entity.teamId == TeamId.Team1 or p_Entity.teamId == TeamId.Team2 then
		return p_Entity.teamId
	end
	if p_Entity.defaultTeamId == TeamId.Team1 or p_Entity.defaultTeamId == TeamId.Team2 then
		return p_Entity.defaultTeamId
	end
	return nil
end

-- A vehicle stands this close to the vehicle-spawn of the engine it spawned at.
local VEHICLE_SPAWN_RANGE = 10.0

---The team of the vehicle-spawn of the engine at the position (where a vehicle spawned): the team of its data, else
---of the entity. Also right for rush, where the vehicles of a stage spawn without a team. nil if there is none.
---@param p_Position Vec3
---@return TeamId|integer|nil
function GameDirector:_VehicleSpawnTeam(p_Position)
	local s_Best = nil
	local s_BestDistance = VEHICLE_SPAWN_RANGE
	local s_Iterator = EntityManager:GetIterator('ServerVehicleSpawnEntity')
	local s_Entity = s_Iterator:Next()
	while s_Entity ~= nil do
		local s_Spawn = SpawnEntity(s_Entity)
		local s_Distance = s_Spawn.transform.trans:Distance(p_Position)
		if s_Distance < s_BestDistance then
			local s_Team = nil
			if s_Entity.data ~= nil and s_Entity.data:Is('VehicleSpawnReferenceObjectData') then
				s_Team = VehicleSpawnReferenceObjectData(s_Entity.data).team
			end
			if s_Team ~= TeamId.Team1 and s_Team ~= TeamId.Team2 then
				s_Team = s_Spawn.teamId
			end
			if s_Team == TeamId.Team1 or s_Team == TeamId.Team2 then
				s_Best = s_Team
				s_BestDistance = s_Distance
			end
		end
		s_Entity = s_Iterator:Next()
	end
	return s_Best
end

---The spawn of the game that puts soldiers of the team right into the vehicle at the position: a soldier spawn with the
---vehicle-spawn on its bus (XP3_Alborz: the helicopters on their pads 130-700 m from the HQ, no bot ever got to them on
---foot). The vehicle is one of the base then, bots spawn into it while that spawn is on (GetSpawnableVehicle: not while
---the level loads, at a capture point only while the team holds it, XP5 dirt bikes).
---@param p_Position Vec3
---@param p_Team TeamId|integer
---@return Entity|nil
function GameDirector:_SpawnInVehicle(p_Position, p_Team)
	local s_Iterator = EntityManager:GetIterator('ServerCharacterSpawnEntity')
	local s_Entity = s_Iterator:Next()
	while s_Entity ~= nil do
		local s_Team = _SpawnTeam(s_Entity)
		local s_Bus = s_Entity.bus
		if s_Team == p_Team and s_Bus ~= nil then
			for l_Index = 1, #s_Bus.entities do
				local l_Entity = s_Bus.entities[l_Index]
				if l_Entity:Is('ServerVehicleSpawnEntity')
					and SpawnEntity(l_Entity).transform.trans:Distance(p_Position) <= VEHICLE_SPAWN_RANGE then
					return s_Entity
				end
			end
		end
		s_Entity = s_Iterator:Next()
	end
	return nil
end

---Whether the position is in a base of the team: an HQ of the team within VEHICLE_HQ_RANGE, without HQs (rush) a spawn
---of the team within VEHICLE_SPAWN_POINT_RANGE (SpawnPoints).
---@param p_Position Vec3
---@param p_Team TeamId|integer
---@return boolean
function GameDirector:_IsInBase(p_Position, p_Team)
	local s_Bases = self._AllBases or {}
	for l_Index = 1, #s_Bases do
		local l_Hq = s_Bases[l_Index]
		local s_Ok, s_Distance = pcall(function() return l_Hq.transform.trans:Distance(p_Position) end)
		if s_Ok and s_Distance <= VEHICLE_HQ_RANGE and l_Hq.team == p_Team then
			return true
		end
	end
	if #s_Bases > 0 then
		return false
	end
	-- Rush: a spawn of the team in the layers of the mode close by (the bases of the stages).
	local _, s_Distance = m_SpawnPoints:Closest(p_Position, p_Team)
	return s_Distance <= VEHICLE_SPAWN_POINT_RANGE
end

-- An empty vehicle belongs to the owner of the HQ or capture point this close (conquest), of the base this close (rush).
local VEHICLE_OWNER_RANGE = 80.0
local VEHICLE_BASE_RANGE = 150.0

---The team an empty vehicle without a team of its own belongs to: the one of the closest HQ or capture point (it
---spawned there), in rush of the closest base. Else any team may take it (TeamNeutral), as in the game.
---@param p_Position Vec3
---@return TeamId|integer
function GameDirector:_VehicleOwner(p_Position)
	local s_Best = nil
	local s_BestDistance = VEHICLE_OWNER_RANGE
	for _, l_List in ipairs({ self._AllBases or {}, self._AllCapturePoints or {} }) do
		for l_Index = 1, #l_List do
			local l_CapturePoint = l_List[l_Index]
			local s_Ok, s_Distance = pcall(function() return l_CapturePoint.transform.trans:Distance(p_Position) end)
			if s_Ok and s_Distance < s_BestDistance and l_CapturePoint.team ~= TeamId.TeamNeutral then
				s_Best = l_CapturePoint.team
				s_BestDistance = s_Distance
			end
		end
	end
	if s_Best == nil and Globals.IsRush then
		s_BestDistance = VEHICLE_BASE_RANGE
		for l_Index = 1, #self.m_AllObjectives do
			local l_Objective = self.m_AllObjectives[l_Index]
			local s_Position = l_Objective.isBase and self:_GetObjectivePosition(l_Objective.name) or nil
			if s_Position ~= nil and s_Position:Distance(p_Position) < s_BestDistance then
				s_Best = l_Objective.team
				s_BestDistance = s_Position:Distance(p_Position)
			end
		end
	end
	return s_Best or TeamId.TeamNeutral
end

---Whether the vehicle got stuck with a bot driving it a short while ago and still stands there: no bot gets in, also
---not when it spawns or passes by (MP_017: an AMTRAC in the canal below the quay, six crews in a row got in and out into
---the water).
---@param p_Entity ControllableEntity
---@return boolean
function GameDirector:IsStuckVehicle(p_Entity)
	return self:_IsStuckVehicle('vehicle ' .. tostring(p_Entity.instanceId), p_Entity.transform.trans)
end

---@param p_Name string "vehicle <id>"
---@param p_Position Vec3
---@return boolean
function GameDirector:_IsStuckVehicle(p_Name, p_Position)
	local s_Stuck = self.m_StuckVehicles[p_Name]
	if s_Stuck == nil then
		return false
	end
	if SharedUtils:GetTime() - s_Stuck.Time > (s_Stuck.Arrived and LEFT_VEHICLE_TIME or STUCK_VEHICLE_TIME) or s_Stuck.Position:Distance(p_Position) > STUCK_VEHICLE_MOVED then
		self.m_StuckVehicles[p_Name] = nil
		return false
	end
	return true
end

---A vehicle its crew left because it was stuck burns down once it stood there empty for a while: off the road, and a new one
---spawns at the base.
---@param p_Entity ControllableEntity
---@param p_Name string "vehicle <id>"
function GameDirector:_BurnStuckVehicle(p_Entity, p_Name)
	local s_Position = p_Entity.transform.trans
	if not self:_IsStuckVehicle(p_Name, s_Position) then
		return
	end
	local s_Stuck = self.m_StuckVehicles[p_Name]
	if s_Stuck.Arrived then
		return
	end
	local s_Now = SharedUtils:GetTime()
	for l_Seat = 0, p_Entity.entryCount - 1 do
		if p_Entity:GetPlayerInEntry(l_Seat) ~= nil then
			s_Stuck.EmptySince = nil
			return
		end
	end
	s_Stuck.EmptySince = s_Stuck.EmptySince or s_Now
	if s_Now - (s_Stuck.BurnsSince or s_Stuck.EmptySince) < STUCK_VEHICLE_EMPTY_TIME then
		return
	end
	local s_Players = PlayerManager:GetPlayers()
	for l_Index = 1, #s_Players do
		local l_Player = s_Players[l_Index]
		if l_Player.soldier ~= nil and not m_Utilities:isBot(l_Player)
			and l_Player.soldier.worldTransform.trans:Distance(s_Position) < STUCK_VEHICLE_PLAYER_RANGE then
			return
		end
	end
	local s_Health = PhysicsEntity(p_Entity).internalHealth
	local s_Known = self.m_VehicleHealth[p_Entity.instanceId]
	local s_Damage = s_Health
	if s_Stuck.BurnsSince == nil then
		s_Damage = s_Health - (s_Known ~= nil and s_Known.Full or s_Health) * STUCK_VEHICLE_BURNS_FROM
	end
	s_Stuck.BurnsSince = s_Now
	if s_Damage > 0.0 then
		m_Vehicles:Damage(p_Entity, s_Damage)
	end
	if m_DebugBridge.m_Enabled then
		m_DebugBridge:Event('vehicle_burnt', { vehicle = p_Name, pos = { s_Position.x, s_Position.y, s_Position.z } })
	end
end

---Levels with a mesh: every vehicle is an objective of its own ("vehicle <id>", isVehicleEntity), active while it
---stands still with a free seat. The bots walk over the mesh to it and get in there (BotZoneMovement), no paths with
---actions needed. Not the stationary weapons and gadgets (AABots, beacons).
function GameDirector:_RefreshVehicleEntities()
	local s_Seen = {}
	local s_Iterator = EntityManager:GetIterator('ServerVehicleEntity')
	local s_Entity = s_Iterator:Next()
	while s_Entity ~= nil do
		local s_Vehicle = ControllableEntity(s_Entity)
		local s_Data = m_Vehicles:GetVehicleByEntity(s_Vehicle)
		-- No launchers (TOW, Kornet): a bot in one shoots at little and is out of the fight.
		if s_Data ~= nil and not m_Vehicles:IsVehicleType(s_Data, VehicleTypes.StationaryAA)
			and not m_Vehicles:IsVehicleType(s_Data, VehicleTypes.StationaryLauncher)
			and not m_Vehicles:IsVehicleType(s_Data, VehicleTypes.Gadgets)
			and not m_Vehicles:IsVehicleType(s_Data, VehicleTypes.MavBot)
			and not m_Vehicles:IsGunship(s_Data) then
			local s_Name = 'vehicle ' .. tostring(s_Vehicle.instanceId)
			s_Seen[s_Name] = true
			local s_Objective = self.m_VehicleObjectives[s_Name]
			if s_Objective == nil then
				s_Objective = {
					name = s_Name,
					team = TeamId.TeamNeutral,
					position = nil,
					isAttacked = false,
					isBase = false,
					isSpawnPath = false,
					isEnterVehiclePath = true,
					isEnterAirVehiclePath = m_Vehicles:IsAirVehicle(s_Data),
					isEnterJetPath = m_Vehicles:IsVehicleType(s_Data, VehicleTypes.Plane),
					isBeaconPath = false,
					isVehicleEntity = true,
					canBeCaptured = false,
					destroyed = false,
					active = false,
					subObjective = false,
					assigned = {},
				}
				self.m_VehicleObjectives[s_Name] = s_Objective
				self.m_AllObjectives[#self.m_AllObjectives + 1] = s_Objective
			end
			s_Objective.entity = s_Vehicle
			s_Objective.position = s_Vehicle.transform.trans:Clone()
			s_Objective.team = _VehicleTeam(s_Vehicle) or self.m_VehicleSpawnTeams[s_Vehicle.instanceId]
				or self:_VehicleOwner(s_Objective.position)
			-- Only seats a bot may take (Bot:_EnterVehicleEntity): else the bots walk to it and don't get in. As many bots
			-- as seats: driver and passengers (the driver waits for them, Config.VehicleWaitForPassengersTime).
			s_Objective.seats = m_Vehicles:FreeBotSeats(s_Vehicle, s_Data)
			self:_BurnStuckVehicle(s_Vehicle, s_Name)
			s_Objective.active = s_Objective.seats > 0 and self:HasVehicleWay(s_Data, s_Vehicle)
				and PhysicsEntity(s_Vehicle).velocity.magnitude < VEHICLE_PARKED_SPEED
				and not self:_IsStuckVehicle(s_Name, s_Objective.position)
		end
		s_Entity = s_Iterator:Next()
	end

	-- Gone (destroyed, unspawned): no objective anymore.
	for l_Index = #self.m_AllObjectives, 1, -1 do
		local l_Objective = self.m_AllObjectives[l_Index]
		if l_Objective.isVehicleEntity and not s_Seen[l_Objective.name] then
			l_Objective.active = false
			l_Objective.destroyed = true
			l_Objective.entity = nil
			self.m_VehicleObjectives[l_Objective.name] = nil
			self.m_VehicleSpawnTeams[tonumber(l_Objective.name:sub(9)) or -1] = nil
			self.m_StuckVehicles[l_Objective.name] = nil
			if g_NavRoutes ~= nil then
				g_NavRoutes:Forget(l_Objective.name)
			end
			table.remove(self.m_AllObjectives, l_Index)
		end
	end

	-- Bots on foot sent to a vehicle that is gone or taken: something else to do.
	local s_Bots = g_BotManager:GetBots()
	for l_Index = 1, #s_Bots do
		local l_Bot = s_Bots[l_Index]
		if l_Bot.m_Player.soldier ~= nil and l_Bot.m_ActiveVehicle == nil then
			local s_Name = l_Bot:GetObjective()
			local s_Objective = s_Name ~= nil and s_Name:sub(1, 8) == 'vehicle ' and self:_GetObjectiveObject(s_Name) or nil
			if s_Name ~= nil and s_Name:sub(1, 8) == 'vehicle ' and (s_Objective == nil or (s_Objective.isVehicleEntity
				and not s_Objective.active and self:GetReservedVehicle(l_Bot) == nil)) then
				l_Bot:SetObjective('')
			end
		end
	end
end

---Where a bot on the mesh does what its objective asks for, without a path: get into the vehicle (Kind "vehicle",
---Entity), arm or disarm the MCOM (Kind "mcom", objective "mcom N interact": Zone of the MCOM, Position of the MCOM to
---look at, Stand where to stand if known, Yaw). nil for other objectives.
---@param p_Objective string|nil
---@return table|nil
function GameDirector:GetActionTarget(p_Objective)
	local s_Objective = p_Objective ~= nil and p_Objective ~= '' and self:_GetObjectiveObject(p_Objective) or nil
	if s_Objective == nil then
		return nil
	end
	if s_Objective.isVehicleEntity then
		if s_Objective.entity == nil or s_Objective.position == nil then
			return nil
		end
		return { Kind = 'vehicle', Position = s_Objective.position, Entity = s_Objective.entity }
	end
	if s_Objective.isFlag then
		local s_Flag, s_Stand = self:GetFlag(s_Objective.name)
		return s_Flag ~= nil and { Kind = 'flag', Position = s_Stand and s_Flag.Stand or s_Flag.Position, Flag = s_Flag,
			AtStand = s_Stand } or nil
	end
	if s_Objective.subObjective then
		local s_Parent = self:_GetObjectiveFromSubObj(s_Objective.name)
		local s_Zone = s_Parent ~= nil and m_NavZones:GetZone(s_Parent) or nil
		if s_Zone == nil then
			return nil
		end
		local s_Mcom = self:GetMcom(s_Parent)
		if s_Mcom == nil then
			return nil
		end
		local s_Stand = s_Mcom.Stand
		if s_Stand == nil and s_Mcom.Stands ~= nil and #s_Mcom.Stands > 0 then
			-- Without a recorded spot: the free spots around it in turn, the next one after each try that failed.
			s_Stand = s_Mcom.Stands[(self.m_McomTries[s_Parent] or 0) % #s_Mcom.Stands + 1]
		end
		return { Kind = 'mcom', Zone = s_Zone, Position = s_Mcom.Position, Stand = s_Stand, Yaw = s_Mcom.Yaw, Aim = s_Mcom.Aim }
	end
	return nil
end

-- Metres in front of a recorded action-node where the MCOM is (the node is where the soldier stands to arm it).
local MCOM_IN_FRONT = 1.0
-- An MCOM of the engine this close to the middle of the zone of "mcom N" is that MCOM.
local MCOM_ENGINE_MATCH = 15.0
-- The middle of the zone this far from the MCOM of the engine (horizontal metres): a spot a soldier armed it from.
local MCOM_RECORDED_MIN = 0.4
local MCOM_RECORDED_MAX = 2.0

---Where the MCOM ("mcom N") is: Position (to walk up to and look at), and from a recorded path "mcom N interact" Stand
---(the action-node, where the soldier stood) and Yaw. From the MCOMs of the engine (_FindEngineMcoms), else the path,
---else the middle of its zone.
---@param p_Name string
---@return { Position: Vec3, Stand: Vec3|nil, Yaw: number|nil }|nil
function GameDirector:GetMcom(p_Name)
	local s_Known = self.m_Mcoms[p_Name]
	if s_Known ~= nil then
		return s_Known or nil
	end
	s_Known = false
	local s_Zone = m_NavZones:GetZone(p_Name)
	local s_Engine = nil
	if s_Zone ~= nil then
		local s_Best = MCOM_ENGINE_MATCH
		for _, l_Position in ipairs(self:_FindEngineMcoms()) do
			local s_Distance = l_Position:Distance(s_Zone.Center)
			if s_Distance < s_Best then
				s_Best = s_Distance
				s_Engine = l_Position
			end
		end
	end
	local s_Paths = m_NodeCollection:GetKnownObjectives()[p_Name .. ' interact'] or {}
	for l_Index = 1, #s_Paths do
		local s_Waypoints = m_NodeCollection:Get(nil, s_Paths[l_Index]) or {}
		for l_Node = 1, #s_Waypoints do
			local l_Action = s_Waypoints[l_Node].Data and s_Waypoints[l_Node].Data.Action
			if l_Action ~= nil and l_Action.type == 'mcom' and l_Action.yaw ~= nil then
				local s_Stand = s_Waypoints[l_Node].Position
				local s_Front = s_Stand + Vec3(-math.sin(l_Action.yaw), 0.0, math.cos(l_Action.yaw)) * MCOM_IN_FRONT
				s_Known = { Position = s_Engine or s_Front, Stand = s_Stand, Yaw = l_Action.yaw, Aim = s_Engine }
				break
			end
		end
		if s_Known then
			break
		end
	end
	if not s_Known and (s_Engine ~= nil or s_Zone ~= nil) then
		s_Known = { Position = s_Engine or s_Zone.Center, Aim = s_Engine }
		if s_Engine ~= nil then
			s_Known.Stands = self:_McomStands(s_Engine)
			-- The middle of the zone is where the soldier stood who recorded the path to arm it (the census measured the
			-- zone there, the path is trimmed now): the spot that works first, then the free ones around it in turn
			-- (XP3_Desert MCOM 2: none of those worked, nobody armed it).
			local s_DeltaX = s_Zone.Center.x - s_Engine.x
			local s_DeltaZ = s_Zone.Center.z - s_Engine.z
			local s_Apart = math.sqrt(s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ)
			if s_Apart >= MCOM_RECORDED_MIN and s_Apart <= MCOM_RECORDED_MAX then
				table.insert(s_Known.Stands, 1, s_Zone.Center:Clone())
			end
		end
	end
	self.m_Mcoms[p_Name] = s_Known
	return s_Known or nil
end

-- Spots to arm an MCOM from without a recorded one: this far from its interaction point, in MCOM_STAND_DIRECTIONS
-- directions, free at chest height towards it and with ground below.
local MCOM_STAND_DISTANCE = 1.0
local MCOM_STAND_DIRECTIONS = 8

---The free spots around an MCOM (rays), by their angle: the bots try them in turn (McomTryFailed).
---@param p_Position Vec3 the interaction point of the engine
---@return Vec3[]
function GameDirector:_McomStands(p_Position)
	local s_Flags = RayCastFlags.DontCheckCharacter | RayCastFlags.DontCheckRagdoll | RayCastFlags.DontCheckWater
	---@cast s_Flags RayCastFlags
	local s_Result = {}
	local s_From = p_Position + Vec3(0.0, 1.0, 0.0)
	for l_Index = 0, MCOM_STAND_DIRECTIONS - 1 do
		local s_Angle = l_Index * 2 * math.pi / MCOM_STAND_DIRECTIONS
		local s_Spot = p_Position + Vec3(math.cos(s_Angle), 0.0, math.sin(s_Angle)) * MCOM_STAND_DISTANCE
		local s_Blocked = RaycastManager:CollisionRaycast(s_From, s_Spot + Vec3(0.0, 1.0, 0.0), 1, 0, s_Flags)[1]
		local s_Ground = RaycastManager:CollisionRaycast(s_Spot + Vec3(0.0, 1.0, 0.0), s_Spot - Vec3(0.0, 1.5, 0.0), 1, 0,
			s_Flags)[1]
		if s_Blocked == nil and s_Ground ~= nil then
			s_Result[#s_Result + 1] = s_Ground.position
		end
	end
	return s_Result
end

---A bot didn't get the MCOM armed or disarmed from where it was: the next bot tries the next free spot around it.
---@param p_Name string "mcom N"
function GameDirector:McomTryFailed(p_Name)
	self.m_McomTries[p_Name] = (self.m_McomTries[p_Name] or 0) + 1
end

-- Two interactions this close are the same MCOM (one per team).
local MCOM_SAME = 1.0
-- An MCOM is close to the waypoints players recorded; the level also has interactions far off (other layouts, dummies).
local MCOM_NEAR_WAYPOINTS = 40.0
-- A level without waypoints yet: an MCOM is this close to a spawn of the mode (horizontal, vertical metres). The
-- dummies are far off (MP_012 Squad Rush: 450 m under the ground, 600 m outside of the level).
local MCOM_NEAR_SPAWN = 120.0
local MCOM_NEAR_SPAWN_HEIGHT = 25.0

---Whether an interaction of the engine is an MCOM of the level: close to the waypoints, or to an MCOM-zone of the mesh
---(the paths are trimmed there), or to a spawn-zone of the mode (a new level, paths recorded by bots).
---@param p_Position Vec3
---@return boolean
function GameDirector:_NearWaypointsOrMcomZone(p_Position)
	for _, l_Zone in pairs(m_NavZones:GetZones()) do
		if l_Zone.Kind == 'mcom' and l_Zone.Center:Distance(p_Position) < MCOM_NEAR_WAYPOINTS then
			return true
		end
	end
	local s_Node = self:FindClosestPath(p_Position, false, true, nil, 1)
	if s_Node ~= nil and s_Node.Position:Distance(p_Position) < MCOM_NEAR_WAYPOINTS then
		return true
	end
	-- Paths recorded by bots end at the mesh of the spawns, farther from the MCOMs.
	return self:_NearSpawnZone(p_Position, MCOM_NEAR_SPAWN_HEIGHT) and self:_HasGroundAround(p_Position)
end

-- A spawn of the attackers can be high above its zone (XP1_001 Squad Rush: 27 m, on a roof).
local MCOM_SPAWN_ZONE_HEIGHT = 60.0

---Whether the position is close to a spawn-zone with mesh. Only those: the levels of Back to Karkand have spawns and the
---MCOMs of other layouts high up in the air (XP1_002: 570 m), no ground there.
---@param p_Position Vec3
---@param p_Height number vertical metres
---@return boolean
function GameDirector:_NearSpawnZone(p_Position, p_Height)
	for _, l_Zone in pairs(m_NavZones:GetZones()) do
		local s_DeltaX = l_Zone.Center.x - p_Position.x
		local s_DeltaZ = l_Zone.Center.z - p_Position.z
		if (l_Zone.Kind == 'base' or l_Zone.Kind == 'spawn') and #l_Zone.Inside > 0
			and math.sqrt(s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ) < MCOM_NEAR_SPAWN
			and math.abs(l_Zone.Center.y - p_Position.y) < p_Height then
			return true
		end
	end
	return false
end

-- An MCOM stands on the ground: of MCOM_GROUND_SPOTS spots this far around it, at least MCOM_GROUND_MIN have ground
-- below. The ones of other layouts are stored in rows in the air (MP_013: six at the height of the summit, 14 and 55 m
-- apart).
local MCOM_GROUND_DISTANCE = 2.5
local MCOM_GROUND_SPOTS = 8
local MCOM_GROUND_MIN = 4

---@param p_Position Vec3
---@return boolean
function GameDirector:_HasGroundAround(p_Position)
	local s_Flags = RayCastFlags.DontCheckCharacter | RayCastFlags.DontCheckRagdoll | RayCastFlags.DontCheckWater
	---@cast s_Flags RayCastFlags
	local s_Grounded = 0
	for l_Index = 0, MCOM_GROUND_SPOTS - 1 do
		local s_Angle = l_Index * 2 * math.pi / MCOM_GROUND_SPOTS
		local s_Spot = p_Position + Vec3(math.cos(s_Angle), 0.0, math.sin(s_Angle)) * MCOM_GROUND_DISTANCE
		if RaycastManager:CollisionRaycast(s_Spot + Vec3(0.0, 1.0, 0.0), s_Spot - Vec3(0.0, 2.5, 0.0), 1, 0,
				s_Flags)[1] ~= nil then
			s_Grounded = s_Grounded + 1
		end
	end
	return s_Grounded >= MCOM_GROUND_MIN
end

---The positions of the MCOMs of the engine (its interactions, GameInteractionEntityData, ~1 m from where a soldier
---arms it), once per level. Only the ones close to the waypoints or to an MCOM-zone.
---@return Vec3[]
function GameDirector:_FindEngineMcoms()
	if self.m_EngineMcoms ~= nil then
		return self.m_EngineMcoms
	end
	self.m_EngineMcoms = {}
	if not Globals.IsRush then
		return self.m_EngineMcoms
	end
	local s_Iterator = EntityManager:GetIterator('ServerInteractionEntity')
	local s_Entity = s_Iterator:Next()
	while s_Entity ~= nil do
		if s_Entity.data ~= nil and s_Entity.data:Is('GameInteractionEntityData') then
			-- Where the census found them (MapCensus _DumpEntity), else as a spatial entity.
			local s_Ok, s_Position = pcall(function() return s_Entity.computedWorldTransform.trans:Clone() end)
			if not s_Ok or s_Position == nil then
				s_Ok, s_Position = pcall(function() return SpatialEntity(s_Entity).transform.trans:Clone() end)
				s_Position = s_Ok and s_Position or nil
			end
			local s_Known = false
			for _, l_Position in ipairs(self.m_EngineMcoms) do
				if s_Position ~= nil and l_Position:Distance(s_Position) < MCOM_SAME then
					s_Known = true
					break
				end
			end
			if s_Position ~= nil and not s_Known and self:_NearWaypointsOrMcomZone(s_Position) then
				self.m_EngineMcoms[#self.m_EngineMcoms + 1] = s_Position
			end
		end
		s_Entity = s_Iterator:Next()
	end
	m_Logger:Write(#self.m_EngineMcoms .. " MCOMs of the engine")
	return self.m_EngineMcoms
end

---The MCOMs of the engine by the stages of the spawn layers ("layer1_base1_sr"): the ones of stage N (one in squad
---rush, else two) are the closest to where the defenders spawn in stage N. The level can have more interactions than
---MCOMs of the mode (MP_012 Squad Rush: one of rush in the deployment of the attackers): those get no number.
---@param p_Mcoms Vec3[]
---@return boolean false without spawns of stages (numbered from the attackers' spawn then)
function GameDirector:_NumberMcomsByStages(p_Mcoms)
	local s_Sums = {}
	for _, l_Point in ipairs(m_SpawnPoints:GetAll()) do
		if l_Point.Stage ~= nil and l_Point.Team == TeamId.Team2 then
			local s_Sum = s_Sums[l_Point.Stage] or { Position = Vec3(0, 0, 0), Count = 0 }
			s_Sum.Position = s_Sum.Position + l_Point.Position
			s_Sum.Count = s_Sum.Count + 1
			s_Sums[l_Point.Stage] = s_Sum
		end
	end
	local s_Stages = {}
	for l_Stage in pairs(s_Sums) do
		s_Stages[#s_Stages + 1] = l_Stage
	end
	if #s_Stages == 0 then
		return false
	end
	table.sort(s_Stages)
	local s_Left = {}
	for _, l_Position in ipairs(p_Mcoms) do
		s_Left[#s_Left + 1] = l_Position
	end
	local s_PerStage = Globals.IsSquadRush and 1 or 2
	local s_Index = 0
	for _, l_Stage in ipairs(s_Stages) do
		local s_Defenders = s_Sums[l_Stage].Position * (1.0 / s_Sums[l_Stage].Count)
		table.sort(s_Left, function(p_A, p_B)
			return (p_A.x - s_Defenders.x) ^ 2 + (p_A.z - s_Defenders.z) ^ 2
				< (p_B.x - s_Defenders.x) ^ 2 + (p_B.z - s_Defenders.z) ^ 2
		end)
		for _ = 1, math.min(s_PerStage, #s_Left) do
			s_Index = s_Index + 1
			self._McomPositions[s_Index] = table.remove(s_Left, 1)
		end
	end
	m_Logger:Write("MCOMs numbered by the defenders' spawns of " .. #s_Stages .. " stages: " .. s_Index)
	return true
end

---Rush without recorded paths to the MCOMs ("mcom N interact"): the MCOMs of the engine get their numbers. Stage 1 is
---the pair (squad rush: the one) closest to the spawn of the attackers, each next stage the closest to the one before.
---Right on 24 of 26 levels with known numbers; check the numbers of a new level (Maps tab, map view).
function GameDirector:_NumberEngineMcoms()
	local s_Mcoms = self:_FindEngineMcoms()
	if #s_Mcoms == 0 then
		return
	end
	if self:_NumberMcomsByStages(s_Mcoms) then
		return
	end
	-- Where the attackers start: their spawns that are on (all of them if none is on yet).
	local s_Enabled, s_All = {}, {}
	local s_Iterator = EntityManager:GetIterator('ServerCharacterSpawnEntity')
	local s_Entity = s_Iterator:Next()
	while s_Entity ~= nil do
		if s_Entity.data:Is('CharacterSpawnReferenceObjectData')
			and CharacterSpawnReferenceObjectData(s_Entity.data).team == TeamId.Team1 then
			local s_Position = SpawnEntity(s_Entity).transform.trans:Clone()
			s_All[#s_All + 1] = s_Position
			if SpawnEntity(s_Entity).enabled then
				s_Enabled[#s_Enabled + 1] = s_Position
			end
		end
		s_Entity = s_Iterator:Next()
	end
	local s_Spawns = #s_Enabled > 0 and s_Enabled or s_All
	-- Only the ones at a spawn-zone with mesh: the levels of Back to Karkand also have spawns in rows in the air (XP1_001
	-- Squad Rush, none on at the start: their middle was next to the MCOM of stage 2).
	local s_OnMesh = {}
	for _, l_Position in ipairs(s_Spawns) do
		if self:_NearSpawnZone(l_Position, MCOM_SPAWN_ZONE_HEIGHT) then
			s_OnMesh[#s_OnMesh + 1] = l_Position
		end
	end
	s_Spawns = #s_OnMesh > 0 and s_OnMesh or s_Spawns
	if #s_Spawns == 0 then
		return
	end
	local s_Current = Vec3(0, 0, 0)
	for _, l_Position in ipairs(s_Spawns) do
		s_Current = s_Current + l_Position
	end
	s_Current = s_Current * (1.0 / #s_Spawns)

	local function _Flat(p_A, p_B)
		return math.sqrt((p_A.x - p_B.x) ^ 2 + (p_A.z - p_B.z) ^ 2)
	end
	local s_Left = {}
	for _, l_Position in ipairs(s_Mcoms) do
		s_Left[#s_Left + 1] = l_Position
	end
	local s_PerStage = Globals.IsSquadRush and 1 or 2
	local s_Index = 0
	while #s_Left > 0 do
		table.sort(s_Left, function(p_A, p_B) return _Flat(p_A, s_Current) < _Flat(p_B, s_Current) end)
		local s_Stage = {}
		for _ = 1, math.min(s_PerStage, #s_Left) do
			s_Stage[#s_Stage + 1] = table.remove(s_Left, 1)
		end
		s_Current = Vec3(0, 0, 0)
		for _, l_Position in ipairs(s_Stage) do
			s_Index = s_Index + 1
			self._McomPositions[s_Index] = l_Position
			s_Current = s_Current + l_Position
		end
		s_Current = s_Current * (1.0 / #s_Stage)
	end
	m_Logger:Write("MCOMs numbered from the attackers' spawn: " .. s_Index)
end

---The waypoint of the path where bots get into the vehicle: its action "vehicle", else its last one.
---@param p_PathIndex integer
---@return Waypoint|nil
function GameDirector:_VehicleActionNode(p_PathIndex)
	local s_Waypoints = m_NodeCollection:Get(nil, p_PathIndex) or {}
	for l_Index = #s_Waypoints, 1, -1 do
		local l_Waypoint = s_Waypoints[l_Index]
		if l_Waypoint.Data ~= nil and l_Waypoint.Data.Action ~= nil and l_Waypoint.Data.Action.type == 'vehicle' then
			return l_Waypoint
		end
	end
	return s_Waypoints[#s_Waypoints]
end

---@param p_Name string|nil
---@param p_Data table
function GameDirector:_UpdateObjective(p_Name, p_Data)
	if p_Name == "" then
		return
	end
	for l_Index = 1, #self.m_AllObjectives do
		local l_Objective = self.m_AllObjectives[l_Index]
		if l_Objective.name == p_Name then
			for l_Key, l_Value in pairs(p_Data) do
				l_Objective[l_Key] = l_Value
			end

			break
		end
	end
end

---@param p_Objective any
---@param p_Position Vec3
---@return number
function GameDirector:_GetDistanceFromObjective(p_Objective, p_Position)
	local s_Position = self:_GetObjectivePosition(p_Objective)
	if s_Position == nil then
		return math.huge
	end
	return s_Position:Distance(p_Position)
end

---The middle of the zone of the objective, else the action-node of its paths (a vehicle, the MCOM to arm), else the
---first node of its path.
---@param p_Objective string|nil
---@return Vec3|nil
function GameDirector:_GetObjectivePosition(p_Objective)
	if p_Objective == nil or p_Objective == '' then
		return nil
	end

	local s_Vehicle = self.m_VehicleObjectives ~= nil and self.m_VehicleObjectives[p_Objective] or nil
	if s_Vehicle ~= nil then
		return s_Vehicle.position
	end

	local s_Flag, s_FlagStand = self:GetFlag(p_Objective)
	if s_Flag ~= nil then
		return s_FlagStand and s_Flag.Stand or s_Flag.Position
	end

	if self.m_ObjectivePositions[p_Objective] == nil then
		local s_Zone = m_NavZones:GetZone(p_Objective)
		if s_Zone ~= nil then
			self.m_ObjectivePositions[p_Objective] = s_Zone.Center
			return s_Zone.Center
		end
		local s_Paths = m_NodeCollection:GetKnownObjectives()[p_Objective] or {}
		for l_Index = 1, #s_Paths do
			local s_Waypoints = m_NodeCollection:Get(nil, s_Paths[l_Index]) or {}
			for l_Node = 1, #s_Waypoints do
				local l_Waypoint = s_Waypoints[l_Node]
				if l_Waypoint.Data ~= nil and l_Waypoint.Data.Action ~= nil and l_Waypoint.Data.Action.type ~= 'exit' then
					self.m_ObjectivePositions[p_Objective] = l_Waypoint.Position
					return l_Waypoint.Position
				end
			end
		end
		local s_First = s_Paths[1] and m_NodeCollection:Get(1, s_Paths[1])
		if s_First ~= nil then
			self.m_ObjectivePositions[p_Objective] = s_First.Position
		end
	end

	return self.m_ObjectivePositions[p_Objective]
end

-- A soldier arms or disarms an MCOM from up to this far from it (horizontal metres, and MCOM_INTERACT_FLOOR up or down).
local MCOM_INTERACT_RANGE = 4.0
local MCOM_INTERACT_FLOOR = 2.5

---The active MCOM ("mcom N") closest to the position: to any node of its paths, also of the path to it ("mcom N
---interact"), where the soldier arms it. Not a base or another objective close by, the MCOM would never be destroyed.
---@param p_Position Vec3
---@return string|nil
function GameDirector:_TranslateMcom(p_Position)
	-- The MCOMs of the engine first (GetMcom): the player stands right at the one it armed or disarmed. The paths
	-- "mcom N interact" of a level with a mesh lead from the mesh to the MCOM, they can pass the other one.
	local s_Engine = nil
	local s_EngineDistance = MCOM_INTERACT_RANGE
	for l_Index = 1, #self.m_AllObjectives do
		local l_Objective = self.m_AllObjectives[l_Index]
		if l_Objective.active and not l_Objective.destroyed and l_Objective.name:lower():match('^mcom %d+$') then
			local s_Mcom = self:GetMcom(l_Objective.name)
			if s_Mcom ~= nil then
				local s_DeltaX = s_Mcom.Position.x - p_Position.x
				local s_DeltaZ = s_Mcom.Position.z - p_Position.z
				local s_Distance = math.sqrt(s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ)
				if s_Distance < s_EngineDistance and math.abs(s_Mcom.Position.y - p_Position.y) < MCOM_INTERACT_FLOOR then
					s_Engine = l_Objective.name
					s_EngineDistance = s_Distance
				end
			end
		end
	end
	if s_Engine ~= nil then
		return s_Engine
	end

	local s_ClosestObjective = nil
	local s_ClosestDistance = nil

	for l_Name, l_Paths in pairs(m_NodeCollection:GetKnownObjectives()) do
		local s_Fields = l_Name:lower():split(" ")
		local s_McomName = (#s_Fields == 2 or (#s_Fields == 3 and s_Fields[3] == "interact")) and s_Fields[1] == "mcom"
			and "mcom " .. s_Fields[2] or nil
		local s_Mcom = s_McomName and self:_GetObjectiveObject(s_McomName)

		if s_Mcom and s_Mcom.active and not s_Mcom.destroyed then
			for l_Index = 1, #l_Paths do
				local s_First = m_NodeCollection:GetFirst(l_Paths[l_Index])

				if type(s_First) == 'table' and s_First.Data.Objectives ~= nil and #s_First.Data.Objectives == 1 then
					local s_Nodes = m_NodeCollection:Get(nil, l_Paths[l_Index]) or {}

					for l_NodeIndex = 1, #s_Nodes do
						local s_Distance = p_Position:Distance(s_Nodes[l_NodeIndex].Position)

						if s_ClosestDistance == nil or s_Distance < s_ClosestDistance then
							s_ClosestDistance = s_Distance
							s_ClosestObjective = s_Mcom.name
						end
					end
				end
			end
		end
	end

	-- MCOMs without paths of their own (cut at the zones): the zone around the MCOM.
	for l_Name, _ in pairs(m_NodeCollection:GetKnownObjectives()) do
		local s_Mcom = self:_GetObjectiveObject(l_Name)
		local s_Zone = m_NavZones:GetZone(l_Name)
		if s_Zone ~= nil and s_Zone.Kind == 'mcom' and s_Mcom ~= nil and s_Mcom.active and not s_Mcom.destroyed then
			local s_Distance = p_Position:Distance(s_Zone.Center)
			if s_ClosestDistance == nil or s_Distance < s_ClosestDistance then
				s_ClosestDistance = s_Distance
				s_ClosestObjective = s_Mcom.name
			end
		end
	end

	-- Paths without the usual names: as before.
	return s_ClosestObjective or self:_TranslateObjective(p_Position)
end

---The objectives of the capture points of the engine in conquest ("ID_H_US_A" -> "a"), without the HQs.
---@return string[]
function GameDirector:_EngineCapturePoints()
	local s_Result = {}
	if not Globals.IsConquest then
		return s_Result
	end
	local s_Iterator = EntityManager:GetIterator('ServerCapturePointEntity')
	local s_Entity = s_Iterator:Next()
	while s_Entity ~= nil do
		local s_Objective = self:_EngineObjective(CapturePointEntity(s_Entity).name)
		if s_Objective ~= nil then
			s_Result[#s_Result + 1] = s_Objective
		end
		s_Entity = s_Iterator:Next()
	end
	return s_Result
end

---The objective of a capture point from its name in the engine: "ID_H_US_A" -> "a", Domination "A" -> "a". nil for the
---HQs and other names.
---@param p_Name string|nil
---@return string|nil
function GameDirector:_EngineObjective(p_Name)
	if p_Name == nil or string.sub(p_Name, -2) == 'HQ' then
		return nil
	end
	local s_Letter = p_Name:match('_(%a)$') or p_Name:match('^(%a)$')
	return s_Letter ~= nil and s_Letter:lower() or nil
end

---@param p_Position Vec3
---@param p_Name string|nil
---@return string|nil
function GameDirector:_TranslateObjective(p_Position, p_Name)
	if p_Name ~= nil and self.m_Translations[p_Name] ~= nil then
		return self.m_Translations[p_Name]
	end

	-- The name in the engine, where it has one: the paths might be labelled wrongly.
	local s_EngineObjective = self:_EngineObjective(p_Name)
	local s_Object = s_EngineObjective ~= nil and self:_GetObjectiveObject(s_EngineObjective) or nil
	if s_Object ~= nil then
		self.m_Translations[p_Name] = s_EngineObjective
		self.m_ObjectivePositions[s_EngineObjective] = p_Position:Clone()
		s_Object.position = p_Position
		return s_EngineObjective
	end

	local s_AllObjectives = m_NodeCollection:GetKnownObjectives()
	local s_PathsDone = {}
	local s_ClosestObjective = nil
	local s_ClosestDistance = nil

	for l_Objective, l_Paths in pairs(s_AllObjectives) do
		for l_Index = 1, #l_Paths do
			local l_Path = l_Paths[l_Index]
			if s_PathsDone[l_Path] then
				goto continue_paths_loop
			end

			local s_Node = m_NodeCollection:Get(1, l_Path)

			if s_Node == nil or s_Node.Data.Objectives == nil or #s_Node.Data.Objectives ~= 1 then
				goto continue_paths_loop
			end

			-- Possible objective.
			local s_TempObject = self:_GetObjectiveObject(l_Objective)

			if s_TempObject == nil or s_TempObject.canBeCaptured then
				local s_Distance = p_Position:Distance(s_Node.Position)

				if s_ClosestDistance == nil or s_ClosestDistance > s_Distance then
					s_ClosestObjective = s_TempObject
					s_ClosestDistance = s_Distance
				end
			end

			s_PathsDone[l_Path] = true
			::continue_paths_loop::
		end

		-- Without a path of its own (cut at the zones): the middle of its zone.
		local s_Zone = m_NavZones:GetZone(l_Objective)
		if s_Zone ~= nil and s_Zone.Kind ~= 'mcom' then
			local s_TempObject = self:_GetObjectiveObject(l_Objective)
			if s_TempObject == nil or s_TempObject.canBeCaptured then
				local s_Distance = p_Position:Distance(s_Zone.Center)
				if s_ClosestDistance == nil or s_ClosestDistance > s_Distance then
					s_ClosestObjective = s_TempObject
					s_ClosestDistance = s_Distance
				end
			end
		end
	end

	if p_Name ~= nil and s_ClosestObjective ~= nil then
		self.m_Translations[p_Name] = s_ClosestObjective.name
		self.m_ObjectivePositions[p_Name] = p_Position:Clone()
		s_ClosestObjective.position = p_Position
	end

	if s_ClosestObjective ~= nil then
		return s_ClosestObjective.name
	else
		return ""
	end
end

---@param p_Name string
---@return table|nil
function GameDirector:_GetObjectiveObject(p_Name)
	for l_Index = 1, #self.m_AllObjectives do
		local l_Objective = self.m_AllObjectives[l_Index]
		if l_Objective.name == p_Name then
			return l_Objective
		end
	end
end

---@param p_Objective string
---@return string|nil
function GameDirector:_GetSubObjectiveFromObj(p_Objective)
	-- The exact name: a search for the text found "mcom 10 interact" for "mcom 1" (MP_013 has ten MCOMs), the bots tried
	-- to arm an MCOM of a later stage and never armed theirs.
	if p_Objective == nil or p_Objective == '' then
		return nil
	end
	local s_Wanted = p_Objective:lower() .. ' interact'
	for l_Index = 1, #self.m_AllObjectives do
		local l_TempObjective = self.m_AllObjectives[l_Index]
		if l_TempObjective.subObjective and l_TempObjective.name:lower() == s_Wanted then
			return l_TempObjective.name
		end
	end
	return nil
end

---@param p_SubObjective string
---@return string|nil
function GameDirector:_GetObjectiveFromSubObj(p_SubObjective)
	-- "mcom N interact" -> "mcom N", exactly (not "mcom 1" for "mcom 10 interact", not a flag "c" for "mcom 2").
	if p_SubObjective == nil then
		return nil
	end
	local s_Parent = p_SubObjective:lower():match('^(.-) interact$')
	if s_Parent == nil then
		return nil
	end
	for l_Index = 1, #self.m_AllObjectives do
		local l_TempObjective = self.m_AllObjectives[l_Index]
		if not l_TempObjective.subObjective and l_TempObjective.name:lower() == s_Parent then
			return l_TempObjective.name
		end
	end
	return nil
end

---@param p_BotTeam TeamId|integer
---@param p_ObjectiveName string
---@return boolean
function GameDirector:_UseSubobjective(p_BotTeam, p_ObjectiveName)
	local s_Use = false
	local s_Objective = self:_GetObjectiveObject(p_ObjectiveName)

	if s_Objective ~= nil and s_Objective.subObjective then
		if s_Objective.active and not s_Objective.destroyed then
			-- Arming and disarming change the MCOM itself ("mcom N", see OnMcomArmed), not "mcom N interact".
			local s_State = s_Objective
			local s_ParentName = self:_GetObjectiveFromSubObj(p_ObjectiveName)
			local s_Parent = s_ParentName and self:_GetObjectiveObject(s_ParentName)
			if s_Parent ~= nil then
				s_State = s_Parent
			end

			if p_BotTeam == TeamId.Team1 and s_State.team == TeamId.TeamNeutral then
				s_Use = true -- Attacking Team.
			elseif p_BotTeam == TeamId.Team2 and s_State.isAttacked then
				s_Use = true -- Defending Team.
			end
		end
	end

	return s_Use
end

if g_GameDirector == nil then
	---@type GameDirector
	g_GameDirector = GameDirector()
end

return g_GameDirector
