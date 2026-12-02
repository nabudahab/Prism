"""Check benchmark workload selection and the reports a run leaves."""
from contextlib import redirect_stdout
import io
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

from verification import program_io

ROOT = Path(__file__).resolve().parents[1]


class BenchmarkSelectionTests(unittest.TestCase):
    """Check that benchmark selection follows workload metadata and the RAM entry ABI."""

    def test_default_suite_excludes_boot_service_applications_and_keeps_ram_workloads(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            benchmarks = root / 'benchmarks'
            benchmarks.mkdir()
            ram = benchmarks / 'ram.c'
            ram.touch()
            application = benchmarks / 'app.c'
            application.touch()
            application.with_suffix('.toml').write_text('kind = "application"\n')
            with patch.object(program_io, 'ROOT', root), redirect_stdout(io.StringIO()) as output:
                self.assertEqual(program_io.benchmark_programs(), [ram])
            self.assertIn('app.c: boot-service application', output.getvalue())

    def test_explicit_application_rejects_before_compilation(self):
        with self.assertRaisesRegex(ValueError, 'applicable system_tb case'):
            program_io.benchmark_programs([ROOT / 'benchmarks/parallel.c'])
        self.assertEqual(program_io.benchmark_programs([ROOT / 'benchmarks/binary_search.c']),
                         [ROOT / 'benchmarks/binary_search.c'])

    def test_metadata_is_validated_instead_of_inferring_an_entry_from_source_text(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'benchmarks').mkdir()
            source = root / 'benchmarks/work.c'
            source.write_text('void benchmark_main(void) {}\n')
            metadata = source.with_suffix('.toml')
            with patch.object(program_io, 'ROOT', root):
                self.assertEqual(program_io.benchmark_programs(), [source])
                metadata.write_text('kind = "unknown"\n')
                with self.assertRaisesRegex(ValueError, 'kind must be ram or application'):
                    program_io.benchmark_programs()
                metadata.write_text('knd = "ram"\n')
                with self.assertRaisesRegex(ValueError, 'unknown key'):
                    program_io.benchmark_programs()


class BenchmarkReportTests(unittest.TestCase):
    """Check that a run leaves no report from an earlier run in its output directory."""

    def test_counter_run_removes_the_earlier_spike_report(self):
        from verification import benchmark

        counter_runner = Mock()
        layout = SimpleNamespace(core={'retirement_stream': True})
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)
            for name in ('results.json', 'results.csv', 'REPORT.md'):
                (output / name).write_text('earlier run\n')
            argv = ['benchmark.py', '--counters', '--output', str(output)]
            with patch.object(sys, 'argv', argv), \
                    patch.dict(sys.modules, {'minimal_benchmark': counter_runner}), \
                    patch.object(benchmark, 'Layout', return_value=layout), \
                    patch.object(benchmark, 'LAYOUT'), \
                    patch.object(benchmark, 'store'):
                benchmark.main()
            counter_runner.run_suite.assert_called_once()
            self.assertEqual(list(output.iterdir()), [])


if __name__ == '__main__':
    unittest.main()
