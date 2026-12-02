"""Check manifest kinds, SoC and system check through Make, and bench descriptions.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_object_actions"""
from contextlib import nullcontext, redirect_stdout, redirect_stderr
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from scripts import workflow
from scripts.build import objects
from scripts.build.layout import Layout, ROOT
from tests.soc_inputs import fixture_board, fixture_path, fixture_tile, soc_text

GCC = os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc'


class ObjectActionTests(unittest.TestCase):
    """Check that Make resolves a manifest, validates it and keys its output by path."""

    def setUp(self):
        environment = patch.dict(os.environ)
        environment.start()
        self.addCleanup(environment.stop)
        temporary = tempfile.TemporaryDirectory(prefix='prism-objects-')
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.manifest = self.root / 'design.toml'
        self.manifest.write_text(soc_text(fixture_path('scalar')))

    def run_make(self, verb, *words):
        environment = {key: value for key, value in os.environ.items() if key not in workflow.MAKE_STATE}
        return subprocess.run(['make', '--no-print-directory', verb, *words], cwd=ROOT, env=environment,
                              capture_output=True, text=True, timeout=600)

    def test_check_prepares_soc_inputs(self):
        output = self.root / 'check-output'
        result = self.run_make('check', str(self.manifest), f'OUTPUT={output}')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('PASS check', result.stdout)
        self.assertIn(f'Generated inputs: {output / "generated"}', result.stdout)
        self.assertTrue((output / 'generated/tile_selection.vh').is_file())
        self.assertTrue((output / 'generated/soc_peripherals.sv').is_file())
        target = json.loads((output / 'generated/software-target.json').read_text())
        selected = Layout(self.manifest, build_root=self.root / 'layout')
        self.assertEqual(target['compiler'], selected.software_target['compiler'])

    def test_check_rejects_invalid_configuration(self):
        self.manifest.write_text('unknown_hardware = true\n' + self.manifest.read_text())
        result = self.run_make('check', str(self.manifest))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('unknown_hardware', result.stderr)
        self.assertNotIn('PASS check', result.stdout)

    @unittest.skipUnless(shutil.which(GCC), 'RISC-V GCC unavailable')
    def test_check_validates_system_connections_and_board_clocks(self):
        parked = self.root / 'parked.toml'
        parked.write_text('extends = "design.toml"\nboot_service = false\n')
        source = (f'name = "lab"\n[clocks]\ncpu = 100\n[socs.mcu]\nmanifest = "{parked}"\nclock = "cpu"\n'
                  f'peripheral_clock = "cpu"\n[board]\nplatform = "{fixture_board()}"\n')
        system = self.root / 'fixture-system.toml'
        system.write_text(source)
        output = self.root / 'system-check'
        result = self.run_make('check', str(system), f'OUTPUT={output}')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue((output / 'generated/synth/prism_system.sv').is_file())
        self.assertTrue((output / 'generated/synth/board/prism_system_fpga.sv').is_file())
        self.assertFalse((output / 'generated/synth/board/post_synth.dcp').exists())

    def test_relative_and_absolute_paths_resolve_same_object(self):
        relative = Path(os.path.relpath(self.manifest, ROOT))
        self.assertEqual(Layout(relative).config_path, Layout(self.manifest).config_path)

    def test_independent_files_with_same_name_have_separate_artifacts(self):
        other = self.root / 'another.toml'
        other.write_text(self.manifest.read_text().replace(str(fixture_tile('scalar')), str(fixture_tile('cacheless'))))
        first, second = Layout(self.manifest), Layout(other)
        self.assertEqual(first.name, second.name)
        self.assertNotEqual(first.build_root, second.build_root)
        self.assertEqual(first.core_path, fixture_tile('scalar', 'core'))
        self.assertEqual(first.memory['ram_base'], second.memory['ram_base'])

    def test_explicit_object_ignores_inherited_selection(self):
        expected = Layout(self.manifest).software_target['compiler']
        with patch.dict(os.environ, CONFIG='missing_preset'):
            self.assertEqual(Layout(self.manifest).software_target['compiler'], expected)

    def test_old_selection_variables_are_rejected(self):
        for setting in ('SOC=probe-design', 'ISA=rv32i', 'SYSTEM=other.py', 'CONFIG=probe-design', 'CPU_MHZ=20', 'PART=other',
                        'SCOPE=core', 'MODE=routed', 'CHECK=1', 'IMPLEMENT=1', 'PROGRAM_BOARD=1'):
            with self.subTest(setting=setting), self.assertRaisesRegex(
                    ValueError, f'lint does not accept {setting.split("=")[0]}'):
                workflow.parse(['lint', str(self.manifest), setting], {})

    def test_manifest_kinds_and_unsupported_documents(self):
        self.assertEqual(objects.design(self.manifest).kind, 'soc')
        self.assertEqual(objects.design(fixture_path('board')).kind, 'system')
        self.assertEqual(objects.design(fixture_tile('scalar', 'core')).kind, 'component')
        child = self.root / 'child.toml'
        child.write_text('extends = "design.toml"\n')
        self.assertEqual(objects.design(child).kind, 'soc')
        for content in ('[operation]\ntask="lint"', 'task="lint"', 'name="incomplete"'):
            with self.subTest(content=content):
                self.manifest.write_text(content)
                with self.assertRaisesRegex(ValueError, 'not a component, SoC or system'):
                    objects.design(self.manifest)
        python = self.root / 'system.py'
        python.write_text('raise RuntimeError("must not run")\n')
        with self.assertRaisesRegex(ValueError, 'TOML manifest'):
            objects.design(python)

    def write_bench(self, content):
        path = self.root / 'bench description.toml'
        path.write_text(content)
        return path

    def test_bench_relative_source_and_packed_parameter_declarations(self):
        source = ROOT / 'testbench/soc/system_tb.sv'
        relative = Path(os.path.relpath(source, self.root))
        path = self.write_bench(f'source = "{relative}"\n[parameters]\nFAULT_PC = "32\'hFFFFFFF8"\nRAM_LAT = 3\n')
        selected = objects.bench(path, Layout(self.manifest))
        self.assertEqual(selected.source, source)
        self.assertEqual(selected.parameters['FAULT_PC'], "32'hFFFFFFF8")
        self.assertEqual(selected.parameters['RAM_LAT'], 3)

    def test_bench_rejects_owned_mistyped_and_clock_keys_before_tools(self):
        # Undeclared names reach the tools; tests.test_bench_parameters checks their rejection.
        source = ROOT / 'testbench/soc/system_tb.sv'
        for entry, message in (('EXTENSIONS = 7', 'belongs to the selected SoC'),
                               ('NUM_HARTS = 7', 'belongs to the selected SoC'),
                               ('LAT = true', 'integer or SV-literal string'),
                               ('LAT = 7.5', 'integer or SV-literal string'),
                               ('LAT = [7]', 'integer or SV-literal string'),
                               ('LAT = { value = 7 }', 'scalar or scalar array'),
                               ('"LAT = 7 -GOTHER" = 1', 'not an SV identifier')):
            path = self.write_bench(f'source = "{source}"\n[parameters]\n{entry}\n')
            with self.subTest(entry=entry), self.assertRaisesRegex(ValueError, message):
                objects.bench(path, Layout(self.manifest))
        path = self.write_bench(f'source = "{source}"\n[parameters]\nUNDECLARED = 7\n')
        self.assertEqual(objects.bench(path, Layout(self.manifest)).parameters, {'UNDECLARED': 7})
        # The SoC's target_clock_mhz owns the GLS clock.
        path = self.write_bench(f'source = "{source}"\nclock_hz = 50000000\n')
        with self.assertRaisesRegex(ValueError, "unknown key 'clock_hz'"):
            objects.bench(path, Layout(self.manifest))

    def test_system_alias_and_explicit_module_reach_the_simulator(self):
        commands = []
        with patch('scripts.build.artifacts.session', return_value=nullcontext()), \
                patch.object(workflow.Action, 'run', autospec=True,
                          side_effect=lambda action, command, **options: commands.append(list(map(str, command)))):
            for bench in ('system.sv', 'testbench/soc/system_tb.sv'):
                with self.subTest(bench=bench):
                    verb, manifest, values = workflow.parse(
                        ['sim', str(self.manifest), 'BENCH=testbench/soc/system_tb.sv' if '/' in bench else f'BENCH={fixture_path("scalar")}',
                         f'IMAGE={fixture_path("scalar")}', f'OUTPUT={self.root / "sim"}'], {})
                    values['BENCH'] = Path(bench)
                    with redirect_stdout(io.StringIO()):
                        workflow.dispatch(verb, manifest, values)
                    command = commands[-1]
                    self.assertIn(str(ROOT / 'testbench/soc/system_tb.sv'), command)
                    self.assertEqual(command[command.index('--top') + 1], 'system_tb')
            source = self.root / 'different_filename.sv'
            source.write_text('module chosen_tb #(parameter int LAT = 2)(); endmodule\n')
            with self.assertRaisesRegex(ValueError, 'set top in a bench description'):
                objects.bench(source, Layout(self.manifest))
            path = self.write_bench(f'source = "{source.name}"\ntop = "chosen_tb"\n[parameters]\nLAT = 7\n')
            verb, manifest, values = workflow.parse(['sim', str(self.manifest), f'BENCH={path}',
                                                     f'OUTPUT={self.root / "custom"}'], {})
            with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
                workflow.dispatch(verb, manifest, values)
            command = commands[-1]
            self.assertEqual(command[command.index('--top') + 1], 'chosen_tb')
            self.assertIn('LAT=7', command)


if __name__ == '__main__':
    unittest.main()
