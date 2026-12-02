-- SBCoop defaults. Edit the values on the right; restart the game to apply. An update replaces this
-- file: the choices that must survive it live in Mods/SBCoop/settings.txt (written by the mod; the
-- network keys there are admission, trusted_ranges, stun_servers, stun_change_servers, client_port,
-- auto_print_code, auto_accept, and they win over the defaults below).
return {
    -- Network
    DefaultPort = 25560,        -- used by `host` and by `connect <ip>` without a port
    -- A hub (1.2.26): a dedicated relay everyone reaches with coop_hub (or coop_join hub). Its address
    -- ("host.name:port" or "1.2.3.4:port"); empty: no hub in this build (coop_hub then says so; use connect <ip>).
    -- Running one: docs/HUB-SERVER.md.
    HubAddress = "",
    MaxHostClients = 16,        -- players an in-game host accepts
    -- Enemy streaming (1.3.0): the enemies a nearby friend fights are shown as copies on your screen (no AI, no hits,
    -- no collision). Each player's own choice is saved in settings.txt (coop_enemies, coop_enemykey, coop_enemyrange,
    -- coop_enemyopacity); these are the defaults.
    EnemyStreaming = false,
    EnemyFriendRangeMeters = 20, -- a friend's enemies show only while that friend is this close to you
    EnemyRangeMeters = 20,       -- and only their enemies this close to them
    EnemyOpacity = 100,          -- friends' enemy copies: 100 drawn as they are, 0 not drawn (coop_enemyopacity)
    -- What your game sends while a friend near you wants your enemies (the relay says so; nothing runs otherwise):
    EnemyMax = 3,                -- enemies fighting you streamed at once (at most 4)
    EnemySendHz = 25,            -- each one's pose, per second
    EnemyKeyframeSeconds = 1.0,  -- a full pose this often (late joiners, dropped packets)
    EnemyLookResendSeconds = 5,  -- its look sent again this often
    EnemyLingerSeconds = 3,      -- an enemy that stops fighting you is still streamed this long
    -- The enemies' scalar material parameter that fades them (not known yet: coop_enemyprobe will tell). Unset: an
    -- opacity between 1 and 99 draws the copies fully.
    EnemyFadeParameter = nil,
    EnemyScanEveryMs = 1000,     -- the loaded world's characters are looked through at most this often in a fight
    EnemyScanBudgetMs = 3,       -- a look slower than this turns it off for the session (look and lock-on targets stay)
    -- Auto-connect (coop_autoconnect on|off) stops trying your last host after this long without an answer (minutes).
    AutoConnectGiveUpMinutes = 30,

    -- Invite joining (1.2.0)
    Admission = "invite",       -- invite: players need your invite code; open: anyone with your address (coop_admission)
    ClientPort = 25562,         -- the UDP port a joiner dials from (its reply code names it)
    AutoPrintCode = true,       -- show the invite code at host start and copy the friend's coop_join line (1.2.18: always)
    AutoAccept = true,          -- the host lets in a friend whose reply code it copies (coop_autoaccept)
    TrustedRanges = "",         -- a.b.c.d/n,... that join without a code: none by default (public VPNs contain strangers)
    -- StunServers / StunChangeServers: unset = the DLL's own lists ("host:port,host:port" to replace them).

    -- How often your pose is sent (per second, at most once per frame). 60 moves like your own character
    -- (each player then sends roughly 150-350 KB/s while someone sees them); lower it (30) on slow connections.
    PoseSendHz = 60,
    -- A full pose is sent this often so late joiners and dropped packets recover (seconds).
    KeyframeSeconds = 1.0,
    -- Dead bands in codec units: rotation steps (~0.003 deg each), translation in 0.01 cm.
    RotationDeadband = 2,
    TranslationDeadband = 2,

    -- How often the mod checks your outfit/weapon and your level (seconds).
    AppearanceCheckSeconds = 0.75,
    LevelCheckSeconds = 1.0,
    KeepaliveSeconds = 2.0,

    -- Game-thread tick for smoothing remote players (milliseconds).
    TickMs = 16,

    -- Levels where nobody is shown or sent (main menu).
    ExcludedLevels = { Lobby = true, Entry = true },

    -- Skeletons streamed per player: the body plus independently animated parts (hair etc.).
    MaxTracks = 4,

    -- Run SBCoop from functions the game itself calls on its game thread every frame (FrameHook, 1.2.17): its tick and
    -- the pose work run there, once per frame. In play only a tiny watchdog runs on UE4SS's async thread (4 times a
    -- second, no calls); while the game's functions stop (menus, loading, a pause or cutscene that stops them) it ticks
    -- from the background 4 times a second. Up to 1.2.16 the mod queued its work from that thread about 360 times a
    -- second (ExecuteInGameThread), which UE4SS 3.0.1 is not safe for: the crash of 2026-11-29 23:55. Off: the
    -- background tick only, at the old rate (crash-prone).
    GameThreadHooks = true,
    -- Send your pose as the game draws it (each part's finished pose, physics included), found and checked once in
    -- game. Off: each part's local pose array, as up to 1.2.15, whose physics bones (the ponytail chain) are an
    -- animation-only pose for part of each frame: the copy's ponytail flipped between the two.
    SendDrawnPose = true,

    -- Parts with their own animation blueprint (hair, earrings) run it on the copies of other players, so
    -- their physics moves with the copy's own movement, the same physics as on the owner's game. Parts whose
    -- mesh path contains one of these replay the owner's streamed motion instead (the sword, and the hairpin
    -- that is the sword: they change shape in combat).
    ReplayedParts = { "/Weapon/" },

    -- Others see the outfit the game's own equipment menu has on (nano suit, hair, earrings, glasses), not an
    -- outfit mod's: your mods stay on your screen. coop_outfit worn / game switches it (saved in settings.txt).
    SendGameOutfit = true,
    -- Where each item's stock meshes are listed (nil: the CustomNanosuitSystem mod's Cosmetics folder of this game).
    VanillaCatalogFolder = nil,
    -- Learn what the game itself dresses you in from its own NotifyBP_SetMesh (a post-hook that only reads). Off:
    -- only the save being played says what you have equipped.
    WatchGameMeshes = true,

    -- While you are in one of the game's cutscenes, the other players (and the mirror) are hidden and your pose is
    -- not sent; they come back when it ends.
    HideOthersInCutscenes = true,

    -- Other players off your screen are hidden and their pose is not drawn (a saving); they are shown again once they
    -- come within your screen's width plus this margin (percent), before they enter the picture (1.2.24).
    HideOffscreen = true,
    OffscreenMarginPercent = 10,
    -- While you sit in a chair, a player sitting in the same seat is hidden for you; shown again this long after they
    -- left it (seconds; 1.2.24). Resting in a chair is not a cutscene: the others stay shown.
    SeatShareCooldownSeconds = 2,

    -- Sound sharing (1.2.24): the sounds the game plays on your Eve (footsteps for your outfit and the ground, sword
    -- swings, parries, combat voice) play on the others' copy of you, in 3D with distance falloff, and theirs on your
    -- copies of them. Story dialogue is never shared. coop_dump's "sound sharing" lines say what happened.
    ShareSounds = true,

    -- Remote players further than this jump instead of gliding (cm).
    TeleportDistance = 800,

    -- `coop_mirror` shows a copy of yourself this far to your right (cm), to test alone.
    MirrorOffset = { X = 0, Y = 150, Z = 0 },

    -- Log extra detail to UE4SS.log.
    Debug = false,
}
