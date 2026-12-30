---@class GarbageCollector
---@overload fun():GarbageCollector
GarbageCollector = class('GarbageCollector')

-- Runs the garbage-collector of Lua in small steps, one per frame. On its own it went over a big part of the memory at once
-- whenever the mod allocated something: about once per second a frame took 30 to 60 ms longer on the server.

-- A run starts when the memory grew by this much since the last one (KB). One part of a run can't be split: 14 ms with
-- 2 MB, 19 ms with 5 MB, 30 ms with 12 MB (64 bots).
local GROWTH = 3 * 1024
-- One step: 2^STEP_SIZE bytes, each counts STEP_FACTOR percent (both as in collectgarbage("incremental")).
local STEP_SIZE = 11
local STEP_FACTOR = 100
-- Milliseconds of steps per frame with 60 Hz, and one more for each GROWTH the memory grew during the run. The vectors of
-- the game are cleaned up one by one: a fixed number of steps didn't keep up with them.
local FRAME_TIME = 1.0
local FRAME_TIME_MAX = 5.0
-- More in longer frames, less in shorter ones: with 30 Hz there are half as many of them, a run took twice as long and the
-- memory grew three times as much. At most for a frame of 30 Hz.
local FRAME = 1.0 / 60.0
local FRAME_MAX = 1.0 / 30.0

function GarbageCollector:__init()
	self._Ready = false
	self._Running = false
	-- KB in use after the last run, and at the start of this one.
	self._Used = 0.0
	self._Start = 0.0
end

---Everything at once: only while a level loads or unloads.
function GarbageCollector:CollectAll()
	collectgarbage('collect')
	self._Running = false
	self._Used = collectgarbage('count')
end

---Once per frame.
---@param p_DeltaTime number seconds of the frame
function GarbageCollector:Update(p_DeltaTime)
	local s_Memory = collectgarbage('count')
	if not self._Ready then
		-- From now on only the steps here.
		collectgarbage('incremental', 200, STEP_FACTOR, STEP_SIZE)
		collectgarbage('stop')
		self._Ready = true
	end
	if not self._Running then
		if s_Memory < self._Used + GROWTH then
			return
		end
		self._Running = true
		self._Start = s_Memory
	end

	local s_Time = math.min(FRAME_TIME_MAX, FRAME_TIME * (1 + math.max(0, (s_Memory - self._Start) // GROWTH)))
	local s_End = SharedUtils:GetTimeNS() + s_Time * math.min(p_DeltaTime, FRAME_MAX) / FRAME * 1000000
	repeat
		-- 0: one step of STEP_SIZE, true at the end of the run.
		if collectgarbage('step', 0) then
			self._Running = false
			self._Used = collectgarbage('count')
			return
		end
	until SharedUtils:GetTimeNS() >= s_End
end

if g_GarbageCollector == nil then
	---@type GarbageCollector
	g_GarbageCollector = GarbageCollector()
end

return g_GarbageCollector
