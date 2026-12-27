"""Check that CI planning reruns a case only for a covered part it has not run with.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_ci_plan
"""
from contextlib import redirect_stderr, redirect_stdout
import io
import json
import os
from pathlib import Path
import re
import tempfile
import threading
import tomllib
import unittest
from types import SimpleNamespace
from unittest.mock import patch

from scripts.build.bench_cases import integration_benches
from scripts.build.layout import Layout
from tests import ci_plan
from tests.soc_inputs import fixture_path


class CIPlanTests(unittest.TestCase):
    """Check case deduplication by implementation of the covered parts."""

    def test_shards_keep_runtime_variants_together_and_run_each_case_once(self):
        records = {}
        runs = []
        for manifest in ('a', 'b', 'c'):
            records[manifest] = {}
            for index in range(12):
                name = f'trial{index}'
                runs.append((manifest, 'bench', name))
                records[manifest]['bench', name] = {
                    'case': 'trial', 'parameters': {'LAT': index % 4}, 'plusargs': [f'SEED={index}']}
        runs.append(('other', 'assembly', 'single'))
        shards = [ci_plan.partition(runs, records, (i, 3)) for i in range(1, 4)]
        self.assertCountEqual(sum(shards, []), runs)
        for shard in shards:
            self.assertEqual(shard, [run for run in runs if run in shard])
            self.assertTrue(shard)
        for manifest in records:
            for latency in range(4):
                cases = {(manifest, 'bench', f'trial{i}') for i in range(latency, 12, 4)}
                self.assertEqual(sum(bool(cases.intersection(shard)) for shard in shards), 1)

    def test_shards_balance_the_work_that_one_manifest_runs_serially(self):
        runs = [('a', 'bench', name) for name in '12'] + [('b', 'bench', name) for name in '1234567']
        records = {manifest: {('bench', name): {'case': 'shared'} for name in names}
                   for manifest, names in [('a', '12'), ('b', '123')]}
        shards = [ci_plan.partition(runs, records, (i, 2)) for i in (1, 2)]
        self.assertCountEqual(sum(shards, []), runs)
        for shard in shards:
            self.assertLessEqual(len(shard), 5)
            self.assertLessEqual(sum(manifest == 'b' for manifest, _, _ in shard), 4)

    def test_shards_spread_long_cases_without_splitting_models_or_growing_queues(self):
        runs = [('soc', 'bench', name) for name in ('first', 'second', 'a', 'b', 'long', 'c')]
        records = {'soc': {
            ('bench', 'first'): {'case': 'shared', 'timeout': 1200},
            ('bench', 'second'): {'case': 'shared', 'timeout': 1200},
            ('bench', 'long'): {'timeout': 900},
        }}
        shards = [ci_plan.partition(runs, records, (i, 2)) for i in (1, 2)]
        self.assertCountEqual(sum(shards, []), runs)
        for shard in shards:
            self.assertEqual(len(shard), 3)
            self.assertEqual(shard, [run for run in runs if run in shard])
            self.assertEqual(runs[0] in shard, runs[1] in shard)
            self.assertNotEqual(runs[0] in shard, runs[4] in shard)

    def test_single_case_move_requires_a_lighter_destination_after_the_move(self):
        runs = [('soc', 'bench', name) for name in ('first', 'second', 'a', 'b', 'long', 'c')]
        records = {'soc': {('bench', name): {'case': 'shared', 'timeout': 450}
                           for name in ('first', 'second')}}
        original = ci_plan.partition(runs, records, (1, 2))
        records['soc']['bench', 'long'] = {'timeout': 900}
        self.assertEqual(ci_plan.partition(runs, records, (1, 2)), original)

    def test_shared_model_timeouts_alone_do_not_move_independent_cases(self):
        runs = [('soc', 'bench', name) for name in ('first', 'second', 'a', 'b', 'c', 'd')]
        records = {'soc': {('bench', name): {'case': 'shared'} for name in ('first', 'second')}}
        original = ci_plan.partition(runs, records, (1, 2))
        for case in records['soc'].values():
            case['timeout'] = 600
        self.assertEqual(ci_plan.partition(runs, records, (1, 2)), original)

    def test_each_case_reruns_only_for_a_part_it_has_not_run_with(self):
        parts = {('a', 'smoke'): set(), ('a', 'core'): {'tile one'}, ('a', 'serial'): {'uart'},
                 ('b', 'smoke'): set(), ('b', 'core'): {'tile one'}, ('b', 'serial'): set(),
                 ('c', 'core'): {'tile two'}, ('c', 'serial'): {'uart'}}
        runs, missing, unused = ci_plan.schedule(
            ['a', 'b', 'c'], [('bench', 'smoke'), ('bench', 'core'), ('bench', 'serial'), ('bench', 'orphan')],
            lambda name, key: parts.get((name, key[1])))
        self.assertEqual(runs, [('a', 'bench', 'smoke'), ('a', 'bench', 'core'), ('a', 'bench', 'serial'),
                                ('c', 'bench', 'core')])
        self.assertEqual((missing, unused), ([('bench', 'orphan')], ['b']))

    def test_inherited_core_with_another_isa_is_the_same_tile(self):
        def tile(path, files):
            return SimpleNamespace(core_path=path, core={'files': files},
                                   cache_components={'data': ('/cache.toml', 'data_cache', {})})
        self.assertEqual(ci_plan.implementations(tile('/parent/core.toml', ['rtl/core.sv']), 'tile'),
                         ci_plan.implementations(tile('/variants/core.toml', ['/parent/rtl/core.sv']), 'tile'))

    def test_external_ram_soc_plans_only_cases_its_runner_connects(self):
        storage = fixture_path('soc', section='external_storage')
        planned = []

        def schedule(names, keys, identity):
            result = original(names, keys, identity)
            planned.extend(result[0])
            return result

        original = ci_plan.schedule
        with tempfile.TemporaryDirectory() as directory:
            listing = Path(directory) / 'ci.toml'
            listing.write_text(f'socs = [{json.dumps(str(storage))}]\nsystems = []\n')
            # One SoC leaves other cases unplanned; the runs it does plan are under test.
            with patch.object(ci_plan, 'CI', listing), patch.object(ci_plan, 'schedule', schedule), \
                    self.assertRaisesRegex(ValueError, 'applies to no manifest'):
                ci_plan.plan()
            layout = Layout(storage, build_root=Path(directory) / 'layout')
            connected = {(bench.top, case['name']): bench.runner.get('external_memory_cases') is None
                         or case.get('case', case['name']) in bench.runner['external_memory_cases']
                         for bench in integration_benches(layout) for case in bench.cases}
        self.assertTrue(planned)
        for _, bench, case in planned:
            self.assertTrue(connected[(bench, case)], f'{bench} CASE={case}')

    def test_coverage_lookup_is_shared_only_within_one_manifest_and_plan(self):
        cases = [{'name': name, 'covers': ['device']} for name in ('one', 'two')]
        bench = SimpleNamespace(top='bench', cases=cases)
        with tempfile.TemporaryDirectory() as directory:
            listing = Path(directory) / 'ci.toml'
            names = [str(ci_plan.ROOT / name) for name in ('one.toml', 'two.toml')]
            listing.write_text(f'socs = {json.dumps(names)}\nsystems = []\n')
            with patch.object(ci_plan, 'CI', listing), patch.object(ci_plan.system_tests, 'CASES', ()), \
                    patch.object(ci_plan, 'Layout', side_effect=lambda path, **kwargs: path), \
                    patch.object(ci_plan, 'integration_benches', return_value=[bench]), \
                    patch.object(ci_plan, 'available', return_value=cases), \
                    patch.object(ci_plan, 'implementations', side_effect=lambda path, tag: {path}) as lookup:
                for count in (2, 4):
                    self.assertEqual(len(ci_plan.plan()), 4)
                    self.assertEqual(lookup.call_count, count)

    def test_upstream_manifests_run_only_when_their_part_is_selected(self):
        listed = tomllib.loads(ci_plan.CI.read_text())
        pinned = {name: {(ci_plan.CI.parent / soc).resolve() for soc in part['socs']}
                  for name, part in listed['upstream'].items()}
        planned = []

        def schedule(names, keys, identity):
            # The first call places the SoC manifests and the second the systems.
            planned.append(names)
            return [(name, 'bench', 'case') for name in names], [], []

        with patch.object(ci_plan, 'schedule', schedule), patch.object(ci_plan, 'Layout'), \
                patch.object(ci_plan, 'integration_benches', return_value=[]), \
                patch.object(ci_plan, 'load_system', return_value=(None, SimpleNamespace(socs=[]), None, None)), \
                patch.object(ci_plan.system_tests, 'cases', return_value=[]):
            everyday = {(ci_plan.ROOT / run[0]) for run in ci_plan.plan()}
            for name, socs in pinned.items():
                self.assertEqual({(ci_plan.ROOT / run[0]) for run in ci_plan.plan(name)}, socs)
        self.assertTrue(everyday)
        self.assertFalse(everyday & set().union(*pinned.values()))
        # Every plan places the upstream manifests, so a case that only they run is not a gap.
        self.assertTrue(all(set().union(*pinned.values()) <= set(names) for names in planned[::2]))

    def test_upstream_parts_have_jobs_and_existing_paths(self):
        for name, part in tomllib.loads(ci_plan.CI.read_text())['upstream'].items():
            self.assertGreaterEqual(part['jobs'], 1, name)
            for path in [*part['paths'], *part['suites']]:
                with self.subTest(part=name, path=path):
                    self.assertTrue((ci_plan.ROOT / path).exists())

    def test_the_workflow_lists_every_shard_and_every_core_with_a_proof(self):
        workflow = (ci_plan.ROOT / '.github/workflows/verification.yml').read_text()
        for name in ('GROUPS_CODE', 'PROOFS'):
            listed = re.findall(r'(\S+)-(\d+)/(\d+)', re.search(rf'{name}: (.*)', workflow)[1])
            with self.subTest(name):
                self.assertEqual(set(listed), {(part, str(shard), count) for part, _, count in listed
                                               for shard in range(1, int(count) + 1)})
        proved = {part for part, _, _ in listed}
        upstream = tomllib.loads(ci_plan.CI.read_text())['upstream']
        cores = {path.parent.name for path in (ci_plan.ROOT / 'source/core_tiles').glob('*/core.toml')
                 if 'proof' in tomllib.loads(path.read_text())}
        self.assertEqual(proved, cores - set(upstream))

    def test_proof_shards_reach_the_proof_runner(self):
        core = 'source/core_tiles/some_core/core.toml'
        with patch.object(ci_plan.proof, 'run') as run, \
                patch('sys.argv', ['ci_plan.py', 'prove', core, '--shard', '2/3']):
            self.assertEqual(ci_plan.main(), 0)
        self.assertEqual((run.call_args.args[0], run.call_args.kwargs), (Path(core).resolve(), {'shard': (2, 3)}))
        for arguments in (['prove'], ['list', core], ['run', '--shard', '0/3'], ['run', '--shard', '4/3']):
            with self.subTest(arguments=arguments), patch('sys.argv', ['ci_plan.py', *arguments]), \
                    redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                ci_plan.main()

    def test_direct_frontend_is_scoped_to_planning(self):
        def planned(*args):
            self.assertEqual(os.environ['VERILATOR'], 'probe')
            return [(Path('soc.toml'), 'bench', 'trial')]

        def simulate(*args):
            self.assertNotIn('VERILATOR', os.environ)
            return []

        with patch.dict(os.environ, PRISM_TEST_VERILATOR='probe'), \
                patch('sys.argv', ['ci_plan.py', 'run']), redirect_stderr(io.StringIO()), \
                patch.object(ci_plan, 'plan', side_effect=planned) as planner, \
                patch.object(ci_plan, 'run_all', side_effect=simulate) as run:
            os.environ.pop('VERILATOR', None)
            self.assertEqual(ci_plan.main(), 0)
            run.assert_called_once()
            planner.side_effect = ValueError('invalid layout')
            with self.assertRaisesRegex(ValueError, 'invalid layout'):
                ci_plan.main()
            self.assertNotIn('VERILATOR', os.environ)

    def test_a_planned_run_that_skips_fails(self):
        def result(output):
            class Process:
                def __init__(self, *args, **kwargs):
                    self.stdout = io.StringIO(output)

                def wait(self):
                    return 0

            with patch.object(ci_plan, 'plan', return_value=[(Path('soc.toml'), 'system_tb', 'binary_search')]), \
                    patch.object(ci_plan.subprocess, 'Popen', Process), patch('sys.argv', ['ci_plan.py', 'run']), \
                    redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
                return ci_plan.main()

        self.assertEqual(result('SKIP system_tb case=binary_search: needs spike\n'), 1)
        # A workload the bench skips on this SoC leaves the planned case passing.
        self.assertEqual(result('SKIP peer_dirty_copy: requires 2 harts; SoC has 1\n'
                                'PASS system_tb case=binary_search\n'), 0)

    def test_cached_model_paths_follow_the_manifest_across_worker_changes(self):
        commands = [['make', 'sim', manifest, 'BENCH=bench', 'CASE=one']
                    for manifest in ('a/config.toml', 'b/config.toml', 'c/config.toml')]

        def assignments(selected, jobs):
            with patch.object(ci_plan, 'run', return_value=('', True)) as run, redirect_stdout(io.StringIO()):
                self.assertEqual(ci_plan.run_all(selected, jobs), [])
                self.assertCountEqual([call.args[0] for call in run.call_args_list], commands)
                return {call.args[0][2]: call.args[1] for call in run.call_args_list}

        with patch.dict(os.environ, PRISM_CI_MODELS='models'):
            first = assignments(commands, 2)
            self.assertEqual(first, assignments(commands[::-1], 3))
            self.assertEqual(len(set(first.values())), len(commands))

    def test_parallel_runs_share_neither_a_manifest_nor_a_store(self):
        commands = [['make', 'sim', manifest, 'BENCH=system_tb', f'CASE={case}']
                    for case in 'xyz' for manifest in ('a.toml', 'b.toml', 'c.toml')]
        active = []
        overlaps = []
        order = []
        together = threading.Barrier(2, timeout=30)

        def run(command, store):
            for manifest, other in active:
                overlaps.extend(found for found in (manifest == command[2], other == store) if found)
            active.append((command[2], store))
            if command[4] == 'CASE=x' and command[2] != 'c.toml':
                together.wait()
            order.append(command)
            active.remove((command[2], store))
            return '', command != commands[4]

        with patch.object(ci_plan, 'run', run), redirect_stdout(io.StringIO()):
            self.assertEqual(ci_plan.run_all(commands, 2), [commands[4]])
        self.assertEqual(overlaps, [])
        for manifest in ('a.toml', 'b.toml', 'c.toml'):
            self.assertEqual([command for command in order if command[2] == manifest],
                             [command for command in commands if command[2] == manifest])


if __name__ == '__main__':
    unittest.main()
