SBCoop - see your friends in Stellar Blade
===========================================

Every player keeps their own single-player game. Other players appear in your world as
"ghost" copies of their Eve: same outfit, hair, earrings, glasses, the sword when it is out,
and every animation live (running, climbing, fighting - against air), on the same level only.
They cannot collide with you, block you, hurt you or be targeted.

REQUIREMENTS
  - Stellar Blade (Steam) with UE4SS installed (the same UE4SS setup outfit mods use).
  - ConsoleEnablerMod enabled in UE4SS (it is by default) so the in-game console opens.

INSTALL
  1. Extract this zip into the game folder, the one that contains SB.exe, e.g.
       C:\Program Files (x86)\Steam\steamapps\common\StellarBlade
     Choose "replace" if asked. The mod lands in SB\Binaries\Win64\ue4ss\Mods\SBCoop
     and enables itself; nothing else is changed.
  2. Start the game. Open the console with F10 (or ~) and type: coop_help

PLAYING
  One player hosts, the others join with an invite code. Nobody needs a port forward: both
  routers are opened from the inside, by the two games. If you forwarded UDP 25560 to your
  PC for SBCoop 1.1, you can delete that forward now.

  1. The host types:        host                    (host 30000: another port)
     A few seconds later the console shows your public address (whole, on your console only),
     the network verdict and the invite code (SBJ1-...). When it comes within 10 s, the
     friend's whole command is copied to the clipboard: coop_join SBJ1-... Send that to the
     friend you invite. coop_invite shows the code and copies the command again at any time.
  2. The friend pastes it into their console (Ctrl+V) and presses Enter, or types
     coop_join SBJ1-...  (or copies the code or the command and types: coop_join paste).
     connect SBJ1-... does the same. The friend's console then shows a reply code
     (SBA1-..., copied too). The friend sends it back to the host.
  3. The host just copies the friend's reply code (from the chat it came in): auto-accept
     lets the friend in, and the console says "auto-accept: letting in the friend whose
     reply code you copied (letting a.b.x.x through for 60 s)". Typing works as well:
     coop_accept SBA1-...  or copy the code and type: coop_accept paste
     Within a few seconds the friend's console says "connected". Both games now see each
     other.
  Auto-accept is on by default while you host with invite codes. Only a reply code made
  for your current invite gets anyone in, exactly as with coop_accept paste. A friend who
  tries again: copy their reply code again. Turn it off with: coop_autoaccept off (saved;
  coop_autoaccept on turns it back on).
  coop_code copies your current code again (the reply code while joining, else the invite).
  Mods\SBCoop\codes.txt also holds the latest invite and reply codes.

  Both games remember each other. At the next launch the friend's game joins the host by
  itself (auto-connect, see below) once the host is hosting, and the host lets its
  remembered friends in without codes: no codes the second time, as long as both routers
  keep their ports (coop_netcheck tells). When they do not, the friend's console shows a
  new reply code after a minute; the host accepts it as in step 3.
    coop_forget <name>    the host forgets that friend; a friend forgets that last host
    coop_forget all       forget every friend and the last host

  Codes are keys: anyone with your invite code can ask to join, so share it only with the
  friends you invite. Posted one by mistake? Type coop_invite new: the old code stops
  working at once (friends you remembered then need the new code too). Full codes appear
  only on your in-game console, in codes.txt and on the clipboard. UE4SS.log shows codes as
  SBJ1-...-XXXX and IP addresses as a.b.x.x, so your logs are safe to share; messages that
  come by themselves mask other players' IP addresses on the console too. Your own public
  address shows whole on your console when you host (keep it off a stream).

  coop_netcheck checks what your router does with direct links (about 10 s) and prints the
  verdict (the words in quotes are how the host's console says it when it starts hosting):
    mapping endpoint-independent ("one public port for every destination"): good. With
         "port kept" ("keeps your port") too, remembered friends reconnect by themselves.
    mapping endpoint-dependent ("a new public port for each destination", symmetric NAT):
         this side cannot reach a host with strict filtering: let the other player host,
         try another network, or use a VPN.
    filtering address and port ("lets in only the exact address and port you contacted"):
         strict, but reply codes open it; the next session needs a reply code again unless
         both routers keep their ports. "filtering address" or "independent" is easier.
    "no STUN server answered": no answer from the internet: codes work on your own
         network only.
  When the joiner knows both sides it says "a direct link will not work for this pair" if
  that is so (then: another network, let the other one host, or a VPN), and after joining
  whether the next session needs a reply code again.

  Without codes:
    connect <ip>[:port]   join by address: a host on your own network lets you in at once;
                          VPN players (Tailscale, ZeroTier, Radmin, Hamachi) use
                          connect <vpn-ip>. A host that answers "uses invite codes" wants a
                          code instead, unless it lists the VPN range in settings.txt as
                          trusted_ranges=... (public VPN networks contain strangers).
    coop_admission open   as the host: anyone who knows your address joins, as in 1.1
                          (coop_admission invite turns codes back on; saved)

  Other commands:
    coop_status      who is connected, your invite, friends, level, traffic, auto-connect
    coop_name Nova   the name others see (saved)
    coop_mirror      shows a copy of YOU beside you - test the mod alone
    coop_outfit game / worn   what others see: the outfit your game's equipment menu has on
                     (game, the default) or what you wear with your outfit mods (worn); saved.
                     coop_outfit alone shows what is sent
    coop_cutscene hide / show   in your cutscenes the other players are hidden (hide, the
                     default) or stay shown (show); saved. coop_cutscene alone shows what the
                     game says about the cutscene you are in
    coop_disconnect  leave (also: leave). As the host: end the session for everyone
    coop_stophost    end the session you host (same as the host's coop_disconnect)
    coop_reconnect   join your last host again
    coop_autoconnect on / off   join your last host when the game starts (on by default);
                     coop_autoconnect alone shows the setting
    coop_autoaccept on / off    as the host: a friend's reply code you copy lets them in
                     (on by default); coop_autoaccept alone shows the setting
    tp               lists everyone in the session, numbered by when they joined (0 is the
                     host, 1 the first friend who joined, ...), and the level each one is on
    tp 1             jumps next to player 1, facing them (tp <name> works too). You are held in
                     place for a moment while the ground there loads, then set down; if you still
                     fall through, you are put back on the spot (twice), then back where you
                     jumped from. If they are on
                     another level, it says where: travel there with the game's own fast travel
                     (a camp) and you jump to them as soon as you arrive. The mod never loads a
                     level itself: only the game's own travel keeps your save right.
    tp back          returns you to where you stood before your last jump; type it again to go
                     further back through your teleport history (the last 100 jumps). A spot on
                     another level waits the same way: travel there and you are put back on it.
    tp cancel        stops waiting for a level (your history is kept)
    tp check 1       a dry run, nothing travels: whether your game is the version the mod's travel
                     notes are for, whether the game is in a state a travel would allow, which
                     camps your save has found in each area, and the camp a travel to player 1's
                     level would use (tp check alone: your own state). Send its output when asked.
                     Levels are listed when the host (or the relay) runs 1.2.20 or newer.
    coop_soundprobe  records for 30 s (coop_soundprobe 60: longer) how the game plays Eve's own
                     sounds (sword, voice, parry, footsteps) to Mods\SBCoop\soundprobe.txt: fight,
                     parry, dodge, jump and run meanwhile, then send the file. Reads only. It is
                     the first step to hearing each other's moves in 3D.
    coop_dump        writes Mods\SBCoop\coop_dump.txt (send it when reporting a problem)
    coop_help        every command

AUTO-CONNECT (back in at the next launch)
  The mod remembers the last host you were in (Mods\SBCoop\settings.txt): by its invite
  code when you joined with one, else by its address. When you start the game it joins that
  host by itself and says so in the console. If the host is not hosting yet it keeps trying
  quietly and stops after 30 minutes (AutoConnectGiveUpMinutes in Config.lua);
  coop_reconnect tries again at any time. Turn it off with: coop_autoconnect off (saved; it
  also stops a dial that is still going). Leaving with coop_disconnect keeps the last host
  for your next launch. A last host reached by address that now uses invite codes is
  dropped, with a message: ask that host for an invite code.

SETTINGS THAT SURVIVE UPDATES
  Mods\SBCoop\settings.txt is written by the mod and kept by updates (Config.lua is
  replaced): your name, player_id (made once; never copy it to another PC), invite_token,
  remembered friends, last host, auto_connect, auto_accept, admission, and, edited by hand
  if you need them: trusted_ranges, stun_servers, stun_change_servers, client_port (25562,
  the port a joiner dials from), auto_print_code=false (the host never prints its invite
  by itself).
  The previous version is kept as settings.txt.bak and used if settings.txt is damaged.

ENDING A SESSION
  When the host types coop_disconnect or coop_stophost, every player is told that the
  session is over, then the host closes (within about 3 s). Players see "<host> closed the
  session" and stop trying; once the host hosts again, coop_reconnect joins. The dedicated
  relay does the same when it is stopped (Ctrl+C). Wait for "session closed" before you host
  again. A host that crashes or loses its connection cannot tell anyone: players then keep
  reconnecting as before.

THE HUB AND ROOMS (1.2.26)
  A hub is a dedicated relay (a small server) everyone in your group can reach. This build has no
  hub address set: run your own (docs/HUB-SERVER.md) and join it with connect <server-ip>[:port],
  or put its address in Config.lua HubAddress so that coop_hub finds it.
  coop_hub              join the hub set in Config.lua HubAddress (also: coop_join hub, connect
                        hub). Nobody's game is the host there: anyone comes and goes.
  coop_room new         make a private room on the hub (or any dedicated relay) and copy the
                        command for your friends: coop_room join <code>. Only its members see each other.
  coop_room join <code> join a friend's room; coop_room leave goes back to the public room; coop_room
                        alone says where you are. Your room is kept when you reconnect.
  Your home address is never shown to other players there: they only ever talk to the server.
  Running your own hub or relay (also on a Pterodactyl panel): docs/HUB-SERVER.md in the source.

DEDICATED RELAY (keep a server up while you all play)
  Copy Mods\SBCoop\Relay\sbcoop_relay.py and sbcoop_relay.ini to one folder on any machine with
  Python 3.11 or newer and run:
      python3 sbcoop_relay.py                  (port 25560, or the panel's)
  Its settings are in sbcoop_relay.ini (port, max players, message, distances, logging, what
  stop does), each with a note: edit, save, restart. Missing, it is written with the defaults.
  (On a game panel such as Pterodactyl the port comes from the panel; stop restarts, end closes it.)
  Everyone then uses: connect <server-ip>[:port]. Open the UDP port on the server.

HOW IT WORKS
  The relay only forwards data between players, and only between players on the same level.
  Each game sends its player's appearance when it changes and its full skeleton pose about
  60 times a second (delta-compressed; Config.lua PoseSendHz, lower it on a slow connection). Each game rebuilds the others as puppets
  and moves them once per frame it draws, a short delay behind (50 to 150 ms, longer on a jittery
  connection), position and animation on one timeline, so a late packet never freezes and then jumps
  them (1.2.22). Their cloth
  (dresses) and the parts with physics of their own (hair styles, earrings) simulate on your game,
  from the puppet's own movement, with the same physics as on their owner's game. The sword and
  the hairpin replay their owner's motion (Config.lua ReplayedParts), and so do the physics bones
  of the body itself (the ponytail chain), which the owner's game animates. The pose sent is the
  one your game draws, physics included (Config.lua SendDrawnPose; found and checked by itself a
  few seconds after someone first sees you). Before 1.2.16 it was read mid-frame, and the copy's
  ponytail flipped between its animated and its physics shape; 1.2.16 refused bodies with mirrored
  helper bones (most of Eve's rig), which 1.2.17 turns the way the game does.
  SBCoop runs from a function your game itself calls every frame on its main thread (1.2.17,
  Config.lua GameThreadHooks), found on your player when a level starts. Up to 1.2.16 it was
  queued from UE4SS's background thread about 360 times a second, which UE4SS 3.0.1 is not safe
  for: it could crash the game at random ("Fatal error" inside UE4SS.dll). While the game's
  function does not run (the main menu, a loading screen, a pause or cutscene that stops it) the
  mod ticks from the background once a second, and only while you are connected or hosting
  (1.2.25: alone, never); other players then move only that often.
  Other UE4SS mods that queue work the same way can still cause this kind of crash.

YOUR OUTFIT MODS STAY YOURS
  Others see the outfit your game's own equipment menu (Escape) has on: the nano suit, hair,
  earrings and glasses you equipped there, in the game's own meshes and colours, whatever outfit
  mods (CustomNanosuitSystem, dress mods) show on your Eve. Parts an outfit mod adds are hidden.
  The game's own mesh of each item comes from the CustomNanosuitSystem mod's list of the game's
  items (its Cosmetics\DekCNS-Default*.dekcns.json files); without that mod the outfit goes out
  as you wear it. Items that list does not have (the Bayonetta collaboration) go out as worn.
  What you have equipped is what the game itself puts on your Eve (each time it dresses her: the
  equipment menu, a respawn, a level), before an outfit mod puts its own on; until the game has
  done that since the mod started, it is the save you are playing (the one the game loaded, else
  your latest playthrough). coop_outfit worn sends your modded look instead.
  A mod that replaces a game file in place (same name) cannot be told apart: on your mirror it
  still shows, a friend without that mod sees the game's original.

SOUNDS (1.2.24)
  You hear the other players' footsteps, sword swings, parries and combat voice from their
  copy, in 3D: louder close by, fading with distance, like any sound in your world. The game
  picks each sound on their side (footsteps for their outfit and the ground under them), and
  your game plays that same sound file on their copy. Story dialogue is never shared, and
  nothing is sent while you are in a cutscene. With coop_mirror you hear your own copy. Both
  of you need 1.2.24, and so does the host. coop_dump's "sound sharing" lines say how many
  sounds were sent, received and played; Config.lua ShareSounds = false turns it off.

CHAIRS AND YOUR VIEW (1.2.24)
  Resting in a chair (Rest at a camp chair or any chair) is not a cutscene: the others stay
  shown, and you to them; only a real cutscene playing while you sit hides them. While you
  sit, a player in the same seat is hidden for you, and shown again 2 s after they left it.
  Players off your screen are hidden and not drawn (a saving); they are shown again a little
  before they come into view (10% past the screen's edge), so they never pop in. Since
  1.2.26 a player is hidden only after a second off your screen, so a quick camera swing in
  combat does not hide and show them over and over (each time cost a small hitch).

ENEMY STREAMING (1.3.0): WATCHING A FRIEND'S FIGHTS
  With enemy streaming on, you see the enemies a nearby friend is fighting, as copies of those
  enemies moving with your friend's game. The copies have no AI, deal and take no hits and have no
  collision: you only see their look and motion. Your own world's enemies are never touched.
  A friend's enemy shows on your screen only while:
    - enemy streaming is on (on your side),
    - the friend is on your level (and in your room on the hub) and within your friend range,
    - the enemy fights that friend (it is in battle and targets them), and is within your enemy
      range of them,
    - you are not in a cutscene, and
    - no enemy of your own world of the same kind stands within 4 m of it (that is the same enemy,
      which you already see).
  It disappears when it dies or despawns on your friend's side, when it stops fighting them for
  3 s, when either of you leaves, or when you switch streaming off. Your friend's game streams
  up to 3 enemies at a time, and only while someone near them has streaming on: nobody near you
  wants your enemies, nothing is sent and nothing runs.
  coop_enemies on|off             see the enemies a nearby friend is fighting (off by default)
  coop_enemykey num_5             a key that toggles it (num_0 to num_9, F1-F12, PAGE_UP, PAGE_DOWN,
                                  HOME, END, INSERT; none unbinds). Works while the game window has focus.
  coop_enemyrange friend 20       a friend's enemies show only while that friend is this close to you
  coop_enemyrange enemy 20        and only their enemies this close to them (metres, 1-200)
  coop_enemyopacity 100           how the copies are drawn: 100 as they are (the default), 0 not at
                                  all (no shadow either; turning it back up shows them at once).
                                  Values in between need the enemies' material read first: until a
                                  version knows it, they draw the copies fully (run coop_enemyprobe 60
                                  during a fight and send enemyprobe.txt to help).
  All of these are saved and come back after a restart. coop_dump's "enemy" lines say what is
  sent and shown, and why a copy is hidden.
  coop_enemyprobe 60              records, for 60 s, how the game marks the enemies fighting you
                                  (reads only) to Mods/SBCoop/enemyprobe.txt: fight, lock on, take a
                                  hit and kill one while it runs, then send the file over.
  Both of you need SBCoop 1.3.0. The relay must be updated too: an in-game host has it with
  1.3.0; the hub or a dedicated relay needs sbcoop_relay.py from this zip (Mods/SBCoop/Relay/).
  An older relay or an older friend's game just shows no enemies: everything else works.

PERFORMANCE LOG (1.3.0)
  If the game hitches with the mod on, the performance log tells whether the mod or the system
  (memory paging, other programs, the disk) took the time:
  coop_perflog                    records frame times for 10 minutes to Mods/SBCoop/perflog.txt
  coop_perflog 120                for 120 seconds (10 to 3600)
  coop_perflog off                stops it sooner
  Play as usual while it runs (fight, travel, meet your friend); it stops by itself and says so.
  Then send Mods/SBCoop/perflog.txt with the UE4SS.log. Each second it notes the frame times,
  the mod's share by part (tick, your pose, copies, enemies, copy builds), the game's CPU time,
  page faults and memory; each hitch gets its own line. It holds no account, no address and no
  folder names. It needs the SBCoopNet.dll of 1.3.0 (an older one says so).

SMOOTHER PLAY (1.2.26)
  A drawn or sheathed sword no longer rebuilds the other players' copies (the combat and
  finisher stutter): the sword is moved to its new place instead. Your look is checked
  every 0.75 s (was 0.25 s) and read in full every 15 s (was 5 s), and finding a shared
  sound no longer reads the name of every loaded sound in one frame.

SMOOTHER PLAY (1.2.28)
  Less work in each frame, with nothing you see or hear changed: your look is read with far
  fewer engine calls (names that cannot change are remembered), the item list is read when
  the game starts instead of in play, received poses are decoded with less copying, your
  pose capture no longer raises and catches an engine error every frame, and the DLL no
  longer allocates memory per bone write. A few shared sounds right after a level change,
  dropped before, now play. The "copy built in N ms" log line now names the slowest steps:
  send it if copies still appear with a hitch. Messages are unchanged, so 1.2.28 plays with
  1.2.27; install it with the game closed (the DLL changed).

CUTSCENES
  While one of the game's cutscenes plays your Eve, the other players (and your mirror) are
  hidden, and you are hidden on their screens; everyone shows again about half a second after
  it ends. Resting in a chair does not count (1.2.24). coop_cutscene show turns this
  off (saved). If a scene is missed or hides the others when it should not, type coop_dump
  right after it and send Mods\SBCoop\coop_dump.txt: its "cutscenes" part says what the game
  reported.

KNOWN LIMITS
  - When another player changes outfit, their copy on your screen changes 1 to 3 seconds later: a
    copy is rebuilt only once a new look has held a second, and at most every 3 seconds, because a
    rebuild costs a moment of frame time (1.2.22 rebuilt it each time their parts hid and showed,
    up to several times a second: frame drops). Their parts hiding and showing never rebuilds it.
  - With coop_outfit worn, both players need the same outfit mods to see modded outfits exactly.
    Without the mod the friend shows in your own body mesh with their animation.
  - Facial morph-target expressions and the drone are not mirrored.
  - Outfit mods that move their cloth with code of their own (the Floria dress's wind and flow)
    do that on their owner's character only; on other players' games the cloth simulates plainly.
  - Other players are hidden while you are in the main menu or a loading screen.
  - While someone sees you (a friend on your level, or coop_mirror), the game animates on its
    main thread instead of its worker threads: UE4SS could otherwise freeze the game while the mod
    copies your pose. In very crowded fights this can cost a few frames per second; your own
    setting comes back as soon as nobody sees you.

TROUBLESHOOTING
  Look for lines starting with [SBCoop] in SB\Binaries\Win64\ue4ss\UE4SS.log (it holds no
  full code and no full IP address, so it can be shared).
  "remote players will not animate": send coop_dump output and the UE4SS.log.
  A copy whose ponytail still jumps: walk around with coop_mirror on for a minute, then send
  coop_dump.txt: its "your pose" lines say how your pose is read, why the drawn pose was not taken
  if it was not ("track 0's drawn pose not taken: ..."), and how often the old way flipped.
  A crash: send the UE4SS.log; coop_dump.txt's "what runs SBCoop" line says whether the mod runs
  from your game's own per-frame function (it should, in a level) or from the background.
  The game froze: once you have closed it, send Mods\SBCoop\freeze.txt and the UE4SS.log.
  The mod writes freeze.txt when the game stops for more than 5 s (a long loading screen
  writes one too, followed by "came back"); it holds no code and no IP address.
  "no answer from the host in 3 min": the host has not typed coop_accept with your reply
  code yet, or your invite is an old one (the host typed coop_invite new): ask for the
  current code.
  "this SBCoopNet.dll is older than the mod": extract the whole SBCoop zip again.
  Settings (send rate etc.): Mods\SBCoop\Scripts\Config.lua; your own choices:
  Mods\SBCoop\settings.txt (see SETTINGS THAT SURVIVE UPDATES).
