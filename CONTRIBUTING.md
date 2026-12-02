# Contributing to SBCoop

Thanks for helping. Anyone may open an issue or a pull request.

## Reporting a problem

Open an issue with:
- your SBCoop version (the console says it at start: `SBCoop x.y.z loaded`) and your friend's;
- what you did, what you expected, what happened;
- `Mods/SBCoop/coop_dump.txt` (type `coop_dump` right after it happens) and the `UE4SS.log`;
- for stutter: `Mods/SBCoop/perflog.txt` (`coop_perflog 120` while it happens).

Check the files before attaching them: the mod never writes your account id or full public address to them, but your
character name and your friends' chosen names appear.

## Pull requests

1. **One change per pull request**, with a short description of what and why.
2. **A test that fails without your change** and passes with it (`tests/lua/` for the mod, `tests/test_*.py` for the
   DLL and the relay). Run everything before you push: `python -m unittest discover -s tests -t .`
3. **Hitch-free.** The mod runs inside the game's frame. No `FindAllOf` at a regular rate, no synchronous asset load
   at a regular rate, no engine call from UE4SS's async thread, no engine object kept across ticks without the
   `UObjects:hold`/`live` check, nothing heavy in one frame.
4. **Compatible.** Older mods and relays must keep working: new message kinds are ignored by older peers
   (`docs/PROTOCOL.md`); bump the version in `mod/SBCoop/Scripts/main.lua` (and `native/src/module_state.hpp` for the
   DLL) when behaviour changes.
5. **Match the code's style:** classes as tables with `__index`, dependencies passed into constructors, comments that
   say why.
6. **Never ship personal data**: no real IP addresses (use 203.0.113.x / 198.51.100.x in tests), no account ids, no
   local paths.
7. **No executables or scripts in releases** (`.exe`, `.bat`, `.cmd`, `.ps1`): `tools/package.py` refuses them.

By opening a pull request you agree that your contribution is licensed under the project's license,
[CC BY-NC-SA 4.0](LICENSE).
