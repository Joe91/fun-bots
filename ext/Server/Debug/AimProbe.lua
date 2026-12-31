---@class AimProbe
---@overload fun():AimProbe
-- Where the bullets of the bots on foot go: the angle between each impact and the point the bot aims at (the chest of
-- its target, Bot/BotAiming.lua), by distance and by type of the weapon. Off until the debug-command "aim_probe".
-- AimEvaluation.lua does the same for vehicles.
AimProbe = class('AimProbe')

---@type Utilities
local m_Utilities = require('__shared/Utilities')
---@type BotManager
local m_BotManager = require('BotManager')

-- Bullets farther off than this (rad) weren't meant for the target of the bot (it changed, or the bot turns).
local MAX_ERROR = 0.15
local MIN_DISTANCE = 5.0
local DISTANCE_STEP = 15

function AimProbe:__init()
	self.m_Enabled = false
	self._Groups = {}
end

---@param p_Enabled boolean
function AimProbe:SetEnabled(p_Enabled)
	self.m_Enabled = p_Enabled
	self._Groups = {}
end

---@param p_Name string
---@param p_Values table<string, number>
function AimProbe:_Add(p_Name, p_Values)
	local s_Group = self._Groups[p_Name]
	if s_Group == nil then
		s_Group = { Count = 0, Sums = {}, Squares = {} }
		self._Groups[p_Name] = s_Group
	end
	s_Group.Count = s_Group.Count + 1
	for l_Key, l_Value in pairs(p_Values) do
		s_Group.Sums[l_Key] = (s_Group.Sums[l_Key] or 0.0) + l_Value
		s_Group.Squares[l_Key] = (s_Group.Squares[l_Key] or 0.0) + l_Value * l_Value
	end
end

---@param p_Hit RayCastHit
---@param p_GiverInfo DamageGiverInfo
function AimProbe:OnBulletCollision(p_Hit, p_GiverInfo)
	local s_Giver = p_GiverInfo and p_GiverInfo.giver
	local s_Bot = s_Giver and m_BotManager:GetBotById(s_Giver.id)
	if not s_Bot or s_Bot.m_ActiveVehicle ~= nil or s_Bot._ShootPlayer == nil or s_Bot.m_ActiveWeapon == nil or
		s_Bot.m_ActiveWeapon.type > WeaponTypes.Sniper then
		return
	end
	local s_Soldier = s_Giver.soldier
	local s_Target = s_Bot._ShootPlayer.soldier
	if s_Soldier == nil or s_Target == nil then
		return
	end

	local s_Eye = s_Soldier.worldTransform.trans
	local s_EyeY = s_Eye.y + m_Utilities:getTargetHeight(s_Soldier, false, false)
	local s_Aim = s_Target.worldTransform.trans
	local s_AimY = s_Aim.y + m_Utilities:getTargetHeight(s_Target, true, false)
	local s_Hit = p_Hit.position
	local s_HitDistance = math.sqrt((s_Hit.x - s_Eye.x) ^ 2 + (s_Hit.z - s_Eye.z) ^ 2)
	local s_Distance = math.sqrt((s_Aim.x - s_Eye.x) ^ 2 + (s_Aim.z - s_Eye.z) ^ 2)
	if s_HitDistance < MIN_DISTANCE or s_Distance < MIN_DISTANCE then
		return
	end

	-- The bullet starts at the eye. Up and to the right are positive.
	local s_Pitch = math.atan(s_Hit.y - s_EyeY, s_HitDistance) - math.atan(s_AimY - s_EyeY, s_Distance)
	local s_Yaw = m_Utilities:NormalizeAngleRad(math.atan(s_Hit.x - s_Eye.x, s_Hit.z - s_Eye.z) -
		math.atan(s_Aim.x - s_Eye.x, s_Aim.z - s_Eye.z))
	if math.abs(s_Pitch) > MAX_ERROR or math.abs(s_Yaw) > MAX_ERROR then
		return
	end

	local s_Values = {
		pitch = s_Pitch * 1000.0,
		yaw = s_Yaw * 1000.0,
		up = s_Pitch * s_Distance,
		side = s_Yaw * s_Distance,
		drift = s_Bot._AimDriftPitch,
		acquire = s_Bot._AimAcquirePitch * 1000.0,
		flinch = s_Bot._AimFlinchPitch * 1000.0,
	}
	local s_Weapon = s_Soldier.weaponsComponent.currentWeapon
	local s_Sway = s_Weapon and s_Weapon.weaponFiring and s_Weapon.weaponFiring.gunSway
	if s_Sway then
		s_Values.recoil = s_Sway.currentRecoilDeviation.pitch * 1000.0
		s_Values.spread = s_Sway.currentDispersionDeviation.pitch * 1000.0
	end
	self:_Add(string.format('distance %02d', math.floor(s_Distance / DISTANCE_STEP) * DISTANCE_STEP), s_Values)
	self:_Add('weapon type ' .. tostring(s_Bot.m_ActiveWeapon.type), s_Values)
	self:_Add(s_Bot.m_Inaccuracy < 0.5 and 'better bots' or 'worse bots', s_Values)
end

---Mean and standard deviation of every value: angles in mrad, up and side in metres at the target.
---@return table<string, table>
function AimProbe:GetReport()
	local s_Report = {}
	for l_Name, l_Group in pairs(self._Groups) do
		local s_Entry = { count = l_Group.Count }
		for l_Key, l_Sum in pairs(l_Group.Sums) do
			local s_Mean = l_Sum / l_Group.Count
			local s_Variance = math.max(l_Group.Squares[l_Key] / l_Group.Count - s_Mean * s_Mean, 0.0)
			s_Entry[l_Key] = { math.floor(s_Mean * 100 + 0.5) / 100, math.floor(math.sqrt(s_Variance) * 100 + 0.5) / 100 }
		end
		s_Report[l_Name] = s_Entry
	end
	return s_Report
end

if g_AimProbe == nil then
	---@type AimProbe
	g_AimProbe = AimProbe()
end

return g_AimProbe
