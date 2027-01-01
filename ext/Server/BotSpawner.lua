---@class BotSpawner
---@overload fun():BotSpawner
BotSpawner = class('BotSpawner')

require('Model/SpawnSet')

---@type NodeCollection
local m_NodeCollection = require('NodeCollection')
---@type BotManager
local m_BotManager = require('BotManager')
---@type BotCreator
local m_BotCreator = require('BotCreator')
---@type WeaponList
local m_WeaponList = require('__shared/WeaponList')
---@type Utilities
local m_Utilities = require('__shared/Utilities')
---@type DebugBridge
local m_DebugBridge = require('Debug/DebugBridge')
---@type Logger
local m_Logger = Logger("BotSpawner", Debug.Server.BOT)
local m_Vehicles = require('Vehicles')
---@type NavZones
local m_NavZones = require('NavZones')

-- A spawn of the game farther from the closest path (metres): the bot starts on its waypoint (OnEngineUpdate).
local SPAWN_PATH_RANGE = 25.0

function BotSpawner:__init()
	self:RegisterVars()
end

function BotSpawner:RegisterVars()
	self._BotSpawnTimer = 0.0
	self._LastRound = 0
	self._PlayerUpdateTimer = 0.0
	self._FirstSpawnInLevel = true
	self._FirstSpawnDelay = 10000000000.0
	self._DelayDirectSpawn = Registry.BOT_SPAWN.DELAY_DIRECT_SPAWN
	self._NrOfPlayers = 0
	self._UpdateActive = false
	---@type SpawnSet[]
	self._SpawnSets = {}
	---@type string[]
	self._KickPlayers = {}
	---@type Bot[]
	self._BotsWithoutPath = {}
	-- Per team: times bots were let through to a vehicle at a spawn no way leads on from (_SeatLeft).
	self._SeatClaims = {}
	self._ResourceDataContainer = {}
	-- "No paths found" was logged in this level (SpawnWayBots).
	self._NoPathsWarned = false
	-- All colors in random order, new for each level.
	---@type BotColors[]
	self._ShuffledColors = {}
	for l_Color = 1, BotColors.Count - 1 do
		table.insert(self._ShuffledColors, MathUtils:GetRandomInt(1, l_Color), l_Color)
	end
end

function BotSpawner:GetResourceDataContainer(p_ResourceName)
	local s_Resource = self._ResourceDataContainer[p_ResourceName]
	if s_Resource == nil then
		s_Resource = ResourceManager:SearchForDataContainer(p_ResourceName)
		self._ResourceDataContainer[p_ResourceName] = s_Resource
	end
	return s_Resource
end

-- =============================================
-- Events
-- =============================================

-- =============================================
-- Level Events
-- =============================================

---@param p_Round integer
function BotSpawner:OnLevelLoaded(p_Round)
	local s_CurrentGameMode = SharedUtils:GetCurrentGameMode() or ""
	if (Globals.LevelName == "XP5_002" or Globals.LevelName == "XP5_004") and s_CurrentGameMode:match("Conquest") then
		print('Enabling dynamic jets to spawn.')
		Globals.MapHasDynamiJetSpawns = true
	else
		Globals.MapHasDynamiJetSpawns = false
	end

	m_Logger:Write("on level loaded on spawner")
	self._FirstSpawnInLevel = true
	self._PlayerUpdateTimer = 0.0
	self._FirstSpawnDelay = Registry.BOT_SPAWN.FIRST_SPAWN_DELAY

	if (Config.TeamSwitchMode == TeamSwitchModes.SwitchForRoundTwo and p_Round ~= self._LastRound) or
		(Config.TeamSwitchMode == TeamSwitchModes.AlwaysSwitchTeams) or
		(Config.TeamSwitchMode == TeamSwitchModes.SwitchTeamsRandomly and m_Utilities:CheckProbability(50))
	then
		m_Logger:Write("switch teams")
		self:_SwitchTeams()
	end

	self._LastRound = p_Round
	self._ResourceDataContainer = {}
end

---VEXT Shared Level:Destroy Event
function BotSpawner:OnLevelDestroy()
	self:RegisterVars()
	-- The tickets of the next round are new: a death of this one costs nothing there.
	local s_Bots = m_BotManager:GetBots()
	for l_Index = 1, #s_Bots do
		s_Bots[l_Index]._DeathTicket = nil
	end
end

-- =============================================
-- Update Events
-- =============================================

---VEXT Shared OnEngineUpdate:Update Event
---@param p_DeltaTime number
---@param p_SimulationDeltaTime number
function BotSpawner:OnEngineUpdate(p_DeltaTime, p_SimulationDeltaTime)
	if self._FirstSpawnInLevel then
		if self._FirstSpawnDelay <= 0.0 then
			m_BotManager:ConfigGlobals()
			self:UpdateBotAmountAndTeam()
			self._PlayerUpdateTimer = 0.0
			self._FirstSpawnInLevel = false
		else
			self._FirstSpawnDelay = self._FirstSpawnDelay - p_DeltaTime
		end
	else
		-- count below 0 for post-delay-reactions
		if self._DelayDirectSpawn > -(Registry.BOT_SPAWN.DELAY_DIRECT_SPAWN * 2) and Globals.IsInputAllowed and self._NrOfPlayers > 0 then
			self._DelayDirectSpawn = self._DelayDirectSpawn - p_DeltaTime
		end
		self._PlayerUpdateTimer = self._PlayerUpdateTimer + p_DeltaTime

		if self._PlayerUpdateTimer > 2.0 then
			self._PlayerUpdateTimer = 0.0
			self:UpdateBotAmountAndTeam()
		end
	end

	if #self._SpawnSets > 0 then
		if self._BotSpawnTimer > 0.3 then -- Time to wait between spawn. 0.2 works
			self._BotSpawnTimer = 0.0
			local s_PosOfSetInTable = MathUtils:GetRandomInt(1, #self._SpawnSets)
			---@type SpawnSet
			local s_SpawnSet = table.remove(self._SpawnSets, s_PosOfSetInTable)
			local s_Bot = s_SpawnSet.Bot
			-- A respawn queued before the bot was killed for good (killAll: NoRespawn) or destroyed (kickAll: no player
			-- anymore) is dropped: the bots came back after killAll, a destroyed one errored on m_Player.
			if s_Bot == nil or (s_Bot.m_Player ~= nil and s_Bot:GetSpawnMode() ~= BotSpawnModes.NoRespawn) then
				self:_SpawnSingleWayBot(s_SpawnSet.PlayerVarOfBot, s_SpawnSet.UseRandomWay, s_SpawnSet.ActiveWayIndex,
					s_SpawnSet.IndexOnPath, s_Bot, s_SpawnSet.Team)
			end
		end

		self._BotSpawnTimer = self._BotSpawnTimer + p_DeltaTime
	else
		if self._UpdateActive then
			self._UpdateActive = false

			if Globals.SpawnMode ~= SpawnModes.manual then
				-- Garbage-collection of unwanted bots
				m_BotManager:DestroyDisabledBots(self._DelayDirectSpawn > -5.0)
				m_BotManager:RefreshTables()
			end
		end
	end

	-- Kick players named after bots
	if #self._KickPlayers > 0 then
		for l_Index0 = 1, #self._KickPlayers do
			local l_PlayerNameToKick = self._KickPlayers[l_Index0]
			local s_PlayerToKick = PlayerManager:GetPlayerByName(l_PlayerNameToKick)

			if s_PlayerToKick ~= nil then
				s_PlayerToKick:Kick("You used a BOT-Name. Please use a real name on Fun-Bot-Servers...")

				for l_Index1 = 1, #Globals.IgnoreBotNames do
					local l_BotNameToIgnore = Globals.IgnoreBotNames[l_Index1]
					if l_BotNameToIgnore == l_PlayerNameToKick then
						table.remove(Globals.IgnoreBotNames, l_Index1)
						break
					end
				end

				table.remove(self._KickPlayers, l_Index0)
				break
			end
		end
	end

	if #self._BotsWithoutPath > 0 then
		for l_Index = 1, #self._BotsWithoutPath do
			local l_Bot = self._BotsWithoutPath[l_Index]
			if l_Bot == nil or l_Bot.m_Player == nil then
				table.remove(self._BotsWithoutPath, l_Index)
				break
			end

			if l_Bot.m_Player.soldier ~= nil then
				self:_SettleDeathTicket(l_Bot)
				local s_SpecialSpawn, s_SpecialSpawnEntity = self:_GetSpecialSpawnEnity(l_Bot, l_Bot.m_Player.teamId)
				local s_Entered = -1
				if s_SpecialSpawnEntity then
					local s_SpawnTransform = l_Bot.m_Player.soldier.worldTransform:Clone()
					s_Entered = s_SpecialSpawn == "SpawnInMobileVehicle" and l_Bot:_EnterPassengerSeat(s_SpecialSpawnEntity)
						or l_Bot:_EnterVehicleEntity(s_SpecialSpawnEntity, false)
					-- Not into the first vehicle of the base (a jet bots may not fly, the seat taken meanwhile): the others.
					if s_Entered ~= 0 and s_SpecialSpawn == "SpawnInVehicle" and l_Bot.m_Player.soldier ~= nil then
						local s_Others = g_GameDirector:GetSpawnableVehicle(l_Bot.m_Player.teamId)
						for l_Other = 1, #s_Others do
							if s_Others[l_Other] ~= s_SpecialSpawnEntity and l_Bot:_EnterVehicleEntity(s_Others[l_Other], false) == 0 then
								s_SpecialSpawnEntity = s_Others[l_Other]
								s_Entered = 0
								break
							end
						end
					end
					if s_Entered ~= 0 and l_Bot.m_Player.soldier ~= nil then
						if m_DebugBridge.m_Enabled then
							m_DebugBridge:Event('spawn_vehicle_failed', { bot = l_Bot.m_Id, code = s_Entered, kind = s_SpecialSpawn,
								pos = DebugBridge.Vec(l_Bot.m_Player.soldier.worldTransform.trans) })
						end
						-- Didn't get in (the seat taken in the same frame): on foot where the game spawned it, like any other
						-- spawn below, not dead (a ticket) and not on foot with a vehicle-path (MP_017: into the water
						-- towards a boat path).
						l_Bot.m_ActiveVehicle = nil
						if l_Bot.m_Player.soldier.worldTransform.trans:Distance(s_SpawnTransform.trans) > 2.0 then
							l_Bot.m_Player.soldier:SetTransform(s_SpawnTransform)
						end
					end
				end
				if s_Entered == 0 then
					table.remove(self._BotsWithoutPath, l_Index)
					l_Bot:SetVarsWay(nil, true, 0, 0, false)
					l_Bot:FindVehiclePath(s_SpecialSpawnEntity.transform.trans:Clone())

					self:_ApplyCosumizationAfterSpawn(l_Bot)

					-- for Civilianizer-mod:
					if Globals.RemoveKitVisuals then
						Events:Dispatch('Bot:SoldierEntity', l_Bot.m_Player.soldier)
					end

					break
				end

				-- check for mate or beacon (not a bot that spawned for a vehicle)
				local s_PathIndex, s_IndexOnPath, s_InvertDirection, s_SpawnEntity, s_SpawnPosition = nil, nil, nil, nil, nil
				if g_GameDirector:GetReservedVehicle(l_Bot) == nil then
					-- Spawned where no way leads on (the ship of the attackers): on a mate away from there, if any.
					local s_Here = l_Bot.m_Player.soldier.worldTransform.trans:Clone()
					-- Rush: spawned far behind the front (the base of a stage that fell): at a forward spawn instead.
					local s_Forward = g_GameDirector:ForwardSpawn(l_Bot.m_Player.teamId, s_Here)
					if s_Forward ~= nil then
						local s_Transform = l_Bot.m_Player.soldier.worldTransform:Clone()
						s_Transform.trans = s_Forward
						l_Bot.m_Player.soldier:SetTransform(s_Transform)
						s_Here = s_Forward:Clone()
					end
					local s_Stranded = g_GameDirector:LeadsNowhere(s_Here, l_Bot.m_Player.teamId) and s_Here or nil
					-- Respawned because it got nowhere (GameDirector:_CheckObjectiveProgress) and spawned close to that spot
					-- again (a rush base behind a border that stays closed): on a mate away from there as well.
					local s_Away = l_Bot._RespawnAway
					l_Bot._RespawnAway = nil
					if s_Stranded == nil and s_Away ~= nil and s_Here:Distance(s_Away) < 100.0 then
						s_Stranded = s_Away
					end
					-- Not at a mate where it got nowhere either (spawned far from there: a mate stuck at that spot).
					s_PathIndex, s_IndexOnPath, s_InvertDirection, s_SpawnEntity, s_SpawnPosition = g_GameDirector:GetSpawnableBeaconOrMate(l_Bot.m_Player.teamId, l_Bot.m_Player.squadId, s_Stranded, s_Away)
				end
				if s_PathIndex then
					-- spawn at mate or beacon. Done here: the closest-path code below must not
					-- overwrite the chosen path, and the bot must not be teleported again.
					table.remove(self._BotsWithoutPath, l_Index)
					l_Bot:SetVarsWay(nil, true, s_PathIndex, s_IndexOnPath, s_InvertDirection)
					if s_SpawnEntity then
						-- Into the vehicle of the mate. The way on foot from here, not path 1 point 1 (GetSpawnableBeaconOrMate):
						-- the engine doesn't always seat the bot (two bots for the last seat), on foot it walked straight to that
						-- waypoint, up to 440 m away (XP3_Shield, MP_003).
						local s_Node = g_GameDirector:FindClosestPath(l_Bot.m_Player.soldier.worldTransform.trans:Clone(), false, true)
						if s_Node ~= nil then
							l_Bot:SetVarsWay(nil, true, s_Node.PathIndex, s_Node.PointIndex, false)
						end
						if l_Bot:_EnterVehicleEntity(s_SpawnEntity, false) ~= 0 then
							-- Not in (the seat taken meanwhile): on foot from the spawn of the game, not dead (a ticket).
							l_Bot.m_ActiveVehicle = nil
							l_Bot:TryEnterZoneAt(l_Bot.m_Player.soldier.worldTransform.trans:Clone(), true)
						end
					elseif s_SpawnPosition then
						local s_Transform = l_Bot.m_Player.soldier.worldTransform:Clone()
						s_Transform.trans = s_SpawnPosition
						l_Bot.m_Player.soldier:SetTransform(s_Transform)
						-- The mate may be in a zone (base, capture point): then the bot starts on its network.
						l_Bot:TryEnterZoneAt(s_SpawnPosition, true)
					end

					self:_ApplyCosumizationAfterSpawn(l_Bot)

					-- for Civilianizer-mod:
					if Globals.RemoveKitVisuals then
						Events:Dispatch('Bot:SoldierEntity', l_Bot.m_Player.soldier)
					end

					break
				end

				local s_Position = l_Bot.m_Player.soldier.worldTransform.trans:Clone()
				local s_Link = nil

				-- All along the paths: since they are trimmed at the mesh their first waypoints can be far off.
				local s_Node = g_GameDirector:FindClosestPath(s_Position, false, true)
				if s_Node then
					s_Link = { s_Node.PathIndex, s_Node.PointIndex }
				end

				-- No path at all (a level the mesh covers whole): onto the mesh only.
				if s_Link or m_NavZones:GetMesh() ~= nil then
					if s_Link then
						l_Bot:SetVarsWay(nil, true, s_Link[1], s_Link[2], false)
					else
						l_Bot:SetVarsWay(nil, true, 0, 1, false)
					end
					table.remove(self._BotsWithoutPath, l_Index)
					-- On the network of a zone (base, capture point) the bot starts there (BotZoneMovement).
					if not l_Bot:TryEnterZoneAt(s_Position, true) and s_Node ~= nil
						and s_Node.Position:Distance(s_Position) > SPAWN_PATH_RANGE then
						-- A spawn of the game far from the paths: onto the waypoint at once, nobody sees the bot there yet
						-- (XP3_Alborz TDM: two spawns 30-45 m from them, walls between, bots stood there for minutes).
						local s_Transform = l_Bot.m_Player.soldier.worldTransform:Clone()
						s_Transform.trans = s_Node.Position:Clone()
						l_Bot.m_Player.soldier:SetTransform(s_Transform)
					end

					self:_ApplyCosumizationAfterSpawn(l_Bot)

					-- for Civilianizer-mod:
					if Globals.RemoveKitVisuals then
						Events:Dispatch('Bot:SoldierEntity', l_Bot.m_Player.soldier)
					end

					break
				end
			end
		end
	end
end

-- =============================================
-- Player Events
-- =============================================

---VEXT Server Player:Joining Event
---@param p_Name string
function BotSpawner:OnPlayerJoining(p_Name)
	-- Detect BOT-Names.
	if Registry.COMMON.ALLOW_PLAYER_BOT_NAMES then
		for l_Index = 1, #BotNames do
			local l_Name = BotNames[l_Index]
			if Registry.COMMON.BOT_TOKEN .. l_Name == p_Name then
				-- Prevent bots from being named like this.
				m_Logger:Write("Don't use the name " .. p_Name .. " for Bots anymore")
				Globals.IgnoreBotNames[#Globals.IgnoreBotNames + 1] = p_Name

				-- Destroy bots with this name.
				if m_BotManager:GetBotByName(p_Name) ~= nil then
					m_BotManager:DestroyBot(p_Name)
				end

				return
			end
		end
	else -- Not allowed to use Bot-Names.
		if Registry.COMMON.BOT_TOKEN == "" then
			for l_Index = 1, #BotNames do
				local l_Name = BotNames[l_Index]
				if l_Name == p_Name then
					self._KickPlayers[#self._KickPlayers + 1] = p_Name

					if m_BotManager:GetBotByName(p_Name) ~= nil then
						Globals.IgnoreBotNames[#Globals.IgnoreBotNames + 1] = p_Name
						m_BotManager:DestroyBot(p_Name)
					end

					return
				end
			end
		else
			if string.find(p_Name, Registry.COMMON.BOT_TOKEN) == 1 then -- Check if name starts with bot-token
				self._KickPlayers[#self._KickPlayers + 1] = p_Name

				if m_BotManager:GetBotByName(p_Name) ~= nil then
					Globals.IgnoreBotNames[#Globals.IgnoreBotNames + 1] = p_Name
					m_BotManager:DestroyBot(p_Name)
				end
			end
		end
	end
end

---@param p_Player Player
function BotSpawner:OnPlayerAuthenticated(p_Player)
	if (Config.BalancePlayersIgnoringBots) then
		local s_CountPlayers = {}

		for i = 1, Globals.NrOfTeams do
			s_CountPlayers[i] = 0
			local s_TempPlayers = PlayerManager:GetPlayersByTeam(i)

			for l_Index = 1, #s_TempPlayers do
				local l_Player = s_TempPlayers[l_Index]
				if not m_Utilities:isBot(l_Player) then
					s_CountPlayers[i] = s_CountPlayers[i] + 1
				end
			end
		end

		-- Into the team with the fewest players (squad deathmatch has four).
		local s_Team = 1
		for i = 2, Globals.NrOfTeams do
			if s_CountPlayers[i] < s_CountPlayers[s_Team] then
				s_Team = i
			end
		end
		p_Player.teamId = s_Team
	end
end

---@param p_Player Player
---@param p_TeamId TeamId|integer
---@param p_SquadId SquadId|integer
function BotSpawner:OnTeamChange(p_Player, p_TeamId, p_SquadId)
	-- kill bot, if still alive
	local s_Bot = m_BotManager:GetBotById(p_Player.id)
	if s_Bot ~= nil then
		s_Bot:KillSoldier('team_change')
		s_Bot.m_Player.teamId = p_TeamId --not needed, but does not hurt as well.
		-- The lists per team (the manual spawn mode never rebuilds them, DestroyBot looks in the list of the new team).
		m_BotManager:RefreshTables()
	end

	if Config.BotTeam ~= TeamId.TeamNeutral then
		if p_Player ~= nil then
			if p_Player.onlineId ~= 0 then -- No bot.
				local s_PlayerTeams = {}

				for i = 1, Globals.NrOfTeams do
					if Config.BotTeam ~= i then
						s_PlayerTeams[#s_PlayerTeams + 1] = i
					end
				end

				local s_PlayerTeam = s_PlayerTeams[MathUtils:GetRandomInt(1, #s_PlayerTeams)]

				if p_Player ~= nil and p_TeamId ~= nil and (p_TeamId ~= s_PlayerTeam) then
					p_Player.teamId = s_PlayerTeam
					ChatManager:SendMessage(Language:I18N('CANT_JOIN_BOT_TEAM', p_Player), p_Player)
				end
			end
		end
	end
end

-- =============================================
-- Custom Bot Respawn Event
-- =============================================

---@param p_Bot Bot
function BotSpawner:TriggerRespawnBot(p_Bot)
	-- fix for end-of-round-crash
	-- Not in capture the flag: it has no tickets (the count is 0), its bots never came back.
	if Registry.COMMON.DONT_SPAWN_BOTS_ON_LAST_CONQUEST_TICKET and Globals.IsConquest and not Globals.IsCtf
		and TicketManager:GetTicketCount(p_Bot.m_Player.teamId) < 2 then
		-- Only one ticket left: don't spawn.
		return
	end

	local s_SpawnMode = p_Bot:GetSpawnMode()

	if s_SpawnMode == BotSpawnModes.RespawnFixedPath then -- Fixed Way.
		local s_WayIndex = p_Bot:GetWayIndex()
		local s_RandIndex = MathUtils:GetRandomInt(1, #m_NodeCollection:Get(nil, s_WayIndex))

		---@type SpawnSet
		local s_SpawnSet = {
			PlayerVarOfBot = nil,
			UseRandomWay = false,
			ActiveWayIndex = s_WayIndex,
			IndexOnPath = s_RandIndex,
			Team = nil,
			Bot = p_Bot
		}
		self._SpawnSets[#self._SpawnSets + 1] = s_SpawnSet
	elseif s_SpawnMode == BotSpawnModes.RespawnRandomPath then -- Random Way.
		---@type SpawnSet
		local s_SpawnSet = {
			PlayerVarOfBot = nil,
			UseRandomWay = true,
			ActiveWayIndex = 0,
			IndexOnPath = 0,
			Team = nil,
			Bot = p_Bot
		}
		self._SpawnSets[#self._SpawnSets + 1] = s_SpawnSet
	end
end

-- =============================================
-- Functions
-- =============================================

-- =============================================
-- Public Functions
-- =============================================
function BotSpawner:UpdateBotNames()
	self._SpawnSets = {}
	local s_TimeToWait = (#m_BotManager:GetBots() * Registry.BOT.BOT_DESTROY_DELAY) + 1.0
	m_BotManager:DestroyAll()
	m_BotManager:RefreshTables()
	self._FirstSpawnInLevel = true
	self._FirstSpawnDelay = s_TimeToWait
end

function BotSpawner:UpdateBotAmountAndTeam()
	-- Keep Slot for next player.
	if Config.KeepOneSlotForPlayers then
		local s_PlayerLimit = Globals.MaxPlayers - 1
		local s_AmountToDestroy = PlayerManager:GetPlayerCount() - s_PlayerLimit

		if s_AmountToDestroy > 0 then
			m_BotManager:DestroyAll(s_AmountToDestroy)
		end
	end

	-- If update active, do nothing.
	if self._UpdateActive then
		return
	else
		self._UpdateActive = true
	end

	-- Find all needed vars.
	local s_BotCount = m_BotManager:GetActiveBotCount()
	local s_PlayerCount = 0

	local s_PlayerTeam = m_BotManager:GetPlayerTeam()
	local s_CountPlayers = {}
	local s_TeamCount = {}
	local s_CountBots = {}
	local s_TargetTeamCount = {}
	-- Bots and players that are there, without the places held for the vehicles (s_BotsToDelay).
	local s_PresentCount = {}

	local s_BotsToDelay = {}

	for i = 1, Globals.NrOfTeams do
		s_CountPlayers[i] = 0
		s_BotsToDelay[i] = 0
		s_CountBots[i] = m_BotManager:GetActiveBotCount(i) -- + m_BotManager:GetInactiveBotCount()
		s_TargetTeamCount[i] = 0
		local s_TempPlayers = PlayerManager:GetPlayersByTeam(i)

		if self._DelayDirectSpawn > -5.0 then
			s_BotsToDelay[i] = #g_GameDirector:GetSpawnableVehicle(i)
		end

		for l_Index = 1, #s_TempPlayers do
			local l_Player = s_TempPlayers[l_Index]
			if not m_Utilities:isBot(l_Player) then
				s_CountPlayers[i] = s_CountPlayers[i] + 1
			end
		end

		-- The places held for the vehicles only hold back new spawns: they never kill a bot. Their number grows when a
		-- vehicle spawns late (the second jet on Firestorm), which killed the bot that spawned last ("balance").
		s_PresentCount[i] = s_CountBots[i] + s_CountPlayers[i]
		s_TeamCount[i] = s_PresentCount[i] + s_BotsToDelay[i]
		s_PlayerCount = s_PlayerCount + s_CountPlayers[i]
	end

	-- The debug-bridge watches the game without a player: spawn the bots as if one player joined the player-team. The
	-- player isn't there, so it takes no place of a bot (the other team had one bot more in all tests).
	-- Not on TDM: creating a bot-player (PlayerManager:CreatePlayer) on a TDM-server without a real player crashes it
	-- (debug command "tdm_bots" to try anyway).
	if s_PlayerCount == 0 and m_DebugBridge:IsEnabled() and (not Globals.IsTdm or m_DebugBridge.m_TdmBots) then
		s_CountPlayers[s_PlayerTeam] = 1
		s_PlayerCount = 1
	end

	self._NrOfPlayers = s_PlayerCount

	-- Kill and destroy bots, if no player left.
	if s_PlayerCount == 0 then
		if s_BotCount > 0 then
			m_BotManager:KillAll(nil, nil, 'no_players') -- Trigger once.
		else
			self._UpdateActive = false
		end

		return
	end


	-- KEEP PLAYERCOUNT.
	if Globals.SpawnMode == SpawnModes.keep_playercount then
		if Config.SpawnInBothTeams then
			for i = 1, Globals.NrOfTeams do
				s_TargetTeamCount[i] = math.floor(Config.InitNumberOfBots / Globals.NrOfTeams)
			end
		else
			for i = 1, Globals.NrOfTeams do
				if s_PlayerTeam == i then
					s_TargetTeamCount[i] = 0
				else
					s_TargetTeamCount[i] = math.floor(Config.InitNumberOfBots / (Globals.NrOfTeams - 1))
				end
			end
		end
		-- Limit team count.
		for i = 1, Globals.NrOfTeams do
			if Globals.NrOfTeams == 2 then
				if i == s_PlayerTeam then
					s_TargetTeamCount[i] = math.floor((s_TargetTeamCount[i] * Config.FactorPlayerTeamCount) + 0.5)
				else
					s_TargetTeamCount[i] = math.floor((s_TargetTeamCount[i] * (2 - Config.FactorPlayerTeamCount)) + 0.5)
				end
			end

			if s_TargetTeamCount[i] > Globals.MaxBotsPerTeam then
				s_TargetTeamCount[i] = Globals.MaxBotsPerTeam
			end
		end

		for i = 1, Globals.NrOfTeams do
			if s_TeamCount[i] < s_TargetTeamCount[i] then
				self:SpawnWayBots(s_TargetTeamCount[i] - s_TeamCount[i], true, 0, 0, i)
			elseif s_PresentCount[i] > s_TargetTeamCount[i] and s_CountBots[i] > 0 then
				m_BotManager:KillAll(s_PresentCount[i] - s_TargetTeamCount[i], i, 'balance')
			end
		end

		-- Move players if needed.
		if s_PlayerCount >= Registry.BOT_TEAM_BALANCING.THRESHOLD then -- Use threshold.
			local s_MinTargetPlayersPerTeam = math.floor(s_PlayerCount / Globals.NrOfTeams) -
				Registry.BOT_TEAM_BALANCING.ALLOWED_DIFFERENCE

			for i = 1, Globals.NrOfTeams do
				if s_CountPlayers[i] < s_MinTargetPlayersPerTeam then
					local s_Players = PlayerManager:GetPlayers()
					for l_Index = 1, #s_Players do
						local l_Player = s_Players[l_Index]
						-- Only move dead real players; bots are balanced by spawning and killing above.
						if l_Player.soldier == nil and l_Player.teamId ~= i and not m_Utilities:isBot(l_Player) then
							local s_OldTeam = l_Player.teamId
							l_Player.teamId = i
							s_CountPlayers[i] = s_CountPlayers[i] + 1
							if s_OldTeam ~= 0 then
								s_CountPlayers[s_OldTeam] = s_CountPlayers[s_OldTeam] - 1
							end
						end

						if s_CountPlayers[i] >= s_MinTargetPlayersPerTeam then
							break
						end
					end
				end
			end
		end

		-- BALANCED teams.
	elseif Globals.SpawnMode == SpawnModes.balanced_teams then
		local s_maxPlayersInOneTeam = 0

		for i = 1, Globals.NrOfTeams do
			if s_CountPlayers[i] > s_maxPlayersInOneTeam then
				s_maxPlayersInOneTeam = s_CountPlayers[i]
			end
		end

		local targetCount = Config.InitNumberOfBots +
			math.floor(((s_maxPlayersInOneTeam - 1) * Config.NewBotsPerNewPlayer) + 0.5)

		for i = 1, Globals.NrOfTeams do
			s_TargetTeamCount[i] = math.floor(targetCount / (Globals.NrOfTeams / 2))

			if s_TargetTeamCount[i] > Globals.MaxBotsPerTeam then
				s_TargetTeamCount[i] = Globals.MaxBotsPerTeam
			end

			if Globals.NrOfTeams == 2 and i == s_PlayerTeam then
				s_TargetTeamCount[i] = math.floor((s_TargetTeamCount[i] * Config.FactorPlayerTeamCount) + 0.5)
			end

			if Globals.IsRush and i == TeamId.Team2 then
				s_TargetTeamCount[i] = math.floor((s_TargetTeamCount[i] * Registry.BOT_SPAWN.RUSH_DEFENDER_FACTOR) + 0.5)
			end
		end

		for i = 1, Globals.NrOfTeams do
			if s_TeamCount[i] < s_TargetTeamCount[i] then
				self:SpawnWayBots(s_TargetTeamCount[i] - s_TeamCount[i], true, 0, 0, i)
			elseif s_PresentCount[i] > s_TargetTeamCount[i] then
				m_BotManager:KillAll(s_PresentCount[i] - s_TargetTeamCount[i], i, 'balance')
			end
		end

		-- INCREMENT WITH PLAYER.
	elseif Globals.SpawnMode == SpawnModes.increment_with_players then
		if Config.SpawnInBothTeams then
			for i = 1, Globals.NrOfTeams do
				s_TargetTeamCount[i] = 0

				if s_CountPlayers[i] > 0 then
					for j = 1, Globals.NrOfTeams do
						if i ~= j then
							local s_TempCount = Config.InitNumberOfBots +
								math.floor(((s_CountPlayers[i] - 1) * Config.NewBotsPerNewPlayer) + 0.5)

							if s_TempCount > s_TargetTeamCount[j] then
								s_TargetTeamCount[j] = s_TempCount
							end
						end
					end
				end
			end

			-- Limit team count.
			for i = 1, Globals.NrOfTeams do
				if s_TargetTeamCount[i] > Globals.MaxBotsPerTeam then
					s_TargetTeamCount[i] = Globals.MaxBotsPerTeam
				end
			end

			for i = 1, Globals.NrOfTeams do
				if s_TeamCount[i] < s_TargetTeamCount[i] then
					self:SpawnWayBots(s_TargetTeamCount[i] - s_TeamCount[i], true, 0, 0, i)
				elseif s_PresentCount[i] > s_TargetTeamCount[i] and s_CountBots[i] > 0 then
					m_BotManager:KillAll(s_PresentCount[i] - s_TargetTeamCount[i], i, 'balance')
				end
			end
		else
			-- Check for bots in wrong team.
			for i = 1, Globals.NrOfTeams do
				if i == s_PlayerTeam and s_CountBots[i] > 0 then
					m_BotManager:KillAll(nil, i, 'balance')
				end
			end

			local s_TargetBotCount = Config.InitNumberOfBots +
				math.floor(((s_PlayerCount - 1) * Config.NewBotsPerNewPlayer) + 0.5)
			local s_TargetBotCountPerEnemyTeam = math.floor(s_TargetBotCount / (Globals.NrOfTeams - 1))

			if s_TargetBotCountPerEnemyTeam > Globals.MaxBotsPerTeam then
				s_TargetBotCountPerEnemyTeam = Globals.MaxBotsPerTeam
			end

			for i = 1, Globals.NrOfTeams do
				if i ~= s_PlayerTeam then
					if s_TeamCount[i] < s_TargetBotCountPerEnemyTeam then
						self:SpawnWayBots(s_TargetBotCountPerEnemyTeam - s_TeamCount[i], true, 0, 0, i)
					elseif s_PresentCount[i] > s_TargetBotCountPerEnemyTeam then
						m_BotManager:KillAll(s_PresentCount[i] - s_TargetBotCountPerEnemyTeam, i, 'balance')
					end
				end
			end
		end
		-- FIXED NUMBER TO SPAWN.
	elseif Globals.SpawnMode == SpawnModes.fixed_number then
		if Config.SpawnInBothTeams then
			for i = 1, Globals.NrOfTeams do
				s_TargetTeamCount[i] = math.floor(Config.InitNumberOfBots / Globals.NrOfTeams)

				if Globals.NrOfTeams == 2 then
					if i == s_PlayerTeam then
						s_TargetTeamCount[i] = math.floor((s_TargetTeamCount[i] * Config.FactorPlayerTeamCount) + 0.5)
					else
						s_TargetTeamCount[i] = math.floor((s_TargetTeamCount[i] * (2 - Config.FactorPlayerTeamCount)) + 0.5)
					end
				end

				if s_TargetTeamCount[i] > Globals.MaxBotsPerTeam then
					s_TargetTeamCount[i] = Globals.MaxBotsPerTeam
				end
			end

			for i = 1, Globals.NrOfTeams do
				if s_TeamCount[i] < s_TargetTeamCount[i] then
					self:SpawnWayBots(s_TargetTeamCount[i] - s_TeamCount[i], true, 0, 0, i)
				elseif s_PresentCount[i] > s_TargetTeamCount[i] and s_CountBots[i] > 0 then
					m_BotManager:KillAll(s_PresentCount[i] - s_TargetTeamCount[i], i, 'balance')
				end
			end
		else
			-- Check for bots in wrong team.
			for i = 1, Globals.NrOfTeams do
				if i == s_PlayerTeam and s_CountBots[i] > 0 then
					m_BotManager:KillAll(nil, i, 'balance')
				end
			end

			local s_TargetBotCount = Config.InitNumberOfBots
			local s_TargetBotCountPerEnemyTeam = math.floor(s_TargetBotCount / (Globals.NrOfTeams - 1))

			if s_TargetBotCountPerEnemyTeam > Globals.MaxBotsPerTeam then
				s_TargetBotCountPerEnemyTeam = Globals.MaxBotsPerTeam
			end

			for i = 1, Globals.NrOfTeams do
				if i ~= s_PlayerTeam then
					if s_TeamCount[i] < s_TargetBotCountPerEnemyTeam then
						self:SpawnWayBots(s_TargetBotCountPerEnemyTeam - s_TeamCount[i], true, 0, 0, i)
					elseif s_PresentCount[i] > s_TargetBotCountPerEnemyTeam then
						m_BotManager:KillAll(s_PresentCount[i] - s_TargetBotCountPerEnemyTeam, i, 'balance')
					end
				end
			end
		end
	elseif Globals.SpawnMode == SpawnModes.manual then
		if self._FirstSpawnInLevel then
			for i = 1, Globals.NrOfTeams do
				self:SpawnWayBots(s_TeamCount[i] - s_CountPlayers[i], true, 0, 0, i)
			end
		end
	end
end

---@param p_ExistingBot Bot|nil
---@param p_Name string
---@param p_TeamId TeamId|integer
---@param p_SquadId SquadId|integer
---@return Bot|nil
function BotSpawner:GetBot(p_ExistingBot, p_Name, p_TeamId, p_SquadId)
	if p_ExistingBot ~= nil then
		return p_ExistingBot
	else
		local s_Bot = m_BotManager:CreateBot(p_Name, p_TeamId, p_SquadId)

		if s_Bot == nil then
			m_Logger:Error("Failed to create bot")
			return nil
		end

		if (TeamSquadManager:GetSquadPlayerCount(p_TeamId, p_SquadId) == 1) then
			s_Bot.m_Player:SetSquadLeader(true, false)
		end

		return s_Bot
	end
end

-- =============================================
-- Spawn Bots in Row / Tower / Grid / Line
-- =============================================

---@param p_Player Player
---@param p_Length integer
---@param p_Spacing number
function BotSpawner:SpawnBotRow(p_Player, p_Length, p_Spacing)
	Globals.SpawnMode = SpawnModes.manual

	local s_TeamId = m_BotManager:GetBotTeam()
	for i = 1, p_Length do
		local s_Name = m_BotCreator:GetNextBotName(self:_GetSpawnBotKit(s_TeamId), s_TeamId)

		if s_Name ~= nil then
			local s_Transform = LinearTransform()
			s_Transform.trans = p_Player.soldier.worldTransform.trans:Clone() + (p_Player.soldier.worldTransform.forward:Clone() * i * p_Spacing)
			local s_Bot = m_BotManager:CreateBot(s_Name, s_TeamId, SquadId.SquadNone)

			if not s_Bot then
				return
			end
			m_BotCreator:SetAttributesToBot(s_Bot)
			s_Bot:SetVarsStatic(p_Player)
			self:_SpawnBot(s_Bot, s_Transform, true)
		end
	end
end

---@param p_Player Player
---@param p_Height integer
function BotSpawner:SpawnBotTower(p_Player, p_Height)
	Globals.SpawnMode = SpawnModes.manual

	local s_TeamId = m_BotManager:GetBotTeam()
	for i = 1, p_Height do
		local s_Name = m_BotCreator:GetNextBotName(self:_GetSpawnBotKit(s_TeamId), s_TeamId)

		if s_Name ~= nil then
			local s_Yaw = p_Player.input.authoritativeAimingYaw
			local s_Transform = LinearTransform()
			s_Transform.trans.x = p_Player.soldier.worldTransform.trans.x + (math.cos(s_Yaw + (math.pi / 2)))
			s_Transform.trans.y = p_Player.soldier.worldTransform.trans.y + ((i - 1) * 1.8)
			s_Transform.trans.z = p_Player.soldier.worldTransform.trans.z + (math.sin(s_Yaw + (math.pi / 2)))
			local s_Bot = m_BotManager:CreateBot(s_Name, s_TeamId, SquadId.SquadNone)

			if not s_Bot then
				return
			end
			m_BotCreator:SetAttributesToBot(s_Bot)
			s_Bot:SetVarsStatic(p_Player)
			self:_SpawnBot(s_Bot, s_Transform, true)
		end
	end
end

---@param p_Player Player
---@param p_Rows integer
---@param p_Columns integer
---@param p_Spacing number
function BotSpawner:SpawnBotGrid(p_Player, p_Rows, p_Columns, p_Spacing)
	Globals.SpawnMode = SpawnModes.manual

	local s_TeamId = m_BotManager:GetBotTeam()
	for i = 1, p_Rows do
		for j = 1, p_Columns do
			local s_Name = m_BotCreator:GetNextBotName(self:_GetSpawnBotKit(s_TeamId), s_TeamId)

			if s_Name ~= nil then
				local s_Yaw = p_Player.input.authoritativeAimingYaw
				local s_Transform = LinearTransform()
				s_Transform.trans.x = p_Player.soldier.worldTransform.trans.x + (i * math.cos(s_Yaw + (math.pi / 2)) * p_Spacing) +
					((j - 1) * math.cos(s_Yaw) * p_Spacing)
				s_Transform.trans.y = p_Player.soldier.worldTransform.trans.y
				s_Transform.trans.z = p_Player.soldier.worldTransform.trans.z + (i * math.sin(s_Yaw + (math.pi / 2)) * p_Spacing) +
					((j - 1) * math.sin(s_Yaw) * p_Spacing)
				local s_Bot = m_BotManager:CreateBot(s_Name, s_TeamId, SquadId.SquadNone)

				if not s_Bot then
					return
				end

				m_BotCreator:SetAttributesToBot(s_Bot)
				s_Bot:SetVarsStatic(p_Player)
				self:_SpawnBot(s_Bot, s_Transform, true)
			end
		end
	end
end

---@param p_Amount integer|number
---@param p_UseRandomWay boolean
---@param p_ActiveWayIndex? integer
---@param p_IndexOnPath? integer
---@param p_TeamId? TeamId|integer
function BotSpawner:SpawnWayBots(p_Amount, p_UseRandomWay, p_ActiveWayIndex, p_IndexOnPath, p_TeamId)
	-- A level the mesh covers whole needs no paths (the cut drops them all, XP2_Office Domination): the bots spawn at the
	-- spawns of the game and start on the mesh.
	if m_NodeCollection:GetNrOfPaths() <= 0 and not (m_NavZones:GetMesh() ~= nil and self:_UseGameSpawn()) then
		-- Once per level: this is asked every update (XP5_001 CTF: every 2 s).
		if not self._NoPathsWarned then
			self._NoPathsWarned = true
			m_Logger:Warning("No paths found. Can't spawn way-bots.")
		end
		return
	end

	if p_Amount <= 0 then
		m_Logger:Warning("can't spawn zero or negative amount of bots")
	end

	-- Check for amount available.
	local s_PlayerLimit = Globals.MaxPlayers

	if Config.KeepOneSlotForPlayers then
		s_PlayerLimit = s_PlayerLimit - 1
	end

	local s_InactiveBots = m_BotManager:GetBotCount() - m_BotManager:GetActiveBotCount()
	local s_SlotsLeft = s_PlayerLimit - (PlayerManager:GetPlayerCount() - s_InactiveBots)

	if p_Amount > s_SlotsLeft then
		p_Amount = s_SlotsLeft
	end

	for _ = 1, p_Amount do
		---@type SpawnSet
		local s_SpawnSet = {
			PlayerVarOfBot = nil,
			UseRandomWay = p_UseRandomWay,
			ActiveWayIndex = p_ActiveWayIndex or 0,
			IndexOnPath = p_IndexOnPath or 0,
			Team = p_TeamId,
			Bot = nil
		}
		self._SpawnSets[#self._SpawnSets + 1] = s_SpawnSet
	end
end

function BotSpawner:UpdateGmWeapon(p_Bot)
	local s_SoldierWeapon = SoldierWeapon(p_Bot.m_Player.soldier.weaponsComponent.weapons[1])
	if p_Bot.m_ActiveGmWeaponName == nil or s_SoldierWeapon.name ~= p_Bot.m_ActiveGmWeaponName then
		local s_Name = s_SoldierWeapon.name
		local s_UnlockPathParts = s_Name:split('/')
		local s_NameOfWeapon = s_UnlockPathParts[#s_UnlockPathParts]

		-- replace invalid weapon-names
		for l_key, l_value in pairs(GmSpecialWeapons) do
			if s_NameOfWeapon == l_key then
				s_NameOfWeapon = l_value
				break
			end
		end

		s_UnlockPathParts[#s_UnlockPathParts] = "U_" .. s_NameOfWeapon
		local s_unlock_path = ""
		for i = 1, #s_UnlockPathParts do
			s_unlock_path = s_unlock_path .. s_UnlockPathParts[i]
			if i < #s_UnlockPathParts then
				s_unlock_path = s_unlock_path .. "/"
			end
		end

		local s_newWeapon = Weapon(s_NameOfWeapon, '', {}, WeaponTypes.None, s_unlock_path)
		s_newWeapon:learnStatsValues()

		p_Bot.m_Primary = s_newWeapon
		p_Bot.m_ActiveWeapon = s_newWeapon

		p_Bot.m_ActiveGmWeaponName = s_SoldierWeapon.name
	end
end

function BotSpawner:ClearSpawnSets()
	if #self._SpawnSets > 0 then
		self._SpawnSets = {}
	end
end

-- =============================================
-- Private Functions
-- =============================================

-- =============================================
-- New Spawn Method
-- =============================================

---@param p_Bot Bot
function BotSpawner:_SelectLoadout(p_Bot)
	local s_WriteNewKit = self:_NeedsNewWeapons(p_Bot)

	local s_BotColor = self:_GetColor(p_Bot)
	local s_BotKit = p_Bot.m_Kit

	p_Bot:ResetSpawnVars()
	-- Killed in a vehicle: on foot now (else it attacked as that vehicle, GetAttackPriority).
	p_Bot.m_ActiveVehicle = nil
	local s_Team = "US"

	if p_Bot.m_Player.teamId % 2 == 0 then
		s_Team = "RU"
	end

	self:_SetBotWeapons(p_Bot, s_BotKit, s_Team, s_WriteNewKit)

	if p_Bot.m_Player.selectedKit == nil then
		-- SoldierBlueprint
		p_Bot.m_Player.selectedKit = ResourceManager:SearchForInstanceByGuid(Guid('261E43BF-259B-41D2-BF3B-9AE4DDA96AD2'))
	end

	self:_SetKitAndAppearance(p_Bot, s_BotKit, s_BotColor)
end

---Spawn at the spawn-points of the game (Globals.UseGameSpawn) instead of on waypoints. Always in conquest and rush: on
---a level with a mesh the bots start on it (Bot:TryEnterZoneAt), the paths have no names of objectives to spawn at;
---without one (a community mapfile) on the closest path (OnEngineUpdate). On random waypoints they spawned outside the
---combat area of the stage (MP_Subway rush without its mesh: 182 of 496 spawns died 10 s later).
---@return boolean
function BotSpawner:_UseGameSpawn()
	-- Capture the flag without a mesh: on the waypoints (its paths have no objectives, the bots walk them as in a
	-- deathmatch).
	return Globals.UseGameSpawn or (Globals.IsConquest and not (Globals.IsCtf and m_NavZones:GetMesh() == nil))
		or Globals.IsRush
end

---@param p_Bot Bot
---@param p_Near Vec3|nil rush, conquest: the spawn closest to this position (the vehicle the bot spawns for)
function BotSpawner:_TriggerSpawn(p_Bot, p_Near)
	local s_CurrentGameMode = SharedUtils:GetCurrentGameMode()

	if s_CurrentGameMode == nil then
		m_Logger:Error("CurrentGameMode returned nil. ")
		return
	end

	if s_CurrentGameMode:match("DeathMatch") or
		s_CurrentGameMode:match("Domination") or
		s_CurrentGameMode:match("GunMaster") or
		s_CurrentGameMode:match("Scavenger") or
		s_CurrentGameMode:match("TankSuperiority") or
		s_CurrentGameMode:match("CaptureTheFlag") then
		self:_DeathMatchSpawn(p_Bot)
	elseif s_CurrentGameMode:match("Rush") then
		-- Seems to be the same as DeathMatchSpawn.
		-- But it has vehicles.
		self:_RushSpawn(p_Bot, p_Near)
	elseif s_CurrentGameMode:match("Conquest") or s_CurrentGameMode:match("BFLAG") then
		-- event + target spawn ("ID_H_US_B", "_ID_H_US_HQ", etc.)
		-- BFLAG (a mod, conquest small of MP_001 around B): at A and C, each owned by a team, it has no HQs.
		self:_ConquestSpawn(p_Bot, p_Near)
	elseif s_CurrentGameMode:match("AirSuperiority") then
		self:_AirSuperioritySpawn(p_Bot)
	end
end

---@param p_Bot Bot
function BotSpawner:_DeathMatchSpawn(p_Bot)
	local s_Event = ServerPlayerEvent("Spawn", p_Bot.m_Player, true, false, false, false, false, false,
		p_Bot.m_Player.teamId)
	local s_EntityIterator = EntityManager:GetIterator("ServerCharacterSpawnEntity")
	local s_Entity = s_EntityIterator:Next()

	while s_Entity do
		if s_Entity.data:Is('CharacterSpawnReferenceObjectData') then
			if CharacterSpawnReferenceObjectData(s_Entity.data).team == p_Bot.m_Player.teamId then
				s_Entity:FireEvent(s_Event)
				return
			end
		end

		s_Entity = s_EntityIterator:Next()
	end
end

---@param p_Bot Bot
---@param p_Near Vec3|nil the spawn closest to this position, else the first one
function BotSpawner:_RushSpawn(p_Bot, p_Near)
	local s_Event = ServerPlayerEvent("Spawn", p_Bot.m_Player, true, false, false, false, false, false,
		p_Bot.m_Player.teamId)
	local s_EntityIterator = EntityManager:GetIterator("ServerCharacterSpawnEntity")
	local s_Entity = s_EntityIterator:Next()
	-- [1]: spawns without a vehicle-spawn on their bus, [2]: with one (a spawn into the vehicle). The B2K levels have
	-- one on the bus of all their spawns (XP1_003: no spawn left, no bot spawned): those are taken if there is no other.
	local s_Best = {}
	local s_BestDistance = { math.huge, math.huge }

	while s_Entity do
		if s_Entity.data:Is('CharacterSpawnReferenceObjectData') then
			-- Only the spawns of the current stage are enabled.
			if CharacterSpawnReferenceObjectData(s_Entity.data).team == p_Bot.m_Player.teamId and SpawnEntity(s_Entity).enabled then
				local s_Kind = 1
				for l_Index = 1, #s_Entity.bus.entities do
					local l_Entity = s_Entity.bus.entities[l_Index]
					if l_Entity:Is("ServerVehicleSpawnEntity") then
						s_Kind = 2
						break
					end
				end

				local s_Distance = p_Near ~= nil and SpawnEntity(s_Entity).transform.trans:Distance(p_Near) or 0.0
				if s_Best[s_Kind] == nil or s_Distance < s_BestDistance[s_Kind] then
					s_Best[s_Kind] = s_Entity
					s_BestDistance[s_Kind] = s_Distance
				end
				if s_Kind == 1 and p_Near == nil then
					break
				end
			end
		end

		s_Entity = s_EntityIterator:Next()
	end

	local s_Spawn = s_Best[1] or s_Best[2]
	if s_Spawn ~= nil then
		s_Spawn:FireEvent(s_Event)
	end
end

---@param p_Bot Bot
function BotSpawner:_AirSuperioritySpawn(p_Bot)
	local s_Event = ServerPlayerEvent("Spawn", p_Bot.m_Player, true, false, false, false, false, false,
		p_Bot.m_Player.teamId)
	local s_EntityIterator = EntityManager:GetIterator("ServerCharacterSpawnEntity")
	local s_Entity = s_EntityIterator:Next()

	while s_Entity do
		if s_Entity.data:Is('CharacterSpawnReferenceObjectData') then
			if CharacterSpawnReferenceObjectData(s_Entity.data).team == p_Bot.m_Player.teamId then
				-- Only spawn at a spawn that has a vehicle (the jet). Keep looking otherwise.
				for l_Index = 1, #s_Entity.bus.entities do
					local l_Entity = s_Entity.bus.entities[l_Index]
					if l_Entity:Is("ServerVehicleSpawnEntity") then
						s_Entity:FireEvent(s_Event)
						return
					end
				end
			end
		end

		s_Entity = s_EntityIterator:Next()
	end
end

-- Seconds a bot let through to a vehicle counts as on its way into it (_SeatLeft).
local SEAT_CLAIM_TIME = 5.0

---Whether the bot gets into a vehicle when it spawns (_GetSpecialSpawnEnity): more vehicles of the base than bots that
---spawned a moment ago and aren't placed yet (_BotsWithoutPath) - at the start of the round all bots saw the same free
---vehicle, a few got in, the others stood in the hangar of the carrier.
---@param p_Bot Bot
---@return boolean
function BotSpawner:_SeatLeft(p_Bot)
	local s_TeamId = p_Bot.m_Player.teamId
	local s_Type, s_Entity = self:_GetSpecialSpawnEnity(p_Bot, s_TeamId)
	if s_Entity == nil then
		return false
	end
	-- Bots let through a moment ago (their soldier may not be there yet when the next one asks).
	local s_Now = SharedUtils:GetTime()
	local s_Claims = self._SeatClaims[s_TeamId] or {}
	for l_Index = #s_Claims, 1, -1 do
		if s_Now - s_Claims[l_Index] > SEAT_CLAIM_TIME then
			table.remove(s_Claims, l_Index)
		end
	end
	self._SeatClaims[s_TeamId] = s_Claims
	local s_Pending = #s_Claims
	for l_Index = 1, #self._BotsWithoutPath do
		local l_Bot = self._BotsWithoutPath[l_Index]
		-- Spawned, not placed yet (the bots waiting here are in the list as well, without a soldier).
		if l_Bot ~= p_Bot and l_Bot.m_Player ~= nil and l_Bot.m_Player.teamId == s_TeamId and l_Bot.m_Player.soldier ~= nil then
			s_Pending = s_Pending + 1
		end
	end
	local s_Left = s_Pending == 0
	if s_Type == "SpawnInVehicle" then
		-- One bot each: the first one in takes the vehicle off the list (GameDirector:OnVehicleEnter).
		s_Left = #g_GameDirector:GetSpawnableVehicle(s_TeamId) > s_Pending
	end
	if s_Left then
		s_Claims[#s_Claims + 1] = s_Now
	end
	return s_Left
end

-- Seconds a bot waits at most instead of spawning where no way leads on (_ConquestSpawn): spawned there it only gets
-- stuck, waiting it still spawns into a vehicle there or at a mate as soon as there is one. The limit only in case the
-- spawn was taken for a dead end by mistake.
local DEAD_END_WAIT_TIME = 180.0

---A bot that can't spawn now tries again after its respawn delay (Bot:_UpdateRespawn). One that never spawned doesn't
---respawn yet: it counted as inactive and the next spawn-set took it instead of a new bot. Spawned by hand, 13 of 31 bots
---came (XP1_004 conquest assault).
---@param p_Bot Bot
function BotSpawner:_WaitForSpawn(p_Bot)
	if p_Bot:GetSpawnMode() == BotSpawnModes.NoRespawn then
		p_Bot:SetVarsWay(nil, true, 0, 0, false)
	end
end

---@param p_Bot Bot
--TODO: handle spawn-logic here as well (unify it?)
---@param p_Near Vec3|nil the capture point (or HQ) closest to this position (the vehicle the bot spawns for)
function BotSpawner:_ConquestSpawn(p_Bot, p_Near)
	local s_Event = ServerPlayerEvent("Spawn", p_Bot.m_Player, true, false, false, false, false, false,
		p_Bot.m_Player.teamId)
	local s_Reason = 'vehicle'
	local s_BestSpawnPoint = p_Near and self:_FindSpawnPointNear(p_Bot.m_Player.teamId, p_Near)
	if s_BestSpawnPoint == nil then
		s_Reason = 'attacked'
		s_BestSpawnPoint = self:_FindAttackedSpawnPoint(p_Bot.m_Player.teamId)
	end

	if s_BestSpawnPoint == nil then
		s_Reason = 'front'
		s_BestSpawnPoint = self:_FindClosestSpawnPoint(p_Bot.m_Player.teamId)
	end

	if s_BestSpawnPoint == nil then
		-- No error: the attackers of conquest assault without a flag have no spawn at all (no HQ), every bot tried again
		-- every few seconds (70 log lines a minute, XP1_001).
		m_Logger:Write("No valid spawn point found for team " .. tostring(p_Bot.m_Player.teamId))
		self:_WaitForSpawn(p_Bot)
		return
	end

	-- The only spawn leads nowhere (no capture point of the team, the HQ on a carrier): only into a vehicle there or at a
	-- mate away from it. Else the bot waits (it tries again after its respawn delay): spawned it got stuck and was killed
	-- 50 s later, one after the other (XP1_004 conquest assault). Not for ever: DEAD_END_WAIT_TIME at most. Not without
	-- vehicles: no seat ever comes, nobody spawned at all (XP3_Desert conquest large with UseVehicles off).
	if s_Reason == 'front' and Config.UseVehicles then
		local s_Position = SpawnEntity(s_BestSpawnPoint).transform.trans
		local s_Now = SharedUtils:GetTime()
		if not self:_SeatLeft(p_Bot) and (p_Bot._DeadEndSince == nil or s_Now - p_Bot._DeadEndSince < DEAD_END_WAIT_TIME)
			and g_GameDirector:IsDeadEndSpawn(s_Position, p_Bot.m_Player.teamId, p_Bot.m_Player.squadId) then
			p_Bot._DeadEndSince = p_Bot._DeadEndSince or s_Now
			self:_WaitForSpawn(p_Bot)
			return
		end
	end
	p_Bot._DeadEndSince = nil

	if m_DebugBridge.m_Enabled then
		local s_Data = CharacterSpawnReferenceObjectData(s_BestSpawnPoint.data)
		m_DebugBridge:Event('spawn_choice', {
			bot = p_Bot.m_Id,
			team = p_Bot.m_Player.teamId,
			reason = s_Reason,
			spawnTeam = s_Data.team,
			pos = DebugBridge.Vec(SpawnEntity(s_BestSpawnPoint).transform.trans),
		})
	end
	s_BestSpawnPoint:FireEvent(s_Event)
end

---The spawn-entity of the capture point (or HQ) for the team: the one of the team on its bus, else the one without a
---team. The data-team of the spawn-entities doesn't tell HQ from flag (the HQ of MP_012 has one without a team, its
---flags one per team): that is Utilities:IsHq.
---@param p_CapturePoint CapturePointEntity
---@param p_TeamId TeamId|integer
---@return Entity|nil @ServerCharacterSpawnEntity
local function _SpawnOf(p_CapturePoint, p_TeamId)
	local s_Neutral = nil
	for l_Index = 1, #p_CapturePoint.bus.entities do
		local l_Entity = p_CapturePoint.bus.entities[l_Index]
		if l_Entity:Is('ServerCharacterSpawnEntity') then
			local s_Team = CharacterSpawnReferenceObjectData(l_Entity.data).team
			if s_Team == p_TeamId then
				return l_Entity
			elseif s_Team == 0 and s_Neutral == nil then
				s_Neutral = l_Entity
			end
		end
	end
	return s_Neutral
end

---The capture points and HQs of the level: { Entity, Spawn (of the team), Hq, Own (held by the team) }.
---@param p_TeamId TeamId|integer
---@return table[]
local function _CapturePoints(p_TeamId)
	local s_Result = {}
	local s_EntityIterator = EntityManager:GetIterator("ServerCapturePointEntity")
	local s_Entity = s_EntityIterator:Next()
	while s_Entity do
		local s_CapturePoint = CapturePointEntity(s_Entity)
		s_Result[#s_Result + 1] = {
			Entity = s_CapturePoint,
			Spawn = _SpawnOf(s_CapturePoint, p_TeamId),
			Hq = m_Utilities:IsHq(s_CapturePoint),
			Own = s_CapturePoint.team == p_TeamId and s_CapturePoint.isControlled,
			Position = s_CapturePoint.transform.trans:Clone(),
		}
		s_Entity = s_EntityIterator:Next()
	end
	return s_Result
end

---The spawn of the team's capture point (or HQ) closest to the position.
---@param p_TeamId TeamId|integer
---@param p_Position Vec3
---@return Entity|nil @ServerCharacterSpawnEntity
function BotSpawner:_FindSpawnPointNear(p_TeamId, p_Position)
	local s_Best = nil
	local s_BestDistance = math.huge
	for _, l_Point in ipairs(_CapturePoints(p_TeamId)) do
		local s_Distance = l_Point.Position:Distance(p_Position)
		if l_Point.Own and l_Point.Spawn ~= nil and s_Distance < s_BestDistance then
			s_Best = l_Point.Spawn
			s_BestDistance = s_Distance
		end
	end
	return s_Best
end

---The capture point of the team the enemy takes right now (the one closest to being lost), not the HQ.
---@param p_TeamId TeamId|integer
---@return Entity|nil @ServerCharacterSpawnEntity
function BotSpawner:_FindAttackedSpawnPoint(p_TeamId)
	local s_Best = nil
	local s_LowestFlagLocation = 100.0
	for _, l_Point in ipairs(_CapturePoints(p_TeamId)) do
		if l_Point.Own and not l_Point.Hq and l_Point.Spawn ~= nil and l_Point.Entity.flagLocation < s_LowestFlagLocation then
			s_Best = l_Point.Spawn
			s_LowestFlagLocation = l_Point.Entity.flagLocation
		end
	end
	return s_Best
end

-- Capture points of the team at most this many metres farther from the front than the closest one are spawned at as
-- well (at random): not all bots at the same flag.
local SPAWN_FRONT_SPREAD = 60.0

---The spawn of a capture point of the team at the front: the one closest to a capture point the team doesn't hold (else
---to the HQ of the enemy), now and then one a bit farther back. The HQ only if the team holds no capture point: the bots
---are needed at the flags, not far behind them (vehicles in the HQ get their bots from _FindSpawnPointNear).
---@param p_TeamId TeamId|integer
---@return Entity|nil @ServerCharacterSpawnEntity
function BotSpawner:_FindClosestSpawnPoint(p_TeamId)
	local s_Own = {}
	local s_Hq = nil
	local s_Targets = {}
	local s_EnemyHqs = {}
	for _, l_Point in ipairs(_CapturePoints(p_TeamId)) do
		if l_Point.Own and l_Point.Spawn ~= nil then
			if l_Point.Hq then
				s_Hq = l_Point.Spawn
			else
				s_Own[#s_Own + 1] = l_Point
			end
		elseif not l_Point.Own and not l_Point.Hq then
			s_Targets[#s_Targets + 1] = l_Point.Position
		elseif l_Point.Hq and l_Point.Entity.team ~= p_TeamId then
			s_EnemyHqs[#s_EnemyHqs + 1] = l_Point.Position
		end
	end

	if #s_Own == 0 then
		return s_Hq
	end
	if #s_Targets == 0 then
		s_Targets = s_EnemyHqs
	end
	if #s_Targets == 0 then
		return s_Own[MathUtils:GetRandomInt(1, #s_Own)].Spawn
	end

	local s_Best = math.huge
	for l_Index = 1, #s_Own do
		local l_Own = s_Own[l_Index]
		l_Own.Front = math.huge
		for l_Target = 1, #s_Targets do
			l_Own.Front = math.min(l_Own.Front, l_Own.Position:Distance(s_Targets[l_Target]))
		end
		s_Best = math.min(s_Best, l_Own.Front)
	end
	local s_Candidates = {}
	for l_Index = 1, #s_Own do
		if s_Own[l_Index].Front <= s_Best + SPAWN_FRONT_SPREAD then
			s_Candidates[#s_Candidates + 1] = s_Own[l_Index].Spawn
		end
	end
	return s_Candidates[MathUtils:GetRandomInt(1, #s_Candidates)]
end

---Check to avoid the iteration through entities without need. If there are already 2 planes alive per team, don't even check.
---@param teamId TeamId|number
---@return boolean
function BotSpawner:CQMapSupportDynamicVehicleSpawnReinforncments(teamId)
	if Globals.MapHasDynamiJetSpawns and not self:_HasMaxPlanePlayers(teamId) then --
		return true
	end
	return false
end

---@return boolean
function BotSpawner:_HasMaxPlanePlayers(teamId)
	local planeCount = 0
	for _, playerData in pairs(g_PlayerData._Players) do
		if playerData.Vehicle == VehicleTypes.Plane and playerData.Team == teamId then
			planeCount = planeCount + 1
			if planeCount == 2 then
				return true
			end
		end
	end
	return false
end

local XP5_JET_BLUEPRINTS = {
	["XP5_002"] = {
		[TeamId.Team1] = "Vehicles/F18-F/F18_SpawnInAir",
		[TeamId.Team2] = "Vehicles/SU-35BM-E/SU-35BM-E_SpawnInAir"
	},
	["XP5_004"] = {
		[TeamId.Team1] = "Vehicles/F18-F/F18_SpawnInAir",
		[TeamId.Team2] = "Vehicles/SU-35BM-E/SU-35BM-E_SpawnInAir"
	}
}

function BotSpawner:_CheckAndGetAvailableJetSpawn(p_TeamId)
	local levelName = Globals.LevelName
	local expectedBlueprint = XP5_JET_BLUEPRINTS[levelName] and XP5_JET_BLUEPRINTS[levelName][p_TeamId]

	if not expectedBlueprint then
		return false, nil
	end

	local iter = EntityManager:GetIterator("ServerCharacterSpawnEntity")
	local spawn = iter:Next()

	while spawn do
		if spawn.data:Is('CharacterSpawnReferenceObjectData') then
			local spawnEntity = SpawnEntity(spawn)
			if spawnEntity.teamId == p_TeamId and spawnEntity.enabled and
				spawnEntity.spawnTimer == 0 and
				spawnEntity.spawnDelay == 0 and
				not spawnEntity.isControlled and
				spawnEntity.canSpawnMore and
				#spawnEntity.spawnedControllables == 0 then
				for _, child in ipairs(spawn.bus.entities) do
					if child:Is('ServerVehicleSpawnEntity') then
						local vehicleSpawnRef = VehicleSpawnReferenceObjectData(child.data) -- only using this to check the blueprint.
						local bp = vehicleSpawnRef.blueprint.name
						local childVehicleSpawnEntity = SpawnEntity(child)
						if bp == expectedBlueprint and childVehicleSpawnEntity.enabled and
							childVehicleSpawnEntity.spawnTimer == 0 and childVehicleSpawnEntity.teamId == p_TeamId
							and childVehicleSpawnEntity.spawnDelay == 0 and not childVehicleSpawnEntity.isControlled
							and childVehicleSpawnEntity.canSpawnMore and #childVehicleSpawnEntity.spawnedControllables == 0 then
							return true, spawn
						end
					end
				end
			end
		end
		spawn = iter:Next()
	end

	return false, nil
end

-- =============================================
-- Some more Functions
-- =============================================

---@param p_Player Player|nil
---@param p_UseRandomWay boolean
---@param p_ActiveWayIndex integer|nil
---@param p_IndexOnPath integer
---@param p_ExistingBot Bot|nil
---@param p_ForcedTeam TeamId|nil
function BotSpawner:_SpawnSingleWayBot(p_Player, p_UseRandomWay, p_ActiveWayIndex, p_IndexOnPath, p_ExistingBot, p_ForcedTeam)
	local s_SpawnPoint = nil
	local s_SquadSpawnVehicle = nil
	local s_IsRespawn = false
	local s_Name = nil

	local s_TeamId = p_ForcedTeam
	if s_TeamId == nil then
		s_TeamId = m_BotManager:GetBotTeam()
	end

	if p_ExistingBot ~= nil then
		s_IsRespawn = true
		s_Name = p_ExistingBot.m_Player.name
		s_TeamId = p_ExistingBot.m_Player.teamId
	elseif Registry.BOT_SPAWN.KEEP_BOTS_ON_NEW_ROUND and m_BotManager:GetInactiveBotCount(s_TeamId) > 0 then
		local s_Bot = m_BotManager:GetInactiveBot(s_TeamId)
		if s_Bot then
			p_ExistingBot = s_Bot
			s_IsRespawn = true
			s_Name = p_ExistingBot.m_Player.name
			s_TeamId = p_ExistingBot.m_Player.teamId
		end
	end

	-- only new bot, if no respawn
	if not s_IsRespawn or not p_ExistingBot then
		s_Name = m_BotCreator:GetNextBotName(self:_GetSpawnBotKit(s_TeamId), s_TeamId)
	end

	local s_SquadId = self:_GetSquadToJoin(s_TeamId)

	if s_IsRespawn and p_ExistingBot then
		if p_ExistingBot.m_Player.squadId == SquadId.SquadNone or p_ExistingBot.m_Player.squadId > s_SquadId then -- place free in other squad
			p_ExistingBot.m_Player.squadId = s_SquadId
		else
			s_SquadId = p_ExistingBot.m_Player.squadId
		end
	end

	local s_InverseDirection = nil

	if s_Name ~= nil or s_IsRespawn then
		---@cast s_Name -nil
		-- Dynamic jet spawns on conquest maps that support it (XP5_002, XP5_004: jets that spawn in the air). Before the
		-- spawns of the game: on these levels (with a mesh) the bots spawned there and never got a jet.
		if self:CQMapSupportDynamicVehicleSpawnReinforncments(s_TeamId) and Config.UseAirVehicles then
			local hasJet, spawnEntity = self:_CheckAndGetAvailableJetSpawn(s_TeamId)
			if hasJet and spawnEntity then
				m_Logger:Write("Found a jet spawn for team " .. s_TeamId)
				local s_Bot = self:GetBot(p_ExistingBot, s_Name, s_TeamId, s_SquadId)
				if s_Bot == nil then return end
				m_BotCreator:SetAttributesToBot(s_Bot)
				self:_SelectLoadout(s_Bot)

				local spawnEvent = ServerPlayerEvent(
					'Spawn', s_Bot.m_Player,
					true, false, false, false, false, false,
					s_Bot.m_Player.teamId
				)
				spawnEntity:FireEvent(spawnEvent)
				self:_AddBotWithoutPath(s_Bot)
				m_Logger:Write("Spawned bot " .. s_Bot.m_Player.name .. " in a jet")
				return
			end
		end

		if self:_UseGameSpawn() and
			not (Globals.IsTdm and (self._DelayDirectSpawn > -(Registry.BOT_SPAWN.DELAY_DIRECT_SPAWN))) then -- workaround for TDM-Spawn-Behaviour
			local s_Bot = self:GetBot(p_ExistingBot, s_Name, s_TeamId, s_SquadId)
			if s_Bot == nil then
				return
			end

			m_BotCreator:SetAttributesToBot(s_Bot)
			-- Rush: one bot per free vehicle spawns at the spawn of the game next to it, the others where the game spawns
			-- them (the alternate spawns of the stage). Conquest: now and then at the capture point next to a free vehicle
			-- (else at the front).
			local s_Vehicle = nil
			if Globals.IsRush then
				s_Vehicle = g_GameDirector:ReserveVehicle(s_Bot)
			elseif Globals.IsConquest and m_Utilities:CheckProbability(Registry.BOT_SPAWN.PROBABILITY_SPAWN_FOR_VEHICLE) then
				s_Vehicle = g_GameDirector:ReserveVehicle(s_Bot)
			end
			self:_SelectLoadout(s_Bot)
			self:_TriggerSpawn(s_Bot, s_Vehicle)
			self:_AddBotWithoutPath(s_Bot)
			return
		end

		local s_Beacon = g_GameDirector:GetPlayerBeacon(s_Name)

		-- Find a spawn point.
		if s_Beacon ~= nil then
			s_SpawnPoint = m_NodeCollection:Get(s_Beacon.Point, s_Beacon.Path)
			s_SquadSpawnVehicle = s_Beacon.Entity
			s_InverseDirection = true
		elseif p_UseRandomWay or p_ActiveWayIndex == nil or p_ActiveWayIndex == 0 then
			s_SpawnPoint, s_InverseDirection, s_SquadSpawnVehicle = self:_GetSpawnPoint(s_TeamId, s_SquadId)

			-- Special spawn in vehicles.
			if type(s_SpawnPoint) == 'string' then
				local s_SpawnEntity = nil
				local s_Transform = LinearTransform()

				if s_SpawnPoint == "SpawnAtVehicle" then
					local s_Vehicles = g_GameDirector:GetSpawnableVehicle(s_TeamId)

					for l_Index = 1, #s_Vehicles do
						local l_Vehicle = s_Vehicles[l_Index]
						if l_Vehicle ~= nil then
							s_SpawnEntity = l_Vehicle
							break
						end
					end
				elseif s_SpawnPoint == "SpawnAtMobileVehicle" then
					local s_Vehicles = g_GameDirector:GetMobileRespawnVehicles(s_TeamId)
					if #s_Vehicles > 0 then
						s_SpawnEntity = s_Vehicles[1]
					end
				elseif s_SpawnPoint == "SpawnInAa" then
					local s_StationaryAas = g_GameDirector:GetStationaryAas(s_TeamId)

					for l_Index = 1, #s_StationaryAas do
						local l_Aa = s_StationaryAas[l_Index]
						if l_Aa ~= nil then
							s_SpawnEntity = l_Aa
							break
						end
					end
				elseif s_SpawnPoint == "SpawnInGunship" then
					s_SpawnEntity = g_GameDirector:GetGunship(s_TeamId)
				end

				-- Nothing to spawn in: don't spawn at the world origin (s_Transform) and kill.
				-- A dead bot tries again after its respawn delay; spawn modes retry next cycle.
				if s_SpawnEntity == nil then
					return
				end


				if s_IsRespawn and p_ExistingBot then
					p_ExistingBot:SetVarsWay(nil, true, 0, 0, false)
					self:_SpawnBot(p_ExistingBot, s_Transform, false)

					local s_Entered = s_SpawnPoint == "SpawnAtMobileVehicle" and p_ExistingBot:_EnterPassengerSeat(s_SpawnEntity)
						or p_ExistingBot:_EnterVehicleEntity(s_SpawnEntity, false)
					if s_Entered ~= 0 then
						self:_KillSoldierKeepRespawn(p_ExistingBot)
					elseif s_SpawnEntity ~= nil then
						p_ExistingBot:FindVehiclePath(s_SpawnEntity.transform.trans:Clone())
					end
				else
					local s_Bot = m_BotManager:CreateBot(s_Name, s_TeamId, s_SquadId)

					if s_Bot ~= nil then
						-- Check for first one in squad.
						if (TeamSquadManager:GetSquadPlayerCount(s_TeamId, s_SquadId) == 1) then
							s_Bot.m_Player:SetSquadLeader(true, false) -- Not private.
						end
						m_BotCreator:SetAttributesToBot(s_Bot)
						s_Bot:SetVarsWay(nil, true, 0, 0, false)
						self:_SpawnBot(s_Bot, s_Transform, true)

						local s_Entered = s_SpawnPoint == "SpawnAtMobileVehicle" and s_Bot:_EnterPassengerSeat(s_SpawnEntity)
							or s_Bot:_EnterVehicleEntity(s_SpawnEntity, false)
						if s_Entered ~= 0 then
							self:_KillSoldierKeepRespawn(s_Bot)
						elseif s_SpawnEntity then
							s_Bot:FindVehiclePath(s_SpawnEntity.transform.trans:Clone())
						end
					end
				end

				return
			end
		else
			s_SpawnPoint = m_NodeCollection:Get(p_IndexOnPath, p_ActiveWayIndex)
		end

		if s_SpawnPoint == nil then
			if s_SquadSpawnVehicle ~= nil then
				s_SpawnPoint = m_NodeCollection:Get()[1]

				if s_SpawnPoint == nil then
					return
				end
			else
				return
			end
		else
			p_IndexOnPath = s_SpawnPoint.PointIndex
			p_ActiveWayIndex = s_SpawnPoint.PathIndex
		end

		-- Find out direction, if path has a return point.
		if s_InverseDirection == nil then
			if not m_NodeCollection:Loops(p_ActiveWayIndex) then
				s_InverseDirection = (MathUtils:GetRandomInt(0, 1) == 1)
			else
				s_InverseDirection = false
			end
		end

		local s_Transform = LinearTransform()

		if p_IndexOnPath == nil or p_IndexOnPath == 0 then
			p_IndexOnPath = 1
		end

		s_Transform.trans = s_SpawnPoint.Position

		if p_ActiveWayIndex then
			if s_IsRespawn and p_ExistingBot then
				p_ExistingBot:SetVarsWay(p_Player, p_UseRandomWay, p_ActiveWayIndex, p_IndexOnPath, s_InverseDirection)
				self:_SpawnInEntity(p_ExistingBot, s_SquadSpawnVehicle, s_Transform, false)
			else
				local s_Bot = m_BotManager:CreateBot(s_Name, s_TeamId, s_SquadId)

				if s_Bot ~= nil then
					-- Check for first one in squad.
					if (TeamSquadManager:GetSquadPlayerCount(s_TeamId, s_SquadId) == 1) then
						s_Bot.m_Player:SetSquadLeader(true, false) -- Not private.
					end
					m_BotCreator:SetAttributesToBot(s_Bot)
					s_Bot:SetVarsWay(p_Player, p_UseRandomWay, p_ActiveWayIndex, p_IndexOnPath, s_InverseDirection)
					self:_SpawnInEntity(s_Bot, s_SquadSpawnVehicle, s_Transform, true)
				end
			end
		end
	end
end

function BotSpawner:_SpawnInEntity(p_Bot, p_Entity, p_Transform, p_SetKit)
	local s_VehicleData = m_Vehicles:GetVehicleByEntity(p_Entity)

	if s_VehicleData and s_VehicleData.Name == "[RadioBeacon]" then
		self:_SpawnBot(p_Bot, p_Entity.transform, p_SetKit)
		return
	end

	self:_SpawnBot(p_Bot, p_Transform, p_SetKit)

	if p_Entity == nil then
		return
	end

	p_Bot:_EnterVehicleEntity(p_Entity, false)
end

---@param p_Bot Bot
---@param p_Transform LinearTransform
---@param p_SetKit boolean
function BotSpawner:_SpawnBot(p_Bot, p_Transform, p_SetKit)
	local s_WriteNewKit = self:_NeedsNewWeapons(p_Bot)

	local s_BotColor = self:_GetColor(p_Bot)
	local s_BotKit = p_Bot.m_Kit

	local s_Team = "US"

	if p_Bot.m_Player.teamId % 2 == 0 then
		s_Team = "RU"
	end

	self:_SetBotWeapons(p_Bot, s_BotKit, s_Team, s_WriteNewKit)
	p_Bot:ResetSpawnVars()
	-- Killed in a vehicle: on foot now (else it attacked as that vehicle, GetAttackPriority).
	p_Bot.m_ActiveVehicle = nil

	-- Create kit and appearance.
	if p_Bot.m_Player.selectedKit == nil then
		-- SoldierBlueprint
		p_Bot.m_Player.selectedKit = self:GetResourceDataContainer('Characters/Soldiers/MpSoldier') -- MpSoldier
	end

	self:_SetKitAndAppearance(p_Bot, s_BotKit, s_BotColor)

	m_BotManager:SpawnBot(p_Bot, p_Transform, CharacterPoseType.CharacterPoseType_Stand) -- 20 ms

	if p_Bot.m_Player.soldier == nil then
		-- happens on the last ticket. round has ended.
		return
	end

	self:_SettleDeathTicket(p_Bot)
	p_Bot.m_Player.soldier:ApplyCustomization(self:_GetCustomization(p_Bot, s_BotKit))

	if Globals.RemoveKitVisuals then
		-- for Civilianizer-mod:
		Events:Dispatch('Bot:SoldierEntity', p_Bot.m_Player.soldier)
	end
end

---The ticket of the last death of a bot that spawned again (Bot:NoteDeath). Conquest, domination, air and tank
---superiority: the game takes a ticket for the death of a player but none for a bot (bleed and player deaths count), so
---it goes now - once per death, a revive spawns nothing. Rush takes one for every death, also for the kills of the mod
---(stranded on the ship of MP_017, stuck, team balance): those come back.
---@param p_Bot Bot
function BotSpawner:_SettleDeathTicket(p_Bot)
	local s_Death = p_Bot._DeathTicket
	if s_Death == nil then
		return
	end
	p_Bot._DeathTicket = nil
	p_Bot._ModKill = false
	local s_Tickets = TicketManager:GetTicketCount(s_Death.Team)
	if Globals.IsRush then
		if s_Death.ByMod and s_Tickets > 0 then
			TicketManager:SetTicketCount(s_Death.Team, s_Tickets + 1)
		end
	elseif Globals.IsConquest and not Globals.IsCtf and not s_Death.ByMod and s_Tickets > 1 then
		TicketManager:SetTicketCount(s_Death.Team, s_Tickets - 1)
	end
end

---Killed on the last ticket of its team (conquest, domination, air and tank superiority): the ticket goes now, so the
---round ends like on the death of a player. Bots don't spawn on the last ticket (TriggerRespawnBot), so it wouldn't be
---settled on a spawn and without a player the round never ended. A kill of the mod costs nothing, as on a spawn.
---@param p_Bot Bot
function BotSpawner:SettleLastTicket(p_Bot)
	local s_Death = p_Bot._DeathTicket
	if s_Death == nil or s_Death.ByMod or not Globals.IsConquest or Globals.IsCtf then
		return
	end
	if TicketManager:GetTicketCount(s_Death.Team) ~= 1 then
		return
	end
	p_Bot._DeathTicket = nil
	TicketManager:SetTicketCount(s_Death.Team, 0)
end

---Kills the soldier but keeps the bot active, so it respawns normally.
---Bot:Kill() would also reset the bot to NoRespawn and so disable it.
---@param p_Bot Bot
function BotSpawner:_KillSoldierKeepRespawn(p_Bot)
	-- Spawned into a vehicle (mobile spawn, squad-mate's vehicle) but the engine didn't seat it.
	p_Bot:KillSoldier('not_seated')
end

---@param p_Bot Bot
function BotSpawner:_AddBotWithoutPath(p_Bot)
	-- A bot whose last spawn failed can still be in the list.
	for l_Index = 1, #self._BotsWithoutPath do
		if self._BotsWithoutPath[l_Index] == p_Bot then
			return
		end
	end

	self._BotsWithoutPath[#self._BotsWithoutPath + 1] = p_Bot
end

function BotSpawner:_ApplyCosumizationAfterSpawn(p_Bot)
	p_Bot.m_Player.soldier:ApplyCustomization(self:_GetCustomization(p_Bot, p_Bot.m_Kit))
end

---Probability (%) that a bot spawns in a transport helicopter or an AMTRAC of its team: in conquest 100 % while the team
---holds no capture point, 10 % when it holds all of them; else 30 %.
---@param p_TeamId TeamId|integer
---@return number
function BotSpawner:_MobileSpawnProbability(p_TeamId)
	if not Globals.IsConquest then
		return 30
	end
	local s_CaptureStats = g_GameDirector:CapturePointStats()
	local s_TotalCapturePoints = #s_CaptureStats.all
	if s_TotalCapturePoints == 0 then
		return 30
	end
	local s_Captured = #s_CaptureStats.captured[p_TeamId]
	return (-90 / s_TotalCapturePoints) * s_Captured + 100
end

---comment
---@param p_Bot Bot
---@param p_TeamId TeamId
---@return string?
---@return ControllableEntity?
function BotSpawner:_GetSpecialSpawnEnity(p_Bot, p_TeamId)
	if Globals.IsAirSuperiority or Globals.MapHasDynamiJetSpawns then
		-- Spawned into a jet (_CheckAndGetAvailableJetSpawn). Not a bot the game spawned on foot (XP5_002 conquest: its
		-- soldier was taken for the jet, the cast failed in every frame).
		local s_Controllable = p_Bot.m_Player.controlledControllable
		if s_Controllable ~= nil and not s_Controllable:Is('ServerSoldierEntity') then
			return "SpawnInJet", s_Controllable
		end
		if Globals.IsAirSuperiority then
			return nil
		end
	end
	if Config.UseVehicles and self._DelayDirectSpawn <= 0.0 and #g_GameDirector:GetSpawnableVehicle(p_TeamId) > 0 then
		return "SpawnInVehicle", g_GameDirector:GetSpawnableVehicle(p_TeamId)[1]
	end

	-- Into a transport helicopter or an AMTRAC of the team that is under way (the passengers get out at the objective,
	-- Bot:_CheckShouldExitVehicleIfPassenger). The game spawns on a level with a mesh only lead here.
	if Config.UseVehicles and Config.SpawnInMobileRespawnVehicles then
		-- One with a free passenger seat that isn't stuck (MP_017: the AMTRAC wedged at the ship, 23 bots spawned for it in a
		-- round, didn't get in and stood on the ship).
		local s_Vehicles = g_GameDirector:GetMobileRespawnVehicles(p_TeamId)
		local s_Usable = nil
		for l_Index = 1, #s_Vehicles do
			local l_Vehicle = s_Vehicles[l_Index]
			if not g_GameDirector:IsStuckVehicle(l_Vehicle)
				and #m_Vehicles:FreePassengerSeats(l_Vehicle, m_Vehicles:GetVehicleByEntity(l_Vehicle)) > 0 then
				s_Usable = l_Vehicle
				break
			end
		end
		if s_Usable ~= nil and m_Utilities:CheckProbability(self:_MobileSpawnProbability(p_TeamId)) then
			return "SpawnInMobileVehicle", s_Usable
		end
	end

	if Config.AABots and #g_GameDirector:GetStationaryAas(p_TeamId) > 0 then
		return "SpawnInAa", g_GameDirector:GetStationaryAas(p_TeamId)[1]
	end

	local s_Gunship = g_GameDirector:GetGunship(p_TeamId)
	if s_Gunship and g_GameDirector:GunshipHasFreeBotSeat(s_Gunship) then
		return "SpawnInGunship", s_Gunship
	end

	return nil
end

---@param p_TeamId TeamId|integer
---@param p_SquadId SquadId|integer
---@return string|table|nil
---@return boolean|nil
---@return ControllableEntity|nil
function BotSpawner:_GetSpawnPoint(p_TeamId, p_SquadId)
	local s_ActiveWayIndex = 0
	local s_IndexOnPath = 0

	local s_InvertDirection = nil
	local s_TargetNode = nil
	local s_VehicleToSpawnIn = nil
	local s_ValidPointFound = false
	local s_TargetDistance = Registry.BOT_SPAWN.DISTANCE_TO_PLAYERS
	local s_RetryCounter = Registry.BOT_SPAWN.MAX_TRIES_AT_DISTANCE
	local s_MaximumTrys = 100
	local s_TrysDone = 0

	if Config.UseVehicles and self._DelayDirectSpawn <= 0.0 and #g_GameDirector:GetSpawnableVehicle(p_TeamId) > 0 then
		return "SpawnAtVehicle"
	end

	if Config.UseVehicles and Config.SpawnInMobileRespawnVehicles then
		local s_Vehicles = g_GameDirector:GetMobileRespawnVehicles(p_TeamId)
		if #s_Vehicles > 0 and m_Utilities:CheckProbability(self:_MobileSpawnProbability(p_TeamId)) then
			return "SpawnAtMobileVehicle"
		end
	end

	if Config.AABots and #g_GameDirector:GetStationaryAas(p_TeamId) > 0 then
		return "SpawnInAa"
	end

	local s_Gunship = g_GameDirector:GetGunship(p_TeamId)
	if s_Gunship and g_GameDirector:GunshipHasFreeBotSeat(s_Gunship) then
		return "SpawnInGunship"
	end

	-- Away from the other team (the deathmatch modes that don't spawn at the game, see _UseGameSpawn).
	do
		while not s_ValidPointFound and s_TrysDone < s_MaximumTrys do
			-- Get new point.
			s_ActiveWayIndex = MathUtils:GetRandomInt(1, m_NodeCollection:GetNrOfPaths())
			local s_Count = 1
			for l_Index, _ in pairs(m_NodeCollection:GetPaths()) do
				if s_ActiveWayIndex == s_Count then
					s_ActiveWayIndex = l_Index
					break
				end
				s_Count = s_Count + 1
			end

			if s_ActiveWayIndex == 0 then
				return
			end

			s_IndexOnPath = MathUtils:GetRandomInt(1, #m_NodeCollection:Get(nil, s_ActiveWayIndex))

			if m_NodeCollection:Get(1, s_ActiveWayIndex) == nil then
				return
			end

			s_TargetNode = m_NodeCollection:Get(s_IndexOnPath, s_ActiveWayIndex)
			---@cast s_TargetNode -nil
			local s_SpawnPoint = s_TargetNode.Position

			-- Check for nearby player.
			local s_PlayerNearby = false
			local s_Players = PlayerManager:GetPlayers()

			for i = 1, PlayerManager:GetPlayerCount() do
				local s_TempPlayer = s_Players[i]

				if s_TempPlayer.soldier ~= nil then
					if p_TeamId == nil or p_TeamId ~= s_TempPlayer.teamId then
						local s_Distance = s_TempPlayer.soldier.worldTransform.trans:Distance(s_SpawnPoint)
						local s_HeightDiff = math.abs(s_TempPlayer.soldier.worldTransform.trans.y - s_SpawnPoint.y)

						if s_Distance < s_TargetDistance and s_HeightDiff < Registry.BOT_SPAWN.HEIGHT_DISTANCE_TO_PLAYERS then
							s_PlayerNearby = true
							break
						end
					end
				end
			end

			s_RetryCounter = s_RetryCounter - 1
			s_TrysDone = s_TrysDone + 1

			if s_RetryCounter == 0 then
				s_RetryCounter = Registry.BOT_SPAWN.MAX_TRIES_AT_DISTANCE
				s_TargetDistance = s_TargetDistance - Registry.BOT_SPAWN.DISTANCE_REDUCTION

				if s_TargetDistance < 0 then
					s_TargetDistance = 0
				end
			end

			-- Not in the water: some paths were recorded swimming.
			if not s_PlayerNearby and not m_NavZones:IsDeep(s_SpawnPoint) then
				s_ValidPointFound = true
			end
		end
	end

	return s_TargetNode, s_InvertDirection, s_VehicleToSpawnIn
end

-- To-do: create a more advanced algorithm?
---@param p_TeamId TeamId|integer
---@return SquadId|integer
function BotSpawner:_GetSquadToJoin(p_TeamId)
	if Globals.IsSdm or Globals.IsSquadRush then
		return SquadId.Squad1
	else
		for l_SquadId = 1, SquadId.SquadIdCount - 1 do -- for i = 9, SquadId.SquadIdCount - 1 do -- first 8 squads for real players.
			if TeamSquadManager:GetSquadPlayerCount(p_TeamId, l_SquadId) < 4 then
				return l_SquadId
			end
		end
	end

	return SquadId.SquadNone
end

---comment
---@param p_Bot Bot
---@param p_TeamId TeamId
---@param p_SquadId SquadId
---@return table<integer, DataContainer>|nil
function BotSpawner:_GetUnlocks(p_Bot, p_TeamId, p_SquadId)
	if Globals.IsGm then
		-- No Perks in Gunmaster.
		return nil
	end

	-- Only names here: every access of selectedUnlocks (and of its partition and name) allocates, reading them for the
	-- bot and its whole squad made each spawn take several ms. The unlocks are built from the names, over the cache of
	-- GetResourceDataContainer.
	local s_Unlocks = {}
	local s_SelectedPerk = ""
	local s_PossiblePerks = {                                         -- Sorted by quality.
		"persistence/unlocks/soldiers/specializations/sprintboostl2", -- Tier 1
		"persistence/unlocks/soldiers/specializations/ammoboostl2",   -- Tier 1
		"persistence/unlocks/soldiers/specializations/suppressionresistl2", -- Tier 1
		"persistence/unlocks/soldiers/specializations/explosiveboostl2", -- Tier 2
		"persistence/unlocks/soldiers/specializations/explosiveresistl2", -- Tier 2
		"persistence/unlocks/soldiers/specializations/grenadeboostl2", -- Tier 3
		"persistence/unlocks/soldiers/specializations/suppressionboostl2", -- Tier 3
		-- "persistence/unlocks/soldiers/specializations/healspeedboostl2", -- Not used.
	}
	local s_VehiclePerksToAdd = {}
	p_Bot._HasExtinguisher = false
	if not Globals.IsScavenger and not Globals.IsTdm and not Globals.IsGm then
		s_VehiclePerksToAdd = {
			"persistence/unlocks/vehicles/mbtproximityscan",
			"persistence/unlocks/vehicles/mbtcoaxlmg",
			"persistence/unlocks/vehicles/atkheliproximityscangunner",
			"persistence/unlocks/vehicles/atkhelizoomoptics",
			"persistence/unlocks/vehicles/atkhelihellfiremissile",
			"persistence/unlocks/vehicles/atkheliheatseekermissile",
			"persistence/unlocks/vehicles/atkheliflarelauncher",
			"persistence/unlocks/vehicles/atkhelilaserdesignator",
			"persistence/unlocks/vehicles/scoutatgmissile",
			"persistence/unlocks/vehicles/scoutflares",
			"persistence/unlocks/vehicles/scoutstealth",
			"persistence/unlocks/vehicles/jetstealth",
			"persistence/unlocks/vehicles/jetflarelauncher",
			"persistence/unlocks/vehicles/jetrocketstance", -- Instead of the heat seekers: no gain over the gun.
			"persistence/unlocks/vehicles/ifvtow",
			"persistence/unlocks/vehicles/ifvsmokelaunchers",
			-- Xp3 perks.
			"persistence/unlocks/vehicles/lbtcoaxlmg",
			"persistence/unlocks/vehicles/artilleryreloadupgrade",
			"persistence/unlocks/vehicles/artillerysmokelaunchers",
			"persistence/unlocks/vehicles/artilleryairburst",
		}
		-- some variation in appearance
		if m_Utilities:CheckProbability(50) then
			s_VehiclePerksToAdd[#s_VehiclePerksToAdd + 1] = "persistence/unlocks/vehicles/mbtreactivearmor"
			s_VehiclePerksToAdd[#s_VehiclePerksToAdd + 1] = "persistence/unlocks/vehicles/lbtreactivearmor"
			s_VehiclePerksToAdd[#s_VehiclePerksToAdd + 1] = "persistence/unlocks/vehicles/ifvreloadupgrade"
			s_VehiclePerksToAdd[#s_VehiclePerksToAdd + 1] = "persistence/unlocks/vehicles/mbtsmokelaunchers"
			s_VehiclePerksToAdd[#s_VehiclePerksToAdd + 1] = "persistence/unlocks/vehicles/lbtsmokelaunchers"
		else
			s_VehiclePerksToAdd[#s_VehiclePerksToAdd + 1] = "persistence/unlocks/vehicles/mbtproximityscan"
			s_VehiclePerksToAdd[#s_VehiclePerksToAdd + 1] = "persistence/unlocks/vehicles/lbtproximityscan"
			s_VehiclePerksToAdd[#s_VehiclePerksToAdd + 1] = "persistence/unlocks/vehicles/ifvreactivearmor"
			s_VehiclePerksToAdd[#s_VehiclePerksToAdd + 1] = "persistence/unlocks/vehicles/mbtenvgoptics"
			s_VehiclePerksToAdd[#s_VehiclePerksToAdd + 1] = "persistence/unlocks/vehicles/lbtenvgoptics"
			-- Instead of the smoke. Works in the tank destroyers only: a quarter of the health back (Bot:_CheckExtinguisher).
			s_VehiclePerksToAdd[#s_VehiclePerksToAdd + 1] = "persistence/unlocks/vehicles/landvehiclefireextinguisher"
			p_Bot._HasExtinguisher = true
		end
	end

	-- The perks the squad already has. Bots remember theirs, only real players have to be read.
	local function _RemovePerk(p_UsedSquadPerk)
		for l_PerkIndex = 1, #s_PossiblePerks do
			if s_PossiblePerks[l_PerkIndex] == p_UsedSquadPerk then
				table.remove(s_PossiblePerks, l_PerkIndex)
				return
			end
		end
	end

	local s_SquadPlayers = PlayerManager:GetPlayersBySquad(p_TeamId, p_SquadId)
	for l_Index = 1, #s_SquadPlayers do
		local l_SquadPlayer = s_SquadPlayers[l_Index]
		local s_SquadPlayerId = l_SquadPlayer.id
		if s_SquadPlayerId ~= p_Bot.m_Player.id then
			local s_SquadBot = m_BotManager:GetBotById(s_SquadPlayerId)
			if s_SquadBot ~= nil then
				if s_SquadBot.m_SquadPerk ~= nil then
					_RemovePerk(s_SquadBot.m_SquadPerk)
				end
			else
				local s_SelectedUnlocks = l_SquadPlayer.selectedUnlocks
				for l_UnlockIndex = 1, #s_SelectedUnlocks do
					_RemovePerk(s_SelectedUnlocks[l_UnlockIndex].partition.name)
				end
			end
		end
	end

	-- Choose good available perk.
	for l_Index = 1, #s_PossiblePerks do
		local l_PerkName = s_PossiblePerks[l_Index]
		s_SelectedPerk = l_PerkName
		if m_Utilities:CheckProbability(80) then -- Use the best available perk with this percentage.
			break
		end
	end

	p_Bot.m_SquadPerk = s_SelectedPerk ~= "" and s_SelectedPerk or nil
	if s_SelectedPerk ~= "" then
		s_Unlocks[#s_Unlocks + 1] = self:GetResourceDataContainer(s_SelectedPerk)
	end
	for l_Index = 1, #s_VehiclePerksToAdd do
		s_Unlocks[#s_Unlocks + 1] = self:GetResourceDataContainer(s_VehiclePerksToAdd[l_Index])
	end

	return s_Unlocks
end

---With RANDOM_COLOR the bots share a few colors, see Registry.BOT.MAX_CAMOUFLAGES.
---@param p_Bot Bot
---@return BotColors|integer
function BotSpawner:_GetColor(p_Bot)
	if Config.BotColor ~= BotColors.RANDOM_COLOR then
		return Config.BotColor
	end

	-- A color is one camouflage for each of the two armies.
	local s_ColorCount = math.max(math.floor((Registry.BOT.MAX_CAMOUFLAGES - m_BotManager:GetPlayerCount()) / 2), 1)
	return self._ShuffledColors[p_Bot.m_Color % s_ColorCount + 1]
end

---@param p_Bot Bot
---@param p_Kit BotKits|integer
---@param p_Color BotColors|integer
function BotSpawner:_SetKitAndAppearance(p_Bot, p_Kit, p_Color)
	-- Create the loadouts.
	local s_SoldierKit = nil
	local s_Appearance = nil
	local s_Unlocks = nil
	local s_TeamId = p_Bot.m_Player.teamId
	local s_SquadId = p_Bot.m_Player.squadId

	-- Cast Colour.
	local s_ColorString = ""

	for l_Key, l_Value in pairs(BotColors) do
		if l_Value == p_Color then
			s_ColorString = l_Key
			break
		end
	end

	-- Get Kit and Appearance.
	if s_TeamId % 2 == 1 then      -- US
		if p_Kit == BotKits.Assault then -- Assault
			s_Appearance = self:_FindAppearance('Us', 'Assault', s_ColorString)
			s_SoldierKit = self:_FindKit('US', 'Assault')
		elseif p_Kit == BotKits.Engineer then -- Engineer
			s_Appearance = self:_FindAppearance('Us', 'Engi', s_ColorString)
			s_SoldierKit = self:_FindKit('US', 'Engineer')
		elseif p_Kit == BotKits.Support then -- Support
			s_Appearance = self:_FindAppearance('Us', 'Support', s_ColorString)
			s_SoldierKit = self:_FindKit('US', 'Support')
		else -- Recon
			s_Appearance = self:_FindAppearance('Us', 'Recon', s_ColorString)
			s_SoldierKit = self:_FindKit('US', 'Recon')
		end
	else                           -- RU
		if p_Kit == BotKits.Assault then -- Assault
			s_Appearance = self:_FindAppearance('RU', 'Assault', s_ColorString)
			s_SoldierKit = self:_FindKit('RU', 'Assault')
		elseif p_Kit == BotKits.Engineer then -- Engineer
			s_Appearance = self:_FindAppearance('RU', 'Engi', s_ColorString)
			s_SoldierKit = self:_FindKit('RU', 'Engineer')
		elseif p_Kit == BotKits.Support then -- Support
			s_Appearance = self:_FindAppearance('RU', 'Support', s_ColorString)
			s_SoldierKit = self:_FindKit('RU', 'Support')
		else -- Recon
			s_Appearance = self:_FindAppearance('RU', 'Recon', s_ColorString)
			s_SoldierKit = self:_FindKit('RU', 'Recon')
		end
	end

	if not Globals.IsGm then
		s_Unlocks = self:_GetUnlocks(p_Bot, s_TeamId, s_SquadId)
	end
	if not s_SoldierKit then
		return
	end

	if Globals.RemoveKitVisuals then
		-- for Civilianizer-mod:
		if not Globals.IsGm and s_Unlocks then
			p_Bot.m_Player:SelectUnlockAssets(s_SoldierKit, { s_Appearance }, s_Unlocks)
		else
			p_Bot.m_Player:SelectUnlockAssets(s_SoldierKit, {})
		end
	else
		if not Globals.IsGm and s_Unlocks then
			p_Bot.m_Player:SelectUnlockAssets(s_SoldierKit, { s_Appearance }, s_Unlocks)
		else
			p_Bot.m_Player:SelectUnlockAssets(s_SoldierKit, { s_Appearance })
		end
	end
end

function BotSpawner:_SetPrimaryAttachments(p_UnlockWeapon, p_Attachments)
	for l_Index = 1, #p_Attachments do
		local l_Attachment = p_Attachments[l_Index]
		local s_Asset = self:GetResourceDataContainer(l_Attachment)

		if s_Asset == nil then
			m_Logger:Warning('Attachment invalid [' .. tostring(p_UnlockWeapon.weapon.name) .. ']: ' .. tostring(l_Attachment))
		else
			p_UnlockWeapon.unlockAssets:add(UnlockAsset(s_Asset))
		end
	end
end

function BotSpawner:_GetCustomization(p_Bot, p_Kit)
	local p_SoldierCustomization = CustomizeSoldierData()

	local s_PrimaryInput = p_Bot.m_Primary
	local s_PistolInput = p_Bot.m_Pistol
	local s_KnifeInput = p_Bot.m_Knife
	local s_Gadget1Input = p_Bot.m_PrimaryGadget
	local s_Gadget2Input = p_Bot.m_SecondaryGadget
	local s_GrenadeInput = p_Bot.m_Grenade

	p_SoldierCustomization.activeSlot = WeaponSlot.WeaponSlot_0
	p_SoldierCustomization.removeAllExistingWeapons = false

	if Globals.IsGm then
		return p_SoldierCustomization
	end

	-- Primary Weapon.
	local s_PrimaryWeapon = UnlockWeaponAndSlot()
	s_PrimaryWeapon.slot = WeaponSlot.WeaponSlot_0

	if s_PrimaryInput ~= nil then
		local s_PrimaryWeaponResource = self:GetResourceDataContainer(s_PrimaryInput:getResourcePath())

		if s_PrimaryWeaponResource == nil then
			m_Logger:Warning("Path not found: " .. s_PrimaryInput:getResourcePath())
		else
			s_PrimaryWeapon.weapon = SoldierWeaponUnlockAsset(s_PrimaryWeaponResource)
			self:_SetPrimaryAttachments(s_PrimaryWeapon, s_PrimaryInput:getAllAttachments())
		end
	end

	-- Primary Gadget.
	local s_PrimaryGadget = UnlockWeaponAndSlot()

	if p_Kit == BotKits.Assault or p_Kit == BotKits.Support then
		s_PrimaryGadget.slot = WeaponSlot.WeaponSlot_4
	else
		s_PrimaryGadget.slot = WeaponSlot.WeaponSlot_2
	end

	if s_Gadget1Input ~= nil then
		local s_Gadget1Weapon = self:GetResourceDataContainer(s_Gadget1Input:getResourcePath())

		if s_Gadget1Weapon == nil then
			m_Logger:Warning("Path not found: " .. s_Gadget1Input:getResourcePath())
		else
			s_PrimaryGadget.weapon = SoldierWeaponUnlockAsset(s_Gadget1Weapon)
		end
	end

	-- Secondary Gadget.
	local s_SecondaryGadget = UnlockWeaponAndSlot()
	if s_Gadget2Input ~= nil then
		local s_Gadget2Weapon = self:GetResourceDataContainer(s_Gadget2Input:getResourcePath())
		s_SecondaryGadget.slot = WeaponSlot.WeaponSlot_5

		if s_Gadget2Weapon == nil then
			m_Logger:Warning("Path not found: " .. s_Gadget2Input:getResourcePath())
		else
			s_SecondaryGadget.weapon = SoldierWeaponUnlockAsset(s_Gadget2Weapon)
		end
	end

	-- Grenade.

	local s_Grenade = UnlockWeaponAndSlot()
	s_Grenade.slot = WeaponSlot.WeaponSlot_6

	if s_GrenadeInput ~= nil then
		local s_GrenadeWeapon = self:GetResourceDataContainer(s_GrenadeInput:getResourcePath())

		if s_GrenadeWeapon == nil then
			m_Logger:Warning("Path not found: " .. s_GrenadeInput:getResourcePath())
		else
			s_Grenade.weapon = SoldierWeaponUnlockAsset(s_GrenadeWeapon)
		end
	end

	-- Pistol / Secondary.
	local s_SecondaryWeapon = UnlockWeaponAndSlot()
	s_SecondaryWeapon.slot = WeaponSlot.WeaponSlot_1

	if s_PistolInput ~= nil then
		local s_PistolWeapon = self:GetResourceDataContainer(s_PistolInput:getResourcePath())

		if s_PistolWeapon == nil then
			m_Logger:Warning("Path not found: " .. s_PistolInput:getResourcePath())
		else
			s_SecondaryWeapon.weapon = SoldierWeaponUnlockAsset(s_PistolWeapon)
		end
	end

	-- Knife.
	local s_Knife = UnlockWeaponAndSlot()
	s_Knife.slot = WeaponSlot.WeaponSlot_7

	if s_KnifeInput ~= nil then
		local s_KnifeWeapon = self:GetResourceDataContainer(s_KnifeInput:getResourcePath())

		if s_KnifeWeapon == nil then
			m_Logger:Warning("Path not found: " .. s_KnifeInput:getResourcePath())
		else
			s_Knife.weapon = SoldierWeaponUnlockAsset(s_KnifeWeapon)
		end
	end

	-- Fill Customization.
	if Globals.IsScavenger then
		p_SoldierCustomization.weapons:add(s_PrimaryWeapon)
		p_SoldierCustomization.weapons:add(s_SecondaryWeapon)
		p_SoldierCustomization.weapons:add(s_Knife)
	else
		p_SoldierCustomization.weapons:add(s_PrimaryWeapon)
		p_SoldierCustomization.weapons:add(s_SecondaryWeapon)
		p_SoldierCustomization.weapons:add(s_PrimaryGadget)
		p_SoldierCustomization.weapons:add(s_SecondaryGadget)
		p_SoldierCustomization.weapons:add(s_Grenade)
		p_SoldierCustomization.weapons:add(s_Knife)
	end

	return p_SoldierCustomization
end

---@param p_Kit BotKits|integer
---@param p_AllKitCounts table<BotKits|integer, integer>
---@return boolean
local function _IsKitAllowed(p_Kit, p_AllKitCounts)
	local s_Limit = Config.MaxReconBots

	if p_Kit == BotKits.Assault then
		s_Limit = Config.MaxAssaultBots
	elseif p_Kit == BotKits.Engineer then
		s_Limit = Config.MaxEngineerBots
	elseif p_Kit == BotKits.Support then
		s_Limit = Config.MaxSupportBots
	end

	return s_Limit < 0 or p_AllKitCounts[p_Kit] < s_Limit
end

---@param p_TeamId TeamId|integer
---@param p_Kit? BotKits|integer wanted kit, random if nil
---@param p_ExcludeBot? Bot the spawning bot, doesn't count for the limits
---@param p_FallbackKit? BotKits|integer kit to keep, if the wanted one is over the limit
---@return BotKits|integer
function BotSpawner:_GetSpawnBotKit(p_TeamId, p_Kit, p_ExcludeBot, p_FallbackKit)
	-- check for overwritten bot-kit
	if Config.BotKit ~= BotKits.RANDOM_KIT then
		return Config.BotKit
	end
	---@type BotKits|integer
	local s_BotKit = p_Kit or MathUtils:GetRandomInt(1, BotKits.Count - 1) -- Kit enum goes from 1 to 4.
	-- Find out, if possible.
	local s_AllKitCounts = m_BotManager:GetKitCount(p_TeamId, p_ExcludeBot)

	if not _IsKitAllowed(s_BotKit, s_AllKitCounts) then
		if p_FallbackKit and _IsKitAllowed(p_FallbackKit, s_AllKitCounts) then
			return p_FallbackKit
		end

		local s_AvailableKitList = {}

		for l_Kit = 1, BotKits.Count - 1 do
			if _IsKitAllowed(l_Kit, s_AllKitCounts) then
				s_AvailableKitList[#s_AvailableKitList + 1] = l_Kit
			end
		end

		if #s_AvailableKitList > 0 then
			s_BotKit = s_AvailableKitList[MathUtils:GetRandomInt(1, #s_AvailableKitList)]
		end
	end

	return s_BotKit
end

---Whether the (re)spawning bot gets new weapons: its weapons are of another kit (_ApplyKitLimit), it has none yet, or it
---still has the weapon of a GunMaster round (UpdateGmWeapon: no gadgets, no unlock of its own). The bots stay from level
---to level: those of a GunMaster round kept that weapon in the next mode.
---@param p_Bot Bot
---@return boolean
function BotSpawner:_NeedsNewWeapons(p_Bot)
	self:_ApplyKitLimit(p_Bot)
	-- Not the kit before: a respawn sets the kit of the name first (SetAttributesToBot). A bot that was an engineer for a
	-- tank (_CrewKit) kept the weapons of the engineer as assault, support or recon.
	local s_New = p_Bot.m_WeaponKit ~= p_Bot.m_Kit or p_Bot.m_ActiveWeapon == nil
	if not Globals.IsGm and p_Bot.m_ActiveGmWeaponName ~= nil then
		p_Bot.m_ActiveGmWeaponName = nil
		s_New = true
	end
	return s_New
end

---The kit for the vehicle the bot spawns into (_GetSpecialSpawnEnity): an engineer repairs a tank, IFV or AA-vehicle.
---@param p_Bot Bot
---@return BotKits|nil
function BotSpawner:_CrewKit(p_Bot)
	if not Config.UseVehicles or self._DelayDirectSpawn > 0.0 then
		return nil
	end
	local s_Vehicle = g_GameDirector:GetSpawnableVehicle(p_Bot.m_Player.teamId)[1]
	if s_Vehicle ~= nil and m_Vehicles:IsRepairedByCrew(m_Vehicles:GetVehicleByEntity(s_Vehicle)) then
		return BotKits.Engineer
	end
	return nil
end

---Applies the kit-limits to a (re)spawning bot: it gets the kit of its name as long as the limits allow it, so it
---goes back to it once the limit is raised again.
---@param p_Bot Bot
function BotSpawner:_ApplyKitLimit(p_Bot)
	local s_OldKit = p_Bot.m_Kit
	local s_Kit = self:_GetSpawnBotKit(p_Bot.m_Player.teamId, self:_CrewKit(p_Bot) or p_Bot.m_PreferredKit or s_OldKit, p_Bot,
		s_OldKit)
	p_Bot.m_Kit = s_Kit
	p_Bot._KitInUse = true
end

-- Tries to find first available kit.
---@param p_TeamName string|'"US"'|'"RU"'
---@param p_KitName string|'"Assault"'|'"Engineer"'|'"Support"'|'"Recon"'
---@return DataContainer|nil
function BotSpawner:_FindKit(p_TeamName, p_KitName)
	local s_GameModeKits = {
		'',  -- Standard.
		'_GM', -- Gun Master on XP2 Maps.
		'_GM_XP4', -- Gun Master on XP4 Maps.
		'_XP4', -- Copy of Standard for XP4 Maps.
		'_XP4_SCV' -- Scavenger on XP4 Maps.
	}

	for l_KitType = 1, #s_GameModeKits do
		local s_ProperKitName = string.lower(p_KitName)
		s_ProperKitName = s_ProperKitName:gsub("%a", string.upper, 1)

		local s_FullKitName = string.upper(p_TeamName) .. s_ProperKitName .. s_GameModeKits[l_KitType]
		local s_Kit = self:GetResourceDataContainer('Gameplay/Kits/' .. s_FullKitName)

		if s_Kit ~= nil then
			return s_Kit
		end
	end

	return nil
end

---@param p_TeamName string|'"US"'|'"RU"'
---@param p_KitName string|'"Assault"'|'"Engineer"'|'"Support"'|'"Recon"'
---@param p_ColorName string
---@return DataContainer|nil
function BotSpawner:_FindAppearance(p_TeamName, p_KitName, p_ColorName)
	local s_GameModeAppearances = {
		'MP/', -- Standard.
		'MP_XP4/', -- Gun Master on XP2 Maps.
	}

	-- 'Persistence/Unlocks/Soldiers/Visual/MP[or:MP_XP4]/Us/MP_US_Assault_Appearance_'..p_ColorName
	for l_Index = 1, #s_GameModeAppearances do
		local l_GameMode = s_GameModeAppearances[l_Index]
		local s_AppearanceString = ""
		if p_ColorName == "DEFAULT" then
			if l_GameMode == "MP/" then
				s_AppearanceString = 'MP/' ..
					p_TeamName .. '/MP_' .. string.upper(p_TeamName) .. '_' .. p_KitName .. '_Appearance01'
			else
				s_AppearanceString = 'MP/' ..
					p_TeamName .. '/MP_' .. string.upper(p_TeamName) .. '_' .. p_KitName .. '_Appearance01_XP4'
			end
		else
			s_AppearanceString = l_GameMode ..
				p_TeamName .. '/MP_' .. string.upper(p_TeamName) .. '_' .. p_KitName .. '_Appearance_' .. p_ColorName
		end

		local s_Appearance = self:GetResourceDataContainer('Persistence/Unlocks/Soldiers/Visual/' ..
			s_AppearanceString)

		if s_Appearance ~= nil then
			return s_Appearance
		end
	end

	return nil
end

---@param p_Bot Bot
---@param p_BotKit BotKits|integer
---@param p_Team string
---@param p_NewWeapons boolean
function BotSpawner:_SetBotWeapons(p_Bot, p_BotKit, p_Team, p_NewWeapons)
	if Globals.IsScavenger then
		p_Bot.m_WeaponKit = nil
		p_Bot.m_SecondaryGadget = nil
		p_Bot.m_PrimaryGadget = nil
		p_Bot.m_Grenade = nil
		p_Bot.m_Pistol = m_WeaponList:getWeapon(ScavengerWeapons[BotWeapons.Pistol][
		MathUtils:GetRandomInt(1, #ScavengerWeapons[BotWeapons.Pistol])])
		p_Bot.m_Knife = m_WeaponList:getWeapon(ScavengerWeapons[BotWeapons.Knife][
		MathUtils:GetRandomInt(1, #ScavengerWeapons[BotWeapons.Knife])])
		p_Bot.m_Primary = m_WeaponList:getWeapon(ScavengerWeapons[BotWeapons.Primary][
		MathUtils:GetRandomInt(1, #ScavengerWeapons[BotWeapons.Primary])])
	elseif Globals.IsGm then
		return
	elseif p_NewWeapons then
		p_Bot.m_WeaponKit = p_BotKit
		local s_Pistol = Config.Pistol
		local s_Knife = Config.Knife

		local s_Weapon = nil

		if p_BotKit == BotKits.Assault then
			s_Weapon = Config.AssaultWeapon
		elseif p_BotKit == BotKits.Engineer then
			s_Weapon = Config.EngineerWeapon
		elseif p_BotKit == BotKits.Support then
			s_Weapon = Config.SupportWeapon
		else
			s_Weapon = Config.ReconWeapon
		end

		if Config.UseRandomWeapon then
			s_Weapon = Weapons[p_BotKit][BotWeapons.Primary][p_Team][
			MathUtils:GetRandomInt(1, #Weapons[p_BotKit][BotWeapons.Primary][p_Team])]
			s_Pistol = Weapons[p_BotKit][BotWeapons.Pistol][p_Team][
			MathUtils:GetRandomInt(1, #Weapons[p_BotKit][BotWeapons.Pistol][p_Team])]
			s_Knife = Weapons[p_BotKit][BotWeapons.Knife][p_Team][
			MathUtils:GetRandomInt(1, #Weapons[p_BotKit][BotWeapons.Knife][p_Team])]
		end

		p_Bot.m_Primary = m_WeaponList:getWeapon(s_Weapon)
		if p_BotKit == BotKits.Engineer and
			(Globals.IsTdm or Globals.IsDomination or Globals.IsSquadRush or Globals.IsRushWithoutVehicles) then
			-- Don't use missiles without vehicles.
			p_Bot.m_PrimaryGadget = m_WeaponList:getWeapon(Weapons[p_BotKit][BotWeapons.Gadget1][p_Team][1])
		else
			p_Bot.m_PrimaryGadget = m_WeaponList:getWeapon(Weapons[p_BotKit][BotWeapons.Gadget1][p_Team][
			MathUtils:GetRandomInt(1, #Weapons[p_BotKit][BotWeapons.Gadget1][p_Team])])
		end
		p_Bot.m_SecondaryGadget = m_WeaponList:getWeapon(Weapons[p_BotKit][BotWeapons.Gadget2][p_Team][
		MathUtils:GetRandomInt(1, #Weapons[p_BotKit][BotWeapons.Gadget2][p_Team])])
		p_Bot.m_Pistol = m_WeaponList:getWeapon(s_Pistol)
		p_Bot.m_Grenade = m_WeaponList:getWeapon(Weapons[p_BotKit][BotWeapons.Grenade][p_Team][
		MathUtils:GetRandomInt(1, #Weapons[p_BotKit][BotWeapons.Grenade][p_Team])])
		p_Bot.m_Knife = m_WeaponList:getWeapon(s_Knife)
	end

	if Config.BotWeapon == BotWeapons.Primary or Config.BotWeapon == BotWeapons.Auto then
		p_Bot.m_ActiveWeapon = p_Bot.m_Primary
	elseif Config.BotWeapon == BotWeapons.Pistol then
		p_Bot.m_ActiveWeapon = p_Bot.m_Pistol
	elseif Config.BotWeapon == BotWeapons.Gadget2 then
		p_Bot.m_ActiveWeapon = p_Bot.m_SecondaryGadget
	elseif Config.BotWeapon == BotWeapons.Gadget1 then
		p_Bot.m_ActiveWeapon = p_Bot.m_PrimaryGadget
	elseif Config.BotWeapon == BotWeapons.Grenade then
		p_Bot.m_ActiveWeapon = p_Bot.m_Grenade
	else
		p_Bot.m_ActiveWeapon = p_Bot.m_Knife
	end
end

function BotSpawner:_SwitchTeams()
	local s_Players = PlayerManager:GetPlayers()

	for l_Index = 1, #s_Players do
		local l_Player = s_Players[l_Index]
		local s_OldTeam = l_Player.teamId

		if s_OldTeam ~= TeamId.TeamNeutral then
			local s_NewTeam = ((s_OldTeam + 1) % Globals.NrOfTeams)

			if s_NewTeam == 0 then
				s_NewTeam = Globals.NrOfTeams
			end

			if not Config.BotTeamNames or not m_Utilities:isBot(l_Player) then
				l_Player.teamId = s_NewTeam
			end
		end
	end
end

if g_BotSpawner == nil then
	---@type BotSpawner
	g_BotSpawner = BotSpawner()
end

return g_BotSpawner
