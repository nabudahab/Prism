"""Check benchmark workload selection and the reports a run leaves."""
from contextlib import redirect_stdout
import io
import json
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


class TileArrayBenchmarkTests(unittest.TestCase):
    """Check tile-array streaming, MemoryModel wiring, RAM-error logging and counter fallback."""

    def _run_stream(self, output, *, harts, matched_per_hart, retired_hart0,
                    memory_errors=(), external_memory=False):
        from verification import benchmark

        program = output / 'sample.c'
        program.write_text('void benchmark_main(void) {}\n')
        labels = {
            'benchmark_start': 0x80000010,
            'benchmark_end': 0x80000040,
            'benchmark_status': 0x80000000,
            'benchmark_checksum': 0x80000004,
        }
        tiles = [{'slot': i, 'hart_id': i} for i in range(harts)]
        layout = SimpleNamespace(
            name='array_fixture',
            config_path=output / 'array.toml',
            config={'num_tiles': harts},
            core={'retirement_stream': True},
            isa='rv32ima',
            extensions=['i', 'm', 'a'],
            memory={'ram_base': 0x80000000, 'ram_bytes': 16},
            multitile=True,
            external_memory=external_memory,
            tiles=[SimpleNamespace(cache_components={}) for _ in range(harts)],
            tile_records=tiles,
            digest=lambda: 'digest-1',
        )
        captured = {}

        def fake_prepare(prog, work, *, layout=None):
            work.mkdir(parents=True, exist_ok=True)
            (work / 'program.elf').write_bytes(b'')
            (work / 'image.hex').write_text('00000000\n' * 4)
            captured['prepare_layout'] = layout

        def fake_reference(work, max_instructions, *, layout=None, harts=1, rtl_input=False):
            captured['reference'] = (layout, harts, rtl_input)
            return ['spike']

        def fake_compare(rtl_cmd, ref_cmd, work, *, timeout=180, max_instructions=0,
                         region=None, harts=1, observer=None):
            captured['compare'] = (harts, observer)
            dump = f'{benchmark.PASS_SIGNATURE:08x}\n0000002a\n00000000\n00000000\n'
            (work / 'spike.hex').write_text(dump)
            (work / 'rtl.hex').write_text(dump)
            (work / 'spike.mask').write_text('1\n' * 4)
            (work / 'metrics.json').write_text(json.dumps({
                'region_instructions': 10,
                'region_cycles': 20,
                'retired_instructions': retired_hart0,
            }))
            stream = {
                'passed': True,
                'matched_records': sum(matched_per_hart),
                'matched_instructions': sum(matched_per_hart),
                'region_instructions': 10,
            }
            if harts > 1:
                stream['matched_records_per_hart'] = list(matched_per_hart)
                stream['matched_instructions_per_hart'] = list(matched_per_hart)
            (work / 'stream.json').write_text(json.dumps(stream))
            return stream

        def fake_memory(rtl, spike, mask, *, layout=None, model=None):
            captured['memory'] = (layout, model)
            return list(memory_errors)

        argv = ['benchmark.py', '--output', str(output), '--program', str(program)]
        with patch.object(sys, 'argv', argv), \
                patch.object(benchmark, 'Layout', return_value=layout), \
                patch.object(benchmark, 'LAYOUT'), \
                patch.object(benchmark, 'store'), \
                patch.object(benchmark, 'reset_case'), \
                patch.object(benchmark, 'finish_case'), \
                patch.object(benchmark, 'build_model', return_value=output / 'sim') as build_model, \
                patch.object(benchmark, 'benchmark_programs', return_value=[program]), \
                patch.object(benchmark, 'prepare_program', side_effect=fake_prepare), \
                patch.object(benchmark, 'symbols', return_value=labels), \
                patch.object(benchmark, 'reference_command', side_effect=fake_reference), \
                patch.object(benchmark, 'compare_streams', side_effect=fake_compare), \
                patch.object(benchmark, 'compare_memory', side_effect=fake_memory):
            captured['build_model'] = build_model
            benchmark.main()
        return captured

    def test_multihart_benchmark_uses_memory_model_and_hart0_retirement_count(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)
            captured = self._run_stream(output, harts=2, matched_per_hart=[100, 12], retired_hart0=100)
            self.assertEqual(captured['reference'][1:], (2, True))
            self.assertEqual(captured['compare'][0], 2)
            self.assertIsNotNone(captured['compare'][1])
            self.assertIs(captured['memory'][1], captured['compare'][1])
            result = json.loads((output / 'results.json').read_text())
            self.assertEqual(result['tiles'], [{'slot': 0, 'hart_id': 0}, {'slot': 1, 'hart_id': 1}])
            report = (output / 'REPORT.md').read_text()
            self.assertIn('hart 0', report)
            self.assertIn('RVWMO', report)
            stream = json.loads((output / 'runs/sample/stream.json').read_text())
            self.assertTrue(stream['passed'])
            self.assertTrue(stream['memory_checked'])

        # Reject a hart-0 retired count mismatch even when the total matches.
        with tempfile.TemporaryDirectory() as directory:
            with self.assertRaisesRegex(RuntimeError, 'retirement metric differs from checked stream'):
                self._run_stream(Path(directory), harts=2, matched_per_hart=[100, 12], retired_hart0=112)
            stream = json.loads((Path(directory) / 'runs/sample/stream.json').read_text())
            self.assertFalse(stream['passed'])
            self.assertTrue(stream['memory_checked'])

    def test_single_tile_array_omits_memory_model_and_records_tiles(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)
            captured = self._run_stream(output, harts=1, matched_per_hart=[100], retired_hart0=100)
            self.assertEqual(captured['reference'][1:], (1, True))
            self.assertEqual(captured['compare'], (1, None))
            self.assertIsNone(captured['memory'][1])
            result = json.loads((output / 'results.json').read_text())
            self.assertEqual(result['tiles'], [{'slot': 0, 'hart_id': 0}])

    def test_failed_ram_comparison_marks_stream_json_failed(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)
            with self.assertRaisesRegex(RuntimeError, 'memory 0x80000008'):
                self._run_stream(
                    output, harts=2, matched_per_hart=[100, 12], retired_hart0=100,
                    memory_errors=['memory 0x80000008: RTL=0x00000001, Spike=0x00000002'],
                )
            stream = json.loads((output / 'runs/sample/stream.json').read_text())
            self.assertFalse(stream['passed'])
            self.assertFalse(stream['memory_checked'])
            self.assertIn('0x80000008', stream['error'])

    def test_late_memory_model_finish_error_marks_stream_json_failed(self):
        from verification import benchmark

        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)
            program = output / 'sample.c'
            program.write_text('void benchmark_main(void) {}\n')
            labels = {
                'benchmark_start': 0x80000010,
                'benchmark_end': 0x80000040,
                'benchmark_status': 0x80000000,
                'benchmark_checksum': 0x80000004,
            }
            layout = SimpleNamespace(
                name='array_fixture',
                config_path=output / 'array.toml',
                config={'num_tiles': 2},
                core={'retirement_stream': True},
                isa='rv32ima',
                extensions=['i', 'm', 'a'],
                memory={'ram_base': 0x80000000, 'ram_bytes': 16},
                multitile=True,
                external_memory=False,
                tiles=[SimpleNamespace(cache_components={}), SimpleNamespace(cache_components={})],
                tile_records=[{'slot': 0, 'hart_id': 0}, {'slot': 1, 'hart_id': 1}],
                digest=lambda: 'digest-1',
            )

            def fake_prepare(prog, work, *, layout=None):
                work.mkdir(parents=True, exist_ok=True)
                (work / 'program.elf').write_bytes(b'')
                (work / 'image.hex').write_text('00000000\n' * 4)

            def fake_compare(rtl_cmd, ref_cmd, work, *, timeout=180, max_instructions=0,
                             region=None, harts=1, observer=None):
                # Feed an impossible load of 0x99 from zero-initialized word 0x80000008
                # on hart 1; MemoryModel buffers it and raises during final_errors()->finish().
                record = (0, 0x80000010, 0x00002503, 0x80000014, 1, 10, 0x99,
                          1, 0x80000008, 0xf, 0, 0x99, 0, 0, 0, 1)
                observer(1, record)
                dump = f'{benchmark.PASS_SIGNATURE:08x}\n0000002a\n00000000\n00000000\n'
                (work / 'spike.hex').write_text(dump)
                (work / 'rtl.hex').write_text(dump)
                (work / 'spike.mask').write_text('1\n' * 4)
                (work / 'metrics.json').write_text(json.dumps({
                    'region_instructions': 10,
                    'region_cycles': 20,
                    'retired_instructions': 1,
                }))
                stream = {
                    'passed': True,
                    'matched_records': 1,
                    'matched_instructions': 1,
                    'matched_records_per_hart': [0, 1],
                    'matched_instructions_per_hart': [0, 1],
                    'region_instructions': 10,
                }
                (work / 'stream.json').write_text(json.dumps(stream))
                return stream

            argv = ['benchmark.py', '--output', str(output), '--program', str(program)]
            with patch.object(sys, 'argv', argv), \
                    patch.object(benchmark, 'Layout', return_value=layout), \
                    patch.object(benchmark, 'LAYOUT'), \
                    patch.object(benchmark, 'store'), \
                    patch.object(benchmark, 'reset_case'), \
                    patch.object(benchmark, 'finish_case'), \
                    patch.object(benchmark, 'build_model', return_value=output / 'sim'), \
                    patch.object(benchmark, 'benchmark_programs', return_value=[program]), \
                    patch.object(benchmark, 'prepare_program', side_effect=fake_prepare), \
                    patch.object(benchmark, 'symbols', return_value=labels), \
                    patch.object(benchmark, 'reference_command', return_value=['spike']), \
                    patch.object(benchmark, 'compare_streams', side_effect=fake_compare):
                with self.assertRaisesRegex(RuntimeError, '0x80000008'):
                    benchmark.main()

            stream = json.loads((output / 'runs/sample/stream.json').read_text())
            self.assertFalse(stream['passed'])
            self.assertFalse(stream['memory_checked'])
            self.assertIn('0x80000008', stream['error'])

    def test_external_memory_soc_rejected_before_compiling_model(self):
        from verification import benchmark

        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)
            layout = SimpleNamespace(
                config_path=output / 'external.toml',
                external_memory=True,
                core={'retirement_stream': True},
            )
            argv = ['benchmark.py', '--output', str(output)]
            with patch.object(sys, 'argv', argv), \
                    patch.object(benchmark, 'Layout', return_value=layout), \
                    patch.object(benchmark, 'LAYOUT'), \
                    patch.object(benchmark, 'build_model') as build_model, \
                    patch.object(benchmark, 'prepare_program') as prepare:
                with self.assertRaisesRegex(ValueError, 'requires on-chip RAM'):
                    benchmark.main()
            build_model.assert_not_called()
            prepare.assert_not_called()

    def test_counter_attempt_discards_earlier_results_before_building(self):
        import minimal_benchmark

        layout = SimpleNamespace(core={'capabilities': {'benchmark_counters': True}},
                                 software_target={'compiler': {'march': 'rv32i_zicsr'}},
                                 digest=lambda: 'digest')
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)
            work = output / 'runs/sample'
            work.mkdir(parents=True)
            for name in ('stream.json', 'metrics.json', 'sample.hex'):
                (work / name).write_text('earlier run\n')
            args = SimpleNamespace(program=[output / 'sample.c'], output=output, profile=False, cache_opt=False)
            with patch.object(minimal_benchmark, 'store'), patch.object(
                    minimal_benchmark, 'build_model', side_effect=RuntimeError('build failed')):
                with self.assertRaisesRegex(RuntimeError, 'build failed'):
                    minimal_benchmark.run_suite(layout, args)
            for name in ('stream.json', 'metrics.json', 'sample.hex'):
                self.assertFalse((work / name).exists(), name)

    def test_secondary_tile_without_stream_falls_back_to_slot0_counters(self):
        import minimal_benchmark
        from verification import benchmark

        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)
            program = output / 'sample.c'
            program.write_text('void benchmark_main(void) {}\n')
            slot0 = SimpleNamespace(
                core={'retirement_stream': True, 'capabilities': {'benchmark_counters': True}},
                core_path=output / 'slot0.toml',
                tile={'capabilities': {'benchmark_profile_prefix': 'PROFILE_SLOT0'}},
                cache_components={},
            )
            slot1 = SimpleNamespace(
                core={'retirement_stream': False, 'capabilities': {'benchmark_counters': False}},
                core_path=output / 'slot1.toml',
                tile={'capabilities': {}},
                cache_components={},
            )
            layout = SimpleNamespace(
                name='mixed_array',
                config_path=output / 'mixed.toml',
                config={'num_tiles': 2},
                core={'retirement_stream': False, 'capabilities': {}},
                core_path=output / 'slot0.toml',
                multitile=True,
                external_memory=False,
                tiles=[slot0, slot1],
                tile_records=[{'slot': 0, 'hart_id': 0}, {'slot': 1, 'hart_id': 1}],
                memory={'ram_base': 0x80000000, 'ram_bytes': 32},
                software_target={'compiler': {'march': 'rv32i_zicsr', 'abi': 'ilp32'}},
                digest=lambda: 'digest-mixed',
            )
            labels = {
                'benchmark_counter_start': 0x80000000,
                'benchmark_counter_end': 0x80000008,
                'benchmark_status': 0x80000000,
                'benchmark_checksum': 0x80000004,
                'benchmark_cycles': 0x80000008,
                'benchmark_instructions': 0x8000000c,
            }

            def fake_execute(command, log, timeout=180):
                dump = Path(next(arg[len('+DUMP='):] for arg in command if str(arg).startswith('+DUMP=')))
                dump.parent.mkdir(parents=True, exist_ok=True)
                words = [0x600D600D, 0x1234, 40, 20, 0, 0, 0, 0]
                dump.write_text(''.join(f'{w:08x}\n' for w in words))
                log.write_text('PROFILE_SLOT0 cycles=40 loads=5\n')

            argv = ['benchmark.py', '--output', str(output), '--program', str(program)]
            with patch.object(sys, 'argv', argv), \
                    patch.object(benchmark, 'Layout', return_value=layout), \
                    patch.object(benchmark, 'LAYOUT'), \
                    patch.object(benchmark, 'store'), \
                    patch.object(minimal_benchmark, 'store'), \
                    patch.object(minimal_benchmark, 'benchmark_programs', return_value=[program]), \
                    patch.object(minimal_benchmark, 'build_model', return_value=output / 'sim'), \
                    patch.object(minimal_benchmark, 'build_program', return_value=(labels, 'img-sha')), \
                    patch.object(minimal_benchmark, 'execute', side_effect=fake_execute):
                benchmark.main()

            result = json.loads((output / 'results.json').read_text())
            self.assertEqual(result['tiles'], layout.tile_records)
            self.assertEqual(result['benchmarks'][0]['profile'], {'cycles': 40, 'loads': 5})


if __name__ == '__main__':
    unittest.main()
