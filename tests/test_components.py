"""Exercise dependency failures, component replacement and exported contracts.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_components"""
from pathlib import Path
from tests.soc_inputs import (
    fixture_input,
    fixture_path,
    fixture_tile,
    link_boot,
    soc_config,
    soc_text,
)
from tests.source_gate import require_core
import shutil
import subprocess
import tempfile
import tomllib
import json
import unittest
from unittest.mock import patch

from scripts.build.components import Components
from scripts.build import isa, layout
from scripts.build.software import validate_compiler
from tests.component_inputs import ComponentFixture

ROOT = Path(__file__).resolve().parents[1]
NAMES = ('scalar', 'cacheless', 'upstream')
# The ComponentFixture tile with retirement_lanes behind tile_synthesis_top and
# cpu_synthesis_top. Checks that each wrapper's retired port carries every lane,
# lane 0 in the low bits, with orders consecutive across lanes and cycles.
LANES_PROBE = r'''`include "tile_selection.vh"
`include "datapath_report_pkg.vh"
module lanes_probe;
    localparam int LANES = `PRISM_RETIREMENT_LANES;
    localparam int W = $bits(datapath_report_pkg::retirement_t);
    logic clk = 0;
    logic n_rst = 0;
    logic [LANES*W-1:0] tile_retired;
    logic [`PRISM_NUM_HARTS*LANES*W-1:0] cpu_retired;

    always #5 clk = !clk;

    tile_synthesis_top tile (
        .clk(clk), .n_rst(n_rst), .soft_irq(1'b0), .timer_irq(1'b0), .external_irq(1'b0),
        .instruction_read(), .instruction_address(), .instruction_wait(1'b1), .instruction_error(1'b0),
        .instruction_data('0), .data_read(), .data_write(), .data_address(), .data_write_data(), .data_mask(),
        .data_wait(1'b1), .data_error(1'b0), .data_read_data('0), .halted(), .flushed(), .retired(tile_retired)
    );
    cpu_synthesis_top cpu (
        .clk(clk), .n_rst(n_rst), .soft_irq(1'b0), .timer_irq(1'b0), .external_irq(1'b0),
        .memory_valid(), .memory_operation(), .memory_address(), .memory_write_data(), .memory_mask(),
        .memory_complete(1'b0), .memory_error(1'b0), .memory_read_data('0), .halted(), .retired(cpu_retired)
    );

    // cycle counts publication cycles since reset release.
    task automatic check(input logic [LANES*W-1:0] report, input string scope, input int cycle);
        datapath_report_pkg::retirement_t entry;
        for (int lane = 0; lane < LANES; lane++) begin
            entry = report[lane*W +: W];
            if (!entry.valid || entry.order != 64'(cycle * LANES + lane) ||
                    entry.pc != 32'((cycle * LANES + lane) * 4)) begin
                $fatal(1, "%s lane %0d cycle %0d: valid=%0d order=%0d pc=%h", scope, lane, cycle,
                    entry.valid, entry.order, entry.pc);
            end
        end
    endtask

    initial begin
        repeat (2) begin
            @(negedge clk);
        end
        n_rst = 1;
        for (int cycle = 0; cycle < 3; cycle++) begin
            @(negedge clk);
            check(tile_retired, "tile_synthesis_top", cycle);
            check(cpu_retired[0 +: LANES*W], "cpu_synthesis_top", cycle);
        end
        $display("PASS lanes_probe lanes=%0d", LANES);
        $finish;
    end
endmodule
'''


class ComponentTests(unittest.TestCase):
    """Resolve dependency closures and component substitutions using manifest contracts."""

    def test_shared_test_directory_is_not_an_ambiguous_fixture(self):
        selected = layout.Layout(soc_config('cacheless', root=layout.ROOT))
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            fixture = root / 'shared_tb.sv'
            fixture.write_text('module shared_tb; endmodule\n')
            selected.test_dirs = [root, root]
            self.assertEqual(selected.bench('shared_tb.sv'), fixture)
            other = root / 'other'
            other.mkdir()
            (other / 'shared_tb.sv').write_text(fixture.read_text())
            selected.test_dirs.append(other)
            with self.assertRaisesRegex(ValueError, 'Expected one available testbench'):
                selected.bench('shared_tb.sv')

    def test_dependency_order_and_shared_dependency_deduplication(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for name, text in {
                'shared': 'files = ["shared.sv"]',
                'left': 'dependencies = ["shared.toml"]\nfiles = ["left.sv"]',
                'right': 'dependencies = ["shared.toml"]\nfiles = ["right.sv"]',
                'top': 'dependencies = ["left.toml", "right.toml"]\n[entrypoints.tile]\ntop = "tile"\nfiles = ["top.sv"]',
            }.items():
                (root / (name + '.toml')).write_text(text)
                (root / (name + '.sv')).write_text('')
            components = Components()
            components.load(root / 'top.toml')
            self.assertEqual([p.name for p in components.sources(root / 'top.toml', 'tile')],
                             ['shared.sv', 'left.sv', 'right.sv', 'top.sv'])

    def test_dependency_cycle_is_rejected_with_paths(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'a.toml').write_text('dependencies = ["b.toml"]')
            (root / 'b.toml').write_text('dependencies = ["a.toml"]')
            with self.assertRaisesRegex(ValueError, 'dependency cycle.*a.toml.*b.toml'):
                Components().load(root / 'a.toml')

    def test_source_lists_require_arrays_of_nonempty_path_strings(self):
        malformed = ('"single.sv"', 'true', '5', '[1]', '[""]', '[["nested.sv"]]', '{ path = "a.sv" }',
                     '[{ path = "a.sv" }]')
        message = 'must be an array of nonempty path strings|must be a scalar or scalar array'
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'unit.sv').write_text('')
            path = root / 'component.toml'
            entry = '[entrypoints.unit]\ntop = "unit"\n'
            for key in ('dependencies', 'files', 'include_dirs', 'test_dirs'):
                for value in malformed:
                    with self.subTest(key=key, value=value):
                        path.write_text(f'{key} = {value}\n{entry}files = ["unit.sv"]\n')
                        with self.assertRaisesRegex(ValueError, message):
                            Components().load(path)
            for key in ('files', 'dependencies'):
                for value in malformed:
                    with self.subTest(entry=key, value=value):
                        files = '' if key == 'files' else 'files = ["unit.sv"]\n'
                        path.write_text(f'{entry}{files}{key} = {value}\n')
                        with self.assertRaisesRegex(ValueError, rf'(entry point unit|entrypoints\.unit).*({message})'):
                            Components().load(path)
            path.write_text(f'{entry}files = []\n')
            with self.assertRaisesRegex(ValueError, 'requires a nonempty source list'):
                Components().load(path)
            path.write_text(f'files = ["unit.sv"]\ninclude_dirs = ["."]\ntest_dirs = ["."]\n{entry}'
                            'files = ["unit.sv"]\ndependencies = []\n')
            components = Components()
            components.load(path)
            self.assertEqual(components.sources(path, 'unit'), [root / 'unit.sv'])
            source = soc_text(fixture_path('scalar'))
            anchor = 'target_clock_mhz = 100\n'
            self.assertEqual(source.count(anchor), 1)
            self.assertNotIn('test_dirs = [', source)
            soc = root / 'soc.toml'
            for key in ('files', 'include_dirs', 'test_dirs'):
                for value in malformed:
                    with self.subTest(soc=key, value=value):
                        soc.write_text(source.replace(anchor, f'{anchor}{key} = {value}\n'))
                        with self.assertRaisesRegex(ValueError, message):
                            layout.Layout(soc, build_root=root / 'build')

    def test_missing_entry_source_is_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'component.toml'
            path.write_text('[entrypoints.tile]\ntop = "tile"\nfiles = ["absent.sv"]')
            components = Components()
            components.load(path)
            with self.assertRaisesRegex(ValueError, 'missing tile source absent.sv'):
                components.sources(path, 'tile')

    def test_retained_core_hierarchies_exclude_unrelated_rtl(self):
        for name in NAMES:
            with self.subTest(name=name):
                require_core(name)
                selected = layout.Layout(soc_config(name))
                tile = selected.synthesis_sources('tile')
                cpu = selected.synthesis_sources('cpu')
                soc = selected.synthesis_sources('soc')
                wrappers = selected.components.load(selected.wrapper_path)['entrypoints']
                for scope, sources in (('tile', tile), ('cpu', cpu), ('soc', soc)):
                    declared = {(selected.wrapper_path.parent / path).resolve()
                                for path in wrappers[scope]['files']}
                    self.assertTrue(declared <= set(sources))
                ram, entry, record = selected.soc_components['ram']
                storage = {(ram.parent / path).resolve() for path in record['entrypoints'][entry]['files']}
                self.assertFalse(storage.intersection(tile))
                self.assertFalse(storage.intersection(cpu))
                self.assertTrue(storage <= set(soc))

    def renamed_component(self, root, *, cached=True):
        (root / 'configs').mkdir()
        link_boot(root)
        (root / 'source/core_tiles').mkdir(parents=True)
        for sibling in fixture_tile('cacheless').parent.parent.iterdir():
            (root / 'source/core_tiles' / sibling.name).symlink_to(sibling, target_is_directory=True)
        for name in ('contracts', 'soc', 'platform', 'memory_primitives', 'memory_fabrics', 'caches'):
            if name == "soc":
                shutil.copytree(fixture_input('scalar', 'assembly').parent, root / fixture_input('scalar', 'assembly').parent.relative_to(ROOT))
            else:
                (root / "source" / name).symlink_to(ROOT / "source" / name, target_is_directory=True)
        component = root / 'source/core_tiles/experimental'
        shutil.copytree(fixture_tile('cacheless').parent, component)
        filename = 'core.toml'
        manifest = component / filename
        manifest_text = manifest.read_text()
        top = tomllib.loads(manifest_text)['entrypoints']['tile']['top']
        top_entry = f'top = {json.dumps(top)}'
        self.assertEqual(manifest_text.count(top_entry), 1)
        manifest.write_text(manifest_text.replace(top_entry, 'top = "experimental_tile"'))
        tile = component / 'rtl/core_tile.sv'
        tile_text = tile.read_text()
        module = f'module {top} #('
        self.assertEqual(tile_text.count(module), 1)
        tile.write_text(tile_text.replace(module, 'module experimental_tile #('))
        text = soc_text(soc_config('cacheless')).replace(str(ROOT) + '/', '../')
        if cached:
            cache_manifest = component / 'tile.toml'
            cache_text = cache_manifest.read_text()
            source = tomllib.loads(cache_text)
            for key, path in (('instruction_cache', fixture_tile('scalar', 'instruction_cache')),
                              ('data_cache', fixture_path('noncoherent_data_cache', section='components'))):
                reference = f'{key} = {json.dumps(source[key])}'
                self.assertEqual(cache_text.count(reference), 1)
                cache_text = cache_text.replace(reference, f'{key} = {json.dumps(str(path))}')
            cache_manifest.write_text(cache_text)
        (root / 'configs/experiment.toml').write_text(text.replace(
            str(fixture_tile('cacheless').relative_to(ROOT)), 'source/core_tiles/experimental/tile.toml'))

        return manifest

    @unittest.skipUnless(shutil.which('verilator'), 'Verilator unavailable')
    def test_renamed_component_and_top_elaborate_without_resolver_changes(self):
        # Rename the tile module, its directory and the SoC config. The cached
        # adapter's PRISM_HAS_DCACHE define must still come from the
        # manifest, because no renamed path contains "singlecycle".
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.renamed_component(root)
            with patch.object(layout, 'ROOT', root):
                selected = layout.Layout('experiment')
            header = (selected.generated / 'tile_selection.vh').read_text()
            self.assertIn('`define PRISM_HAS_DCACHE', header)
            self.assertIn('`define PRISM_TILE_MODULE experimental_tile', header)
            result = subprocess.run(['verilator', '--lint-only', '--timing', '-Wno-fatal',
                                     *selected.verilator_flags(), '--top-module', 'synthesis_top',
                                     *map(str, selected.synthesis_sources())], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)

    @unittest.skipUnless(shutil.which('verilator'), 'Verilator unavailable')
    def test_retirement_contract_elaborates_without_a_core_package(self):
        with tempfile.TemporaryDirectory() as directory:
            top = Path(directory) / 'reports.sv'
            top.write_text("""`include "datapath_report_if.vh"
module reports;
    datapath_report_if #(.LANES(1)) scalar_report();
    datapath_report_if #(.LANES(3)) wide_report();
    datapath_report_pkg::retirement_t entry;
    assign entry = '0;
    assign scalar_report.retired[0] = entry;
    assign wide_report.retired = '0;
endmodule
""")
            result = subprocess.run(
                ['verilator', '--lint-only', '--top-module', 'reports',
                 '-I' + str(ROOT / 'source/contracts/interfaces'),
                 '-I' + str(ROOT / 'source/contracts/packages'), str(top)],
                capture_output=True, text=True,
            )
            self.assertEqual(result.returncode, 0, result.stderr)

    @unittest.skipUnless(shutil.which('verilator'), 'Verilator unavailable')
    def test_wrappers_carry_every_retirement_lane_of_the_core(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            scalar = ComponentFixture(root / 'scalar').layout(build_root=root / 'scalar-build')
            self.assertEqual(scalar.core['capabilities']['retirement_lanes'], 1)
            self.assertIn('`define PRISM_RETIREMENT_LANES 1\n', (scalar.generated / 'tile_selection.vh').read_text())
            selected = ComponentFixture(root / 'wide', retirement_lanes=2).layout(build_root=root / 'wide-build')
            self.assertEqual(selected.core['capabilities']['retirement_lanes'], 2)
            self.assertIn('`define PRISM_RETIREMENT_LANES 2\n', (selected.generated / 'tile_selection.vh').read_text())
            bench = root / 'lanes_probe.sv'
            bench.write_text(LANES_PROBE)
            sources = list(dict.fromkeys([*selected.synthesis_sources('tile'), *selected.synthesis_sources('cpu')]))
            result = subprocess.run(['verilator', '--binary', '--timing', '--assert', '-Wno-fatal', '-j', '2',
                                     *selected.verilator_flags(), '--top-module', 'lanes_probe',
                                     '--Mdir', str(root / 'model'), '-o', 'simulate',
                                     *map(str, sources), str(bench)],
                                    capture_output=True, text=True, timeout=600)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            result = subprocess.run([str(root / 'model/simulate')], capture_output=True, text=True, timeout=60)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn('PASS lanes_probe lanes=2', result.stdout)

    def test_interface_mismatch_fails_before_elaboration(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            manifest = self.renamed_component(root)
            manifest.write_text(manifest.read_text().replace('prism_cache_fabric_v1', 'incompatible_v1'))
            with patch.object(layout, 'ROOT', root), self.assertRaisesRegex(ValueError, 'incompatible fabric interface'):
                layout.Layout('experiment')

    def test_word_only_instruction_contract_is_incompatible(self):
        from tests.tile_inputs import tile_soc

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            core = fixture_tile('scalar', 'core')
            self.assertEqual(Components().load(core)['interfaces']['instruction'],
                             'prism_core_instruction_v2')
            cache = root / 'word_only.toml'
            cache.write_text('name = "word_only"\n'
                             '[interfaces]\ninstruction = "prism_core_instruction_v1"\n')
            config = tile_soc(root, core, instruction_cache=cache)
            with self.assertRaisesRegex(ValueError, 'incompatible instruction interface'):
                layout.Layout(config, build_root=root / 'build')

    @unittest.skipUnless(shutil.which('verilator'), 'Verilator unavailable')
    def test_two_component_widths_elaborate_in_one_isolated_design(self):
        from scripts.build.isolation import namespace
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            sources = []
            for slot, (lanes, ports) in enumerate(((1, 1), (8, 2))):
                fixture = ComponentFixture(root / f'fixture{slot}', lanes, ports)
                selected = fixture.layout(build_root=root / f'layout{slot}')
                public = f'width_slot{slot}'
                wrapper = root / f'wrapper{slot}.sv'
                wrapper.write_text('''`include "tile_selection.vh"
`include "cache_fabric_if.vh"
`include "datapath_report_if.vh"
module PUBLIC(input logic clk, n_rst, output logic halted, flushed);
    cache_fabric_if memory();
    datapath_report_if report();
    assign memory.instruction_wait = 1;
    assign memory.instruction_error = 0;
    assign memory.instruction_data = 0;
    assign memory.data_wait = 1;
    assign memory.data_error = 0;
    assign memory.data_read_data = 0;
    `PRISM_TILE_MODULE tile(.clk(clk), .n_rst(n_rst), .cache_bus(memory),
        .report(report), .halted(halted), .flushed(flushed),
        .soft_irq(1'b0), .timer_irq(1'b0), .external_irq(1'b0));
endmodule
'''.replace('PUBLIC', public))
                preprocessed = subprocess.run(['verilator', '-E', '-P', *selected.verilator_flags(),
                    *map(str, selected.synthesis_sources('tile', wrapper=False)), str(wrapper)],
                    check=True, capture_output=True, text=True)
                translated, names = namespace(preprocessed.stdout, f'width{slot}_', public)
                self.assertIn('core_uarch_pkg', names)
                source = root / f'slot{slot}.sv'
                source.write_text(translated)
                sources.append(source)
            top = root / 'mixed.sv'
            top.write_text('''module mixed(input logic clk, n_rst, output wire [1:0] halted, flushed);
width_slot0 a(clk, n_rst, halted[0], flushed[0]);
width_slot1 b(clk, n_rst, halted[1], flushed[1]);
endmodule
''')
            result = subprocess.run(['verilator', '--lint-only', '--timing', '-Wno-fatal',
                                     '--top-module', 'mixed', *map(str, sources), str(top)],
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_boot_service_check_uses_contracts_after_component_rename(self):
        from scripts.build.software import boot_service, runtime_profile
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.renamed_component(root, cached=False)
            with patch.object(layout, 'ROOT', root):
                selected = layout.Layout('experiment')
            service = boot_service(selected)
            self.assertEqual(selected.name, 'experiment')
            self.assertEqual(service['transport'], 'prism_uart_loader_v3')
            self.assertEqual(runtime_profile(selected, service['runtime'])['application_abi'], 'prism_ram_app_v4')


class CapabilityTests(unittest.TestCase):
    """Gate compiler/runtime choices using declared capabilities and execution contracts."""

    def test_software_target_and_boot_service_use_tile_contracts(self):
        from scripts.build.software import boot_service
        selected = layout.Layout(fixture_path('scalar'))
        service = boot_service(selected)
        capabilities = dict(selected.core['capabilities'])
        self.assertEqual(selected.software_target['reference_simulator_isa'], capabilities['native_march'])
        self.assertEqual(selected.software_target['runtime']['emulated_extensions'], [])
        base = isa.parse(selected.software_target['compiler']['march'])[0]
        march = isa.format_march({base, *service['required_native_extensions']})
        self.assertEqual(validate_compiler(capabilities, march)['march'], march)
        self.assertIn(service['required_execution_contract'], capabilities['validated_execution_contracts'])
        selected.core['capabilities']['native_extensions'] = [base]
        with self.assertRaisesRegex(ValueError, 'boot service requires unavailable native'):
            boot_service(selected)

    def test_mmio_and_interrupt_contracts_are_not_inferred_from_ports(self):
        from scripts.build.software import target_description
        selected = layout.Layout(fixture_path('scalar'))
        selected.core['capabilities']['mmio'] = 'unsupported'
        self.assertEqual(target_description(selected)['hardware']['mmio'], 'unsupported')
        cached = layout.Layout(soc_config('cacheless', root=layout.ROOT)).software_target
        self.assertTrue(any('boot' in message.lower() for message in cached['limitations']))

    def test_core_without_mmio_needs_a_soc_without_rom_loader(self):
        from scripts.build.software import boot_service
        selected = layout.Layout(fixture_path('scalar'))
        del selected.core['capabilities']['mmio']
        with self.assertRaisesRegex(ValueError, 'set boot_service = false'):
            boot_service(selected)

    @unittest.skipUnless(shutil.which('verilator'), 'Verilator unavailable')
    def test_tile_array_rejects_a_core_that_drives_the_fabric(self):
        with tempfile.TemporaryDirectory() as directory:
            fixture = ComponentFixture(Path(directory) / 'fixture')
            config = fixture.root / 'configs/fixture.toml'
            text = config.read_text()
            original = f'fabric = "../{fixture_input("scalar", "fabric").relative_to(ROOT)}"'
            for anchor in (original, 'num_tiles = 1'):
                self.assertEqual(text.count(anchor), 1)
            config.write_text(text.replace(original, f'fabric = "{fixture_input("coherent_pair", "fabric")}"')
                              .replace('num_tiles = 1', 'num_tiles = 2'))
            with self.assertRaisesRegex(ValueError, 'use num_tiles = 1 on a scalar fabric'):
                fixture.layout(build_root=Path(directory) / 'layout')

    def test_runtime_allocation_does_not_change_hardware_identity(self):
        from scripts.build.software import target_description
        selected = layout.Layout(soc_config('cacheless', root=layout.ROOT))
        self.assertNotIn('stack_bytes', selected.memory)
        self.assertNotIn('STACK_SIZE', (selected.generated / 'memory.ld').read_text())
        original = selected.digest()
        with tempfile.TemporaryDirectory() as directory:
            runtime = Path(directory) / 'runtime.toml'
            text = (ROOT / 'boot/runtime.toml').read_text()
            text = text.replace('"image.S"', json.dumps(str(ROOT / 'boot/image.S')))
            text = text.replace('"image.h"', json.dumps(str(ROOT / 'boot/image.h')))
            text = text.replace('"linker.ld"', json.dumps(str(ROOT / 'boot/linker.ld')))
            for name in ('irq.c', 'trap.h'):
                text = text.replace('\"' + name + '\"', json.dumps(str(ROOT / 'boot' / name)))
            text = text.replace('../firmware/include/trap_causes.h', str(ROOT / 'firmware/include/trap_causes.h'))
            runtime.write_text(text.replace('stack_bytes = 2048', 'stack_bytes = 4096'))
            target = target_description(selected, runtime=runtime)
            self.assertEqual(target['runtime']['stack_bytes'], 4096)
            self.assertIn('STACK_SIZE = 4096;', Path(target['artifacts']['runtime_linker']).read_text())
            self.assertEqual(selected.digest(), original)
            runtime.write_text(text.replace('emulated_extensions = []', 'emulated_extensions = ["m"]'))
            with self.assertRaisesRegex(ValueError, 'No implemented instruction-emulation'):
                target_description(selected, runtime=runtime)

    def test_boot_service_requires_more_than_instruction_decode(self):
        from scripts.build.software import boot_service
        config = soc_config('cacheless', root=layout.ROOT)
        unvalidated = layout.Layout(config)
        service = tomllib.loads(unvalidated.boot_service.read_text())
        self.assertEqual(boot_service(unvalidated)['transport'], service['transport'])
        unvalidated.core['capabilities']['validated_execution_contracts'] = []
        with self.assertRaisesRegex(ValueError, 'validated RAM code-loading'):
            boot_service(unvalidated)


if __name__ == '__main__':
    unittest.main()
