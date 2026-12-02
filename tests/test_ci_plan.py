"""Check that CI planning reruns a case only for a covered part it has not run with.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_ci_plan
"""
from contextlib import redirect_stderr, redirect_stdout
import io
from pathlib import Path
import unittest
from types import SimpleNamespace
from unittest.mock import patch

from tests import ci_plan


class CIPlanTests(unittest.TestCase):
    """Check case deduplication by implementation of the covered parts."""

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


if __name__ == '__main__':
    unittest.main()
