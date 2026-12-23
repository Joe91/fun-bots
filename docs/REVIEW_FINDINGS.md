# Review Findings (v3.7.0-dev1)

Open items of `ext/`, `WebUI/`, the tools and the level data, as of 2026-12-02 (branch `review-fixes`). Fixed items
are removed; their write-ups are in the git history of this file. The tasks at the end are in the order to do them.

## How this was checked

| Check | Result |
| --- | --- |
| `luacheck ext` (CI) | 0 warnings, 0 errors in 130 files |
| `lua-language-server --check` (local only) | 131 warnings, 90 of them `need-check-nil`; see **T12** |
| Tests of the debug-server (`unittest`, CI) | 177 tests, OK |
| `census lint` (CI) | 185 levels, 0 errors, 18 warnings (all known), 0 new |
| `Config.lua` against `SettingsDefinition.lua` | every key defined, every key read by the code |

Read line by line: `ClientBotManager`, `Registry`, `Server/__init__`, `BotManager`, `ServerRaycasts`, `Bot/Bot.lua`,
`PermissionManager`, `Database`, `SettingsManager`, `Commands/RCON` and `Console`, `UIServer`, `UpdateCheck`, the spawn
logic of `BotSpawner` and the objective assignment of `GameDirector`. Checked for their entry points only (NetEvents,
permissions, SQL): `Chat`, `NodeEditor`, `NodeCollection`, `UIPathMenu`, `DebugBridge`, `DebugCommands`.
**Not read line by line:** the movement code (`BotMovement`, `BotZoneMovement`, `VehicleMovement`, jets, helicopters),
`NavZones`, `NavRoutes`, `PathSwitcher`, `Vehicles`, the client node editor, the WebUI and the Python tools (those have
the tests above).

The numbers come from playtests with 40 bots, no client, rounds of 15 min, Registry at release values and the
debug-bridge on by RCON: 2026-11-15 (25 rounds: 13 Rush layouts, conquest, Domination, squad deathmatch, capture the
flag) and 2026-12-01/02 (the 13 Rush layouts with factors 1.0 and 0.9, conquest, Domination, capture the flag).

Rating: **High** = players or the test rounds are affected in most rounds, **Medium** = on some levels or in some
setups, **Low** = rare, cosmetic or cleanup. Effort: S = up to an hour, M = a session, L = several sessions.

---

## Stability and security

**P7. Server crashes. High, not fixable in the mod so far.** The most frequent one is `vu.com+0xab404a/d/f`: 25 times
since 2026-09-24, all with the same call chain in a worker thread of the engine, no Lua frame, the read addresses are
freed memory (use-after-free). It also happens without a client, and the recordings before it show no common trigger.
`vu.com` is encrypted on disk, the dumps hold no code: no disassembly. It gets more frequent under load: no more than 7
game-servers on the host. A second one jumps to a bad address on the main thread (return addresses `vu.com+0x6c1023`,
`+0x6c3c67`, `+0x6c5a44`): 2026-10-21, 10-30 and 12-23 (MP_Subway TDM). Other crashes and hangs seen once each: MP_017 Rush right after two `stranded` respawns into a
mate's vehicle (not reproduced), loading XP5_003 CQL and MP_003 Rush, XP1_003 CAL, `modList.reloadExtensions` on
several instances at once, `vu.com+0xd374f` at a level change from MP_012 to XP3_Desert CQL (2026-12-23), a hang on MP_017 conquest large (idle, no dump, RCON dead) and a lost bridge on MP_018 Rush. 2026-12-23 one on XP1_003 squad deathmatch after a
minute (main thread in an endless loop, no dump; not again in four more rounds there).
Open: send the dumps to the VU developers.

**X1. The debug-bridge ran RCON commands of anything on its port. Done 2026-12-23.** `!debugbridge` has its own
permission (`DebugBridge`). The mod only runs commands from answers with the secret of the debug-server, which sets it
over RCON (`funbots.debugBridgeSecret`), new at every start. Left: the web-interface of the debug-server itself has no
login, so while it runs whoever reaches it can use its console (only `127.0.0.1` by default).

**X2. NetEvents of the clients are not checked for their shape. Low, S.** Each case ends in a Lua error of the handler
or in wasted time, none in a crash, but any client can send them:
- `BotManager:OnClientRaycastResults` indexes every entry without checking that it is a table, and has no limit on the
  length of the list.
- `FunBotUIServer:_onBotEditorEvent` decodes the data before the permission check; `_onUIRequestSaveSettings` passes a
  failed decode (`nil`) on to `_writeSettings`, which indexes it.
- `FunBotServer:OnClientRayStats` formats client values with `%d` (debug stats only).
- `FunBotServer:OnDestroyObstaclesTest` indexes `p_Args` (needs `UserInterface.Settings`).

**I4. Permissions are keyed by player name. Medium, M.** The GUID is stored, not used: whoever joins with the name of
an admin has their permissions. `PermissionManager:AddPermission` stores the name as typed, the lookup uses the name of
the player: `funbots.Permissions joe91 ...` does nothing for the player `Joe91` until the next start.

## Gameplay

**P0. Rush: the attack differs by level. High, L.** Factor 1.0 (`RUSH_DEFENDER_FACTOR`), one round of 15 min per
layout: **1.59 MCOMs destroyed per 10 min; with 0.9: 1.95** (31 and 38 MCOMs over the 13 layouts).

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
sum: 0.9 helps a little overall, the numbers don't support a factor per level. The weak layouts with either factor are
MP_018, XP5_003, XP3_Valley and MP_007. MP_017 is not a balance question, see P10.

2026-12-23, why the weak layouts are weak: the attackers rarely reach the MCOM. They spawn 190-540 m away, 6-16 defenders
stand within 30 m of the last one, and on MP_007, XP3_Valley and XP5_003 50-75 % of the attackers' deaths are within 30 m
of one spot, mostly on the recorded paths. On MP_018 only 38-42 % of the attackers' time is on foot (LAVs and AAVs 43 %,
boats 9 %). The vehicles work: 9-12 LAVs/AAVs a round come within 50 m of the MCOM and their passengers get out there,
driver and gunner stay in. 85 % of the `zone_stuck` there are in the well deck of the ship (y 87, spawn us 6): it has no
mesh, the bots are sent to the deck 3.6 m above. That is about 2 % of the attackers' time.
Tried without a gain, both parked: attackers wait for each other 120 m before the MCOM (branch
`rush-gather`, one round on three layouts: 2 MCOMs with it, 1 without) and the team danger also on the recorded paths, so
that they take another way (branch `rush-routes`, 9 rounds per setting on the three layouts: 11 and 11 MCOMs, kill ratio
of the attackers 0.83 and 0.78). Not tried: some defenders further forward instead of all at the MCOM.

**P10. MP_017 and MP_018 Rush: the ships. Medium, M.** MP_017: the helicopters on the top deck (y 88) have no mesh
around them, bots only get in by spawning into them. Bots that spawn in the well deck after all boats left are stranded
(34 `stranded` kills a round at spawn us 2, (-210, 69, 590)) and respawn at a mate. Boats wedge in the well deck at
(-212, 66, 578) and unload at the beach end of path 74 (-331, 68, 320, about 20 `vehicle_stuck` a round). The AAV stops
at the lip of the quay ramp at (-151.5, 69, 220) on path 75, points 20-23, then skips ten points and turns into the
edge (52-162 s a round): it needs another landing, found with a drive test. MP_018: stranded kills on the ship (spawn us
6), its boats lie 3.7-5.5 m below the deck, 60-120 `zone_stuck` a round in the water at (-239..-244, 88, -842..-859).

**P11. Bots repair only on request. Medium, M.** `Bot:Repair` has one caller, the commo rose of a player
(`BotManager:RepairVehicle`): engineers never repair the vehicles of bots. Engineers on foot are almost never near a
damaged vehicle that stands (XP3_Alborz conquest small: never within 15 m, 3 s within 50 m in a round), so a repair by
the engineers around doesn't work. What would: the engineer in the vehicle gets out when it is damaged and no target is
near, repairs it (by the entity, the vehicle is empty then) and gets back in.
Done 2026-12-23 (`Bot:_CheckOwnRepair`): below 75 % health, 4 s without a hit or a target, no enemy within 35 m. Six
rounds of 4.5 min on four conquest large levels: 4 repairs, 3 of them to 97-98 % in 6-9 s and back in, one bot killed
meanwhile. Rare, because damaged vehicles are mostly in a fight until they are destroyed: 7 calm moments in 20 cases.

**P4. Connections with a single way. Low, S each (in game).** MP_007 Rush spawn 6 ↔ spawn us 3 (paths 39/5),
mcom 2 ↔ spawn us 3, mcom 1 ↔ spawn 5; XP3_Valley Rush mcom 2 ↔ spawn ru 8 (path 38); MP_012 Squad Rush, the way
between foot paths 2 and 1 (36 m). Record another path there.

**P5. Obstacles on deathmatch paths.** **Low, S each (in game).** MP_011 path 9 a trap
of about 40 s at (26, -5, 46), paths 2 and 4 at (5-26, -5, 45), path 1 waypoints 58-66; XP4_Parl path 10 waypoints
80-88, path 4 waypoints 440-442 (no trap over 30 s, a few `standing_still`).

**P12. Grenades are rare. Low, M.** 0.00-0.05 throws per bot-minute: only at the last known position of a target out
of sight for 1.2 s, and only with a free arc (`_IsGrenadeArcFree`). The throws themselves work.

**P8. Rush: a defender stuck on the way to the arm spot interacts from where it is. Low, S.** MP_Subway MCOM 2: 4.7 m
away (`_ZoneAction` stall).

**Capture the flag (XP5_001-004). Low, M.** 0-1 captures per round of 15 min, the attackers die mid-field: XP5_001
2-11 pickups a round, XP5_004 none. A flag carried or dropped off the mesh isn't chased, the bots wait in a base.
XP5_001 and XP5_004 have no second way between the bases. Hotspot XP5_001: about 50 `zone_stuck`/`zone_force` a round
at (364, 107, -7). The layouts have no vehicle path, so every vehicle is inactive. Roads from conquest plus bots that get
out within 30 m of the flag (branch `ctf-roads`, XP5_001 and XP5_004) bring the vehicles into use (16-17 % of the time)
but no more pickups and no capture.

**Mobile artillery and light AA: untested in game. Low, S.** Their drivers attack from the gunner seat
(`Bot:_CheckForVehicleActions`) and drive on after it (`_DriveOnAfterSeatChange`). Check that they switch, score and
drive on. It needs a level where the team holds the flag of its artillery: on XP3_Alborz conquest small the BM-23 (STAR
1466) spawns at B, which RU holds nearly all the round, and only bots without an objective take vehicles.

**D1. Deathmatch on a mesh: what is left. Low, S each.** All levels with recorded paths for team deathmatch, squad
deathmatch and Gun Master (70 layouts, not the co-op and single-player maps) have a mesh of the whole arena with those
paths in it (NEW_MAP.md, *Deathmatch*); the bots walk along them (`NavZones:Stroll`) and use the rest for shortcuts and to
get to an enemy. Open: the upper floors of MP_001 TDM are used less than on the paths alone (3-7 % of the time instead of
13 %), and 3-20 `zone_stuck` a minute with 40 bots, mostly on connections of the grid (MP_017 TDM the most); the bots go
on after a moment. XP5_002 TDM: 12 of 59 spawns on two pieces of the mesh behind a ledge, the bots walk straight over.

**G1. Conquest: only the flag in the middle is fought over. Medium, M (feature).** MP_012 conquest small, 16-19 min: B
changes hands, A and C never. The 7-8 bots a team sends to the far flag die around B on the way.
Tried 2026-12-23: half of the lives go around the other flags (branch `conquest-flanks`). Three rounds of 8 min per
setting on MP_012, XP3_Desert and MP_018: the flags away from the middle change hands as often as before (5.4 -> 5.9 per
10 min), 14 % fewer kills. Not merged. The bots are sent there (20-47 % of a team), so neither the choice of the flag nor
the way seems to be the reason; open: whether they arrive one by one and lose against the defenders.

**M1. Scavenger has no objectives. Low, L (feature).** No mesh, no labels: a mesh per layout and the mode in
`SetGameMode`, like Domination. An idea from `TODO.txt` of the same kind: the paths of all layouts of a level combined.

## Navigation

**Z6. The parts of the mesh ignore one-way connections. Medium, M.** `NavZones._ComputeParts` follows every connection
and puts both ends into one part, so a goal on a deck only a jump leads down from can be picked from below (`Route` nil,
the bot waits a cycle). 107 such connections on 34 levels. Parts per direction (strongly connected) would stop a bot on
such a deck from picking a goal below it; it needs the order of the parts (which part leads into which) as well. The
lint could flag areas only a drop leads into.

**P17. XP4_FD Rush stage 3: the routes lead the attackers out of the combat area. Medium, M.** Up the staircases at (40,
68, -20) and (40, 68, -40) onto the floor above (y 70): they turn back, wait at the border and take the same way again
(130-190 border waits a round, 7-10 `no_progress` respawns). The combat areas of XP4_FD are per team: that floor is used
by the defenders in stages 2 and 3, but is outside the area of the attackers in stage 3. So the stairs can't be left out
of the mesh; the routes need a cost per team and stage where its soldiers leave the area. The team danger doesn't do it
(it weighs for 75 % of the lives and fades in a minute). A new census lists the shapes in the layer of the mode
(`combatAreas[].candidates`), which one belongs to which team and stage is still open.

**M0. Domination (XP2). Medium, M.**
- The zone of Factory's C has a single mesh point (capture radius 4 m, points 5 m apart): the census needs a point at
  the flag for small zones.
- Each level has two HQs per team of the same name; NavZones keeps the first in the mesh file. On XP2_Factory and
  XP2_Palace that is the one on the ground, on XP2_Office and XP2_Skybar the one high above the middle of the level.
  Which one the game uses is open.
- A third of the spawns land next to enemies (XP2_Office 34 %, XP2_Factory 31 %).
- Stuck spots: XP2_Office (-78, 4, -45), about 40 `zone_stuck`/`zone_force` a round, south of the connection blocked
  by hand; XP2_Factory (-22, 14, 4) about 100 `zone_stuck` and (-12, 14, -25) about 30.

**P16. MP_013 Rush: bots slide down the slope off paths 8 and 9. Low, M.** Stage 3, MCOMs 5/6: they walk straight back
to their waypoint 30 m away at the same height, traps of 30-55 s at (-10..15, 215, 0) and (-112, 225, -14). 0-6 a
round, more the longer stage 3 lasts.

**P9. Left after the rescan of all levels. Low, S-M each.** XP3_Valley Rush 3-4 `zone_stuck`/min, most at (-289, 151,
415). MP_Subway: the junction of path 23 at its first waypoint clips a pillar at (-97.7, 69.8, -123.3) (0-1 events a
round, drop it if the next run agrees). MP_017: bots on path 74 (boat/AAV to the beach) stand off the mesh for 30-70 s
at (-323, 66, 322).

**P13. Corners at the ends of obstacles. Low.** All layouts are cut with `navzones._center_corners`. Left on MP_Subway
conquest: bots that drift 1.5 m east of 387-614 into a structure at (-167.8, 65, -435.9), about 35 `zone_stuck`/
`zone_force` a round. Nothing more to get from this rule.

**P15. XP3_Desert conquest: a corner of the mesh under a parked vehicle. Low, S.** The Tunguska at spawn ru 1
(-815.5, 68.7, -148.4): the bots take no AA vehicle, it stays, and bots can walk into it. No event within 12 m in the
last round: drop it if the next round agrees.

**P18. MP_017 conquest large: bots stand at a vehicle spawn off the paths. Low, M.** At (-663, 68, 60), no mesh within
140 m: bots stand there for 30-70 s and skip through the waypoints without moving (`Bot:_ObstacleHandling`: a target
more than 1.5 m higher or lower sets the retry counter to its end at once). The closest waypoint (path 12, point 79) is
27.6 m away and 2.6 m higher. Likely cause: bots that get out of the vehicles stuck at their spawn at (-667, 67, 67)
stand there on foot, where the `SPAWN_PATH_RANGE` rule doesn't apply. Also on that layout: about 50
`zone_stuck`/`zone_force` a round at (-508, 68, 143).

## Code

**C5. `DisableRCONCommands` from the database is ignored. Low, S.** `RCONCommands:__init` reads it when the file is
loaded, before `SettingsManager:OnExtensionLoaded` reads the saved settings: only the value in `Config.lua` counts.
The same for `DisableUserInterface = false` saved over a `true` in `Config.lua` (the events are not subscribed).

**C6. `FunBotServer:OnBulletEntityCollision` looks the game settings up for every bullet of a bot. Low, S.**
`ResourceManager:GetSettings`, a cast and `MakeWritable` per collision: keep the instance. Measure it first
(`profile_functions`), it is not among the profiled functions.

**I3. Long `if/elseif` chains. Low, M.** `ChatCommands:Execute` (661 lines), `FunBotUIServer:_onBotEditorEvent` (320)
and `FunBotUIPathMenu:_OnPathMenuRequest` (779): a table of `{permission, handler}`; debug-only commands (`!car`,
`!caryaw`, `!cardiff`, `!weap`, `!dbg`, `!perks`, `!objectives`) behind `Registry.DEBUG`.

**T11. Size and structure. Low, L.** `GameDirector.lua` has about 4600 lines (objectives, vehicles, rush, capture the
flag, progress checks, spawn helpers): split it by these subjects. Longest functions: `Bot:UpdateNormalMovement` 468
lines, `GameDirector:OnEngineUpdate` 414, `VehicleMovement:UpdateNormalMovementVehicle` 342,
`BotSpawner:UpdateBotAmountAndTeam` 308 (four spawn modes with the same loop). Older ideas: inner classes for persona
and loadout in `Bot.lua`, own states for revive/repair/C4, weapon selection with reload, the gunship state, defib checks
that assume vanilla kits, Enter in `BotEditor.js`.

**T12. The language server is not part of CI. Low, M.** 131 warnings locally, most of them soldiers and actions the
server can't prove non-nil. Annotate or guard the real ones (`BotZoneMovement:_ZoneAction`, `BotMovement` 1071-1500,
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

**R1. `mod.db` is tracked, 57 MB, and changed by every server start. Medium, M.** It is in `.gitignore` and in the
index: 356 commits touch it, and the working copy always differs because the servers write their settings into it
(the release rule "drop `FB_Settings` / `FB_Config_Trace`" exists for that). Build it from `mapfiles/` and `navzones/`
in the release workflow, or add a script that writes the clean file into the index. `.git` takes 4.2 GB on disk with a
pack of 631 MB: `git gc` gets most of it back.

---

## Tasks, in order

| # | Task | Items | Why | Effort |
| --- | --- | --- | --- | --- |
| 1 | Own permission and a secret for the debug-bridge | X1 | RCON without a login | S |
| 2 | Small fixes: check NetEvent data, `DisableRCONCommands` | X2, C5 | cheap, each one tested by a round or a command | S |
| 3 | Send the `0xab404x` dumps to the VU developers | P7 | the most frequent crash, nothing more to find from the mod side | S |
| 4 | Rush: decide the factor (1.0 or 0.9), then the weak layouts (MP_018, XP5_003, XP3_Valley, MP_007) | P0 | rounds differ more than the factors | S, then L |
| 5 | One-way connections in the parts of the mesh, lint for drop-only areas | Z6 | 107 connections on 34 levels | M |
| 6 | XP4_FD stage 3: a cost per team where the routes leave the combat area | P17 | 20-25 wasted ways a minute in that stage | M |
| 7 | The ships of MP_017 and MP_018 (AAV landing, boats, deck) | P10 | the two levels with the weakest attack | M |
| 8 | Domination: point at the flag for small zones, the HQs, the stuck spots, spawns | M0 | all four XP2 levels, a third of the spawns next to enemies | M |
| 9 | Permissions by GUID | I4 | name spoofing; only matters on public servers with admins | M |
| 10 | `mod.db` out of the daily diff, `git gc` | R1 | every level commit costs up to 57 MB | M |
| 11 | Engineers in a vehicle get out and repair it | P11 | the one kit ability the bots never use on their own | M |
| 12 | Record the missing paths in game | P4, P5 | needs a player, 10 minutes per spot | S each |
| 13 | Tidy the small ones | T2-T10 | cleanup | S |
| 14 | The rest of the navigation leftovers as they show up in playtests | P9, P13, P15, P16, P18, P8 | each a few bots a round | S-M each |
| 15 | Split `GameDirector`, command tables, language server in CI | T11, I3, T12 | maintenance, no change for players | L |
| 16 | Features: the far flag in conquest, grenades, capture the flag, Scavenger | G1, P12, CTF, M1 | after the above | L |
