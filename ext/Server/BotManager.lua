---@class BotManager
---@overload fun():BotManager
BotManager = class('BotManager')

require('Bot/Bot')

---@type Utilities
local m_Utilities = require('__shared/Utilities')
local m_Vehicles = require("Vehicles")
local m_BotCreator = require('BotCreator')
---@type ServerRaycasts
local m_ServerRaycasts = require('ServerRaycasts')
---@type DebugBridge
local m_DebugBridge = require('Debug/DebugBridge')
---@type Logger
local m_Logger = Logger("BotManager", Debug.Server.BOT)

-- A medic in a fight leaves it for a mate down only this close (metres): farther, a third to almost half of them died
-- on the way (bodies within 5 m: a fifth to a quarter, medics that weren't fighting: 10-15 %). The probability is
-- rolled every check (Registry.GAME_RAYCASTING.BOT_BOT_REVIVE_INTERVAL), so it only delays the revive.
local REVIVE_DISTANCE_IN_FIGHT = 5.0

-- Results of the raycasts of a client taken per message. A client sends at most one update's worth (its queue holds
-- GAME_RAYCASTING.MAX_QUEUED_RAYCASTS_BOT_BOT), more isn't from this mod.
local MAX_RAYCAST_RESULTS = 100

function BotManager:__init()
	self:RegisterVars()
end

function BotManager:RegisterVars()
	---@type Bot[]
	self._Bots = {}
	---@type table<string, Bot>
	---`[Player.name] -> Bot`
	self._BotsByName = {}
	---@type table<integer, Bot>
	---`[Player.id] -> Bot`
	self._BotsByPlayerId = {}
	---@type table<integer, Bot[]>
	self._BotsByTeam = { {}, {}, {}, {}, {} } -- neutral, team1, team2, team3, team4
	---@type table<integer, EntryInput>
	---`[Player.id] -> EntryInput`
	self._BotInputs = {}
	---@type integer[]
	self._ActivePlayers = {}
	self._BotAttackBotTimer = 0.0
	self._BotReviveBotTimer = 0.0
	self._DestroyBotsTimer = 0.0
	---@type integer[]
	self._BotsToDestroy = {}

	---@type integer[]
	---`BotId[]`
	self._BotBotAttackList = {}
	self._RaycastsPerActivePlayer = 0

	-- Position of the bot-bot check in the pairs of _BotBotAttackList (outer index, next inner index > outer).
	self._LastBotCheckIndex = 1
	self._LastBotCheckInner = 2
	-- Pairs checked for their distance in this round (debug stats).
	self._BotBotPairsChecked = 0
	self._LastPlayerCheckIndex = 1
	-- Rounds over all bot-pairs so far (far pairs only in every second one).
	self._BotBotRound = 0
	self._InitDone = false

	-- update-timers
	self._CycleTimeL0 = 1.0 / SharedUtils:GetTickrate()
	self._RatioL0L1 = math.floor(Registry.BOT.BOT_FAST_UPDATE_CYCLE / self._CycleTimeL0) + 1
	self._RatioL0L2 = math.floor(Registry.BOT.BOT_UPDATE_CYCLE / self._CycleTimeL0) + 1
	self._RatioL0L3 = math.floor(Registry.BOT.BOT_SLOW_UPDATE_CYCLE / self._CycleTimeL0) + 1

	self._L1CycleTime = self._RatioL0L1 * self._CycleTimeL0
	self._L2CycleTime = self._RatioL0L2 * self._CycleTimeL0
	self._L3CycleTime = self._RatioL0L3 * self._CycleTimeL0
	--
	self._L0Counter = 0
	self._L1Counter = 0
	self._L2Counter = 0

	m_Logger:Write("CycleTimes L0=" .. tostring(self._CycleTimeL0) .. " L1=" .. tostring(self._L1CycleTime) .. " L2=" .. tostring(self._L2CycleTime) .. " L3=" .. tostring(self._L3CycleTime))
end

-- =============================================
-- Events
-- =============================================

---VEXT Shared Level:Destroy Event
function BotManager:OnLevelDestroy()
	Bot.ForgetBreaches()
	m_Logger:Write("destroyLevel")

	self._InitDone = false
	self:ResetAllBots()

	self._ActivePlayers = {}
	self._BotAttackBotTimer = 0.0
	self._BotReviveBotTimer = 0.0
	self._DestroyBotsTimer = 0.0
	self._BotsToDestroy = {}
	self._BotBotAttackList = {}
	self._RaycastsPerActivePlayer = 0
	self._LastBotCheckIndex = 1
	self._LastBotCheckInner = 2
	self._BotBotPairsChecked = 0
	self._LastPlayerCheckIndex = 1

	-- reset-timers
	self._L0Counter = 0
	self._L1Counter = 0
	self._L2Counter = 0
end

---@param p_Bots Bot[]
---@param p_BotCount integer
---@param p_Counter integer
---@param p_Ratio integer
---@param p_UpdateMethod string
---@param p_CycleTime number
function BotManager:UpdateBotsInBatches(p_Bots, p_BotCount, p_Counter, p_Ratio, p_UpdateMethod, p_CycleTime)
	local s_BatchSize = math.floor(p_BotCount / p_Ratio) + 1
	local s_StartIndex = s_BatchSize * p_Counter + 1
	local s_EndIndex = math.min(s_StartIndex + s_BatchSize - 1, p_BotCount)
	local s_Profile = self._ProfileStats
	for l_Index = s_StartIndex, s_EndIndex do
		local s_Bot = p_Bots[l_Index]
		if s_Profile then
			local s_State = s_Bot.m_ActiveState
			local s_MemBefore = collectgarbage("count")
			local s_StartTime = SharedUtils:GetTimeNS()
			s_State[p_UpdateMethod](s_State, s_Bot, p_CycleTime)
			self:_ProfileBotCall(p_UpdateMethod, s_State, s_Bot, SharedUtils:GetTimeNS() - s_StartTime, s_MemBefore)
		else
			s_Bot.m_ActiveState[p_UpdateMethod](s_Bot.m_ActiveState, s_Bot, p_CycleTime)
		end
	end
end

-- =============================================
-- Debug profiling (Registry.DEBUG.ROUND_STATS_INTERVAL)
-- =============================================

---@param p_Section string
---@param p_ElapsedNs number
function BotManager:_ProfileSection(p_Section, p_ElapsedNs)
	local s_Sections = self._ProfileStats.Sections
	local s_Ms = p_ElapsedNs / 1000000
	local s_Entry = s_Sections[p_Section]
	if s_Entry == nil then
		s_Entry = { Total = 0, Max = 0, Count = 0, AllocKb = 0 }
		s_Sections[p_Section] = s_Entry
	end
	-- Only exact while no GC step runs in between, otherwise freed memory is subtracted.
	local s_Mem = collectgarbage("count")
	s_Entry.AllocKb = s_Entry.AllocKb + math.max(0, s_Mem - self._ProfileSectionMem)
	self._ProfileSectionMem = s_Mem
	s_Entry.Total = s_Entry.Total + s_Ms
	s_Entry.Count = s_Entry.Count + 1
	if s_Ms > s_Entry.Max then
		s_Entry.Max = s_Ms
	end
end

---@param p_Method string
---@param p_State table
---@param p_Bot Bot
---@param p_ElapsedNs number
---@param p_MemBefore number Lua memory in KB before the call. Less memory afterwards means the GC ran inside the call.
function BotManager:_ProfileBotCall(p_Method, p_State, p_Bot, p_ElapsedNs, p_MemBefore)
	local s_Ms = p_ElapsedNs / 1000000
	local s_MemAfter = collectgarbage("count")
	if s_Ms >= 5 then
		local s_Stats = self._ProfileStats
		s_Stats.Spikes = s_Stats.Spikes + 1
		if s_MemAfter < p_MemBefore then
			s_Stats.SpikesWithGc = s_Stats.SpikesWithGc + 1
		end
	end
	local s_Worst = self._ProfileStats.WorstBotCalls
	local s_Key = p_Method .. ":" .. (self._StateNames[p_State] or "?")
	local s_Entry = s_Worst[s_Key]
	if s_Entry == nil then
		s_Entry = { Total = 0, Max = 0, Count = 0, Bot = "", AllocKb = 0 }
		s_Worst[s_Key] = s_Entry
	end
	s_Entry.AllocKb = s_Entry.AllocKb + math.max(0, s_MemAfter - p_MemBefore)
	s_Entry.Total = s_Entry.Total + s_Ms
	s_Entry.Count = s_Entry.Count + 1
	if s_Ms > s_Entry.Max then
		s_Entry.Max = s_Ms
		s_Entry.Bot = p_Bot.m_Player and p_Bot.m_Player.name or "?"
	end
end

---Returns the collected profile data and starts a new collection.
---@return table
function BotManager:TakeProfileStats()
	if self._StateNames == nil then
		self._StateNames = {}
		for l_Name, l_State in pairs(g_BotStates.States) do
			self._StateNames[l_State] = l_Name
		end
	end

	local s_Stats = self._ProfileStats
	-- Without ROUND_STATS_PROFILE the round-stats only count frames (the profiling costs some time on every bot call).
	self._ProfileStats = Registry.DEBUG.ROUND_STATS_PROFILE and
		{ Sections = {}, WorstBotCalls = {}, Spikes = 0, SpikesWithGc = 0 } or nil
	return s_Stats
end

---VEXT Shared UpdateManager:Update Event
---@param p_DeltaTime number
---@param p_UpdatePass UpdatePass|integer
function BotManager:OnUpdateManagerUpdate(p_DeltaTime, p_UpdatePass)
	if p_UpdatePass ~= UpdatePass.UpdatePass_PostFrame then
		return
	end

	if not self._InitDone then
		return
	end

	local s_BotCount = #self._Bots
	if s_BotCount <= 0 then
		return
	end


	local s_Profile = self._ProfileStats
	local s_SectionStart = s_Profile and SharedUtils:GetTimeNS()
	if s_Profile then
		self._ProfileSectionMem = collectgarbage("count")
	end

	-- The server runs fewer frames than its tickrate when it can't keep up (big maps: 30 instead of 60). The batches
	-- and the turning count frames: scale them with the real frame-time, else all timers of the bots and their
	-- turning run at half the speed there.
	local s_FrameFactor = math.min(math.max(p_DeltaTime / self._CycleTimeL0, 1.0), 4.0)
	Globals.YawPerFrame = math.rad(Registry.BOT.MAX_YAW_PER_SEC) * self._CycleTimeL0 * s_FrameFactor

	self:UpdateBotsInBatches(self._Bots, s_BotCount, self._L1Counter, self._RatioL0L2, "Update",
		self._L2CycleTime * s_FrameFactor)

	self:UpdateBotsInBatches(self._Bots, s_BotCount, self._L0Counter, self._RatioL0L1, "UpdateFast",
		self._L1CycleTime * s_FrameFactor)

	self:UpdateBotsInBatches(self._Bots, s_BotCount, self._L2Counter, self._RatioL0L3, "UpdateSlow",
		self._L3CycleTime * s_FrameFactor)

	if s_Profile then
		local s_Now = SharedUtils:GetTimeNS()
		self:_ProfileSection("Batches", s_Now - s_SectionStart)
		s_SectionStart = s_Now
	end

	-- Update every tick (base-update - needed every time)
	local s_Bots = self._Bots
	for l_Index = 1, s_BotCount do
		local l_Bot = s_Bots[l_Index]
		local l_Player = l_Bot.m_Player
		local l_Soldier = l_Player.soldier
		if l_Soldier then                                         -- only update bots with a soldier
			if s_Profile then
				local s_MemBefore = collectgarbage("count")
				local s_StartTime = SharedUtils:GetTimeNS()
				l_Soldier:SingleStepEntry(l_Player.controlledEntryId)
				local s_StepEnd = SharedUtils:GetTimeNS()
				local s_State = l_Bot.m_ActiveState
				self:_ProfileBotCall("SingleStepEntry", s_State, l_Bot, s_StepEnd - s_StartTime, s_MemBefore)
				s_MemBefore = collectgarbage("count")
				s_StepEnd = SharedUtils:GetTimeNS()
				s_State:UpdateVeryFast(l_Bot)
				self:_ProfileBotCall("UpdateVeryFast", s_State, l_Bot, SharedUtils:GetTimeNS() - s_StepEnd, s_MemBefore)
			else
				l_Soldier:SingleStepEntry(l_Player.controlledEntryId) -- engine-requirement
				l_Bot.m_ActiveState:UpdateVeryFast(l_Bot)
			end
		end
	end

	if s_Profile then
		local s_Now = SharedUtils:GetTimeNS()
		self:_ProfileSection("VeryFast", s_Now - s_SectionStart)
		s_SectionStart = s_Now
	end

	-- Optimize counter reset logic
	self._L0Counter = (self._L0Counter + 1) % self._RatioL0L1
	self._L1Counter = (self._L1Counter + 1) % self._RatioL0L2
	self._L2Counter = (self._L2Counter + 1) % self._RatioL0L3


	-- other checks and stuff
	if Config.BotsAttackBots then
		if self._BotAttackBotTimer >= Registry.GAME_RAYCASTING.BOT_BOT_CHECK_INTERVAL then
			-- Subtract instead of reset: with 30 Hz (33 ms frames) a reset made 15 checks per second out of 20.
			self._BotAttackBotTimer = self._BotAttackBotTimer - Registry.GAME_RAYCASTING.BOT_BOT_CHECK_INTERVAL
			if self._BotAttackBotTimer >= Registry.GAME_RAYCASTING.BOT_BOT_CHECK_INTERVAL then
				self._BotAttackBotTimer = 0.0 -- No catching up after a long frame.
			end
			self:_CheckForBotBotAttack()
			if s_Profile then
				local s_Now = SharedUtils:GetTimeNS()
				self:_ProfileSection("BotBotAttack", s_Now - s_SectionStart)
				s_SectionStart = s_Now
			end
		end

		self._BotAttackBotTimer = self._BotAttackBotTimer + p_DeltaTime
	end

	if m_ServerRaycasts.m_Enabled then
		m_ServerRaycasts:UpdatePlayerChecks(self, self._ActivePlayers, p_DeltaTime)
		if s_Profile then
			local s_Now = SharedUtils:GetTimeNS()
			self:_ProfileSection("ServerRaycasts", s_Now - s_SectionStart)
			s_SectionStart = s_Now
		end
	end

	if Config.BotsReviveBots
		and not Globals.IsGm
	then
		if self._BotReviveBotTimer >= Registry.GAME_RAYCASTING.BOT_BOT_REVIVE_INTERVAL then
			self._BotReviveBotTimer = 0.0
			self:_CheckForBotBotRevive()
			if s_Profile then
				local s_Now = SharedUtils:GetTimeNS()
				self:_ProfileSection("BotBotRevive", s_Now - s_SectionStart)
				s_SectionStart = s_Now
			end
		end

		self._BotReviveBotTimer = self._BotReviveBotTimer + p_DeltaTime
	end

	if #self._BotsToDestroy > 0 then
		if self._DestroyBotsTimer >= Registry.BOT.BOT_DESTROY_DELAY then
			self._DestroyBotsTimer = 0.0
			self:DestroyBot(table.remove(self._BotsToDestroy))
			if s_Profile then
				self:_ProfileSection("DestroyBot", SharedUtils:GetTimeNS() - s_SectionStart)
			end
		end

		self._DestroyBotsTimer = self._DestroyBotsTimer + p_DeltaTime
	end
end

---VEXT Server Player:Left Event
---@param p_Player Player
function BotManager:OnPlayerLeft(p_Player)
	-- Remove all references of player.
	for l_Index = 1, #self._Bots do
		self._Bots[l_Index]:ClearPlayer(p_Player)
	end

	-- Remove from active-players list.
	for l_Index = 1, #self._ActivePlayers do
		if self._ActivePlayers[l_Index] == p_Player.onlineId then
			table.remove(self._ActivePlayers, l_Index)
			break
		end
	end

	-- Check if player used a Bot-Name.
	if Registry.COMMON.ALLOW_PLAYER_BOT_NAMES then
		for l_Index = 1, #Globals.IgnoreBotNames do
			local l_BotNameToIgnore = Globals.IgnoreBotNames[l_Index]
			if l_BotNameToIgnore == p_Player.name then
				table.remove(Globals.IgnoreBotNames, l_Index)
				m_Logger:Write("Bot-Name " .. l_BotNameToIgnore .. " usable again")
				break
			end
		end
	end
end

---VEXT Server Soldier:HealthAction Event
---@param p_Soldier SoldierEntity
---@param p_Action HealthStateAction|integer
function BotManager:OnSoldierHealthAction(p_Soldier, p_Action)
	if p_Action == HealthStateAction.OnRevive and p_Soldier.player ~= nil then
		local s_Bot = self:GetBotById(p_Soldier.player.id)
		if not s_Bot then return end
		-- Randomize a delay of 50 to 300ms. So the Bot won't accept the revive immediately.
		s_Bot:SetActiveDelay(MathUtils:GetRandom(0.050, 0.300))
	end
end

---@param p_BotId integer
function BotManager:OnBotAbortWait(p_BotId)
	local s_Bot = self:GetBotById(p_BotId)

	if s_Bot ~= nil then
		s_Bot:ResetVehicleTimer()
	end
end

---@param p_BotId integer
function BotManager:OnBotExitVehicle(p_BotId)
	local s_Bot = self:GetBotById(p_BotId)

	if s_Bot ~= nil then
		s_Bot:ExitVehicle()
	end
end

---VEXT Server Vehicle:Damage Event
---@param p_VehicleEntity Entity @`ControllableEntity`
---@param p_Damage number
---@param p_DamageGiverInfo DamageGiverInfo|nil
function BotManager:OnVehicleDamage(p_VehicleEntity, p_Damage, p_DamageGiverInfo)
	-- Ignore healing.
	if p_Damage <= 0.0 then
		return
	end

	-- Ignore if no damage giver.
	if not p_DamageGiverInfo or not p_DamageGiverInfo.giver then
		return
	end

	-- Detect if we need to shoot back.
	if not Config.ShootBackIfHit then
		return
	end

	p_VehicleEntity = ControllableEntity(p_VehicleEntity)
	---@cast p_VehicleEntity ControllableEntity

	-- Loop all seats / entries.
	for l_EntryId = 0, p_VehicleEntity.entryCount - 1 do
		local s_Player = p_VehicleEntity:GetPlayerInEntry(l_EntryId)

		-- Make sure it's a bot.
		if s_Player and m_Utilities:isBot(s_Player) then
			local s_Bot = self:GetBotById(s_Player.id)

			if not s_Bot then
				m_Logger:Error("Could not find Bot for bot player " .. s_Player.name)
				goto continue_entry
			end

			-- Shoot back.
			s_Bot:ShootAt(p_DamageGiverInfo.giver, true)
			::continue_entry::
		end
	end
end

-- =============================================
-- Hooks
-- =============================================

---VEXT Server Soldier:Damage Hook
---@param p_HookCtx HookContext
---@param p_Soldier SoldierEntity
---@param p_Info DamageInfo
---@param p_GiverInfo DamageGiverInfo|nil
function BotManager:OnSoldierDamage(p_HookCtx, p_Soldier, p_Info, p_GiverInfo)
	-- Soldier → soldier damage only.

	-- Ignore if there is no player for this soldier.
	if not p_Soldier.player then
		return
	end

	-- Ignore healing.
	if p_Info.damage <= 0.0 then
		return
	end

	-- This is a bot.
	if m_Utilities:isBot(p_Soldier.player) then
		-- Getting hit shakes the aim.
		local s_HitBot = self:GetBotById(p_Soldier.player.id)
		if s_HitBot then
			s_HitBot:AddAimFlinch()
		end

		if p_GiverInfo and p_GiverInfo.giver then
			-- Detect if we need to shoot back.
			if Config.ShootBackIfHit then
				self:OnShootAt(p_GiverInfo.giver, p_Soldier.player.id, true)
			end

			-- Prevent bots from killing themselves. Bad bot, no suicide.
			if not Config.BotCanKillHimself and p_Soldier.player == p_GiverInfo.giver then
				p_Info.damage = 0.0
			end
		end
		-- This is a real player; check if the damage was dealt by a bot.
	else
		-- We have a giver.
		if p_GiverInfo and p_GiverInfo.giver then
			local s_Bot = self:GetBotById(p_GiverInfo.giver.id)

			-- This damage was dealt by a bot.
			if s_Bot and s_Bot.m_Player.soldier then
				-- Update the bot damage with the multipliers from the config.
				p_Info.damage = self:_GetDamageValue(p_Info.damage, s_Bot, p_Soldier)
			end
		end
	end

	-- Pass everything, modified or not.
	p_HookCtx:Pass(p_Soldier, p_Info, p_GiverInfo)
end

-- =============================================
-- Custom (Net-)Events
-- =============================================

---@param p_Player Player
---@param p_BotId integer
---@param p_IgnoreYaw boolean
function BotManager:OnShootAt(p_Player, p_BotId, p_IgnoreYaw)
	local s_Bot = self:GetBotById(p_BotId)

	if not s_Bot then
		return
	end

	s_Bot:ShootAt(p_Player, p_IgnoreYaw)
end

---@param p_Player Player
---@param p_BotId integer
function BotManager:OnRevivePlayer(p_Player, p_BotId)
	local s_Bot = self:GetBotById(p_BotId)

	if not s_Bot then
		return
	end

	s_Bot:Revive(p_Player)
end

---@param p_BotId1 integer
---@param p_BotId2 integer
function BotManager:OnBotShootAtBot(p_BotId1, p_BotId2)
	local s_Bot1 = self:GetBotById(p_BotId1)

	if not s_Bot1 then
		return
	end

	local s_Bot2 = self:GetBotById(p_BotId2)

	if not s_Bot2 then
		return
	end

	s_Bot1:ShootAt(s_Bot2.m_Player, false)
	s_Bot2:ShootAt(s_Bot1.m_Player, false)
end

---@param p_MissileEntity Entity
---@param p_MissileSpeed number
---@---@param p_TimeDelay number
function BotManager:CheckForFlareOrSmoke(p_MissileEntity, p_MissileSpeed, p_TimeDelay)
	p_MissileEntity = SpatialEntity(p_MissileEntity)

	local s_MissileTransform = p_MissileEntity.transform
	local s_MissilePosition = s_MissileTransform.trans:Clone()

	local s_SmallestAngle = 1.0
	local s_DriverOfVehicle = nil
	local s_DistanceToPlayer = 0

	local s_Iterator = EntityManager:GetIterator("ServerVehicleEntity")
	local s_Entity = s_Iterator:Next()

	local s_GunShipEntity = g_GameDirector:GetGunship()
	while s_Entity ~= nil do
		s_Entity = ControllableEntity(s_Entity)
		local s_DriverPlayer = s_Entity:GetPlayerInEntry(0)
		if s_GunShipEntity and (s_Entity.uniqueId == s_GunShipEntity.uniqueId) then
			local s_BotsPlayersInGunship = {}
			for i = 1, 2 do
				local s_TempPlayer = s_Entity:GetPlayerInEntry(i)
				if not s_TempPlayer then
					goto continue
				end
				local s_TempBot = self:GetBotById(s_TempPlayer.id)
				if s_TempBot then
					s_BotsPlayersInGunship[#s_BotsPlayersInGunship + 1] = s_TempPlayer
				end
				::continue::
			end
			if #s_BotsPlayersInGunship > 0 then
				s_DriverPlayer = s_BotsPlayersInGunship[MathUtils:GetRandomInt(1, #s_BotsPlayersInGunship)]
			else
				s_DriverPlayer = nil
			end
		end


		if s_DriverPlayer then
			local s_PositionVehicle = s_Entity.transform.trans:Clone()
			local s_VecMissile = (s_PositionVehicle - s_MissilePosition):Normalize()

			local s_Angle = math.acos(s_VecMissile:Dot(s_MissileTransform.forward))
			local s_Distance = s_PositionVehicle:Distance(s_MissilePosition)

			if s_Angle < s_SmallestAngle and s_Distance < 350 then
				s_SmallestAngle = s_Angle
				s_DriverOfVehicle = s_DriverPlayer
				s_DistanceToPlayer = s_Distance
			end
		end
		s_Entity = s_Iterator:Next()
	end

	if not s_DriverOfVehicle then
		return
	end

	local s_TargetBot = self:GetBotById(s_DriverOfVehicle.id)
	if s_TargetBot then
		local s_TimeToTravel = p_TimeDelay + s_DistanceToPlayer / p_MissileSpeed
		local s_DelayToFire = s_TimeToTravel * (0.5 + MathUtils:GetRandom(-0.1, 0.3)) -- 40-80 % of calc time
		s_TargetBot:FireFlareSmoke(s_DelayToFire)
		if m_DebugBridge.m_Enabled then
			m_DebugBridge:Event('missile', { bot = s_TargetBot.m_Id, vehicle = s_TargetBot.m_ActiveVehicle and s_TargetBot.m_ActiveVehicle.Name,
				distance = math.floor(s_DistanceToPlayer), angle = DebugBridge.Round(s_SmallestAngle, 2), delay = DebugBridge.Round(s_DelayToFire, 2),
				speed = p_MissileSpeed, start = p_TimeDelay })
		end
	end
end

---@param p_Player Player
---@param p_RaycastResults RaycastResults[]
function BotManager:OnClientRaycastResults(p_Player, p_RaycastResults)
	if type(p_RaycastResults) ~= 'table' then
		return
	end

	-- The client reports which bots can see each other. Bot:ShootAt still checks teams, distance and FOV,
	-- and Bot:Revive checks that a revive is possible, so a forged report can't make bots shoot teammates.

	for l_Index = 1, math.min(#p_RaycastResults, MAX_RAYCAST_RESULTS) do
		local l_RaycastResult = p_RaycastResults[l_Index]
		if type(l_RaycastResult) ~= 'table' then
			return
		end
		if l_RaycastResult.Mode == RaycastResultModes.ShootAtBot then
			self:OnBotShootAtBot(l_RaycastResult.Bot1, l_RaycastResult.Bot2)
		elseif l_RaycastResult.Mode == RaycastResultModes.ShootAtPlayer then
			self:OnShootAt(p_Player, l_RaycastResult.Bot1, l_RaycastResult.IgnoreYaw)
		elseif l_RaycastResult.Mode == RaycastResultModes.RevivePlayer then
			self:OnRevivePlayer(p_Player, l_RaycastResult.Bot1)
		end
	end
end

---@param p_Player Player
---@param p_BotId integer
function BotManager:OnRequestEnterVehicle(p_Player, p_BotId)
	if type(p_BotId) ~= 'number' then
		return
	end

	local s_Bot = self:GetBotById(p_BotId)

	if s_Bot and s_Bot.m_Player.soldier then
		s_Bot:EnterVehicleOfPlayer(p_Player)
	end
end

---@param p_Player Player
---@param p_SeatNumber integer
function BotManager:OnRequestChangeSeatVehicle(p_Player, p_SeatNumber)
	if type(p_SeatNumber) ~= 'number' or p_SeatNumber % 1 ~= 0 then
		return
	end

	local s_TargetEntryId = p_SeatNumber - 1
	local s_VehicleEntity = p_Player.controlledControllable

	if s_VehicleEntity and s_VehicleEntity.typeInfo.name == "ServerSoldierEntity" then
		s_VehicleEntity = p_Player.attachedControllable
	end

	-- No vehicle found.
	if not s_VehicleEntity then
		return
	end

	-- The seat number comes from the client.
	if s_TargetEntryId < 0 or s_TargetEntryId >= s_VehicleEntity.entryCount then
		return
	end

	-- Player in target seat.
	local s_TargetPlayer = s_VehicleEntity:GetPlayerInEntry(s_TargetEntryId)

	-- No player in target seat.
	if not s_TargetPlayer then
		return
	end

	local s_Bot = self:GetBotById(s_TargetPlayer.id)

	-- Real player in target seat.
	if not s_Bot then
		return
	end

	-- Exit vehicle with bot, so the real player can get this seat.
	s_Bot:AbortAttack()
	s_Bot.m_Player:ExitVehicle(false, false)
	p_Player:EnterVehicle(s_VehicleEntity, s_TargetEntryId)

	-- Find next free seat and re-enter with the bot if possible.
	for i = 0, s_VehicleEntity.entryCount - 1 do
		if s_VehicleEntity:GetPlayerInEntry(i) == nil then
			s_Bot.m_Player:EnterVehicle(s_VehicleEntity, i)
			s_Bot:UpdateVehicleMovableId()
			break
		end
	end
end

-- =============================================
-- Functions
-- =============================================

-- =============================================
-- Public Functions
-- =============================================

---@param p_Player Player
function BotManager:RegisterActivePlayer(p_Player)
	-- Check if the player is already listed
	if table.has(self._ActivePlayers, p_Player.onlineId) then
		return
	end

	-- Not listed, add to the list.
	self._ActivePlayers[#self._ActivePlayers + 1] = p_Player.onlineId
end

---Returns the teamId for the team that has the most real players
---@return TeamId
function BotManager:GetPlayerTeam()
	--- Count real players for each team
	---@type table<TeamId, integer>
	local s_CountPlayers = {}

	for l_TeamId = TeamId.Team1, Globals.NrOfTeams do
		---@cast l_TeamId TeamId

		s_CountPlayers[l_TeamId] = 0
		local s_Players = PlayerManager:GetPlayersByTeam(l_TeamId)

		for l_Index = 1, #s_Players do
			if not m_Utilities:isBot(s_Players[l_Index]) then
				s_CountPlayers[l_TeamId] = s_CountPlayers[l_TeamId] + 1
			end
		end
	end

	-- Get the team with the highest real-player count.
	---@type TeamId
	local s_PlayerTeam = TeamId.Team1

	for l_TeamId = TeamId.Team2, Globals.NrOfTeams do
		---@cast l_TeamId TeamId
		if s_CountPlayers[l_TeamId] > s_CountPlayers[s_PlayerTeam] then
			s_PlayerTeam = l_TeamId
		end
	end

	return s_PlayerTeam
end

---@return TeamId
function BotManager:GetBotTeam()
	if Config.BotTeam ~= TeamId.TeamNeutral then
		return Config.BotTeam
	end

	--- Count the real players of each team: the bots go into the team with the fewest.
	---@type table<TeamId, integer>
	local s_CountPlayers = {}

	for l_TeamId = TeamId.Team1, Globals.NrOfTeams do
		---@cast l_TeamId TeamId
		s_CountPlayers[l_TeamId] = 0
		local s_Players = PlayerManager:GetPlayersByTeam(l_TeamId)

		for l_Index = 1, #s_Players do
			if not m_Utilities:isBot(s_Players[l_Index]) then
				s_CountPlayers[l_TeamId] = s_CountPlayers[l_TeamId] + 1
			end
		end
	end

	-- The team with the fewest real players.
	---@type TeamId
	local s_BotTeam = TeamId.Team1

	for l_TeamId = TeamId.Team2, Globals.NrOfTeams do
		---@cast l_TeamId TeamId
		if s_CountPlayers[l_TeamId] < s_CountPlayers[s_BotTeam] then
			s_BotTeam = l_TeamId
		end
	end

	return s_BotTeam
end

function BotManager:ConfigGlobals()
	Globals.RespawnWayBots = Config.RespawnWayBots
	Globals.AttackWayBots = Config.AttackWayBots
	Globals.SpawnMode = Config.SpawnMode
	Globals.YawPerFrame = self:CalcYawPerFrame()

	local s_MaxPlayersRCON = RCON:SendCommand('vars.maxPlayers')
	local s_MaxPlayers = tonumber(s_MaxPlayersRCON[2])

	if s_MaxPlayers and s_MaxPlayers > 0 then
		Globals.MaxPlayers = s_MaxPlayers
		m_Logger:Write("there are " .. s_MaxPlayers .. " slots on this server")
	else
		-- Only fallback. Should not happen.
		Globals.MaxPlayers = 127
		m_Logger:Error("No Playercount found")
	end

	-- Calculate Raycast per Player. The clients do MAX_RAYCASTS_PER_PLAYER_PER_CYCLE per update (with the tickrate), but
	-- at least as many per second as with 60 Hz (ClientBotManager scales the budget below 60 Hz).
	local s_FactorTicksUpdate = Registry.GAME_RAYCASTING.BOT_BOT_CHECK_INTERVAL * math.max(SharedUtils:GetTickrate(), 60)
	local s_RaycastsMax = s_FactorTicksUpdate * (Registry.GAME_RAYCASTING.MAX_RAYCASTS_PER_PLAYER_BOT_BOT)
	-- Always round down one.
	self._RaycastsPerActivePlayer = math.floor(s_RaycastsMax - 0.1)

	self._InitDone = true
end

---@return number
function BotManager:CalcYawPerFrame()
	local s_DegreePerDeltaTime = Registry.BOT.MAX_YAW_PER_SEC / SharedUtils:GetTickrate()
	return (s_DegreePerDeltaTime / 360.0) * 2 * math.pi
end

---@param p_TeamId? TeamId
---@return Bot[]
function BotManager:GetBots(p_TeamId)
	if p_TeamId ~= nil then
		return self._BotsByTeam[p_TeamId + 1]
	else
		return self._Bots
	end
end

---@return integer
function BotManager:GetBotCount()
	return #self._Bots
end

---@param p_TeamId? TeamId
---@return integer
function BotManager:GetActiveBotCount(p_TeamId)
	local s_Count = 0

	for l_Index = 1, #self._Bots do
		local l_Bot = self._Bots[l_Index]
		if not l_Bot:IsInactive() then
			if p_TeamId == nil or l_Bot.m_Player.teamId == p_TeamId then
				s_Count = s_Count + 1
			end
		end
	end

	return s_Count
end

---@param p_TeamId? TeamId
---@return integer
function BotManager:GetInactiveBotCount(p_TeamId)
	local s_Count = 0

	for l_Index = 1, #self._Bots do
		local l_Bot = self._Bots[l_Index]
		if l_Bot:IsInactive() then
			if p_TeamId == nil or l_Bot.m_Player.teamId == p_TeamId then
				s_Count = s_Count + 1
			end
		end
	end

	return s_Count
end

function BotManager:GetInactiveBot(p_TeamId)
	for l_Index = 1, #self._Bots do
		local l_Bot = self._Bots[l_Index]
		if l_Bot:IsInactive() then
			if p_TeamId == nil or l_Bot.m_Player.teamId == p_TeamId then
				return l_Bot
			end
		end
	end

	return nil
end

-- Returns all real players.
---@return Player[]
function BotManager:GetPlayers()
	local s_AllPlayers = PlayerManager:GetPlayers()
	local s_Players = {}

	for i = 1, #s_AllPlayers do
		if not m_Utilities:isBot(s_AllPlayers[i]) then
			s_Players[#s_Players + 1] = s_AllPlayers[i]
		end
	end

	return s_Players
end

---Returns real player count
---@return integer
function BotManager:GetPlayerCount()
	return PlayerManager:GetPlayerCount() - #self._Bots
end

---Kits in use: of the bots that are spawned or about to spawn. Inactive bots (kept for the next round) don't count.
---@param p_TeamId? TeamId|integer
---@param p_ExcludeBot? Bot not counted, e.g. the bot that spawns right now
---@return table<BotKits, integer>
function BotManager:GetKitCount(p_TeamId, p_ExcludeBot)
	local s_AllCounts = {
		[BotKits.Assault] = 0,
		[BotKits.Support] = 0,
		[BotKits.Engineer] = 0,
		[BotKits.Recon] = 0,
	}

	for l_Index = 1, #self._Bots do
		local l_Bot = self._Bots[l_Index]
		if l_Bot._KitInUse and l_Bot ~= p_ExcludeBot and s_AllCounts[l_Bot.m_Kit] ~= nil and
			(p_TeamId == nil or p_TeamId == l_Bot.m_Player.teamId) then
			s_AllCounts[l_Bot.m_Kit] = s_AllCounts[l_Bot.m_Kit] + 1
		end
	end

	return s_AllCounts
end

---@param p_Player Player
---@param p_Option string|'"mode"'|'"speed"'
---@param p_Value BotMoveModes|BotMoveSpeeds
function BotManager:SetStaticOption(p_Player, p_Option, p_Value)
	local s_BotStates = g_BotStates
	for l_Index = 1, #self._Bots do
		local l_Bot = self._Bots[l_Index]
		if l_Bot:GetTargetPlayer() == p_Player then
			if s_BotStates:IsStaticState(l_Bot.m_ActiveState) then
				if p_Option == "mode" then
					---@cast p_Value BotMoveModes
					l_Bot:SetMoveMode(p_Value)
				end
			end
		end
	end
end

---@param p_Option string|'"shoot"'|'"respawn"'|'"moveMode"'
---@param p_Value boolean|BotMoveModes
function BotManager:SetOptionForAll(p_Option, p_Value)
	for l_Index = 1, #self._Bots do
		local l_Bot = self._Bots[l_Index]
		if p_Option == "shoot" then
			---@cast p_Value boolean
			l_Bot:SetShoot(p_Value)
		elseif p_Option == "respawn" then
			---@cast p_Value boolean
			l_Bot:SetRespawn(p_Value)
		elseif p_Option == "moveMode" then
			---@cast p_Value BotMoveModes
			l_Bot:SetMoveMode(p_Value)
		end
	end
end

---@param p_Player Player
---@param p_Option string|'"shoot"'|'"respawn"'|'"moveMode"'
---@param p_Value boolean|BotMoveModes
function BotManager:SetOptionForPlayer(p_Player, p_Option, p_Value)
	for l_Index = 1, #self._Bots do
		local l_Bot = self._Bots[l_Index]
		if l_Bot:GetTargetPlayer() == p_Player then
			if p_Option == "shoot" then
				---@cast p_Value boolean
				l_Bot:SetShoot(p_Value)
			elseif p_Option == "respawn" then
				---@cast p_Value boolean
				l_Bot:SetRespawn(p_Value)
			elseif p_Option == "moveMode" then
				---@cast p_Value BotMoveModes
				l_Bot:SetMoveMode(p_Value)
			end
		end
	end
end

---@param p_Name string
---@return Bot|nil
function BotManager:GetBotByName(p_Name)
	return self._BotsByName[p_Name]
end

---@param p_Id integer
---@return Bot|nil
function BotManager:GetBotById(p_Id)
	return self._BotsByPlayerId[p_Id]
end

---@param p_Name string
---@param p_TeamId TeamId
---@param p_SquadId SquadId
---@return Bot|nil
function BotManager:CreateBot(p_Name, p_TeamId, p_SquadId)
	local s_Bot = self:GetBotByName(p_Name)

	-- Bot exists, so just reset him.
	if s_Bot ~= nil and s_Bot.m_Player ~= nil and s_Bot.m_Player.input ~= nil then
		local s_OldTeamId = s_Bot.m_Player.teamId
		s_Bot.m_Player.teamId = p_TeamId
		s_Bot.m_Player.squadId = p_SquadId
		s_Bot:ResetVars()

		-- Move the bot to its new team list right away. RefreshTables() doesn't run in manual mode.
		if s_OldTeamId ~= p_TeamId then
			self:RefreshTables()
		end

		return s_Bot
	end

	-- Check for max-players.
	local s_PlayerLimit = Globals.MaxPlayers

	if Config.KeepOneSlotForPlayers then
		s_PlayerLimit = s_PlayerLimit - 1
	end

	if s_PlayerLimit <= PlayerManager:GetPlayerCount() then
		m_Logger:Write("playerlimit reached")
		return nil
	end

	-- Create a player for this bot.
	local s_BotPlayer = PlayerManager:CreatePlayer(p_Name, p_TeamId, p_SquadId)

	if s_BotPlayer == nil then
		m_Logger:Write("can't create more players on this team")
		return nil
	end

	-- Create input for this bot.
	local s_BotInput = EntryInput()
	s_BotInput.deltaTime = 1.0 / SharedUtils:GetTickrate()
	s_BotInput.flags = EntryInputFlags.AuthoritativeAiming
	s_BotPlayer.input = s_BotInput

	---@type Bot
	s_Bot = Bot(s_BotPlayer)
	s_Bot.m_Input = s_BotInput

	self._Bots[#self._Bots + 1] = s_Bot
	self._BotsByName[p_Name] = s_Bot
	self._BotsByPlayerId[s_BotPlayer.id] = s_Bot

	-- Teamid's in self._BotsByTeam are offset by 1.
	local s_TeamLookup = s_Bot.m_Player.teamId + 1
	self._BotsByTeam[s_TeamLookup] = self._BotsByTeam[s_TeamLookup] or {}
	self._BotsByTeam[s_TeamLookup][#self._BotsByTeam[s_TeamLookup] + 1] = s_Bot

	-- Bot inputs are stored to prevent garbage collection.
	self._BotInputs[s_BotPlayer.id] = s_BotInput
	return s_Bot
end

---@param p_Bot Bot
---@param p_Transform LinearTransform
---@param p_Pose CharacterPoseType
function BotManager:SpawnBot(p_Bot, p_Transform, p_Pose)
	local s_BotPlayer = p_Bot.m_Player

	-- Returns SoldierEntity.
	local s_BotSoldier = s_BotPlayer:CreateSoldier(s_BotPlayer.selectedKit, p_Transform) -- ~3 ms
	if not s_BotSoldier then
		m_Logger:Error("CreateSoldier failed")
		return nil
	end

	-- Customization of health of bot.
	s_BotSoldier.maxHealth = Config.BotMaxHealth
	s_BotPlayer:SpawnSoldierAt(s_BotSoldier, p_Transform, p_Pose) -- ~17 ms
end

---@param p_Player Player
function BotManager:KillPlayerBots(p_Player)
	for l_Index = 1, #self._Bots do
		local l_Bot = self._Bots[l_Index]
		if l_Bot:GetTargetPlayer() == p_Player then
			l_Bot:ResetVars()

			l_Bot:KillSoldier('player_bots')
		end
	end
end

function BotManager:ResetAllBots()
	for l_Index = 1, #self._Bots do
		local l_Bot = self._Bots[l_Index]
		l_Bot:Kill('reset_all') -- this also will call l_Bot:ResetVars()
	end
end

---@param p_Amount? integer
---@param p_TeamId? TeamId
---@param p_Reason? string for the debug-bridge (event "mod_kill"), default "kill_all"
function BotManager:KillAll(p_Amount, p_TeamId, p_Reason)
	local s_BotTable = self._Bots

	if p_TeamId then
		s_BotTable = self._BotsByTeam[p_TeamId + 1]
	end

	p_Amount = p_Amount or #s_BotTable
	-- start from the end, to kill the last spawned bots first
	for l_Index = #s_BotTable, 1, -1 do
		if p_Amount <= 0 then
			return
		end

		local l_Bot = s_BotTable[l_Index]

		-- Inactive bots are already out of the game and don't count towards the amount.
		if not l_Bot:IsInactive() then
			l_Bot:Kill(p_Reason or 'kill_all')
			p_Amount = p_Amount - 1
		end
	end
end

---@param p_Amount? integer
---@param p_TeamId? TeamId
---@param p_Force? boolean
function BotManager:DestroyAll(p_Amount, p_TeamId, p_Force)
	local s_BotTable = self._Bots

	if p_TeamId then
		s_BotTable = self._BotsByTeam[p_TeamId + 1]
	end

	p_Amount = p_Amount or #s_BotTable

	for l_Index = #s_BotTable, 1, -1 do
		if p_Amount <= 0 then
			return
		end

		local l_Bot = s_BotTable[l_Index]
		if p_Force then
			self:DestroyBot(l_Bot)
		else
			self._BotsToDestroy[#self._BotsToDestroy + 1] = l_Bot.m_Player.id
		end

		p_Amount = p_Amount - 1
	end
end

function BotManager:DestroyDisabledBots(p_ProtectBots)
	local s_ProtectedBots = {}
	for i = 1, Globals.NrOfTeams do
		s_ProtectedBots[i] = 0
	end

	for l_Index = 1, #self._Bots do
		local l_Bot = self._Bots[l_Index]
		if l_Bot:IsInactive() then
			local s_TeamId = l_Bot.m_Player.teamId
			if p_ProtectBots and (s_ProtectedBots[s_TeamId] < #g_GameDirector:GetSpawnableVehicle(s_TeamId)) then
				s_ProtectedBots[s_TeamId] = s_ProtectedBots[s_TeamId] + 1
			else
				self._BotsToDestroy[#self._BotsToDestroy + 1] = l_Bot.m_Player.id
			end
		end
	end
end

function BotManager:DestroyAllOldBotPlayers()
	local s_AllPlayers = PlayerManager:GetPlayers()
	for l_Index = 1, #s_AllPlayers do
		local l_Player = s_AllPlayers[l_Index]
		if l_Player ~= nil and l_Player.onlineId == 0 then
			if l_Player.soldier ~= nil then
				l_Player.soldier:Destroy()
			end
			PlayerManager:DeletePlayer(l_Player)
		end
	end
end

---@param p_Player Player
function BotManager:DestroyPlayerBots(p_Player)
	for l_Index = 1, #self._Bots do
		local l_Bot = self._Bots[l_Index]
		if l_Bot:GetTargetPlayer() == p_Player then
			self._BotsToDestroy[#self._BotsToDestroy + 1] = l_Bot.m_Player.id
		end
	end
end

function BotManager:RefreshTables()
	local s_NewTeamsTable = { {}, {}, {}, {}, {} }
	local s_NewBotTable = {}
	local s_NewBotbyNameTable = {}
	local s_NewBotsByPlayerIdTable = {}

	for l_Index = 1, #self._Bots do
		local l_Bot = self._Bots[l_Index]
		if l_Bot.m_Player ~= nil then
			s_NewBotTable[#s_NewBotTable + 1] = l_Bot
			s_NewTeamsTable[l_Bot.m_Player.teamId + 1][#s_NewTeamsTable[l_Bot.m_Player.teamId + 1] + 1] = l_Bot
			s_NewBotbyNameTable[l_Bot.m_Player.name] = l_Bot
			s_NewBotsByPlayerIdTable[l_Bot.m_Player.id] = l_Bot
		end
	end

	self._Bots = s_NewBotTable
	self._BotsByTeam = s_NewTeamsTable
	self._BotsByName = s_NewBotbyNameTable
	self._BotsByPlayerId = s_NewBotsByPlayerIdTable
end

---@param p_Bot Bot|string|integer @might be a string or integer as well
function BotManager:DestroyBot(p_Bot)
	if type(p_Bot) == 'string' then
		p_Bot = self._BotsByName[p_Bot]
	elseif type(p_Bot) == 'number' then
		p_Bot = self._BotsByPlayerId[p_Bot]
	end

	-- Bot was not found.
	if p_Bot == nil then
		return
	end
	---@cast p_Bot Bot

	for l_Index = #self._Bots, 1, -1 do
		local s_Bot = self._Bots[l_Index]

		if p_Bot.m_Id == s_Bot.m_Id then
			table.remove(self._Bots, l_Index)
		end

		-- This will clear all references of the bot that gets destroyed.
		s_Bot:ClearPlayer(p_Bot.m_Player)
	end

	local s_BotTeam = self._BotsByTeam[p_Bot.m_Player.teamId + 1]

	for l_Index = #s_BotTeam, 1, -1 do
		local s_Bot = s_BotTeam[l_Index]

		if p_Bot.m_Id == s_Bot.m_Id then
			table.remove(s_BotTeam, l_Index)
		end
	end

	self._BotsByName[p_Bot.m_Player.name] = nil
	self._BotsByPlayerId[p_Bot.m_Id] = nil
	self._BotInputs[p_Bot.m_Id] = nil
	m_BotCreator:RemoveActiveBot(p_Bot.m_Player.name);

	p_Bot:Destroy()
	---@diagnostic disable-next-line: cast-local-type
	p_Bot = nil
end

-- Comm-Actions.
-- All bots that are close to this player (and in the same team) leave the vehicles.
---@param p_Player Player
function BotManager:ExitVehicle(p_Player)
	if not p_Player.soldier then
		return
	end

	-- Find the closest bots in vehicle.
	local s_ClosestDistance = nil
	---@type Bot|nil
	local s_ClosestBot = nil

	local s_SoldierPosition = p_Player.soldier.worldTransform.trans:Clone()

	local s_BotStates = g_BotStates
	for l_Index = 1, #self._BotsByTeam[p_Player.teamId + 1] do
		local l_Bot = self._BotsByTeam[p_Player.teamId + 1][l_Index]
		local s_InVehicle = s_BotStates:IsInVehicleState(l_Bot.m_ActiveState)
			or s_BotStates:IsOnVehicleState(l_Bot.m_ActiveState)

		if s_InVehicle and l_Bot.m_Player.soldier then
			local s_BotSoldierPosition = nil
			if l_Bot.m_Player.controlledControllable then
				s_BotSoldierPosition = l_Bot.m_Player.controlledControllable.transform.trans:Clone()
			else
				s_BotSoldierPosition = l_Bot.m_Player.soldier.worldTransform.trans:Clone()
			end

			if s_BotSoldierPosition then
				if s_ClosestBot == nil then
					s_ClosestBot = l_Bot
					s_ClosestDistance = s_BotSoldierPosition:Distance(s_SoldierPosition)
				else
					local s_Distance = s_BotSoldierPosition:Distance(s_SoldierPosition)

					if s_Distance < s_ClosestDistance then
						s_ClosestDistance = s_Distance
						s_ClosestBot = l_Bot
					end
				end
			end
		end
	end

	--- if there is a bot, then there is a number as well
	---@cast s_ClosestDistance number

	if s_ClosestBot and s_ClosestDistance < Registry.COMMON.COMMAND_DISTANCE then
		local s_VehicleEntity = s_ClosestBot.m_Player.controlledControllable

		if not s_VehicleEntity then
			s_VehicleEntity = s_ClosestBot.m_Player.attachedControllable
		end

		if s_VehicleEntity then
			for l_EntryId = 0, s_VehicleEntity.entryCount - 1 do
				local s_Player = s_VehicleEntity:GetPlayerInEntry(l_EntryId)

				if s_Player then
					self:OnBotExitVehicle(s_Player.id)
				end
			end
		end
	end
end

-- One bot leaves the gunship of the player's team. The seat is kept free for a while, so the player can spawn into it.
---@param p_Player Player
function BotManager:FreeGunshipSeat(p_Player)
	local s_Gunship = g_GameDirector:GetGunship(p_Player.teamId)

	if not s_Gunship then
		ChatManager:SendMessage('Your team has no gunship.', p_Player)
		return
	end

	-- Prefer a seat that is already free, otherwise take the seat of the first bot.
	local s_EntryId = nil
	---@type Bot|nil
	local s_BotToExit = nil

	for l_EntryId = 1, s_Gunship.entryCount - 1 do
		local s_Player = s_Gunship:GetPlayerInEntry(l_EntryId)

		if s_Player == nil then
			s_EntryId = l_EntryId
			s_BotToExit = nil
			break
		elseif s_BotToExit == nil then
			local s_Bot = self:GetBotById(s_Player.id)

			if s_Bot then
				s_EntryId = l_EntryId
				s_BotToExit = s_Bot
			end
		end
	end

	if s_EntryId == nil then
		ChatManager:SendMessage('No gunship seat can be freed.', p_Player)
		return
	end

	g_GameDirector:ReserveGunshipEntry(s_EntryId)

	if s_BotToExit then
		s_BotToExit:ExitVehicle()
	end

	ChatManager:SendMessage(string.format('A gunship seat is kept free for you for %d seconds.',
		Registry.COMMON.GUNSHIP_SEAT_RESERVE_TIME), p_Player)
end

---@param p_Player Player
---@param p_Type string|'"ammo"'|'"medkit"'
function BotManager:Deploy(p_Player, p_Type)
	if not p_Player or not p_Player.soldier then
		return
	end

	local s_SoldierPosition = p_Player.soldier.worldTransform.trans:Clone()

	local s_BotStates = g_BotStates
	for l_Index = 1, #self._BotsByTeam[p_Player.teamId + 1] do
		local l_Bot = self._BotsByTeam[p_Player.teamId + 1][l_Index]
		if s_BotStates:IsSoldierState(l_Bot.m_ActiveState) then
			local s_BotPosition = l_Bot.m_Player.soldier and l_Bot.m_Player.soldier.worldTransform.trans

			if s_BotPosition then
				if p_Type == "ammo" and l_Bot.m_Kit == BotKits.Support then
					local s_Distance = s_BotPosition:Distance(s_SoldierPosition)

					if s_Distance < Registry.COMMON.COMMAND_DISTANCE then
						l_Bot:DeployIfPossible()
					end
				elseif p_Type == "medkit" and l_Bot.m_Kit == BotKits.Assault then
					local s_Distance = s_BotPosition:Distance(s_SoldierPosition)

					if s_Distance < Registry.COMMON.COMMAND_DISTANCE then
						l_Bot:DeployIfPossible()
					end
				end
			end
		end
	end
end

---@param p_Player Player
function BotManager:RepairVehicle(p_Player)
	if not p_Player or not p_Player.soldier or not p_Player.controlledControllable or
		p_Player.controlledControllable.typeInfo.name == "ServerSoldierEntity" then
		return
	end

	local s_SoldierPosition = p_Player.soldier.worldTransform.trans:Clone()

	local s_BotStates = g_BotStates
	for l_Index = 1, #self._BotsByTeam[p_Player.teamId + 1] do
		local l_Bot = self._BotsByTeam[p_Player.teamId + 1][l_Index]
		if s_BotStates:IsSoldierState(l_Bot.m_ActiveState) and l_Bot.m_Kit == BotKits.Engineer then
			local s_BotSoldier = l_Bot.m_Player.soldier

			if s_BotSoldier then
				local s_Distance = s_BotSoldier.worldTransform.trans:Distance(s_SoldierPosition)

				if s_Distance < Registry.COMMON.COMMAND_DISTANCE then
					l_Bot:Repair(p_Player)
					break
				end
			end
		end
	end
end

---@param p_Player Player
function BotManager:EnterVehicle(p_Player)
	local s_VehicleType = m_Vehicles:FindOutVehicleType(p_Player)
	if s_VehicleType == VehicleTypes.NoVehicle or s_VehicleType == VehicleTypes.MobileArtillery then
		return
	end

	-- Check for vehicle of player and seats.
	local s_MaxFreeSeats = p_Player.controlledControllable.entryCount - 1

	if s_MaxFreeSeats <= 0 then
		return
	end

	local s_SoldierPosition = p_Player.soldier.worldTransform.trans:Clone()

	local s_BotStates = g_BotStates
	for l_Index = 1, #self._BotsByTeam[p_Player.teamId + 1] do
		local l_Bot = self._BotsByTeam[p_Player.teamId + 1][l_Index]
		if s_BotStates:IsSoldierState(l_Bot.m_ActiveState) then
			local s_BotSoldier = l_Bot.m_Player.soldier

			if s_BotSoldier then
				local s_Distance = s_BotSoldier.worldTransform.trans:Distance(s_SoldierPosition)

				if s_Distance < Registry.COMMON.COMMAND_DISTANCE then
					l_Bot:EnterVehicleOfPlayer(p_Player)
					s_MaxFreeSeats = s_MaxFreeSeats - 1

					if s_MaxFreeSeats == 0 then
						break
					end
				end
			end
		end
	end
end

---@param p_Player Player
---@param p_Objective any To-do: add emmylua type
---@param p_ObjectiveMode? BotObjectiveModes defaults to BotObjectiveModes.Attack
function BotManager:Attack(p_Player, p_Objective, p_ObjectiveMode)
	p_ObjectiveMode = p_ObjectiveMode or BotObjectiveModes.Attack

	if not Globals.IsConquest or not p_Player or not p_Player.soldier then
		return
	end

	local s_MaxObjectiveBots = 4
	local s_SoldierPosition = p_Player.soldier.worldTransform.trans:Clone()

	for l_Index = 1, #self._BotsByTeam[p_Player.teamId + 1] do
		local l_Bot = self._BotsByTeam[p_Player.teamId + 1][l_Index]
		local s_BotSoldier = l_Bot.m_Player.soldier

		if s_BotSoldier then
			local s_Distance = s_BotSoldier.worldTransform.trans:Distance(s_SoldierPosition)

			if s_Distance < Registry.COMMON.COMMAND_DISTANCE then
				l_Bot:UpdateObjective(p_Objective, p_ObjectiveMode)
				s_MaxObjectiveBots = s_MaxObjectiveBots - 1

				if s_MaxObjectiveBots == 0 then
					break
				end
			end
		end
	end
end

-- =============================================
-- Private Functions
-- =============================================

---Runs the bot-bot-raycasts on the server (Registry.GAME_RAYCASTING.USE_SERVER_RAYCASTS) or sends them to the clients.
---@param p_RaycastData RaycastRequests[]
function BotManager:_DispatchRaycastsBotBotAttack(p_RaycastData)
	self._StatsBotBotRays = (self._StatsBotBotRays or 0) + #p_RaycastData
	if not m_ServerRaycasts.m_Enabled then
		self:_DistributeRaycastsBotBotAttack(p_RaycastData)
		return
	end

	for l_Index = 1, #p_RaycastData do
		local l_Entry = p_RaycastData[l_Index]
		local s_Bot1 = self:GetBotById(l_Entry.Bot1)
		local s_Bot2 = self:GetBotById(l_Entry.Bot2)

		if s_Bot1 and s_Bot2 and
			m_ServerRaycasts:CheckBotBot(s_Bot1, s_Bot2, l_Entry.Bot1InVehicle, l_Entry.Bot2InVehicle) then
			self:OnBotShootAtBot(l_Entry.Bot1, l_Entry.Bot2)
		end
	end
end

---@param p_RaycastData RaycastRequests[] To-do: add emmylua type
function BotManager:_DistributeRaycastsBotBotAttack(p_RaycastData)
	local s_RaycastIndex = 0
	local s_RaycastDataCount = #p_RaycastData
	local s_ActivePlayerCount = #self._ActivePlayers

	for i = 0, (s_ActivePlayerCount - 1) do
		local s_Index = ((self._LastPlayerCheckIndex + i) % s_ActivePlayerCount) + 1
		local s_ActivePlayer = PlayerManager:GetPlayerByOnlineId(self._ActivePlayers[s_Index])

		if s_ActivePlayer ~= nil then
			local s_RaycastsToSend = {}

			for l_Count = 1, self._RaycastsPerActivePlayer do
				if s_RaycastIndex < s_RaycastDataCount then
					s_RaycastIndex = s_RaycastIndex + 1
					s_RaycastsToSend[l_Count] = p_RaycastData[s_RaycastIndex]
				else
					NetEvents:SendUnreliableToLocal('CheckBotBotAttack', s_ActivePlayer, s_RaycastsToSend)
					self._LastPlayerCheckIndex = s_Index
					return
				end
			end

			NetEvents:SendUnreliableToLocal('CheckBotBotAttack', s_ActivePlayer, s_RaycastsToSend)
		end
	end
end

function BotManager:_CheckForBotBotAttack()
	local s_ServerRaycasts = m_ServerRaycasts.m_Enabled
	-- Not enough on either team and no players to use.
	if #self._ActivePlayers == 0 and not s_ServerRaycasts then
		return
	end

	-- Create tables and scramble them.
	if #self._BotBotAttackList == 0 then
		-- Filter out bots not in StationaryAA.
		for l_Index = 1, #self._Bots do
			local l_Bot = self._Bots[l_Index]
			if not l_Bot.m_ActiveVehicle or l_Bot.m_ActiveVehicle.Type ~= VehicleTypes.StationaryAA then
				self._BotBotAttackList[#self._BotBotAttackList + 1] = l_Bot.m_Id
			end
		end

		-- Randomize the botlist order.
		for i = #self._BotBotAttackList, 2, -1 do
			local j = math.random(i)
			self._BotBotAttackList[i], self._BotBotAttackList[j] = self._BotBotAttackList[j], self._BotBotAttackList[i]
		end
	end

	local s_Raycasts = 0
	local s_ChecksDone = 0

	---@type RaycastRequests[]
	local s_RaycastEntries = {}

	local s_BotStates = g_BotStates
	local s_AttackList = self._BotBotAttackList
	local s_AttackListCount = #s_AttackList
	local s_MaxRaycasts = s_ServerRaycasts and Registry.GAME_RAYCASTING.SERVER_RAYCASTS_BOT_BOT or
		#self._ActivePlayers * self._RaycastsPerActivePlayer

	-- Data needed per bot, kept on the bot and reused for BOT_BOT_INFO_MAX_AGE. This check runs 20 times per
	-- second over all bots, and every engine access allocates: reading everything each call fed the GC a lot.
	-- The position is only used for the distance pre-check (the raycast uses live positions), so a slightly
	-- older one is fine. It is stored as numbers, so no engine object is kept alive. Returns nil without soldier.
	local s_Now = m_Utilities:GetTime()
	local s_MaxAge = Registry.GAME_RAYCASTING.BOT_BOT_INFO_MAX_AGE
	local s_FarDistance = Registry.GAME_RAYCASTING.BOT_BOT_FAR_DISTANCE
	local s_FarRound = self._BotBotRound % 2 == 0
	local function _GetBotInfo(p_BotId)
		local s_InfoBot = self:GetBotById(p_BotId)
		if s_InfoBot == nil or s_InfoBot.m_Player == nil then
			return nil
		end

		local s_Info = s_InfoBot._BotBotInfo
		if s_Info == nil then
			s_Info = { Time = -1, HasSoldier = false }
			s_InfoBot._BotBotInfo = s_Info
		end

		if s_Now - s_Info.Time > s_MaxAge then
			s_Info.Time = s_Now
			local s_InfoPlayer = s_InfoBot.m_Player
			local s_InfoSoldier = s_InfoPlayer.soldier
			s_Info.HasSoldier = s_InfoSoldier ~= nil
			if s_InfoSoldier then
				local s_Controllable = s_InfoPlayer.controlledControllable
				local s_Position = s_Controllable and s_Controllable.transform.trans or s_InfoSoldier.worldTransform.trans
				s_Info.Bot = s_InfoBot
				s_Info.TeamId = s_InfoPlayer.teamId
				s_Info.X = s_Position.x
				s_Info.Y = s_Position.y
				s_Info.Z = s_Position.z
				s_Info.AttackDistance = s_InfoBot:GetAttackDistance()
				s_Info.InVehicle = s_BotStates:IsInVehicleState(s_InfoBot.m_ActiveState)
			end
		end

		if not s_Info.HasSoldier then
			return nil
		end
		return s_Info
	end

	-- Every pair of bots once per round: the outer bot i, the inner bots j > i. Both bots of a pair shoot at each other
	-- (OnBotShootAtBot), the first one that is ready to attack is the one the ray starts at.
	local s_Outer = self._LastBotCheckIndex
	local s_Inner = self._LastBotCheckInner
	while s_Outer < s_AttackListCount do
		local s_BotInfo = _GetBotInfo(s_AttackList[s_Outer])

		if s_BotInfo then
			local s_BotX, s_BotY, s_BotZ = s_BotInfo.X, s_BotInfo.Y, s_BotInfo.Z
			local s_BotTeamId = s_BotInfo.TeamId
			local s_BotReady = s_BotInfo.Bot:IsReadyToAttack(false, nil, false, true)

			for l_Inner = math.max(s_Inner, s_Outer + 1), s_AttackListCount do
				local s_EnemyInfo = _GetBotInfo(s_AttackList[l_Inner])

				if s_EnemyInfo and s_EnemyInfo.TeamId ~= s_BotTeamId and
					(s_BotReady or s_EnemyInfo.Bot:IsReadyToAttack(false, nil, false, true)) then
					-- Check distance.
					local s_DiffX = s_BotX - s_EnemyInfo.X
					local s_DiffY = s_BotY - s_EnemyInfo.Y
					local s_DiffZ = s_BotZ - s_EnemyInfo.Z
					local s_Distance = math.sqrt(s_DiffX * s_DiffX + s_DiffY * s_DiffY + s_DiffZ * s_DiffZ)
					s_ChecksDone = s_ChecksDone + 1
					local s_MaxDistance = math.max(s_BotInfo.AttackDistance, s_EnemyInfo.AttackDistance)

					-- Far pairs only in every second round (BOT_BOT_FAR_DISTANCE).
					if s_Distance <= s_MaxDistance and (s_Distance <= s_FarDistance or s_FarRound) then
						local s_First, s_Second = s_BotInfo, s_EnemyInfo
						if not s_BotReady then
							s_First, s_Second = s_EnemyInfo, s_BotInfo
						end
						s_RaycastEntries[#s_RaycastEntries + 1] = {
							Bot1 = s_First.Bot.m_Id,
							Bot2 = s_Second.Bot.m_Id,
							Bot1InVehicle = s_First.InVehicle,
							Bot2InVehicle = s_Second.InVehicle,
						}
						s_Raycasts = s_Raycasts + 1
					end

					if s_Raycasts >= s_MaxRaycasts or s_ChecksDone >= Registry.GAME_RAYCASTING.BOT_BOT_MAX_CHECKS then
						self._LastBotCheckIndex = s_Outer
						self._LastBotCheckInner = l_Inner + 1
						self._BotBotPairsChecked = self._BotBotPairsChecked + s_ChecksDone
						self:_DispatchRaycastsBotBotAttack(s_RaycastEntries)
						return
					end
				end
			end
		end

		s_Outer = s_Outer + 1
		s_Inner = s_Outer + 1
	end

	self._BotBotPairsChecked = self._BotBotPairsChecked + s_ChecksDone
	self:_DispatchRaycastsBotBotAttack(s_RaycastEntries)

	-- Should only reach here if every pair has been checked. Start over with a new order.
	self._LastBotCheckIndex = 1
	self._LastBotCheckInner = 2
	self._BotBotPairsChecked = 0
	self._BotBotAttackList = {}
	self._BotBotRound = self._BotBotRound + 1
end

function BotManager:_CheckForBotBotRevive()
	-- Not enough on either team and no players to use. The raycasts are done on the server anyway.
	if #self._ActivePlayers == 0 and not m_ServerRaycasts.m_Enabled then
		return
	end

	-- Create tables and scramble them.
	local s_DeadBots = {}
	local s_MedicBots = {}
	local s_BotsAlreadInRevive = {}

	local s_StateIdle = g_BotStates.States.Idle

	for l_Index = 1, #self._Bots do
		local l_Bot = self._Bots[l_Index]
		-- Dead bots wait in Idle. The medics are on foot: mostly Moving or Attacking (only Idle, they revived only right
		-- after their spawn: 5 of 538 deaths on MP_017).
		local s_State = l_Bot.m_ActiveState
		if s_State == s_StateIdle or g_BotStates:IsSoldierState(s_State) then
			if l_Bot.m_Player.corpse
				and not l_Bot.m_Player.corpse.isDead
				and not l_Bot.m_DontRevive
			then
				-- bot to revive found
				s_DeadBots[#s_DeadBots + 1] = l_Bot
			elseif l_Bot.m_Player.soldier and
				l_Bot.m_Kit == BotKits.Assault and
				l_Bot.m_Player.soldier.weaponsComponent.weapons[6] and
				string.find(l_Bot.m_Player.soldier.weaponsComponent.weapons[6].name, "Defibrillator") then
				if l_Bot._ActiveAction ~= BotActionFlags.ReviveActive then
					s_MedicBots[#s_MedicBots + 1] = l_Bot
				elseif l_Bot._ShootPlayerId ~= -1 then
					s_BotsAlreadInRevive[#s_BotsAlreadInRevive + 1] = l_Bot._ShootPlayerId
				end
			end
		end
	end

	-- remove bots, that get already revived
	local s_BotsToRevive = {}
	for l_Index0 = 1, #s_DeadBots do
		local l_DeadBot = s_DeadBots[l_Index0]
		local s_BotFound = false
		for l_Index1 = 1, #s_BotsAlreadInRevive do
			local l_BotId = s_BotsAlreadInRevive[l_Index1]
			if l_BotId == l_DeadBot.m_Id then
				s_BotFound = true
				break
			end
		end
		if not s_BotFound then
			s_BotsToRevive[#s_BotsToRevive + 1] = l_DeadBot
		end
	end

	-- Randomize the lists.
	for i = #s_MedicBots, 2, -1 do
		local j = math.random(i)
		s_MedicBots[i], s_MedicBots[j] = s_MedicBots[j], s_MedicBots[i]
	end
	-- Randomize the lists.
	for i = #s_BotsToRevive, 2, -1 do
		local j = math.random(i)
		s_BotsToRevive[i], s_BotsToRevive[j] = s_BotsToRevive[j], s_BotsToRevive[i]
	end

	local s_NrOfRaycastsDone = 0
	---@type MaterialFlags|integer
	local s_MaterialFlags = 0
	---@type RayCastFlags|integer
	local s_RaycastFlags = RayCastFlags.DontCheckWater | RayCastFlags.DontCheckCharacter

	if #s_MedicBots > 0 and #s_BotsToRevive > 0 then
		for l_Index0 = 1, #s_BotsToRevive do
			local l_DeadBot = s_BotsToRevive[l_Index0]
			local s_DeadBotTeam = l_DeadBot.m_Player.teamId
			for l_Index = #s_MedicBots, 1, -1 do
				local l_MedicBot = s_MedicBots[l_Index]
				if l_MedicBot.m_Player.teamId == s_DeadBotTeam then
					local s_PosBody = l_DeadBot.m_Player.corpse.physicsEntityBase.position:Clone()
					local s_PosMedic = l_MedicBot.m_Player.soldier.worldTransform.trans:Clone()
					local s_Distance = s_PosBody:Distance(s_PosMedic)

					local l_ReviveProbability = Registry.BOT.REVIVE_PROBABILITY
					local s_MaxDistance = Registry.BOT.REVIVE_DISTANCE
					if l_MedicBot._ShootPlayer ~= nil then
						l_ReviveProbability = Registry.BOT.REVIVE_PROBABILITY_IF_HAS_TARGET
						s_MaxDistance = REVIVE_DISTANCE_IN_FIGHT
					end

					local l_ShouldRevive = m_Utilities:CheckProbability(l_ReviveProbability)

					if s_Distance < s_MaxDistance and l_ShouldRevive then
						-- insert positions
						s_PosBody.y = s_PosBody.y + 0.2
						s_PosMedic.y = s_PosMedic.y + 1.6

						local s_Result = RaycastManager:CollisionRaycast(s_PosMedic, s_PosBody, 1, s_MaterialFlags, s_RaycastFlags)
						s_NrOfRaycastsDone = s_NrOfRaycastsDone + 1
						if #s_Result == 0 then
							-- free sight
							l_MedicBot:Revive(l_DeadBot.m_Player)
							table.remove(s_MedicBots, l_Index) -- delete entry to not go over it again
						end
						if s_NrOfRaycastsDone >= Registry.GAME_RAYCASTING.BOT_BOT_REVIVE_MAX_RAYCASTS then
							goto endOfCheck
						end
						if #s_Result == 0 then
							goto nextBody
						end
					end
				end
			end
			::nextBody::
		end
	end
	::endOfCheck::
end

---@param p_Damage integer
---@param p_Bot Bot
---@param p_Soldier SoldierEntity
---@return number
function BotManager:_GetDamageValue(p_Damage, p_Bot, p_Soldier)
	local s_ResultDamage = 0.0
	local s_DamageFactor = 1.0

	local s_ActiveWeapon = p_Bot.m_ActiveWeapon

	if not s_ActiveWeapon then
		m_Logger:Error("Bot without active weapon in Soldier:Damage")
		return s_ResultDamage
	end

	if g_BotStates:IsInVehicleState(p_Bot.m_ActiveState) then
		return p_Damage * Config.DamageFactorVehicles
	end

	local s_ActiveWeaponType = p_Bot.m_ActiveWeapon.type

	if s_ActiveWeaponType == WeaponTypes.Shotgun then
		s_DamageFactor = Config.DamageFactorShotgun
	elseif s_ActiveWeaponType == WeaponTypes.Assault then
		s_DamageFactor = Config.DamageFactorAssault
	elseif s_ActiveWeaponType == WeaponTypes.Carabine then
		s_DamageFactor = Config.DamageFactorCarabine
	elseif s_ActiveWeaponType == WeaponTypes.PDW then
		s_DamageFactor = Config.DamageFactorPDW
	elseif s_ActiveWeaponType == WeaponTypes.LMG then
		s_DamageFactor = Config.DamageFactorLMG
	elseif s_ActiveWeaponType == WeaponTypes.Sniper then
		s_DamageFactor = Config.DamageFactorSniper
	elseif s_ActiveWeaponType == WeaponTypes.Pistol then
		s_DamageFactor = Config.DamageFactorPistol
	elseif s_ActiveWeaponType == WeaponTypes.Knife then
		s_DamageFactor = Config.DamageFactorKnife
	end

	return p_Damage * s_DamageFactor
end

---@param p_Player Player
function BotManager:CommandBotsToFollow(p_Player)
	if not p_Player or not p_Player.soldier then
		return
	end

	self:CommandBotsToStopFollowing(p_Player, true) -- stop following first

	local s_NearbyBots = {}
	local s_PlayerPosition = p_Player.soldier.worldTransform.trans:Clone()
	local s_MaxFollowers = 2
	local s_MaxDistance = 30

	-- Get bots on same team
	local s_BotsOnTeam = self._BotsByTeam[p_Player.teamId + 1]

	for i = 1, #s_BotsOnTeam do
		local s_Bot = s_BotsOnTeam[i]
		if s_Bot.m_Player.soldier and
			s_Bot.m_ActiveState ~= g_BotStates.States.Following and
			not g_BotStates:IsInVehicleState(s_Bot.m_ActiveState) then
			local s_BotPosition = s_Bot.m_Player.soldier.worldTransform.trans:Clone()
			local s_Distance = s_BotPosition:Distance(s_PlayerPosition)

			if s_Distance < s_MaxDistance then
				table.insert(s_NearbyBots, {
					Bot = s_Bot,
					Distance = s_Distance
				})
			end
		end
	end

	-- Sort by distance and take closest
	table.sort(s_NearbyBots, function(a, b) return a.Distance < b.Distance end)

	local s_FollowersAssigned = 0
	for i = 1, math.min(#s_NearbyBots, s_MaxFollowers) do
		local s_BotData = s_NearbyBots[i]
		local s_Bot = s_BotData.Bot

		-- Set up following
		self:SetupBotFollowing(s_Bot, p_Player, i)
		s_FollowersAssigned = s_FollowersAssigned + 1
	end

	if s_FollowersAssigned > 0 then
		ChatManager:SendMessage(string.format('%d bot(s) are now following you!', s_FollowersAssigned), p_Player)
	else
		ChatManager:SendMessage('No nearby bots available to follow you.', p_Player)
	end
end

---@param p_Player Player
function BotManager:CommandBotsToStopFollowing(p_Player, p_NoLogging)
	local s_FollowersStopped = 0
	local s_BotsOnTeam = self._BotsByTeam[p_Player.teamId + 1]

	for i = 1, #s_BotsOnTeam do
		local s_Bot = s_BotsOnTeam[i]
		if s_Bot._FollowTargetPlayer == p_Player then
			s_Bot._FollowTargetPlayer = nil
			s_Bot._FollowWayPoints = {}
			s_FollowersStopped = s_FollowersStopped + 1
		end
	end

	if p_NoLogging then
		return
	end
	if s_FollowersStopped > 0 then
		ChatManager:SendMessage(string.format('%d bot(s) stopped following you.', s_FollowersStopped), p_Player)
	else
		ChatManager:SendMessage('No bots are following you.', p_Player)
	end
end

---@param p_Bot Bot
---@param p_Player Player
---@param p_Index integer
function BotManager:SetupBotFollowing(p_Bot, p_Player, p_Index)
	p_Bot._FollowWayPoints = {}
	p_Bot._FollowTargetPlayer = p_Player
end

if g_BotManager == nil then
	---@type BotManager
	g_BotManager = BotManager()
end

return g_BotManager
