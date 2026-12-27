"""Check the Placebo toolchain backend, its attempt runner and the program verb's programmers.

tests/placebo_stub.py stands in for Placebo's command line: it validates
arguments and design files as Placebo does and writes the routed timing that a
test chooses. scripts/placebo/attempt.py runs against it in a subprocess. The
XDC checks read the fixture platform's constraint fragments. Workflow checks
patch Action.run, so no programmer, Vivado or Placebo installation runs and
no FPGA is programmed; they reach no SoC or system layout, so they need no
Verilator or RISC-V GCC.
Run: PYTHONPATH=.:verification python3 -m unittest tests.test_placebo_backend"""
from contextlib import redirect_stderr, redirect_stdout
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from scripts import workflow
from scripts.build import implementation
from scripts.build.platforms import load_platform, platform_part
from scripts.build.system_platform import constrained_ports
from scripts.build.toolchains import placebo as backend
from tests.soc_inputs import fixture_board, fixture_cable_options, fixture_path, fixture_platform

ROOT = Path(__file__).resolve().parents[1]
STUB = ROOT / 'tests/placebo_stub.py'
PART = platform_part(fixture_board())


def quiet(function, *args, **kwargs):
    with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
        return function(*args, **kwargs)


def fragments():
    """Lines of every constraint fragment of the fixture platform: clock pads and each resource."""
    platform = load_platform(fixture_platform())[0]
    owners = [platform['system_clock'], *platform['resources'].values()]
    return [line for owner in owners for path in owner['constraints'] for line in Path(path).read_text().splitlines()]


class PlaceboFixture(unittest.TestCase):
    """A temporary device graph, database and stub control file, with PLACEBO naming the stub."""

    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix='prism-placebo-')
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.graph = self.root / 'device.pdb'
        self.graph.write_bytes(b'graph')
        self.graph.with_suffix('.nodes').write_bytes(b'nodes')
        self.database = self.root / 'database'
        self.database.mkdir()
        self.control = self.root / 'control.json'
        self.calls = self.root / 'calls.log'
        self.slacks({})
        environment = patch.dict(os.environ, {'PLACEBO': str(STUB), 'PLACEBO_GRAPH': str(self.graph),
                                              'PLACEBO_DB_ROOT': str(self.database), 'PLACEBO_STUB_PART': PART,
                                              'PLACEBO_STUB_REPORT': str(self.control),
                                              'PLACEBO_STUB_LOG': str(self.calls)})
        environment.start()
        self.addCleanup(environment.stop)
        for name in ('PLACEBO_FRONTEND', 'PLACEBO_YOSYS'):
            os.environ.pop(name, None)

    def slacks(self, control):
        self.control.write_text(json.dumps(control))

    def stub(self, *argv):
        return subprocess.run([sys.executable, STUB, *map(str, argv)], capture_output=True, text=True)

    def rtl_design(self, directory=None, **fields):
        """An RTL design file with one source and the fixture platform's constraints."""
        directory = directory or self.root
        source = directory / 'top.sv'
        source.write_text('module top(input wire clk); endmodule\n')
        constraints = directory / 'board.xdc'
        constraints.write_text('\n'.join(fragments()) + '\n')
        design = directory / 'design.toml'
        values = {'sources': [source], 'top': 'top', 'include_dirs': [], 'defines': ['SYNTHESIS'], 'part': PART,
                  'constraints': constraints}
        values.update(fields)
        design.write_text(backend.design_toml(**values))
        return design

    def called(self):
        return [json.loads(line) for line in self.calls.read_text().splitlines()] if self.calls.is_file() else []


class StrategyTableTests(unittest.TestCase):
    """The Placebo table offers fmax only and runs one option-free strategy on a netlist."""

    def test_efforts_goals_and_netlist_strategies(self):
        data = implementation.table(backend.STRATEGIES)
        self.assertTrue(implementation.options_table(data))
        self.assertEqual(data['effort']['medium'], ['default'])
        self.assertEqual(data['effort']['max'][:2], data['effort']['high'])
        self.assertEqual(data['netlist'], ['default'])
        self.assertEqual(implementation.synth_options('fmax', backend.STRATEGIES), [])
        with self.assertRaisesRegex(ValueError, 'GOAL=area is unavailable with this toolchain'):
            implementation.synth_options('area', backend.STRATEGIES)
        name, text = implementation.strategy_file('depth5', backend.STRATEGIES)
        self.assertEqual((name, json.loads(text)), ('strategy.json', {'strategy': 'depth5',
                                                                      'options': ['--lut-depth-target', '5']}))

    def test_invalid_option_tables_are_rejected(self):
        original = backend.STRATEGIES.read_text()
        edits = (('netlist = ["default"]', 'netlist = ["depth5"]', 'pass no options'),
                 ('high = ["default", "depth5"]', 'high = ["default", "missing"]', 'unknown strategies missing'),
                 ('fmax = []', 'speed = []', r'\[goal\] must map'),
                 ('default = []', 'default = ["two words"]', 'strategy.default'))
        with tempfile.TemporaryDirectory() as directory:
            table = Path(directory) / 'strategies.toml'
            for anchor, replacement, message in edits:
                self.assertIn(anchor, original)
                with self.subTest(message=message):
                    table.write_text(original.replace(anchor, replacement))
                    with self.assertRaisesRegex(ValueError, message):
                        implementation.table(table)


class StubContractTests(PlaceboFixture):
    """The stub rejects what Placebo's command line rejects, and accepts the backend's design files."""

    def test_design_files_follow_the_schema(self):
        source = self.root / 'top.sv'
        cases = ((dict(schema_version=2), 'unknown design schema version 2'),
                 (dict(part='other-part'), 'unsupported device'),
                 (dict(netlist='top.edf'), 'exactly one of netlist or sources'),
                 (dict(top=None), 'RTL design requires top'),
                 (dict(sources=None, top=None, netlist=source, defines=['X']), 'require RTL sources'),
                 (dict(extra='value'), 'unknown field extra'))
        for fields, message in cases:
            with self.subTest(message=message):
                design = self.rtl_design()
                text = design.read_text()
                for key, value in fields.items():
                    text = '\n'.join(line for line in text.splitlines() if not line.startswith(key + ' '))
                    if value is not None:
                        text += f'\n{key} = {json.dumps(value if not isinstance(value, Path) else str(value))}'
                design.write_text(text + '\n')
                result = self.stub('synth', '--design', design, '--output', self.root / 'out.v')
                self.assertEqual(result.returncode, 1)
                self.assertIn(message, result.stderr)

    def test_paths_beside_the_design_file_are_relative(self):
        build = self.root / 'build'
        build.mkdir()
        (build / 'post_synth.edf').write_text('(edif top)\n')
        (build / 'post_synth.xdc').write_text('\n'.join(fragments()) + '\n')
        text = backend.design_toml(build, netlist=build / 'post_synth.edf', constraints=build / 'post_synth.xdc',
                                   part=PART)
        self.assertIn('netlist = "post_synth.edf"', text)
        self.assertIn('constraints = "post_synth.xdc"', text)
        self.assertIn(json.dumps(str(self.root / 'board.xdc')),
                      backend.design_toml(build, constraints=self.root / 'board.xdc'))
        (build / 'design.toml').write_text(text)
        # A copied build directory still names its own netlist and constraints.
        moved = Path(shutil.copytree(build, self.root / 'moved'))
        shutil.rmtree(build)
        result = self.stub('bitstream', '--design', moved / 'design.toml', '--graph', self.graph,
                           '--db-root', self.database, '--output', self.root / 'out.bit')
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_bitstream_options_follow_the_command_line_contract(self):
        design = self.rtl_design()
        netlist = self.root / 'post_synth.edf'
        netlist.write_text('(edif top)\n')
        edif = self.root / 'netlist.toml'
        edif.write_text(backend.design_toml(netlist=netlist, constraints=self.root / 'board.xdc', part=PART))
        base = ['bitstream', '--graph', self.graph, '--db-root', self.database, '--output', self.root / 'out.bit']
        cases = (([*base, '--design', edif, '--lut-depth-target', '5'], '--lut-depth-target requires an RTL design'),
                 ([*base, '--design', edif, '--frontend', 'yosys'], '--frontend requires an RTL design'),
                 ([*base, '--design', design, '--workers', '65'], 'workers must be in 1..=64'),
                 ([*base, '--design', design, '--retime-dsp', 'yes'], 'invalid --retime-dsp value'),
                 ([*base, '--design', design, '--design', design], 'duplicate --design'),
                 ([*base, '--design', design, '--threads', '2'], 'invalid argument --threads'))
        for argv, message in cases:
            with self.subTest(message=message):
                result = self.stub(*argv)
                self.assertEqual(result.returncode, 1)
                self.assertIn(message, result.stderr)
        self.graph.with_suffix('.nodes').unlink()
        self.assertIn('reading', self.stub(*base, '--design', design).stderr)
        self.graph.with_suffix('.nodes').write_bytes(b'nodes')
        separate = self.root / 'separate'
        separate.mkdir()
        no_constraints = self.rtl_design(separate, constraints=None)
        self.assertIn('bitstream requires constraints', self.stub(*base, '--design', no_constraints).stderr)
        for accepted in (design, edif):
            with self.subTest(design=accepted.name):
                self.assertEqual(self.stub(*base, '--design', accepted).returncode, 0)


class AttemptTests(PlaceboFixture):
    """attempt.py converts routed_timing to timing.json and is the only timing gate."""

    def attempt(self, *options, strategy=('default', [])):
        target = self.root / 'attempt'
        target.mkdir(exist_ok=True)
        strategy_file = self.root / 'strategy.json'
        strategy_file.write_text(json.dumps({'strategy': strategy[0], 'options': strategy[1]}))
        result = subprocess.run([sys.executable, '-I', backend.ATTEMPT, '--placebo', STUB, '--design',
                                 self.rtl_design(), '--graph', self.graph, '--db-root', self.database,
                                 '--workers', '2', '--output-dir', target, '--strategy', strategy_file,
                                 '--', *options], capture_output=True, text=True)
        return result, target

    def test_met_timing_converts_picoseconds_and_keeps_the_report(self):
        self.slacks({'default': {'setup_ps': 1234, 'hold_ps': 56, 'internal_setup_ps': 2000, 'internal_hold_ps': None}})
        result, target = self.attempt('--frontend', 'slang', strategy=('depth5', ['--lut-depth-target', '5']))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads((target / 'timing.json').read_text()),
                         {'strategy': 'depth5', 'setup': 1.234, 'hold': 0.056, 'internal_setup': 2.0,
                          'internal_hold': None})
        self.assertTrue((target / 'routed.bit').is_file())
        self.assertFalse((target / 'timing_miss.txt').exists())
        self.assertIn('routed_timing', json.loads((target / 'report.json').read_text()))
        summary = (target / 'summary.txt').read_text()
        self.assertIn('setup 1.234 ns: launch_q -> capture_d', summary)
        self.assertIn('Register-to-register hold slack: no path', summary)
        # Trailing options come before the strategy's.
        argv = self.called()[-1]
        self.assertEqual(argv[-4:], ['--frontend', 'slang', '--lut-depth-target', '5'])
        self.assertEqual(argv[argv.index('--evidence-dir') + 1], str(target / 'evidence'))

    def test_negative_slack_is_a_confirmed_miss_with_worst_paths(self):
        self.slacks({'default': {'setup_ps': -250, 'hold_ps': 20}})
        result, target = self.attempt()
        self.assertEqual(result.returncode, 1)
        miss = (target / 'timing_miss.txt').read_text()
        self.assertIn('setup -0.250 ns; hold 0.020 ns', miss)
        self.assertIn('hold 0.020 ns: net capture_d at capture_reg/D', miss)
        self.assertEqual(json.loads((target / 'timing.json').read_text())['setup'], -0.25)
        # The bitstream Placebo wrote stays beside the miss; implementation.py does not export it.
        self.assertTrue((target / 'routed.bit').is_file())
        attempt = implementation.attempt_result(target, 'default', result.returncode, 'all', routed='routed.bit')
        self.assertEqual(attempt['status'], 'misses timing')

    def test_missing_routed_timing_or_a_placebo_error_is_a_tool_failure(self):
        self.slacks({'null_timing': True})
        result, target = self.attempt()
        self.assertEqual(result.returncode, 2)
        self.assertIn('no routed timing', result.stderr)
        self.assertFalse((target / 'timing.json').exists())
        self.assertEqual(implementation.attempt_result(target, 'default', 2, 'all', routed='routed.bit')['status'],
                         'tool failed')
        self.slacks({})
        result, target = self.attempt('--frontend', 'verilog')
        self.assertEqual(result.returncode, 2)
        self.assertIn('invalid --frontend value', result.stderr)
        self.assertFalse((target / 'timing.json').exists())
        self.assertFalse((target / 'routed.bit').exists())

    def test_effort_tries_option_strategies_and_reuses_them(self):
        directory = self.root / 'implementation'
        design = self.rtl_design()
        self.slacks({'default': {'setup_ps': -100}, '--lut-depth-target': {'setup_ps': 300}})

        def command(target, strategy_file):
            return [sys.executable, '-I', backend.ATTEMPT, '--placebo', STUB, '--design', design, '--graph',
                    self.graph, '--db-root', self.database, '--workers', '1', '--output-dir', target,
                    '--strategy', strategy_file]

        def run(argv, cwd, log):
            result = subprocess.run(argv, cwd=cwd, capture_output=True, text=True)
            log.write_text(result.stdout + result.stderr)
            return result.returncode, result.stdout + result.stderr
        settings = dict(run=run, inputs=[design], settings={'tool': 'stub'}, strategies=backend.STRATEGIES,
                        routed='routed.bit')
        kept = quiet(implementation.implement, directory, 'high', 'all', command, **settings)
        self.assertEqual(kept['strategy'], 'depth5')
        record = json.loads((directory / 'effort.json').read_text())
        self.assertEqual([(attempt['strategy'], attempt['status']) for attempt in record['attempts']],
                         [('default', 'misses timing'), ('depth5', 'passed')])
        # The miss keeps its report but loses its image; the kept image is published.
        self.assertFalse((directory / 'attempts/default/routed.bit').exists())
        self.assertTrue((directory / 'routed.bit').is_file())
        calls = len(self.called())
        quiet(implementation.implement, directory, 'max', 'all', command, **settings)
        self.assertEqual(len(self.called()), calls)
        # A netlist runs only the table's netlist strategies.
        quiet(implementation.implement, directory, 'max', 'all', command,
              names=implementation.table(backend.STRATEGIES)['netlist'], **settings)
        self.assertEqual([attempt['strategy'] for attempt in
                          json.loads((directory / 'effort.json').read_text())['attempts']], ['default'])


class ConstraintTests(unittest.TestCase):
    """The literal XDC subset and pad assignments that the backend checks before any tool runs."""

    def test_platform_fragments_and_generated_board_constraints_are_in_the_subset(self):
        generated = ['set_property CFGBVS VCCO [current_design]',
                     'set_property CONFIG_VOLTAGE 3.3 [current_design]',
                     'set_false_path -from [get_ports {pad[1]}]',
                     'set_false_path -to [get_ports {out[*]}]',
                     'create_generated_clock -name board_spi_0 -source [get_pins {clock_buffer_peripheral/O}] '
                     '-divide_by 4 [get_ports {pad[0]}]',
                     'set_input_delay -clock board_spi_0 -clock_fall -max 5 [get_ports {pad[3] pad[4]}]',
                     'set_input_delay -clock board_spi_0 -clock_fall -min 0 [get_ports {pad[3] pad[4]}]',
                     'set_multicycle_path 2 -setup -end -from [get_ports {pad[3] pad[4]}]',
                     'set_max_delay -datapath_only -from [get_cells -hier -filter {NAME =~ *sync*}] 5.000',
                     'set launch [get_cells -hier -filter {NAME == a_reg}]',
                     'current_instance -quiet',
                     'set_clock_uncertainty 0.200 [get_clocks *]']
        self.assertEqual(backend.lint_xdc([*fragments(), *generated]), [])

    def test_commands_outside_the_subset_are_reported_by_line(self):
        cases = (('source more.xdc', 'source is outside the subset'),
                 ('proc constrain {} {}', 'proc is outside the subset'),
                 ('set_output_delay -clock c 1 [get_ports o]', 'set_output_delay is outside'),
                 ('set_clock_groups -asynchronous -group a -group b', 'set_clock_groups is outside'),
                 ('set_false_path -through [get_pins x/O]', '-through is unsupported'),
                 ('set_property IOSTANDARD SSTL15 [get_ports p]', 'property IOSTANDARD SSTL15'),
                 ('set_property -dict {PACKAGE_PIN A1 SLEW FAST} [get_ports p]', 'property SLEW FAST'),
                 ('set_property CONFIG_VOLTAGE 1.8 [current_design]', 'property CONFIG_VOLTAGE 1.8'),
                 ('set_max_delay -from [get_ports p] 2', 'needs -datapath_only and -from'),
                 ('set_clock_uncertainty 0.1 [get_clocks one]', 'apply to \\[get_clocks \\*\\]'),
                 ('set_multicycle_path 2 -setup -start -from [get_ports p]', '-start is unsupported'),
                 ('current_instance cpu', 'only current_instance -quiet'))
        for line, message in cases:
            with self.subTest(line=line):
                errors = backend.lint_xdc(['# comment', '', line])
                self.assertEqual(len(errors), 1, errors)
                self.assertRegex(errors[0], f'^line 3: .*{message}')
        clocks = ['create_clock -period 10 [get_ports a]', 'create_clock -period 8 [get_ports b]']
        self.assertEqual(len(backend.lint_xdc(clocks)), 1)

    def test_constrained_ports_expands_vectors_and_both_property_forms(self):
        lines = ['set_property -dict {PACKAGE_PIN A1 IOSTANDARD LVCMOS33} [get_ports {bus[0]}]',
                 'set_property PACKAGE_PIN A2 [get_ports {bus[1]}]',
                 'set_property IOSTANDARD LVCMOS33 [get_ports {bus[*]}]',
                 'set_property -dict {PACKAGE_PIN B1 IOSTANDARD LVCMOS12} [get_ports single]',
                 'set_property -dict {PACKAGE_PIN C1 IOSTANDARD LVCMOS12} [get_ports other]']
        pads = constrained_ports(lines, {'bus': 3, 'single': 1})
        self.assertEqual(pads['bus[1]'], {'PACKAGE_PIN': 'A2', 'IOSTANDARD': 'LVCMOS33'})
        self.assertEqual(pads['bus[2]'], {'IOSTANDARD': 'LVCMOS33'})
        self.assertEqual(pads['single'], {'PACKAGE_PIN': 'B1', 'IOSTANDARD': 'LVCMOS12'})
        self.assertNotIn('other', pads)


class CheckTests(unittest.TestCase):
    """Backend checks that reject a board design before synthesis."""

    def design(self, **changes):
        platform = load_platform(fixture_platform())[0]
        digital = {name: resource for name, resource in platform['resources'].items() if not resource.get('adapter')}
        values = dict(platform=platform, clock=platform['system_clock'], selected_resources=digital,
                      xdc_lines=fragments(), xdc=Path('board.xdc'), bindings={'cpu': None},
                      memory_controller=False, board=SimpleNamespace(memory=None))
        values.update(changes)
        return SimpleNamespace(**values)

    def tool(self):
        return backend.Placebo(output=Path('unused'), threads=1, run=None, environ={})

    def test_fixture_platform_passes_and_unassigned_pads_fail(self):
        self.tool().check(self.design())
        resource = next(iter(self.design().selected_resources.values()))
        port = resource['port']
        lines = [line for line in fragments() if f'{port}[' not in line and f' {port}]' not in line]
        with self.assertRaisesRegex(ValueError, f'without PACKAGE_PIN and IOSTANDARD.*{port}'):
            self.tool().check(self.design(xdc_lines=lines))

    def test_adapter_resources_and_unsupported_configuration_are_rejected(self):
        platform = load_platform(fixture_platform())[0]
        adapters = {name: resource for name, resource in platform['resources'].items() if resource.get('adapter')}
        self.assertTrue(adapters, 'the fixture platform declares an adapter resource')
        with self.assertRaisesRegex(ValueError, 'platform adapter.*board.adc.*TOOLCHAIN=vivado'):
            self.tool().check(self.design(selected_resources={**self.design().selected_resources, **adapters}))
        changed = {**platform, 'configuration_properties': {'CFGBVS': 'GND'}}
        with self.assertRaisesRegex(ValueError, "CFGBVS = 'GND' is unavailable with TOOLCHAIN=placebo"):
            self.tool().check(self.design(platform=changed))
        with self.assertRaisesRegex(ValueError, 'outside the Placebo XDC subset'):
            self.tool().check(self.design(xdc_lines=[*fragments(), 'set_output_delay 1 [get_ports o]']))
        with self.assertRaisesRegex(ValueError, 'PLACEBO_FRONTEND must be yosys or slang'):
            backend.Placebo(output=Path('unused'), threads=1, run=None,
                            environ={'PLACEBO_FRONTEND': 'verific'}).check(self.design())

    def test_external_ram_controllers_are_rejected(self):
        memory = SimpleNamespace(memory=SimpleNamespace(soc='cpu', controller='controller/component.toml'))
        for netlist, name in ((False, 'placebo'), (True, 'vivado-placebo')):
            tool = backend.Placebo(output=Path('unused'), threads=1, run=None, environ={}, netlist=netlist)
            with self.subTest(toolchain=name), self.assertRaisesRegex(
                    ValueError, f'TOOLCHAIN={name} cannot build the external RAM controller.*'
                                'controller/component.toml.*TOOLCHAIN=vivado'):
                tool.check(self.design(memory_controller=True, board=memory))

    def test_device_paths_are_required_for_place_and_route(self):
        with tempfile.TemporaryDirectory() as directory:
            graph = Path(directory) / 'device.pdb'
            graph.write_bytes(b'graph')
            for environ, message in (({}, 'PLACEBO_GRAPH'),
                                     ({'PLACEBO_GRAPH': str(graph), 'PLACEBO_DB_ROOT': directory}, '.nodes index'),
                                     ({'PLACEBO_GRAPH': directory}, 'PLACEBO_GRAPH')):
                with self.subTest(environ=environ), self.assertRaisesRegex(ValueError, message):
                    backend.Placebo(output=Path(directory), threads=1, run=None, environ=environ).require_device()
            graph.with_suffix('.nodes').write_bytes(b'nodes')
            with self.assertRaisesRegex(ValueError, 'PLACEBO_DB_ROOT'):
                backend.Placebo(output=Path(directory), threads=1, run=None,
                                environ={'PLACEBO_GRAPH': str(graph)}).require_device()
            tool = backend.Placebo(output=Path(directory), threads=1, run=None,
                                   environ={'PLACEBO_GRAPH': str(graph), 'PLACEBO_DB_ROOT': directory,
                                            'PLACEBO': str(STUB)})
            tool.require_device()
            identity = tool.identity()
            # Device data is identified by path, size and time, never by a content hash.
            self.assertEqual(set(identity['graph']), {'path', 'bytes', 'mtime_ns'})
            self.assertEqual(identity['nodes']['bytes'], 5)
            self.assertEqual(tool.version(), 'placebo 0.0.0-stub')

    def test_timing_advice_names_the_netlist_flow_only_for_several_rtl_clocks(self):
        with tempfile.TemporaryDirectory() as directory:
            (Path(directory) / 'timing_miss.txt').write_text('Worst paths:\n  setup -0.300 ns: a -> b\n')
            for netlist, bindings, expected in ((False, {'cpu': 40, 'peripheral': None}, True),
                                                (False, {'cpu': None, 'peripheral': None}, False),
                                                (True, {'cpu': 40, 'peripheral': None}, False)):
                with self.subTest(netlist=netlist, bindings=bindings):
                    tool = backend.Placebo(output=Path(directory), threads=1, run=None, environ={}, netlist=netlist)
                    tool.design = SimpleNamespace(bindings=bindings)
                    advice = tool.timing_advice({'directory': directory})
                    self.assertIn('setup -0.300 ns: a -> b', advice)
                    self.assertEqual('TOOLCHAIN=vivado-placebo' in advice, expected)
            # A tile on its own board clock names the tile/fabric crossing.
            tool = backend.Placebo(output=Path(directory), threads=1, run=None, environ={})
            layout = SimpleNamespace(instances={'mcu': SimpleNamespace(clock='cpu')},
                                     tile_domains={'mcu': ['cpu', 'tile']})
            tool.design = SimpleNamespace(bindings={'cpu': 40, 'tile': 20}, layout=layout)
            self.assertIn('including tile/fabric and other clock-domain crossings',
                          tool.timing_advice({'directory': directory}))
            layout.tile_domains = {'mcu': ['cpu', 'cpu']}
            tool.design = SimpleNamespace(bindings={'cpu': 40, 'peripheral': 20}, layout=layout)
            self.assertNotIn('tile/fabric', tool.timing_advice({'directory': directory}))


class WorkflowTests(unittest.TestCase):
    """TOOLCHAIN and PROGRAMMER validation, and openFPGALoader programming of a validated bitstream."""

    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix='prism-programmer-')
        self.addCleanup(directory.cleanup)
        self.output = Path(directory.name) / 'output'
        self.system = fixture_path('board')
        self.commands = []
        runner = patch.object(workflow.Action, 'run', autospec=True,
                              side_effect=lambda action, command, **options: self.commands.append(
                                  (list(map(str, command)), options)))
        runner.start()
        self.addCleanup(runner.stop)

    def make(self, *argv):
        verb, manifest, values = workflow.parse(list(map(str, argv)), {})
        quiet(workflow.dispatch, verb, manifest, values)

    def test_toolchain_values_and_unsupported_soc_verbs_are_rejected_before_any_layout(self):
        soc = fixture_path('scalar')
        platform = f'PLATFORM={fixture_board()}'
        with self.assertRaisesRegex(ValueError, 'expected one of vivado, placebo, vivado-placebo'):
            workflow.parse(['synth', str(soc), 'TOOLCHAIN=other'], {})
        with self.assertRaisesRegex(ValueError, 'program does not accept TOOLCHAIN'):
            workflow.parse(['program', str(self.system), 'TOOLCHAIN=placebo'], {})
        with patch.object(workflow, 'soc_layout', side_effect=AssertionError('layout built')):
            for argv, message in ((('route', soc, platform, 'TOOLCHAIN=placebo'), 'a SoC route uses TOOLCHAIN=vivado'),
                                  (('route', soc, platform, 'TOOLCHAIN=vivado-placebo'), 'builds a system manifest'),
                                  (('synth', soc, platform, 'TOOLCHAIN=vivado-placebo'), 'vivado or placebo'),
                                  (('gls', soc, platform, 'TOOLCHAIN=placebo'), 'writes no gate-level netlist'),
                                  (('check', soc, 'TOOLCHAIN=placebo'), 'TOOLCHAIN applies to system manifests')):
                with self.subTest(argv=argv), self.assertRaisesRegex(ValueError, message):
                    self.make(*argv)

    def descriptor(self, schema='prism_bitstream_v2'):
        image = self.output / 'prism_system.bit'
        self.output.mkdir(parents=True, exist_ok=True)
        image.write_bytes(b'image')
        record = {'schema': schema, 'manifest': str(self.system), 'part': PART,
                  'bitstream': {'path': str(image), 'sha256': hashlib.sha256(b'image').hexdigest()},
                  'inputs': {}, 'upload_targets': {}, 'bridges': {}}
        (self.output / 'bitstream.json').write_text(json.dumps(record))
        return image

    def test_openfpgaloader_programs_the_matching_or_explicit_bitstream(self):
        loader = os.environ.get('OPENFPGALOADER', 'openFPGALoader')
        for schema in workflow.DESCRIPTOR_SCHEMAS:
            with self.subTest(schema=schema):
                image = self.descriptor(schema)
                # The platform supplies the cable; without one the tool chooses.
                for cable, option in ((None, []), ('board_cable', ['--cable', 'board_cable'])):
                    defaults = {**workflow.platform_defaults(fixture_board()), 'openfpgaloader_cable': cable}
                    with patch.object(workflow, 'platform_defaults', return_value=defaults):
                        self.make('program', self.system, 'PROGRAMMER=openfpgaloader', f'OUTPUT={self.output}')
                    self.assertEqual(self.commands[-1][0], [loader, *option, str(image)])
        explicit = self.output / 'explicit.bit'
        explicit.write_bytes(b'other')
        with patch.dict(os.environ, {'OPENFPGALOADER': '/opt/loader'}):
            self.make('program', self.system, 'PROGRAMMER=openfpgaloader',
                      f'BITSTREAM={explicit}', f'OUTPUT={self.output}')
        command, options = self.commands[-1]
        self.assertEqual(command, ['/opt/loader', *fixture_cable_options(), str(explicit)])
        self.assertEqual(Path(options['cwd']), self.output / 'program')
        record = json.loads((self.output / 'program/run.json').read_text())
        self.assertEqual(record['programmed_bitstream'], str(explicit))
        # The default programmer stays Vivado with its own target variables.
        self.make('program', self.system, f'OUTPUT={self.output}', 'HW_TARGET=probe')
        self.assertEqual(self.commands[-1][0][0], os.environ.get('VIVADO', 'vivado'))
        self.assertEqual(self.commands[-1][0][-4:], [str(image), 'probe', 'localhost:3121', PART])

    def test_programmer_variables_and_descriptor_schema_are_checked(self):
        self.descriptor('prism_bitstream_v0')
        images = {suffix: self.output / f'design{suffix}' for suffix in ('.bit', '.sof')}
        for image in images.values():
            image.write_bytes(b'image')
        cases = ((('PROGRAMMER=openfpgaloader', 'HW_TARGET=x'), 'HW_TARGET selects a device for another programmer'),
                 (('CABLE=x',), 'PROGRAMMER=vivado does not accept it'),
                 ((f'BITSTREAM={images[".sof"]}',), 'PROGRAMMER=vivado cannot load .*design.sof'),
                 (('PROGRAMMER=openfpgaloader', f'BITSTREAM={images[".sof"]}'), 'openfpgaloader cannot load .*design.sof'),
                 (('PROGRAMMER=quartus', f'BITSTREAM={images[".bit"]}'), 'PROGRAMMER=quartus cannot load .*design.bit'),
                 (('PROGRAMMER=openfpgaloader', 'CABLE=x'), 'PROGRAMMER=openfpgaloader does not accept it'),
                 (('PROGRAMMER=openfpgaloader',), 'not a prism_bitstream_v1 or prism_bitstream_v2 descriptor'))
        for settings, message in cases:
            with self.subTest(settings=settings), self.assertRaisesRegex(ValueError, message):
                self.make('program', self.system, *settings, f'OUTPUT={self.output}')
        self.assertEqual(self.commands, [])


if __name__ == '__main__':
    unittest.main()
