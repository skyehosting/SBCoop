# SBCoop security notes

## Threat model

- **Who gets in.** The in-game host (`host`) admits by invite (the default since 1.2.0, see
  docs/PROTOCOL.md "Invite codes and hole punching"): its own client (a key that never leaves the game
  process), players on the host's own private network (its adapters' private subnets), players in an
  opt-in trusted range (`trusted_ranges`, empty by default), and anyone holding its current invite code.
  Everyone else gets the REFUSE `this host uses invite codes: ask for one` (rate-limited) or, with a bad
  tag, no answer at all. `coop_admission open` (or `admission=open`) brings back 1.1.0: anyone who knows
  the address joins. The dedicated relay (`relay/sbcoop_relay.py`) is always open: share its address only
  with friends, or put it behind a VPN or a firewall rule that admits only their IPs.
- **Trusted ranges are opt-in for a reason:** Hamachi (25/8), Radmin (26/8) and Tailscale (100.64/10) are
  public VPN networks that contain strangers; the mod warns when one is set.
- **Game traffic is not encrypted** (as in 1.1.0; a non-goal of 1.2.0). Admission is authenticated
  (HMAC-SHA256 tags); what players send after that is clear text on the wire.
- **No amplification:** every answer to a CONNECT is smaller than the 64-byte CONNECT, a spoofed source
  gets at most one REFUSE per 10 s (20 a second in all), a bad tag gets nothing, and nobody answers a PUNCH.
  The host punches only endpoints from a reply code that passed its CRC and tag, or a remembered friend's
  record, never loopback, its own endpoints or another private network.
- Peers are untrusted. Everything they send is bounded and validated before use:
  - frames: 1..262144 bytes, UTF-8, no NUL (relay and client); oversized or malformed frames
    close the connection;
  - appearance <= 128 KiB, pose <= 192 KiB (bytes), names <= 24 and levels <= 128 printable ASCII;
  - relay: client cap, hello timeout 10 s, idle timeout 20 s, outbound backlog (poses dropped
    over 1 MiB, client dropped over 4 MiB), reads bounded per round;
  - 1.2.0 handshake: the admission limiters (8 bad tags in 60 s ignore an endpoint for 60 s; at most
    2000 tag checks a second; 512 entries each, least recently used first), the STUN parser (at most 548
    bytes, the length must match, IPv4 only, no 0/8, multicast, 240/4 or port 0; an answer counts only from
    the server asked, with an outstanding transaction id), codes (at most 256 characters, CRC then tag),
    at most 8 accept bursts, 32 knocked friends, 8 dial candidates, 64 host events;
  - game client: inbound queue capped at 8192 frames and 16 MiB, poses dropped first;
  - pose text: strict decoder (bone counts <= 4095, index bounds, digit alphabet); track ids 0..7;
    remote pose data is written only into the puppet's own bone array, after the array was found
    and verified on our own component, through SEH-guarded copies;
  - appearance documents: strict decoder with component/slot/parameter limits; asset paths are
    only looked up and loaded as game assets, never as files.
- Nothing is executed from network data, and the mod writes only its own files
  (`Mods/SBCoop/settings.txt` with its `.bak` and `.tmp`, `Mods/SBCoop/codes.txt`, `Mods/SBCoop/coop_dump.txt`).

## Secrets

1.2.0 has three. None is ever committed: `settings.txt`, its `.bak`/`.tmp` and `codes.txt` are git-ignored
and `tools/package.py` ships only `README.txt` and `Scripts/*.lua`.

| Secret | Where | What it grants | Rotate it |
|---|---|---|---|
| Invite token (8 random bytes) | `settings.txt` `invite_token`, and inside every invite code (`codes.txt`, the clipboard, the console line) | Anyone holding the current invite code is admitted to your hosted sessions. | `coop_invite new`: while hosting the old code stops working at once; while not hosting the next `host` makes a new token. Do it at once whenever a code was posted where others could read it, or to shut out someone who has it (remembered friends need the new code too; `coop_forget <name>` drops their knocks). At least yearly otherwise. |
| Player id (8 random bytes) | `settings.txt` `player_id`, sent in each invite CONNECT | Hosts recognise your install by it (remembered friend, knocks). It admits nothing by itself. | Delete the `player_id` line and restart the game: a new one is made, and hosts treat you as a new player (no knocks for you until you join them again by invite code). Do it when a copy of your `Mods\SBCoop` folder is used on another PC (the mod warns when two players share one). |
| Local key (16 random bytes) | Memory of the game only, made at each `host` | Lets the host's own client in from 127.0.0.1. | Never stored, never sent (only its HMAC tag, on loopback): every `host` makes a new one. |

A reply code is not a secret of the joiner, but it names their public address; it is good only for the
invite it answers (its tag) and only to the host it is sent to.

Redaction: full codes appear only on the in-game console line, in `codes.txt` and on the clipboard.
`UE4SS.log` gets a code as `SBJ1-…-XXXX` (the last 4 characters) and addresses as `a.b.x.x`; automatic
console texts mask addresses too, except the host's own public address, which the console shows whole since
1.2.18 (asked for by the operator; the log still masks it). The UE console itself echoes a typed command line, which the game may
write to its own log; the mod cannot redact that.

`tools/package.py` runs gitleaks over the full git history and the mod folder before it builds a release
zip and refuses to package on a finding (2026-11-28: 4 commits, no leaks). `.env*` is git-ignored.

## What STUN servers and DNS see

To print an invite or a reply code the game asks public STUN servers what its address looks like from the
internet, and only then: while hosting, while dialing by invite code, and on `coop_netcheck`. Each server
sees this PC's public IP and UDP port and the time, nothing else (a STUN Binding request carries no
identity). Defaults: `stun.l.google.com` and `stun.cloudflare.com` for the mapping,
`stun.sip.us`, `stun.pure-ip.com` and `stun.freeswitch.org` for the filtering test; settings
`stun_servers` and `stun_change_servers` replace them. The PC's DNS resolver sees those names looked up.
The host repeats the mapping check every 5 minutes while it hosts. No server of ours exists, and nothing
else is sent anywhere except to the host or joiner named by a code.

## Clipboard

- A code is copied only in direct response to a command typed for it (`host`, `coop_invite`, `coop_join`,
  `coop_code`) and only within 10 s of it; background texts say `coop_code copies it` instead. Since 1.2.18
  the host's invite is copied as the friend's whole command (`coop_join <code>`), paste drops a leading
  `coop_join`, `connect` or `coop_accept`, and `host` prints and copies the invite with friends remembered
  too (`auto_print_code=false` still keeps it off the console).
- A copy also places the registered formats that keep it out of Windows' clipboard history and the cloud
  clipboard: `ExcludeClipboardContentFromMonitorProcessing` (any data), `CanIncludeInClipboardHistory` and
  `CanUploadToCloudClipboard` (each a DWORD 0), per Microsoft's "Cloud Clipboard and Clipboard History
  Formats".
- `coop_join paste` and `coop_accept paste` read the clipboard once, on that explicit command: at most
  1024 characters of its text, kept as printable ASCII.
- Auto-accept (on by default; `coop_autoaccept off`, saved as `auto_accept=false`) is the one time the mod
  watches the clipboard: only while hosting with invite admission, never while not hosting, while the
  session closes or with `coop_admission open`. What it reads, all inside SBCoopNet.dll's helper thread:
  - every 500 ms it compares `GetClipboardSequenceNumber` with the last change it handled, so nothing is
    opened while nothing changed, and what was on the clipboard before the watch started is not looked at.
    One exception: a program that supplies its copy only on demand (delayed rendering: Office, some chat
    programs) changes that number when the text is first rendered, so such a copy made before the watch
    started is looked at once another program pastes it;
  - a change that carries the registered format `ExcludeClipboardContentFromMonitorProcessing` or
    `Clipboard Viewer Ignore` (password managers set them, and so do the mod's own copies) or holds no
    `CF_UNICODETEXT` is skipped without opening the clipboard (`IsClipboardFormatAvailable`);
  - otherwise it opens the clipboard and asks for the size of the text (`GetClipboardData`, then
    `GlobalSize`: Windows has no call that gives the size alone). That call already makes a program that
    renders on demand produce its text (within half a second of the copy, while the watch is on), and
    Windows copies the whole text, of any size, into a block it lends the game process and frees later
    without wiping it. A text of more than 256 characters is then skipped: the DLL never reads it. A
    clipboard another program holds is tried again at the next look;
  - a text of at most 256 characters is read into the DLL's own buffer and kept only when it decodes as a
    reply code (CRC-checked); anything else is wiped with `SecureZeroMemory` and dropped there, and so are
    the copies the decoder made of it, so no other clipboard text ever reaches Lua, a log or a file.
    `SecureZeroMemory` covers the DLL's own copies, not the block Windows lends. Lua gets each copied reply
    code once (`SBNet_ClipboardReply`); turning the watch off drops one not yet taken.
- Why auto-accept lets in nobody that `coop_accept paste` would not: the copied code goes through the same
  accept path (`SBNet_HostAccept`), and a reply code verifies only against the host's current invite token
  (its HMAC tag), so a reply made for an older invite or for another host's is refused, and the host is told
  so. It removes the typing, not the check: a reply code that passes can only have been made by someone who
  holds the host's current invite code, who could be let in with `coop_accept paste` just the same (rotate
  the code with `coop_invite new` if it leaked). What changes is that the copy alone accepts: a program or a
  web page that puts a valid reply code on the clipboard does what typing `coop_accept paste` after it
  would. Hosts who do not want that type `coop_autoaccept off`.
- Every clipboard call runs on a helper thread of the DLL with a hidden message-only window (it owns the
  copy and answers the clipboard's messages, so no other program waits on the game). The game thread only
  hands a copy over, waits at most 0.2 s for a paste, and never waits for the watch; a clipboard that hangs
  makes the paste return nothing.

## Dependencies

- Runtime: none beyond the game, UE4SS (installed by the player) and the Python standard library
  (relay, Python 3.11 or newer). SBCoopNet.dll links only Windows system libraries (ws2_32, bcrypt for
  HMAC-SHA256 and BCryptGenRandom, iphlpapi for the adapter list, user32 for the clipboard).
- `tools/lua54/` is Lua 5.4.4 from RE-UE4SS v3.0.1 (MIT), used only to run the mod's Lua in tests.
  It is not shipped. It matches the version UE4SS embeds; update it when UE4SS updates.
- There is no CI and no remote repository (local git only), so Dependabot/Renovate and CI audit
  gates do not apply; the release gate above is the scanner that runs.
