"""Verify Verilator/Xsim/Questa command generation and Quartus SoC synthesis dispatch.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_quartus_and_simulators
"""
from pathlib import Path
import shutil
import subprocess
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from scripts import gate_level, workflow
from scripts.build import artifacts, component_tests, platforms, simulators, toolchains
from scripts.build.components import Components
from scripts.build.toolchains import quartus
from tests.soc_inputs import fixture_path

ROOT = Path(__file__).resolve().parents[1]
BASE = fixture_path('scalar')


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
            self.assertIn('-generic_top', x_stages[2][1])
            self.assertIn('-testplusarg', x_stages[3][1])

            q_stages, q_model = simulators.build_stages('questa', **job)
            self.assertIsNone(q_model)
            self.assertEqual([name for name, _ in q_stages], ['preflight', 'library', 'compile', 'simulate'])
            self.assertIn(f'+incdir+{out / "search"}', q_stages[2][1])
            self.assertIn('+define+FOO=1', q_stages[2][1])
            self.assertIn('-gWIDTH=8', q_stages[3][1])
            self.assertIn('+TRACE=out.csv', q_stages[3][1])
            self.assertIn('work.tb', q_stages[3][1])

            gui_stages, _ = simulators.build_stages('questa', gui=True, **{**job, 'preflight_params': False})
            self.assertIn('-gui', gui_stages[-1][1])
            self.assertIn('-voptargs=+acc', gui_stages[-1][1])

            with self.assertRaisesRegex(ValueError, 'GUI requires'):
                simulators.build_stages('verilator', gui=True, **job)

    def test_error_seen_catches_questa_xsim_and_verilator_markers(self):
        for line in ('Error: boom', 'Fatal: stop', 'ERROR: fail', '** Error: bad', '# ** Fatal: halt'):
            with self.subTest(line=line):
                self.assertTrue(simulators.error_seen(line))
        self.assertFalse(simulators.error_seen('PASS all checks\n# Errors: 0, Warnings: 0\n'))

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

        command, rejected = toolchains.program_command('quartus', Path('design.sof'), {'CABLE': 'USB-Blaster'})
        self.assertIn('-c', command)
        self.assertIn('USB-Blaster', command)
        self.assertIn('p;design.sof', command)
        self.assertEqual(rejected, ('HW_TARGET', 'HW_SERVER'))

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
                    'programmer': 'quartus'}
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
                    'programmer': 'quartus'}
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
                    'programmer': 'quartus'}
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
            layout = SimpleNamespace(include_dirs=[root / 'inc'])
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
                memory={'ram_base': 0x80000000},
                synthesis_top=lambda h: 'synthesis_top',
                synthesis_sources=lambda h: [rtl],
            )
            plan = {'wrapper': 'synthesis_top', 'rtl': [rtl], 'profile': 'registered', 'peripheral_ports': []}
            args = SimpleNamespace(
                toolchain='quartus', mode='routed', cpu_mhz=100.0, part='A3CY100BM16AE7S',
                family='Agilex 3', threads=4, goal='fmax', effort='high',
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
puts "TCL_HELPERS_OK"
""")
            result = subprocess.run([tclsh, str(probe)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn('TCL_HELPERS_OK', result.stdout)
