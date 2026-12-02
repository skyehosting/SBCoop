## Brief: SBCoop — Stellar Blade player replication

**Goal.** Players running the mod see each other's Eve (pose, outfit, accessories, weapon) live in
their own single-player world, through a host-in-game or dedicated Python relay.

**Done means.**
1. `coop_host [port]` (default 25560) starts a relay inside the game; `coop_connect ip[:port]`
   joins it or the dedicated `relay/sbcoop_relay.py`.
2. The relay forwards each client's state only to clients on the same level; tests in `tests/`
   pass (`python -m unittest`) with simulated clients.
3. In-game: each remote player appears as a collision-free puppet whose pose comes from the
   sender's full bone pose (every animation, ladders, combat), whose meshes, materials and visible
   weapon mirror the sender's components, with cloth simulated locally on the puppet.
4. `dist/SBCoop-<version>.zip` extracts at the game root and puts every file in place; the same
   release is installed in the local game.

**Non-goals.** Shared story, enemies, damage, interaction, collision between players, voice/chat,
the drone companion, editing other mods (DekCNS, FloriaDress, BPModLoader) or the UE4SS install
itself. No .exe, .bat, .cmd or .ps1 anywhere in the deliverable. No Steam networking, no server of
our own, no port forward required, no drivers or installed programs.

**Amendment 1.2.0 (2026-11-28, operator: "give me a plan and perform them all").** NAT traversal is
now in scope, as invite joining: public STUN for address discovery, UDP hole punching through both
routers, invite and reply codes for the first contact, remembered friends after it. Also in scope:
auto-connect to the last host at launch (a toggle, on by default) and a graceful host close (every
player is told the session ended, then the host closes). Reason: the host's Xfinity gateway passes no
unsolicited inbound traffic, and the operator will not open the router further.

**Depth budget.** thorough — wired end to end, protocol tests, a diagnostic dump command, docs.

**Unknowns (research in progress).** UE4SS v3.0.1 LuaMadeSimple ABI for the native module;
UE4SS Lua spawn/component/struct API; Stellar Blade player component layout (only verifiable in game,
so the mod discovers it at runtime and `coop_dump` writes it out).

**Files expected to change.** `native/src/*.cpp` (socket module + embedded relay),
`mod/SBCoop/Scripts/*.lua`, `relay/sbcoop_relay.py`, `tests/*`, `tools/package.py`, `docs/*`.
