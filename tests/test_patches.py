# SPDX-FileCopyrightText: Copyright 2026 Mark Hall
from paths import ROOT
import contextlib
import io
import json
import os
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
import xml.etree.ElementTree as ET
from pathlib import Path

from patches import (EBOOT_BASE, OUTPUT_SIZE, RESOLUTION_TEMPLATE, SCENE_HEIGHT,
                     SCENE_WIDTH, UI_HEIGHT, UI_WIDTH, compile_patches,
                     render_size, resolution_writes, scaled_sizes, effect_patches,
                     validate_patch_requirements, external_patches, external_selection,
                     compile_external, PatchAudit, list_json, goldhen_cheat_files,
                     goldhen_cheat_selection, compile_goldhen_cheats)

XML = ROOT / 'patches/Bloodborne.xml'
SEGMENTS = [(0, 0x6000000)]


def immediate(writes, address):
    # The XML splits a 9-byte MOV imm32 + NOP into 4+4+1 byte writes.
    data = bytearray(9)
    for offset, value in writes:
        if address <= offset < address + 9:
            data[offset-address:offset-address+len(value)] = value
    assert data[5:] == b'\x0f\x1f\x40\x00'
    return data[0], struct.unpack_from('<I', data, 1)[0]


class NativeUiTests(unittest.TestCase):
    def test_presets_keep_ui_native(self):
        for preset, expected in [(1, (1280, 720)), (2, (1130, 636)),
                                 (3, (960, 540)), (4, (640, 360))]:
            with self.subTest(preset=preset):
                size = render_size({'upscaler': 'fsr3', 'preset': str(preset)})
                self.assertEqual(size, expected)
                writes = resolution_writes(XML, size, '01.09', SEGMENTS)
                self.assertEqual(immediate(writes, SCENE_WIDTH), (0xB8, size[0]))
                self.assertEqual(immediate(writes, SCENE_HEIGHT), (0xB8, size[1]))
                self.assertEqual(immediate(writes, UI_WIDTH), (0xB8, OUTPUT_SIZE[0]))
                self.assertEqual(immediate(writes, UI_HEIGHT), (0xB9, OUTPUT_SIZE[1]))

    def test_explicit_scene_resolution_keeps_native_ui(self):
        writes = resolution_writes(XML, (800, 450), '01.09', SEGMENTS)
        self.assertEqual(immediate(writes, SCENE_WIDTH)[1], 800)
        self.assertEqual(immediate(writes, UI_WIDTH)[1], 1920)
        self.assertEqual(immediate(writes, UI_HEIGHT)[1], 1080)

    def test_coordinate_and_aspect_fixes_are_preserved(self):
        original = compile_patches(XML, [RESOLUTION_TEMPLATE], '01.09', SEGMENTS)
        modified = resolution_writes(XML, (960, 540), '01.09', SEGMENTS)
        self.assertEqual(len(original), len(modified))
        changed = {SCENE_WIDTH, SCENE_HEIGHT, UI_WIDTH, UI_HEIGHT}
        self.assertEqual([w for w in original if w[0] not in changed],
                         [w for w in modified if w[0] not in changed])

    def test_unexpected_or_missing_ui_instruction_is_rejected(self):
        for remove in (False, True):
            tree = ET.parse(XML)
            for meta in tree.getroot().iter('Metadata'):
                if meta.get('Name') == RESOLUTION_TEMPLATE and meta.get('AppVer') == '01.09':
                    patch_list = meta.find('PatchList')
                    for line in list(patch_list):
                        if int(line.get('Address'), 0) == UI_WIDTH + EBOOT_BASE:
                            if remove:
                                patch_list.remove(line)
                            else:
                                line.set('Value', '0x000500B9')
            with tempfile.TemporaryDirectory() as directory:
                path = Path(directory) / 'patch.xml'
                tree.write(path)
                with self.assertRaises(ValueError):
                    resolution_writes(path, (960, 540), '01.09', SEGMENTS)

    def test_native_and_disabled_upscaler_need_no_resolution_patch(self):
        self.assertIsNone(render_size({'preset': '0'}))
        self.assertIsNone(render_size({'upscaler': 'off', 'preset': '3'}))

    def test_removed_fsr4_choices_run_as_off(self):
        for name in ('fsr4', 'fsr411'):
            self.assertIsNone(render_size({'upscaler': name, 'preset': '3'}))
        with mock.patch.object(sys, 'platform', 'darwin'):
            self.assertEqual(scaled_sizes({'upscaler': 'fsr4', 'preset': '3'}),
                             scaled_sizes({'upscaler': 'off', 'preset': '3'}))
            self.assertEqual(scaled_sizes({'output_res': '2560x1440', 'upscaler': 'fsr411', 'preset': '3'}),
                             scaled_sizes({'output_res': '2560x1440', 'upscaler': 'off', 'preset': '3'}))

    def test_output_other_than_1080p_scales_the_scene(self):
        with mock.patch.object(sys, 'platform', 'linux'):
            self.assertIsNone(scaled_sizes({'output_res': '1920x1080', 'preset': '2'}))
        # Steam Deck: below 1080p the scene is still the preset's fraction of the output.
        for preset, expected in [(0, (1280, 720)), (2, (752, 424)), (4, (426, 240))]:
            with self.subTest(preset=preset):
                self.assertEqual(scaled_sizes({'output_res': '1280x720', 'preset': str(preset)}),
                                 (expected, (1280, 720)))
        self.assertEqual(scaled_sizes({'output_res': '3840x2160', 'preset': '3'}),
                         ((1916, 1078), (3840, 2160)))

    def test_macos_patches_1080p_presets_unless_live(self):
        with mock.patch.object(sys, 'platform', 'darwin'):
            self.assertEqual(scaled_sizes({'output_res': '1920x1080', 'preset': '1'}),
                             ((1280, 720), (1920, 1080)))
            self.assertIsNone(scaled_sizes({'output_res': '1920x1080', 'preset': '0'}))
            self.assertIsNone(scaled_sizes({'output_res': '1920x1080', 'preset': '2',
                                            'live_resolution': '1'}))
            self.assertIsNone(scaled_sizes({'output_res': '1920x1080', 'preset': '2',
                                            'upscaler': 'off'}))
        # TAA is native-only and uses the live host targets.
        self.assertIsNone(scaled_sizes({'output_res': '1280x720', 'upscaler': 'taa', 'preset': '3'}))


class DebugPatchTests(unittest.TestCase):
    def test_camera_patch_is_optional_and_compatible_with_fps_and_debug_menu(self):
        self.assertEqual(effect_patches({'debug_camera': '0', 'debug_menu': '0'}), [])
        camera = effect_patches({'debug_camera': '1'})
        writes = compile_patches(XML, camera, '01.09', SEGMENTS)
        self.assertGreater(len(writes), 0)
        camera_bytes = {offset+i: byte for offset, data in writes for i, byte in enumerate(data)}
        for patch in ('Uncap FPS++', '60 FPS++', '90 FPS++', 'Restore Debug Menu (READ NOTES)'):
            for offset, data in compile_patches(XML, [patch], '01.09', SEGMENTS):
                for i, byte in enumerate(data):
                    if offset+i in camera_bytes:
                        self.assertEqual(camera_bytes[offset+i], byte, patch)

    def test_debug_menu_checks_both_fonts_but_camera_does_not_need_them(self):
        names = effect_patches({'debug_menu': '1'})
        with tempfile.TemporaryDirectory() as directory:
            game = Path(directory)
            validate_patch_requirements(['Restore Debug Camera'], game)
            with self.assertRaisesRegex(ValueError, 'DbgFont14h.ccm.*DbgFont14h.tpf'):
                validate_patch_requirements(names, game)
            font = game / 'dvdroot_ps4/font'
            font.mkdir(parents=True)
            (font / 'DbgFont14h.ccm').write_bytes(b'test')
            (font / 'DbgFont14h.tpf').touch()
            with self.assertRaisesRegex(ValueError, 'DbgFont14h.tpf'):
                validate_patch_requirements(names, game)
            (font / 'DbgFont14h.tpf').write_bytes(b'test')
            validate_patch_requirements(names, game)

    def test_conflicting_enemy_control_patch_is_rejected(self):
        with self.assertRaisesRegex(ValueError, 'conflicts with Enemy Control'):
            validate_patch_requirements(['Enemy Control', 'Restore Debug Camera'], Path('.'))


EXTERNAL = """<?xml version="1.0"?>
<Patch>
  <TitleID><ID>CUSA03173</ID><ID>CUSA00207</ID></TitleID>
  <Metadata Title="Bloodborne" Name="On" Author="x" PatchVer="1.0" AppVer="01.09" AppElf="eboot.bin" isEnabled="true">
    <PatchList><Line Type="bytes" Address="0x00401000" Value="9090"/></PatchList>
  </Metadata>
  <Metadata Title="Bloodborne" Name="Off" Author="x" PatchVer="1.0" AppVer="01.09" AppElf="eboot.bin">
    <PatchList><Line Type="bytes32" Address="0x00402000" Value="0x12345678"/></PatchList>
  </Metadata>
  <Metadata Title="Bloodborne" Name="Mask" Author="x" PatchVer="1.0" AppVer="01.09" AppElf="eboot.bin" isEnabled="true">
    <PatchList><Line Type="mask" Value="90 ?? 90" Offset="0"/></PatchList>
  </Metadata>
  <Metadata Title="Bloodborne" Name="Old" Author="x" PatchVer="1.0" AppVer="01.00" AppElf="eboot.bin" isEnabled="true">
    <PatchList><Line Type="bytes" Address="0x00403000" Value="90"/></PatchList>
  </Metadata>
</Patch>"""


class ExternalPatchTests(unittest.TestCase):
    def test_selection_and_unsupported_lines(self):
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            (folder / 'extra.xml').write_text(EXTERNAL)
            (folder / 'other.xml').write_text(EXTERNAL.replace('CUSA03173', 'CUSA99999')
                                              .replace('CUSA00207', 'CUSA99998'))
            (folder / 'broken.xml').write_text('<Patch>')
            found = external_patches(folder)
            self.assertEqual([key for key, _, _ in found],
                             ['extra.xml/On', 'extra.xml/Off', 'extra.xml/Mask'])
            # The file's isEnabled; the mask patch is skipped as a whole.
            writes = compile_external(external_selection(found, None), SEGMENTS)
            self.assertEqual(writes, [(0x1000, bytes.fromhex('9090'))])
            config = folder / 'patches.json'
            config.write_text('{"enabled": ["extra.xml/Off"], "disabled": ["extra.xml/On"]}')
            writes = compile_external(external_selection(found, config), SEGMENTS)
            self.assertEqual(writes, [(0x2000, (0x12345678).to_bytes(4, 'little'))])

    def test_built_in_file_is_not_external(self):
        self.assertEqual(external_patches(XML.parent), [])



class PatchSafetyTests(unittest.TestCase):
    def test_frame_rate_patches_leave_original_timed_call(self):
        first=0x02483ec1-EBOOT_BASE
        for name in ('60 FPS++','90 FPS++','Uncap FPS++'):
            for offset,data in compile_patches(XML,[name],'01.09',SEGMENTS):
                self.assertFalse(offset < first+5 and first < offset+len(data),name)

    def test_enemy_control_disagreements_are_rejected(self):
        for name in ('60 FPS++','90 FPS++','Uncap FPS++'):
            with self.subTest(name=name), self.assertRaisesRegex(ValueError,'Enemy Control conflicts.*0x01972a'):
                compile_patches(XML,[name,'Enemy Control'],'01.09',SEGMENTS)

    def test_ordered_rewrites_and_identical_overlaps_are_preserved(self):
        audit=PatchAudit()
        writes=[(0x1000,b'\x90\x90'),(0x1001,b'\xcc')]
        self.assertEqual(audit.add('First',writes),writes)
        audit.add('Identical',[(0x1000,b'\x90\xcc')])
        with self.assertRaisesRegex(ValueError,'First, Identical'):
            audit.add('Different',[(0x1001,b'\x00')])
        # A rejected group does not change ownership or effective bytes.
        audit.add('Still identical',[(0x1001,b'\xcc')])

    def test_external_override_must_name_each_replaced_patch(self):
        def selected(overrides):
            meta=ET.fromstring('<Metadata Name="Custom" Overrides="'+overrides+'">'
                              '<PatchList><Line Type="bytes" Address="0x00401000" Value="CC"/>'
                              '</PatchList></Metadata>')
            return [('custom.xml/Custom',Path('custom.xml'),meta)]
        audit=PatchAudit(); audit.add('Built-in',[(0x1000,b'\x90')])
        for overrides in ('','Other patch'):
            with self.subTest(overrides=overrides), contextlib.redirect_stderr(io.StringIO()) as log:
                self.assertEqual(compile_external(selected(overrides),SEGMENTS,audit),[])
                self.assertIn('Patches: skipped custom.xml/Custom:',log.getvalue())
                self.assertIn('conflicts with Built-in',log.getvalue())
            self.assertEqual(audit.bytes,{0x1000:(0x90,{'Built-in'})})
        audit.add('Same bytes',[(0x1000,b'\x90')])
        with contextlib.redirect_stderr(io.StringIO()) as log:
            self.assertEqual(compile_external(selected('Built-in'),SEGMENTS,audit),[])
            self.assertIn('Patches: skipped custom.xml/Custom:',log.getvalue())
        self.assertEqual(audit.bytes,{0x1000:(0x90,{'Built-in','Same bytes'})})
        self.assertEqual(compile_external(selected('Built-in;Same bytes'),SEGMENTS,audit),[(0x1000,b'\xcc')])

    def test_conflicting_external_patch_cli_skips_whole_patch_and_continues(self):
        from patches import FPS_PRESETS
        with tempfile.TemporaryDirectory() as directory:
            out=Path(directory); folder=out/'patches'; folder.mkdir()
            elf=bytearray(120)
            struct.pack_into('<Q',elf,0x20,64)
            struct.pack_into('<HH',elf,0x36,56,1)
            struct.pack_into('<IIQQQQQQ',elf,64,1,0,0,0,0,0,0x6000000,0)
            (out/'eboot.elf').write_bytes(elf)
            (out/'patches.bin').write_bytes(b'previous patch file')
            collection=ET.Element('Patch')
            def patch(root,name,lines):
                meta=ET.SubElement(root,'Metadata',Name=name,AppVer='01.09',isEnabled='true')
                group=ET.SubElement(meta,'PatchList')
                for address,value in lines:
                    ET.SubElement(group,'Line',Type='bytes',Address=address,Value=value)
            patch(collection,"Someone else's 60 FPS",[('0x00401000','AB'),('0x00a3fc3f','90909090')])
            # A later patch in the same collection reuses the skipped patch's
            # otherwise-safe byte. Rejection must leave neither writes nor owners.
            patch(collection,'Independent',[('0x00401000','CC')])
            ET.ElementTree(collection).write(folder/'other.xml')
            another=ET.Element('Patch')
            patch(another,'Another file',[('0x00402000','DD')])
            ET.ElementTree(another).write(folder/'z-other.xml')
            args=[sys.executable,str(ROOT/'scripts/patches.py'),'--fps','60',
                  '--out',str(out),'--settings',str(out/'none.ini'),
                  '--patches-dir',str(folder),'--game-dir',str(out)]
            env={k:v for k,v in os.environ.items() if not k.startswith('BB_')}
            result=subprocess.run(args,env=env,capture_output=True,text=True,timeout=10)
            self.assertEqual(result.returncode,0,result.stdout+result.stderr)
            self.assertIn("Patches: skipped other.xml/Someone else's 60 FPS:",result.stderr)
            self.assertIn('conflicts with 60 FPS++ at 0x00a3fc3f',result.stderr)
            self.assertIn('Patches: external other.xml/Independent (1 writes)',result.stdout)
            self.assertIn('Patches: external z-other.xml/Another file (1 writes)',result.stdout)
            blob=(out/'patches.bin').read_bytes()
            magic,base,count=struct.unpack_from('<8sQQ',blob)
            self.assertEqual((magic,base),(b'BBPATCH2',EBOOT_BASE))
            writes=[]; cursor=24
            for _ in range(count):
                offset,size=struct.unpack_from('<QQ',blob,cursor);cursor+=16
                writes.append((offset,blob[cursor:cursor+size]));cursor+=size
            self.assertEqual(cursor,len(blob))
            expected=compile_patches(XML,FPS_PRESETS['60'],'01.09',SEGMENTS)
            self.assertEqual(writes,expected+[(0x1000,b'\xcc'),(0x2000,b'\xdd')])

    def test_external_to_external_conflict_keeps_other_patches(self):
        selected=[]
        for name,lines in [('First',[(0x1000,'90')]),
                           ('Conflicting',[(0x2000,'AB'),(0x1000,'CC')]),
                           ('Later',[(0x2000,'EE')])]:
            meta=ET.Element('Metadata',Name=name)
            for offset,value in lines:
                ET.SubElement(meta,'Line',Type='bytes',Address=hex(offset+EBOOT_BASE),Value=value)
            selected.append((f'collection.xml/{name}',Path('collection.xml'),meta))
        audit=PatchAudit()
        with contextlib.redirect_stderr(io.StringIO()) as log:
            self.assertEqual(compile_external(selected,SEGMENTS,audit),[(0x1000,b'\x90'),(0x2000,b'\xee')])
        self.assertIn('Patches: skipped collection.xml/Conflicting:',log.getvalue())
        self.assertIn('conflicts with collection.xml/First',log.getvalue())
        self.assertEqual(audit.bytes,{0x1000:(0x90,{'collection.xml/First'}),
                                     0x2000:(0xee,{'collection.xml/Later'})})

    def test_supported_cheat_and_wide_combinations_remain_compatible(self):
        from patches import FPS_PRESETS, CHEATS, ULTRAWIDE_PATCHES, ultrawide_writes
        for fps,names in FPS_PRESETS.items():
            for cheat in CHEATS:
                with self.subTest(fps=fps,cheat=cheat):
                    compile_patches(XML,names+[cheat],'01.09',SEGMENTS)
            for wide in ULTRAWIDE_PATCHES.values():
                with self.subTest(fps=fps,wide=wide):
                    audit=PatchAudit()
                    compile_patches(XML,names,'01.09',SEGMENTS,audit)
                    audit.add(wide,ultrawide_writes(XML,wide,'01.09',SEGMENTS))

    def test_rejected_selection_does_not_replace_previous_patch_file(self):
        from patches import main
        with tempfile.TemporaryDirectory() as directory:
            out=Path(directory); elf=bytearray(120)
            struct.pack_into('<Q',elf,0x20,64)
            struct.pack_into('<HH',elf,0x36,56,1)
            struct.pack_into('<IIQQQQQQ',elf,64,1,0,0,0,0,0,0x6000000,0)
            (out/'eboot.elf').write_bytes(elf)
            prior=b'previous patch file'; (out/'patches.bin').write_bytes(prior)
            args=['patches.py','--fps','60','--extra','Enemy Control',
                  '--out',str(out),'--settings',str(out/'none.ini')]
            with mock.patch.object(sys,'argv',args), self.assertRaises(ValueError):
                main()
            self.assertEqual((out/'patches.bin').read_bytes(),prior)


class SafetyTests(unittest.TestCase):
    def test_fps_patches_never_write_ret_into_the_condition_wait(self):
        from patches import UNSAFE_WRITES
        start, length, _ = UNSAFE_WRITES[0]
        for name in ('30 FPS++', '60 FPS++', '90 FPS++', 'Uncap FPS++'):
            with self.subTest(name=name):
                writes = compile_patches(XML, [name], '01.09', SEGMENTS)
                self.assertTrue(writes)
                self.assertFalse([w for w in writes if w[0] < start + length and w[0] + len(w[1]) > start])

    def test_external_patch_over_the_condition_wait_is_skipped(self):
        bad = EXTERNAL.replace('Address="0x00401000" Value="9090"', 'Address="0x02483EC1" Value="C390909090"')
        with tempfile.TemporaryDirectory() as directory:
            (Path(directory) / 'bad.xml').write_text(bad)
            found = external_patches(Path(directory))
            writes = compile_external([f for f in found if f[0] == 'bad.xml/On'], SEGMENTS)
            self.assertEqual(writes, [])

    def test_enemy_control_is_refused_with_a_frame_rate_patch(self):
        with self.assertRaisesRegex(ValueError, 'frame rate patch'):
            validate_patch_requirements(['60 FPS++', 'Enemy Control'], Path('.'))
        validate_patch_requirements(['Enemy Control'], Path('.'))


GOLDHEN_GOOD = """{
  "id": "CUSA03173", "version": "01.09", "process": "eboot.bin",
  "master": {"challenged": "yes", "memory": [
    {"offset": "1000", "on": "AABB"},
    {"offset": "2000", "on": "33"}]},
  "mods": [
    {"name": "Infinite Health", "type": "checkbox", "memory": [
      {"offset": "1002", "on": "CCDD", "off": "0000"}]},
    {"name": "Unsupported", "type": "dropdown", "memory": [
      {"offset": "3000", "on": "EE"}]}
  ]
}"""


class GoldhenCheatTests(unittest.TestCase):
    def test_discovery_selection_and_compile(self):
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            (folder / 'CUSA03173_01.09.json').write_text(GOLDHEN_GOOD)
            (folder / 'CUSA99999_01.09.json').write_text(
                GOLDHEN_GOOD.replace('CUSA03173', 'CUSA99999'))
            (folder / 'CUSA03173_01.00.json').write_text(
                GOLDHEN_GOOD.replace('"01.09"', '"01.00"'))
            found = goldhen_cheat_files(folder, '01.09')
            self.assertEqual([key for key, _, _, _ in found],
                             ['CUSA03173_01.09.json/Infinite Health',
                              'CUSA03173_01.09.json/Unsupported'])
            self.assertEqual(compile_goldhen_cheats(
                goldhen_cheat_selection(found, None), SEGMENTS), [])
            config = folder / 'cheats.json'
            config.write_text(json.dumps(
                {'enabled': ['CUSA03173_01.09.json/Infinite Health',
                             'CUSA03173_01.09.json/Unsupported']}))
            selected = goldhen_cheat_selection(found, config)
            with contextlib.redirect_stderr(io.StringIO()) as log:
                writes = compile_goldhen_cheats(selected, SEGMENTS)
            # Master first, then the selected checkbox mod (ordered overlap
            # inside one file is the cave template being patched in place).
            self.assertEqual(writes, [(0x1000, b'\xaa\xbb'), (0x2000, b'\x33'),
                                      (0x1002, b'\xcc\xdd')])
            self.assertIn('unsupported type', log.getvalue())
            listed = json.loads(list_json(XML, '01.09', None, None, folder, config))
            self.assertEqual([c['name'] for c in listed['goldhen_cheats']],
                             ['Infinite Health', 'Unsupported'])
            self.assertTrue(all(c['enabled'] for c in listed['goldhen_cheats']))

    def test_out_of_eboot_cheat_file_is_skipped_whole(self):
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            (folder / 'CUSA03173_01.09.json').write_text(
                GOLDHEN_GOOD.replace('"1000"', '"6000000"'))
            config = folder / 'cheats.json'
            config.write_text(json.dumps(
                {'enabled': ['CUSA03173_01.09.json/Infinite Health']}))
            found = goldhen_cheat_files(folder, '01.09')
            with contextlib.redirect_stderr(io.StringIO()) as log:
                self.assertEqual(compile_goldhen_cheats(
                    goldhen_cheat_selection(found, config), SEGMENTS), [])
            self.assertIn('is outside the eboot', log.getvalue())


class CheatTests(unittest.TestCase):
    def test_cheats_setting_selects_known_patches(self):
        from patches import CHEATS, cheat_patches
        names = cheat_patches({'cheats': 'Player No Dead (Read note);Unknown;Increased camera distance'})
        self.assertEqual(names, ['Player No Dead (Read note)', 'Increased camera distance'])
        self.assertEqual(cheat_patches({}), [])
        self.assertNotIn('Enemy Control', CHEATS)

    def test_exclusive_cheats_are_refused_together(self):
        from patches import cheat_patches
        with self.assertRaises(ValueError):
            cheat_patches({'cheats': 'No Rally Decay;Disable Rally (HP Regain)'})

    def test_every_cheat_exists_and_has_a_group(self):
        from patches import CHEATS, list_json
        import json
        listed = json.loads(list_json(XML, '01.09', None, None))
        self.assertEqual([c['name'] for c in listed['cheats']], list(CHEATS))
        self.assertTrue(all(c['group'] and c['label'] for c in listed['cheats']))
        self.assertEqual(listed['external'], [])


if __name__ == '__main__':
    unittest.main()
