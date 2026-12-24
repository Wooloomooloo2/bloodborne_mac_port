# SPDX-FileCopyrightText: Copyright 2026 Mark Hall
# SPDX-License-Identifier: GPL-2.0-or-later
"""Apollo-style save edits for the decrypted Bloodborne userdata files.

Each material is stored (once in inventory, once in storage) as its item id
followed by a little-endian 32-bit count. Set that count to --value when the
player already has at least one. Originals are backed up before editing.
"""
import argparse
import datetime
import re
import struct
import sys
from pathlib import Path

MATERIALS = {
    'save_max_blood_stone_shard': ('Blood Stone Shard', 0x00400BB8),
    'save_max_twin_blood_stone_shards': ('Twin Blood Stone Shards', 0x00400BC2),
    'save_max_blood_stone_chunk': ('Blood Stone Chunk', 0x00400BCC),
    'save_max_blood_rock': ('Blood Rock', 0x00400BD6),
}


def ini_flags(path):
    flags = set()
    if path and Path(path).is_file():
        for line in Path(path).read_text(errors='replace').splitlines():
            key, sep, value = line.partition('=')
            if sep and value.strip() == '1' and key.strip() in MATERIALS:
                flags.add(key.strip())
    return flags


def clear_ini_keys(path, keys):
    if not path or not keys:
        return
    lines = Path(path).read_text(errors='replace').splitlines(keepends=True)
    kept = [line for line in lines
            if not re.match(r'\s*[^=\s]+\s*=', line)
            or line.split('=', 1)[0].strip() not in keys]
    Path(path).write_text(''.join(kept))


def find_userdata(savedata):
    root = Path(savedata)
    found = set(root.glob('*/SPRJ0005/userdata00*')) | set(root.glob('*/*/SPRJ0005/userdata00*'))
    return sorted(p for p in found if p.is_file() and p.name.startswith('userdata'))


def patch_bytes(data, item_id, value):
    """Set the count after the first two plausible entries for item_id; return changes."""
    pattern = struct.pack('<I', item_id)
    changes = []
    start = 0
    while len(changes) < 2:
        at = data.find(pattern, start)
        if at < 0 or at + 8 > len(data):
            break
        count = struct.unpack_from('<I', data, at + 4)[0]
        if 1 <= count <= 9999 and count != value:
            struct.pack_into('<I', data, at + 4, value)
            changes.append((at, count))
        elif 1 <= count <= 9999:
            changes.append((at, count))
        start = at + 1
    return changes


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--savedata', type=Path, required=True, help='the user/savedata folder')
    p.add_argument('--ini', type=Path, help='bbport.ini to read save_max_* flags from')
    p.add_argument('--value', type=int, default=999, help='quantity to set (default 999)')
    p.add_argument('--dry-run', action='store_true', help='report only, do not write')
    p.add_argument('--clear-ini', action='store_true', help='remove applied save_max_* keys from --ini')
    for key in MATERIALS:
        p.add_argument(f'--{key.replace("_", "-")}', action='store_true', help=f'max {MATERIALS[key][0]}')
    a = p.parse_args(argv)
    if not 1 <= a.value <= 9999:
        p.error('--value must be between 1 and 9999')

    requested = {key for key in MATERIALS if getattr(a, key, False)}
    requested |= ini_flags(a.ini)
    if not requested:
        return 0

    files = find_userdata(a.savedata)
    if not files:
        print(f'save_patches: no userdata files under {a.savedata}', file=sys.stderr)
        return 2

    stamp = datetime.datetime.now().strftime('%Y%m%d-%H%M%S')
    found = set()
    for path in files:
        data = bytearray(path.read_bytes())
        changed = []
        for key in sorted(requested):
            label, item_id = MATERIALS[key]
            for at, old in patch_bytes(data, item_id, a.value):
                changed.append((label, at, old))
                found.add(key)
        if not changed:
            continue
        for label, at, old in changed:
            print(f'save_patches: {path.name}: {label} {old} -> {a.value} @0x{at:x}')
        if a.dry_run:
            continue
        backup = a.savedata.parent / 'save-patch-backups' / stamp / path.relative_to(a.savedata)
        backup.parent.mkdir(parents=True, exist_ok=True)
        backup.write_bytes(path.read_bytes())
        path.write_bytes(data)
        print(f'save_patches: backup {backup}')

    for key in sorted(requested - found):
        print(f'save_patches: {MATERIALS[key][0]} not found (needs 1 in inventory or storage)',
              file=sys.stderr)
    if a.clear_ini and a.ini:
        clear_ini_keys(a.ini, found)
    return 0


if __name__ == '__main__':
    sys.exit(main())
