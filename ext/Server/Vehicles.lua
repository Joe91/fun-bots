---@class Vehicles
---@overload fun():Vehicles
Vehicles = class("Vehicles")

require('__shared/Constants/VehicleData')
---@type Utilities
local m_Utilities = require('__shared/Utilities')
---@type Logger
local m_Logger = Logger("Vehicles", Debug.Server.VEHICLES)

-- The cast VehicleEntityData(data) costs ~150 µs, reading the guid ~2 µs. The data of a vehicle never changes,
-- so the name is cached per data-instance.
---@type table<string, string>
local s_VehicleNameByDataGuid = {}

---Name of the vehicle (key of VehicleData) of a vehicle-entity.
---@param p_Entity ControllableEntity|Entity
---@return string|nil nil: no vehicle (any more)
function Vehicles:GetVehicleNameOfEntity(p_Entity)
	local s_Data = p_Entity.data
	local s_Guid = s_Data.instanceGuid
	local s_Key = s_Guid and s_Guid:ToString('D')
	local s_Name = s_Key and s_VehicleNameByDataGuid[s_Key]

	if s_Name == nil then
		-- The entity of a destroyed vehicle, its place taken by a soldier in the meantime.
		if not s_Data:Is('VehicleEntityData') then
			return nil
		end
		s_Name = (VehicleEntityData(s_Data).controllableType:gsub(".+/.+/", ""))
		if s_Key then
			s_VehicleNameByDataGuid[s_Key] = s_Name
		end
	end

	return s_Name
end

---@param p_Player Player
function Vehicles:FindOutVehicleType(p_Player)
	local s_VehicleType = VehicleTypes.NoVehicle -- No vehicle.

	local s_Controllable = p_Player and p_Player.controlledControllable
	if s_Controllable and not s_Controllable:Is("ServerSoldierEntity") then
		local s_VehicleName = self:GetVehicleNameOfEntity(s_Controllable)

		local s_VehicleData = VehicleData[s_VehicleName]
		if s_VehicleData and s_VehicleData.Type then
			s_VehicleType = s_VehicleData.Type
		end
	end

	return s_VehicleType
end

---@param p_Player Player?
function Vehicles:GetVehicleName(p_Player)
	local s_Controllable = p_Player and p_Player.controlledControllable
	if s_Controllable and not s_Controllable:Is("ServerSoldierEntity") then
		return self:GetVehicleNameOfEntity(s_Controllable)
	else
		return nil
	end
end

---@param p_Player Player?
function Vehicles:GetVehicle(p_Player)
	local s_VehicleName = self:GetVehicleName(p_Player)
	if s_VehicleName == nil then
		return nil
	end
	m_Logger:Write("s_VehicleName: " .. s_VehicleName)
	return VehicleData[s_VehicleName]
end

---Damage to a vehicle as from a hit (its internalHealth can only be read, the game takes no other value).
---@param p_Entity ControllableEntity
---@param p_Damage number
function Vehicles:Damage(p_Entity, p_Damage)
	local s_Info = DamageInfo()
	s_Info.position = p_Entity.transform.trans:Clone()
	s_Info.origin = p_Entity.transform.trans:Clone()
	s_Info.direction = Vec3(0.0, -1.0, 0.0)
	s_Info.damage = p_Damage
	s_Info.shouldForceDamage = true
	PhysicsEntity(p_Entity):ApplyDamage(s_Info)
end

---@param p_Entity ControllableEntity | Entity
function Vehicles:GetVehicleByEntity(p_Entity)
	local s_VehicleName = nil

	if p_Entity then
		s_VehicleName = self:GetVehicleNameOfEntity(p_Entity)
	end

	if s_VehicleName == nil then
		return nil
	end

	local s_VehicleData = VehicleData[s_VehicleName]

	if s_VehicleData == nil then
		m_Logger:Warning(s_VehicleName .. " not found")
	end

	return s_VehicleData
end

---@param p_Entity ControllableEntity?
---@param p_PlayerIsDriver boolean
function Vehicles:GetNrOfFreeSeats(p_Entity, p_PlayerIsDriver)
	if not p_Entity then
		return 0
	end

	local s_MaxEntries = p_Entity.entryCount
	local s_NrOfFreeSeats = 0
	local s_NumBotsInVehicle = 0

	local vehicleData = self:GetVehicle(p_Entity:GetPlayerInEntry(0))
	if not vehicleData then
		return 0
	end

	if vehicleData.Type == VehicleTypes.Gunship then
		s_MaxEntries = 2
	end
	if vehicleData.Type == VehicleTypes.MobileArtillery then
		s_MaxEntries = 1
	end
	if vehicleData.Type == VehicleTypes.UnarmedGunship then
		return 0
	end

	if Config.KeepVehicleSeatForPlayer and not p_PlayerIsDriver and s_MaxEntries > 2 then
		s_MaxEntries = s_MaxEntries - 1
	end

	for i = 0, s_MaxEntries - 1 do
		local s_Player = p_Entity:GetPlayerInEntry(i)

		if s_Player == nil then
			s_NrOfFreeSeats = s_NrOfFreeSeats + 1
		elseif m_Utilities:isBot(s_Player) then
			s_NumBotsInVehicle = s_NumBotsInVehicle + 1
		end

		-- If we've reached the MaxBotsPerVehicle limit, stop counting free seats
		if s_NumBotsInVehicle >= Config.MaxBotsPerVehicle then
			s_NrOfFreeSeats = 0
			break
		end
	end

	-- Cap the number of free seats at MaxBotsPerVehicle - s_NumBotsInVehicle
	s_NrOfFreeSeats = math.min(s_NrOfFreeSeats, Config.MaxBotsPerVehicle - s_NumBotsInVehicle)

	return s_NrOfFreeSeats
end

---The seats bots may take (0 .. count - 1): one is kept free for a player if there are enough, at most
---Config.MaxBotsPerVehicle (one more if a player drives).
---@param p_Entity ControllableEntity
---@param p_VehicleData VehicleDataInner
---@param p_PlayerIsDriver boolean
---@return integer
function Vehicles:GetBotSeatCount(p_Entity, p_VehicleData, p_PlayerIsDriver)
	local s_MaxEntries = p_Entity.entryCount
	if p_VehicleData.Type == VehicleTypes.Gunship then
		s_MaxEntries = 2
	end
	if p_VehicleData.Type == VehicleTypes.MobileArtillery then
		s_MaxEntries = 1
	end
	if p_VehicleData.Type == VehicleTypes.UnarmedGunship then
		s_MaxEntries = 0
	end

	if not p_PlayerIsDriver then
		-- Leave a place for a player if more than two seats are available.
		if s_MaxEntries > 2 and Config.KeepVehicleSeatForPlayer then
			s_MaxEntries = s_MaxEntries - 1
		end
		-- Limit the bots per vehicle, if no player is the driver.
		if s_MaxEntries > Config.MaxBotsPerVehicle then
			s_MaxEntries = Config.MaxBotsPerVehicle
		end
	else
		-- Allow one more bot, if driver is player.
		if s_MaxEntries > (Config.MaxBotsPerVehicle + 1) then
			s_MaxEntries = Config.MaxBotsPerVehicle + 1
		end
	end
	return s_MaxEntries
end

---Whether a bot may get into the vehicle (Bot:_EnterVehicleEntity): allowed by the config, a seat for bots is free.
---@param p_Entity ControllableEntity
---@param p_VehicleData VehicleDataInner
---@return boolean
function Vehicles:HasFreeBotSeat(p_Entity, p_VehicleData)
	if not Config.UseAirVehicles and self:IsAirVehicle(p_VehicleData) then
		return false
	end
	if not Config.UseJets and self:IsVehicleType(p_VehicleData, VehicleTypes.Plane) then
		return false
	end
	for l_Seat = 0, self:GetBotSeatCount(p_Entity, p_VehicleData, false) - 1 do
		if p_Entity:GetPlayerInEntry(l_Seat) == nil then
			return true
		end
	end
	return false
end

---How many seats a bot may still take (HasFreeBotSeat): the driver and its passengers walk to the vehicle together. An
---AMTRAC also takes them in its passenger seats (WalkInPassengerSeats).
---@param p_Entity ControllableEntity
---@param p_VehicleData VehicleDataInner
---@return integer
function Vehicles:FreeBotSeats(p_Entity, p_VehicleData)
	local s_Free = {}
	if self:HasFreeBotSeat(p_Entity, p_VehicleData) then
		for l_Seat = 0, self:GetBotSeatCount(p_Entity, p_VehicleData, false) - 1 do
			if p_Entity:GetPlayerInEntry(l_Seat) == nil then
				s_Free[l_Seat] = true
			end
		end
	end
	local s_Passengers = self:WalkInPassengerSeats(p_Entity, p_VehicleData)
	for l_Index = 1, #s_Passengers do
		s_Free[s_Passengers[l_Index]] = true
	end
	local s_Count = 0
	for _ in pairs(s_Free) do
		s_Count = s_Count + 1
	end
	return s_Count
end

---The passenger seats of an AMTRAC a bot that walks up to it may take, beyond Config.MaxBotsPerVehicle (the crew): the
---attackers of MP_017 rush only get ashore by boat and AMTRAC, 12 seats for 18 of them, the rest waited on the ship.
---Not the ones of a transport helicopter (it takes off at once). The crew seats are taken first (Bot:_EnterVehicleEntity).
---@param p_Entity ControllableEntity
---@param p_VehicleData VehicleDataInner|nil
---@return integer[] seat indices
function Vehicles:WalkInPassengerSeats(p_Entity, p_VehicleData)
	if p_VehicleData == nil or p_VehicleData.FirstPassengerSeat == nil or self:IsAirVehicle(p_VehicleData) then
		return {}
	end
	return self:FreePassengerSeats(p_Entity, p_VehicleData)
end

---The passenger seats of a transport helicopter or an AMTRAC that a bot may spawn in. They don't count towards
---Config.MaxBotsPerVehicle (that limits the crew: driver and gunners), the passengers get out at the objective
---(Bot:_CheckShouldExitVehicleIfPassenger). One of them is kept for a player (Config.KeepVehicleSeatForPlayer).
---@param p_Entity ControllableEntity
---@param p_VehicleData VehicleDataInner|nil
---@return integer[] seat indices
function Vehicles:FreePassengerSeats(p_Entity, p_VehicleData)
	local s_Free = {}
	if p_VehicleData == nil or p_VehicleData.FirstPassengerSeat == nil then
		return s_Free
	end
	for l_Seat = p_VehicleData.FirstPassengerSeat - 1, p_Entity.entryCount - 1 do
		if p_Entity:GetPlayerInEntry(l_Seat) == nil then
			s_Free[#s_Free + 1] = l_Seat
		end
	end
	if Config.KeepVehicleSeatForPlayer then
		table.remove(s_Free)
	end
	return s_Free
end

---@param p_Entity ControllableEntity
function Vehicles:IsEmpty(p_Entity)
	return self:GetNrOfFreeSeats(p_Entity, true) == p_Entity.entryCount
end

---@param p_VehicleData VehicleDataInner
---@param p_Index integer
---@param p_WeaponSelection integer
function Vehicles:GetPartIdForSeat(p_VehicleData, p_Index, p_WeaponSelection)
	local s_Part = -1
	if p_VehicleData and p_VehicleData.Parts then
		local s_NewPart = nil
		if type(p_VehicleData.Parts[p_Index + 1]) == "table" then
			if p_WeaponSelection == 0 then
				s_NewPart = p_VehicleData.Parts[p_Index + 1][1]
			else
				s_NewPart = p_VehicleData.Parts[p_Index + 1][p_WeaponSelection]
			end
		else
			s_NewPart = p_VehicleData.Parts[p_Index + 1]
		end
		if s_NewPart then
			s_Part = s_NewPart
		end
	end
	return s_Part
end

---@param p_VehicleData VehicleDataInner
---@param p_Index integer
function Vehicles:IsPassengerSeat(p_VehicleData, p_Index)
	if p_VehicleData and p_VehicleData.FirstPassengerSeat then
		return p_Index >= p_VehicleData.FirstPassengerSeat - 1
	end

	-- By default all except the driver
	return p_Index > 0;
end

---Drives on land: the ones that swim as well.
---@param p_VehicleData VehicleDataInner|nil
---@return boolean
function Vehicles:IsLandVehicle(p_VehicleData)
	return p_VehicleData ~= nil and (p_VehicleData.Terrain == VehicleTerrains.Land or p_VehicleData.Terrain == VehicleTerrains.Amphibious)
end

---@param p_VehicleData VehicleDataInner
---@param p_VehicleTerrain VehicleTerrains
function Vehicles:IsNotVehicleTerrain(p_VehicleData, p_VehicleTerrain)
	if p_VehicleData and p_VehicleData.Terrain then
		return p_VehicleData.Terrain ~= p_VehicleTerrain
	else
		return false
	end
end

---@param p_VehicleData VehicleDataInner|nil
---@return VehicleTypes
function Vehicles:VehicleType(p_VehicleData)
	if p_VehicleData and p_VehicleData.Type then
		return p_VehicleData.Type
	end

	return VehicleTypes.NoVehicle
end

---@param p_VehicleData VehicleDataInner
---@param p_VehicleType VehicleTypes
function Vehicles:IsVehicleType(p_VehicleData, p_VehicleType)
	return self:VehicleType(p_VehicleData) == p_VehicleType
end

---@param p_VehicleData VehicleDataInner
function Vehicles:IsChopper(p_VehicleData)
	return self:IsVehicleType(p_VehicleData, VehicleTypes.Chopper)
		or self:IsVehicleType(p_VehicleData, VehicleTypes.ScoutChopper)
		or self:IsVehicleType(p_VehicleData, VehicleTypes.TransportChopper)
end

---@param p_VehicleData VehicleDataInner
function Vehicles:IsMobileRespawnVehicle(p_VehicleData)
	return self:IsVehicleType(p_VehicleData, VehicleTypes.TransportChopper)
		or self:IsVehicleType(p_VehicleData, VehicleTypes.AMTRAC)
end

---@param p_VehicleData VehicleDataInner
function Vehicles:IsAirVehicle(p_VehicleData)
	return self:IsChopper(p_VehicleData)
		or self:IsVehicleType(p_VehicleData, VehicleTypes.Gunship)
		or self:IsVehicleType(p_VehicleData, VehicleTypes.Plane)
end

---@param p_VehicleData VehicleDataInner
function Vehicles:IsGunship(p_VehicleData)
	return self:IsVehicleType(p_VehicleData, VehicleTypes.Gunship)
		or self:IsVehicleType(p_VehicleData, VehicleTypes.UnarmedGunship)
end

---@param p_VehicleData VehicleDataInner
function Vehicles:IsAAVehicle(p_VehicleData)
	return self:IsVehicleType(p_VehicleData, VehicleTypes.AntiAir)
		or self:IsVehicleType(p_VehicleData, VehicleTypes.LightAA)
end

---@param p_VehicleType VehicleTypes
function Vehicles:IsAirVehicleType(p_VehicleType)
	return p_VehicleType == VehicleTypes.Chopper
		or p_VehicleType == VehicleTypes.ScoutChopper
		or p_VehicleType == VehicleTypes.Plane
		or p_VehicleType == VehicleTypes.Gunship
		or p_VehicleType == VehicleTypes.TransportChopper
end

---@param p_VehicleType VehicleTypes
function Vehicles:IsArmoredVehicleType(p_VehicleType)
	return p_VehicleType == VehicleTypes.Tank
		or p_VehicleType == VehicleTypes.IFV
		or p_VehicleType == VehicleTypes.MobileArtillery
		or p_VehicleType == VehicleTypes.LightAA
end

---Vehicles an engineer of the crew gets out of to repair them (Bot:_CheckOwnRepair), bots spawn into them as engineers.
---@param p_VehicleData VehicleDataInner|nil
---@return boolean
function Vehicles:IsRepairedByCrew(p_VehicleData)
	local s_Type = self:VehicleType(p_VehicleData)
	return self:IsArmoredVehicleType(s_Type) or s_Type == VehicleTypes.AntiAir
end

---@param p_VehicleType VehicleTypes
function Vehicles:IsNotVehicleType(p_VehicleData, p_VehicleType)
	if p_VehicleData and p_VehicleData.Type then
		return p_VehicleData.Type ~= p_VehicleType
	else
		return false
	end
end

---@param p_VehicleData VehicleDataInner
---@param p_Index integer
function Vehicles:GetAvailableWeaponSlots(p_VehicleData, p_Index)
	if p_VehicleData then
		if type(p_VehicleData.Parts[p_Index + 1]) == "table" then
			return #p_VehicleData.Parts[p_Index + 1]
		else
			if not p_VehicleData.Parts[p_Index + 1] or p_VehicleData.Parts[p_Index + 1] < 0 then
				return 0
			else
				return 1
			end
		end
	end
	return 0
end

---@param p_VehicleData VehicleDataInner
---@param p_Index integer
---@param p_WeaponSelection integer
function Vehicles:GetOffsets(p_VehicleData, p_Index, p_WeaponSelection)
	local s_Offset = Vec3.zero

	if p_VehicleData and p_VehicleData.Offset then
		s_Offset = p_VehicleData.Offset[p_Index + 1]
		if type(s_Offset) == "table" then
			if p_WeaponSelection ~= 0 then
				s_Offset = s_Offset[p_WeaponSelection]
			else
				s_Offset = s_Offset[1]
			end
		end
	end

	return s_Offset or Vec3.zero
end

---Angle of the shot relative to the forward of the aiming-part (as measured with "!aimeval").
---@param p_VehicleData VehicleDataInner
---@param p_Index integer
---@param p_WeaponSelection integer
---@return number yaw > 0 → shot goes left of the part-forward
---@return number pitch < 0 → shot goes above the part-forward
function Vehicles:GetAimOffsets(p_VehicleData, p_Index, p_WeaponSelection)
	if p_VehicleData == nil or p_VehicleData.AimOffset == nil then
		return 0.0, 0.0
	end

	local s_Offset = p_VehicleData.AimOffset[p_Index + 1]
	if type(s_Offset) == "table" then
		s_Offset = s_Offset[p_WeaponSelection ~= 0 and p_WeaponSelection or 1]
	end
	if s_Offset == nil then
		return 0.0, 0.0
	end

	return s_Offset.x, s_Offset.y
end

---@param p_VehicleData VehicleDataInner
---@param p_Index integer
---@param p_WeaponSelection integer
function Vehicles:GetRotationOffsets(p_VehicleData, p_Index, p_WeaponSelection)
	local s_Offset = Vec3.zero

	if p_VehicleData and p_VehicleData.RotationOffset then
		s_Offset = p_VehicleData.RotationOffset[p_Index + 1]
		if type(s_Offset) == "table" then
			if p_WeaponSelection ~= 0 then
				s_Offset = s_Offset[p_WeaponSelection]
			else
				s_Offset = s_Offset[1]
			end
		end
	end

	return s_Offset
end

---@param p_VehicleData VehicleDataInner
---@param p_Index integer
---@param p_WeaponSelection integer
function Vehicles:GetSpeedAndDrop(p_VehicleData, p_Index, p_WeaponSelection)
	local s_Drop = nil
	local s_Speed = nil

	if p_VehicleData and p_VehicleData.Speed then
		s_Speed = p_VehicleData.Speed[p_Index + 1]
		if type(s_Speed) == "table" then
			if p_WeaponSelection ~= 0 then
				s_Speed = s_Speed[p_WeaponSelection]
			else
				s_Speed = s_Speed[1]
			end
		end
	end
	if p_VehicleData and p_VehicleData.Drop then
		s_Drop = p_VehicleData.Drop[p_Index + 1]
		if type(s_Drop) == "table" then
			if p_WeaponSelection ~= 0 then
				s_Drop = s_Drop[p_WeaponSelection]
			else
				s_Drop = s_Drop[1]
			end
		end
	end
	if s_Speed == nil then
		s_Speed = 10000
	end
	if s_Drop == nil then
		s_Drop = 0.0
	end

	return s_Speed, s_Drop
end

---@param p_VehicleType VehicleTypes
---@param p_Bot Bot
function Vehicles:CheckForVehicleAttack(p_VehicleType, p_Bot)
	local s_InVehicle = g_BotStates:IsInVehicleState(p_Bot.m_ActiveState)
	if s_InVehicle then
		return VehicleAttackModes.AttackWithRifle -- Attack with main-weapon.
	end

	local s_Distance = p_Bot._DistanceToPlayer
	local s_Gadget1 = p_Bot.m_PrimaryGadget
	local s_Gadget2 = p_Bot.m_SecondaryGadget
	local s_IsSniper = false
	if (p_Bot.m_ActiveWeapon and p_Bot.m_ActiveWeapon.type == WeaponTypes.Sniper) then
		s_IsSniper = true
	end

	local s_AttackMode = VehicleAttackModes.NoAttack -- No attack.
	if p_VehicleType == VehicleTypes.MavBot or
		p_VehicleType == VehicleTypes.NoArmorVehicle or
		p_VehicleType == VehicleTypes.StationaryLauncher or
		p_VehicleType == VehicleTypes.Gadgets then                                               -- No idea what this might be.
		s_AttackMode = VehicleAttackModes.AttackWithRifle                                        -- Attack with rifle.
	end
	if (s_IsSniper and p_VehicleType == VehicleTypes.Chopper and Config.SnipersAttackChoppers) then -- Don't attack planes. Too fast...
		if m_Utilities:CheckProbability(Registry.BOT.PROBABILITY_ATTACK_CHOPPER_WITH_RIFLE) then
			s_AttackMode = VehicleAttackModes.AttackWithRifle                                    -- Attack with rifle.
		end
	end

	if p_VehicleType ~= VehicleTypes.MavBot then      -- MAV or EOD always with rifle.
		-- Always use rocket if possible. Not at planes: they are faster than the rocket, it can't hit them (and the
		-- lead can't be calculated).
		if s_Gadget1 and s_Gadget1.type == WeaponTypes.Rocket and p_Bot._RocketCooldownTimer <= 0
			and p_VehicleType ~= VehicleTypes.Plane then
			s_AttackMode = VehicleAttackModes.AttackWithRocket
		elseif s_Gadget2 and s_Gadget2.type == WeaponTypes.C4 and s_Distance < 25 then
			if not self:IsAirVehicleType(p_VehicleType) then
				s_AttackMode = VehicleAttackModes.AttackWithC4 -- Always use C4 if possible.
			end
		elseif s_Gadget1 and s_Gadget1.type == WeaponTypes.MissileAir and p_Bot._RocketCooldownTimer <= 0 then
			if self:IsAirVehicleType(p_VehicleType) then
				s_AttackMode = VehicleAttackModes.AttackWithMissileAir
			end
		elseif s_Gadget1 and s_Gadget1.type == WeaponTypes.MissileLand and p_Bot._RocketCooldownTimer <= 0 then
			if not self:IsAirVehicleType(p_VehicleType) then
				s_AttackMode = VehicleAttackModes.AttackWithMissileLand
			end
		end
	end

	return s_AttackMode
end

if g_Vehicles == nil then
	---@type Vehicles
	g_Vehicles = Vehicles()
end

return g_Vehicles
