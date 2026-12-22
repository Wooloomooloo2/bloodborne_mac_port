# SPDX-FileCopyrightText: Copyright 2026 Mark Hall
# SPDX-License-Identifier: GPL-2.0-or-later
from paths import ROOT
import struct
import tempfile
import unittest
from pathlib import Path

from save_patches import MATERIALS, main, patch_bytes

SHARD = MATERIALS['save_max_blood_stone_shard'][1]


def entry(data, offset, item_id, count):
    struct.pack_into('<I', data, offset, item_id)
    struct.pack_into('<I', data, offset + 4, count)


class SavePatchTests(unittest.TestCase):
    def test_patch_bytes_sets_first_two_plausible_entries(self):
        data = bytearray(0x1000)
        entry(data, 0x100, SHARD, 1)
        entry(data, 0x200, SHARD, 5)
        entry(data, 0x300, SHARD, 7)
        changes = patch_bytes(data, SHARD, 999)
        self.assertEqual(changes, [(0x100, 1), (0x200, 5)])
        self.assertEqual(struct.unpack_from('<I', data, 0x104)[0], 999)
        self.assertEqual(struct.unpack_from('<I', data, 0x204)[0], 999)
        self.assertEqual(struct.unpack_from('<I', data, 0x304)[0], 7)

    def test_main_applies_ini_flags_backs_up_and_clears(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            save = root / 'savedata' / '1' / 'CUSA03173' / 'SPRJ0005'
            save.mkdir(parents=True)
            data = bytearray(0x1000)
            entry(data, 0x100, SHARD, 3)
            (save / 'userdata0000').write_bytes(data)
            ini = root / 'bbport.ini'
            ini.write_text('save_max_blood_stone_shard=1\nother=1\n')
            self.assertEqual(main(['--savedata', str(root / 'savedata'),
                                   '--ini', str(ini), '--clear-ini']), 0)
            changed = (save / 'userdata0000').read_bytes()
            self.assertEqual(struct.unpack_from('<I', changed, 0x104)[0], 999)
            self.assertEqual(ini.read_text(), 'other=1\n')
            backups = list((root / 'save-patch-backups').rglob('userdata0000'))
            self.assertTrue(backups)
            self.assertEqual(backups[0].read_bytes(), bytes(data))


if __name__ == '__main__':
    unittest.main()
