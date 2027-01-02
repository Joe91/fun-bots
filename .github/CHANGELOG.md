[![Support Server](https://img.shields.io/discord/862736286774198322.svg?label=Discord&logo=Discord&colorB=7289da&style=for-the-badge)](https://discord.com/invite/FKamccAEqz)
[![Donate](https://img.shields.io/badge/Donate-PayPal-green.svg?style=for-the-badge)](https://www.paypal.me/joe91de)
![Image](https://img.shields.io/github/downloads/Joe91/fun-bots/total?style=for-the-badge)
![Image](https://img.shields.io/github/stars/Joe91/fun-bots?style=for-the-badge)

## Welcome to the changelogs for release **V3.7.0**
This is the changelog for release **V3.7.0**. Don't forget to [join us on Discord](https://discord.com/invite/FKamccAEqz)


## Changelog

### New features / improvements

**Soldiers**
* One navigation mesh per map, shared by all game modes. Deathmatch covers the whole arena. On MP_001, MP_003, MP_007,
  MP_011, MP_012, MP_013, MP_017, MP_018, MP_Subway, XP1_001 - XP1_004, XP2_Factory, XP3_Shield, XP3_Valley, XP5_001, XP5_002, XP5_004 and all XP4 maps the
  other modes do as well, and bots climb over barriers
* Bots spread out: each walks its own lane, avoids the way a teammate just took, and attacks also come from the flank
* Far fewer bots get stuck. Bots walked the meshes of all 29 maps, and the places where they failed were removed
* Bots walk up narrow stairs instead of running past or falling off them
* Bots break glass, doors and railings in their way, with the knife first, and block each other less
* Bots run to their objective, they only walk around once they are there
* Bots pull the sight back onto the target against recoil and spread

**Rush**
* Attackers guard an armed MCOM until it blows up, and half of the defenders hold the ground of a destroyed one
* Attackers get through all stages on MP_011 and MP_Subway
* Attackers come over the open ground on XP3_Desert Squad Rush
* Attackers walk out of their spawn on XP5_004 Squad Rush
* Attackers no longer wait on their ship on MP_017, they spawn at a teammate ashore
* Attackers no longer get stuck at a barrier in the third stage of MP_001

**Vehicles**
* Drivers take the shortest way over the roads, and on many maps also drive freely over open ground
* Drivers brake for bends and junctions, stay on the road, avoid steep slopes and turn round where there is room
* Vehicles keep out of dead ends, heavy ones off slopes they don't get up
* Tanks turn round on the spot and push empty bikes aside
* Vehicles get stuck far less often. Abandoned ones burn down and no longer block the road
* Drivers keep their objective until they are there, and start without driving a circle
* New roads, driven by bots, on many maps, also for vehicles that stood unused at their spawn
* Drivers and helicopters wait for real players who run for the vehicle
* Engineers repair their vehicle, tank destroyer crews use the fire extinguisher
* Attack helicopters and jets hit with their rockets, helicopters avoid towers
* Crews leave their boat at the beach
* Bots no longer use the stationary launchers (TOW, Kornet)

**Game modes**
* Capture the Flag on XP5_001 - XP5_004: bots take the flag, carry it home, guard their own and get it back. They drive
  up to the flag, one gets out and takes it, the driver covers
* BFLAG (with the BFLAG mod) is supported again

**User interface**
* Much smaller download for players when they join (5 MB instead of 27 MB)

**Tools**
* Debug-server: many new `census` commands for meshes and vehicle roads, see its README. The debug-bridge has its own
  permission (`DebugBridge`)
* `tools/build_mod_db.py` builds `mod.db` from the map files and meshes

### Bug fixes
* Bots no longer stand around in one place on XP5_002 Team Deathmatch and Gun Master
* Bots on foot no longer swim through the sea on MP_017 and XP1_004
* Bots no longer run up and down the slope in the second stage of MP_013 Rush
* Bots no longer wait on stairs and in doorways, where the others have to get past
* Bots jump over a low wall from both sides, not only from the one the path was recorded from
* Rush: after a fight nearly all defenders left alive went to the destroyed MCOM instead of the last one
* Bots of other classes no longer carry the weapons and gadgets of an engineer
* Teams stayed too small when bots were spawned by hand on XP1_004 (#389)
* Drivers and pilots no longer freeze from invalid aim values (#391, thanks to OrfeasZ)
* F12 also closes the settings window
* Missing first person weapons: bots use fewer camouflages, the game can't handle more than 16 (#342, thanks to OrfeasZ)
* A round without players no longer stops at the last ticket
* No bot spawned with `UseVehicles` off on XP3_Desert Conquest Large
* Bots didn't see the players after a reload of the mod until the next level
* Capture the Flag: bots respawn after their first death, a revived carrier keeps the flag
* Bots left badly damaged vehicles almost always, now by chance (60 %)
* Bots no longer use vehicles and stationary AA outside of the combat area
* Team sizes in Squad Deathmatch and other modes with four teams
* `DisableRCONCommands` also works when it is switched on while the server runs
* Far fewer and shorter hitches on the server, less memory for the meshes, and several script errors

### Updated maps
* New meshes on all maps, new vehicle roads on many
* Removed (no navigation mesh): COOP_006 Conquest Small, XP2_Factory and XP2_Office Squad Rush

### Known issues
* The game server itself crashes now and then, in about one of 100 rounds, most often on MP_017 Conquest Large. V3.6.0 does as well
