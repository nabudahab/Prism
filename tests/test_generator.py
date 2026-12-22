"""Check pinned upstream generators with a local Git repository and file:// downloads."""
from contextlib import redirect_stdout
import copy
import hashlib
import io
import os
from pathlib import Path
import platform
import subprocess
import tarfile
import tempfile
import unittest
from unittest.mock import patch

from scripts.build import generator
from scripts.build.components import Components
from scripts.build.component_tests import run_component

GENERATED = 'module upstream_unit;\nendmodule\n'
HOST = f'{platform.system()}-{platform.machine()}'.lower()


def sha256(data):
    return hashlib.sha256(data).hexdigest()


class GeneratorTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        upstream = self.root / 'upstream'
        (upstream / 'hdl').mkdir(parents=True)
        (upstream / 'hdl/a.part').write_text('module upstream_unit;\n')
        (upstream / 'hdl/b.part').write_text('endmodule\n')
        (upstream / 'LICENSE').write_text('terms\n')
        git = ['git', '-C', str(upstream), '-c', 'user.name=test', '-c', 'user.email=test@example.invalid',
               '-c', 'commit.gpgsign=false']
        for arguments in (['init', '-q'], ['add', '.'], ['commit', '-qm', 'sources']):
            subprocess.run([*git, *arguments], check=True, capture_output=True)
        commit = subprocess.run([*git, 'rev-parse', 'HEAD'], check=True, capture_output=True, text=True).stdout.strip()

        tool = b'#!/bin/sh\nout=$1\nshift\ncat "$@" > "$out"\n'
        archive = self.root / 'tool.tar.gz'
        with tarfile.open(archive, 'w:gz') as stream:
            entry = tarfile.TarInfo('bin/join')
            entry.size, entry.mode = len(tool), 0o755
            stream.addfile(entry, io.BytesIO(tool))
        plain = self.root / 'notes.txt'
        plain.write_text('notes\n')

        self.component = self.root / 'component'
        self.component.mkdir()
        self.manifest = self.component / 'component.toml'
        self.manifest.write_text('')
        (self.component / 'tail.part').write_text('')
        self.data = {'name': 'unit', 'generator': {
            'repository': upstream.as_uri(), 'commit': commit, 'host': HOST, 'inputs': ['tail.part'],
            'notices': ['LICENSE'],
            'downloads': [{'url': archive.as_uri(), 'sha256': sha256(archive.read_bytes()), 'unpack': 'tool'},
                          {'url': plain.as_uri(), 'sha256': sha256(plain.read_bytes())}],
            'commands': [['test', '-f', '{downloads}/notes.txt'],
                         ['{downloads}/tool/bin/join', '{output}/unit.sv', 'glob:{source}/hdl/*.part',
                          '{component}/tail.part']],
            'outputs': {'unit.sv': sha256(GENERATED.encode())}}}
        build = patch.object(generator, 'ROOT', self.root)
        build.start()
        self.addCleanup(build.stop)
        environment = patch.dict(os.environ)
        environment.start()
        self.addCleanup(environment.stop)
        os.environ.pop(generator.SWITCH, None)

    def outputs(self, data=None):
        with redirect_stdout(io.StringIO()):
            return generator.outputs(self.manifest, data or self.data)

    def changed(self, **values):
        data = copy.deepcopy(self.data)
        data['generator'].update(values)
        return data

    def test_generates_once_and_keeps_the_notices(self):
        generator.validate(self.manifest, self.data)
        generated, = self.outputs()
        self.assertEqual(generated.read_text(), GENERATED)
        self.assertEqual((generated.parent / 'notices/LICENSE').read_text(), 'terms\n')
        with patch.object(generator, '_generate', side_effect=AssertionError('generated twice')):
            self.assertEqual(self.outputs(), [generated])
        self.assertEqual([path.name for path in generated.parent.parent.iterdir() if path.is_dir()],
                         [generated.parent.name])

    def test_an_edited_output_is_generated_again(self):
        generated, = self.outputs()
        generated.write_text('edited\n')
        self.outputs()
        self.assertEqual(generated.read_text(), GENERATED)

    def test_the_directory_follows_the_pin_and_the_inputs(self):
        first = generator.directory(self.manifest, self.data)
        self.assertNotEqual(first, generator.directory(self.manifest, self.changed(commit='0' * 40)))
        (self.component / 'tail.part').write_text('\n')
        self.assertNotEqual(first, generator.directory(self.manifest, self.data))

    def test_rejects_content_that_differs_from_its_pin(self):
        with self.assertRaisesRegex(ValueError, r'unit\.sv has SHA-256 \w+, but generator\.outputs pins'):
            self.outputs(self.changed(outputs={'unit.sv': '0' * 64}))
        downloads = [{**self.data['generator']['downloads'][0], 'sha256': '0' * 64}]
        with self.assertRaisesRegex(ValueError, r'tool\.tar\.gz has SHA-256 \w+, but the manifest pins'):
            self.outputs(self.changed(downloads=downloads))

    def test_reports_failed_steps(self):
        for values, message in (
                ({'commit': '0' * 40}, 'cannot fetch'),
                ({'commands': [['false']]}, r'failed \(1\); see .*\.log'),
                ({'commands': [['true']]}, r'wrote no unit\.sv'),
                ({'commands': [['true', 'glob:{source}/none/*']]}, 'matches no file'),
                ({'notices': ['MISSING']}, 'missing upstream: MISSING'),
                ({'host': 'other-machine'}, 'runs on other-machine')):
            with self.subTest(message=message), self.assertRaisesRegex(ValueError, message):
                self.outputs(self.changed(**values))

    def test_validation_names_the_bad_field(self):
        for values, message in (
                ({'commit': 'main'}, r'generator\.commit must be a full 40-digit commit'),
                ({'outputs': {'../unit.sv': '0' * 64}}, 'relative path'),
                ({'outputs': {'unit.txt': '0' * 64}}, r'needs a \.v or \.sv name'),
                ({'commands': []}, r'generator\.commands'),
                ({'notices': []}, r'generator\.notices'),
                ({'inputs': ['absent']}, 'missing file: absent'),
                ({'downloads': [{'url': 'file:///a'}]}, r'downloads\[0\]\.sha256')):
            with self.subTest(message=message), self.assertRaisesRegex(ValueError, message):
                generator.validate(self.manifest, self.changed(**values))

    def test_generate_0_skips_benches_until_the_outputs_exist(self):
        os.environ[generator.SWITCH] = '0'
        with self.assertRaisesRegex(ValueError, 'GENERATE=0'):
            self.outputs()

        class Action:
            record = {}

        components = Components()
        components.records = {self.manifest.resolve(): {**self.data, 'unit_tests': ['unit_tb'],
                                                        'entrypoints': {'unit': {'top': 'unit'}}}}
        output = io.StringIO()
        with patch('scripts.build.component_tests.Components', return_value=components), \
                patch.object(components, 'load', return_value=components.records[self.manifest.resolve()]), \
                patch('scripts.build.component_tests.missing', return_value=[]), \
                patch('scripts.build.component_tests.run_bench') as bench, redirect_stdout(output):
            run_component(self.manifest.resolve(), self.root / 'output', Action)
        bench.assert_not_called()
        self.assertRegex(output.getvalue(), r'\ASKIP unit_tb: needs .*unit sources')
        self.assertEqual(len(Action.record['skipped']), 1)

        del os.environ[generator.SWITCH]
        self.outputs()
        os.environ[generator.SWITCH] = '0'
        self.assertEqual(len(self.outputs()), 1)


if __name__ == '__main__':
    unittest.main()
