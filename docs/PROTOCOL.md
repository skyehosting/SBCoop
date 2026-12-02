# SBCoop wire protocol (version 2)

Transport: **UDP**, default port **25560**. Version 1 (1.0.x) used TCP and cannot talk to version 2.
1.1.0 switched because a router whose UDP forward worked did not pass the TCP connection.

## UDP transport

Every datagram is at most 1200 bytes and starts with a type byte; integers are big-endian.

| Type | Layout | Meaning |
|---|---|---|
| `0x10` CONNECT | `"SBC"` `2` `u32 nonce` `u32 cookie`, then (1.2.0) the auth block in bytes 13..46, padded to 64 bytes | Client hello; resent every 500 ms, given up after 12 s (a dial by invite code has its own cadence, see below). |
| `0x11` CHALLENGE | `u32 nonce` `u32 cookie` | The host's cookie for this address (keyed hash, 10 s buckets). The padded CONNECT and the cookie stop a spoofed address from making the host send more than it received. |
| `0x12` ACCEPT | `u32 nonce` `u32 session` | Connected. Sent again if the same CONNECT arrives again. |
| `0x13` REFUSE | `u32 nonce` `reason` (≤ 48 ASCII) | E.g. `relay full`, `the session is closing` during a close, or (1.2.0) `this host uses invite codes: ask for one`. |
| `0x14` PUNCH | `"SBP"` `2` 8 zero bytes `u32 round` 7 zero bytes (24 bytes) | 1.2.0: an in-game host opening its router toward a joiner. Nobody answers it. |
| `0x01` DATA | `u32 session` `u32 seq` `bytes` (≤ 1191) | One numbered piece of the reliable stream. |
| `0x02` ACK | `u32 session` `u32 cumulative` `u32 mask` | All pieces below `cumulative` arrived, plus the 32 after it set in `mask`. |
| `0x03` FRAG | `u32 session` `u32 msgId` `u16 index` `u16 count` `bytes` (≤ 1187) | One part of an unreliable message (≤ 256 parts). A message with a missing part is dropped. |
| `0x04` BYE | `u32 session` | Closing. |

The **reliable channel** carries the framed messages below as one ordered byte stream: resent
after a timeout that backs off, a window of 512 pieces, and the peer is given up after 15 s
without an acknowledgement. Everything except `P`, `S` and `N` uses it. `P` (poses), `S` (sounds) and
(1.3.0) `N` (enemy poses) go on the **unreliable channel**: a lost pose is not resent, the next one replaces it. An ICMP "port unreachable" at the
handshake is reported as "refused (no SBCoop host on that port)"; a host ignores it.

## Framing

Each message on the reliable channel is one frame: a 4-byte big-endian unsigned length `N` (1..262144) followed by `N`
bytes of UTF-8 text. A frame never contains a NUL byte: UE4SS's exported Lua string calls are not
binary-safe, so every payload is text. Fields are separated by `|`; the last field of a message
may itself contain `|`, so receivers split with a limit.

## Client → relay

| Message | Meaning |
|---|---|
| `H\|<proto>\|<name>` | Hello. Must be the first frame, within 10 s. `proto` is `2`. |
| `L\|<level>` | The level (persistent map name) the client is on now; empty = none (menu, loading). |
| `A\|<blob>` | Appearance (meshes, materials, skeleton tracks). Cached by the relay. ≤ 128 KiB. |
| `P\|<blob>` | Pose and transform snapshot. Not cached. ≤ 192 KiB. |
| `S\|<blob>` | Sounds (1.2.24): the sounds your game started on your character this frame. Not cached, droppable. ≤ 8 KiB. Older relays drop it. |
| `K` | Keepalive, sent every 2 s. The relay answers `K`. |
| `R\|<room>` | 1.2.26, dedicated relay only: join a room (`""` = the public room; letters, digits, `-`, `_`, at most 64). Answered with `M`. An in-game host ignores it. |
| `B\|<on>\|<friendM>\|<enemyM>` | 1.3.0, reliable: your interest in friends' enemies. `on` is `0` or `1`; `friendM` (a friend's enemies reach you only while that friend is this close) and `enemyM` (only the enemies this close to that friend) are metres, 1 to 200. Sent after the welcome (after `H`/`L`), on any change of the three, and after a reconnect. The relay keeps the latest per peer. |
| `N\|<eid>\|<blob>` | 1.3.0, unreliable (droppable): one enemy's pose, a pose blob (the `P` format) with one track, id 0, whose root is the enemy mesh's world transform. `eid` 1 to 255, the sender's own numbering. ≤ 24 KiB. |
| `O\|<eid>\|<class>\|<name>\|<blob>` | 1.3.0, reliable: that enemy's look (an appearance blob of one track), its class short name and its object name (`class` and `name`: letters, digits and `_`, at most 96 each). ≤ 32 KiB. Not cached: the sender resends it every few seconds and when `D` rises. |
| `Z\|<eid>` | 1.3.0, reliable: that enemy is gone (died, despawned, out of range, over the cap, streaming stopped). |

## Relay → client

| Message | Meaning |
|---|---|
| `W\|<yourId>\|<proto>\|<motd>` | Welcome, sent after a valid hello. |
| `E\|<reason>` | Error; the relay closes the connection after it. |
| `J\|<id>\|<name>` | A peer is now on your level. Its cached `A` follows if it has one. |
| `X\|<id>` | A peer left your level or disconnected: despawn it. |
| `V\|<id>\|<level>\|<name>` | Roster (1.2.20): a peer of the session and the level it is on (empty: none), whatever your level. Sent for every other peer after `W`, and to everyone whenever a peer says hello or changes level. Older clients ignore it. |
| `G\|<id>` | Roster (1.2.20): a peer left the session (or your room). |
| `M\|<room>\|<players>` | 1.2.26: the room you are in now and how many are in it. The roster, joins and leaves are per room. Players further apart than the relay's `--near` (50 m) get each other's poses only as keyframes and none of each other's sounds. |
| `A\|<id>\|<blob>` | A peer's appearance. |
| `P\|<id>\|<blob>` | A peer's pose. |
| `S\|<id>\|<blob>` | A peer's sounds (1.2.24), only from peers on your level. |
| `K` | Keepalive answer. |
| `D\|<on>\|<enemyM>` | 1.3.0, to a sender, reliable, on change only (and on its welcome when `1`): `1` while at least one other peer on your level (and room, dedicated relay) has `B` on and you are within its `friendM` (dedicated relay: by the locations in the last poses, a peer with no pose yet counts as in range; in-game host: the level alone). `enemyM` is the largest `enemyM` among those peers (`0` with `D\|0`). Stream your enemies only while it is `1`. The dedicated relay recomputes it on `B`, level, room, join and leave at once, and on moves at most once a second per peer. |
| `N\|<id>\|<eid>\|<blob>` | 1.3.0: an enemy's pose from peer `id`. |
| `O\|<id>\|<eid>\|<class>\|<name>\|<blob>` | 1.3.0: an enemy's look from peer `id`. |
| `Z\|<id>\|<eid>` | 1.3.0: that enemy of peer `id` is gone. |
| `Q\|<reason>` | The session is over (the host closed it, or the relay is shutting down): do not reconnect. `reason` is printable ASCII without `\|`, at most 64 characters (see "Closing a session"). Clients that do not know `Q` (1.1.0) ignore it. |

## Relay rules

- `A` and `P` from a client go only to other clients whose level equals the sender's non-empty
  level. That is the level filter: a player on another map never appears and costs no bandwidth.
- On a level change the relay sends `X` both ways between the client and the peers of the old
  level, then `J` (+ cached `A`) both ways with the peers of the new level.
- Names: printable ASCII without `|`, at most 24 characters, else `Player`. Levels: printable
  ASCII without `|`, at most 128 characters.
- Limits: 32 clients (configurable), 20 s without any datagram closes a client, an outbound backlog
  over 1 MiB drops that client's `P` messages, over 4 MiB disconnects it. Oversized or malformed
  frames close the connection.
- The relay never interprets blobs. Blob formats belong to the mod (see `docs/BLOBS.md`).
- Enemy streaming (1.3.0): `N`, `O` and `Z` go only to peers on the sender's level (and room, dedicated relay)
  whose `B` is on. The dedicated relay sends `N` only to receivers within their own `friendM` of the sender (by
  the locations in the last poses; no location yet: sent); `O` and `Z` go to every such peer. Nothing of them
  is cached. An `N` over 24 KiB, an `O` over 32 KiB, an `eid` outside 1..255, a bad `class` or `name`, or a
  malformed `B` is dropped silently (counted); the link stays open. Older relays and clients ignore these kinds.
  The dedicated relay says its version (1.3.0) when it starts; enemy streaming needs a 1.3.0 relay.

## Closing a session

The in-game host closes gracefully when the mod calls `SBNet_HostClose(reason)`, and the dedicated
relay does so on Ctrl+C, on SIGTERM when it was started with `--end`, or on `RelayServer.stop()`
(reason `relay shutting down`):

1. `Q|<reason>` goes on the reliable channel to every client with a live link that was not refused
   and is not already being closed, greeted or not (since 1.2.0: a client whose hello is still on its
   way must stop too). The sender cleans the reason: every byte that is not printable ASCII, and every
   `|`, is dropped; spaces are trimmed; it is cut to 64 characters; an empty result becomes `session closed`.
2. Each link is flushed until its reliable backlog is empty (the client acknowledged everything,
   the `Q` included) or 2 s have passed, then gets `BYE` three times (one lost `BYE` must not leave a
   player waiting for its 20 s silence limit). Nothing else is sent after the `Q`. While closing, the
   dedicated relay hands every datagram straight to its socket, so a `BYE` can never overtake a `Q`
   resend still waiting in asyncio's send queue.
3. The socket closes and the relay stops: the in-game host within 2.5 s of the request, the
   dedicated relay within about 2.5 s. Meanwhile a `CONNECT` gets REFUSE `the session is closing`,
   which 1.2.0 clients treat exactly like `Q`. The in-game host then reports the event `C|<n>`
   (`n` players were told).

`SBNet_HostClose` never blocks the game: the close runs on the host's thread, and `SBNet_HostInfo`
reports `closing` until it has finished. Until then `SBNet_HostStart`, like the dedicated relay's
`RelayServer.start()`, is refused with `the last session is still closing`. An immediate
stop (`SBNet_HostStop`) sends only `BYE` (three times), and so does the dedicated relay on a plain
SIGTERM (a restart by a service manager); a killed relay sends nothing. Clients treat those as a lost
connection and may reconnect. A client that disconnects also sends `BYE` three times.

## Invite codes and hole punching (1.2.0)

Friends join an in-game host with no port forward and no server of ours: the host shows an invite code,
the joiner's game answers with a reply code, the host accepts it, and both routers open by hole punching.
Protocol stays version 2: every change is additive. A 1.1.0 host or `relay/sbcoop_relay.py` reads only
bytes 0..12 of a CONNECT and drops datagrams from unknown addresses; a 1.1.0 client ignores what it does
not know. The dedicated relay admits anyone with its address (open admission), ignores the auth block
and never sends PUNCH.

### CONNECT auth block (the CONNECT is still exactly 64 bytes)

| Bytes | Field |
|---|---|
| 0 | `0x10` |
| 1..3 | `"SBC"` |
| 4 | version `2` |
| 5..8 | nonce (BE32) |
| 9..12 | cookie (BE32, 0 on the first try) |
| 13 | auth kind: `0` none (1.1.0), `1` invite, `3` local (the host's own loopback client) |
| 14..21 | reserved, zero |
| 22..37 | tag: the first 16 bytes of HMAC-SHA256(secret, `"SBC2"` ‖ kind ‖ bytes 14..21 ‖ nonce ‖ cookie ‖ player id) |
| 38 | flags, zero |
| 39..46 | player id: 8 random bytes per install (all zero = none) |
| 47..63 | zero |

The secret of kind 1 is the 8-byte invite token; of kind 3 a 16-byte local key the host makes at each
start (BCryptGenRandom) and hands to its own client inside the game process. The tag is computed again
after a CHALLENGE (new cookie). A dial by address sends kind 0 without a player id, except the host's own
client dialing 127.0.0.1 on the hosted port, which sends kind 3.

### Admission on the in-game host (invite mode is the default; `open` is 1.1.0 behaviour)

Every CONNECT is decided in this order, before its version, the close, the cookie or the capacity:

1. A trusted source is admitted: the host's own loopback client presenting kind 3 with the local key
   (127.0.0.1 is not trusted by address); a source inside one of the host's own adapter subnets that is a
   private network (10/8, 172.16/12, 192.168/16, 169.254/16, prefix 8 or longer; from GetAdaptersAddresses);
   a source inside an opt-in trusted range (setting `trusted_ranges`, empty by default).
2. Kind 1 with a valid tag for the current invite token is admitted.
3. Kind 0 from anyone else gets REFUSE `this host uses invite codes: ask for one` (at most one per source
   endpoint per 10 s, at most 20 a second in all; 45 bytes, under the 64-byte CONNECT: no amplification)
   and the event `T|<a.b.x.x>` once per source IP.
4. Anything else (a bad tag, an unknown kind) is silent. 8 bad tags from one endpoint in 60 s ignore it for
   60 s, never an endpoint the host is punching. At most 2000 tag checks a second for endpoints it is not
   punching. Each limiter holds at most 512 entries (the least recently used goes first).

Then, as before: the version, `the session is closing` during a close, a lost ACCEPT sent again, the
CHALLENGE cookie, `relay full`. Every answer goes to the observed source of the CONNECT (peer-reflexive).
A token or local key that was never made (all zero) admits nobody.

### PUNCH 0x14 (24 bytes)

`[0] 0x14`, `[1..3] "SBP"`, `[4] 2`, `[5..12]` zero, `[13..16]` round (BE32), `[17..23]` zero. Only an
in-game host sends it, only to endpoints from a verified reply code or a stored friend record. Nobody
answers it. A dialing joiner that gets a PUNCH from the host's IP (the invite's public or LAN IP) on any
port adds that source as a candidate (peer-reflexive) and sends it a CONNECT at once (at most 4 a second).

### STUN (RFC 5389, RFC 5780 attributes)

20-byte header, top two bits zero, magic cookie `0x2112A442`, 96-bit transaction id. Binding request
`0x0001`, success `0x0101`. XOR-MAPPED-ADDRESS `0x0020` (port XOR `0x2112`, IPv4 address XOR the cookie),
MAPPED-ADDRESS `0x0001`, CHANGE-REQUEST `0x0003` (request, 4 bytes: `0x04` change IP, `0x02` change port),
OTHER-ADDRESS `0x802C` (CHANGED-ADDRESS `0x0005` when it is missing), RESPONSE-ORIGIN `0x802B`; attribute
lengths exclude the padding to 4 bytes. A datagram is STUN only if it comes from the server asked (or, for a
change request, from the address that should answer it), carries the cookie at offset 4 and matches an
outstanding transaction (late copies of the last 32 finished ones are taken too, so they reach nobody else).
STUN never reaches the link (a Binding success starts with `0x01`, like DATA). The parser is bounded (at
most 548 bytes, the length field must match) and IPv4 only; it rejects 0/8, multicast, 240/4 (broadcast)
and port 0. A request is sent at 0, 500 and 1500 ms and has no answer at 2500 ms.

STUN servers (settings `stun_servers`, `stun_change_servers`; `host:port,...`): by default
`stun.l.google.com:19302,stun.cloudflare.com:3478` for the mapping (two operators, so two IPs) and
`stun.sip.us:3478,stun.pure-ip.com:3478,stun.freeswitch.org:3478` for the filtering test. Names are looked up
on threads of their own, waited for at most 2 s at a host start and 1 s at a dial (kept 10 minutes; a name
that did not resolve is tried again after 30 s); a dial never waits for a STUN answer.

### Codes (Crockford Base32, groups of 6 joined by "-")

Alphabet `0-9 A-Z` without `I L O U`. Decoding is case-insensitive, reads `O` as `0` and `I`/`L` as `1`,
ignores `-`, spaces, tabs, CR and LF, takes at most 256 characters, and checks the prefix case-insensitively.
CRC-16/CCITT-FALSE (polynomial `0x1021`, init `0xFFFF`, no reflection, no xorout), stored big-endian.

- Invite `SBJ1-` + 24 bytes: `[0] 0x11`; `[1..4]` public IPv4 (`0.0.0.0` = LAN only); `[5..6]` public
  port; `[7..10]` LAN IPv4; `[11..12]` LAN port; `[13]` flags; `[14..21]` the 64-bit invite token;
  `[22..23]` CRC over bytes 0..21.
- Reply `SBA1-` + 20 bytes: `[0] 0x12`; `[1..4]` public IPv4; `[5..6]` public port; `[7..10]` LAN IPv4;
  `[11..12]` LAN port; `[13]` flags; `[14..17]` tag = the first 4 bytes of HMAC-SHA256(token, `"SBA1"` ‖
  bytes 0..13); `[18..19]` CRC over bytes 0..17.
- Flags byte: bits 0-1 mapping (0 unknown, 1 endpoint-independent, 2 endpoint-dependent, 3 no NAT); bit 2
  port kept; bit 3 LAN only (no STUN answer); bits 4-5 filtering (0 unknown, 1 independent, 2 address,
  3 address and port); bits 6-7 zero (set: a newer layout).
- Typed decode errors: `mistyped` (CRC, length, alphabet), `newer_version` (another version digit, an unknown
  kind byte, flags bits 6-7), `wrong_kind` (an invite where a reply is expected or the reverse),
  `tag_mismatch` (a reply made for another invite), `bad_address` (0/8, multicast, 240/4, port 0).
  Accepting a reply can also say `own_endpoint` (the host's own), `unreachable` (nothing usable to punch),
  `busy` (8 bursts already) or `closing`.
- A log line shows a code only as `SBJ1-…-XXXX` (its last 4 characters).

### Punching and knocks (the host)

- `coop_accept <reply>`: CRC first, then the tag against the current token; a reply naming the host's own
  public (or LAN) endpoint is refused. Then a PUNCH every 250 ms for 60 s to the reply's public endpoint,
  plus its LAN endpoint only when that address lies in one of the host's LAN subnets and its port is 1024
  or higher; at most 8 bursts at once; a burst ends once its joiner connects; the same reply again restarts
  its 60 s. The answer names the masked target (`letting 203.0.x.x through for 60 s`).
- Knocks (`SBNet_HostAllow`): each remembered friend (at most 32) gets one PUNCH every 15 s while hosting
  (the first at once) to its stored endpoints, paused while it is connected. After a friend's link drops,
  its last observed endpoint is knocked too, for the rest of the session.
- The host never punches loopback, its own endpoints, or a private address outside its own LAN subnets.

### The joiner's dial (SBNet_ConnectCode)

- The dial socket binds `client_port` (default 25562) with SO_EXCLUSIVEADDRUSE and SIO_UDP_CONNRESET off.
  When another program holds the port, an OS port is used at once and SBNet_ConnectCode returns ok with
  the warning `UDP port 25562 is busy (another copy of the game?); using port N, so your reply code lasts
  this session`; when it is the game's own previous dial still letting the port go, the dial waits for it
  up to 1 s.
- Candidates: the invite's public endpoint; its LAN endpoint when the invite is LAN only, when this PC's STUN
  fails, when both public IPs match, or when the LAN address is in one of this PC's subnets; and
  peer-reflexive sources (at most 8 in all). Nothing is ever sent anywhere else.
- A kind-1 CONNECT to every candidate every 1 s for 180 s (60 s for a remembered host), then every 15 s;
  it gives up after 30 minutes. STUN runs alongside from the start (mapping only; a recheck every 5 minutes;
  a changed reply code is announced only after a second agreeing answer from the same server, 2 s later).
- The first source that answers CHALLENGE with our nonce is locked onto: its CONNECT is resent every 500 ms,
  and without its ACCEPT for 5 s it is let go. PUNCHes seen without a CHALLENGE for 10 s mean one-way.
  CHALLENGE and REFUSE count only from a candidate or the invite's IPs, ACCEPT only from the locked source.
- Once connected, the socket is `connect()`ed to the host endpoint actually used and the usual link runs.
  `SBNet_ClientInfo` keeps reporting that endpoint and the path (`lan`, `public`, `reflexive`).

### Network check (coop_netcheck)

Mapping: the mapping servers asked at once from the same socket; two with different IPs that report the
same address mean endpoint-independent, different addresses endpoint-dependent; port kept when the reported
port is the socket's; no NAT when the reported address is this PC's. Filtering: on the first change server
that answers a plain request with a usable OTHER-ADDRESS, a change request for IP and port and one for the
port only go out together: the first answered means independent; else the second means address; else (both
unanswered) address and port; a refused or ignored change request leaves it unknown. Each server is
compared only with its own earlier answers. The check runs on the host socket while hosting, on the live
dial socket while dialing, else on a temporary socket (client_port, or an OS port when that is taken), and
never longer than 15 s. The host measures mapping and filtering at its start; its invite is LAN only until
then (event `M`).

### Host events (SBNet_HostPoll)

| Event | Meaning |
|---|---|
| `M\|<flags>\|<public ip:port>\|<servers>` | The mapping was found or changed (flags: the decimal flags byte; up to 3 server names). |
| `U\|<reason>` | No STUN server answered the first check. |
| `F\|<playerIdHex>\|<name>\|<observed ip:port>\|<lan ip:port>` | A greeted joiner with a player id (never the host's own client); `0.0.0.0:0` when its LAN endpoint is unknown. |
| `T\|<a.b.x.x>` | Someone tried without a code (once per IP). |
| `C\|<n>` | A close finished; `n` players were told. |

At most 64 wait; when the queue is full, a `T` is dropped first.

### The DLL's Lua contract (SBNet_*; all non-blocking; NUL-free text; nil, "" or false on failure)

| Binding | Returns |
|---|---|
| `SBNet_Configure(key, value)` | ok, error. Keys `stun`, `stun_change` (`""` restores the DLL's list), `admission` (`invite`/`open`, also applied to a running host), `trusted`, `client_port` (1024..65535), `player_id` and `invite_token` (16 hex, not all zero). A bad value is refused without echoing it. |
| `SBNet_RandomHex(bytes)` | 2*bytes lowercase hex (BCryptGenRandom; bytes 1..32), or nil. |
| `SBNet_HostStart(port, maxClients, hostName)` | ok, error. The welcome's motd is `<hostName>'s game`. |
| `SBNet_HostClose(reason)`, `SBNet_HostInfo()` | As in phase 1. |
| `SBNet_HostPoll()` | The next host event, or nil. |
| `SBNet_HostInvite(rotate)` | code, tokenHex, error (code `""` while the host starts, or with no address at all). |
| `SBNet_HostAccept(code)` | ok, message (the masked target or a typed error), pair verdict. |
| `SBNet_HostAllow(record)` | ok, for `<playerIdHex>\|<pub ip:port>\|<lan ip:port>`. |
| `SBNet_HostForget(playerIdHex or "all")` | How many friends were dropped. |
| `SBNet_HostNetwork()` | flags, public, lan, ageSeconds (-1 before an answer); nil when not hosting. |
| `SBNet_NetCheck()`, `SBNet_NetCheckResult()` | ok, error; state (`idle`, `running`, `done`, `failed`), summary, error. |
| `SBNet_ConnectCode(code, remembered)` | ok, error (ok with a text: a warning to show). `SBNet_State`, `SBNet_Send` and `SBNet_Poll` work as for `SBNet_Connect`. |
| `SBNet_ClientInfo()` | phase (`idle`, `stun`, `dialing`, `answering`, `locked`, `connected`, `failed`), flags (host << 8 \| own), punches, path, replyCode, hostEndpoint, warning. |
| `SBNet_ReadCode(code)` | kind (`invite`, `reply`, `""`), summary (masked addresses), error. |
| `SBNet_CopyText(text)`, `SBNet_PasteText()` | ok; the clipboard's text, or nil (see docs/SECURITY.md). |
| `SBNet_ClipboardWatch(on)`, `SBNet_ClipboardReply()` | ok; the reply code copied since the watch started (in its printed form, once per copy), or nil. Auto-accept's clipboard watch (see docs/SECURITY.md); off drops a code not yet taken. |
