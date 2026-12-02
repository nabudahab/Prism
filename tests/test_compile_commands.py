"""Check editor database publication for firmware and verification programs.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_compile_commands
"""
import json
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from scripts import compile_commands

ROOT = Path(__file__).resolve().parents[1]


class CompilationDatabaseTests(unittest.TestCase):
    """Check publication and replacement of per-source editor commands."""

    def setUp(self):
        (ROOT / 'local').mkdir(exist_ok=True)
        directory = tempfile.TemporaryDirectory(dir=ROOT / 'local', prefix='editor c ')
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)

    def test_rebuild_replaces_its_include_path_and_preserves_other_sources(self):
        first = self.root / 'first.c'
        second = self.root / 'second.c'
        records = compile_commands.entries([str(first), str(second)], ['cc', '-I', 'old map'], self.root)
        compile_commands.publish(records, self.root)
        replacement = compile_commands.entries([str(first)], ['cc', '-I', 'moved map'], self.root)
        compile_commands.publish(replacement, self.root)
        actual = json.loads((self.root / 'compile_commands.json').read_text())
        self.assertEqual(actual, [replacement[0], records[1]])

    def test_external_sources_do_not_create_a_checkout_database(self):
        records = compile_commands.entries([str(ROOT / 'benchmarks/binary_search.c')], ['cc'], self.root)
        compile_commands.publish(records, self.root)
        self.assertFalse((self.root / 'compile_commands.json').exists())

    def test_program_preparation_publishes_the_same_compile_flags_before_compilation(self):
        from verification import program_io

        program = self.root / 'workload.c'
        program.write_text('#include "prism_memory_map.h"\nint main(void) { return PRISM_RAM_BASE; }\n')
        generated = self.root / 'map output'
        generated.mkdir()
        output = self.root / 'program output'
        calls = []

        def compile_program(command, log):
            calls.append(command)
            raise RuntimeError('stop after editor publication')

        layout = SimpleNamespace(generated=generated, memory={'ram_bytes': 4096},
                                 software_target={'compiler': {'march': 'rv32i', 'abi': 'ilp32'}})
        with patch.object(program_io, 'reset_case'), \
                patch.object(program_io, 'execute', side_effect=compile_program), \
                patch.object(program_io, 'publish', side_effect=lambda records:
                             compile_commands.publish(records, self.root)), \
                self.assertRaisesRegex(RuntimeError, 'stop after editor publication'):
            program_io.prepare_program(program, output, layout=layout)
        records = json.loads((output / 'compile_commands.json').read_text())
        self.assertEqual(records, json.loads((self.root / 'compile_commands.json').read_text()))
        self.assertEqual(records[0]['file'], str(program))
        arguments = records[0]['arguments']
        self.assertIn(str(generated), arguments)
        self.assertIn('-ffreestanding', arguments)
        self.assertEqual(arguments[-2:], ['-c', str(program)])
        self.assertNotIn('-o', arguments)
        self.assertNotIn('-T', arguments)
        compiler_flags = list(map(str, calls[0][1:calls[0].index('-Wl,--no-relax')]))
        self.assertEqual(arguments[1:-2], compiler_flags)


if __name__ == '__main__':
    unittest.main()
