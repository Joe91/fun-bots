[![Support Server](https://img.shields.io/discord/862736286774198322.svg?label=Discord&logo=Discord&colorB=7289da&style=for-the-badge)](https://discord.com/invite/FKamccAEqz)
[![Donate](https://img.shields.io/badge/Donate-PayPal-green.svg?style=for-the-badge)](https://www.paypal.me/joe91de)
![Image](https://img.shields.io/github/downloads/Joe91/fun-bots/total?style=for-the-badge)
![Image](https://img.shields.io/github/stars/Joe91/fun-bots?style=for-the-badge)

## Welcome to the changelogs for release **V3.7.0**
This is the changelog for release **V3.7.0** (in development). Don't forget to [join us on Discord](https://discord.com/invite/FKamccAEqz)


## Changelog

### New features / improvements
* **Deathmatch** (Team Deathmatch, Squad Deathmatch, Gun Master): a navigation mesh of the whole arena on all levels. Bots
  roam it freely and along the recorded paths (stairs, small passages, jumps)
* **Soldiers no longer walk in lines**: each bot walks in its own lane, as wide as the ground beside the way allows, on
  the mesh and next to the recorded paths and roads. Over open ground they walk straight instead of turning at every
  point of the mesh, and they avoid the way a teammate just took
* **Rush on open ground** (MP_003, MP_007, MP_012, MP_017, MP_018, XP1_001, XP3_Valley, XP3_Desert, XP3_Shield, XP4_Parl,
  XP5_001, XP5_002, XP5_003): the mesh covers the whole area along the paths and roads, on XP3_Valley and XP3_Desert also all
  ground between them: attackers come over a wide front instead of in one line
* **Conquest on open ground** (Large: MP_001, MP_003, MP_011, MP_013, MP_017, MP_018, MP_Subway, XP5_001, XP5_002, XP5_003): the flags are on one
  connected mesh, bots cross the ground between them freely instead of on the recorded lines (XP5_003: 22 % of their way
  on a path, 54 % before)
* On these meshes every second bot keeps to the ground around the recorded paths, the others go straight for the target:
  an attack comes from the front and from the flank
* **Rush attacks get stuck less often at the last MCOM of a stage**: once the first one is destroyed, half of the defenders
  hold the ground there. Before, all of them stood around the one that was left, and it mostly held to the end of the round
* Rush: attackers guard an armed MCOM until it blows up. Before, the ones next to it went off to vehicles
* **Bots get stuck far less on foot**: after overshooting a turn or a fight they go back onto their way first instead of
  pushing on against the pillar or railing it leads around, and after getting out of a vehicle they wait until they are
  on the ground before they choose their way. They went for a slope beside the vehicle before. On the mesh they prefer
  straight ways over ones that wind around obstacles, where that is only a little longer
* **One navigation mesh per map**: all game modes of a map share it, each uses its part. The ground is measured once for all
  of them, and what bots learn in one mode helps the others. `mod.db` shrinks from 90 to 73 MB
* Places where bots got stuck again and again in recorded rounds are out of the meshes of all maps (from about 4,300
  rounds of bots, no player needed)
* **Doors, gaps and pillars**: on all maps the ways lead through the middle of narrow places and around things the bots used
  to get caught on, found by letting them walk the connections of the map
* **Bots block each other less**: they no longer wait in dead ends at the edge of an MCOM zone or on the landings of stairs, and
  not all in one spot
* **Bots break glass, glass doors and railings in their way with the knife**, part by part, and only shoot if that fails.
  Before, they often looked past the pane, or gave up on glass that broke only partly. What didn't break is tried again
  after a restart of the round
* **Bots walked the connections of the meshes of all 29 maps** where something stands close to the way: the places where
  they got stuck each time are out. In rounds on four large maps they got stuck a third less, on the Close Quarters maps
  about 40 % less
* **Rush: attackers get through all stages on MP_011 and MP_Subway**: on MP_011 MCOM 1 and 6 stand in rooms with a front the bots have to break. They
  got into the first one only by chance and never into the other, now the mesh leads in. On MP_Subway they shoot the boards of a window away and climb in to MCOM 7,
  which no bot had ever armed. XP1_002 Rush, MP_Subway and XP1_001 Squad Rush: attackers no longer hang at an MCOM
* Bots only jump down a drop, they no longer try to get up there again or to reach a point in the air
* Bots that spawn in a closed room leave it through the door
* Shorter hitches on the server: the routes over large meshes are measured in the background
* **Vehicles find their way**: drivers take the shortest way over the roads to their objective and stay around it. Until
  now they drove their road to and fro, with a new road only by chance at a link
* The crossing roads of all Conquest, Conquest Assault and Tank Superiority levels are connected (on most of them the
  drivers couldn't leave the road of their spawn), and in Rush the roads of the stages: vehicles go on when the MCOMs
  are destroyed
* Bots drive vehicles on layouts where they stood unused, over new roads driven by bots: MP_007, XP1_004 and XP4_Rubble
  Rush, XP1_004 Conquest Assault Small
* Drivers and helicopters wait for a real player who runs for the vehicle, bots leave the empty ones to players
* Engineers get out and repair their own tank, IFV or AA-tank when it is calm, and in a fight when it burns and wasn't hit
  for three seconds. Bots that spawn into one of these are engineers. The crew leaves a vehicle that can't be saved earlier,
  nobody gets into it any more (Tank Superiority: 47 instead of 108 tanks lost with their crew in four rounds)
* Bots pull the sight back onto the target against recoil and spread
* Helicopters see thin towers and back off when they hang on something
* Pilots of attack helicopters fire their rockets only when the nose points at the target, with the real speed of the
  rockets (they pass 4 m beside the target instead of 13 to 18 m)
* Jets attack ground vehicles with rocket pods (instead of the heat seekers they never used)
* **Vehicles stay on the road**: they no longer cut every bend, brake before bends and turn round slowly instead of in a
  wide loop at full speed. In bends they are half as often more than 3 m off their path. The recorded paths of 79 levels
  keep away from edges, walls and ditches where there is room on the other side
* **Vehicles leave the roads**: on every second trip the driver goes over open ground to its objective, each on its own way,
  where the navigation mesh leads there: Conquest Large on MP_001, MP_003, MP_007, MP_011, MP_012, MP_013, MP_017, MP_018,
  XP1_002, XP3_Alborz, XP3_Desert, XP3_Shield, XP3_Valley and XP5_001 - XP5_004, all Conquest Assault modes on XP1_003 and
  XP1_004
* Vehicles that stood behind a wall, rubble or a ditch at their spawn have a road to get out (9 levels)
* Roads that met only across open ground (up to 90 m) are connected by real ones on 14 levels, each driven by bots before
* **Vehicles get stuck half as often**: a driver that doesn't get on goes around over the mesh instead of pushing on forwards
  and back, and the crew of a tank that stands still in a fight no longer gets out because it "got stuck"
* Tanks that hold a flag stand and watch instead of turning round all the time, and a standing vehicle holds its place: before, it
  backed off at every stop and rolled down slopes, also while it shot
* Vehicles avoid slopes they can hardly climb
* Drivers turn round where there is room for it, no longer in a gap between rocks (MP_013)
* Drivers that hang on something or drive too far at a turn no longer take points of the road for reached that they never got to,
  and vehicles find the road beside their spawn (XP3_Alborz, Tank Superiority: a tank got stuck at the RU base in most rounds)
* A vehicle the bots gave up burns down after 15 seconds (not next to a real player), instead of blocking the road for minutes.
  A new one spawns at the base
* Vehicles that drive up and down at their objective no longer count as stuck: they were left and burnt down there
* Drivers brake before they turn onto another road: they shot past the junctions and got stuck behind what stands there
* XP1_004, Conquest Assault Small: the amphibious vehicle finds its way out of the lake
* The skid loader drives straight instead of swinging from side to side, twice as fast
* Half of the crews of tank destroyers have a fire extinguisher and use it when the vehicle burns (a quarter of the
  health back)
* Boats: crews get out at the beach and leave the boat there, nobody climbs back into a landed one (MP_017: also from the
  second ship). In Rush on MP_017, MP_018, XP3_Desert and XP3_Shield the driver no longer stays in the boat at the beach for half
  a minute
* **Capture the Flag:** bots play it on all four Armored Kill levels (XP5_001 - XP5_004) with a navigation mesh of the
  whole area: they come from all sides, not only over the recorded paths.
  The flags are the objectives: bots go for the flag of the other team, guard their own and go after it when it is
  taken; the bot with the flag carries it to its own stand and scores. When both flags are away most of the team goes for
  its own one, a few stay with the carrier
* Capture the Flag: bots mostly spawn on the squad mate closest to the enemy flag and arrive there in small groups
* Capture the Flag: while a bot takes the enemy flag home a few stay with it, the others hold the enemy base. Before, the
  whole team followed it and blocked its own stand. When both carriers wait at their stands with the flag of the others,
  their mates leave them after 45 seconds and all go for their own flag
* **BFLAG** (with the BFLAG mod, MP_001 around B): supported again, now with a navigation mesh. Only B is an objective,
  the teams spawn at A and C
* Bots no longer use the stationary launchers (TOW, Kornet) and never spawn into one: they shot at little and kept the
  bot out of the fight
* Soldiers no longer switch paths by the objectives written on them (only vehicles do): on levels with a mesh the
  routes decide, without one they switch at random
* Debug-server: `census autoroads` finds the vehicle roads a layout misses, has bots drive them with a tank and a light
  vehicle and links them (`--links`: only links the crossings); `census run --arena` for a mesh of the whole area in Capture the Flag; `tools/build_mod_db.py`
  makes a mod.db from the map files and meshes
* Debug-server: `census vehicles` makes the vehicle-mesh of a layout from a scan of its whole area, the mesh of the soldiers
  stays; `census autoroads` also plans roads over the vehicle-mesh
* Debug-server: the census measures how much free ground is beside each waypoint (`census run --parts rooms`), `census
  ground` puts it into the meshes; `census run --arena` for Rush and Conquest makes a wide mesh along the paths, in Rush
  along the roads as well, with `--arena-fill` also over the ground between the paths. In Conquest it takes the combat
  areas of both teams: with one of them, the ground in front of the other base was cut to strips
* Debug-server: `census learn` finds the places where bots get stuck round after round in recordings of rounds and corrects
  the mesh, no player needed
* Debug-server: the walking test (`census/tour.py`): all bots walk every connection of a mesh in one to two minutes, with the
  same result every time, and what fails each time goes into the next build. `--suspects`: only where rays hit something
  beside the way, a tenth of the walking for large maps
* Debug-bridge: own permission (`DebugBridge`), commands only with the secret of the debug-server
* Debug-server: the census supports Capture the Flag (mesh at the flag stands) and modes of other mods with their own
  name (BFLAG); bots record longer ways between far-apart bases and a second way between them

### Bug fixes
* With vehicles turned off (`UseVehicles`), no bot spawned in Conquest where the base only has roads leading out
  (XP3_Desert Conquest Large): they waited for a seat for ever
* Soldiers walked exactly on the recorded path wherever it went up or down a little (taken for stairs)
* Shorter hitches on the server when the routes to the objectives are measured anew (in small pieces over many frames)
* Conquest, Domination, Air and Tank Superiority: a round without players ends again when a team gets to its last
  ticket (the bot killed on it takes it, bots don't spawn on it; the round stuck at 1 ticket)
* Bots in a badly damaged vehicle no longer get out almost surely: the chance (60 %) is rolled once, not every 0.7 s
* The update check no longer raises an error when GitHub answers with an error (rate limit)
* After a reload of the mod the clients register again (the bots didn't see the players until the next level)
* Squad Deathmatch and modes with four teams: whole numbers of bots per team, "balance players ignoring bots" knows all
  teams
* Bots moved to another team in the manual spawn mode left a destroyed bot in the list of their old team
* Capture the Flag: bots respawn again after their first death (the mode has no tickets, the rule for the last
  conquest ticket blocked every respawn)
* Capture the Flag: a revived carrier still has the flag (half of its team stood where it had fallen)
* `DisableRCONCommands` blocks the RCON commands also when it is switched on while the server runs
* Data sent by clients is checked before it is used
* Vehicles on a path of other objectives switch to another one by chance again
* A reserved vehicle of no team counted for no team (two bots could go for the same one)
* A bot taken off an invalid objective was still counted on it
* Vehicle paths named like "vehicle truck2" were taken for the paths of the RU team
* "Probability switch same priority" of 0 still switched now and then
* Error in the obstacle handling at the last point of a way
* Now and then an error when the place of a destroyed vehicle was taken by a soldier
* Bots no longer spawn into a stationary AA outside of the combat area or walk to a vehicle out there

### Updated maps
* New: Capture the Flag on XP5_001 - XP5_004 with a mesh of the whole area
* Vehicle roads: MP_007 Rush, XP4_Rubble Rush and Conquest Assault Small, XP1_004 Conquest Assault Small, XP4_Quake Conquest
  Large, MP_013 and MP_018 Conquest Large, XP3_Alborz Tank Superiority (second way out of the US base)
* Rush: links between the vehicle roads of following stages, new roads between them on MP_017, XP5_002 and XP5_003
* MP_001 BFLAG: navigation mesh, paths cut at it
* Removed (no navigation mesh, they only worked with the old path switching): COOP_006 Conquest Small, XP2_Factory
  and XP2_Office Squad Rush
