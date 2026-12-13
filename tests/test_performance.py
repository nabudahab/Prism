"""Check profile accounting, stale-output cleanup and run comparison."""
from copy import deepcopy
import json
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest

from scripts import profile_report
from scripts.build import cache_analysis, performance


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

    def test_each_slot_uses_its_own_probe_and_package(self):
        with tempfile.TemporaryDirectory() as directory:
            tiles = []
            for hart in range(2):
                root = Path(directory) / str(hart)
                root.mkdir()
                (root / 'core_performance_probe.svh').touch()
                tiles.append(SimpleNamespace(include_dirs=[root], cache_components={},
                                             profile_package=f'package_{hart}',
                                             core={'capabilities': {'performance_profile': True}}))
            header = performance.probe_bindings(tiles, True)
            for hart, tile in enumerate(tiles):
                block = header.split(f'begin : profile_{hart}\n')[1].split('\nend')[0]
                self.assertIn(f'cluster.tile_{hart}.implementation', block)
                self.assertIn(f'tile_bus[{hart}]', block)
                self.assertIn(f'PRISM_PROFILE_UARCH package_{hart}', block)
                self.assertIn(str(tile.include_dirs[0] / 'core_performance_probe.svh'), block)

    def test_shared_window_publishes_parked_peer_and_skips_unprobed_slot(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)
            config = {'name': 'fixture', 'tiles': [
                {'core': {'name': name}, 'profile_probe': enabled}
                for name, enabled in [('primary', True), ('external', False), ('worker', True)]
            ]}
            primary = dict(SAMPLE, trace_cycles=0)
            parked = dict(primary, primary={'retiring': 0, 'sleep': 10},
                          same_cycle={'retiring': 0, 'sleep': 10}, active={'sleep': 10},
                          overlap_cycles=0, tracks_bubbles=0)
            (output / 'sample.json').write_text(json.dumps(primary))
            raw_peer = output / 'sample.json.hart2'
            raw_peer.write_text(json.dumps(dict(parked, cycles=11)))
            options = dict(config=config, workload={'name': 'shared'}, boundary={'mode': 'application'},
                           trace_limit=None, expected_retiring=4)
            with self.assertRaisesRegex(ValueError, 'cycle boundaries'):
                performance.publish(output, **options)
            self.assertFalse((output / 'profile.json').exists())
            raw_peer.write_text(json.dumps(parked))
            (output / 'cache_opt.json').write_text(json.dumps([
                {'hart': 2, 'channel': 'data', 'status': 'unavailable'}
            ]))
            profile = profile_report.load_profile(performance.publish(output, **options, cache_opt=True))
            self.assertEqual(profile['hart'], 0)
            self.assertEqual([p['hart'] for p in profile['other_harts']], [2])
            self.assertEqual(profile['other_harts'][0]['primary']['sleep'], 10)
            html = profile_report.render([profile])
            self.assertIn('Hart 2 worker', html)
            comparison = profile_report.render([profile, profile])
            for run in (1, 2):
                self.assertEqual(comparison.count(f'Run {run} · Hart 2 · data'), 1)
            self.assertNotIn('Cycle deltas are relative', html)
            self.assertFalse(raw_peer.exists())
            (output / 'cycles.csv.hart2').touch()
            (output / 'sample.json.hart2').touch()
            performance.reset(output)
            self.assertEqual(list(output.iterdir()), [])

    def test_peer_trace_uses_its_own_clock_and_path(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)
            config = {'tiles': [{'profile_probe': True}, {'profile_probe': True}]}
            for suffix, cycle in [('', 21), ('.hart1', 9)]:
                raw = dict(SAMPLE, first_cycle=cycle, last_cycle=cycle + 9, trace_cycles=1)
                (output / ('sample.json' + suffix)).write_text(json.dumps(raw))
                (output / ('cycles.csv' + suffix)).write_text(
                    performance.TRACE_HEADER + f'\n{cycle},80000004,80000004,retiring,,,retiring,,\n')
            path = performance.publish(output, config=config, workload={}, boundary={}, trace_limit=1)
            peer = json.loads(path.read_text())['other_harts'][0]
            self.assertEqual(peer['boundary']['first_cycle'], 9)
            self.assertEqual(peer['trace']['path'], 'cycles.csv.hart1')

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

    def test_cache_results_distinguish_missing_analysis_and_zero_misses(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)
            path = output / 'cache_opt.json'
            self.assertFalse(any('CACHE_OPT' in arg for arg in performance.capture_args(output, None)))
            self.assertIn(f'+CACHE_OPT_JSON={path}', performance.capture_args(output, None, cache_opt=True))
            row = dict(hart=0, channel='data', status='complete', accesses=20, misses=4, optimal_misses=3,
                       examples=[dict(access=4, requested_line=128, actual_victim=64, optimal_victim=32,
                                      actual_next_use=5, optimal_next_use=None)])
            path.write_text(json.dumps([row, dict(hart=0, channel='instruction', status='unavailable')]))
            stats = cache_analysis.results(path)
            data, instruction = stats['caches']
            self.assertEqual((data['hits'], data['avoidable_misses'], data['miss_reduction']), (16, 1, .25))
            self.assertNotIn('misses', instruction)
            tile = {'caches': {'data': {'microarchitecture': {'REPLACEMENT_POLICY': 'FIFO'}}}}
            html = profile_report.cache_table([{'configuration': {'tiles': [tile]}, 'cache_opt': stats}])
            self.assertIn('OPT unavailable', html)
            self.assertIn('FIFO evicted 0x00000040 (next used at 5)', html)
            self.assertIn('OPT chose 0x00000020 (never reused)', html)
            path.write_text(json.dumps([dict(row, accesses=0, misses=0, optimal_misses=0, examples=[])]))
            empty = cache_analysis.results(path)['caches'][0]
            self.assertIsNone(empty['miss_reduction'])
            self.assertIsNone(empty['hit_rate'])
            path.write_text(json.dumps([dict(row, optimal_misses=5)]))
            with self.assertRaisesRegex(ValueError, 'invalid OPT'):
                cache_analysis.results(path)
            performance.reset(output)
            self.assertFalse(path.exists())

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
    def test_dashboard_labels_only_the_measured_harts_changed_settings(self):
        def tile(name, width, ways):
            core = {'name': name, 'microarchitecture': {'WIDTH': width, 'DEPTH': 2}}
            cache = {'name': 'private', 'microarchitecture': {'WAYS': ways, 'BYTES': 16}}
            return {'core': core, 'caches': {'data': cache}}

        first = dict(SAMPLE, workload={'name': 'work', 'binary_sha256': 'one'},
                     configuration={'name': 'trial', 'tiles': [tile('host', 4, 1), {}, tile('worker', 1, 2)]},
                     boundary={'mode': 'application'}, hart=0)
        # Hart 1 has no probe. The second column still belongs to tile 2.
        first['other_harts'] = [dict(SAMPLE, hart=2, boundary=first['boundary'])]
        second = deepcopy(first)
        second['configuration']['tiles'][0] = tile('host', 8, 1)
        second['configuration']['tiles'][2] = tile('peer', 1, 4)
        other = deepcopy(first)
        other['configuration']['name'] = 'separate'
        html = profile_report.dashboard(profile_report.hart_columns([first, other, second]))
        groups = json.loads(html.split('const groups = ')[1].split(';', 1)[0])
        self.assertEqual([run['label'] for run in groups[0]['runs']],
                         ['1 · trial · WIDTH=4', '2 · separate', '3 · trial · WIDTH=8'])
        self.assertEqual([run['label'] for run in groups[1]['runs']],
                         ['1 · trial · core=worker · data.WAYS=2', '2 · separate',
                          '3 · trial · core=peer · data.WAYS=4'])

    def test_dashboard_separates_binaries_and_uses_common_attribution(self):
        first = dict(SAMPLE, run=1, workload={'name': 'test', 'binary_sha256': 'one'},
                     configuration={'name': '</script>'}, boundary={'mode': 'benchmark_counter'}, hart=0)
        second = dict(first, run=2, tracks_bubbles=False, primary=first['same_cycle'])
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

    def test_each_hart_compares_to_its_own_first_run(self):
        first = dict(SAMPLE, workload={'name': 'shared', 'binary_sha256': 'fixture'}, configuration={'name': 'fixture'},
                     boundary={'mode': 'application'}, hart=0,
                     store_queue_probe={'probed': False, 'enabled': False}, trace=None)
        peer = dict(deepcopy(first), hart=2, tracks_bubbles=False)
        peer['primary'] = peer['same_cycle']
        first['other_harts'] = [peer]
        second = deepcopy(first)
        worker = second['other_harts'][0]
        worker['primary']['dependency'] -= 3
        worker['primary']['retiring'] += 3
        # A newly probed hart has no baseline and shifts the worker's column.
        second['other_harts'].insert(0, dict(peer, hart=1))
        html = profile_report.render([first, second])
        groups = json.loads(html.split('const groups = ')[1].split(';', 1)[0])
        self.assertEqual(len(groups), 2)
        self.assertIn('Hart 2', groups[1]['label'])
        self.assertEqual([r['label'] for r in groups[1]['runs']], ['1 · fixture', '2 · fixture'])
        primary = html.split('<h2>Same-cycle attribution')[0]
        self.assertIn('(-3 cycles)', primary)
        self.assertIn('(+3 cycles)', primary)
        self.assertEqual(primary.count(' cycles)</small>'), 2 * len(SAMPLE['primary']))
        worker['boundary']['mode'] = 'benchmark_counter'
        html = profile_report.render([first, second])
        self.assertNotIn('(-3 cycles)', html)
        self.assertIn('(+0 cycles)', html)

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
