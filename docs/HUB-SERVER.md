# Running the SBCoop hub (or any dedicated relay)

The hub is the mod's public server: a dedicated relay that every player reaches with `coop_hub` (also
`coop_join hub` or `connect hub`). Anyone can run their own the same way and give friends its address
(`connect <ip>[:port]`). An in-game host (`host`) keeps working as before.

## What the relay does, and what each game does

- **The relay** keeps track of who is connected and which level and room each player is in. It forwards each
  player's look, pose and sounds to the players in the same room on the same level, keeps each look for
  latecomers, and drops players who go silent. It never simulates or interprets anything.
- **Enemy streaming (1.3.0)**: the relay also tells each player whether someone near them wants their enemies, and
  forwards the enemies' looks and poses only to the players of that level and room who switched it on (see
  "Enemy streaming" below).
- **Each game** reads its own player (pose, look, sounds), builds and animates the copies of the others, and runs
  everything else (tp, cutscenes, chairs, smoothing).

Your home address is never shown to other players: they only ever talk to the relay.

## Rooms

- Everyone starts in the **public room**.
- `coop_room new` makes a private room and copies `coop_room join <code>` for your friends; only its members see
  each other. `coop_room leave` goes back to the public room. A room is kept across reconnects.
- Room codes are not passwords in a strong sense: anyone who has the code is in. Share them only with friends.

## Traffic

Each player sends about 150-350 KB/s while someone sees them. The relay forwards it to the others in the same
room and level, so traffic grows with the number of players who are together.

- Players further apart than `--near` metres (default 50) on one level get each other's poses only as keyframes
  (about once a second) and none of each other's sounds.
- The relay drops pose updates for a player whose connection cannot keep up, and disconnects one that falls
  4 MiB behind.
- Players can lower their own send rate (Config.lua `PoseSendHz = 30` halves it).
- Pick a host plan with unmetered or generous outbound traffic. Rough guide: 4 players together for an hour is
  about 10 GB out.

## The settings file

The relay reads its settings from `sbcoop_relay.ini`, beside `sbcoop_relay.py`. If the file is not there when the
relay starts, the relay writes one with the defaults (and says so in its log), so uploading the `.py` alone is
enough. Edit the file, save it, then restart the relay. Every setting has a note above it:

| Setting | Default | What it does |
| --- | --- | --- |
| `port` | empty | UDP port players connect to. Empty: the panel's port (`SERVER_PORT`), else 25560. |
| `host` | `0.0.0.0` | Address to listen on (every network card). |
| `max_players` | `32` | Most players connected at once (1-256). |
| `motd` | `SBCoop relay` | Message players see when they connect. |
| `near_metres` | `50` | Closer than this on one level: every pose and sound; further: about one pose a second. |
| `verbose` | `no` | `yes` logs every join, level change and leave (room names are never logged). |
| `stop_means` | `restart` | What `stop` (a panel's stop or restart, SIGTERM) does: `restart` (players reconnect when it is back) or `end` (the session ends). |

A command-line option (`--port`, `--host`, `--max-clients`, `--motd`, `--near`, `--verbose`, `--end`) wins over the
same setting in the file; `--config <file>` reads another file. A mistake in the file (a word where a number goes,
an unknown setting) stops the relay at start with a line naming the file and the setting.

## On a Pterodactyl panel

1. Create a server from a generic Python egg (Python 3.11 or newer; the relay uses only Python's standard library,
   nothing to `pip install`).
2. Give it a **UDP** port allocation (the relay speaks UDP only). The mod's default port is 25560.
3. Upload `sbcoop_relay.py` and `sbcoop_relay.ini` (in every release zip at `Mods/SBCoop/Relay/`; also in this
   repository's `relay/` folder).
4. Startup command: `python3 sbcoop_relay.py`
   The port comes from the panel (`SERVER_PORT`) while `port` is empty in the settings file.
5. Started detection (the egg's "done" text): `listening on UDP port`. Since 1.3.0 the relay names its version
   in that line (`SBCoop relay 1.3.0 listening on UDP port 25560 ...`), so an older "done" text of
   `SBCoop relay listening on UDP port` no longer matches: change it to `listening on UDP port`.
6. Edit `sbcoop_relay.ini` in the panel's file manager (for example `max_players = 64`, `motd = SBCoop hub`), then
   restart the server.
7. Stop command: `stop`. The panel types it for a stop and for a restart alike, so with `stop_means = restart` it
   only says goodbye: players' games reconnect by themselves when the relay is back (a restart or an update goes
   unnoticed but for a short wait). To close the hub for good, type `end` on the panel's console instead: players
   are told the session ended and stop reconnecting.

## On any other box

Put `sbcoop_relay.py` and `sbcoop_relay.ini` in one folder, set `port` (for example `port = 25560`) and the rest in
the file, and run `python3 sbcoop_relay.py` there, with that UDP port reachable from the internet (a rented server
usually is; a box at home would need a port forward).

## Updating the relay

Replace `sbcoop_relay.py` and restart. Keep your `sbcoop_relay.ini`: the relay never overwrites it. The relay says
its version when it starts (`SBCoop relay 1.3.0 listening on UDP ...`).

## Enemy streaming (1.3.0): the relay must be updated

Players of SBCoop 1.3.0 can see the enemies a nearby friend fights. That needs the relay of 1.3.0 or newer: an
older one does not know the new messages and drops them, so nobody on it sees enemies (everything else keeps
working). Update the hub and every dedicated relay (replace `sbcoop_relay.py`, restart). An in-game host has it as
soon as the host plays 1.3.0.

What the relay does for it:

- Each player says whether they want enemies and their two ranges (`B`). The relay tells each player, on change
  only, whether at least one other player on their level and in their room wants enemies and is within that
  player's friend range (`D`); a player's game sends nothing while nobody does.
- The enemies' looks, poses and departures (`O`, `N`, `Z`) go only to the players of the sender's level and room
  who want them; poses only to those within their own friend range of the sender. Nothing is kept for latecomers
  (the sender sends each look again every few seconds). Oversized or malformed ones are dropped.
- Traffic: each streamed enemy adds one pose stream of about 25 updates a second (at most 3 enemies per player),
  only while someone near that player wants them.

The rows of each message are in `docs/PROTOCOL.md`.

## Pointing the mod at the hub

Set `HubAddress` in `mod/SBCoop/Scripts/Config.lua` to the server's address before building the release
(`"hub.example.com:25560"` or `"203.0.113.7:25560"`). Players then join with `coop_hub`. Without it, `coop_hub`
says the build has no hub.

## Limits

- An in-game host has no rooms: `coop_room` there says so after a few seconds.
- Rooms, the far-player rule and the hub need SBCoop 1.2.26 on the players' side; older versions still connect
  and are in the public room.
- Enemy streaming needs SBCoop 1.3.0 on both players' side and a relay of 1.3.0; older games ignore it.
- The relay is open: anyone with the mod and the address can join the public room. There are no accounts, chat or
  bans; what players send is checked and bounded (docs/SECURITY.md).
