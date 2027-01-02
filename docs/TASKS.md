# Tasks

What is being worked on. Details of older open items: [REVIEW_FINDINGS.md](REVIEW_FINDINGS.md). How it was measured is in the git
history of this file (until 2026-12-30).

## Where we are (2026-12-31)

- `V3.7.0-RC1` is out (master, VUMM beta). Until 3.7.0 only fixes. Nothing is half done in the code.
- All 29 maps have one mesh for all their modes (`navzones/shared`), built by the tools alone.
- Report on dev5, "bots freeze all the time in Rush": not reproduced with 64 bots on 12 Rush maps, nor with a real client. Found on the
  way: attackers waited on their ship (MP_017), too small teams (#389), long searches for ways on the big maps.

## Before the release

- [ ] Play a round or two yourself on an open level (MP_018, XP5_002, XP5_003): so far only bots played there
- [x] Compared with v3.6.0 the bot update takes 7 to 30 % more time on the server, single frames up to 325 ms on XP5_001 Conquest
      Large. Searches for ways take half the time now (landmarks), the longest frames there 60 instead of 80 ms
- [x] Pauses of the garbage collector: about one per second in dev6, now it works in small steps, one per frame. Meshes take half
      the memory. The client needs no change
- [x] The reporter of the freezes meant MP_001 Rush: a barrier in a doorway that is only there in Rush, and attackers that walked
      through every spawn area

## To do: soldiers and meshes

- [ ] Wide mesh for all modes of all maps: outline, one scan, ways over barriers, walks (see the README of the debug-server). Done:
      MP_001, MP_003, MP_007, MP_011, MP_012, MP_013, MP_017, MP_018, MP_Subway, XP1_001 - XP1_004, XP3_Shield, XP3_Valley, XP4_FD,
      XP4_Parl, XP4_Quake, XP4_Rubble, XP5_001, XP5_002, XP5_004, XP2_Factory. A map goes in when its rounds are at least as good as on the mesh before
- [ ] Crowds: groups of 4 to 8 that meet on stairs, in doors and on narrow ways. XP5_004 Rush MCOM 4 (-918, 150, -906), MP_013 Squad
      Rush second stage (14, 618, -132), up to 29 of 32, and (19, 219, 85), XP1_003 Squad Rush (294, 90, -108), MP_011 Squad Rush
      (54, 12, 132), MP_003 Team Deathmatch door (-374, 258, -323), MP_012 Squad Rush door (-74, 126, -131),
      MP_018 Squad Rush (-440, 96, 186), XP5_001 Squad Rush (-114, 120, 90), MP_017 Team
      Deathmatch stairs (-350, 68, 316): up to 14 bots, they spawn in the dead end below
- [ ] Capture the Flag: up to 15 bots stand around their own flag while it lies on the ground (80 s, touching it does nothing).
      A few are enough (`GameDirector:_FlagAssigns`)
- [ ] MP_013 Rush, second stage: the small entrance (8, 627, -240) still jams in some rounds, they climb over it in two steps
- [ ] MP_001 Rush, not urgent: with a real client among the attackers the first stage held in 5 of 5 rounds (dev6 too), with bots only it
      falls in about 7 of 10. With one bot more for the attackers it fell in 2 of 3. Too few rounds to tell why
- [ ] Metro Rush: find what the old mesh did better, as a rule for the tools
- [ ] Steep steps on recorded paths where a person jumped (most of what is left on Metro)
- [ ] Ways that work in one direction only are dropped in both when they lead past an obstacle (`tour.walked_ways`)
- [ ] Walks over straight lines across the map, for ground, ways and breakable things the mesh misses
- [ ] The scripts for closed rooms (`closedrooms`, `fronts`, `entries`, `waystour`) as a command of the census
- [ ] Stairs that weren't walked again: seven layouts didn't load or stopped (`check_overrides.json`)
- [ ] Single places: XP2_Office glass door (-41, 1, -29) and pane (-36, 6, -28), XP1_001 Squad Deathmatch stairs (-194, 162, 60), Squad
      Rush MP_001, MP_017 Conquest pit at D (-499, 68, 151)
- [ ] `census learn` over recorded rounds of the modes other than Conquest Large

## To do: vehicles

- [ ] Places where they still get stuck: XP3_Alborz (635, 428, 339), (511, 438, 243), (660, 522, 5), XP5_002 (-2053, 49, -75),
      (-1886, 50, 172), MP_003 Rush link 3:8 to 14:3
- [ ] Helicopters: one Stinger takes 72 % of the health, then they burn down
- [ ] MP_017 Rush: the new road behind the second stage wasn't used in a round yet
- [ ] XP5_004 Rush, not urgent: a road from (-1271, 128, -942) to (-1253, 123, -983) for the light vehicles

## To do: server

- [ ] What is left of the pauses: one step of the garbage collector can't be split (about 15 ms every few seconds on the big maps),
      now and then the first look whether a bot gets to an objective (20 to 30 ms, `NavRoutes:Reaches`)
- [ ] MP_017 Conquest: rare crash of the engine (0xab404x), 80 to 134 s after the start. v3.6.0 has it as well: 1 of 58 rounds, dev7
      none in 57 (12-30). Known issue, nothing the mod does was found to cause it
- [ ] Engine crash 0x63c80e on 30 Hz servers, within a minute after the map change (XP3_Alborz Conquest, XP4_FD Scavenger). In dev6 as
      well. All crashes together: about 1 to 2 of 100 map changes
- [ ] Team Deathmatch in tests without a real player: engine crash about 3 minutes into 3 of 94 rounds (call chain 0x6c1023). Since
      October, v3.6.0 too. In normal operation no bots play there without a real player; with one it wasn't seen, but hardly tested
- [ ] MP_012 Conquest Small: the server froze once, 94 s after the start, without a crash report. Not seen again in 16 rounds
- [ ] `mod.db` out of the normal commits (R1): stays in for now, `tools/build_mod_db.py` is ready. 100 MB is the limit of GitHub

## Ideas for 3.8

- [ ] A more realistic view of the bots: bushes, smoke and the like hide a soldier from them

To make a mesh better with new rounds: play and record, `census learn --level <Level> recordings.. --write`, `census shared <Level>
--write`, then `census lint` ([README of the debug-server](../tools/debug-server/README.md)).

## Tried, not taken over

- Conquest: half of the bots around the other flags to the far ones (branch `conquest-flanks`)
- Rush: attackers wait for each other (branch `rush-gather`) or avoid paths where their team was killed (branch `rush-routes`)
- Half a team takes the same route
- Narrow connections count as longer (branch `nav-narrow`)
- Danger of a death reaches 20 m instead of 6 m on open ground
- Bots that queue up at a barrier until the one before them is over it: new jams at other barriers
- Vehicles freely over the mesh on XP4_FD and XP4_Parl (they slide into cracks)
- Capture the Flag: soldiers on lanes beside the direct way, vehicles over new roads instead of the mesh

## Done since v3.6.0

- [x] One mesh per map for all modes, deathmatch over the whole arena, open ground in Rush (13 levels) and Conquest Large (10)
- [x] Walking test on all maps (`census/tour.py`), stairs, closed rooms, traps, one way drops, breakable things, exact doors
- [x] The meshes learn from rounds (`census learn`), `census lint` finds MCOMs out of reach and loose junctions
- [x] Lanes, trails and own ways for each bot; back onto the way after a fight
- [x] Rush: guard armed MCOMs, defenders stay at destroyed ones, spawn at a mate ashore on MP_017
- [x] Vehicles: shortest way, free driving, new roads by bots (`census autoroads`), bends, slopes, turning, boats, abandoned ones
- [x] Repairs, fire extinguisher, rockets of helicopters and jets, crews wait for real players
- [x] Capture the Flag with a mesh and vehicles, BFLAG
- [x] Smaller camouflage list against missing weapons (#390), too small teams (#389)
- [x] Debug-bridge with its own permission and a secret
- [x] User interface: small fonts, 5 MB instead of 27 MB
- [x] Long searches for ways cut (routes over 200 m, fields in the background)
- [x] Garbage collector in small steps, meshes and fields with half the memory. Tested with 30, 60 and 120 Hz: doesn't crash more
      often than dev6 (1 of 135 map changes, dev6 2 of 134)
- [x] XP5_004 Squad Rush: the way from the spawn of the attackers to the MCOMs was missing in the mesh
- [x] Bots search their ways in a queue, a few ms per frame, and walk on meanwhile (`NavRoutes:Search`)
- [x] Engineer weapons for other classes: a bot that was an engineer for a tank kept them (since dev5, up to one of five bots on
      XP5_002 Conquest)
- [x] All 192 layouts played for 4 minutes (12-30): no script errors, 16 can't be loaded (the game has no such mode there). Found on the way:
      bots tried a step they can't get up for minutes (since dev6) and stood at a path of one waypoint (XP5_002). On the 25 worst
      layouts 52 bots stood for more than 45 s before, none now
