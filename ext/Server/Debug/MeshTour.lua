---@class MeshTour
---@overload fun():MeshTour
MeshTour = class('MeshTour')

-- The walking test (funbots_debug/census/tour.py): all bots walk the mesh at once, each along given points (neighbours on
-- the mesh), with the movement they have in a round (Bot:UpdateZoneMovement: lanes, stairs, crowds, stuck checks). Where
-- one gives up, it goes on from the next point. Each answer has what happened since the one before:
--   left     tours not finished yet
--   walked   { { from, to, seconds, bot }, ... }
--   failed   { { from, to, "stuck"|"crowded"|"dead", bot, seconds since the start, pos, target }, ... }
--            target: the corner of its way it walked to
--            and what is in the way there (rays from the bot): { { x, y, z, made to break: 1|0 }, ... }
-- Points are counted from 0, as in the file of the mesh.

---@type BotManager
local m_BotManager = require('BotManager')
---@type NavZones
local m_NavZones = require('NavZones')

-- Points of a tour that are one route.
local TOUR_STRETCH = 8
-- Points the bot may have skipped (it cuts corners).
local TOUR_SKIP = 3

-- Rays from a stuck bot towards its target: metres beside it, above its feet, and how far.
local OBSTACLE_SIDES = { 0.0, -0.15, 0.15, -0.3, 0.3 }
local OBSTACLE_HEIGHTS = { 0.4, 0.8, 1.2, 1.6 }
local OBSTACLE_RANGE = 0.9

---@class MeshTourState
---@field Number integer
---@field Points integer[]
---@field Index integer the point it was at last
---@field Since number when
---@field Dead boolean|nil

function MeshTour:__init()
	self:_Clear()
end

function MeshTour:_Clear()
	---@type MeshTourState[]
	self._Queue = {}
	self._Left = 0
	self._Running = false
	self._Walked = {}
	self._Failed = {}
end

---@param p_Bridge DebugBridge
---@param p_Tours integer[][]
---@param p_Add boolean more tours to the ones running (they don't fit into one command)
---@return table
function MeshTour:Start(p_Bridge, p_Tours, p_Add)
	if not p_Add then
		self:_Clear()
		self._Count = 0
		for _, l_Bot in ipairs(m_BotManager:GetBots()) do
			l_Bot._MeshTour = nil
		end
	end
	local s_Mesh = m_NavZones:GetMesh()
	if s_Mesh == nil then
		error('no mesh')
	end
	for l_Index = 1, #p_Tours do
		local s_Points = {}
		for l_Point = 1, #p_Tours[l_Index] do
			s_Points[l_Point] = p_Tours[l_Index][l_Point] + 1
			if s_Mesh.Points[s_Points[l_Point]] == nil then
				error('no point ' .. p_Tours[l_Index][l_Point])
			end
		end
		self._Count = self._Count + 1
		self._Queue[#self._Queue + 1] = { Number = self._Count, Points = s_Points, Index = 1, Since = 0.0 }
		self._Left = self._Left + 1
	end
	if not self._Running and self._Left > 0 then
		self._Running = true
		p_Bridge:AddTask(self)
	end
	if not p_Add then
		self._Started = SharedUtils:GetTime()
	end
	local s_Result = { left = self._Left, walked = self._Walked, failed = self._Failed }
	self._Walked = {}
	self._Failed = {}
	return s_Result
end

---@param p_Bot Bot
---@param p_Point integer
---@return boolean
local function _PutOnto(p_Bot, p_Point)
	local s_Soldier = p_Bot.m_Player.soldier
	local s_Mesh = m_NavZones:GetMesh()
	if s_Soldier == nil or s_Mesh == nil then
		return false
	end
	local s_Transform = s_Soldier.worldTransform:Clone()
	s_Transform.trans = s_Mesh.Points[p_Point].Position:Clone()
	s_Soldier:SetTransform(s_Transform)
	return true
end

---A task of the DebugBridge: tours for the bots without one, and back onto the mesh for the ones that died.
---@param p_Bridge DebugBridge
---@return boolean done
function MeshTour:Update(p_Bridge)
	if not self._Running then
		return true
	end
	local s_Mesh = m_NavZones:GetMesh()
	for _, l_Bot in ipairs(m_BotManager:GetBots()) do
		local s_Alive = l_Bot.m_Player ~= nil and l_Bot.m_Player.soldier ~= nil
		local s_Tour = l_Bot._MeshTour
		if s_Tour ~= nil and not s_Alive and not s_Tour.Dead then
			s_Tour.Dead = true
			self:_Fail(l_Bot, s_Tour, 'dead')
		end
		if s_Alive and s_Tour == nil and #self._Queue > 0 then
			s_Tour = table.remove(self._Queue, 1)
			l_Bot._MeshTour = s_Tour
			s_Tour.Dead = true
		end
		if s_Alive and s_Tour ~= nil and (s_Tour.Dead or l_Bot.m_Zone == nil) and s_Mesh ~= nil then
			s_Tour.Dead = nil
			l_Bot.m_Border = nil
			if _PutOnto(l_Bot, s_Tour.Points[s_Tour.Index]) then
				l_Bot:_EnterZone(s_Mesh, s_Tour.Points[s_Tour.Index])
			end
		end
	end
	if self._Left <= 0 then
		self._Running = false
		return true
	end
	return false
end

---@param p_Bridge DebugBridge
---@param p_Reason string
function MeshTour:Abort(p_Bridge, p_Reason)
	self:_Clear()
	for _, l_Bot in ipairs(m_BotManager:GetBots()) do
		l_Bot._MeshTour = nil
	end
end

---The next stretch of the tour (Bot:_ZoneRoam).
---@param p_Bot Bot
---@param p_State BotZoneState
function MeshTour:Next(p_Bot, p_State)
	local s_Tour = p_Bot._MeshTour
	if s_Tour.Index >= #s_Tour.Points then
		self._Left = self._Left - 1
		p_Bot._MeshTour = nil
		p_Bot:_ZoneRouteTo(nil)
		p_State.Wait = 1.0
		return
	end
	local s_Here = s_Tour.Points[s_Tour.Index]
	if p_State.Point ~= s_Here then
		_PutOnto(p_Bot, s_Here)
		p_State.Point = s_Here
	end
	local s_Route = {}
	for l_Index = s_Tour.Index, math.min(#s_Tour.Points, s_Tour.Index + TOUR_STRETCH) do
		s_Route[#s_Route + 1] = s_Tour.Points[l_Index]
	end
	s_Tour.Since = SharedUtils:GetTime()
	p_State.Fails = 0
	p_Bot:_ZoneRouteTo(s_Route[#s_Route], s_Route)
	p_State.Wait = 0.0
end

---@param p_Bot Bot
---@param p_Point integer
function MeshTour:Passed(p_Bot, p_Point)
	local s_Tour = p_Bot._MeshTour
	for l_Index = s_Tour.Index + 1, math.min(#s_Tour.Points, s_Tour.Index + TOUR_SKIP) do
		if s_Tour.Points[l_Index] == p_Point then
			local s_Now = SharedUtils:GetTime()
			local s_Steps = l_Index - s_Tour.Index
			for l_Step = s_Tour.Index, l_Index - 1 do
				self._Walked[#self._Walked + 1] = { s_Tour.Points[l_Step] - 1, s_Tour.Points[l_Step + 1] - 1,
					DebugBridge.Round((s_Now - s_Tour.Since) / s_Steps, 1), p_Bot.m_Id }
			end
			s_Tour.Index = l_Index
			s_Tour.Since = s_Now
			return
		end
	end
end

---@param p_Position Vec3 of the soldier
---@param p_Target Vec3
---@return number[][]
local function _InTheWay(p_Position, p_Target)
	local s_X, s_Z = p_Target.x - p_Position.x, p_Target.z - p_Position.z
	local s_Length = math.sqrt(s_X * s_X + s_Z * s_Z)
	local s_Result = {}
	if s_Length < 0.1 then
		return s_Result
	end
	s_X, s_Z = s_X / s_Length, s_Z / s_Length
	local s_Range = math.min(OBSTACLE_RANGE, s_Length)
	local s_Flags = RayCastFlags.DontCheckCharacter | RayCastFlags.DontCheckRagdoll | RayCastFlags.DontCheckWater
	---@cast s_Flags RayCastFlags
	---@type MaterialFlags|integer
	local s_NoMaterialFlags = 0
	for _, l_Side in ipairs(OBSTACLE_SIDES) do
		for _, l_Height in ipairs(OBSTACLE_HEIGHTS) do
			local s_FromX, s_FromZ = p_Position.x - s_Z * l_Side, p_Position.z + s_X * l_Side
			local s_Hit = RaycastManager:CollisionRaycast(Vec3(s_FromX, p_Position.y + l_Height, s_FromZ),
				Vec3(s_FromX + s_X * s_Range, p_Position.y + l_Height, s_FromZ + s_Z * s_Range),
				1, s_NoMaterialFlags, s_Flags)[1]
			if s_Hit ~= nil then
				local s_Spot = DebugBridge.Vec(s_Hit.position)
				-- 0: solid, 1: breaks, 2: the part of something broken that stays.
				s_Spot[4] = 0
				if s_Hit.rigidBody ~= nil and s_Hit.rigidBody.typeInfo.name == 'BreakablePhysicsEntity'
					and Bot.BreaksAt(s_Hit.position) then
					s_Spot[4] = Bot.StaysAt(s_Hit.position) and 2 or 1
				end
				s_Result[#s_Result + 1] = s_Spot
			end
		end
	end
	return s_Result
end

---@param p_Bot Bot
---@param p_Tour MeshTourState
---@param p_Kind string
---@param p_Target Vec3|nil
function MeshTour:_Fail(p_Bot, p_Tour, p_Kind, p_Target)
	local s_Next = p_Tour.Points[p_Tour.Index + 1]
	if s_Next == nil then
		return
	end
	local s_Soldier = p_Bot.m_Player ~= nil and p_Bot.m_Player.soldier or nil
	self._Failed[#self._Failed + 1] = { p_Tour.Points[p_Tour.Index] - 1, s_Next - 1, p_Kind, p_Bot.m_Id,
		DebugBridge.Round(SharedUtils:GetTime() - self._Started, 1),
		s_Soldier ~= nil and DebugBridge.Vec(s_Soldier.worldTransform.trans) or nil,
		s_Soldier ~= nil and p_Target ~= nil and DebugBridge.Vec(p_Target) or nil,
		s_Soldier ~= nil and p_Target ~= nil and _InTheWay(s_Soldier.worldTransform.trans, p_Target) or nil }
	p_Tour.Index = p_Tour.Index + 1
end

---It gave up the connection it is on (Bot:_ZoneGiveUpConnection): on from the next point.
---@param p_Bot Bot
---@param p_State BotZoneState
---@param p_Crowded boolean
function MeshTour:GaveUp(p_Bot, p_State, p_Crowded)
	local s_Target = p_State.Targets[p_State.Step]
	self:_Fail(p_Bot, p_Bot._MeshTour, p_Crowded and 'crowded' or 'stuck', s_Target ~= nil and s_Target.Position or nil)
	self:Next(p_Bot, p_State)
end

if g_MeshTour == nil then
	---@type MeshTour
	g_MeshTour = MeshTour()
end

return g_MeshTour
