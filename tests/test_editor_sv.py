"""Check generated editor paths, remembered hardware and the Zed LSP launcher.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_editor_sv
"""
from contextlib import redirect_stdout, redirect_stderr
import io
import json
import os
from pathlib import Path
import shlex
import shutil
import tempfile
import unittest
from unittest.mock import patch

from scripts import editor_sv
from tests.soc_inputs import fixture_input, fixture_path
from scripts.build.layout import Layout
from scripts.build.registers import copy_map

ROOT = editor_sv.ROOT


def setUpModule():
    (ROOT / 'local').mkdir(exist_ok=True)


class LauncherTests(unittest.TestCase):
    """Check language-server discovery and preparation before the LSP handoff."""

    def test_manifest_paths_follow_the_checkout_and_preserve_external_paths(self):
        with tempfile.TemporaryDirectory(dir=ROOT / 'local') as directory:
            root = Path(directory)
            selected = root / '.slang/local/soc.json'
            selected.parent.mkdir(parents=True)
            with patch.object(editor_sv, 'ROOT', root):
                with self.assertRaisesRegex(ValueError, 'make editor-sv'):
                    editor_sv.selected_config()
                selected.write_text(json.dumps({'manifest': 'local/chosen.toml'}))
                self.assertEqual(editor_sv.selected_config(), root / 'local/chosen.toml')
                external = fixture_path('scalar')
                selected.write_text(json.dumps({'manifest': str(external)}))
                self.assertEqual(editor_sv.selected_config(), external)

    def test_server_discovery_honors_explicit_path_and_reports_a_bad_override(self):
        with patch.dict(os.environ, {'PRISM_SLANG_SERVER': '/chosen/slang'}), \
                patch.object(editor_sv.shutil, 'which', return_value='/chosen/slang') as which:
            self.assertEqual(editor_sv.find_server(), '/chosen/slang')
            which.assert_called_once_with('/chosen/slang')
        with patch.dict(os.environ, {'PRISM_SLANG_SERVER': '/missing/slang'}), \
                patch.object(editor_sv.shutil, 'which', return_value=None):
            with self.assertRaisesRegex(ValueError, 'PRISM_SLANG_SERVER is not executable'):
                editor_sv.find_server()

    def test_server_discovery_uses_path_before_zed_downloads(self):
        with patch.dict(os.environ, {}, clear=True), \
                patch.object(editor_sv.shutil, 'which', return_value='/tools/slang-server'):
            self.assertEqual(editor_sv.find_server(), '/tools/slang-server')

    def test_server_discovery_finds_zed_downloads_under_xdg(self):
        with tempfile.TemporaryDirectory(dir=ROOT / 'local') as directory:
            data = Path(directory)
            extension = data / 'zed/extensions/work/verilog/slang-server'
            installed = data / 'zed/languages/slang-server-v0.3.1/slang-server'
            for index, binary in enumerate((extension, installed)):
                binary.parent.mkdir(parents=True)
                binary.touch(mode=0o755)
                os.utime(binary, (index + 1, index + 1))
            with patch.dict(os.environ, {'XDG_DATA_HOME': str(data)}, clear=True), \
                    patch.object(editor_sv.sys, 'platform', 'linux'), \
                    patch.object(editor_sv.shutil, 'which', return_value=None):
                self.assertEqual(editor_sv.find_server(), str(installed))
                installed.unlink()
                self.assertEqual(editor_sv.find_server(), str(extension))
                extension.unlink()
                with self.assertRaisesRegex(ValueError, 'Install slang-server'):
                    editor_sv.find_server()

    def test_startup_prepares_before_exec_and_keeps_stdout_for_lsp(self):
        events = []

        def prepare(config):
            events.append(('prepare', config))
            print('Preparing editor inputs')

        with patch.object(editor_sv, 'find_server', return_value='/tools/slang-server'), \
                patch.object(editor_sv, 'selected_config', return_value=ROOT / 'local/soc.toml'), \
                patch.object(editor_sv, 'prepare', side_effect=prepare), \
                patch.object(editor_sv.os, 'chdir') as chdir, \
                patch.object(editor_sv.os, 'execv', side_effect=lambda *args: events.append(('exec', args))), \
                redirect_stdout(io.StringIO()) as stdout, redirect_stderr(io.StringIO()) as stderr:
            editor_sv.serve()
        self.assertEqual(stdout.getvalue(), '')
        self.assertIn('Preparing editor inputs', stderr.getvalue())
        self.assertEqual(events, [('prepare', ROOT / 'local/soc.toml'),
                                  ('exec', ('/tools/slang-server', ['/tools/slang-server']))])
        chdir.assert_called_once_with(ROOT)


@unittest.skipUnless(shutil.which('verilator'), 'Verilator unavailable')
class ConfigurationTests(unittest.TestCase):
    """Check that editor include paths follow regenerated SoC inputs."""

    def test_relocated_map_and_deleted_build_refresh_the_active_include_path(self):
        with tempfile.TemporaryDirectory(dir=ROOT / 'local', prefix='editor paths ') as directory:
            root = Path(directory) / 'checkout with spaces'
            root.mkdir()
            manifest = root / 'soc.toml'
            memory = Path(directory) / 'map elsewhere/layout.toml'
            memory.parent.mkdir()
            copy_map(fixture_input('scalar', 'memory'), memory)
            original = memory.read_text()
            self.assertIn('ram_base = 0x80000000', original)
            memory.write_text(original.replace('ram_base = 0x80000000', 'ram_base = 0x90000000'))
            manifest.write_text(f'extends = {json.dumps(str(fixture_path("scalar")))}\n'
                                'name = "editor_test"\nmemory = "../map elsewhere/layout.toml"\n')
            override = root / '.slang/local/server.json'
            override.parent.mkdir(parents=True)
            override.write_text('{"flags": "-Wno-width-expand"}\n')

            def layout(config):
                return Layout(config, build_root=root / 'build output')

            with patch.object(editor_sv, 'ROOT', root), \
                    patch.object(editor_sv, 'Layout', side_effect=layout), redirect_stdout(io.StringIO()):
                editor_sv.prepare(manifest)
                self.assertEqual(editor_sv.selected_config(), manifest)
                settings = json.loads((root / '.slang/server.json').read_text())
                flags = shlex.split(settings['flags'])
                self.assertEqual(flags[:2], ['-I', 'build output/generated'])
                for flag, path in zip(flags[::2], flags[1::2]):
                    self.assertEqual(flag, '-I')
                    self.assertTrue((root / path).is_dir(), path)
                self.assertIn('build output/generated', settings['index'][0]['dirs'])
                header = root / 'build output/generated/memory_layout.vh'
                self.assertIn("PRISM_RAM_BASE 32'h90000000", header.read_text())
                shutil.rmtree(root / 'build output')
                memory.write_text(original)
                editor_sv.prepare(editor_sv.selected_config())
                self.assertIn("PRISM_RAM_BASE 32'h80000000", header.read_text())
                self.assertEqual(override.read_text(), '{"flags": "-Wno-width-expand"}\n')


if __name__ == '__main__':
    unittest.main()
