#!/usr/bin/env python3
"""Let the Bloodborne Mac port accept eboot patches that use code caves.

Some eboot patches (for example the "Nightreign Movement" mod, Nexus Bloodborne mod 647)
put their code in the unused tail of the last executable memory page. The PS4 maps whole
16 KB pages, so that memory exists and is executable on a console, but the port checks
writes against the exact end of the segment and skips the whole patch:

    Patches: skipped <patch>: address 0x054D9C00 is outside the eboot

This tool edits two of the port's scripts so that the end of each *executable* segment is
rounded up to 16 KB (never past the image size):

    scripts/patches.py   eboot_segments(): the range patch writes are checked against
    scripts/prepare.py   the segment table the loader uses (also what gets marked executable)

It matches exact text, not line numbers, so it works across versions that have the same
code, and it refuses to touch a file whose code it does not recognise.

    python3 patch_code_caves.py             apply (finds /Applications/Bloodborne.app)
    python3 patch_code_caves.py --check     only report the state, change nothing
    python3 patch_code_caves.py --revert    put the original code back
    python3 patch_code_caves.py --path X    X = Bloodborne.app, its scripts folder, or a repo checkout
    python3 patch_code_caves.py --resign    after applying, re-sign the app ad hoc (see README)

An app update replaces the scripts, so run this again after updating. Standard library only.
"""
import argparse
import os
import shutil
import subprocess
import sys
import time
from pathlib import Path

PATCHES_OLD = """    segments=[]
    for i in range(phnum):
        kind,_,_,vaddr,_,_,memsz,_=struct.unpack_from('<IIQQQQQQ',elf,phoff+i*phentsize)
        if kind==1: segments.append((vaddr,vaddr+memsz))
    return segments
"""

PATCHES_NEW = """    loads=[]
    for i in range(phnum):
        kind,flags,_,vaddr,_,_,memsz,_=struct.unpack_from('<IIQQQQQQ',elf,phoff+i*phentsize)
        if kind==1: loads.append((vaddr,vaddr+memsz,flags))
    size=max((end for _,end,_ in loads),default=0)
    # The PS4 maps whole 16 KB pages, so the slack after an executable segment's last byte is
    # executable memory there, and patches put their code caves in it. prepare.py gives the loader
    # the same rounded size, so a write in the slack is both accepted here and runnable.
    return [(start,min(-(-end//0x4000)*0x4000,size) if flags&1 else end) for start,end,flags in loads]
"""

PREPARE_OLD = """        for p in loads:
            f.write(struct.pack('<QQQ', p['vaddr'], p['memsz'], p['flags']))
"""

PREPARE_NEW = """        for p in loads:
            memsz = p['memsz']
            if p['flags'] & 1:  # whole 16 KB pages, as on the PS4: patch code caves sit in the slack
                memsz = min(-(-(p['vaddr'] + memsz) // 0x4000) * 0x4000, size) - p['vaddr']
            f.write(struct.pack('<QQQ', p['vaddr'], memsz, p['flags']))
"""

# prepare.py's new code uses `size`; make sure it is defined in the version being edited.
PREPARE_NEEDS = "size = max(p['vaddr'] + p['memsz'] for p in loads)"

EDITS = (
    ("patches.py", PATCHES_OLD, PATCHES_NEW, None),
    ("prepare.py", PREPARE_OLD, PREPARE_NEW, PREPARE_NEEDS),
)

DEFAULT_APPS = (
    Path("/Applications/Bloodborne.app"),
    Path.home() / "Applications" / "Bloodborne.app",
)
BACKUP_ROOT = Path.home() / "Library" / "Application Support" / "Bloodborne" / "codecave-backup"


def find_scripts(given):
    """Return the folder that holds patches.py and prepare.py."""
    candidates = []
    if given:
        p = Path(given).expanduser()
        candidates += [p / "Contents/Resources/port/scripts", p / "scripts", p]
    else:
        candidates += [app / "Contents/Resources/port/scripts" for app in DEFAULT_APPS]
    for c in candidates:
        if (c / "patches.py").is_file() and (c / "prepare.py").is_file():
            return c
    where = given or " or ".join(str(a) for a in DEFAULT_APPS)
    sys.exit("Could not find the port's scripts (patches.py and prepare.py) in %s.\n"
             "Use --path with Bloodborne.app, its scripts folder, or a repo checkout." % where)


def convert(text, snippet):
    """Match the file's own line endings."""
    return snippet.replace("\n", "\r\n") if "\r\n" in text else snippet


def state(text, old, new, needs):
    old, new = convert(text, old), convert(text, new)
    if new in text:
        return "patched"
    if old in text:
        if needs and needs not in text:
            return "unsupported"
        return "unpatched"
    return "unsupported"


def read(path):
    return path.read_bytes().decode("utf-8")


def write(path, text):
    path.write_bytes(text.encode("utf-8"))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--path", help="Bloodborne.app, its scripts folder, or a repo checkout")
    mode = ap.add_mutually_exclusive_group()
    mode.add_argument("--check", action="store_true", help="report the state, change nothing")
    mode.add_argument("--revert", action="store_true", help="restore the original code")
    ap.add_argument("--resign", action="store_true", help="re-sign the app ad hoc after applying")
    args = ap.parse_args()

    scripts = find_scripts(args.path)
    print("Scripts folder: %s" % scripts)

    files = {}
    states = {}
    for name, old, new, needs in EDITS:
        text = read(scripts / name)
        files[name] = text
        states[name] = state(text, old, new, needs)
        print("  %-11s %s" % (name, states[name]))

    if args.check:
        return 0

    if "unsupported" in states.values():
        sys.exit("\nNot changing anything: the expected code was not found in %s. This version of the\n"
                 "port is different from the one this tool was written for (or the file was edited\n"
                 "by hand). Nothing was modified." % ", ".join(n for n, s in states.items() if s == "unsupported"))

    target = "unpatched" if args.revert else "patched"
    if all(s == target for s in states.values()):
        print("\nNothing to do: already %s." % ("original" if args.revert else "patched"))
        return 0

    # Work out both new files and check they still compile before writing either.
    results = {}
    for name, old, new, needs in EDITS:
        text = files[name]
        a, b = (new, old) if args.revert else (old, new)
        if states[name] != target:
            text = text.replace(convert(text, a), convert(text, b), 1)
        try:
            compile(text, name, "exec")
        except SyntaxError as e:
            sys.exit("\nNot changing anything: the edited %s would not compile (%s)." % (name, e))
        results[name] = text

    backup = BACKUP_ROOT / time.strftime("%Y%m%d-%H%M%S")
    done = []
    try:
        backup.mkdir(parents=True, exist_ok=True)
        for name in files:
            shutil.copy2(scripts / name, backup / name)
        for name, text in results.items():
            if text != files[name]:
                write(scripts / name, text)
                done.append(name)
    except PermissionError as e:
        for name in done:  # roll back so the two files never disagree
            write(scripts / name, files[name])
        sys.exit("\nPermission denied (%s). Nothing was changed.\n"
                 "macOS protects apps in /Applications: open System Settings > Privacy & Security >\n"
                 "App Management, turn on Terminal, restart Terminal and run this again." % e)

    for name, old, new, needs in EDITS:
        s = state(read(scripts / name), old, new, needs)
        if s != target:
            for n in done:
                write(scripts / n, files[n])
            sys.exit("\nVerification failed for %s (state: %s). Everything was rolled back." % (name, s))

    print("\n%s. Originals saved in %s" % ("Reverted" if args.revert else "Patched", backup))

    if args.resign and not args.revert:
        app = next((p for p in scripts.parents if p.suffix == ".app"), None)
        if app is None:
            print("--resign skipped: these scripts are not inside an .app bundle.")
        else:
            r = subprocess.run(["codesign", "--force", "--deep", "--sign", "-", str(app)],
                               capture_output=True, text=True)
            print("Re-signed %s." % app if r.returncode == 0 else "codesign failed: %s" % r.stderr.strip())

    if not args.revert:
        print("Next: launch the game, enable only one entry of the patch in Mods & Cheats > Patch Files,\n"
              "quit, then look for a line like \"Patches: external ... (65 writes)\" with\n"
              "  grep 'Patches:' ~/Library/Logs/Bloodborne/game.log")
    return 0


if __name__ == "__main__":
    sys.exit(main())
