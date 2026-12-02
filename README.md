# SBCoop: see your friends in Stellar Blade

A co-op mod for **Stellar Blade (PC)**. Every player keeps their own single-player game; the other players appear in
your world as live copies of their Eve: same outfit, hair and accessories, every animation, their footsteps and sword
sounds in 3D. Copies cannot collide with you, hurt you or be targeted. Since 1.3.0 you can also see the enemies a
nearby friend is fighting.

> Our little co-op project. Anyone is welcome to try it, report what they find and send pull requests.

## Download and install

1. You need Stellar Blade on Steam with **UE4SS 3.0.1** installed (the same setup outfit mods use), with its console
   enabled.
2. Download the latest `SBCoop-<version>.zip` from [Releases](../../releases).
3. Extract it into the game folder, the one that contains `SB.exe`
   (for example `C:\Program Files (x86)\Steam\steamapps\common\StellarBlade`). Choose "replace" if asked.
4. Start the game, open the console (F10 or ~) and type `coop_help`.

Everyone who plays together should run the same version. The full player guide is in
[`mod/SBCoop/README.txt`](mod/SBCoop/README.txt) (also inside the zip).

## Playing together

- **One player hosts:** `host`, then sends the invite code it copies (`coop_join SBJ1-...`). No port forwarding is
  needed: both games open the way from the inside.
- **Or run a relay** (a small server everyone connects to): `relay/sbcoop_relay.py` with its settings file
  `relay/sbcoop_relay.ini`. Python 3.11+, standard library only. See [`docs/HUB-SERVER.md`](docs/HUB-SERVER.md).
  Players join it with `connect <server-ip>[:port]`.

## Commands

| Command | What it does |
| --- | --- |
| `host` / `coop_join <code>` / `connect <ip>` | host, join by invite code, join by address |
| `coop_status` / `coop_disconnect` | who is connected / leave |
| `coop_name <name>` | the name others see |
| `coop_mirror` | a copy of yourself next to you, to test alone |
| `tp [<n>\|<name>\|back]` | jump to a player |
| `coop_enemies on\|off` | see the enemies a nearby friend fights |
| `coop_enemyrange friend\|enemy <m>` / `coop_enemyopacity <0-100>` | enemy streaming ranges / how copies are drawn |
| `coop_perflog [seconds\|off]` | record frame times to find hitches |
| `coop_dump` | write what the mod sees to `coop_dump.txt` (attach it to bug reports) |

`coop_help` in game lists every command.

## How it is built

| Part | Where | What |
| --- | --- | --- |
| The mod | `mod/SBCoop/Scripts` | UE4SS 3.0.1 Lua: reads your character, builds and moves the copies |
| Native module | `native/src` | `SBCoopNet.dll` (C++20, MSVC): UDP transport, NAT traversal, pose codec, sound tap, perf recorder |
| Relay | `relay/sbcoop_relay.py` | the dedicated relay server |
| Docs | `docs/` | wire protocol, data formats, security notes, hub guide |

### Build and test

- **DLL:** `python tools/build_native.py` (Visual Studio 2022 Build Tools; no vcvars or batch files needed).
- **Tests:** `python -m unittest discover -s tests -t .` (the Lua tests run the mod against fake UE4SS objects;
  the native and relay tests run over real loopback UDP).
- **Release zip:** `python tools/package.py` writes `dist/SBCoop-<version>.zip`.

## Contributing

Pull requests are welcome: bug fixes, smoother movement, new co-op features, docs. Read
[`CONTRIBUTING.md`](CONTRIBUTING.md) first. In short: keep the mod hitch-free, add a test that fails without your
change, and keep the tests green.

## License

[CC BY-NC-SA 4.0](LICENSE): share and change it freely, credit the project, **no commercial use** (no selling, no
monetizing), and anything you share from it stays under the same license.

Not affiliated with or endorsed by SHIFT UP, Sony Interactive Entertainment or the UE4SS project. No game files are
included.
