#!/usr/bin/env python3
"""lwe on a throwaway HOME with stub systemctl/awww/hyprctl: no live wallpaper, unit or GPU is touched."""
import importlib.machinery
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = Path(os.environ.get('LWE_SCRIPT', ROOT / 'lwe'))
PLUGIN = Path(os.environ.get('LWE_PLUGIN', ROOT / 'noctalia'))
HEADER = '#include "common_depth.h"\nfloat f() { return SOFTBLEND_DEPTH_SAMPLER; }\n'


class Lwe(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.steam = self.home / '.steam/root/steamapps'
        self.bin = self.home / 'bin'
        self.bin.mkdir()
        self.log = self.home / 'calls'
        self.log.write_text('')
        for name in ('systemctl', 'awww', 'notify-send'):
            self.stub(name, f'echo "{name} $*" >> "{self.log}"')
        self.stub('gamescope', f'echo "gamescope $*" >> "{self.log}"; while [ "$1" != -- ]; do shift; done; shift; exec "$@"')
        self.stub('hyprctl', '''case "$1" in monitors) echo '[{"name":"DP-1","width":100,"height":60,"focused":true}]';; *) echo '{}';; esac''')
        for wid, kind, rating, colour in (('100001', 'scene', 'Everyone', (200, 20, 20)), ('100002', 'scene', 'Mature', (20, 20, 200))):
            d = self.steam / f'workshop/content/431960/{wid}'
            d.mkdir(parents=True)
            (d / 'project.json').write_text(json.dumps({'title': f'Item {wid}', 'type': kind, 'contentrating': rating,
                                                        'preview': 'preview.jpg', 'tags': ['Nature']}))
            self.picture(d / 'preview.jpg', colour, (300, 300))
        assets = self.steam / 'common/wallpaper_engine/assets/shaders'
        assets.mkdir(parents=True)
        (assets / 'common_softblending.h').write_text(HEADER)
        (assets / 'other.h').write_text('x\n')
        self.steam_build('7', '4')
        self.config('')

    def stub(self, name, body):
        p = self.bin / name
        p.write_text(f'#!/bin/sh\n{body}\n')
        p.chmod(0o755)

    def picture(self, path, colour, size):
        from PIL import Image
        path.parent.mkdir(parents=True, exist_ok=True)
        Image.new('RGB', size, colour).save(path)

    def config(self, text):
        p = self.home / '.config/lwe/config.toml'
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text)

    def steam_build(self, build, flags):
        (self.steam / 'appmanifest_431960.acf').write_text(f'"AppState"\n{{\n\t"StateFlags"\t\t"{flags}"\n\t"buildid"\t\t"{build}"\n}}\n')

    def env(self):
        run = self.home / 'run'
        run.mkdir(exist_ok=True)
        return {'HOME': str(self.home), 'PATH': f'{self.bin}:/usr/bin', 'XDG_RUNTIME_DIR': str(run)}

    def lwe(self, *args, ok=True):
        r = subprocess.run([sys.executable, str(SCRIPT), *args], env=self.env(), capture_output=True, text=True)
        if ok:
            self.assertEqual(r.returncode, 0, r.stderr)
        return r

    def state(self):
        return json.loads((self.home / '.local/state/lwe/state.json').read_text())

    # -- particle fix

    def test_patched_assets_guard_the_header_and_leave_steam_alone(self):
        self.config('assets = "patched"\n')
        d = Path(self.lwe('assets').stdout.strip())
        self.assertEqual(d.name, '7-softblend1')
        text = (d / 'shaders/common_softblending.h').read_text()
        self.assertTrue(text.startswith('#ifdef SOFTBLEND_DEPTH_SAMPLER\n') and text.endswith('#endif\n'))
        self.assertIn(HEADER, text)
        self.assertEqual((d / 'shaders/other.h').read_text(), 'x\n')
        self.assertFalse((d / 'shaders/other.h').is_symlink())
        self.assertEqual((self.steam / 'common/wallpaper_engine/assets/shaders/common_softblending.h').read_text(), HEADER)

    def test_patched_assets_follow_a_steam_update_only_when_it_is_finished(self):
        self.config('assets = "patched"\n')
        first = self.lwe('assets').stdout.strip()
        self.steam_build('8', '1026')
        self.assertEqual(self.lwe('assets').stdout.strip(), first)
        self.steam_build('8', '4')
        self.assertTrue(self.lwe('assets').stdout.strip().endswith('/8-softblend1'))
        self.assertFalse(Path(first).exists())

    def test_assets_reach_the_command_line(self):
        self.lwe('set', '-m', 'DP-1', '100001')
        self.assertNotIn('--assets-dir', self.lwe('argv', 'DP-1').stdout)
        self.config('assets = "patched"\n')
        self.assertIn('--assets-dir ' + str(self.home / '.local/share/lwe/assets/7-softblend1'), self.lwe('argv', 'DP-1').stdout)
        self.config('assets = "~/mine"\n')
        self.assertIn(f'--assets-dir {self.home}/mine', self.lwe('argv', 'DP-1').stdout)

    # -- library and cards

    def test_library_has_card_colour_tags_and_rating(self):
        r = json.loads(self.lwe('library', '--update').stdout)
        self.assertEqual((r['total'], r['made'], r['pending']), (2, 2, 0))
        items = {i['id']: i for i in json.loads(self.lwe('library').stdout)['items']}
        self.assertEqual((items['100001']['hue'], items['100002']['hue']), ('red', 'blue'))
        self.assertEqual((items['100001']['nsfw'], items['100002']['nsfw']), (False, True))
        self.assertEqual(items['100001']['tags'], ['Nature'])
        self.assertTrue(Path(items['100001']['thumb']).exists())
        self.assertTrue(Path(items['100001']['thumb']).with_suffix('.glow.png').exists())
        self.assertEqual(json.loads(self.lwe('library', '--update').stdout)['made'], 0)

    def test_pictures_keep_their_shape_and_drop_duplicates(self):
        root = self.home / 'Pictures/wallpapers'
        self.picture(root / 'a/tall.png', (90, 90, 90), (900, 1800))
        (root / 'b').mkdir()
        (root / 'b/copy.png').write_bytes((root / 'a/tall.png').read_bytes())
        (root / 'b/broken.png').write_bytes(b'no picture')
        r = json.loads(self.lwe('images', '--update').stdout)
        self.assertEqual((r['total'], r['duplicates'], r['pending']), (1, 1, 0))
        item = next(i for i in json.loads(self.lwe('images', '--json').stdout) if not i['dup'])
        self.assertEqual((item['cw'], item['ch'], item['hue'], item['collection']), (400, 800, 'mono', 'a'))
        self.assertEqual(json.loads(self.lwe('images', '--update').stdout)['made'], 0)

    def test_picture_list_for_the_picker(self):
        """One line per shown picture, by name; rebuilt when it is missing, and then reported as a change."""
        root = self.home / 'Pictures/wallpapers'
        for n, name in enumerate(('b two', 'A one', 'tab\there')):
            self.picture(root / 'set' / f'{name}.png', (60 * n + 20, 90, 90), (900, 1800))
        self.assertTrue(json.loads(self.lwe('images', '--update').stdout)['changed'])
        tsv = self.home / '.cache/lwe/images.tsv'
        rows = [line.split('\t') for line in tsv.read_text().splitlines()]
        self.assertEqual([r[1] for r in rows], ['A one', 'b two'])
        self.assertTrue(all(len(r) == 13 and r[-1] == '1' for r in rows))
        self.assertFalse(json.loads(self.lwe('images', '--update').stdout)['changed'])
        tsv.unlink()
        self.assertTrue(json.loads(self.lwe('images', '--update').stdout)['changed'])
        self.assertTrue(tsv.exists())

    def test_large_previews_only_for_items_the_safe_filter_shows(self):
        self.lwe('library', '--update')
        cards = self.home / '.cache/lwe/cards/live'
        self.assertEqual(sorted(p.name for p in cards.iterdir()),
                         ['100001.big.jpg', '100001.glow.png', '100001.jpg', '100001.lean.jpg', '100002.jpg'])
        # Steam's age tag hides an item too, even when its own project.json says Everyone.
        (self.home / '.cache/lwe/ratings.json').write_text('{"100001":"Questionable"}')
        shutil.rmtree(cards)
        self.lwe('library', '--update')
        self.assertFalse((cards / '100001.big.jpg').exists())
        self.assertEqual(json.loads(self.lwe('library', '--update', '--hidden').stdout)['made'], 2)
        self.assertTrue((cards / '100002.lean.jpg').exists())

    def test_large_preview_keeps_the_pixels(self):
        from PIL import Image
        root = self.home / 'Pictures/wallpapers'
        self.picture(root / 'wide.png', (0, 90, 200), (3840, 2160))
        self.picture(root / 'small.png', (200, 90, 0), (320, 180))
        self.lwe('images', '--update')
        got = {i['name']: (i, Path(i['thumb'])) for i in json.loads(self.lwe('images', '--json').stdout)}

        def size(name, kind):
            with Image.open(got[name][1].with_suffix(f'.{kind}.jpg')) as im:
                return im.size

        self.assertEqual((size('wide', 'big'), size('small', 'big')), ((1920, 1080), (800, 450)))
        self.assertEqual((size('wide', 'lean'), size('small', 'lean')), ((1422, 800), (1422, 800)))
        self.assertEqual((got['wide'][0]['sw'], got['wide'][0]['sh']), (3840, 2160))

    def test_lean_undoes_the_slant_of_the_panel(self):
        from PIL import Image
        loader = importlib.machinery.SourceFileLoader('lwe_module', str(SCRIPT))
        lwe = importlib.util.module_from_spec(importlib.util.spec_from_loader('lwe_module', loader))
        loader.exec_module(lwe)
        model = (PLUGIN / 'model.luau').read_text()
        self.assertIn('M.SLANT = 35 / 520', model)
        self.assertAlmostEqual(lwe.LEAN_K, 35 / 520)
        im = Image.new('RGB', (1600, 900))
        im.paste((255, 255, 255), (800, 0, 1600, 900))  # an upright edge in the middle
        out = lwe.lean(im).convert('L')
        edge = lambda y: next(x for x in range(out.width) if out.getpixel((x, y)) > 127)
        k, mid = lwe.LEAN_K, out.width / 2
        for y in (5, 400, 795):  # the panel moves a row right by k * (middle - y): the edge must land upright
            self.assertAlmostEqual(edge(y) + k * (400 - y), mid, delta=1.5)

    def engine(self, draws=True):
        """An LWE that saves its screenshot, or never draws because windows cover it."""
        from PIL import Image
        frame = self.home / 'frame.png'
        Image.effect_mandelbrot((192, 108), (-2, -1, 1, 1), 40).convert('RGB').save(frame)
        copy = f'[ "$1" = --screenshot ] && cp "{frame}" "$2"' if draws else ':'
        self.stub('engine', f"""echo "engine $*" >> "{self.log}"
while [ $# -gt 0 ]; do {copy}; shift; done; exec sleep 20""")
        self.config(f'binary = "{self.bin}/engine"\n')

    def test_render_takes_only_small_safe_scenes(self):
        d = self.steam / 'workshop/content/431960/100003'
        d.mkdir(parents=True)
        (d / 'project.json').write_text(json.dumps({'title': 'x', 'type': 'scene', 'contentrating': 'Everyone', 'preview': 'preview.jpg'}))
        self.picture(d / 'preview.jpg', (9, 200, 9), (1920, 1080))
        self.assertEqual(self.lwe('library', '--small').stdout.split(), ['300x300', '100001'])
        self.engine()
        out = self.lwe('library', '--render').stdout
        self.assertIn('1 of 1 scenes', out)
        log = self.log.read_text()
        self.assertIn('--backend headless -W 2560 -H 1440', log)
        self.assertNotIn('100002', log)
        self.assertNotIn('--screen-root', log, 'it must not draw on a real monitor')
        self.assertEqual(self.lwe('library', '--small').stdout, '')
        self.assertIn('already', self.lwe('library', '--render').stdout)
        self.lwe('library', '--broken', '100001')
        item = lambda: next(i for i in json.loads(self.lwe('library').stdout)['items'] if i['id'] == '100001')
        self.assertEqual((item()['broken'], item()['still'], item()['sh']), (True, False, 300))
        self.assertEqual(self.lwe('library', '--small').stdout, '')
        self.lwe('library', '--works', '100001')
        self.assertEqual((item()['broken'], item()['still']), (False, True))
        self.lwe('suspend')
        self.assertIn('suspended', self.lwe('library', '--render', ok=False).stderr)

    def test_a_scene_is_drawn_in_its_own_shape(self):
        import struct
        scene = json.dumps({'general': {'orthogonalprojection': {'width': 1080, 'height': 1920}}}).encode()
        text = lambda t: struct.pack('<I', len(t)) + t
        pkg = text(b'PKGV0001') + struct.pack('<I', 1) + text(b'scene.json') + struct.pack('<II', 0, len(scene)) + scene
        d = self.home / 'item'
        d.mkdir()
        loader = importlib.machinery.SourceFileLoader('lwe_shape', str(SCRIPT))
        lwe = importlib.util.module_from_spec(importlib.util.spec_from_loader('lwe_shape', loader))
        loader.exec_module(lwe)
        self.assertEqual(lwe.scene_size(d), (2560, 1440))
        (d / 'scene.pkg').write_bytes(pkg)
        self.assertEqual(lwe.scene_size(d), (1440, 2560))
        (d / 'scene.pkg').write_bytes(b'broken')
        self.assertEqual(lwe.scene_size(d), (2560, 1440))

    def test_a_still_is_there_at_once(self):
        """The unit has captured none (covered by windows): draw it off screen, else take the preview, never wait 30 s."""
        self.engine()
        self.lwe('set', '100001', '-m', 'DP-1')
        still = Path(self.lwe('frame', 'DP-1').stdout.strip())
        self.assertEqual(still, self.home / '.cache/lwe/frames/DP-1-100001.png')
        still.unlink()
        self.stub('engine', 'exit 1')
        start = time.time()
        still = Path(self.lwe('frame', 'DP-1').stdout.strip())
        self.assertLess(time.time() - start, 5)
        self.assertEqual(still.parent.name, 'render', 'a preview is not kept as a captured still')
        from PIL import Image
        with Image.open(still) as picture:
            self.assertEqual(picture.size, (100, 60))

    # -- picks, transitions, history

    def test_pick_is_remembered_and_old_playlist_state_goes(self):
        p = self.home / '.local/state/lwe/state.json'
        p.parent.mkdir(parents=True)
        p.write_text(json.dumps({'outputs': {}, 'playlists': {'DP-1': {'name': 'x'}}}))
        still = self.home / '.cache/lwe/frames/HDMI-A-1-100002.png'
        self.picture(still, (1, 2, 3), (4, 4))
        os.utime(still, (1000, 1000))
        self.lwe('set', '-m', 'DP-1', '100001')
        st = self.state()
        self.assertEqual(st['outputs']['DP-1']['id'], '100001')
        self.assertLess(abs(st['used']['100001'] - time.time()), 30)
        self.assertEqual(st['used']['100002'], 1000)
        self.assertNotIn('playlists', st)

    def test_random_skips_what_was_shown_last(self):
        for wid in ('100003', '100004'):
            d = self.steam / f'workshop/content/431960/{wid}'
            d.mkdir()
            (d / 'project.json').write_text(json.dumps({'title': wid, 'type': 'scene'}))
        p = self.home / '.local/state/lwe/state.json'
        p.parent.mkdir(parents=True)
        for _ in range(12):
            p.write_text(json.dumps({'outputs': {}, 'used': {'100001': 30, '100002': 20, '100003': 10}}))
            self.lwe('set', '-m', 'DP-1', 'random')
            self.assertIn(self.state()['outputs']['DP-1']['id'], ('100003', '100004'))

    def test_theme_hook_gets_the_still(self):
        self.lwe('theme', '/a b.png')  # no hook: nothing to do
        self.config(f'primary = "DP-1"\n[hooks]\ntheme = \'echo "theme $LWE_MONITOR $LWE_FRAME" >> "{self.log}"\'\n')
        self.lwe('theme', '/a b.png')
        self.assertIn('theme DP-1 /a b.png\n', self.log.read_text())
        rows = json.loads(self.lwe('get', '--json').stdout)
        self.assertEqual([(r['monitor'], r['primary']) for r in rows], [('DP-1', True)])

    def test_transition_only_between_two_pictures(self):
        root = self.home / 'Pictures/wallpapers'
        for n in ('one', 'two'):
            self.picture(root / f'{n}.png', (9, 9, 9), (10, 10))
        self.config('[images]\ntransition = ["grow"]\ntransition_seconds = 1.2\n')
        self.lwe('set', '-m', 'DP-1', str(root / 'one.png'))
        self.assertIn('--transition-type none', self.log.read_text())
        self.log.write_text('')
        self.lwe('set', '-m', 'DP-1', str(root / 'two.png'))
        self.assertIn('--transition-type grow --transition-duration 1.2', self.log.read_text())
        self.config('[images]\ntransition = "sparkle"\n')
        self.assertIn('bad value for transition', self.lwe('get', ok=False).stderr)

    def test_sfw_mode_refuses_a_mature_pick(self):
        (self.home / '.cache/lwe').mkdir(parents=True)
        (self.home / '.cache/lwe/ratings.json').write_text('{"100001":"Everyone","100002":"Mature"}')
        self.lwe('sfw', 'on')
        self.assertIn('NSFW', self.lwe('set', '-m', 'DP-1', '100002', ok=False).stderr)

    def test_script_playlists_are_gone(self):
        for verb in ('playlist', 'next', 'tick'):
            self.assertIn('invalid choice', self.lwe(verb, ok=False).stderr)

    # -- doctor

    def journal(self, *lines):
        out = self.home / 'journal'
        out.write_text('\n'.join(json.dumps({'MESSAGE': m, '__REALTIME_TIMESTAMP': '1797000000000000'}) for m in lines) + '\n')
        self.stub('journalctl', f'cat "{out}"')

    def test_doctor_names_what_was_not_drawn_in_the_last_run(self):
        self.lwe('set', '-m', 'DP-1', '100001')
        self.journal('lwe: exec we --bg /w/100009 --fps 30', 'Failed to setup object 1: x',
                     'lwe: exec we --bg /w/100001 --fps 30',
                     "Failed to setup object 39: GLSL parsing Failed: ERROR: 0:359: 'SOFTBLEND_DEPTH_SAMPLER' : undeclared identifier",
                     "ERROR: 0:359: '' : compilation terminated", 'Failed to setup object 40: Vertex info')
        out = self.lwe('doctor', ok=False).stdout
        self.assertIn('WARN DP-1: 100001 has 2 part(s)', out)
        self.assertIn("'SOFTBLEND_DEPTH_SAMPLER' : undeclared identifier", out)
        self.journal('lwe: exec we --bg /w/100001 --fps 30', 'Running')
        self.assertIn('ok   DP-1: 100001 drew without errors', self.lwe('doctor', ok=False).stdout)

    # -- picker panel

    def test_picker_under_a_stub_shell(self):
        for speed in ([], ['slow']):  # slow: every step in its own callback
            r = subprocess.run(['lua', 'tests/picker_test.lua', *speed], cwd=PLUGIN, capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_cycle_under_a_stub_shell(self):
        r = subprocess.run(['lua', 'tests/service_test.lua'], cwd=PLUGIN, capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)


if __name__ == '__main__':
    unittest.main()
