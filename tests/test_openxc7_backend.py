"""Check the OpenXC7 toolchain backend, its attempt runner and its constraint checks.

tests/openxc7_stub.py stands in for Yosys, nextpnr-xilinx, fasm2frames and
xc7frames2bit: it validates their arguments and inputs and writes the
achieved clock frequencies that a test chooses. Each test links it under the
four tool names, and scripts/openxc7/attempt.py runs against those links in a
subprocess. The constraint checks read the fixture platform's fragments.
Workflow checks patch Action.run, so no tool runs and no FPGA is programmed;
they reach no SoC or system layout, so they need no Verilator or RISC-V GCC.
Run: PYTHONPATH=.:verification python3 -m unittest tests.test_openxc7_backend"""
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
from scripts.build.system_platform import ControllerClock
from scripts.build.toolchains import openxc7 as backend
from tests.soc_inputs import fixture_board, fixture_cable_options, fixture_path, fixture_platform

ROOT = Path(__file__).resolve().parents[1]
STUB = ROOT / 'tests/openxc7_stub.py'
PART = platform_part(fixture_board())
TOOLS = {'YOSYS': 'yosys', 'NEXTPNR_XILINX': 'nextpnr-xilinx', 'FASM2FRAMES': 'fasm2frames',
         'XC7FRAMES2BIT': 'xc7frames2bit'}


def quiet(function, *args, **kwargs):
    with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
        return function(*args, **kwargs)


def fragments():
    """Fixture platform constraints: the oscillator clock, then the pads of the clock and each resource."""
    platform = load_platform(fixture_platform())[0]
    clock = platform['system_clock']
    owners = [clock, *platform['resources'].values()]
    return [f'create_clock -name board_clk -period {1e9 / clock["input_hz"]:.3f} [get_ports {clock["input_port"]}]'] + [
            line for owner in owners for path in owner['constraints'] for line in Path(path).read_text().splitlines()]


def design(**changes):
    """A board design of the fixture platform's digital resources, with one generated domain."""
    platform = load_platform(fixture_platform())[0]
    digital = {name: resource for name, resource in platform['resources'].items() if not resource.get('adapter')}
    values = dict(platform=platform, clock=platform['system_clock'], selected_resources=digital, part=PART,
                  xdc_lines=fragments(), xdc=Path('board.xdc'), bindings={'cpu': 20, 'peripheral': None},
                  memory_controller=False, board=SimpleNamespace(memory=None))
    values.update(changes)
    return SimpleNamespace(**values)


class OpenXC7Fixture(unittest.TestCase):
    """The stub under each tool name, a chip database, a prjxray-db part and the stub control file."""

    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix='prism-openxc7-')
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        tools = self.root / 'bin'
        tools.mkdir()
        # Copies, not links: the stub takes the tool from its own name, which a resolved link loses.
        for name in TOOLS.values():
            shutil.copy2(STUB, tools / name)
        self.chipdb = self.root / 'device.bin'
        self.chipdb.write_bytes(b'chipdb')
        self.database = self.root / 'prjxray-db'
        self.family = self.database / backend.family(PART)
        (self.family / PART).mkdir(parents=True)
        (self.family / PART / 'part.yaml').write_text('idcode: 0\n')
        self.control = self.root / 'control.json'
        self.calls = self.root / 'calls.log'
        self.achieved({})
        self.environment = {**{variable: str(tools / name) for variable, name in TOOLS.items()},
                            'OPENXC7_CHIPDB': str(self.chipdb), 'OPENXC7_DB_ROOT': str(self.database),
                            'OPENXC7_STUB_REPORT': str(self.control), 'OPENXC7_STUB_LOG': str(self.calls)}
        environment = patch.dict(os.environ, self.environment)
        environment.start()
        self.addCleanup(environment.stop)

    def achieved(self, control):
        self.control.write_text(json.dumps(control))

    def called(self, tool=None):
        calls = [json.loads(line) for line in self.calls.read_text().splitlines()] if self.calls.is_file() else []
        return [call[1:] for call in calls if tool is None or call[0] == tool]

    def tool(self, **changes):
        return backend.OpenXC7(output=self.root, threads=2, run=None, environ={**self.environment, **changes})


class StrategyTableTests(unittest.TestCase):
    """The OpenXC7 table offers fmax only and varies the placer seed."""

    def test_efforts_goals_and_seed_strategies(self):
        data = implementation.table(backend.STRATEGIES)
        self.assertTrue(implementation.options_table(data))
        self.assertEqual(data['effort']['medium'], ['default'])
        self.assertEqual(data['effort']['max'][:2], data['effort']['high'])
        self.assertEqual(implementation.synth_options('fmax', backend.STRATEGIES), [])
        with self.assertRaisesRegex(ValueError, 'GOAL=area is unavailable with this toolchain'):
            implementation.synth_options('area', backend.STRATEGIES)
        name, text = implementation.strategy_file('seed2', backend.STRATEGIES)
        self.assertEqual((name, json.loads(text)), ('strategy.json', {'strategy': 'seed2', 'options': ['--seed', '2']}))

    def test_setup_criterion_gates_on_setup_alone(self):
        self.assertTrue(implementation.met({'setup': 0.1, 'hold': None}, 'setup'))
        self.assertFalse(implementation.met({'setup': -0.1, 'hold': None}, 'setup'))
        self.assertFalse(implementation.met({'setup': 0.1, 'hold': None}, 'all'))
        self.assertGreater(implementation.score({'setup': -0.1}, 'setup'), implementation.score({'setup': -0.2}, 'setup'))
        self.assertEqual(implementation.score({'setup': -0.1, 'hold': -1}, 'all'), (False, -0.1))


class ConstraintTests(unittest.TestCase):
    """The device family, XDC subset and the derived nextpnr-xilinx constraints."""

    def test_family_comes_from_the_part_number_prefix(self):
        for part, expected in (('xc7a35tcsg324-1', 'artix7'), ('XC7S50CSGA324-1', 'spartan7'),
                               ('xc7k70tfbg676-2', 'kintex7'), ('xc7z020clg400-1', 'zynq7')):
            with self.subTest(part=part):
                self.assertEqual(backend.family(part), expected)
        for part in ('xcvu9p-flga2104-2-i', 'xc6slx9-2tqg144', 'lfe5u-25f'):
            with self.subTest(part=part), self.assertRaisesRegex(ValueError, 'builds 7-series parts'):
                backend.family(part)

    def test_fixture_fragments_and_generated_board_lines_are_accepted(self):
        port = load_platform(fixture_platform())[0]['system_clock']['input_port']
        generated = ['set_property CFGBVS VCCO [current_design]', 'set_property CONFIG_VOLTAGE 3.3 [current_design]',
                     'set_false_path -from [get_ports {pad[1]}]', 'set_false_path -to [get_ports {out[*]}]',
                     'set_clock_uncertainty 0.200 [get_clocks *]']
        self.assertEqual(backend.lint_xdc([*fragments(), *generated], port), [])

    def test_timing_requirements_without_an_equivalent_are_reported_by_line(self):
        cases = (('create_generated_clock -name s -source [get_pins b/O] -divide_by 4 [get_ports p]',
                  'create_generated_clock has no nextpnr-xilinx equivalent'),
                 ('set_input_delay -clock s -clock_fall -max 5 [get_ports p]', 'set_input_delay has no'),
                 ('set_multicycle_path 2 -setup -end -from [get_ports p]', 'set_multicycle_path has no'),
                 ('set_max_delay -datapath_only -from [get_cells a] 5', 'set_max_delay has no'),
                 ('set_false_path -through [get_pins x/O]', '-through is unsupported'),
                 ('set_property -dict {PACKAGE_PIN A1 SLEW FAST} [get_ports p]', 'property SLEW FAST'),
                 ('set_property IOSTANDARD SSTL15 [get_ports p]', 'property IOSTANDARD SSTL15'),
                 ('set_property BITSTREAM.CONFIG.SPI_BUSWIDTH 4 [current_design]', 'property BITSTREAM'),
                 ('set_clock_uncertainty 0.1 [get_clocks one]', r'apply to \[get_clocks \*\]'),
                 ('create_clock -period 10 [get_ports other]', r'primary clock must be on \[get_ports OSC\]'),
                 ('create_clock -period fast [get_ports OSC]', 'numeric -period'))
        for line, message in cases:
            with self.subTest(line=line):
                errors = backend.lint_xdc(['# comment', '', line], 'OSC')
                self.assertEqual(len(errors), 1, errors)
                self.assertRegex(errors[0], f'^line 3: .*{message}')
        clocks = ['create_clock -period 10 [get_ports OSC]', 'create_clock -period 8 [get_ports {OSC}]']
        self.assertEqual(len(backend.lint_xdc(clocks, 'OSC')), 1)

    def test_nextpnr_constraints_keep_pads_and_clock_each_generated_domain(self):
        lines = ['set_property -dict {PACKAGE_PIN A1 IOSTANDARD LVCMOS33} [get_ports {bus[0]}]',
                 'set_property PACKAGE_PIN A2 [get_ports {bus[1]}]',
                 'set_property CFGBVS VCCO [current_design]',
                 'create_clock -name board_clk -period 10.000 [get_ports OSC]',
                 'set_false_path -from [get_ports {bus[0]}]',
                 'set_clock_uncertainty 0.200 [get_clocks *]']
        text = backend.nextpnr_xdc(design(xdc_lines=lines, clock={'vco_hz': 1_000_000_000},
                                          bindings={'cpu': 40, 'fast': 8, 'peripheral': None}))
        self.assertEqual(text.splitlines()[1:], [
            'set_property -dict {PACKAGE_PIN A1 IOSTANDARD LVCMOS33} [get_ports {bus[0]}]',
            'set_property -dict {PACKAGE_PIN A2} [get_ports {bus[1]}]',
            'create_clock -name board_clk -period 10.000 [get_ports OSC]',
            'create_clock -period 40.000000 [get_nets domain_cpu_clk]',
            'create_clock -period 8.000000 [get_nets domain_fast_clk]'])


class CheckTests(OpenXC7Fixture):
    """Backend checks that reject a board design before any tool runs."""

    def test_fixture_platform_passes_and_unassigned_pads_fail(self):
        self.tool().check(design())
        port = next(iter(design().selected_resources.values()))['port']
        lines = [line for line in fragments() if f'{port}[' not in line and f' {port}]' not in line]
        with self.assertRaisesRegex(ValueError, f'without PACKAGE_PIN and IOSTANDARD.*{port}'):
            self.tool().check(design(xdc_lines=lines))
        with self.assertRaisesRegex(ValueError, 'needs a create_clock'):
            self.tool().check(design(xdc_lines=[line for line in fragments() if 'create_clock' not in line]))

    def test_adapters_memory_controllers_and_untimed_constraints_are_rejected(self):
        platform = load_platform(fixture_platform())[0]
        adapters = {name: resource for name, resource in platform['resources'].items() if resource.get('adapter')}
        self.assertTrue(adapters, 'the fixture platform declares an adapter resource')
        with self.assertRaisesRegex(ValueError, 'platform adapter.*board.adc.*TOOLCHAIN=vivado'):
            self.tool().check(design(selected_resources={**design().selected_resources, **adapters}))
        memory = SimpleNamespace(memory=SimpleNamespace(soc='cpu', controller='controller/component.toml'))
        with self.assertRaisesRegex(ValueError, 'TOOLCHAIN=openxc7 cannot build the external RAM controller.*'
                                                'controller/component.toml.*TOOLCHAIN=vivado'):
            self.tool().check(design(memory_controller=True, board=memory))
        with self.assertRaisesRegex(ValueError, 'times only platform-generated clocks'):
            self.tool().check(design(bindings={'cpu': ControllerClock(100_000_000)}))
        changed = {**platform, 'configuration_properties': {'BITSTREAM.GENERAL.COMPRESS': 'TRUE'}}
        with self.assertRaisesRegex(ValueError, 'BITSTREAM.GENERAL.COMPRESS are unavailable with TOOLCHAIN=openxc7'):
            self.tool().check(design(platform=changed))
        spi = ['set_input_delay -clock board_spi_0 -clock_fall -max 5 [get_ports {ja[3]}]']
        with self.assertRaisesRegex(ValueError, 'cannot apply; use TOOLCHAIN=vivado:\nline 1: set_input_delay'):
            self.tool().check(design(xdc_lines=[*spi, *fragments()]))
        with self.assertRaisesRegex(ValueError, 'builds 7-series parts'):
            self.tool().check(design(part='xcvu9p-flga2104-2-i'))

    def test_device_data_is_required_for_place_and_route(self):
        # nextpnr-xilinx finds the installed chip database of the part; OPENXC7_CHIPDB replaces it.
        tool = self.tool(OPENXC7_CHIPDB='')
        tool.design = design()
        tool.require_device()
        for changes, message in (({'OPENXC7_CHIPDB': str(self.root)}, 'OPENXC7_CHIPDB must name'),
                                 ({'OPENXC7_DB_ROOT': str(self.root / 'missing')}, 'OPENXC7_DB_ROOT must name'),
                                 ({'OPENXC7_DB_ROOT': str(self.family)}, f'no {self.family.name}/{PART.lower()}')):
            tool = self.tool(**changes)
            tool.design = design()
            with self.subTest(changes=changes), self.assertRaisesRegex(ValueError, message):
                tool.require_device()
        (self.family / PART / 'part.yaml').rename(self.family / PART / 'part.json')
        (self.family / 'xc7other-1').mkdir()
        (self.family / 'xc7other-1/part.yaml').write_text('idcode: 1\n')
        tool = self.tool()
        tool.design = design()
        with self.assertRaisesRegex(ValueError, 'parts there: xc7other-1'):
            tool.require_device()

    def test_identity_records_tools_and_device_data_by_path_size_and_time(self):
        tool = self.tool()
        tool.design = design()
        identity = tool.identity()
        self.assertEqual(identity['yosys']['version'], 'Yosys 0.0 (openxc7 stub)')
        self.assertEqual(tool.version(), 'nextpnr-xilinx -- Next Generation Place and Route (Version stub)')
        for name in ('chipdb', 'part_file', 'fasm2frames', 'xc7frames2bit'):
            self.assertEqual(set(identity[name]), {'path', 'bytes', 'mtime_ns'}, name)
        self.assertEqual(identity['chipdb']['bytes'], 6)
        self.assertEqual(Path(identity['database']['path']), self.family.resolve())
        missing = self.tool(FASM2FRAMES='absent-fasm2frames')
        missing.design = design()
        self.assertEqual(missing.identity()['fasm2frames'], {'command': 'absent-fasm2frames', 'available': False})


class SynthesisTests(OpenXC7Fixture):
    """The Yosys script reads the cell library, the board sources and writes the netlist and cell counts."""

    def test_script_runs_slang_and_synth_xilinx_and_counts_cells(self):
        system = self.root / 'system.sv'
        system.write_text(f'module {backend.SYSTEM_TOP}(input wire clk); endmodule\n')
        source = self.root / 'top.sv'
        source.write_text('module prism_system_fpga(input wire OSC); endmodule\n')
        include = self.root / 'include'
        include.mkdir()
        selected = design(sources=[system, source], source=source, top='prism_system_fpga',
                          layout=SimpleNamespace(include_dirs=[include]))
        script = backend.synthesis_script(selected, ['-retime'])
        lines = script.splitlines()
        self.assertEqual(lines[1:5], [
            'read_verilog -lib +/xilinx/cells_xtra.v',
            f'read_slang -D SYNTHESIS -I {include} --allow-use-before-declare --top {backend.SYSTEM_TOP} {system}',
            f'read_verilog -sv -D SYNTHESIS -I {include} {source}',
            'synth_xilinx -flatten -abc9 -arch xc7 -top prism_system_fpga -retime'])
        self.assertEqual(lines[-1], 'write_json post_synth.json')
        (self.root / 'synthesize.ys').write_text(script)
        result = subprocess.run([self.environment['YOSYS'], '-m', 'slang', '-s', 'synthesize.ys'], cwd=self.root,
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        counts = quiet(backend.utilization, self.root)
        self.assertEqual((counts['luts'], counts['ffs'], counts['carry4']), (4, 2, 1))
        self.assertEqual(json.loads((self.root / 'utilization.json').read_text())['cells']['LUT6'], 3)
        (self.root / 'stat.json').write_text('{}')
        with self.assertRaisesRegex(RuntimeError, 'Yosys reported no cell counts'):
            backend.utilization(self.root)
        # Yosys splits script arguments on whitespace and read_slang takes quotes literally.
        for path in ('a b.sv', 'a"b.sv'):
            with self.subTest(path=path), self.assertRaisesRegex(ValueError, 'cannot be a Yosys script argument'):
                backend.synthesis_script(design(sources=[system, Path(path)], source=Path(path), top='t',
                                                layout=SimpleNamespace(include_dirs=[])), [])


class AttemptTests(OpenXC7Fixture):
    """attempt.py runs the three tools, converts the clock table to timing.json and gates on setup slack."""

    def inputs(self):
        netlist = self.root / 'post_synth.json'
        netlist.write_text(json.dumps({'modules': {'prism_system_fpga': {}}}))
        constraints = self.root / 'nextpnr.xdc'
        constraints.write_text('set_property -dict {PACKAGE_PIN R4 IOSTANDARD LVCMOS33} [get_ports OSC]\n'
                               'create_clock -name board_clk -period 10.000 [get_ports OSC]\n'
                               'create_clock -period 40.000000 [get_nets domain_cpu_clk]\n')
        return netlist, constraints

    def command(self, target, strategy_file, *options):
        netlist, constraints = self.inputs()
        return [sys.executable, '-I', backend.ATTEMPT, '--nextpnr', self.environment['NEXTPNR_XILINX'],
                '--chipdb', self.chipdb, '--xdc', constraints, '--json', netlist,
                '--fasm2frames', self.environment['FASM2FRAMES'], '--xc7frames2bit', self.environment['XC7FRAMES2BIT'],
                '--db-root', self.family, '--part', PART, '--uncertainty-ns', '0.200', '--threads', '2',
                '--output-dir', target, '--strategy', strategy_file, *(['--', *options] if options else [])]

    def attempt(self, *options, strategy=('default', [])):
        target = self.root / 'attempt'
        target.mkdir(exist_ok=True)
        strategy_file = self.root / 'strategy.json'
        strategy_file.write_text(json.dumps({'strategy': strategy[0], 'options': strategy[1]}))
        result = subprocess.run(list(map(str, self.command(target, strategy_file, *options))),
                                capture_output=True, text=True)
        return result, target

    def test_met_setup_writes_the_bitstream_and_an_estimate_without_hold(self):
        self.achieved({'default': {'OSC': 125.0, 'domain_cpu_clk': 50.0}})
        result, target = self.attempt(strategy=('seed2', ['--seed', '2']))
        self.assertEqual(result.returncode, 0, result.stderr)
        timing = json.loads((target / 'timing.json').read_text())
        # Clocks take their port or net names. OSC: 10 - 8 - 0.2 ns; domain_cpu_clk: 40 - 20 - 0.2 ns.
        self.assertEqual((timing['setup'], timing['internal_setup'], timing['hold'], timing['internal_hold']),
                         (1.8, 1.8, None, None))
        self.assertEqual(timing['timing_check'], 'setup-estimate')
        self.assertEqual(timing['clocks']['domain_cpu_clk'], {'constraint_mhz': 25.0, 'achieved_mhz': 50.0, 'setup': 19.8})
        self.assertEqual((target / 'routed.bit').read_bytes()[:13], b'bitstream of ')
        self.assertFalse((target / 'timing_miss.txt').exists())
        summary = (target / 'summary.txt').read_text()
        self.assertIn('Timing check: setup-estimate', summary)
        self.assertIn('posedge domain_cpu_clk -> posedge domain_cpu_clk: 1.750 ns, launch_reg -> capture_reg', summary)
        nextpnr, = self.called('nextpnr-xilinx')
        self.assertEqual(nextpnr[:2], ['--device', PART])
        self.assertIn('--timing-allow-fail', nextpnr)
        self.assertIn(f'fasm={target / "top.fasm"}', nextpnr)
        self.assertEqual(nextpnr[-4:], ['--threads', '2', '--seed', '2'])
        frames, = self.called('fasm2frames')
        self.assertEqual(frames, ['--part', PART, '--db-root', str(self.family), '--sparse', str(target / 'top.fasm')])
        self.assertEqual(self.called('xc7frames2bit')[0][:4],
                         ['--part_file', str(self.family / PART / 'part.yaml'), '--part_name', PART])
        attempt = implementation.attempt_result(target, 'seed2', 0, 'setup', routed='routed.bit')
        self.assertEqual(attempt['status'], 'passed')

    def test_negative_setup_is_a_confirmed_miss_beside_its_bitstream(self):
        self.achieved({'default': {'*': 125.0, 'domain_cpu_clk': 24.0}})
        result, target = self.attempt()
        self.assertEqual(result.returncode, 1)
        miss = (target / 'timing_miss.txt').read_text()
        self.assertIn('setup -1.867 ns, nextpnr-xilinx estimate', miss)
        self.assertIn('domain_cpu_clk: 24.00 MHz achieved, 25.00 MHz required', miss)
        self.assertTrue((target / 'routed.bit').is_file())
        attempt = implementation.attempt_result(target, 'default', result.returncode, 'setup', routed='routed.bit')
        self.assertEqual(attempt['status'], 'misses timing')
        # Uncertainty alone can turn a met clock into a miss.
        self.achieved({'default': {'*': 101.0}})
        self.assertEqual(self.attempt()[0].returncode, 1)

    def test_tool_errors_and_missing_clock_tables_are_tool_failures(self):
        self.achieved({'no_fmax': True})
        result, target = self.attempt()
        self.assertEqual(result.returncode, 2)
        self.assertIn('no fmax table', result.stderr)
        self.assertFalse((target / 'timing.json').exists())
        self.assertEqual(implementation.attempt_result(target, 'default', 2, 'setup', routed='routed.bit')['status'],
                         'tool failed')
        self.achieved({})
        result, target = self.attempt('--no-such-option', '1')
        self.assertEqual(result.returncode, 2)
        self.assertIn('unrecognised option --no-such-option', result.stderr)
        self.assertFalse((target / 'routed.bit').exists())
        (self.family / PART / 'part.yaml').unlink()
        result, target = self.attempt()
        self.assertEqual(result.returncode, 2)
        self.assertIn('fasm2frames failed', result.stderr)
        self.assertFalse((target / 'routed.bit').exists())

    def test_effort_tries_seeds_and_reuses_unchanged_attempts(self):
        directory = self.root / 'implementation'
        netlist, constraints = self.inputs()
        self.achieved({'default': {'*': 20.0}, '--seed': {'*': 200.0}})

        def run(argv, cwd, log):
            result = subprocess.run(list(map(str, argv)), cwd=cwd, capture_output=True, text=True)
            log.write_text(result.stdout + result.stderr)
            return result.returncode, result.stdout + result.stderr
        settings = dict(run=run, inputs=[netlist, constraints], settings={'tool': 'stub'},
                        strategies=backend.STRATEGIES, routed='routed.bit')
        kept = quiet(implementation.implement, directory, 'high', 'setup', self.command, **settings)
        self.assertEqual(kept['strategy'], 'seed2')
        record = json.loads((directory / 'effort.json').read_text())
        self.assertEqual([(attempt['strategy'], attempt['status']) for attempt in record['attempts']],
                         [('default', 'misses timing'), ('seed2', 'passed')])
        self.assertFalse((directory / 'attempts/default/routed.bit').exists())
        self.assertTrue((directory / 'routed.bit').is_file())
        calls = len(self.called())
        quiet(implementation.implement, directory, 'max', 'setup', self.command, **settings)
        self.assertEqual(len(self.called()), calls)


class WorkflowTests(unittest.TestCase):
    """TOOLCHAIN=openxc7 validation and openFPGALoader programming of its descriptor."""

    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix='prism-openxc7-workflow-')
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

    def test_soc_verbs_are_rejected_before_any_layout(self):
        soc = fixture_path('scalar')
        platform = f'PLATFORM={fixture_board()}'
        self.assertEqual(workflow.parse(['route', str(self.system), 'TOOLCHAIN=openxc7'], {})[2]['TOOLCHAIN'],
                         'openxc7')
        with patch.object(workflow, 'soc_layout', side_effect=AssertionError('layout built')):
            for argv, message in ((('synth', soc, platform, 'TOOLCHAIN=openxc7'), 'vivado or placebo'),
                                  (('route', soc, platform, 'TOOLCHAIN=openxc7'), 'builds a system manifest'),
                                  (('gls', soc, platform, 'TOOLCHAIN=openxc7'), 'writes no gate-level netlist')):
                with self.subTest(argv=argv), self.assertRaisesRegex(ValueError, message):
                    self.make(*argv)

    def test_openfpgaloader_programs_an_openxc7_bitstream(self):
        image = self.output / 'prism_system.bit'
        self.output.mkdir(parents=True)
        image.write_bytes(b'image')
        record = {'schema': 'prism_bitstream_v2', 'manifest': str(self.system), 'part': PART,
                  'toolchain': {'name': 'openxc7', 'timing_check': 'setup-estimate'},
                  'bitstream': {'path': str(image), 'sha256': hashlib.sha256(b'image').hexdigest()},
                  'inputs': {}, 'upload_targets': {}, 'bridges': {}}
        (self.output / 'bitstream.json').write_text(json.dumps(record))
        self.make('program', self.system, 'PROGRAMMER=openfpgaloader', f'OUTPUT={self.output}')
        loader = os.environ.get('OPENFPGALOADER', 'openFPGALoader')
        self.assertEqual(self.commands[-1][0], [loader, *fixture_cable_options(), str(image)])


if __name__ == '__main__':
    unittest.main()
