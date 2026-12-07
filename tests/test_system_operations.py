"""Check system synth/route/bitstream outputs, bitstream.json matching, program and upload selection.

The system and its boot services are generated for real; Action.run stands in
for Vivado and the uploader. The Vivado stand-in writes post_synth.dcp for
synthesis; timing.json and post_route.dcp, named after the strategy, for each
implementation attempt, with the exit and slack a test sets in self.routes; and
a bitstream that names the routed checkpoint it came from, or a partial one and
a failure for the strategies in self.unexportable.
No FPGA is programmed and no serial port is opened.
Run: PYTHONPATH=.:verification python3 -m unittest tests.test_system_operations"""
from contextlib import redirect_stdout, redirect_stderr
import hashlib
import io
import json
import os
import re
from pathlib import Path
import shutil
import tempfile
import tomllib
import unittest
from unittest.mock import patch

from scripts import workflow
from tests.soc_inputs import fixture_board, fixture_input, fixture_path
from scripts.build import manifests, system_platform

ROOT = workflow.ROOT
GCC = os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc'


def system_text(soc, name='system', bridge_component=None):
    pins = ('uart_rx = { input = "serial.rx" }\nuart_tx = { output = "serial.tx" }\n' if bridge_component else
            'uart_rx = { input = "mcu.uart_rx" }\nuart_tx = { output = "mcu.uart_tx" }\n')
    text = (f'name = "{name}"\n[clocks]\ncpu = 25\nperipheral = 100\n'
            f'[socs.mcu]\nmanifest = "{soc}"\nclock = "cpu"\nperipheral_clock = "peripheral"\n')
    if bridge_component:
        text += (f'[socs.second]\nmanifest = "{soc}"\nclock = "cpu"\nperipheral_clock = "peripheral"\n'
                 '[uart_bridges.serial]\ntargets = ["mcu", "second"]\n'
                 f'component = {json.dumps(str(bridge_component))}\n')
    return text + f'[board]\nplatform = "{fixture_board()}"\n[board.pins]\n' + pins + 'leds = { output = "mcu.gpio_out" }\n'


@unittest.skipUnless(shutil.which(GCC) and shutil.which(os.environ.get('VERILATOR', 'verilator')),
                     'RISC-V GCC or Verilator unavailable')
class SystemOperationTests(unittest.TestCase):
    """Verify build-stage artifacts and descriptor checks for programming and upload."""

    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix='prism-system-operations-')
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.soc = self.root / 'soc.toml'
        self.soc.write_text(f'extends = "{fixture_path("scalar")}"\nname = "soc"\n')
        self.system = self.root / 'fixture-system.toml'
        self.system.write_text(system_text('soc.toml'))
        self.output = self.root / 'output'
        self.commands = []
        self.routes = {}
        self.unexportable = set()
        self.tool = self.vivado
        runner = patch.object(workflow.Action, 'run', autospec=True,
                              side_effect=lambda *args, **options: self.tool(*args, **options))
        runner.start()
        self.addCleanup(runner.stop)

    def vivado(self, action, command, **options):
        command = list(map(str, command))
        self.commands.append(command)
        if command[0] != os.environ.get('VIVADO', 'vivado'):
            return None
        directory = Path(options['cwd'])
        script = Path(command[command.index('-source') + 1])
        if script == self.output / 'vivado.tcl':
            (directory / 'post_synth.dcp').write_bytes(b'tool artifact synth')
            return 0, ''
        if script.name == 'bitstream.tcl':
            if Path(command[-2]).parent.name in self.unexportable:
                Path(command[-1]).write_bytes(b'partial')
                return 1, ''
            Path(command[-1]).write_bytes(b'bitstream of ' + Path(command[-2]).read_bytes())
            return 0, ''
        # An attempt runs in attempts/<strategy>/; 'asserted' writes the
        # timing assertion's miss file.
        strategy = directory.name
        returncode, setup, *notes = self.routes.get(strategy, (0, 1.0))
        (directory / 'timing.json').write_text(json.dumps({'strategy': strategy, 'setup': setup, 'hold': 1.0}))
        (directory / 'post_route.dcp').write_bytes(b'route ' + strategy.encode())
        if 'asserted' in notes:
            (directory / 'timing_miss.txt').write_text('timing did not close')
        return returncode, ''

    def attempts(self):
        """The strategy of each place-and-route command run so far."""
        return [Path(command[-2]).name for command in self.commands
                if '-source' in command and command[command.index('-source') + 1].endswith('implement.tcl')]

    def output_synthesis(self):
        return self.output / 'generated/synth/board/synthesis.json'

    def make(self, verb, *settings, manifest=None, output=True):
        argv = [verb, str(manifest or self.system), *settings] + ([f'OUTPUT={self.output}'] if output else [])
        with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
            verb, manifest, values = workflow.parse(argv, {})
            workflow.dispatch(verb, manifest, values)

    def test_each_stage_requires_its_own_artifact_and_records_its_run(self):
        for verb in ('synth', 'route', 'bitstream'):
            with self.subTest(verb=verb):
                self.make(verb, 'THREADS=2')
                record = json.loads((self.output / 'run.json').read_text())
                self.assertEqual((record['verb'], record['status']), (verb, 'passed'))
                self.assertIn('set_param general.maxThreads 2', (self.output / 'vivado.tcl').read_text())
        # A tool that exits successfully without its artifact fails the stage.
        self.tool = lambda action, command, **options: (0, '') if 'log' in options else None
        self.output_synthesis().unlink()
        with self.assertRaisesRegex(RuntimeError, 'did not produce'):
            self.make('route')
        self.assertEqual(json.loads((self.output / 'run.json').read_text())['status'], 'failed')
        self.assertFalse((self.output / 'bitstream.json').exists())

    def scripts(self):
        """The Tcl script of each Vivado command run so far."""
        return [Path(command[command.index('-source') + 1]).name for command in self.commands
                if '-source' in command]

    def test_bitstream_reuses_an_unchanged_route_and_a_clock_change_routes_again(self):
        self.make('route', 'EFFORT=high')
        self.assertEqual(self.attempts(), ['default'])
        self.commands.clear()
        self.make('bitstream', 'EFFORT=high')
        # The routed attempt is reused and only the bitstream step runs.
        self.assertEqual(self.scripts(), ['bitstream.tcl'])
        descriptor = workflow.matching_descriptor(self.system, self.output)
        self.assertEqual(Path(descriptor['bitstream']['path']).read_bytes(), b'bitstream of route default')
        text = system_text('soc.toml')
        self.assertIn('cpu = 25', text)
        self.system.write_text(text.replace('cpu = 25', 'cpu = 20'))
        self.commands.clear()
        self.make('bitstream', 'EFFORT=high')
        self.assertEqual(self.scripts(), ['vivado.tcl', 'implement.tcl', 'bitstream.tcl'])

    def test_a_failed_bitstream_export_tries_the_next_strategy(self):
        self.unexportable = {'default'}
        self.make('bitstream', 'EFFORT=high')
        descriptor = workflow.matching_descriptor(self.system, self.output)
        image = Path(descriptor['bitstream']['path'])
        implemented = image.parent
        self.assertEqual(image.read_bytes(), b'bitstream of route explore')
        self.assertEqual(descriptor['bitstream']['sha256'], hashlib.sha256(image.read_bytes()).hexdigest())
        self.assertEqual(json.loads((implemented / 'timing.json').read_text())['strategy'], 'explore')
        self.assertEqual((implemented / 'post_route.dcp').read_bytes(), b'route explore')
        record = json.loads((implemented / 'effort.json').read_text())
        self.assertEqual([(attempt['strategy'], attempt['status']) for attempt in record['attempts']],
                         [('default', 'export failed'), ('explore', 'passed')])
        # A rerun reuses default's recorded export failure without re-exporting it
        # and keeps explore after re-running explore's export.
        self.commands.clear()
        self.make('bitstream', 'EFFORT=high')
        self.assertEqual(self.scripts(), ['bitstream.tcl'])
        self.assertEqual(image.read_bytes(), b'bitstream of route explore')
        # When every export fails, no image or descriptor is left.
        self.unexportable = {'default', 'explore'}
        with self.assertRaisesRegex(RuntimeError, 'could not write the bitstream of any routed design that meets '
                                    r'timing; see \S*default/bitstream\.log, \S*explore/bitstream\.log'):
            self.make('bitstream', 'EFFORT=high')
        self.assertFalse(image.exists())
        self.assertFalse((self.output / 'bitstream.json').exists())

    def test_a_constraint_change_routes_again_with_the_same_checkpoint_bytes(self):
        fragment = self.root / 'probe.xdc'
        fragment.write_text('# probe constraint\n')
        bind_board = system_platform.bind_board

        def with_fragment(layout, board):
            *values, constraints, driven = bind_board(layout, board)
            return (*values, [*constraints, fragment], driven)
        with patch.object(system_platform, 'bind_board', side_effect=with_fragment):
            self.make('route')
            fragment.write_text('# edited probe constraint\n')
            self.commands.clear()
            self.make('route')
        # Synthesis runs again and the stand-in writes the same checkpoint
        # bytes and implementation script; the synthesis key routes again.
        self.assertEqual(self.scripts(), ['vivado.tcl', 'implement.tcl'])

    def test_only_a_confirmed_timing_miss_is_reported_and_reused_as_one(self):
        # An error after timing.json with negative slack is a Vivado failure.
        self.routes = {'default': (1, -0.1)}
        with self.assertRaisesRegex(RuntimeError, 'Implementation failed in every attempt'):
            self.make('route')
        # A run killed after writing its checkpoint and negative slack runs
        # again; the timing assertion's miss is the reported failure.
        self.routes = {'default': (-9, -0.1), 'explore': (1, -0.2, 'asserted')}
        with self.assertRaisesRegex(RuntimeError, 'timing does not close at the declared clocks with EFFORT=high; '
                                    r'see \S*attempts/explore/run\.log\. Vivado failed in \S*attempts/default/run\.log'):
            self.make('route', 'EFFORT=high')
        self.commands.clear()
        with self.assertRaisesRegex(RuntimeError, 'timing does not close'):
            self.make('route', 'EFFORT=high')
        self.assertEqual(self.attempts(), ['default'])

    def test_check_preserves_a_current_bitstream(self):
        self.make('bitstream')
        descriptor = workflow.matching_descriptor(self.system, self.output)
        self.make('check')
        self.assertEqual(workflow.matching_descriptor(self.system, self.output), descriptor)
        self.make('program')
        self.assertEqual(self.commands[-1][-3], descriptor['bitstream']['path'])

    def test_reused_synthesis_preserves_bitstream_but_changed_synthesis_invalidates_it(self):
        self.make('bitstream')
        descriptor = workflow.matching_descriptor(self.system, self.output)
        self.commands.clear()
        self.make('synth')
        self.assertEqual(self.commands, [])
        self.assertEqual(workflow.matching_descriptor(self.system, self.output), descriptor)
        self.make('synth', 'GOAL=area')
        self.assertEqual(self.scripts(), ['vivado.tcl'])
        self.assertFalse((self.output / 'bitstream.json').exists())

    def test_program_matches_the_descriptor_and_rejects_stale_or_foreign_builds(self):
        with self.assertRaisesRegex(ValueError, 'No bitstream'):
            self.make('program')
        self.make('bitstream')
        descriptor = json.loads((self.output / 'bitstream.json').read_text())
        self.assertEqual(descriptor['manifest'], str(self.system))
        assembly = fixture_input('scalar', 'assembly')
        sources = [(assembly.parent / path).resolve()
                   for path in tomllib.loads(assembly.read_text())['entrypoints']['soc']['files']]
        for path in (self.system, self.soc, fixture_path('scalar'), *sources,
                     ROOT / 'boot/loader.c', ROOT / 'boot/runtime.toml'):
            self.assertIn(str(path), descriptor['inputs'])
        self.assertEqual(list(descriptor['upload_targets']), ['mcu'])
        # Framework Python reaches the bitstream only through the generated files it writes.
        self.assertFalse([path for path in descriptor['inputs'] if path.endswith('.py')])
        for record in ('generated/synth/manifest.json', 'generated/synth/board/manifest.json'):
            self.assertNotIn('.py"', (self.output / record).read_text())
        generated = [path for path in descriptor['inputs'] if path.startswith(str(self.output))]
        self.assertTrue(generated)
        # A changed generated input makes the build stale for program and upload; a
        # different recorded hash stands in for the edit.
        original = (self.output / 'bitstream.json').read_text()
        tampered = json.loads(original)
        tampered['inputs'][generated[0]] = '0' * 64
        (self.output / 'bitstream.json').write_text(json.dumps(tampered))
        app = self.root / 'app.elf'
        app.write_bytes(b'checked by the uploader')
        for verb, settings in (('program', ()), ('upload', (f'APP={app}', 'PORT=/dev/null'))):
            with self.subTest(verb=verb), self.assertRaisesRegex(ValueError, f'stale.*{re.escape(generated[0])}'):
                self.make(verb, *settings)
        (self.output / 'bitstream.json').write_text(original)
        self.assertEqual(descriptor['clocks'], {'cpu': 25, 'peripheral': 100})
        self.make('program', 'HW_TARGET=TEST_CABLE')
        self.assertEqual(self.commands[-1][-3:], [descriptor['bitstream']['path'], 'TEST_CABLE', 'localhost:3121'])
        # An edited SoC manifest invalidates the bitstream until it is rebuilt.
        self.soc.write_text(self.soc.read_text() + '# edited\n')
        with self.assertRaisesRegex(ValueError, f'stale.*{self.soc.name}'):
            self.make('program')
        self.make('program', f'BITSTREAM={descriptor["bitstream"]["path"]}')
        self.assertEqual(self.commands[-1][-3], descriptor['bitstream']['path'])
        # A different manifest with the same name has its own default output and
        # cannot use this one's descriptor.
        other = self.root / 'other' / 'fixture-system.toml'
        other.parent.mkdir()
        other.write_text(system_text(str(self.soc)))
        self.assertNotEqual(workflow.system_output('system', other), workflow.system_output('system', self.system))
        with self.assertRaisesRegex(ValueError, 'was built from'):
            self.make('program', manifest=other)

    def test_upload_selects_independent_targets_from_the_descriptor(self):
        self.make('bitstream')
        app = self.root / 'app.elf'
        app.write_bytes(b'checked by the uploader')
        self.make('upload', f'APP={app}', 'PORT=/dev/null', 'MONITOR=1')
        command = self.commands[-1]
        self.assertIn(str(ROOT / 'scripts/uart_upload.py'), command)
        self.assertEqual(command[command.index('--target') + 1],
                         str(self.output / 'generated/synth/mcu/software-target.json'))
        self.assertIn('--monitor', command)
        for settings, message in (((f'APP={app}', 'INSTANCE=second'), 'INSTANCE must be one of mcu'),
                                  (('RESTART=1',), 'UART bridge targets'),
                                  ((f'APP={app}', 'RESTART=1'), 'remove APP'),
                                  ((), 'needs APP')):
            with self.subTest(settings=settings), self.assertRaisesRegex(ValueError, message):
                self.make('upload', 'PORT=/dev/null', *settings)

    def test_bridge_members_upload_and_restart_through_their_bridge(self):
        example = fixture_path('bridged_pair')
        bridge = next(iter(manifests.read(example)['uart_bridges'].values()))
        component = (example.parent / bridge['component']).resolve()
        self.system.write_text(system_text('soc.toml', bridge_component=component))
        self.make('bitstream')
        descriptor = json.loads((self.output / 'bitstream.json').read_text())
        self.assertEqual(descriptor['bridges']['serial']['targets'], ['mcu', 'second'])
        # The system record's nested bridge inputs reach the descriptor.
        self.assertIn(str(component), descriptor['inputs'])
        self.make('upload', 'PORT=/dev/null', 'RESTART=1')
        self.assertIn('--restart', self.commands[-1])
        self.assertEqual(self.commands[-1][self.commands[-1].index('--target') + 1],
                         descriptor['bridges']['serial']['path'])
        app = self.root / 'app.elf'
        app.write_bytes(b'checked by the uploader')
        self.make('upload', f'APP={app}', 'PORT=/dev/null', 'INSTANCE=second')
        self.assertEqual(self.commands[-1][self.commands[-1].index('--instances') + 1], 'second')

    def test_soc_upload_exports_the_soc_software_target(self):
        app = self.root / 'app.elf'
        app.write_bytes(b'checked by the uploader')
        self.make('upload', f'APP={app}', 'PORT=/dev/null', manifest=self.soc)
        command = self.commands[-1]
        target = Path(command[command.index('--software-target') + 1])
        self.assertTrue(target.is_file())
        self.assertEqual(json.loads(target.read_text())['schema'], 'prism_software_target_v1')
        parked = self.root / 'parked.toml'
        parked.write_text('extends = "soc.toml"\nboot_service = false\n')
        with self.assertRaisesRegex(ValueError, 'boot_service = false'):
            self.make('upload', f'APP={app}', 'PORT=/dev/null', manifest=parked)
        with self.assertRaisesRegex(ValueError, 'select system targets'):
            self.make('upload', f'APP={app}', 'PORT=/dev/null', 'INSTANCE=mcu', manifest=self.soc)


if __name__ == '__main__':
    unittest.main()
