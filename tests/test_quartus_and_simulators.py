"""Verify Verilator/Xsim/Questa command generation and Quartus SoC synthesis dispatch.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_quartus_and_simulators
"""
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from scripts import workflow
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
