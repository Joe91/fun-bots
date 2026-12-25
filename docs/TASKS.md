# Tasks

What is being worked on, in order. Details of the open items: [REVIEW_FINDINGS.md](REVIEW_FINDINGS.md).

## Where we are (2026-12-25)

- Everything is on the branch `tasks`, committed. The last push is `v3.7.0-dev2`; the commits after it (bots back onto their
  way, open Conquest meshes, straight ways) are only local. The version in the repository already says dev3.
- Conquest Large: 10 levels are on an open mesh, 6 stay on the old one after comparison, XP1_002 and XP3_Shield are
  undecided, XP3_Alborz, XP3_Desert and XP3_Valley have no wide scan yet.
- Nothing is half done in the code. Parked branches are listed below.

Next, in this order:

1. Play a round or two yourself on an open Conquest level (MP_018, XP5_002, XP5_003): so far only bots played there, not
   tested with a real player who watches how they walk.
2. If it looks good: release dev3 (`dev` to the state of `tasks`, tag `v3.7.0-dev3`, push both; the tag publishes to VUMM).
   Check before: `DEBUG_BRIDGE` and `USE_SERVER_RAYCASTS` false, no table `FB_Settings` in `mod.db`.
3. The rest of Conquest Large (list below), then Conquest Small and Assault on open meshes, level by level: scan, build, compare, keep or restore. The commands are in the
   [README of the debug-server](../tools/debug-server/README.md), "A mesh over open ground". Mind the size of `mod.db`: 91 MB, GitHub refuses files over 100 MB, and an open mesh
   adds about half a MB (see "Later").
4. The rest of the list below.

The tools for the comparison rounds and the meshes that weren't taken over are only on this computer, in
`tools/debug-server/census/scratch_tools/2026-12-25` (not in git, start with its README.md).

**One mesh per map** (branch `shared-mesh`, from `tasks`, local): done for MP_018 as a trial, plays like the separate meshes
(48 rounds and what they showed: see "Done"). Open: whether the other 28 maps follow. A third less mesh data on
MP_018, all maps would bring `mod.db` from 91 to about 70 MB. Per map: build (5 min, 3 GB of memory, the XP5 maps need
about three times that: to be reduced first), check every mode, `census learn --free`, build again, comparison rounds.

## To do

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
- [ ] Capture the Flag XP5_002 and XP5_003: 0 to 2 flags are picked up a round, up to 760 m on foot, nobody drives there
- [ ] MP_017 Rush: a road is missing (`census autoroads`)
- [ ] Rank all layouts by how well the bots get around (59 of 106 done), repair the worst spots with bot-recorded paths
- [ ] MP_017 Conquest: bots fall into a pit at D (-499, 68, 151), the mesh has no way out of it
- [ ] Tank Superiority XP3_Alborz: the exit of the RU base jams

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
  roads: 9 of 152 trips reached the flag, XP5_001 fell from 14-18 flag events a round to none.

## Later

- `mod.db` out of the normal commits (R1): stays in for now (2026-12-23), `tools/build_mod_db.py` is ready for it. It gets
  necessary soon: 81 MB on 2026-12-24, 91 MB a day later, 100 MB is the limit of GitHub.

## Done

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
- [x] Debug-bridge: own permission (`DebugBridge`), commands only with the secret of the debug-server (X1)
- [x] Drivers and helicopters wait for a real player who runs for the vehicle, bots leave them the empty ones (tested
      with bots as stand-in, not yet with a real player)
- [x] Deathmatch: bots walk along the recorded paths of a mesh, all TDM, SDM and Gun Master levels (not the co-op and
      single-player maps, they need an extra mod)
- [x] Bots pull the sight back against recoil and spread
- [x] Helicopters see thin towers and back off when they hang on something
