"""Validate independent systems through real SoC configurations and manifests.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_system_composition"""
from dataclasses import replace
import json
import os
import re
from pathlib import Path
from types import SimpleNamespace
from tests.soc_inputs import copy_configs, copy_sources, parked_soc, soc_config
import shutil
import tempfile
import unittest
from unittest.mock import patch

from scripts import workflow
from scripts.build import isa, layout, manifests, system
from scripts.build.system import Clock, IO, Route, SoC, System, SystemLayout

ROOT = Path(__file__).resolve().parents[1]
HAS_VERILATOR = bool(shutil.which(os.environ.get('VERILATOR', 'verilator')))


class SystemCompositionTests(unittest.TestCase):
    """Validate independent SoC map identity, clock domains and logical IO routing."""

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        copy_configs(self.root)
        for name in ('source', 'verification', 'testbench', 'scripts'):
            if name == "source":
                copy_sources(self.root)
            else:
                (self.root / name).symlink_to(ROOT / name, target_is_directory=True)
        for module in (layout, system):
            root_patch = patch.object(module, 'ROOT', self.root)
            root_patch.start()
            self.addCleanup(root_patch.stop)
        self.spec = System(
            socs=(SoC('left', parked_soc('cacheless', self.root, root=self.root), 'cpu', 'peripheral'),
                  SoC('right', parked_soc('cacheless', self.root, root=self.root), 'cpu', 'peripheral')),
            clocks=(Clock('cpu'), Clock('peripheral')))

    def build(self, spec=None, **options):
        return SystemLayout(spec or self.spec, output=self.root / 'output', **options)

    def reject(self, spec, message, **options):
        # Validation must fail before invoking the expensive RTL preprocessor.
        with patch.object(system, 'subprocess') as process:
            preprocess = process.run
            with self.assertRaisesRegex(ValueError, message):
                self.build(spec, **options)
            preprocess.assert_not_called()

    def override_right(self, filename, overrides):
        left, right = self.spec.socs
        variant = self.root / filename
        variant.write_text(f'extends = {json.dumps(right.config)}\n' + overrides)
        return replace(self.spec, socs=(left, replace(right, config=str(variant))))

    def without_spi(self):
        config, _ = manifests.load_inherited(self.spec.socs[1].config, manifests.SOC,
                                             manifests.SOC_PATHS, ('peripherals',))
        name = next(name for name, device in config['peripherals'].items()
                    if 'spi_timing' in manifests.read(device['component']))
        return self.override_right('without-spi.toml', f'[peripherals]\n{name} = false\n')

    @unittest.skipUnless(HAS_VERILATOR, 'Verilator preprocessor unavailable')
    def test_default_comparison_accepts_different_requested_isa(self):
        original = layout.Layout(self.spec.socs[1].config, build_root=self.root / 'initial')
        base, *extensions = isa.parse(original.software_target['compiler']['march'])
        if not extensions:
            self.skipTest('Fixture requires an optional compiler ISA extension')
        core = self.root / 'core.toml'
        core.write_text(f'extends = {json.dumps(str(original.core_path))}\nisa = "rv32{base}"\n')
        tile = self.root / 'tile.toml'
        tile.write_text('name = "isa_variant"\n' f'core = {json.dumps(str(core))}\n' +
                        ''.join(f'{key} = {json.dumps(str(original.tile_path.parent / original.tile[key]))}\n'
                                for key in ('instruction_cache', 'data_cache')))
        spec = self.override_right('isa-variant.toml', f'tile = {json.dumps(str(tile))}\n')
        selected = self.build(spec)
        self.assertTrue(selected.spec.comparative)
        left, right = selected.layouts.values()
        self.assertNotEqual(left.software_target['compiler']['march'], right.software_target['compiler']['march'])
        self.assertEqual(system.software_map(left), system.software_map(right))
        record = json.loads((selected.generated / 'manifest.json').read_text())
        self.assertEqual([soc['config'] for soc in record['socs']], [soc.config for soc in spec.socs])

    @unittest.skipUnless(HAS_VERILATOR, 'Verilator preprocessor unavailable')
    def test_system_instantiates_the_selected_soc_entry_point(self):
        config, _ = manifests.load_inherited(self.spec.socs[1].config, manifests.SOC, manifests.SOC_PATHS)
        parent = Path(config['assembly'])
        record = manifests.load(parent, manifests.COMPONENT)
        entry = record['entrypoints']['soc']
        top = entry['top']
        anchor = f'module {top} #('
        sources = [(parent.parent / file).resolve() for file in entry['files']]
        source, = (path for path in sources if anchor in path.read_text())
        renamed = self.root / 'renamed_soc.sv'
        body = source.read_text()
        self.assertEqual(body.count(anchor), 1)
        renamed.write_text(body.replace(anchor, 'module renamed_soc #('))
        sources[sources.index(source)] = renamed
        assembly = self.root / 'assembly.toml'
        assembly.write_text(f'extends = {json.dumps(str(parent))}\n'
                            '[entrypoints.soc]\ntop = "renamed_soc"\n'
                            f'files = {json.dumps(list(map(str, sources)))}\n')
        spec = self.override_right('renamed-soc.toml', f'assembly = {json.dumps(str(assembly))}\n')
        selected = self.build(spec)
        isolated = (selected.generated / 'right' / 'isolated.sv').read_text()
        self.assertIn('module soc_right_renamed_soc #(', isolated)
        self.assertIn('soc_right_renamed_soc #(.MEM_INIT_FILE', isolated)
        # This unit appears only in entrypoints.soc.files. Changing it must
        # invalidate a bitstream even when all the generated copies still exist.
        board_manifest = self.root / 'board.json'
        board_manifest.write_text('{"inputs": {}}')
        inputs = workflow.descriptor_inputs([], selected, {'manifest': board_manifest})
        self.assertIn(str(renamed), inputs)

    def test_software_register_paths_do_not_change_hardware_map_identity(self):
        left = layout.Layout(soc_config('cacheless', root=layout.ROOT), build_root=self.root / 'left')
        right = layout.Layout(soc_config('cacheless', root=layout.ROOT), build_root=self.root / 'right')
        right.memory['mmio']['regions']['gpio_a']['registers'] = 'different/path.toml'
        self.assertEqual(system.software_map(left), system.software_map(right))

    def test_actual_hart_count_limit_still_applies(self):
        selected = layout.Layout(self.spec.socs[1].config, build_root=self.root / 'capacity')
        limit = min(selected.assembly['max_harts'], selected.fabric['max_tiles'])
        spec = self.override_right('too-many-harts.toml', f'num_tiles = {limit + 1}\n')
        self.reject(spec, 'Hart count exceeds')

    def test_comparison_rejects_different_installed_devices(self):
        self.reject(self.without_spi(), 'Comparative systems require identical software-visible memory maps')

    def test_comparison_rejects_different_storage_maps(self):
        from scripts.build.registers import copy_map
        source = layout.Layout(self.spec.socs[1].config, build_root=self.root / 'normal')
        path = self.root / 'relocated.toml'
        copy_map(source.memory_path, path)
        data, count = re.subn(r'^ram_base = [^\n]+', 'ram_base = 0xa0000000',
                              path.read_text(), flags=re.M)
        self.assertEqual(count, 1)
        path.write_text(data)
        spec = self.override_right('different-storage.toml', f'memory = {json.dumps(str(path))}\n')
        self.reject(spec, 'Comparative systems require identical software-visible memory maps')

    def test_comparative_requires_boolean(self):
        self.reject(replace(self.spec, comparative='false'), 'comparative must be a boolean')

    def test_requires_clock_and_soc(self):
        for spec in (replace(self.spec, clocks=()), replace(self.spec, socs=())):
            with self.subTest(spec=spec):
                self.reject(spec, 'at least one clock and SoC')

    def test_names_must_be_unique_identifiers(self):
        cases = (
            replace(self.spec, clocks=(Clock('bad-clock'),)),
            replace(self.spec, clocks=(Clock('cpu'), Clock('cpu'))),
            replace(self.spec, socs=(replace(self.spec.socs[0], name='bad.soc'),)),
            replace(self.spec, socs=(self.spec.socs[0], self.spec.socs[0])),
            replace(self.spec, io=(IO('bad.io', 'input'),)),
            replace(self.spec, io=(IO('rx', 'input'), IO('rx', 'input'))))
        for spec in cases:
            with self.subTest(spec=spec):
                self.reject(spec, 'names must be unique RTL identifiers')

    def test_unknown_cpu_and_peripheral_clocks_are_rejected(self):
        for field in ('clock', 'peripheral_clock'):
            with self.subTest(field=field):
                soc = replace(self.spec.socs[0], **{field: 'absent'})
                self.reject(replace(self.spec, socs=(soc,)), 'unknown CPU or peripheral clock')

    def test_tile_clocks_name_declared_domains_one_per_tile(self):
        left = self.spec.socs[0]
        self.reject(replace(self.spec, socs=(replace(left, tile_clocks=('absent',)),)), 'unknown tile clock')
        self.reject(replace(self.spec, socs=(replace(left, tile_clocks=('cpu', 'cpu')),)),
                    'tile_clocks lists 2 clock domain\\(s\\), but .* resolves to 1 tile\\(s\\)')

    def test_tile_clock_domains_require_crossing_interfaces_and_paced_beats(self):
        interfaces = {'cache': 'cache_v1', 'coherent': 'coherent_v1'}

        def selected(crossing=('cache_v1', 'coherent_v1'), paced=True):
            fake = SimpleNamespace(config={'num_tiles': 2}, assembly_path='soc.toml', fabric_path='fabric.toml',
                                   assembly={'tile_clock_crossing': {'interfaces': list(crossing)}},
                                   fabric={'interfaces': interfaces, 'capabilities': {'paced_line_beats': paced}})
            fake.tile_clock_gaps = lambda: layout.Layout.tile_clock_gaps(fake)
            return fake
        soc = SoC('left', 'left.toml', 'cpu', 'peripheral')
        self.assertEqual(system.tile_clock_domains('left', soc, selected()), ('cpu', 'cpu'))
        # Tiles that all stay on the CPU clock need no crossing capability.
        same = replace(soc, tile_clocks=('cpu', 'cpu'))
        self.assertEqual(system.tile_clock_domains('left', same, selected((), False)), ('cpu', 'cpu'))
        mixed = replace(soc, tile_clocks=('cpu', 'fast'))
        self.assertEqual(system.tile_clock_domains('left', mixed, selected()), ('cpu', 'fast'))
        with self.assertRaisesRegex(ValueError, 'list coherent_v1 in tile_clock_crossing.interfaces'):
            system.tile_clock_domains('left', mixed, selected(('cache_v1',)))
        with self.assertRaisesRegex(ValueError, 'fabric fabric.toml to declare capabilities.paced_line_beats'):
            system.tile_clock_domains('left', mixed, selected(paced=False))
        with self.assertRaisesRegex(ValueError, 'lists 1 clock domain\\(s\\), but left.toml resolves to 2'):
            system.tile_clock_domains('left', replace(soc, tile_clocks=('fast',)), selected())

    @unittest.skipUnless(HAS_VERILATOR, 'Verilator preprocessor unavailable')
    def test_tile_on_its_own_clock_gets_a_crossing_and_its_own_reset(self):
        left, right = self.spec.socs
        spec = replace(self.spec, clocks=(*self.spec.clocks, Clock('fast')),
                       socs=(replace(left, tile_clocks=('fast',)), replace(right, tile_clocks=('cpu',))))
        selected = self.build(spec)
        self.assertEqual(selected.tile_domains, {'left': ('fast',), 'right': ('cpu',)})
        wrapper = (selected.generated / 'left' / 'wrapper.sv').read_text()
        self.assertIn('input wire [0:0] tile_clk, tile_n_rst', wrapper)
        self.assertIn(".ASYNC_TILES(1'b1)", wrapper)
        self.assertIn('.tile_clk(tile_clk),.tile_n_rst(tile_n_rst)', wrapper)
        # A tile list that keeps every tile on the CPU clock adds no crossing.
        same = (selected.generated / 'right' / 'wrapper.sv').read_text()
        self.assertNotIn('ASYNC_TILES', same)
        self.assertNotIn('input wire [0:0] tile_clk', same)
        self.assertIn(".tile_clk(1'b0),.tile_n_rst(1'b0)", same)
        top = (selected.generated / 'prism_system.sv').read_text()
        self.assertIn('.tile_clk({fast_clk})', top)
        self.assertIn('.tile_n_rst({fast_n_rst})', top)
        record = json.loads((selected.generated / 'manifest.json').read_text())
        self.assertEqual([soc.get('tile_clocks') for soc in record['socs']], [['fast'], ['cpu']])

    def test_device_clock_domains_reject_connections_the_bank_cannot_cross(self):
        def device(name, *, connections=None, gate=False, requests=None, **data):
            return {'name': name, 'connections': connections or {}, 'gate': gate,
                    'dma_requests': requests or {}, 'data': data}
        devices = [device('engine', bus_master={}, interrupt={'kind': 'external'}, dma_controller={}),
                   device('controller', interrupt_controller={}), device('guard', reset_source={}),
                   device('ticks', interrupt={'kind': 'timer'}), device('console', gate=True),
                   device('pads', connections={'pin': 'pin'}), device('source', requests={'tx': 'line'})]
        selected = SimpleNamespace(peripherals=devices)
        soc = SoC('left', 'left.toml', 'cpu', 'peripheral')
        self.assertEqual(system.device_clock_domains('left', soc, selected), ('peripheral',) * len(devices))
        engine = replace(soc, device_clocks=(('engine', 'slow'),))
        self.assertEqual(system.device_clock_domains('left', engine, selected),
                         ('slow', *('peripheral',) * (len(devices) - 1)))
        reasons = {'controller': 'interrupt controller', 'guard': 'reset source', 'ticks': 'machine timer',
                   'console': 'serial_enable', 'pads': 'SoC ports', 'source': 'DMA request lines'}
        for name, reason in reasons.items():
            with self.subTest(device=name):
                with self.assertRaisesRegex(ValueError, f'left.{name}: must run on the peripheral clock .*{reason}'):
                    system.device_clock_domains('left', replace(soc, device_clocks=((name, 'slow'),)), selected)
                # Naming the peripheral clock itself needs no crossing.
                system.device_clock_domains('left', replace(soc, device_clocks=((name, 'peripheral'),)), selected)
        with self.assertRaisesRegex(ValueError, "names 'absent', which left.toml does not install"):
            system.device_clock_domains('left', replace(soc, device_clocks=(('absent', 'slow'),)), selected)
        self.reject(replace(self.spec, socs=(replace(self.spec.socs[0], device_clocks=(('spi', 'absent'),)),)),
                    'unknown device clock')

    def test_io_names_cannot_shadow_clock_reset_or_debug_ports(self):
        for name in ('cpu_clk', 'peripheral_n_rst', 'left_dbg_addr', 'right_dbg_data', 'left_halted',
                     'left_dbg_write', 'right_dbg_data_in'):
            with self.subTest(name=name):
                self.reject(replace(self.spec, io=(IO(name, 'input'),)), 'names collide: ' + name)

    def test_soc_instance_names_cannot_shadow_io_or_generated_ports(self):
        # An I/O named after a SoC instance, and a SoC named after a generated clock port.
        left = self.spec.socs[0]
        self.reject(replace(self.spec, io=(IO('left', 'input'),)), 'names collide: left')
        renamed = replace(left, name='cpu_clk')
        self.reject(replace(self.spec, socs=(renamed, self.spec.socs[1])), 'names collide: cpu_clk')

    def test_invalid_resource_direction_and_width_are_rejected(self):
        for resource in (IO('rx', 'inout'), IO('rx', 'input', 0), IO('rx', 'input', -1),
                         IO('rx', 'input', True), IO('rx', 'input', 1.0)):
            with self.subTest(resource=resource):
                self.reject(replace(self.spec, io=(resource,)), 'I/O requires input/output direction and positive integer width')

    def test_resource_clock_is_validated(self):
        self.reject(replace(self.spec, io=(IO('rx', 'input', clock='absent'),)), 'unknown I/O clock')
        self.reject(replace(self.spec, io=(IO('tx', 'output'),)), 'outputs require their driving peripheral clock')

    def test_unknown_route_resource_or_soc_is_rejected(self):
        for route in (Route('absent', 'left', 'uart_rx'), Route('rx', 'absent', 'uart_rx')):
            with self.subTest(route=route):
                self.reject(replace(self.spec, io=(IO('rx', 'input'),), routes=(route,)), 'unknown resource or SoC')

    def test_unselected_and_unknown_ports_are_rejected(self):
        for port in ('gpio_in', 'missing'):
            with self.subTest(port=port):
                self.reject(replace(self.spec, io=(IO('rx', 'input'),), routes=(Route('rx', 'left', port),)),
                            'no selected peripheral exposes this port')

    def test_route_direction_and_width_must_match(self):
        for resource in (IO('rx', 'output', clock='peripheral'), IO('rx', 'input', 8)):
            with self.subTest(resource=resource):
                self.reject(replace(self.spec, io=(resource,), routes=(Route('rx', 'left', 'uart_rx'),)),
                            'incompatible resource direction or width')

    def test_cross_domain_route_requires_adapter(self):
        self.reject(replace(self.spec, io=(IO('rx', 'input', clock='cpu'),),
                            routes=(Route('rx', 'left', 'uart_rx'),)),
                    'clock-domain crossing requires an explicit adapter')

    def test_asynchronous_input_requires_reviewed_synchronization(self):
        config, _ = manifests.load_inherited(self.spec.socs[0].config, manifests.SOC,
                                             manifests.SOC_PATHS, ('peripherals',))
        for device in config['peripherals'].values():
            component = manifests.read(device['component'])
            role = component.get('spi_timing', {}).get('return_port')
            if role:
                port = device['connections'][role]
                self.reject(replace(self.spec, io=(IO('returned_bit', 'input'),),
                                    routes=(Route('returned_bit', 'left', port),)),
                            'asynchronous input has no reviewed synchronization contract')
                break
        else:
            self.skipTest('Fixture requires a synchronous return port')

    def test_output_multiple_drivers_are_rejected(self):
        self.reject(replace(self.spec, io=(IO('tx', 'output', clock='peripheral'),),
                            routes=(Route('tx', 'left', 'uart_tx'), Route('tx', 'right', 'uart_tx'))),
                    'multiple drivers or duplicate SoC port routing')

    def test_duplicate_input_port_routing_is_rejected(self):
        self.reject(replace(self.spec, io=(IO('rx0', 'input'), IO('rx1', 'input')),
                            routes=(Route('rx0', 'left', 'uart_rx'), Route('rx1', 'left', 'uart_rx'))),
                    'multiple drivers or duplicate SoC port routing')

    def test_output_resource_requires_driver(self):
        self.reject(replace(self.spec, io=(IO('tx', 'output', clock='peripheral'),)),
                    'Every declared output resource requires one driver')

    @unittest.skipUnless(HAS_VERILATOR, 'Verilator preprocessor unavailable')
    def test_shared_input_and_independent_outputs(self):
        spec = replace(self.spec,
                       io=(IO('rx', 'input'), IO('tx0', 'output', clock='peripheral'),
                           IO('tx1', 'output', clock='peripheral')),
                       routes=(Route('rx', 'left', 'uart_rx'), Route('rx', 'right', 'uart_rx'),
                               Route('tx0', 'left', 'uart_tx'), Route('tx1', 'right', 'uart_tx')))
        selected = self.build(spec)
        self.assertEqual(selected.connections, {
            ('left', 'uart_rx'): 'rx', ('right', 'uart_rx'): 'rx',
            ('left', 'uart_tx'): 'tx0', ('right', 'uart_tx'): 'tx1'})

    @unittest.skipUnless(HAS_VERILATOR, 'Verilator preprocessor unavailable')
    def test_soc_without_peripheral_ports_renders_complete_port_lists(self):
        soc = self.spec.socs[0]
        config, _ = manifests.load_inherited(soc.config, manifests.SOC, manifests.SOC_PATHS, ('peripherals',))
        variant = self.root / 'portless.toml'
        variant.write_text(f'extends = {json.dumps(soc.config)}\n[peripherals]\n' +
                           ''.join(f'{name} = false\n' for name in config['peripherals']))
        selected = self.build(replace(self.spec, socs=(replace(soc, config=str(variant)),)))
        self.assertEqual(selected.layouts[soc.name].assembly['peripheral_ports'], {})
        for path in (selected.generated / soc.name / 'wrapper.sv', selected.generated / 'prism_system.sv'):
            text = path.read_text()
            with self.subTest(path=path.name):
                # A list item left empty becomes a null port or positional connection.
                self.assertIsNone(re.search(r',\s*\)|\(\s*,|,\s*,', text))
                self.assertIsNone(re.search(r'\.\w+\(\s*\)', text))

    def test_application_images_are_rejected_for_synthesis(self):
        image = self.root / 'program.hex'
        image.write_text('00000013\n') # nop
        for kind in ('ram_images', 'rom_images'):
            with self.subTest(kind=kind):
                self.reject(self.spec, 'Hardware synthesis does not accept application images',
                            synthesis=True, **{kind: {'left': image}})

    def test_image_mapping_requires_existing_soc_and_file(self):
        image = self.root / 'program.hex'
        image.write_text('00000013\n') # nop
        for kind in ('ram_images', 'rom_images'):
            for mapping in ({'absent': image}, {'left': self.root / 'absent.hex'}):
                with self.subTest(kind=kind, mapping=mapping):
                    self.reject(self.spec, 'image: unknown SoC or missing file', **{kind: mapping})

    @unittest.skipUnless(HAS_VERILATOR, 'Verilator preprocessor unavailable')
    def test_simulation_images_are_independently_assigned(self):
        left, right, rom = [self.root / name for name in ('left.hex', 'right.hex', 'boot.hex')]
        # Distinct words identify each file: nop; addi x1,x0,1; jal x0,0 (j .).
        for path, word in ((left, '00000013'), (right, '00100093'), (rom, '0000006f')):
            path.write_text(word + '\n')
        selected = self.build(ram_images={'left': left, 'right': right}, rom_images={'right': rom})
        # Check the preprocessed artifact reaching the simulator, so an
        # accepted mapping that is dropped or broadcast cannot pass this test.
        left_source = selected.sources[0].read_text()
        right_source = selected.sources[1].read_text()
        self.assertIn(json.dumps(str(left)), left_source)
        self.assertNotIn(json.dumps(str(right)), left_source)
        self.assertNotIn(json.dumps(str(rom)), left_source)
        self.assertIn(json.dumps(str(right)), right_source)
        self.assertIn(json.dumps(str(rom)), right_source)
        self.assertNotIn(json.dumps(str(left)), right_source)


if __name__ == '__main__':
    unittest.main()
