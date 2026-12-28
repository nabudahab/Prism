"""Check image-driven PROGRAM selection and native comparison harness routing.

Simulator commands are recorded with isolated fixture files; the tests verify
both Verilator and Xsim elaboration arguments and the image/trace handoff.
Run: PYTHONPATH=.:verification python3 -m unittest tests.test_program_modes
"""
from contextlib import nullcontext, redirect_stderr, redirect_stdout
import io
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from scripts import run_sv_test

ROOT = Path(__file__).resolve().parents[1]


class ProgramModeTests(unittest.TestCase):
    """Check that the manifest's program role controls bench runtime options."""

    def setUp(self):
        (ROOT / 'build').mkdir(exist_ok=True)
        temporary = tempfile.TemporaryDirectory(prefix='program-modes-', dir=ROOT / 'build')
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.image = self.root / 'image.hex'
        self.image.write_text('10500073\n')
        self.commands = []
        self.timeouts = []

    def simulate(self, top, *, image=False, simulator='verilator', parameters=(), core='fixture', multitile=False,
                 options=(), runner='', output='PASS: fixture\n', compiled=None):
        bench = self.root / (top + '.sv')
        bench.write_text(f'module {top}; endmodule\n')
        if top == 'system_tb' and not runner:
            runner = '[runner]\nprogram = "c"\nfinish_on_wfi = true\n'
        if runner:
            bench.with_suffix('.toml').write_text(f'source = "{bench.name}"\n' + runner)
        layout = SimpleNamespace(resolve=lambda path: bench, files=[], core={'name': core}, multitile=multitile,
                                 include_dirs=[],
                                 test_dirs=[self.root, ROOT / 'verification'],
                                 verify_dir=self.root / 'verify',
                                 verilator_flags=lambda: [], xsim_flags=lambda: [],
                                 bench_parameters=lambda path: {},
                                 bench=lambda name: self.root / name)
        arguments = ['run_sv_test.py', str(bench), '--simulator', simulator,
                     '--output', str(self.root / (simulator + '-' + top)), *options]
        if image:
            arguments += ['--image', str(self.image)]
        for parameter in parameters:
            arguments += ['--parameter', parameter]

        def execute(command, log, **options):
            self.commands.append(list(map(str, command)))
            self.timeouts.append(options['timeout'])
            log.write_text(output)
            return SimpleNamespace(error_seen=False)

        def compile_model(command, log, *, inputs=(), timeout=900):
            log.parent.mkdir(parents=True, exist_ok=True)
            execute(command, log, timeout=timeout)
            return True

        with patch('scripts.firmware.build'), \
                patch.object(run_sv_test, 'execute', side_effect=execute), \
                patch.object(run_sv_test, 'compile_model', side_effect=compiled or compile_model), \
                patch.object(run_sv_test, 'store', return_value=SimpleNamespace(bind=lambda path, **options: path)), \
                patch.object(run_sv_test, 'session', return_value=nullcontext()), \
                patch.object(sys, 'argv', arguments), redirect_stdout(io.StringIO()):
            return run_sv_test.main(layout=layout)

    def test_undeclared_program_role_leaves_the_top_in_directed_mode(self):
        self.assertEqual(self.simulate('fixture_tb'), 0)
        command = self.commands[0]
        self.assertFalse(any(argument.startswith('-GPROGRAM=') for argument in command))
        self.assertFalse(any('FINISH_ON_WFI' in argument for argument in self.commands[-1]))

    def test_simulation_and_source_listing_keep_compilation_order(self):
        from scripts.build import layout
        bench = self.root / 'fixture_tb.sv'
        bench.touch()
        # An upstream pair can set and restore default_nettype before the adapter.
        units = [self.root / name for name in ('z_begin.v', 'a_end.v', 'm_adapter.sv')]
        selected = SimpleNamespace(files=[self.root / 'params.vh', *units], test_dirs=[])
        description = run_sv_test.Bench(bench, top=bench.stem)
        sources, _, _ = run_sv_test.design(selected, description, system_program=False)
        with self.subTest(consumer='simulation'):
            self.assertEqual(sources, units)

        output = io.StringIO()
        with (patch.object(layout, 'Layout', return_value=selected),
              patch.object(sys, 'argv', ['layout.py', '--format', 'sources']), redirect_stdout(output)):
            layout.main()
        with self.subTest(consumer='source list'):
            self.assertEqual(output.getvalue().strip(), ' '.join(map(str, units)))

    def test_helper_selection_combines_declared_sources_and_local_includes(self):
        from scripts.build.objects import simulation_bench
        bench = self.root / 'fixture_tb.sv'
        case = self.root / 'fixture_case.svh'
        nested = self.root / 'stimulus.svh'
        helper = self.root / 'custom_env.sv'
        helper.touch()
        case.write_text('`include "stimulus.svh"\n')
        nested.write_text('mmio_device_model devices();\n')
        bench.with_suffix('.toml').write_text('source = "fixture_tb.sv"\n'
                                             '[runner]\nhelpers = ["custom_env.sv"]\n')
        layout = SimpleNamespace(files=[], test_dirs=[], bench=lambda name: self.root / name)
        for include, expected in (('// ', [helper]), ('', [helper, self.root / 'mmio_device_model.sv'])):
            bench.write_text(f'module fixture_tb;\n{include}`include "fixture_case.svh"\nendmodule\n')
            _, helpers, includes = run_sv_test.design(layout, simulation_bench(bench, layout), system_program=False)
            self.assertCountEqual(helpers, expected)
            self.assertIn(bench.parent, includes)

    def test_directed_bench_rejects_an_image_without_a_program_role(self):
        with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as raised:
            self.simulate('fixture_tb', image=True)
        self.assertEqual(raised.exception.code, 2)
        self.assertEqual(self.commands, [])

    def test_case_image_does_not_turn_a_directed_bench_into_a_program_bench(self):
        description = '[[cases]]\nname = "image"\nimage = "case.hex"\n'
        self.assertEqual(self.simulate('fixture_tb', image=True, runner=description), 0)
        self.assertFalse(any(argument.startswith('-GPROGRAM=') for argument in self.commands[0]))
        self.assertTrue(any(argument.startswith('+IMAGE=') for argument in self.commands[-1]))

    def test_directed_bench_can_disable_terminal_wfi_for_each_simulator(self):
        for simulator in ('verilator', 'xsim'):
            with self.subTest(simulator=simulator):
                self.commands.clear()
                self.assertEqual(self.simulate('fixture_tb', simulator=simulator,
                                               parameters=('CASE="masked_wfi"',),
                                               runner='[runner]\nfinish_on_wfi = true\n',
                                               options=('--no-finish-on-wfi',)), 0)
                self.assertFalse(any('FINISH_ON_WFI' in arg for arg in self.commands[-1]))

    def test_report_requires_the_declared_marker_and_writes_declared_rows(self):
        runner = ('[runner.report]\nrequired_text = "RESULT_DONE"\n'
                  'line_prefix = "RESULT_"\ntitle = "Fixture results"\n')
        self.assertEqual(self.simulate('fixture_tb', runner=runner, output='RESULT_ROW\nRESULT_DONE\n'), 0)
        report = self.root / 'verilator-fixture_tb' / 'REPORT.md'
        self.assertIn('# Fixture results', report.read_text())
        self.assertIn('RESULT_ROW', report.read_text())
        self.assertEqual(self.simulate('fixture_tb', runner=runner, output='RESULT_ROW\n'), 1)

    def test_host_timeout_applies_to_each_stage(self):
        for simulator in ('verilator', 'xsim'):
            self.timeouts = []
            self.assertEqual(self.simulate('system_tb', simulator=simulator,
                                           options=('--timeout', '600')), 0)
            self.assertTrue(self.timeouts)
            self.assertEqual(set(self.timeouts), {600})

    def test_host_timeout_rejects_nonpositive_values(self):
        with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as raised:
            self.simulate('system_tb', options=('--timeout', '0'))
        self.assertEqual(raised.exception.code, 2)

    def test_image_selects_program_mode_for_each_dual_mode_top(self):
        (self.root / 'custom_env.sv').touch()
        for simulator in ('verilator', 'xsim'):
            for top, kind in (('pipeline_fixture_tb', 'assembly'), ('system_tb', 'c')):
                runner = f'[runner]\nprogram = "{kind}"\nfinish_on_wfi = true\n'
                options = ()
                if kind == 'assembly':
                    runner += 'helpers = ["custom_env.sv"]\naccepts_latency = true\ncache_dump = true\n'
                    options = ('--latency', '7')
                for image in (False, True):
                    with self.subTest(simulator=simulator, top=top, image=image):
                        self.commands.clear()
                        self.assertEqual(self.simulate(top, image=image, simulator=simulator,
                                                       runner=runner, options=options), 0)
                        elaboration = self.commands[0 if simulator == 'verilator' else 1]
                        parameter = f'PROGRAM={int(image)}'
                        self.assertIn('-G' + parameter if simulator == 'verilator' else parameter, elaboration)
                        simulation = self.commands[-1]
                        self.assertEqual(any('IMAGE=' in arg for arg in simulation), image)
                        self.assertTrue(any('FINISH_ON_WFI' in arg for arg in simulation))
                        self.assertEqual(any('LATENCY=7' in arg for arg in simulation), image and bool(options))
                        self.assertEqual(any('CACHE_DUMP=' in arg for arg in simulation), image and bool(options))
                        self.assertEqual(any('custom_env.sv' in arg for arg in self.commands[0]), kind == 'assembly')

    def test_system_sources_follow_program_mode_and_core_for_each_simulator(self):
        for simulator in ('verilator', 'xsim'):
            for core in ('first_fixture', 'second_fixture'):
                for image in (False, True):
                    with self.subTest(simulator=simulator, core=core, image=image):
                        self.commands.clear()
                        self.assertEqual(self.simulate('system_tb', core=core, image=image,
                                                       simulator=simulator, runner='[runner]\nprogram = "c"\n'), 0)
                        compile_command = self.commands[0]
                        verification_include = ('-I' + str(ROOT / 'verification') if simulator == 'verilator'
                                                else str(ROOT / 'verification'))
                        self.assertEqual(verification_include in compile_command, image)

    def test_application_cases_compile_tracked_checks_with_generated_port_parameters(self):
        for simulator in ('verilator', 'xsim'):
            with self.subTest(simulator=simulator):
                self.commands.clear()
                with patch('scripts.sim_app.prepare_instance', return_value={'APP_OUTPUT_BITS': 12}) as bindings:
                    self.assertEqual(self.simulate('system_tb', simulator=simulator,
                                                   parameters=('CASE="application"',)), 0)
                command = self.commands[0]
                self.assertIn('+define+PRISM_SYSTEM_APP', command)
                # app_soc_instance.vh is generated into the case directory; Xsim's
                # first command is the Verilator preflight.
                self.assertIn('-I' + str(self.root / (simulator + '-system_tb')), command)
                self.assertIn('-GAPP_OUTPUT_BITS=12' if simulator == 'verilator' else
                              'APP_OUTPUT_BITS=12', self.commands[0 if simulator == 'verilator' else 2])
                bindings.assert_called_once()

    def test_cases_that_elaborate_alike_share_one_model_outside_their_case_directories(self):
        second = self.root / 'second'
        self.assertEqual(self.simulate('fixture_tb'), 0)
        self.assertEqual(self.simulate('fixture_tb', options=('--output', str(second))), 0)
        self.assertEqual(self.simulate('fixture_tb', parameters=('LAT=2',)), 0)
        compiles = [command for command in self.commands if '--binary' in command]
        models = [Path(command[command.index('--Mdir') + 1]) for command in compiles]
        self.assertEqual(models[0], models[1])
        self.assertNotEqual(models[0], models[2])
        self.assertTrue(models[0].is_relative_to(self.root / 'verify/models'))
        for command in compiles:
            self.assertNotIn('-I' + str(second), command)
            self.assertNotIn('-I' + str(self.root / 'verilator-fixture_tb'), command)
        self.assertTrue((second / 'simulate.log').is_file())
        self.assertTrue((models[0] / 'compile.log').is_file())

    def test_a_compile_log_error_fails_the_build_and_each_reuse_of_its_model(self):
        logs = []

        def compiled(command, log, *, inputs=(), timeout=900):
            if logs:
                return False
            log.parent.mkdir(parents=True, exist_ok=True)
            log.write_text('Error: reported by a build that exited with status 0\n')
            logs.append(log)
            return True

        for run in ('built', 'reused'):
            with self.subTest(run=run):
                self.assertEqual(self.simulate('fixture_tb', compiled=compiled), 1)
        self.assertEqual(len(logs), 1)

    def test_image_mode_overrides_a_conflicting_elaboration_parameter(self):
        self.assertEqual(self.simulate('fixture_tb', image=True, parameters=('PROGRAM=0',),
                                       runner='[runner]\nprogram = "assembly"\n'), 0)
        self.assertIn('-GPROGRAM=1', self.commands[0])
        self.assertNotIn('-GPROGRAM=0', self.commands[0])

    def test_coherent_system_case_uses_the_shared_image_handoff(self):
        for simulator in ('verilator', 'xsim'):
            with self.subTest(simulator=simulator):
                self.commands.clear()
                self.assertEqual(self.simulate('system_tb', image=True, simulator=simulator,
                                               parameters=('CASE="coherent_program"', 'RAM_LAT=7')), 0)
                elaboration = self.commands[0 if simulator == 'verilator' else 2]
                for parameter in ('PROGRAM=1', 'CASE="coherent_program"', 'RAM_LAT=7'):
                    self.assertIn('-G' + parameter if simulator == 'verilator' else parameter, elaboration)
                # The loader ROM path is per layout, so coherent cases share one model.
                self.assertIn(f'BOOT_ROM_INIT_FILE="{self.root / "verify/boot_rom_100mhz/boot_rom.mem"}"',
                              [argument.removeprefix('-G') for argument in elaboration])
                simulation = self.commands[-1]
                self.assertTrue(any('IMAGE=' in arg for arg in simulation))
                self.assertTrue(any('MAX_CYCLES=' in arg for arg in simulation))
                self.assertTrue(any('FINISH_ON_WFI' in arg for arg in simulation))

    def test_coherent_workload_writes_only_requested_traces(self):
        for simulator in ('verilator', 'xsim', 'questa'):
            for trace in (None, 'TRACE=retired.csv'):
                with self.subTest(simulator=simulator, trace=trace):
                    self.commands.clear()
                    self.assertEqual(self.simulate('system_tb', image=True, simulator=simulator,
                                                   parameters=('CASE="coherent_program"', 'CHECK_FIXTURE=0'),
                                                   options=('--plusarg', trace) if trace else ()), 0)
                    simulation = self.commands[-1]
                    traces = [arg.removeprefix('+') for arg in simulation if 'TRACE=' in arg]
                    self.assertEqual(traces, [trace] if trace else [])
                    self.assertTrue(any('DUMP=' in arg for arg in simulation))

    def test_multihart_workloads_exclude_the_fixed_pair_hierarchy(self):
        for simulator in ('verilator', 'xsim'):
            for fixture in (0, 1):
                with self.subTest(simulator=simulator, fixture=fixture):
                    self.commands.clear()
                    self.assertEqual(self.simulate('system_tb', image=True, simulator=simulator,
                                                   parameters=('CASE="coherent_program"',
                                                               f'CHECK_FIXTURE={fixture}')), 0)
                    definition = 'PRISM_SYSTEM_WORKLOAD'
                    self.assertEqual('+define+' + definition in self.commands[0], fixture == 0)
                    if simulator == 'xsim':
                        command = self.commands[1]
                        self.assertNotIn('+define+' + definition, command)
                        self.assertEqual(('-d', definition) in zip(command, command[1:]), fixture == 0)

    def test_xsim_preflight_and_case_parameter_keep_the_selected_program_mode(self):
        self.assertEqual(self.simulate('system_tb', simulator='xsim', parameters=('CASE="probe"',)), 0)
        self.assertIn('-GPROGRAM=0', self.commands[0])
        self.assertIn('-GCASE="probe"', self.commands[0])
        self.assertIn('PROGRAM=0', self.commands[2])
        self.assertIn('CASE="probe"', self.commands[2])


if __name__ == '__main__':
    unittest.main()
