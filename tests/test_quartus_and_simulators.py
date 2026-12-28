"""Verify Verilator/Xsim/Questa command generation and Quartus SoC synthesis dispatch.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_quartus_and_simulators
"""
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import tomllib
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from scripts import gate_level, workflow
from scripts.build import artifacts, component_tests, platforms, simulators, system, system_platform, toolchains
from scripts.build.components import Components
from scripts.build.toolchains import quartus
from tests.soc_inputs import fixture_path

ROOT = Path(__file__).resolve().parents[1]
BASE = fixture_path('scalar')
# Stands for an architecture that keeps every portable memory primitive.
PORTABLE_ONLY = SimpleNamespace(path=None, sources=lambda sources, primitives: list(sources), inputs=lambda: [])


class SimulatorBackendTests(unittest.TestCase):
    """Build consistent Verilator, Xsim and Questa stage lists from one job description."""

    def test_build_stages_formats_flags_for_each_simulator(self):
        with tempfile.TemporaryDirectory() as directory:
            out = Path(directory)
            job = dict(
                sources=[out / 'dut.sv', out / 'tb.sv'],
                include_dirs=[out / 'inc'],
                search_dirs=[out / 'search'],
                defines=['+define+FOO=1'],
                top='tb',
                parameters={'WIDTH': '8', 'CASE': '"smoke"'},
                plusargs=['+TRACE=out.csv', 'FINISH_ON_WFI'],
                out=out,
                preflight_params=True,
            )
            v_stages, model = simulators.build_stages('verilator', **job)
            self.assertIsNotNone(model)
            self.assertEqual([name for name, _ in v_stages], ['compile', 'simulate'])
            self.assertIn('+define+FOO=1', v_stages[0][1])
            self.assertIn('-GWIDTH=8', v_stages[0][1])
            self.assertIn('+FINISH_ON_WFI', v_stages[1][1])

            x_stages, x_model = simulators.build_stages('xsim', **job)
            self.assertIsNone(x_model)
            self.assertEqual([name for name, _ in x_stages], ['preflight', 'compile', 'elaborate', 'simulate'])
            self.assertIn('+define+FOO=1', x_stages[0][1])
            command = x_stages[1][1]
            self.assertIn(('-d', 'FOO=1'), zip(command, command[1:]))
            self.assertIn('-generic_top', x_stages[2][1])
            self.assertIn('-testplusarg', x_stages[3][1])

            q_stages, q_model = simulators.build_stages('questa', **job)
            self.assertIsNone(q_model)
            self.assertEqual([name for name, _ in q_stages], ['preflight', 'library', 'compile', 'simulate'])
            self.assertIn(f'+incdir+{out / "search"}', q_stages[2][1])
            self.assertIn('+define+FOO=1', q_stages[2][1])
            self.assertIn('-g/tb/WIDTH=8', q_stages[3][1])
            self.assertIn('+TRACE=out.csv', q_stages[3][1])
            self.assertIn('work.tb', q_stages[3][1])

            gui_stages, _ = simulators.build_stages('questa', gui=True, **{**job, 'preflight_params': False})
            self.assertIn('-gui', gui_stages[-1][1])
            self.assertIn('-voptargs=+acc', gui_stages[-1][1])

            with self.assertRaisesRegex(ValueError, 'GUI requires'):
                simulators.build_stages('verilator', gui=True, **job)

    @unittest.skipUnless(shutil.which('verilator'), 'Verilator unavailable')
    def test_an_elaboration_error_stops_the_model_and_a_lint_warning_does_not(self):
        with tempfile.TemporaryDirectory() as directory:
            out = Path(directory)
            source = out / 'tb.sv'
            for body, status in (('logic a, b; always_comb if (a) b = 1;', 0), ('if (1) $error("unsupported WIDTH");', 1)):
                with self.subTest(body=body):
                    source.write_text(f'module tb #(parameter int WIDTH = 1); {body} endmodule\n')
                    stages, _ = simulators.build_stages('xsim', sources=[source], include_dirs=[], search_dirs=[],
                                                        defines=[], top='tb', parameters={'WIDTH': '8'}, plusargs=[], out=out,
                                                        preflight_params=True)
                    self.assertEqual(stages[0][0], 'preflight')
                    result = subprocess.run(list(map(str, stages[0][1])), capture_output=True, text=True)
                    self.assertEqual(result.returncode, status, result.stderr)
                    self.assertIn('LATCH' if status == 0 else 'unsupported WIDTH', result.stderr)

    def test_pass_seen_requires_whole_words_in_the_selected_marker(self):
        for line in ('# PASS probe_tb\n', '[32] PASS: completed', 'PASS'):
            self.assertTrue(simulators.pass_seen(line))
        self.assertTrue(simulators.pass_seen('PASS probe_tb: completed', 'probe_tb'))
        for line in ('BYPASS probe_tb', 'PASS_COUNT=3', 'PASSED'):
            self.assertFalse(simulators.pass_seen(line))
        for line in ('PASS probe_tb_extra', 'BYPASS probe_tb', 'PASS another_tb'):
            self.assertFalse(simulators.pass_seen(line, 'probe_tb'))

    def test_error_seen_catches_questa_xsim_and_verilator_markers(self):
        for line in ('Error: boom', 'Fatal: stop', 'ERROR: fail', '** Error: bad', '# ** Fatal: halt'):
            with self.subTest(line=line):
                self.assertTrue(simulators.error_seen(line))
        self.assertFalse(simulators.error_seen('PASS all checks\n# Errors: 0, Warnings: 0\n'))
        raw = '# CSR_CHECK|PASS|mstatus\n# SKIP unsupported\n# ERROR: bad state\n'
        normalized = simulators.normalize_log('questa', raw)
        self.assertEqual(normalized, 'CSR_CHECK|PASS|mstatus\nSKIP unsupported\nERROR: bad state\n')
        self.assertEqual(artifacts.skip_line(normalized.splitlines()[1]), 'SKIP unsupported')
        self.assertTrue(simulators.error_seen(normalized))
        self.assertEqual(simulators.normalize_log('verilator', '# comment\n'), '# comment\n')

    def test_workflow_parse_accepts_questa_and_gui(self):
        _, _, values = workflow.parse(['sim', str(BASE), 'BENCH=probe_tb.sv', 'SIMULATOR=questa', 'GUI=1'], {})
        self.assertEqual(values['SIMULATOR'], 'questa')
        self.assertTrue(values['GUI'])
        with self.assertRaisesRegex(ValueError, 'SIMULATOR=xsim or SIMULATOR=questa'):
            workflow.parse(['sim', str(BASE), 'BENCH=probe_tb.sv', 'SIMULATOR=verilator', 'GUI=1'], {})


    def test_standalone_component_bench_runs_questa_and_checks_tool(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'rtl').mkdir()
            (root / 'tb').mkdir()
            (root / 'rtl/inc').mkdir()
            (root / 'rtl/probe.sv').write_text('module probe; endmodule\n')
            (root / 'tb/probe_tb.sv').write_text('module probe_tb; endmodule\n')
            manifest = root / 'component.toml'
            manifest.write_text(
                'name = "probe"\ninclude_dirs = ["rtl/inc"]\ntest_dirs = ["tb"]\nunit_tests = ["probe_tb"]\n'
                '[entrypoints.probe]\ntop = "probe"\nfiles = ["rtl/probe.sv"]\n'
            )
            components = Components()
            components.load(manifest)
            target = component_tests.standalone_target(manifest, 'probe_tb', components)
            recorded = []

            def fake_execute(command, log, **options):
                recorded.append(list(map(str, command)))
                Path(log).write_text('PASS probe_tb\n')
                return SimpleNamespace(error_seen=False)

            action = SimpleNamespace(record={'commands': []})
            out = root / 'out'
            with patch.object(component_tests, 'missing', return_value=[]), \
                    patch.object(artifacts, 'execute', side_effect=fake_execute):
                target.run(out, action, {'SIMULATOR': 'questa'})
            self.assertEqual(len(recorded), 3)
            self.assertEqual(recorded[0][-1], 'work')
            compile_cmd = recorded[1]
            self.assertIn('-mfcu', compile_cmd)
            incdirs = [arg for arg in compile_cmd if arg.startswith('+incdir+')]
            self.assertEqual(incdirs, [
                f'+incdir+{out.resolve() / "generated"}',
                f'+incdir+{(root / "tb").resolve()}',
                f'+incdir+{(root / "rtl/inc").resolve()}',
            ])
            self.assertIn('work.probe_tb', recorded[2])

            with patch.object(component_tests, 'missing', return_value=['questa (put Questa on PATH)']):
                with self.assertRaisesRegex(ValueError, 'needs questa'):
                    target.run(out, action, {'SIMULATOR': 'questa'})


class QuartusToolchainTests(unittest.TestCase):
    """Select Quartus from platform defaults, reject mismatches, and cache SoC synthesis."""

    def test_platform_defaults_and_programmer_command(self):
        with tempfile.TemporaryDirectory() as directory:
            manifest = Path(directory) / 'platform.toml'
            manifest.write_text('name = "probe"\npart = "A3CY100BM16AE7S"\nfamily = "Agilex 3"\n'
                                'toolchain = "quartus"\nprogrammer = "quartus"\n')
            with patch.object(platforms, 'platform_path', return_value=manifest):
                info = platforms.platform_defaults('probe')
            self.assertEqual(info['part'], 'A3CY100BM16AE7S')
            self.assertEqual(info['family'], 'Agilex 3')
            self.assertEqual(info['toolchain'], 'quartus')
            self.assertEqual(info['programmer'], 'quartus')
            self.assertIsNone(info['openfpgaloader_cable'])

        command, rejected = toolchains.program_command('quartus', Path('design.sof'), {'CABLE': 'USB-Blaster'})
        self.assertIn('-c', command)
        self.assertIn('USB-Blaster', command)
        self.assertIn('p;design.sof', command)
        self.assertEqual(rejected, ('HW_TARGET', 'HW_SERVER'))

        with tempfile.TemporaryDirectory() as directory:
            bad_tc = Path(directory) / 'bad_tc.toml'
            bad_tc.write_text('name = "bad"\npart = "A3CY100BM16AE7S"\ntoolchain = "unknown"\n')
            with patch.object(platforms, 'platform_path', return_value=bad_tc):
                with self.assertRaisesRegex(ValueError, 'toolchain must be one of'):
                    platforms.platform_defaults('bad')
            bad_prog = Path(directory) / 'bad_prog.toml'
            bad_prog.write_text('name = "bad"\npart = "A3CY100BM16AE7S"\nprogrammer = "openFPGAloader"\n')
            with patch.object(platforms, 'platform_path', return_value=bad_prog):
                with self.assertRaisesRegex(ValueError, 'programmer must be one of'):
                    platforms.platform_defaults('bad')
            bad_cable = Path(directory) / 'bad_cable.toml'
            bad_cable.write_text('name = "bad"\npart = "A3CY100BM16AE7S"\nopenfpgaloader_cable = 1\n')
            with patch.object(platforms, 'platform_path', return_value=bad_cable):
                with self.assertRaisesRegex(ValueError, 'openfpgaloader_cable must be a cable name'):
                    platforms.platform_defaults('bad')
        with self.assertRaisesRegex(ValueError, 'PROGRAMMER must be one of'):
            toolchains.program_command('openFPGAloader', Path('design.sof'), {})

    def test_soc_synth_defaults_to_platform_toolchain_and_rejects_mismatch(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / 'out'
            recorded = []

            def fake_run(action, command, **options):
                recorded.append(list(map(str, command)))
                cwd = Path(options['cwd'])
                (cwd / quartus.SYNTHESIS_REPORT).write_text('Quartus synthesis report\n')
                return 0, 'ok'

            info = {'part': 'A3CY100BM16AE7S', 'family': 'Agilex 3', 'toolchain': 'quartus',
                    'programmer': 'quartus', 'architecture': PORTABLE_ONLY}
            with patch.object(workflow, 'platform_defaults', return_value=info), \
                    patch.object(workflow.Action, 'run', autospec=True, side_effect=fake_run):
                verb, manifest, values = workflow.parse(['synth', str(BASE), 'PLATFORM=probe', f'OUTPUT={output}'], {})
                workflow.dispatch(verb, manifest, values)
                self.assertEqual(len(recorded), 1)
                self.assertIn(str(quartus.SYNTHESIS_SCRIPT), recorded[0])
                self.assertIn('A3CY100BM16AE7S', recorded[0])
                self.assertIn('Agilex 3', recorded[0])
                # Second identical run reuses the cached synthesis report.
                workflow.dispatch(verb, manifest, values)
                self.assertEqual(len(recorded), 1)

                with self.assertRaisesRegex(ValueError, 'does not match platform'):
                    verb, manifest, values = workflow.parse(
                        ['synth', str(BASE), 'PLATFORM=probe', 'TOOLCHAIN=vivado', f'OUTPUT={output}'], {})
                    workflow.dispatch(verb, manifest, values)

    def test_soc_route_runs_quartus_implement_and_reuses_attempt(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / 'out'
            recorded = []

            def fake_run(action, command, **options):
                argv = list(map(str, command))
                recorded.append(argv)
                cwd = Path(options['cwd'])
                if str(quartus.SYNTHESIS_SCRIPT) in argv:
                    (cwd / quartus.SYNTHESIS_REPORT).write_text('Quartus synthesis report\n')
                elif str(quartus.IMPLEMENT_SCRIPT) in argv:
                    (cwd / 'qdb').mkdir(exist_ok=True)
                    (cwd / quartus.FIT_REPORT).write_text('Quartus fitter report\n')
                    (cwd / 'timing.json').write_text(
                        '{"strategy": "default", "setup": 1.25, "hold": 0.15, '
                        '"internal_setup": 1.25, "internal_hold": 0.15}\n'
                    )
                    (cwd / 'summary.txt').write_text('Worst setup slack: 1.25 ns\nWorst hold slack: 0.15 ns\n')
                return 0, 'ok'

            info = {'part': 'A3CY100BM16AE7S', 'family': 'Agilex 3', 'toolchain': 'quartus',
                    'programmer': 'quartus', 'architecture': PORTABLE_ONLY}
            with patch.object(workflow, 'platform_defaults', return_value=info), \
                    patch.object(workflow.Action, 'run', autospec=True, side_effect=fake_run):
                verb, manifest, values = workflow.parse(['route', str(BASE), 'PLATFORM=probe', f'OUTPUT={output}'], {})
                workflow.dispatch(verb, manifest, values)
                self.assertEqual(len(recorded), 2)
                self.assertIn(str(quartus.SYNTHESIS_SCRIPT), recorded[0])
                self.assertIn(str(quartus.IMPLEMENT_SCRIPT), recorded[1])
                self.assertTrue((output / 'implementation/summary.txt').is_file())
                # Second identical run reuses both synthesis and the passing strategy attempt.
                workflow.dispatch(verb, manifest, values)
                self.assertEqual(len(recorded), 2)

    def test_gls_boundary_sdc_and_questa_gate_level_flow(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            sdc = quartus.write_gls_boundary_sdc(root / 'boundary.sdc', 100.0, 'registered',
                                                 ['uart_rx', 'uart_tx', 'gpio_out'], ['uart_tx', 'gpio_out'])
            text = sdc.read_text()
            self.assertIn('set_input_delay -clock system_clk -max 2.500000', text)
            self.assertIn('gpio_out[*]', text)
            self.assertNotIn('uart_rx', text.split('prism_periph_outputs', 1)[1])
            self.assertIn('set_output_delay -clock peripheral_clk -max 0.0', text)

            info = {'part': 'A3CY100BM16AE7S', 'family': 'Agilex 3', 'toolchain': 'quartus',
                    'programmer': 'quartus', 'architecture': PORTABLE_ONLY}
            with patch.object(workflow, 'platform_defaults', return_value=info):
                with self.assertRaisesRegex(ValueError, 'without SDF'):
                    verb, manifest, values = workflow.parse(
                        ['gls', str(BASE), 'BOUNDARY=soc', 'PLATFORM=probe', 'NETLIST=timing'], {})
                    workflow.dispatch(verb, manifest, values)

                with patch.object(gate_level, 'run', return_value=[{'scope': 'soc', 'status': 'passed'}]) as mock_gls:
                    verb, manifest, values = workflow.parse(
                        ['gls', str(BASE), 'BOUNDARY=soc', 'PLATFORM=probe'], {})
                    workflow.dispatch(verb, manifest, values)
                mock_gls.assert_called_once()
                _, gls_kwargs = mock_gls.call_args
                self.assertEqual(gls_kwargs['mode'], 'routed')
                self.assertEqual(gls_kwargs['toolchain'], 'quartus')
                self.assertEqual(gls_kwargs['family'], 'Agilex 3')
                self.assertEqual(Path(mock_gls.call_args.args[2]).name, 'quartus')

            netlist = root / 'netlist.v'
            netlist.write_text('module dut; endmodule\n')
            bench = root / 'dut_tb.sv'
            bench.write_text('module dut_tb; endmodule\n')
            layout = SimpleNamespace(include_dirs=[root / 'inc'], peripheral_hz=100_000_000)
            plan = {'bench': bench, 'top': 'dut_tb', 'support': [], 'rtl': [], 'netlist': str(netlist)}
            calls = []

            def fake_run_logged(command, cwd, log, **options):
                argv = list(map(str, command))
                calls.append(argv)
                return 0, '# GATE_LEVEL_WINDOW cycles=10\n'

            args = SimpleNamespace(toolchain='quartus', family='Agilex 3', mode='routed', cpu_mhz=100.0, latency=2,
                                   max_cycles=100, models={}, case_models=set())
            with patch.object(gate_level, 'run_logged', side_effect=fake_run_logged):
                result = gate_level.simulate(layout, plan, args, root / 'sim', view='netlist',
                                             image=root / 'image.hex', cycles=10)
            self.assertEqual(result['window_cycles'], 10)
            self.assertEqual(len(calls), 4)  # vlib, vlog netlist, vlog bench, vsim
            self.assertIn('-L', calls[3])
            self.assertIn('tennm_sm_ver', calls[3])
            self.assertIn('work.dut_tb', calls[3])
            with self.assertRaisesRegex(ValueError, 'Agilex families only'):
                quartus.sim_libraries('Arria 10')

    def test_quartus_gls_implement_reuses_netlist_reexports_from_attempt_and_prunes_qdb(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            rtl = root / 'top.sv'
            rtl.write_text('module synthesis_top; endmodule\n')
            manifest = root / 'soc.toml'
            manifest.write_text('name = "probe"\n')
            layout = SimpleNamespace(
                files=[rtl], manifests=[manifest], include_dirs=[], build_root=root / 'build',
                memory={'ram_base': 0x80000000}, peripheral_hz=100_000_000,
                synthesis_top=lambda h: 'synthesis_top',
                synthesis_sources=lambda h, architecture: [rtl],
            )
            plan = {'wrapper': 'synthesis_top', 'rtl': [rtl], 'profile': 'registered', 'peripheral_ports': []}
            args = SimpleNamespace(
                toolchain='quartus', mode='routed', cpu_mhz=100.0, part='A3CY100BM16AE7S',
                family='Agilex 3', threads=4, goal='fmax', effort='high',
                architecture=PORTABLE_ONLY,
            )
            calls = []

            def fake_run_logged(command, cwd, log, **options):
                argv = list(map(str, command))
                calls.append(argv)
                cwd = Path(cwd)
                if str(quartus.SYNTHESIS_SCRIPT) in argv:
                    (cwd / quartus.SYNTHESIS_REPORT).write_text('synth\n')
                elif str(quartus.IMPLEMENT_SCRIPT) in argv:
                    (cwd / 'qdb').mkdir(exist_ok=True)
                    (cwd / 'qdb/snap').write_text('db')
                    (cwd / quartus.FIT_REPORT).write_text('fit\n')
                    # First strategy (default) misses timing; second (high_effort) passes.
                    passes = cwd.name == 'high_effort'
                    slack_val = 0.5 if passes else -0.5
                    (cwd / 'timing.json').write_text(
                        f'{{"strategy": "{cwd.name}", "setup": {slack_val}, "hold": 0.1, '
                        f'"internal_setup": {slack_val}, "internal_hold": 0.1}}\n'
                    )
                    (cwd / 'summary.txt').write_text(
                        f'Worst setup slack: {slack_val} ns\nWorst hold slack: 0.1 ns\n'
                    )
                elif str(quartus.GATE_LEVEL_SCRIPT) in argv:
                    (cwd / 'netlist.v').write_text('module synthesis_top; endmodule\n')
                return 0, 'ok'

            work = root / 'gls/soc/implementation'
            with patch.object(gate_level, 'run_logged', side_effect=fake_run_logged):
                first = gate_level.implement(layout, 'soc', plan, args, work)
                # synth + default(miss) + high_effort(pass) + gate_level.tcl
                self.assertEqual(len(calls), 4)
                self.assertEqual(first['strategy'], 'high_effort')
                self.assertFalse((work / 'route/attempts/default/qdb').exists())
                self.assertTrue((work / 'route/attempts/high_effort/qdb').is_dir())
                self.assertTrue(Path(first['netlist']).is_file())

                # Second identical call reuses everything without running any tool.
                second = gate_level.implement(layout, 'soc', plan, args, work)
                self.assertEqual(len(calls), 4)
                self.assertEqual(second['netlist'], first['netlist'])

                # Deleting the compressed netlist re-exports from the winning attempt directory.
                Path(first['netlist']).unlink()
                gate_level.implement(layout, 'soc', plan, args, work)
                self.assertEqual(len(calls), 5)
                self.assertIn(str(quartus.GATE_LEVEL_SCRIPT), calls[4])
                self.assertEqual(Path(calls[4][3]), (work / 'route/attempts/high_effort').resolve())

                # Deleting both netlist and qdb/ forces rerouting and re-exporting rather than crashing quartus_eda.
                Path(first['netlist']).unlink()
                shutil.rmtree(work / 'route/attempts/high_effort/qdb')
                gate_level.implement(layout, 'soc', plan, args, work)
                self.assertEqual(len(calls), 7)  # reran high_effort implement.tcl + gate_level.tcl
                self.assertTrue((work / 'route/attempts/high_effort/qdb').is_dir())

                # An architecture's own memory file is an input, although the layout does not list it.
                memory = root / 'memory.sv'
                memory.write_text('module memory; endmodule\n')
                args.architecture = SimpleNamespace(**{**vars(PORTABLE_ONLY), 'inputs': lambda: [memory]})
                self.assertNotEqual(gate_level.implement(layout, 'soc', plan, args, work)['key'], first['key'])

    def test_quartus_tcl_helpers_parse_strategies_generics_and_slacks(self):
        tclsh = shutil.which('tclsh')
        if tclsh is None:
            self.skipTest('tclsh is not installed')
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            strategy = root / 'strategy.json'
            strategy.write_text('{"strategy": "seed2", "options": ["SEED", "2", "PLACEMENT_EFFORT_MULTIPLIER", "4.0"]}\n')
            empty = root / 'empty.json'
            empty.write_text('{"strategy": "default", "options": []}\n')
            board_dir = root / 'board_proj'
            board_dir.mkdir()
            probe = root / 'probe.tcl'
            probe.write_text(f"""
set ::prism_tcl_probe 1
proc package {{args}} {{}}
source {{{quartus.SYNTHESIS_SCRIPT}}}
source {{{quartus.IMPLEMENT_SCRIPT}}}
source {{{quartus.TIMING_REPORT_SCRIPT}}}

lassign [read_strategy {{{strategy}}}] name opts
if {{$name ne "seed2" || $opts ne {{SEED 2 PLACEMENT_EFFORT_MULTIPLIER 4.0}}}} {{
    error "unexpected strategy: $name $opts"
}}
lassign [read_strategy {{{empty}}}] ename eopts
if {{$ename ne "default" || [llength $eopts] != 0}} {{
    error "unexpected empty strategy: $ename $eopts"
}}
lassign [parse_synthesis_tail [list AGGRESSIVE_AREA "RESET_PC=32'h80000000"]] mode generics
if {{$mode ne "AGGRESSIVE AREA" || $generics ne {{{{RESET_PC 32'h80000000}}}}}} {{
    error "unexpected synthesis tail: $mode $generics"
}}
if {{![catch {{parse_synthesis_tail [list "bad arg"]}}]}} {{
    error "expected invalid synthesis argument to fail"
}}
if {{[min_slack null 1.250] ne "1.250" || [min_slack 1.250 null] ne "1.250" || [min_slack 1.250 -0.500] ne "-0.500"}} {{
    error "unexpected min_slack behavior"
}}

# Verify run_timing folds negative recovery into setup and negative removal into hold,
# and labels a recovery-limited worst path as recovery in summary.txt.
proc project_open {{args}} {{}}
proc project_close {{args}} {{}}
proc create_timing_netlist {{args}} {{}}
proc delete_timing_netlist {{args}} {{}}
proc read_sdc {{args}} {{}}
proc update_timing_netlist {{args}} {{}}
proc all_registers {{args}} {{ return regs }}
proc get_available_operating_conditions {{args}} {{ return [list slow fast] }}
proc set_operating_conditions {{c}} {{ set ::probe_corner $c }}
proc get_operating_conditions_info {{c opt}} {{ return $c }}
proc get_collection_size {{col}} {{ return [llength $col] }}
proc foreach_in_collection {{var col body}} {{ tailcall foreach $var $col $body }}
proc get_clocks {{args}} {{ return {{}} }}
proc report_clock_fmax_summary {{args}} {{}}
proc report_timing {{args}} {{}}
proc get_node_info {{opt node}} {{ return $node }}
proc get_path_info {{path opt}} {{
    if {{$opt eq "-slack"}} {{ return [lindex $path 0] }}
    if {{$opt eq "-from"}} {{ return [lindex $path 1] }}
    return [lindex $path 2]
}}
proc get_timing_paths {{args}} {{
    set check [lindex $args 0]
    if {{$check eq "-setup"}} {{ return [list [list 1.200 reg_a reg_b]] }}
    if {{$check eq "-recovery" && $::probe_corner eq "slow"}} {{ return [list [list -0.250 rst_src rst_dst]] }}
    if {{$check eq "-recovery"}} {{ return [list [list 0.500 rst_src rst_dst]] }}
    if {{$check eq "-hold"}} {{ return [list [list 0.150 reg_c reg_d]] }}
    if {{$check eq "-removal" && $::probe_corner eq "fast"}} {{ return [list [list -0.050 rem_src rem_dst]] }}
    return [list [list 0.100 rem_src rem_dst]]
}}
run_timing [list prism_system {{{board_dir}}} default]
set fh [open [file join {{{board_dir}}} timing.json] r]
set tjson [read $fh]
close $fh
if {{![string match {{*"setup": -0.250*"hold": -0.050*"internal_setup": -0.250*"internal_hold": -0.050*}} $tjson]}} {{
    error "expected recovery/removal folded into timing.json, got: $tjson"
}}
set sfh [open [file join {{{board_dir}}} summary.txt] r]
set stext [read $sfh]
close $sfh
if {{![string match {{*Worst recovery path (slow): rst_src -> rst_dst*}} $stext]}} {{
    error "expected recovery path label in summary.txt, got: $stext"
}}
set cfh [open [file join {{{board_dir}}} board_config.tcl] w]
puts $cfh "set quartus_spi_count 1"
close $cfh
if {{![catch {{run_timing [list prism_system {{{board_dir}}} default]}}]}} {{
    error "expected missing board_spi_0 clock to fail run_timing"
}}
puts "TCL_HELPERS_OK"
""")
            result = subprocess.run([tclsh, str(probe)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn('TCL_HELPERS_OK', result.stdout)

    def _quartus_platform(self):
        for manifest in sorted((ROOT / 'source/platform').glob('*/platform.toml')):
            data = tomllib.loads(manifest.read_text())
            if data.get('toolchain') == 'quartus' and 'system_clock' in data:
                return manifest.parent.name, data
        self.fail('Expected at least one Quartus board platform manifest under source/platform/')

    def test_quartus_board_design_and_backend_bitstream_flow(self):
        platform_name, pdata = self._quartus_platform()
        resources = pdata['resources']
        in1 = next(name for name, res in resources.items() if res['directions'] == ['input'] and res['width'] == 1)
        out1 = next(name for name, res in resources.items() if res['directions'] == ['output'] and res['width'] == 1)
        bidir_wide = next(name for name, res in resources.items()
                          if {'input', 'output', 'enable'} <= set(res['directions']) and res['width'] >= 10)
        bidir_port = resources[bidir_wide]['port']
        extended = fixture_path('extended_devices')
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            manifest = root / 'quartus_system.toml'
            manifest.write_text(f"""
name = "quartus_board_test"

[clocks]
cpu = 100
peripheral = 50

[socs.mcu]
manifest = "{extended}"
clock = "cpu"
peripheral_clock = "peripheral"

[board]
platform = "{platform_name}"

[board.pins]
serial_in = {{ resource = "{in1}", input = "mcu.uart_rx" }}
serial_out = {{ resource = "{out1}", output = "mcu.uart_tx" }}
scl = {{ resource = "{bidir_wide}", bit = 8, input = "mcu.i2c_scl_in", drive_low = "mcu.i2c_scl_low" }}
sda = {{ resource = "{bidir_wide}", bit = 9, input = "mcu.i2c_sda_in", drive_low = "mcu.i2c_sda_low" }}
sck = {{ resource = "{bidir_wide}", bit = 0, output = "mcu.spi_sck" }}
cs = {{ resource = "{bidir_wide}", bit = 1, output = "mcu.spi_cs_n" }}
mosi = {{ resource = "{bidir_wide}", bit = 2, output = "mcu.spi_mosi" }}
miso = {{ resource = "{bidir_wide}", bit = 3, input = "mcu.spi_miso" }}
dq = {{ resource = "{bidir_wide}", bit = 4, input = "mcu.qspi_dq_in", output = "mcu.qspi_dq_out", enable = "mcu.qspi_dq_oe" }}

[board.spi."mcu.spi"]
min_divider = 2
input_delay_ns = 5
""")
            _, spec, board, _ = system.load_system(manifest)
            out = root / 'out'
            selected = system.SystemLayout(spec, output=out, synthesis=True, board=board)
            design = system_platform.board_design(selected, board)

            self.assertIsNotNone(design.qsf)
            self.assertTrue(design.qsf.is_file())
            self.assertEqual(design.xdc.name, 'board.sdc')
            rtl = design.source.read_text()
            self.assertIn('prism_reset_release reset_release_i(.ninit_done(ninit_done));', rtl)
            self.assertIn('prism_iopll clock_manager(', rtl)
            self.assertIn('.outclk_0(clock_raw[0])', rtl)
            self.assertIn('.outclk_1(clock_raw[1])', rtl)
            self.assertIn(f"assign {bidir_port}[8] = io_mcu_i2c_scl_low ? 1'b0 : 1'bz;", rtl)
            self.assertIn(f'assign {bidir_port}[0] = io_mcu_spi_sck;', rtl)
            qsf_text = design.qsf.read_text()
            for key, value in pdata.get('configuration_properties', {}).items():
                self.assertIn(f'set_global_assignment -name {key} "{value}"', qsf_text)
            sdc_text = design.xdc.read_text()
            self.assertNotIn('create_clock -name board_clk', sdc_text)
            self.assertIn('get_fanins -synch', sdc_text)
            self.assertIn('get_clock_info -targets [get_clocks {*clock_manager*outclk1}]', sdc_text)

            calls = []

            def fake_run(command, cwd, log=None, **options):
                argv = list(map(str, command))
                calls.append(argv)
                cwd = Path(cwd)
                if str(quartus.BOARD_SYNTHESIS_SCRIPT) in argv:
                    (cwd / 'qdb').mkdir(exist_ok=True)
                    (cwd / quartus.BOARD_SYNTHESIS_REPORT).write_text('syn\n')
                elif str(quartus.IMPLEMENT_SCRIPT) in argv:
                    (cwd / 'qdb').mkdir(exist_ok=True)
                    (cwd / quartus.BOARD_FIT_REPORT).write_text('fit\n')
                    (cwd / 'timing.json').write_text(
                        '{"strategy": "default", "setup": 1.5, "hold": 0.1, '
                        '"internal_setup": 1.5, "internal_hold": 0.1}\n'
                    )
                    (cwd / 'summary.txt').write_text('Worst setup slack: 1.5 ns\nWorst hold slack: 0.1 ns\n')
                    (cwd / 'timing_summary.rpt').write_text('fmax\n')
                elif str(quartus.BOARD_BITSTREAM_SCRIPT) in argv:
                    Path(argv[-1]).write_bytes(b'SOF-IMAGE')
                return 0, 'ok'

            with patch.object(workflow.Action, 'run', side_effect=fake_run), \
                 patch.object(quartus, 'executable_identity', return_value={
                     'executable': '/fake/quartus_sh', 'bytes': 1, 'mtime_ns': 1,
                     'version': 'Quartus Prime Shell\nVersion 26.3.0 Build 114',
                 }):
                workflow.dispatch(*workflow.parse(['bitstream', str(manifest), f'OUTPUT={out}', 'THREADS=4'], {}))

            self.assertEqual(len(calls), 3)
            self.assertIn(str(quartus.BOARD_SYNTHESIS_SCRIPT), calls[0])
            self.assertIn(str(quartus.IMPLEMENT_SCRIPT), calls[1])
            self.assertIn(str(quartus.BOARD_BITSTREAM_SCRIPT), calls[2])

            timing_sdc = (out / 'generated/synth/board/quartus/board_timing.sdc').read_text()
            self.assertIn('set_clock_uncertainty -add -from [get_clocks *] -to [get_clocks *]', timing_sdc)
            self.assertLess(timing_sdc.index(str(quartus.CDC_SDC)),
                            timing_sdc.index('prism_false_path_pins {*domain_*_release[*]|clrn} 1'))

            descriptor = json.loads((out / 'bitstream.json').read_text())
            self.assertEqual(descriptor['toolchain']['name'], 'quartus')
            self.assertEqual(descriptor['toolchain']['version'], 'Version 26.3.0 Build 114')
            self.assertTrue(descriptor['bitstream']['path'].endswith('prism_system.sof'))
            self.assertTrue(Path(descriptor['bitstream']['path']).is_file())
            # matching_descriptor verifies every recorded input hash and the .sof hash.
            self.assertEqual(workflow.matching_descriptor(manifest, out)['bitstream']['path'],
                             descriptor['bitstream']['path'])

            # Non-Quartus toolchains fail fast on a Quartus platform before any tool runs.
            for verb in ('check', 'synth'):
                for wrong in ('placebo', 'vivado'):
                    with self.assertRaisesRegex(ValueError, 'does not match platform'):
                        workflow.dispatch(verb, manifest, {'TOOLCHAIN': wrong, 'OUTPUT': root / f'{verb}_{wrong}'})

            # Verify a UART-bridged Quartus board emits required prism_false_path_pins after cdc.sdc.
            _, bridge_spec, _, _ = system.load_system(fixture_path('bridged_pair'))
            bridge_component = bridge_spec.uart_bridges[0].component
            bridged_manifest = root / 'quartus_bridged.toml'
            bridged_manifest.write_text(f"""
name = "quartus_bridged_test"

[clocks]
cpu = 100
peripheral = 100

[socs.mcu]
manifest = "{BASE}"
clock = "cpu"
peripheral_clock = "peripheral"

[uart_bridges.bridge]
component = "{bridge_component}"
targets = ["mcu"]

[board]
platform = "{platform_name}"

[board.pins]
serial_in = {{ resource = "{in1}", input = "bridge.rx" }}
serial_out = {{ resource = "{out1}", output = "bridge.tx" }}
""")
            _, bspec, bboard, _ = system.load_system(bridged_manifest)
            bselected = system.SystemLayout(bspec, output=root / 'bridged_out', synthesis=True, board=bboard)
            bdesign = system_platform.board_design(bselected, bboard)
            btool = quartus.Quartus(output=root / 'bridged_out', threads=4, run=None, environ={})
            bfiles = btool.write(bdesign, 'synth', 'fmax')
            btiming_sdc = bfiles['timing_sdc'].read_text()
            # cpu and peripheral have one rate, so the bridge runs on their shared cpu domain.
            self.assertIn('always_ff @(posedge domain_cpu_clk or posedge ninit_done)',
                          bdesign.source.read_text())
            self.assertLess(btiming_sdc.index(str(quartus.CDC_SDC)),
                            btiming_sdc.index('prism_false_path_pins {*_restart_sync[0]|d} 1'))
            self.assertIn('prism_false_path_pins {*_cpu_release[*]|clrn} 1', btiming_sdc)
            # Its CPU and peripheral clocks share one rate, so no peripheral release remains.
            self.assertIn('prism_false_path_pins {*_peripheral_release[*]|clrn} 0', btiming_sdc)
            self.assertIn('prism_false_path_pins {*_cold_release[*]|clrn} 1', btiming_sdc)

    @unittest.skipUnless(shutil.which('tclsh'), 'Tcl unavailable')
    def test_quartus_board_expects_a_clock_crossing_only_between_two_clocks(self):
        stubs = '''
proc get_registers {args} {return {}}
proc get_pins {args} {return {}}
proc get_clocks {args} {return {}}
proc get_collection_size {collection} {return 0}
proc set_clock_uncertainty {args} {}
proc post_message {option type text} {puts "$type $text"}
'''
        for peripheral, missing in (('cpu', 0), ('peripheral', 5)):
            with self.subTest(peripheral=peripheral), tempfile.TemporaryDirectory() as directory:
                design = SimpleNamespace(
                    board=SimpleNamespace(clocks=[SimpleNamespace(mhz=50)]), clock={'uncertainty_ns': 0.1},
                    layout=SimpleNamespace(uart_bridges={'serial': None}, instances={
                        'mcu': SimpleNamespace(clock='cpu', peripheral_clock=peripheral)}))
                quartus.write_board_timing_sdc(design, directory)
                script = Path(directory) / 'run.tcl'
                script.write_text(stubs + (Path(directory) / 'board_timing.sdc').read_text())
                output = subprocess.run(['tclsh', str(script)], capture_output=True, text=True, check=True).stdout
                warnings = [line for line in output.splitlines() if line.startswith('critical_warning')]
                self.assertEqual(sum('mmio_cdc' in line or '_peripheral_release' in line for line in warnings),
                                 missing, output)

    def test_quartus_board_check_rejects_unsupported_configurations(self):
        tool = quartus.Quartus(output=Path('/tmp'), threads=4, run=None, environ={})
        with tempfile.TemporaryDirectory() as directory:
            qsf = Path(directory) / 'board.qsf'
            qsf.write_text(
                'set_location_assignment PIN_A7 -to clk_in\n'
                'set_instance_assignment -name IO_STANDARD "1.2-V" -to clk_in\n'
                'set_location_assignment PIN_A12 -to n_rst\n'
                'set_instance_assignment -name IO_STANDARD "1.2-V" -to n_rst\n'
                'set_location_assignment PIN_AG21 -to led[0]\n'
                'set_instance_assignment -name IO_STANDARD "3.3-V LVCMOS" -to led[0]\n'
            )
            base_design = SimpleNamespace(
                platform={'toolchain': 'quartus', 'family': 'Agilex 3'},
                board=SimpleNamespace(platform='demo'),
                clock={'input_port': 'clk_in', 'reset_port': 'n_rst'},
                selected_resources={'leds': {'port': 'led', 'width': 1}},
                qsf=qsf,
                memory_controller=False,
                layout=SimpleNamespace(instances={'mcu': SimpleNamespace(clock='cpu', peripheral_clock='cpu')},
                                       tile_domains={'mcu': ['cpu']}, device_domains={'mcu': ['cpu']}),
            )
            # Width-1 port expects 'led' without index, so 'led[0]' alone must fail.
            with self.assertRaisesRegex(ValueError, 'missing pin location for led'):
                tool.check(base_design)

            qsf.write_text(qsf.read_text() +
                           'set_location_assignment PIN_AG21 -to "led"\n'
                           'set_instance_assignment -name IO_STANDARD "3.3-V LVCMOS" -to "led"\n')
            tool.check(base_design)

            with self.assertRaisesRegex(ValueError, 'external memory'):
                tool.check(SimpleNamespace(**{**base_design.__dict__, 'memory_controller': True}))
            with self.assertRaisesRegex(ValueError, 'tile_clocks'):
                tool.check(SimpleNamespace(**{
                    **base_design.__dict__,
                    'layout': SimpleNamespace(instances={'mcu': SimpleNamespace(clock='cpu')},
                                              tile_domains={'mcu': ['cpu', 'fast']}),
                }))
            with self.assertRaisesRegex(ValueError, 'device_clocks'):
                tool.check(SimpleNamespace(**{
                    **base_design.__dict__,
                    'layout': SimpleNamespace(
                        instances={'mcu': SimpleNamespace(clock='cpu', peripheral_clock='cpu')},
                        tile_domains={'mcu': ['cpu']}, device_domains={'mcu': ['cpu', 'fast']}),
                }))
            with self.assertRaisesRegex(ValueError, 'toolchain = "quartus"'):
                tool.check(SimpleNamespace(**{**base_design.__dict__, 'platform': {'toolchain': 'vivado'}}))
            with self.assertRaisesRegex(ValueError, 'altera_iopll'):
                system_platform.clock_resources({'toolchain': 'quartus', 'system_clock': {'primitive': 'MMCME2_BASE'}})
            with self.assertRaisesRegex(ValueError, 'altera_iopll'):
                system_platform.clock_resources({'toolchain': 'vivado', 'system_clock': {'primitive': 'altera_iopll'}})
            with self.assertRaisesRegex(ValueError, 'reset_release'):
                system_platform.clock_resources({
                    'toolchain': 'vivado',
                    'system_clock': {'primitive': 'MMCME2_BASE', 'reset_release': 'altera_s10_user_rst_clkgate'},
                })
