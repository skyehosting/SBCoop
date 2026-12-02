"""Builds dist/SBCoop-<version>.zip and optionally installs it into the local game.

    python tools/package.py                 # build the zip
    python tools/package.py --install       # build, then extract it into the game folder

The zip mirrors the game folder: extracting it at the folder that holds SB.exe puts every file in
place (SB/Binaries/Win64/ue4ss/Mods/SBCoop/...). It never ships .exe/.bat/.cmd/.ps1 files and
never touches UE4SS's mods.txt (the mod enables itself with its own enabled.txt).
"""
from __future__ import annotations

import argparse
import glob
import os
import re
import shutil
import subprocess
import sys
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MOD = ROOT / "mod" / "SBCoop"
DLL = ROOT / "native" / "build" / "SBCoopNet.dll"
RELAY = ROOT / "relay" / "sbcoop_relay.py"
RELAY_SETTINGS = ROOT / "relay" / "sbcoop_relay.ini"  # 1.2.28: the relay's settings file
DIST = ROOT / "dist"
GAME = Path(r"C:\Program Files (x86)\Steam\steamapps\common\StellarBlade")
IN_GAME = "SB/Binaries/Win64/ue4ss/Mods/SBCoop/"
FORBIDDEN = (".exe", ".bat", ".cmd", ".ps1", ".vbs", ".msi")


def mod_version() -> str:
    text = (MOD / "Scripts" / "main.lua").read_text(encoding="utf-8")
    match = re.search(r'MOD_VERSION = "([\d.]+)"', text)
    if not match:
        raise SystemExit("MOD_VERSION not found in main.lua")
    return match.group(1)


def entries():
    """(archive name, source path) for every file of the release."""
    yield IN_GAME + "enabled.txt", None
    yield IN_GAME + "README.txt", MOD / "README.txt"
    for script in sorted((MOD / "Scripts").glob("*.lua")):
        yield IN_GAME + "Scripts/" + script.name, script
    yield IN_GAME + "Native/SBCoopNet.dll", DLL
    yield IN_GAME + "Relay/sbcoop_relay.py", RELAY
    yield IN_GAME + "Relay/sbcoop_relay.ini", RELAY_SETTINGS
    yield "SBCoop-README.txt", MOD / "README.txt"


def find_gitleaks():
    found = shutil.which("gitleaks")
    if found:
        return found
    pattern = os.path.expandvars(r"%LOCALAPPDATA%\Microsoft\WinGet\Packages\Gitleaks*\gitleaks.exe")
    matches = glob.glob(pattern)
    return matches[0] if matches else None


def secret_scan(required: bool) -> None:
    """Release gate: gitleaks over the whole git history and the working tree."""
    tool = find_gitleaks()
    if not tool:
        if required:
            raise SystemExit("gitleaks not found; install it or pass --no-secret-scan")
        print("warning: gitleaks not found, secret scan skipped")
        return
    for mode in (["git", str(ROOT)], ["dir", str(ROOT / "mod"), "--max-target-megabytes", "5"]):
        result = subprocess.run([tool, *mode, "--no-banner", "--redact", "--exit-code", "1"],
                                capture_output=True, text=True)
        if result.returncode != 0:
            print(result.stdout + result.stderr)
            raise SystemExit("secret scan found something: not packaging")
    print("secret scan: no leaks (gitleaks)")


def build() -> Path:
    if not DLL.exists():
        raise SystemExit("native/build/SBCoopNet.dll missing: run python tools/build_native.py")
    DIST.mkdir(exist_ok=True)
    target = DIST / ("SBCoop-%s.zip" % mod_version())
    tmp = target.with_suffix(".zip.tmp")
    with zipfile.ZipFile(tmp, "w", compression=zipfile.ZIP_DEFLATED) as z:
        for name, source in entries():
            if name.lower().endswith(FORBIDDEN):
                raise SystemExit("refusing to ship " + name)
            if source is None:
                z.writestr(name, "")
            else:
                z.write(source, name)
    tmp.replace(target)
    print("built %s (%d KiB)" % (target, target.stat().st_size // 1024))
    return target


def install(zip_path: Path, game: Path) -> None:
    if not (game / "SB.exe").exists() or not (game / "SB/Binaries/Win64/ue4ss").is_dir():
        raise SystemExit("%s is not a Stellar Blade folder with UE4SS" % game)
    with zipfile.ZipFile(zip_path) as z:
        for info in z.infolist():
            out = (game / info.filename).resolve()
            if game.resolve() not in out.parents:
                raise SystemExit("unsafe path in zip: " + info.filename)
        locked = []
        for info in z.infolist():
            if info.is_dir():
                continue
            out = game / info.filename
            data = z.read(info)
            if out.exists() and out.read_bytes() == data:
                continue  # already current; also lets an install run while the game holds the DLL
            out.parent.mkdir(parents=True, exist_ok=True)
            try:
                out.write_bytes(data)
            except PermissionError:
                locked.append(info.filename)
    if locked:
        raise SystemExit("in use, close the game and install again: " + ", ".join(locked))
    print("installed into", game / IN_GAME)


def main(argv=None) -> None:
    parser = argparse.ArgumentParser(description="Package SBCoop")
    parser.add_argument("--install", action="store_true", help="extract the zip into the game folder")
    parser.add_argument("--game", type=Path, default=GAME, help="game folder (holds SB.exe)")
    parser.add_argument("--no-secret-scan", action="store_true", help="skip the gitleaks release gate")
    args = parser.parse_args(argv)
    if not args.no_secret_scan:
        secret_scan(required=False)
    zip_path = build()
    if args.install:
        install(zip_path, args.game)


if __name__ == "__main__":
    sys.exit(main())
