---@class Waypoint
---@field ID string
---@field Index integer
---@field Position Vec3
---@field PathIndex integer
---@field PointIndex integer
---@field InputVar integer
---@field SpeedMode integer
---@field ExtraMode integer
---@field OptValue integer
---@field Data table<string, table>
---@field Previous Waypoint|false|nil
---@field Next Waypoint|false|nil

---@class NodeCollection
---@overload fun():NodeCollection
NodeCollection = class 'NodeCollection'

---@type Utilities
local m_Utilities = require('__shared/Utilities.lua')
---@type Logger
local m_Logger = Logger('NodeCollection', Debug.Server.NODECOLLECTION)
---@type MinHeap
local m_Heap = require('__shared/Utils/MinHeap')

function NodeCollection:__init()
	self:InitVars()
end

function NodeCollection:InitVars()
	self._Waypoints = {}
	self._WaypointsByID = {}
	self._WaypointsByPathIndex = {}
	self._VehicleFields = {}
	self._VehicleBuilds = {}

	self._InfoNode = {}

	self._SelectedWaypoints = {}

	self._Objectives = {}

	self._MapName = ''

	-- Data for Save-Statemachine.
	self._SaveActive = false
	self._LoadActive = false
	self._SaveStateMachineCounter = 0
	self._LoadStateMachineCounter = 0
	self._SaveTracesQueryStrings = {}
	self._SaveTracesQueryStringsDone = 0
	self._SavedPathCount = 0
	self._SaveTraceBatchQueries = {}
	self._SaveTraceQueriesDone = 0
	self._LoadPathCount = 0
	self._LoadWaypointCount = 0
	self._LoadFirstWaypoint = nil
	self._LoadLastWaypoint = nil
	self._LoadLastPathindex = -1

	self._PrintDiagOnInvalidPointindex = false
end

-----------------------------
-- Management.

---@param p_Data table
---@param p_Authoritative? boolean
---@return Waypoint
function NodeCollection:Create(p_Data, p_Authoritative)
	p_Authoritative = p_Authoritative or false
	local s_NewIndex = #self._Waypoints + 1
	local s_InputVar = 3

	-- Setup defaults for a blank node.
	---@type Waypoint
	local s_Waypoint = {
		ID = string.format('p_%d', s_NewIndex), -- New generated ID for internal storage.
		Index = s_NewIndex,               -- New generated ID in numerical form.
		Position = Vec3(0, 0, 0),
		PathIndex = 0,                    -- Path #
		PointIndex = 1,                   -- Index inside parent path.
		InputVar = s_InputVar,            -- Raw input value.
		SpeedMode = s_InputVar & 0xF,     -- 0 = wait, 1 = prone, 2 = crouch, 3 = walk, 4 run.
		ExtraMode = (s_InputVar >> 4) & 0xF,
		OptValue = (s_InputVar >> 8) & 0xFF,
		Data = {},
		Previous = nil, -- Tree navigation.
		Next = nil,
	}

	if p_Data ~= nil then
		for l_Key, l_Value in pairs(p_Data) do
			if l_Value ~= nil then
				if not p_Authoritative and (l_Key == 'ID' or l_Key == 'Index' or l_Key == 'Previous' or l_Key == 'Next') then
					goto continue
				end

				s_Waypoint[l_Key] = l_Value
			end

			::continue::
		end
	end

	self:Register(s_Waypoint)
	return s_Waypoint
end

---@param p_Waypoint Waypoint
---@return Waypoint
function NodeCollection:Register(p_Waypoint)
	if self._WaypointsByPathIndex[p_Waypoint.PathIndex] == nil then
		self._WaypointsByPathIndex[p_Waypoint.PathIndex] = {}
	end

	--[[ Node associations are already set, don't change them.
	if p_Waypoint.Previous and p_Waypoint.Next and false then -- Disabled for now.
		-- Begin searching for related nodes from the tail and work backwards.
		for i = #self._WaypointsByPathIndex[p_Waypoint.PathIndex], 1, -1 do
			local s_CurrentWaypoint = self._WaypointsByPathIndex[p_Waypoint.PathIndex][i]

			if s_CurrentWaypoint ~= nil then
				-- Our new node should go ahead of the currentWaypoint.
				if s_CurrentWaypoint.PointIndex == p_Waypoint.PointIndex - 1 then
					-- Update connections.
					self:InsertAfter(s_CurrentWaypoint, p_Waypoint)
				-- Our new node should go behind the current waypoint.
				elseif s_CurrentWaypoint.PointIndex == p_Waypoint.PointIndex + 1 then
					-- Update connections.
					self:InsertBefore(s_CurrentWaypoint, p_Waypoint)
				end
			end
		end
	end
	--]]

	self._Waypoints[#self._Waypoints + 1] = p_Waypoint

	if #self._Waypoints ~= p_Waypoint.Index then
		self._PrintDiagOnInvalidPointindex = true
	end

	self._WaypointsByPathIndex[p_Waypoint.PathIndex][#self._WaypointsByPathIndex[p_Waypoint.PathIndex] + 1] = p_Waypoint

	if #self._WaypointsByPathIndex[p_Waypoint.PathIndex] ~= p_Waypoint.PointIndex then
		self._PrintDiagOnInvalidPointindex = true
	end

	self._WaypointsByID[p_Waypoint.ID] = p_Waypoint

	return p_Waypoint
end

---@param p_SelectionId integer
---@return Waypoint|false
---@return string
function NodeCollection:Add(p_SelectionId)
	local s_Selection = self:GetSelected(p_SelectionId)

	if #s_Selection == 1 then
		local s_LastWaypoint = s_Selection[#s_Selection]
		local s_NewWaypoint = self:Create({
			PathIndex = s_LastWaypoint.PathIndex,
			PointIndex = s_LastWaypoint.PointIndex + 1,
			Previous = s_LastWaypoint.ID
		})
		self:InsertAfter(s_LastWaypoint, s_NewWaypoint)
		return s_NewWaypoint, 'Success'
	elseif #s_Selection == 0 then
		local s_LastWaypoint = self._Waypoints[#self._Waypoints]
		local s_NewWaypoint = self:Create({
			PathIndex = s_LastWaypoint.PathIndex + 1,
			PointIndex = s_LastWaypoint.PointIndex + 1,
			Previous = s_LastWaypoint.ID
		})
		self:InsertAfter(s_LastWaypoint, s_NewWaypoint)
		return s_NewWaypoint, 'Success'
	end

	return false, 'Must select up to two waypoints'
end

---@param p_Waypoint? Waypoint
---@return boolean
---@return string
function NodeCollection:Remove(p_SelectionId, p_Waypoint)
	-- Batch operation on selections.
	if p_Waypoint == nil then
		local s_Selection = self:GetSelected(p_SelectionId)

		for l_Index = 1, #s_Selection do
			local l_SelectedWaypoint = s_Selection[l_Index]
			self:Remove(p_SelectionId, l_SelectedWaypoint)
		end
		self:RecalculateIndexes(false)

		return true, 'Success'
	end

	m_Logger:Write('Removing: ' .. tostring(p_Waypoint.ID))

	-- Update connections, no more middle-man.
	if p_Waypoint.Previous then
		p_Waypoint.Previous.Next = p_Waypoint.Next
	end

	if p_Waypoint.Next then
		p_Waypoint.Next.Previous = p_Waypoint.Previous
	end

	-- Remove counter-part links (remove this waypoint from all nodes that link to it)
	self:UnlinkCounterpart(p_Waypoint)
	p_Waypoint.Data = nil

	-- Cut ties with old friends.
	p_Waypoint.Next = false
	p_Waypoint.Previous = false

	-- Delete Facebook.
	self._Waypoints[p_Waypoint.Index] = p_Waypoint
	self._WaypointsByID[p_Waypoint.ID] = p_Waypoint
	self._WaypointsByPathIndex[p_Waypoint.PathIndex][p_Waypoint.PointIndex] = p_Waypoint
	-- Delete IDs for everyone.
	for l_PlayerGuid, _ in pairs(self._SelectedWaypoints) do
		self._SelectedWaypoints[l_PlayerGuid][p_Waypoint.ID] = nil
	end
	return true, 'Success'
	-- Go hit the gym.
end

---@param p_PathIndex integer
---@return boolean
---@return string
function NodeCollection:RemovePath(p_PathIndex)
	local s_PathWaypoints = self:Get(nil, p_PathIndex)

	if not s_PathWaypoints or #s_PathWaypoints == 0 then
		return false, 'Path does not exist'
	end

	local s_FirstWaypoint = s_PathWaypoints[1]
	local s_LastWaypoint = s_PathWaypoints[#s_PathWaypoints]

	-- Link Previous of FirstWaypoint to Next of LastWaypoint to skip the entire path
	if s_FirstWaypoint.Previous then
		s_FirstWaypoint.Previous.Next = s_LastWaypoint.Next
	end

	if s_LastWaypoint.Next then
		s_LastWaypoint.Next.Previous = s_FirstWaypoint.Previous
	end

	-- Remove all waypoint IDs from _WaypointsByID and remove counter-part links
	for _, s_Waypoint in pairs(s_PathWaypoints) do
		self:UnlinkCounterpart(s_Waypoint)
		s_Waypoint.Data = nil

		-- Cut ties with old friends.
		s_Waypoint.Next = false
		s_Waypoint.Previous = false

		-- Delete Facebook.
		self._Waypoints[s_Waypoint.Index] = s_Waypoint
		self._WaypointsByID[s_Waypoint.ID] = s_Waypoint
		self._WaypointsByPathIndex[s_Waypoint.PathIndex][s_Waypoint.PointIndex] = s_Waypoint
		-- Delete IDs for everyone.
		for l_PlayerGuid, _ in pairs(self._SelectedWaypoints) do
			self._SelectedWaypoints[l_PlayerGuid][s_Waypoint.ID] = nil
		end
	end

	-- Recalculate indexes
	self:RecalculateIndexes(false)

	return true, 'Success'
end

---@param p_ReferrenceWaypoint Waypoint
---@param p_Waypoint Waypoint
function NodeCollection:InsertAfter(p_ReferrenceWaypoint, p_Waypoint)
	if type(p_Waypoint.Next) == 'string' then
		p_Waypoint.Next = self._WaypointsByID[p_Waypoint.Next]
	end

	if type(p_Waypoint.Previous) == 'string' then
		p_Waypoint.Previous = self._WaypointsByID[p_Waypoint.Previous]
	end

	p_Waypoint.Next = p_ReferrenceWaypoint.Next
	p_Waypoint.Previous = p_ReferrenceWaypoint
	p_ReferrenceWaypoint.Next = p_Waypoint

	if p_Waypoint.Next then
		p_Waypoint.Next.Previous = p_Waypoint
	end

	-- Use connections to update indexes.
	self:RecalculateIndexes(p_ReferrenceWaypoint)
end

---@param p_ReferrenceWaypoint Waypoint
---@param p_Waypoint Waypoint
function NodeCollection:InsertBefore(p_ReferrenceWaypoint, p_Waypoint)
	if type(p_Waypoint.Next) == 'string' then
		p_Waypoint.Next = self._WaypointsByID[p_Waypoint.Next]
	end

	if type(p_Waypoint.Previous) == 'string' then
		p_Waypoint.Previous = self._WaypointsByID[p_Waypoint.Previous]
	end

	p_Waypoint.Previous = p_ReferrenceWaypoint.Previous
	p_Waypoint.Next = p_ReferrenceWaypoint
	p_ReferrenceWaypoint.Previous = p_Waypoint

	if p_Waypoint.Previous then
		p_Waypoint.Previous.Next = p_Waypoint
	end

	-- Use connections to update indexes.
	self:RecalculateIndexes(p_Waypoint.Previous or p_Waypoint)
end

---@param p_Waypoint Waypoint|boolean
function NodeCollection:RecalculateIndexes(p_Waypoint)
	m_Logger:Write('RecalculateIndexes Starting...')

	local s_Counter = 0

	if not p_Waypoint then
		for i = 1, #self._Waypoints do
			self._Waypoints[i] = self:_processWaypointRecalc(self._Waypoints[i])
			s_Counter = s_Counter + 1
		end
	else
		local s_Direction = 'Next'

		if not p_Waypoint.Next then
			s_Direction = 'Previous'
		end

		while p_Waypoint do
			---@cast p_Waypoint Waypoint
			self._Waypoints[p_Waypoint.Index] = self:_processWaypointRecalc(p_Waypoint)
			p_Waypoint = p_Waypoint[s_Direction]
			s_Counter = s_Counter + 1
		end
	end

	m_Logger:Write('RecalculateIndexes Finished! [' .. tostring(s_Counter) .. ']')
end

---@param p_Waypoint Waypoint
---@return Waypoint
function NodeCollection:_processWaypointRecalc(p_Waypoint)
	local s_LastPathIndex = 0
	local s_LastPointIndex = 0

	-- Convert neighbour references.
	if type(p_Waypoint.Next) == 'string' then
		p_Waypoint.Next = self._WaypointsByID[p_Waypoint.Next]

		if p_Waypoint.Next then
			p_Waypoint.Next.Previous = p_Waypoint
		end
	end

	if type(p_Waypoint.Previous) == 'string' then
		p_Waypoint.Previous = self._WaypointsByID[p_Waypoint.Previous]

		if p_Waypoint.Previous then
			p_Waypoint.Previous.Next = p_Waypoint
		end
	end

	if p_Waypoint.Previous then
		s_LastPathIndex = p_Waypoint.Previous.PathIndex
		s_LastPointIndex = p_Waypoint.Previous.PointIndex
	end

	-- Reset lastPointIndex on new path.
	if p_Waypoint.PathIndex ~= s_LastPathIndex then
		s_LastPathIndex = p_Waypoint.PathIndex
		s_LastPointIndex = 0
	end

	if p_Waypoint.PointIndex ~= s_LastPointIndex + 1 then
		s_LastPointIndex = s_LastPointIndex + 1
		p_Waypoint.PointIndex = s_LastPointIndex
	end

	return p_Waypoint
end

---@param p_Waypoint Waypoint|nil
function NodeCollection:ProcessMetadata(p_Waypoint)
	m_Logger:Write('ProcessMetadata Starting...')

	local s_Counter = 0

	if p_Waypoint == nil then
		for i = 1, #self._Waypoints do
			self._Waypoints[i] = self:_processWaypointMetadata(self._Waypoints[i])
			s_Counter = s_Counter + 1
		end
	else
		self._Waypoints[p_Waypoint.Index] = self:_processWaypointMetadata(p_Waypoint)
		s_Counter = s_Counter + 1
	end

	m_Logger:Write('ProcessMetadata Finished! [' .. tostring(s_Counter) .. ']')
end

---@param p_Waypoint Waypoint
---@return Waypoint
function NodeCollection:_processWaypointMetadata(p_Waypoint)
	-- Safety checks.
	if p_Waypoint.Data == nil then
		p_Waypoint.Data = {}
	end

	local s_WaypointData = p_Waypoint.Data

	if type(s_WaypointData) == 'string' then
		p_Waypoint.Data = json.decode(s_WaypointData)
	end
	-- -----

	-- Check if indirect connections, create if missing.
	-- p_Waypoint.Data.LinkMode = 1
	-- p_Waypoint.Data.Links = {
	-- <p_Waypoint_ID>,
	-- <p_Waypoint_ID>,
	-- ...
	-- }

	-- If the node has a link mode and no links, then try to find them.
	if p_Waypoint.Data.LinkMode ~= nil and
		(p_Waypoint.Data.Links == nil or (type(p_Waypoint.Data.Links) == 'table' and #p_Waypoint.Data.Links < 1)) then
		-- Indirect connections.
		if p_Waypoint.Data.LinkMode == 1 then
			local s_Range = p_Waypoint.Data.Range or 3 -- Meters, box-like area.
			local s_NearbyNodes = self:FindAll(p_Waypoint.Position, s_Range)

			p_Waypoint.Data.Links = {}

			for i = 1, s_NearbyNodes do
				p_Waypoint.Data.Links[#p_Waypoint.Data.Links + 1] = s_NearbyNodes[i].ID
			end
		end
	end

	-- If the Links' table has entries, but they need converting.
	if p_Waypoint.Data.Links ~= nil then
		for i = 1, #p_Waypoint.Data.Links do
			local s_LinkedData = p_Waypoint.Data.Links[i]

			if type(s_LinkedData) == 'table' then
				local s_LinkedWaypoint = self:Get(s_LinkedData[2], s_LinkedData[1])

				if s_LinkedWaypoint ~= nil then
					p_Waypoint.Data.Links[i] = s_LinkedWaypoint.ID
				end
			end
		end
	end

	return p_Waypoint
end

---@param p_Waypoint Waypoint
---@param p_Data any
function NodeCollection:Update(p_Waypoint, p_Data)
	m_Utilities:mergeKeys(p_Waypoint, p_Data)
end

function NodeCollection:SetInput(p_Speed, p_Extra, p_Option)
	p_Speed = tonumber(p_Speed) or 3
	p_Extra = tonumber(p_Extra) or 0
	p_Option = tonumber(p_Option) or 0
	local s_InputVar = (p_Speed & 0xF) + ((p_Extra & 0xF) << 4) + ((p_Option & 0xFF) << 8)

	local s_Selection = self:GetSelected()

	for i = 1, #s_Selection do
		self:Update(s_Selection[i], {
			InputVar = s_InputVar,
			SpeedMode = p_Speed,
			ExtraMode = p_Extra,
			OptValue = p_Option,
		})
	end

	return s_InputVar
end

function NodeCollection:UpdateInputVar(p_Waypoint)
	if p_Waypoint == nil then
		return
	end
	local s_Speed = tonumber(p_Waypoint.SpeedMode) or 3
	local s_Extra = tonumber(p_Waypoint.ExtraMode) or 0
	local s_Option = tonumber(p_Waypoint.OptValue) or 0

	local s_InputVar = (s_Speed & 0xF) + ((s_Extra & 0xF) << 4) + ((s_Option & 0xFF) << 8)

	self:Update(p_Waypoint, {
		InputVar = s_InputVar
	})
end

-- Created a linked connection between two or more arbitrary waypoints.
-- p_Waypoints | Waypoint or {Waypoint} | Can be a single waypoint or a table of waypoints, `nil` defaults to current selection.
-- p_LinkID | string | a waypoint ID, must not be `nil`.
-- p_OneWay | boolean | if true, the connection is only made on this node, prevents infinite recursion.
---@param p_SelectionId integer
---@param p_Waypoints? Waypoint|Waypoint[]|nil
---@param p_LinkID string|nil
---@param p_OneWay boolean|nil
---@return boolean
---@return string
function NodeCollection:Link(p_SelectionId, p_Waypoints, p_LinkID, p_OneWay)
	local s_Selection = p_Waypoints or g_NodeCollection:GetSelected(p_SelectionId)
	p_OneWay = p_OneWay or false

	if #s_Selection == 2 then
		-- Special case, nodes link to each other.
		self:Link(p_SelectionId, s_Selection[1], s_Selection[2].ID, true)
		self:Link(p_SelectionId, s_Selection[2], s_Selection[1].ID, true)
		return true, 'Success'
	elseif #s_Selection > 0 then
		for i = 1, #s_Selection do
			local s_Success, s_Msg = self:Link(p_SelectionId, s_Selection[i], p_LinkID, nil)

			if not s_Success then
				return s_Success, s_Msg
			end
		end

		return true, 'Success'
	end

	if p_LinkID == nil then
		return false, 'Must specify link id'
	end

	local s_Links = s_Selection.Data.Links or {}
	s_Links[#s_Links + 1] = p_LinkID
	self:Update(s_Selection.Data, {
		LinkMode = (s_Selection.Data.LinkMode or 0),
		Links = s_Links,
	})

	if not p_OneWay then
		self:Link(p_SelectionId, self:Get(p_LinkID), s_Selection.ID, true)
	end

	return true, 'Success'
end

-- Removes all counter-part links pointing to a waypoint when it's being removed.
-- This function accesses the target waypoints directly using link information and removes the reverse link.
---@param p_Waypoint Waypoint
function NodeCollection:UnlinkCounterpart(p_Waypoint)
	if p_Waypoint == nil or p_Waypoint.ID == nil then
		return
	end

	local s_RemovedWaypointID = p_Waypoint.ID

	-- If the removed waypoint has links, iterate through them directly and remove the counter-part
	if p_Waypoint.Data ~= nil and p_Waypoint.Data.Links ~= nil then
		for i = 1, #p_Waypoint.Data.Links do
			local s_LinkedWaypointID = p_Waypoint.Data.Links[i]
			local s_LinkedWaypoint = self:Get(s_LinkedWaypointID)

			if s_LinkedWaypoint ~= nil and s_LinkedWaypoint.Data ~= nil and s_LinkedWaypoint.Data.Links ~= nil then
				local s_NewLinks = {}

				for j = 1, #s_LinkedWaypoint.Data.Links do
					if s_LinkedWaypoint.Data.Links[j] ~= s_RemovedWaypointID then
						-- Keep links that don't point to the removed waypoint
						s_NewLinks[#s_NewLinks + 1] = s_LinkedWaypoint.Data.Links[j]
					end
				end

				-- Update the linked waypoint's links if they changed
				if #s_NewLinks ~= #s_LinkedWaypoint.Data.Links then
					if #s_NewLinks > 0 then
						self:Update(s_LinkedWaypoint, {
							Data = m_Utilities:mergeKeys(s_LinkedWaypoint.Data, {
								Links = s_NewLinks,
							})
						})
					else
						-- Clear linking info if no links remain
						local s_NewData = {}

						for l_Key, l_Value in pairs(s_LinkedWaypoint.Data) do
							if l_Key ~= 'Links' and l_Key ~= 'LinkMode' then
								s_NewData[l_Key] = l_Value
							end
						end

						self:Update(s_LinkedWaypoint, {
							Data = s_NewData,
						})
					end
				end
			end
		end
	end
end

-- Removes a linked connection between two or more arbitrary waypoints.
-- p_Waypoints | Waypoint or {Waypoint} | Can be a single waypoint or a table of waypoints, `nil` defaults to current selection.
-- p_LinkID | string | a waypoint ID to remove, can be `nil` to clear connections.
-- p_OneWay | boolean | if true, the connection is only made on this node, prevents infinite recursion.
---@param p_SelectionId integer
---@param p_Waypoints? Waypoint|Waypoint[]|nil
---@param p_LinkID string|nil
---@param p_OneWay boolean|nil
---@return boolean
---@return string
function NodeCollection:Unlink(p_SelectionId, p_Waypoints, p_LinkID, p_OneWay)
	local s_Selection = p_Waypoints or g_NodeCollection:GetSelected(p_SelectionId)
	p_OneWay = p_OneWay or false

	if #s_Selection == 2 then
		-- Special case, nodes unlink from each other.
		self:Unlink(p_SelectionId, s_Selection[1], s_Selection[2].ID, true)
		self:Unlink(p_SelectionId, s_Selection[2], s_Selection[1].ID, true)
		return true, 'Success'
	elseif (#s_Selection > 0) then
		for i = 1, #s_Selection do
			local s_Success, s_Msg = self:Unlink(p_SelectionId, s_Selection[i], p_LinkID, nil)

			if not s_Success then
				return s_Success, s_Msg
			end
		end

		return true, 'Success'
	end

	local s_NewLinks = {}

	-- Generate new links table, otherwise it gets emptied.
	if p_LinkID ~= nil and s_Selection.Data.Links ~= nil then
		for i = 1, #s_Selection.Data.Links do
			if s_Selection.Data.Links[i] ~= p_LinkID then
				-- Skip matching connections.
				s_NewLinks[#s_NewLinks + 1] = s_Selection.Data.Links[i]
			else
				-- Remove link from connected node, `p_OneWay` prevents infinite recursion.
				if not p_OneWay then
					self:Unlink(p_SelectionId, self:Get(p_LinkID), s_Selection.ID, true)
				end
			end
		end
	elseif p_LinkID == nil then
		-- Clear all links.
		m_Logger:Write("clearing all links from waypoint: " .. tostring(s_Selection.ID))

		-- Remove all links from connected nodes, `p_OneWay` prevents infinite recursion.
		if not p_OneWay and s_Selection.Data.Links ~= nil then
			for i = 1, #s_Selection.Data.Links do
				local s_LinkedWaypointID = s_Selection.Data.Links[i]
				self:Unlink(p_SelectionId, self:Get(s_LinkedWaypointID), s_Selection.ID, true)
			end
		end
	end

	-- Update waypoint's Data table, remove linking info if necessary.
	m_Logger:Write('newLinks -> ' .. m_Utilities:dump(s_NewLinks, true))

	if #s_NewLinks > 0 then
		self:Update(s_Selection.Data, {
			LinkMode = (s_Selection.Data.LinkMode or 0),
			Links = s_NewLinks,
		})
	else
		local s_NewData = {}

		if s_Selection.Data ~= nil then
			for l_Key, l_Value in pairs(s_Selection.Data) do
				if l_Key ~= 'Links' and l_Key ~= 'LinkMode' then
					s_NewData[l_Key] = l_Value
				end
			end
		end

		self:Update(s_Selection, {
			Data = s_NewData,
		})
	end

	return true, 'Success'
end

-- USAGE
-- g_NodeCollection:Get() -- all waypoints as unsorted table.
-- g_NodeCollection:Get(nil, <int|PathIndex>) -- all waypoints in PathIndex as unsorted table.
--
-- g_NodeCollection:Get(<string|WaypointID>) -- waypoint from ID - Speed: O(1).
-- g_NodeCollection:Get(<table|Waypoint>) -- waypoint from another waypoint reference - Speed: O(1).
-- g_NodeCollection:Get(<int|Index>) -- waypoint from waypoint Index - Speed: O(n).
-- g_NodeCollection:Get(<int|PointIndex>, <int|PathIndex>) -- waypoint from PointIndex and PathIndex - Speed: O(1).
-- g_NodeCollection:Get(<string|WaypointID>, <int|PathIndex>) -- waypoint from PointIndex and PathIndex - Speed: O(n).
-- g_NodeCollection:Get(<table|Waypoint>, <int|PathIndex>) -- waypoint from PointIndex and PathIndex - Speed: O(n).

---@param p_Waypoint? integer|string|Waypoint
---@param p_PathIndex? integer
---@return Waypoint|nil|Waypoint[]
function NodeCollection:Get(p_Waypoint, p_PathIndex)
	if p_Waypoint ~= nil then
		if p_PathIndex ~= nil then
			if self._WaypointsByPathIndex[p_PathIndex] == nil then
				self._WaypointsByPathIndex[p_PathIndex] = {}
			end

			if type(p_Waypoint) == 'number' then
				return self._WaypointsByPathIndex[p_PathIndex][p_Waypoint]
			elseif type(p_Waypoint) == 'string' then
				for i = 1, #self._WaypointsByPathIndex[p_PathIndex] do
					local s_TargetWaypoint = self._WaypointsByPathIndex[p_PathIndex][i]

					if s_TargetWaypoint.PathIndex == p_PathIndex and s_TargetWaypoint.ID == p_Waypoint then
						return s_TargetWaypoint
					end
				end
			elseif type(p_Waypoint) == 'table' then
				for i = 1, #self._WaypointsByPathIndex[p_PathIndex] do
					local s_TargetWaypoint = self._WaypointsByPathIndex[p_PathIndex][i]

					if s_TargetWaypoint.PathIndex == p_PathIndex and s_TargetWaypoint.ID == p_Waypoint.ID then
						return s_TargetWaypoint
					end
				end
			end
		else
			if type(p_Waypoint) == 'string' then
				return self._WaypointsByID[p_Waypoint]
			elseif type(p_Waypoint) == 'table' then
				return self._WaypointsByID[p_Waypoint.ID]
			else
				for i = 1, #self._Waypoints do
					if self._Waypoints[i].Index == p_Waypoint then
						return self._Waypoints[i]
					end
				end
			end
		end

		return nil
	elseif p_PathIndex ~= nil then
		if self._WaypointsByPathIndex[p_PathIndex] == nil then
			self._WaypointsByPathIndex[p_PathIndex] = {}
		end

		return self._WaypointsByPathIndex[p_PathIndex]
	end

	return self._Waypoints
end

---@param p_PathIndex? integer
---@return Waypoint|boolean
function NodeCollection:GetFirst(p_PathIndex)
	local s_FirstWaypoint = self._Waypoints[1]

	if p_PathIndex ~= nil then
		if self._WaypointsByPathIndex[p_PathIndex] == nil then
			return false
		end

		s_FirstWaypoint = self._WaypointsByPathIndex[p_PathIndex][1]
	end

	if s_FirstWaypoint == nil then
		return false
	end

	while s_FirstWaypoint.Previous and
		((p_PathIndex ~= nil and s_FirstWaypoint.Previous.PathIndex == s_FirstWaypoint.PathIndex) or p_PathIndex == nil) do
		s_FirstWaypoint = s_FirstWaypoint.Previous
	end

	return s_FirstWaypoint
end

-- A path marked as a loop is one only with its ends this close: else the bot at the last waypoint walks straight back
-- to the first one, and round again (XP5_003 path 15: 70 m apart).
local LOOP_CLOSE = 30.0

---Whether the path continues at its first waypoint after its last (marked as a loop, OptValue of the first waypoint not
---0xFF, and the ends within LOOP_CLOSE). Else the bot turns around at its ends.
---@param p_PathIndex integer
---@return boolean
function NodeCollection:Loops(p_PathIndex)
	local s_Waypoints = self._WaypointsByPathIndex[p_PathIndex]
	if s_Waypoints == nil or #s_Waypoints < 3 or s_Waypoints[1].OptValue == 0xFF then
		return false
	end
	return s_Waypoints[1].Position:Distance(s_Waypoints[#s_Waypoints].Position) <= LOOP_CLOSE
end

---Whether the path is a road for land vehicles (soldiers walk on it as well).
---@param p_PathIndex integer
---@return boolean
function NodeCollection:IsLandRoad(p_PathIndex)
	local s_Waypoints = self._WaypointsByPathIndex[p_PathIndex]
	local s_Data = s_Waypoints ~= nil and s_Waypoints[1] ~= nil and s_Waypoints[1].Data or nil
	local s_Kinds = s_Data ~= nil and s_Data.Vehicles or nil
	for l_Index = 1, s_Kinds ~= nil and #s_Kinds or 0 do
		if s_Kinds[l_Index]:lower() == 'land' then
			return true
		end
	end
	return false
end

---@param p_PathIndex? integer
---@return Waypoint|boolean
function NodeCollection:GetLast(p_PathIndex)
	local s_LastWaypoint = self._Waypoints[#self._Waypoints]

	if p_PathIndex ~= nil then
		if self._WaypointsByPathIndex[p_PathIndex] == nil then
			return false
		end

		s_LastWaypoint = self._WaypointsByPathIndex[p_PathIndex][#self._WaypointsByPathIndex[p_PathIndex]]
	end

	if s_LastWaypoint == nil then
		return false
	end

	while s_LastWaypoint.Next and
		((p_PathIndex ~= nil and s_LastWaypoint.Next.PathIndex == s_LastWaypoint.PathIndex) or p_PathIndex == nil) do
		s_LastWaypoint = s_LastWaypoint.Next
	end

	return s_LastWaypoint
end

function NodeCollection:GetPaths()
	return self._WaypointsByPathIndex
end

---Name of the loaded waypoints: table <name>_table in mod.db, mapfiles/<name>.map.
---@return string
function NodeCollection:GetMapName()
	return self._MapName
end

function NodeCollection:GetNrOfPaths()
	return self._LoadPathCount
end

function NodeCollection:Clear()
	m_Logger:Write('NodeCollection:Clear')

	for i = 1, #self._Waypoints do
		self._Waypoints[i].Next = nil
		self._Waypoints[i].Previous = nil
	end

	self._Waypoints = {}
	self._WaypointsByID = {}

	-- Special handling for exit while saving or loading. Neither keeps SQL open
	-- between frames. A half-written staging table of an aborted save is dropped
	-- by the next save; the saved traces stay untouched.
	if self._LoadActive and self._LoadStateMachineCounter ~= 0 then
		self._LoadActive = false
		self._LoadStateMachineCounter = 0
	end

	if self._SaveActive and self._SaveStateMachineCounter ~= 0 then
		self._SaveActive = false
		self._SaveStateMachineCounter = 0
	end

	for l_PathIndex, _ in pairs(self._WaypointsByPathIndex) do
		self._WaypointsByPathIndex[l_PathIndex] = {}
	end

	self._WaypointsByPathIndex = {}
	self._VehicleFields = {}
	self._VehicleBuilds = {}
	self._SelectedWaypoints = {}

	self._InfoNode = {}

	self._PrintDiagOnInvalidPointindex = false
	self._LoadPathCount = 0
end

-----------------------------
-- Selection.

---@param p_SelectionId integer
---@param p_WaypointId integer|string|Waypoint
---@param p_PathIndex integer|nil
function NodeCollection:Select(p_SelectionId, p_WaypointId, p_PathIndex)
	if not p_SelectionId then
		p_SelectionId = 1
	end
	if self._SelectedWaypoints[p_SelectionId] == nil then
		self._SelectedWaypoints[p_SelectionId] = {}
	end

	if p_WaypointId == nil then return end

	local s_Waypoint = self:Get(p_WaypointId, p_PathIndex)

	if s_Waypoint == nil then
		return
	end

	self._SelectedWaypoints[p_SelectionId][s_Waypoint.ID] = s_Waypoint
end

---@param p_SelectionId integer
---@param p_WaypointId integer|string
---@param p_PathIndex integer|nil
function NodeCollection:Deselect(p_SelectionId, p_WaypointId, p_PathIndex)
	if not p_SelectionId then
		p_SelectionId = 1
	end
	if self._SelectedWaypoints[p_SelectionId] == nil then
		self._SelectedWaypoints[p_SelectionId] = {}
	end

	if p_WaypointId == nil then
		self:ClearSelection(p_SelectionId)
	else
		local s_Waypoint = self:Get(p_WaypointId, p_PathIndex)

		if s_Waypoint == nil then return end

		self._SelectedWaypoints[p_SelectionId][s_Waypoint.ID] = nil
	end
end

---@param p_Waypoint? Waypoint
---@param p_PathIndex? integer
function NodeCollection:IsSelected(p_SelectionId, p_Waypoint, p_PathIndex)
	if not p_SelectionId then
		p_SelectionId = 1
	end
	if self._SelectedWaypoints[p_SelectionId] == nil then
		self._SelectedWaypoints[p_SelectionId] = {}
	end

	if p_Waypoint == nil then
		return false
	end

	p_Waypoint = self:Get(p_Waypoint, p_PathIndex)

	if p_Waypoint == nil then
		return false
	end

	return self._SelectedWaypoints[p_SelectionId][p_Waypoint.ID] ~= nil
end

---@param p_PathIndex? integer
---@return Waypoint[]
function NodeCollection:GetSelected(p_SelectionId, p_PathIndex)
	if not p_SelectionId then
		p_SelectionId = 1
	end
	if self._SelectedWaypoints[p_SelectionId] == nil then
		self._SelectedWaypoints[p_SelectionId] = {}
	end

	local s_Selection = {}

	-- Copy selection into index-based array and sort results.
	for _, l_Waypoint in pairs(self._SelectedWaypoints[p_SelectionId]) do
		if self:IsSelected(p_SelectionId, l_Waypoint) and (p_PathIndex == nil or l_Waypoint.PathIndex == p_PathIndex) then
			s_Selection[#s_Selection + 1] = l_Waypoint
		end
	end

	if p_PathIndex == nil then
		self:_sort(s_Selection, 'Index')
	else
		self:_sort(s_Selection, 'PointIndex')
	end

	return s_Selection
end

function NodeCollection:ClearSelection(p_SelectionId)
	if not p_SelectionId then
		p_SelectionId = 1
	end

	self._SelectedWaypoints[p_SelectionId] = {}
end

function NodeCollection:_sort(p_Collection, p_KeyName, p_Descending)
	p_KeyName = p_KeyName or 'Index'

	table.sort(p_Collection, function(a, b)
		if a == nil then
			return false
		end

		if b == nil then
			return true
		end

		if p_Descending then
			return a[p_KeyName] > b[p_KeyName]
		else
			return a[p_KeyName] < b[p_KeyName]
		end
	end)
	return p_Collection
end

function NodeCollection:MergeSelection(p_SelectionId)
	-- To-do
	-- Combine selected nodes;
	-- Nodes must be sequential or the start/end of two paths.
	local s_Selection = self:GetSelected(p_SelectionId)

	if #s_Selection < 2 then
		return false, 'Must select two or more waypoints'
	end

	-- Check is same path and sequential.
	local s_CurrentWaypoint = s_Selection[1]

	for i = 2, #s_Selection do
		if s_CurrentWaypoint.PathIndex ~= s_Selection[i].PathIndex then
			return false, 'Waypoints must be on same path'
		end

		if s_CurrentWaypoint.Next and s_CurrentWaypoint.Next.PointIndex ~= s_Selection[i].PointIndex then
			return false, 'Waypoints must be sequential'
		end

		s_CurrentWaypoint = s_Selection[i]
	end

	-- All clear, points are on same path, and in order with no gaps.
	local s_FirstPoint = s_Selection[1]
	local s_LastPoint = s_Selection[#s_Selection]
	local s_MiddlePosition = (s_FirstPoint.Position + s_LastPoint.Position) / 2

	-- Move the first node to the centre.
	s_FirstPoint.Position = s_MiddlePosition

	-- Remove all selected nodes except the first one.
	for i = 2, #s_Selection do
		self:Remove(p_SelectionId, s_Selection[i])
	end
	self:RecalculateIndexes(false)

	return true, 'Success'
end

---comment
---@param p_Player Player
---@return boolean
---@return string
function NodeCollection:TeleportToEdge(p_Player)
	if p_Player == nil or p_Player.soldier == nil then
		return false, 'nil params'
	end

	local s_Transform = p_Player.soldier.worldTransform:Clone()
	local s_Selection = self:GetSelected(p_Player.onlineId)

	if #s_Selection == 0 then
		return false, 'No waypoints selected'
	elseif #s_Selection > 1 then
		return false, 'Must select only one waypoint'
	end

	local s_CurrentWaypoint = s_Selection[1]
	local s_First = self:GetFirst(s_CurrentWaypoint.PathIndex)
	local s_Last = self:GetLast(s_CurrentWaypoint.PathIndex)
	local s_FirstDistance = 0
	local s_LastDistance = 0

	if s_First then
		s_FirstDistance = s_Transform.trans:Distance(s_First.Position)
	end

	if s_Last then
		s_LastDistance = s_Transform.trans:Distance(s_Last.Position)
	end

	if not s_First or not s_Last then
		return false, 'Invalid selection'
	end

	if s_FirstDistance > s_LastDistance then
		s_Transform.trans = s_First.Position
	else
		s_Transform.trans = s_Last.Position
	end

	p_Player.soldier:SetTransform(s_Transform)
	return true, 'Success'
end

---@param p_SelectionId integer
---@return boolean
---@return string
function NodeCollection:SplitSelection(p_SelectionId)
	local s_Selection = self:GetSelected(p_SelectionId)

	if #s_Selection < 2 then
		return false, 'Must select two or more waypoints'
	end

	-- Check if it's the same path and sequential.
	local s_CurrentWaypoint = s_Selection[1]
	for i = 2, #s_Selection do
		if s_CurrentWaypoint.PathIndex ~= s_Selection[i].PathIndex then
			return false, 'Waypoints must be on same path'
		end

		if s_CurrentWaypoint.Next and s_CurrentWaypoint.Next.PointIndex ~= s_Selection[i].PointIndex then
			return false, 'Waypoints must be sequential'
		end

		s_CurrentWaypoint = s_Selection[i]
	end

	for i = 1, #s_Selection - 1 do
		local s_NewWaypoint = self:Create({
			Position = ((s_Selection[i].Position + s_Selection[i + 1].Position) / 2),
			PathIndex = s_Selection[i].PathIndex,
		})

		self:Select(p_SelectionId, s_NewWaypoint)
		self:InsertAfter(s_Selection[i], s_NewWaypoint)
	end

	return true, 'Success'
end

-----------------------------
-- Paths.

function NodeCollection:IsMapAvailable(p_LevelName, p_GameMode)
	local s_TableName
	if p_GameMode ~= nil and p_LevelName ~= nil then
		s_TableName = p_LevelName .. '_' .. p_GameMode
		s_TableName = s_TableName:gsub(' ', '_')
	end

	if s_TableName == '' or s_TableName == nil then
		m_Logger:Error('Mapname not set. Abort Load')
		return false
	end
	s_TableName = s_TableName .. "_table"

	if not SQL:Open() then
		m_Logger:Error('Failed to open SQL. ' .. SQL:Error())
		return false
	end

	local s_Results = SQL:Query("select name from sqlite_master where type='table' and name='" .. s_TableName .. "'")
	if not s_Results or #s_Results == 0 then
		m_Logger:Write('Map not available')
		SQL:Close()
		return false
	else
		SQL:Close()
		return true
	end
end

-----------------------------
-- Save/Load.

function NodeCollection:UpdateSaving()
	if self._SaveActive then
		self:ProcessAllDataToSave()
		return true
	end
	return false
end

function NodeCollection:StartLoad(p_Level, p_Gamemode)
	self._LevelNameToLoad = p_Level
	self._GameModeToLoad = p_Gamemode
	self._LoadStateMachineCounter = 0
	self._LoadActive = true
end

function NodeCollection:Reload()
	if not self._LoadActive then
		self._LoadStateMachineCounter = 0
		self._LoadActive = true
	end
end

function NodeCollection:UpdateLoading()
	if self._LoadActive then
		self:ProcessAllDataToLoad()
		return true
	end
	return false
end

function NodeCollection:ProcessAllDataToLoad()
	-- preparation steps
	if self._LoadStateMachineCounter == 0 then
		if self._GameModeToLoad ~= nil and self._LevelNameToLoad ~= nil then
			self._MapName = self._LevelNameToLoad .. '_' .. self._GameModeToLoad
			self._MapName = self._MapName:gsub(' ', '_')
		end

		if self._MapName == '' or self._MapName == nil then
			m_Logger:Error('Mapname not set. Abort Load')
			self._LoadActive = false
			return
		end

		m_Logger:Write('Load: ' .. self._MapName)

		if not SQL:Open() then
			m_Logger:Error('Failed to open SQL. ' .. SQL:Error())
			self._LoadActive = false
			return
		end

		local s_Results = SQL:Query("select name from sqlite_master where type='table' and name='" .. self._MapName .. "_table'")
		if not s_Results or #s_Results == 0 then
			m_Logger:Write('Map not available')
			SQL:Close()
			self._LoadActive = false
			return
		end

		SQL:Close()

		-- prepare vars
		self:Clear()
		self._LoadPathCount = 0
		self._LoadWaypointCount = 0
		self._LoadFirstWaypoint = nil
		self._LoadLastWaypoint = nil
		self._LoadLastPathindex = -1

		self._LoadStateMachineCounter = 10

		-- start to actually load
	elseif self._LoadStateMachineCounter == 10 then
		-- Fetch the next chunk of rows. SQL is opened and closed within each step, so
		-- other code using the global SQL handle between frames can't break the load.
		if not SQL:Open() then
			m_Logger:Error('Failed to open SQL. ' .. SQL:Error())
			self._LoadActive = false
			return
		end

		local s_MaxEntries = Registry.COMMON.MAX_NUMBER_OF_NODES_PER_CYCLE
		local s_Offset = self._LoadWaypointCount
		local s_Results = SQL:Query('SELECT * FROM ' .. self._MapName .. '_table ORDER BY pathIndex, pointIndex ASC LIMIT ' .. tostring(s_MaxEntries) .. ' OFFSET ' .. tostring(s_Offset))
		local s_Error = SQL:Error()
		SQL:Close()

		if not s_Results then
			m_Logger:Error('Failed to retrieve waypoints for map [' .. self._MapName .. ']: ' .. s_Error)
			self._LoadActive = false
			return
		end

		for l_Index = 1, #s_Results do
			local l_Row = s_Results[l_Index]
			if l_Row['pathIndex'] ~= self._LoadLastPathindex and l_Row['pathIndex'] > 0 then
				self._LoadPathCount = self._LoadPathCount + 1
				self._LoadLastPathindex = l_Row['pathIndex']
			end

			-- use node 0.0 as gerenal node, use nodes 0.1ff as spawn-points
			if l_Row['pathIndex'] == 0 then
				local s_PointIndex = l_Row['pointIndex']
				if s_PointIndex == 0 then
					self._InfoNode = json.decode(l_Row['data'] or '{}')
				end
			else
				local s_Waypoint = {
					Position = Vec3(l_Row['transX'], l_Row['transY'], l_Row['transZ']),
					PathIndex = l_Row['pathIndex'],
					PointIndex = l_Row['pointIndex'],
					InputVar = l_Row['inputVar'],
					SpeedMode = l_Row['inputVar'] & 0xF,
					ExtraMode = (l_Row['inputVar'] >> 4) & 0xF,
					OptValue = (l_Row['inputVar'] >> 8) & 0xFF,
					Data = json.decode(l_Row['data'] or '{}'),
				}

				if self._LoadFirstWaypoint == nil then
					self._LoadFirstWaypoint = s_Waypoint
				end

				if self._LoadLastWaypoint ~= nil then
					s_Waypoint.Previous = self._LoadLastWaypoint.ID
					self._LoadLastWaypoint.Next = s_Waypoint.ID
				end

				s_Waypoint = self:Create(s_Waypoint, true)
				self._LoadLastWaypoint = s_Waypoint
			end
			self._LoadWaypointCount = self._LoadWaypointCount + 1
		end

		if #s_Results < s_MaxEntries then
			self._LoadStateMachineCounter = 20
		end
	elseif self._LoadStateMachineCounter == 20 then
		self:RecalculateIndexes(self._LoadLastWaypoint)
		self._LoadStateMachineCounter = 30
	elseif self._LoadStateMachineCounter == 30 then
		self:ProcessMetadata()
		self._LoadStateMachineCounter = 40
	elseif self._LoadStateMachineCounter == 40 then
		m_Logger:Write('Load -> Paths: ' .. tostring(self._LoadPathCount) .. ' | Waypoints: ' .. tostring(self._LoadWaypointCount))

		ChatManager:Yell(Language:I18N('Loaded %d paths with %d waypoints for map %s', self._LoadPathCount, self._LoadWaypointCount,
			self._MapName), 5.5)
		self._LoadStateMachineCounter = 50
	elseif self._LoadStateMachineCounter == 50 then
		-- all done
		self._LoadActive = false
		if self._PrintDiagOnInvalidPointindex then
			m_Logger:Warning('Invalid pointindexes during load detected.')
		end
		Events:Dispatch('NodeCollection:FinishedLoading')
	end
end

function NodeCollection:ProcessAllDataToSave()
	if self._SaveStateMachineCounter == 0 then
		self._SaveTracesQueryStrings = {}
		self._SaveTracesQueryStringsDone = 0

		ChatManager:Yell(Language:I18N('Save in progress...'), 1)

		self._SavedPathCount = 0
		self._SaveTraceBatchQueries = {}

		m_Logger:Write('NodeCollection:Save -> Processing: ' .. (#self._Waypoints))
	elseif self._SaveStateMachineCounter == 1 then
		local s_LastPathIndex = -1
		local s_Orphans = {}
		local s_Disconnects = {}

		-- save info-node first,
		-- then save spawn-points,
		local s_InfoJsonSaveData = ''

		if self._InfoNode == nil then
			self._InfoNode = {}
		end
		if self._InfoNode.Authors == nil then
			self._InfoNode.Authors = { self._SavePlayerName }
		else
			if not table.has(self._InfoNode.Authors, self._SavePlayerName) then
				table.insert(self._InfoNode.Authors, self._SavePlayerName)
			end
		end
		self._InfoNode.CompIndex = Registry.VERSION.COMP_MAP_TRACES
		self._InfoNode.Date = os.date('%Y-%m-%d %H:%M:%S')
		local s_InfoJsonData, s_InfoEncodeError = json.encode(self._InfoNode)
		if s_InfoJsonData == nil then
			m_Logger:Warning('Infonode data could not encode: ' .. tostring(s_InfoEncodeError))
		end
		if s_InfoJsonData ~= '{}' then
			s_InfoJsonSaveData = SQL:Escape(table.concat(s_InfoJsonData:split('"'), '""'))
		end

		-- info-node
		table.insert(self._SaveTraceBatchQueries, '(' .. table.concat({
			0, -- path
			0, -- point
			0, --x
			0, --y
			0, --z
			0, -- var
			'"' .. s_InfoJsonSaveData .. '"'
		}, ',') .. ')')

		for l_Index = 1, #self._Waypoints do
			local l_Waypoint = self._Waypoints[l_Index]
			-- Keep track of disconnected nodes, only two should exist.
			-- The first node and the last node.
			if l_Waypoint.Previous == false and l_Waypoint.Next ~= false then
				s_Disconnects[#s_Disconnects + 1] = l_Waypoint
			elseif l_Waypoint.Previous ~= false and l_Waypoint.Next == false then
				s_Disconnects[#s_Disconnects + 1] = l_Waypoint
			end

			-- Skip orphaned nodes.
			if l_Waypoint.Previous == false and l_Waypoint.Next == false then
				s_Orphans[#s_Orphans + 1] = l_Waypoint
			else
				local s_WaypointData = {}

				if l_Waypoint.Data then
					-- Shallow clone.
					for l_Key, l_Value in pairs(l_Waypoint.Data) do
						s_WaypointData[l_Key] = l_Value
					end

					-- Convert linked node IDs to {pathIndex, pointindex}.
					if l_Waypoint.Data.Links ~= nil and #l_Waypoint.Data.Links > 0 then
						local s_ConvertedLinks = {}

						for i = 1, #l_Waypoint.Data.Links do
							local s_LinkedWaypoint = self:Get(l_Waypoint.Data.Links[i])

							if s_LinkedWaypoint ~= nil then
								s_ConvertedLinks[#s_ConvertedLinks + 1] = { s_LinkedWaypoint.PathIndex, s_LinkedWaypoint.PointIndex }
							end
						end

						s_WaypointData.Links = s_ConvertedLinks
					end
				end

				local s_JsonSaveData = ''

				if s_WaypointData ~= nil and type(s_WaypointData) == 'table' then
					local s_JsonData, s_EncodeError = json.encode(s_WaypointData)

					if s_JsonData == nil then
						m_Logger:Warning('Waypoint [' .. l_Waypoint.ID .. '] data could not encode: ' .. tostring(s_EncodeError))
						m_Logger:Warning('waypoint -> ' .. m_Utilities:dump(l_Waypoint, true, 1))
						m_Logger:Warning('waypointData -> ' .. m_Utilities:dump(s_WaypointData, true))
					end

					if s_JsonData ~= '{}' then
						s_JsonSaveData = SQL:Escape(table.concat(s_JsonData:split('"'), '""'))
					end
				end

				if l_Waypoint.PathIndex ~= s_LastPathIndex then
					self._SavedPathCount = self._SavedPathCount + 1
					s_LastPathIndex = l_Waypoint.PathIndex
				end

				table.insert(self._SaveTraceBatchQueries, '(' .. table.concat({
					l_Waypoint.PathIndex,
					l_Waypoint.PointIndex,
					l_Waypoint.Position.x,
					l_Waypoint.Position.y,
					l_Waypoint.Position.z,
					l_Waypoint.InputVar,
					'"' .. s_JsonSaveData .. '"'
				}, ',') .. ')')
			end
		end
		m_Logger:Write('Save -> Waypoints to write: ' .. (#self._SaveTraceBatchQueries))
		m_Logger:Write('Save -> Orphans: ' .. (#s_Orphans) .. ' (Removed)')
		m_Logger:Write('Save -> Disconnected: ' .. (#s_Disconnects) .. ' (Expected: 2)')

		if #s_Disconnects > 2 then
			m_Logger:Warning('WARNING! More than two disconnected nodes were found!')
			m_Logger:Warning(m_Utilities:dump(s_Disconnects, true, 2))
		end

		self._SaveTraceQueriesDone = 0
		self._InsertQuery = 'INSERT INTO ' ..
			self._MapName .. '_table_new (pathIndex, pointIndex, transX, transY, transZ, inputVar, data) VALUES '
		self._ValuesTable = nil
		self._ValuesAdded = 0
	elseif self._SaveStateMachineCounter == 2 then
		local s_QueriesTotal = #self._SaveTraceBatchQueries
		if s_QueriesTotal > self._SaveTraceQueriesDone then
					local s_QueryCount = 0

			if self._ValuesTable == nil then
				self._ValuesTable = {}
				self._ValuesTable[#self._ValuesTable + 1] = self._SaveTraceBatchQueries[self._SaveTraceQueriesDone + 1]
				self._ValuesAdded = self._ValuesAdded + 1

				self._SaveTraceQueriesDone = self._SaveTraceQueriesDone + 1
			end

			while self._SaveTraceQueriesDone < s_QueriesTotal and
				self._ValuesAdded < 10000
			do
				local s_NewString = self._SaveTraceBatchQueries[self._SaveTraceQueriesDone + 1]

				self._ValuesTable[#self._ValuesTable + 1] = ','
				self._ValuesTable[#self._ValuesTable + 1] = s_NewString
				self._ValuesAdded = self._ValuesAdded + 1

				self._SaveTraceQueriesDone = self._SaveTraceQueriesDone + 1
				s_QueryCount = s_QueryCount + 1
				if s_QueryCount >= 100 then -- Only do 100 queries per cycle.
					return
				end
			end

			local s_Values = table.concat(self._ValuesTable)
			self._SaveTracesQueryStrings[#self._SaveTracesQueryStrings + 1] = self._InsertQuery .. s_Values

			self._ValuesTable = nil
			self._ValuesAdded = 0

			return -- Do this again.
		end
	elseif self._SaveStateMachineCounter == 3 then
		-- Write into a staging table first. The saved traces are only replaced in the
		-- final step, inside a transaction, once every batch has been written.
		-- SQL is opened and closed within each step, so other code using the global
		-- SQL handle between frames (e.g. Database:Query) can't break the save.
		if self._MapName == '' or self._MapName == nil then
			m_Logger:Error('Mapname not set. Abort Save')
			self._SaveActive = false
			return
		end

		if not SQL:Open() then
			m_Logger:Error('Could not open database')
			self._SaveActive = false
			return
		end

		if not SQL:Query('DROP TABLE IF EXISTS ' .. self._MapName .. '_table_new') then
			m_Logger:Error('Failed to reset staging table for map [' .. self._MapName .. ']: ' .. SQL:Error())
			self._SaveActive = false
			SQL:Close()
			return
		end

		local s_Query = [[
			CREATE TABLE ]] .. self._MapName .. [[_table_new (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			pathIndex INTEGER,
			pointIndex INTEGER,
			transX FLOAT,
			transY FLOAT,
			transZ FLOAT,
			inputVar INTEGER,
			data TEXT
			)
		]]

		if not SQL:Query(s_Query) then
			m_Logger:Error('Failed to create staging table for map [' .. self._MapName .. ']: ' .. SQL:Error())
			self._SaveActive = false
			SQL:Close()
			return
		end

		SQL:Close()
	elseif self._SaveStateMachineCounter == 4 then
		local s_QueryIndex = 1 + self._SaveTracesQueryStringsDone

		if self._SaveTracesQueryStrings[s_QueryIndex] then
			if not SQL:Open() then
				m_Logger:Error('Could not open database')
				self._SaveActive = false
				return
			end

			if not SQL:Query(self._SaveTracesQueryStrings[s_QueryIndex]) then
				m_Logger:Error('Save -> Batch query failed [' .. self._SaveTraceQueriesDone .. ']: ' .. SQL:Error())
				ChatManager:Yell(Language:I18N('Failed to execute query: %s', SQL:Error()), 5.5)
				SQL:Query('DROP TABLE IF EXISTS ' .. self._MapName .. '_table_new')
				self._SaveActive = false
				SQL:Close()
				return
			end

			SQL:Close()
			self._SaveTracesQueryStringsDone = s_QueryIndex
			return -- Do this again.
		end
	elseif self._SaveStateMachineCounter == 5 then
		if not SQL:Open() then
			m_Logger:Error('Could not open database')
			self._SaveActive = false
			return
		end

		local s_QueriesTotal = #self._SaveTraceBatchQueries

		-- Double-check the staging table before it replaces the saved traces.
		local s_Results = SQL:Query('SELECT COUNT(*) AS count FROM ' .. self._MapName .. '_table_new')
		local s_RowCount = s_Results and s_Results[1] and tonumber(s_Results[1].count)

		if s_RowCount ~= s_QueriesTotal then
			local s_Error = s_Results and ('expected ' .. s_QueriesTotal .. ' rows, found ' .. tostring(s_RowCount)) or SQL:Error()
			m_Logger:Error('NodeCollection:Save -> Failed to double-check table entries for map [' ..
				self._MapName .. ']: ' .. s_Error)
			ChatManager:Yell(Language:I18N('Failed to execute query: %s', s_Error), 5.5)
			SQL:Query('DROP TABLE IF EXISTS ' .. self._MapName .. '_table_new')
			self._SaveActive = false
			SQL:Close()
			return
		end

		-- Swap the staging table in atomically.
		local s_Swapped = SQL:Query('BEGIN TRANSACTION')
			and SQL:Query('DROP TABLE IF EXISTS ' .. self._MapName .. '_table')
			and SQL:Query('ALTER TABLE ' .. self._MapName .. '_table_new RENAME TO ' .. self._MapName .. '_table')
			and SQL:Query('COMMIT')

		if not s_Swapped then
			local s_Error = SQL:Error()
			SQL:Query('ROLLBACK')
			m_Logger:Error('NodeCollection:Save -> Failed to replace traces for map [' .. self._MapName .. ']: ' .. s_Error)
			ChatManager:Yell(Language:I18N('Failed to execute query: %s', s_Error), 5.5)
			self._SaveActive = false
			SQL:Close()
			return
		end

		SQL:Close()

		m_Logger:Write('Save -> Saved [' .. s_QueriesTotal .. '] waypoints for map [' .. self._MapName .. ']')
		ChatManager:Yell(Language:I18N('Saved %d paths with %d waypoints for map %s', self._SavedPathCount, s_QueriesTotal,
				self._MapName),
			5.5)

		self._SaveActive = false
	end

	self._SaveStateMachineCounter = self._SaveStateMachineCounter + 1
end

function NodeCollection:Save(p_PlayerName)
	if not self._SaveActive then
		self._SaveStateMachineCounter = 0
		self._SaveActive = true
		self._SavePlayerName = p_PlayerName
	end
end

-----------------------------
-- Navigation.

function NodeCollection:Previous(p_Waypoint)
	if type(p_Waypoint.Previous) == 'string' then
		return self._WaypointsByID[p_Waypoint.Previous]
	end

	return p_Waypoint.Previous
end

function NodeCollection:Next(p_Waypoint)
	if type(p_Waypoint.Next) == 'string' then
		return self._WaypointsByID[p_Waypoint.Next]
	end

	return p_Waypoint.Next
end

-- Seconds the ways to an objective over the vehicle-paths are kept (paths can change: editor, reload), and how far it may
-- move meanwhile (a carried flag; not more often than VEHICLE_FIELD_MIN_TIME seconds).
local VEHICLE_FIELD_TIME = 300.0
local VEHICLE_FIELD_MIN_TIME = 10.0
local VEHICLE_FIELD_MOVED = 30.0
-- They are worked out in the background, this many milliseconds per frame (twice that while several wait, at the start of
-- a level) and with a look at the time after VEHICLE_BUILD_PIECE steps. At once it took up to 300 ms on a map with many
-- roads (XP3_Alborz: 25000 waypoints).
local VEHICLE_BUILD_TIME = 2.0
local VEHICLE_BUILD_PIECE = 100
-- The roads this close to an objective lead to it (metres), at least the closest ones and VEHICLE_GOAL_SLACK more, but no
-- road farther than VEHICLE_GOAL_MAX away.
local VEHICLE_GOAL_NEAR = 40.0
local VEHICLE_GOAL_SLACK = 15.0
local VEHICLE_GOAL_MAX = 120.0
local VEHICLE_GOAL_HEIGHT = 20.0
-- What a turn onto another road costs, in metres, and the way between the two: not for a few metres less.
local VEHICLE_LINK_COST = 30.0
-- What a turn costs, in metres, by the cosine between the two directions: turning round (below VEHICLE_TURN_BACK), and a
-- sharp corner (below VEHICLE_TURN_SHARP). Without it the way behind a parked tank was the shorter one (XP3_Valley).
local VEHICLE_TURN_BACK = -0.4
local VEHICLE_TURN_BACK_COST = 60.0
local VEHICLE_TURN_SHARP = 0.3
local VEHICLE_TURN_SHARP_COST = 10.0
-- A road was driven in one direction when it was recorded. The other way round it can be too steep to get up (XP3_Valley: 15 of 21
-- tanks didn't): climbing more than VEHICLE_STEEP metres per metre there, over VEHICLE_STEEP_LENGTH metres, counts this
-- many times as long.
local VEHICLE_STEEP = 0.2
local VEHICLE_STEEP_LENGTH = 10.0
local VEHICLE_STEEP_COST = 5.0
-- A link shorter than this has no direction of its own.
local VEHICLE_LINK_DIRECTION = 4.0

---What a vehicle-path is for: 'air', 'water' or 'land', nil for a path of soldiers.
---@param p_First Waypoint|boolean|nil
---@return string|nil
local function _VehicleKind(p_First)
	if type(p_First) ~= 'table' or p_First.Data == nil or p_First.Data.Vehicles == nil or #p_First.Data.Vehicles == 0 then
		return nil
	end
	for l_Index = 1, #p_First.Data.Vehicles do
		local l_Kind = p_First.Data.Vehicles[l_Index]:lower()
		if l_Kind == 'air' or l_Kind == 'water' then
			return l_Kind
		end
	end
	return 'land'
end

---Counts the steps of a field that is worked out in the background, and goes on in the next piece (UpdateVehicleFields).
---@param p_Pieces { Steps: integer }|nil nil: at once
local function _Piece(p_Pieces)
	if p_Pieces ~= nil then
		p_Pieces.Steps = p_Pieces.Steps + 1
		if p_Pieces.Steps % VEHICLE_BUILD_PIECE == 0 then
			coroutine.yield()
		end
	end
end

---The metres from the first waypoint of a path to each of them, and the ones that count on the way back (VEHICLE_STEEP).
---@param p_Waypoints Waypoint[]
---@param p_Pieces { Steps: integer }|nil
---@return number[]
---@return number[]
local function _MetresAlong(p_Waypoints, p_Pieces)
	local s_Metres, s_Back = {}, {}
	for l_Index = 1, #p_Waypoints do
		_Piece(p_Pieces)
		local l_Position = p_Waypoints[l_Index].Position
		local s_Length = l_Index == 1 and 0.0 or l_Position:Distance(p_Waypoints[l_Index - 1].Position)
		s_Metres[l_Index] = (s_Metres[l_Index - 1] or 0.0) + s_Length
		local s_Before = l_Index
		while s_Before > 1 and s_Metres[l_Index] - s_Metres[s_Before] < VEHICLE_STEEP_LENGTH do
			s_Before = s_Before - 1
		end
		local s_Way = s_Metres[l_Index] - s_Metres[s_Before]
		local s_Steep = s_Way >= VEHICLE_STEEP_LENGTH and p_Waypoints[s_Before].Position.y - l_Position.y > VEHICLE_STEEP * s_Way
		s_Back[l_Index] = (s_Back[l_Index - 1] or 0.0) + s_Length * (s_Steep and VEHICLE_STEEP_COST or 1.0)
	end
	return s_Metres, s_Back
end

---@param p_From { x: number, z: number }|nil unit vector
---@param p_To { x: number, z: number }|nil unit vector
---@return number metres
local function _TurnCost(p_From, p_To)
	if p_From == nil or p_To == nil then
		return 0.0
	end
	local s_Cosine = p_From.x * p_To.x + p_From.z * p_To.z
	return s_Cosine < VEHICLE_TURN_BACK and VEHICLE_TURN_BACK_COST
		or (s_Cosine < VEHICLE_TURN_SHARP and VEHICLE_TURN_SHARP_COST or 0.0)
end

---The direction from one position to the other, nil if they are too close.
---@param p_From Vec3
---@param p_To Vec3
---@param p_Closest number
---@return { x: number, z: number }|nil
local function _Direction(p_From, p_To, p_Closest)
	local s_X, s_Z = p_To.x - p_From.x, p_To.z - p_From.z
	local s_Length = math.sqrt(s_X * s_X + s_Z * s_Z)
	if s_Length <= p_Closest then
		return nil
	end
	return { x = s_X / s_Length, z = s_Z / s_Length }
end

---The direction a vehicle drives at a waypoint.
---@param p_Waypoint Waypoint
---@param p_Previous boolean it drives to the first waypoint of the path
---@return { x: number, z: number }|nil
function NodeCollection:VehicleHeading(p_Waypoint, p_Previous)
	local s_Waypoints = self._WaypointsByPathIndex[p_Waypoint.PathIndex]
	if s_Waypoints == nil then
		return nil
	end
	local s_Before = s_Waypoints[p_Waypoint.PointIndex - 1] or p_Waypoint
	local s_After = s_Waypoints[p_Waypoint.PointIndex + 1] or p_Waypoint
	if p_Previous then
		s_Before, s_After = s_After, s_Before
	end
	return _Direction(s_Before.Position, s_After.Position, 0.1)
end

---The direction a vehicle has after it changed onto another road.
---@param p_From Waypoint
---@param p_To Waypoint
---@param p_Heading { x: number, z: number }|nil before it
---@return { x: number, z: number }|nil
function NodeCollection:LinkHeading(p_From, p_To, p_Heading)
	return _Direction(p_From.Position, p_To.Position, VEHICLE_LINK_DIRECTION) or p_Heading
end

---The waypoints of the roads that lead to the position (VEHICLE_GOAL_*).
---@param p_Position Vec3|nil
---@param p_Paths integer[]
---@param p_Pieces { Steps: integer }|nil
---@return Waypoint[]
function NodeCollection:_RoadsNear(p_Position, p_Paths, p_Pieces)
	local s_Near, s_Result = {}, {}
	if p_Position == nil then
		return s_Result
	end
	local s_Closest = VEHICLE_GOAL_MAX
	for l_Path = 1, #p_Paths do
		local l_Waypoints = self._WaypointsByPathIndex[p_Paths[l_Path]] or {}
		if _VehicleKind(l_Waypoints[1]) == 'land' then
			for l_Index = 1, #l_Waypoints do
				_Piece(p_Pieces)
				local l_Position = l_Waypoints[l_Index].Position
				local s_DeltaX, s_DeltaZ = l_Position.x - p_Position.x, l_Position.z - p_Position.z
				if math.abs(s_DeltaX) < VEHICLE_GOAL_MAX and math.abs(s_DeltaZ) < VEHICLE_GOAL_MAX
					and math.abs(l_Position.y - p_Position.y) < VEHICLE_GOAL_HEIGHT then
					local s_Distance = math.sqrt(s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ)
					s_Near[#s_Near + 1] = { l_Waypoints[l_Index], s_Distance }
					s_Closest = math.min(s_Closest, s_Distance)
				end
			end
		end
	end
	local s_Reach = math.max(VEHICLE_GOAL_NEAR, s_Closest + VEHICLE_GOAL_SLACK)
	for l_Index = 1, #s_Near do
		if s_Near[l_Index][2] <= s_Reach then
			s_Result[#s_Result + 1] = s_Near[l_Index][1]
		end
	end
	return s_Result
end

---The ways to the objective over the vehicle-paths (_BuildVehicleField). Anew when they are old or the objective moved, in
---the background: the ones before count until then. At once only if there are none yet.
---@param p_Objective string
---@return table field
function NodeCollection:_VehicleField(p_Objective)
	local s_Now = SharedUtils:GetTime()
	local s_Field = self._VehicleFields[p_Objective]
	if s_Field == nil or s_Now < s_Field.Time then
		self._VehicleBuilds[p_Objective] = nil
		s_Field = self:_BuildVehicleField(p_Objective)
		self._VehicleFields[p_Objective] = s_Field
		return s_Field
	end
	local s_Age = s_Now - s_Field.Time
	if self._VehicleBuilds[p_Objective] == nil and s_Age >= VEHICLE_FIELD_MIN_TIME then
		local s_Position = g_GameDirector ~= nil and g_GameDirector:_GetObjectivePosition(p_Objective) or nil
		if s_Age >= VEHICLE_FIELD_TIME or (s_Position ~= nil and s_Field.Position ~= nil
				and s_Position:Distance(s_Field.Position) >= VEHICLE_FIELD_MOVED) then
			self:PrepareVehicleField(p_Objective)
		end
	end
	return s_Field
end

---Works the ways to the objective out in the background.
---@param p_Objective string
function NodeCollection:PrepareVehicleField(p_Objective)
	if not Registry.BOT.VEHICLE_ROUTES then
		return
	end
	self._VehicleBuilds[p_Objective] = coroutine.create(function()
		return self:_BuildVehicleField(p_Objective, { Steps = 0 })
	end)
end

---Goes on with the ways that are worked out in the background, until the time of this frame is used up.
function NodeCollection:UpdateVehicleFields()
	local s_Objective, s_Build = next(self._VehicleBuilds)
	if s_Objective == nil then
		return
	end
	local s_Time = next(self._VehicleBuilds, s_Objective) ~= nil and 2 * VEHICLE_BUILD_TIME or VEHICLE_BUILD_TIME
	local s_End = SharedUtils:GetTimeNS() + s_Time * 1000000
	repeat
		local s_Ok, s_Field = coroutine.resume(s_Build)
		if not s_Ok then
			m_Logger:Error('vehicle field: ' .. tostring(s_Field))
		elseif s_Field ~= nil then
			self._VehicleFields[s_Objective] = s_Field
		end
		if coroutine.status(s_Build) == 'dead' then
			self._VehicleBuilds[s_Objective] = nil
			return
		end
	until SharedUtils:GetTimeNS() >= s_End
end

---The way to the objective over the vehicle-paths and their links, for every waypoint with a link and the ones at the
---objective: the metres from there (not the waypoints: they are 2 to 6.5 m apart). The goal is the road next to the objective, for boats and without a
---road there the paths with its name.
---@param p_Objective string
---@param p_Pieces { Steps: integer }|nil in the background (UpdateVehicleFields), nil: at once
---@return table field { Time = number, Cost = table<Waypoint, number[]> (driving to the last, to the first waypoint), ByPath = table<integer, Waypoint[]>, Along = table<integer, number[]>, Back = table<integer, number[]>, Position = Vec3|nil }
function NodeCollection:_BuildVehicleField(p_Objective, p_Pieces)
	local s_Now = SharedUtils:GetTime()
	local s_Position = g_GameDirector ~= nil and g_GameDirector:_GetObjectivePosition(p_Objective) or nil
	local s_Paths = {}
	for l_PathIndex in pairs(self._WaypointsByPathIndex) do
		s_Paths[#s_Paths + 1] = l_PathIndex
	end

	-- The waypoints at the ends of the links, and from where a link leads to them.
	local s_ByPath, s_From = {}, {}
	local function _Add(p_Waypoint)
		if s_From[p_Waypoint] == nil then
			s_From[p_Waypoint] = {}
			s_ByPath[p_Waypoint.PathIndex] = s_ByPath[p_Waypoint.PathIndex] or {}
			local s_List = s_ByPath[p_Waypoint.PathIndex]
			s_List[#s_List + 1] = p_Waypoint
		end
	end
	local s_Goals = self:_RoadsNear(s_Position, s_Paths, p_Pieces)
	for l_Index = 1, #s_Goals do
		_Add(s_Goals[l_Index])
	end
	local s_HasRoad = #s_Goals > 0
	for l_Path = 1, #s_Paths do
		local l_PathIndex = s_Paths[l_Path]
		local l_Waypoints = self._WaypointsByPathIndex[l_PathIndex] or {}
		local s_Kind = _VehicleKind(l_Waypoints[1])
		if s_Kind ~= nil then
			local s_Named = (s_Kind ~= 'land' or not s_HasRoad)
				and table.has(l_Waypoints[1].Data.Objectives or {}, p_Objective)
			for l_Index = 1, #l_Waypoints do
				_Piece(p_Pieces)
				local s_Links = l_Waypoints[l_Index].Data and l_Waypoints[l_Index].Data.Links or {}
				for l_Link = 1, #s_Links do
					local s_Target = self:Get(s_Links[l_Link])
					if s_Target ~= nil and s_Target.PathIndex ~= l_PathIndex
						and _VehicleKind(self:GetFirst(s_Target.PathIndex)) == s_Kind then
						_Add(l_Waypoints[l_Index])
						_Add(s_Target)
						s_From[s_Target][#s_From[s_Target] + 1] = l_Waypoints[l_Index]
					end
				end
				if s_Named then
					_Add(l_Waypoints[l_Index])
					s_Goals[#s_Goals + 1] = l_Waypoints[l_Index]
				end
			end
		end
	end

	-- Their neighbours on the path, round the loop as well.
	local s_Neighbours, s_Along, s_AlongBack = {}, {}, {}
	for l_PathIndex, l_List in pairs(s_ByPath) do
		local s_Metres, s_Back = _MetresAlong(self._WaypointsByPathIndex[l_PathIndex], p_Pieces)
		s_Along[l_PathIndex], s_AlongBack[l_PathIndex] = s_Metres, s_Back
		table.sort(l_List, function(p_A, p_B) return p_A.PointIndex < p_B.PointIndex end)
		for l_Index = 1, #l_List do
			local l_Before, l_After = l_List[l_Index - 1], l_List[l_Index + 1]
			s_Neighbours[l_List[l_Index]] = {
				l_Before and { l_Before, s_Metres[l_List[l_Index].PointIndex] - s_Metres[l_Before.PointIndex] } or false,
				l_After and { l_After, s_Back[l_After.PointIndex] - s_Back[l_List[l_Index].PointIndex] } or false,
			}
		end
		if #l_List > 1 and self:Loops(l_PathIndex) then
			local s_First, s_Last = l_List[1], l_List[#l_List]
			local s_Round = s_Metres[#s_Metres] - s_Metres[s_Last.PointIndex] + s_Metres[s_First.PointIndex]
			s_Neighbours[s_First][1] = { s_Last, s_Round }
			s_Neighbours[s_Last][2] = { s_First, s_Round }
		end
	end

	-- By the waypoint and the direction the vehicle drives there: 1 to the last waypoint of the path, 2 to the first.
	local s_Cost, s_Headings = {}, {}
	for l_Waypoint, _ in pairs(s_From) do
		_Piece(p_Pieces)
		s_Cost[l_Waypoint] = { math.huge, math.huge }
		s_Headings[l_Waypoint] = { self:VehicleHeading(l_Waypoint, false) or false, self:VehicleHeading(l_Waypoint, true) or false }
	end
	local s_Heap = m_Heap.New()
	local function _Reach(p_Waypoint, p_Way, p_Cost)
		if p_Cost < s_Cost[p_Waypoint][p_Way] then
			s_Cost[p_Waypoint][p_Way] = p_Cost
			m_Heap.Push(s_Heap, p_Cost, { p_Waypoint, p_Way })
		end
	end
	for l_Index = 1, #s_Goals do
		_Reach(s_Goals[l_Index], 1, 0.0)
		_Reach(s_Goals[l_Index], 2, 0.0)
	end
	while s_Heap.Size > 0 do
		_Piece(p_Pieces)
		local s_Here, s_State = m_Heap.Pop(s_Heap)
		local s_Waypoint, s_Way = s_State[1], s_State[2]
		if s_Here <= s_Cost[s_Waypoint][s_Way] then
			-- Turned round there.
			_Reach(s_Waypoint, 3 - s_Way, s_Here + VEHICLE_TURN_BACK_COST)
			-- From the waypoint before it.
			local s_Neighbour = s_Neighbours[s_Waypoint][s_Way]
			if s_Neighbour then
				_Reach(s_Neighbour[1], s_Way, s_Here + s_Neighbour[2])
			end
			local s_Heading = s_Headings[s_Waypoint][s_Way] or nil
			for l_Index = 1, #s_From[s_Waypoint] do
				local l_From = s_From[s_Waypoint][l_Index]
				local s_Link = _Direction(l_From.Position, s_Waypoint.Position, VEHICLE_LINK_DIRECTION)
				local s_Metres = s_Here + VEHICLE_LINK_COST + l_From.Position:Distance(s_Waypoint.Position)
				for l_Way = 1, 2 do
					local s_Before = s_Headings[l_From][l_Way] or nil
					_Reach(l_From, l_Way, s_Metres + (s_Link ~= nil and _TurnCost(s_Before, s_Link) + _TurnCost(s_Link, s_Heading)
						or _TurnCost(s_Before, s_Heading)))
				end
			end
		end
	end

	return { Time = s_Now, Cost = s_Cost, ByPath = s_ByPath, Along = s_Along, Back = s_AlongBack, Position = s_Position }
end

---Vehicles: the next step to the objective over the vehicle-paths.
---@param p_Waypoint Waypoint
---@param p_Objective string|nil
---@param p_Heading { x: number, z: number }|nil the direction the vehicle drives (unit vector), nil: any
---@return string|nil direction on the path ('Next', 'Previous'), nil: no way, or there
---@return Waypoint|nil target here the way leaves the path, onto this waypoint
---@return number|nil rest metres left to the road at the objective (without turning round here), 0: there, nil: no way known
function NodeCollection:VehicleStep(p_Waypoint, p_Objective, p_Heading)
	if p_Objective == nil or p_Objective == '' or not Registry.BOT.VEHICLE_ROUTES
		or _VehicleKind(self:GetFirst(p_Waypoint.PathIndex)) == nil
		-- Just got in, its objective is still the vehicle it sits in.
		or p_Objective:sub(1, 8) == 'vehicle ' then
		return nil, nil, nil
	end
	-- "mcom 3 interact": the way to the MCOM.
	local s_Name = p_Objective:gsub(' interact$', '')
	local s_Field = self:_VehicleField(s_Name)
	local s_Own = s_Field.Cost[p_Waypoint]
	if s_Own ~= nil and s_Own[1] == 0 then
		return nil, nil, 0
	end
	local s_BestCost, s_BestTurn, s_Direction, s_Target = math.huge, 0.0, nil, nil
	local s_Links = p_Waypoint.Data and p_Waypoint.Data.Links or {}
	for l_Index = 1, #s_Links do
		local s_Link = self:Get(s_Links[l_Index])
		local s_Costs = s_Link ~= nil and s_Link.PathIndex ~= p_Waypoint.PathIndex and s_Field.Cost[s_Link] or nil
		if s_Costs ~= nil then
			local s_LinkDirection = _Direction(p_Waypoint.Position, s_Link.Position, VEHICLE_LINK_DIRECTION)
			local s_Metres = VEHICLE_LINK_COST + s_Link.Position:Distance(p_Waypoint.Position)
				+ (s_LinkDirection ~= nil and _TurnCost(p_Heading, s_LinkDirection) or 0.0)
			for l_Way = 1, 2 do
				local s_Cost = s_Costs[l_Way] + s_Metres
					+ _TurnCost(s_LinkDirection or p_Heading, self:VehicleHeading(s_Link, l_Way == 2))
				if s_Cost < s_BestCost then
					s_BestCost, s_BestTurn, s_Target = s_Cost, 0.0, s_Link
				end
			end
		end
	end
	local s_List = s_Field.ByPath[p_Waypoint.PathIndex] or {}
	local s_Metres = s_Field.Along[p_Waypoint.PathIndex]
	local s_Here = s_Metres ~= nil and s_Metres[p_Waypoint.PointIndex] or nil
	if s_Here ~= nil then
		local s_Back = s_Field.Back[p_Waypoint.PathIndex]
		local s_Round = self:Loops(p_Waypoint.PathIndex) and s_Metres[#s_Metres] or nil
		local s_Turns = {
			_TurnCost(p_Heading, self:VehicleHeading(p_Waypoint, false)),
			_TurnCost(p_Heading, self:VehicleHeading(p_Waypoint, true)),
		}
		for l_Index = 1, #s_List do
			local s_Delta = s_Metres[s_List[l_Index].PointIndex] - s_Here
			local s_DeltaBack = s_Back[p_Waypoint.PointIndex] - s_Back[s_List[l_Index].PointIndex]
			local s_Costs = s_Field.Cost[s_List[l_Index]]
			if s_List[l_Index] ~= p_Waypoint then
				for l_Way = 1, 2 do
					local s_Length = l_Way == 1 and s_Delta or s_DeltaBack
					if s_Length < 0.0 and s_Round ~= nil then
						s_Length = s_Length + s_Round
					end
					if s_Length >= 0.0 and s_Costs[l_Way] + s_Length + s_Turns[l_Way] < s_BestCost then
						s_BestCost, s_BestTurn, s_Target = s_Costs[l_Way] + s_Length + s_Turns[l_Way], s_Turns[l_Way], nil
						s_Direction = l_Way == 1 and 'Next' or 'Previous'
					end
				end
			end
		end
	end
	if s_BestCost == math.huge then
		return nil, nil, nil
	elseif s_Target ~= nil then
		return nil, s_Target, s_BestCost
	end
	return s_Direction, nil, s_BestCost - s_BestTurn
end

-- Discover in which direction an objective is from a given waypoint.
-- Returns <Direction>, <BestWaypoint>
-- <Direction> will be either 'Next' or 'Previous' or nil.
---@param p_Heading { x: number, z: number }|nil vehicles: the direction it drives (VehicleStep)
---@param p_Later boolean|nil on foot: nil, nil and true as long as the answer needs a search (NavRoutes:Direction)
function NodeCollection:ObjectiveDirection(p_Waypoint, p_Objective, p_InVehicle, p_Heading, p_Later)
	if p_Objective == '' then
		return nil, nil
	end

	if not p_InVehicle then
		-- On a navigation path: the way of the route over the mesh (NavRoutes, loaded after this file).
		if g_NavRoutes ~= nil then
			local s_NavDirection, s_Searches = g_NavRoutes:Direction(p_Waypoint, p_Objective, nil, nil, p_Later)
			if s_NavDirection ~= nil then
				return s_NavDirection, p_Waypoint
			elseif s_Searches then
				return nil, nil, true
			end
		end
		-- On the path of the objective (the way to a vehicle, to arm an MCOM, to place a beacon): to its action-node.
		local s_First = self:GetFirst(p_Waypoint.PathIndex)
		if type(s_First) == 'table' and s_First.Data.Objectives ~= nil and table.has(s_First.Data.Objectives, p_Objective) then
			local s_ActionDirection = self:_ActionDirection(p_Waypoint)
			if s_ActionDirection ~= nil then
				return s_ActionDirection, p_Waypoint
			end
		end
	end

	if p_InVehicle then
		local s_VehicleDirection = self:VehicleStep(p_Waypoint, p_Objective, p_Heading)
		if s_VehicleDirection ~= nil then
			return s_VehicleDirection, p_Waypoint
		end
	end

	local s_BestDirection = nil
	local s_BestWaypoint = nil

	local s_Direction = 'Next'
	local s_CurrentWaypoint = p_Waypoint

	while s_CurrentWaypoint and s_CurrentWaypoint[s_Direction] do
		if s_CurrentWaypoint[s_Direction].PathIndex > p_Waypoint.PathIndex then
			-- Hit the last node in the path, reset start and reverse direction.
			s_CurrentWaypoint = p_Waypoint
			s_Direction = 'Previous'
		elseif s_CurrentWaypoint[s_Direction].PathIndex < p_Waypoint.PathIndex then
			-- Hit the first node in the path, finish searching.
			break
		else
			if s_CurrentWaypoint[s_Direction].Data.Links ~= nil then
				for l_Index = 1, #s_CurrentWaypoint[s_Direction].Data.Links do
					local l_LinkID = s_CurrentWaypoint[s_Direction].Data.Links[l_Index]
					local s_Link = self:Get(l_LinkID)

					local s_PathWaypoint = nil
					if s_Link then
						s_PathWaypoint = self:GetFirst(s_Link.PathIndex)
					end

					if s_PathWaypoint ~= nil and
						s_PathWaypoint.Data.Objectives ~= nil and
						table.has(s_PathWaypoint.Data.Objectives, p_Objective) then
						-- Highest priority path found, return now.
						if #s_PathWaypoint.Data.Objectives == 1 then
							return s_Direction, s_CurrentWaypoint[s_Direction]
							-- Lower priority connecting path found, store for now.
						else
							if s_BestDirection == nil then
								s_BestDirection = s_Direction
								s_BestWaypoint = s_CurrentWaypoint[s_Direction]
							end
						end
					end
				end
			end
		end

		s_CurrentWaypoint = s_CurrentWaypoint[s_Direction]
	end

	return s_BestDirection, s_BestWaypoint
end

---Which way the action-node of the path is (vehicle, MCOM, beacon): 'Next', 'Previous', or nil if it has none or the
---waypoint is the action-node.
---@param p_Waypoint Waypoint
---@return string|nil
function NodeCollection:_ActionDirection(p_Waypoint)
	local s_Waypoints = self._WaypointsByPathIndex[p_Waypoint.PathIndex] or {}
	for l_Index = 1, #s_Waypoints do
		local l_Waypoint = s_Waypoints[l_Index]
		if l_Waypoint.Data ~= nil and l_Waypoint.Data.Action ~= nil and l_Waypoint.Data.Action.type ~= 'exit' then
			if l_Waypoint.PointIndex > p_Waypoint.PointIndex then
				return 'Next'
			elseif l_Waypoint.PointIndex < p_Waypoint.PointIndex then
				return 'Previous'
			end
			return nil
		end
	end
	return nil
end

---The objectives of paths of them alone ("vehicle tank1 us", "mcom 2 interact", on paths not cut at the zones also the
---capture points and bases): objective -> its paths. The zones of the mesh and the capture points of the engine are added
---by the GameDirector (AddKnownObjective).
function NodeCollection:ParseObjectives()
	self._Objectives = {}

	for l_PathIndex, _ in pairs(self._WaypointsByPathIndex) do
		local s_PathWaypoint = self._WaypointsByPathIndex[l_PathIndex][1]

		-- Only insert objectives that are objectives (on at least one path alone).
		if s_PathWaypoint ~= nil and s_PathWaypoint.Data.Objectives ~= nil and #s_PathWaypoint.Data.Objectives == 1 then
			local s_Objective = s_PathWaypoint.Data.Objectives[1]
			if self._Objectives[s_Objective] == nil then
				self._Objectives[s_Objective] = {}
			end

			self._Objectives[s_Objective][#self._Objectives[s_Objective] + 1] = l_PathIndex
		end
	end
end

function NodeCollection:GetKnownObjectives()
	return self._Objectives
end

---An objective without paths of its own, e.g. a capture point of the engine (GameDirector:_InitObjectives).
---@param p_Objective string
function NodeCollection:AddKnownObjective(p_Objective)
	if self._Objectives[p_Objective] == nil then
		self._Objectives[p_Objective] = {}
	end
end

-- This method avoids the use of the Vec3:Distance() method to avoid complex maths internally.
-- It's a tradeoff for speed over accuracy, as this method produces a box instead of a sphere.
-- @returns boolean whether given waypoint is inside the given range.
function NodeCollection:InRange(p_Waypoint, p_Vec3Position, p_Range)
	local s_PosA = p_Waypoint.Position or Vec3.zero
	local s_PosB = p_Vec3Position or Vec3.zero
	return (math.abs(s_PosA.x - s_PosB.x) <= p_Range and
		math.abs(s_PosA.y - s_PosB.y) <= p_Range and
		math.abs(s_PosA.z - s_PosB.z) <= p_Range)
end

-- This method avoids the use of the Vec3:Distance() method to avoid complex maths internally.
-- It's a tradeoff for speed over accuracy, as this method produces a box instead of a sphere.
-- @returns float of Distance.
function NodeCollection:GetDistance(p_Waypoint, p_Vec3Position)
	local s_PosA = p_Waypoint.Position or Vec3.zero
	local s_PosB = p_Vec3Position or Vec3.zero
	local s_DiffX = math.abs(s_PosA.x - s_PosB.x)
	local s_DiffY = math.abs(s_PosA.y - s_PosB.y)
	local s_DiffZ = math.abs(s_PosA.z - s_PosB.z)
	if s_DiffX > s_DiffZ then
		return s_DiffX + s_DiffZ + 0.25 * s_DiffY
	else
		return s_DiffZ + s_DiffX + 0.25 * s_DiffY
	end
end

-- Find all waypoints within `p_Tolerance` range of the position `p_Vec3Position`.
function NodeCollection:FindAll(p_Vec3Position, p_Tolerance)
	if p_Tolerance == nil then
		p_Tolerance = 0.2
	end

	local s_WaypointsFound = {}

	for _, l_Waypoint in pairs(self._WaypointsByID) do
		if l_Waypoint ~= nil and l_Waypoint.Position ~= nil and
			self:InRange(l_Waypoint, p_Vec3Position, p_Tolerance) then
			s_WaypointsFound[#s_WaypointsFound + 1] = l_Waypoint
		end
	end

	return s_WaypointsFound
end

function NodeCollection:Log(...)
	m_Logger:Write(Language:I18N(...))
end

if g_NodeCollection == nil then
	---@type NodeCollection
	g_NodeCollection = NodeCollection()
end

return g_NodeCollection
