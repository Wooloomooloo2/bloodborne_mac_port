# patch_code_caves.py

A small helper for the Bloodborne Mac port. It lets the port accept eboot patches that put code in the unused tail of the last executable memory page ("code caves"), such as the *Nightreign Movement* mod (Nexus Bloodborne mod 647).

## The problem

Without this change, the whole patch is skipped and the game logs:

```
Patches: skipped Bloodborne.xml/Nightreign Movement - JUMP versions: address 0x054D9C00 is outside the eboot
```

In Bloodborne 1.09 (CUSA03173) the executable segment ends at `0x054D96DC`, but the PS4 maps whole 16 KB pages, so executable memory continues to `0x054DC000`. The port checks writes against the exact segment end and rejects them.

## What it changes

It edits two files in the port's `scripts` folder and rounds the end of each **executable** segment up to 16 KB (never past the image size):

| File | Change |
|---|---|
| `scripts/patches.py` | `eboot_segments()`: the range patch writes are checked against |
| `scripts/prepare.py` | the segment table the loader uses, which is also what gets marked executable |

Non-executable segments are unchanged. It matches exact text rather than line numbers, and it refuses to change a file whose code it doesn't recognise.

## Usage

```
python3 patch_code_caves.py            # apply (finds /Applications/Bloodborne.app)
python3 patch_code_caves.py --check    # only report the state, change nothing
python3 patch_code_caves.py --revert   # put the original code back
python3 patch_code_caves.py --path X   # X = Bloodborne.app, its scripts folder, or a repo checkout
python3 patch_code_caves.py --resign   # after applying, re-sign the app ad hoc
```

Then launch the game, switch on **one** entry of the patch under *Mods & Cheats → Patch Files* (the Nightreign file has two entries that conflict if both are on), quit, and check:

```
grep 'Patches:' ~/Library/Logs/Bloodborne/game.log
```

You want to see `Patches: external … (N writes)` instead of `skipped`.

## Notes

- **App updates replace the scripts.** Run the tool again after updating.
- **Permission denied?** macOS protects apps in `/Applications`. Turn on Terminal in *System Settings → Privacy & Security → App Management*, restart Terminal, and run it again.
- **"App is damaged" after patching?** Run it with `--resign`, or run `codesign --force --deep --sign - /Applications/Bloodborne.app`.
- **Backups.** Originals are copied to `~/Library/Application Support/Bloodborne/codecave-backup/<timestamp>/` before any change. If anything fails, it rolls back, so the two files never disagree.
- Needs `python3` (the one that comes with the Xcode Command Line Tools is fine). No other dependencies.

## Tested

- Applied, re-applied, `--check` and `--revert` on the `scripts` of `mac-v0.5.18-test2`, `mac-v0.7.0` and `master`; the result is identical to the equivalent git patch, and `--revert` restores the files byte for byte. LF and CRLF line endings both work.
- In game on an Apple M5 Pro (macOS 27.0.1) with the Nightreign Movement patch, JUMP variant: the patch loads and the movement works.
- **Not tested:** other Macs, other game versions, other patches that use code caves, and the NO JUMP variant in play. The change depends on the game's own segment layout, not on the hardware, but only one machine has confirmed it so far.

This is a stopgap. If the same change is merged into the port, this tool isn't needed.
