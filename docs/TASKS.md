# Tasks

What is being worked on, in order. Details of the open items: [REVIEW_FINDINGS.md](REVIEW_FINDINGS.md).

## To do

- [ ] Conquest Large on open meshes (`census run --arena`): the other levels, then Conquest Small and Assault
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
- Conquest Large on an open mesh on XP4_Quake: three times as often stuck, fewer captures (3 pairs).
- Danger of a death reaches 20 m instead of 6 m on open ground: no better on XP3_Valley and XP5_003 Rush.
- Capture the Flag: soldiers on lanes to the side of the direct way: no pickup on XP5_002 and XP5_004. Vehicles over new
  roads: 9 of 152 trips reached the flag, XP5_001 fell from 14-18 flag events a round to none.

## Later

- `mod.db` out of the normal commits (R1): stays in for now (2026-12-23), `tools/build_mod_db.py` is ready for it.

## Done

- [x] Conquest Large on an open mesh: MP_001, MP_003, MP_011, MP_013, MP_017, MP_Subway, XP5_001, XP5_003 (2 to 3 pairs each: as
      many captures, 4 to 22 % of the way on paths instead of 9 to 54 %; a little more often stuck, except MP_017)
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
