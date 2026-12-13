"""Check profile accounting, stale-output cleanup and run comparison."""
from copy import deepcopy
import json
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest

from scripts import profile_report
from scripts.build import performance


SAMPLE = {
    'cycles': 10,
    'first_cycle': 21,
    'last_cycle': 30,
    'start_pc': '0x80000004',
    'trace_cycles': 2,
    'overlap_cycles': 3,
    'tracks_bubbles': 1,
    'primary': {'retiring': 4, 'dependency': 3, 'divide': 3, 'unknown': 0},
    'same_cycle': {'retiring': 4, 'dependency': 5, 'divide': 0, 'unknown': 1},
    'active': {'dependency': 9, 'divide': 2},
    'downstream': {'instruction_beat_wait': 3},
    'queue_probe': 0,
    'queue_enabled': 0,
}


class ProfileTests(unittest.TestCase):
    def test_only_the_sampled_hart_needs_a_probe(self):
        monitored = SimpleNamespace(multitile=False, core={'capabilities': {'performance_profile': True}})
        other = SimpleNamespace(multitile=False, core={})
        performance.require_probe(monitored)
        performance.require_probe(SimpleNamespace(multitile=True, tiles=[monitored, other], core={}))
        with self.assertRaisesRegex(ValueError, 'hart 0'):
            performance.require_probe(SimpleNamespace(multitile=True, tiles=[other, monitored], core={}))

    def test_bad_counts_cannot_be_published(self):
        for key, value, message in (
            ('last_cycle', 31, 'cycle boundaries'),
            ('primary', {'dependency': 9}, 'sum'),
            ('active', {'dependency': 4, 'divide': 2}, 'also be observed'),
            ('same_cycle', {'retiring': 5, 'dependency': 5, 'divide': 0, 'unknown': 0}, 'preserve retirement'),
            ('same_cycle', {'retiring': 4, 'dependency': 5, 'divide': 0}, 'same causes'),
            ('tracks_bubbles', 0, 'without bubble tags'),
            ('overlap_cycles', 11, 'overlap'),
        ):
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, message):
                performance.validate_counts(dict(SAMPLE, **{key: value}))
        with self.assertRaisesRegex(ValueError, 'benchmark measures'):
            performance.validate_counts(SAMPLE, expected_cycles=9)
        with self.assertRaisesRegex(ValueError, 'checked benchmark stream'):
            performance.validate_counts(SAMPLE, expected_retiring=3)

    def test_bubbles_can_cross_the_measurement_boundary(self):
        # A divide bubble created before the window can arrive inside it.
        performance.validate_counts(SAMPLE)
        performance.validate_counts(dict(SAMPLE, tracks_bubbles=0, primary=SAMPLE['same_cycle']))

    def test_trace_rejects_stale_or_missing_tags_and_preserves_retirement(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'cycles.csv'
            for row, error in (
                ('21,80000004,,divide,,,unknown,ORIGIN_EX,21', 'Invalid bubble'),
                ('21,80000004,,divide,,,unknown,,', 'Missing bubble'),
                ('21,80000004,80000000,retiring,,,retiring,ORIGIN_EX,20', 'Invalid bubble'),
                ('21,80000004,80000000,divide,,,retiring,ORIGIN_EX,20', 'Inconsistent retirement'),
            ):
                path.write_text(performance.TRACE_HEADER + '\n' + row + '\n')
                with self.subTest(row=row), self.assertRaisesRegex(ValueError, error):
                    performance.validate_trace(path, dict(SAMPLE, trace_cycles=1))

    def test_direct_origin_needs_an_active_blocker(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'cycles.csv'
            for active in ('dependency|divide', 'dependency'):
                row = f'21,80000004,,divide,{active},,dependency,ORIGIN_EX,21'
                path.write_text(performance.TRACE_HEADER + '\n' + row + '\n')
                if 'divide' in active:
                    performance.validate_trace(path, dict(SAMPLE, trace_cycles=1))
                else:
                    with self.assertRaisesRegex(ValueError, 'Invalid bubble'):
                        performance.validate_trace(path, dict(SAMPLE, trace_cycles=1))

    def test_untagged_slot_uses_only_the_selected_method(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'cycles.csv'
            for tracks, primary in ((True, 'unknown'), (False, 'dependency')):
                path.write_text(performance.TRACE_HEADER + f'\n21,80000004,,{primary},dependency,,dependency,,\n')
                performance.validate_trace(path, dict(SAMPLE, tracks_bubbles=tracks, trace_cycles=1))

    def test_trace_needs_enabled_profile_and_limit(self):
        performance.validate_options(True, 300)
        for enabled, limit in ((False, 5), (True, 0), (True, 2**31), (True, False)):
            with self.subTest(enabled=enabled, limit=limit), self.assertRaisesRegex(ValueError, 'PROFILE_TRACE'):
                performance.validate_options(enabled, limit)

    def test_publish_exports_metadata_and_marks_trace_prefix(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)
            sample = output / 'sample.json'
            trace = output / 'cycles.csv'
            sample.write_text(json.dumps(SAMPLE))
            trace.write_text('cycle,fetch_pc,retire_pc,primary,active,downstream,same_cycle,origin_stage,origin_cycle\n'
                             '21,80000004,80000004,retiring,,,retiring,,\n'
                             '22,80000008,,divide,dependency,,dependency,ORIGIN_EX,20\n')
            path = performance.publish(output, config={'name': 'test'}, workload={'name': 'directed'},
                                       boundary={'mode': 'application'}, trace_limit=2,
                                       expected_cycles=10, expected_retiring=4)
            profile = profile_report.load_profile(path)
            self.assertEqual(profile['boundary'], {'mode': 'application', 'first_cycle': 21,
                                                  'last_cycle': 30, 'start_pc': '0x80000004'})
            self.assertEqual(profile['trace'], {'path': 'cycles.csv', 'cycles': 2, 'truncated': True})
            self.assertTrue(profile['tracks_bubbles'])
            self.assertEqual(profile['primary'], SAMPLE['primary'])
            self.assertEqual(profile['same_cycle'], SAMPLE['same_cycle'])
            self.assertFalse(sample.exists())
            self.assertTrue(trace.exists())
            performance.reset(output)
            self.assertEqual(list(output.iterdir()), [])


class ComparisonTests(unittest.TestCase):
    def test_dashboard_separates_binaries_and_uses_common_attribution(self):
        first = dict(SAMPLE, workload={'name': 'test', 'binary_sha256': 'one'},
                     configuration={'name': '</script>'}, boundary={'mode': 'benchmark_counter'}, hart=0)
        second = dict(first, tracks_bubbles=False, primary=first['same_cycle'])
        other = dict(first, workload={'name': 'test', 'binary_sha256': 'two'})
        self.assertEqual(profile_report.dashboard([first, other]), '')
        html = profile_report.dashboard([first, second, other, other])
        groups = json.loads(html.split('const groups = ')[1].split(';', 1)[0])
        self.assertEqual([g['method'] for g in groups], ['Same cycle', 'Bubble origin'])
        self.assertEqual(groups[0]['runs'][0]['counts'], first['same_cycle'])
        self.assertEqual(groups[1]['runs'][0]['counts'], first['primary'])
        self.assertEqual(html.count('</script>'), 1)
        with self.assertRaisesRegex(ValueError, 'incompatible'):
            profile_report.dashboard([first, dict(second, same_cycle={})])

    def test_comparable_runs_show_deltas_and_escape_metadata(self):
        first = dict(SAMPLE, workload={'name': '<directed>', 'binary_sha256': 'fixture'},
                     configuration={'name': 'fixture'}, boundary={'mode': 'benchmark_retirement'},
                     hart=0, store_queue_probe={'probed': False, 'enabled': False}, trace=None)
        second = deepcopy(first)
        second['primary']['dependency'] -= 2
        second['primary']['retiring'] += 2
        second['same_cycle']['retiring'] += 2
        second['same_cycle']['dependency'] -= 2
        html = profile_report.render([first, second])
        self.assertIn('Same-cycle attribution', html)
        self.assertIn('Bubble origin', html)
        self.assertIn('50.00%', html)
        self.assertIn('(-2 cycles)', html)
        self.assertIn('Cycle deltas are relative to run 1.', html)
        self.assertIn('&lt;directed&gt;', html)
        self.assertNotIn('<directed>', html)

        legacy = dict(first, schema_version=1, primary=first['same_cycle'])
        del legacy['tracks_bubbles'], legacy['same_cycle']
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'profile.json'
            path.write_text(json.dumps(legacy))
            html = profile_report.render([profile_report.load_profile(path), second])
        self.assertIn('Primary deltas are hidden', html)
        primary, concurrent = html.split('<h2>Same-cycle attribution')
        self.assertNotIn(' cycles)</small>', primary)
        self.assertIn(' cycles)</small>', concurrent)

        second['boundary']['mode'] = 'benchmark_counter'
        html = profile_report.render([first, second])
        self.assertIn('measurement boundaries differ', html)
        self.assertNotIn('(-2 cycles)', html)


if __name__ == '__main__':
    unittest.main()
