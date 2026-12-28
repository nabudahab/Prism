"""Check case expansion, shared case files, software input metadata and the program runner.

Cases expand over matrix axes, repository globs and stress seeds. Included
case files append cases. Input preparation resolves ELF symbols and images.
Models are keyed by elaboration values, and run_program picks the streamed or
final-RAM comparison by hart count and retirement streams, and boots
applications from the boot service ROM. The simulator, Spike and model builds
are mocked.
Run: PYTHONPATH=.:verification python3 -m unittest tests.test_program_records
"""
import contextlib
from dataclasses import replace
import io
from pathlib import Path
from types import SimpleNamespace
import tempfile
import unittest
from unittest.mock import patch

from tests.soc_inputs import fixture_path
from scripts.build import bench_cases
from scripts.build.objects import Bench, bench as load_bench

ROOT = Path(__file__).resolve().parents[1]
ASSEMBLY_RUNNER = {'program': 'assembly', 'accepts_latency': True, 'finish_on_wfi': True, 'cache_dump': True}
SYSTEM_RUNNER = {'program': 'c', 'finish_on_wfi': True}
SYSTEM_BENCH = ROOT / 'testbench/soc/system_tb.sv'


class ExpansionTests(unittest.TestCase):
    """Check expansion of matrices and program sets into distinct cases."""

    def setUp(self):
        (ROOT / 'local').mkdir(exist_ok=True)
        directory = tempfile.TemporaryDirectory(dir=ROOT / 'local', prefix='program-records-')
        self.addCleanup(directory.cleanup)
        self.directory = Path(directory.name)
        self.native_source = self.directory / 'fixture_pipeline_tb.sv'
        self.native_source.write_text('module fixture_pipeline_tb; endmodule\n')
        self.native = Bench(self.native_source, manifest=self.directory / 'bench.toml', top='fixture_pipeline_tb', runner=ASSEMBLY_RUNNER)
        self.system = Bench(SYSTEM_BENCH, manifest=self.directory / 'bench.toml', top='system_tb', runner=SYSTEM_RUNNER)

    def load(self, bench, *records):
        return bench_cases.load_cases(list(records), bench)

    def test_case_extensions_match_hardware_and_compiler(self):
        cases = self.load(self.native,
                          {'name': 'standard', 'when': {'extensions': ['zifencei']}},
                          {'name': 'custom', 'when': {'extensions': ['xexample']}},
                          {'name': 'both', 'when': {'extensions': ['zifencei', 'xexample']}})
        bench = replace(self.native, cases=tuple(cases))
        layout = SimpleNamespace(config={}, peripherals=[], memory={'ram_bytes': 65536},
                                 config_path=self.directory / 'soc.toml', assembly={'peripheral_ports': []},
                                 core={'capabilities': {}},
                                 cache_components={}, fabric={}, boot_service=None,
                                 tile_clock_gaps=lambda: [])

        for march, native, expected in (
                ('rv32i_zifencei', ['i', 'zifencei', 'xexample'], ['standard', 'custom', 'both']),
                ('rv32i', ['i', 'zifencei', 'xexample'], ['custom']),
                ('rv32i_zifencei', ['i', 'zifencei'], ['standard']),
                ('rv32i_zifencei', ['i'], [])):
            with self.subTest(march=march, native=native):
                layout.core['capabilities'] = {'native_extensions': native,
                                               'custom_extensions': ['xexample'] if 'xexample' in native else []}
                layout.software_target = {'compiler': {'march': march}}
                target = bench_cases.layout_target(bench, layout)
                self.assertEqual(list(target.cases), expected)

        with contextlib.redirect_stdout(io.StringIO()) as output:
            target.run(self.directory, None, {})
        self.assertIn('SKIP fixture_pipeline_tb: no applicable cases', output.getvalue())

    def test_sources_expand_in_pattern_order_after_exclusion(self):
        cases = self.load(self.native, {'name': 'set', 'programs': [{
            'name': 'program', 'sources': ['verification/programs/hart_tile/cache_*.asm', 'verification/programs/hart_tile/dirty_eviction.asm'],
            'exclude': ['verification/programs/hart_tile/cache_capacity.asm']}]})
        self.assertEqual([case['name'] for case in cases], ['set/cache_smoke', 'set/dirty_eviction'])
        self.assertEqual({case['case'] for case in cases}, {'set'})
        self.assertEqual(cases[0]['programs'][0]['source'], ROOT / 'verification/programs/hart_tile/cache_smoke.asm')
        self.assertTrue(all(case['programs'][0]['reference'] for case in cases))

    def test_stress_seeds_expand_to_two_digit_names(self):
        cases = self.load(self.native, {'name': 'stress', 'memory_latency': 7,
                                        'programs': [{'name': 'program', 'stress_seeds': 3}]})
        self.assertEqual([case['name'] for case in cases], ['stress/seed00', 'stress/seed01', 'stress/seed02'])
        self.assertEqual([case['programs'][0]['stress_seed'] for case in cases], [0, 1, 2])
        self.assertEqual({case['programs'][0]['stress_length'] for case in cases}, {256})
        self.assertEqual({case['memory_latency'] for case in cases}, {7})

    def test_expanded_names_stay_unique_across_records(self):
        record = {'name': 'set', 'programs': [{'name': 'program', 'stress_seeds': 1}]}
        with self.assertRaisesRegex(ValueError, 'unique'):
            self.load(self.native, record, dict(record))

    def test_a_matrix_equals_its_records_written_out_in_order_with_their_types(self):
        def record(name, mhz, clock_hz, coherent, lat):
            return {'name': name, 'case': 'program',
                    'plusargs': [f'CPU={mhz}', f'RAM={{ram_base}}+{lat}', 'TEXT=<not an axis>'],
                    'parameters': {'CLOCK_HZ': clock_hz, 'RAM_LAT': lat}, 'when': {'coherent': coherent}}

        matrix = {'cpu': [{'mhz': 25, 'hz': 25_000_000}, {'mhz': 50, 'hz': 50_000_000}],
                  'coherent': [False, True], 'lat': [2, 7]}
        expanded = self.load(self.system, {
            **record('run_<cpu.mhz>_<coherent>_<lat>', '<cpu.mhz>', '<cpu.hz>', '<coherent>', '<lat>'),
            'matrix': matrix})
        written = self.load(self.system, *[
            record(f'run_{mhz}_{str(coherent).lower()}_{lat}', mhz, mhz * 1_000_000, coherent, lat)
            for mhz in (25, 50) for coherent in (False, True) for lat in (2, 7)])
        # repr distinguishes True from 1, which compare equal.
        self.assertEqual(repr(expanded), repr(written))

    def test_each_matrix_combination_expands_its_own_program_set(self):
        cases = self.load(self.native, {
            'name': 'set_lat<lat>', 'matrix': {'lat': [2, 7]}, 'memory_latency': '<lat>',
            'programs': [{'name': 'program', 'stress_seeds': 2}]})
        self.assertEqual([(case['name'], case['case'], case['memory_latency']) for case in cases],
                         [('set_lat2/seed00', 'set_lat2', 2), ('set_lat2/seed01', 'set_lat2', 2),
                          ('set_lat7/seed00', 'set_lat7', 7), ('set_lat7/seed01', 'set_lat7', 7)])

    def test_malformed_matrices_name_the_record(self):
        for name, matrix, message in (
                ('run_<lat>', {'lat': []}, r'case run_<lat>: matrix\.lat must be a nonempty array'),
                ('run_<lat>', {'lat': 2}, r'case run_<lat>: matrix\.lat must be a nonempty array'),
                ('run_<lat>', {'lat': [2], 'seed': [1]}, 'case run_<lat>: <seed> is in matrix but unused'),
                ('run_<cpu.mhz>', {'cpu': [{'mhz': 25, 'hz': 1}]},
                 r'case run_<cpu\.mhz>: <cpu\.hz> is in matrix but unused'),
                ('run_<ram>_<lat>', {'lat': [2]}, 'case run_<ram>_<lat>: <ram> is not a matrix axis or field'),
                ('run_<cpu>', {'cpu': [{'mhz': 25}]}, 'case run_<cpu>: <cpu> is not a matrix axis or field'),
                ('run', {'lat': [{}]}, r'case run: matrix\.lat has an empty table or repeats a placeholder'),
                ('run_<a.b>', {'a': [{'b': 2}], 'a.b': [3]}, r'matrix\.a\.b has an empty table or repeats'),
                ('run_<a.b>', {'a.b': [3], 'a': [{'b': 2}]}, r'matrix\.a has an empty table or repeats'),
                ('run_<lat>', {'lat': [2, 2]}, 'case run_2: name must be unique')):
            with self.subTest(name=name, matrix=matrix), self.assertRaisesRegex(ValueError, message):
                self.load(self.system, {'name': name, 'matrix': matrix})
        with self.assertRaisesRegex(ValueError, 'case run: name must be unique'):
            self.load(self.system, {'name': 'run', 'matrix': {'lat': [2, 7]}, 'parameters': {'RAM_LAT': '<lat>'}})

    def test_malformed_sets_fail_before_builds(self):
        duplicate = self.directory / 'duplicate'
        for folder in ('a', 'b'):
            (duplicate / folder).mkdir(parents=True)
            (duplicate / folder / 'same.asm').write_text('wfi\n')
        relative = str(duplicate.relative_to(ROOT))
        cases = (
            ({'sources': ['verification/programs/none/*.asm']}, 'matches no file'),
            ({'sources': [str(ROOT / 'verification/programs/hart_tile/*.asm')]}, 'relative to the repository root'),
            ({'sources': ['../verification/programs/*.asm']}, 'relative to the repository root'),
            ({'sources': ['verification/programs/hart_tile/cache_smoke.asm'],
              'exclude': ['verification/programs/hart_tile/cache_smoke.asm']}, 'removes every source'),
            ({'sources': [relative + '/*/same.asm']}, 'share the stem'),
            ({'sources': 'verification/programs/hart_tile/*.asm'}, 'sources must be a list'),
            ({'source': 'x.asm', 'exclude': ['verification/programs/*.asm']}, 'exclude applies'),
            ({'source': 'x.asm', 'stress_length': 8}, 'stress_length applies'),
            ({'source': str(ROOT / 'verification/programs/hart_tile/cache_smoke.asm'),
              'sources': ['verification/programs/hart_tile/cache_smoke.asm']}, 'one of source, sources'),
            ({'stress_seeds': 0}, 'stress_seeds must be'),
            ({'stress_seeds': 65}, 'stress_seeds must be'),
            ({'stress_seeds': 1, 'stress_length': 4096}, 'stress_length must be'),
            ({'stress_seeds': 1, 'kind': 'image', 'region': 'ram'}, 'RAM program'),
        )
        for fields, message in cases:
            with self.subTest(fields=fields), self.assertRaisesRegex(ValueError, message):
                self.load(self.native, {'name': 'bad', 'programs': [{'name': 'program', **fields}]})
        with self.assertRaisesRegex(ValueError, 'only one program input'):
            self.load(self.native, {'name': 'bad', 'programs': [
                {'name': 'one', 'stress_seeds': 1}, {'name': 'two', 'stress_seeds': 1}]})

    def test_reference_defaults_to_program_records_only(self):
        # Both cases carry the same C source. Only one selects the bench's
        # program mode, which makes a reference run the default.
        source = str(ROOT / 'benchmarks/binary_search.c')
        program, other = self.load(self.system,
                                   {'name': 'run', 'case': 'program', 'programs': [{'name': 'app', 'source': source}]},
                                   {'name': 'other', 'programs': [{'name': 'app', 'source': source}]})
        self.assertTrue(program['programs'][0]['reference'])
        self.assertNotIn('reference', other['programs'][0])
        opted_out = self.load(self.system, {'name': 'run', 'case': 'program', 'programs': [
            {'name': 'app', 'source': source, 'reference': False}]})[0]
        self.assertIsNone(bench_cases.reference_program(opted_out))
        native = self.load(self.native, {'name': 'run', 'programs': [
            {'name': 'program', 'source': str(ROOT / 'verification/programs/hart_tile/cache_smoke.asm')}]})[0]
        self.assertTrue(native['programs'][0]['reference'])

    def test_program_record_keys_are_checked(self):
        assembly = str(ROOT / 'verification/programs/hart_tile/cache_smoke.asm')
        c_source = str(ROOT / 'benchmarks/binary_search.c')
        cases = (
            (self.system, {'programs': [{'name': 'app', 'source': c_source, 'reference': True}]}, 'reference applies'),
            (self.system, {'max_instructions': 10, 'programs': [{'name': 'app', 'source': c_source}]},
             'max_instructions'),
            (self.system, {'case': 'program', 'memory_latency': 2,
                           'programs': [{'name': 'app', 'source': c_source}]}, 'memory_latency'),
            (self.system, {'case': 'program', 'programs': [{'name': 'app', 'stress_seeds': 1}]}, 'RAM-linked'),
            (self.native, {'programs': [{'name': 'program', 'source': c_source}]}, 'RAM-linked assembly'),
            (self.native, {'plusargs': ['TRACE=x.csv'], 'programs': [{'name': 'program', 'source': assembly}]},
             'supplies TRACE'),
            (self.system, {'case': 'program', 'plusargs': ['+FINISH_ON_WFI'],
                           'programs': [{'name': 'app', 'source': c_source}]}, 'supplies FINISH_ON_WFI'),
            (self.system, {'case': 'program', 'programs': [{'name': 'app', 'source': c_source,
                                                            'parameter': 'MEM_INIT_FILE'}]}, 'IMAGE, not parameter'),
            (self.system, {'programs': [{'name': 'app', 'kind': 'application', 'source': c_source,
                                         'reference': True}]}, 'passes as image'),
        )
        for bench, fields, message in cases:
            with self.subTest(fields=fields), self.assertRaisesRegex(ValueError, message):
                self.load(bench, {'name': 'bad', **fields})


class IncludeTests(unittest.TestCase):
    """Check case include order and resolution of paths relative to each include."""

    def setUp(self):
        (ROOT / 'local').mkdir(exist_ok=True)
        directory = tempfile.TemporaryDirectory(dir=ROOT / 'local', prefix='program-include-')
        self.addCleanup(directory.cleanup)
        self.directory = Path(directory.name)
        (self.directory / 'shared').mkdir()
        (self.directory / 'shared/program.asm').write_text('csrwi mie, 0\nwfi\n')
        (self.directory / 'shared/cases.toml').write_text(
            '[[cases]]\nname = "shared"\n[[cases.programs]]\nname = "program"\nsource = "program.asm"\n')

    def describe(self, text):
        path = self.directory / 'bench.toml'
        source = self.directory / 'fixture_tb.sv'
        source.write_text('module fixture_tb; endmodule\n')
        path.write_text(f'source = "{source}"\n' + text)
        return load_bench(path, None)

    def test_included_records_follow_local_records_with_their_own_relative_paths(self):
        selected = self.describe('include = "shared/cases.toml"\ncase = "shared"\n'
                                 '[[cases]]\nname = "directed"\ncase = ""\n')
        self.assertEqual([case['name'] for case in selected.cases], ['directed', 'shared'])
        self.assertEqual(selected.cases[1]['programs'][0]['source'], self.directory / 'shared/program.asm')
        self.assertEqual(selected.case_name, 'shared')
        self.assertEqual([case['name'] for case in self.describe('include = ["shared/cases.toml"]\n').cases],
                         ['shared'])

    def test_an_included_matrix_expands_before_its_paths_resolve(self):
        program = self.directory / 'shared/program.asm'
        memory = ROOT / 'source/soc/memory.toml'
        for source, value in (('<file.path>.asm', 'program'), ('<file.path>', str(program))):
            (self.directory / 'shared/cases.toml').write_text(
                '[[cases]]\nname = "shared_<file.name>"\nmemory = "<file.memory>"\nplusargs = ["DATE=<file.date>"]\n'
                f'matrix = {{ file = [{{ name = "a", path = "{value}", memory = "{memory}", date = 2026-01-31 }}] }}\n'
                f'[[cases.programs]]\nname = "program"\nsource = "{source}"\n')
            with self.subTest(source=source):
                case, = self.describe('include = "shared/cases.toml"\ncase = "shared_a"\n').cases
                self.assertEqual((case['name'], case['memory'], case['plusargs'], case['programs'][0]['source']),
                                 ('shared_a', memory, ['DATE=2026-01-31'], program))

    def test_included_matrix_errors_name_their_file_and_keep_the_schema(self):
        for text, message in (('matrix = { lat = [] }\n', r'shared/cases\.toml: case run_<lat>: matrix\.lat must be'),
                              ('matrix = { lat = [{ p = {} }] }\nparameters = "<lat.p>"\n',
                               r'shared/cases\.toml: cases\[0\]\.parameters must be a table')):
            (self.directory / 'shared/cases.toml').write_text('[[cases]]\nname = "run_<lat>"\n' + text)
            with self.subTest(text=text), self.assertRaisesRegex(ValueError, message):
                self.describe('include = "shared/cases.toml"\n')

    def test_bad_includes_are_rejected(self):
        (self.directory / 'shared/bench.toml').write_text('source = "x.sv"\n[[cases]]\nname = "x"\n')
        for text, message in (('include = "absent.toml"\n', 'missing case file'),
                              ('include = 3\n', 'include must name'),
                              ('include = "shared/bench.toml"\n', "unknown key 'source'")):
            with self.subTest(text=text), self.assertRaisesRegex(ValueError, message):
                self.describe(text)


class ModelReuseTests(unittest.TestCase):
    """Verify which elaboration and source inputs identify a reusable program model."""

    def setUp(self):
        self.layout = SimpleNamespace(verify_dir=Path('/verify'), config={'num_tiles': 1},
                                      bench_parameters=lambda source: {'EXTENSIONS': "26'h0001100"})
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        root = Path(directory.name)
        self.native_source = root / 'fixture_pipeline_tb.sv'
        self.native_source.write_text('module fixture_pipeline_tb;\n`include "fixture_case.svh"\nendmodule\n')
        (root / 'fixture_case.svh').write_text('`include "fixture_contract.svh"\n')
        self.native = Bench(self.native_source, top='fixture_pipeline_tb', runner=ASSEMBLY_RUNNER)
        self.system = Bench(SYSTEM_BENCH, top='system_tb', runner=SYSTEM_RUNNER)

    def test_records_that_differ_only_in_program_share_a_model(self):
        first = bench_cases.model_parameters(self.native, {}, self.layout, {'CASE': '"assembly_lat2"'})
        second = bench_cases.model_parameters(self.native, {}, self.layout, {'CASE': '"stress_lat7"'})
        self.assertEqual(first, {'EXTENSIONS': "26'h0001100", 'PROGRAM': '1'})
        self.assertEqual(bench_cases.model_directory(self.native, self.layout, first),
                         bench_cases.model_directory(self.native, self.layout, second))
        system = bench_cases.model_parameters(self.system, {}, self.layout, {'CASE': '"program"', 'RAM_LAT': 3})
        self.assertEqual(system['CASE'], '"program"')
        self.assertEqual(system['NUM_HARTS'], '1')
        self.assertEqual(system['RAM_LAT'], '3')

    def test_elaboration_values_bench_and_layout_select_distinct_models(self):
        base = bench_cases.model_directory(self.system, self.layout, {'RAM_LAT': '1'})
        self.assertTrue(base.is_relative_to(Path('/verify/models')))
        self.assertTrue(base.name.startswith('system_tb-'))
        other = SimpleNamespace(**{**vars(self.layout), 'verify_dir': Path('/other')})
        for directory in (bench_cases.model_directory(self.system, self.layout, {'RAM_LAT': '7'}),
                          bench_cases.model_directory(self.native, self.layout, {'RAM_LAT': '1'}),
                          bench_cases.model_directory(self.system, other, {'RAM_LAT': '1'})):
            self.assertNotEqual(directory.name, base.name)

    def test_program_model_compiles_through_the_model_cache(self):
        with tempfile.TemporaryDirectory() as directory:
            layout = SimpleNamespace(**{**vars(self.layout), 'verify_dir': Path(directory),
                                        'verilator_flags': lambda: []})
            with patch('scripts.run_sv_test.design', return_value=([Path('a.sv')], [], [])), \
                    patch.object(bench_cases.artifacts, 'store') as store, \
                    patch.object(bench_cases.artifacts, 'compile_model') as compile_model:
                simulate = bench_cases.program_model(self.native, layout, {'PROGRAM': '1'})
                store.return_value.bind.assert_called_once_with(layout.verify_dir)
            command = compile_model.call_args.args[0]
            model = Path(command[command.index('--Mdir') + 1])
            self.assertEqual(simulate, model / 'simulate')
            self.assertEqual(model, bench_cases.model_directory(self.native, layout, {'PROGRAM': '1'}))
            self.assertIn('-GPROGRAM=1', command)
            # Case includes reach the fingerprint through the build's own dependency list.
            self.assertEqual(compile_model.call_args.args[1:], (model.parent / f'{model.name}.compile.log',))
            self.assertIn('-I' + str(self.native.source.parent), command)


class CounterBenchmarkTests(unittest.TestCase):
    """Check that a tile or its core supplies elaboration parameters for the counter runner."""

    def test_scalar_and_slot0_tile_supply_generic_benchmark_parameters(self):
        from verification import minimal_benchmark

        with tempfile.TemporaryDirectory() as directory, patch.object(minimal_benchmark, 'execute') as execute:
            generated = Path(directory) / 'generated'
            generated.mkdir()
            (generated / 'tile_selection.vh').write_text('`define PRISM_NUM_HARTS 1\n')
            slot0 = SimpleNamespace(tile={'capabilities': {'benchmark_parameters': {'EXTRA_COUNTERS': 1}}})
            slot1 = SimpleNamespace(tile={'capabilities': {'benchmark_parameters': {'OTHER_COUNTERS': 1}}})
            layout = SimpleNamespace(files=[], manifests=[], multitile=False, generated=generated,
                                     verilator_flags=lambda: [], bench_parameters=lambda source: {},
                                     tile=slot0.tile, tiles=[slot0, slot1])
            minimal_benchmark.build_model(layout, Path(directory) / 'scalar', ram_latency=9)
            self.assertIn('-GEXTRA_COUNTERS=1', execute.call_args.args[0])
            self.assertIn('-GRAM_LAT=9', execute.call_args.args[0])

            layout.multitile = True
            minimal_benchmark.build_model(layout, Path(directory) / 'array-slot0', ram_latency=9)
            self.assertIn('-GEXTRA_COUNTERS=1', execute.call_args.args[0])
            self.assertNotIn('-GOTHER_COUNTERS=1', execute.call_args.args[0])

            core = SimpleNamespace(tile={}, core={'benchmark': {'parameters': {'CORE_COUNTERS': 1}}})
            layout.tiles = [core, slot1]
            minimal_benchmark.build_model(layout, Path(directory) / 'array-core', ram_latency=9)
            self.assertIn('-GCORE_COUNTERS=1', execute.call_args.args[0])

            layout.tiles = [SimpleNamespace(tile={'capabilities': {}}), slot1]
            minimal_benchmark.build_model(layout, Path(directory) / 'array-plain', ram_latency=9)
            self.assertNotIn('-GEXTRA_COUNTERS=1', execute.call_args.args[0])
            self.assertNotIn('-GOTHER_COUNTERS=1', execute.call_args.args[0])


class ProgramRunnerTests(unittest.TestCase):
    """Exercise the retirement stream, final RAM and booted application checks and
    their diagnostics."""

    def setUp(self):
        (ROOT / 'local').mkdir(exist_ok=True)
        directory = tempfile.TemporaryDirectory(dir=ROOT / 'local', prefix='program-runner-')
        self.addCleanup(directory.cleanup)
        self.output = Path(directory.name)
        self.native_source = self.output / 'fixture_pipeline_tb.sv'
        self.native_source.touch()
        self.native = Bench(self.native_source, manifest=self.output / 'bench.toml', top='fixture_pipeline_tb', runner=ASSEMBLY_RUNNER)
        self.system = Bench(SYSTEM_BENCH, manifest=self.output / 'bench.toml', top='system_tb', runner=SYSTEM_RUNNER)

    def layout(self, harts, streams=True):
        return SimpleNamespace(config={'num_tiles': harts}, verify_dir=self.output / 'verify',
                               bench_parameters=lambda source: {}, core={'retirement_stream': streams},
                               memory={'ram_base': 0}, boot_service={'name': 'loader'})

    def run_program(self, bench, record, harts, spike_dump=True, records=True, image='00000000\n', **mocks):
        case = bench_cases.load_cases([record], bench)[0]
        work = self.output / 'inputs' / case['programs'][0]['name']
        work.mkdir(parents=True, exist_ok=True)
        (work / 'image.hex').write_text(image)
        (work / 'rtl.hex').write_text('0\n')
        if spike_dump:
            (work / 'spike.hex').write_text('0\n')
        defaults = {'compare_streams': None, 'reference_command': ['spike'], 'compare_memory': [],
                    'execute': None}
        defaults.update(mocks)
        with contextlib.ExitStack() as stack:
            stack.enter_context(patch.object(bench_cases, 'prepare', return_value=({'CASE': '"x"'}, [],
                                                                                    work / 'image.hex')))
            stack.enter_context(patch.object(bench_cases, 'program_model', return_value=Path('/model/simulate')))
            stack.enter_context(patch.object(bench_cases.artifacts, 'finish_case'))
            stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
            boot = stack.enter_context(patch('scripts.run_sv_test.boot_rom', return_value=self.output / 'boot'))
            streams = stack.enter_context(patch('verification.stream_compare.compare_streams',
                                                side_effect=defaults['compare_streams']))
            reference = stack.enter_context(patch('verification.program_io.reference_command',
                                                  return_value=defaults['reference_command']))
            memory = stack.enter_context(patch('verification.program_io.compare_memory',
                                               return_value=defaults['compare_memory']))
            stack.enter_context(patch('verification.program_io.record_comparison'))
            final = stack.enter_context(patch('verification.program_io.run_reference'))
            execute = stack.enter_context(patch.object(bench_cases.artifacts, 'execute',
                                                       side_effect=defaults['execute']))
            model = stack.enter_context(patch.object(bench_cases, 'model_parameters',
                                                     side_effect=lambda bench, case, layout, parameters: parameters))
            mocked = SimpleNamespace(streams=streams, reference=reference, final=final, execute=execute,
                                     memory=memory, boot=boot, model=model)
            try:
                bench_cases.run_program(bench, case, self.layout(harts, records), self.output)
            finally:
                self.mocked = mocked
        return work

    def native_record(self, **fields):
        return {'name': 'set', 'memory_latency': 7, 'max_instructions': 10000, 'programs': [
            {'name': 'program', 'sources': ['verification/programs/hart_tile/cache_smoke.asm']}], **fields}

    def test_one_hart_streams_retirements_and_supplies_the_plusargs(self):
        work = self.run_program(self.native, self.native_record(), harts=4)
        command = self.mocked.streams.call_args.args[0]
        self.assertEqual(command[0], Path('/model/simulate'))
        for value in ('+FINISH_ON_WFI', f'+IMAGE={work / "image.hex"}', '+TRACE={trace}',
                      f'+DUMP={work / "rtl.hex"}', '+LATENCY=7', f'+CACHE_DUMP={work / "caches.csv"}'):
            self.assertIn(value, command)
        self.assertEqual(self.mocked.reference.call_args.kwargs['harts'], 1)
        self.assertTrue(self.mocked.reference.call_args.kwargs['rtl_input'])
        self.assertEqual(self.mocked.streams.call_args.kwargs['max_instructions'], 10000)
        self.mocked.final.assert_not_called()
        self.mocked.execute.assert_not_called()

    def test_a_stream_mismatch_names_the_record_program_and_first_difference(self):
        mismatch = 'instruction 3 (Spike PC 0x00000008): rd_value: RTL=0x1, Spike=0x2'
        with self.assertRaises(RuntimeError) as raised:
            self.run_program(self.native, self.native_record(), harts=1,
                             compare_streams=RuntimeError(mismatch))
        self.assertIn('fixture_pipeline_tb case=set/cache_smoke program=verification/programs/hart_tile/cache_smoke.asm: ' + mismatch,
                      str(raised.exception))

    def test_a_failed_spike_reports_its_exit_instead_of_the_missing_dump(self):
        failure = 'spike exited with status 134; see spike.log'
        with self.assertRaises(RuntimeError) as raised:
            self.run_program(self.native, self.native_record(), harts=1, spike_dump=False,
                             compare_streams=RuntimeError(failure))
        self.assertIn('program=verification/programs/hart_tile/cache_smoke.asm: ' + failure, str(raised.exception))
        self.mocked.memory.assert_not_called()

    def test_a_final_ram_mismatch_fails_after_a_matching_stream(self):
        with self.assertRaisesRegex(RuntimeError, 'program=.*: memory 0x00000004: RTL=0x1, Spike=0x2'):
            self.run_program(self.native, self.native_record(), harts=1,
                             compare_memory=['memory 0x00000004: RTL=0x1, Spike=0x2'])

    def system_record(self):
        return {'name': 'shared', 'case': 'program', 'programs': [
            {'name': 'app', 'source': str(ROOT / 'verification/programs/multihart_memory.c')}]}

    def test_several_harts_stream_records_through_the_memory_model(self):
        from verification.memory_model import MemoryModel
        work = self.run_program(self.system, self.system_record(), harts=2)
        command = self.mocked.streams.call_args.args[0]
        self.assertIn('+TRACE={trace}', command)
        self.assertIn(f'+DUMP={work / "rtl.hex"}', command)
        self.assertEqual(self.mocked.streams.call_args.kwargs['harts'], 2)
        observer = self.mocked.streams.call_args.kwargs['observer']
        self.assertIsInstance(observer, MemoryModel)
        self.assertEqual(self.mocked.reference.call_args.kwargs['harts'], 2)
        self.assertTrue(self.mocked.reference.call_args.kwargs['rtl_input'])
        self.assertIs(self.mocked.memory.call_args.kwargs['model'], observer)
        self.mocked.final.assert_not_called()
        self.mocked.execute.assert_not_called()

    def test_harts_without_records_compare_final_ram_inside_the_bench(self):
        def simulate(command, log, **options):
            log.write_text('PASS system_tb program\n')
        for harts in (1, 2):
            with self.subTest(harts=harts):
                work = self.run_program(self.system, self.system_record(), harts=harts, records=False,
                                        execute=simulate)
                self.mocked.streams.assert_not_called()
                self.mocked.final.assert_called_once()
                command = self.mocked.execute.call_args.args[0]
                self.assertIn(f'+EXPECTED={work / "spike.hex"}', command)
                self.assertIn(f'+EXPECTED_MASK={work / "spike.mask"}', command)
                self.assertNotIn('+TRACE={trace}', command)
                self.assertFalse(any(str(value).startswith('+LATENCY') for value in command))

    def application_record(self):
        return {'name': 'parallel', 'case': 'coherent_program', 'image': '{app.image}', 'programs': [
            {'name': 'app', 'kind': 'application', 'source': str(ROOT / 'benchmarks/parallel.c'),
             'reference': True}]}

    def test_an_application_boots_from_the_boot_service_rom_on_both_sides(self):
        self.run_program(self.system, self.application_record(), harts=2, records=True)
        self.mocked.boot.assert_called_once()
        self.assertEqual(self.mocked.reference.call_args.kwargs['boot'], self.output / 'boot')
        parameters = self.mocked.model.call_args.args[3]
        self.assertEqual(parameters['BOOT_ROM_INIT_FILE'], f'"{self.output / "boot/boot_rom.mem"}"')
        self.assertEqual(self.mocked.streams.call_args.kwargs['harts'], 2)

    def test_spike_gets_the_filled_ram_after_the_application_payload(self):
        record = self.application_record()
        record['programs'][0]['fill_word'] = 0x12345678
        for harts in (1, 2):
            with self.subTest(harts=harts):
                self.run_program(self.system, record, harts=harts, image='00000000\n12345678\n')
                path = self.mocked.reference.call_args.kwargs.get('ram_image')
                self.assertIsNotNone(path)
                self.assertEqual(path.read_bytes(), bytes(4) + bytes.fromhex('78563412'))

    def test_an_application_compares_only_where_every_tile_streams_and_a_boot_service_runs(self):
        case = bench_cases.load_cases([self.application_record()], self.system)[0]
        self.assertIsNotNone(bench_cases.reference_program(case, self.layout(2, streams=True)))
        self.assertIsNone(bench_cases.reference_program(case, self.layout(2, streams=False)))
        layout = self.layout(2, streams=True)
        layout.boot_service = None
        self.assertIsNone(bench_cases.reference_program(case, layout))
        native = bench_cases.load_cases([self.native_record()], self.native)[0]
        self.assertIsNotNone(bench_cases.reference_program(native, self.layout(1, streams=False)))

    def test_a_multi_hart_mismatch_reports_the_bench_message(self):
        def simulate(command, log, **options):
            log.write_text('Fatal: System RAM mismatch at 00000040: got 00000001 expected 00000002\n')
            raise RuntimeError('Simulator reported a failure')
        with self.assertRaisesRegex(RuntimeError, 'case=shared program=verification/programs/multihart_memory.c: '
                                                  'Fatal: System RAM mismatch at 00000040'):
            self.run_program(self.system, self.system_record(), harts=2, records=False, execute=simulate)


class ProgramMetadataTests(unittest.TestCase):
    """Check substitution of ELF symbols and image paths into system cases."""

    def setUp(self):
        (ROOT / 'build').mkdir(exist_ok=True)
        directory = tempfile.TemporaryDirectory(dir=ROOT / 'build', prefix='s1-metadata-')
        self.addCleanup(directory.cleanup)
        self.output = Path(directory.name)
        self.bench = load_bench(ROOT / 'testbench/soc/system_tb.toml', None)
        self.layout = SimpleNamespace(root=ROOT, config_path=fixture_path('scalar'),
                                      memory={'ram_base': 0x80000000, 'ram_bytes': 64},
                                      peripherals=(), boot_service=None,
                                      software_target={'compiler': {'march': 'rv32im_zicsr_zifencei'}})

    def record(self, program, **options):
        return bench_cases.load_cases([{'name': 'probe', 'programs': [program], **options}], self.bench)[0]

    def test_raw_symbols_preserve_the_elf_and_expand_addresses_and_absolute_counts(self):
        record = self.record({'name': 'app', 'kind': 'image', 'region': 'ram',
                              'source': str(ROOT / 'verification/programs/base/traps/ecall.asm'),
                              'symbols': ['trap_signature', 'expected_traps'],
                              'defines': ['TEST_RAM_BASE={ram_base}']},
                             plusargs=['SIGNATURE={app.hex.trap_signature}',
                                       'EXPECTED_TRAPS={app.symbol.expected_traps}'])
        with patch('scripts.build_image.build') as build, \
                patch.object(bench_cases.subprocess, 'check_output',
                             return_value='80000100 B trap_signature\n00000002 A expected_traps\n'):
            _, arguments, image = bench_cases.prepare(self.bench, record, self.layout, self.output)
        self.assertEqual(arguments, ['SIGNATURE=80000100', 'EXPECTED_TRAPS=2'])
        self.assertIsNone(image)
        self.assertEqual(build.call_args.kwargs['elf_output'], self.output / 'inputs/app/program.elf')
        self.assertEqual(build.call_args.kwargs['defines'], ['TEST_RAM_BASE=2147483648'])

    def test_a_requested_missing_symbol_fails_before_simulation(self):
        record = self.record({'name': 'app', 'kind': 'image', 'region': 'ram',
                              'source': str(ROOT / 'verification/programs/base/traps/ecall.asm'), 'symbols': ['absent']})
        with patch('scripts.build_image.build'), \
                patch.object(bench_cases.subprocess, 'check_output', return_value=''), \
                self.assertRaisesRegex(ValueError, "ELF symbol 'absent' is missing"):
            bench_cases.prepare(self.bench, record, self.layout, self.output)

    def test_program_case_ram_input_is_built_with_the_selected_layout(self):
        record = self.record({'name': 'app', 'kind': 'ram',
                              'source': str(ROOT / 'benchmarks/binary_search.c')}, case='program')
        with patch('verification.program_io.prepare_program') as prepare_program:
            _, arguments, image = bench_cases.prepare(self.bench, record, self.layout, self.output)
        self.assertEqual(arguments, [])
        self.assertEqual(image, self.output / 'inputs/app/image.hex')
        self.assertIs(prepare_program.call_args.kwargs['layout'], self.layout)

    def test_only_one_input_can_drive_a_spike_comparison(self):
        app = {'name': 'first', 'kind': 'application', 'reference': True,
               'source': str(ROOT / 'benchmarks/parallel.c')}
        case = {'name': 'conflict', 'image': '{first.image}', 'programs': [app, dict(app, name='second')]}
        with self.assertRaisesRegex(ValueError, 'conflict.*one.*reference'):
            bench_cases.load_cases([case], self.bench)

    def test_reference_and_rtl_must_start_with_the_same_image(self):
        def build(kind, directory, source, **options):
            value = 1 if directory.name == 'first' else 2
            (directory / 'program.bin').write_bytes(value.to_bytes(4, 'little'))

        self.layout.boot_service = Path('service.toml')
        self.layout.core = {'retirement_stream': True}
        self.layout.external_memory = False
        app = {'name': 'first', 'kind': 'application', 'reference': True,
               'source': str(ROOT / 'benchmarks/parallel.c')}
        other = dict(app, name='second', reference=False)
        record = {'name': 'pair', 'image': '{second.image}', 'programs': [app, other]}
        case = bench_cases.load_cases([record], self.bench)[0]
        with patch('scripts.firmware.build', side_effect=build):
            with self.assertRaisesRegex(ValueError, 'pair.*image.*first'):
                bench_cases.prepare(self.bench, case, self.layout, self.output)
            for path in ('{first.image}', '{output}/inputs/first/image.hex'):
                with self.subTest(path=path):
                    _, _, image = bench_cases.prepare(self.bench, dict(case, image=path), self.layout, self.output)
                    self.assertEqual(image, self.output / 'inputs/first/image.hex')

    def test_invalid_reference_and_fill_metadata_fail_before_builds(self):
        source = str(ROOT / 'benchmarks/binary_search.c')
        for fields, message in (({'reference': 1}, 'reference'),
                                ({'fill_word': -1}, 'fill_word'),
                                ({'fill_word': 2**32}, 'fill_word'),
                                ({'symbols': [1]}, 'symbols')):
            with self.subTest(fields=fields), self.assertRaisesRegex(ValueError, message):
                self.record({'name': 'app', 'source': source, **fields})


if __name__ == '__main__':
    unittest.main()
