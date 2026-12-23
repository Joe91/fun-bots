# Tasks

What is being worked on, in order. Details of the open items: [REVIEW_FINDINGS.md](REVIEW_FINDINGS.md).

## To do

- [ ] Rush: the weak levels MP_018, XP5_003, XP3_Valley, MP_007 (P0): two tries without a gain, see below
- [ ] Rank all layouts by how well the bots get around, repair the worst spots with bot-recorded paths
- [ ] Tank Superiority, first XP3_Alborz (the way out of the US base)
- [ ] Capture the Flag: vehicles and captures (branch `ctf-roads`)

## Tried, not taken over

- Conquest: half of the bots go around the other flags to the far ones (G1). No more captures there; the code is on the
  branch `conquest-flanks`.
- Rush: attackers wait for each other before the MCOM (branch `rush-gather`).
- Rush: attackers avoid the paths where their team was killed lately (branch `rush-routes`).

## Later

- `mod.db` out of the normal commits (R1): stays in for now (2026-12-23), `tools/build_mod_db.py` is ready for it.

## Done

- [x] Engineers get out and repair their own tank or IFV when it is calm (P11)
- [x] Debug-bridge: own permission (`DebugBridge`), commands only with the secret of the debug-server (X1)
- [x] Drivers and helicopters wait for a real player who runs for the vehicle, bots leave them the empty ones (tested
      with bots as stand-in, not yet with a real player)
- [x] Deathmatch: bots walk along the recorded paths of a mesh, all TDM, SDM and Gun Master levels (not the co-op and
      single-player maps, they need an extra mod)
- [x] Bots pull the sight back against recoil and spread
- [x] Helicopters see thin towers and back off when they hang on something
