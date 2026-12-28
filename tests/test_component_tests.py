"""Check component test metadata, source ownership and bounded failure logs.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_component_tests
"""
import contextlib
import io
import os
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from tests.soc_inputs import fixture_input, fixture_path, fixture_tile
from scripts.build import component_tests
from scripts.build.components import Components
from scripts.build.objects import design
from scripts.build import artifacts


class ComponentTestDispatchTests(unittest.TestCase):
    """Exercise runner validation, tool prerequisites and artifact-session inheritance."""

    def test_runner_lists_are_validated_before_dispatch(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            manifest = root / 'component.toml'
            (root / 'check.py').write_text('raise SystemExit(0)\n')
            for field in ('arguments', 'requires'):
                for value in ('--check', 7, True, {}, [7], ['']):
                    with self.subTest(field=field, value=value):
                        record = {'test_runners': [{'script': 'check.py', field: value}]}
                        with self.assertRaisesRegex(ValueError, field + ' must be a list'):
                            component_tests.validate(manifest, record)
            for arguments, requires in (([], []), (['--check'], ['verilator'])):
                component_tests.validate(manifest, {'test_runners': [
                    {'script': 'check.py', 'arguments': arguments, 'requires': requires}]})

    def test_spike_prerequisite_checks_adapter_headers_and_link_libraries(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            libraries = root / 'lib'
            with patch.dict(os.environ, SPIKE_ROOT=str(root), SPIKE_LIB=str(libraries)):
                self.assertTrue(component_tests.missing(['spike'], 'reference case'))
                for header in ('riscv/processor.h', 'riscv/simif.h', 'riscv/mmu.h', 'build/config.h'):
                    path = root / header
                    path.parent.mkdir(parents=True, exist_ok=True)
                    path.touch()
                libraries.mkdir()
                for name in ('riscv', 'fesvr', 'softfloat'):
                    (libraries / f'lib{name}.a').touch()
                self.assertTrue(component_tests.missing(['spike'], 'reference case'))
                (libraries / 'libdisasm.so').touch()
                self.assertEqual(component_tests.missing(['spike'], 'reference case'), [])

    def test_runner_prerequisites_skip_optional_tools_and_stop_on_required_tools(self):
        from unittest.mock import Mock
        action = Mock()
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            manifest = root / 'component.toml'
            (root / 'check.py').write_text('raise SystemExit(0)\n')
            optional, required = (
                {'test_runners': [{'script': 'check.py', 'arguments': [name], 'requires': [tool]}]}
                for name, tool in (('optional', 'vivado'), ('required', 'riscv-gcc')))
            with patch.dict(os.environ, VIVADO=str(root / 'absent-vivado'), CROSS_COMPILE=str(root / 'absent-')):
                with contextlib.redirect_stdout(io.StringIO()) as output:
                    skipped = component_tests.run_runners(manifest, optional, root / 'output', action)
                with self.assertRaisesRegex(ValueError, 'check.py required needs riscv-gcc: set CROSS_COMPILE'):
                    component_tests.run_runners(manifest, required, root / 'output', action)
        self.assertEqual(skipped, ['check.py optional: needs vivado (put Vivado on PATH)'])
        self.assertEqual(output.getvalue(), 'SKIP check.py optional: needs vivado (put Vivado on PATH)\n')
        action.run.assert_not_called()

    def test_runner_protects_output_and_passes_session_to_nested_tools(self):
        from unittest.mock import Mock
        root = component_tests.ROOT
        action = Mock()
        action.environment = {}
        (root / 'local').mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(dir=root / 'local') as directory:
            manifest = Path(directory) / 'component.toml'
            script = Path(directory) / 'check.py'
            script.write_text('pass\n')
            output = Path(directory) / 'results'
            record = {'test_runners': [{'script': 'check.py'}]}
            with patch.object(artifacts, 'session', return_value=contextlib.nullcontext()) as session, \
                    patch.dict(os.environ, PRISM_VERIFY_SESSION='session-token', TMPDIR='session-temp'):
                component_tests.run_runners(manifest, record, output, action, config=Path('/soc.toml'))
            session.assert_called_once_with([output])
            self.assertEqual(action.run.call_args.args[0], [sys.executable, script, '--output', output / 'runner0-check'])
            environment = action.run.call_args.kwargs['env']
            self.assertEqual(environment['PRISM_VERIFY_SESSION'], 'session-token')
            self.assertEqual(environment['TMPDIR'], 'session-temp')
            self.assertEqual(environment['CONFIG'], '/soc.toml')
            self.assertEqual(environment['PRISM_COMPONENT_MANIFEST'], str(manifest))

    def test_explicit_entry_omits_unused_sources_and_keeps_selected_dependencies(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'headers').mkdir()
            (root / 'active.sv').write_text('module active; endmodule\n')
            (root / 'dependency.sv').write_text('module dependency; endmodule\n')
            (root / 'dependency.toml').write_text('files = ["dependency.sv"]\ninclude_dirs = ["headers"]\n')
            bench = root / 'probe_tb.sv'
            bench.write_text('module probe_tb; active dut(); endmodule\n')
            manifest = root / 'component.toml'
            manifest.write_text('lint_waivers = ["WIDTHEXPAND"]\n'
                                '[microarchitecture]\nDIV_BITS = 3\n'
                                '[entrypoints.active]\ntop = "active"\nfiles = ["active.sv"]\n'
                                'dependencies = ["dependency.toml"]\n'
                                '[entrypoints.unused]\ntop = "unused"\nfiles = ["absent.sv"]\n'
                                'dependencies = ["absent.toml"]\n')
            with patch.object(artifacts, 'compile_model') as compiler:
                with self.assertRaisesRegex(ValueError, 'exactly one entry point'):
                    component_tests.compile_bench(manifest, bench, root / 'ambiguous')
                compiler.assert_not_called()
                component_tests.compile_bench(manifest, bench, root / 'selected', entrypoint='active')
            command = compiler.call_args.args[0]
            self.assertIn('-Wno-WIDTHEXPAND', command)
            self.assertIn(str(root / 'active.sv'), command)
            self.assertIn(str(root / 'dependency.sv'), command)
            self.assertIn('-I' + str(root / 'headers'), command)
            self.assertNotIn(str(root / 'absent.sv'), command)
            self.assertIn(root / 'dependency.toml', compiler.call_args.kwargs['inputs'])

    def test_malformed_examples_stop_the_compile(self):
        from unittest.mock import Mock
        action = Mock()
        with tempfile.TemporaryDirectory() as directory:
            manifest = Path(directory) / 'component.toml'
            for value in ('main.c', [7], [''], ['absent.c']):
                with self.subTest(examples=value), self.assertRaisesRegex(ValueError, 'examples (must|names)'):
                    component_tests.run_runners(manifest, {'examples': value, 'test_runners': [{'script': 'check.py'}]},
                                                Path(directory), action)
        action.run.assert_not_called()

    def test_component_suite_compiles_each_example_and_needs_gcc(self):
        from unittest.mock import Mock
        names = ('first/read.c', 'second/read.c')
        # A component needs no bench, and a core or cache no test_tile, for its examples alone.
        for entry in ('device', 'core'):
            with self.subTest(entry=entry), tempfile.TemporaryDirectory() as directory:
                root = Path(directory).resolve()
                manifest = root / 'component.toml'
                manifest.write_text(f'examples = ["{names[0]}", "{names[1]}"]\n'
                                    f'[entrypoints.{entry}]\ntop = "example"\nfiles = ["example.sv"]\n')
                (root / 'example.sv').touch()
                for name in names:
                    (root / name).parent.mkdir()
                    (root / name).touch()
                self.assertEqual(design(manifest).kind, 'component')
                action = Mock(record={})
                with patch.object(component_tests, 'missing', return_value=[]) as missing, \
                        patch.dict(os.environ, CROSS_COMPILE='cross-'), \
                        contextlib.redirect_stdout(io.StringIO()) as output:
                    component_tests.run_component(manifest, root / 'output', action)
                missing.assert_called_once_with(['riscv-gcc'], f'{manifest} examples')
                self.assertEqual(output.getvalue(), ''.join(f'PASS example {name}\n' for name in names))
                generated = root / 'output/examples'
                self.assertTrue((generated / 'prism_memory_map.h').is_file())
                self.assertEqual([call.args[0] for call in action.run.call_args_list], [
                    ['cross-gcc', '-std=c11', '-Wall', '-Wextra', '-Werror', '-march=rv32i_zicsr_zifencei',
                     '-mabi=ilp32', '-ffreestanding', '-c', '-x', 'c', '-o', generated / 'example.o',
                     '-I', generated, '-I', component_tests.ROOT / 'firmware/include', root / name]
                    for name in names])
                action.run.reset_mock()
                with patch.dict(os.environ, CROSS_COMPILE=str(root / 'absent-')), \
                        self.assertRaisesRegex(ValueError, 'examples needs riscv-gcc: set CROSS_COMPILE'):
                    component_tests.run_component(manifest, root / 'output', action)
                action.run.assert_not_called()

    def test_examples_do_not_replace_tile_benches_without_a_tile(self):
        with tempfile.TemporaryDirectory() as directory:
            manifest = Path(directory) / 'component.toml'
            (Path(directory) / 'example.sv').touch()
            for key in ('unit_tests', 'test_tile_benches'):
                manifest.write_text(f'examples = ["main.c"]\n{key} = ["example_tb"]\n'
                                    '[entrypoints.core]\ntop = "example"\nfiles = ["example.sv"]\n')
                with self.subTest(key=key), self.assertRaisesRegex(ValueError, 'unit benches need test_tile'):
                    component_tests.run_component(manifest, Path(directory) / 'output', None)

    def test_bench_directory_supplies_test_includes_without_entering_sources(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            (root / 'rtl').mkdir()
            (root / 'tb').mkdir()
            (root / 'rtl/device.sv').write_text('module device; endmodule\n')
            model = root / 'tb/device_model.sv'
            model.write_text('module device_model; endmodule\n')
            bench = root / 'tb/device_tb.sv'
            bench.write_text('`include "device_model.sv"\nmodule device_tb; device dut(); endmodule\n')
            manifest = root / 'component.toml'
            manifest.write_text('[entrypoints.device]\ntop = "device"\nfiles = ["rtl/device.sv"]\n')
            with patch.object(artifacts, 'compile_model') as compiler:
                component_tests.compile_bench(manifest, bench, root / 'model')
            command = compiler.call_args.args[0]
            self.assertIn('-I' + str(root / 'tb'), command)
            self.assertNotIn(str(model), command)
            self.assertIn(model, compiler.call_args.kwargs['inputs'])

    def test_soc_session_protects_parent_and_restores_child_environment(self):
        layout = SimpleNamespace(config_path=Path('/soc.toml'), verify_dir=Path('/build/verify'))
        action = SimpleNamespace(environment={'TMPDIR': 'original'})
        def inspect(selected, caller, covers):
            self.assertEqual(caller.environment['PRISM_VERIFY_SESSION'], 'outer-session')
            self.assertEqual(caller.environment['TMPDIR'], 'outer-temp')
        with patch.object(component_tests, 'missing'), \
                patch.object(artifacts, 'session', return_value=contextlib.nullcontext()) as session, \
                patch.dict(os.environ, PRISM_VERIFY_SESSION='outer-session', TMPDIR='outer-temp'), \
                patch.object(component_tests, '_run_soc', side_effect=inspect):
            component_tests.run_soc(layout, action)
        session.assert_called_once_with([layout.verify_dir])
        self.assertEqual(action.environment, {'TMPDIR': 'original'})

    def test_standalone_tables_build_alternate_capacity_without_changing_component(self):
        import tomllib
        from scripts.build.objects import simulation_bench
        from unittest.mock import Mock
        manifest = fixture_input('scalar', 'components', 'ram')
        components = Components()
        record = components.load(manifest)
        name = record['unit_tests'][0]
        selected = simulation_bench(component_tests.find_bench(components, manifest, name), None)
        with patch.object(component_tests, '_run_bench') as run:
            component_tests.run_bench(manifest, name, Path('/results'), Mock(), components)
        self.assertEqual(len(run.call_args_list), len(selected.cases))
        for case, call in zip(selected.cases, run.call_args_list, strict=True):
            self.assertEqual(call.args[0], manifest)
            self.assertEqual(call.kwargs['memory'], case.get('memory'))
            for parameter, value in case.get('parameters', {}).items():
                self.assertEqual(call.kwargs['parameters'][parameter], value)
        alternate = next(call for call in run.call_args_list if call.kwargs['memory'])
        memory = alternate.kwargs['memory']
        sizes = tomllib.loads(memory.read_text())
        with tempfile.TemporaryDirectory() as directory, \
                patch.object(artifacts, 'compile_model') as compiler:
            model = Path(directory)
            component_tests.compile_bench(manifest, alternate.args[2], model, memory=memory)
            self.assertIn(memory, compiler.call_args.kwargs['inputs'])
            header = (model / 'generated/memory_layout.vh').read_text()
            self.assertIn(f"`define PRISM_RAM_BYTES 32'h{sizes['ram_bytes']:08x}", header)
            self.assertIn(f"`define PRISM_BOOT_ROM_BYTES 32'h{sizes['rom_bytes']:08x}", header)

    def test_standalone_runtime_cases_share_elaboration_but_keep_results_separate(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            manifest = root / 'component.toml'
            manifest.write_text('test_dirs = ["."]\n[entrypoints.device]\ntop = "device"\nfiles = ["device.sv"]\n')
            (root / 'device.sv').write_text('module device; endmodule\n')
            (root / 'device_tb.sv').write_text(
                'module device_tb #(parameter string CASE = "", parameter int FIRST = 1, SECOND = 2); endmodule\n')
            (root / 'device_tb.toml').write_text(
                'source = "device_tb.sv"\n'
                '[[cases]]\nname = "first"\ncase = ""\nplusargs = ["+case=first"]\n'
                '[cases.parameters]\nFIRST = 1\nSECOND = 2\n'
                '[[cases]]\nname = "second"\ncase = ""\nplusargs = ["case=second"]\n'
                '[cases.parameters]\nSECOND = 2\nFIRST = 1\n'
                '[[cases]]\nname = "changed"\ncase = ""\nplusargs = ["case=first"]\n'
                '[cases.parameters]\nFIRST = 3\nSECOND = 2\n')
            components = Components()
            components.load(manifest)
            action = SimpleNamespace(record={'commands': []})
            output = root / 'results'

            def compile_model(manifest, bench, model, **options):
                return model / 'simulate'

            def execute(command, log, **options):
                log.parent.mkdir(parents=True, exist_ok=True)
                log.write_text('PASS ' + command[-1] + '\n')

            with patch.dict(os.environ, PRISM_VERIFY_ROOT=str(root / 'store')), \
                    patch.object(component_tests, 'compile_bench', side_effect=compile_model) as compiler, \
                    patch.object(artifacts, 'execute', side_effect=execute):
                component_tests.run_bench(manifest, 'device_tb', output, action, components)

            models = [call.args[2] for call in compiler.call_args_list]
            self.assertEqual(models[0], models[1])
            self.assertNotEqual(models[0], models[2])
            self.assertEqual(compiler.call_args_list[0].kwargs['parameters'], {'FIRST': 1, 'SECOND': 2})
            for name, argument in (('first', '+case=first'), ('second', '+case=second'),
                                   ('changed', '+case=first')):
                self.assertEqual((output / name / 'device_tb.log').read_text(), f'PASS {argument}\n')
            self.assertEqual([record['argv'][-1] for record in action.record['commands']],
                             ['+case=first', '+case=second', '+case=first'])

    def test_standalone_description_without_cases_runs_its_parameters(self):
        from unittest.mock import Mock
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            manifest = root / 'component.toml'
            manifest.write_text('test_dirs = ["."]\n[entrypoints.device]\ntop = "device"\nfiles = ["device.sv"]\n')
            (root / 'device.sv').write_text('module device; endmodule\n')
            (root / 'device_tb.sv').write_text('module device_tb #(parameter int LAT = 1); endmodule\n')
            (root / 'device_tb.toml').write_text('source = "device_tb.sv"\n[parameters]\nLAT = 7\n')
            components = Components()
            components.load(manifest)
            with patch.object(component_tests, '_run_bench') as run:
                component_tests.run_bench(manifest, 'device_tb', root / 'results', Mock(), components)
            self.assertEqual(run.call_count, 1)
            self.assertEqual(run.call_args.kwargs['parameters'], {'LAT': 7})

    def test_soc_component_benches_select_their_own_entrypoints(self):
        from unittest.mock import Mock
        with tempfile.TemporaryDirectory() as directory:
            manifest = Path(directory) / 'component.toml'
            for name in ('first', 'second'):
                (manifest.parent / f'{name}.sv').touch()
                (manifest.parent / f'{name}_tb.sv').write_text(f'module {name}_tb; endmodule\n')
            manifest.write_text('test_dirs = ["."]\nunit_tests = ["first_tb", "second_tb"]\n'
                                '[entrypoints.left]\ntop = "first"\nfiles = ["first.sv"]\n'
                                '[entrypoints.right]\ntop = "second"\nfiles = ["second.sv"]\n')
            components = Components()
            components.load(manifest)
            with patch.object(component_tests, '_run_bench') as run:
                for name in ('second_tb', 'first_tb'):
                    component_tests.run_bench(manifest, name, Path('/results'), Mock(), components)
            self.assertEqual([call.kwargs['entrypoint'] for call in run.call_args_list],
                             ['right', 'left'])

    def test_array_runs_distinct_tiles_then_composed_integration(self):
        from contextlib import nullcontext
        from unittest.mock import Mock
        first = SimpleNamespace(tile_path=Path('/tile/a.toml'), core_path=Path('/core/a.toml'), isa='rv32im', verify_dir=Path('/build/slot0'), cache_components={})
        repeated = SimpleNamespace(tile_path=first.tile_path, core_path=first.core_path, isa=first.isa, verify_dir=Path('/build/slot1'), cache_components={})
        other = SimpleNamespace(tile_path=Path('/tile/msi.toml'), core_path=first.core_path, isa='rv32im', verify_dir=Path('/build/slot2'), cache_components={})
        layout = SimpleNamespace(multitile=True, tiles=[first, repeated, other], verify_dir=Path('/build/verify'),
                                 config_path=Path('/soc.toml'), peripherals=[], soc_components={},
                                 fabric_path=Path('/fabric.toml'), config={'num_tiles': 3},
                                 bench=Mock(return_value=Path('/system_tb.sv')))
        action = Mock()
        with patch.object(component_tests, 'run_runners', return_value=[]), \
                patch.object(component_tests, 'missing'), \
                patch.object(component_tests.artifacts, 'session', return_value=nullcontext()), \
                patch.object(component_tests.Components, 'load', return_value={}), \
                patch('scripts.build.test_inventory.component_closure', return_value=(Components(), [])), \
                patch('scripts.build.test_inventory.tile_benches', return_value=[]), \
                patch('scripts.build.test_inventory.report'), \
                patch.object(component_tests, 'run_tile_benches') as packets, \
                patch.object(component_tests, 'integration_targets') as integration:
            component_tests.run_soc(layout, action)
        self.assertEqual([(call.args[0], call.args[1]) for call in packets.call_args_list],
                         [(first, first.verify_dir / 'unit'), (other, other.verify_dir / 'unit')])
        integration.assert_called_once_with(layout, covers=None)

    def test_cache_test_tile_composes_the_selected_component(self):
        from scripts.build.layout import Layout
        root = component_tests.ROOT
        manifest = fixture_tile('cacheless', 'data_cache')
        record = Components().load(manifest)
        observed = []
        (root / 'local').mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(dir=root / 'local') as directory:
            output = Path(directory)
            def inspect(selected, path):
                observed.append(selected)
                self.assertEqual(selected.component_unit_tests, record['unit_tests'])
                for channel in ('instruction', 'data'):
                    self.assertEqual(selected.cache_components[channel][0], manifest)
            with patch.object(component_tests, 'run_tile_benches', side_effect=inspect), \
                    patch.object(artifacts, 'session', return_value=contextlib.nullcontext()):
                component_tests.run_tile_component(manifest, record, output)
            self.assertEqual(len(observed), 1)
            self.assertIsInstance(observed[0], Layout)

    def test_core_test_tile_uses_selected_inherited_variant(self):
        root = component_tests.ROOT
        (root / 'local').mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(dir=root / 'local') as directory:
            output = Path(directory)
            variant = output / 'core.toml'
            parent = fixture_tile('scalar', 'core')
            variant.write_text(f'extends = "{parent}"\n'
                               '[capabilities]\nvariant_fixture = true\n')
            record = Components().load(variant)
            observed = []
            def inspect(selected, path):
                observed.append(selected)
                self.assertEqual(selected.core_path, variant)
                self.assertTrue(selected.core['capabilities']['variant_fixture'])
            with patch.object(component_tests, 'run_tile_benches', side_effect=inspect), \
                    patch.object(artifacts, 'session', return_value=contextlib.nullcontext()):
                component_tests.run_tile_component(variant, record, output / 'tests')
            self.assertEqual(len(observed), 1)

    def test_missing_optional_upstream_skips_context_and_runs_adapter_runner(self):
        from unittest.mock import Mock
        action = Mock()
        action.record = {}
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            manifest = root / 'core.toml'
            manifest.write_text('''name = "imported_core"
test_tile = "tile.toml"

[vendor]
submodule = "checkout"
hdl = "rtl"
files = ["unit.sv"]

[entrypoints.tile]
top = "adapter"
files = ["adapter.sv"]
''')
            (root / 'tile.toml').write_text('''name = "imported_tile"
core = "core.toml"
instruction_cache = false
data_cache = false
''')
            with patch.object(component_tests, 'run_runners', return_value=[]) as runners, \
                    contextlib.redirect_stdout(io.StringIO()):
                component_tests.run_component(manifest, root / 'output', action)
            self.assertEqual(len(action.record['skipped']), 1)
            self.assertIn(str(root / 'checkout'), action.record['skipped'][0])
            runners.assert_called_once()

    def test_invalid_test_tile_is_rejected_before_dispatch(self):
        with tempfile.TemporaryDirectory() as directory:
            manifest = Path(directory) / 'component.toml'
            for value in (False, 7, '', 'absent.toml'):
                with self.subTest(value=value), self.assertRaisesRegex(ValueError, 'test_tile'):
                    component_tests.validate(manifest, {'test_tile': value})

    def test_tile_default_run_builds_through_the_model_cache_and_logs_in_its_output(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / 'fixture_tb.sv'
            source.write_text('module fixture_tb; endmodule\n')
            layout = SimpleNamespace(verify_dir=root / 'verify', files=[root / 'unit.sv'], verilator_flags=lambda: [],
                                     bench_parameters=lambda path: {'LAT': '2'})
            bench = SimpleNamespace(top='fixture_tb', source=source, runner={'finish_on_wfi': True}, parameters={})
            models = []
            with patch.object(component_tests.bench_cases, 'private_unit_sources', return_value=[]), \
                    patch.object(artifacts, 'store', return_value=SimpleNamespace(bind=lambda path, **options: path)), \
                    patch.object(artifacts, 'compile_model') as compiler, \
                    patch.object(artifacts, 'execute') as execute, \
                    contextlib.redirect_stdout(io.StringIO()):
                for jobs, output in (('2', root / 'first'), ('8', root / 'second')):
                    with patch.dict(os.environ, JOBS=jobs):
                        component_tests.run_tile_default(bench, layout, output, None, {})
                    command = compiler.call_args.args[0]
                    models.append(Path(command[command.index('--Mdir') + 1]))
                    self.assertEqual(compiler.call_args.args[1:], (models[-1] / 'compile.log',))
                    self.assertEqual(compiler.call_args.kwargs, {'timeout': 1800})
                    self.assertEqual(execute.call_args.args, ([models[-1] / 'simulate', '+FINISH_ON_WFI'],
                                                              output / 'test.log'))
                self.assertIn('OPT_FAST=-O1', command)
                bench.runner['optimize'] = False
                component_tests.run_tile_default(bench, layout, root / 'third', None, {})
                self.assertIn('OPT_FAST=-O0', compiler.call_args.args[0])
            self.assertEqual(models[0], models[1])
            self.assertTrue(models[0].is_relative_to(layout.verify_dir / 'models'))
            self.assertIn('-GLAT=2', command)

    def test_tile_options_and_parameters_keep_the_selected_slot(self):
        from unittest.mock import Mock
        from scripts import run_sv_test
        from scripts.build.objects import Bench

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / 'probe_tb.sv'
            source.write_text('module probe_tb #(parameter int DEPTH = 1); endmodule\n')
            slots = [SimpleNamespace(config_path=root / 'soc.toml', config={},
                                     component_unit_tests=['probe_tb'], bench=lambda name: root / name,
                                     resolve=lambda path: path) for _ in range(2)]
            for parameters, values in (({}, {'MAX_CYCLES': 713}), ({'DEPTH': 4}, {}),
                                       ({}, {'SIMULATOR': 'verilator', 'ARGS': ['--timeout', '37']})):
                bench = Bench(source, top='probe_tb', parameters=parameters)
                with self.subTest(parameters=parameters, values=values), \
                        patch.object(run_sv_test, 'run', return_value=0) as run:
                    for index, slot in enumerate(slots):
                        target, = component_tests.tile_targets(slot, description=bench)
                        target.run(root / str(index), Mock(), values)
                    self.assertEqual(run.call_count, len(slots))
                    for slot, call in zip(slots, run.call_args_list, strict=True):
                        args, _, _, _, overrides = call.args
                        self.assertIs(args.layout, slot)
                        self.assertEqual(overrides, {key: str(value) for key, value in parameters.items()})
                        if 'MAX_CYCLES' in values:
                            self.assertEqual(args.max_cycles, values['MAX_CYCLES'])
                        if 'ARGS' in values:
                            self.assertEqual(args.timeout, 37)

    def test_parameterized_tile_in_component_suite_propagates_failure(self):
        from scripts import run_sv_test
        from scripts.build.objects import Bench

        bench = Bench(Path('probe_tb.sv'), top='probe_tb', parameters={'DEPTH': 4})
        layout = SimpleNamespace(config={}, config_path=Path('soc.toml'), resolve=lambda path: path)
        with patch.object(run_sv_test, 'run', return_value=1), self.assertRaisesRegex(RuntimeError, 'probe_tb'):
            component_tests.run_tile_default(bench, layout, Path('result'), None, {})

    def test_benches_surface_in_bench_skip_lines_from_logs(self):
        self.assertEqual(artifacts.skip_line('SKIP: trial 0: window too small'), 'SKIP trial 0: window too small')
        self.assertEqual(artifacts.skip_line('SKIP trial 1: needs 2 harts'), 'SKIP trial 1: needs 2 harts')
        self.assertEqual(artifacts.skip_line('SKIP:   extra space\r'), 'SKIP extra space')
        self.assertIsNone(artifacts.skip_line('PASS: fixture ran ok; skipped trial 0'))
        self.assertIsNone(artifacts.skip_line('SKIPPED trial 0'))
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            manifest = root / 'component.toml'
            manifest.write_text('test_dirs = ["."]\nunit_tests = ["probe_tb"]\n'
                                '[entrypoints.device]\ntop = "device"\nfiles = ["device.sv"]\n')
            (root / 'device.sv').write_text('module device; endmodule\n')
            bench_source = root / 'probe_tb.sv'
            bench_source.write_text('module probe_tb; endmodule\n')
            components = Components()
            components.load(manifest)
            action = SimpleNamespace(record={'commands': []})

            def write_log(command, log, **options):
                log.parent.mkdir(parents=True, exist_ok=True)
                log.write_text('SKIP: case_a: window too small\n'
                               'SKIP case_b: needs 2 harts\n'
                               'PASS: probe_tb ran ok; skipped case_a\n')

            with patch.dict(os.environ, PRISM_VERIFY_ROOT=str(root / 'store')), \
                    patch.object(component_tests, 'compile_bench', side_effect=lambda *a, **k: a[2] / 'simulate'), \
                    patch.object(artifacts, 'execute', side_effect=write_log), \
                    contextlib.redirect_stdout(io.StringIO()) as standalone_output:
                component_tests.run_bench(manifest, 'probe_tb', root / 'standalone', action, components)
            self.assertEqual(standalone_output.getvalue().splitlines(), [
                'SKIP case_a: window too small',
                'SKIP case_b: needs 2 harts',
                'PASS probe_tb',
            ])

            layout = SimpleNamespace(verify_dir=root / 'verify', files=[root / 'device.sv'],
                                     verilator_flags=lambda: [], bench_parameters=lambda path: {})
            bench = SimpleNamespace(top='probe_tb', source=bench_source, runner={}, parameters={})
            with patch.object(component_tests.bench_cases, 'private_unit_sources', return_value=[]), \
                    patch.object(artifacts, 'store', return_value=SimpleNamespace(bind=lambda path, **options: path)), \
                    patch.object(artifacts, 'compile_model'), \
                    patch.object(artifacts, 'execute', side_effect=write_log), \
                    contextlib.redirect_stdout(io.StringIO()) as tile_output:
                component_tests.run_tile_default(bench, layout, root / 'tile', None, {})
            self.assertEqual(tile_output.getvalue().splitlines(), [
                'SKIP case_a: window too small',
                'SKIP case_b: needs 2 harts',
                'PASS probe_tb: core contract',
            ])

    def test_standalone_bench_needs_a_complete_pass_marker(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            action = SimpleNamespace(record={'commands': []})

            def execute(command, log, **options):
                log.write_text('BYPASS=1 PASS_COUNT=0\n')

            with patch.dict(os.environ, PRISM_VERIFY_ROOT=str(root / 'store')), \
                    patch.object(component_tests, 'compile_bench', return_value=root / 'simulate'), \
                    patch.object(artifacts, 'execute', side_effect=execute), \
                    self.assertRaisesRegex(RuntimeError, 'probe_tb failed'):
                component_tests._run_bench(root / 'component.toml', 'probe_tb', root / 'probe_tb.sv',
                                           root, action, None)

    def test_noisy_failure_is_bounded_and_cannot_hide_behind_an_earlier_pass(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            manifest = root / 'component.toml'
            manifest.write_text('test_dirs = ["."]\nunit_tests = ["probe_tb"]\n'
                                '[entrypoints.device]\ntop = "device"\nfiles = ["device.sv"]\n')
            (root / 'device.sv').write_text('module device; endmodule\n')
            (root / 'probe_tb.sv').write_text('module probe_tb; endmodule\n')
            components = Components()
            components.load(manifest)
            action = SimpleNamespace(record={'commands': []})

            def simulator(manifest, bench, model, **options):
                binary = model / 'simulate'
                binary.write_text('#!' + sys.executable + '\n'
                                  'print("PASS earlier phase")\n'
                                  f'print("x" * {artifacts.LOG_LIMIT * 2})\n'
                                  'print("FAIL final phase")\n')
                binary.chmod(0o755)
                return binary

            output = root / 'results'
            with patch.dict(os.environ, PRISM_VERIFY_ROOT=str(root / 'store')), \
                    patch.object(component_tests, 'compile_bench', side_effect=simulator), \
                    self.assertRaisesRegex(RuntimeError, 'Simulator reported a failure'):
                component_tests.run_bench(manifest, 'probe_tb', output, action, components)
            log = output / 'probe_tb.log'
            self.assertLessEqual(log.stat().st_size, artifacts.LOG_LIMIT)
            self.assertIn('FAIL final phase', log.read_text())
            self.assertTrue((output / 'models/probe_tb/simulate').is_file())


class DeclarativeBenchCaseTests(unittest.TestCase):
    """Check applicability, input substitution and dispatch of manifest cases."""

    def setUp(self):
        from scripts.build.layout import Layout
        from scripts.build.objects import bench
        (component_tests.ROOT / 'local').mkdir(exist_ok=True)
        self.temporary = tempfile.TemporaryDirectory(dir=component_tests.ROOT / 'local')
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.layout = Layout(fixture_path('scalar'), build_root=self.root / 'layout')
        self.description = bench(component_tests.ROOT / 'testbench/soc/system_tb.toml', self.layout)

    def test_applicability_observes_installed_contracts_and_rejects_malformed_conditions(self):
        from scripts.build.bench_cases import applicable, load_cases
        from dataclasses import replace
        selected = self.layout
        selected.cache_components['data'][2]['capabilities']['probe_feature'] = True
        available = selected.core['capabilities']['native_extensions'][0]
        absent = 'xapplicabilityfixture'
        while absent in selected.core['capabilities']['native_extensions']:
            absent += 'x'
        self.assertTrue(applicable({'when': {'core_capabilities': {'benchmark_counters': True}, 'min_harts': 1,
            'max_harts': 1, 'boot_service': True, 'coherent': False,
            'peripherals': ['uart'], 'regions': ['uart'], 'ports': ['uart_rx'],
            'extensions': [available], 'absent_extensions': [absent], 'retirement_stream': True,
            'data_cache_capabilities': {'probe_feature': True}, 'timer_irq': True}}, selected))
        for condition in ({'min_harts': 2}, {'max_harts': 1, 'coherent': True}, {'timer_irq': False},
                          {'peripherals': ['absent']}, {'ports': ['absent']},
                          {'core_capabilities': {'fixture_missing': True}}, {'reset_source': True},
                          {'extensions': [absent]}, {'absent_extensions': [available]},
                          {'data_cache_capabilities': {'probe_feature': False}}):
            with self.subTest(condition=condition):
                self.assertFalse(applicable({'when': condition}, selected))
        # tile_clocks holds while the fabric paces write-back beats and the
        # assembly crosses every fabric interface.
        self.assertTrue(applicable({'when': {'tile_clocks': True}}, selected))
        with patch.dict(selected.fabric.setdefault('capabilities', {}), paced_line_beats=False):
            self.assertFalse(applicable({'when': {'tile_clocks': True}}, selected))
        with patch.dict(selected.assembly, tile_clock_crossing={'interfaces': []}):
            self.assertFalse(applicable({'when': {'tile_clocks': True}}, selected))
        for record in ({'name': 'bad', 'when': {'coherent': 'yes'}},
                       {'name': 'bad', 'when': {'tile_clocks': 'yes'}},
                       {'name': 'bad', 'when': {'min_harts': 0}},
                       {'name': 'bad', 'when': {'min_harts': 3, 'max_harts': 2}},
                       {'name': 'bad', 'parameters': {'NUM_HARTS': 2}},
                       {'name': 'bad', 'parameters': {'CASE': '"boot"'}},
                       {'name': 'bad', 'plusargs': [7]}):
            with self.subTest(record=record), self.assertRaises(ValueError):
                load_cases([record], self.description)
        with self.assertRaisesRegex(ValueError, 'unique'):
            load_cases([{'name': 'same'}, {'name': 'same'}], self.description)
        with self.assertRaisesRegex(ValueError, 'no applicable'):
            from scripts.build.bench_cases import select
            select(replace(self.description, case_name='missing'), selected)

    def test_capabilities_must_be_declared_on_each_tile(self):
        from scripts.build.bench_cases import applicable

        case = {'when': {'core_capabilities': {'precise_faults': True},
                         'data_cache_capabilities': {'allocates_lines': False},
                         'retirement_stream': True}}
        tiles = [
            SimpleNamespace(core={'name': name, 'retirement_stream': True,
                                  'capabilities': {'precise_faults': True, 'native_extensions': ['i']}},
                            cache_components={'data': (None, None, {
                                'name': name, 'capabilities': {'allocates_lines': False}})})
            for name in ('first_fixture', 'second_fixture')
        ]
        self.layout.multitile = True
        self.layout.tiles = tiles
        self.assertTrue(applicable(case, self.layout))
        cache = tiles[1].cache_components['data'][2]
        with patch.dict(cache, capabilities={}):
            self.assertFalse(applicable(case, self.layout))
        with patch.dict(tiles[1].core['capabilities'], precise_faults=False):
            self.assertFalse(applicable(case, self.layout))
        with patch.dict(tiles[1].core, retirement_stream=False):
            self.assertFalse(applicable(case, self.layout))

    def test_case_schema_rejects_names_and_non_boolean_capabilities(self):
        from scripts.build.objects import bench

        path = self.root / 'condition.toml'
        for key, value, message in (('cores', '["fixture"]', 'unknown key'),
                                    ('data_caches', '["fixture"]', 'unknown key'),
                                    ('core_capabilities', '{ fixture = "true" }', 'must be true or false')):
            path.write_text(f'source = "{self.description.source}"\n'
                            '[[cases]]\nname = "fixture"\n[cases.when]\n'
                            f'{key} = {value}\n')
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, message):
                bench(path, self.layout)

    def test_named_images_parameters_and_plusargs_reach_the_generic_runner(self):
        from scripts.build.bench_cases import run_case, select
        from unittest.mock import Mock
        selected = next(case for case in select(self.description, self.layout, all_cases=True)
                        if case['name'] == 'boot')
        action = Mock()
        with patch('scripts.build_image.build') as build:
            run_case(self.description, selected, self.layout, self.root / 'run', action=action)
        self.assertEqual(build.call_count, 3)
        command = action.python.call_args.args
        self.assertEqual(command[:2], ('scripts/run_sv_test.py', self.description.source))
        self.assertIn('CASE="boot"', command)
        self.assertIn('--require-pass', command)
        self.assertIn('--plusarg', command)
        self.assertIn('FINISH_ON_WFI', command)
        self.assertIn('BOOT_ROM_INIT_FILE="' + str(self.root / 'run/inputs/rom/image.hex') + '"', command)
        self.assertNotIn('--image', command)

    def test_missing_spike_skips_only_reference_cases_before_building_inputs(self):
        from scripts.build import bench_cases
        from unittest.mock import Mock
        case = next(case for case in self.description.cases if case.get('programs')
                    and any(program.get('reference', True) and program['kind'] in ('ram', 'assembly')
                            for program in case['programs']))
        action = Mock(record={})
        with patch.dict(os.environ, SPIKE_ROOT=str(self.root / 'absent'), SPIKE_LIB=str(self.root / 'absent')), \
                patch.object(bench_cases, 'prepare') as prepare, \
                contextlib.redirect_stdout(io.StringIO()) as output:
            bench_cases.run_case(self.description, case, self.layout, self.root / 'reference', action=action)
        prepare.assert_not_called()
        action.python.assert_not_called()
        self.assertIn(f"SKIP {self.description.top} case={case['name']}: needs spike", output.getvalue())
        self.assertEqual(len(action.record['skipped']), 1)
        ordinary = self.description.cases[0]
        with patch.dict(os.environ, SPIKE_ROOT=str(self.root / 'absent'), SPIKE_LIB=str(self.root / 'absent')):
            bench_cases.run_case(self.description, ordinary, self.layout, self.root / 'ordinary', action=action)
        action.python.assert_called_once()

    def test_available_reference_runs_the_program_comparison(self):
        from scripts.build import bench_cases
        from unittest.mock import Mock
        case = next(case for case in self.description.cases if case.get('programs')
                    and any(program.get('reference', True) and program['kind'] in ('ram', 'assembly')
                            for program in case['programs']))
        action = Mock(record={})
        with patch.object(component_tests, 'missing', return_value=[]), \
                patch.object(bench_cases, 'run_program') as run_program:
            bench_cases.run_case(self.description, case, self.layout, self.root / 'reference', action=action)
            run_program.assert_called_once()
            action.python.assert_not_called()

    def test_upload_inputs_publish_payload_length_crc_and_word_image(self):
        from scripts.build.bench_cases import load_cases, prepare
        def build(kind, output, source, **options):
            (output / 'program.bin').write_bytes(b'Prism')
        source = component_tests.ROOT / 'verification/uart_loader_app.c'
        records = [{'name': 'upload', 'programs': [{'name': 'app', 'kind': 'upload', 'source': str(source)}],
                    'plusargs': ['APP={app.payload}', 'LEN={app.bytes}', 'CRC={app.crc}'],
                    'parameters': {'MEM_INIT_FILE': '"{app.image}"'}}]
        case = load_cases(records, self.description)[0]
        with patch('scripts.firmware.build', side_effect=build):
            parameters, plusargs, image = prepare(self.description, case, self.layout, self.root / 'upload')
        self.assertIsNone(image)
        self.assertEqual(plusargs[1:], ['LEN=5', 'CRC=4f1097be'])
        payload = self.root / 'upload/inputs/app/payload.hex'
        self.assertEqual(payload.read_text(), '50\n72\n69\n73\n6d\n')
        self.assertTrue(parameters['MEM_INIT_FILE'].endswith('/image.hex"'))

    def test_in_process_case_keeps_the_selected_tile_layout(self):
        from scripts.build.bench_cases import run_case
        from scripts import run_sv_test
        case = self.description.cases[0]
        def parse(arguments, *, layout):
            self.assertIs(layout, self.layout)
            self.assertIn('--no-finish-on-wfi', arguments)
            return ('selected',)
        with patch.object(run_sv_test, 'arguments', side_effect=parse), \
                patch.object(run_sv_test, 'run', return_value=0) as run:
            run_case(self.description, case, self.layout, self.root / 'in-process')
        run.assert_called_once_with('selected')

    def test_sim_case_description_routes_through_case_dispatch(self):
        from scripts import workflow
        from unittest.mock import Mock
        action = Mock()
        action.__enter__ = Mock(return_value=action)
        action.__exit__ = Mock(return_value=False)
        with patch.object(workflow, 'soc_layout', return_value=self.layout), \
                patch.object(workflow, 'Action', return_value=action), \
                patch('scripts.build.artifacts.session', return_value=contextlib.nullcontext()), \
                patch('scripts.build.bench_cases.run_case') as run_case:
            workflow.sim('sim', self.layout.config_path, 'soc',
                         {'BENCH': self.description.manifest})
        self.assertEqual(run_case.call_args_list[0].args[1]['name'], 'directed')
        self.assertGreater(run_case.call_count, 1)


if __name__ == '__main__':
    unittest.main()
