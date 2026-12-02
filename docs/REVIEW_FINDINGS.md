# Review Findings (branch `dev`, v3.7.0-dev1)

Open items of `ext/`, `WebUI/`, the tools and the level data. Fixed items are removed; their write-ups are in the git
history of this file. Updated on 2026-12-01 (branch `review-fixes`): S1, S3-S5, C1-C4, the launcher code and the checks
edited by hand are fixed and removed. Rewritten on 2026-11-15 at `c52f9b0b`: every item was checked against the code
again and rated, new items from this review are marked **(new)**, and the tasks at the end are in the order to do them.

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

**P7. Server crashes. High, not fixable in the mod so far.** The most frequent one is `vu.com+0xab404a/d/f`: 24 dumps
from 2026-09-24 to 2026-11-12, all with the same call chain in a worker thread of the engine, no Lua frame, the read
addresses are freed memory (use-after-free). It also happens without a client. The recordings before five of them show
no common trigger. `vu.com` is encrypted on disk, the dumps hold no code: no disassembly. Open: send the dumps to the VU
developers. None in the 25 rounds of 2026-11-15 (five servers). Under load the crashes get more frequent (2026-10-29/30:
three in 1¾ h with 8 game-servers on the host, none in the 1¾ h after with 7): no more than 7 servers. Other crashes
seen once each: MP_017 Rush 94 s into the round right after two `stranded` respawns into a mate's vehicle (four reruns
with ~120 such respawns didn't crash), loading XP5_003 CQL and MP_003 Rush, XP1_003 CAL (2026-11-08),
`modList.reloadExtensions` on several instances at once. *2026-12-01/02* (seven servers, 5.9 GB swapped): server 7
crashed with `0xab404a` at 00:59 on MP_012 conquest small (log kept, no dump written), server 2 hung at 22:48 on MP_017
conquest large (idle, no dump, RCON dead), server 6 lost the bridge at 02:09 on MP_018 Rush.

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

**S2. After `modList.reloadExtensions` the server knew no clients. Low, S.** Fixed on 2026-12-01
(`ClientBotManager:OnExtensionLoaded` asks for the settings again while a level is loaded), not tested with a client
yet: reload the mod with a client in the game and check that the bots see the player.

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

*2026-12-01/02* (branch `review-fixes`, the same 13 layouts, one round of 15 min each per factor, five servers at
once): **factor 1.0: 31 MCOMs, 1.59 per 10 min; factor 0.9: 38, 1.95 per 10 min** (2026-11-15 with 1.0: 1.15).

| Layout | 1.0 | 0.9 | Layout | 1.0 | 0.9 |
| --- | --- | --- | --- | --- | --- |
| XP4_Parl | 6 | 5 | XP4_FD | 1 | 5 |
| MP_001 | 4 | 5 | XP4_Quake | 1 | 3 |
| XP1_003 | 5 | 1 | MP_017 | 0 | 4 |
| XP5_001 | 5 | 1 | MP_007 | 2 | 2 |
| MP_013 | 3 | 3 | XP3_Valley | 1 | 2 |
| MP_Subway | 2 | 5 | MP_018 | 1 | 1 |
| | | | XP5_003 | 0 | 1 |

The same layout differs by up to 4 MCOMs between two rounds (XP1_003, XP5_001, MP_017), more than the factor moves the
sum: 0.9 helps a little overall, the numbers don't support a factor per level. The weak ones stay MP_018, XP5_003,
XP3_Valley and MP_007 with either factor.

**P10. MP_017 and MP_018 Rush: the ships. Medium, M.** MP_017: the helicopters on the top deck (y 88) have no mesh
around them, bots only get in by spawning into them. Boats wedge in the well deck at (-212, 66, 578). The AAV stops at
the lip of the quay ramp at (-151.5, 69, 220) on path 75, points 20-23, then skips ten points and turns into the edge
(2026-11-08, 52-162 s a round): it needs another landing, found with a drive test. MP_018: 27 stranded kills a round on
the ship (spawn us 6), its boats lie 3.7-5.5 m below the deck, 120 `zone_stuck` in the water at (-243, 87, -856).
*2026-11-15:* MP_017 Rush 0 MCOMs, 34 `stranded` kills, all at spawn us 2 in the well deck (-210, 69, 590), 168
`stranded_vehicles`; `vehicle_stuck` 21 at the beach end of path 74 (-331, 68, 320, 14 bots) and 14 at the quay ramp
(-142, 67, 222, 10 bots): all three spots as described, nothing better. MP_018: 6 stranded kills (fewer), 64
`zone_stuck` at (-239..-244, 88, -842..-859), the same spot. *2026-12-01:* MP_017 Rush again 0 MCOMs in 15 min (factor
1.0), 4 with 0.9; the stranded bots in the well deck are those that spawn after all boats left (every boat seats 0, the
helicopters on the top deck have no mesh), they respawn at a mate as meant. 22 `vehicle_stuck` at the beach end of path
74 are the boats unloading there.

**P11. Bots repair only on request. Medium, M.** `Bot:Repair` has one caller, the commo rose of a player
(`BotManager:RepairVehicle`): engineers never repair the vehicles of bots (0 repairs in 8 rounds with vehicles).
*2026-12-01:* tried an engineer on foot without a target that repairs a damaged (< 80 % of its highest health), slow (<
2 m/s) ground vehicle of its team with a driver within 15 m: in a round of XP3_Alborz conquest small there were 943
vehicle-frames below 80 % (560 occupied), but never an engineer on foot within 15 m of one that stood, and 10-14 frames
(3 s) within 50 m. Removed again. What would work: the engineer in the vehicle gets out when it is damaged and no target
is near, repairs it (by the entity, the vehicle is empty then) and gets back in.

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

**Capture the flag (XP5_001-004, 2026-11-11). Low, M.** 0-1 captures per round of 15 min (the attackers die mid-field).
A flag carried or dropped off the mesh isn't chased, the bots wait in a base. XP5_001 and XP5_004 have no second way
between the bases. *2026-11-15:* XP5_001 11 pickups, 9 drops, 3 returns, 0 captures in 20 min (the round ended 0:0);
XP5_004 not a single flag event in 15 min. Hotspot XP5_001: 37 `zone_stuck` + 17 `zone_force` at (364, 107, -7), 10
bots. *2026-12-02:* the CTF layouts have no vehicle path, so every vehicle there is inactive. Tried on branch
`ctf-roads`: roads from conquest for XP5_001 and XP5_004 (`census roads`, objectives "flag us,flag ru") and bots that
get out within 30 m of the flag. Bots ride vehicles 16-17 % of the time (3 % before), but XP5_001 had 4, 2 and 9 pickups
in three rounds of 15 min (2026-11-15: 11 in 20 min) and XP5_004 none (the attackers reach the stand on foot now and die
there); no capture in any round. Not merged.

**Mobile artillery and light AA: test in game. Low, S.** Their drivers attack from the gunner seat
(`Bot:_CheckForVehicleActions`) and drive on after it (`_DriveOnAfterSeatChange`). Check on an Armored Kill level that
they switch, score and drive on. *2026-12-01:* two rounds of XP3_Alborz conquest small: the BM-23 (STAR 1466) spawns at
B, which RU held nearly all of both rounds; no bot ever got into it (only bots without an objective take vehicles), the
HIMARS didn't spawn. Still untested; a level where the team holds the flag of its artillery is needed.

**M1. Scavenger has no objectives. Low, L (feature).** No mesh, no labels: a mesh per layout and the mode in
`SetGameMode`, like Domination. Ideas from `TODO.txt` of the same kind: TDM on the mesh, the paths of all layouts of a
level combined.

## Navigation

**Z6. The parts of the mesh ignore one-way connections. Medium, M.** `NavZones._ComputeParts` follows every connection
and puts both ends into one part, so a goal on a deck only a jump leads down from can be picked from below (`Route` nil,
the bot waits a cycle). 107 such connections on 34 levels. The lint could flag areas only a drop leads into.
*2026-12-01:* not done. Parts per direction (strongly connected) would stop a bot on such a deck from picking a goal
below it; it needs the order of the parts (which part leads into which) as well, for a bot that only waits a cycle.

**P17. XP4_FD Rush stage 3: the routes lead the attackers out of the combat area. Medium, M.** Up the staircases at (40,
68, -20) and (40, 68, -40) onto the floor above (y 70): they turn back, wait at the border and take the same way again
(2026-10-29: 130-190 border waits a round, 7-10 `no_progress` respawns). The routes don't know the combat area. Tried
and removed: the spot where a bot leaves the area as team danger (no change). *2026-11-15:* not reached, the attackers
lost the round in stage 1 after 9 min; even there 8 border waits of defenders at the same staircase (40, 68, -40).
*2026-12-01:* the combat areas of XP4_FD are per team: in five recordings the floor above the staircases (y 70) is used
by the defenders in stage 2 (2128 bot-frames) and 3 (374), but outside the area of the attackers in stage 3 (488
bot-frames at the border, 86 inside). So the stairs can't be left out of the mesh; it needs a cost per team and stage
where its soldiers leave the area (the team danger only weighs for 75 % of the lives and fades in a minute, that's why
it changed nothing). The census holds no shapes of the combat areas of this level.

**M0. Domination (XP2). Medium, M.** The zone of Factory's C has a single mesh point (capture radius 4 m, points 5 m
apart): the census needs a point at the flag for small zones. Each level has two HQs per team of the same name (NavZones
warns and drops the second). Many spawns land next to enemies (XP2_Office 49 %, XP2_Factory 35 %). XP2_Office (also Gun
Master and TDM): bots get stuck on (-82.5, 3.8, -61.5)-(-78.5, 3.8, -65.5) between desks (6-12 a round), the only way
into 23 points of the mesh. *2026-11-15:* spawns next to enemies XP2_Office 34 %, XP2_Factory 31 %. The desks: none. New
spots: XP2_Office (-78, 4, -45) 31 `zone_stuck` + 11 `zone_force`, 15 bots (south of the connection blocked by hand on
2026-10-30); XP2_Factory (-22, 14, 4) 98 `zone_stuck`, 17 bots, and (-12, 14, -25) 33. *2026-12-01:* the two HQs of a
team: on XP2_Factory and XP2_Palace the first in the mesh file is on the ground (99-107 points), the second high above
the middle of the level (y 111 / 28); on XP2_Office and XP2_Skybar it is the other way round, so NavZones keeps the one
in the air there. Which one the game uses in Domination is open.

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
*2026-12-01:* the closest waypoint (path 12, point 79) is 27.6 m away and 2.6 m higher, so a spawn there would be put
onto it (`SPAWN_PATH_RANGE` 25 m). Likely the bots get out of the vehicles stuck at their spawn at (-667, 67, 67) and
stand there on foot: the spawn rule doesn't apply to them. In a round of 10 min on 2026-12-01 none stood there over 30
s.

## Code

**C5. `DisableRCONCommands` from the database is ignored (new). Low, S.** `RCONCommands:__init` reads it when the file
is loaded, before `SettingsManager:OnExtensionLoaded` reads the saved settings: only the value in `Config.lua` counts.
The same for `DisableUserInterface = false` saved over a `true` in `Config.lua` (the events are not subscribed).

**C6. `FunBotServer:OnBulletEntityCollision` looks the game settings up for every bullet of a bot (new). Low, S.**
`ResourceManager:GetSettings`, a cast and `MakeWritable` per collision: keep the instance. Measure it first
(`profile_functions`), it is not among the profiled functions.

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
- The getters of `Range` have no caller.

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
| 1 | End conquest and Domination rounds at the last ticket | S1 | rounds hang, test time is lost every night | done 2026-12-01 |
| 2 | Own permission and a secret for the debug-bridge | X1 | RCON without a login | S |
| 3 | Small fixes: check NetEvent data, `DisableRCONCommands` (C1, S2-S5, C3, C4 done 2026-12-01) | X2, C5 | cheap, each one tested by a round or a command | S |
| 4 | Send the `0xab404x` dumps to the VU developers | P7 | the most frequent crash, nothing more to find from the mod side | S |
| 5 | Rush: decide the factor (1.0: 1.59, 0.9: 1.95 MCOMs per 10 min on 2026-12-01), then the weak layouts (MP_018, XP5_003, XP3_Valley, MP_007) | P0 | rounds differ more than the factors | S, then L |
| 6 | Tracked overrides for the checks | Checks edited by hand | two level fixes are lost by the next check | done 2026-12-01 (`census/check_overrides.json`) |
| 7 | One-way connections in the parts of the mesh, lint for drop-only areas | Z6 | 107 connections on 34 levels | M |
| 8 | XP4_FD stage 3: the routes and the combat area | P17 | 20-25 wasted ways a minute in that stage | M |
| 9 | The ships of MP_017 and MP_018 (AAV landing, boats, deck) | P10 | the two levels with the weakest attack | M |
| 10 | Domination: point at the flag for small zones, the new spots on Office and Factory, spawns | M0 | all four XP2 levels, a third of the spawns next to enemies | M |
| 11 | Permissions by GUID | I4 | name spoofing; only matters on public servers with admins | M |
| 12 | `mod.db` out of the daily diff, `git gc` | R1 | every level commit costs up to 57 MB | M |
| 13 | Engineers repair the vehicles of bots | P11 | the one kit ability the bots never use on their own | M |
| 14 | Record the missing paths in game | P4, P5 | needs a player, 10 minutes per spot | S each |
| 15 | Validate saved settings on load | C2 | done 2026-12-01 | - |
| 16 | Tidy the small ones (launcher code removed 2026-12-01) | T2-T10 | cleanup | S |
| 17 | The rest of the navigation leftovers as they show up in playtests | P9, P13, P15, P16, P18, P8 | each a few bots a round | S-M each |
| 18 | Split `GameDirector`, command tables, language server in CI | T11, I3, T12 | maintenance, no change for players | L |
| 19 | Features: grenades, capture the flag, Scavenger, TDM on the mesh | P12, CTF, M1 | after the above | L |
