# Tasks

What is being worked on, in order. Details of the open items: [REVIEW_FINDINGS.md](REVIEW_FINDINGS.md).

## Where we are (2026-12-30)

- All 29 maps have one mesh for all their modes (`navzones/shared`), built by the tools alone, nothing set by hand. `dev` is
  ahead of `v3.7.0-dev5` (no version for it yet): narrow stairs, ways into closed rooms, no ways into traps, Rush MCOMs in
  rooms, connections learned from 650 rounds, stairs walked again.
- In dev5: the vehicles (free driving over the mesh, roads driven by bots, places they got stuck at learned from rounds),
  driving in Capture the Flag, and the fix for disappearing weapons (#390).
- Played against the meshes from before (15 map and mode combinations, one to five rounds of 8 minutes each, sum of the averages):
  stuck 673 against 671 times per 10 minutes, 16.5 against 18.4 MCOMs, 60 against 60 captures. About as good, not better.
- Metro Rush: stuck 41 and 34 times against 33 and 10, MCOMs 3 and 2 against 3 and 3. Its old mesh probably had corrections
  made by hand.
- Five connections on XP3_Alborz, XP3_Shield and XP5_003 are blocked in the game and still in their meshes (found by the last check,
  not built again).
- In dev4: the walking test on all 29 maps, two rounds. Stuck per pass on the ways with something close
  beside them 479, before 2,603 (24,000 ways). Rounds of 8 minutes, three each on MP_007 Rush, MP_012 and XP5_004 Conquest
  Large, XP3_Shield Rush: stuck 92 against 142 times per 10 minutes, kills equal, MCOMs 4.1 against 5.4.
- Rush with attackers only, twice as fast (`walk/attack.py` in the folder of the rounds below), 50 layouts: attackers win all
  50, with dev3 43 of 48 (one round each, MP_011 and MP_Subway Rush four of four).
- Nothing is half done in the code. Parked branches are listed below.

Next, in this order:

1. **Walking test** (`census/tour.py`, README of the debug-server): all bots walk every connection in both directions, the same
   every time. In dev4. State on the Close Quarters maps (XP2_Factory, XP2_Office, XP2_Palace, XP2_Skybar):
   - 55 failures per walk with dev3, now 13 to 15 of about 4,800, without leaving valid connections out (a build before had 8 to
     12, but had dropped passages the bots can use). MP_Subway Rush: 25 before, 15 after one round, of 7,471; one valid way lost.
   - What brought it: a stuck bot tells what it stands in front of, the next build leads around it. And a soldier needs 0.4 m to
     each side, not 0.3. Exact lines through doors (`census/fit.py`) add a little (14 instead of 18).
   - Real rounds, 12 each on the four small maps: stuck 61 against 154 times per 10 minutes, blocked by others 18 against 35,
     kills equal.
   - [x] One way at drops (304 of them in dev3 are used both ways, on 105 layouts: fixed by the next build of all maps), breaking
     glass with the knife, spawns in closed rooms, failures of the walks into the build
   - [x] Frames of panes that stay when the glass is gone: 11 failures per walk now, was 15 (Skybar none left that repeats)
   - [ ] The glass door of XP2_Office at (-41, 1, -29) and the pane at (-36, 6, -28): bots don't get them open
   - [ ] Steep steps on recorded paths where a person jumped (most of what is left on Metro)
   - [x] All other maps
   - [x] MP_Subway Rush, MCOM 7: in through a boarded window (`census/walked/MP_Subway.json`). The boards only break in a running
     round, not before it starts
   - [ ] Ways that work in one direction only are dropped in both when they lead past an obstacle (`tour.walked_ways`): most of
     the 48 of 2 million valid ones that got lost
   - [ ] Stairs of XP1_001 Squad Deathmatch at (-194, 162, 60): bots get stuck, the floor above is left out
   - [ ] Squad Rush: attackers get stuck at the way out of their base on XP5_004 (-946, 141, -828) and MP_001
   - [x] `census lint` finds MCOMs the ways end too far from (`mcom-far`). Two stood in rooms with a glass front: XP1_001 Rush
     MCOM 2 (attackers alone: armed after 47 s, was 229 s) and XP1_002 Rush MCOM 6 (they got in there before as well)
   - [x] Ways into closed rooms behind glass or boards found by rays on all maps, kept where bots walked them in and out: 15 on
     MP_001, MP_011, MP_012, XP1_001, XP2_Office and XP5_004. In rounds they are rarely used so far
   - [ ] The scripts for it (`closedrooms`, `fronts`, `entries`, `waystour`) are only on this computer: as a command of the census
   - [x] Narrow stairs: bots ran beside them or fell off the side. The way begins at their foot, they walk up: 49 instead of 75
     failures in 2,020 walks on seven maps, XP1_003 Squad Rush 2 instead of 14
   - [x] No connections into places bots don't get out of (XP5_001 Rush, a hall with 41 points)
   - [x] Stairs and ramps left out or one way only because bots got stuck there before that, walked again: of 260, 171 work both
     ways and 42 one way, back in the meshes. Six maps, one round each: stuck 40 against 39 times per 10 minutes, no gain shown
   - [ ] The rest of them: seven layouts didn't load or stopped, their entries stay blocked (`check_overrides.json`)
   - [x] XP3_Desert Squad Rush: only two roads led to the MCOM, attackers died on them. Now the open ground between is in the
     mesh: first MCOM destroyed in 3 of 4 rounds, before in none of 3
   - [ ] The other 24 Squad Rush layouts the same way (`census run --arena --arena-fill 100`, 1 to 2 minutes each, then build
     and compare). XP3_Alborz tried: armed in 1 of 4 rounds, before in none of 3, but stuck 38 to 102 times per 10 minutes
     instead of about 20. First let it learn from rounds
   - [ ] XP3_Desert Team Deathmatch: no bot spawns, also before this
   - [ ] Lines: straight across the map at equal distances, for ground, ways and breakable things the mesh misses (walking its
     connections never meets them). First rays, then bots only where the rays found something
   - [ ] Crowds: groups of 4 to 8 that meet on stairs, in doors and on narrow ways
   - [x] A number for how natural it looks (`natural.py`, only on this computer), 15 rounds: soldiers walk 1.07 to 1.18 m per metre
     of way, 0 to 3 % of the time in single file. They turn back 1 to 7 times in 10 minutes, mostly between two places in a
     zone they hold; on the way it is rare
2. Play a round or two yourself on an open level (MP_018, XP5_002, XP5_003): so far only bots played there.
3. Metro Rush: find what the old mesh did better, as a rule for the tools.
4. XP5_004 Rush, MCOM 4: bots going up and down meet on stairs 1.5 m wide at (-918, 150, -906).
5. MP_013 Squad Rush, second stage: bots queue at the railing they jump down from (14, 618, -132) and on the footbridge one
   soldier wide at (19, 219, 85): 280 to 330 times stuck per 10 minutes. The same places are in the old mesh.
6. The list below.

To make the meshes better with new rounds: play and record, `census learn --level <Level> recordings.. --write`, `census shared
<Level> --write`, then `census lint`. The commands are in the [README of the debug-server](../tools/debug-server/README.md). The
tools for the comparison rounds are only on this computer, in `tools/debug-server/census/scratch_tools/2026-12-25` (not in git).

## To do

Vehicles, from 25 rounds with dev4 (all Conquest Large levels with vehicles and Tank Superiority):

- [x] Jets: rocket pods at ground vehicles, 5 m beside the target (they scatter by 0.7 degrees). 240 health per minute of
      attacks, a tank has 1000: little effect. The gun of the fighters doesn't scratch armor, the heat seekers were no gain
- [x] Jets: no target 63 % of the time. Three quarters of that is the way out after an attack to line up for the next one,
      hardly ever is there nothing to attack. Stays that way
- [x] Helicopters: rockets 4 m beside the target, 13 to 18 m before. More damage not shown (6 rounds)
- [ ] Helicopters: one Stinger takes 72 % of the health, then they burn down. Their flares work: 5 of 6 hits
      came within 10 seconds of another missile, while they reload (one round of XP5_002, event `missile`)
- [x] Helicopters without a target 42 to 56 % of the time: no enemy vehicle within 350 m nearly always (they shoot up to 375 m)
- [x] Tank Superiority: tanks drove back and forth at the flag. They went to another point every 3 to 8 seconds, now every 12 to 30 at
      an own flag, rather to one in front. And nothing held a standing vehicle, it backed off and rolled down the hill: held by
      throttle and brake now. Turns 2.6 to 4.4 a minute, before 5.5 to 8.6 (three rounds each)
- [x] Tank Superiority: tanks wait at the base (XP3_Shield): for their crew, 26 seconds at most. Stays that way
- [x] Boats on the shore of MP_017: a short water path to the beach west, nobody gets back into a boat at its landing
- [x] Vehicles left the road in bends and when they turned round, and got stuck beside it: corners no longer cut, brakes before
      bends, paths moved off edges (width measured with rays on all levels), three blocked links out. 15 rounds of 7 minutes:
      more than 3 m off the path in bends 3 to 7 % of the time instead of 9 to 12 %, stuck 5.4 instead of 7.0 times per 100
      minutes, 5 % slower
- [x] Vehicles drive freely over the mesh to their objective on every second trip, where it leads there (nine open Conquest maps,
      vehicle-meshes of their own for MP_007, XP3_Shield and XP5_004: `census vehicles`). 19 rounds with half of the drivers
      free: stuck 5.6 times per 100 minutes, on the roads 7.5, as many trips reach the objective. Final state on eight Conquest
      maps, one round each, against dev4: 39 trips per 100 minutes reach the objective instead of 32, stuck 7.2 instead of 8.4
- [x] Vehicle-meshes of the whole area for MP_012 and XP1_002: free drivers got stuck 6 times in 177 minutes, on the roads 7
      times in 173 (three rounds each). They reached the objective less often, 28 trips per 100 minutes against 38
- [x] The same for XP4_FD and XP4_Parl, dropped: 16 times stuck in 80 minutes. Cracks 2 m deep run beside the drivable ground, the
      vehicles slide in and don't get out. The scans are in `census/vehicles/rejected` (only on this computer)
- [x] The same for XP3_Valley: free drivers stuck 6 times in 192 minutes, on the roads 3 times in 174, 21 against 22 trips per 100
      minutes reach the objective (four rounds)
- [x] The same for XP3_Alborz and XP3_Desert: free drivers stuck 2 times in 174 minutes, on the roads once in 180, 22 against 18 trips
      per 100 minutes reach the objective (two rounds each). XP4_Quake's scan gives no mesh
- [x] The same for XP1_003 and XP1_004, the two maps where vehicles got stuck most, 10 to 25 times per 100 minutes: now 4 times
      (nine rounds). Free drivers stuck 12 times in 222 minutes, on the roads 13 times in 290, 33 against 22 trips per 100
      minutes reach the objective. The small layouts use the scan of the large one
- [x] The skid loader swung from side to side while it steered (1.6 m/s): damped now, 3.3 m/s, stuck 3 times in 38 minutes
      instead of 33 times in 51
- [x] A fifth of the "stuck" vehicles (62 of 275) were at their objective and drove up and down there; they were left and burnt
      down. The clock starts again there now, and who is there leaves the vehicle for the next one. Eight maps: 9 instead of
      15 stuck, 152 against 146 trips reach the objective
- [x] Junctions: drivers braked for the bends of their own road only and came to the next one with 9 m/s (up to 22), past it and
      behind the obstacle there. They look ahead along their route now: 5 m/s at sharp turns, 9 instead of 12 to 22 % end up more
      than 8 m off the road. And a point beside the vehicle only counts as reached once it is past it. Eight maps: as many
      trips and stuck vehicles as before
- [x] XP1_004 Conquest Assault Small: the AAV went for the start of a new road behind a wall. It has its own road now, recorded
      from a good drive through the lake (4 of 4 get to flag C). Stuck 5 instead of 25 times per 100 minutes there, all changes
      together
- [x] Crews that give up left an undamaged vehicle in the middle of the road for minutes, one in five had the next driver stuck
      beside it. It burns down after 15 seconds now: 11 left in eight rounds, all gone after 9 to 36 seconds, nobody stuck there
- [x] What the drivers did before they got stuck (162 times): half pushed on straight to a point far away, a quarter were tanks
      standing in a fight. Now back onto the mesh or off the road over it, the time in a fight counts a quarter. Eight Conquest
      rounds: stuck 3.3 instead of 6.5 times per 100 minutes, 36 instead of 34 trips per 100 minutes reach the objective
- [x] Slopes: with the nose up by 17 degrees or more tanks hardly move, two thirds of the time slower than 1 m/s. Up there a
      connection counts longer now. And a driver that gave up on the mesh went to the start of a road up to 390 m away instead
      of the road beside it
- [x] MP_017 Rush: boats stuck at the landings, 14 times in one round. The paths ended there without an "exit", the driver sat in
      the boat until it counted as stuck. 13 ends on five layouts have one now, all crews get out at once (`boat-end` in
      `census lint`)
- [ ] MP_017 Rush: the new road wasn't used in a round yet (it is behind the second stage, the rounds ended before)
- [ ] XP5_004 Rush, not urgent: a road from (-1271, 128, -942) to (-1253, 123, -983). The tank gets through, the light vehicle
      leaves the combat area. The stages are connected over other roads, bots use them
- [x] XP4_Quake: the crack in the road at (-105, 16). The road is good, 4 of 4 drives over it, 2 of 8 over three other lines beside
      it. The vehicles stuck there had left it, see the next one
- [x] Places where vehicles got stuck in round after round (196 rounds, `spots.py`): the drivers were at points of the road they
      never reached. At full throttle against an obstacle a point six times as far away counted as reached, and after a turn
      onto another road they drove too far they went through its points one by one. Eight levels, one round each: 151 instead
      of 125 trips reach the objective, stuck 18 instead of 20 times
- [x] Long links: 76 links between roads were longer than 25 m (up to 93 m, XP5_002), the driver headed straight for the other end.
      `census autoroads` leaves out the ones the roads lead around, bots drove a road for the others (14 levels). Not in Tank
      Superiority
- [ ] MP_003 Rush: the link 3:8 to 14:3 stays, no vehicle got through beside it
- [x] Vehicles that got stuck where they spawn (59 of 730): something stands between them and the road, 41 such places on 17 layouts.
      `census autoroads` lets a bot try it straight, and drives a road round it if that fails: about half got there straight, three
      places have no way (MP_003 Rush T-90, XP1_004 Rush Tunguska, MP_018 Rush LAV-25). XP1_004 Conquest Assault Small: stuck 25
      instead of 32 times per 100 minutes. The skid loader on XP1_003 still gets stuck near its spawn, less often
- [x] A fifth of the stuck vehicles had just turned round there (41 of 205): past their objective drivers turned at every 6th
      point of the road, on MP_013 always in a gap 5 m wide. They look for room first now. Eight maps, one round each: stuck
      after a turn 2 instead of 5 times, but 15 against 16 in all, as many trips reach the objective
- [x] Four of the new roads out of a spawn were a detour round a vehicle parked beside it (MP_013 two, MP_018, XP1_004): 61
      instead of 31 seconds until a Vodnik was 40 m away. They are gone, and such a vehicle is no obstacle for `census autoroads`
      any more. The other new roads are as fast as the old ones or faster
- [x] `census vehicles --learn`: places on the mesh where vehicles got stuck in several rounds are left out of it, in all modes of
      the level: 12 places on 6 levels (`census/vehicle_spots.json`). Seven rounds: nobody stuck there any more, in all as before
- [x] Tanks on steep slopes: 43 % of them aren't up a slope of 0.4 (metres per metre) or more after 15 seconds, light vehicles nearly
      always are (216 rounds, `climb.py`). Such connections count up to 36 times as long now, and tanks keep to the road if the way
      over the mesh leads up one. XP3_Valley, four rounds with and four without: stuck 5 instead of 15 times, as many trips
- [x] XP1_004 Rush: the AAV slid down the bank at its spawn in 5 of 15 starts, turning to the first point of the road beside it. The
      road starts two points farther on now
- [x] XP1_004 Conquest Assault Small: two junctions of a removed road were left in the mesh, 600 m from their point, on the road of
      the AAV. `census lint` finds those now (`far-junction`)
- [x] XP1_004 Rush: the Tunguska and the AAV at (347, 107, -46) didn't get to their road. A road south through the valley now, no
      steep climbs, driven by a bot
- [x] Circles at the start (5 % of the starts): drivers wait up to 3 seconds for an objective, then go for the farthest point of
      their route they can get to without one, or back up first. XP5_002: 1 to 2 in 100 starts, before 9
- [x] Drivers lost their objective on the way (34 times per 100 minutes, now 1): a bot without one took their place. Bots on foot
      still do. Holding them as well: fewer captures on XP3_Valley (11.5 a round instead of 15)
- [x] XP3_Valley: circles at the start (5 %), the roads of the RU base lead back past the spawn. The route search counts metres
      (before: waypoints) and turns now, and knows which way the vehicle is heading: 1 in 133 starts, before 18 in 321. XP5_001:
      1.4 instead of 1.6 m driven per metre closer to the objective, four other maps as before
- [x] Drivers picked niches at a flag as their goal and didn't get out again (XP5_002 at D and F, in most rounds): a quarter of the
      points in the zones of all maps are such dead ends (1,096 of 3,911). They choose the others now
- [x] M1128, T-90A, LAV-AD, BMP-2M and Tunguska roll back down on slopes of 0.25 to 0.35 (10 to 35 % don't get up in 15 seconds, 476
      rounds, `climb2.py`): they keep to the road there, as the M1 Abrams above 0.33 (`Climb` in VehicleData.lua)
- [x] BMP-2M, LAV-25, AAV and Vodnik never turned round at their objective but drove on to the end of the road, and never left the
      road: left out as amphibious vehicles
- [x] Tanks took 20 m to turn round, also at full throttle while they shot, off the road and down the slope: tracked vehicles
      turn on the spot (M1 Abrams 9 to 15 m, BMP-2M 10 to 13 m before 34)
- [x] Tanks steered round empty dirt bikes, for half a minute at a flag: a quarter of all detours, 7 of 10 vehicles that got
      stuck at one. They push them aside
- [x] Tanks were led up steep roads that were only ever driven downhill (XP3_Valley Tank Superiority: 15 of 21 didn't get up). Such
      metres count five times now: 1 tank stuck in 217 minutes, before 10 in 105
- [x] Short connections between the roads, found and driven by the tools (`census autoroads --shortcuts`): 42 new roads of 10 to
      45 m that save 100 m or more. Used in few drives, no change in the average
- [x] Tanks turned the wrong way on slopes and slid down sideways when they turned on the spot (XP3_Alborz, MP_012): on the
      brake they steer the other way round, as in reverse. 62 of 62 pass the place on XP3_Alborz in 4 to 15 s, before up to
      47 s; they turn in 6 instead of 23 m while they shoot
- [ ] Places where vehicles still get stuck (`spots.py`, how they pass there: `gate.py`, `cleanline.py`, only on this computer):
      XP3_Alborz (635, 428, 339), (511, 438, 243), (660, 522, 5), XP5_002 (-2053, 49, -75), (-1886, 50, 172)
- [x] Fire extinguisher for the tank destroyers (half of the crews, they had no smoke): 25 % of the health back, 18 of 31 saved
      against 12 of 23. No effect in main battle tanks, AA and attack helicopters; the scouts keep their flares

Other:

- [ ] Conquest Large on XP1_002 and XP3_Shield: decide on the open mesh with two more pairs each. So far, open against old, two
      pairs: XP1_002 16 captures against 23, 49 times stuck against 67; XP3_Shield 21 against 21, 74 against 48; half as much
      of the way on paths on both. The rounds are prepared: `bash night/rounds.sh` in the folder above, about 30 minutes
- [ ] Conquest Small and Assault on open meshes (`census run --arena`)
- [ ] Conquest Large on an open mesh, second try on XP4_Parl and XP5_004: some places have no other way and need a recorded
      path first. XP4_Parl: (-446, 68, 144) to (-449, 68, 132), (-406, 65, 101) to (-407, 65, 96), (-280, 68, -84) to
      (-277, 68, -79). XP5_004: (-916, 144, -922) to (-911, 146, -922)
- [ ] Conquest Large on XP3_Desert and XP3_Valley: scan, build, compare
- [ ] Conquest Large on XP3_Alborz: the scan along the paths wasn't done after 57 minutes (tried twice), needs a smaller
      `--arena-radius`
- [ ] MP_017 Conquest: the server crashes in about one of eight rounds 84 to 134 s after the start (engine, 0xab404x).
      Not the aircraft, not the RHIB boat; none in 12 rounds without any vehicle
- [ ] `census learn` over recorded rounds of the other modes (Conquest Large done), repair the spots without another way (MP_007 Rush: two, MP_003 Rush: one)
- [x] Capture the Flag XP5_002 and XP5_003: 0 to 4 flags picked up a round, nobody drove there. They drive since dev5: 5 a round
- [x] Missing roads made by bots: MP_017, XP5_002 and XP5_003 Rush, XP4_Rubble Conquest Assault Small; 14 links between roads
      that touch (XP3_Valley, XP4_Parl, XP5_001, XP5_004 Rush). `census autoroads` also plans over the vehicle-mesh now
- [ ] Rank all layouts by how well the bots get around (59 of 106 done), repair the worst spots with bot-recorded paths
- [ ] MP_017 Conquest: bots fall into a pit at D (-499, 68, 151), the mesh has no way out of it
- [x] Tank Superiority XP3_Alborz: the exit of the RU base jams. The second T-90 got stuck in 6 of 7 rounds: of a road only every
      tenth point was looked at, the one 6 m away wasn't found and the tank went over a scrap of the mesh

## Tried, not taken over

- Conquest: half of the bots go around the other flags to the far ones (G1). No more captures there; the code is on the
  branch `conquest-flanks`.
- Rush: attackers wait for each other before the MCOM (branch `rush-gather`).
- Rush: attackers avoid the paths where their team was killed lately (branch `rush-routes`).
- Half a team takes the same route: a little closer together, twice as often in the tracks of each other, no more MCOMs.
- Rush on a wide mesh on the other levels, no better than the old one: XP1_002, XP1_003, XP1_004, XP3_Alborz, XP4_FD,
  XP4_Quake, XP4_Rubble, XP5_004, MP_001, MP_011, MP_013, MP_Subway (1 to 3 pairs each).
- The ground between the paths into the wide Rush meshes (`--arena-fill 100`): no better on MP_007, XP3_Shield, XP5_002
  and XP5_003 (it is in on XP3_Valley and XP3_Desert).
- Conquest Large on an open mesh: MP_007, MP_012 and XP4_FD (twice as often stuck, fewer captures), XP4_Parl (fewer captures),
  XP5_004 (half again as often stuck), XP4_Quake (fewer captures, also after a new scan); 2 to 4 pairs each. A new scan of
  MP_Subway: twice as often stuck as the open mesh in use.
- Narrow connections of the mesh count as longer: 585 times stuck against 621 in 22 pairs, may be chance (p 0.49). The code
  is on the branch `nav-narrow`.
- Danger of a death reaches 20 m instead of 6 m on open ground: no better on XP3_Valley and XP5_003 Rush.
- Capture the Flag: soldiers on lanes to the side of the direct way: no pickup on XP5_002 and XP5_004. Vehicles over new
  roads: 9 of 152 trips reached the flag, XP5_001 fell from 14-18 flag events a round to none. Over a mesh of their own it
  works, see Done.

## Later

- `mod.db` out of the normal commits (R1): stays in for now (2026-12-23), `tools/build_mod_db.py` is ready for it. 73 MB
  on 2026-12-26 (91 MB before the shared meshes), 100 MB is the limit of GitHub.

## Done

- [x] Vehicles in Capture the Flag (2026-12-29): they drive over the mesh up to the flag, one of the crew gets out 10 m from it and
      takes it, the driver covers. 6.9 flags picked up a round (11 rounds), on foot 7.0 (8 rounds); without getting out 4.9
- [x] One mesh per map for all 29 maps (2026-12-26): `mod.db` 73 instead of 90 MB. What made the first builds worse, now rules
      of the tools: the ground measured once for all modes, gaps in walls only one ray saw, dead ends inside MCOM zones,
      winding connections judged in the wrong place, and ways that were gone in one mode (B to C on XP2_Factory: half
      as many captures)
- [x] `census learn --level`: all rounds of all modes of a map together, on whatever mesh they were played
- [x] One mesh for all modes of MP_018 (2026-12-25): 9,500 points for 7 modes instead of about 19,700, 1.6 instead of 2.5 MB. The first
      version was worse in Rush: the check called the gangways of the attackers' ship blocked, more bots stranded there. With the
      proven points of the old mesh and `census learn --free` it is even (three pairs, stuck 15/9/6 against 14/14/11, MCOMs
      2/1/1 against 1/1/1). Loading takes 0.1-0.15 s longer. Gun Master not played (needs another mod).
- [x] Conquest Large on an open mesh: MP_001, MP_003, MP_011, MP_013, MP_017, MP_018, MP_Subway, XP5_001, XP5_002, XP5_003
      (2 to 3 pairs each: about as many captures, 0 to 22 % of the way on paths instead of 9 to 54 %; some a little more
      often stuck)
- [x] Census: a wide Conquest mesh covers the combat areas of both teams (the exits of one base were strips of 4 m on 9 levels)
- [x] Connections of the mesh with corners count as longer (`NAV_CORNERS`): a fifth less stuck on foot in 9 Conquest pairs,
      no difference in 4 Rush pairs
- [x] Bots back onto their way when they are beside the free ground of the mesh, on the ground after a vehicle before they
      choose a way (`ZONE_BACK_ON_WAY`): 104 times stuck on foot in 6 Conquest rounds, 303 without
- [x] `census learn`: places where bots get stuck round after round, from recordings (4 layouts so far, 35-40 % less stuck)
- [x] `census learn` finds barriers: stuck at two places next to each other and nobody got across between them, all
      connections over it are left out after two rounds (the edges of the runway on XP5_004)
- [x] Soldiers walk in lanes as wide as the free ground, not in the tracks of each other (all meshes measured)
- [x] Rush on a wide mesh: MP_003, MP_007, MP_012, MP_017, MP_018, XP1_001, XP3_Shield, XP4_Parl, XP5_001, XP5_002, XP5_003, XP3_Valley and
      XP3_Desert (these two with the ground between the paths)
- [x] Rush: half of the defenders stay at the first destroyed MCOM of a stage, attackers guard an armed one (12 pairs:
      25 MCOMs against 12). The last MCOM fell within half a minute after the first one or held to the end
- [x] Rush: half of the bots on the ground of the recorded paths, half straight on (MP_007: 5 MCOMs in 4 rounds, 1 in 4
      without)
- [x] Routes measured in the background (longest hitch 218 -> about 60-100 ms)
- [x] Vehicles take the shortest way over the roads to their objective; crossings linked on all Conquest and Tank
      Superiority levels, the stages in Rush; new roads for MP_007, XP1_004 and XP4_Rubble (`census autoroads`)
- [x] Capture the Flag: both carriers at their stands: after 45 s all mates go for their own flag (standoffs up to 218 s
      before; at most 91 s with the rule forced on in a test round)
- [x] Capture the Flag: the team no longer follows its flag carrier to the own stand and blocks it (longest wait there 80 s
      in 8 rounds, 177-266 s in the bad ones before; about as many scores)
- [x] Capture the Flag: spawn on the squad mate closest to the enemy flag (XP5_001: 2 scores against 0 in one pair)
- [x] Capture the Flag: mesh of the whole area, flag of a revived carrier, both flags away
- [x] Tank Superiority XP3_Alborz: a second way out of the US base
- [x] Engineers get out and repair their own tank or IFV when it is calm (P11)
- [x] Burning tanks: crews burned with them, the fire counted as hits and with a target nobody looked at the damage. Tank
      Superiority, four rounds of 8 minutes: 74 repairs against 4, 47 against 108 tanks lost with their crew.
      Conquest Large, six rounds: 50 against 0, 13 against 40
- [x] Debug-bridge: own permission (`DebugBridge`), commands only with the secret of the debug-server (X1)
- [x] Drivers and helicopters wait for a real player who runs for the vehicle, bots leave them the empty ones (tested
      with bots as stand-in, not yet with a real player)
- [x] Deathmatch: bots walk along the recorded paths of a mesh, all TDM, SDM and Gun Master levels (not the co-op and
      single-player maps, they need an extra mod)
- [x] Bots pull the sight back against recoil and spread
- [x] Helicopters see thin towers and back off when they hang on something
