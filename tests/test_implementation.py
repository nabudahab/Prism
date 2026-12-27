"""Check the GOAL/EFFORT strategy tables, synthesis reuse, implementation attempts and their reuse.

A Python function stands in for the FPGA tool, writing the files each step writes.
Run: PYTHONPATH=.:verification python3 -m unittest tests.test_implementation"""
from contextlib import redirect_stdout
import hashlib
import io
import json
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from scripts.build import implementation
from scripts.build.memory_primitives import Undeclared
from scripts.build.toolchains import placebo, quartus


def quiet(function, *args, **kwargs):
    with redirect_stdout(io.StringIO()):
        return function(*args, **kwargs)


OPTIONS = """netlist = ["plain"]

[goal]
fmax = ["--speed"]

[strategy]
plain = []
deep = ["--depth", "5"]

[effort]
low = ["plain"]
medium = ["plain"]
high = ["plain", "deep"]
max = ["plain", "deep"]
"""


class TableTests(unittest.TestCase):
    """Verify Vivado and option strategy tables, effort ordering and table validation."""

    def test_strategy_file_sets_both_stages_for_tcl(self):
        fixture = {'strategy': {'probe': {'place': [['first', '-directive', 'Value'], ['second']],
                                          'route': [['third']]}}}
        with patch.object(implementation, 'table', return_value=fixture):
            text = implementation.strategy_tcl('probe')
        self.assertIn('set prism_place_steps {{first -directive Value} {second}}', text)
        self.assertIn('set prism_route_steps {{third}}', text)
        self.assertIn('set prism_strategy probe', text)

    def test_incomplete_or_unsafe_tables_are_rejected(self):
        original = implementation.TABLE.read_text()
        edits = (('[goal.area]\nsynth_design = ["-directive", "AreaOptimized_high"]\n', '', 'goal.area'),
                 ('max = ["default", "explore", "extratiming", "netdelay"]',
                  'max = ["default", "missing"]', 'unknown strategies missing'),
                 ('route = [["route_design"]]', 'route = [["route_design; exit"]]', 'strategy.default.route'),
                 ('low = ["quick"]\n', '', 'effort.low'))
        with tempfile.TemporaryDirectory() as directory:
            table = Path(directory) / 'strategies.toml'
            for anchor, replacement, message in edits:
                self.assertIn(anchor, original)
                with self.subTest(message=message), patch.object(implementation, 'TABLE', table):
                    table.write_text(original.replace(anchor, replacement))
                    with self.assertRaisesRegex(ValueError, message):
                        implementation.table()

    def test_option_tables_pass_command_options_as_json(self):
        with tempfile.TemporaryDirectory() as directory:
            table = Path(directory) / 'options.toml'
            table.write_text(OPTIONS)
            self.assertTrue(implementation.options_table(implementation.table(table)))
            self.assertFalse(implementation.options_table(implementation.table()))
            name, text = implementation.strategy_file('deep', table)
            self.assertEqual((name, json.loads(text)), ('strategy.json', {'strategy': 'deep',
                                                                          'options': ['--depth', '5']}))
            self.assertEqual(implementation.strategy_file('default')[0], 'strategy.tcl')
            self.assertEqual(implementation.synth_options('fmax', table), ['--speed'])
            with self.assertRaisesRegex(ValueError, 'GOAL=area is unavailable with this toolchain'):
                implementation.synth_options('area', table)
            for anchor, replacement, message in (('netlist = ["plain"]', 'netlist = ["deep"]', 'pass no options'),
                                                 ('netlist = ["plain"]', 'netlist = []', 'netlist'),
                                                 ('deep = ["--depth", "5"]', 'deep = ["--depth; exit"]',
                                                  'strategy.deep'),
                                                 ('fmax = ["--speed"]', 'fmax = "--speed"', 'goal')):
                with self.subTest(message=message):
                    table.write_text(OPTIONS.replace(anchor, replacement))
                    with self.assertRaisesRegex(ValueError, message):
                        implementation.table(table)


class SynthesisTests(unittest.TestCase):
    """Check checkpoint reuse and the classification of audit and tool failures."""

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name) / 'synth'
        self.runs = 0

    def run_tool(self, returncode=0, output='', checkpoint=True):
        def run(command, cwd, log):
            self.runs += 1
            if checkpoint:
                (cwd / 'post_synth.dcp').write_bytes(b'netlist')
            log.write_text(output)
            return returncode, output
        return run

    def test_same_key_reuses_the_checkpoint_and_another_key_reruns(self):
        record = quiet(implementation.synthesize, self.directory, ['vivado'], 'one', run=self.run_tool())
        self.assertFalse(record['reused'])
        record = quiet(implementation.synthesize, self.directory, ['vivado'], 'one', run=self.run_tool())
        self.assertTrue(record['reused'])
        quiet(implementation.synthesize, self.directory, ['vivado'], 'two', run=self.run_tool())
        self.assertEqual(self.runs, 2)
        # A missing checkpoint cannot be reused under a matching record.
        (self.directory / 'post_synth.dcp').unlink()
        quiet(implementation.synthesize, self.directory, ['vivado'], 'two', run=self.run_tool())
        self.assertEqual(self.runs, 3)

    def test_soc_synthesis_keys_cover_sources_selected_by_the_entry_point(self):
        entry = self.directory.parent / 'entry.sv'
        layout = SimpleNamespace(files=[], manifests=[], include_dirs=[], peripheral_hz=100_000_000,
                                 synthesis_sources=lambda hierarchy, architecture: [entry],
                                 synthesis_top=lambda hierarchy: 'entry')
        architecture = Undeclared('Fixture')
        backends = (
            (implementation, 'post_synth.dcp', {'cpu_mhz': 100, 'threads': 1, 'vivado': 'fixture-vivado'}),
            (quartus, quartus.SYNTHESIS_REPORT, {'cpu_mhz': 100, 'threads': 1, 'family': 'fixture_family',
                                                'environ': {'QUARTUS_SH': 'fixture-quartus-sh'}}),
            (placebo, 'post_synth.v', {'environ': {'PLACEBO': 'fixture-placebo'}}),
        )
        for backend, checkpoint, options in backends:
            def run(command, cwd, log):
                (cwd / checkpoint).write_text(entry.read_text())
                log.write_text('{"luts": 1, "ffs": 0, "carry4": 0}\n')
                return 0, ''

            with self.subTest(backend=backend.__name__):
                output = self.directory / backend.__name__.split('.')[-1]
                arguments = (layout, 'soc', output)
                settings = dict(part='fixture_part', architecture=architecture, goal='fmax', run=run, **options)
                entry.write_text("module entry; wire word = 1'b0; endmodule\n")
                first = quiet(backend.soc_synthesis, *arguments, **settings)
                self.assertFalse(first['reused'])
                self.assertTrue(quiet(backend.soc_synthesis, *arguments, **settings)['reused'])
                entry.write_text("module entry; wire word = 1'b1; endmodule\n")
                edited = quiet(backend.soc_synthesis, *arguments, **settings)
                self.assertFalse(edited['reused'])
                self.assertNotEqual(first['key'], edited['key'])
                self.assertEqual((output / checkpoint).read_text(), entry.read_text())

    def test_streamed_hash_matches_an_existing_build_key(self):
        self.directory.mkdir()
        source = self.directory / 'constraints.xdc'
        source.write_bytes(b'constraints')
        netlist = self.directory / 'post_synth.dcp'
        netlist.write_bytes(b'checkpoint' * 100_000)
        paths = [netlist, source, netlist]
        settings = {'tool': 'mock', 'threads': 2}
        expected = hashlib.sha256(json.dumps(settings, sort_keys=True).encode())
        for path in sorted(set(paths)):
            expected.update(str(path).encode())
            expected.update(path.read_bytes())
        self.assertEqual(implementation.digest(paths, settings), expected.hexdigest())

    def test_the_checkpoint_name_is_the_backend_netlist(self):
        record = quiet(implementation.synthesize, self.directory, ['tool'], 'one', run=self.run_tool(),
                       checkpoint='post_synth.dcp')
        self.assertFalse(record['reused'])
        with self.assertRaisesRegex(RuntimeError, 'did not produce'):
            quiet(implementation.synthesize, self.directory, ['tool'], 'one', run=self.run_tool(),
                  checkpoint='post_synth.edf')

    def test_audit_failure_is_recorded_and_other_failures_raise(self):
        category = 'reset release reaches CPU data inputs (reset_data_paths.rpt)'
        record = quiet(implementation.synthesize, self.directory, ['vivado'], 'key',
                       run=self.run_tool(1, f'Synthesis failed: {implementation.AUDIT_FAILURE}{category}\n'))
        self.assertTrue(record['audit_failure'].startswith(category + ' (see '), record['audit_failure'])
        self.assertEqual(record['audit_failure'],
                         quiet(implementation.synthesize, self.directory, ['vivado'], 'key',
                               run=self.run_tool())['audit_failure'])
        with self.assertRaisesRegex(RuntimeError, 'Synthesis failed'):
            quiet(implementation.synthesize, self.directory, ['vivado'], 'other', run=self.run_tool(1, 'crash'))
        # A run that reports success without a checkpoint leaves no stale one to reuse.
        with self.assertRaisesRegex(RuntimeError, 'did not produce'):
            quiet(implementation.synthesize, self.directory, ['vivado'], 'third',
                  run=self.run_tool(checkpoint=False))
        self.assertFalse((self.directory / 'synthesis.json').exists())


class ImplementTests(unittest.TestCase):
    """Exercise timing acceptance, attempt classification, attempt reuse and the kept attempt."""

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name) / 'implementation'
        self.checkpoint = Path(temporary.name) / 'post_synth.dcp'
        self.checkpoint.write_bytes(b'netlist')
        self.settings = {'tool': 'one'}
        self.attempted = []

    def implement(self, effort, results, criterion='internal', export=None):
        """results: strategy -> (returncode, timing[, notes]).

        timing is a dict for timing.json, a string written as it is, or None
        for no file. notes may hold 'no checkpoint' (no post_route.dcp) and
        'asserted' (the timing assertion writes its miss file), or 'place'
        (a placed checkpoint and report). export is passed to implement().
        """
        def command(target, strategy):
            return ['vivado', str(target), str(strategy)]

        def run(argv, cwd, log):
            name = Path(argv[2]).read_text().split('set prism_strategy ')[1].split()[0]
            self.attempted.append(name)
            returncode, timing, *notes = results[name]
            if timing is not None:
                (cwd / 'timing.json').write_text(timing if isinstance(timing, str) else json.dumps(timing))
            if 'no checkpoint' not in notes:
                (cwd / 'post_route.dcp').write_text(name)
            if 'place' in notes:
                (cwd / 'post_place.dcp').write_text(name)
                (cwd / 'timing_summary.rpt').write_text(name)
            if 'asserted' in notes:
                (cwd / implementation.MISSED).write_text('timing did not close')
            log.write_text('')
            return returncode, ''
        return quiet(implementation.implement, self.directory, effort, criterion, command, run=run,
                     inputs=[self.checkpoint], settings=self.settings, export=export)

    @staticmethod
    def timing(setup, hold=0.1):
        return {'setup': setup, 'hold': hold, 'internal_setup': setup, 'internal_hold': hold}

    def statuses(self):
        record = json.loads((self.directory / 'effort.json').read_text())
        return [(attempt['strategy'], attempt['status'], attempt['reused']) for attempt in record['attempts']]

    def test_one_strategy_runs_in_its_attempt_directory_and_is_linked(self):
        kept = self.implement('medium', {'default': (0, self.timing(-1.0))})
        self.assertEqual((kept['strategy'], kept['met'], kept['status']), ('default', False, 'misses timing'))
        self.assertEqual(kept['directory'], str(self.directory / 'attempts/default'))
        self.assertEqual((self.directory / 'post_route.dcp').read_text(), 'default')
        self.assertTrue((self.directory / 'post_route.dcp').samefile(
            self.directory / 'attempts/default/post_route.dcp'))

    def test_option_tables_route_named_strategies_to_a_backend_artifact(self):
        table = self.directory.parent / 'options.toml'
        table.write_text(OPTIONS)

        def command(target, strategy):
            return ['tool', str(target), str(strategy)]

        def run(argv, cwd, log):
            options = json.loads(Path(argv[2]).read_text())
            self.attempted.append((Path(argv[2]).name, options['strategy'], options['options']))
            setup = 0.2 if options['options'] else -0.2
            (cwd / 'timing.json').write_text(json.dumps(self.timing(setup)))
            (cwd / 'routed.bit').write_text(options['strategy'])
            log.write_text('')
            return 0, ''
        settings = dict(run=run, inputs=[self.checkpoint], settings=self.settings, strategies=table,
                        routed='routed.bit')
        kept = quiet(implementation.implement, self.directory, 'high', 'all', command, **settings)
        self.assertEqual(kept['strategy'], 'deep')
        self.assertEqual(self.attempted, [('strategy.json', 'plain', []), ('strategy.json', 'deep', ['--depth', '5'])])
        self.assertEqual((self.directory / 'routed.bit').read_text(), 'deep')
        self.assertFalse((self.directory / 'attempts/plain/routed.bit').exists())
        self.assertFalse((self.directory / 'post_route.dcp').exists())
        # names replaces the effort list; the pruned plain attempt routes again and is kept.
        kept = quiet(implementation.implement, self.directory, 'high', 'all', command, names=['plain'], **settings)
        self.assertEqual((kept['strategy'], kept['met']), ('plain', False))
        self.assertEqual(len(self.attempted), 3)
        self.assertEqual((self.directory / 'routed.bit').read_text(), 'plain')

    def test_publishing_copies_files_if_hardlinks_fail(self):
        with patch.object(implementation.os, 'link', side_effect=OSError('link unavailable')):
            self.implement('medium', {'default': (0, self.timing(0.1))})
        published = self.directory / 'post_route.dcp'
        self.assertEqual(published.read_text(), 'default')
        self.assertFalse(published.samefile(self.directory / 'attempts/default/post_route.dcp'))

    def test_first_attempt_that_meets_timing_ends_the_run(self):
        kept = self.implement('max', {'default': (0, self.timing(-0.3)), 'explore': (0, self.timing(0.0))})
        self.assertEqual(self.attempted, ['default', 'explore'])
        self.assertEqual(kept['strategy'], 'explore')
        self.assertEqual((self.directory / 'post_route.dcp').read_text(), 'explore')
        record = json.loads((self.directory / 'effort.json').read_text())
        self.assertEqual((record['effort'], record['kept'], len(record['attempts'])), ('max', 'explore', 2))

    def test_best_attempt_is_kept_when_none_meets_timing(self):
        kept = self.implement('max', {'default': (0, self.timing(-0.3)), 'explore': (0, self.timing(-0.1, -0.2)),
                                      'extratiming': (1, None), 'netdelay': (0, self.timing(-0.2))})
        self.assertEqual(self.attempted, ['default', 'explore', 'extratiming', 'netdelay'])
        # explore has the best setup slack but fails hold.
        self.assertEqual(kept['strategy'], 'netdelay')
        self.assertEqual((self.directory / 'post_route.dcp').read_text(), 'netdelay')

    def test_criterion_selects_register_or_all_path_slack(self):
        timing = {'setup': -0.5, 'hold': -0.1, 'internal_setup': 0.2, 'internal_hold': 0.1}
        self.assertTrue(implementation.met(timing, 'internal'))
        self.assertFalse(implementation.met(timing, 'all'))
        self.assertFalse(implementation.met({'setup': None, 'hold': 1.0}, 'all'))

    def test_every_attempt_failing_without_timing_raises(self):
        with self.assertRaisesRegex(RuntimeError, 'every attempt'):
            self.implement('high', {'default': (1, None), 'explore': (0, '{"setup": -0.1,')})

    def test_met_timing_with_a_tool_failure_or_no_checkpoint_does_not_pass(self):
        # Timing written before a later tool step failed, then a run that
        # exits 0 without its routed checkpoint: both continue to the next
        # strategy, and the first full pass is kept.
        kept = self.implement('max', {'default': (1, self.timing(0.2)),
                                      'explore': (0, self.timing(0.3), 'no checkpoint'),
                                      'extratiming': (0, self.timing(0.1))})
        self.assertEqual(self.attempted, ['default', 'explore', 'extratiming'])
        self.assertEqual((kept['strategy'], kept['status']), ('extratiming', 'passed'))
        self.assertEqual([status for _, status, _ in self.statuses()], ['tool failed', 'tool failed', 'passed'])

    def test_a_completed_miss_is_kept_over_a_failed_attempt_with_better_slack(self):
        kept = self.implement('high', {'default': (1, self.timing(-0.01), 'no checkpoint'),
                                       'explore': (0, self.timing(-0.1))})
        self.assertEqual((kept['strategy'], kept['status']), ('explore', 'misses timing'))
        self.assertEqual((self.directory / 'post_route.dcp').read_text(), 'explore')
        self.assertEqual([status for _, status, _ in self.statuses()], ['tool failed', 'misses timing'])
        with self.assertRaisesRegex(RuntimeError, 'every attempt.*default/run.log'):
            self.implement('medium', {'default': (1, self.timing(0.2))})

    def test_only_a_timing_assertion_makes_a_nonzero_exit_a_timing_miss(self):
        # default: the assertion's confirmed miss. explore: killed after
        # writing its checkpoint and negative slack. extratiming: an error
        # after timing.json. netdelay: killed after the assertion wrote its
        # miss file.
        results = {'default': (1, self.timing(-0.2), 'asserted'), 'explore': (-9, self.timing(-0.1)),
                   'extratiming': (1, self.timing(-0.3)), 'netdelay': (-9, self.timing(-0.1), 'asserted')}
        kept = self.implement('max', results, criterion='all')
        self.assertEqual(self.statuses(), [('default', 'misses timing', False), ('explore', 'tool failed', False),
                                           ('extratiming', 'tool failed', False), ('netdelay', 'tool failed', False)])
        self.assertEqual(kept['strategy'], 'default')
        # Only the confirmed miss is reused.
        self.attempted.clear()
        self.implement('max', results, criterion='all')
        self.assertEqual(self.attempted, ['explore', 'extratiming', 'netdelay'])
        # The miss file with another status, or with slack that meets timing,
        # is a tool failure.
        self.checkpoint.write_bytes(b'resynthesized netlist')
        with self.assertRaisesRegex(RuntimeError, 'every attempt'):
            self.implement('high', {'default': (2, self.timing(-0.2), 'asserted'),
                                    'explore': (1, self.timing(0.1), 'asserted')}, criterion='all')

    def test_a_malformed_timing_result_is_a_tool_failure(self):
        # A list, an empty object and a slack that is not a number leave no
        # timing result; explicit nulls, for no paths, are a result.
        results = {'default': (0, '[]'), 'explore': (0, '{}'),
                   'extratiming': (0, {'internal_setup': '0.2', 'internal_hold': 0.1}),
                   'netdelay': (0, self.timing(None, None))}
        kept = self.implement('max', results)
        self.assertEqual([status for _, status, _ in self.statuses()],
                         ['tool failed', 'tool failed', 'tool failed', 'misses timing'])
        self.assertEqual(kept['strategy'], 'netdelay')
        self.attempted.clear()
        self.implement('max', results)
        self.assertEqual(self.attempted, ['default', 'explore', 'extratiming'])

    def test_a_non_finite_or_incomplete_slack_is_a_tool_failure(self):
        # Python's JSON reader accepts NaN and reads 1e999 as infinity; the
        # timing assertion writes its miss file only after finding both paths.
        results = {'default': (0, '{"internal_setup": 1e999, "internal_hold": 0.1}'),
                   'explore': (0, '{"internal_setup": NaN, "internal_hold": 0.1}')}
        with self.assertRaisesRegex(RuntimeError, 'every attempt'):
            self.implement('high', results)
        self.checkpoint.write_bytes(b'resynthesized netlist')
        with self.assertRaisesRegex(RuntimeError, 'every attempt'):
            self.implement('medium', {'default': (1, self.timing(-0.2, None), 'asserted')}, criterion='all')

    def test_unchanged_attempts_are_reused_across_effort_levels(self):
        results = {'default': (0, self.timing(-0.3)), 'explore': (0, self.timing(-0.2)),
                   'extratiming': (0, self.timing(0.05)), 'netdelay': (0, self.timing(0.1))}
        self.implement('medium', results)
        self.implement('high', results)
        self.assertEqual(self.attempted, ['default', 'explore'])
        self.assertEqual(self.statuses(), [('default', 'misses timing', True), ('explore', 'misses timing', False)])
        kept = self.implement('max', results)
        self.assertEqual(self.attempted, ['default', 'explore', 'extratiming'])
        self.assertEqual((kept['strategy'], kept['status'], kept['reused']), ('extratiming', 'passed', False))
        # A passing attempt is reused too, and the level stops at it again.
        kept = self.implement('max', results)
        self.assertEqual(self.attempted, ['default', 'explore', 'extratiming'])
        self.assertEqual([reused for _, _, reused in self.statuses()], [True, True, True])
        self.assertEqual((self.directory / 'post_route.dcp').read_text(), 'extratiming')

    def test_pruned_timing_miss_reuses_reports_until_selected(self):
        results = {'default': (1, self.timing(-0.3), 'asserted', 'place'),
                   'explore': (0, self.timing(0.1), 'place')}
        default = self.directory / 'attempts/default'
        explore = self.directory / 'attempts/explore'
        self.implement('high', results, criterion='all')
        for name in ('post_route.dcp', 'post_place.dcp'):
            self.assertFalse((default / name).exists())
            self.assertTrue((self.directory / name).samefile(explore / name))
        record = json.loads((default / 'attempt.json').read_text())
        self.assertTrue(record['pruned'])
        self.assertNotIn('post_route.dcp', record['outputs'])
        reports = {name: (default / name).read_bytes()
                   for name in ('timing.json', 'timing_miss.txt', 'timing_summary.rpt', 'run.log')}
        self.attempted.clear()
        self.implement('high', results, criterion='all')
        self.assertEqual(self.attempted, [])
        self.assertEqual(self.statuses(), [('default', 'misses timing', True), ('explore', 'passed', True)])
        for name, contents in reports.items():
            self.assertEqual((default / name).read_bytes(), contents)
        # Medium contains only default. Its checkpoint must exist even when timing misses.
        kept = self.implement('medium', results, criterion='all')
        self.assertEqual(self.attempted, ['default'])
        self.assertEqual((kept['strategy'], kept['status'], kept['reused']), ('default', 'misses timing', False))
        for name in ('post_route.dcp', 'post_place.dcp'):
            self.assertTrue((self.directory / name).samefile(default / name))
            self.assertFalse((explore / name).exists())
        self.assertFalse(json.loads((default / 'attempt.json').read_text()).get('pruned', False))
        # Explore's cached pass needs its checkpoint before it can win again.
        self.implement('high', results, criterion='all')
        self.assertEqual(self.attempted, ['default', 'explore'])

    def test_pruned_result_with_changed_timing_routes_again(self):
        results = {'default': (0, self.timing(-0.3)), 'explore': (0, self.timing(0.1))}
        self.implement('high', results)
        (self.directory / 'attempts/default/timing.json').write_text(json.dumps(self.timing(-0.2)))
        self.attempted.clear()
        self.implement('high', results)
        self.assertEqual(self.attempted, ['default'])

    def test_pruning_an_untried_attempt_does_not_certify_tampered_timing(self):
        results = {'default': (0, self.timing(-0.3)), 'explore': (0, self.timing(0.1))}
        self.implement('high', results)
        explore = self.directory / 'attempts/explore'
        (explore / 'timing.json').write_text(json.dumps(self.timing(-0.1)))
        self.implement('medium', results)
        self.assertFalse((explore / 'post_route.dcp').exists())
        self.attempted.clear()
        kept = self.implement('high', results)
        self.assertEqual(self.attempted, ['explore'])
        self.assertEqual((kept['strategy'], kept['status']), ('explore', 'passed'))

    def test_pruned_best_miss_is_reranked_after_routing(self):
        results = {'default': (0, self.timing(-0.2)), 'explore': (0, self.timing(-0.1))}
        self.implement('high', results)
        # The old winner loses its checkpoint. Its rebuilt route is worse than default's recorded slack,
        # but default's rebuilt route fails, so explore is still the only completed attempt.
        (self.directory / 'attempts/explore/post_route.dcp').unlink()
        results['default'] = (1, None)
        results['explore'] = (0, self.timing(-0.4))
        self.attempted.clear()
        kept = self.implement('high', results)
        self.assertEqual(self.attempted, ['explore', 'default'])
        self.assertEqual(kept['strategy'], 'explore')
        self.assertTrue((self.directory / 'post_route.dcp').is_file())

    def test_changed_inputs_settings_strategies_or_failures_route_again(self):
        results = {'default': (0, self.timing(-0.3)), 'explore': (1, None)}
        self.implement('high', results)
        # A tool failure always runs again; the timing miss is reused.
        self.implement('high', results)
        self.assertEqual(self.attempted, ['default', 'explore', 'explore'])
        self.attempted.clear()
        self.checkpoint.write_bytes(b'resynthesized netlist')
        self.implement('medium', results)
        self.settings = {'tool': 'two'}
        self.implement('medium', results)
        self.assertEqual(self.attempted, ['default', 'default'])
        # A deleted routed checkpoint cannot be reused under a matching record.
        (self.directory / 'attempts/default/post_route.dcp').unlink()
        self.implement('medium', results)
        self.assertEqual(self.attempted, ['default'] * 3)
        # Editing one strategy's commands reruns only that strategy.
        results['explore'] = (0, self.timing(-0.2))
        self.implement('high', results)
        self.attempted.clear()
        edited = implementation.table()
        edited['strategy']['explore']['route'] = [['route_design', '-directive', 'Explore']]
        with patch.object(implementation, 'table', return_value=edited):
            self.implement('high', results)
        self.assertEqual(self.attempted, ['explore'])


    def test_a_failed_export_moves_on_and_a_rerun_exports_the_winner(self):
        results = {name: (0, self.timing(0.1)) for name in ('default', 'explore', 'extratiming')}
        exported = []

        def export(attempt):
            self.assertTrue((Path(attempt['directory']) / 'post_route.dcp').is_file())
            exported.append(attempt['strategy'])
            return attempt['strategy'] not in failing
        failing = {'default'}
        kept = self.implement('max', results, export=export)
        self.assertEqual((self.attempted, exported), (['default', 'explore'], ['default', 'explore']))
        self.assertEqual((kept['strategy'], kept['status']), ('explore', 'passed'))
        self.assertEqual(self.statuses(), [('default', 'export failed', False), ('explore', 'passed', False)])
        # The pruned export failure is reused, but a reused winning route
        # is final only after its own export succeeds again.
        exported.clear()
        self.implement('max', results, export=export)
        self.assertEqual((self.attempted, exported), (['default', 'explore'], ['explore']))
        # With every export failing, a completed route that met timing is kept.
        failing = set(results) | {'netdelay'}
        exported.clear()
        kept = self.implement('high', results, export=export)
        self.assertEqual((kept['strategy'], kept['status']), ('default', 'export failed'))
        self.assertEqual(exported, ['explore', 'default'])
        self.assertEqual(self.attempted, ['default', 'explore', 'default'])

    def test_pruned_export_failure_routes_again_when_only_strategy(self):
        results = {'default': (0, self.timing(0.1)), 'explore': (0, self.timing(0.1))}
        kept = self.implement('high', results, export=lambda attempt: attempt['strategy'] == 'explore')
        self.assertEqual(kept['strategy'], 'explore')
        self.attempted.clear()

        def export(attempt):
            self.assertTrue((Path(attempt['directory']) / 'post_route.dcp').is_file())
            return True

        kept = self.implement('medium', results, export=export)
        self.assertEqual(self.attempted, ['default'])
        self.assertEqual((kept['strategy'], kept['status']), ('default', 'passed'))
        self.assertTrue((self.directory / 'post_route.dcp').is_file())

    def test_pruned_export_failure_can_succeed_when_the_better_route_fails_to_export(self):
        results = {'default': (0, self.timing(0.1)), 'explore': (0, self.timing(0.2))}
        kept = self.implement('high', results, export=lambda attempt: attempt['strategy'] == 'explore')
        self.assertEqual(kept['strategy'], 'explore')
        self.attempted.clear()
        exported = []

        def export(attempt):
            exported.append(attempt['strategy'])
            return attempt['strategy'] == 'default'

        kept = self.implement('high', results, export=export)
        self.assertEqual((kept['strategy'], kept['status']), ('default', 'passed'))
        self.assertEqual(exported, ['explore', 'default'])
        self.assertEqual(self.attempted, ['default'])

    def test_an_incomplete_record_or_changed_outputs_route_again(self):
        results = {'default': (0, self.timing(-0.3))}
        attempt = self.directory / 'attempts/default'
        self.implement('medium', results)
        record = json.loads((attempt / 'attempt.json').read_text())
        # A record write interrupted part way, a record missing a field, a
        # return code that is not an integer, no record beside a finished
        # run's files, and a checkpoint replaced after the record: each routes
        # again.
        damage = [lambda: (attempt / 'attempt.json').write_text('{"fingerprint":'),
                  lambda: (attempt / 'attempt.json').write_text(json.dumps({'fingerprint': record['fingerprint']})),
                  lambda: (attempt / 'attempt.json').write_text(json.dumps({**record, 'returncode': '0'})),
                  lambda: (attempt / 'attempt.json').unlink(),
                  lambda: (attempt / 'post_route.dcp').write_text('replaced')]
        for runs, change in enumerate(damage, 2):
            change()
            self.implement('medium', results)
            self.assertEqual(len(self.attempted), runs)
        self.implement('medium', results)
        self.assertEqual(len(self.attempted), len(damage) + 1)
        self.assertEqual(self.statuses(), [('default', 'misses timing', True)])

    def test_a_failed_run_leaves_no_earlier_files_selected(self):
        self.implement('medium', {'default': (0, self.timing(0.1))})
        attempt = self.directory / 'attempts/default'
        (attempt / 'drc.rpt').write_text('earlier report')
        (self.directory / 'drc.rpt').write_text('earlier report')
        (self.directory / 'constrained.dcp').write_text('caller file')
        self.checkpoint.write_bytes(b'resynthesized netlist')
        with self.assertRaisesRegex(RuntimeError, 'every attempt'):
            self.implement('medium', {'default': (1, self.timing(0.2), 'no checkpoint')})
        self.assertEqual(sorted(path.name for path in self.directory.iterdir()), ['attempts', 'constrained.dcp'])
        self.assertEqual(sorted(path.name for path in attempt.iterdir()), ['run.log', 'strategy.tcl', 'timing.json'])

    def test_a_failed_run_removes_a_selected_route_that_no_attempt_names(self):
        # A route copied into the implementation directory with no attempt
        # directory naming its files, as when an attempt directory is deleted.
        self.directory.mkdir(parents=True)
        for name in (*implementation.SELECTED, 'gate_level_constrained.dcp', 'gate_level_boundary.xdc'):
            (self.directory / name).write_text('earlier')
        with self.assertRaisesRegex(RuntimeError, 'every attempt'):
            self.implement('medium', {'default': (1, None)})
        # The caller's constrained checkpoint and its constraints stay.
        self.assertEqual(sorted(path.name for path in self.directory.iterdir()),
                         ['attempts', 'gate_level_boundary.xdc', 'gate_level_constrained.dcp'])

if __name__ == '__main__':
    unittest.main()
