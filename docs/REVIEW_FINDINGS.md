# Review Findings (branch `dev`, v3.7.0-dev1)

Open items of `ext/`, `WebUI/`, the tools and the level data. Fixed items are removed; their write-ups are in the git
history of this file. Rewritten on 2026-11-15 at `c52f9b0b`: every item was checked against the code again and rated,
new items from this review are marked **(new)**, and the tasks at the end are in the order to do them.

## How this was checked

| Check | Result |
| --- | --- |
| `luacheck ext` (CI) | 0 warnings, 0 errors in 129 files |
| `lua-language-server --check` (local only) | 131 warnings, 90 of them `need-check-nil`; see **T12** |
| Tests of the debug-server (`unittest`, CI) | 172 tests, OK |
| `census lint` (CI) | 115 levels, 0 errors, 18 warnings (all known), 0 new |
| `Config.lua` against `SettingsDefinition.lua` | every key defined, every key read by the code |

Read line by line: `ClientBotManager`, `Registry`, `Server/__init__`, `BotManager`, `ServerRaycasts`, `Bot/Bot.lua`,
`PermissionManager`, `Database`, `SettingsManager`, `Commands/RCON` and `Console`, `UIServer`, `UpdateCheck`, the spawn
logic of `BotSpawner` and the objective assignment of `GameDirector`. Checked for their entry points only (NetEvents,
permissions, SQL): `Chat`, `NodeEditor`, `NodeCollection`, `UIPathMenu`, `DebugBridge`, `DebugCommands`.
**Not read line by line:** the movement code (`BotMovement`, `BotZoneMovement`, `VehicleMovement`, jets, helicopters),
`NavZones`, `NavRoutes`, `PathSwitcher`, `Vehicles`, the client node editor, the WebUI and the Python tools (those have
the tests above).

**Playtest of 2026-11-15** (at `c52f9b0b`, Registry at release values, factor 1.0): 25 rounds of 15 min with 40 bots
on five servers, no client, debug-bridge on by RCON: 13 Rush layouts (those of P0), conquest (XP3_Desert, XP3_Alborz,
MP_Subway, MP_017, MP_012, MP_001 small), Domination (XP2_Office, XP2_Factory), squad deathmatch (XP4_Parl, MP_011) and
capture the flag (XP5_001, XP5_004). No crash, no frame gap over 0.3 s except two of 1.1 s on XP3_Desert. Items with
numbers of that run say *2026-11-15*; the others are from the playtests named in them.

Rating: **High** = players or the test rounds are affected in most rounds, **Medium** = on some levels or in some
setups, **Low** = rare, cosmetic or cleanup. Effort: S = up to an hour, M = a session, L = several sessions.

---

## Stability and security

**S1. Conquest and Domination stop at one ticket (new in this file). High, S.** A bot does not spawn while its team has
fewer than 2 tickets (`BotSpawner:TriggerRespawnBot`, `DONT_SPAWN_BOTS_ON_LAST_CONQUEST_TICKET`), and the ticket of a
bot's death is only taken while the team has more than 1 (`BotSpawner:_SettleDeathTicket`). At 1 ticket no bot of that
team spawns again and nothing takes the last ticket: without a player the round never ends (2026-11-08: conquest, and
Domination on XP2_Office at 1:8). With players the team at 1 ticket has no bots left until the bleed or a player's
death ends the round. Decide what ends the round (take the last ticket when the last living bot of the team dies, or
let the bleed do it and keep spawning), then test the end of a round: the rule was added because the round end crashed.
*2026-11-15:* not reached, no conquest round of 15 min got below 360 tickets; Rush is not affected (XP4_FD and
XP4_Quake ended when the attackers ran out of tickets). Test it with a low `vars.gameModeCounter`.

**P7. Server crashes. High, not fixable in the mod so far.** The most frequent one is `vu.com+0xab404a/d/f`: 24 dumps
from 2026-09-24 to 2026-11-12, all with the same call chain in a worker thread of the engine, no Lua frame, the read
addresses are freed memory (use-after-free). It also happens without a client. The recordings before five of them show
no common trigger. `vu.com` is encrypted on disk, the dumps hold no code: no disassembly. Open: send the dumps to the
VU developers. None in the 25 rounds of 2026-11-15 (five servers). Under load the crashes get more frequent (2026-10-29/30: three in 1¾ h with 8 game-servers on the host,
none in the 1¾ h after with 7): no more than 7 servers. Other crashes seen once each: MP_017 Rush 94 s into the round
right after two `stranded` respawns into a mate's vehicle (four reruns with ~120 such respawns didn't crash), loading
XP5_003 CQL and MP_003 Rush, XP1_003 CAL (2026-11-08), `modList.reloadExtensions` on several instances at once.

**X1. The debug-bridge hands out RCON without a login (new). Medium, S.** The bridge executes the commands the
debug-server returns, among them `rcon` and `chat` (`Debug/DebugCommands.lua`). It talks plain HTTP to
`127.0.0.1:8765` without a token, and `!debugbridge on` only needs the permission `ChatCommands` (`Chat.lua`). With the
bridge on, whatever listens on that port of the host has full RCON. Give the command its own permission (or allow it
only with `Registry.DEBUG.DEBUG_BRIDGE`), and send a shared secret the debug-server has to return.

**X2. NetEvents of the clients are not checked for their shape (new). Low, S.** Each case ends in a Lua error of the
handler or in wasted time, none in a crash, but any client can send them:
- `BotManager:OnClientRaycastResults` indexes every entry without checking that it is a table, and has no limit on the
  length of the list.
- `FunBotUIServer:_onBotEditorEvent` decodes the data before the permission check; `_onUIRequestSaveSettings` passes a
  failed decode (`nil`) on to `_writeSettings`, which indexes it.
- `FunBotServer:OnClientRayStats` formats client values with `%d` (debug stats only).
- `FunBotServer:OnDestroyObstaclesTest` indexes `p_Args` (needs `UserInterface.Settings`).

**I4. Permissions are keyed by player name. Medium, M.** The GUID is stored, not used: whoever joins with the name of
an admin has their permissions. New detail: `PermissionManager:AddPermission` stores the name as typed, the lookup uses
the name of the player: `funbots.Permissions joe91 ...` does nothing for the player `Joe91` until the next start.

**S2. After `modList.reloadExtensions` the server knows no clients (new). Low, S.** The clients send
`Client:RequestSettings` only when they enter the game (`ClientBotManager:OnEngineMessage`), so
`BotManager._ActivePlayers` stays empty after a reload: with client raycasts the bots don't see each other or the
players until the round restarts. Let the client ask again on `Extension:Loaded` while a level is loaded.

**S3. The update check errors when GitHub answers with an error (new). Low, S.** `UpdateCheck.lua` indexes
`s_EndpointJSON[1]` and compares the version without looking at the status: a rate-limit answer (60 requests an hour
per address, several servers on one host) raises a Lua error at the start of each server while it lasts.

**S4. The team lists of the bots can hold a destroyed bot (new). Low, S.** `BotSpawner:OnTeamChange` changes the team
of a bot without `BotManager:RefreshTables`; `DestroyBot` then removes it from the list of its new team and leaves it
in the old one with `m_Player = nil`. The automatic spawn modes rebuild the lists every 2 s, the manual mode never:
there the loops over a team (`Deploy`, `ExitVehicle`, `ServerRaycasts:_CheckReviveBots`) error.

**S5. `BotManager:OnSoldierHealthAction` reads `p_Soldier.player.id` without a check (new). Low, S.**

## Gameplay

**P0. Rush: the attack is weaker than before and differs by level. High, L.** *2026-11-15*, factor 1.0, one round of
15 min per layout: 21 MCOMs destroyed in 182 min, **1.15 per 10 min** (2026-10-18/20 with factor 0.85 and before the
defender changes: 1.7). The defenders kill more on 10 of 13 layouts (XP4_Quake 231:93, XP5_001 275:157, XP4_FD 241:131).

| MCOMs destroyed | Layouts |
| --- | --- |
| 4 | XP4_Parl (2026-10: all 8 in 9 min) |
| 3 | MP_001 (2026-10: 6), MP_013, MP_Subway |
| 2 | XP1_003, MP_018 |
| 1 | XP5_001, MP_007; XP4_FD and XP4_Quake, where the attackers ran out of tickets after 9 and 8 min |
| 0 | MP_017, XP3_Valley, XP5_003 |

One round per layout is noisy, but the trend is clear: on half of the layouts the attackers don't get past stage 1.
Next: the same 13 layouts with factor 0.9 (and two rounds each), or a factor per level for the weakest. MP_017 is not a
balance question, see P10.

**P10. MP_017 and MP_018 Rush: the ships. Medium, M.** MP_017: the helicopters on the top deck (y 88) have no mesh
around them, bots only get in by spawning into them. Boats wedge in the well deck at (-212, 66, 578). The AAV stops at
the lip of the quay ramp at (-151.5, 69, 220) on path 75, points 20-23, then skips ten points and turns into the edge
(2026-11-08, 52-162 s a round): it needs another landing, found with a drive test. MP_018: 27 stranded kills a round on
the ship (spawn us 6), its boats lie 3.7-5.5 m below the deck, 120 `zone_stuck` in the water at (-243, 87, -856).
*2026-11-15:* MP_017 Rush 0 MCOMs, 34 `stranded` kills, all at spawn us 2 in the well deck (-210, 69, 590), 168
`stranded_vehicles`; `vehicle_stuck` 21 at the beach end of path 74 (-331, 68, 320, 14 bots) and 14 at the quay ramp
(-142, 67, 222, 10 bots): all three spots as described, nothing better. MP_018: 6 stranded kills (fewer), 64
`zone_stuck` at (-239..-244, 88, -842..-859), the same spot.

**P11. Bots repair only on request. Medium, M.** `Bot:Repair` has one caller, the commo rose of a player
(`BotManager:RepairVehicle`): engineers never repair the vehicles of bots (0 repairs in 8 rounds with vehicles).

**P4. Connections with a single way. Low, S each (in game).** MP_007 Rush spawn 6 ↔ spawn us 3 (paths 39/5),
mcom 2 ↔ spawn us 3, mcom 1 ↔ spawn 5; XP3_Valley Rush mcom 2 ↔ spawn ru 8 (path 38). Record another path there.
Also from the lint: MP_012 Squad Rush, the way between foot paths 2 and 1 (36 m).

**P5. Obstacles on deathmatch paths** (squad deathmatch has no mesh). **Low, S each (in game).** XP4_Parl path 10
waypoints 80-88, path 4 waypoints 440-442; MP_011 path 1 waypoints 58-66, paths 2 and 4 at (5-26, -5, 45).
*2026-11-15:* MP_011 still a trap of 41 s at (26, -5, 46) (now on path 9), 9 `standing_still`; XP4_Parl no trap over
30 s, 7 `standing_still`.

**P12. Grenades are rare. Low, M.** 0.00-0.05 throws per bot-minute: only at the last known position of a target out
of sight for 1.2 s, and only with a free arc (`_IsGrenadeArcFree`). The throws themselves work.

**P8. Rush: a defender stuck on the way to the arm spot interacts from where it is. Low, S.** MP_Subway MCOM 2: 4.7 m
away (`_ZoneAction` stall).

**C1. The chance to leave a damaged vehicle is rolled again on every update (new). Low, S.**
`Bot:_CheckForVehicleActions` rolls `VEHICLE_PROBABILITY_EXIT_LOW_HEALTH` (60 %) on every slow update (0.66 s) while
the health is below the limit: 97 % of the bots are out after three rolls, the value hardly matters. Roll once when the
health falls below the limit.

**Capture the flag (XP5_001-004, 2026-11-11). Low, M.** 0-1 captures per round of 15 min (the attackers die
mid-field). A flag carried or dropped off the mesh isn't chased, the bots wait in a base. XP5_001 and XP5_004 have no
second way between the bases. *2026-11-15:* XP5_001 11 pickups, 9 drops, 3 returns, 0 captures in 20 min (the round
ended 0:0); XP5_004 not a single flag event in 15 min. Hotspot XP5_001: 37 `zone_stuck` + 17 `zone_force` at
(364, 107, -7), 10 bots.

**Mobile artillery and light AA: test in game. Low, S.** Their drivers attack from the gunner seat
(`Bot:_CheckForVehicleActions`) and drive on after it (`_DriveOnAfterSeatChange`). Check on an Armored Kill level that
they switch, score and drive on.

**M1. Scavenger has no objectives. Low, L (feature).** No mesh, no labels: a mesh per layout and the mode in
`SetGameMode`, like Domination. Ideas from `TODO.txt` of the same kind: TDM on the mesh, the paths of all layouts of a
level combined.

## Navigation

**Z6. The parts of the mesh ignore one-way connections. Medium, M.** `NavZones._ComputeParts` follows every connection
and puts both ends into one part, so a goal on a deck only a jump leads down from can be picked from below (`Route`
nil, the bot waits a cycle). 107 such connections on 34 levels. The lint could flag areas only a drop leads into.

**Checks edited by hand are not in git. Medium, S.** `tools/debug-server/census/<map>.checks.json` of MP_001 Squad
Rush (junction of path 1 to waypoint 1 unblocked: without it no MCOM falls) and XP2_Office (point (26, 1.3, -41.5) and
the connection (-78.5, 3.8, -28.5)-(-78, 4.4, -34.5) blocked: Domination 74 → 3 bots put across a round) were edited on
2026-10-30. A new check of these levels writes them anew and the fixes are gone. Keep such overrides in a tracked file
that `census check` applies after its own run.

**P17. XP4_FD Rush stage 3: the routes lead the attackers out of the combat area. Medium, M.** Up the staircases at
(40, 68, -20) and (40, 68, -40) onto the floor above (y 70): they turn back, wait at the border and take the same way
again (2026-10-29: 130-190 border waits a round, 7-10 `no_progress` respawns). The routes don't know the combat area.
Tried and removed: the spot where a bot leaves the area as team danger (no change). *2026-11-15:* not reached, the
attackers lost the round in stage 1 after 9 min; even there 8 border waits of defenders at the same staircase
(40, 68, -40).

**M0. Domination (XP2). Medium, M.** The zone of Factory's C has a single mesh point (capture radius 4 m, points 5 m
apart): the census needs a point at the flag for small zones. Each level has two HQs per team of the same name
(NavZones warns and drops the second). Many spawns land next to enemies (XP2_Office 49 %, XP2_Factory 35 %).
XP2_Office (also Gun Master and TDM): bots get stuck on (-82.5, 3.8, -61.5)-(-78.5, 3.8, -65.5) between desks (6-12 a
round), the only way into 23 points of the mesh. *2026-11-15:* spawns next to enemies XP2_Office 34 %, XP2_Factory
31 %. The desks: none. New spots: XP2_Office (-78, 4, -45) 31 `zone_stuck` + 11 `zone_force`, 15 bots (south of the
connection blocked by hand on 2026-10-30); XP2_Factory (-22, 14, 4) 98 `zone_stuck`, 17 bots, and (-12, 14, -25) 33.

**P16. MP_013 Rush: bots slide down the slope off paths 8 and 9. Low, M.** Stage 3, MCOMs 5/6: they walk straight back
to their waypoint 30 m away at the same height, traps of 30-55 s at (-10..15, 215, 0) and (-112, 225, -14). 0-6 a
round, more the longer stage 3 lasts.

**P9. Left after the rescan of all levels. Low, S-M each.** XP3_Valley Rush is back to 4.0 `zone_stuck`/min
(*2026-11-15:* 3.3/min, most at (-289, 151, 415), 7 bots). MP_Subway: the junction of path 23 at its first waypoint
clips a pillar at (-97.7, 69.8, -123.3) (*2026-11-15:* 0-1 events, drop it if the next run agrees). MP_017: bots on
path 74 (boat/AAV to the beach) stand off the mesh for 30-70 s (*2026-11-15:* six traps of 37-56 s at (-323, 66, 322)).

**P13. Corners at the ends of obstacles. Low.** All layouts are cut with `navzones._center_corners` since 2026-10-24.
Left on MP_Subway conquest: bots that drift 1.5 m east of 387-614 into a structure at (-167.8, 65, -435.9), about 10 a
round. Gains elsewhere were modest, a new census changes nothing: nothing more to get from this rule. *2026-11-15:*
still there, 17 `zone_stuck` + 20 `zone_force` at (-168..-170, 65, -431..-434), 10 bots.

**P15. XP3_Desert conquest: a corner of the mesh under a parked vehicle. Low, S.** The Tunguska at spawn ru 1
(-815.5, 68.7, -148.4): the bots take no AA vehicle, it stays, 1-2 bots a round walk into it (21-46 `zone_stuck`).
*2026-11-15:* no event within 12 m: drop it if the next round agrees.

**P18. MP_017 conquest large: a spawn 28 m from path 12. Low, M.** At (-663, 68, 63), no mesh within 140 m: the bots
stand at (-663, 68, 59) for 50-70 s (5 a round) and skip through the waypoints without moving (`Bot:_ObstacleHandling`:
a target more than 1.5 m higher or lower sets the retry counter to its end at once). `SPAWN_PATH_RANGE` should put them
onto the path but doesn't there, cause unknown. *2026-11-15:* two traps of 32 and 49 s at (-663, 68, 60), 6
`vehicle_stuck` at (-667, 67, 67). New on that layout: 44 `zone_stuck` + 6 `zone_force` at (-508, 68, 143), 11 bots.

## Code

**C5. `DisableRCONCommands` from the database is ignored (new). Low, S.** `RCONCommands:__init` reads it when the file
is loaded, before `SettingsManager:OnExtensionLoaded` reads the saved settings: only the value in `Config.lua` counts.
The same for `DisableUserInterface = false` saved over a `true` in `Config.lua` (the events are not subscribed).

**C2. Saved settings are not validated on load (new). Low, M.** `SettingsManager:OnExtensionLoaded` copies every row of
`FB_Settings` into `Config`: no range or type check (`ParseValue` is only used for new values), every numeric string
becomes a number, and keys that no longer exist stay and are sent to the clients. It also runs one query, each with its
own open and close of the database, per key of `Config.lua` at every start.

**C3. Bot targets per team can be fractions (new). Low, S.** `Config.InitNumberOfBots / (NrOfTeams - 1)` in
`BotSpawner:UpdateBotAmountAndTeam` (squad deathmatch: divided by 3): spawns and kills are asked for with 0.67 or 0.33
bots. It settles one bot short; round the targets down. `OnPlayerAuthenticated` with `BalancePlayersIgnoringBots` only
knows teams 1 and 2.

**C4. Debug leftovers on the client (new). Low, S.** `ClientBotManager` reads the clock for the ray statistics on every
send and every bot pair also with the stats off, and prints `End: ...` on every round end.

**C6. `FunBotServer:OnBulletEntityCollision` looks the game settings up for every bullet of a bot (new). Low, S.**
`ResourceManager:GetSettings`, a cast and `MakeWritable` per collision: keep the instance. Measure it first
(`profile_functions`), it is not among the profiled functions.

**Launchers (TOW, Kornet) are not used by the bots anymore: dead code. Low, S.** `StateInVehicleMoving`,
`StateInVehicleAttacking`, `VehicleMovement:UpdateYawVehicle` (`p_IsStationaryLauncher`),
`GameDirector:_CheckVehicleProgress` and `HasVehicleWay` still handle them.

**I3. Long `if/elseif` chains. Low, M.** `ChatCommands:Execute` (661 lines), `FunBotUIServer:_onBotEditorEvent` (320)
and `FunBotUIPathMenu:_OnPathMenuRequest` (779): a table of `{permission, handler}`; debug-only commands (`!car`,
`!caryaw`, `!cardiff`, `!weap`, `!dbg`, `!perks`, `!objectives`) behind `Registry.DEBUG`.

**T11. Size and structure. Low, L.** `GameDirector.lua` has 4592 lines and 126 functions (objectives, vehicles, rush,
capture the flag, progress checks, spawn helpers): split it by these subjects. Longest functions:
`Bot:UpdateNormalMovement` 468 lines, `GameDirector:OnEngineUpdate` 414, `VehicleMovement:UpdateNormalMovementVehicle`
342, `BotSpawner:UpdateBotAmountAndTeam` 308 (four spawn modes with the same loop). Older ideas: inner classes for
persona and loadout in `Bot.lua`, own states for revive/repair/C4, weapon selection with reload, the gunship state,
defib checks that assume vanilla kits, Enter in `BotEditor.js`.

**T12. The language server is not part of CI (new). Low, M.** 131 warnings locally, most of them soldiers and actions
the server can't prove non-nil. Annotate or guard the real ones (`BotZoneMovement:_ZoneAction`, `BotMovement` 1071-1500,
`VehicleMovement` 700-870), then the check can fail on new ones.

**Small ones, Low, S each.**
- **T2.** `FunBotServer:OnServerSettingsCallback` sets `isRenderDamageEvents = true` ("TODO: what is this doing?").
- **T4.** `_UpdateLookAroundPassenger` uses relative yaws (`StateOnVehicleIdle`).
- **T5.** `UpdateVehicleMovableId` calls `ResetSpawnVars()` on every seat change: are the inputs and PID controllers
  enough?
- **T7.** `BotSpawner:_ConquestSpawn` has its own spawn path ("unify it?").
- **T10.** Projectile speed of the IFV TOW missile is unknown (`VehicleData.lua`).
- `waypoints_show_spawns/lines/labels` change `Config` for everybody but only tell the player who asked.
- `BotManager:GetBotTeam` counts players, its comments say bots. `Registry.GetVersion` sets a global
  (`MAJ_MIN_PATCH_LABEL`) and returns nothing for a label with another version type.
- `NodeCollection:Find` and the getters of `Range` have no caller.

## Repository

**R1. `mod.db` is tracked, 57 MB, and changed by every server start (new). Medium, M.** It is in `.gitignore` and in
the index: 356 commits touch it, and the working copy always differs because the servers write their settings into it
(the release rule "drop `FB_Settings` / `FB_Config_Trace`" exists for that). Build it from `mapfiles/` and `navzones/`
in the release workflow, or add a script that writes the clean file into the index. `.git` takes 4.2 GB on disk with a
pack of 631 MB: `git gc` gets most of it back.

---

## Tasks, in order

| # | Task | Items | Why now | Effort |
| --- | --- | --- | --- | --- |
| 1 | End conquest and Domination rounds at the last ticket | S1 | rounds hang, test time is lost every night | S + round-end test |
| 2 | Own permission and a secret for the debug-bridge | X1 | RCON without a login | S |
| 3 | Small fixes in one session: check NetEvent data, `DisableRCONCommands`, vehicle exit roll, update check, client re-registration, team lists, fractions, client leftovers | X2, C5, C1, S3, S2, S4, S5, C3, C4 | cheap, each one tested by a round or a command | M |
| 4 | Send the `0xab404x` dumps to the VU developers | P7 | the most frequent crash, nothing more to find from the mod side | S |
| 5 | Rush: the same 13 layouts with factor 0.9, two rounds each, then a factor or fixes per level | P0 | 1.15 MCOMs per 10 min with 1.0 (was 1.7), 3 layouts at 0 | M, then L |
| 6 | Tracked overrides for the checks | Checks edited by hand | two level fixes are lost by the next check | S |
| 7 | One-way connections in the parts of the mesh, lint for drop-only areas | Z6 | 107 connections on 34 levels | M |
| 8 | XP4_FD stage 3: the routes and the combat area | P17 | 20-25 wasted ways a minute in that stage | M |
| 9 | The ships of MP_017 and MP_018 (AAV landing, boats, deck) | P10 | the two levels with the weakest attack | M |
| 10 | Domination: point at the flag for small zones, the new spots on Office and Factory, spawns | M0 | all four XP2 levels, a third of the spawns next to enemies | M |
| 11 | Permissions by GUID | I4 | name spoofing; only matters on public servers with admins | M |
| 12 | `mod.db` out of the daily diff, `git gc` | R1 | every level commit costs up to 57 MB | M |
| 13 | Engineers repair the vehicles of bots | P11 | the one kit ability the bots never use on their own | M |
| 14 | Record the missing paths in game | P4, P5 | needs a player, 10 minutes per spot | S each |
| 15 | Validate saved settings on load | C2 | wrong values survive in the database | M |
| 16 | Remove the launcher code, tidy the small ones | Launchers, T2-T10 | cleanup | S |
| 17 | The rest of the navigation leftovers as they show up in playtests | P9, P13, P15, P16, P18, P8 | each a few bots a round | S-M each |
| 18 | Split `GameDirector`, command tables, language server in CI | T11, I3, T12 | maintenance, no change for players | L |
| 19 | Features: grenades, capture the flag, Scavenger, TDM on the mesh | P12, CTF, M1 | after the above | L |
