---@class RCONCommands
---@overload fun():RCONCommands
RCONCommands = class('RCONCommands')

require('__shared/Config')

---@type BotManager
local m_BotManager = require('BotManager')
---@type BotSpawner
local m_BotSpawner = require('BotSpawner')
---@type SettingsManager
local m_SettingsManager = require('SettingsManager')

-- The answer while Config.DisableRCONCommands is set. Checked with each command: the saved settings are read after this
-- file.
local DISABLED = { 'ERROR', 'The commands are disabled (DisableRCONCommands).' }

function RCONCommands:__init()
	self.m_Commands = {
		-- Save config.
		CONFIG_SAVE = {
			Name = 'funbots.saveall',
			Callback = (function(p_Command, p_Args)
				m_SettingsManager:SaveAll()

				return { 'OK' }
			end)
		},

		-- Restore the default config.
		CONFIG_RESET = {
			Name = 'funbots.restore',
			Callback = (function(p_Command, p_Args)
				m_SettingsManager:RestoreDefault()

				return { 'OK' }
			end)
		},

		-- Clear/Reset Botnames.
		CLEAR_BOTNAMES = {
			Name = 'funbots.clear.BotNames',
			Callback = (function(p_Command, p_Args)
				BotNames = {}

				return { 'OK' }
			end)
		},

		-- Add BotName.
		ADD_BOTNAMES = {
			Name = 'funbots.add.BotNames',
			Parameters = { 'String' },
			Callback = (function(p_Command, p_Args)
				local s_Value = p_Args[1]

				if s_Value == nil then
					return { 'ERROR', 'Needing <String>.' }
				end

				BotNames[#BotNames + 1] = s_Value

				return { 'OK' }
			end)
		},

		-- Replace BotName.
		REPLACE_BOTNAMES = {
			Name = 'funbots.replace.BotNames',
			Parameters = { 'JSONArray' },
			Callback = (function(p_Command, p_Args)
				local s_Value = p_Args[1]

				if s_Value == nil then
					return { 'ERROR', 'Needing <JSONArray>.' }
				end

				local s_Result = json.decode(s_Value)

				if s_Result == nil then
					return { 'ERROR', 'Needing <JSONArray>.' }
				end

				BotNames = s_Result

				return { 'OK' }
			end)
		},

		-- Kick All.
		KICKALLL = {
			Name = 'funbots.kickAll',
			Callback = (function(p_Command, p_Args)
				Globals.SpawnMode = SpawnModes.manual
				m_BotSpawner:ClearSpawnSets()
				m_BotManager:DestroyAll()

				return { 'OK' }
			end)
		},

		-- Kick Bot.
		KICKBOT = {
			Name = 'funbots.kickBot',
			Parameters = { 'Name' },
			Callback = (function(p_Command, p_Args)
				local s_Name = p_Args[1]

				if s_Name == nil then
					return { 'ERROR', 'Name needed.' }
				end

				m_BotManager:DestroyBot(s_Name)

				return { 'OK' }
			end)
		},

		-- Kill All.
		KILLALL = {
			Name = 'funbots.killAll',
			Callback = (function(p_Command, p_Args)
				Globals.SpawnMode = SpawnModes.manual
				m_BotSpawner:ClearSpawnSets()
				m_BotManager:KillAll()

				return { 'OK' }
			end)
		},

		-- Server-side raycasts <on|off>. Without argument it returns the current state.
		SERVER_RAYCASTS = {
			Name = 'funbots.serverRaycasts',
			Parameters = { 'on|off' },
			Callback = (function(p_Command, p_Args)
				local s_ServerRaycasts = require('ServerRaycasts')
				local s_Mode = p_Args[1] and string.lower(p_Args[1])

				if s_Mode == 'on' or s_Mode == 'true' or s_Mode == '1' then
					s_ServerRaycasts:SetEnabled(true)
				elseif s_Mode == 'off' or s_Mode == 'false' or s_Mode == '0' then
					s_ServerRaycasts:SetEnabled(false)
				elseif s_Mode ~= nil then
					return { 'ERROR', 'Needing <on|off>.' }
				end

				return { 'OK', s_ServerRaycasts:IsEnabled() and 'on' or 'off' }
			end)
		},

		-- Debug-bridge to the debug-server (tools/debug-server) <on|off> [url].
		-- Without argument it returns the current state.
		DEBUG_BRIDGE = {
			Name = 'funbots.debugBridge',
			Parameters = { 'on|off', 'Url' },
			Callback = (function(p_Command, p_Args)
				local s_DebugBridge = require('Debug/DebugBridge')
				local s_Mode = p_Args[1] and string.lower(p_Args[1])

				if p_Args[2] ~= nil then
					s_DebugBridge:SetUrl(p_Args[2])
				end

				if s_Mode == 'on' or s_Mode == 'true' or s_Mode == '1' then
					s_DebugBridge:SetEnabled(true)
				elseif s_Mode == 'off' or s_Mode == 'false' or s_Mode == '0' then
					s_DebugBridge:SetEnabled(false)
				elseif s_Mode ~= nil then
					return { 'ERROR', 'Needing <on|off> [url].' }
				end

				return { 'OK', (s_DebugBridge:IsEnabled() and 'on' or 'off'),
					(s_DebugBridge:IsConnected() and 'connected' or 'not connected'), s_DebugBridge:GetUrl() }
			end)
		},

		-- The secret the commands of the debug-server need (DebugBridge), set by the debug-server itself.
		DEBUG_BRIDGE_SECRET = {
			Name = 'funbots.debugBridgeSecret',
			Parameters = { 'Secret' },
			Callback = (function(p_Command, p_Args)
				if p_Args == nil or p_Args[1] == nil or #p_Args[1] < 16 then
					return { 'ERROR', 'Needing <Secret>, at least 16 characters.' }
				end
				require('Debug/DebugBridge'):SetSecret(p_Args[1])
				return { 'OK' }
			end)
		},

		-- Spawn <Amount> <Team>
		SPAWN = {
			Name = 'funbots.spawn',
			Parameters = { 'Amount', 'Team' },
			Callback = (function(p_Command, p_Args)
				local s_Value = p_Args[1]
				local s_Team = p_Args[2]

				if s_Value == nil then
					return { 'ERROR', 'Needing Spawn amount.' }
				end

				if s_Team == nil then
					return { 'ERROR', 'Needing Team.' }
				end

				local s_Amount = tonumber(s_Value)

				if s_Amount == nil then
					return { 'ERROR', 'Needing Spawn amount.' }
				end

				if TeamId[s_Team] == nil then
					return { 'ERROR', 'Unknown Team: TeamId.' .. s_Team }
				end

				m_BotSpawner:SpawnWayBots(s_Amount, true, nil, nil, TeamId[s_Team])

				return { 'OK' }
			end)
		},

		-- Permissions <Player> <PermissionName>
		PERMISSIONS = {
			Name = 'funbots.Permissions',
			Parameters = { 'PlayerName', 'PermissionName' },
			Callback = (function(command, args)
				local s_Name = args[1]
				local s_Permission = args[2]

				-- Revoke ALL Permissions.
				if s_Permission ~= nil then
					if s_Permission == '!' then
						local s_Permissions = PermissionManager:GetPermissions(s_Name)
						local s_Result = { 'OK', 'REVOKED' }

						if s_Permissions ~= nil and #s_Permissions >= 1 then
							for _, l_Value in pairs(s_Permissions) do
								s_Result[#s_Result + 1] = PermissionManager:GetCorrectName(l_Value)
							end
						end

						if PermissionManager:RevokeAll(s_Name) then
							return s_Result
						else
							return { 'ERROR', 'Can\'r revoke all Permissions from "' .. s_Name .. '".' }
						end
						-- Revoke SPECIFIC Permission.
					elseif s_Permission:sub(1, 1) == '!' then
						s_Permission = s_Permission:sub(2)

						if PermissionManager:Exists(s_Permission) == false then
							return { 'ERROR', 'Unknown Permission:', s_Permission }
						end

						if PermissionManager:Revoke(s_Name, s_Permission) then
							return { 'OK', 'REVOKED' }
						else
							return { 'ERROR',
								'Can\'r revoke the Permission "' .. PermissionManager:GetCorrectName(s_Permission) .. '" for "' .. s_Name .. '".' }
						end
					end
				end

				if s_Name == nil then
					local s_All = PermissionManager:GetAll()

					if s_All ~= nil and #s_All >= 1 then
						local s_Result = { 'OK', 'LIST' }

						for _, l_Value in pairs(s_All) do
							s_Result[#s_Result + 1] = PermissionManager:GetCorrectName(l_Value)
						end

						return s_Result
					end

					return { 'ERROR', 'PlayerName needed.' }
				end

				if s_Permission == nil then
					local s_Result = { 'LIST', s_Name }
					local s_Permissions = PermissionManager:GetPermissions(s_Name)

					if s_Permissions ~= nil then
						for _, l_Value in pairs(s_Permissions) do
							s_Result[#s_Result + 1] = PermissionManager:GetCorrectName(l_Value)
						end
					end

					return s_Result
				end

				if PermissionManager:Exists(s_Permission) == false then
					return { 'ERROR', 'Unknown Permission:', s_Permission }
				end

				PermissionManager:AddPermission(s_Name, s_Permission)

				return { 'OK' }
			end)
		}
	}

	self:_CreateCommand('funbots', (function(p_Command, p_Args)
		local s_Result = {}

		s_Result[#s_Result + 1] = 'OK'

		for _, l_Command in pairs(self.m_Commands) do
			local s_Command = l_Command.Name

			if l_Command.Parameters ~= nil then
				for _, parameter in pairs(l_Command.Parameters) do
					s_Command = s_Command .. ' <' .. parameter .. '>'
				end
			end

			s_Result[#s_Result + 1] = s_Command
		end

		return s_Result
	end))

	self:_Create()
end

function RCONCommands:CreateConfigCommands()
	for key in pairs(Config) do
		RCON:RegisterCommand('funbots.config.' .. key, RemoteCommandFlag.RequiresLogin,
			function(p_Command, p_Args, p_LoggedIn)
				if Config.DisableRCONCommands then
					return DISABLED
				end

				local s_values = p_Command:split(".")
				local s_VarName = s_values[#s_values]

				if p_Args == nil or #p_Args == 0 then
					-- Get var.
					return { 'OK', 'value of var ' .. s_VarName .. ' is ' .. tostring(Config[s_VarName]) }
				elseif #p_Args == 1 and p_Args[1] ~= nil then
					-- Set var.
					local s_Result = m_SettingsManager:UpdateSetting(s_VarName, p_Args[1])

					if s_Result then
						return { 'OK' }
					else
						return { 'ERROR', 'Not valid' }
					end
				end

				return { 'ERROR', 'One value expected' }
			end)
	end
end

function RCONCommands:_Create()
	self:CreateConfigCommands()

	for _, l_Command in pairs(self.m_Commands) do
		self:_CreateCommand(l_Command.Name, l_Command.Callback)
	end
end

function RCONCommands:_CreateCommand(p_Name, p_Callback)
	RCON:RegisterCommand(p_Name, RemoteCommandFlag.RequiresLogin, function(p_Command, p_Args, p_LoggedIn)
		if Config.DisableRCONCommands then
			return DISABLED
		end

		return p_Callback(p_Command, p_Args)
	end)
end

if g_RCONCommands == nil then
	---@type RCONCommands
	g_RCONCommands = RCONCommands()
end

return g_RCONCommands
