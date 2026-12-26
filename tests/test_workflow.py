"""Check the verb/variable table, Make forwarding, per-verb validation and run records.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_workflow"""
from contextlib import contextmanager, nullcontext, redirect_stdout, redirect_stderr
import io
import json
import os
import shutil
from pathlib import Path
import re
import subprocess
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from scripts import workflow
from tests.soc_inputs import fixture_board, fixture_input, fixture_path

# HandlerTests replaces Action.run; the session test runs the original.
ACTION_RUN = workflow.Action.run

ROOT = workflow.ROOT
BASE = fixture_path('scalar')
SYSTEM = fixture_path('board')
PLATFORM = f'PLATFORM={fixture_board()}'


def quiet(function, *args, **kwargs):
    with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
        return function(*args, **kwargs)


class ParseTests(unittest.TestCase):
    """Accept each verb's own variables, from Make or the command line, and nothing else."""

    def test_cache_opt_requires_a_profiled_application_or_benchmark(self):
        for command in (['benchmark', str(BASE)], ['sim', str(BASE), f'APP={BASE}']):
            with self.assertRaisesRegex(ValueError, 'CACHE_OPT needs PROFILE'):
                workflow.parse([*command, 'CACHE_OPT=1'], {})
            _, _, values = workflow.parse([*command, 'CACHE_OPT=1', 'PROFILE=1'], {})
            self.assertTrue(values['CACHE_OPT'])
        with self.assertRaisesRegex(ValueError, 'APP'):
            workflow.parse(['sim', str(BASE), 'PROFILE=1', 'CACHE_OPT=1'], {})

    def test_make_assignments_and_direct_words_reach_the_same_values(self):
        environ = {'MAKELEVEL': '1', 'MAKEFLAGS': ' -j2 --jobserver-auth=3,4 -- BENCH=probe_tb.sv EXPECT=Hello\\ world'}
        verb, manifest, values = workflow.parse(['sim', str(BASE), f'APP={fixture_path("scalar")}', 'EXPECT=x'],
                                                {'MAKELEVEL': '1', 'MAKEFLAGS': ' -- TIMEOUT_MS=42'})
        self.assertEqual((verb, manifest), ('sim', BASE))
        self.assertEqual(values['TIMEOUT_MS'], 42)
        self.assertEqual(values['EXPECT'], 'x')
        self.assertEqual(workflow.make_assignments(environ), ['BENCH=probe_tb.sv', 'EXPECT=Hello world'])
        self.assertEqual(workflow.make_assignments({'MAKEFLAGS': ' -- BENCH=x'}), [])

    def test_make_assignments_preserve_quotes_dollars_and_backslashes(self):
        from scripts.build import artifacts
        flags = r""" -- EXPECT=it's\ done USER_CPPFLAGS=say\ "hi" USER_LDLIBS=$$cash USER_LDFLAGS=path\\name"""
        environ = {'MAKELEVEL': '1', 'MAKEFLAGS': flags}
        self.assertEqual(workflow.make_assignments(environ),
                         ["EXPECT=it's done", 'USER_CPPFLAGS=say "hi"', 'USER_LDLIBS=$cash',
                          r'USER_LDFLAGS=path\name'])
        with patch.dict(os.environ, environ):
            self.assertEqual(artifacts.verilator_environment()['MAKEFLAGS'],
                             r'-- USER_CPPFLAGS=say\ "hi" USER_LDLIBS=$$cash USER_LDFLAGS=path\\name')

    def test_whitespace_in_repository_or_store_path_is_rejected_at_startup(self):
        from scripts.build import artifacts
        for root, store in ((ROOT / 'with space', ROOT / 'build/store'),
                            (ROOT, ROOT / 'build/with space')):
            with self.subTest(root=root, store=store), patch.object(artifacts, 'ROOT', root), \
                    patch.dict(os.environ, PRISM_VERIFY_ROOT=str(store)), \
                    patch.object(workflow, 'dispatch') as dispatch, redirect_stderr(io.StringIO()) as errors:
                self.assertEqual(workflow.main(['help'], {}), 1)
                self.assertIn('Repository and verification store paths must not contain whitespace', errors.getvalue())
                dispatch.assert_not_called()
                with self.assertRaisesRegex(ValueError, 'must not contain whitespace'):
                    artifacts.store()

    def test_every_documented_variable_is_accepted(self):
        guide = (ROOT / 'docs/build-system.md').read_text()
        for section, accepted in (('Variables', set(workflow.VARIABLES)), ('Environment', workflow.ENVIRONMENT)):
            with self.subTest(section=section):
                table = re.search(rf'^## {section}\n(.*?)(?=^## )', guide, re.M | re.S)[1]
                names = {name for row in re.findall(r'^\| (`[^|]*) \|', table, re.M)
                         for name in re.findall(r'`([A-Z][A-Z0-9_]*)`', row)}
                self.assertTrue(names)
                self.assertEqual(names - accepted, set())

    def test_unknown_or_inapplicable_spellings_fail_before_any_tool(self):
        cases = ((['fpga', str(SYSTEM)], 'Unknown verb'),
                 (['syn', str(BASE)], 'Unknown verb'),
                 (['images', str(BASE)], 'Unknown verb'),
                 (['editor'], 'Unknown verb'),
                 (['sim', str(BASE), f'BENCH={fixture_path("scalar")}', 'SUITE=unit'], 'does not accept SUITE'),
                 (['sim', str(BASE), 'BOUNDARY=tile'], 'does not accept BOUNDARY'),
                 (['synth', str(BASE), 'SCOPE=tile'], 'does not accept SCOPE'),
                 (['sdk', str(BASE), f'config={fixture_path("scalar")}'], 'does not accept config'),
                 (['synth', str(BASE), 'ARGS=--implement'], 'does not accept ARGS'),
                 (['lint', str(BASE), 'OUTPUT=/tmp/x'], 'does not accept OUTPUT'),
                 (['sim', str(BASE), f'IMAGE={fixture_path("scalar")}'], 'IMAGE needs BENCH'),
                 (['sim', str(BASE), 'MAX_CYCLES=8'], 'manifest suite does not accept MAX_CYCLES'),
                 (['sim', str(BASE), 'CASE=program', 'EXPECT=x'], 'Set APP'),
                 (['sim', str(BASE), 'COVERS=part', 'BENCH=probe_tb'], 'COVERS does not accept BENCH'),
                 (['sim', str(BASE), 'COVERS=part', 'CASE=probe'], 'COVERS does not accept CASE'),
                 *((['sim', str(BASE), 'COVERS=part', f'{name}={BASE}'], f'COVERS does not accept {name}')
                   for name in ('PROGRAM', 'IMAGE', 'APP')),
                 (['sim', str(BASE), 'COVERS=part', 'MAX_CYCLES=8'], 'manifest suite does not accept MAX_CYCLES'),
                 (['sim', str(BASE), 'COVERS='], 'nonempty'),
                 (['gls', str(BASE), 'COVERS=part'], 'does not accept COVERS'),
                 (['sdk', str(BASE)], 'needs OUTPUT_DIR'),
                 (['sim'], 'needs a manifest'),
                 (['sdk'], 'needs a manifest'),
                 (['clean', str(BASE)], 'takes no manifest'),
                 (['lint', str(BASE), str(SYSTEM)], 'one manifest'),
                 (['synth', str(BASE), 'THREADS=9'], '1..8'),
                 (['gls', str(BASE), 'NETLIST=sdf'], 'functional, routed, timing'),
                 (['upload', str(BASE), 'PORT=x', 'MONITOR=yes'], '0 or 1'),
                 (['sim', str(BASE), 'BENCH=testbench/missing_file.sv'], 'does not exist'),
                 (['sim', str(BASE), f'BENCH={fixture_path("scalar")}', 'ARGS=--parameter LAT=7'], 'cannot set --parameter'),
                 (['benchmark', str(BASE), 'ARGS=--cpu-mhz 20'], 'cannot set --cpu-mhz'))
        for argv, message in cases:
            with self.subTest(argv=argv):
                with self.assertRaisesRegex(ValueError, message):
                    workflow.parse(argv, {})

    def test_leaf_scripts_reject_option_prefixes(self):
        # workflow.parse checks whole names, so a prefix such as --max-c must not reach --max-cycles.
        from scripts import run_sv_test
        errors = io.StringIO()
        with redirect_stderr(errors), self.assertRaises(SystemExit):
            run_sv_test.arguments(['bench.sv', '--max-c=99'])
        self.assertIn('unrecognized arguments: --max-c=99', errors.getvalue())

    def test_host_tool_assignments_are_accepted_on_every_verb(self):
        _, _, values = workflow.parse(['lint', str(BASE), 'VERILATOR=/opt/verilator', 'CROSS_COMPILE=x-'], {})
        self.assertEqual(values, {})
        # A direct invocation applies them to the tool environment, as Make's export does.
        with patch.dict(os.environ), redirect_stdout(io.StringIO()):
            self.assertEqual(workflow.main(['help', 'VERILATOR=/opt/verilator', 'CROSS_COMPILE=x-'], {}), 0)
            self.assertEqual((os.environ['VERILATOR'], os.environ['CROSS_COMPILE']), ('/opt/verilator', 'x-'))
            action = workflow.Action('help', None, {}, ROOT / 'build/unused')
            self.assertEqual(action.environment['VERILATOR'], '/opt/verilator')

    def test_jobs_is_validated_on_model_building_verbs_and_reaches_leaf_tools(self):
        self.assertEqual(workflow.parse(['sim', str(BASE), 'JOBS=6'], {})[2], {'JOBS': 6})
        self.assertEqual(workflow.parse(['benchmark', str(BASE), 'JOBS=3'], {})[2], {'JOBS': 3})
        for argv, message in ((['sim', str(BASE), 'JOBS=0'], 'positive integer'),
                              (['lint', str(BASE), 'JOBS=4'], 'does not accept JOBS'),
                              (['synth', str(BASE), 'JOBS=4'], 'does not accept JOBS')):
            with self.subTest(argv=argv), self.assertRaisesRegex(ValueError, message):
                workflow.parse(argv, {})
        with patch.dict(os.environ, {'JOBS': '99'}):
            self.assertEqual(workflow.Action('sim', BASE, {'JOBS': 6}, ROOT / 'build/unused').environment['JOBS'], '6')
            self.assertNotIn('JOBS', workflow.Action('sim', BASE, {}, ROOT / 'build/unused').environment)
        # In-process model builds read the validated value, never one inherited from the shell.
        with patch.dict(os.environ, {'JOBS': 'stray'}), patch.object(workflow, 'dispatch'):
            self.assertEqual(workflow.main(['sim', str(BASE), 'JOBS=5'], {}), 0)
            self.assertEqual(os.environ['JOBS'], '5')
            self.assertEqual(workflow.main(['sim', str(BASE)], {}), 0)
            self.assertNotIn('JOBS', os.environ)

    def test_manifest_kind_must_match_the_verb(self):
        for argv, message in ((['bitstream', str(BASE)], 'takes a system manifest'),
                              (['editor-sv', str(SYSTEM)], 'takes a soc manifest'),
                              (['lint', str(fixture_input('scalar', 'peripherals', 'gpio_a', 'component'))], 'is a component')):
            with self.subTest(argv=argv), patch.object(workflow, 'HANDLERS', {}):
                verb, manifest, values = workflow.parse(argv, {})
                with self.assertRaisesRegex(ValueError, message):
                    workflow.dispatch(verb, manifest, values)


class HandlerTests(unittest.TestCase):
    """Map validated variables onto each verb's leaf tool without running tools."""

    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix='prism-workflow-')
        self.addCleanup(directory.cleanup)
        self.output = Path(directory.name) / 'output'
        self.architecture = str(workflow.platform_defaults(fixture_board())['architecture'].path)
        self.commands = []
        # Slack each implementation attempt reports, by strategy; 1.0 when unlisted.
        self.slack = {}
        runner = patch.object(workflow.Action, 'run', autospec=True, side_effect=self.tool)
        runner.start()
        self.addCleanup(runner.stop)
        session = patch('scripts.build.artifacts.session', return_value=nullcontext())
        session.start()
        self.addCleanup(session.stop)

    def tool(self, action, command, **options):
        """Record the command; for a logged Vivado run, write what synthesis or an attempt writes."""
        command = list(map(str, command))
        self.commands.append((command, options))
        if 'log' not in options:
            return None
        directory = Path(options['cwd'])
        if command[1:2] == ['synth']:
            # placebo synth writes its netlist and ends its log with a line of resource counts.
            Path(command[command.index('--output') + 1]).write_text(' '.join(command))
            Path(options['log']).write_text('{"luts": 12, "ffs": 34, "carry4": 0}\n')
        elif any(word.endswith('synthesize.tcl') for word in command):
            # The netlist differs with the synthesis command, as a GOAL change makes it.
            (directory / 'post_synth.dcp').write_text(' '.join(command))
            (directory / 'summary.txt').write_text('synthesis estimate\n')
        else:
            strategy = command[-1]
            name = Path(strategy).read_text().split('set prism_strategy ')[1].split()[0]
            slack = self.slack.get(name, 1.0)
            (directory / 'timing.json').write_text(json.dumps(
                {'strategy': name, 'setup': slack, 'hold': 0.1, 'internal_setup': slack, 'internal_hold': 0.1}))
            (directory / 'post_route.dcp').write_bytes(b'routed')
            (directory / 'summary.txt').write_text(f'routed result {name}\n')
        return 0, ''

    def invoke(self, *argv):
        verb, manifest, values = workflow.parse([*argv, f'OUTPUT={self.output}'] if 'OUTPUT' in
                                                workflow.VERBS[argv[0]].variables else list(argv), {})
        quiet(workflow.dispatch, verb, manifest, values)
        return self.commands

    def test_unfiltered_sim_dispatches_each_manifest_suite(self):
        from scripts.build import component_tests, system_tests
        cases = ((component_tests, 'run_component', fixture_input('scalar', 'components', 'ram')),
                 (component_tests, 'run_soc', BASE),
                 (system_tests, 'run', SYSTEM))
        for module, runner, manifest in cases:
            with self.subTest(manifest=manifest), patch.object(module, runner) as run:
                self.invoke('sim', str(manifest))
                run.assert_called_once()
                argument = run.call_args.args[0]
                self.assertEqual(getattr(argument, 'config_path', argument), manifest)

    def test_covers_runs_the_soc_suite_in_its_output_and_rejects_other_manifests(self):
        from scripts.build import component_tests
        outputs = []
        for arguments, covers in (((), None), (('COVERS=part',), 'part')):
            with self.subTest(arguments=arguments), patch.object(component_tests, 'run_soc') as run:
                self.invoke('sim', str(BASE), *arguments)
                run.assert_called_once()
                self.assertEqual(run.call_args.kwargs, {'covers': covers})
                outputs.append(run.call_args.args[1].output)
        self.assertEqual(outputs[0], outputs[1])
        for manifest in (SYSTEM, fixture_input('scalar', 'components', 'ram')):
            with self.subTest(manifest=manifest), self.assertRaisesRegex(ValueError, 'COVERS.* use a SoC manifest'):
                self.invoke('sim', str(manifest), 'COVERS=part')

    def test_suites_resolve_and_use_their_layouts_inside_the_store_session(self):
        from scripts.build import component_tests, system_tests
        held = []
        events = []

        @contextmanager
        def session(outputs=()):
            held.append(outputs)
            try:
                yield
            finally:
                held.pop()

        resolve = workflow.soc_layout

        def layout(*args, **kwargs):
            events.append(('layout', bool(held)))
            return resolve(*args, **kwargs)

        # A system suite resolves its SoC layouts inside system_tests.run.
        for module, runner, manifest, expected in ((component_tests, 'run_soc', BASE, ['layout', 'run']),
                                                   (system_tests, 'run', SYSTEM, ['run'])):
            events.clear()
            with self.subTest(manifest=manifest), \
                    patch('scripts.build.artifacts.session', side_effect=session), \
                    patch.object(workflow, 'soc_layout', side_effect=layout), \
                    patch.object(module, runner,
                                 side_effect=lambda *args, **kwargs: events.append(('run', bool(held)))):
                self.invoke('sim', str(manifest))
                self.assertEqual(events, [(event, True) for event in expected])
                self.assertEqual(held, [])

    def test_suite_summary_repeats_skips_and_counts_inventory_warnings(self):
        from scripts.build import component_tests, test_inventory
        skip = 'SKIP probe: optional tool unavailable'
        warning = 'WARN no dedicated bench for module probe'

        def inventory(*args):
            print(warning)
            print('WARN inventory: 1 warning(s)')
            return [warning]

        with patch.object(component_tests, 'missing', return_value=[]), \
                patch.object(component_tests, 'run_tile_benches', side_effect=lambda *args: print(skip)), \
                patch.object(component_tests, 'run_bench'), \
                patch.object(component_tests, 'run_runners', return_value=[]), \
                patch.object(component_tests, 'integration_targets', return_value=[]), \
                patch.object(test_inventory, 'report', side_effect=inventory), redirect_stdout(io.StringIO()) as output:
            workflow.dispatch('sim', BASE, {'OUTPUT': self.output})
        lines = output.getvalue().splitlines()
        self.assertEqual(lines.count(skip), 2)
        self.assertEqual(lines[-3:], ['Summary: 1 skipped, 1 coverage warnings', skip, f'PASS sim {BASE}'])

    def test_component_suite_counts_runner_skipped_for_a_missing_prerequisite(self):
        root = self.output.parent
        manifest = root / 'component.toml'
        manifest.write_text('[entrypoints.probe]\ntop = "probe"\nfiles = ["probe.sv"]\n\n'
                            '[[test_runners]]\nscript = "check.py"\narguments = ["ready"]\n\n'
                            '[[test_runners]]\nscript = "check.py"\narguments = ["optional"]\nrequires = ["vivado"]\n')
        (root / 'probe.sv').write_text('module probe; endmodule\n')
        (root / 'check.py').write_text('raise SystemExit(0)\n')
        skip = 'SKIP check.py optional: needs vivado (put Vivado on PATH)'
        with patch.dict(os.environ, VIVADO=str(root / 'absent-vivado')), \
                redirect_stdout(io.StringIO()) as output:
            workflow.dispatch('sim', manifest, {'OUTPUT': self.output})
        lines = output.getvalue().splitlines()
        self.assertIn('PASS check.py ready', lines)
        self.assertNotIn('PASS check.py optional', lines)
        self.assertEqual(lines[-3:], ['Summary: 1 skipped, 0 coverage warnings', skip, f'PASS sim {manifest}'])
        self.assertEqual([command for command, _ in self.commands if 'optional' in command], [])

    def test_suite_summary_counts_in_bench_skip_lines_from_logs_and_stdout(self):
        from scripts.build import artifacts, component_tests
        from types import SimpleNamespace
        root = self.output.parent
        manifest = root / 'component.toml'
        manifest.write_text('test_dirs = ["."]\nunit_tests = ["probe_tb"]\n'
                            '[entrypoints.probe]\ntop = "probe"\nfiles = ["probe.sv"]\n')
        (root / 'probe.sv').write_text('module probe; endmodule\n')
        (root / 'probe_tb.sv').write_text('module probe_tb; endmodule\n')

        def write_log(command, log, **options):
            log.parent.mkdir(parents=True, exist_ok=True)
            log.write_text('SKIP: window: RAM holds fewer than 16 strides\n'
                           'PASS: probe_tb ran ok; skipped window\n')

        def emit_stdout_skip(*args, **kwargs):
            print('SKIP: subcase: feature is not built')
            return []

        budget = SimpleNamespace(bind=lambda path, **options: path)
        with patch.object(component_tests, 'missing', return_value=[]), \
                patch.object(artifacts, 'session', return_value=nullcontext(budget)), \
                patch.object(component_tests, 'compile_bench', side_effect=lambda *a, **k: a[2] / 'simulate'), \
                patch.object(artifacts, 'execute', side_effect=write_log), \
                patch.object(component_tests, 'run_runners', side_effect=emit_stdout_skip), \
                redirect_stdout(io.StringIO()) as output:
            workflow.dispatch('sim', manifest, {'OUTPUT': self.output})
        lines = output.getvalue().splitlines()
        self.assertEqual(lines[-4:], [
            'Summary: 2 skipped, 0 coverage warnings',
            'SKIP window: RAM holds fewer than 16 strides',
            'SKIP subcase: feature is not built',
            f'PASS sim {manifest}',
        ])

    def program_benches(self):
        from scripts.build.bench_cases import default_program_bench
        from scripts.build.objects import simulation_bench
        layout = workflow.soc_layout(BASE)
        default = default_program_bench(layout, Path('fixture.S'))
        alternatives = [simulation_bench(name, layout) for name in layout.core['unit_tests']]
        other = next(bench for bench in alternatives
                     if bench.runner.get('program') == 'assembly' and bench.source != default.source)
        return default, other

    def test_program_mode_uses_the_program_runner_and_expected_default_bench(self):
        default, other = self.program_benches()
        cases = (('benchmarks/binary_search.c', None, 'system_tb', 'program'),
                 ('verification/programs/single_core/test_alu_fwd.asm', None, default.top, ''),
                 ('verification/programs/single_core/test_alu_fwd.asm', other.source, other.top, ''))
        for program, bench, top, mode in cases:
            arguments = [f'PROGRAM={program}', 'MAX_CYCLES=50000', 'MAX_INSTRUCTIONS=25000']
            if bench is not None:
                arguments.append(f'BENCH={bench}')
            with self.subTest(program=program, bench=bench), patch('scripts.build.bench_cases.run_case') as run:
                self.invoke('sim', str(BASE), *arguments)
                run.assert_called_once()
                selected, case, layout, _ = run.call_args.args
                self.assertEqual((selected.top, case['case'], layout.config_path), (top, mode, BASE))
                self.assertEqual(case['programs'], [{'name': 'program', 'source': ROOT / program, 'reference': True}])
                self.assertEqual(case['max_instructions'], 25000)
                self.assertEqual(run.call_args.kwargs['max_cycles'], 50000)

    def test_program_description_controls_native_latency(self):
        selected, _ = self.program_benches()
        description = self.output.parent / 'bench.toml'
        description.write_text(f'source = "{selected.source}"\nmemory_latency = 3\n')
        with patch('scripts.build.bench_cases.run_case') as run:
            self.invoke('sim', str(BASE), f'BENCH={description}', 'PROGRAM=verification/programs/single_core/test_alu_fwd.asm')
        self.assertEqual(run.call_args.args[0].memory_latency, 3)
        self.assertEqual(run.call_args.args[0].runner, selected.runner)

    def test_ram_linked_program_rejects_the_cpp_file_suffix(self):
        source = self.output.parent / 'workload.C'
        source.touch()
        for bench in ((), ('BENCH=system_tb',)):
            with self.subTest(bench=bench), self.assertRaisesRegex(ValueError, 'RAM-linked'):
                self.invoke('sim', str(BASE), *bench, f'PROGRAM={source}')

    def test_case_search_handles_unique_ambiguous_missing_and_expanded_records(self):
        default, other = self.program_benches()
        expanded = next(case for case in default.cases if '/' in case['name']
                        and 'memory_latency' in case and case in other.cases)
        from scripts.build import bench_cases, objects
        from scripts.build.layout import Layout
        selected = Layout(BASE)
        integration = objects.bench(ROOT / 'testbench/soc/system_tb.toml', selected)
        unique = next(case['name'] for case in bench_cases.available(integration, selected)
                      if case.get('programs') and '/' not in case['name'])
        with patch('scripts.build.bench_cases.run_case') as run:
            self.invoke('sim', str(BASE), f'CASE={unique}')
            self.assertEqual((run.call_args.args[0].top, run.call_args.args[1]['name']), (integration.top, unique))
            run.reset_mock()
            with self.assertRaisesRegex(ValueError, 'ambiguous'):
                self.invoke('sim', str(BASE), f'CASE={expanded["name"]}')
            with self.assertRaisesRegex(ValueError, 'no applicable CASE=missing'):
                self.invoke('sim', str(BASE), 'CASE=missing')
            run.assert_not_called()
            self.invoke('sim', str(BASE), f'BENCH={default.source}', f'CASE={expanded["name"]}')
            run.assert_called_once()
            self.assertEqual(run.call_args.args[1]['name'], expanded['name'])
            self.assertEqual(run.call_args.args[1]['memory_latency'], expanded['memory_latency'])

    def test_bench_runs_every_applicable_record_and_can_select_one(self):
        from scripts.build.component_tests import find_bench
        from scripts.build.components import Components
        from scripts.build.objects import simulation_bench
        manifest = fixture_input('scalar', 'components', 'ram')
        components = Components()
        name = components.load(manifest)['unit_tests'][0]
        selected = simulation_bench(find_bench(components, manifest, name), None)
        alternative = next(case for case in selected.cases if 'memory' in case)
        with patch('scripts.build.component_tests._run_bench') as run:
            self.invoke('sim', str(BASE), f'BENCH={name}')
            self.assertEqual([call.args[3].name for call in run.call_args_list],
                             [case['name'] for case in selected.cases])
            run.reset_mock()
            self.invoke('sim', str(manifest), f'CASE={alternative["name"]}')
            run.assert_called_once()
            self.assertEqual(run.call_args.kwargs['memory'], alternative['memory'])

    def test_custom_bench_without_a_case_table_uses_its_default_run(self):
        source = self.output.parent / 'custom_tb.sv'
        source.write_text('module custom_tb #(parameter LAT = 1); endmodule\n')
        description = self.output.parent / 'bench.toml'
        description.write_text(f'source = "{source}"\n[parameters]\nLAT = 7\n')
        command = self.invoke('sim', str(BASE), f'BENCH={description}', 'ARGS=--finish-on-wfi')[-1][0]
        self.assertEqual(command[command.index('--top') + 1], 'custom_tb')
        self.assertIn('LAT=7', command)
        self.assertEqual(command[-1], '--finish-on-wfi')

    def test_case_input_builds_and_simulation_share_a_protected_output_session(self):
        description = self.output.parent / 'case.toml'
        description.write_text(f'source = "{ROOT / "testbench/soc/system_tb.sv"}"\n'
                               '[[cases]]\nname = "program"\n')
        def inspect(selected, case, layout, output, *, action, **options):
            self.assertEqual(action.environment['PRISM_VERIFY_SESSION'], 'case-session')
            self.assertEqual(action.environment['TMPDIR'], 'case-temp')
        with patch('scripts.build.artifacts.session', return_value=nullcontext()) as session, \
                patch.dict(os.environ, PRISM_VERIFY_SESSION='case-session', TMPDIR='case-temp'), \
                patch('scripts.build.bench_cases.run_case', side_effect=inspect):
            self.invoke('sim', str(BASE), f'BENCH={description}')
        self.assertEqual(session.call_args.args[0], [self.output])

    def test_system_selection_passes_session_environment_to_child_tools(self):
        @contextmanager
        def session(outputs):
            self.assertEqual(outputs, [self.output])
            with patch.dict(os.environ, PRISM_VERIFY_SESSION='system-session', TMPDIR='system-temp'):
                yield

        def inspect(manifest, output, action, values):
            with patch('scripts.workflow.subprocess.run') as child, redirect_stdout(io.StringIO()):
                ACTION_RUN(action, ['child'])
            environment = child.call_args.kwargs['env']
            self.assertEqual(environment['PRISM_VERIFY_SESSION'], 'system-session')
            self.assertEqual(environment['TMPDIR'], 'system-temp')

        with patch.dict(os.environ, clear=False), \
                patch('scripts.build.artifacts.session', side_effect=session), \
                patch('scripts.build.system_tests.run_selection', side_effect=inspect) as run:
            os.environ.pop('PRISM_VERIFY_SESSION', None)
            os.environ.pop('TMPDIR', None)
            self.invoke('sim', str(SYSTEM), 'BENCH=probe_tb')
            run.assert_called_once()

    def test_check_rejects_a_busy_explicit_output_before_generating_inputs(self):
        for kind, manifest, generator in (('soc', BASE, 'scripts.workflow.soc_layout'),
                                           ('system', SYSTEM, 'scripts.build.system.SystemLayout')):
            with self.subTest(kind=kind), patch(generator) as generate, redirect_stdout(io.StringIO()):
                with workflow.Action('synth', manifest, {}, self.output):
                    with self.assertRaisesRegex(ValueError, 'Another action is using'):
                        self.invoke('check', str(manifest))
                    generate.assert_not_called()

    def test_check_requires_what_the_boot_service_needs_from_the_core(self):
        layout = workflow.soc_layout(BASE)
        with patch('scripts.workflow.soc_layout', return_value=layout):
            self.invoke('check', str(BASE))
            layout.core['capabilities']['validated_execution_contracts'] = []
            with self.assertRaisesRegex(ValueError, 'validated RAM code-loading'):
                self.invoke('check', str(BASE))
            layout.boot_service = None
            self.invoke('check', str(BASE))

    def test_directed_tile_bench_rejects_a_program_before_building_it(self):
        source = self.output.parent / 'fixture_tb.sv'
        source.write_text('module fixture_tb; endmodule\n')
        with self.assertRaisesRegex(ValueError, 'takes no PROGRAM'):
            self.invoke('sim', str(BASE), f'BENCH={source}',
                        'PROGRAM=verification/programs/wfi_finish.asm')
        self.assertEqual(self.commands, [])

    def test_lint_elaborates_a_bench_description_top_with_its_parameters(self):
        source = self.output.parent / 'renamed.sv'
        source.write_text('module chosen_tb #(parameter int LAT = 2); endmodule\n')
        description = self.output.parent / 'lint.toml'
        description.write_text(f'source = "{source}"\ntop = "chosen_tb"\n[parameters]\nLAT = 7\n')
        command, options = self.invoke('lint', str(BASE), f'BENCH={description}')[-1]
        self.assertEqual(command[command.index('--top-module') + 1], 'chosen_tb')
        self.assertIn('-GLAT=7', command)
        self.assertEqual(command[-1], str(source))
        self.assertEqual(options['cwd'], ROOT)

    def test_prepared_image_runs_without_building_source_or_running_spike(self):
        for name in (*(bench.top for bench in self.program_benches()), 'system_tb'):
            with self.subTest(top=name):
                self.commands.clear()
                command = self.invoke('sim', str(BASE), f'BENCH={name}.sv',
                                      f'IMAGE={fixture_path("scalar")}')[-1][0]
                self.assertEqual(len(self.commands), 1)
                self.assertEqual(command[command.index('--top') + 1], name)
                self.assertEqual(command[command.index('--image') + 1], str(BASE))

    def test_soc_synthesis_uses_boundary_and_the_soc_analysis_clock(self):
        command, options = self.invoke('synth', str(BASE), PLATFORM, 'BOUNDARY=tile', 'THREADS=2')[-1]
        clock = workflow.soc_layout(BASE).config['target_clock_mhz']
        self.assertEqual(command[-6:], [workflow.platform_part(fixture_board()), str(clock), '2', str(self.output), 'tile',
                                        self.architecture])
        self.assertEqual(options['cwd'], self.output)
        verb, manifest, values = workflow.parse(['route', str(BASE), PLATFORM, f'OUTPUT={self.output}'], {})
        with redirect_stdout(io.StringIO()) as printed:
            workflow.dispatch(verb, manifest, values)
        commands = self.commands
        self.assertIn('routed result default', printed.getvalue())
        self.assertNotIn('synthesis estimate', printed.getvalue())
        self.assertEqual(commands[-2][0][-2:], ['soc', self.architecture])
        self.assertIn(str(ROOT / 'scripts/vivado/implement_checkpoint.tcl'), commands[-1][0])
        self.assertEqual(commands[-1][0][-4:-1], [str(self.output / 'post_synth.dcp'),
                                                   str(self.output / 'implementation/attempts/default'), '4'])
        with self.assertRaisesRegex(ValueError, 'core, tile, cpu, soc'):
            self.invoke('synth', str(BASE), PLATFORM, 'BOUNDARY=all')

    def test_route_reuses_an_unchanged_synthesis_and_goal_changes_it(self):
        self.invoke('synth', str(BASE), PLATFORM)
        self.invoke('route', str(BASE), PLATFORM)
        synthesized = [command for command, _ in self.commands if command[-2:] == ['soc', self.architecture]]
        self.assertEqual(len(synthesized), 1)
        self.invoke('route', str(BASE), PLATFORM, 'GOAL=area')
        command = self.commands[-2][0]
        self.assertEqual(command[-4:], ['soc', self.architecture, '-directive', 'AreaOptimized_high'])
        with self.assertRaisesRegex(ValueError, 'GOAL: expected one of fmax, area'):
            self.invoke('synth', str(BASE), PLATFORM, 'GOAL=power')

    def test_openxc7_tool_selections_are_host_tool_assignments(self):
        tools = {'YOSYS': '/opt/yosys', 'NEXTPNR_XILINX': '/opt/nextpnr-xilinx', 'FASM2FRAMES': '/opt/fasm2frames',
                 'XC7FRAMES2BIT': '/opt/xc7frames2bit', 'OPENXC7_CHIPDB': '/data/part.bin',
                 'OPENXC7_DB_ROOT': '/data/prjxray-db'}
        argv = ['check', str(SYSTEM), 'TOOLCHAIN=openxc7', *(f'{key}={value}' for key, value in tools.items())]
        _, _, values = workflow.parse(argv, {})
        self.assertEqual(values, {'TOOLCHAIN': 'openxc7'})
        self.assertEqual(workflow.host_tools(argv), tools)
        # Host tool selections apply to every verb, including those without TOOLCHAIN.
        self.assertEqual(workflow.parse(['lint', str(SYSTEM), 'YOSYS=/opt/yosys'], {})[2], {})
        self.assertIn('nextpnr-xilinx', workflow.help_text())

    @patch.dict(os.environ, {'PLACEBO': 'placebo', 'PLACEBO_FRONTEND': 'slang'})
    def test_soc_synthesis_with_placebo_writes_a_design_file_and_reuses_the_netlist(self):
        self.invoke('synth', str(BASE), PLATFORM, 'TOOLCHAIN=placebo', 'BOUNDARY=tile')
        command, options = self.commands[-1]
        self.assertEqual(command[:4], ['placebo', 'synth', '--design', str(self.output / 'design.toml')])
        self.assertEqual(command[4:], ['--output', str(self.output / 'post_synth.v'), '--frontend', 'slang'])
        self.assertEqual(options['cwd'], self.output)
        design = (self.output / 'design.toml').read_text()
        self.assertIn('schema_version = 1', design)
        self.assertIn(f'part = "{workflow.platform_part(fixture_board())}"', design)
        self.assertIn('defines = ["SYNTHESIS"]', design)
        self.assertNotIn('constraints', design)
        self.assertEqual(json.loads((self.output / 'utilization.json').read_text())['luts'], 12)
        self.invoke('synth', str(BASE), PLATFORM, 'TOOLCHAIN=placebo', 'BOUNDARY=tile')
        self.assertEqual(len(self.commands), 1)
        with self.assertRaisesRegex(ValueError, 'GOAL=area is unavailable with this toolchain'):
            self.invoke('synth', str(BASE), PLATFORM, 'TOOLCHAIN=placebo', 'GOAL=area')
        with patch.dict(os.environ, {'PLACEBO_FRONTEND': 'other'}), \
                self.assertRaisesRegex(ValueError, 'PLACEBO_FRONTEND must be yosys or slang'):
            self.invoke('synth', str(BASE), PLATFORM, 'TOOLCHAIN=placebo')

    def test_effort_tries_strategies_in_order_until_one_meets_timing(self):
        def strategies():
            return [Path(command[-1]).parent.name for command, _ in self.commands
                    if any(word.endswith('implement_checkpoint.tcl') for word in command)]
        self.slack = {'default': -0.2, 'explore': 0.05}
        self.invoke('route', str(BASE), PLATFORM, 'EFFORT=max')
        self.assertEqual(strategies(), ['default', 'explore'])
        record = json.loads((self.output / 'implementation/effort.json').read_text())
        self.assertEqual(record['kept'], 'explore')
        self.assertEqual((self.output / 'implementation/summary.txt').read_text(), 'routed result explore\n')
        # Rerunning with unchanged inputs reuses both attempts; a changed
        # synthesized checkpoint routes again.
        self.invoke('route', str(BASE), PLATFORM, 'EFFORT=max')
        self.assertEqual(strategies(), ['default', 'explore'])
        self.invoke('route', str(BASE), PLATFORM, 'EFFORT=max', 'GOAL=area')
        self.assertEqual(strategies(), ['default', 'explore'] * 2)

    def test_benchmark_leaf_args(self):
        command, _ = self.invoke('benchmark', str(BASE), 'ARGS=--counters')[-1]
        self.assertNotIn('--threads', command)
        self.assertNotIn('--cpu-mhz', command)
        self.assertNotIn('--part', command)
        self.assertEqual(command[-1], '--counters')

    def test_benchmark_rejects_external_memory_soc(self):
        layout = SimpleNamespace(config_path=BASE, external_memory=True)
        with patch.object(workflow, 'soc_layout', return_value=layout):
            with self.assertRaisesRegex(ValueError, 'requires on-chip RAM'):
                self.invoke('benchmark', str(BASE))

    @patch.dict(os.environ)
    def test_gls_uses_suite_and_selectors_at_the_analysis_clock(self):
        from scripts import gate_level
        with patch.object(gate_level, 'run', return_value=[{'scope': 'soc', 'status': 'passed'}]) as run:
            self.invoke('gls', str(BASE), PLATFORM)
            self.assertIsNone(run.call_args.args[1])
            self.assertEqual(run.call_args.kwargs['part'], workflow.platform_part(fixture_board()))
            self.assertEqual(run.call_args.kwargs['cpu_mhz'], workflow.soc_layout(BASE).config['target_clock_mhz'])
            self.assertEqual(run.call_args.kwargs['mode'], 'timing')
            self.assertEqual((run.call_args.kwargs['goal'], run.call_args.kwargs['effort']), ('fmax', 'high'))
            self.invoke('gls', str(BASE), PLATFORM, 'BOUNDARY=tile', 'NETLIST=routed', 'CYCLES=100')
            self.assertEqual(run.call_args.args[1], 'tile')
            self.assertEqual((run.call_args.kwargs['mode'], run.call_args.kwargs['cycles']), ('routed', 100))
            selected, _ = self.program_benches()
            self.invoke('gls', str(BASE), PLATFORM, f'BENCH={selected.source}', 'CASE=fixture_case')
            self.assertEqual(run.call_args.kwargs['bench'], selected.source)
            self.assertEqual(run.call_args.kwargs['case_name'], 'fixture_case')
            self.invoke('gls', str(BASE), PLATFORM, 'PROGRAM=benchmarks/binary_search.c')
            self.assertEqual(run.call_args.kwargs['program'], ROOT / 'benchmarks/binary_search.c')
            for argv, message in ((('BOUNDARY=cpu',), 'core, tile, soc'),
                                  (('BOUNDARY=soc', 'BENCH=system_tb'), 'choose BOUNDARY'),
                                  (('CASE=boot', 'PROGRAM=benchmarks/binary_search.c'), 'choose CASE or PROGRAM')):
                with self.subTest(argv=argv), self.assertRaisesRegex(ValueError, message):
                    self.invoke('gls', str(BASE), PLATFORM, *argv)
        with patch.object(gate_level, 'run', return_value=[{'scope': 'soc', 'status': 'failed'}]):
            with self.assertRaisesRegex(RuntimeError, 'soc failed'):
                self.invoke('gls', str(BASE), PLATFORM, 'BOUNDARY=soc')
        with patch.object(gate_level, 'run', return_value=[{'bench': 'system_tb', 'status': 'skipped', 'reason': 'no view'}]):
            self.invoke('gls', str(BASE), PLATFORM)
            with self.assertRaisesRegex(RuntimeError, 'skipped every requested case: no view'):
                self.invoke('gls', str(BASE), PLATFORM, 'BENCH=system_tb')
        with patch.object(gate_level, 'run', return_value=[
                {'bench': 'system_tb', 'case': 'a', 'status': 'passed'},
                {'bench': 'system_tb', 'case': 'b', 'status': 'skipped', 'reason': 'no view'}]):
            self.invoke('gls', str(BASE), PLATFORM, 'BENCH=system_tb')

    def test_fpga_verbs_require_platform_only_for_soc_manifests(self):
        for verb in ('synth', 'route', 'gls'):
            with self.subTest(verb=verb), self.assertRaisesRegex(ValueError, 'require PLATFORM'):
                self.invoke(verb, str(BASE))
        for verb in ('synth', 'route'):
            with self.subTest(verb=verb), self.assertRaisesRegex(ValueError, 'PLATFORM applies to SoC'):
                self.invoke(verb, str(SYSTEM), PLATFORM)

    def test_system_verbs_reject_soc_boundaries(self):
        with self.assertRaisesRegex(ValueError, 'BOUNDARY applies to SoC'):
            self.invoke('synth', str(SYSTEM), 'BOUNDARY=tile')


class GeneratedFileTests(unittest.TestCase):
    """Layout generation shares files with concurrent readers of the same build directory."""

    def test_a_changed_generated_file_is_replaced_whole(self):
        from scripts.build.layout import Layout
        with tempfile.TemporaryDirectory(prefix='prism-generated-') as directory:
            path = Path(directory) / 'header.vh'
            path.write_text('`define EARLIER 1\n')
            before = path.stat().st_ino
            with path.open() as reader:
                Layout._write_generated(None, path, '`define COMPLETE_NEW_TEXT 2\n')
                # A reader of the earlier file sees all of it.
                self.assertEqual(reader.read(), '`define EARLIER 1\n')
            self.assertEqual(path.read_text(), '`define COMPLETE_NEW_TEXT 2\n')
            self.assertNotEqual(path.stat().st_ino, before)
            self.assertEqual([entry.name for entry in Path(directory).iterdir()], ['header.vh'])


class ActionTests(unittest.TestCase):
    """Lock each output directory and record every action's outcome."""

    def test_records_status_and_rejects_concurrent_use(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / 'out'
            with redirect_stdout(io.StringIO()):
                with workflow.Action('lint', BASE, {}, output):
                    for verb, advice in (('lint', 'wait for it'), ('sim', 'wait for it or set OUTPUT')):
                        with self.subTest(verb=verb):
                            with self.assertRaises(ValueError) as rejected:
                                workflow.Action(verb, BASE, {}, output).__enter__()
                            self.assertEqual(str(rejected.exception),
                                             f'Another action is using {output}; {advice}')
                record = json.loads((output / 'run.json').read_text())
                self.assertEqual(record['status'], 'passed')
                with self.assertRaises(subprocess.CalledProcessError):
                    with workflow.Action('lint', BASE, {}, output) as action:
                        action.run(['false'])
            record = json.loads((output / 'run.json').read_text())
            self.assertEqual(record['status'], 'failed')
            self.assertEqual(record['commands'][0]['argv'], ['false'])

    def test_leaf_environment_drops_make_state_variables_and_outer_selection(self):
        inherited = {'MAKEFLAGS': ' -- BENCH=x', 'MAKELEVEL': '1', 'BENCH': '/outer', 'CONFIG': 'outer',
                     'PROGRAM': '/outer.c', 'CROSS_COMPILE': '/selected/riscv-'}
        with patch.dict(os.environ, inherited):
            action = workflow.Action('lint', BASE, {}, Path('/tmp/unused'))
        for key in ('MAKEFLAGS', 'MAKELEVEL', 'BENCH', 'CONFIG', 'PROGRAM'):
            self.assertNotIn(key, action.environment)
        self.assertEqual(action.environment['CROSS_COMPILE'], '/selected/riscv-')


@unittest.skipUnless(shutil.which('make') and shutil.which('verilator'), 'Make or Verilator unavailable')
class MakeTests(unittest.TestCase):
    """Drive the generic Makefile exactly as a reader does."""

    def make(self, *words):
        environment = {key: value for key, value in os.environ.items() if key not in workflow.MAKE_STATE}
        return subprocess.run(['make', '--no-print-directory', *words], cwd=ROOT, env=environment,
                              capture_output=True, text=True, timeout=600)

    def test_help_check_and_rejections(self):
        result = self.make()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('Usage: make <verb>', result.stdout)
        for words, message in ((('fpga', str(fixture_path('board'))), 'Unknown verb'),
                               (('sim', str(fixture_path('scalar')), 'BENCH=system_tb.sv', 'SUITE=unit'), 'does not accept SUITE'),
                               (('lint', 'configs/missing.toml'), 'does not exist'),
                               (('lint',), 'needs a manifest')):
            with self.subTest(words=words):
                result = self.make(*words)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)


class CleanTests(unittest.TestCase):
    """Check that cleanup follows project build rules and preserves source inputs."""

    @unittest.skipUnless(shutil.which("make"), "make is not on PATH")
    def test_clean_removes_application_output_through_project_rules(self):
        """Run the real example Makefiles' clean targets on a scratch tree."""
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for project in ("examples/standalone", "examples/gpio_leds"):
                (root / project).mkdir(parents=True)
                shutil.copy(workflow.ROOT / project / "Makefile", root / project / "Makefile")
                (root / project / "main.c").write_text("int main(void) { return 0; }\n")
                (root / project / "compile_commands.json").write_text("[]\n")
                (root / project / "build/generated").mkdir(parents=True)
                (root / project / "build/main.c.o").write_bytes(b"\0")
            pio = root / "examples/platformio"
            (pio / "src").mkdir(parents=True)
            shutil.copy(workflow.ROOT / "examples/platformio/platformio.ini", pio / "platformio.ini")
            (pio / "src/main.c").write_text("int main(void) { return 0; }\n")
            (pio / ".pio/build/prism").mkdir(parents=True)
            (pio / ".pio/build/prism/firmware.elf").write_bytes(b"\0")
            outside = Path(tempfile.mkdtemp())
            self.addCleanup(shutil.rmtree, outside)
            (outside / "keep.txt").write_text("outside the checkout\n")
            (root / "build").symlink_to(outside, target_is_directory=True)
            preserved = ("scripts/build/__init__.py", "scripts/build/layout.py", "notes/old/build/keep.o",
                         "thirdparty/ip/build/keep.v", "history/build/keep.txt", "source/build/keep.sv")
            for name in preserved:
                (root / name).parent.mkdir(parents=True, exist_ok=True)
                (root / name).write_text("source\n")
            (root / "scripts/build/__pycache__").mkdir()
            (root / "scripts/build/__pycache__/layout.cpython-312.pyc").write_bytes(b"\0")
            with patch.object(workflow, "ROOT", root), redirect_stdout(io.StringIO()):
                workflow.clean()
            for project in ("examples/standalone", "examples/gpio_leds"):
                self.assertFalse((root / project / "build").exists(), project)
                self.assertFalse((root / project / "compile_commands.json").exists(), project)
                self.assertTrue((root / project / "main.c").is_file(), project)
                self.assertTrue((root / project / "Makefile").is_file(), project)
            self.assertFalse((pio / ".pio").exists())
            self.assertTrue((pio / "src/main.c").is_file())
            self.assertTrue((pio / "platformio.ini").is_file())
            self.assertFalse((root / "build").exists())
            self.assertTrue((outside / "keep.txt").is_file())
            self.assertFalse((root / "scripts/build/__pycache__").exists())
            for name in preserved:
                self.assertTrue((root / name).is_file(), name)

    def test_clean_leaves_relocated_platformio_output_alone(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            pio = root / "examples/relocated"
            (pio / ".pio/build").mkdir(parents=True)
            (pio / "platformio.ini").write_text("[platformio]\nbuild_dir = elsewhere\n\n[env:prism]\n")
            with patch.object(workflow, "ROOT", root), redirect_stdout(io.StringIO()) as output:
                workflow.clean()
            self.assertTrue((pio / ".pio/build").is_dir())
            self.assertIn("relocates its build directory", output.getvalue())


if __name__ == "__main__":
    unittest.main()
